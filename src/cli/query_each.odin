package cli

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:host"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Null input, `--each`, and special modes (`-R`, `-s`, `--stream`).

@(private)
run_null_input :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	pin: ^Plan_Pin_State,
	hook_paths: []string,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	xml_sc_cache: ^Schema_Cache = nil,
	base_file_idx := 0,
) -> (ee: engine.Exec_Error, code: int, open_err: bool, pin_failed: bool) {
	if !ensure_tab_writer(o, cfg, worker, alloc) { return .Write_Error, EXIT_RUNTIME, false, false }
	wex := cw_extra(worker)
	wex.hook_ctx = {
		o = o, paths = hook_paths, stdin_override = stdin_override, raw_lines = o.raw_input,
		base_file_index = base_file_idx,
		slurp_inputs = o.slurp, quiet_parse_err = true,
		stream_prog = sh.stream_prog, stream_heap = &worker.h, runner = runner,
		osink = osink, qw = qw,
		xml_schema_desc = sh.xml_schema_desc, xml_sc_cache = xml_sc_cache, stderr_w = stderr_w, alloc = sh.locked_alloc, budget_alloc = sh.budget_alloc,
	}
	defer { hook_ctx_close(&wex.hook_ctx); wex.hook_ctx.paths = nil; wex.hook_ctx.qw = nil }
	if pcode := explain_and_pin_decision(o, plan, o.from_spec, .Single, runner, pin, stderr_w, alloc, null_input = true); pcode != EXIT_OK {
		return .None, pcode, false, true
	}
	wex.file_name = "<null>"
	ee = stury.session_run_jq_value(worker, &worker.run, query.NULL, {file_path = "<null>"}, emit, true)
	stury.session_merge_outcome(&sh.session, worker, {}, ee, true)
	return ee, finalize_shared_status(o, sh, osink, stderr_w), wex.hook_ctx.has_open_err, false
}

@(private = "file")
Each_File_Slot :: struct {
	using base: Par_File_Slot,
	file_o:     Options,
	cfg:        Render_Config,
	file_idx:   int,
	osink:      Out_Stream,
	sh:         ^Shared_Query_State,
	worker:        ^Query_Worker,
	skip_bad_only: bool,
	halted:        bool,
	io_fatal:      bool,
}

@(private = "file")
Each_Wave_Ctx :: struct {
	o:                    ^Options,
	cfg:                  ^Render_Config,
	plan:                 ^query.Plan,
	jq_plan:              ^jq.Plan,
	sh:                   ^Shared_Query_State,
	stdin_override:       Maybe([]u8),
	show_labels:          bool,
	any_skip_bad:         bool,
	any_non_skip_runtime: bool,
}

@(private = "file")
run_jq_each_one_file :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	pin: ^Plan_Pin_State,
	p: string,
	show_labels: bool,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	base_runner: ^tape.Runner,
	lazy_pool: ^host.Pool,
	has_lazy_pool: ^bool,
	parallel_allowed: bool,
	parallel_min_bytes: int,
	single_total_paths: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	xml_sc_cache: ^Schema_Cache = nil,
	file_idx := 0,
) -> (fcode: int, file_open_err, skip_bad_only, halted, pin_failed: bool) {
	single_path := [1]string{p}
	each_label := show_labels && !o.where_mode
	if each_label && o.join {
		sh.each_join_label = p
		osink.file_label, osink.open_line = "", false
	} else {
		sh.each_join_label = ""
		osink.file_label, osink.open_line = p if each_label else "", false
	}
	_ = take_dropped_facts(cfg)
	each_open_p, each_frag_o, _ := resolve_file_sheet_fragment(o, p)
	each_sp, _ := detect_file_spec(&each_frag_o, each_open_p, alloc)
	cfg.target_facts = target_facts_of(o, cfg)
	cfg.watch_dropped_facts = watch_facts_for(o, cfg, nil if o.raw_input else each_sp, aux_set_source_facts(sh))

	sync.mutex_lock(&sh.merge_lock)
	if sh.merge.err_msg != "" { delete(sh.merge.err_msg, sh.locked_alloc) }
	if sh.merge.halt_msg != "" { delete(sh.merge.halt_msg, sh.locked_alloc) }
	clear_deferred_errs(sh)
	sh.merge = {}
	sync.atomic_store(&sh.had_any_err, 0)
	sync.mutex_unlock(&sh.merge_lock)
	worker.has_ok_rec = false
	cfg.docs_emitted = 0
	if sh.lang == .Sql && sh.sql_prog != nil && file_idx > 0 {
		if !stury.session_reset_sql_run(worker) {
			return EXIT_RUNTIME, false, false, false, false
		}
	}

	abort_writers := proc(worker: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) {
		_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
	}

	file_rctx: Run_Ctx
	fcode = EXIT_OK
	if o.null_input {
		ee, ncode, oerr, pfail := run_null_input(o, cfg, plan, sh, worker, osink, emit, qw, pin, single_path[:], stdin_override, runner, stderr_w, alloc, xml_sc_cache, base_file_idx = file_idx)
		if pfail {
			abort_writers(worker, osink, stderr_w, alloc)
			return ncode, false, false, false, true
		}
		file_open_err, fcode = oerr, ncode
		if ee == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK && !oerr))
			return fcode, file_open_err, false, true, false
		}
	} else if !o.slurp && (.Inputs in sh.serial_flags) || o.raw_input || o.slurp || o.stream {
		if !o.slurp && (.Inputs in sh.serial_flags) {
			fcode = run_jq_inputs_loop(o, cfg, plan, sh, worker, osink, emit, qw, pin, single_path[:], stdin_override, runner, stderr_w, alloc, xml_sc_cache, base_file_idx = file_idx, rctx = &file_rctx)
		} else {
			spec_plan := &sh.sql_prog.doc_plan if (sh.lang == .Sql && o.slurp && sh.sql_prog != nil) else plan
			fcode = run_jq_special(o, cfg, spec_plan, sh, worker, osink, emit, qw, pin, single_path[:], stdin_override, runner, stderr_w, alloc, xml_sc_cache, base_file_idx = file_idx, rctx = &file_rctx)
		}
		if sh.merge.has_err && sh.merge.err_kind == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK))
			return fcode, false, false, true, false
		}
		if fcode == EXIT_USAGE { file_open_err = true }
	} else {
		open_p, frag_o := each_open_p, each_frag_o
		if walk_report_unlisted(&frag_o, open_p, stderr_w) {
			abort_writers(worker, osink, stderr_w, alloc)
			return EXIT_OK, true, false, false, false
		}
		wex := cw_extra(worker)
		fpc := file_policy_ctx_init(&frag_o, open_p, alloc)
		wex.each_file_o = fpc.opts
		defer {
			wex.each_file_o = {}
			file_policy_ctx_destroy(&fpc)
		}
		file_o := &wex.each_file_o
		disp := "<stdin>" if open_p == "-" else open_p
		sp, fr, explicit_spec := detect_file_spec_info(file_o, open_p, alloc)
		fe, _ := engine.entry_of_spec(sp)
		if explicit_spec && !check_xml_arrays_schema_binding(file_o, sp, open_p, stderr_w) {
			abort_writers(worker, osink, stderr_w, alloc)
			return EXIT_USAGE, true, false, false, false
		}
		v, rok := read_input_view(open_p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(fe), opts = file_o, spec_hint = sp if explicit_spec else nil)
		if !rok {
			abort_writers(worker, osink, stderr_w, alloc)
			return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err, false, false, false
		}
		defer input_view_release(&v)
		b := v.data
		probed := false
		if !explicit_spec {
			sp, fr, probed = resolve_input_spec(file_o, open_p, b, alloc)
			fe, _ = engine.entry_of_spec(sp)
			if !check_xml_arrays_schema_binding(file_o, sp, open_p, stderr_w) {
				abort_writers(worker, osink, stderr_w, alloc)
				return EXIT_USAGE, true, false, false, false
			}
		}
		saved_xml_desc := sh.xml_schema_desc
		defer sh.xml_schema_desc = saved_xml_desc
		xml_desc, xml_ok := resolve_file_xml_schema_desc(file_o, o, fe.caps, saved_xml_desc, xml_sc_cache, stdin_override, stderr_w)
		if !xml_ok {
			abort_writers(worker, osink, stderr_w, alloc)
			return EXIT_USAGE, true, false, false, false
		}
		sh.xml_schema_desc = xml_desc
		if fr == .Seq && !file_o.skip_bad && !file_o.stream_errors && !seq_has_valid_leading_rs(b) {
			_ = out_stream_flush(osink)
			_ = report_seq_missing_rs(stderr_w, disp)
			abort_writers(worker, osink, stderr_w, alloc)
			return EXIT_USAGE, true, false, false, false
		}
		size_hint := i64(len(b)) if single_total_paths else i64(0)
		cur_runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, file_o, size_hint) if (runner == nil && parallel_allowed && lazy_pool != nil && len(b) >= parallel_min_bytes) else runner
		bad_ctx: Quarantine_Bad_Ctx
		res, pcode := exec_query_on_bytes(file_o, cfg, plan, sh, worker, osink, emit, qw, cur_runner, b, disp, sp, fr, file_idx, 1, &bad_ctx, pin, stderr_w, alloc, xml_transcoded = v.transcoded, probed = probed)
		if pcode != EXIT_OK {
			abort_writers(worker, osink, stderr_w, alloc)
			return pcode, false, false, false, true
		}
		fcode = handle_shared_result(file_o, sh, res, disp, b, sp, stderr_w, alloc)
		if sh.lang == .Sql && sh.sql_prog != nil && sh.sql_prog.exec_mode == .Pipeline && (res.err == .None || res.err == .Stopped) && !osink.failed {
			if cfg.to_tabular && !ensure_tab_writer(file_o, cfg, worker, alloc) {
				fcode = EXIT_RUNTIME
			} else if _, fee := stury.session_finish_sql_pipeline(worker, emit, disp); fee != .None && fee != .Stopped {
				_ = out_stream_flush(osink)
				fcode = handle_shared_result(file_o, sh, {err = fee}, disp, b, sp, stderr_w, alloc)
			} else {
				fcode = finalize_shared_status(file_o, sh, osink, stderr_w)
			}
		}
		if res.err == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK))
			return fcode, false, false, true, false
		}
		file_had_bad := false
		if res.bad_records > 0 && file_o.skip_bad {
			print_bad_records_skipped(osink, stderr_w, u64(res.bad_records), disp)
			file_had_bad = true
			if fcode < EXIT_RUNTIME { fcode = EXIT_RUNTIME }
		}
		if file_had_bad && !file_open_err && fcode == EXIT_RUNTIME && sync.atomic_load(&sh.had_any_err) == 0 {
			file_rctx.commit_on_skip_bad = true
		}
	}

	skip_bad_only = file_rctx.commit_on_skip_bad && !file_open_err && fcode == EXIT_RUNTIME
	flush_file := query_should_flush(o, fcode, skip_bad_only) && !file_open_err
	if tcode := finish_query_writers(worker, osink, stderr_w, alloc, flush_render = flush_file, flush_columnar = !cfg.to_columnar); tcode != EXIT_OK && fcode == EXIT_OK {
		fcode = tcode
	}
	if flush_file && (fcode == EXIT_OK || (o.exit_status && fcode == EXIT_FALSY)) {
		flush_dropped_facts(o, cfg, stderr_w, "<stdin>" if p == "-" else p)
	}
	return fcode, file_open_err, skip_bad_only, false, false
}

@(private = "file")
run_jq_each_files_parallel :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	jq_plan: ^jq.Plan,
	sh: ^Shared_Query_State,
	osink: ^Out_Stream,
	paths: []string,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	show_labels: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> (code: int, handled: bool) {
	guard: Locked_Allocator
	lalloc := locked_allocator_of(&guard, alloc)

	w := Par_Wave_State{osink = osink, stderr_w = stderr_w, alloc = alloc, lalloc = lalloc}
	wctx := Each_Wave_Ctx{o = o, cfg = cfg, plan = plan, jq_plan = jq_plan, sh = sh, stdin_override = stdin_override, show_labels = show_labels}
	ops := Par_File_Wave_Ops(Each_File_Slot, Each_Wave_Ctx){
		init_slot = proc(w: ^Par_Wave_State, c: ^Each_Wave_Ctx, s: ^Each_File_Slot) -> bool {
			s.file_o, s.cfg = c.o^, c.cfg^
			s.file_o.threads = 1
			s.cfg.colors_owned, s.cfg.dropped_facts_bits = {}, 0
			out_stream_init(&s.osink, bytes.buffer_to_stream(&s.bufs.out_buf), false, c.cfg.color)
			slot_sh := shared_query_init_jq_borrowed(c.sh, &s.file_o, &s.cfg, c.jq_plan, &s.osink, strings.to_writer(&s.bufs.err_sb), w.lalloc)
			if slot_sh == nil || slot_sh.init_oom {
				if slot_sh != nil { shared_query_destroy(slot_sh) }
				return false
			}
			slot_w, wok := stury.session_new_worker(&slot_sh.session, slot_sh.locked_alloc)
			if !wok || slot_w == nil {
				shared_query_destroy(slot_sh)
				return false
			}
			slot_sh.serial_worker, s.sh, s.worker = slot_w, slot_sh, slot_w
			return true
		},
		destroy_slot = proc(_: ^Each_Wave_Ctx, s: ^Each_File_Slot) {
			if s.worker != nil { stury.session_free_worker(s.worker) }
			if s.sh != nil { shared_query_destroy(s.sh) }
		},
		prepare_slot = proc(_: ^Par_Wave_State, c: ^Each_Wave_Ctx, s: ^Each_File_Slot, path: string, file_idx: int, _: io.Writer) -> bool {
			s.osink.failed, s.osink.io_err, s.osink.cursor, s.osink.total_written, s.osink.open_line, s.osink.last_byte = false, .None, 0, 0, false, 0
			s.osink.output_exceeded, s.osink.reported = false, false
			out_stream_query_cap_init(&s.osink, c.o.budget.memory, 0)
			s.path, s.file_idx, s.skip_bad_only, s.halted, s.io_fatal = path, file_idx, false, false, false
			return true
		},
		run_slot = proc(w: ^Par_Wave_State, c: ^Each_Wave_Ctx, s: ^Each_File_Slot) {
			emit := engine.Emitter{fn = out_sink_emit, data = &s.osink}
			s.code, s.open_err, s.skip_bad_only, s.halted, _ = run_jq_each_one_file(
				&s.file_o, &s.cfg, c.plan, s.sh, s.worker, &s.osink, emit, nil, nil,
				s.path, c.show_labels, c.stdin_override, nil, nil, nil, nil, false, 0, false, strings.to_writer(&s.bufs.err_sb), w.lalloc,
				file_idx = s.file_idx,
			)
			if !out_stream_flush(&s.osink) || s.osink.failed { s.io_fatal = true }
		},
		on_drain = proc(w: ^Par_Wave_State, c: ^Each_Wave_Ctx, s: ^Each_File_Slot) -> bool {
			if s.osink.output_exceeded || s.io_fatal {
				w.fatal_code = report_out_stream_error(&s.osink, w.stderr_w)
				return false
			}
			if s.halted { w.fatal_code = s.code; return false }
			if s.skip_bad_only {
				c.any_skip_bad = true
			} else if s.code >= EXIT_RUNTIME {
				c.any_non_skip_runtime = true
			}
			return true
		},
	}

	par_file_wave_run(Each_File_Slot, paths, runner, &w, &wctx, ops)
	if !w.handled { return EXIT_OK, false }
	if w.fatal_ret { return w.fatal_code, true }
	if !w.has_open_err && w.worst == EXIT_RUNTIME && wctx.any_skip_bad && !wctx.any_non_skip_runtime {
		rctx_set_commit_on_skip_bad(rctx)
	}
	return EXIT_USAGE if w.has_open_err else w.worst, true
}

@(private)
run_jq_each_files :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	jq_plan: ^jq.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	pin: ^Plan_Pin_State,
	paths: []string,
	stdin_override: Maybe([]u8),
	base_runner: ^tape.Runner,
	lazy_pool: ^host.Pool,
	has_lazy_pool: ^bool,
	parallel_allowed: bool,
	parallel_min_bytes: int,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	xml_sc_cache: ^Schema_Cache = nil,
	rctx: ^Run_Ctx = nil,
) -> int {
	show_labels := !o.no_filename
	has_cfg_rules := has_project_rules(o)
	to_e, has_to_e := engine.entry_of_spec(cfg.to_spec)
	is_yaml_out := has_to_e && to_e.family == .Yaml
	can_par_each := jq_plan != nil && len(paths) >= 2 && o.threads != 1 &&
		!has_cfg_rules && !(o.xml_arrays == .Schema && o.schema_file == "") &&
		!cfg.one_doc && !cfg.to_columnar && !is_yaml_out &&
		!o.unbuffered && !o.explain && o.plan_out == "" && o.plan_file == "" &&
		o.budget.memory == 0 && o.budget.steps == 0 &&
		!sh.has_aux && len(o.with_sources) == 0 && !plan_has_uri_aux(plan) &&
		(qw == nil || !qw.active) && !paths_contain_stdin(paths) &&
		(base_runner != nil || o.threads > 1 || len(paths) >= 4)
	if can_par_each {
		par_runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o)
		if par_runner != nil && par_runner.threads > 0 {
			if pcode, handled := run_jq_each_files_parallel(o, cfg, plan, jq_plan, sh, osink, paths, stdin_override, par_runner, show_labels, stderr_w, alloc, rctx); handled {
				return pcode
			}
		}
	}

	has_open_err, any_skip_bad, any_non_skip_runtime, worst := false, false, false, EXIT_OK
	runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o) if (parallel_allowed && (base_runner != nil || (o.threads > 1 && (o.explain || o.plan_out != "" || o.plan_file != "")))) else nil

	for p, pidx in paths {
		fcode, file_open_err, file_skip_bad_only, halted, pin_failed := run_jq_each_one_file(
			o, cfg, plan, sh, worker, osink, emit, qw, pin,
			p, show_labels, stdin_override, runner, base_runner, lazy_pool, has_lazy_pool,
			parallel_allowed, parallel_min_bytes, len(paths) == 1, stderr_w, alloc, xml_sc_cache,
			file_idx = pidx,
		)
		if pin_failed {
			return EXIT_USAGE if has_open_err else fcode
		}
		if halted {
			return fcode
		}
		if file_open_err { has_open_err = true }
		if file_skip_bad_only {
			any_skip_bad = true
		} else if fcode >= EXIT_RUNTIME {
			any_non_skip_runtime = true
		}
		worst = max(worst, fcode)
		if osink.failed { return report_out_stream_error(osink, stderr_w) }
	}
	commit_skip_bad := !has_open_err && worst == EXIT_RUNTIME && any_skip_bad && !any_non_skip_runtime
	if commit_skip_bad { rctx_set_commit_on_skip_bad(rctx) }
	if cfg.to_columnar {
		flush_all_col := !has_open_err && query_should_flush(o, worst, commit_skip_bad)
		if tcode := finish_query_writers(worker, osink, stderr_w, alloc, flush_render = flush_all_col, flush_columnar = true); tcode != EXIT_OK && worst == EXIT_OK {
			worst = tcode
		}
	}
	osink.file_label = ""
	sh.each_join_label = ""
	return EXIT_USAGE if has_open_err else worst
}
