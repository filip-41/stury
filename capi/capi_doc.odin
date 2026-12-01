package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"

// Document validation, building, inspection, writing, and cross-format conversion C ABI entry points.

@(export)
stury_validate :: proc "c" (a: ^Arena, src: [^]u8, n: c.size_t, fmt_id: u32, budget: ^Budget) -> Err {
	context = runtime.default_context()
	bytes, ok := c_bytes(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	id, fmt_ok := format_id_from_c(fmt_id)
	if !fmt_ok {
		return err_static(.Invalid_Arg, "unknown format id")
	}
	spec := engine.spec_of_id(id)
	opts := tape.Options{budget = budget_from_c(budget)}
	rerr := engine.validate(bytes, spec, opts, runtime.default_allocator())
	if rerr != nil {
		return err_from_tape(a, rerr, bytes, engine.format_handle_of_id(id))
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
	if out != nil {
		out^ = nil
	}
	if out == nil {
		return err_static(.Invalid_Arg, "null output document pointer")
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
	opts := tape.Options {
		budget  = budget_from_c(budget),
		scratch = heap_alloc,
	}
	doc, rerr := engine.build(bytes, engine.spec_of_id(id), opts, heap_alloc)
	if rerr != nil {
		return err_from_tape(a, rerr, bytes, engine.format_handle_of_id(id))
	}
	doc_ptr, aerr := new(tape.Document, heap_alloc)
	if aerr != nil {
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
	alloc := doc.allocator
	tape.destroy_document(doc)
	if alloc.procedure != nil {
		free(doc, alloc)
	}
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
	if out != nil {
		out^ = nil
	}
	if out_len != nil {
		out_len^ = 0
	}
	if dropped != nil {
		dropped^ = 0
	}
	if a == nil {
		return err_static(.Invalid_Arg, "null arena")
	}
	if doc == nil {
		return err_static(.Invalid_Arg, "null document")
	}
	if out == nil || out_len == nil {
		return err_static(.Invalid_Arg, "null output pointer")
	}
	id, fmt_ok := format_id_from_c(to)
	if !fmt_ok {
		return err_static(.Invalid_Arg, "unknown target format id")
	}
	text, drop, werr := engine.write(doc, engine.spec_of_id(id), {}, arena_allocator(a))
	if werr != nil {
		return err_from_write(a, werr)
	}
	out^ = raw_data(text)
	out_len^ = c.size_t(len(text))
	if dropped != nil {
		dropped^ = facts_to_u32(drop)
	}
	return err_ok()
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
	if out != nil {
		out^ = nil
	}
	if out_len != nil {
		out_len^ = 0
	}
	if dropped != nil {
		dropped^ = 0
	}
	if a == nil {
		return err_static(.Invalid_Arg, "null arena")
	}
	if out == nil || out_len == nil {
		return err_static(.Invalid_Arg, "null output pointer")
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
	doc, rerr := engine.build(bytes, engine.spec_of_id(from_id), {budget = budget_from_c(budget)}, heap_alloc)
	if rerr != nil {
		return err_from_tape(a, rerr, bytes, engine.format_handle_of_id(from_id))
	}
	defer tape.destroy_document(&doc)

	text, drop, werr := engine.write(&doc, engine.spec_of_id(to_id), {}, arena_allocator(a))
	if werr != nil {
		return err_from_write(a, werr)
	}
	out^ = raw_data(text)
	out_len^ = c.size_t(len(text))
	if dropped != nil {
		dropped^ = facts_to_u32(drop)
	}
	return err_ok()
}
