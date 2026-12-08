package capi

import "base:runtime"
import "core:c"
import "core:io"
import "stury:engine"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:stury"

// Document validation, building, inspection, writing, and cross-format conversion C ABI entry points.

@(private = "file")
err_from_write :: proc(a: ^Arena, e: ops_write.Error) -> Err {
	switch v in e {
	case ops_write.Refused:
		switch v.why {
		case .No_Spelling:
			return err_static(.Unspellable, "target format cannot spell value")
		case .Not_A_Table:
			return err_static(.Unspellable, "value is not a table")
		case .Row_Keys:
			return err_static(.Unspellable, "row keys do not match header")
		case .Partial:
			return err_static(.Unspellable, "cannot write partial document")
		case .Malformed:
			return err_static(.Unspellable, "malformed token sequence")
		}
		return err_static(.Unspellable, "write refused")
	case runtime.Allocator_Error:
		return err_static(.No_Memory, "out of memory")
	case tape.Bad_Option:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, v.option, "invalid write option")}
	case io.Error:
		return err_static(.Unspellable, "write error")
	}
	return err_static(.Unspellable, "write error")
}

@(private = "file")
write_doc_to_arena :: proc(
	a: ^Arena,
	doc: ^tape.Document,
	to_id: engine.Format_Id,
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
	heap_alloc: runtime.Allocator,
) -> Err {
	text, drop, werr := engine.write(doc, engine.spec_of_id(to_id), {}, heap_alloc)
	if werr != nil {
		return err_from_write(a, werr)
	}
	defer delete(text, heap_alloc)
	return finish_arena_out(a, text, drop, out, out_len, dropped)
}

@(export)
stury_validate :: proc "c" (a: ^Arena, src: [^]u8, n: c.size_t, fmt_id: u32, budget: ^Budget) -> Err {
	context = runtime.default_context()
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	heap_alloc := runtime.default_allocator()
	opts := tape.Options{budget = budget_from_c(budget), scratch = heap_alloc}
	if rerr := stury.validate(bytes, engine.spec_of_id(id), opts, heap_alloc); rerr != nil {
		return err_from_tape(a, rerr, tape_error_src(bytes, id), engine.format_handle_of_id(id))
	}
	return err_ok()
}

@(export)
stury_build :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	budget: ^Budget,
	out: ^^tape.Document,
) -> Err {
	context = runtime.default_context()
	if out == nil {
		return err_static(.Invalid_Arg, "null output document pointer")
	}
	out^ = nil
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	heap_alloc := runtime.default_allocator()
	opts := tape.Options{budget = budget_from_c(budget), scratch = heap_alloc}
	doc, rerr := stury.build(bytes, engine.spec_of_id(id), opts, heap_alloc)
	if rerr != nil {
		return err_from_tape(a, rerr, tape_error_src(bytes, id), engine.format_handle_of_id(id))
	}
	doc_ptr, aerr := new(tape.Document, heap_alloc)
	if aerr != nil || doc_ptr == nil {
		tape.destroy_document(&doc)
		return err_static(.No_Memory, "out of memory")
	}
	doc_ptr^ = doc
	out^ = doc_ptr
	return err_ok()
}

@(export)
stury_doc_free :: proc "c" (doc: ^tape.Document) {
	if doc == nil {
		return
	}
	context = runtime.default_context()
	tape.destroy_document(doc)
	free(doc, runtime.default_allocator())
}

@(export)
stury_doc_facts :: proc "c" (doc: ^tape.Document) -> u32 {
	if doc == nil {
		return 0
	}
	return facts_to_u32(doc.present)
}

@(export)
stury_doc_node_count :: proc "c" (doc: ^tape.Document) -> c.size_t {
	if doc == nil {
		return 0
	}
	return c.size_t(len(doc.nodes))
}

@(export)
stury_write :: proc "c" (
	a: ^Arena,
	doc: ^tape.Document,
	to: u32,
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, dropped); perr.code != .Ok {
		return perr
	}
	if doc == nil {
		return err_static(.Invalid_Arg, "null document")
	}
	id, fmt_ok := format_id_from_c(to)
	if !fmt_ok {
		return err_static(.Invalid_Arg, "unknown target format id")
	}
	return write_doc_to_arena(a, doc, id, out, out_len, dropped, runtime.default_allocator())
}

@(export)
stury_convert :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	from: u32,
	to: u32,
	budget: ^Budget,
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, dropped); perr.code != .Ok {
		return perr
	}
	bytes, ok := c_bytes(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	from_id, from_ok := format_id_from_c(from)
	if !from_ok {
		return err_static(.Invalid_Arg, "unknown source format id")
	}
	to_id, to_ok := format_id_from_c(to)
	if !to_ok {
		return err_static(.Invalid_Arg, "unknown target format id")
	}
	heap_alloc := runtime.default_allocator()
	doc, rerr := stury.build(bytes, engine.spec_of_id(from_id), {budget = budget_from_c(budget), scratch = heap_alloc}, heap_alloc)
	if rerr != nil {
		return err_from_tape(a, rerr, tape_error_src(bytes, from_id), engine.format_handle_of_id(from_id))
	}
	defer tape.destroy_document(&doc)

	return write_doc_to_arena(a, &doc, to_id, out, out_len, dropped, heap_alloc)
}
