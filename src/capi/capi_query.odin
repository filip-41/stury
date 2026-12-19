package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Unified query compilation and handle management (`stury_query_compile`, `stury_query_free`)
// across jq, RFC 9535 JSONPath, stateless SQL, W3C XPath 1.0, and sq, plus shared emit/error bridges.

STURY_QUERY_JQ       :: u32(0)
STURY_QUERY_JSONPATH :: u32(1)
STURY_QUERY_SQL      :: u32(2)
STURY_QUERY_XPATH    :: u32(3)
STURY_QUERY_SQ       :: u32(4)

Query_Lang :: enum u32 {
	Jq       = STURY_QUERY_JQ,
	Jsonpath = STURY_QUERY_JSONPATH,
	Sql      = STURY_QUERY_SQL,
	Xpath    = STURY_QUERY_XPATH,
	Sq       = STURY_QUERY_SQ,
}

Query_Handle :: struct {
	lang: Query_Lang,
	prog: union {
		^stury.Jq_Program,
		^stury.Jsonpath_Program,
		^stury.Sql_Program,
		^stury.Xpath_Program,
		^stury.Sq_Program,
	},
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
wrap_query_handle :: proc(lang: Query_Lang, prog: ^$P, destroy_fn: proc(^P), alloc: runtime.Allocator) -> (^Query_Handle, Err) {
	h, aerr := new(Query_Handle, alloc)
	if aerr != nil || h == nil {
		destroy_fn(prog)
		return nil, err_static(.No_Memory, "out of memory")
	}
	h^ = {lang = lang, prog = prog}
	return h, err_ok()
}

@(private = "file")
compile_query_prog :: proc(
	a: ^Arena,
	text: string,
	lang: Query_Lang,
	compile_fn: proc(string, $O, runtime.Allocator) -> (^$P, query.Compile_Error),
	destroy_fn: proc(^P),
	fallback_msg: cstring,
	alloc: runtime.Allocator,
) -> (^Query_Handle, Err) {
	prog, cerr := compile_fn(text, {}, alloc)
	if cerr.kind != .None {
		defer query.destroy_compile_error(&cerr)
		if prog != nil { destroy_fn(prog) }
		#partial switch cerr.kind {
		case .Depth:  return nil, {code = .Budget, at = u64(cerr.offset) if cerr.offset >= 0 else tape.NO_BYTE, message = arena_cstring(a, cerr.message, "budget exceeded")}
		case .Memory: return nil, err_static(.No_Memory, "out of memory")
		}
		return nil, {code = .Syntax, at = u64(cerr.offset) if cerr.offset >= 0 else tape.NO_BYTE, message = arena_cstring(a, cerr.message, fallback_msg)}
	}
	if prog == nil { return nil, err_static(.No_Memory, "out of memory") }
	return wrap_query_handle(lang, prog, destroy_fn, alloc)
}

@(export)
stury_query_compile :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	lang: u32,
	out: ^^Query_Handle,
) -> Err {
	context = runtime.default_context()
	if out == nil {
		return err_static(.Invalid_Arg, "null output program pointer")
	}
	out^ = nil
	text, ok := c_string(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid query source buffer or length")
	}
	alloc := runtime.default_allocator()
	handle: ^Query_Handle
	err: Err
	switch lang {
	case STURY_QUERY_JQ:
		prog, errs := stury.jq_compile(text, {}, alloc)
		if prog == nil || len(errs) > 0 {
			defer stury.jq_destroy(prog)
			if prog == nil || (errs[0].kind == .Unlocated && errs[0].msg == "out of memory") {
				return err_static(.No_Memory, "out of memory")
			}
			msg := stury.jq_compile_error_message(errs, alloc, text)
			defer delete(msg, alloc)
			at := u64(errs[0].loc.start) if (errs[0].kind == .Located && errs[0].loc.start >= 0) else tape.NO_BYTE
			return Err{code = .Syntax, at = at, message = arena_cstring(a, msg, "jq compile error")}
		}
		handle, err = wrap_query_handle(.Jq, prog, stury.jq_destroy, alloc)
	case STURY_QUERY_JSONPATH:
		handle, err = compile_query_prog(a, text, .Jsonpath, stury.jsonpath_compile, stury.jsonpath_destroy, "JSONPath compile error", alloc)
	case STURY_QUERY_SQL:
		handle, err = compile_query_prog(a, text, .Sql, stury.sql_compile, stury.sql_destroy, "SQL compile error", alloc)
	case STURY_QUERY_XPATH:
		handle, err = compile_query_prog(a, text, .Xpath, stury.xpath_compile, stury.xpath_destroy, "XPath compile error", alloc)
	case STURY_QUERY_SQ:
		prog, qerr, msg := stury.sq_compile(text, {}, alloc)
		if qerr != .None || prog == nil {
			defer if len(msg) > 0 { delete(msg, alloc) }
			if prog != nil { stury.sq_destroy(prog) }
			if qerr == .No_Memory || (prog == nil && qerr == .None) {
				return err_static(.No_Memory, "out of memory")
			}
			return Err{code = .Syntax, at = tape.NO_BYTE, message = arena_cstring(a, msg, "sq compile error")}
		}
		handle, err = wrap_query_handle(.Sq, prog, stury.sq_destroy, alloc)
	case:
		return err_static(.Invalid_Arg, "unknown query language")
	}
	if err.code != .Ok {
		return err
	}
	out^ = handle
	return err_ok()
}

@(export)
stury_query_free :: proc "c" (prog: ^Query_Handle) {
	if prog == nil {
		return
	}
	context = runtime.default_context()
	switch p in prog.prog {
	case ^stury.Jq_Program:       stury.jq_destroy(p)
	case ^stury.Jsonpath_Program: stury.jsonpath_destroy(p)
	case ^stury.Sql_Program:      stury.sql_destroy(p)
	case ^stury.Xpath_Program:    stury.xpath_destroy(p)
	case ^stury.Sq_Program:       stury.sq_destroy(p)
	}
	free(prog, runtime.default_allocator())
}
