package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import ddl_pkg "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import schema_pkg "stury:lib/schema/schema"
import xsd_pkg "stury:lib/schema/xsd"
import "stury:stury"

// Schema suite C ABI entry points: multi-language compile (JSON/DDL/XSD/DTD),
// streaming and diagnostic checking (`stury_schema_check`), JSON Schema inference
// (`stury_schema_infer`), and compatibility diffing (`stury_schema_diff`).

STURY_SCHEMA_JSON :: u32(0)
STURY_SCHEMA_DDL  :: u32(1)
STURY_SCHEMA_XSD  :: u32(2)
STURY_SCHEMA_DTD  :: u32(3)

@(private = "file")
err_from_ddl_compile :: proc(a: ^Arena, derr: ddl_pkg.Error) -> Err {
	at := derr.offset if (derr.line > 0 || derr.offset > 0) else tape.NO_BYTE
	if derr.kind == .No_Memory {
		return err_static(.No_Memory, "out of memory")
	}
	code := Err_Code.Budget if (derr.kind == .Depth_Limit || derr.kind == .Too_Large) else Err_Code.Syntax
	fallback := cstring("DDL budget exceeded") if code == .Budget else cstring("DDL compile error")
	parts: [5]string
	n := 0
	if len(derr.table) > 0 { parts[n] = derr.table; n += 1 }
	if len(derr.column) > 0 {
		if n > 0 { parts[n] = "."; n += 1 }
		parts[n] = derr.column
		n += 1
	}
	if n > 0 { parts[n] = ": "; n += 1 }
	parts[n] = derr.message
	return {code = code, at = at, message = arena_cstring_parts(a, parts[:n + 1], fallback)}
}

@(private = "file")
err_from_xsd_compile :: proc(a: ^Arena, xerr: xsd_pkg.Error, fallback: cstring) -> Err {
	at := xerr.offset if (xerr.line > 0 || xerr.offset > 0) else tape.NO_BYTE
	code := Err_Code.Syntax
	fb := fallback
	#partial switch xerr.kind {
	case .No_Memory:       return err_static(.No_Memory, "out of memory")
	case .Budget_Exceeded: code, fb = .Budget, "schema budget exceeded"
	case .Unsupported:     code, fb = .Unsupported, "unsupported schema feature"
	}
	if len(xerr.name) > 0 {
		parts := [3]string{xerr.name, ": ", xerr.message}
		return {code = code, at = at, message = arena_cstring_parts(a, parts[:], fb)}
	}
	return {code = code, at = at, message = arena_cstring(a, xerr.message, fb)}
}

@(private = "file")
err_from_schema_error :: proc(a: ^Arena, serr: schema_pkg.Error, fallback: cstring) -> Err {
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
	return {code = .Syntax, at = at, message = arena_cstring(a, msg, fallback)}
}

@(export)
stury_schema_compile :: proc "c" (
	a: ^Arena,
	schema_src: [^]u8,
	schema_len: c.size_t,
	lang: u32,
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
	alloc := runtime.default_allocator()

	compiled: ^schema_pkg.Compiled
	switch lang {
	case STURY_SCHEMA_JSON:
		serr: schema_pkg.Error
		compiled, serr = stury.schema_compile(bytes, {}, alloc)
		if serr.kind != .None {
			defer schema_pkg.error_destroy(&serr)
			return err_from_schema_error(a, serr, "schema compile error")
		}
	case STURY_SCHEMA_DDL:
		derr: ddl_pkg.Error
		compiled, derr = stury.schema_compile_ddl(bytes, {as_array = true}, alloc)
		if derr.kind != .None {
			defer ddl_pkg.error_destroy(&derr)
			return err_from_ddl_compile(a, derr)
		}
	case STURY_SCHEMA_XSD, STURY_SCHEMA_DTD:
		xerr: xsd_pkg.Error
		if lang == STURY_SCHEMA_XSD {
			compiled, xerr = stury.schema_compile_xsd(bytes, {}, alloc)
		} else {
			compiled, xerr = stury.schema_compile_dtd(bytes, {}, alloc)
		}
		if xerr.kind != .None {
			defer xsd_pkg.error_destroy(&xerr)
			return err_from_xsd_compile(a, xerr, "XSD compile error" if lang == STURY_SCHEMA_XSD else "DTD compile error")
		}
	case:
		return err_static(.Invalid_Arg, "unknown schema language")
	}
	if compiled == nil { return err_static(.No_Memory, "out of memory") }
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

@(private = "file")
err_from_schema_check_infra :: proc(
	a: ^Arena,
	res: ^schema_check.Result,
	bytes: []u8,
	id: engine.Format_Id,
) -> (err: Err, handled: bool) {
	if res.err.walk_err != nil {
		return err_from_tape(a, res.err.walk_err, bytes, id), true
	}
	#partial switch res.err.kind {
	case .No_Memory:
		return err_static(.No_Memory, "out of memory"), true
	case .Bad_Option:
		if res.err.keyword == "compression" {
			return err_static(.Unsupported, "unsupported compression"), true
		}
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, res.err.keyword, "invalid option")}, true
	case .Unsupported:
		return {code = .Unsupported, at = tape.NO_BYTE, message = arena_cstring(a, res.err.keyword, "unsupported schema feature")}, true
	case .Exceeded:
		msg := "budget exceeded" if res.err.expected == "memory" else res.err.expected
		return {code = .Budget, at = res.err.at, message = arena_cstring(a, msg, "budget exceeded")}, true
	}
	return {}, false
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

@(private = "file")
serialize_schema_errors_json :: proc(
	buf: ^[dynamic]u8,
	entries: []schema_check.Check_Error,
	err_src: []u8,
	is_binary: bool,
	alloc: runtime.Allocator,
) -> runtime.Allocator_Error {
	lines := tape.Line_Index{allocator = alloc}
	defer tape.destroy_line_index(&lines)

	engine.jb_byte(buf, '[') or_return
	for e, idx in entries {
		if idx > 0 { engine.jb_byte(buf, ',') or_return }
		engine.jb_byte(buf, '{') or_return
		first := true
		loc := e.instance_location if len(e.instance_location) > 0 else "/"
		engine.jb_field_str(buf, &first, "path", loc) or_return

		line, col := u64(0), u64(0)
		if !is_binary && err_src != nil && e.at != tape.NO_BYTE && e.at <= u64(len(err_src)) {
			pl := tape.offset_place(err_src, &lines, e.at, allocator = alloc)
			if pl.ok { line, col = pl.line, pl.col }
		}
		engine.jb_field_u64(buf, &first, "line", line) or_return
		engine.jb_field_u64(buf, &first, "col", col) or_return
		engine.jb_key(buf, &first, "at") or_return
		if e.at == tape.NO_BYTE {
			engine.jb_str(buf, "null") or_return
		} else {
			engine.jb_u64(buf, e.at) or_return
		}
		engine.jb_field_str(buf, &first, "keyword", e.keyword) or_return

		detail, derr := schema_pkg.error_message(e, alloc)
		defer if derr == nil { delete(detail, alloc) }
		eff_msg := detail if (derr == nil && len(detail) > 0) else (e.expected if len(e.expected) > 0 else "schema validation failed")
		engine.jb_field_str(buf, &first, "message", eff_msg) or_return
		engine.jb_byte(buf, '}') or_return
	}
	return engine.jb_byte(buf, ']')
}

@(export)
stury_schema_check :: proc "c" (
	a: ^Arena,
	s: ^schema_pkg.Compiled,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	build_opts: ^Build_Opts,
	max_errors: u32,
	out_valid: ^bool,
	out_errors_json: ^[^]u8,
	out_errors_json_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if out_valid != nil { out_valid^ = false }
	want_json := out_errors_json != nil || out_errors_json_len != nil
	if want_json {
		if perr := prepare_arena_out(a, out_errors_json, out_errors_json_len, nil); perr.code != .Ok {
			return perr
		}
	}
	if s == nil {
		return err_static(.Invalid_Arg, "null schema")
	}
	heap_alloc := runtime.default_allocator()
	bytes, id, tape_opts, oerr := parse_input_and_build_opts(src, n, fmt_id, build_opts, heap_alloc)
	if oerr.code != .Ok { return oerr }

	eff_dups := tape_opts.dups if (build_opts != nil && build_opts.dups_policy != STURY_DUPS_DEFAULT) else s.opts.dups
	eff_budget := tape.merge_budget(s.opts.budget, tape_opts.budget) if build_opts != nil else s.opts.budget
	copts := schema_check.Options{dups = eff_dups, budget = eff_budget}

	sink: schema_check.Sink
	sink_ptr: ^schema_check.Sink
	if want_json {
		schema_check.sink_init(&sink, heap_alloc)
		sink_ptr = &sink
	}
	defer if want_json { schema_check.sink_destroy(&sink) }

	res := stury.check_schema(
		bytes,
		engine.spec_of_id(id),
		s,
		copts,
		sink_ptr,
		heap_alloc,
		tape_opts.format.(tape.Dsv_Options) or_else {},
		{},
		tape_opts.format.(tape.Xml_Options) or_else {},
		tape_opts.format.(tape.Sheet_Options) or_else {},
	)
	defer schema_check.result_destroy(&res)

	if res.valid {
		if out_valid != nil { out_valid^ = true }
		if want_json {
			empty_arr := "[]"
			return finish_arena_out(a, transmute([]u8)empty_arr, {}, out_errors_json, out_errors_json_len, nil)
		}
		return err_ok()
	}
	if ierr, handled := err_from_schema_check_infra(a, &res, bytes, id); handled {
		return ierr
	}
	if !want_json {
		return {code = .Schema_Invalid, at = res.err.at, message = schema_check_error_cstring(a, res.err, heap_alloc)}
	}
	if sink.oom {
		return err_static(.No_Memory, "out of memory")
	}

	entries: []schema_check.Check_Error
	single: [1]schema_check.Check_Error
	if len(sink.entries) > 0 {
		entries = sink.entries[:]
	} else {
		single[0] = res.err
		entries = single[:]
	}
	cap_count := len(entries)
	if max_errors > 0 && u64(max_errors) < u64(cap_count) {
		cap_count = int(max_errors)
	}

	fmt_handle := engine.format_handle_of_id(id)
	is_binary := fmt_handle != nil && .Binary in fmt_handle.caps
	buf := make([dynamic]u8, 0, 256, heap_alloc)
	defer delete(buf)

	if serialize_schema_errors_json(&buf, entries[:cap_count], tape_error_src(bytes, id), is_binary, heap_alloc) != nil {
		return err_static(.No_Memory, "out of memory")
	}
	if ferr := finish_arena_out(a, buf[:], {}, out_errors_json, out_errors_json_len, nil); ferr.code != .Ok {
		return ferr
	}
	return err_static(.Schema_Invalid, "schema validation failed", res.err.at)
}

// ---- stury_schema_infer (JSON Schema)

@(private)
infer_doc_description :: proc(doc: ^tape.Document, alloc: runtime.Allocator, fail_msg: cstring) -> (desc: rules.Description, err: Err) {
	inf: schema_pkg.Inferred
	defer schema_pkg.inferred_destroy(&inf)
	ierr := schema_pkg.infer_document(&inf, doc, tape.ROOT, alloc)
	if ierr == nil {
		desc, ierr = schema_pkg.inferred(&inf, alloc)
	}
	if ierr != nil {
		return {}, err_static(.Unsupported if ierr == .Invalid_Argument else .No_Memory, fail_msg)
	}
	return desc, err_ok()
}

@(export)
stury_schema_infer :: proc "c" (
	a: ^Arena,
	doc: ^tape.Document,
	out: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, nil); perr.code != .Ok {
		return perr
	}
	if doc == nil {
		return err_static(.Invalid_Arg, "null document")
	}

	heap_alloc := runtime.default_allocator()
	desc, ierr := infer_doc_description(doc, heap_alloc, "cannot infer schema from document")
	if ierr.code != .Ok { return ierr }
	defer rules.description_destroy(&desc)

	sdoc, serr := schema_pkg.write_schema(&desc, heap_alloc)
	if serr.kind != .None {
		defer schema_pkg.error_destroy(&serr)
		return err_from_schema_error(a, serr, "failed to emit inferred schema")
	}
	defer tape.destroy_document(&sdoc)

	text, _, werr := engine.write(&sdoc, engine.spec_of_id(.Json), {indent = 2}, heap_alloc)
	if werr != nil {
		return err_from_write(a, werr, &sdoc, engine.spec_of_id(.Json))
	}
	defer delete(text, heap_alloc)
	return finish_arena_out(a, text, {}, out, out_len, nil)
}

// ---- stury_schema_diff (also shared with stury_diff shape mode)

@(private = "file", rodata)
VERDICT_NAMES := [schema_pkg.Verdict]string {
	.Yes     = "yes",
	.No      = "no",
	.Unknown = "unknown",
}

@(private = "file", rodata)
EFFECT_NAMES := [schema_pkg.Effect]string {
	.None    = "none",
	.Widens  = "widens",
	.Narrows = "narrows",
	.Both    = "both",
	.Unknown = "unknown",
}

@(private)
serialize_schema_comparison_json :: proc(
	b: ^[dynamic]u8,
	cmp: ^schema_pkg.Comparison,
	alloc: runtime.Allocator,
) -> runtime.Allocator_Error {
	engine.jb_byte(b, '{') or_return
	first := true
	engine.jb_field_str(b, &first, "backward", VERDICT_NAMES[cmp.old_in_new.verdict]) or_return
	engine.jb_field_str(b, &first, "forward", VERDICT_NAMES[cmp.new_in_old.verdict]) or_return

	engine.jb_key(b, &first, "changes") or_return
	engine.jb_byte(b, '[') or_return
	for ch, i in cmp.changes {
		if i > 0 { engine.jb_byte(b, ',') or_return }
		engine.jb_byte(b, '{') or_return
		cf := true
		engine.jb_key(b, &cf, "path") or_return
		engine.jb_steps(b, ch.path) or_return
		engine.jb_field_str(b, &cf, "keyword", ch.keyword) or_return
		engine.jb_field_str(b, &cf, "effect", EFFECT_NAMES[ch.effect]) or_return
		engine.jb_byte(b, '}') or_return
	}
	engine.jb_byte(b, ']') or_return

	emit_witness :: proc(b: ^[dynamic]u8, first: ^bool, key: string, doc: ^tape.Document, alloc: runtime.Allocator) -> runtime.Allocator_Error {
		engine.jb_key(b, first, key) or_return
		raw, _, werr := engine.write(doc, engine.spec_of_id(.Json), {}, alloc)
		if werr != nil { return .Out_Of_Memory }
		defer delete(raw, alloc)
		return engine.jb_str(b, string(raw))
	}
	if cmp.old_in_new.verdict == .No && len(cmp.old_in_new.witness.nodes) > 0 {
		emit_witness(b, &first, "witness_backward", &cmp.old_in_new.witness, alloc) or_return
	}
	if cmp.new_in_old.verdict == .No && len(cmp.new_in_old.witness.nodes) > 0 {
		emit_witness(b, &first, "witness_forward", &cmp.new_in_old.witness, alloc) or_return
	}
	return engine.jb_byte(b, '}')
}

@(export)
stury_schema_diff :: proc "c" (
	a: ^Arena,
	old_schema: ^schema_pkg.Compiled,
	new_schema: ^schema_pkg.Compiled,
	out_json: ^[^]u8,
	out_json_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_json_len, nil); perr.code != .Ok {
		return perr
	}
	if old_schema == nil || new_schema == nil {
		return err_static(.Invalid_Arg, "null schema")
	}
	heap_alloc := runtime.default_allocator()
	cmp, cerr := schema_pkg.compare(old_schema.description, new_schema.description, {}, heap_alloc)
	if cerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	defer schema_pkg.comparison_destroy(&cmp)

	buf := make([dynamic]u8, 0, 256, heap_alloc)
	defer delete(buf)
	if serialize_schema_comparison_json(&buf, &cmp, heap_alloc) != nil {
		return err_static(.No_Memory, "out of memory")
	}
	return finish_arena_out(a, buf[:], {}, out_json, out_json_len, nil)
}
