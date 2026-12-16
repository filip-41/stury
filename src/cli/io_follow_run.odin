package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Shared per-file live-tail state (`Follow_Tracked`) and incremental raw/record processors used
// by both single-file (`run_follow_query`) and multi-source (`run_follow_multi`) `--follow`.

@(private)
Follow_Tracked :: struct {
	path:         string, // owned by alloc
	fs:           Follow_Source,
	sp:           engine.Spec,
	fe:           engine.Format_Entry,
	eff_fr:       engine.Framing,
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
	win_origin:   tape.Origin,
	file_rec_no:  i64,
	gen_idx:      int,
	vanish_ticks: int,
	eof_closed:   bool,
}

@(private, optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
follow_note_active_source :: proc(rc: ^Follow_Run_Ctx, cur_path: string) {
	if !rc.track_active || rc.last_active == cur_path {
		return
	}
	if rc.last_active != "" {
		follow_emit_notice(rc.osink, rc.stderr_w, "stury: %s: switched source\n", cur_path)
		delete(rc.last_active, rc.alloc)
		rc.last_active = ""
	}
	if cloned, cerr := strings.clone(cur_path, rc.alloc); cerr == nil {
		rc.last_active = cloned
	}
}

@(private, optimization_mode = "favor_size")
follow_oom :: proc(rc: ^Follow_Run_Ctx, disp := "", buf: []u8 = nil, sp: engine.Spec = nil, flush := false) -> int {
	if flush { _ = out_stream_flush(rc.osink) }
	return handle_shared_result(rc.o, rc.sh, {err = .No_Memory}, disp, buf, sp if sp != nil else engine.spec_of_id(.Json), rc.stderr_w, rc.alloc)
}

@(private, optimization_mode = "favor_size")
follow_effective_framing :: proc "contextless" (fe: engine.Format_Entry, fr: engine.Framing) -> engine.Framing {
	eff := promote_single_framing(fe, fr)
	return .Lines if (eff == .Single && fe.tabular) else eff
}

@(private, optimization_mode = "favor_size")
follow_check_truncated :: proc(fs: ^Follow_Source, osink: ^Out_Stream, stderr_w: io.Writer) -> bool {
	if size, serr := os.file_size(fs.file); serr == nil && size < fs.file_offset {
		follow_emit_notice(osink, stderr_w, "stury: %s: file truncated\n", fs.path)
		_, _ = os.seek(fs.file, 0, .Start)
		fs.file_offset = 0
		return true
	}
	return false
}

@(private, optimization_mode = "favor_size")
follow_report_io_error :: proc(rc: ^Follow_Run_Ctx, ft: ^Follow_Tracked) -> int {
	_ = out_stream_flush(rc.osink)
	if rc.stderr_w.procedure != nil {
		fmt.wprintf(rc.stderr_w, "stury: error: Could not read %s: %s\n", ft.path, format_os_error(ft.fs.err))
	}
	return EXIT_USAGE
}

@(private, optimization_mode = "favor_size")
follow_tracked_open :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	path: string,
	buf_alloc: runtime.Allocator,
	stderr_w: io.Writer,
	report_open_err: bool,
	alloc: runtime.Allocator,
	init_buf_cap := 4096,
) -> (ft: ^Follow_Tracked, stopped, oom, ok: bool) {
	fs, is_dir, ferr := follow_open_classified(path, alloc)
	if ferr != nil {
		if follow_is_stopped() { return nil, true, false, false }
		if report_open_err && stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not open %s: %s\n", path, format_os_error(ferr))
		}
		return nil, false, false, false
	}
	if is_dir {
		if report_open_err && stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: %s: Is a directory\n", path)
		}
		return nil, false, false, false
	}
	if o.budget.memory > 0 {
		fs.max_chunk = int(clamp(o.budget.memory / 4, 256, 65536))
	}

	ft_ptr, nerr := new(Follow_Tracked, alloc)
	if nerr != nil || ft_ptr == nil {
		follow_source_close(&fs)
		return nil, false, true, false
	}
	ft = ft_ptr
	cloned_path, cerr := strings.clone(path, alloc)
	if cerr != nil {
		follow_source_close(&fs)
		free(ft, alloc)
		return nil, false, true, false
	}
	ft.path = cloned_path
	fs.path = ft.path
	ft.fs = fs

	cap_bytes := 0 if o.budget.memory > 0 else init_buf_cap
	buf, berr := make([dynamic]u8, 0, cap_bytes, buf_alloc)
	if berr != nil {
		follow_tracked_destroy(ft, alloc)
		return nil, false, true, false
	}
	ft.buf = buf
	ft.dsv_hdr.allocator = buf_alloc
	ft.pieces = tape.Pieces{allocator = alloc}

	if o.raw_input {
		ft.sp = engine.spec_of_id(.Json)
	} else {
		sp, fr := detect_file_spec(o, ft.path, alloc)
		fe, _ := engine.entry_of_spec(sp)
		eff_fr := follow_effective_framing(fe, fr)
		tf, _ := engine.to_tape_framing(eff_fr)
		ro := read_opts_of(o, sp, nil)
		if o.budget.memory > 0 {
			ro.scratch = sh.budget_alloc
		}
		path_ok := tape.path_dups(fe.format, ro)
		need_rebuild := !path_ok || o.dups == .First || (needs_provenance(o) && !fe.binary && !(fe.tabular && sh.needs_overlay))
		ft.sp = sp
		ft.fe = fe
		ft.eff_fr = eff_fr
		ft.tf = tf
		ft.ro = ro
		ft.path_ok = path_ok
		ft.need_rebuild = need_rebuild
		if !need_rebuild {
			root_paths := [1][]tape.Step{{}}
			dem, derr := tape.demand_of(root_paths[:], nil, nil, sh.needs_overlay, alloc)
			if derr != nil {
				follow_tracked_destroy(ft, alloc)
				return nil, false, true, false
			}
			ft.dem = dem
			ft.dem_ready = true
		}
	}

	return ft, false, false, true
}

@(private, optimization_mode = "favor_size")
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
	ft.win_origin = {}
	ft.file_rec_no = 0
	ft.gen_idx += 1
}

@(private, optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
follow_eval_record_doc :: proc(
	rc: ^Follow_Run_Ctx,
	doc: ^tape.Document,
	raw: []u8,
	disp: string,
	sp: engine.Spec,
	rinfo: tape.Record,
	line_no: i64,
	gen_idx: int,
) -> (stop: bool, code: int) {
	meta, _ := follow_begin_record(rc, disp, raw, rinfo.lo, rinfo.hi, line_no, gen_idx)
	ee := stury.session_eval_doc(rc.worker, doc, meta, rc.emit)
	return follow_eval_outcome(rc, ee, disp, raw, sp)
}

@(private = "file", optimization_mode = "favor_size")
follow_origin_advance :: proc "contextless" (pos: tape.Origin, span: []u8) -> tape.Origin {
	p := pos
	for b in span {
		if b == '\n' {
			p.line += 1
			p.col = 0
		} else if b & 0xC0 != 0x80 {
			p.col += 1
		}
	}
	return p
}

@(private = "file", optimization_mode = "favor_size")
follow_report_bad :: proc(
	rc: ^Follow_Run_Ctx,
	disp: string, err: tape.Error, src, place_src: []u8, place_off: u64, raw: []u8,
	sp: engine.Spec, file_rec_no: i64, win_origin: tape.Origin,
) {
	report_stream_bad_record(
		rc.o, rc.osink, rc.qw, rc.stderr_w, disp, file_rec_no, err, raw, sp, rc.alloc,
		ignoring = true, seq_out = rc.o.seq, place_src = place_src, place_off = place_off,
		line_offset = i64(win_origin.line), col_offset = i64(win_origin.col), err_src = src, flush_inband = true,
	)
}

@(private, optimization_mode = "favor_size")
follow_tracked_process :: proc(ft: ^Follow_Tracked, rc: ^Follow_Run_Ctx, draining_final: bool) -> (did_emit, stop: bool, code: int) {
	if rc.o.raw_input {
		return follow_tracked_process_raw(ft, rc, draining_final)
	}
	return follow_tracked_process_records(ft, rc, draining_final)
}

@(private, optimization_mode = "favor_size")
follow_setup_explain_and_limit :: proc(
	rc: ^Follow_Run_Ctx, plan: ^query.Plan, pin: ^Plan_Pin_State,
	sp: engine.Spec, eff_fr: engine.Framing,
) -> (done: bool, code: int) {
	o := rc.o
	if o.explain || o.plan_out != "" || o.plan_file != "" {
		if o.raw_input {
			dec := engine.decide(plan, engine.spec_of_id(.Json), .Lines, {raw_input = true, dups = o.dups, where_mode = needs_provenance(o)})
			if o.explain { explain_decision(rc.stderr_w, plan, &dec, rc.alloc) }
			if pcode := plan_pin_apply(pin, &dec, rc.stderr_w, rc.alloc); pcode != EXIT_OK {
				return true, flush_and_teardown(rc.worker, rc.osink, rc.stderr_w, rc.alloc, pcode, false)
			}
		} else {
			if pcode := explain_and_pin_serial_records(o, plan, sp, eff_fr, false, pin, rc.stderr_w, rc.alloc); pcode != EXIT_OK {
				return true, flush_and_teardown(rc.worker, rc.osink, rc.stderr_w, rc.alloc, pcode, false)
			}
		}
	}
	if rc.sh.lang == .Sql && rc.worker.sql_run.stream_limit && rc.sh.sql_prog != nil && rc.sh.sql_prog.stmt != nil && rc.sh.sql_prog.stmt.has_limit && rc.sh.sql_prog.stmt.limit == 0 {
		rc.worker.sql_run.limit_reached = true
		return true, follow_finish_query(rc, EXIT_OK)
	}
	return false, EXIT_OK
}

@(private = "file", optimization_mode = "favor_size")
follow_tracked_process_raw :: proc(ft: ^Follow_Tracked, rc: ^Follow_Run_Ctx, draining_final: bool) -> (did_emit: bool, stop: bool, code: int) {
	for ft.raw_off < len(ft.buf) {
		rel := bytes.index_byte(ft.buf[ft.raw_off:], '\n')
		if rel < 0 && !draining_final {
			break
		}
		end := ft.raw_off + rel if rel >= 0 else len(ft.buf)
		line_end := end
		when ODIN_OS == .Windows {
			if rel >= 0 && line_end > ft.raw_off && ft.buf[line_end - 1] == '\r' {
				line_end -= 1
			}
		}
		ft.raw_line_no += 1
		follow_note_active_source(rc, ft.path)
		did_emit = true
		line_bytes := ft.buf[ft.raw_off:line_end]
		sv, st := make_sanitized_text_val(&rc.worker.h, line_bytes, rc.alloc)
		if st != .Ok { return did_emit, true, follow_oom(rc, ft.path, line_bytes, flush = true) }
		if stp, scode := follow_eval_value(rc, sv, ft.path, line_bytes, engine.spec_of_id(.Json), 0, 0, ft.raw_line_no, ft.gen_idx); stp {
			return did_emit, true, scode
		}
		ft.raw_off = end + 1 if rel >= 0 else len(ft.buf)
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

@(private = "file", optimization_mode = "favor_size")
follow_tracked_process_records :: proc(ft: ^Follow_Tracked, rc: ^Follow_Run_Ctx, draining_final: bool) -> (did_emit: bool, stop: bool, code: int) {
	o, alloc := rc.o, rc.alloc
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
			_ = out_stream_flush(rc.osink)
			_ = print_tape_error(rc.stderr_w, ft.path, rerr, ft.buf[:], ft.sp)
			return false, true, EXIT_RUNTIME
		}
		r.skip_bad = true
		ft.recs = r
	} else if ft.recs != nil && (len(ft.buf) > 0 || draining_final) {
		ft.pieces.from = ft.win_from
		ft.pieces.last = draining_final
		if werr := tape.records_window(ft.recs, ft.buf[:]); werr != nil {
			if draining_final {
				return false, false, EXIT_OK
			}
			_ = out_stream_flush(rc.osink)
			_ = print_tape_error(rc.stderr_w, ft.path, werr, ft.buf[:], ft.sp)
			return false, true, EXIT_RUNTIME
		}
	}

	if ft.recs == nil {
		return false, false, EXIT_OK
	}

	out_recs: [64]tape.Record
	docs: [64]tape.Document
	ans: [64]tape.Span_Answer
	cur_off := 0
	cur_pos := ft.win_origin
	pos_at :: proc "contextless" (buf: []u8, base: tape.Origin, cur_off: ^int, cur_pos: ^tape.Origin, target: int) -> tape.Origin {
		t := clamp(target, 0, len(buf))
		if t < cur_off^ {
			return follow_origin_advance(base, buf[:t])
		}
		if t > cur_off^ {
			cur_pos^ = follow_origin_advance(cur_pos^, buf[cur_off^:t])
			cur_off^ = t
		}
		return cur_pos^
	}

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
				return did_emit, true, follow_oom(rc, ft.path, ft.buf[:], ft.sp, flush = true)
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
				rc.bad_cnt += 1
				adj, _ := rebase_tape_err(rinfo.err, ft.win_from)
				follow_report_bad(rc, ft.path, adj, ft.buf[:], ft.buf[:], 0, raw, ft.sp, ft.file_rec_no, ft.win_origin)
				continue
			}
			origin_pos: tape.Origin
			if needs_provenance(o) && ft.need_rebuild && !ft.fe.binary {
				origin_pos = pos_at(ft.buf[:], ft.win_origin, &cur_off, &cur_pos, raw_lo)
			}
			rec_line := i64(ft.win_origin.line) + 1
			if raw_hi > 0 {
				clamped := min(raw_hi, len(ft.buf))
				end_pos := pos_at(ft.buf[:], ft.win_origin, &cur_off, &cur_pos, clamped)
				rec_line = max(i64(end_pos.line), 1) if (clamped > 0 && ft.buf[clamped - 1] == '\n') else i64(end_pos.line) + 1
			}
			follow_note_active_source(rc, ft.path)
			did_emit = true
			if ft.need_rebuild {
				handle_rebuild_err :: proc(
					rc: ^Follow_Run_Ctx, ft: ^Follow_Tracked, err: tape.Error,
					err_src, place_src: []u8, place_off: u64, raw: []u8, win_origin: tape.Origin,
				) -> (stop: bool, code: int) {
					#partial switch _ in err {
					case runtime.Allocator_Error:
						return true, follow_oom(rc, ft.path, ft.buf[:], ft.sp, flush = true)
					case tape.Exceeded:
						_ = out_stream_flush(rc.osink)
						_ = print_tape_error(rc.stderr_w, ft.path, err, err_src, ft.sp, ignoring = false, place_src = place_src, place_off = place_off, line_offset = i64(win_origin.line), col_offset = i64(win_origin.col))
						return true, EXIT_RUNTIME
					}
					rc.bad_cnt += 1
					follow_report_bad(rc, ft.path, err, err_src, place_src, place_off, raw, ft.sp, ft.file_rec_no, win_origin)
					return false, EXIT_OK
				}
				if ft.fe.tabular {
					doc, adj_err, in_row, comb_oom := build_dsv_row_doc(&rc.dsv_comb, ft.dsv_hdr[:], raw, ft.sp, ft.ro, alloc)
					if comb_oom {
						return did_emit, true, follow_oom(rc, ft.path, ft.buf[:], ft.sp, flush = true)
					}
					if adj_err != nil {
						stp: bool
						scode: int
						if in_row {
							stp, scode = handle_rebuild_err(rc, ft, adj_err, raw, ft.buf[:], u64(raw_lo), raw, ft.win_origin)
						} else {
							stp, scode = handle_rebuild_err(rc, ft, adj_err, ft.dsv_hdr[:], ft.dsv_hdr[:], 0, raw, {})
						}
						if stp { return did_emit, true, scode }
						continue
					}
					if needs_provenance(o) {
						hdr_lines := u64(count_newlines(ft.dsv_hdr[:]))
						hdr_len := u64(len(ft.dsv_hdr))
						orig_byte := rinfo.lo - hdr_len if rinfo.lo >= hdr_len else 0
						orig_line := origin_pos.line - hdr_lines if origin_pos.line >= hdr_lines else 0
						orig_col := origin_pos.col if hdr_len == 0 else 0
						set_doc_origin(&doc, {byte = orig_byte, line = orig_line, col = orig_col})
					}
					dv, ds := query.document_value(&rc.worker.h, doc, owned = true)
					if ds != .Ok {
						tape.destroy_document(&doc)
						return did_emit, true, follow_oom(rc, ft.path, ft.buf[:], ft.sp, flush = true)
					}
					row_val, has_row := take_first_row(&rc.worker.h, dv)
					if !has_row {
						continue
					}
					if stp, scode := follow_eval_value(rc, row_val, ft.path, raw, ft.sp, rinfo.lo, rinfo.hi, rec_line, ft.gen_idx); stp {
						return did_emit, true, scode
					}
					continue
				}

				doc, berr2 := engine.build(raw, ft.sp, ft.ro, alloc)
				if berr2 != nil {
					if stp, scode := handle_rebuild_err(rc, ft, berr2, raw, ft.buf[:], u64(raw_lo), raw, ft.win_origin); stp {
						return did_emit, true, scode
					}
					continue
				}
				if needs_provenance(o) && !ft.fe.binary {
					set_doc_origin(&doc, {byte = rinfo.lo, line = origin_pos.line, col = origin_pos.col})
				}
				stp, scode := follow_eval_record_doc(rc, &doc, raw, ft.path, ft.sp, rinfo, rec_line, ft.gen_idx)
				tape.destroy_document(&doc)
				if stp {
					return did_emit, true, scode
				}
			} else {
				doc := docs[i]
				doc.partial = nil
				if stp, scode := follow_eval_record_doc(rc, &doc, raw, ft.path, ft.sp, rinfo, rec_line, ft.gen_idx); stp {
					return did_emit, true, scode
				}
			}
		}
		if n < len(out_recs) {
			break
		}
	}

	if ft.recs.err != nil {
		_ = out_stream_flush(rc.osink)
		adj, _ := rebase_tape_err(ft.recs.err, ft.win_from)
		_ = print_tape_error(rc.stderr_w, ft.path, adj, ft.buf[:], ft.sp, ignoring = false, place_src = ft.buf[:], place_off = 0, line_offset = i64(ft.win_origin.line), col_offset = i64(ft.win_origin.col))
		return did_emit, true, EXIT_RUNTIME
	}

	// Discard already-processed prefix bytes before `pieces.keep` while keeping line/col tracking exact.
	if !draining_final && ft.pieces.keep > ft.win_from {
		drop := int(min(ft.pieces.keep - ft.win_from, u64(len(ft.buf))))
		if drop > 0 {
			ft.win_origin = pos_at(ft.buf[:], ft.win_origin, &cur_off, &cur_pos, drop)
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

@(private, optimization_mode = "favor_size")
follow_finish_query :: proc(rc: ^Follow_Run_Ctx, code: int) -> int {
	print_bad_records_skipped(rc.osink, rc.stderr_w, u64(rc.bad_cnt))
	flush_ok := code == EXIT_OK && rc.bad_cnt == 0 && (rc.qw == nil || !rc.qw.write_failed)
	fcode := flush_and_teardown(rc.worker, rc.osink, rc.stderr_w, rc.alloc, code, flush_ok)
	quarantine_close(rc.qw, rc.stderr_w)
	if rc.qw != nil && rc.qw.write_failed {
		return EXIT_USAGE
	}
	if fcode != EXIT_OK {
		return fcode
	}
	if rc.bad_cnt > 0 {
		return EXIT_RUNTIME
	}
	return finalize_shared_status(rc.o, rc.sh, rc.osink, rc.stderr_w)
}

// Entry point for `stury --follow`: installs stop signals, opens the followed path, and streams records live.
@(private, optimization_mode = "favor_size")
run_follow_query :: proc(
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
	if sh.lang == .Sql && sh.sql_prog != nil && sh.sql_prog.exec_mode == .Pipeline && !worker.sql_run.stream_limit {
		if stderr_w.procedure != nil {
			fmt.wprintln(stderr_w, "stury: error: --follow cannot be combined with blocking SQL clauses (GROUP BY, ORDER BY, DISTINCT, CTE, or RIGHT/FULL JOIN)")
		}
		return EXIT_USAGE
	}
	if !ensure_tab_writer(o, cfg, worker, alloc) {
		return EXIT_RUNTIME
	}
	if sh.lang == .Sql {
		worker.sql_framed = true
		worker.sql_reset_on_taint = false
	}
	defer if sh.lang == .Sql {
		worker.sql_framed = false
	}
	sig_state := follow_install_stop_signals()
	defer {
		follow_restore_stop_signals(&sig_state)
		follow_reset_stop()
	}

	wex := cw_extra(worker)
	wex.has_pipe_line = true
	defer wex.has_pipe_line = false

	buf_alloc := sh.budget_alloc if o.budget.memory > 0 else alloc
	rc := Follow_Run_Ctx{
		o        = o,
		sh       = sh,
		worker   = worker,
		osink    = osink,
		emit     = emit,
		qw       = qw,
		stderr_w = stderr_w,
		alloc    = alloc,
	}
	rc.dsv_comb.allocator = buf_alloc
	defer delete(rc.dsv_comb)

	use_multi := len(o.files) > 1 || len(o.globs) > 0
	if !use_multi && len(o.files) == 1 {
		p0 := o.files[0]
		use_multi = follow_is_glob_pattern(p0) || os.is_dir(p0)
	}
	if use_multi {
		return run_follow_multi(&rc, plan, pin)
	}

	path := o.files[0]
	ft, open_stopped, open_oom, open_ok := follow_tracked_open(o, sh, path, buf_alloc, stderr_w, true, alloc, init_buf_cap = 65536)
	if !open_ok {
		if open_oom {
			return follow_oom(&rc, path)
		}
		return EXIT_OK if open_stopped else EXIT_USAGE
	}
	defer follow_tracked_destroy(ft, alloc)

	if done, dcode := follow_setup_explain_and_limit(&rc, plan, pin, ft.sp, ft.eff_fr); done {
		return dcode
	}

	chunk, cerr := make([]u8, 65536, alloc)
	if cerr != nil {
		return follow_oom(&rc, path, nil, ft.sp)
	}
	defer delete(chunk, alloc)

	code := EXIT_OK

	main_loop: for {
		status, fcode := follow_source_fill(&ft.fs, &ft.buf, chunk, worker, osink, stderr_w, alloc)
		if fcode != EXIT_OK {
			code = fcode
			break main_loop
		}
		switch status {
		case .Got_Bytes:
			_, stp, scode := follow_tracked_process(ft, &rc, false)
			if stp {
				code = scode
				break main_loop
			}
			if !o.raw_input && ft.recs != nil && !ft.pieces.more {
				break main_loop
			}
		case .Truncated:
			follow_tracked_reset_stream(ft, alloc)
		case .Rotated, .Stopped:
			_, stp, scode := follow_tracked_process(ft, &rc, true)
			if stp {
				code = scode
				break main_loop
			}
			if status == .Stopped {
				break main_loop
			}
			follow_tracked_reset_stream(ft, alloc)
			follow_emit_notice(osink, stderr_w, "stury: %s: file replaced\n", ft.path)
		case .Out_Of_Memory:
			code = follow_oom(&rc, ft.path, ft.buf[:], ft.sp, flush = true)
			break main_loop
		case .Io_Error:
			code = follow_report_io_error(&rc, ft)
			break main_loop
		}
	}

	return follow_finish_query(&rc, code)
}
