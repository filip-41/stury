package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

@(private)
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

@(private)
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

// Entry point for `stury --follow`: installs stop signals, opens the followed path, and streams records live.
@(private)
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
	fs, open_stopped, open_ok := follow_source_open(path, stderr_w, alloc)
	if !open_ok {
		return EXIT_OK if open_stopped else EXIT_USAGE
	}
	defer follow_source_close(&fs)
	if o.budget.memory > 0 {
		fs.max_chunk = int(clamp(o.budget.memory / 4, 256, 65536))
	}

	wex := cw_extra(worker)
	wex.has_pipe_line = true
	defer wex.has_pipe_line = false

	if o.raw_input {
		code := run_follow_raw(o, plan, sh, worker, osink, emit, pin, &fs, stderr_w, alloc)
		code = flush_and_teardown(worker, osink, stderr_w, alloc, code, code == EXIT_OK || (o.exit_status && code == EXIT_FALSY))
		quarantine_close(qw, stderr_w)
		return EXIT_USAGE if (qw != nil && qw.write_failed) else code
	}

	sp, fr := detect_file_spec(o, path, alloc)
	fe, _ := engine.entry_of_spec(sp)
	eff_fr := promote_single_framing(fe, fr)
	if eff_fr == .Single && fe.tabular {
		eff_fr = .Lines
	}
	tf, _ := engine.to_tape_framing(eff_fr)

	if pcode := explain_and_pin_serial_records(o, plan, sp, eff_fr, false, pin, stderr_w, alloc); pcode != EXIT_OK {
		return flush_and_teardown(worker, osink, stderr_w, alloc, pcode, false)
	}
	if sh.lang == .Sql && worker.sql_run.stream_limit && sh.sql_prog != nil && sh.sql_prog.stmt != nil && sh.sql_prog.stmt.has_limit && sh.sql_prog.stmt.limit == 0 {
		worker.sql_run.limit_reached = true
		code := flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_OK, true)
		quarantine_close(qw, stderr_w)
		if qw != nil && qw.write_failed { return EXIT_USAGE }
		if code != EXIT_OK { return code }
		return finalize_shared_status(o, sh, osink, stderr_w)
	}

	ro := read_opts_of(o, sp, nil)
	if o.budget.memory > 0 {
		ro.scratch = sh.budget_alloc
	}
	path_ok := tape.path_dups(fe.format, ro)
	need_rebuild := !path_ok || o.dups == .First || (needs_provenance(o) && !fe.binary && !(fe.tabular && sh.needs_overlay))

	root_paths := [1][]tape.Step{{}}
	dem: tape.Demand
	dem_ready := false
	if !need_rebuild {
		derr: runtime.Allocator_Error
		dem, derr = tape.demand_of(root_paths[:], nil, nil, sh.needs_overlay, alloc)
		if derr != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return EXIT_RUNTIME
		}
		dem_ready = true
	}
	defer if dem_ready { tape.destroy_demand(&dem) }

	buf_alloc := sh.budget_alloc if o.budget.memory > 0 else alloc
	init_cap := 0 if o.budget.memory > 0 else 65536
	buf, berr := make([dynamic]u8, 0, init_cap, buf_alloc)
	if berr != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, path, nil, sp, stderr_w, alloc)
	}
	defer delete(buf)

	dsv_hdr: [dynamic]u8
	dsv_hdr.allocator = buf_alloc
	defer delete(dsv_hdr)
	dsv_comb: [dynamic]u8
	dsv_comb.allocator = buf_alloc
	defer delete(dsv_comb)

	pieces := tape.Pieces{allocator = alloc}
	recs: ^tape.Records
	defer {
		if recs != nil { tape.destroy_records(recs) }
		tape.destroy(&pieces)
	}

	win_from := u64(0)
	win_pos := Follow_Pos{}
	file_rec_no := i64(0)
	gen_idx := 0
	total_rec_idx := u64(0)
	bad_cnt := u64(0)
	draining_stop := false
	code := EXIT_OK

	out_recs: [64]tape.Record
	docs: [64]tape.Document
	ans: [64]tape.Span_Answer

	reset_stream :: proc(recs: ^^tape.Records, pieces: ^tape.Pieces, buf, dsv_hdr: ^[dynamic]u8, win_from: ^u64, win_pos: ^Follow_Pos, file_rec_no: ^i64, gen_idx: ^int, alloc: runtime.Allocator) {
		if recs^ != nil {
			tape.destroy_records(recs^)
			recs^ = nil
		}
		tape.destroy(pieces)
		pieces^ = {allocator = alloc}
		clear(buf)
		clear(dsv_hdr)
		win_from^ = 0
		win_pos^ = {}
		file_rec_no^ = 0
		gen_idx^ += 1
	}

	main_loop: for {
		if recs == nil && len(buf) > 0 {
			open_ro := ro
			open_ro.pieces = &pieces
			if !path_ok {
				open_ro.dups = .Last
			}
			pieces.from = 0
			pieces.last = draining_stop
			r, rerr := engine.records_open(buf[:], sp, tf, open_ro, nil, alloc)
			if rerr != nil {
				_ = out_stream_flush(osink)
				_ = print_tape_error(stderr_w, path, rerr, buf[:], sp)
				code = EXIT_RUNTIME
				break main_loop
			}
			r.skip_bad = true
			recs = r
			if need_rebuild && fe.tabular && len(dsv_hdr) == 0 && !o.dsv_in.no_header && recs.at != .Start && recs.pos <= u64(len(buf)) {
				if _, aerr := append(&dsv_hdr, ..buf[:recs.pos]); aerr != nil {
					_ = out_stream_flush(osink)
					code = handle_shared_result(o, sh, {err = .No_Memory}, path, buf[:], sp, stderr_w, alloc)
					break main_loop
				}
			}
		}

		if recs != nil {
			for {
				n: int
				if need_rebuild {
					n = tape.records_find(recs, nil, out_recs[:], ans[:], {}, alloc)
				} else {
					n = tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, alloc)
				}
				if need_rebuild && fe.tabular && len(dsv_hdr) == 0 && !o.dsv_in.no_header && win_from == 0 {
					aerr: runtime.Allocator_Error
					if n > 0 && out_recs[0].lo <= u64(len(buf)) {
						_, aerr = append(&dsv_hdr, ..buf[:out_recs[0].lo])
					} else if recs.at != .Start && recs.pos <= u64(len(buf)) {
						_, aerr = append(&dsv_hdr, ..buf[:recs.pos])
					}
					if aerr != nil {
						_ = out_stream_flush(osink)
						code = handle_shared_result(o, sh, {err = .No_Memory}, path, buf[:], sp, stderr_w, alloc)
						break main_loop
					}
				}
				if n == 0 {
					break
				}
				for i in 0 ..< n {
					rinfo := out_recs[i]
					file_rec_no += 1
					raw_lo := int(min(rinfo.lo - win_from, u64(len(buf)))) if rinfo.lo >= win_from else 0
					raw_hi := int(min(rinfo.hi - win_from, u64(len(buf)))) if rinfo.hi >= win_from else raw_lo
					raw := buf[raw_lo:max(raw_lo, raw_hi)]
					if rinfo.err != nil {
						bad_cnt += 1
						adj := adjust_window_err(rinfo.err, win_from)
						follow_report_bad(o, qw, osink, stderr_w, path, adj, buf[:], buf[:], 0, raw, sp, file_rec_no, win_pos, alloc)
						continue
					}
					rec_line := follow_record_line(win_pos, buf[:], raw_hi)
					if need_rebuild {
						if fe.tabular {
							clear(&dsv_comb)
							_, aerr1 := append(&dsv_comb, ..dsv_hdr[:])
							_, aerr2 := append(&dsv_comb, ..raw)
							if aerr1 != nil || aerr2 != nil {
								_ = out_stream_flush(osink)
								code = handle_shared_result(o, sh, {err = .No_Memory}, path, buf[:], sp, stderr_w, alloc)
								break main_loop
							}
							doc, dberr := engine.build(dsv_comb[:], sp, ro, alloc)
							if dberr != nil {
								bad_cnt += 1
								adj_err, in_row := adjust_dsv_hdr_err(dberr, u64(len(dsv_hdr)))
								if in_row {
									follow_report_bad(o, qw, osink, stderr_w, path, adj_err, raw, buf[:], u64(raw_lo), raw, sp, file_rec_no, win_pos, alloc)
								} else {
									follow_report_bad(o, qw, osink, stderr_w, path, adj_err, dsv_hdr[:], dsv_hdr[:], 0, raw, sp, file_rec_no, {}, alloc)
								}
								continue
							}
							if needs_provenance(o) {
								origin_pos := follow_pos_advance(win_pos, buf[:raw_lo])
								hdr_lines := u64(count_newlines(dsv_hdr[:]))
								hdr_len := u64(len(dsv_hdr))
								orig_byte := rinfo.lo - hdr_len if rinfo.lo >= hdr_len else 0
								orig_line := origin_pos.line - hdr_lines if origin_pos.line >= hdr_lines else 0
								orig_col := origin_pos.col if hdr_len == 0 else 0
								set_doc_origin(&doc, {byte = orig_byte, line = orig_line, col = orig_col})
							}
							dv, ds := query.document_value(&worker.h, doc, owned = true)
							if ds != .Ok {
								tape.destroy_document(&doc)
								code = EXIT_RUNTIME
								break main_loop
							}
							row_val, has_row := take_first_row(&worker.h, dv)
							if !has_row {
								continue
							}
							if stop, scode := follow_eval_value(o, sh, worker, osink, emit, row_val, path, raw, sp, rinfo.lo, rinfo.hi, rec_line, gen_idx, &total_rec_idx, stderr_w, alloc); stop {
								code = scode
								break main_loop
							}
							continue
						}

						doc, berr2 := engine.build(raw, sp, ro, alloc)
						if berr2 != nil {
							bad_cnt += 1
							follow_report_bad(o, qw, osink, stderr_w, path, berr2, raw, buf[:], u64(raw_lo), raw, sp, file_rec_no, win_pos, alloc)
							continue
						}
						if needs_provenance(o) && !fe.binary {
							origin_pos := follow_pos_advance(win_pos, buf[:raw_lo])
							set_doc_origin(&doc, {byte = rinfo.lo, line = origin_pos.line, col = origin_pos.col})
						}
						stop, scode := follow_eval_record_doc(o, sh, worker, osink, emit, &doc, raw, path, sp, rinfo, rec_line, gen_idx, &total_rec_idx, stderr_w, alloc)
						tape.destroy_document(&doc)
						if stop {
							code = scode
							break main_loop
						}
					} else {
						doc := docs[i]
						doc.partial = nil
						if stop, scode := follow_eval_record_doc(o, sh, worker, osink, emit, &doc, raw, path, sp, rinfo, rec_line, gen_idx, &total_rec_idx, stderr_w, alloc); stop {
							code = scode
							break main_loop
						}
					}
				}
				if n < len(out_recs) {
					break
				}
			}

			if recs.err != nil {
				_ = out_stream_flush(osink)
				adj := adjust_window_err(recs.err, win_from)
				_ = print_tape_error(stderr_w, path, adj, buf[:], sp, ignoring = false, place_src = buf[:], place_off = 0, line_offset = i64(win_pos.line), col_offset = i64(win_pos.col))
				code = EXIT_RUNTIME
				break main_loop
			}
			if !pieces.more || draining_stop {
				break main_loop
			}

			// Discard already-processed prefix bytes before `pieces.keep` while keeping line/col tracking exact.
			if pieces.keep > win_from {
				drop := int(min(pieces.keep - win_from, u64(len(buf))))
				if drop > 0 {
					win_pos = follow_pos_advance(win_pos, buf[:drop])
					rem := len(buf) - drop
					if rem > 0 {
						copy(buf[:rem], buf[drop:])
					}
					resize(&buf, rem)
					win_from += u64(drop)
				}
			}
		} else if draining_stop {
			break main_loop
		}

		status, fcode := follow_source_fill(&fs, &buf, worker, osink, stderr_w, alloc)
		if fcode != EXIT_OK {
			code = fcode
			break main_loop
		}
		switch status {
		case .Got_Bytes:
			if recs != nil {
				pieces.from = win_from
				pieces.last = false
				if werr := tape.records_window(recs, buf[:]); werr != nil {
					_ = out_stream_flush(osink)
					_ = print_tape_error(stderr_w, path, werr, buf[:], sp)
					code = EXIT_RUNTIME
					break main_loop
				}
			}
		case .Truncated, .Rotated:
			reset_stream(&recs, &pieces, &buf, &dsv_hdr, &win_from, &win_pos, &file_rec_no, &gen_idx, alloc)
		case .Stopped:
			if recs != nil && len(buf) > 0 {
				draining_stop = true
				pieces.from = win_from
				pieces.last = true
				if werr := tape.records_window(recs, buf[:]); werr != nil {
					break main_loop
				}
			} else {
				break main_loop
			}
		case .Out_Of_Memory:
			_ = out_stream_flush(osink)
			code = handle_shared_result(o, sh, {err = .No_Memory}, path, buf[:], sp, stderr_w, alloc)
			break main_loop
		case .Io_Error:
			_ = out_stream_flush(osink)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", path, format_os_error(fs.err))
			}
			code = EXIT_USAGE
			break main_loop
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
