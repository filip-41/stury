package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

@(private)
direct_tab_nl_emit :: proc(d: rawptr, b: []u8) -> bool {
	dt := (^Direct_Tab_Sink)(d)
	if dt.suppress_next_hdr { dt.suppress_next_hdr = false; return true }
	if len(b) > 0 && b[len(b) - 1] == '\n' {
		return out_stream_bytes(dt.osink, b)
	}
	return out_stream_bytes_nl(dt.osink, b)
}

@(private)
ensure_tab_writer :: proc(o: ^Options, cfg: ^Render_Config, w: ^Query_Worker, osink: ^Out_Stream, alloc: runtime.Allocator, force_no_header := false) -> bool {
	ex := cw_extra(w)
	if !cfg.to_tabular || ex.tw != nil { return true }
	sh := sh_of(w)
	balloc := sh.budget_alloc if (sh != nil && sh.budget_alloc.procedure != nil) else alloc
	dopts := o.dsv_out
	if force_no_header || ex.pipe_tab_headed { dopts.no_header = true }
	hdr: []string = ex.pipe_tab_header[:] if (ex.pipe_tab_headed && len(ex.pipe_tab_header) > 0) else nil
	stage, serr := new([dynamic]u8, balloc)
	if serr != nil || stage == nil { return false }
	stage.allocator = balloc
	tw, terr := new(engine.Dsv_Writer, balloc)
	if terr != nil || tw == nil {
		free(stage, balloc)
		return false
	}
	if engine.dsv_writer_start(tw, o.to_spec, {framing = .Lines, sort_keys = o.sort_keys, grow_header = o.grow_header || (.Ragged in o.dsv_tolerate), header = hdr, format = dopts}, dyn_bytes_writer(stage), balloc) != nil {
		free(tw, balloc)
		delete(stage^)
		free(stage, balloc)
		return false
	}
	ex.tw, ex.tw_alloc, ex.tw_stage = tw, balloc, stage
	return true
}

@(private)
drop_tab_writer :: proc(w: ^Query_Worker, fallback_alloc: runtime.Allocator) {
	if w == nil { return }
	ex := cw_extra(w)
	if ex == nil { return }
	ta := ex.tw_alloc if ex.tw_alloc.procedure != nil else fallback_alloc
	if ex.tw != nil {
		engine.dsv_writer_drop(ex.tw)
		free(ex.tw, ta)
		ex.tw = nil
	}
	if ex.tw_stage != nil {
		delete(ex.tw_stage^)
		free(ex.tw_stage, ta)
		ex.tw_stage = nil
	}
	ex.tw_alloc = {}
}

@(private)
ensure_render_writer :: proc(o: ^Options, cfg: ^Render_Config, w: ^Query_Worker, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	ex := cw_extra(w)
	if cfg.to_render == .None || ex.rtw != nil { return true }
	sh := sh_of(w)
	balloc := sh.budget_alloc if (sh != nil && sh.budget_alloc.procedure != nil) else alloc
	rtw, aerr := new(Render_Table_Writer, balloc)
	if aerr != nil || rtw == nil { return false }
	if !render_table_writer_start(rtw, cfg.to_render, o, out_stream_writer(osink), balloc) {
		free(rtw, balloc)
		return false
	}
	ex.rtw = rtw
	return true
}

@(private)
ensure_columnar_writer :: proc(o: ^Options, cfg: ^Render_Config, w: ^Query_Worker, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	ex := cw_extra(w)
	if !cfg.to_columnar || ex.cw != nil { return true }
	sh := sh_of(w)
	balloc := sh.budget_alloc if (sh != nil && sh.budget_alloc.procedure != nil) else alloc
	cw, aerr := new(Columnar_Writer, balloc)
	if aerr != nil || cw == nil { return false }
	if !columnar_writer_start(cw, cfg.to_spec, cfg.write_opts, int(o.budget.depth), out_stream_writer(osink), balloc) {
		free(cw, balloc)
		return false
	}
	if sh != nil && sh.out_schema != nil {
		cw.out_schema = sh.out_schema
		cw.out_opts = o
	}
	ex.cw = cw
	return true
}

@(private = "file")
report_writer_end_err :: proc(err: engine.Write_Error, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, preformatted := "", msg_alloc := runtime.Allocator{}, sh: ^Shared_Query_State = nil) -> int {
	if sh != nil && sync.atomic_load(&sh.budget_guard.exceeded) != 0 {
		if preformatted != "" { delete(preformatted, msg_alloc if msg_alloc.procedure != nil else alloc) }
		return print_tape_error(stderr_w, "", tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
	}
	if err == nil {
		if preformatted != "" { delete(preformatted, msg_alloc if msg_alloc.procedure != nil else alloc) }
		return EXIT_OK
	}
	if ioe, is_io := err.(io.Error); is_io {
		if preformatted != "" { delete(preformatted, msg_alloc if msg_alloc.procedure != nil else alloc) }
		osink.failed, osink.io_err = true, ioe
		if osink.output_exceeded { return report_out_stream_error(osink, stderr_w) }
		return report_stdout_error(stderr_w, ioe)
	}
	if _, is_a := err.(runtime.Allocator_Error); is_a && sh != nil && sh.o != nil && sh.o.budget.memory > 0 {
		if preformatted != "" { delete(preformatted, msg_alloc if msg_alloc.procedure != nil else alloc) }
		return print_tape_error(stderr_w, "", tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
	}
	if preformatted != "" {
		fmt.wprintf(stderr_w, "stury: error: %s\n", preformatted)
		delete(preformatted, msg_alloc if msg_alloc.procedure != nil else alloc)
		return EXIT_RUNTIME
	}
	msg := write_error_string(err, alloc)
	fmt.wprintf(stderr_w, "stury: error: %s\n", msg)
	delete(msg, alloc)
	return EXIT_RUNTIME
}

@(private)
finish_tab_writer :: proc(w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if w == nil { return EXIT_OK }
	ex := cw_extra(w)
	if ex == nil || ex.tw == nil { return EXIT_OK }
	sh := sh_of(w)
	ta := ex.tw_alloc if ex.tw_alloc.procedure != nil else alloc
	tw := ex.tw
	stage := ex.tw_stage
	ex.tw, ex.tw_alloc, ex.tw_stage = nil, {}, nil
	_, err := engine.dsv_writer_end(tw)
	free(tw, ta)
	defer if stage != nil {
		delete(stage^)
		free(stage, ta)
	}
	if err != nil || (sh != nil && sync.atomic_load(&sh.budget_guard.exceeded) != 0) {
		return report_writer_end_err(err, osink, stderr_w, alloc, sh = sh)
	}
	if stage != nil && len(stage^) > 0 {
		if !out_stream_bytes(osink, stage[:]) {
			return report_out_stream_error(osink, stderr_w)
		}
	}
	return EXIT_OK
}

@(private)
finish_query_writers :: proc(w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, flush_render := true, flush_columnar := true) -> int {
	ex := cw_extra(w)
	sh := sh_of(w)
	code := EXIT_OK
	if ex.tw != nil {
		code = finish_tab_writer(w, osink, stderr_w, alloc)
	}
	if ex.rtw != nil {
		ra := ex.rtw.allocator if ex.rtw.allocator.procedure != nil else alloc
		if flush_render {
			rerr, rmsg := render_table_writer_end(ex.rtw)
			rcode := report_writer_end_err(rerr, osink, stderr_w, alloc, rmsg, ra, sh = sh)
			if rcode != EXIT_OK && code == EXIT_OK { code = rcode }
		} else {
			render_table_writer_drop(ex.rtw)
		}
		free(ex.rtw, ra)
		ex.rtw = nil
	}
	if flush_columnar {
		flush_col := flush_render && (sh == nil || sync.atomic_load(&sh.had_any_err) == 0)
		if ex.cw == nil && flush_col && sh != nil && sh.cfg != nil && sh.cfg.to_columnar {
			if !ensure_columnar_writer(sh.o, sh.cfg, w, osink, alloc) {
				if sh != nil && sync.atomic_load(&sh.budget_guard.exceeded) != 0 {
					code = print_tape_error(stderr_w, "", tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
				} else if code == EXIT_OK {
					code = EXIT_RUNTIME
				}
			}
		}
		if ex.cw != nil {
			ca := ex.cw.allocator if ex.cw.allocator.procedure != nil else alloc
			if flush_col {
				cerr, cmsg, schema_fail := columnar_writer_end(ex.cw, stderr_w)
				if schema_fail {
					if sh != nil { rctx_set_abort_output(sh.rctx) }
					if code == EXIT_OK { code = EXIT_FALSY }
				} else {
					ccode := report_writer_end_err(cerr, osink, stderr_w, alloc, cmsg, ca, sh = sh)
					if ccode != EXIT_OK && code == EXIT_OK { code = ccode }
				}
			} else {
				columnar_writer_drop(ex.cw)
			}
			free(ex.cw, ca)
			ex.cw = nil
		}
	}
	return code
}

@(private)
flush_and_teardown :: proc(w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, base_code: int, flush_render: bool) -> int {
	code := base_code
	if tcode := finish_query_writers(w, osink, stderr_w, alloc, flush_render = flush_render); tcode != EXIT_OK && code == EXIT_OK {
		code = tcode
	}
	if osink.failed || !out_stream_flush(osink) {
		return report_out_stream_error(osink, stderr_w)
	}
	return code
}

// ---- Multi-file and pool helpers

@(private)
ensure_lazy_pool :: proc(base_runner: ^tape.Runner, lazy: ^host.Pool, has_lazy: ^bool, o: ^Options, input_bytes := i64(0)) -> ^tape.Runner {
	if base_runner != nil { return base_runner }
	if !has_lazy^ {
		if host.pool_init(lazy, auto_pool_workers(o.threads, input_bytes)) != nil { return nil }
		has_lazy^ = true
	}
	return &lazy.runner
}

@(private)
parallel_min_bytes_of :: #force_inline proc "contextless" (o: ^Options) -> int {
	base := min(engine.RECORDS_PARALLEL_FROM, engine.SPINE_PARALLEL_FROM)
	return max(base, 4 << 20) if (o.threads <= 0 && engine.SPINE_PARALLEL_FROM > 0) else base
}

@(private = "file")
total_regular_bytes_small :: proc(paths: []string, alloc: runtime.Allocator) -> bool {
	total := i64(0)
	for p in paths {
		if p == "-" { return false }
		fi, err := os.stat(p, alloc)
		if err != nil { return false }
		is_reg, sz := fi.type == .Regular, fi.size
		os.file_info_delete(fi, alloc)
		if !is_reg { return false }
		total += sz
		if total > MAX_FILES_PARALLEL_BYTES { return false }
	}
	return true
}

@(private = "file")
find_files_read_error :: proc(o: ^Options, plan: ^query.Plan, finputs: []engine.File_Input, ro: tape.Options, alloc: runtime.Allocator) -> int {
	nop_eval :: proc(_: rawptr, _: ^tape.Document, _: engine.Record_Meta, _: engine.Emitter) -> engine.Exec_Error { return .None }
	for fi, k in finputs {
		f_dec := engine.decide(plan, fi.spec, fi.framing, {where_mode = needs_provenance(o), dups = o.dups, file_count = 1, input_bytes = len(fi.src)})
		if sub := engine.execute(plan, &f_dec, fi.src, {eval = nop_eval, read = ro, direct_out = direct_out_of(o, o.to_spec), direct_csv_header = !o.dsv_out.no_header, allocator = alloc}); sub.err == .Read_Error {
			return k
		}
	}
	for fi, k in finputs {
		if _, framed := engine.to_tape_framing(fi.framing); framed {
			it, ok := rec_loop_open(fi.src, fi.spec, fi.framing, ro, false, fi.path, io.Writer{}, alloc)
			if !ok { return k }
			for rec, _, err in rec_loop_next(&it) {
				if err != nil { rec_loop_close(&it); return k }
				doc, berr := engine.build(rec, fi.spec, ro, alloc)
				if berr != nil { rec_loop_close(&it); return k }
				tape.destroy_document(&doc)
			}
			tail_err := it.tail_err
			rec_loop_close(&it)
			if tail_err != nil { return k }
		} else {
			doc, berr := engine.build(fi.src, fi.spec, ro, alloc)
			if berr != nil { return k }
			tape.destroy_document(&doc)
		}
	}
	return 0
}

@(private)
try_run_files_parallel :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan_ptr: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	pin: ^Plan_Pin_State,
	paths: []string,
	stdin_override: Maybe([]u8),
	base_runner: ^tape.Runner,
	lazy_pool: ^host.Pool,
	has_lazy_pool: ^bool,
	parallel_allowed: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	fast_exit := false,
) -> (code: int, handled: bool) {
	same_spec := len(paths) > 1
	if same_spec {
		for p in paths {
			if _, _, has_frag := split_sheet_fragment_for_spec(p, o.has_from, o.from_spec); has_frag {
				same_spec = false
				break
			}
		}
	}
	if same_spec {
		base_sp, _ := detect_file_spec(o, paths[0])
		if !file_spec_is_explicit(o, paths[0], alloc) {
			same_spec = false
		}
		for p in paths[1:] {
			if !same_spec { break }
			if !file_spec_is_explicit(o, p, alloc) { same_spec = false; break }
			if psp, _ := detect_file_spec(o, p); psp != base_sp { same_spec = false; break }
		}
	}
	direct_guard := plan_ptr.hints.projection.shape != .None && projection_direct_blocked(o, cfg, plan_ptr, 1)
	if !(same_spec && parallel_allowed && o.dups != .First && o.dups != .All && len(plan_ptr.serial_why) == 0 && !cfg.to_tabular && !cfg.to_columnar && !cfg.one_doc && cfg.to_render == .None && !direct_guard && !o.skip_bad && !o.seq && !needs_provenance(o) && o.xml_arrays == .Auto && !o.with_attrs && total_regular_bytes_small(paths, alloc)) {
		return EXIT_OK, false
	}
	finputs := make([]engine.File_Input, len(paths), alloc)
	fviews := make([]Input_View, len(paths), alloc)
	loaded_n, open_failed := 0, false
	seen_non_empty_json := false
	for p, idx in paths {
		sp, fr := detect_file_spec(o, p)
		fe_p, _ := engine.entry_of_spec(sp)
		v, rok := read_input_view(p, stdin_override, io.Writer{}, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(fe_p), opts = o, spec_hint = sp)
		if !rok { open_failed = true; break }
		if fr == .Seq && !o.skip_bad && !o.stream_errors && !seq_has_valid_leading_rs(v.data) {
			input_view_release(&v)
			open_failed = true
			break
		}
		if e, ok_e := engine.entry_of_spec(sp); ok_e && e.id == .Json && len(v.data) > 0 {
			if seen_non_empty_json && has_utf8_bom(v.data) {
				input_view_release(&v)
				open_failed = true
				break
			}
			seen_non_empty_json = true
		}
		if idx > 0 && fe_p.family == .Xml && v.transcoded != fviews[0].transcoded {
			input_view_release(&v)
			open_failed = true
			break
		}
		fr = promote_single_framing(fe_p, fr)
		fviews[idx] = v
		finputs[idx] = {path = p, src = v.data, spec = sp, framing = fr}
		loaded_n = idx + 1
	}
	if open_failed {
		for i in 0 ..< loaded_n { input_view_release(&fviews[i]) }
		delete(fviews, alloc)
		delete(finputs, alloc)
		return EXIT_OK, false
	}
	defer if !fast_exit {
		for i in 0 ..< len(fviews) { input_view_release(&fviews[i]) }
		delete(fviews, alloc)
		delete(finputs, alloc)
	}
	for fi in finputs { out_stream_note_input(osink, u64(len(fi.src))) }
	runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o)
	fdec: engine.Decision
	defer_pin_write := o.explain_analyze && pin != nil && pin.out_path != ""
	if o.explain || o.plan_out != "" || o.plan_file != "" {
		has_each_cb := sh.sql_prog.doc_plan.hints.split.kind == .Stream if sh.lang == .Sql else (sh.each_prog != nil)
		has_pred_cb := (plan_ptr.hints.conditional.active && !query.conditional_has_fast_pred(&plan_ptr.hints.conditional)) if sh.lang == .Sql else (sh.pred_prog != nil)
		fdec, _ = decide_file_route(o, cfg, plan_ptr, finputs[0].spec, finputs[0].framing, len(finputs[0].src), runner, len(finputs), has_each_cb, has_pred_cb, stderr_w, alloc)
		if pcode := plan_pin_apply(pin, &fdec, stderr_w, alloc, defer_write = defer_pin_write); pcode != EXIT_OK { return pcode, true }
	}
	ro := read_opts_of(o, finputs[0].spec, runner, xml_transcoded = fviews[0].transcoded)
	if o.budget.memory > 0 { ro.scratch = sh.budget_alloc }
	par_t0: time.Tick
	par_stats: engine.Exec_Stats
	par_stats_ptr: ^engine.Exec_Stats = nil
	if o.explain_analyze {
		par_t0 = time.tick_now()
		total_b := u64(0)
		for fi in finputs { total_b += u64(len(fi.src)) }
		par_stats = {source = "<files>", bytes_in = total_b, bytes_scanned = total_b}
		par_stats_ptr = &par_stats
	}
	f_sopts := make_session_exec_opts(o, cfg, plan_ptr, sh, emit, ro, runner, nil, nil, false, 0, "", stats = par_stats_ptr)
	res := stury.session_execute_files(&sh.session, worker, plan_ptr, finputs, {runner = runner, where_mode = needs_provenance(o), dups = o.dups, allow_rerun_whole = true, serial_eval_ctx = cfg.one_doc || (o.sql && (o.budget.steps > 0 || o.budget.memory > 0))}, f_sopts)
	if par_stats_ptr != nil {
		par_stats_ptr.elapsed_ms = time.duration_milliseconds(time.tick_since(par_t0))
		if par_stats_ptr.records_scanned == 0 && res.records > 0 { par_stats_ptr.records_scanned = res.records }
		if par_stats_ptr.records_matched == 0 && res.emitted > 0 {
			par_stats_ptr.records_matched = min(res.emitted, par_stats_ptr.records_scanned) if par_stats_ptr.records_scanned > 0 else res.emitted
		}
		explain_analyze_print(stderr_w, par_stats_ptr, alloc)
		if defer_pin_write {
			if pcode := plan_pin_write(pin, &fdec, par_stats_ptr, stderr_w, alloc); pcode != EXIT_OK { return pcode, true }
		}
	}
	if osink.failed || !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w), true }
	flush_deferred_errs(sh, osink, stderr_w)
	err_fi := finputs[0]
	if res.err == .Read_Error {
		err_fi = finputs[find_files_read_error(o, plan_ptr, finputs, ro, sh.locked_alloc)]
	} else if res.err != .None && res.err != .Stopped {
		sync.mutex_lock(&sh.merge_lock)
		k := sh.merge.err_key.file_idx
		sync.mutex_unlock(&sh.merge_lock)
		if k >= 0 && k < len(finputs) { err_fi = finputs[k] }
	}
	return handle_shared_result(o, sh, res, err_fi.path, err_fi.src, err_fi.spec, stderr_w, alloc), true
}
