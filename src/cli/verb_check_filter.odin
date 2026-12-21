package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/schema/schema"
import "stury:stury"

// Static filter checking (`stury check --filter`).

@(private = "file")
make_filter_check_opts :: proc(o: ^Options, cli_set: Cli_Flags, bl_mode: bool, extra_dsv := false) -> stury.Filter_Check_Options {
	fe, has_fe := engine.entry_of_spec(o.from_spec)
	cli_dsv := (cli_set & {.Delimiter, .Comment, .No_Header, .Ragged, .Lazy_Quotes}) != {}
	return {
		null_input = o.null_input,
		raw_input  = o.raw_input,
		slurp      = o.slurp,
		cells      = (o.has_from && has_fe && fe.tabular) || (!o.has_from && (cli_dsv || extra_dsv)),
		no_header  = o.dsv_in.no_header,
		infer      = o.infer,
		max_steps  = int(min(o.budget.steps, u64(max(int)))) if o.budget.steps > 0 else 0,
		max_errors = 0 if bl_mode else o.max_errors,
	}
}

@(private = "file")
compile_and_check_filter :: proc(
	fo: ^Options,
	src_or_path: string,
	default_src: string,
	ddl_table: string,
	sc: ^schema.Compiled,
	fopts: stury.Filter_Check_Options,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	stdin_override: Maybe([]u8) = nil,
	ci_rep: ^CI_Report = nil,
	fast_exit := false,
) -> (res: stury.Filter_Check_Result, code: int, ok: bool) {
	cerr: runtime.Allocator_Error
	if fo.jsonpath {
		jp_prog, jp_ok, jp_code := compile_jsonpath_cmd(fo, src_or_path, stderr_w, alloc, default_src = default_src, stdin_override = stdin_override, ci_rep = ci_rep)
		if !jp_ok { return {}, jp_code, false }
		defer if !fast_exit { stury.jsonpath_destroy(jp_prog) }
		res, cerr = stury.check_jsonpath_filter(jp_prog, sc, fopts, alloc)
	} else if fo.sql {
		allow_tbls := [1]string{ddl_table}
		allow_slice := allow_tbls[:] if ddl_table != "" else nil
		sql_prog, sql_ok, sql_code := compile_sql_cmd(fo, src_or_path, stderr_w, alloc, default_src = default_src, stdin_override = stdin_override, ci_rep = ci_rep, allow_main_tables = allow_slice)
		if !sql_ok { return {}, sql_code, false }
		defer if !fast_exit { stury.sql_destroy(sql_prog) }
		res, cerr = stury.check_sql_filter(sql_prog, sc, fopts, alloc)
	} else {
		err_sb: strings.Builder
		if ci_rep != nil { err_sb = strings.builder_make(0, 128, alloc) }
		defer if ci_rep != nil { strings.builder_destroy(&err_sb) }
		ew := strings.to_writer(&err_sb) if ci_rep != nil else stderr_w
		jq_prog, cok, ccode := compile_jq_cmd(fo, ew, alloc, stdin_override)
		if !cok {
			msg := ""
			if ci_rep != nil && strings.builder_len(err_sb) > 0 {
				raw := strings.to_string(err_sb)
				if stderr_w.procedure != nil { _, _ = io.write_string(stderr_w, raw) }
				msg = strings.trim_space(raw)
			}
			if ci_rep != nil && ccode == EXIT_COMPILE {
				if msg == "" { msg = "jq compile error" }
				_ = ci_report_push(ci_rep, {
					code       = "filter.compile",
					rule_name  = "Filter compile error",
					level      = .Error,
					file       = src_or_path,
					detail_key = msg,
					message    = msg,
					exit_code  = EXIT_COMPILE,
				})
			}
			return {}, ccode, false
		}
		defer if !fast_exit { jq.destroy_program(jq_prog) }
		wrap := stury.Jq_Program{prog = jq_prog}
		res, cerr = stury.check_jq_filter(&wrap, sc, fopts, alloc)
	}
	if cerr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return {}, EXIT_RUNTIME, false
	}
	return res, EXIT_OK, true
}

@(private = "file")
emit_filter_truncated_note :: proc(file_path: string, max_errors: int, stderr_w: io.Writer) {
	if stderr_w.procedure == nil { return }
	pfx := "stury: "
	if max_errors > 0 {
		if file_path != "" { fmt.wprintf(stderr_w, "%s%s: more filter errors past --max-errors %d\n", pfx, file_path, max_errors) }
		else               { fmt.wprintf(stderr_w, "%smore filter errors past --max-errors %d\n", pfx, max_errors) }
	} else {
		if file_path != "" { fmt.wprintf(stderr_w, "%s%s: filter check truncated before exploring all branches\n", pfx, file_path) }
		else               { fmt.wprintf(stderr_w, "%sfilter check truncated before exploring all branches\n", pfx) }
	}
}

@(private = "file")
emit_filter_errors_text :: proc(res: ^stury.Filter_Check_Result, file_path: string, max_errors: int, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	for e in res.errors {
		msg, merr := engine.check_filter_error_message(e, alloc)
		if merr != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return EXIT_RUNTIME
		}
		if stderr_w.procedure != nil {
			if file_path != "" {
				fmt.wprintf(stderr_w, "stury: filter error (%s): %s\n", file_path, msg)
			} else {
				fmt.wprintf(stderr_w, "stury: filter error: %s\n", msg)
			}
		}
		delete(msg, alloc)
	}
	if res.truncated {
		emit_filter_truncated_note(file_path, max_errors, stderr_w)
	}
	return EXIT_FALSY
}

@(private)
run_check_filter :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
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

	ddl_table := ""
	sc, sc_ok := compile_schema_file(o, o.schema_file, stderr_w, alloc, stdin_override, ddl_table_out = &ddl_table)
	if !sc_ok {
		if ddl_table != "" { delete(ddl_table, alloc) }
		return EXIT_USAGE
	}
	defer if !fast_exit {
		if ddl_table != "" { delete(ddl_table, alloc) }
		schema.destroy(sc)
	}

	bl, report_base_dir, bl_existed, bl_mode, bl_ok := baseline_load_opts(o, stderr_w, alloc)
	if !bl_ok { return EXIT_USAGE }
	defer if bl_mode && !fast_exit { baseline_destroy(&bl) }
	defer if report_base_dir != "" && !fast_exit { delete(report_base_dir, alloc) }

	use_ci := is_ci_report(o.report) || bl_mode
	vb: Verb_Budget
	ci_rep: CI_Report
	if use_ci {
		balloc := verb_budget_init(&vb, alloc, o.budget.memory)
		ci_report_init(&ci_rep, balloc, "stury check --filter", report_base_dir)
	}
	defer if use_ci {
		if !fast_exit { ci_report_destroy(&ci_rep) }
		verb_budget_destroy(&vb, fast_exit)
	}
	ci_ptr := &ci_rep if use_ci else nil
	file_path := ft if (o.from_file && ft != "-") else ""

	fopts := make_filter_check_opts(o, o.cli_set, bl_mode)
	fo := o^
	fo.filter = o.check_filter
	res, ccode, cok := compile_and_check_filter(&fo, ft, ft, ddl_table, sc, fopts, stderr_w, alloc, stdin_override = stdin_override, ci_rep = ci_ptr, fast_exit = fast_exit)
	if !cok {
		if use_ci && ccode == EXIT_COMPILE && len(ci_rep.findings) > 0 {
			_ = ci_report_add_target(&ci_rep, file_path, "<filter>")
			osink: Out_Stream
			out_stream_init_stdout(&osink, stdout_w, o, rctx)
			if bl_mode {
				return baseline_finish_check(o, &ci_rep, &bl, bl_existed, true, false, EXIT_COMPILE, &osink, stderr_w, alloc)
			}
			if ecode := ci_report_finish_emit(&ci_rep, o.report, &osink, stderr_w, alloc); ecode != EXIT_OK { return ecode }
			if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
		}
		return ccode
	}
	defer if !fast_exit { stury.filter_check_result_destroy(&res) }

	if use_ci {
		_ = ci_report_add_target(&ci_rep, file_path, "<filter>")
		if res.truncated { ci_rep.truncated = true }
		if !res.valid && !ci_record_filter_errors(&ci_rep, file_path, res.errors, alloc) {
			ci_rep.oom = true
		}
		osink: Out_Stream
		out_stream_init_stdout(&osink, stdout_w, o, rctx)
		if bl_mode {
			return baseline_finish_check(o, &ci_rep, &bl, bl_existed, true, res.truncated, EXIT_OK, &osink, stderr_w, alloc)
		}
		if ecode := ci_report_finish_emit(&ci_rep, o.report, &osink, stderr_w, alloc); ecode != EXIT_OK { return ecode }
		if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
		return EXIT_OK if res.valid else EXIT_FALSY
	}

	if res.valid {
		if res.truncated { emit_filter_truncated_note("", o.max_errors, stderr_w) }
		return EXIT_OK
	}

	return emit_filter_errors_text(&res, "", o.max_errors, stderr_w, alloc)
}

// Static filter check for one file matched by a filter-check `[[rules]]` entry in `stury.toml`.
// Reports findings into the shared `ci_rep` (for CI reports / baselines) or directly to stderr/stdout.
@(private)
check_config_filter_file :: proc(
	o: ^Options,
	cfg: ^Project_Config,
	hit: Walk_Filter_Hit,
	sc_cache: ^Schema_Cache,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report = nil,
) -> (code: int, open_err: bool) {
	if hit.filter_idx < 0 || hit.filter_idx >= len(cfg.filters) {
		return EXIT_OK, false
	}
	fl := &cfg.filters[hit.filter_idx]
	// Build effective options for schema compilation and filter compilation (CLI flags override rule).
	fo := o^
	schema_path := o.schema_file if .Schema in o.cli_set else fl.schema_path
	schema_disp := o.schema_file if .Schema in o.cli_set else fl.schema_raw
	if o.explain_config && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "%s: filter lang=%s, schema=%s (rule #%d)\n", hit.path, FILTER_LANG_CHOICES[int(fl.lang)], schema_disp, fl.rule_index)
	}
	fo.schema_file = schema_path
	apply_compiled_schema_opts(&fo, &fl.schema_opts, o.cli_set)
	fo.jsonpath = o.jsonpath || (fl.lang == .Jsonpath)
	fo.sql = o.sql || (fl.lang == .Sql)
	fo.from_file = true
	fo.filter = hit.path
	fo.check_filter = hit.path
	if fl.has_format && .From not_in o.cli_set {
		fo.has_from = true
		fo.from_spec = fl.format_spec
		fo.from_framing = fl.format_framing
	}
	if fl.has_infer && .Infer not_in o.cli_set { fo.infer, fo.dsv_in.infer = fl.infer, fl.infer }
	if fl.has_no_header && .No_Header not_in o.cli_set {
		fo.dsv_in.no_header = fl.no_header
		if fl.no_header { fo.dsv_in_set = true }
	}
	if fl.has_slurp && !o.slurp { fo.slurp = fl.slurp }
	if fl.has_raw_input && !o.raw_input { fo.raw_input = fl.raw_input }
	if fl.has_null_input && !o.null_input { fo.null_input = fl.null_input }

	sc: ^schema.Compiled
	sc_owned := false
	ddl_table := ""
	if fo.sql && is_ddl_schema_path(schema_path) {
		sc_ok: bool
		sc, sc_ok = compile_schema_file(&fo, schema_path, stderr_w, alloc, ddl_table_out = &ddl_table)
		if !sc_ok {
			if ddl_table != "" { delete(ddl_table, alloc) }
			return EXIT_USAGE, true
		}
		sc_owned = true
	} else {
		sc_ok: bool
		sc, sc_ok = schema_cache_get(sc_cache, &fo, schema_path, stderr_w)
		if !sc_ok { return EXIT_USAGE, true }
	}
	defer {
		if ddl_table != "" { delete(ddl_table, alloc) }
		if sc_owned && sc != nil { schema.destroy(sc) }
	}

	bl_mode := o.baseline_file != "" || o.update_baseline_file != ""
	fopts := make_filter_check_opts(&fo, o.cli_set, bl_mode, extra_dsv = fl.has_no_header && fl.no_header)
	res, ccode, cok := compile_and_check_filter(&fo, hit.path, "", ddl_table, sc, fopts, stderr_w, alloc, ci_rep = ci_rep)
	if !cok { return ccode, ccode == EXIT_USAGE }
	defer stury.filter_check_result_destroy(&res)

	if ci_rep != nil {
		if res.truncated { ci_rep.truncated = true }
		if !res.valid && !ci_record_filter_errors(ci_rep, hit.path, res.errors, alloc) {
			ci_rep.oom = true
			return EXIT_RUNTIME, false
		}
		return EXIT_OK if res.valid else EXIT_FALSY, false
	}

	if res.valid {
		if res.truncated { emit_filter_truncated_note(hit.path, o.max_errors, stderr_w) }
		return EXIT_OK, false
	}

	return emit_filter_errors_text(&res, hit.path, o.max_errors, stderr_w, alloc), false
}
