package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import schema_pkg "stury:lib/schema/schema"
import "stury:stury"

// JSON Schema 2020-12, jq, and RFC 9535 JSONPath C ABI entry points.

// =========================================================================
// JSON Schema 2020-12 compile & streaming check
// =========================================================================

@(export)
stury_schema_compile :: proc "c" (
	a: ^Arena,
	schema_src: [^]u8,
	schema_len: c.size_t,
	out: ^^schema_pkg.Compiled,
) -> Err {
	context = runtime.default_context()
	if out != nil {
		out^ = nil
	}
	if out == nil {
		return err_static(.Invalid_Arg, "null output schema pointer")
	}
	bytes, ok := c_bytes(schema_src, schema_len)
	if !ok {
		return err_static(.Invalid_Arg, "invalid schema buffer or length")
	}
	compiled, serr := stury.schema_compile(bytes, {}, runtime.default_allocator())
	if serr.kind != .None {
		defer schema_pkg.error_destroy(&serr)
		if serr.kind == .No_Memory || (serr.kind == .Compile && serr.compile_err.kind == .No_Memory) {
			return err_static(.No_Memory, "out of memory")
		}
		msg := serr.message if len(serr.message) > 0 else serr.keyword
		if exc, is_exc := serr.tape_err.(tape.Exceeded); is_exc {
			return {code = .Budget, at = exc.at, message = arena_cstring(a, msg, "budget exceeded")}
		}
		if serr.kind == .Compile && serr.compile_err.kind == .Exceeded {
			return {code = .Budget, at = tape.NO_BYTE, message = arena_cstring(a, msg, "budget exceeded")}
		}
		if serr.kind == .Unsupported || (serr.kind == .Compile && serr.compile_err.kind == .Unsupported) {
			return {code = .Unsupported, at = tape.NO_BYTE, message = arena_cstring(a, msg, "unsupported schema feature")}
		}
		if serr.kind == .Bad_Option || (serr.kind == .Compile && serr.compile_err.kind == .Bad_Option) {
			return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, msg, "invalid schema option")}
		}
		at := tape.NO_BYTE
		if serr.kind == .Parse || serr.kind == .Bad_Schema {
			if f, is_f := serr.tape_err.(tape.Fault); is_f {
				at = f.at
			} else if serr.tape_err == nil {
				at = serr.at
			}
		}
		return {code = .Syntax, at = at, message = arena_cstring(a, msg, "schema compile error")}
	}
	out^ = compiled
	return err_ok()
}

@(export)
stury_schema_free :: proc "c" (s: ^schema_pkg.Compiled) {
	if s == nil {
		return
	}
	context = runtime.default_context()
	schema_pkg.destroy(s)
}

@(export)
stury_schema_check :: proc "c" (
	a: ^Arena,
	s: ^schema_pkg.Compiled,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	budget: ^Budget,
	out_valid: ^bool,
) -> Err {
	context = runtime.default_context()
	if out_valid != nil {
		out_valid^ = false
	}
	if s == nil {
		return err_static(.Invalid_Arg, "null schema")
	}
	bytes, ok := c_bytes(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	id, fmt_ok := format_id_from_c(fmt_id)
	if !fmt_ok {
		return err_static(.Invalid_Arg, "unknown format id")
	}
	heap_alloc := runtime.default_allocator()
	copts := schema_check.Options {
		dups   = s.opts.dups,
		budget = budget_from_c(budget) if budget != nil else s.opts.budget,
	}
	res := engine.check_schema(bytes, engine.spec_of_id(id), &s.plan, copts, nil, heap_alloc)
	defer schema_check.result_destroy(&res)

	if res.valid {
		if out_valid != nil {
			out_valid^ = true
		}
		return err_ok()
	}
	if res.err.walk_err != nil {
		return err_from_tape(a, res.err.walk_err, bytes, engine.format_handle_of_id(id))
	}
	if res.err.kind == .No_Memory {
		return err_static(.No_Memory, "out of memory")
	}
	if res.err.kind == .Bad_Option {
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, res.err.keyword, "invalid option")}
	}
	if res.err.kind == .Unsupported {
		return {code = .Unsupported, at = tape.NO_BYTE, message = arena_cstring(a, res.err.keyword, "unsupported schema feature")}
	}
	if res.err.kind == .Exceeded {
		at := res.err.at if res.err.at != 0 else tape.NO_BYTE
		return {code = .Budget, at = at, message = arena_cstring(a, res.err.expected, "budget exceeded")}
	}
	msg := res.err.expected
	if len(msg) == 0 {
		msg = res.err.keyword
	}
	return {code = .Schema_Invalid, at = res.err.at, message = arena_cstring(a, msg, "schema validation failed")}
}

// =========================================================================
// jq compile & callback-based evaluation
// =========================================================================

@(export)
stury_jq_compile :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	out: ^^stury.Jq_Program,
) -> Err {
	context = runtime.default_context()
	if out != nil {
		out^ = nil
	}
	if out == nil {
		return err_static(.Invalid_Arg, "null output program pointer")
	}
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

@(private = "file")
Jq_C_Bridge :: struct {
	fn:  Emit_Fn,
	ctx: rawptr,
}

@(private = "file")
jq_c_emit :: proc(data: rawptr, bytes: []u8) -> bool {
	b := (^Jq_C_Bridge)(data)
	if b.fn == nil {
		return true
	}
	return b.fn(b.ctx, raw_data(bytes), c.size_t(len(bytes)))
}

@(export)
stury_jq_eval :: proc "c" (
	a: ^Arena,
	prog: ^stury.Jq_Program,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	budget: ^Budget,
	emit: Emit_Fn,
	emit_ctx: rawptr,
) -> Err {
	context = runtime.default_context()
	if prog == nil {
		return err_static(.Invalid_Arg, "null jq program")
	}
	bytes, ok := c_bytes(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	id, fmt_ok := format_id_from_c(fmt_id)
	if !fmt_ok {
		return err_static(.Invalid_Arg, "unknown format id")
	}
	bridge := Jq_C_Bridge{fn = emit, ctx = emit_ctx}
	res := stury.jq_run(
		prog,
		bytes,
		engine.spec_of_id(id),
		jq_c_emit,
		&bridge,
		{budget = budget_from_c(budget)},
		runtime.default_allocator(),
	)
	defer stury.jq_run_result_destroy(&res)

	switch res.err {
	case .None:
		return err_ok()
	case .Stopped:
		return err_static(.Stopped, "stopped by callback")
	case .Read_Error:
		return err_from_tape(a, res.read_err, bytes, engine.format_handle_of_id(id))
	case .Exceeded:
		if res.read_err != nil {
			return err_from_tape(a, res.read_err, bytes, engine.format_handle_of_id(id))
		}
		return {code = .Budget, at = tape.NO_BYTE, message = arena_cstring(a, res.message, "budget exceeded")}
	case .No_Memory:
		return err_static(.No_Memory, "out of memory")
	case .Bad_Option:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, res.message, "invalid argument")}
	case .Write_Error:
		return err_static(.Unspellable, "failed to format query output")
	case .Halted:
		return err_static(.Halted, "jq program halted")
	case .Failed, .Tainted:
		return {code = .Query_Runtime, at = tape.NO_BYTE, message = arena_cstring(a, res.message, "jq runtime error")}
	}
	return err_static(.Query_Runtime, "jq runtime error")
}

// =========================================================================
// RFC 9535 JSONPath compile & callback-based evaluation
// =========================================================================

@(export)
stury_jsonpath_compile :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	out: ^^stury.Jsonpath_Program,
) -> Err {
	context = runtime.default_context()
	if out != nil {
		out^ = nil
	}
	if out == nil {
		return err_static(.Invalid_Arg, "null output program pointer")
	}
	text, ok := c_string(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid JSONPath source buffer or length")
	}
	prog, cerr := stury.jsonpath_compile(text, {}, runtime.default_allocator())
	if cerr.kind != .None {
		code := Err_Code.Syntax
		at := u64(cerr.offset) if cerr.offset >= 0 else tape.NO_BYTE
		switch cerr.kind {
		case .None:
		case .Syntax, .Type:
			code = .Syntax
		case .Depth:
			code = .Budget
		case .Memory:
			code = .No_Memory
			at = tape.NO_BYTE
		}
		return {code = code, at = at, message = arena_cstring(a, cerr.message, "JSONPath compile error")}
	}
	out^ = prog
	return err_ok()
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
	bytes, ok := c_bytes(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	id, fmt_ok := format_id_from_c(fmt_id)
	if !fmt_ok {
		return err_static(.Invalid_Arg, "unknown format id")
	}
	bridge := Jsonpath_C_Bridge{fn = emit, ctx = emit_ctx, want_paths = want_paths}
	res := stury.jsonpath_eval(
		prog,
		bytes,
		engine.spec_of_id(id),
		jsonpath_c_emit,
		&bridge,
		{want_paths = want_paths, budget = budget_from_c(budget)},
		runtime.default_allocator(),
	)
	switch res.err {
	case .None:
		return err_ok()
	case .Stopped:
		return err_static(.Stopped, "stopped by callback")
	case .Read_Error:
		return err_from_tape(a, res.read_err, bytes, engine.format_handle_of_id(id))
	case .Exceeded:
		if res.read_err != nil {
			return err_from_tape(a, res.read_err, bytes, engine.format_handle_of_id(id))
		}
		return err_static(.Budget, "budget exceeded")
	case .No_Memory:
		return err_static(.No_Memory, "out of memory")
	case .Bad_Option:
		return err_static(.Invalid_Arg, "invalid argument")
	case .Write_Error:
		return err_static(.Unspellable, "failed to format query output")
	case .Halted:
		return err_static(.Halted, "evaluation halted")
	case .Failed, .Tainted:
		return err_static(.Query_Runtime, "JSONPath evaluation error")
	}
	return err_static(.Query_Runtime, "JSONPath evaluation error")
}
