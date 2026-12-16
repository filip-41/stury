package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:stury"

// jq, RFC 9535 JSONPath, stateless SQL, and W3C XPath 1.0 C ABI entry points.

// ---- jq compile and callback evaluation

@(export)
stury_jq_compile :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	out: ^^stury.Jq_Program,
) -> Err {
	context = runtime.default_context()
	if out == nil {
		return err_static(.Invalid_Arg, "null output program pointer")
	}
	out^ = nil
	text, ok := c_string(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid jq source buffer or length")
	}
	alloc := runtime.default_allocator()
	prog, errs := stury.jq_compile(text, {}, alloc)
	if prog == nil || len(errs) > 0 {
		defer stury.jq_destroy(prog)
		if prog == nil || (errs[0].kind == .Unlocated && errs[0].msg == "out of memory") {
			return err_static(.No_Memory, "out of memory")
		}
		msg := stury.jq_compile_error_message(errs, alloc)
		defer delete(msg, alloc)
		at := u64(errs[0].loc.start) if (errs[0].kind == .Located && errs[0].loc.start >= 0) else tape.NO_BYTE
		return Err{code = .Syntax, at = at, message = arena_cstring(a, msg, "jq compile error")}
	}
	out^ = prog
	return err_ok()
}

@(export)
stury_jq_free :: proc "c" (prog: ^stury.Jq_Program) {
	if prog == nil {
		return
	}
	context = runtime.default_context()
	stury.jq_destroy(prog)
}

@(private)
Emit_Bridge :: struct {
	fn:  Emit_Fn,
	ctx: rawptr,
}

@(private)
c_emit_bridge :: proc(data: rawptr, bytes: []u8) -> bool {
	b := (^Emit_Bridge)(data)
	if b.fn == nil {
		return true
	}
	return b.fn(b.ctx, raw_data(bytes), c.size_t(len(bytes)))
}

@(private)
err_from_query :: proc(
	a: ^Arena,
	err: stury.Query_Error,
	read_err: tape.Error,
	msg: string,
	bytes: []u8,
	id: engine.Format_Id,
	halt_fallback, runtime_fallback: cstring,
	has_primary := true,
) -> Err {
	switch err {
	case .None:
		return err_ok()
	case .Stopped:
		return err_static(.Stopped, "stopped by callback")
	case .Read_Error:
		return err_from_tape(a, read_err, bytes, id, has_fmt = has_primary)
	case .Exceeded:
		if read_err != nil {
			return err_from_tape(a, read_err, bytes, id, has_fmt = has_primary)
		}
		return {code = .Budget, at = tape.NO_BYTE, message = arena_cstring(a, msg, "budget exceeded")}
	case .No_Memory:
		return err_static(.No_Memory, "out of memory")
	case .Bad_Option:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, msg, "invalid argument")}
	case .Write_Error:
		return {code = .Unspellable, at = tape.NO_BYTE, message = arena_cstring(a, msg, "failed to format query output")}
	case .Halted:
		return {code = .Halted, at = tape.NO_BYTE, message = arena_cstring(a, msg, halt_fallback)}
	case .Failed, .Tainted:
		return {code = .Query_Runtime, at = tape.NO_BYTE, message = arena_cstring(a, msg, runtime_fallback)}
	}
	return err_static(.Query_Runtime, runtime_fallback)
}

@(private = "file")
compile_query_prog :: proc(
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	out: ^^$P,
	compile_fn: proc(string, $O, runtime.Allocator) -> (^P, $E),
	destroy_fn: proc(^P),
	bad_src_msg, fallback_msg: cstring,
	destroy_err: proc(^E) = nil,
) -> Err {
	if out == nil { return err_static(.Invalid_Arg, "null output program pointer") }
	out^ = nil
	text, ok := c_string(src, n)
	if !ok { return err_static(.Invalid_Arg, bad_src_msg) }
	prog, cerr := compile_fn(text, {}, runtime.default_allocator())
	if cerr.kind != .None {
		defer if destroy_err != nil { destroy_err(&cerr) }
		if prog != nil { destroy_fn(prog) }
		#partial switch cerr.kind {
		case .Depth:  return {code = .Budget, at = u64(cerr.offset) if cerr.offset >= 0 else tape.NO_BYTE, message = arena_cstring(a, cerr.message, "budget exceeded")}
		case .Memory: return err_static(.No_Memory, "out of memory")
		}
		return {code = .Syntax, at = u64(cerr.offset) if cerr.offset >= 0 else tape.NO_BYTE, message = arena_cstring(a, cerr.message, fallback_msg)}
	}
	if prog == nil { return err_static(.No_Memory, "out of memory") }
	out^ = prog
	return err_ok()
}

// ---- RFC 9535 JSONPath compile and callback evaluation

@(export)
stury_jsonpath_compile :: proc "c" (a: ^Arena, src: [^]u8, n: c.size_t, out: ^^stury.Jsonpath_Program) -> Err {
	context = runtime.default_context()
	return compile_query_prog(a, src, n, out, stury.jsonpath_compile, stury.jsonpath_destroy, "invalid JSONPath source buffer or length", "JSONPath compile error")
}

@(export)
stury_jsonpath_free :: proc "c" (prog: ^stury.Jsonpath_Program) {
	if prog == nil {
		return
	}
	context = runtime.default_context()
	stury.jsonpath_destroy(prog)
}

@(private = "file")
Jsonpath_C_Bridge :: struct {
	fn:         Jsonpath_Emit_Fn,
	ctx:        rawptr,
	want_paths: bool,
}

@(private = "file")
jsonpath_c_emit :: proc(data: rawptr, bytes: []u8, norm_path: string) -> bool {
	b := (^Jsonpath_C_Bridge)(data)
	if b.fn == nil {
		return true
	}
	np_ptr: [^]u8 = nil
	np_len: c.size_t = 0
	if b.want_paths {
		np_ptr = raw_data(norm_path)
		np_len = c.size_t(len(norm_path))
	}
	return b.fn(b.ctx, raw_data(bytes), c.size_t(len(bytes)), np_ptr, np_len)
}

@(export)
stury_jsonpath_eval :: proc "c" (
	a: ^Arena,
	prog: ^stury.Jsonpath_Program,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	budget: ^Budget,
	want_paths: bool,
	emit: Jsonpath_Emit_Fn,
	emit_ctx: rawptr,
) -> Err {
	context = runtime.default_context()
	if prog == nil {
		return err_static(.Invalid_Arg, "null JSONPath program")
	}
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	eff_budget := budget_from_c(budget)
	bridge := Jsonpath_C_Bridge{fn = emit, ctx = emit_ctx, want_paths = want_paths}
	res := stury.jsonpath_eval(
		prog,
		bytes,
		engine.spec_of_id(id),
		jsonpath_c_emit,
		&bridge,
		{want_paths = want_paths, budget = eff_budget},
		runtime.default_allocator(),
	)
	defer stury.query_result_destroy(&res)
	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "evaluation halted", "JSONPath evaluation error")
}

// ---- Stateless SQL compile and callback evaluation

@(export)
stury_sql_compile :: proc "c" (a: ^Arena, src: [^]u8, n: c.size_t, out: ^^stury.Sql_Program) -> Err {
	context = runtime.default_context()
	return compile_query_prog(a, src, n, out, stury.sql_compile, stury.sql_destroy, "invalid SQL source buffer or length", "SQL compile error", stury.sql_destroy_compile_error)
}

@(export)
stury_sql_free :: proc "c" (prog: ^stury.Sql_Program) {
	if prog == nil {
		return
	}
	context = runtime.default_context()
	stury.sql_destroy(prog)
}

// ---- W3C XPath 1.0 compile and callback evaluation

@(export)
stury_xpath_compile :: proc "c" (a: ^Arena, src: [^]u8, n: c.size_t, out: ^^stury.Xpath_Program) -> Err {
	context = runtime.default_context()
	return compile_query_prog(a, src, n, out, stury.xpath_compile, stury.xpath_destroy, "invalid XPath source buffer or length", "XPath compile error")
}

@(export)
stury_xpath_free :: proc "c" (prog: ^stury.Xpath_Program) {
	if prog == nil {
		return
	}
	context = runtime.default_context()
	stury.xpath_destroy(prog)
}

@(export)
stury_xpath_eval :: proc "c" (
	a: ^Arena,
	prog: ^stury.Xpath_Program,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	budget: ^Budget,
	emit: Emit_Fn,
	emit_ctx: rawptr,
) -> Err {
	context = runtime.default_context()
	if prog == nil {
		return err_static(.Invalid_Arg, "null XPath program")
	}
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	bridge := Emit_Bridge{fn = emit, ctx = emit_ctx}
	res := stury.xpath_eval(
		prog,
		bytes,
		engine.spec_of_id(id),
		c_emit_bridge,
		&bridge,
		{budget = budget_from_c(budget)},
		runtime.default_allocator(),
	)
	defer stury.query_result_destroy(&res)

	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "XPath evaluation halted", "XPath runtime error")
}
