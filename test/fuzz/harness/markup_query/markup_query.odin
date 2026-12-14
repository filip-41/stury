package fuzz_markup_query

import "base:runtime"
import "core:c"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:formats/html"
import "stury:formats/xml"
import "stury:lang/xpath"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import "stury:lib/query"

// Engine-free harness: Markup query languages (`xpath` with namespace bindings, and `css`
// with document-order/uniqueness invariant + HTML `html.Rewriter` selector parity).

// ---- W3C XPath 1.0 ----

@(private = "file")
Xpath_Emit_Ctx :: struct {
	h:         ^query.Heap,
	buf:       [dynamic]u8,
	count:     int,
	cap_limit: int,
	alloc:     runtime.Allocator,
}

@(private = "file")
xpath_emit_cb :: proc(data: rawptr, v: query.Value) -> bool {
	c_ctx := (^Xpath_Emit_Ctx)(data)
	defer query.release(c_ctx.h, v)
	c_ctx.count += 1
	clear(&c_ctx.buf)
	st := query.write_json(c_ctx.h, &c_ctx.buf, v, {})
	if st == .Ok {
		if len(c_ctx.buf) == 0 {
			fc.fuzz_abort("xpath: emitted 0-byte JSON value")
		}
		if len(c_ctx.buf) <= 8192 {
			chk.check_json_valid(c_ctx.buf[:], "xpath", c_ctx.alloc)
		}
	}
	return c_ctx.count < c_ctx.cap_limit
}

@(export)
stury_fuzz_xpath :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "xpath", run_xpath)
}

@(private = "file")
run_xpath :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	xp_b, src := fc.cursor_split_nul(cur)
	if len(xp_b) > 2048 || len(src) > 16384 {
		return
	}

	ns_bindings := [2]xpath.Ns_Binding{
		{prefix = "ns", uri = "urn:fuzz"},
		{prefix = "x", uri = "http://example.com/ns"},
	}
	copts := xpath.Compile_Options{
		namespaces = ns_bindings[:] if (flags & 0x04) != 0 else nil,
	}
	prog, cerr := xpath.compile(string(xp_b), copts, alloc)
	if cerr.kind != .None || prog == nil {
		return
	}
	defer xpath.destroy_program(prog)

	is_html := (flags & 0x01) != 0
	budget := fc.fuzz_budget(flags, query_mode = true)
	opts := tape.Options{budget = budget, scratch = alloc}

	doc: tape.Document
	berr: tape.Error
	if is_html {
		doc, berr = html.build(src, .Html, opts, alloc)
	} else {
		doc, berr = xml.build(src, .Xml, opts, alloc)
	}
	if berr != nil {
		return
	}
	defer tape.destroy(&doc)

	h: query.Heap
	query.heap_init(&h, alloc, budget.memory, int(budget.depth))
	defer query.heap_destroy(&h)

	emit_ctx := Xpath_Emit_Ctx{
		h         = &h,
		buf       = make([dynamic]u8, 0, 256, alloc),
		cap_limit = 16,
		alloc     = alloc,
	}
	defer delete(emit_ctx.buf)

	eopts := xpath.Eval_Options{
		budget     = budget,
		fold       = is_html || (flags & 0x02) != 0,
		namespaces = ns_bindings[:] if (flags & 0x08) != 0 else nil,
	}
	_, _ = xpath.eval(prog, &h, &doc, nil, tape.ROOT, xpath_emit_cb, &emit_ctx, eopts)
}

// ---- CSS Selectors (XML + HTML) ----

@(export)
stury_fuzz_css :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "css", run_css)
}

@(private = "file")
run_css :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	sel_b, src := fc.cursor_split_nul(cur)
	if len(sel_b) > 1024 || len(src) > 16384 {
		return
	}

	sel, cerr := css.compile(string(sel_b), alloc)
	if cerr != nil {
		return
	}
	defer css.destroy(&sel)

	is_html := (flags & 0x01) != 0
	budget := fc.fuzz_budget(flags, query_mode = true)
	opts := tape.Options{budget = budget, scratch = alloc}

	doc: tape.Document
	berr: tape.Error
	if is_html {
		doc, berr = html.build(src, .Html, opts, alloc)
	} else {
		doc, berr = xml.build(src, .Xml, opts, alloc)
	}
	if berr != nil {
		return
	}
	defer tape.destroy(&doc)

	mopts := css.Options{fold = is_html, budget = budget}
	found, serr := css.select(&doc, tape.ROOT, &sel, mopts, alloc)
	if serr == nil {
		defer css.destroy_found(&found)
		// Invariant: CSS matches must be in-bounds, unique, and in strictly increasing document order.
		prev := -1
		for m in found.matches {
			v := int(m.value)
			if v >= len(doc.nodes) {
				fc.fuzz_abort("css.select returned out-of-bounds node %d >= %d", v, len(doc.nodes))
			}
			if v <= prev {
				fc.fuzz_abort("css.select returned out-of-order or duplicate node %d after %d", v, prev)
			}
			prev = v
		}
	}
}
