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

	paths: []query.Demand_Path
	perr: runtime.Allocator_Error
	paths_truncated: bool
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

		jp_prog, cerr := jsonpath.compile(jp_src, {max_depth = int(o.budget.depth)}, alloc)
		if cerr.kind != .None {
			print_located_error(stderr_w, "stury: jsonpath error", jp_disp, transmute([]u8)jp_src, u64(max(cerr.offset, 0)), cerr.message)
			jsonpath.destroy_program(jp_prog)
			return EXIT_COMPILE
		}
		defer if !fast_exit { jsonpath.destroy_program(jp_prog) }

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
		sql_prog, cerr := sql.compile(sql_src, {
			max_depth    = int(o.budget.depth),
			aux_names    = aux_names,
			visible_vars = vis_vars,
			embed        = &embed_reg,
		}, alloc)
		defer sql.destroy_compile_error(&cerr)
		if cerr.kind != .None {
			print_located_error(stderr_w, "stury: sql error", sql_disp, transmute([]u8)sql_src, u64(max(cerr.offset, 0)), cerr.message)
			sql.destroy_program(sql_prog)
			return EXIT_COMPILE
		}
		defer if !fast_exit { sql.destroy_program(sql_prog) }

		paths, perr = sql.static_paths(sql_prog, alloc)
		if perr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
	} else {
		fo := o^
		fo.filter = o.check_filter
		jq_prog, cok, ccode := compile_jq_cmd(&fo, stderr_w, alloc)
		if !cok {
			return ccode
		}
		defer if !fast_exit { jq.destroy_program(jq_prog) }

		paths, perr = jq.static_paths(jq_prog, alloc, &paths_truncated)
		if perr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
	}
	defer if !fast_exit { query.destroy_demand_paths(paths, alloc) }

	fe, has_fe := engine.entry_of_spec(o.from_spec)
	cells := (o.has_from && has_fe && fe.tabular) || (!o.has_from && o.dsv_in_set)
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
		ci_report_init(&ci_rep, balloc, "stury check --filter", bl_base_dir)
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
