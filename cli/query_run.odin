package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:host"
import "stury:jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/schema"
import "stury:stury"

@(private = "file")
mod_read_hook :: proc(_: rawptr, path: string, alloc: runtime.Allocator) -> (string, bool) {
	b, ok := read_path_or_stdin(path, false, io.Writer{}, alloc)
	return string(b), ok
}

@(private = "file")
filter_needs_module_dirs :: proc(o: ^Options, filter_text: string) -> bool {
	if len(o.lib_dirs) > 0 { return true }
	return strings.contains(filter_text, "import") ||
		strings.contains(filter_text, "include") ||
		strings.contains(filter_text, "modulemeta") ||
		strings.contains(filter_text, "get_prog_origin") ||
		strings.contains(filter_text, "get_jq_origin") ||
		strings.contains(filter_text, "get_search_list")
}

@(private)
plan_has_uri_aux :: proc "contextless" (plan: ^query.Plan) -> bool {
	if plan == nil {
		return false
	}
	for a in plan.aux {
		if a.is_uri {
			return true
		}
	}
	return false
}

@(private = "file", rodata)
DEFAULT_MOD_SEARCH := [3]string{"~/.jq", "$ORIGIN/../lib/jq", "$ORIGIN/../lib"}

compile_jq_cmd :: proc(o: ^Options, stderr_w: io.Writer, alloc: runtime.Allocator) -> (prog: ^jq.Program, ok: bool, code: int) {
	ft, has_f := o.filter.?
	filter_text, filter_owned := ft if has_f else ".", false
	origin_dir, origin_owned := "", false
	if has_f && o.from_file {
		fb, rok := read_path_or_stdin(ft, false, stderr_w, alloc)
		if !rok { return nil, false, EXIT_USAGE }
		if bytes.index_byte(fb, 0) >= 0 {
			delete(fb, alloc)
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: program file contains NUL bytes") }
			return nil, false, EXIT_USAGE
		}
		filter_text, filter_owned = string(fb), true
		raw_dir := filepath.dir(ft)
		if raw_dir == "" { raw_dir = "." }
		if abs_dir, aerr := os.get_absolute_path(raw_dir, alloc); aerr == nil {
			origin_dir, origin_owned = abs_dir, true
		} else {
			origin_dir = raw_dir
		}
	}
	defer if filter_owned { delete(filter_text, alloc) }

	exe_dir, exe_owned := "", false
	home_dir, home_owned := "", false
	if hd, hok := os.lookup_env("HOME", alloc); hok {
		home_dir, home_owned = hd, true
	} else if up, uok := os.lookup_env("USERPROFILE", alloc); uok {
		home_dir, home_owned = up, true
	}
	need_dirs := filter_needs_module_dirs(o, filter_text)
	if !need_dirs && home_dir != "" {
		// Load `$HOME/.jq` or `$HOME/jq/main.jq` when present (matching jq).
		if p1, e1 := filepath.join({home_dir, ".jq"}, alloc); e1 == nil {
			if os.exists(p1) { need_dirs = true }
			delete(p1, alloc)
		}
		if !need_dirs {
			if p2, e2 := filepath.join({home_dir, "jq", "main.jq"}, alloc); e2 == nil {
				if os.exists(p2) { need_dirs = true }
				delete(p2, alloc)
			}
		}
	}
	if need_dirs {
		if ed, ed_err := os.get_executable_directory(alloc); ed_err == nil { exe_dir, exe_owned = ed, true }
		if origin_dir == "" {
			if cd, cd_err := os.get_working_directory(alloc); cd_err == nil { origin_dir, origin_owned = cd, true }
		}
	} else if home_owned {
		delete(home_dir, alloc)
		home_dir, home_owned = "", false
	}
	defer {
		if exe_owned { delete(exe_dir, alloc) }
		if origin_owned { delete(origin_dir, alloc) }
		if home_owned { delete(home_dir, alloc) }
	}

	var_names := make([dynamic]string, 0, len(o.vars) + len(o.with_sources) + 2, alloc)
	defer delete(var_names)
	append(&var_names, "ARGS", "JQ_BUILD_CONFIGURATION")
	for vs in o.vars { if !slice.contains(var_names[:], vs.name) { append(&var_names, vs.name) } }
	for ws in o.with_sources { if !slice.contains(var_names[:], ws.name) { append(&var_names, ws.name) } }

	search_list := o.lib_dirs[:] if len(o.lib_dirs) > 0 else DEFAULT_MOD_SEARCH[:]
	mods := jq.Modules{loader = {read = mod_read_hook, parse_json = engine.parse_json_hook}, search = search_list, origin = origin_dir, jq_origin = exe_dir, home = home_dir}
	embed_reg := stury.embed_registry()
	with_joins := len(o.with_sources) > 0
	p: ^jq.Program; errs: []jq.Compile_Error
	if with_joins { p, errs = jq.compile_with_joins(filter_text, {variables = var_names[:], modules = mods, embed = &embed_reg}, alloc) } else { p, errs = jq.compile(filter_text, {variables = var_names[:], modules = mods, embed = &embed_reg}, alloc) }
	if len(errs) > 0 {
		defer jq.destroy_program(p)
		for e in errs {
			if e.kind == .Located && len(e.src) > 0 {
				esrc, off := transmute([]u8)e.src, u64(max(e.loc.start, 0))
				if with_joins && e.file == "" && len(e.src) == len(filter_text) + len(jq.JOIN_STDLIB) {
					join_len := len(jq.JOIN_STDLIB)
					if ins := strings.index(e.src, jq.JOIN_STDLIB); ins >= 0 && ins <= len(filter_text) && e.src[:ins] == filter_text[:ins] && e.src[ins + join_len:] == filter_text[ins:] {
						raw_off := max(e.loc.start, 0)
						esrc = transmute([]u8)filter_text
						off = u64(raw_off - join_len if raw_off >= ins + join_len else ins if raw_off > ins else raw_off)
					}
				}
				fl := e.file if e.file != "" else (ft if (has_f && o.from_file) else "<top-level>")
				print_located_error(stderr_w, "jq: error", fl, esrc, off, e.msg)
			} else if e.kind == .Raw {
				fmt.wprintf(stderr_w, "%s\n", e.msg)
			} else {
				m := jq.locate(e, alloc)
				fmt.wprintf(stderr_w, "jq: error: %s\n", m)
				if raw_data(m) != raw_data(e.msg) {
					delete(m, alloc)
				}
			}
		}
		fmt.wprintf(stderr_w, "jq: %d compile error%s\n", len(errs), "" if len(errs) == 1 else "s")
		return nil, false, EXIT_COMPILE
	}
	if !has_var_spec(o.vars[:], "__prog_args") {
		if used := jq.used_globals_of(p, alloc); len(used) > 0 {
			leaks := len(used) > 1 && used[1]
			delete(used, alloc)
			if leaks {
				jq.destroy_program(p)
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "jq: error: $__prog_args is not defined")
					fmt.wprintln(stderr_w, "jq: 1 compile error")
				}
				return nil, false, EXIT_COMPILE
			}
		}
	}
	return p, true, EXIT_OK
}

// ---- Finalization & Error Reporting ----

@(private)
finalize_shared_status :: proc(o: ^Options, sh: ^Shared_Query_State, osink: ^Out_Stream, stderr_w: io.Writer) -> int {
	if osink != nil && osink.failed { return report_out_stream_error(osink, stderr_w) }
	flush_deferred_errs(sh, osink, stderr_w)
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
					fmt.wprintf(stderr_w, "stury: error: %s\n", m.err_msg)
				} else if sync.atomic_load(&sh.budget_guard.exceeded) != 0 || o.budget.memory > 0 {
					fmt.wprintln(stderr_w, "stury: error: Exceeds the memory limit")
				} else {
					fmt.wprintln(stderr_w, "stury: error: Out of memory")
				}
			}
			return EXIT_RUNTIME
		case .Failed, .Tainted, .Read_Error, .Write_Error, .Unsupported:
			if m.err_msg != "" && stderr_w.procedure != nil {
				prefix := "stury" if (sh.lang != .Jq || m.err_kind == .Write_Error || m.err_kind == .Read_Error) else "jq"
				fmt.wprintf(stderr_w, "%s: error: %s\n", prefix, m.err_msg)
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

@(private)
load_program_source :: proc(
	src_opt: Maybe(string),
	from_file: bool,
	default_src, default_disp: string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (src, raw_owned, disp: string, owned, ok: bool) {
	ft, has_f := src_opt.?
	if !from_file {
		s := ft if has_f else default_src
		return s, "", default_disp, false, true
	}
	if !has_f {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: -f/--from-file requires a filename") }
		return "", "", "", false, false
	}
	fb, rok := read_path_or_stdin(ft, false, stderr_w, alloc)
	if !rok { return "", "", "", false, false }
	if bytes.index_byte(fb, 0) >= 0 {
		delete(fb, alloc)
		if stderr_w.procedure != nil { fmt.wprintf(stderr_w, "stury: error: program file %s contains NUL bytes\n", ft) }
		return "", "", "", false, false
	}
	raw_owned = string(fb)
	return strings.trim_space(raw_owned), raw_owned, ft, true, true
}

@(private)
compile_jsonpath_cmd :: proc(
	o: ^Options,
	src_opt: Maybe(string),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	default_src := "$",
	ci_rep: ^CI_Report = nil,
) -> (prog: ^stury.Jsonpath_Program, ok: bool, code: int) {
	jp_src, jp_raw, jp_disp, jp_owned, lok := load_program_source(src_opt, o.from_file, default_src, "<jsonpath>", stderr_w, alloc)
	if !lok { return nil, false, EXIT_USAGE }
	defer if jp_owned { delete(jp_raw, alloc) }

	p, cerr := stury.jsonpath_compile(jp_src, {max_depth = int(o.budget.depth)}, alloc)
	prog = p
	if cerr.kind != .None {
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {
				code       = "filter.compile",
				rule_name  = "Filter compile error",
				level      = .Error,
				file       = jp_disp,
				detail_key = cerr.message,
				message    = cerr.message,
				exit_code  = EXIT_COMPILE,
			})
		} else {
			print_located_error(stderr_w, "stury: jsonpath error", jp_disp, transmute([]u8)jp_src, u64(max(cerr.offset, 0)), cerr.message)
		}
		stury.jsonpath_destroy(prog)
		return nil, false, EXIT_COMPILE
	}
	return prog, true, EXIT_OK
}

@(private)
compile_sql_cmd :: proc(
	o: ^Options,
	src_opt: Maybe(string),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	default_src := "SELECT * FROM _",
) -> (prog: ^stury.Sql_Program, ok: bool, code: int) {
	sql_src, sql_raw, sql_disp, sql_owned, lok := load_program_source(src_opt, o.from_file, default_src, "<sql>", stderr_w, alloc)
	if !lok { return nil, false, EXIT_USAGE }
	defer if sql_owned { delete(sql_raw, alloc) }

	aux_names: []string
	if len(o.with_sources) > 0 {
		aux_names = make([]string, len(o.with_sources), alloc)
		for ws, i in o.with_sources { aux_names[i] = ws.name }
	}
	defer delete(aux_names, alloc)
	vis_vars: []string
	if len(o.vars) > 0 {
		vis_vars = make([]string, len(o.vars), alloc)
		for vs, i in o.vars { vis_vars[i] = vs.name }
	}
	defer delete(vis_vars, alloc)

	cerr: stury.Sql_Compile_Error
	prog, cerr = stury.sql_compile(sql_src, {max_depth = int(o.budget.depth), aux_names = aux_names, visible_vars = vis_vars}, alloc)
	defer stury.sql_destroy_compile_error(&cerr)
	if cerr.kind != .None {
		print_located_error(stderr_w, "stury: sql error", sql_disp, transmute([]u8)sql_src, u64(max(cerr.offset, 0)), cerr.message)
		stury.sql_destroy(prog)
		return nil, false, EXIT_COMPILE
	}
	return prog, true, EXIT_OK
}

// ---- Unified Top-Level Query Entrypoint (JQ & JSONPath) ----

run_query :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	base_runner: ^tape.Runner,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
	fast_exit := rctx_fast_exit(rctx)
	to_e, to_ok := engine.entry_of_spec(o.to_spec)
	cfg := Render_Config{
		raw          = o.raw,
		join         = o.join,
		raw0         = o.raw0,
		compact      = o.compact,
		tab          = o.tab,
		indent       = o.indent,
		sort_keys    = o.sort_keys,
		ascii        = o.ascii,
		seq          = o.seq,
		no_fast_json = o.dups != .Default && o.dups != .Last,
		color        = o.color_mode == .Always && !(o.has_to && (o.to_render != .None || to_e.id != .Json)),
		colors       = DEFAULT_COLORS,
		to_spec      = o.to_spec,
		to_framing   = o.to_framing,
		to_name      = o.to_name,
		to_render    = o.to_render,
		to_non_json  = o.has_to && o.to_render == .None && !to_e.tabular && .Columnar_Buffered_Write not_in to_e.caps && !(to_e.id == .Json && o.to_framing == .Single),
		to_tabular   = o.has_to && to_ok && to_e.tabular,
		to_columnar  = o.has_to && to_ok && .Columnar_Buffered_Write in to_e.caps,
		one_doc      = o.has_to && to_ok && .Single_Doc_Write in to_e.caps,
		grow_header  = o.grow_header,
		write_opts   = make_write_opts(o, o.to_spec, o.indent),
		dsv_out      = o.dsv_out,
	}
	if spec_env, has_c := os.lookup_env("JQ_COLORS", alloc); has_c {
		defer delete(spec_env, alloc)
		c, co, cok := parse_jq_colors(spec_env, alloc)
		if !cok { fmt.wprintln(stderr_w, "Failed to set $JQ_COLORS") }
		cfg.colors, cfg.colors_owned = c, co
	}
	defer if !fast_exit { render_config_destroy(&cfg, alloc) }

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, cfg.color, rctx_wrote_ptr(rctx))

	jq_prog: ^jq.Program
	jq_plan: jq.Plan
	jp_prog: ^stury.Jsonpath_Program
	sql_prog: ^stury.Sql_Program
	plan_ptr: ^query.Plan
	sh: ^Shared_Query_State

	if o.jsonpath {
		jp_ok: bool
		jp_code: int
		jp_prog, jp_ok, jp_code = compile_jsonpath_cmd(o, o.filter, stderr_w, alloc)
		if !jp_ok { return jp_code }
		plan_ptr = &jp_prog.plan
		sh = shared_query_init_jsonpath(o, &cfg, jp_prog, &osink, stderr_w, alloc)
	} else if o.sql {
		sql_ok: bool
		sql_code: int
		sql_prog, sql_ok, sql_code = compile_sql_cmd(o, o.filter, stderr_w, alloc)
		if !sql_ok { return sql_code }
		plan_ptr = &sql_prog.plan
		serr: string
		sh, serr = shared_query_init_sql(o, &cfg, sql_prog, &osink, stderr_w, alloc)
		if serr != "" {
			stury.sql_destroy(sql_prog)
			fmt.wprintf(stderr_w, "stury: error: %s\n", serr)
			delete(serr, alloc)
			return EXIT_USAGE
		}
	} else {
		cok: bool
		ccode: int
		jq_prog, cok, ccode = compile_jq_cmd(o, stderr_w, alloc)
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
		sh, serr = shared_query_init_jq(o, &cfg, jq_prog, &jq_plan, &osink, stderr_w, alloc)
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
		base_xml_sc, sc_ok = schema_cache_get(&xml_sc_cache, o, o.schema_file, stderr_w, stdin_override)
		if !sc_ok { return EXIT_USAGE }
		sh.xml_schema_desc = base_xml_sc.description
	}

	if !o.jsonpath && (len(o.with_sources) > 0 || plan_has_uri_aux(plan_ptr) || (o.sql && plan_has_uri_aux(&sql_prog.doc_plan))) {
		aux_plan := &sql_prog.doc_plan if (o.sql && plan_has_uri_aux(&sql_prog.doc_plan)) else plan_ptr
		has_dash_file := false
		for f in o.files {
			if f == "-" { has_dash_file = true; break }
		}
		main_reads_stdin := has_dash_file || (len(o.files) == 0 && !o.walked && !o.null_input && (!o.sql || stury.sql_uses_main_input(sql_prog)))
		if acode := load_shared_aux(sh, o, aux_plan, stderr_w, alloc, stdin_override = stdin_override, main_reads_stdin = main_reads_stdin); acode != EXIT_OK { return acode }
		if o.sql && sh.has_aux && (sql_prog.exec_mode == .Row_Stream_With_Aux || stury.sql_is_parallel_pipeline(sql_prog)) {
			stury.session_build_sql_join_cache(&sh.session, alloc)
		}
	}

	worker, wok := new_query_worker(sh, sh.locked_alloc, true)
	if !wok { fmt.wprintln(stderr_w, "stury: error: out of memory"); return EXIT_RUNTIME }
	sh.serial_worker = worker
	defer if !fast_exit { free_query_worker(worker) }

	pin: Plan_Pin_State
	if !plan_pin_init(&pin, o, stderr_w, alloc) { return EXIT_USAGE }
	defer if !fast_exit { plan_pin_destroy(&pin) }

	qw: Quarantine_Writer
	if (!o.jsonpath || o.follow) && o.quarantine != "" && !quarantine_open(&qw, o.quarantine, stderr_w, alloc) { return EXIT_USAGE }
	defer quarantine_close(&qw, stderr_w)

	fb := [1]string{"-"}
	paths := o.files[:] if (len(o.files) > 0 || o.walked) else fb[:]
	to_is_yaml := o.has_to && to_ok && to_e.family == .Yaml
	sql_budget_serial := o.sql && sql_prog != nil && sql_prog.exec_mode == .Pipeline && (o.budget.steps > 0 || o.budget.memory > 0)
	parallel_allowed := o.threads != 1 && !sql_budget_serial && (!cfg.to_tabular || can_direct_tabular(o, &cfg, o.to_spec)) && !cfg.one_doc && !cfg.to_columnar && !to_is_yaml && cfg.to_render == .None && !o.unbuffered && !o.skip_bad && o.quarantine == ""
	parallel_min_bytes := parallel_min_bytes_of(o)
	lazy_pool: host.Pool
	has_lazy_pool := false
	defer if has_lazy_pool && !fast_exit { host.pool_destroy(&lazy_pool) }
	runner := ensure_lazy_pool(base_runner, &lazy_pool, &has_lazy_pool, o) if (parallel_allowed && (base_runner != nil || (o.threads > 1 && (o.explain || o.plan_out != "" || o.plan_file != "")))) else nil
	emit := engine.Emitter{fn = out_sink_emit, data = &osink}

	if o.explain && o.config_affected && o.project_config != nil && o.project_config.loaded {
		explain_print_config_header(stderr_w, o.project_config)
	}

	if o.follow {
		return run_follow_query(o, &cfg, plan_ptr, sh, worker, &osink, emit, &qw, &pin, stderr_w, alloc)
	}

	if o.sql && (o.null_input || (len(o.files) == 0 && !o.walked && !stury.sql_uses_main_input(sql_prog))) {
		if o.explain || o.plan_out != "" || o.plan_file != "" {
			dec := engine.decide(&sql_prog.doc_plan, engine.spec_of_id(.Json), .Single, {})
			if o.explain {
				exp := engine.explain(&sql_prog.doc_plan, &dec, alloc)
				defer delete(exp, alloc)
				_, _ = io.write_string(stderr_w, exp)
			}
			if o.plan_out != "" || o.plan_file != "" {
				if pcode := plan_pin_apply(&pin, &dec, stderr_w, alloc); pcode != EXIT_OK {
					return flush_and_teardown(worker, &osink, stderr_w, alloc, pcode, false)
				}
			}
			if o.explain {
				return EXIT_OK
			}
		}
		cw_extra(worker).file_name = "<null>"
		meta := engine.Record_Meta{file_path = "<null>"}
		if cfg.to_tabular && !ensure_tab_writer(o, &cfg, worker, &osink, alloc) {
			return flush_and_teardown(worker, &osink, stderr_w, alloc, EXIT_RUNTIME, false)
		}
		ee := stury.session_eval_sql_value(worker, query.NULL, false, meta, emit)
		if ee == .None && sql_prog.exec_mode == .Pipeline {
			ex := cw_extra(worker)
			_, ee = stury.session_finish_sql_pipeline(worker, emit, ex.file_name if ex != nil else "")
		}
		if ee != .None && ee != .Stopped {
			_ = out_stream_flush(&osink)
			fcode := handle_shared_result(o, sh, {err = ee}, "<null>", nil, engine.spec_of_id(.Json), stderr_w, alloc)
			return flush_and_teardown(worker, &osink, stderr_w, alloc, fcode, false)
		}
		if tcode := finish_query_writers(worker, &osink, stderr_w, alloc, flush_render = true); tcode != EXIT_OK {
			if osink.failed || !out_stream_flush(&osink) { return report_out_stream_error(&osink, stderr_w) }
			return tcode
		}
		if !out_stream_flush(&osink) { return report_out_stream_error(&osink, stderr_w) }
		return finalize_shared_status(o, sh, &osink, stderr_w)
	}

	has_cfg_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0
	want_tty_hint := should_emit_tty_field_hint(o) && stderr_w.procedure != nil && !o.jsonpath && !o.sql && len(jq_plan.contract.main.paths) > 0
	if want_tty_hint {
		sh.track_exit_status = true
	}
	if !o.jsonpath && !o.sql {
		if o.each {
			code := run_jq_each_files(o, &cfg, plan_ptr, &jq_plan, sh, worker, &osink, emit, &qw, &pin, paths, stdin_override, base_runner, &lazy_pool, &has_lazy_pool, parallel_allowed, parallel_min_bytes, stderr_w, alloc)
			if osink.failed || !out_stream_flush(&osink) { return report_out_stream_error(&osink, stderr_w) }
			return EXIT_USAGE if qw.write_failed else code
		}
		if o.null_input {
			has_in_files := len(o.files) > 0 || o.walked || (.Inputs in jq_plan.serial) || (.Position in jq_plan.serial)
			hpaths := paths if (has_in_files && (len(o.files) > 0 || o.walked)) else (fb[:] if (.Inputs in jq_plan.serial) else nil)
			ee, ncode, oerr, pfail := run_null_input(o, &cfg, plan_ptr, sh, worker, &osink, emit, &pin, hpaths, stdin_override, runner, stderr_w, alloc)
			if pfail { return ncode }
			flush_null := (ee == .None || (ee == .Halted && worker.halt_code == 0)) && !oerr
			code := flush_and_teardown(worker, &osink, stderr_w, alloc, EXIT_USAGE if oerr else ncode, flush_null)
			return code
		}
		if !o.slurp && (.Inputs in jq_plan.serial) {
			code := run_jq_inputs_loop(o, &cfg, plan_ptr, sh, worker, &osink, emit, &pin, paths, stdin_override, runner, stderr_w, alloc)
			code = flush_and_teardown(worker, &osink, stderr_w, alloc, code, code == EXIT_OK || (o.exit_status && code == EXIT_FALSY))
			return EXIT_USAGE if qw.write_failed else code
		}
		if o.raw_input || o.slurp || o.stream {
			code := run_jq_special(o, &cfg, plan_ptr, sh, worker, &osink, emit, &qw, &pin, paths, stdin_override, runner, stderr_w, alloc)
			code = flush_and_teardown(worker, &osink, stderr_w, alloc, code, code == EXIT_OK || (o.exit_status && code == EXIT_FALSY))
			return EXIT_USAGE if qw.write_failed else code
		}
		if len(paths) == 1 && paths[0] == "-" && stdin_override == nil {
			first_rec: [dynamic]u8
			if want_tty_hint { first_rec.allocator = alloc }
			defer delete(first_rec)
			if handled, bad_s, scode := stream_stdin_delim(o, &cfg, plan_ptr, worker, &osink, emit, &qw, &pin, stderr_w, alloc, &first_rec if want_tty_hint else nil); handled {
				scode = flush_and_teardown(worker, &osink, stderr_w, alloc, scode, scode == EXIT_OK && !(bad_s && o.skip_bad))
				if qw.write_failed { return EXIT_USAGE }
				if scode != EXIT_OK {
					if want_tty_hint && len(first_rec) > 0 && sh.merge.err_kind == .Failed {
						sp_in, fr_in := detect_file_spec(o, "-")
						emit_tty_field_hint(jq_plan.contract.main.paths, first_rec[:], sp_in, fr_in, read_opts_of(o, sp_in, nil), stderr_w, alloc)
					}
					return scode
				}
				if bad_s && o.skip_bad { return EXIT_RUNTIME }
				final_code := finalize_shared_status(o, sh, &osink, stderr_w)
				if want_tty_hint && len(first_rec) > 0 && ((final_code == EXIT_OK && sh.merge.total_emitted > 0 && sh.merge.last_falsy) || (final_code == EXIT_RUNTIME && sh.merge.last_was_err)) {
					sp_in, fr_in := detect_file_spec(o, "-")
					emit_tty_field_hint(jq_plan.contract.main.paths, first_rec[:], sp_in, fr_in, read_opts_of(o, sp_in, nil), stderr_w, alloc)
				}
				return final_code
			}
		}

		// Check `.Files_Parallel` eligibility when multiple homogeneous regular files are passed.
		if !has_cfg_rules {
			if pcode, handled := try_run_files_parallel(o, &cfg, plan_ptr, sh, worker, &osink, emit, &pin, paths, stdin_override, base_runner, &lazy_pool, &has_lazy_pool, parallel_allowed, stderr_w, alloc, fast_exit = fast_exit); handled {
				if want_tty_hint && len(paths) > 0 && ((pcode == EXIT_OK && sh.merge.total_emitted > 0 && sh.merge.last_falsy) || (pcode == EXIT_RUNTIME && sh.merge.err_kind == .Failed)) {
					sp0, fr0 := detect_file_spec(o, paths[0])
					fe0, _ := engine.entry_of_spec(sp0)
					if v0, rok0 := read_input_view(paths[0], stdin_override, io.Writer{}, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(fe0)); rok0 {
						emit_tty_field_hint(jq_plan.contract.main.paths, v0.data, sp0, fr0, read_opts_of(o, sp0, nil), stderr_w, alloc)
						input_view_release(&v0)
					}
				}
				return pcode
			}
		}
	} else if o.sql && o.slurp {
		code := run_jq_special(o, &cfg, &sql_prog.doc_plan, sh, worker, &osink, emit, &qw, &pin, paths, stdin_override, runner, stderr_w, alloc)
		code = flush_and_teardown(worker, &osink, stderr_w, alloc, code, code == EXIT_OK || (o.exit_status && code == EXIT_FALSY))
		return EXIT_USAGE if qw.write_failed else code
	} else if o.sql && !has_cfg_rules && sql_prog.exec_mode != .Pipeline && len(paths) > 1 {
		_, base_fr := detect_file_spec(o, paths[0])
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
			if pcode, handled := try_run_files_parallel(o, &cfg, fplan, sh, worker, &osink, emit, &pin, paths, stdin_override, base_runner, &lazy_pool, &has_lazy_pool, parallel_allowed, stderr_w, alloc, fast_exit = fast_exit); handled {
				return pcode
			}
		}
	}

	// Sequential per-file streaming loop (shared by both jq and JSONPath).
	has_open_err, has_exec_err := false, false
	total_bad := u64(0)
	seen_non_empty_json := false
	bad_ctx: Quarantine_Bad_Ctx
	hint_checked := false
	hint_missing, hint_suggest := "", ""
	defer if !fast_exit {
		if hint_missing != "" { delete(hint_missing, alloc) }
		if hint_suggest != "" { delete(hint_suggest, alloc) }
	}
	for p, fidx in paths {
		if walk_report_unlisted(o, p, stderr_w) {
			has_open_err = true
			continue
		}
		fp: File_Policy
		file_o := o^
		if has_cfg_rules {
			fp = resolve_file_policy(o, p, alloc)
			file_o = options_with_policy(o, &fp)
		}
		defer file_policy_destroy(&fp)
		disp := "<stdin>" if p == "-" else p
		sp, fr := detect_file_spec(&file_o, p, alloc)
		fe, _ := engine.entry_of_spec(sp)
		sh.xml_schema_desc = nil
		if file_o.xml_arrays == .Schema && file_o.schema_file != "" {
			if !has_cfg_rules && file_o.schema_file == o.schema_file && base_xml_sc != nil {
				sh.xml_schema_desc = base_xml_sc.description
			} else if .Xml_Arrays in fe.caps {
				fsc, fsc_ok := schema_cache_get(&xml_sc_cache, &file_o, file_o.schema_file, stderr_w, stdin_override)
				if !fsc_ok {
					return flush_and_teardown(worker, &osink, stderr_w, alloc, EXIT_USAGE, false)
				}
				sh.xml_schema_desc = fsc.description
			}
		}
		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(fe))
		if !rok {
			if v.data_err {
				has_exec_err = true
				if file_o.jsonpath || !file_o.skip_bad {
					return flush_and_teardown(worker, &osink, stderr_w, alloc, EXIT_USAGE if has_open_err else EXIT_RUNTIME, false)
				}
			} else {
				has_open_err = true
			}
			continue
		}
		b := v.data
		if fe.id == .Json && len(b) > 0 {
			if seen_non_empty_json && has_utf8_bom(b) {
				_ = out_stream_flush(&osink)
				print_located_error(stderr_w, "stury: parse error", disp, b, 0, "Expected a value")
				input_view_release(&v)
				return flush_and_teardown(worker, &osink, stderr_w, alloc, EXIT_USAGE if has_open_err else EXIT_RUNTIME, false)
			}
			seen_non_empty_json = true
		}
		size_hint := i64(len(b)) if len(paths) == 1 else i64(0)
		cur_runner := ensure_lazy_pool(base_runner, &lazy_pool, &has_lazy_pool, &file_o, size_hint) if (runner == nil && parallel_allowed && len(b) >= parallel_min_bytes) else runner
		skip_release := fast_exit && fidx == len(paths) - 1

		res, pin_code := exec_query_on_bytes(&file_o, &cfg, plan_ptr, sh, worker, &osink, emit, &qw, cur_runner, b, disp, sp, fr, fidx, len(paths), &bad_ctx, &pin, stderr_w, alloc)
		flush_deferred_errs(sh, &osink, stderr_w)
		if pin_code != EXIT_OK {
			if !skip_release { input_view_release(&v) }
			return flush_and_teardown(worker, &osink, stderr_w, alloc, EXIT_USAGE if has_open_err else pin_code, false)
		}
		if want_tty_hint && !hint_checked && (res.err == .Failed || sh.merge.last_was_err || (res.err == .None && sh.merge.total_emitted > 0 && sh.merge.last_falsy)) {
			hint_checked = true
			if hm, hs, hok := find_missing_field_suggestion(jq_plan.contract.main.paths, b, sp, fr, read_opts_of(&file_o, sp, nil), alloc); hok {
				hint_missing, hint_suggest = hm, hs
			}
		}
		if res.bad_records > 0 && file_o.skip_bad { total_bad += res.bad_records }
		if res.err != .None && res.err != .Stopped {
			_ = out_stream_flush(&osink)
			fcode := handle_shared_result(&file_o, sh, res, disp, b, sp, stderr_w, alloc)
			if !skip_release { input_view_release(&v) }
			if res.err == .Halted {
				return flush_and_teardown(worker, &osink, stderr_w, alloc, fcode, fcode == EXIT_OK && !has_open_err)
			}
			if res.err == .Failed && hint_suggest != "" {
				fmt.wprintf(stderr_w, "stury: hint: field %q not found; did you mean %q?\n", hint_missing, hint_suggest)
				delete(hint_missing, alloc); hint_missing = ""
				delete(hint_suggest, alloc); hint_suggest = ""
			}
			has_exec_err = true
			if file_o.jsonpath || !file_o.skip_bad {
				return flush_and_teardown(worker, &osink, stderr_w, alloc, EXIT_USAGE if has_open_err else fcode, false)
			}
		} else if !skip_release {
			input_view_release(&v)
		}
		if osink.failed { return report_out_stream_error(&osink, stderr_w) }
		if res.err == .Stopped && o.sql && worker.sql_run.limit_reached {
			break
		}
	}

	if o.sql && sql_prog.exec_mode == .Pipeline && !has_open_err && !has_exec_err && !osink.failed {
		if cfg.to_tabular && !ensure_tab_writer(o, &cfg, worker, &osink, alloc) {
			has_exec_err = true
		} else {
			ex := cw_extra(worker)
			wfn := ex.file_name if ex != nil else ""
			if _, fee := stury.session_finish_sql_pipeline(worker, emit, wfn); fee != .None && fee != .Stopped {
				_ = out_stream_flush(&osink)
				fcode := handle_shared_result(o, sh, {err = fee}, wfn if wfn != "" else "<sql>", nil, engine.spec_of_id(.Json), stderr_w, alloc)
				return flush_and_teardown(worker, &osink, stderr_w, alloc, fcode, false)
			}
		}
	}

	had_bad := total_bad > 0
	if had_bad && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", total_bad, "" if total_bad == 1 else "s")
	}
	flush_end := !has_open_err && !has_exec_err && !had_bad && !qw.write_failed
	if tcode := finish_query_writers(worker, &osink, stderr_w, alloc, flush_render = flush_end); tcode != EXIT_OK {
		if osink.failed || !out_stream_flush(&osink) { return report_out_stream_error(&osink, stderr_w) }
		return tcode
	}
	if !out_stream_flush(&osink) { return report_out_stream_error(&osink, stderr_w) }
	if qw.write_failed || has_open_err { return EXIT_USAGE }
	if has_exec_err || had_bad { return EXIT_RUNTIME }
	final_code := finalize_shared_status(o, sh, &osink, stderr_w)
	if hint_suggest != "" && ((final_code == EXIT_OK && sh.merge.total_emitted > 0 && sh.merge.last_falsy) || (final_code == EXIT_RUNTIME && sh.merge.last_was_err)) {
		fmt.wprintf(stderr_w, "stury: hint: field %q not found; did you mean %q?\n", hint_missing, hint_suggest)
	}
	return final_code
}

// ---- TTY-Gated Plain-Filter "Did You Mean" Suggestions ----

@(private = "file")
TTY_HINT_MAX_BYTES :: 256 * 1024
@(private = "file")
TTY_HINT_MAX_KEYS :: 256
@(private = "file")
TTY_HINT_MAX_KEY_LEN :: 96

@(private)
should_emit_tty_field_hint :: proc "contextless" (o: ^Options) -> bool {
	if o == nil { return false }
	return o.stderr_is_tty && !o.raw && !o.exit_status &&
		!o.jsonpath && !o.sql && !o.null_input && !o.raw_input &&
		!o.stream && !o.slurp && !o.explain && !o.where_mode && !o.follow && !o.each
}

@(private = "file")
tty_hint_ascii_lower :: #force_inline proc "contextless" (c: u8) -> u8 {
	return c + ('a' - 'A') if (c >= 'A' && c <= 'Z') else c
}

// Computes Damerau-Levenshtein edit distance (transpositions cost 1), returning 3 if > 2.
@(private = "file")
tty_hint_edit_dist :: proc "contextless" (a, b: string, fold_case: bool) -> int {
	na, nb := len(a), len(b)
	if na == 0 || nb == 0 || na > TTY_HINT_MAX_KEY_LEN || nb > TTY_HINT_MAX_KEY_LEN {
		return 3
	}
	if abs(na - nb) > 2 {
		return 3
	}
	row0: [TTY_HINT_MAX_KEY_LEN + 1]int
	row1: [TTY_HINT_MAX_KEY_LEN + 1]int
	row2: [TTY_HINT_MAX_KEY_LEN + 1]int
	prev2, prev1, curr := row0[:], row1[:], row2[:]
	for j in 0 ..= nb { prev1[j] = j }
	for i in 1 ..= na {
		curr[0] = i
		ca := tty_hint_ascii_lower(a[i - 1]) if fold_case else a[i - 1]
		ca_prev := (tty_hint_ascii_lower(a[i - 2]) if fold_case else a[i - 2]) if i > 1 else 0
		row_min := curr[0]
		for j in 1 ..= nb {
			cb := tty_hint_ascii_lower(b[j - 1]) if fold_case else b[j - 1]
			cost := 0 if ca == cb else 1
			d := min(prev1[j] + 1, curr[j - 1] + 1, prev1[j - 1] + cost)
			if i > 1 && j > 1 {
				cb_prev := tty_hint_ascii_lower(b[j - 2]) if fold_case else b[j - 2]
				if ca == cb_prev && ca_prev == cb {
					d = min(d, prev2[j - 2] + 1)
				}
			}
			curr[j] = d
			if d < row_min { row_min = d }
		}
		if row_min > 2 {
			return 3
		}
		prev2, prev1, curr = prev1, curr, prev2
	}
	return prev1[nb]
}

@(private = "file")
tty_hint_is_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 { return false }
	c0 := s[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_') { return false }
	for c in transmute([]u8)s[1:] {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') { return false }
	}
	return true
}

@(private = "file")
tty_hint_append_step :: proc(sb: ^strings.Builder, step: tape.Step) {
	switch s in step {
	case tape.Name:
		name := string(s)
		if tty_hint_is_ident(name) {
			fmt.sbprintf(sb, ".%s", name)
		} else {
			fmt.sbprintf(sb, "[%q]", name)
		}
	case tape.Index:
		fmt.sbprintf(sb, "[%d]", int(s))
	case tape.All:
		strings.write_string(sb, "[]")
	case tape.Slice:
		strings.write_string(sb, "[:]")
	case tape.Descend:
		strings.write_string(sb, "..")
	}
}

@(private = "file")
tty_hint_format_path :: proc(prefix: []tape.Step, leaf_key: string, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 48, alloc)
	need_dot := false
	if len(prefix) > 0 {
		switch s0 in prefix[0] {
		case tape.Name:
			need_dot = !tty_hint_is_ident(string(s0))
		case tape.Index, tape.All, tape.Slice:
			need_dot = true
		case tape.Descend:
		}
	} else {
		need_dot = !tty_hint_is_ident(leaf_key)
	}
	if need_dot {
		strings.write_byte(&sb, '.')
	}
	for step in prefix {
		tty_hint_append_step(&sb, step)
	}
	tty_hint_append_step(&sb, tape.Name(leaf_key))
	return strings.to_string(sb)
}

@(private = "file")
tty_hint_closest_key :: proc(r: tape.Reader, obj: tape.Node_Index, wanted: string, alloc: runtime.Allocator) -> (best: string, ok: bool) {
	if len(wanted) == 0 || len(wanted) > TTY_HINT_MAX_KEY_LEN {
		return "", false
	}
	it, _, cerr := tape.children(r, obj, alloc)
	if cerr != nil { return "", false }
	defer tape.destroy_children(&it)

	max_dist := 0 if len(wanted) <= 1 else (1 if len(wanted) <= 2 else 2)
	best_buf: [TTY_HINT_MAX_KEY_LEN]u8
	best_len := 0
	best_ci := 3
	best_cs := 4
	key_buf: [TTY_HINT_MAX_KEY_LEN]u8
	seen := 0
	for seen < TTY_HINT_MAX_KEYS {
		knode, _, pres := tape.next_child(r, &it, .Last)
		if pres != .Found { break }
		seen += 1
		room := tape.text_room(r.doc, knode)
		if room > len(key_buf) { continue }
		cand, cok := tape.node_text(r.doc, knode, key_buf[:])
		if !cok || len(cand) == 0 || cand == wanted { continue }
		ci := tty_hint_edit_dist(wanted, cand, fold_case = true)
		if ci > max_dist { continue }
		cs := tty_hint_edit_dist(wanted, cand, fold_case = false)
		if best_len == 0 || ci < best_ci || (ci == best_ci && (cs < best_cs || (cs == best_cs && cand < string(best_buf[:best_len])))) {
			copy(best_buf[:], cand)
			best_len = len(cand)
			best_ci = ci
			best_cs = cs
		}
	}
	if best_len == 0 {
		return "", false
	}
	cloned, aerr := strings.clone(string(best_buf[:best_len]), alloc)
	if aerr != nil { return "", false }
	return cloned, true
}

@(private = "file")
find_missing_field_in_doc :: proc(paths: []query.Demand_Path, doc: ^tape.Document, start_root: tape.Node_Index, alloc: runtime.Allocator) -> (missing_path, suggested_path: string, found: bool) {
	if doc == nil || len(doc.nodes) == 0 { return "", "", false }
	r := tape.Reader{doc = doc}
	for dp in paths {
		cur := start_root
		for step, si in dp.steps {
			if int(cur) >= len(doc.nodes) { break }
			switch s in step {
			case tape.Name:
				if doc.nodes[cur].kind != .Object { break }
				wanted := string(s)
				if child, pres := tape.member(r, cur, wanted); pres == .Found {
					cur = child
					continue
				}
				if best_key, ok := tty_hint_closest_key(r, cur, wanted, alloc); ok {
					defer delete(best_key, alloc)
					return tty_hint_format_path(dp.steps[:si], wanted, alloc), tty_hint_format_path(dp.steps[:si], best_key, alloc), true
				}
				break
			case tape.Index:
				if doc.nodes[cur].kind != .Array { break }
				if elem, pres := tape.element(r, cur, int(s)); pres == .Found {
					cur = elem
					continue
				}
				break
			case tape.All:
				if doc.nodes[cur].kind == .Array {
					if elem, pres := tape.element(r, cur, 0); pres == .Found {
						cur = elem
						continue
					}
				}
				break
			case tape.Slice, tape.Descend:
				break
			}
			break
		}
	}
	return "", "", false
}

// Inspects the first document of `src` against `paths` for a missing object key with a close
// sibling key (edit distance <= 2). Returns owned `(missing_path, suggested_path)` when found.
@(private)
find_missing_field_suggestion :: proc(
	paths: []query.Demand_Path,
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	alloc: runtime.Allocator,
) -> (missing_path, suggested_path: string, found: bool) {
	if len(paths) == 0 || len(src) == 0 {
		return "", "", false
	}
	e, ok := engine.entry_of_spec(sp)
	if !ok { return "", "", false }
	local_ro := ro
	local_ro.runner = nil
	eff_fr := promote_single_framing(e, fr)
	rec_bytes := src
	if !e.tabular && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
		it, iok := rec_loop_open(src, sp, eff_fr, local_ro, true, "", io.Writer{}, alloc)
		if !iok { return "", "", false }
		defer rec_loop_close(&it)
		got_rec := false
		for rec, _, err in rec_loop_next(&it) {
			if err != nil { continue }
			rec_bytes = rec
			got_rec = true
			break
		}
		if !got_rec { return "", "", false }
	}
	if len(rec_bytes) == 0 || len(rec_bytes) > TTY_HINT_MAX_BYTES {
		return "", "", false
	}
	doc, berr := engine.build(rec_bytes, sp, local_ro, alloc)
	if berr != nil { return "", "", false }
	defer tape.destroy_document(&doc)

	start_root := tape.ROOT
	if e.tabular && len(doc.nodes) > 0 && doc.nodes[tape.ROOT].kind == .Array {
		if first_row, pres := tape.element({doc = &doc}, tape.ROOT, 0); pres == .Found {
			start_root = first_row
		}
	}
	return find_missing_field_in_doc(paths, &doc, start_root, alloc)
}

@(private = "file")
emit_tty_field_hint :: proc(
	paths: []query.Demand_Path,
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) {
	if stderr_w.procedure == nil { return }
	if hm, hs, hok := find_missing_field_suggestion(paths, src, sp, fr, ro, alloc); hok {
		defer {
			delete(hm, alloc)
			delete(hs, alloc)
		}
		fmt.wprintf(stderr_w, "stury: hint: field %q not found; did you mean %q?\n", hm, hs)
	}
}
