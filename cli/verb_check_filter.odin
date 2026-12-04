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

// ---- `stury check --filter` ----

@(private = "file")
filter_error_code :: proc "contextless" (kind: engine.Filter_Error_Kind) -> string {
	switch kind {
	case .Unknown_Member:      return "unknown_property"
	case .Wrong_Type:          return "wrong_type"
	case .Index_Out_Of_Bounds: return "index_out_of_bounds"
	}
	return "filter_error"
}

@(private = "file")
write_filter_problem_line :: proc(
	osink: ^Out_Stream,
	res: ^engine.Filter_Check_Result,
	alloc: runtime.Allocator,
) -> bool {
	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	detail_buf: [64]u8
	detail: string
	if res.truncated {
		detail = fmt.bprintf(detail_buf[:], "at least %d filter error%s", len(res.errors), "" if len(res.errors) == 1 else "s")
	} else {
		detail = fmt.bprintf(detail_buf[:], "%d filter error%s", len(res.errors), "" if len(res.errors) == 1 else "s")
	}

	ok := engine.token_tape_take(&tt, .Object, "") == nil &&
		tt_kv(&tt, "type", .String, "about:blank") &&
		tt_kv(&tt, "title", .String, "Invalid filter") &&
		tt_kv(&tt, "status", .Number, "422") &&
		tt_kv(&tt, "detail", .String, detail) &&
		engine.token_tape_take(&tt, .Key, "errors") == nil &&
		engine.token_tape_take(&tt, .Array, "") == nil

	for fe in res.errors {
		if !ok { break }
		msg, merr := engine.check_filter_error_message(fe, alloc)
		if merr != nil { return false }
		ok = engine.token_tape_take(&tt, .Object, "") == nil &&
			tt_kv(&tt, "path", .String, fe.path) &&
			tt_kv(&tt, "code", .String, filter_error_code(fe.kind)) &&
			tt_kv(&tt, "message", .String, msg)
		if ok && fe.suggestion != "" {
			ok = tt_kv(&tt, "suggestion", .String, fe.suggestion)
		}
		if ok {
			ok = engine.token_tape_take(&tt, .Close, "") == nil
		}
		delete(msg, alloc)
	}

	ok = ok && engine.token_tape_take(&tt, .Close, "") == nil
	if ok && res.truncated {
		ok = tt_kv(&tt, "truncated", .True, "")
	}
	ok = ok && engine.token_tape_take(&tt, .Close, "") == nil
	if !ok { return false }
	doc, derr := engine.token_tape_document(&tt)
	if derr != nil { return false }
	return write_doc_line(osink, &doc, engine.spec_of_id(.Json), {}, alloc)
}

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
		lang       = .Jsonpath if o.jsonpath else .Jq,
		null_input = o.null_input,
		raw_input  = o.raw_input,
		slurp      = o.slurp,
		cells      = cells,
		no_header  = o.dsv_in.no_header,
		infer      = o.infer,
		max_steps  = int(min(o.budget.steps, u64(max(int)))) if o.budget.steps > 0 else 0,
		max_errors = o.max_errors,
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

	if res.valid {
		return EXIT_OK
	}

	if o.report == .Problem {
		osink: Out_Stream
		out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
		if !write_filter_problem_line(&osink, &res, alloc) || !out_stream_flush(&osink) {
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
