package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import schema_pkg "stury:lib/schema/schema"
import "stury:stury"

// JSON Schema (Drafts 4–2020-12), jq, RFC 9535 JSONPath, stateless SQL, and W3C XPath 1.0 C ABI entry points.

// ---- JSON Schema 2020-12 compile and streaming check

@(export)
stury_schema_compile :: proc "c" (
	a: ^Arena,
	schema_src: [^]u8,
	schema_len: c.size_t,
	out: ^^schema_pkg.Compiled,
) -> Err {
	context = runtime.default_context()
	if out == nil {
		return err_static(.Invalid_Arg, "null output schema pointer")
	}
	out^ = nil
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
	if compiled == nil {
		return err_static(.No_Memory, "out of memory")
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
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	heap_alloc := runtime.default_allocator()
	copts := schema_check.Options {
		dups   = s.opts.dups,
		budget = budget_from_c(budget) if budget != nil else s.opts.budget,
	}
	res := stury.check_schema(bytes, engine.spec_of_id(id), s, copts, nil, heap_alloc)
	defer schema_check.result_destroy(&res)

	if res.valid {
		if out_valid != nil {
			out_valid^ = true
		}
		return err_ok()
	}
	if res.err.walk_err != nil {
		return err_from_tape(a, res.err.walk_err, tape_error_src(bytes, id), engine.format_handle_of_id(id))
	}
	#partial switch res.err.kind {
	case .No_Memory:
		return err_static(.No_Memory, "out of memory")
	case .Bad_Option:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, res.err.keyword, "invalid option")}
	case .Unsupported:
		return {code = .Unsupported, at = tape.NO_BYTE, message = arena_cstring(a, res.err.keyword, "unsupported schema feature")}
	case .Exceeded:
		at := res.err.at if res.err.at != 0 else tape.NO_BYTE
		return {code = .Budget, at = at, message = arena_cstring(a, res.err.expected, "budget exceeded")}
	}
	return {code = .Schema_Invalid, at = res.err.at, message = schema_check_error_cstring(a, res.err, heap_alloc)}
}

@(private = "file")
schema_check_error_cstring :: proc(a: ^Arena, e: schema_check.Check_Error, heap_alloc: runtime.Allocator) -> cstring {
	if a == nil {
		return "schema validation failed"
	}
	loc := e.instance_location if len(e.instance_location) > 0 else "/"
	detail, derr := schema_pkg.error_message(e, heap_alloc)
	defer if derr == nil {
		delete(detail, heap_alloc)
	}
	eff_detail := detail if (derr == nil && len(detail) > 0) else e.expected
	parts: [5]string
	n := 0
	parts[n] = loc
	n += 1
	if len(e.keyword) > 0 {
		parts[n] = ": "
		parts[n + 1] = e.keyword
		n += 2
	}
	if len(eff_detail) > 0 {
		parts[n] = ": "
		parts[n + 1] = eff_detail
		n += 2
	}
	return arena_cstring_parts(a, parts[:n], "schema validation failed")
}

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

@(private = "file")
Emit_Bridge :: struct {
	fn:  Emit_Fn,
	ctx: rawptr,
}

@(private = "file")
c_emit_bridge :: proc(data: rawptr, bytes: []u8) -> bool {
	b := (^Emit_Bridge)(data)
	if b.fn == nil {
		return true
	}
	return b.fn(b.ctx, raw_data(bytes), c.size_t(len(bytes)))
}

@(private = "file")
query_compile_err :: proc(a: ^Arena, code: Err_Code, offset: int, msg: string, fallback: cstring) -> Err {
	if code == .No_Memory {
		return err_static(.No_Memory, "out of memory")
	}
	at := u64(offset) if offset >= 0 else tape.NO_BYTE
	fb := cstring("budget exceeded") if code == .Budget else fallback
	return {code = code, at = at, message = arena_cstring(a, msg, fb)}
}

@(private = "file")
err_from_query :: proc(
	a: ^Arena,
	err: stury.Query_Error,
	read_err: tape.Error,
	msg: string,
	bytes: []u8,
	id: engine.Format_Id,
	halt_fallback, runtime_fallback: cstring,
) -> Err {
	switch err {
	case .None:
		return err_ok()
	case .Stopped:
		return err_static(.Stopped, "stopped by callback")
	case .Read_Error:
		return err_from_tape(a, read_err, tape_error_src(bytes, id), engine.format_handle_of_id(id))
	case .Exceeded:
		if read_err != nil {
			return err_from_tape(a, read_err, tape_error_src(bytes, id), engine.format_handle_of_id(id))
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
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	bridge := Emit_Bridge{fn = emit, ctx = emit_ctx}
	res := stury.jq_run(
		prog,
		bytes,
		engine.spec_of_id(id),
		c_emit_bridge,
		&bridge,
		{budget = budget_from_c(budget)},
		runtime.default_allocator(),
	)
	defer stury.jq_run_result_destroy(&res)

	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "jq program halted", "jq runtime error")
}

// ---- RFC 9535 JSONPath compile and callback evaluation

@(export)
stury_jsonpath_compile :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	out: ^^stury.Jsonpath_Program,
) -> Err {
	context = runtime.default_context()
	if out == nil {
		return err_static(.Invalid_Arg, "null output program pointer")
	}
	out^ = nil
	text, ok := c_string(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid JSONPath source buffer or length")
	}
	prog, cerr := stury.jsonpath_compile(text, {}, runtime.default_allocator())
	if cerr.kind != .None {
		if prog != nil {
			stury.jsonpath_destroy(prog)
		}
		code := Err_Code.Syntax
		switch cerr.kind {
		case .None, .Syntax, .Type:
		case .Depth:  code = .Budget
		case .Memory: code = .No_Memory
		}
		return query_compile_err(a, code, cerr.offset, cerr.message, "JSONPath compile error")
	}
	if prog == nil {
		return err_static(.No_Memory, "out of memory")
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

@(private = "file")
jsonpath_eval_error_detail :: proc "contextless" (err: stury.Query_Error, b: tape.Budget) -> string {
	#partial switch err {
	case .Exceeded:
		if b.memory > 0 && b.steps == 0 && b.depth == 0 {
			return "JSONPath memory budget exceeded"
		}
		if b.steps > 0 && b.memory == 0 && b.depth == 0 {
			return "JSONPath step budget exceeded"
		}
		if b.memory == 0 && b.steps == 0 {
			return "JSONPath depth budget exceeded"
		}
		return "JSONPath budget exceeded"
	case .Tainted:
		return "JSONPath partial-document read miss"
	case .Write_Error:
		return "JSONPath output formatting failed"
	case .Bad_Option:
		return "invalid JSONPath evaluation option"
	case .Failed:
		return "JSONPath runtime evaluation failed"
	}
	return ""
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
	detail := jsonpath_eval_error_detail(res.err, eff_budget)
	return err_from_query(a, res.err, res.read_err, detail, bytes, id, "evaluation halted", "JSONPath evaluation error")
}

// ---- Stateless SQL compile and callback evaluation

@(export)
stury_sql_compile :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	out: ^^stury.Sql_Program,
) -> Err {
	context = runtime.default_context()
	if out == nil {
		return err_static(.Invalid_Arg, "null output program pointer")
	}
	out^ = nil
	text, ok := c_string(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid SQL source buffer or length")
	}
	prog, cerr := stury.sql_compile(text, {}, runtime.default_allocator())
	if cerr.kind != .None {
		defer stury.sql_destroy_compile_error(&cerr)
		if prog != nil {
			stury.sql_destroy(prog)
		}
		code := Err_Code.Syntax
		switch cerr.kind {
		case .None, .Syntax, .Semantic:
		case .Depth:  code = .Budget
		case .Memory: code = .No_Memory
		}
		return query_compile_err(a, code, cerr.offset, cerr.message, "SQL compile error")
	}
	if prog == nil {
		return err_static(.No_Memory, "out of memory")
	}
	out^ = prog
	return err_ok()
}

@(export)
stury_sql_free :: proc "c" (prog: ^stury.Sql_Program) {
	if prog == nil {
		return
	}
	context = runtime.default_context()
	stury.sql_destroy(prog)
}

@(export)
stury_sql_eval :: proc "c" (
	a: ^Arena,
	prog: ^stury.Sql_Program,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	budget: ^Budget,
	emit: Emit_Fn,
	emit_ctx: rawptr,
) -> Err {
	context = runtime.default_context()
	if prog == nil {
		return err_static(.Invalid_Arg, "null SQL program")
	}
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	bridge := Emit_Bridge{fn = emit, ctx = emit_ctx}
	res := stury.sql_eval(
		prog,
		bytes,
		engine.spec_of_id(id),
		c_emit_bridge,
		&bridge,
		{budget = budget_from_c(budget)},
		runtime.default_allocator(),
	)
	defer stury.sql_eval_result_destroy(&res)

	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "SQL evaluation halted", "SQL runtime error")
}

// ---- W3C XPath 1.0 compile and callback evaluation

@(export)
stury_xpath_compile :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	out: ^^stury.Xpath_Program,
) -> Err {
	context = runtime.default_context()
	if out == nil {
		return err_static(.Invalid_Arg, "null output program pointer")
	}
	out^ = nil
	text, ok := c_string(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid XPath source buffer or length")
	}
	prog, cerr := stury.xpath_compile(text, {}, runtime.default_allocator())
	if cerr.kind != .None {
		if prog != nil {
			stury.xpath_destroy(prog)
		}
		code := Err_Code.Syntax
		switch cerr.kind {
		case .None, .Syntax, .Semantic:
		case .Depth:  code = .Budget
		case .Memory: code = .No_Memory
		}
		return query_compile_err(a, code, cerr.offset, cerr.message, "XPath compile error")
	}
	if prog == nil {
		return err_static(.No_Memory, "out of memory")
	}
	out^ = prog
	return err_ok()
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
	defer stury.xpath_eval_result_destroy(&res)

	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "XPath evaluation halted", "XPath runtime error")
}
