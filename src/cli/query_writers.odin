package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/schema"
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

@(private = "file")
sh_budget_alloc :: proc "contextless" (sh: ^Shared_Query_State, fallback: runtime.Allocator) -> runtime.Allocator {
	return sh.budget_alloc if (sh != nil && sh.budget_alloc.procedure != nil) else fallback
}

@(private)
ensure_tab_writer :: proc(o: ^Options, cfg: ^Render_Config, w: ^Query_Worker, alloc: runtime.Allocator, force_no_header := false) -> bool {
	ex := cw_extra(w)
	if !cfg.to_tabular || ex.tw != nil { return true }
	balloc := sh_budget_alloc(sh_of(w), alloc)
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
drop_tab_writer :: proc(w: ^Query_Worker) {
	if w == nil { return }
	ex := cw_extra(w)
	if ex == nil { return }
	ta := ex.tw_alloc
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
	balloc := sh_budget_alloc(sh_of(w), alloc)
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
	balloc := sh_budget_alloc(sh, alloc)
	cw, aerr := new(Columnar_Writer, balloc)
	if aerr != nil || cw == nil { return false }
	if !columnar_writer_start(cw, cfg.to_spec, cfg.write_opts, int(o.budget.depth), out_stream_writer(osink), balloc) {
		free(cw, balloc)
		return false
	}
	cw.skip_formats = o.no_formats
	cw.budget = o.budget
	cw.compress = o.compress
	cw.compress_level = o.compress_level
	if sh != nil && sh.out_schema != nil {
		cw.out_schema = sh.out_schema
	}
	ex.cw = cw
	return true
}

@(private = "file")
report_writer_end_err :: proc(err: engine.Write_Error, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, preformatted := "", msg_alloc := runtime.Allocator{}, sh: ^Shared_Query_State = nil) -> int {
	defer if preformatted != "" { delete(preformatted, msg_alloc if msg_alloc.procedure != nil else alloc) }
	if sh != nil && sync.atomic_load(&sh.budget_guard.exceeded) != 0 {
		return print_tape_error(stderr_w, "", tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
	}
	if err == nil { return EXIT_OK }
	if ioe, is_io := err.(io.Error); is_io {
		osink.failed, osink.io_err = true, ioe
		return report_out_stream_error(osink, stderr_w)
	}
	if _, is_a := err.(runtime.Allocator_Error); is_a && sh != nil && sh.o != nil && sh.o.budget.memory > 0 {
		return print_tape_error(stderr_w, "", tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
	}
	if preformatted != "" {
		fmt.wprintf(stderr_w, "stury: error: %s\n", preformatted)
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
	ta := ex.tw_alloc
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

@(private, optimization_mode = "favor_size")
flush_pipe_tab :: proc(w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	ex := cw_extra(w)
	if ex.tw == nil || !ex.pipe_tab_dirty { return EXIT_OK }
	code := finish_tab_writer(w, osink, stderr_w, alloc)
	ex.pipe_tab_dirty = false
	if code == EXIT_OK { ex.pipe_tab_headed = true }
	return code
}

@(private)
drop_query_writers :: proc(w: ^Query_Worker, fallback_alloc: runtime.Allocator) {
	if w == nil { return }
	ex := cw_extra(w)
	if ex == nil { return }
	drop_tab_writer(w)
	if ex.rtw != nil {
		ra := ex.rtw.allocator if ex.rtw.allocator.procedure != nil else fallback_alloc
		render_table_writer_drop(ex.rtw)
		free(ex.rtw, ra)
		ex.rtw = nil
	}
	if ex.cw != nil {
		ca := ex.cw.allocator if ex.cw.allocator.procedure != nil else fallback_alloc
		columnar_writer_drop(ex.cw)
		free(ex.cw, ca)
		ex.cw = nil
	}
}

@(private)
finish_query_writers :: proc(w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, flush_render := true, flush_columnar := true) -> int {
	ex := cw_extra(w)
	sh := sh_of(w)
	code := EXIT_OK
	if ex.tw != nil {
		code = finish_tab_writer(w, osink, stderr_w, alloc)
	}
	if flush_render && code == EXIT_OK && sh != nil && sh.o != nil && sh.o.sql && len(sh.static_tab_cols) > 0 && sh.cfg != nil && sh.cfg.to_tabular && !sh.o.dsv_out.no_header && osink.total_written == 0 && !sh.static_tab_sink.header_emitted {
		sh.static_tab_sink.header_emitted = true
		if len(sh.static_tab_header) > 0 {
			out_stream_write(osink, sh.static_tab_header)
		} else {
			delim := sh.o.dsv_out.delimiter
			if delim == 0 {
				if te, tok := engine.entry_of_spec(sh.cfg.to_spec); tok && te.id == .Tsv {
					delim = '\t'
				} else {
					delim = ','
				}
			}
			cols_buf := sh.static_tab_cols
			sorted_cols: []string
			if sh.o.sort_keys && len(cols_buf) > 1 {
				if sc, serr := make([]string, len(cols_buf), alloc); serr == nil {
					copy(sc, cols_buf)
					slice.sort(sc)
					sorted_cols = sc
					cols_buf = sorted_cols
				}
			}
			defer delete(sorted_cols, alloc)
			hbuf := make([dynamic]u8, 0, 64, alloc)
			defer delete(hbuf)
			hok := true
			for cname, ci in cols_buf {
				if ci > 0 {
					if _, aerr := append(&hbuf, delim); aerr != nil { hok = false; break }
				}
				if cerr := engine.append_dsv_cell_text(&hbuf, cname, delim, is_hdr = true, at_start = ci == 0); cerr != nil {
					hok = false
					break
				}
			}
			if hok {
				if sh.o.dsv_out.crlf {
					if _, aerr := append(&hbuf, '\r'); aerr != nil { hok = false }
				}
				if hok {
					if _, aerr := append(&hbuf, '\n'); aerr == nil {
						out_stream_write(osink, hbuf[:])
					}
				}
			}
		}
	}
	emitted_rtw_rows := ex.rtw != nil && ex.rtw.count > 0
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
	if flush_render && code == EXIT_OK && !emitted_rtw_rows && sh != nil && sh.o != nil && sh.o.sql && sh.cfg != nil && (sh.cfg.to_render == .Table || sh.cfg.to_render == .Markdown) && len(sh.static_tab_cols) > 0 && osink.total_written == 0 {
		rmode: engine.Render_Mode = .Markdown if sh.cfg.to_render == .Markdown else .Table
		ropts := cli_render_opts(sh.o)
		if rerr := engine.render_empty_header_to(out_stream_writer(osink), sh.static_tab_cols, rmode, ropts, alloc); rerr != nil {
			rcode := report_writer_end_err(rerr, osink, stderr_w, alloc, sh = sh)
			if rcode != EXIT_OK && code == EXIT_OK { code = rcode }
		}
	}
	if flush_columnar {
		flush_col := flush_render && (sh == nil || sync.atomic_load(&sh.had_any_err) == 0)
		if ex.cw == nil && flush_col && sh != nil && sh.cfg != nil && sh.cfg.to_columnar {
			if !ensure_columnar_writer(sh.o, sh.cfg, w, osink, alloc) {
				if sync.atomic_load(&sh.budget_guard.exceeded) != 0 {
					code = print_tape_error(stderr_w, "", tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
				} else if code == EXIT_OK {
					code = EXIT_RUNTIME
				}
			}
		}
		if ex.cw != nil {
			ca := ex.cw.allocator if ex.cw.allocator.procedure != nil else alloc
			if flush_col {
				empty_cols: []string
				sort_k := false
				if sh != nil && sh.o != nil && sh.o.sql && len(sh.static_tab_cols) > 0 {
					empty_cols = sh.static_tab_cols
					sort_k = sh.o.sort_keys
				}
				cerr, cmsg, schema_fail := columnar_writer_end(ex.cw, stderr_w, empty_cols, sort_k)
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

@(private)
finish_query_loop :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	qw: ^Quarantine_Writer,
	total_bad: u64,
	has_open_err, has_exec_err: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx,
) -> int {
	print_bad_records_skipped(osink, stderr_w, total_bad)
	qw_failed := qw != nil && qw.write_failed
	flush_end := !has_open_err && !has_exec_err && !qw_failed
	if tcode := flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_OK, flush_end); tcode != EXIT_OK {
		return tcode
	}
	if qw_failed || has_open_err { return EXIT_USAGE }
	if has_exec_err { return EXIT_RUNTIME }
	if total_bad > 0 {
		rctx_set_commit_on_skip_bad(rctx)
		return EXIT_RUNTIME
	}
	return finalize_shared_status(o, sh, osink, stderr_w)
}

@(private)
load_columnar_out_schema :: proc(
	cache: ^Schema_Cache,
	o: ^Options,
	to_e: engine.Format_Entry,
	to_ok: bool,
	stderr_w: io.Writer,
	stdin_override: Maybe([]u8),
) -> (out_sc: ^schema.Compiled, ok: bool) {
	if o.schema_file == "" || !o.has_to || !to_ok || (to_e.family != .Parquet && to_e.family != .Arrow) {
		return nil, true
	}
	out_sc_o := o^
	out_sc_o.schema_as_array = true
	return schema_cache_get(cache, &out_sc_o, o.schema_file, stderr_w, stdin_override, strict_ddl_checks = true)
}

// Drains a buffered SQL pipeline (GROUP BY / ORDER BY / aggregates) after all input records are fed.
// Returns `stopped = true` with an exit code when the caller should return immediately.
@(private)
finish_sql_pipeline_cli :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	has_open_err := false,
	fallback_disp := "<sql>",
	flush_facts := false,
	facts_disp := "",
	src: []u8 = nil,
	sp: engine.Spec = nil,
) -> (code: int, stopped: bool, tab_err: bool) {
	if cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, alloc) {
		if eval_budget_exceeded(sh) {
			fcode := handle_shared_result(o, sh, {err = .No_Memory}, fallback_disp, src, sp if sp != nil else engine.spec_of_id(.Json), stderr_w, alloc)
			return flush_and_teardown(worker, osink, stderr_w, alloc, fcode, false), true, false
		}
		return EXIT_RUNTIME, false, true
	}
	ex := cw_extra(worker)
	wfn := ex.file_name if ex != nil else ""
	disp := wfn if wfn != "" else fallback_disp
	_, fee := stury.session_finish_sql_pipeline(worker, emit, wfn)
	if fee == .Halted {
		hcode := emit_halt_outcome(sh, worker, osink, stderr_w)
		return flush_and_teardown(worker, osink, stderr_w, alloc, hcode, hcode == EXIT_OK && !has_open_err), true, false
	}
	if osink.failed {
		return report_out_stream_error(osink, stderr_w), true, false
	}
	if fee != .None && fee != .Stopped {
		_ = out_stream_flush(osink)
		fcode := handle_shared_result(o, sh, {err = fee}, disp, src, sp if sp != nil else engine.spec_of_id(.Json), stderr_w, alloc)
		return flush_and_teardown(worker, osink, stderr_w, alloc, fcode, false), true, false
	}
	if flush_facts {
		flush_dropped_facts(o, cfg, stderr_w, facts_disp if facts_disp != "" else disp)
	}
	return EXIT_OK, false, false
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

@(private)
try_run_files_parallel :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan_ptr: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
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
		base_sp, _, base_exp := detect_file_spec_info(o, paths[0], alloc)
		same_spec = base_exp
		for p in paths[1:] {
			if !same_spec { break }
			if psp, _, pexp := detect_file_spec_info(o, p, alloc); !pexp || psp != base_sp { same_spec = false; break }
		}
	}
	direct_guard := plan_ptr.hints.projection.shape != .None && projection_direct_blocked(o, cfg, 1)
	if !(same_spec && parallel_allowed && o.dups != .First && o.dups != .All && len(plan_ptr.serial_why) == 0 && !cfg.to_tabular && !cfg.to_columnar && !cfg.one_doc && cfg.to_render == .None && !direct_guard && !o.skip_bad && !o.seq && !needs_provenance(o) && o.xml_arrays == .Auto && !o.with_attrs && total_regular_bytes_small(paths, alloc)) {
		return EXIT_OK, false
	}
	finputs := make([]engine.File_Input, len(paths), alloc)
	fviews := make([]Input_View, len(paths), alloc)
	loaded_n, open_failed := 0, false
	seen_non_empty_json := false
	for p, idx in paths {
		sp, fr := detect_file_spec(o, p, alloc)
		fe_p, fe_ok := engine.entry_of_spec(sp)
		v, rok := read_input_view(p, stdin_override, io.Writer{}, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(fe_p), opts = o, spec_hint = sp)
		if !rok { open_failed = true; break }
		if fr == .Seq && !o.skip_bad && !seq_has_valid_leading_rs(v.data) {
			input_view_release(&v)
			open_failed = true
			break
		}
		if fe_ok && fe_p.id == .Json && len(v.data) > 0 {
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
	if o.explain {
		_, _ = decide_file_route(o, cfg, sh, plan_ptr, finputs[0].spec, finputs[0].framing, len(finputs[0].src), runner, len(finputs), stderr_w, alloc)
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
	f_ropts := stury.build_route_options({
		runner          = runner,
		dups            = o.dups,
		budget          = o.budget,
		serial_eval_ctx = stury.session_needs_serial_eval(&sh.session, o.budget),
		avail_callbacks = stury.session_avail_callbacks(&sh.session, plan_ptr, can_compact_collect(o, cfg, sh, plan_ptr)),
	})
	res := stury.session_execute_files(&sh.session, worker, plan_ptr, finputs, f_ropts, f_sopts)
	if par_stats_ptr != nil {
		par_stats_ptr.elapsed_ms = time.duration_milliseconds(time.tick_since(par_t0))
		if par_stats_ptr.records_scanned == 0 && res.records > 0 { par_stats_ptr.records_scanned = res.records }
		if par_stats_ptr.records_matched == 0 && res.emitted > 0 {
			par_stats_ptr.records_matched = min(res.emitted, par_stats_ptr.records_scanned) if par_stats_ptr.records_scanned > 0 else res.emitted
		}
		explain_analyze_print(stderr_w, par_stats_ptr, alloc)
	}
	if osink.failed || !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w), true }
	flush_deferred_errs(sh, osink, stderr_w)
	err_fi := finputs[0]
	if res.err == .Read_Error {
		if res.err_file_index >= 0 && res.err_file_index < len(finputs) {
			err_fi = finputs[res.err_file_index]
		}
	} else if res.err != .None && res.err != .Stopped {
		sync.mutex_lock(&sh.merge_lock)
		k := sh.merge.err_key.file_idx
		sync.mutex_unlock(&sh.merge_lock)
		if k >= 0 && k < len(finputs) { err_fi = finputs[k] }
	}
	return handle_shared_result(o, sh, res, err_fi.path, err_fi.src, err_fi.spec, stderr_w, alloc), true
}
