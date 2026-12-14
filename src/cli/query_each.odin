package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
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
	if !ensure_tab_writer(o, cfg, worker, osink, alloc) { return .Write_Error, EXIT_RUNTIME, false, false }
	wex := cw_extra(worker)
	wex.hook_ctx = {
		o = o, paths = hook_paths, stdin_override = stdin_override, raw_lines = o.raw_input,
		base_file_index = base_file_idx,
		slurp_inputs = o.slurp, quiet_parse_err = true,
		stream_prog = sh.stream_prog, stream_heap = &worker.h, runner = runner,
		osink = osink, qw = qw,
		xml_schema_desc = sh.xml_schema_desc, xml_sc_cache = xml_sc_cache, stderr_w = stderr_w, alloc = sh.locked_alloc,
	}
	defer { hook_ctx_close(&wex.hook_ctx); wex.hook_ctx.paths = nil; wex.hook_ctx.qw = nil }
	if o.explain || o.plan_out != "" || o.plan_file != "" {
		dec := engine.decide(plan, o.from_spec, .Single, {null_input = true, runner = runner, dups = o.dups, where_mode = needs_provenance(o)})
		if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK {
			return .None, pcode, false, true
		}
	}
	wex.file_name = "<null>"
	ee = stury.session_run_jq_value(worker, &worker.run, query.NULL, {file_path = "<null>"}, emit, true)
	stury.session_merge_outcome(&sh.session, worker, {}, ee, true)
	return ee, finalize_shared_status(o, sh, osink, stderr_w), wex.hook_ctx.has_open_err, false
}

@(private = "file")
Each_File_Slot :: struct {
	file_o:   Options,
	cfg:      Render_Config,
	path:     string,
	file_idx: int,
	out_buf:  bytes.Buffer,
	err_sb:   strings.Builder,
	osink:    Out_Stream,
	sh:       ^Shared_Query_State,
	worker:   ^Query_Worker,
	dummy_qw: Quarantine_Writer,
	fcode:    int,
	open_err: bool,
	halted:   bool,
	io_fatal: bool,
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
) -> (fcode: int, file_open_err, halted, pin_failed: bool) {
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
	each_sp, _ := detect_file_spec(o, p, alloc)
	cfg.target_facts = target_facts_of(o, cfg)
	cfg.watch_dropped_facts = watch_facts_for(o, cfg, nil if o.raw_input else each_sp, aux_set_source_facts(sh))

	sync.mutex_lock(&sh.merge_lock)
	if sh.merge.err_msg != "" { delete(sh.merge.err_msg, sh.locked_alloc) }
	if sh.merge.halt_msg != "" { delete(sh.merge.halt_msg, sh.locked_alloc) }
	for d in sh.deferred_errs { delete(d.msg, sh.locked_alloc) }
	clear(&sh.deferred_errs)
	sh.merge = {}
	sync.atomic_store(&sh.had_any_err, 0)
	sync.mutex_unlock(&sh.merge_lock)
	worker.has_ok_rec = false
	cfg.docs_emitted = 0
	if sh.lang == .Sql && sh.sql_prog != nil && file_idx > 0 {
		if !stury.session_reset_sql_run(worker) {
			return EXIT_RUNTIME, false, false, false
		}
	}

	fcode = EXIT_OK
	if o.null_input {
		ee, ncode, oerr, pfail := run_null_input(o, cfg, plan, sh, worker, osink, emit, qw, pin, single_path[:], stdin_override, runner, stderr_w, alloc, xml_sc_cache, base_file_idx = file_idx)
		if pfail {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return ncode, false, false, true
		}
		file_open_err = oerr
		fcode = ncode
		if ee == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK && !oerr))
			return fcode, file_open_err, true, false
		}
	} else if !o.slurp && (.Inputs in sh.serial_flags) {
		fcode = run_jq_inputs_loop(o, cfg, plan, sh, worker, osink, emit, qw, pin, single_path[:], stdin_override, runner, stderr_w, alloc, xml_sc_cache, base_file_idx = file_idx)
		if sh.merge.has_err && sh.merge.err_kind == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK))
			return fcode, false, true, false
		}
		if fcode == EXIT_USAGE { file_open_err = true }
	} else if o.raw_input || o.slurp || o.stream {
		fcode = run_jq_special(o, cfg, plan, sh, worker, osink, emit, qw, pin, single_path[:], stdin_override, runner, stderr_w, alloc, xml_sc_cache, base_file_idx = file_idx)
		if sh.merge.has_err && sh.merge.err_kind == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK))
			return fcode, false, true, false
		}
		if fcode == EXIT_USAGE { file_open_err = true }
	} else {
		if walk_report_unlisted(o, p, stderr_w) {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return EXIT_OK, true, false, false
		}
		has_cfg_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0
		fp: File_Policy
		wex := cw_extra(worker)
		wex.each_file_o = o^
		if has_cfg_rules {
			fp = resolve_file_policy(o, p, alloc)
			wex.each_file_o = options_with_policy(o, &fp)
		}
		defer {
			wex.each_file_o = {}
			file_policy_destroy(&fp)
		}
		file_o := &wex.each_file_o
		disp := "<stdin>" if p == "-" else p
		explicit_spec := file_spec_is_explicit(file_o, p, alloc)
		sp, fr := detect_file_spec(file_o, p, alloc)
		fe, _ := engine.entry_of_spec(sp)
		if explicit_spec && !check_xml_arrays_schema_binding(file_o, sp, p, stderr_w) {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return EXIT_USAGE, true, false, false
		}
		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(fe), opts = file_o, spec_hint = sp if explicit_spec else nil)
		if !rok {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err, false, false
		}
		b := v.data
		probed := false
		if !explicit_spec {
			sp, fr, probed = resolve_input_spec(file_o, p, b, alloc)
			fe, _ = engine.entry_of_spec(sp)
			if !check_xml_arrays_schema_binding(file_o, sp, p, stderr_w) {
				input_view_release(&v)
				_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
				return EXIT_USAGE, true, false, false
			}
		}
		saved_xml_desc := sh.xml_schema_desc
		defer sh.xml_schema_desc = saved_xml_desc
		sh.xml_schema_desc = nil
		if file_o.xml_arrays == .Schema && file_o.schema_file != "" {
			if !has_cfg_rules && file_o.schema_file == o.schema_file && saved_xml_desc != nil {
				sh.xml_schema_desc = saved_xml_desc
			} else if .Xml_Arrays in fe.caps && xml_sc_cache != nil {
				fsc, fsc_ok := schema_cache_get(xml_sc_cache, file_o, file_o.schema_file, stderr_w, stdin_override, strict_ddl_checks = false)
				if !fsc_ok {
					input_view_release(&v)
					_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
					return EXIT_USAGE, true, false, false
				}
				sh.xml_schema_desc = fsc.description
			}
		}
		if fr == .Seq && !file_o.skip_bad && !file_o.stream_errors && !seq_has_valid_leading_rs(b) {
			_ = out_stream_flush(osink)
			_ = report_seq_missing_rs(stderr_w, disp)
			input_view_release(&v)
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return EXIT_USAGE, true, false, false
		}
		size_hint := i64(len(b)) if single_total_paths else i64(0)
		cur_runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, file_o, size_hint) if (runner == nil && parallel_allowed && lazy_pool != nil && len(b) >= parallel_min_bytes) else runner
		bad_ctx: Quarantine_Bad_Ctx
		res, pcode := exec_query_on_bytes(file_o, cfg, plan, sh, worker, osink, emit, qw, cur_runner, b, disp, sp, fr, file_idx, 1, &bad_ctx, pin, stderr_w, alloc, xml_transcoded = v.transcoded, probed = probed)
		if pcode != EXIT_OK {
			input_view_release(&v)
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return pcode, false, false, true
		}
		fcode = handle_shared_result(file_o, sh, res, disp, b, sp, stderr_w, alloc)
		if sh.lang == .Sql && sh.sql_prog != nil && sh.sql_prog.exec_mode == .Pipeline && (res.err == .None || res.err == .Stopped) && !osink.failed {
			if cfg.to_tabular && !ensure_tab_writer(file_o, cfg, worker, osink, alloc) {
				fcode = EXIT_RUNTIME
			} else {
				if _, fee := stury.session_finish_sql_pipeline(worker, emit, disp); fee != .None && fee != .Stopped {
					_ = out_stream_flush(osink)
					fcode = handle_shared_result(file_o, sh, {err = fee}, disp, b, sp, stderr_w, alloc)
				} else {
					fcode = finalize_shared_status(file_o, sh, osink, stderr_w)
				}
			}
		}
		input_view_release(&v)
		if res.err == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK))
			return fcode, false, true, false
		}
		if res.bad_records > 0 && file_o.skip_bad {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: %s: %d bad record%s skipped\n", disp, res.bad_records, "" if res.bad_records == 1 else "s")
			}
			if fcode < EXIT_RUNTIME { fcode = EXIT_RUNTIME }
		}
	}

	flush_file := (fcode == EXIT_OK || (o.exit_status && fcode == EXIT_FALSY)) && !file_open_err
	if tcode := finish_query_writers(worker, osink, stderr_w, alloc, flush_render = flush_file, flush_columnar = !cfg.to_columnar); tcode != EXIT_OK && fcode == EXIT_OK {
		fcode = tcode
	}
	if flush_file && (fcode == EXIT_OK || (o.exit_status && fcode == EXIT_FALSY)) {
		flush_dropped_facts(o, cfg, stderr_w, "<stdin>" if p == "-" else p)
	}
	return fcode, file_open_err, false, false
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
) -> (code: int, handled: bool) {
	wave_cap := min(len(paths), (runner.threads + 1) * 4)
	if wave_cap < 2 { return EXIT_OK, false }

	guard: Locked_Allocator
	lalloc := locked_allocator_of(&guard, alloc)
	defer locked_allocator_destroy(&guard)

	slots, serr := make([]Each_File_Slot, wave_cap, lalloc)
	if serr != nil { return EXIT_OK, false }
	inited := 0
	cleanup_slots :: proc(slots: []Each_File_Slot, count: int, lalloc: runtime.Allocator) {
		for i in 0 ..< count {
			s := &slots[i]
			if s.worker != nil { free_query_worker(s.worker) }
			if s.sh != nil { shared_query_destroy(s.sh) }
			bytes.buffer_destroy(&s.out_buf)
			strings.builder_destroy(&s.err_sb)
		}
		delete(slots, lalloc)
	}
	for k in 0 ..< wave_cap {
		s := &slots[k]
		s.file_o = o^
		s.file_o.threads = 1
		s.cfg = cfg^
		s.cfg.colors_owned = {}
		s.cfg.dropped_facts_bits = 0
		bytes.buffer_init_allocator(&s.out_buf, 0, 0, lalloc)
		s.err_sb = strings.builder_make(lalloc)
		out_stream_init(&s.osink, bytes.buffer_to_stream(&s.out_buf), false, cfg.color)
		out_stream_query_cap_init(&s.osink, o.budget.memory, 0)
		slot_sh := shared_query_init_jq_borrowed(sh, &s.file_o, &s.cfg, jq_plan, &s.osink, strings.to_writer(&s.err_sb), lalloc)
		if slot_sh == nil || slot_sh.init_oom {
			if slot_sh != nil { shared_query_destroy(slot_sh) }
			bytes.buffer_destroy(&s.out_buf)
			strings.builder_destroy(&s.err_sb)
			cleanup_slots(slots, inited, lalloc)
			return EXIT_OK, false
		}
		slot_w, wok := new_query_worker(slot_sh, slot_sh.locked_alloc, true)
		if !wok || slot_w == nil {
			shared_query_destroy(slot_sh)
			bytes.buffer_destroy(&s.out_buf)
			strings.builder_destroy(&s.err_sb)
			cleanup_slots(slots, inited, lalloc)
			return EXIT_OK, false
		}
		slot_sh.serial_worker = slot_w
		s.sh = slot_sh
		s.worker = slot_w
		inited += 1
	}
	defer cleanup_slots(slots, inited, lalloc)

	Each_Files_Job :: struct {
		cfg:            ^Render_Config,
		plan:           ^query.Plan,
		slots:          []Each_File_Slot,
		stdin_override: Maybe([]u8),
		show_labels:    bool,
		lalloc:         runtime.Allocator,
	}

	run_slot :: proc(arg: rawptr, k: int) {
		j := (^Each_Files_Job)(arg)
		s := &j.slots[k]
		err_w := strings.to_writer(&s.err_sb)
		emit := engine.Emitter{fn = out_sink_emit, data = &s.osink}
		dummy_pin: Plan_Pin_State
		s.fcode, s.open_err, s.halted, _ = run_jq_each_one_file(
			&s.file_o, &s.cfg, j.plan, s.sh, s.worker, &s.osink, emit, &s.dummy_qw, &dummy_pin,
			s.path, j.show_labels, j.stdin_override, nil, nil, nil, nil, false, 0, false, err_w, j.lalloc,
			file_idx = s.file_idx,
		)
		if !out_stream_flush(&s.osink) || s.osink.failed {
			s.io_fatal = true
		}
	}

	job := Each_Files_Job{
		cfg            = cfg,
		plan           = plan,
		slots          = slots,
		stdin_override = stdin_override,
		show_labels    = show_labels,
		lalloc         = lalloc,
	}

	has_open_err, worst := false, EXIT_OK
	for base := 0; base < len(paths); base += wave_cap {
		wave_n := min(len(paths) - base, wave_cap)
		for k in 0 ..< wave_n {
			s := &slots[k]
			bytes.buffer_reset(&s.out_buf)
			strings.builder_reset(&s.err_sb)
			s.osink.failed, s.osink.io_err, s.osink.cursor, s.osink.total_written, s.osink.open_line, s.osink.last_byte = false, .None, 0, 0, false, 0
			s.osink.output_exceeded, s.osink.reported = false, false
			out_stream_query_cap_init(&s.osink, o.budget.memory, 0)
			s.path = paths[base + k]
			s.file_idx = base + k
			s.fcode, s.open_err, s.halted, s.io_fatal = EXIT_OK, false, false, false
		}

		tape.fan_each(runner, wave_n, run_slot, &job)

		for k in 0 ..< wave_n {
			s := &slots[k]
			if bytes.buffer_length(&s.out_buf) > 0 {
				if !out_stream_write(osink, bytes.buffer_to_bytes(&s.out_buf)) {
					return report_out_stream_error(osink, stderr_w), true
				}
			}
			if strings.builder_len(s.err_sb) > 0 && stderr_w.procedure != nil {
				_, _ = io.write_string(stderr_w, strings.to_string(s.err_sb))
			}
			if s.osink.output_exceeded {
				return report_out_stream_error(&s.osink, stderr_w), true
			}
			if s.io_fatal || osink.failed {
				return report_out_stream_error(osink, stderr_w), true
			}
			if s.halted {
				return s.fcode, true
			}
			if s.open_err { has_open_err = true }
			worst = max(worst, s.fcode)
		}
	}
	return EXIT_USAGE if has_open_err else worst, true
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
) -> int {
	show_labels := !o.no_filename
	has_cfg_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0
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
			if pcode, handled := run_jq_each_files_parallel(o, cfg, plan, jq_plan, sh, osink, paths, stdin_override, par_runner, show_labels, stderr_w, alloc); handled {
				return pcode
			}
		}
	}

	has_open_err, worst := false, EXIT_OK
	runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o) if (parallel_allowed && (base_runner != nil || (o.threads > 1 && (o.explain || o.plan_out != "" || o.plan_file != "")))) else nil

	for p, pidx in paths {
		fcode, file_open_err, halted, pin_failed := run_jq_each_one_file(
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
		worst = max(worst, fcode)
		if osink.failed { return report_out_stream_error(osink, stderr_w) }
	}
	if cfg.to_columnar {
		flush_all_col := !has_open_err && (worst == EXIT_OK || (o.exit_status && worst == EXIT_FALSY))
		if tcode := finish_query_writers(worker, osink, stderr_w, alloc, flush_render = flush_all_col, flush_columnar = true); tcode != EXIT_OK && worst == EXIT_OK {
			worst = tcode
		}
	}
	osink.file_label = ""
	sh.each_join_label = ""
	return EXIT_USAGE if has_open_err else worst
}
