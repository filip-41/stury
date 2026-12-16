package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:host"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/schema"
import "stury:stury"

// Finalization and error reporting.

@(private)
finalize_shared_status :: proc(o: ^Options, sh: ^Shared_Query_State, osink: ^Out_Stream, stderr_w: io.Writer) -> int {
	if osink != nil && osink.failed { return report_out_stream_error(osink, stderr_w) }
	flush_deferred_errs(sh, osink, stderr_w)
	if o.explain && o.where_mode && stderr_w.procedure != nil && sync.atomic_exchange(&sh.where_used_fallback, 0) != 0 {
		sync.mutex_lock(&sh.stderr_lock)
		_, _ = io.write_string(stderr_w, "where: computed value (record-level origin)\n")
		sync.mutex_unlock(&sh.stderr_lock)
	}
	sync.mutex_guard(&sh.merge_lock)
	m := &sh.merge
	if sh.serial_worker != nil && sh.serial_worker.has_ok_rec {
		if !m.has_last_rec || !stury.order_key_lt(sh.serial_worker.max_ok_key, m.last_rec_key) {
			m.has_last_rec, m.last_rec_key, m.last_was_err = true, sh.serial_worker.max_ok_key, false
		}
		sh.serial_worker.has_ok_rec = false
	}
	if m.has_err {
		switch m.err_kind {
		case .None, .Stopped:
		case .Halted:
			sync.mutex_unlock(&sh.merge_lock)
			code := emit_halt_outcome(sh, sh.serial_worker, osink, stderr_w)
			sync.mutex_lock(&sh.merge_lock)
			return code
		case .No_Memory:
			if stderr_w.procedure != nil {
				if m.err_msg != "" {
					if sync.atomic_load(&sh.budget_guard.exceeded) != 0 || o.budget.memory > 0 {
						fmt.wprintf(stderr_w, "stury: budget exceeded: %s%s\n", m.err_msg, budget_flag_hint(o.budget, m.err_msg))
					} else {
						fmt.wprintf(stderr_w, "stury: error: %s\n", m.err_msg)
					}
				} else if sync.atomic_load(&sh.budget_guard.exceeded) != 0 || o.budget.memory > 0 {
					fmt.wprintln(stderr_w, "stury: budget exceeded: Exceeds the memory limit (--max-memory)")
				} else {
					fmt.wprintln(stderr_w, "stury: error: Out of memory")
				}
			}
			return EXIT_RUNTIME
		case .Failed, .Tainted, .Read_Error, .Write_Error, .Unsupported:
			if m.err_msg != "" && stderr_w.procedure != nil {
				if m.err_query_kind == .Exceeded {
					fmt.wprintf(stderr_w, "stury: budget exceeded: %s%s\n", m.err_msg, budget_flag_hint(o.budget, m.err_msg))
				} else {
					prefix := "stury" if (sh.lang != .Jq || m.err_kind == .Write_Error || m.err_kind == .Read_Error) else "jq"
					fmt.wprintf(stderr_w, "%s: error: %s\n", prefix, m.err_msg)
				}
			}
			return EXIT_RUNTIME
		}
	}
	if m.has_last_rec && m.last_was_err {
		return EXIT_RUNTIME
	}
	if o.exit_status {
		if m.total_emitted == 0 { return EXIT_NO_OUTPUT }
		if m.last_falsy { return EXIT_FALSY }
	}
	return EXIT_OK
}

@(private)
handle_shared_result :: proc(o: ^Options, sh: ^Shared_Query_State, res: engine.Exec_Result, file: string, src: []u8, sp: engine.Spec, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if sh.osink != nil && sh.osink.output_exceeded {
		return report_out_stream_error(sh.osink, stderr_w)
	}
	switch res.err {
	case .None, .Stopped:
		return finalize_shared_status(o, sh, sh.osink, stderr_w)
	case .Halted:
		return emit_halt_outcome(sh, sh.serial_worker, sh.osink, stderr_w)
	case .Read_Error:
		rerr := res.read_err
		if rerr == nil {
			sync.mutex_lock(&sh.merge_lock)
			rerr = sh.merge.read_err
			sync.mutex_unlock(&sh.merge_lock)
		}
		if sync.atomic_load(&sh.budget_guard.exceeded) != 0 {
			if _, is_ex := rerr.(tape.Exceeded); !is_ex {
				rerr = tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}
			}
		}
		return print_tape_error(stderr_w, file, rerr, src, sp)
	case .Write_Error:
		sync.mutex_guard(&sh.merge_lock)
		if sh.merge.err_msg != "" {
			if sh.lang != .Jq { fmt.wprintf(stderr_w, "stury: error (%s): %s\n", file, sh.merge.err_msg) } else { fmt.wprintf(stderr_w, "stury: error: %s\n", sh.merge.err_msg) }
			return EXIT_RUNTIME
		}
		msg := write_error_string(res.write_err, alloc)
		fmt.wprintf(stderr_w, "stury: error: %s\n", msg)
		delete(msg, alloc)
		return EXIT_RUNTIME
	case .No_Memory:
		rerr := res.read_err
		if sync.atomic_load(&sh.budget_guard.exceeded) != 0 || o.budget.memory > 0 {
			if _, is_ex := rerr.(tape.Exceeded); !is_ex {
				rerr = tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}
			}
		} else if rerr == nil {
			rerr = runtime.Allocator_Error.Out_Of_Memory
		}
		return print_tape_error(stderr_w, file, rerr, src, sp)
	case .Failed, .Tainted, .Unsupported:
		if sync.atomic_load(&sh.budget_guard.exceeded) != 0 {
			return print_tape_error(stderr_w, file, tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, src, sp)
		}
		sync.mutex_guard(&sh.merge_lock)
		if sh.merge.err_query_kind == .Exceeded {
			msg := sh.merge.err_msg if (sh.merge.has_err && sh.merge.err_msg != "") else "Exceeds resource limit"
			fmt.wprintf(stderr_w, "stury: budget exceeded (%s): %s%s\n", file, msg, budget_flag_hint(o.budget, msg))
			return EXIT_RUNTIME
		}
		if sh.lang == .Jsonpath {
			if sh.merge.err_msg != "" {
				fmt.wprintf(stderr_w, "stury: error (%s): %s\n", file, sh.merge.err_msg)
			} else if res.err == .Tainted {
				fmt.wprintf(stderr_w, "stury: error (%s): partial scan did not load a required field\n", file)
			} else {
				fmt.wprintf(stderr_w, "stury: jsonpath runtime error (%s)\n", file)
			}
		} else if sh.lang == .Sql {
			if sh.merge.err_msg != "" {
				fmt.wprintf(stderr_w, "stury: sql error (%s): %s\n", file, sh.merge.err_msg)
			} else if res.err == .Tainted {
				fmt.wprintf(stderr_w, "stury: sql error (%s): partial scan did not load a required field\n", file)
			} else {
				fmt.wprintf(stderr_w, "stury: sql runtime error (%s)\n", file)
			}
		} else {
			msg := sh.merge.err_msg if (sh.merge.has_err && sh.merge.err_msg != "") else ("partial scan did not load a required field" if res.err == .Tainted else "execution failed")
			fmt.wprintf(stderr_w, "jq: error (at %s): %s\n", file, msg)
		}
		return EXIT_RUNTIME
	}
	return EXIT_RUNTIME
}

// ---- Top-level query entry point (jq, JSONPath, and SQL)

@(private)
build_render_config :: proc(o: ^Options, allow_color: bool, stderr_w: io.Writer, alloc: runtime.Allocator, parse_colors_always := false) -> Render_Config {
	to_e, to_ok := engine.entry_of_spec(o.to_spec)
	is_json_lines := o.has_to && o.to_render == .None && to_ok && to_e.id == .Json && o.to_framing == .Lines
	is_json_seq := o.has_to && o.to_render == .None && to_ok && to_e.id == .Json && o.to_framing == .Seq
	is_xml_root := o.has_to && o.to_render == .None && to_ok && to_e.family == .Xml && o.xml_root != ""
	each_compact := o.each && !o.no_filename && !o.indent_set && !o.tab
	cfg := Render_Config{
		raw              = o.raw,
		join             = o.join,
		raw0             = o.raw0,
		compact          = o.compact || is_json_lines || each_compact,
		tab              = o.tab && !is_json_lines,
		indent           = 0 if (is_json_lines || each_compact) else o.indent,
		sort_keys        = o.sort_keys,
		ascii            = o.ascii,
		seq              = o.seq || is_json_seq,
		no_fast_json     = o.dups != .Default && o.dups != .Last,
		dedup_all        = o.dups == .All,
		color            = allow_color && !(o.has_to && (o.to_render != .None || to_e.id != .Json || o.to_jcs)),
		colors           = DEFAULT_COLORS,
		to_spec          = o.to_spec,
		to_framing       = o.to_framing,
		to_name          = o.to_name,
		to_render        = o.to_render,
		to_jcs           = o.to_jcs,
		to_non_json      = o.has_to && o.to_render == .None && !to_e.tabular && .Columnar_Buffered_Write not_in to_e.caps && !is_xml_root && (o.to_jcs || !(to_e.id == .Json && (o.to_framing == .Single || o.to_framing == .Lines || o.to_framing == .Seq))),
		to_tabular       = o.has_to && to_ok && to_e.tabular,
		to_columnar      = o.has_to && to_ok && (.Columnar_Buffered_Write in to_e.caps || is_xml_root),
		one_doc          = (o.has_to && to_ok && .Single_Doc_Write in to_e.caps && !is_xml_root) || o.to_jcs,
		grow_header      = o.grow_header,
		write_opts       = make_write_opts(o, o.to_spec, o.indent),
		render_opts      = cli_render_opts(o),
		dsv_out          = o.dsv_out,
		guard_non_finite = .Non_Finite not_in o.json_tolerate,
	}
	if cfg.color || parse_colors_always {
		if spec_env, spec_own, has_c := env_lookup_fast("JQ_COLORS", alloc); has_c {
			defer if spec_own { delete(spec_env, alloc) }
			c, co, cok := parse_jq_colors(spec_env, alloc)
			if !cok && stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "Failed to set $JQ_COLORS")
			}
			cfg.colors, cfg.colors_owned = c, co
		}
	}
	cfg.target_facts = target_facts_of(o, &cfg)
	return cfg
}

// Upfront-known query input size for the output amplification cap: the stdin override's
// length plus regular input file sizes. Streaming/pipe inputs start at 0 and grow the
// limit via `out_stream_note_input` as records are consumed.
@(private = "file")
query_preloaded_input :: proc(o: ^Options, stdin_override: Maybe([]u8), alloc: runtime.Allocator) -> u64 {
	total := u64(0)
	if !o.null_input {
		if ov, has_ov := stdin_override.?; has_ov {
			total += u64(len(ov))
		}
	}
	for p in o.files {
		if p == "-" || p == "" {
			continue
		}
		open_p, _, _ := resolve_file_sheet_fragment(o, p)
		fi, ferr := os.stat(open_p, alloc)
		if ferr != nil {
			continue
		}
		if fi.type == .Regular && fi.size > 0 {
			total += u64(fi.size)
		}
		os.file_info_delete(fi, alloc)
	}
	return total
}

@(private)
run_query :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	base_runner: ^tape.Runner,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
	fast_exit := rctx_fast_exit(rctx)
	cfg := build_render_config(o, o.color_mode == .Always, stderr_w, alloc, parse_colors_always = true)
	defer if !fast_exit { render_config_destroy(&cfg, alloc) }

	real_osink: Out_Stream
	out_stream_init_stdout(&real_osink, stdout_w, o, rctx, cfg.color)
	// Query-output amplification cap (analogous to the `fmt` cap): a small deeply nested
	// document must not produce unbounded pretty-printed stdout. The limit grows with
	// input bytes noted as they are consumed (see `out_stream_note_input` call sites).
	preloaded_input := query_preloaded_input(o, stdin_override, alloc)
	out_stream_query_cap_init(&real_osink, o.budget.memory, preloaded_input)
	stage_one_doc := cfg.one_doc && !o.follow
	one_doc_budget: Verb_Budget
	one_doc_alloc := verb_budget_init(&one_doc_budget, alloc, o.budget.memory if stage_one_doc else 0)
	defer verb_budget_destroy(&one_doc_budget, fast_exit)
	one_doc_buf: bytes.Buffer
	one_doc_osink: Out_Stream
	target_osink := &real_osink
	if stage_one_doc {
		init_cap := int(min(u64(256), o.budget.memory)) if o.budget.memory > 0 else 256
		bytes.buffer_init_allocator(&one_doc_buf, 0, init_cap, one_doc_alloc)
		out_stream_init(&one_doc_osink, bytes.buffer_to_stream(&one_doc_buf), false, cfg.color)
		out_stream_query_cap_init(&one_doc_osink, o.budget.memory, preloaded_input)
		one_doc_osink.budget_exceeded = &one_doc_budget.guard.exceeded if one_doc_budget.active else nil
		target_osink = &one_doc_osink
	}
	defer if stage_one_doc && !fast_exit { bytes.buffer_destroy(&one_doc_buf) }

	code := run_query_into(o, &cfg, target_osink, stdin_override, stderr_w, base_runner, alloc, fast_exit, rctx)
	if stage_one_doc {
		if code == EXIT_OK || (o.exit_status && code == EXIT_FALSY) || (o.skip_bad && code == EXIT_RUNTIME && rctx_commit_on_skip_bad(rctx)) {
			if !out_stream_flush(&one_doc_osink) {
				return report_out_stream_error(&one_doc_osink, stderr_w)
			}
			// The staging sink may have raised its limit from noted input bytes; mirror
			// that on the real sink so the final copy is judged by the same limit.
			real_osink.input_bytes, real_osink.input_preloaded = one_doc_osink.input_bytes, one_doc_osink.input_preloaded
			real_osink.output_limit, real_osink.output_from_mem = one_doc_osink.output_limit, one_doc_osink.output_from_mem
			if bytes.buffer_length(&one_doc_buf) > 0 && !out_stream_bytes(&real_osink, bytes.buffer_to_bytes(&one_doc_buf)) {
				return report_out_stream_error(&real_osink, stderr_w)
			}
		}
		if !out_stream_flush(&real_osink) {
			return report_out_stream_error(&real_osink, stderr_w)
		}
	}
	return code
}

@(private = "file")
run_query_into :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	osink: ^Out_Stream,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	base_runner: ^tape.Runner,
	alloc: runtime.Allocator,
	fast_exit: bool,
	rctx: ^Run_Ctx = nil,
) -> int {
	to_e, to_ok := engine.entry_of_spec(o.to_spec)

	if o.xpath || o.css {
		return run_xpath_css_query(o, cfg, osink, stdin_override, stderr_w, base_runner, alloc, fast_exit)
	}

	jq_prog: ^jq.Program
	jq_plan: jq.Plan
	jp_prog: ^stury.Jsonpath_Program
	sql_prog: ^stury.Sql_Program
	plan_ptr: ^query.Plan
	sh: ^Shared_Query_State

	if o.jsonpath {
		jp_ok: bool
		jp_code: int
		jp_prog, jp_ok, jp_code = compile_jsonpath_cmd(o, o.filter, stderr_w, alloc, stdin_override = stdin_override)
		if !jp_ok { return jp_code }
		plan_ptr = &jp_prog.plan
		sh = shared_query_init_jsonpath(o, cfg, jp_prog, osink, stderr_w, alloc)
	} else if o.sql {
		sql_ok: bool
		sql_code: int
		sql_prog, sql_ok, sql_code = compile_sql_cmd(o, o.filter, stderr_w, alloc, stdin_override = stdin_override)
		if !sql_ok { return sql_code }
		plan_ptr = &sql_prog.plan
		serr: string
		sh, serr = shared_query_init_sql(o, cfg, sql_prog, osink, stderr_w, alloc)
		if serr != "" {
			stury.sql_destroy(sql_prog)
			fmt.wprintf(stderr_w, "stury: error: %s\n", serr)
			delete(serr, alloc)
			return EXIT_USAGE
		}
	} else {
		cok: bool
		ccode: int
		jq_prog, cok, ccode = compile_jq_cmd(o, stderr_w, alloc, stdin_override)
		if !cok { return ccode }
		aopts := jq.Analyze_Options{null_input = o.null_input, slurp = o.slurp, raw_input = o.raw_input, stream = o.stream, materialize_each = true}
		if len(o.with_sources) > 0 {
			ext_names := make([]string, len(o.with_sources), alloc)
			for ws, i in o.with_sources { ext_names[i] = ws.name }
			jq_plan, _ = jq.analyze_plan_with_vars(jq_prog, ext_names, aopts, alloc)
			delete(ext_names, alloc)
		} else {
			jq_plan = jq.analyze(jq_prog, aopts, alloc)
		}
		plan_ptr = &jq_plan.contract
		serr: string
		sh, serr = shared_query_init_jq(o, cfg, jq_prog, &jq_plan, osink, stderr_w, alloc)
		if serr != "" {
			jq.destroy_plan(&jq_plan)
			jq.destroy_program(jq_prog)
			fmt.wprintf(stderr_w, "stury: error: %s\n", serr)
			delete(serr, alloc)
			return EXIT_USAGE
		}
	}
	defer if !fast_exit {
		shared_query_destroy(sh)
		if o.jsonpath { stury.jsonpath_destroy(jp_prog) } else if o.sql { stury.sql_destroy(sql_prog) } else { jq.destroy_plan(&jq_plan); jq.destroy_program(jq_prog) }
	}

	xml_sc_cache: Schema_Cache
	schema_cache_init(&xml_sc_cache, alloc)
	defer if !fast_exit { schema_cache_destroy(&xml_sc_cache) }
	base_xml_sc: ^schema.Compiled
	if o.xml_arrays == .Schema && o.schema_file != "" {
		sc_ok: bool
		base_xml_sc, sc_ok = schema_cache_get(&xml_sc_cache, o, o.schema_file, stderr_w, stdin_override, strict_ddl_checks = false)
		if !sc_ok { return EXIT_USAGE }
		sh.xml_schema_desc = base_xml_sc.description
	} else if o.schema_file != "" && o.has_to && to_ok && (to_e.family == .Parquet || to_e.family == .Arrow) {
		out_sc_o := o^
		out_sc_o.schema_as_array = true
		out_sc, sc_ok := schema_cache_get(&xml_sc_cache, &out_sc_o, o.schema_file, stderr_w, stdin_override, strict_ddl_checks = true)
		if !sc_ok { return EXIT_USAGE }
		sh.out_schema = out_sc
	}
	sh.rctx = rctx

	to_is_yaml := o.has_to && to_ok && to_e.family == .Yaml
	sql_budget_serial := o.sql && sql_prog != nil && sql_prog.exec_mode == .Pipeline && (o.budget.steps > 0 || o.budget.memory > 0)
	sql_par_merge := o.sql && stury.sql_is_parallel_merge_pipeline(sql_prog)
	parallel_allowed := o.threads != 1 && !sql_budget_serial && (!cfg.to_tabular || sql_par_merge || can_direct_tabular(o, cfg, o.to_spec)) && !cfg.one_doc && !cfg.to_columnar && !to_is_yaml && cfg.to_render == .None && !o.unbuffered && !o.skip_bad && o.quarantine == ""
	parallel_min_bytes := parallel_min_bytes_of(o)
	lazy_pool: host.Pool
	has_lazy_pool := false
	defer if has_lazy_pool { host.pool_destroy(&lazy_pool) }

	if !o.jsonpath && (len(o.with_sources) > 0 || plan_has_uri_aux(plan_ptr) || (o.sql && plan_has_uri_aux(&sql_prog.doc_plan))) {
		aux_plan := &sql_prog.doc_plan if (o.sql && plan_has_uri_aux(&sql_prog.doc_plan)) else plan_ptr
		has_dash_file := false
		for f in o.files {
			if f == "-" { has_dash_file = true; break }
		}
		main_reads_stdin := has_dash_file || (len(o.files) == 0 && !o.walked && !o.null_input && (!o.sql || stury.sql_uses_main_input(sql_prog)))
		if acode := load_shared_aux(sh, o, aux_plan, stderr_w, alloc, stdin_override = stdin_override, main_reads_stdin = main_reads_stdin, base_runner = base_runner, lazy_pool = &lazy_pool, has_lazy_pool = &has_lazy_pool, parallel_min_bytes = parallel_min_bytes); acode != EXIT_OK { return acode }
		if o.sql && sh.has_aux && (sql_prog.exec_mode == .Row_Stream_With_Aux || stury.sql_is_parallel_pipeline(sql_prog)) {
			stury.session_build_sql_join_cache(&sh.session, alloc)
		}
		for av in sh.aux_views {
			out_stream_note_input(osink, u64(len(av.data)))
		}
	}

	worker, wok := new_query_worker(sh, sh.locked_alloc, true)
	if !wok {
		if sh.session.merge.has_err && sh.session.merge.err_msg != "" {
			fmt.wprintf(stderr_w, "stury: error: %s\n", sh.session.merge.err_msg)
		} else {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
		}
		return EXIT_RUNTIME
	}
	sh.serial_worker = worker
	defer if !fast_exit { free_query_worker(worker) }

	pin: Plan_Pin_State
	if !plan_pin_init(&pin, o, stderr_w, alloc) { return EXIT_USAGE }
	defer if !fast_exit { plan_pin_destroy(&pin) }

	qw: Quarantine_Writer
	if (!o.jsonpath || o.follow) && o.quarantine != "" && !quarantine_open(&qw, o.quarantine, stderr_w, alloc, len(o.redact_paths) > 0) { return EXIT_USAGE }
	defer quarantine_close(&qw, stderr_w)

	paths := input_paths_or_stdin(o)
	runner := ensure_lazy_pool(base_runner, &lazy_pool, &has_lazy_pool, o) if (parallel_allowed && (base_runner != nil || (o.threads > 1 && (o.explain || o.plan_out != "" || o.plan_file != "")))) else nil
	emit := engine.Emitter{fn = out_sink_emit, data = osink}

	if o.explain && o.config_affected && o.project_config != nil && o.project_config.loaded {
		explain_print_config_header(stderr_w, o.project_config)
	}

	if o.follow {
		return run_follow_query(o, cfg, plan_ptr, sh, worker, osink, emit, &qw, &pin, stderr_w, alloc)
	}

	csv_hint_emitted := false
	sql_static_num_cmp := o.sql && stury.sql_has_field_num_cmp(sql_prog)

	if o.sql && (o.null_input || !stury.sql_uses_main_input(sql_prog)) {
		sql_null_dec: engine.Decision
		defer_sql_pin := o.explain_analyze && pin.out_path != ""
		if o.explain || o.plan_out != "" || o.plan_file != "" {
			sql_null_dec = engine.decide(&sql_prog.doc_plan, engine.spec_of_id(.Json), .Single, {where_mode = needs_provenance(o)})
			if o.explain {
				exp := engine.explain(&sql_prog.doc_plan, &sql_null_dec, alloc)
				defer delete(exp, alloc)
				_, _ = io.write_string(stderr_w, exp)
			}
			if o.plan_out != "" || o.plan_file != "" {
				if pcode := plan_pin_apply(&pin, &sql_null_dec, stderr_w, alloc, defer_write = defer_sql_pin); pcode != EXIT_OK {
					return flush_and_teardown(worker, osink, stderr_w, alloc, pcode, false)
				}
			}
		}
		disp := "<sql>"
		if o.null_input {
			disp = "<null>"
		} else if sql_prog.stmt != nil && sql_prog.stmt.from.is_uri && sql_prog.stmt.from.name != "" {
			disp = sql_prog.stmt.from.name
		} else if len(sql_prog.doc_plan.aux) == 1 && sql_prog.doc_plan.aux[0].is_uri {
			disp = sql_prog.doc_plan.aux[0].name
		}
		sql_t0: time.Tick
		if o.explain_analyze { sql_t0 = time.tick_now() }
		_ = take_dropped_facts(cfg)
		cfg.watch_dropped_facts = watch_facts_for(o, cfg, nil, aux_set_source_facts(sh))
		cw_extra(worker).file_name = disp
		meta := engine.Record_Meta{file_path = "<null>" if o.null_input else disp}
		if cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, osink, alloc) {
			if eval_budget_exceeded(sh) {
				_ = handle_shared_result(o, sh, {err = .No_Memory}, disp, nil, engine.spec_of_id(.Json), stderr_w, alloc)
			}
			return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_RUNTIME, false)
		}
		ee := stury.session_eval_sql_value(worker, query.NULL, false, meta, emit)
		if ee == .None && sql_prog.exec_mode == .Pipeline {
			ex := cw_extra(worker)
			_, ee = stury.session_finish_sql_pipeline(worker, emit, ex.file_name if ex != nil else "")
		}
		if o.explain_analyze {
			sql_stats := engine.Exec_Stats{
				source          = disp,
				records_matched = sh.merge.total_emitted,
				elapsed_ms      = time.duration_milliseconds(time.tick_since(sql_t0)),
			}
			explain_analyze_print(stderr_w, &sql_stats, alloc)
			if defer_sql_pin {
				if pcode := plan_pin_write(&pin, &sql_null_dec, &sql_stats, stderr_w, alloc); pcode != EXIT_OK {
					return flush_and_teardown(worker, osink, stderr_w, alloc, pcode, false)
				}
			}
		}
		if ee != .None && ee != .Stopped {
			_ = out_stream_flush(osink)
			fcode := handle_shared_result(o, sh, {err = ee}, disp, nil, engine.spec_of_id(.Json), stderr_w, alloc)
			return flush_and_teardown(worker, osink, stderr_w, alloc, fcode, false)
		}
		if tcode := finish_query_writers(worker, osink, stderr_w, alloc, flush_render = true); tcode != EXIT_OK {
			if osink.failed || !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
			return tcode
		}
		if !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
		final_code := finalize_shared_status(o, sh, osink, stderr_w)
		if final_code == EXIT_OK || (o.exit_status && final_code == EXIT_FALSY) {
			flush_dropped_facts(o, cfg, stderr_w, disp)
			maybe_emit_sql_csv_infer_hint(o, sh, worker, false, sql_static_num_cmp, &csv_hint_emitted, stderr_w)
		}
		return final_code
	}

	has_cfg_rules := has_project_rules(o)
	want_tty_hint := should_emit_tty_field_hint(o) && stderr_w.procedure != nil && !o.jsonpath && !o.sql && len(jq_plan.contract.main.paths) > 0
	if want_tty_hint {
		sh.track_exit_status = true
	}
	want_csv_hint := should_emit_csv_infer_hint(o) && stderr_w.procedure != nil &&
		((!o.jsonpath && !o.sql && jq.program_has_field_num_cmp(jq_prog)) || sql_static_num_cmp)
	if o.sample > 0 {
		code := run_sampled_query(o, cfg, sh, worker, osink, emit, &qw, paths, stdin_override, stderr_w, alloc, &xml_sc_cache, want_csv_hint, &csv_hint_emitted, rctx)
		if o.sql && (code == EXIT_OK || (o.exit_status && code == EXIT_FALSY)) {
			any_tab := false
			for p in paths {
				psp, _ := detect_file_spec(o, p, alloc)
				if pfe, pok := engine.entry_of_spec(psp); pok && pfe.tabular {
					any_tab = true
					break
				}
			}
			maybe_emit_sql_csv_infer_hint(o, sh, worker, any_tab, sql_static_num_cmp, &csv_hint_emitted, stderr_w)
		}
		return EXIT_USAGE if qw.write_failed else code
	}
	if o.each {
		code := run_jq_each_files(o, cfg, plan_ptr, &jq_plan if (!o.jsonpath && !o.sql) else nil, sh, worker, osink, emit, &qw, &pin, paths, stdin_override, base_runner, &lazy_pool, &has_lazy_pool, parallel_allowed, parallel_min_bytes, stderr_w, alloc, &xml_sc_cache, rctx)
		if osink.failed || !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
		return EXIT_USAGE if qw.write_failed else code
	}
	if !o.jsonpath && !o.sql {
		if o.null_input {
			has_in_files := len(o.files) > 0 || o.walked || (.Inputs in jq_plan.serial) || (.Position in jq_plan.serial)
			hpaths := paths if (has_in_files && (len(o.files) > 0 || o.walked)) else (STDIN_FALLBACK_PATHS[:] if (.Inputs in jq_plan.serial) else nil)
			_ = take_dropped_facts(cfg)
			null_extra := aux_set_source_facts(sh)
			if !o.raw_input && len(hpaths) > 0 {
				null_extra += paths_source_facts(o, hpaths, alloc)
			}
			cfg.watch_dropped_facts = watch_facts_for(o, cfg, nil, null_extra)
			ee, ncode, oerr, pfail := run_null_input(o, cfg, plan_ptr, sh, worker, osink, emit, &qw, &pin, hpaths, stdin_override, runner, stderr_w, alloc, &xml_sc_cache)
			if pfail { return ncode }
			flush_null := (ee == .None || (ee == .Halted && worker.halt_code == 0)) && !oerr
			code := flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_USAGE if oerr else ncode, flush_null)
			if flush_null && (code == EXIT_OK || (o.exit_status && code == EXIT_FALSY)) {
				disp0 := "<stdin>" if (len(hpaths) == 0 || hpaths[0] == "-") else hpaths[0]
				flush_dropped_facts(o, cfg, stderr_w, disp0)
			}
			return EXIT_USAGE if qw.write_failed else code
		}
		if !o.slurp && (.Inputs in jq_plan.serial) {
			_ = take_dropped_facts(cfg)
			sp0, _ := detect_file_spec(o, paths[0] if len(paths) > 0 else "-", alloc)
			inp_extra := aux_set_source_facts(sh) + (paths_source_facts(o, paths, alloc) if !o.raw_input else {})
			cfg.watch_dropped_facts = watch_facts_for(o, cfg, nil, inp_extra)
			code := run_jq_inputs_loop(o, cfg, plan_ptr, sh, worker, osink, emit, &qw, &pin, paths, stdin_override, runner, stderr_w, alloc, &xml_sc_cache, rctx = rctx)
			flush_inp := code == EXIT_OK || (o.exit_status && code == EXIT_FALSY) || (o.skip_bad && code == EXIT_RUNTIME && rctx_commit_on_skip_bad(rctx))
			code = flush_and_teardown(worker, osink, stderr_w, alloc, code, flush_inp)
			if code == EXIT_OK || (o.exit_status && code == EXIT_FALSY) {
				disp0 := "<stdin>" if (len(paths) == 0 || paths[0] == "-") else paths[0]
				flush_dropped_facts(o, cfg, stderr_w, disp0)
			}
			if want_csv_hint && code == EXIT_OK && len(paths) > 0 {
				maybe_emit_csv_infer_hint(o, sp0, true, &csv_hint_emitted, stderr_w)
			}
			return EXIT_USAGE if qw.write_failed else code
		}
		if o.raw_input || o.slurp || o.stream {
			_ = take_dropped_facts(cfg)
			sp0, _ := detect_file_spec(o, paths[0] if len(paths) > 0 else "-", alloc)
			spec_extra := aux_set_source_facts(sh) + (paths_source_facts(o, paths, alloc) if !o.raw_input else {})
			cfg.watch_dropped_facts = watch_facts_for(o, cfg, nil, spec_extra)
			code := run_jq_special(o, cfg, plan_ptr, sh, worker, osink, emit, &qw, &pin, paths, stdin_override, runner, stderr_w, alloc, &xml_sc_cache, rctx = rctx)
			flush_sp := code == EXIT_OK || (o.exit_status && code == EXIT_FALSY) || (o.skip_bad && code == EXIT_RUNTIME && rctx_commit_on_skip_bad(rctx))
			code = flush_and_teardown(worker, osink, stderr_w, alloc, code, flush_sp)
			if code == EXIT_OK || (o.exit_status && code == EXIT_FALSY) {
				disp0 := "<stdin>" if (len(paths) == 0 || paths[0] == "-") else paths[0]
				flush_dropped_facts(o, cfg, stderr_w, disp0)
			}
			if want_csv_hint && code == EXIT_OK && len(paths) > 0 {
				maybe_emit_csv_infer_hint(o, sp0, true, &csv_hint_emitted, stderr_w)
			}
			return EXIT_USAGE if qw.write_failed else code
		}
		if len(paths) == 1 && paths[0] == "-" && stdin_override == nil && !o.xinclude {
			first_rec: [dynamic]u8
			if want_tty_hint { first_rec.allocator = alloc }
			defer delete(first_rec)
			if handled, bad_s, scode := stream_stdin_delim(o, cfg, plan_ptr, worker, osink, emit, &qw, &pin, stderr_w, alloc, &first_rec if want_tty_hint else nil, runner, base_runner, &lazy_pool, &has_lazy_pool, parallel_allowed); handled {
				scode = flush_and_teardown(worker, osink, stderr_w, alloc, scode, scode == EXIT_OK)
				if qw.write_failed { return EXIT_USAGE }
				if scode != EXIT_OK {
					if want_tty_hint && len(first_rec) > 0 && sh.merge.err_kind == .Failed {
						sp_in, fr_in := detect_file_spec(o, "-")
						emit_tty_field_hint(jq_plan.contract.main.paths, first_rec[:], sp_in, fr_in, read_opts_of(o, sp_in, nil), stderr_w, alloc)
					}
					return scode
				}
				if bad_s && o.skip_bad {
					rctx_set_commit_on_skip_bad(rctx)
					return EXIT_RUNTIME
				}
				final_code := finalize_shared_status(o, sh, osink, stderr_w)
				if want_tty_hint && len(first_rec) > 0 && ((final_code == EXIT_OK && sh.merge.total_emitted > 0 && sh.merge.last_falsy) || (final_code == EXIT_RUNTIME && sh.merge.last_was_err)) {
					sp_in, fr_in := detect_file_spec(o, "-")
					emit_tty_field_hint(jq_plan.contract.main.paths, first_rec[:], sp_in, fr_in, read_opts_of(o, sp_in, nil), stderr_w, alloc)
				}
				if want_csv_hint && final_code == EXIT_OK {
					sp_in, _ := detect_file_spec(o, "-")
					maybe_emit_csv_infer_hint(o, sp_in, true, &csv_hint_emitted, stderr_w)
				}
				return final_code
			}
		}

		// Check `.Files_Parallel` eligibility when multiple homogeneous regular files are passed.
		par_sp0, _ := detect_file_spec(o, paths[0] if len(paths) > 0 else "-", alloc)
		if !has_cfg_rules && !(o.xml_arrays == .Schema && o.schema_file == "") && watch_facts_for(o, cfg, par_sp0, aux_set_source_facts(sh)) == {} {
			if pcode, handled := try_run_files_parallel(o, cfg, plan_ptr, sh, worker, osink, emit, &pin, paths, stdin_override, base_runner, &lazy_pool, &has_lazy_pool, parallel_allowed, stderr_w, alloc, fast_exit = fast_exit); handled {
				if want_tty_hint && len(paths) > 0 && ((pcode == EXIT_OK && sh.merge.total_emitted > 0 && sh.merge.last_falsy) || (pcode == EXIT_RUNTIME && sh.merge.err_kind == .Failed)) {
					sp0, fr0 := detect_file_spec(o, paths[0])
					fe0, _ := engine.entry_of_spec(sp0)
					if v0, rok0 := read_input_view(paths[0], stdin_override, io.Writer{}, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(fe0), opts = o, spec_hint = sp0); rok0 {
						emit_tty_field_hint(jq_plan.contract.main.paths, v0.data, sp0, fr0, read_opts_of(o, sp0, nil, xml_transcoded = v0.transcoded), stderr_w, alloc)
						input_view_release(&v0)
					}
				}
				if want_csv_hint && pcode == EXIT_OK && len(paths) > 0 {
					sp0, _ := detect_file_spec(o, paths[0])
					maybe_emit_csv_infer_hint(o, sp0, true, &csv_hint_emitted, stderr_w)
				}
				return pcode
			}
		}
	} else if o.sql && o.slurp {
		_ = take_dropped_facts(cfg)
		cfg.watch_dropped_facts = watch_facts_for(o, cfg, nil, paths_source_facts(o, paths, alloc) + aux_set_source_facts(sh))
		code := run_jq_special(o, cfg, &sql_prog.doc_plan, sh, worker, osink, emit, &qw, &pin, paths, stdin_override, runner, stderr_w, alloc, &xml_sc_cache, rctx = rctx)
		flush_sp := code == EXIT_OK || (o.exit_status && code == EXIT_FALSY) || (o.skip_bad && code == EXIT_RUNTIME && rctx_commit_on_skip_bad(rctx))
		code = flush_and_teardown(worker, osink, stderr_w, alloc, code, flush_sp)
		if code == EXIT_OK || (o.exit_status && code == EXIT_FALSY) {
			disp0 := "<stdin>" if (len(paths) == 0 || paths[0] == "-") else paths[0]
			flush_dropped_facts(o, cfg, stderr_w, disp0)
			any_tab := false
			for p in paths {
				psp, _ := detect_file_spec(o, p, alloc)
				if pfe, pok := engine.entry_of_spec(psp); pok && pfe.tabular {
					any_tab = true
					break
				}
			}
			maybe_emit_sql_csv_infer_hint(o, sh, worker, any_tab, sql_static_num_cmp, &csv_hint_emitted, stderr_w)
		}
		return EXIT_USAGE if qw.write_failed else code
	} else if len(paths) == 1 && paths[0] == "-" && stdin_override == nil && !o.xinclude && (o.jsonpath || (o.sql && sql_prog != nil && sql_prog.exec_mode != .Pipeline && !sh.has_aux && !o.slurp && !o.null_input)) {
		if handled, bad_s, scode := stream_stdin_delim(o, cfg, plan_ptr, worker, osink, emit, &qw, &pin, stderr_w, alloc, nil, runner, base_runner, &lazy_pool, &has_lazy_pool, parallel_allowed); handled {
			scode = flush_and_teardown(worker, osink, stderr_w, alloc, scode, scode == EXIT_OK)
			if qw.write_failed { return EXIT_USAGE }
			if scode != EXIT_OK { return scode }
			if bad_s && o.skip_bad {
				rctx_set_commit_on_skip_bad(rctx)
				return EXIT_RUNTIME
			}
			final_code := finalize_shared_status(o, sh, osink, stderr_w)
			if o.sql && (final_code == EXIT_OK || (o.exit_status && final_code == EXIT_FALSY)) {
				sp_in, _ := detect_file_spec(o, "-")
				fe_in, fe_ok := engine.entry_of_spec(sp_in)
				maybe_emit_sql_csv_infer_hint(o, sh, worker, fe_ok && fe_in.tabular, sql_static_num_cmp, &csv_hint_emitted, stderr_w)
			}
			return final_code
		}
	} else if o.sql && !has_cfg_rules && !(o.xml_arrays == .Schema && o.schema_file == "") && sql_prog.exec_mode != .Pipeline && len(paths) > 1 {
		base_sp, base_fr := detect_file_spec(o, paths[0])
		if watch_facts_for(o, cfg, base_sp, aux_set_source_facts(sh)) == {} {
			is_rec := base_fr == .Lines || base_fr == .Seq || base_fr == .Elements || base_fr == .Members
			same_framing := true
			for p in paths[1:] {
				_, pfr := detect_file_spec(o, p)
				p_rec := pfr == .Lines || pfr == .Seq || pfr == .Elements || pfr == .Members
				if p_rec != is_rec {
					same_framing = false
					break
				}
			}
			if same_framing {
				worker.sql_framed = is_rec
				fplan := stury.sql_plan_for_framing(sql_prog, is_rec)
				if pcode, handled := try_run_files_parallel(o, cfg, fplan, sh, worker, osink, emit, &pin, paths, stdin_override, base_runner, &lazy_pool, &has_lazy_pool, parallel_allowed, stderr_w, alloc, fast_exit = fast_exit); handled {
					if pcode == EXIT_OK || (o.exit_status && pcode == EXIT_FALSY) {
						bfe, bok := engine.entry_of_spec(base_sp)
						maybe_emit_sql_csv_infer_hint(o, sh, worker, bok && bfe.tabular, sql_static_num_cmp, &csv_hint_emitted, stderr_w)
					}
					return pcode
				}
			}
		}
	}

	// Sequential per-file streaming loop (shared by both jq and JSONPath).
	has_open_err, has_exec_err := false, false
	total_bad := u64(0)
	seen_non_empty_json := false
	saw_tabular_file := false
	last_disp := ""
	bad_ctx: Quarantine_Bad_Ctx
	hint_checked := false
	hint_missing, hint_suggest := "", ""
	defer if !fast_exit {
		if hint_missing != "" { delete(hint_missing, alloc) }
		if hint_suggest != "" { delete(hint_suggest, alloc) }
	}
	for raw_p, fidx in paths {
		p, frag_o, _ := resolve_file_sheet_fragment(o, raw_p)
		if walk_report_unlisted(&frag_o, p, stderr_w) {
			has_open_err = true
			continue
		}
		fpc := file_policy_ctx_init(&frag_o, p, alloc)
		defer file_policy_ctx_destroy(&fpc)
		file_o := fpc.opts
		disp := "<stdin>" if p == "-" else p
		last_disp = disp
		explicit_spec := file_spec_is_explicit(&file_o, p, alloc)
		sp, fr := detect_file_spec(&file_o, p, alloc)
		fe, _ := engine.entry_of_spec(sp)
		if explicit_spec && !check_xml_arrays_schema_binding(&file_o, sp, p, stderr_w) {
			return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_USAGE, false)
		}
		t_read := time.tick_now() if file_o.explain_analyze else {}
		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(fe), opts = &file_o, spec_hint = sp if explicit_spec else nil)
		file_read_ms := time.duration_milliseconds(time.tick_since(t_read)) if file_o.explain_analyze else f64(0)
		if !rok {
			if v.data_err {
				has_exec_err = true
				if file_o.jsonpath || !file_o.skip_bad {
					return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_USAGE if has_open_err else EXIT_RUNTIME, false)
				}
			} else {
				has_open_err = true
			}
			continue
		}
		b := v.data
		probed := false
		if !explicit_spec {
			sp, fr, probed = resolve_input_spec(&file_o, p, b, alloc)
			fe, _ = engine.entry_of_spec(sp)
			if !check_xml_arrays_schema_binding(&file_o, sp, p, stderr_w) {
				input_view_release(&v)
				return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_USAGE, false)
			}
		}
		xml_desc, xml_ok := resolve_file_xml_schema_desc(&file_o, o, fe.caps, base_xml_sc.description if base_xml_sc != nil else nil, &xml_sc_cache, stdin_override, stderr_w)
		if !xml_ok {
			input_view_release(&v)
			return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_USAGE, false)
		}
		sh.xml_schema_desc = xml_desc
		if fr == .Seq && !file_o.skip_bad && !file_o.stream_errors && !seq_has_valid_leading_rs(b) {
			_ = out_stream_flush(osink)
			_ = report_seq_missing_rs(stderr_w, disp)
			input_view_release(&v)
			return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_USAGE, false)
		}
		if fe.id == .Json && len(b) > 0 {
			if seen_non_empty_json && has_utf8_bom(b) {
				_ = out_stream_flush(osink)
				print_located_error(stderr_w, "stury: parse error", disp, b, 0, "Expected a value")
				input_view_release(&v)
				return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_USAGE if has_open_err else EXIT_RUNTIME, false)
			}
			seen_non_empty_json = true
		}
		if fe.tabular && !file_o.infer && !file_o.dsv_in.infer {
			saw_tabular_file = true
		}
		size_hint := (i64(len(b)) * 8 if .Parallel_Elements in fe.caps else i64(len(b))) if len(paths) == 1 else i64(0)
		eff_min_bytes := min(parallel_min_bytes, engine.COLUMNAR_PARALLEL_FROM) if .Parallel_Elements in fe.caps else parallel_min_bytes
		cur_runner := ensure_lazy_pool(base_runner, &lazy_pool, &has_lazy_pool, &file_o, size_hint) if (runner == nil && parallel_allowed && len(b) >= eff_min_bytes) else runner
		skip_release := fast_exit && fidx == len(paths) - 1

		_ = take_dropped_facts(cfg)
		releaser := mmap_releaser_init(&v)
		res, pin_code := exec_query_on_bytes(&file_o, cfg, plan_ptr, sh, worker, osink, emit, &qw, cur_runner, b, disp, sp, fr, fidx, len(paths), &bad_ctx, &pin, stderr_w, alloc, releaser = &releaser, xml_transcoded = v.transcoded, probed = probed, read_ms = file_read_ms)
		if releaser.released > 0 && (want_tty_hint || (res.err != .None && res.err != .Stopped)) {
			mmap_releaser_restore(&releaser)
		}
		flush_deferred_errs(sh, osink, stderr_w)
		if pin_code != EXIT_OK {
			if !skip_release { input_view_release(&v) }
			return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_USAGE if has_open_err else pin_code, false)
		}
		if want_tty_hint && !hint_checked && (res.err == .Failed || sh.merge.last_was_err || (res.err == .None && sh.merge.total_emitted > 0 && sh.merge.last_falsy)) {
			hint_checked = true
			if hm, hs, hok := find_missing_field_suggestion(jq_plan.contract.main.paths, b, sp, fr, read_opts_of(&file_o, sp, nil, xml_transcoded = v.transcoded), alloc); hok {
				hint_missing, hint_suggest = hm, hs
			}
		}
		if res.err == .None || res.err == .Stopped {
			if !o.sql && want_csv_hint && !csv_hint_emitted {
				maybe_emit_csv_infer_hint(&file_o, sp, true, &csv_hint_emitted, stderr_w)
			}
			flush_dropped_facts(&file_o, cfg, stderr_w, disp)
			maybe_write_inferred_facts_note(&file_o, nil, stderr_w, disp, sp)
		}
		if res.bad_records > 0 && file_o.skip_bad { total_bad += res.bad_records }
		if res.err != .None && res.err != .Stopped {
			_ = out_stream_flush(osink)
			fcode := handle_shared_result(&file_o, sh, res, disp, b, sp, stderr_w, alloc)
			if !skip_release { input_view_release(&v) }
			if res.err == .Halted {
				return flush_and_teardown(worker, osink, stderr_w, alloc, fcode, fcode == EXIT_OK && !has_open_err)
			}
			if res.err == .Failed && hint_suggest != "" {
				fmt.wprintf(stderr_w, "stury: hint: field %q not found; did you mean %q?\n", hint_missing, hint_suggest)
				delete(hint_missing, alloc); hint_missing = ""
				delete(hint_suggest, alloc); hint_suggest = ""
			}
			has_exec_err = true
			if file_o.jsonpath || !file_o.skip_bad {
				return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_USAGE if has_open_err else fcode, false)
			}
		} else if !skip_release {
			input_view_release(&v)
		}
		if osink.failed { return report_out_stream_error(osink, stderr_w) }
		if res.err == .Stopped && o.sql && worker.sql_run.limit_reached {
			break
		}
	}

	if o.sql && sql_prog.exec_mode == .Pipeline && !has_open_err && !has_exec_err && !osink.failed {
		if cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, osink, alloc) {
			if eval_budget_exceeded(sh) {
				fcode := handle_shared_result(o, sh, {err = .No_Memory}, "<sql>", nil, engine.spec_of_id(.Json), stderr_w, alloc)
				return flush_and_teardown(worker, osink, stderr_w, alloc, fcode, false)
			}
			has_exec_err = true
		} else {
			ex := cw_extra(worker)
			wfn := ex.file_name if ex != nil else ""
			if _, fee := stury.session_finish_sql_pipeline(worker, emit, wfn); fee != .None && fee != .Stopped {
				_ = out_stream_flush(osink)
				fcode := handle_shared_result(o, sh, {err = fee}, wfn if wfn != "" else "<sql>", nil, engine.spec_of_id(.Json), stderr_w, alloc)
				return flush_and_teardown(worker, osink, stderr_w, alloc, fcode, false)
			}
			flush_dropped_facts(o, cfg, stderr_w, last_disp if last_disp != "" else (wfn if wfn != "" else "<sql>"))
		}
	}

	had_bad := total_bad > 0
	if had_bad && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", total_bad, "" if total_bad == 1 else "s")
	}
	flush_end := !has_open_err && !has_exec_err && !qw.write_failed
	if tcode := finish_query_writers(worker, osink, stderr_w, alloc, flush_render = flush_end); tcode != EXIT_OK {
		if osink.failed || !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
		return tcode
	}
	if !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
	if qw.write_failed || has_open_err { return EXIT_USAGE }
	if has_exec_err { return EXIT_RUNTIME }
	if had_bad {
		rctx_set_commit_on_skip_bad(rctx)
		return EXIT_RUNTIME
	}
	final_code := finalize_shared_status(o, sh, osink, stderr_w)
	if o.sql && (final_code == EXIT_OK || (o.exit_status && final_code == EXIT_FALSY)) {
		maybe_emit_sql_csv_infer_hint(o, sh, worker, saw_tabular_file, sql_static_num_cmp, &csv_hint_emitted, stderr_w)
	}
	if hint_suggest != "" && ((final_code == EXIT_OK && sh.merge.total_emitted > 0 && sh.merge.last_falsy) || (final_code == EXIT_RUNTIME && sh.merge.last_was_err)) {
		fmt.wprintf(stderr_w, "stury: hint: field %q not found; did you mean %q?\n", hint_missing, hint_suggest)
	}
	return final_code
}
