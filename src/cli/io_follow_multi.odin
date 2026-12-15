package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:engine"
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
Follow_Retired_Inode :: struct {
	id:   Follow_File_Id,
	seen: bool,
}

// Splits a path glob like `logs/*.ndjson` or `/var/log/**/*.log` into `(base_dir, rel_pat, recursive)`.
@(private, optimization_mode = "favor_size")
follow_split_glob :: proc(pattern: string, alloc: runtime.Allocator) -> (base_dir, rel_pat: string, recursive: bool) {
	norm, nerr := strings.clone(pattern, alloc)
	if nerr != nil {
		return "", "", false
	}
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
		bd, e1 := strings.clone(".", alloc)
		rp, e2 := strings.clone(norm, alloc)
		if e1 != nil || e2 != nil {
			delete(bd, alloc)
			delete(rp, alloc)
			return "", "", false
		}
		return bd, rp, false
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
	berr, rerr: runtime.Allocator_Error
	if len(base_slice) == 2 && base_slice[1] == ':' {
		// Windows drive root like `C:` -> `C:/`
		base_dir, berr = strings.concatenate({base_slice, "/"}, alloc)
	} else {
		base_dir, berr = strings.clone(base_slice, alloc)
	}
	rel_pat, rerr = strings.clone(rel_slice, alloc)
	if berr != nil || rerr != nil {
		delete(base_dir, alloc)
		delete(rel_pat, alloc)
		return "", "", false
	}
	recursive = strings.contains(rel_pat, "**") || strings.index_byte(rel_pat, '/') >= 0
	return base_dir, rel_pat, recursive
}

@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
follow_is_vcs_name :: proc "contextless" (name: string) -> bool {
	return name == ".git" || name == ".hg" || name == ".svn" || name == ".jj"
}

@(private = "file", optimization_mode = "favor_size")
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
			full, cerr := strings.concatenate({dir, sep, e.name}, alloc)
			if cerr != nil {
				e.kind = .Other
				continue
			}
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
		rel := e.name
		rel_owned := false
		if rel_prefix != "" {
			r, rerr := strings.concatenate({rel_prefix, "/", e.name}, alloc)
			if rerr != nil {
				continue
			}
			rel = r
			rel_owned = true
		}
		defer if rel_owned { delete(rel, alloc) }

		if e.kind == .Dir {
			if !recursive || follow_is_vcs_name(e.name) {
				continue
			}
			if len(o.globs) > 0 && last_negated(o.globs[:], rel, true, DEFAULT_IGNORE_CASE) {
				continue
			}
			child_dir, cderr := strings.concatenate({dir, sep, e.name}, alloc)
			if cderr != nil {
				continue
			}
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

		full, ferr := strings.concatenate({dir, sep, e.name}, alloc)
		if ferr != nil {
			continue
		}
		if !follow_file_acceptable(o, full, alloc) {
			delete(full, alloc)
			continue
		}
		if _, aerr := append(out, full); aerr != nil {
			delete(full, alloc)
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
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
					if cp, cerr := strings.clone(t.raw, alloc); cerr == nil {
						if _, aerr := append(out, cp); aerr != nil {
							delete(cp, alloc)
						}
					}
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
						if cp, cerr := strings.clone(p, alloc); cerr == nil {
							if _, aerr := append(out, cp); aerr != nil {
								delete(cp, alloc)
							}
						}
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
		base_sort.ordered(out[:])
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

@(private = "file", optimization_mode = "favor_size")
follow_tracked_read_and_eval :: proc(
	ft: ^Follow_Tracked,
	chunk: []u8,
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
	read_buf := chunk[:ft.fs.max_chunk] if (ft.fs.max_chunk > 0 && ft.fs.max_chunk < len(chunk)) else chunk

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
		got, eof, st := follow_try_read_chunk(&ft.fs, &ft.buf, read_buf, osink)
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

@(private = "file", optimization_mode = "favor_size")
follow_mark_retired_seen :: proc "contextless" (retired: []Follow_Retired_Inode, id: Follow_File_Id) -> bool {
	if !id.valid {
		return false
	}
	for &x in retired {
		if x.id.valid && x.id.dev == id.dev && x.id.ino == id.ino {
			x.seen = true
			return true
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
follow_id_in_retired :: proc "contextless" (retired: []Follow_Retired_Inode, id: Follow_File_Id) -> bool {
	if !id.valid {
		return false
	}
	for x in retired {
		if x.id.valid && x.id.dev == id.dev && x.id.ino == id.ino {
			return true
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
follow_id_in_tracked :: proc "contextless" (tracked: []^Follow_Tracked, id: Follow_File_Id) -> bool {
	if !id.valid {
		return false
	}
	for ft in tracked {
		if ft.fs.id.valid && ft.fs.id.dev == id.dev && ft.fs.id.ino == id.ino {
			return true
		}
	}
	return false
}

// Multi-source entry point for `stury --follow` when following directories, globs, or multiple files.
@(private, optimization_mode = "favor_size")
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

	targets, terr := make([dynamic]Follow_Watch_Target, 0, len(o.files), alloc)
	if terr != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, "", nil, engine.spec_of_id(.Json), stderr_w, alloc)
	}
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
			if bdir == "" && rpat == "" {
				return handle_shared_result(o, sh, {err = .No_Memory}, p, nil, engine.spec_of_id(.Json), stderr_w, alloc)
			}
			if !os.is_dir(bdir) {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: Could not open directory %s: No such file or directory\n", bdir)
				}
				delete(bdir, alloc)
				delete(rpat, alloc)
				return EXIT_USAGE
			}
			if _, aerr := append(&targets, Follow_Watch_Target{kind = .Glob_Pattern, raw = p, base_dir = bdir, rel_pat = rpat, recursive = rec}); aerr != nil {
				delete(bdir, alloc)
				delete(rpat, alloc)
				return handle_shared_result(o, sh, {err = .No_Memory}, p, nil, engine.spec_of_id(.Json), stderr_w, alloc)
			}
			has_dynamic_watch = true
		} else if os.is_dir(p) {
			if _, aerr := append(&targets, Follow_Watch_Target{kind = .Directory, raw = p}); aerr != nil {
				return handle_shared_result(o, sh, {err = .No_Memory}, p, nil, engine.spec_of_id(.Json), stderr_w, alloc)
			}
			has_dynamic_watch = true
		} else {
			if _, aerr := append(&targets, Follow_Watch_Target{kind = .Literal_File, raw = p}); aerr != nil {
				return handle_shared_result(o, sh, {err = .No_Memory}, p, nil, engine.spec_of_id(.Json), stderr_w, alloc)
			}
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
		return follow_finish_query(o, sh, worker, osink, qw, EXIT_OK, 0, stderr_w, alloc)
	}

	chunk, ch_err := make([]u8, 65536, alloc)
	if ch_err != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, "", nil, engine.spec_of_id(.Json), stderr_w, alloc)
	}
	defer delete(chunk, alloc)

	buf_alloc := sh.budget_alloc if o.budget.memory > 0 else alloc
	dsv_comb: [dynamic]u8
	dsv_comb.allocator = buf_alloc
	defer delete(dsv_comb)

	tracked, tr_err := make([dynamic]^Follow_Tracked, 0, len(targets), alloc)
	if tr_err != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, "", nil, engine.spec_of_id(.Json), stderr_w, alloc)
	}
	defer {
		for ft in tracked {
			follow_tracked_destroy(ft, alloc)
		}
		delete(tracked)
	}

	matched, m_err := make([dynamic]string, 0, len(targets), alloc)
	if m_err != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, "", nil, engine.spec_of_id(.Json), stderr_w, alloc)
	}
	defer {
		for p in matched {
			delete(p, alloc)
		}
		delete(matched)
	}

	matched_set, ms_err := make(map[string]bool, max(len(targets), 16), alloc)
	if ms_err != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, "", nil, engine.spec_of_id(.Json), stderr_w, alloc)
	}
	defer delete(matched_set)

	tracked_set, ts_err := make(map[string]bool, max(len(targets), 16), alloc)
	if ts_err != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, "", nil, engine.spec_of_id(.Json), stderr_w, alloc)
	}
	defer delete(tracked_set)

	retired_inodes, ri_err := make([dynamic]Follow_Retired_Inode, 0, 8, alloc)
	if ri_err != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, "", nil, engine.spec_of_id(.Json), stderr_w, alloc)
	}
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
		ft, open_stopped, open_oom, open_ok := follow_tracked_open(o, sh, t.raw, buf_alloc, stderr_w, true, alloc)
		if !open_ok {
			if open_oom {
				code = handle_shared_result(o, sh, {err = .No_Memory}, t.raw, nil, engine.spec_of_id(.Json), stderr_w, alloc)
			} else {
				code = EXIT_OK if open_stopped else EXIT_USAGE
			}
			quarantine_close(qw, stderr_w)
			return code
		}
		if _, aerr := append(&tracked, ft); aerr != nil {
			follow_tracked_destroy(ft, alloc)
			quarantine_close(qw, stderr_w)
			return handle_shared_result(o, sh, {err = .No_Memory}, t.raw, nil, engine.spec_of_id(.Json), stderr_w, alloc)
		}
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
					// Open and verify the replacement file BEFORE draining the old fd so a transient
					// open failure never leaves `ft.pieces.last = true` on an active tracked stream.
					if nf, nerr := open_input_path(ft.path, alloc); nerr == nil {
						is_dir, nreg := false, false
						if nfi, nserr := os.fstat(nf, alloc); nserr == nil {
							is_dir = nfi.type == .Directory
							nreg = nfi.type == .Regular
							os.file_info_delete(nfi, alloc)
						}
						if !is_dir {
							did_d, stp, scode := follow_tracked_read_and_eval(ft, chunk, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, true, stderr_w, alloc)
							_ = did_d
							if stp {
								os.close(nf)
								code = scode
								break main_loop
							}
							if !follow_id_in_retired(retired_inodes[:], ft.fs.id) {
								if _, aerr := append(&retired_inodes, Follow_Retired_Inode{id = ft.fs.id}); aerr != nil {
									os.close(nf)
									code = handle_shared_result(o, sh, {err = .No_Memory}, ft.path, nil, engine.spec_of_id(.Json) if o.raw_input else ft.sp, stderr_w, alloc)
									break main_loop
								}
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
		clear(&matched_set)
		for p in matched {
			matched_set[p] = true
		}

		clear(&tracked_set)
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
				new_path, cerr := strings.clone(renamed_to, alloc)
				if cerr != nil {
					code = handle_shared_result(o, sh, {err = .No_Memory}, ft.path, nil, engine.spec_of_id(.Json) if o.raw_input else ft.sp, stderr_w, alloc)
					break main_loop
				}
				delete_key(&tracked_set, ft.path)
				old_path := ft.path
				ft.path = new_path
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
				did_d, stp, scode := follow_tracked_read_and_eval(ft, chunk, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, false, stderr_w, alloc)
				_ = did_d
				if stp {
					code = scode
					break main_loop
				}
				i += 1
				continue
			}

			// File disappeared or no longer matches: drain remaining bytes and close cleanly.
			did_d, stp, scode := follow_tracked_read_and_eval(ft, chunk, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, true, stderr_w, alloc)
			_ = did_d
			if stp {
				code = scode
				break main_loop
			}
			follow_emit_notice(osink, stderr_w, "stury: %s: file removed\n", ft.path)
			if ft.fs.id.valid && !follow_id_in_retired(retired_inodes[:], ft.fs.id) {
				if _, aerr := append(&retired_inodes, Follow_Retired_Inode{id = ft.fs.id}); aerr != nil {
					code = handle_shared_result(o, sh, {err = .No_Memory}, ft.path, nil, engine.spec_of_id(.Json), stderr_w, alloc)
					delete_key(&tracked_set, ft.path)
					follow_tracked_destroy(ft, alloc)
					ordered_remove(&tracked, i)
					break main_loop
				}
			}
			delete_key(&tracked_set, ft.path)
			follow_tracked_destroy(ft, alloc)
			ordered_remove(&tracked, i)
			any_progress = true
		}

		// Discover and open newly appearing matching files from byte 0, and prune retired inodes
		// that no longer appear in the current `matched` scan (prevents leaks & inode-reuse skips).
		for &ri in retired_inodes {
			ri.seen = false
		}
		for p in matched {
			if p in tracked_set {
				continue
			}
			pid := follow_path_identity(p, alloc)
			if follow_id_in_tracked(tracked[:], pid) || follow_mark_retired_seen(retired_inodes[:], pid) {
				continue
			}
			ft, open_stopped, open_oom, open_ok := follow_tracked_open(o, sh, p, buf_alloc, stderr_w, false, alloc)
			if open_stopped {
				break main_loop
			}
			if open_oom {
				code = handle_shared_result(o, sh, {err = .No_Memory}, p, nil, engine.spec_of_id(.Json), stderr_w, alloc)
				break main_loop
			}
			if !open_ok {
				continue
			}
			if _, aerr := append(&tracked, ft); aerr != nil {
				err_sp := engine.spec_of_id(.Json) if o.raw_input else ft.sp
				follow_tracked_destroy(ft, alloc)
				code = handle_shared_result(o, sh, {err = .No_Memory}, p, nil, err_sp, stderr_w, alloc)
				break main_loop
			}
			tracked_set[ft.path] = true
			if !initial_scan {
				follow_emit_notice(osink, stderr_w, "stury: %s: following new file\n", ft.path)
			}
			any_progress = true
		}
		if len(retired_inodes) > 0 {
			w := 0
			for ri in retired_inodes {
				if ri.seen {
					retired_inodes[w] = ri
					w += 1
				}
			}
			resize(&retired_inodes, w)
		}
		initial_scan = false

		// 3. Read and evaluate available records across all active tracked files.
		for ft in tracked {
			if follow_is_stopped() {
				break main_loop
			}
			did_w, stp, scode := follow_tracked_read_and_eval(ft, chunk, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, false, stderr_w, alloc)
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
			_, stp, scode := follow_tracked_read_and_eval(ft, chunk, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, &last_active, true, stderr_w, alloc)
			if stp {
				code = scode
				break
			}
		}
	}

	return follow_finish_query(o, sh, worker, osink, qw, code, bad_cnt, stderr_w, alloc)
}
