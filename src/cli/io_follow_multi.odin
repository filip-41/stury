package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"

// Multi-file, directory, and glob `--follow` engine: tracks an active set of followed files with
// independent buffers/record cursors, rescans watched directories and globs on poll ticks, handles
// truncation, inode rotation/rename-reopen, deletion draining, and emits stderr source-change notices.

@(private = "file")
Follow_Target_Kind :: enum u8 {
	Literal_File,
	Directory,
	Glob_Pattern,
}

@(private = "file")
Follow_Watch_Target :: struct {
	kind:      Follow_Target_Kind,
	raw:       string,
	base_dir:  string, // owned when kind == .Glob_Pattern
	rel_pat:   string, // owned when kind == .Glob_Pattern
	recursive: bool,
}

@(private = "file")
Follow_Tracked :: struct {
	path:         string, // owned by alloc
	fs:           Follow_Source,
	sp:           engine.Spec,
	fe:           engine.Format_Entry,
	tf:           tape.Framing,
	ro:           tape.Options,
	path_ok:      bool,
	need_rebuild: bool,
	dem:          tape.Demand,
	dem_ready:    bool,
	buf:          [dynamic]u8,
	raw_off:      int,
	raw_line_no:  i64,
	dsv_hdr:      [dynamic]u8,
	pieces:       tape.Pieces,
	recs:         ^tape.Records,
	win_from:     u64,
	win_pos:      Follow_Pos,
	file_rec_no:  i64,
	gen_idx:      int,
	vanish_ticks: int,
	eof_closed:   bool,
}

@(private = "file")
follow_emit_notice :: proc(osink: ^Out_Stream, stderr_w: io.Writer, format: string, args: ..any) {
	if osink != nil && osink.cursor > 0 {
		_ = out_stream_flush(osink)
	}
	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, format, ..args)
		if fl, has_fl := io.to_flusher(stderr_w); has_fl {
			_ = io.flush(fl)
		}
	}
}

// Splits a path glob like `logs/*.ndjson` or `/var/log/**/*.log` into `(base_dir, rel_pat, recursive)`.
@(private)
follow_split_glob :: proc(pattern: string, alloc: runtime.Allocator) -> (base_dir, rel_pat: string, recursive: bool) {
	norm := strings.clone(pattern, alloc)
	defer delete(norm, alloc)
	when ODIN_OS == .Windows {
		nb := transmute([]u8)norm
		for &b in nb {
			if b == '\\' {
				b = '/'
			}
		}
	}

	first_meta := -1
	for i := 0; i < len(norm); i += 1 {
		b := norm[i]
		if b == '*' || b == '?' || b == '[' {
			first_meta = i
			break
		}
	}
	if first_meta < 0 {
		return strings.clone(".", alloc), strings.clone(norm, alloc), false
	}

	slash := -1
	for i := first_meta - 1; i >= 0; i -= 1 {
		if norm[i] == '/' {
			slash = i
			break
		}
	}

	base_slice: string
	rel_slice: string
	if slash < 0 {
		base_slice = "."
		rel_slice = norm
	} else if slash == 0 {
		base_slice = "/"
		rel_slice = norm[1:]
	} else {
		base_slice = norm[:slash]
		rel_slice = norm[slash + 1:]
	}
	if len(base_slice) == 2 && base_slice[1] == ':' {
		// Windows drive root like `C:` -> `C:/`
		base_dir = strings.concatenate({base_slice, "/"}, alloc)
	} else {
		base_dir = strings.clone(base_slice, alloc)
	}
	rel_pat = strings.clone(rel_slice, alloc)
	recursive = strings.contains(rel_pat, "**") || strings.index_byte(rel_pat, '/') >= 0
	return base_dir, rel_pat, recursive
}

@(private = "file")
follow_file_acceptable :: proc(o: ^Options, path: string, alloc: runtime.Allocator) -> bool {
	if _, comp := engine.strip_compression_suffix(path); comp != .None {
		return false
	}
	if o.raw_input {
		return true
	}
	sp, _ := detect_file_spec(o, path, alloc)
	fe, ok := engine.entry_of_spec(sp)
	return ok && follow_format_supported(fe)
}

@(private = "file")
follow_is_vcs_name :: proc "contextless" (name: string) -> bool {
	return name == ".git" || name == ".hg" || name == ".svn" || name == ".jj"
}

@(private = "file")
follow_scan_glob_dir :: proc(
	dir: string,
	rel_prefix: string,
	rel_pat: string,
	recursive: bool,
	o: ^Options,
	out: ^[dynamic]string,
	depth: int,
	alloc: runtime.Allocator,
) {
	if depth > MAX_WALK_DEPTH {
		return
	}
	entries, err := walk_list_dir(dir, alloc)
	if err != nil {
		return
	}
	defer {
		for e in entries {
			delete(e.name, alloc)
		}
		delete(entries)
	}

	sep := path_join_sep(dir)
	for &e in entries {
		if e.kind == .Unknown {
			full := strings.concatenate({dir, sep, e.name}, alloc)
			info, lerr := os.lstat(full, alloc)
			delete(full, alloc)
			if lerr != nil {
				e.kind = .Other
			} else {
				#partial switch info.type {
				case .Regular:   e.kind = .File
				case .Directory: e.kind = .Dir
				case:            e.kind = .Other
				}
				os.file_info_delete(info, alloc)
			}
		}
	}

	for e in entries {
		if e.kind != .Dir && e.kind != .File {
			continue
		}
		rel := e.name if rel_prefix == "" else strings.concatenate({rel_prefix, "/", e.name}, alloc)
		defer if rel_prefix != "" { delete(rel, alloc) }

		if e.kind == .Dir {
			if !recursive || follow_is_vcs_name(e.name) {
				continue
			}
			if len(o.globs) > 0 && last_negated(o.globs[:], rel, true, DEFAULT_IGNORE_CASE) {
				continue
			}
			child_dir := strings.concatenate({dir, sep, e.name}, alloc)
			follow_scan_glob_dir(child_dir, rel, rel_pat, recursive, o, out, depth + 1, alloc)
			delete(child_dir, alloc)
			continue
		}

		if rel_pat != "" && !glob_match(rel_pat, rel, DEFAULT_IGNORE_CASE) {
			continue
		}
		if len(o.globs) > 0 {
			if last_negated(o.globs[:], rel, false, DEFAULT_IGNORE_CASE) {
				continue
			}
			has_pos := false
			for g in o.globs {
				if !g.negated {
					has_pos = true
					break
				}
			}
			if has_pos && !walk_cli_globs_allow(o.globs[:], rel) {
				continue
			}
		}

		full := strings.concatenate({dir, sep, e.name}, alloc)
		if !follow_file_acceptable(o, full, alloc) {
			delete(full, alloc)
			continue
		}
		append(out, full)
	}
}

@(private = "file")
follow_scan_targets :: proc(
	o: ^Options,
	targets: []Follow_Watch_Target,
	out: ^[dynamic]string,
	alloc: runtime.Allocator,
) {
	for p in out^ {
		delete(p, alloc)
	}
	clear(out)

	for t in targets {
		switch t.kind {
		case .Literal_File:
			if fi, serr := os.stat(t.raw, alloc); serr == nil {
				is_dir := fi.type == .Directory
				os.file_info_delete(fi, alloc)
				if !is_dir && follow_file_acceptable(o, t.raw, alloc) {
					append(out, strings.clone(t.raw, alloc))
				}
			}
		case .Directory:
			if !o.raw_input && !(o.has_from && len(o.globs) > 0) {
				named := [1]string{t.raw}
				wr := walk_paths(named[:], o.globs[:], o.has_from, o.from_spec, o.from_framing, !o.no_ignore, alloc, o.seq, false, o.project_config, true, false)
				for p in wr.files {
					if p in wr.unlisted {
						continue
					}
					if follow_file_acceptable(o, p, alloc) {
						append(out, strings.clone(p, alloc))
					}
				}
				walk_result_destroy(&wr)
			} else {
				follow_scan_glob_dir(t.raw, "", "", true, o, out, 0, alloc)
			}
		case .Glob_Pattern:
			follow_scan_glob_dir(t.base_dir, "", t.rel_pat, t.recursive, o, out, 0, alloc)
		}
	}

	if len(out^) > 1 {
		slice.sort(out[:])
		w := 0
		for i := 0; i < len(out^); i += 1 {
			if w > 0 && out^[w - 1] == out^[i] {
				delete(out^[i], alloc)
				continue
			}
			out^[w] = out^[i]
			w += 1
		}
		resize(out, w)
	}
}

@(private = "file")
follow_tracked_open :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	path: string,
	buf_alloc: runtime.Allocator,
	stderr_w: io.Writer,
	report_open_err: bool,
	alloc: runtime.Allocator,
) -> (ft: ^Follow_Tracked, stopped, ok: bool) {
	err_w := stderr_w if report_open_err else io.Writer{}
	fs, open_stopped, open_ok := follow_source_open(path, err_w, alloc)
	if !open_ok {
		return nil, open_stopped, false
	}
	if o.budget.memory > 0 {
		fs.max_chunk = int(clamp(o.budget.memory / 4, 256, 65536))
	}

	ft = new(Follow_Tracked, alloc)
	if ft == nil {
		follow_source_close(&fs)
		return nil, false, false
	}
	ft.path = strings.clone(path, alloc)
	fs.path = ft.path
	ft.fs = fs

	init_cap := 0 if o.budget.memory > 0 else 4096
	buf, berr := make([dynamic]u8, 0, init_cap, buf_alloc)
	if berr != nil {
		follow_tracked_destroy(ft, alloc)
		return nil, false, false
	}
	ft.buf = buf
	ft.dsv_hdr.allocator = buf_alloc
	ft.pieces = tape.Pieces{allocator = alloc}

	if !o.raw_input {
		sp, fr := detect_file_spec(o, ft.path, alloc)
		fe, _ := engine.entry_of_spec(sp)
		eff_fr := promote_single_framing(fe, fr)
		if eff_fr == .Single && fe.tabular {
			eff_fr = .Lines
		}
		tf, _ := engine.to_tape_framing(eff_fr)
		ro := read_opts_of(o, sp, nil)
		if o.budget.memory > 0 {
			ro.scratch = sh.budget_alloc
		}
		path_ok := tape.path_dups(fe.format, ro)
		need_rebuild := !path_ok || o.dups == .First || (needs_provenance(o) && !fe.binary && !(fe.tabular && sh.needs_overlay))
		ft.sp = sp
		ft.fe = fe
		ft.tf = tf
		ft.ro = ro
		ft.path_ok = path_ok
		ft.need_rebuild = need_rebuild
		if !need_rebuild {
			root_paths := [1][]tape.Step{{}}
			dem, derr := tape.demand_of(root_paths[:], nil, nil, sh.needs_overlay, alloc)
			if derr != nil {
				follow_tracked_destroy(ft, alloc)
				return nil, false, false
			}
			ft.dem = dem
			ft.dem_ready = true
		}
	}

	return ft, false, true
}

@(private = "file")
follow_tracked_reset_stream :: proc(ft: ^Follow_Tracked, alloc: runtime.Allocator) {
	if ft.recs != nil {
		tape.destroy_records(ft.recs)
		ft.recs = nil
	}
	tape.destroy(&ft.pieces)
	ft.pieces = {allocator = alloc}
	clear(&ft.buf)
	clear(&ft.dsv_hdr)
	ft.raw_off = 0
	ft.raw_line_no = 0
	ft.win_from = 0
	ft.win_pos = {}
	ft.file_rec_no = 0
	ft.gen_idx += 1
}

@(private = "file")
follow_tracked_destroy :: proc(ft: ^Follow_Tracked, alloc: runtime.Allocator) {
	if ft == nil {
		return
	}
	follow_source_close(&ft.fs)
	if ft.recs != nil {
		tape.destroy_records(ft.recs)
		ft.recs = nil
	}
	tape.destroy(&ft.pieces)
	if ft.dem_ready {
		tape.destroy_demand(&ft.dem)
		ft.dem_ready = false
	}
	delete(ft.buf)
	delete(ft.dsv_hdr)
	if ft.path != "" {
		delete(ft.path, alloc)
	}
	free(ft, alloc)
}

@(private = "file")
follow_note_active_source :: proc(
	last_active: ^string,
	cur_path: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) {
	if last_active^ == cur_path {
		return
	}
	if last_active^ != "" {
		follow_emit_notice(osink, stderr_w, "stury: %s: switched source\n", cur_path)
		delete(last_active^, alloc)
	}
	last_active^ = strings.clone(cur_path, alloc)
}

@(private = "file")
follow_tracked_process_raw :: proc(
	ft: ^Follow_Tracked,
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	total_rec_idx: ^u64,
	last_active: ^string,
	draining_final: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (did_emit: bool, stop: bool, code: int) {
	for ft.raw_off < len(ft.buf) {
		rel := bytes.index_byte(ft.buf[ft.raw_off:], '\n')
		if rel < 0 {
			break
		}
		end := ft.raw_off + rel
		line_end := end
		when ODIN_OS == .Windows {
			if line_end > ft.raw_off && ft.buf[line_end - 1] == '\r' {
				line_end -= 1
			}
		}
		ft.raw_line_no += 1
		follow_note_active_source(last_active, ft.path, osink, stderr_w, alloc)
		did_emit = true
		if stp, scode := follow_eval_raw_line(o, sh, worker, osink, emit, ft.path, ft.buf[ft.raw_off:line_end], ft.raw_line_no, ft.gen_idx, total_rec_idx, stderr_w, alloc); stp {
			return did_emit, true, scode
		}
		ft.raw_off = end + 1
	}
	if draining_final && ft.raw_off < len(ft.buf) {
		ft.raw_line_no += 1
		follow_note_active_source(last_active, ft.path, osink, stderr_w, alloc)
		did_emit = true
		if stp, scode := follow_eval_raw_line(o, sh, worker, osink, emit, ft.path, ft.buf[ft.raw_off:], ft.raw_line_no, ft.gen_idx, total_rec_idx, stderr_w, alloc); stp {
			return did_emit, true, scode
		}
		ft.raw_off = len(ft.buf)
	}
	if ft.raw_off > 0 {
		if ft.raw_off == len(ft.buf) {
			clear(&ft.buf)
			ft.raw_off = 0
		} else if ft.raw_off >= 32 * 1024 {
			rem := len(ft.buf) - ft.raw_off
			copy(ft.buf[:rem], ft.buf[ft.raw_off:])
			resize(&ft.buf, rem)
			ft.raw_off = 0
		}
	}
	return did_emit, false, EXIT_OK
}

@(private = "file")
follow_tracked_process_records :: proc(
	ft: ^Follow_Tracked,
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	dsv_comb: ^[dynamic]u8,
	total_rec_idx: ^u64,
	bad_cnt: ^u64,
	last_active: ^string,
	draining_final: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (did_emit: bool, stop: bool, code: int) {
	if ft.recs == nil && len(ft.buf) > 0 {
		open_ro := ft.ro
		open_ro.pieces = &ft.pieces
		if !ft.path_ok {
			open_ro.dups = .Last
		}
		ft.pieces.from = 0
		ft.pieces.last = draining_final
		r, rerr := engine.records_open(ft.buf[:], ft.sp, ft.tf, open_ro, nil, alloc)
		if rerr != nil {
			_ = out_stream_flush(osink)
			_ = print_tape_error(stderr_w, ft.path, rerr, ft.buf[:], ft.sp)
			return false, true, EXIT_RUNTIME
		}
		r.skip_bad = true
		ft.recs = r
		if ft.need_rebuild && ft.fe.tabular && len(ft.dsv_hdr) == 0 && !o.dsv_in.no_header && ft.recs.at != .Start && ft.recs.pos <= u64(len(ft.buf)) {
			if _, aerr := append(&ft.dsv_hdr, ..ft.buf[:ft.recs.pos]); aerr != nil {
				_ = out_stream_flush(osink)
				return false, true, handle_shared_result(o, sh, {err = .No_Memory}, ft.path, ft.buf[:], ft.sp, stderr_w, alloc)
			}
		}
	} else if ft.recs != nil && (len(ft.buf) > 0 || draining_final) {
		ft.pieces.from = ft.win_from
		ft.pieces.last = draining_final
		if werr := tape.records_window(ft.recs, ft.buf[:]); werr != nil {
			if draining_final {
				return false, false, EXIT_OK
			}
			_ = out_stream_flush(osink)
			_ = print_tape_error(stderr_w, ft.path, werr, ft.buf[:], ft.sp)
			return false, true, EXIT_RUNTIME
		}
	}

	if ft.recs == nil {
		return false, false, EXIT_OK
	}

	out_recs: [64]tape.Record
	docs: [64]tape.Document
	ans: [64]tape.Span_Answer

	for {
		n: int
		if ft.need_rebuild {
			n = tape.records_find(ft.recs, nil, out_recs[:], ans[:], {}, alloc)
		} else {
			n = tape.records_scan(ft.recs, &ft.dem, out_recs[:], docs[:], {}, alloc)
		}
		if ft.need_rebuild && ft.fe.tabular && len(ft.dsv_hdr) == 0 && !o.dsv_in.no_header && ft.win_from == 0 {
			aerr: runtime.Allocator_Error
			if n > 0 && out_recs[0].lo <= u64(len(ft.buf)) {
				_, aerr = append(&ft.dsv_hdr, ..ft.buf[:out_recs[0].lo])
			} else if ft.recs.at != .Start && ft.recs.pos <= u64(len(ft.buf)) {
				_, aerr = append(&ft.dsv_hdr, ..ft.buf[:ft.recs.pos])
			}
			if aerr != nil {
				_ = out_stream_flush(osink)
				return did_emit, true, handle_shared_result(o, sh, {err = .No_Memory}, ft.path, ft.buf[:], ft.sp, stderr_w, alloc)
			}
		}
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			rinfo := out_recs[i]
			ft.file_rec_no += 1
			raw_lo := int(min(rinfo.lo - ft.win_from, u64(len(ft.buf)))) if rinfo.lo >= ft.win_from else 0
			raw_hi := int(min(rinfo.hi - ft.win_from, u64(len(ft.buf)))) if rinfo.hi >= ft.win_from else raw_lo
			raw := ft.buf[raw_lo:max(raw_lo, raw_hi)]
			if rinfo.err != nil {
				bad_cnt^ += 1
				adj := adjust_window_err(rinfo.err, ft.win_from)
				follow_report_bad(o, qw, osink, stderr_w, ft.path, adj, ft.buf[:], ft.buf[:], 0, raw, ft.sp, ft.file_rec_no, ft.win_pos, alloc)
				continue
			}
			rec_line := follow_record_line(ft.win_pos, ft.buf[:], raw_hi)
			follow_note_active_source(last_active, ft.path, osink, stderr_w, alloc)
			did_emit = true
			if ft.need_rebuild {
				if ft.fe.tabular {
					clear(dsv_comb)
					_, aerr1 := append(dsv_comb, ..ft.dsv_hdr[:])
					_, aerr2 := append(dsv_comb, ..raw)
					if aerr1 != nil || aerr2 != nil {
						_ = out_stream_flush(osink)
						return did_emit, true, handle_shared_result(o, sh, {err = .No_Memory}, ft.path, ft.buf[:], ft.sp, stderr_w, alloc)
					}
					doc, dberr := engine.build(dsv_comb[:], ft.sp, ft.ro, alloc)
					if dberr != nil {
						bad_cnt^ += 1
						adj_err, in_row := adjust_dsv_hdr_err(dberr, u64(len(ft.dsv_hdr)))
						if in_row {
							follow_report_bad(o, qw, osink, stderr_w, ft.path, adj_err, raw, ft.buf[:], u64(raw_lo), raw, ft.sp, ft.file_rec_no, ft.win_pos, alloc)
						} else {
							follow_report_bad(o, qw, osink, stderr_w, ft.path, adj_err, ft.dsv_hdr[:], ft.dsv_hdr[:], 0, raw, ft.sp, ft.file_rec_no, {}, alloc)
						}
						continue
					}
					if needs_provenance(o) {
						origin_pos := follow_pos_advance(ft.win_pos, ft.buf[:raw_lo])
						hdr_lines := u64(count_newlines(ft.dsv_hdr[:]))
						hdr_len := u64(len(ft.dsv_hdr))
						orig_byte := rinfo.lo - hdr_len if rinfo.lo >= hdr_len else 0
						orig_line := origin_pos.line - hdr_lines if origin_pos.line >= hdr_lines else 0
						orig_col := origin_pos.col if hdr_len == 0 else 0
						set_doc_origin(&doc, {byte = orig_byte, line = orig_line, col = orig_col})
					}
					dv, ds := query.document_value(&worker.h, doc, owned = true)
					if ds != .Ok {
						tape.destroy_document(&doc)
						return did_emit, true, EXIT_RUNTIME
					}
					row_val, has_row := take_first_row(&worker.h, dv)
					if !has_row {
						continue
					}
					if stp, scode := follow_eval_value(o, sh, worker, osink, emit, row_val, ft.path, raw, ft.sp, rinfo.lo, rinfo.hi, rec_line, ft.gen_idx, total_rec_idx, stderr_w, alloc); stp {
						return did_emit, true, scode
					}
					continue
				}

				doc, berr2 := engine.build(raw, ft.sp, ft.ro, alloc)
				if berr2 != nil {
					bad_cnt^ += 1
					follow_report_bad(o, qw, osink, stderr_w, ft.path, berr2, raw, ft.buf[:], u64(raw_lo), raw, ft.sp, ft.file_rec_no, ft.win_pos, alloc)
					continue
				}
				if needs_provenance(o) && !ft.fe.binary {
					origin_pos := follow_pos_advance(ft.win_pos, ft.buf[:raw_lo])
					set_doc_origin(&doc, {byte = rinfo.lo, line = origin_pos.line, col = origin_pos.col})
				}
				stp, scode := follow_eval_record_doc(o, sh, worker, osink, emit, &doc, raw, ft.path, ft.sp, rinfo, rec_line, ft.gen_idx, total_rec_idx, stderr_w, alloc)
				tape.destroy_document(&doc)
				if stp {
					return did_emit, true, scode
				}
			} else {
				doc := docs[i]
				doc.partial = nil
				if stp, scode := follow_eval_record_doc(o, sh, worker, osink, emit, &doc, raw, ft.path, ft.sp, rinfo, rec_line, ft.gen_idx, total_rec_idx, stderr_w, alloc); stp {
					return did_emit, true, scode
				}
			}
		}
		if n < len(out_recs) {
			break
		}
	}

	if ft.recs.err != nil {
		_ = out_stream_flush(osink)
		adj := adjust_window_err(ft.recs.err, ft.win_from)
		_ = print_tape_error(stderr_w, ft.path, adj, ft.buf[:], ft.sp, ignoring = false, place_src = ft.buf[:], place_off = 0, line_offset = i64(ft.win_pos.line), col_offset = i64(ft.win_pos.col))
		return did_emit, true, EXIT_RUNTIME
	}

	if !draining_final && ft.pieces.keep > ft.win_from {
		drop := int(min(ft.pieces.keep - ft.win_from, u64(len(ft.buf))))
		if drop > 0 {
			ft.win_pos = follow_pos_advance(ft.win_pos, ft.buf[:drop])
			rem := len(ft.buf) - drop
			if rem > 0 {
				copy(ft.buf[:rem], ft.buf[drop:])
			}
			resize(&ft.buf, rem)
			ft.win_from += u64(drop)
		}
	}
	return did_emit, false, EXIT_OK
}

@(private = "file")
follow_tracked_read_and_eval :: proc(
	ft: ^Follow_Tracked,
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	dsv_comb: ^[dynamic]u8,
	total_rec_idx: ^u64,
	bad_cnt: ^u64,
	last_active: ^string,
	draining_final: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (did_work: bool, stop: bool, code: int) {
	chunk: [65536]u8 = ---
	read_buf := chunk[:ft.fs.max_chunk] if (ft.fs.max_chunk > 0 && ft.fs.max_chunk < len(chunk)) else chunk[:]

	for {
		if ft.fs.file == nil || ft.eof_closed {
			break
		}
		if !ft.fs.is_regular {
			ready, intr := follow_fd_ready(ft.fs.file, 0)
			if intr || follow_is_stopped() {
				break
			}
			if !ready {
				break
			}
		}
		got, eof, st := follow_try_read_chunk(&ft.fs, &ft.buf, read_buf)
		if got {
			did_work = true
			emitted, stp, scode := false, false, EXIT_OK
			if o.raw_input {
				emitted, stp, scode = follow_tracked_process_raw(ft, o, sh, worker, osink, emit, total_rec_idx, last_active, false, stderr_w, alloc)
			} else {
				emitted, stp, scode = follow_tracked_process_records(ft, o, sh, worker, osink, emit, qw, dsv_comb, total_rec_idx, bad_cnt, last_active, false, stderr_w, alloc)
			}
			_ = emitted
			if stp {
				return true, true, scode
			}
			if follow_is_stopped() {
				break
			}
			continue
		}
		if eof {
			if !ft.fs.is_regular && !ft.fs.is_named_fifo {
				ft.eof_closed = true
			}
			break
		}
		switch st {
		case .Stopped:
			return did_work, false, EXIT_OK
		case .Out_Of_Memory:
			_ = out_stream_flush(osink)
			sp := engine.spec_of_id(.Json) if o.raw_input else ft.sp
			return did_work, true, handle_shared_result(o, sh, {err = .No_Memory}, ft.path, ft.buf[:], sp, stderr_w, alloc)
		case .Io_Error:
			_ = out_stream_flush(osink)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", ft.path, format_os_error(ft.fs.err))
			}
			return did_work, true, EXIT_USAGE
		case .Got_Bytes, .Truncated, .Rotated:
		}
		break
	}

	if draining_final && (len(ft.buf) > 0 || ft.recs != nil) {
		emitted, stp, scode := false, false, EXIT_OK
		if o.raw_input {
			emitted, stp, scode = follow_tracked_process_raw(ft, o, sh, worker, osink, emit, total_rec_idx, last_active, true, stderr_w, alloc)
		} else {
			emitted, stp, scode = follow_tracked_process_records(ft, o, sh, worker, osink, emit, qw, dsv_comb, total_rec_idx, bad_cnt, last_active, true, stderr_w, alloc)
		}
		if emitted {
			did_work = true
		}
		if stp {
			return did_work, true, scode
		}
	}
	return did_work, false, EXIT_OK
}

@(private = "file")
follow_id_in_list :: proc "contextless" (ids: []Follow_File_Id, id: Follow_File_Id) -> bool {
	if !id.valid {
		return false
	}
	for x in ids {
		if x.valid && x.dev == id.dev && x.ino == id.ino {
			return true
		}
	}
	return false
}

// Multi-source entry point for `stury --follow` when following directories, globs, or multiple files.
@(private)
run_follow_multi :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	pin: ^Plan_Pin_State,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	_ = cfg

	targets := make([dynamic]Follow_Watch_Target, 0, len(o.files), alloc)
	defer {
		for t in targets {
			if t.kind == .Glob_Pattern {
				delete(t.base_dir, alloc)
				delete(t.rel_pat, alloc)
			}
		}
		delete(targets)
	}

	has_dynamic_watch := false
	for p in o.files {
		if follow_is_glob_pattern(p) {
			bdir, rpat, rec := follow_split_glob(p, alloc)
			if !os.is_dir(bdir) {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: Could not open directory %s: No such file or directory\n", bdir)
				}
				delete(bdir, alloc)
				delete(rpat, alloc)
				return EXIT_USAGE
			}
			append(&targets, Follow_Watch_Target{kind = .Glob_Pattern, raw = p, base_dir = bdir, rel_pat = rpat, recursive = rec})
			has_dynamic_watch = true
		} else if os.is_dir(p) {
			append(&targets, Follow_Watch_Target{kind = .Directory, raw = p})
			has_dynamic_watch = true
		} else {
			append(&targets, Follow_Watch_Target{kind = .Literal_File, raw = p})
		}
	}

	wex := cw_extra(worker)
	wex.has_pipe_line = true
	defer wex.has_pipe_line = false

	if o.explain || o.plan_out != "" || o.plan_file != "" {
		if o.raw_input {
			dec := engine.decide(plan, engine.spec_of_id(.Json), .Lines, {raw_input = true, dups = o.dups, where_mode = needs_provenance(o)})
			if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
			if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK {
				return flush_and_teardown(worker, osink, stderr_w, alloc, pcode, false)
			}
		} else {
			sp := o.from_spec if o.has_from else engine.spec_of_id(.Json)
			fr := o.from_framing if o.has_from else engine.Framing.Lines
			fe, _ := engine.entry_of_spec(sp)
			eff_fr := promote_single_framing(fe, fr)
			if eff_fr == .Single && fe.tabular { eff_fr = .Lines }
			if pcode := explain_and_pin_serial_records(o, plan, sp, eff_fr, false, pin, stderr_w, alloc); pcode != EXIT_OK {
				return flush_and_teardown(worker, osink, stderr_w, alloc, pcode, false)
			}
		}
	}

	if sh.lang == .Sql && worker.sql_run.stream_limit && sh.sql_prog != nil && sh.sql_prog.stmt != nil && sh.sql_prog.stmt.has_limit && sh.sql_prog.stmt.limit == 0 {
		worker.sql_run.limit_reached = true
		code := flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_OK, true)
		quarantine_close(qw, stderr_w)
		if qw != nil && qw.write_failed { return EXIT_USAGE }
		if code != EXIT_OK { return code }
		return finalize_shared_status(o, sh, osink, stderr_w)
	}

	buf_alloc := sh.budget_alloc if o.budget.memory > 0 else alloc
	dsv_comb: [dynamic]u8
	dsv_comb.allocator = buf_alloc
	defer delete(dsv_comb)

	tracked := make([dynamic]^Follow_Tracked, alloc)
	defer {
		for ft in tracked {
			follow_tracked_destroy(ft, alloc)
		}
		delete(tracked)
	}

	matched := make([dynamic]string, alloc)
	defer {
		for p in matched {
			delete(p, alloc)
		}
		delete(matched)
	}

	retired_inodes := make([dynamic]Follow_File_Id, alloc)
	defer delete(retired_inodes)

	last_active := ""
	defer if last_active != "" { delete(last_active, alloc) }

	total_rec_idx := u64(0)
	bad_cnt := u64(0)
	code := EXIT_OK

	// Initial open of literal targets: fail fast with exit 2 if any literal path cannot be opened.
	for t in targets {
		if t.kind != .Literal_File {
			continue
		}
		already := false
		for ft in tracked {
			if ft.path == t.raw {
				already = true
				break
			}
		}
		if already {
			continue
		}
		ft, open_stopped, open_ok := follow_tracked_open(o, sh, t.raw, buf_alloc, stderr_w, true, alloc)
		if !open_ok {
			code = EXIT_OK if open_stopped else EXIT_USAGE
			quarantine_close(qw, stderr_w)
			return code
		}
		append(&tracked, ft)
	}

	initial_scan := true
	main_loop: for {
		if follow_is_stopped() {
			break main_loop
		}
		any_progress := false

		// 1. Check active tracked files for truncation or inode rotation/replacement.
		for ft in tracked {
			if !ft.fs.is_regular || ft.fs.file == nil {
				continue
			}
			if size, serr := os.file_size(ft.fs.file); serr == nil && size < ft.fs.file_offset {
				follow_emit_notice(osink, stderr_w, "stury: %s: file truncated\n", ft.path)
				_, _ = os.seek(ft.fs.file, 0, .Start)
				ft.fs.file_offset = 0
				follow_tracked_reset_stream(ft, alloc)
				any_progress = true
			}
			if ft.fs.id.valid {
				cur_id := follow_path_identity(ft.path, alloc)
				if cur_id.valid && (cur_id.dev != ft.fs.id.dev || cur_id.ino != ft.fs.id.ino) {
					// Drain any final bytes written to the old inode before switching.
					did_d, stp, scode := follow_tracked_read_and_eval(ft, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, true, stderr_w, alloc)
					_ = did_d
					if stp {
						code = scode
						break main_loop
					}
					if nf, nerr := open_input_path(ft.path, alloc); nerr == nil {
						is_dir, nreg := false, false
						if nfi, nserr := os.fstat(nf, alloc); nserr == nil {
							is_dir = nfi.type == .Directory
							nreg = nfi.type == .Regular
							os.file_info_delete(nfi, alloc)
						}
						if !is_dir {
							if !follow_id_in_list(retired_inodes[:], ft.fs.id) {
								append(&retired_inodes, ft.fs.id)
							}
							os.close(ft.fs.file)
							ft.fs.file = nf
							ft.fs.is_regular = nreg
							ft.fs.is_named_fifo = !nreg && follow_is_named_fifo(ft.path, nf)
							ft.fs.file_offset = 0
							ft.fs.id = follow_fd_identity(nf) if nreg else {}
							ft.eof_closed = false
							ft.vanish_ticks = 0
							follow_tracked_reset_stream(ft, alloc)
							follow_emit_notice(osink, stderr_w, "stury: %s: file replaced\n", ft.path)
							any_progress = true
						} else {
							os.close(nf)
						}
					}
				}
			}
		}

		// 2. Rescan directories/globs/literal targets for newly appearing, renamed, or vanished files.
		follow_scan_targets(o, targets[:], &matched, alloc)
		matched_set := make(map[string]bool, len(matched), alloc)
		for p in matched {
			matched_set[p] = true
		}

		// Map currently tracked paths for fast lookup.
		tracked_set := make(map[string]bool, len(tracked), alloc)
		for ft in tracked {
			tracked_set[ft.path] = true
		}

		// Handle vanished or renamed tracked files.
		for i := 0; i < len(tracked); {
			ft := tracked[i]
			if ft.path in matched_set {
				ft.vanish_ticks = 0
				i += 1
				continue
			}
			// Check if this file was renamed in place to another newly matching path in the watched set.
			renamed_to := ""
			if ft.fs.id.valid {
				for cand in matched {
					if cand in tracked_set {
						continue
					}
					cid := follow_path_identity(cand, alloc)
					if cid.valid && cid.dev == ft.fs.id.dev && cid.ino == ft.fs.id.ino {
						renamed_to = cand
						break
					}
				}
			}
			if renamed_to != "" {
				delete_key(&tracked_set, ft.path)
				old_path := ft.path
				ft.path = strings.clone(renamed_to, alloc)
				ft.fs.path = ft.path
				ft.vanish_ticks = 0
				tracked_set[ft.path] = true
				follow_emit_notice(osink, stderr_w, "stury: %s: file renamed from %s\n", ft.path, old_path)
				delete(old_path, alloc)
				any_progress = true
				i += 1
				continue
			}

			// Grace period of one poll tick before removing a vanished file so rename+recreate
			// log rotation with a brief gap is observed cleanly as `file replaced`.
			ft.vanish_ticks += 1
			if ft.vanish_ticks < 2 {
				did_d, stp, scode := follow_tracked_read_and_eval(ft, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, false, stderr_w, alloc)
				_ = did_d
				if stp {
					delete(matched_set)
					delete(tracked_set)
					code = scode
					break main_loop
				}
				i += 1
				continue
			}

			// File disappeared or no longer matches: drain remaining bytes and close cleanly.
			did_d, stp, scode := follow_tracked_read_and_eval(ft, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, true, stderr_w, alloc)
			_ = did_d
			if stp {
				delete(matched_set)
				delete(tracked_set)
				code = scode
				break main_loop
			}
			follow_emit_notice(osink, stderr_w, "stury: %s: file removed\n", ft.path)
			delete_key(&tracked_set, ft.path)
			follow_tracked_destroy(ft, alloc)
			ordered_remove(&tracked, i)
			any_progress = true
		}

		// Discover and open newly appearing matching files from byte 0.
		for p in matched {
			if p in tracked_set {
				continue
			}
			pid := follow_path_identity(p, alloc)
			if follow_id_in_list(retired_inodes[:], pid) {
				continue
			}
			ft, open_stopped, open_ok := follow_tracked_open(o, sh, p, buf_alloc, stderr_w, false, alloc)
			if open_stopped {
				delete(matched_set)
				delete(tracked_set)
				break main_loop
			}
			if !open_ok {
				continue
			}
			append(&tracked, ft)
			tracked_set[ft.path] = true
			if !initial_scan {
				follow_emit_notice(osink, stderr_w, "stury: %s: following new file\n", ft.path)
			}
			any_progress = true
		}
		delete(matched_set)
		delete(tracked_set)
		initial_scan = false

		// 3. Read and evaluate available records across all active tracked files.
		for ft in tracked {
			if follow_is_stopped() {
				break main_loop
			}
			did_w, stp, scode := follow_tracked_read_and_eval(ft, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, false, stderr_w, alloc)
			if did_w {
				any_progress = true
			}
			if stp {
				code = scode
				break main_loop
			}
		}

		// If only literal non-FIFO pipes remain and all hit permanent EOF, stop cleanly.
		if !has_dynamic_watch && len(tracked) > 0 {
			all_eof := true
			for ft in tracked {
				if !ft.eof_closed {
					all_eof = false
					break
				}
			}
			if all_eof {
				break main_loop
			}
		}

		if !any_progress {
			if fcode := follow_flush_outputs(worker, osink, stderr_w, alloc); fcode != EXIT_OK {
				code = fcode
				break main_loop
			}
			if follow_is_stopped() {
				break main_loop
			}
			follow_sleep_poll(FOLLOW_POLL_MS)
		}
	}

	// Final drain of any trailing incomplete records/lines on clean stop.
	if code == EXIT_OK {
		for ft in tracked {
			_, stp, scode := follow_tracked_read_and_eval(ft, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, true, stderr_w, alloc)
			if stp {
				code = scode
				break
			}
		}
	}

	if bad_cnt > 0 && stderr_w.procedure != nil {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", bad_cnt, "" if bad_cnt == 1 else "s")
	}
	flush_ok := code == EXIT_OK && bad_cnt == 0 && (qw == nil || !qw.write_failed)
	code = flush_and_teardown(worker, osink, stderr_w, alloc, code, flush_ok)
	quarantine_close(qw, stderr_w)
	if qw != nil && qw.write_failed {
		return EXIT_USAGE
	}
	if code != EXIT_OK {
		return code
	}
	if bad_cnt > 0 {
		return EXIT_RUNTIME
	}
	return finalize_shared_status(o, sh, osink, stderr_w)
}
