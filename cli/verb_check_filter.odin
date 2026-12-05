package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"
import "stury:jq"
import "stury:jsonpath"
import "stury:lib/query"
import "stury:lib/schema/schema"
import "stury:sql"

// ---- `stury check --filter` ----

@(private)
run_check_filter :: proc(
	o: ^Options,
	stdout_w, stderr_w: io.Writer,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
	fast_exit := rctx_fast_exit(rctx)
	ft, has_f := o.check_filter.?
	if !has_f {
		fmt.wprintln(stderr_w, "stury: check --filter requires a filter expression")
		return EXIT_USAGE
	}

	sc, _, sc_ok := compile_schema_file(o, o.schema_file, stderr_w, alloc)
	if !sc_ok {
		return EXIT_USAGE
	}
	defer if !fast_exit { schema.destroy(sc) }

	bl, bl_base_dir, bl_existed, bl_mode, bl_ok := baseline_load_opts(o, stderr_w, alloc)
	if !bl_ok { return EXIT_USAGE }
	defer if bl_mode && !fast_exit { baseline_destroy(&bl) }
	defer if bl_base_dir != "" && !fast_exit { delete(bl_base_dir, alloc) }

	report_base_dir := bl_base_dir
	report_base_owned := false
	if !bl_mode {
		rbd, rbd_ok := resolve_report_base_dir(o, "", stderr_w, alloc)
		if !rbd_ok { return EXIT_USAGE }
		report_base_dir = rbd
		report_base_owned = rbd != ""
	}
	defer if report_base_owned && !fast_exit { delete(report_base_dir, alloc) }

	paths: []query.Demand_Path
	perr: runtime.Allocator_Error
	paths_truncated: bool
	jp_prog: ^jsonpath.Program
	jq_prog: ^jq.Program
	sql_prog: ^sql.Program
	defer if !fast_exit {
		if jp_prog != nil { jsonpath.destroy_program(jp_prog) }
		if jq_prog != nil { jq.destroy_program(jq_prog) }
		if sql_prog != nil { sql.destroy_program(sql_prog) }
	}
	if o.jsonpath {
		jp_raw, jp_owned := ft, false
		jp_src, jp_disp := ft, "<jsonpath>"
		if o.from_file {
			fb, rok := read_path_or_stdin(ft, false, stderr_w, alloc)
			if !rok { return EXIT_USAGE }
			if bytes.index_byte(fb, 0) >= 0 {
				delete(fb, alloc)
				fmt.wprintln(stderr_w, "stury: error: program file contains NUL bytes")
				return EXIT_USAGE
			}
			jp_raw, jp_owned = string(fb), true
			jp_src = strings.trim_space(jp_raw)
			jp_disp = ft
		}
		defer if jp_owned { delete(jp_raw, alloc) }

		cerr: jsonpath.Compile_Error
		jp_prog, cerr = jsonpath.compile(jp_src, {max_depth = int(o.budget.depth)}, alloc)
		if cerr.kind != .None {
			print_located_error(stderr_w, "stury: jsonpath error", jp_disp, transmute([]u8)jp_src, u64(max(cerr.offset, 0)), cerr.message)
			jsonpath.destroy_program(jp_prog)
			jp_prog = nil
			return EXIT_COMPILE
		}

		paths, perr = jsonpath.static_paths(jp_prog, alloc, &paths_truncated)
		if perr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
	} else if o.sql {
		sql_raw, sql_owned := ft, false
		sql_src, sql_disp := ft, "<sql>"
		if o.from_file {
			fb, rok := read_path_or_stdin(ft, false, stderr_w, alloc)
			if !rok { return EXIT_USAGE }
			if bytes.index_byte(fb, 0) >= 0 {
				delete(fb, alloc)
				fmt.wprintln(stderr_w, "stury: error: program file contains NUL bytes")
				return EXIT_USAGE
			}
			sql_raw, sql_owned = string(fb), true
			sql_src = strings.trim_space(sql_raw)
			sql_disp = ft
		}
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

		embed_reg := cli_embed_registry()
		cerr: sql.Compile_Error
		sql_prog, cerr = sql.compile(sql_src, {
			max_depth    = int(o.budget.depth),
			aux_names    = aux_names,
			visible_vars = vis_vars,
			embed        = &embed_reg,
		}, alloc)
		defer sql.destroy_compile_error(&cerr)
		if cerr.kind != .None {
			print_located_error(stderr_w, "stury: sql error", sql_disp, transmute([]u8)sql_src, u64(max(cerr.offset, 0)), cerr.message)
			sql.destroy_program(sql_prog)
			sql_prog = nil
			return EXIT_COMPILE
		}

		paths, perr = sql.static_paths(sql_prog, alloc)
		if perr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
	} else {
		fo := o^
		fo.filter = o.check_filter
		cok: bool
		ccode: int
		jq_prog, cok, ccode = compile_jq_cmd(&fo, stderr_w, alloc)
		if !cok {
			return ccode
		}

		paths, perr = jq.static_paths(jq_prog, alloc, &paths_truncated)
		if perr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
	}
	defer if !fast_exit { query.destroy_demand_paths(paths, alloc) }

	fe, has_fe := engine.entry_of_spec(o.from_spec)
	cli_dsv := (o.cli_set & {.Delimiter, .Comment, .No_Header, .Ragged, .Lazy_Quotes}) != {}
	cells := (o.has_from && has_fe && fe.tabular) || (!o.has_from && cli_dsv)
	fopts := engine.Filter_Check_Options {
		lang       = .Sql if o.sql else (.Jsonpath if o.jsonpath else .Jq),
		null_input = o.null_input,
		raw_input  = o.raw_input,
		slurp      = o.slurp,
		cells      = cells,
		no_header  = o.dsv_in.no_header,
		infer      = o.infer,
		max_steps  = int(min(o.budget.steps, u64(max(int)))) if o.budget.steps > 0 else 0,
		max_errors = 0 if bl_mode else o.max_errors,
	}

	res, cerr := engine.check_filter_paths(paths, sc.description, fopts, alloc)
	if cerr != nil {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	defer if !fast_exit { engine.filter_check_result_destroy(&res) }
	if paths_truncated {
		res.truncated = true
	}

	if is_ci_report(o.report) || bl_mode {
		bguard: Locked_Allocator
		balloc := locked_allocator_of(&bguard, alloc, o.budget.memory) if o.budget.memory > 0 else alloc
		defer if o.budget.memory > 0 && !fast_exit { locked_allocator_destroy(&bguard) }

		ci_rep: CI_Report
		ci_report_init(&ci_rep, balloc, "stury check --filter", report_base_dir)
		defer if !fast_exit { ci_report_destroy(&ci_rep) }
		file_path := ft if (o.from_file && ft != "-") else ""
		_ = ci_report_add_target(&ci_rep, file_path, "<filter>")
		if !res.valid && !ci_record_filter_errors(&ci_rep, file_path, res.errors, alloc) {
			ci_rep.oom = true
		}
		osink: Out_Stream
		out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
		if bl_mode {
			return baseline_finish_check(o, &ci_rep, &bl, bl_existed, true, paths_truncated, EXIT_OK, &osink, stderr_w, alloc)
		}
		if ecode, eok := ci_report_finish_emit(&ci_rep, o.report, &osink, stderr_w, alloc); !eok { return ecode }
		if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
		return EXIT_OK if res.valid else EXIT_FALSY
	}

	if res.valid {
		return EXIT_OK
	}

	if o.report == .Problem {
		ci_rep: CI_Report
		ci_report_init(&ci_rep, alloc)
		defer ci_report_destroy(&ci_rep)
		osink: Out_Stream
		out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
		if !ci_record_filter_errors(&ci_rep, "", res.errors, alloc) ||
		   !emit_problem_object(&osink, "", ci_rep.findings[:], res.truncated, true, alloc) ||
		   !out_stream_flush(&osink) {
			if osink.failed { return report_stdout_error(stderr_w, osink.io_err) }
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		return EXIT_FALSY
	}

	for e in res.errors {
		msg, merr := engine.check_filter_error_message(e, alloc)
		if merr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		fmt.wprintf(stderr_w, "stury: filter error: %s\n", msg)
		delete(msg, alloc)
	}
	if res.truncated && o.max_errors > 0 && len(res.errors) >= o.max_errors {
		fmt.wprintf(stderr_w, "stury: more filter errors past --max-errors %d\n", o.max_errors)
	}
	return EXIT_FALSY
}

// Static filter check for one file matched by a `[[filters]]` rule in `stury.toml`.
// Reports findings into the shared `ci_rep` (for CI reports / baselines) or directly to stderr/stdout.
@(private)
check_config_filter_file :: proc(
	o: ^Options,
	cfg: ^Project_Config,
	hit: Walk_Filter_Hit,
	sc_cache: ^Schema_Cache,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report = nil,
	bl_filter: ^Baseline_Filter = nil,
) -> (code: int, open_err: bool) {
	if hit.filter_idx < 0 || hit.filter_idx >= len(cfg.filters) {
		return EXIT_OK, false
	}
	fl := &cfg.filters[hit.filter_idx]
	// Build effective options for schema compilation and filter compilation (CLI flags override [[filters]]).
	fo := o^
	schema_path := o.schema_file if .Schema in o.cli_set else fl.schema_path
	schema_disp := o.schema_file if .Schema in o.cli_set else fl.schema_raw
	if o.explain && stderr_w.procedure != nil {
		lang_s := "jsonpath" if fl.lang == .Jsonpath else "jq"
		fmt.wprintf(stderr_w, "%s: filter lang=%s, schema=%s (filter #%d)\n", hit.path, lang_s, schema_disp, hit.filter_idx + 1)
	}
	fo.schema_file = schema_path
	if fl.has_schema_ref && .Schema_Ref not_in o.cli_set { fo.schema_ref = fl.schema_ref }
	if fl.has_schema_draft && .Schema_Draft not_in o.cli_set { fo.schema_draft = fl.schema_draft }
	if fl.has_format_assert && .Format_Assert not_in o.cli_set { fo.format_assert = fl.format_assert }
	fo.jsonpath = o.jsonpath || (fl.lang == .Jsonpath)
	fo.from_file = true
	fo.filter = hit.path
	fo.check_filter = hit.path
	if fl.has_from && .From not_in o.cli_set {
		fo.has_from = true
		fo.from_spec = fl.from_spec
		fo.from_framing = fl.from_framing
	}
	if fl.has_infer && .Infer not_in o.cli_set { fo.infer, fo.dsv_in.infer = fl.infer, fl.infer }
	if fl.has_no_header && .No_Header not_in o.cli_set {
		fo.dsv_in.no_header = fl.no_header
		if fl.no_header { fo.dsv_in_set = true }
	}
	if fl.has_slurp && !o.slurp { fo.slurp = fl.slurp }
	if fl.has_raw_input && !o.raw_input { fo.raw_input = fl.raw_input }
	if fl.has_null_input && !o.null_input { fo.null_input = fl.null_input }

	sc, sc_ok := schema_cache_get(sc_cache, &fo, schema_path, stderr_w)
	if !sc_ok { return EXIT_USAGE, true }

	paths: []query.Demand_Path
	perr: runtime.Allocator_Error
	paths_truncated: bool
	jp_prog: ^jsonpath.Program
	jq_prog: ^jq.Program
	defer {
		if jp_prog != nil { jsonpath.destroy_program(jp_prog) }
		if jq_prog != nil { jq.destroy_program(jq_prog) }
	}
	if fo.jsonpath {
		fb, rok := read_path_or_stdin(hit.path, false, stderr_w, alloc)
		if !rok { return EXIT_USAGE, true }
		defer delete(fb, alloc)
		if bytes.index_byte(fb, 0) >= 0 {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: program file %s contains NUL bytes\n", hit.path)
			}
			return EXIT_USAGE, true
		}
		jp_src := strings.trim_space(string(fb))
		cerr: jsonpath.Compile_Error
		jp_prog, cerr = jsonpath.compile(jp_src, {max_depth = int(fo.budget.depth)}, alloc)
		if cerr.kind != .None {
			if ci_rep != nil {
				_ = ci_report_push(ci_rep, {
					code       = "filter.compile",
					rule_name  = "Filter compile error",
					level      = .Error,
					file       = hit.path,
					detail_key = cerr.message,
					message    = cerr.message,
					exit_code  = EXIT_COMPILE,
				})
			} else {
				print_located_error(stderr_w, "stury: jsonpath error", hit.path, transmute([]u8)jp_src, u64(max(cerr.offset, 0)), cerr.message)
			}
			jsonpath.destroy_program(jp_prog)
			jp_prog = nil
			return EXIT_COMPILE, false
		}
		paths, perr = jsonpath.static_paths(jp_prog, alloc, &paths_truncated)
		if perr != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return EXIT_RUNTIME, false
		}
	} else {
		cok: bool
		ccode: int
		jq_prog, cok, ccode = compile_jq_cmd(&fo, stderr_w, alloc)
		if !cok {
			if ci_rep != nil && ccode == EXIT_COMPILE {
				_ = ci_report_push(ci_rep, {
					code       = "filter.compile",
					rule_name  = "Filter compile error",
					level      = .Error,
					file       = hit.path,
					detail_key = "jq compile error",
					message    = "jq compile error",
					exit_code  = EXIT_COMPILE,
				})
			}
			return ccode, ccode == EXIT_USAGE
		}
		paths, perr = jq.static_paths(jq_prog, alloc, &paths_truncated)
		if perr != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return EXIT_RUNTIME, false
		}
	}
	defer query.destroy_demand_paths(paths, alloc)

	fe, has_fe := engine.entry_of_spec(fo.from_spec)
	cli_dsv := (o.cli_set & {.Delimiter, .Comment, .No_Header, .Ragged, .Lazy_Quotes}) != {}
	cells := (fo.has_from && has_fe && fe.tabular) || (!fo.has_from && (cli_dsv || (fl.has_no_header && fl.no_header)))
	bl_mode := o.baseline_file != "" || o.update_baseline_file != ""
	fopts := engine.Filter_Check_Options{
		lang       = .Jsonpath if fo.jsonpath else .Jq,
		null_input = fo.null_input,
		raw_input  = fo.raw_input,
		slurp      = fo.slurp,
		cells      = cells,
		no_header  = fo.dsv_in.no_header,
		infer      = fo.infer,
		max_steps  = int(min(fo.budget.steps, u64(max(int)))) if fo.budget.steps > 0 else 0,
		max_errors = 0 if bl_mode else fo.max_errors,
	}

	res, cerr := engine.check_filter_paths(paths, sc.description, fopts, alloc)
	if cerr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return EXIT_RUNTIME, false
	}
	defer engine.filter_check_result_destroy(&res)
	if paths_truncated { res.truncated = true }

	if ci_rep != nil {
		if !res.valid && !ci_record_filter_errors(ci_rep, hit.path, res.errors, alloc) {
			ci_rep.oom = true
			return EXIT_RUNTIME, false
		}
		return EXIT_OK if res.valid else EXIT_FALSY, false
	}

	if res.valid { return EXIT_OK, false }

	if bl_filter != nil {
		local_ci: CI_Report
		ci_report_init(&local_ci, alloc, "stury check", bl_filter.base_dir)
		defer ci_report_destroy(&local_ci)
		if !ci_record_filter_errors(&local_ci, hit.path, res.errors, alloc) {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return EXIT_RUNTIME, false
		}
		any_active := false
		for f in local_ci.findings {
			if baseline_filter_take(bl_filter, f.fingerprint) { continue }
			any_active = true
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: filter error (%s): %s\n", hit.path, f.message)
			}
		}
		return EXIT_FALSY if any_active else EXIT_OK, false
	}

	if o.report == .Problem {
		local_ci: CI_Report
		ci_report_init(&local_ci, alloc)
		defer ci_report_destroy(&local_ci)
		if !ci_record_filter_errors(&local_ci, hit.path, res.errors, alloc) ||
		   !emit_problem_object(osink, hit.path, local_ci.findings[:], res.truncated, true, alloc) {
			if osink.failed { return EXIT_USAGE, false }
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return EXIT_RUNTIME, false
		}
		return EXIT_FALSY, false
	}

	for e in res.errors {
		msg, merr := engine.check_filter_error_message(e, alloc)
		if merr != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return EXIT_RUNTIME, false
		}
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: filter error (%s): %s\n", hit.path, msg)
		}
		delete(msg, alloc)
	}
	if res.truncated && o.max_errors > 0 && len(res.errors) >= o.max_errors && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "%s: more filter errors past --max-errors %d\n", hit.path, o.max_errors)
	}
	return EXIT_FALSY, false
}
