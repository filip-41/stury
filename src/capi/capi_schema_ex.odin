package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"
import ddl_pkg "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import schema_pkg "stury:lib/schema/schema"
import xsd_pkg "stury:lib/schema/xsd"
import "stury:stury"

// Extended schema suite C ABI entry points: multi-language compile (JSON/DDL/XSD/DTD),
// full diagnostic checking (`stury_schema_check_errors`), inference (`stury_schema_infer`),
// and compatibility diffing (`stury_schema_diff`).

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
	if len(derr.table) > 0 {
		parts[n] = derr.table
		n += 1
		if len(derr.column) > 0 {
			parts[n] = "."
			parts[n + 1] = derr.column
			n += 2
		}
		parts[n] = ": "
		n += 1
	} else if len(derr.column) > 0 {
		parts[n] = derr.column
		parts[n + 1] = ": "
		n += 2
	}
	parts[n] = derr.message
	n += 1
	return {code = code, at = at, message = arena_cstring_parts(a, parts[:n], fallback)}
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

@(export)
stury_schema_compile_ex :: proc "c" (
	a: ^Arena,
	schema_src: [^]u8,
	schema_len: c.size_t,
	lang: u32,
	out: ^^schema_pkg.Compiled,
) -> Err {
	if lang == STURY_SCHEMA_JSON {
		return stury_schema_compile(a, schema_src, schema_len, out)
	}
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

	switch lang {
	case STURY_SCHEMA_DDL:
		compiled, derr := stury.schema_compile_ddl(bytes, {as_array = true}, alloc)
		if derr.kind != .None {
			defer ddl_pkg.error_destroy(&derr)
			return err_from_ddl_compile(a, derr)
		}
		if compiled == nil { return err_static(.No_Memory, "out of memory") }
		out^ = compiled
		return err_ok()
	case STURY_SCHEMA_XSD:
		compiled, xerr := stury.schema_compile_xsd(bytes, {}, alloc)
		if xerr.kind != .None {
			defer xsd_pkg.error_destroy(&xerr)
			return err_from_xsd_compile(a, xerr, "XSD compile error")
		}
		if compiled == nil { return err_static(.No_Memory, "out of memory") }
		out^ = compiled
		return err_ok()
	case STURY_SCHEMA_DTD:
		compiled, xerr := stury.schema_compile_dtd(bytes, {}, alloc)
		if xerr.kind != .None {
			defer xsd_pkg.error_destroy(&xerr)
			return err_from_xsd_compile(a, xerr, "DTD compile error")
		}
		if compiled == nil { return err_static(.No_Memory, "out of memory") }
		out^ = compiled
		return err_ok()
	}
	return err_static(.Invalid_Arg, "unknown schema language")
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
		engine.jb_key(buf, &first, "path") or_return
		engine.jb_json_string(buf, loc) or_return

		line, col := u64(0), u64(0)
		if !is_binary && err_src != nil && e.at != tape.NO_BYTE && e.at <= u64(len(err_src)) {
			pl := tape.offset_place(err_src, &lines, e.at, allocator = alloc)
			if pl.ok { line, col = pl.line, pl.col }
		}
		engine.jb_key(buf, &first, "line") or_return
		engine.jb_u64(buf, line) or_return
		engine.jb_key(buf, &first, "col") or_return
		engine.jb_u64(buf, col) or_return
		engine.jb_key(buf, &first, "at") or_return
		if e.at == tape.NO_BYTE {
			engine.jb_str(buf, "null") or_return
		} else {
			engine.jb_u64(buf, e.at) or_return
		}
		engine.jb_key(buf, &first, "keyword") or_return
		engine.jb_json_string(buf, e.keyword) or_return

		detail, derr := schema_pkg.error_message(e, alloc)
		defer if derr == nil { delete(detail, alloc) }
		eff_msg := detail if (derr == nil && len(detail) > 0) else (e.expected if len(e.expected) > 0 else "schema validation failed")
		engine.jb_key(buf, &first, "message") or_return
		engine.jb_json_string(buf, eff_msg) or_return
		engine.jb_byte(buf, '}') or_return
	}
	return engine.jb_byte(buf, ']')
}

@(export)
stury_schema_check_errors :: proc "c" (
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
	if perr := prepare_arena_out(a, out_errors_json, out_errors_json_len, nil); perr.code != .Ok {
		return perr
	}
	if s == nil {
		return err_static(.Invalid_Arg, "null schema")
	}
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	heap_alloc := runtime.default_allocator()
	parsed: Parsed_Build_Opts
	if oerr := parse_build_opts(build_opts, id, heap_alloc, &parsed); oerr.code != .Ok {
		return oerr
	}

	eff_dups := parsed.tape_opts.dups if (build_opts != nil && build_opts.dups_policy != STURY_DUPS_DEFAULT) else s.opts.dups
	eff_budget := merge_budget(s.opts.budget, parsed.tape_opts.budget) if build_opts != nil else s.opts.budget
	copts := schema_check.Options{dups = eff_dups, budget = eff_budget}

	sink: schema_check.Sink
	schema_check.sink_init(&sink, heap_alloc)
	defer schema_check.sink_destroy(&sink)

	res := stury.check_schema(
		bytes,
		engine.spec_of_id(id),
		s,
		copts,
		&sink,
		heap_alloc,
		parsed.dsv_opts,
		{},
		parsed.xml_opts,
		parsed.sheet_opts,
	)
	defer schema_check.result_destroy(&res)

	if res.valid {
		if out_valid != nil { out_valid^ = true }
		empty_arr := "[]"
		return finish_arena_out(a, transmute([]u8)empty_arr, {}, out_errors_json, out_errors_json_len, nil)
	}
	if ierr, handled := err_from_schema_check_infra(a, &res, bytes, id); handled {
		return ierr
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

// ---- stury_schema_infer (JSON Schema + SQL DDL)

@(private = "file")
ddl_sql_type :: proc "contextless" (kinds: rules.Kinds) -> string {
	non_null := kinds - {.Null}
	if non_null == {.Integer} { return "BIGINT" }
	if non_null == {.Number} || non_null == {.Integer, .Number} { return "DOUBLE PRECISION" }
	if non_null == {.Bool} { return "BOOLEAN" }
	return "TEXT"
}

@(private = "file")
jb_ddl_ident :: proc(b: ^[dynamic]u8, name: string) -> runtime.Allocator_Error {
	engine.jb_byte(b, '"') or_return
	for i in 0 ..< len(name) {
		ch := name[i]
		if ch == '"' {
			engine.jb_str(b, `""`) or_return
		} else {
			engine.jb_byte(b, ch) or_return
		}
	}
	return engine.jb_byte(b, '"')
}

@(private = "file")
emit_inferred_ddl :: proc(b: ^[dynamic]u8, desc: ^rules.Description) -> (ok: bool, aerr: runtime.Allocator_Error) {
	if desc == nil || desc.root < 0 || int(desc.root) >= len(desc.nodes) {
		return false, nil
	}
	row_idx := desc.root
	root_node := &desc.nodes[row_idx]
	if root_node.array >= 0 && int(root_node.array) < len(desc.arrays) {
		arr := &desc.arrays[root_node.array]
		if arr.items >= 0 && int(arr.items) < len(desc.nodes) {
			row_idx = arr.items
		}
	}
	row_node := &desc.nodes[row_idx]
	if row_node.object < 0 || int(row_node.object) >= len(desc.objects) {
		return false, nil
	}
	obj := &desc.objects[row_node.object]
	if len(obj.members) == 0 {
		return false, nil
	}

	engine.jb_str(b, "CREATE TABLE data (\n") or_return
	for m, i in obj.members {
		if i > 0 { engine.jb_str(b, ",\n") or_return }
		engine.jb_str(b, "  ") or_return
		jb_ddl_ident(b, m.name) or_return
		engine.jb_byte(b, ' ') or_return
		col_kinds := desc.nodes[m.node].kinds if (m.node >= 0 && int(m.node) < len(desc.nodes)) else rules.EVERY_KIND
		engine.jb_str(b, ddl_sql_type(col_kinds)) or_return
		if m.required && .Null not_in col_kinds {
			engine.jb_str(b, " NOT NULL") or_return
		}
	}
	engine.jb_str(b, "\n);\n") or_return
	return true, nil
}

@(export)
stury_schema_infer :: proc "c" (
	a: ^Arena,
	doc: ^tape.Document,
	target_lang: u32,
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
	if target_lang != STURY_SCHEMA_JSON && target_lang != STURY_SCHEMA_DDL {
		if target_lang == STURY_SCHEMA_XSD || target_lang == STURY_SCHEMA_DTD {
			return err_static(.Unsupported, "schema inference is only supported for JSON Schema and SQL DDL")
		}
		return err_static(.Invalid_Arg, "unknown schema language")
	}

	heap_alloc := runtime.default_allocator()
	inf: schema_pkg.Inferred
	defer schema_pkg.inferred_destroy(&inf)

	if ierr := schema_pkg.infer_document(&inf, doc, tape.ROOT, heap_alloc); ierr != nil {
		return err_static(.Unsupported if ierr == .Invalid_Argument else .No_Memory, "cannot infer schema from document")
	}
	desc, derr := schema_pkg.inferred(&inf, heap_alloc)
	if derr != nil {
		return err_static(.Unsupported if derr == .Invalid_Argument else .No_Memory, "cannot infer schema from document")
	}
	defer rules.description_destroy(&desc)

	if target_lang == STURY_SCHEMA_DDL {
		buf := make([dynamic]u8, 0, 256, heap_alloc)
		defer delete(buf)
		ok, aerr := emit_inferred_ddl(&buf, &desc)
		if aerr != nil { return err_static(.No_Memory, "out of memory") }
		if !ok { return err_static(.Unsupported, "SQL DDL inference requires an object or array-of-objects document") }
		return finish_arena_out(a, buf[:], {}, out, out_len, nil)
	}

	sdoc, serr := schema_pkg.write_schema(&desc, heap_alloc)
	if serr.kind != .None {
		defer schema_pkg.error_destroy(&serr)
		if serr.kind == .No_Memory { return err_static(.No_Memory, "out of memory") }
		if serr.kind == .Unsupported {
			return {code = .Unsupported, at = tape.NO_BYTE, message = arena_cstring(a, serr.message, "unsupported schema feature")}
		}
		return {code = .Syntax, at = tape.NO_BYTE, message = arena_cstring(a, serr.message, "failed to emit inferred schema")}
	}
	defer tape.destroy_document(&sdoc)

	text, _, werr := engine.write(&sdoc, engine.spec_of_id(.Json), ops_write.Options{indent = 2}, heap_alloc)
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
	engine.jb_key(b, &first, "backward") or_return
	engine.jb_json_string(b, VERDICT_NAMES[cmp.old_in_new.verdict]) or_return
	engine.jb_key(b, &first, "forward") or_return
	engine.jb_json_string(b, VERDICT_NAMES[cmp.new_in_old.verdict]) or_return

	engine.jb_key(b, &first, "changes") or_return
	engine.jb_byte(b, '[') or_return
	for ch, i in cmp.changes {
		if i > 0 { engine.jb_byte(b, ',') or_return }
		engine.jb_byte(b, '{') or_return
		cf := true
		engine.jb_key(b, &cf, "path") or_return
		jb_steps(b, ch.path) or_return
		engine.jb_key(b, &cf, "keyword") or_return
		engine.jb_json_string(b, ch.keyword) or_return
		engine.jb_key(b, &cf, "effect") or_return
		engine.jb_json_string(b, EFFECT_NAMES[ch.effect]) or_return
		engine.jb_byte(b, '}') or_return
	}
	engine.jb_byte(b, ']') or_return

	has_bw := cmp.old_in_new.verdict == .No && len(cmp.old_in_new.witness.nodes) > 0
	has_fw := cmp.new_in_old.verdict == .No && len(cmp.new_in_old.witness.nodes) > 0
	if has_bw || has_fw {
		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)
		if has_bw {
			engine.jb_key(b, &first, "witness_backward") or_return
			wval, wst := query.document_value(&h, cmp.old_in_new.witness, owned = false)
			if wst != .Ok { return .Out_Of_Memory }
			defer query.release(&h, wval)
			if query.write_document_node_json(&h, b, wval, tape.ROOT) != .Ok {
				return .Out_Of_Memory
			}
		}
		if has_fw {
			engine.jb_key(b, &first, "witness_forward") or_return
			wval, wst := query.document_value(&h, cmp.new_in_old.witness, owned = false)
			if wst != .Ok { return .Out_Of_Memory }
			defer query.release(&h, wval)
			if query.write_document_node_json(&h, b, wval, tape.ROOT) != .Ok {
				return .Out_Of_Memory
			}
		}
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
