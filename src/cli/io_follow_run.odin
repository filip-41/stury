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
	win_pos:      Follow_Pos,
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

@(private, optimization_mode = "favor_size")
follow_note_active_source :: proc(
	last_active: ^string,
	cur_path: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) {
	if last_active == nil || last_active^ == cur_path {
		return
	}
	if last_active^ != "" {
		follow_emit_notice(osink, stderr_w, "stury: %s: switched source\n", cur_path)
		delete(last_active^, alloc)
		last_active^ = ""
	}
	if cloned, cerr := strings.clone(cur_path, alloc); cerr == nil {
		last_active^ = cloned
	}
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
	err_w := stderr_w if report_open_err else io.Writer{}
	fs, open_stopped, open_ok := follow_source_open(path, err_w, alloc)
	if !open_ok {
		return nil, open_stopped, false, false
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
	ft.win_pos = {}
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

@(private, optimization_mode = "favor_size")
follow_eval_record_doc :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	doc: ^tape.Document,
	raw: []u8,
	disp: string,
	sp: engine.Spec,
	rinfo: tape.Record,
	line_no: i64,
	gen_idx: int,
	total_rec_idx: ^u64,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (stop: bool, code: int) {
	rec_i := total_rec_idx^
	total_rec_idx^ += 1
	meta := engine.Record_Meta{file_index = gen_idx, file_path = disp, lo = rinfo.lo, hi = rinfo.hi, record_index = rec_i, raw_bytes = raw}
	ex := cw_extra(worker)
	ex.file_name, ex.hook_ctx.file_path, ex.hook_ctx.line_number = disp, disp, line_no
	ee := stury.session_eval_doc(worker, doc, meta, emit)
	return follow_eval_outcome(o, sh, worker, osink, ee, disp, raw, sp, stderr_w, alloc)
}

@(private, optimization_mode = "favor_size")
follow_report_bad :: proc(
	o: ^Options,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	disp: string,
	err: tape.Error,
	src: []u8,
	place_src: []u8,
	place_off: u64,
	raw: []u8,
	sp: engine.Spec,
	file_rec_no: i64,
	win_pos: Follow_Pos,
	alloc: runtime.Allocator,
) {
	_ = out_stream_flush(osink)
	_ = print_tape_error(stderr_w, disp, err, src, sp, ignoring = true, place_src = place_src, place_off = place_off, line_offset = i64(win_pos.line), col_offset = i64(win_pos.col))
	if qw != nil && qw.active {
		_ = quarantine_write_bad(qw, file_rec_no, disp, err, raw, sp, alloc, place_src = place_src, place_off = place_off, line_offset = i64(win_pos.line), col_offset = i64(win_pos.col))
	}
	if inband_stream_errors(o) {
		_ = stream_error_write_bad(osink, file_rec_no, disp, err, raw, sp, alloc, redact = len(o.redact_paths) > 0, seq = o.seq, place_src = place_src, place_off = place_off, line_offset = i64(win_pos.line), col_offset = i64(win_pos.col))
		_ = out_stream_flush(osink)
	}
}

@(private, optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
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

	// Discard already-processed prefix bytes before `pieces.keep` while keeping line/col tracking exact.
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

@(private, optimization_mode = "favor_size")
follow_finish_query :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	qw: ^Quarantine_Writer,
	code: int,
	bad_cnt: u64,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if bad_cnt > 0 && stderr_w.procedure != nil {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", bad_cnt, "" if bad_cnt == 1 else "s")
	}
	flush_ok := code == EXIT_OK && bad_cnt == 0 && (qw == nil || !qw.write_failed)
	fcode := flush_and_teardown(worker, osink, stderr_w, alloc, code, flush_ok)
	quarantine_close(qw, stderr_w)
	if qw != nil && qw.write_failed {
		return EXIT_USAGE
	}
	if fcode != EXIT_OK {
		return fcode
	}
	if bad_cnt > 0 {
		return EXIT_RUNTIME
	}
	return finalize_shared_status(o, sh, osink, stderr_w)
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
	if !ensure_tab_writer(o, cfg, worker, osink, alloc) {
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

	use_multi := len(o.files) > 1 || len(o.globs) > 0
	if !use_multi && len(o.files) == 1 {
		p0 := o.files[0]
		use_multi = follow_is_glob_pattern(p0) || os.is_dir(p0)
	}
	if use_multi {
		return run_follow_multi(o, cfg, plan, sh, worker, osink, emit, qw, pin, stderr_w, alloc)
	}

	path := o.files[0]
	buf_alloc := sh.budget_alloc if o.budget.memory > 0 else alloc
	ft, open_stopped, open_oom, open_ok := follow_tracked_open(o, sh, path, buf_alloc, stderr_w, true, alloc, init_buf_cap = 65536)
	if !open_ok {
		if open_oom {
			sp := engine.spec_of_id(.Json)
			if !o.raw_input { sp, _ = detect_file_spec(o, path, alloc) }
			return handle_shared_result(o, sh, {err = .No_Memory}, path, nil, sp, stderr_w, alloc)
		}
		return EXIT_OK if open_stopped else EXIT_USAGE
	}
	defer follow_tracked_destroy(ft, alloc)

	wex := cw_extra(worker)
	wex.has_pipe_line = true
	defer wex.has_pipe_line = false

	if o.raw_input {
		if o.explain || o.plan_out != "" || o.plan_file != "" {
			dec := engine.decide(plan, engine.spec_of_id(.Json), .Lines, {raw_input = true, dups = o.dups, where_mode = needs_provenance(o)})
			if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
			if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK {
				return flush_and_teardown(worker, osink, stderr_w, alloc, pcode, false)
			}
		}
	} else {
		if pcode := explain_and_pin_serial_records(o, plan, ft.sp, ft.eff_fr, false, pin, stderr_w, alloc); pcode != EXIT_OK {
			return flush_and_teardown(worker, osink, stderr_w, alloc, pcode, false)
		}
	}

	if sh.lang == .Sql && worker.sql_run.stream_limit && sh.sql_prog != nil && sh.sql_prog.stmt != nil && sh.sql_prog.stmt.has_limit && sh.sql_prog.stmt.limit == 0 {
		worker.sql_run.limit_reached = true
		return follow_finish_query(o, sh, worker, osink, qw, EXIT_OK, 0, stderr_w, alloc)
	}

	chunk, cerr := make([]u8, 65536, alloc)
	if cerr != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, path, nil, engine.spec_of_id(.Json) if o.raw_input else ft.sp, stderr_w, alloc)
	}
	defer delete(chunk, alloc)

	dsv_comb: [dynamic]u8
	dsv_comb.allocator = buf_alloc
	defer delete(dsv_comb)

	total_rec_idx := u64(0)
	bad_cnt := u64(0)
	code := EXIT_OK

	main_loop: for {
		status, fcode := follow_source_fill(&ft.fs, &ft.buf, chunk, worker, osink, stderr_w, alloc)
		if fcode != EXIT_OK {
			code = fcode
			break main_loop
		}
		switch status {
		case .Got_Bytes:
			stp, scode := false, EXIT_OK
			if o.raw_input {
				_, stp, scode = follow_tracked_process_raw(ft, o, sh, worker, osink, emit, &total_rec_idx, nil, false, stderr_w, alloc)
			} else {
				_, stp, scode = follow_tracked_process_records(ft, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, nil, false, stderr_w, alloc)
			}
			if stp {
				code = scode
				break main_loop
			}
			if !o.raw_input && ft.recs != nil && !ft.pieces.more {
				break main_loop
			}
		case .Truncated, .Rotated:
			follow_tracked_reset_stream(ft, alloc)
		case .Stopped:
			if o.raw_input {
				if ft.raw_off < len(ft.buf) {
					_, stp, scode := follow_tracked_process_raw(ft, o, sh, worker, osink, emit, &total_rec_idx, nil, true, stderr_w, alloc)
					if stp { code = scode }
				}
			} else if ft.recs != nil && len(ft.buf) > 0 {
				_, stp, scode := follow_tracked_process_records(ft, o, sh, worker, osink, emit, qw, &dsv_comb, &total_rec_idx, &bad_cnt, nil, true, stderr_w, alloc)
				if stp { code = scode }
			}
			break main_loop
		case .Out_Of_Memory:
			_ = out_stream_flush(osink)
			code = handle_shared_result(o, sh, {err = .No_Memory}, ft.path, ft.buf[:], engine.spec_of_id(.Json) if o.raw_input else ft.sp, stderr_w, alloc)
			break main_loop
		case .Io_Error:
			_ = out_stream_flush(osink)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", ft.path, format_os_error(ft.fs.err))
			}
			code = EXIT_USAGE
			break main_loop
		}
	}

	return follow_finish_query(o, sh, worker, osink, qw, code, bad_cnt, stderr_w, alloc)
}
