package fuzz_html_rw

import "base:runtime"
import "core:bytes"
import "core:c"
import fc "fuzz:harness/common"
import "stury:formats/html"

// Engine-free harness: Streaming HTML rewriter with real element/text/end-tag mutations
// and chunk-boundary invariance (1-chunk output MUST equal arbitrarily-chunked output bit-for-bit).
@(export)
stury_fuzz_html_rewrite :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "html_rewrite", run_html_rewrite)
}

@(private = "file")
Rw_Ctx :: struct {
	out:      [dynamic]u8,
	op:       u8,
	el_hits:  int,
	txt_hits: int,
	end_hits: int,
	in_text:  bool,
	overflow: bool,
}

@(private = "file")
rw_emit :: proc(ctx: rawptr, chunk: []u8) -> bool {
	c_ctx := (^Rw_Ctx)(ctx)
	if len(c_ctx.out) + len(chunk) > 256 * 1024 {
		c_ctx.overflow = true
		return false
	}
	_, err := append(&c_ctx.out, ..chunk)
	if err != nil {
		c_ctx.overflow = true
		return false
	}
	return true
}

@(private = "file")
rw_on_end :: proc(ctx: rawptr, et: ^html.Rewriter_End_Tag) -> bool {
	c_ctx := (^Rw_Ctx)(ctx)
	c_ctx.end_hits += 1
	if c_ctx.end_hits > 32 {
		return true
	}
	if (c_ctx.op & 0x40) != 0 {
		_ = html.end_tag_before(et, "<!--e-->", is_html = true)
	}
	if (c_ctx.op & 0x80) != 0 {
		if (c_ctx.op & 0x08) != 0 {
			html.end_tag_remove(et)
		} else {
			_ = html.end_tag_after(et, "!", is_html = false)
		}
	}
	return true
}

@(private = "file")
rw_on_el :: proc(ctx: rawptr, el: ^html.Rewriter_Element) -> bool {
	c_ctx := (^Rw_Ctx)(ctx)
	c_ctx.el_hits += 1
	if c_ctx.el_hits > 64 {
		return true
	}
	_ = html.element_tag_name(el)
	_, _ = html.element_get_attr(el, "class")
	_, _ = html.element_get_attr(el, "href")

	switch c_ctx.op & 0x07 {
	case 0:
		_ = html.element_set_attr(el, "data-fuzz", "ok&\"<>")
		_ = html.element_remove_attr(el, "class")
	case 1:
		_ = html.element_set_tag_name(el, "section")
		_ = html.element_prepend(el, "<b>", is_html = true)
		_ = html.element_append(el, "</b>", is_html = true)
	case 2:
		_ = html.element_before(el, "[pre]", is_html = false)
		_ = html.element_after(el, "[post]", is_html = false)
	case 3:
		_ = html.element_set_inner(el, "replaced&text", is_html = false)
	case 4:
		_ = html.element_replace(el, "<span>x</span>", is_html = true)
	case 5:
		html.element_remove(el)
	case 6:
		html.element_remove_and_keep_content(el)
	case 7:
		_ = html.element_set_attr(el, "href", "/rewritten")
		_ = html.element_on_end_tag(el, rw_on_end, ctx)
	}
	return true
}

@(private = "file")
rw_on_text :: proc(ctx: rawptr, tc: ^html.Rewriter_Text) -> bool {
	c_ctx := (^Rw_Ctx)(ctx)
	// Count logical text nodes (on `text_is_last`) rather than physical chunks so small chunk
	// sizes never exhaust the mutation cap mid-node and diverge from whole-buffer output.
	is_first := !c_ctx.in_text
	is_last := html.text_is_last(tc)
	c_ctx.in_text = !is_last
	if c_ctx.txt_hits >= 64 {
		return true
	}
	_ = html.text_bytes(tc)
	if (c_ctx.op & 0x10) != 0 {
		if is_first && (c_ctx.op & 0x40) != 0 {
			_ = html.text_before(tc, "[", is_html = false)
		}
		if is_last {
			_ = html.text_after(tc, ".", is_html = false)
		}
	}
	if (c_ctx.op & 0x20) != 0 {
		if (c_ctx.op & 0x80) != 0 {
			html.text_remove(tc)
		} else if is_last {
			_ = html.text_replace(tc, "T", is_html = false)
		} else {
			_ = html.text_replace(tc, "", is_html = false)
		}
	}
	if is_last {
		c_ctx.txt_hits += 1
	}
	return true
}

@(private = "file")
run_rewriter_once :: proc(
	sel: string,
	doc: []u8,
	op: u8,
	chunk_step: int,
	alloc: runtime.Allocator,
) -> (out: []u8, rerr: html.Rewriter_Error, overflow: bool) {
	ctx := Rw_Ctx{
		out = make([dynamic]u8, 0, min(len(doc) + 64, 4096), alloc),
		op  = op,
	}
	ok := false
	defer if !ok {
		delete(ctx.out)
	}

	ropts := html.Rewriter_Options{
		max_depth        = 128,
		max_buffer_bytes = 128 * 1024,
		max_memory       = 8 * 1024 * 1024,
	}
	rw, err := html.rewriter_new(rw_emit, &ctx, ropts, alloc)
	if err.kind != .None || rw == nil {
		return nil, err, false
	}
	defer html.rewriter_free(rw)

	if eerr := html.rewriter_on_element(rw, sel, rw_on_el, &ctx); eerr.kind != .None {
		return nil, eerr, false
	}
	if (op & 0x30) != 0 {
		if terr := html.rewriter_on_text(rw, sel, rw_on_text, &ctx); terr.kind != .None {
			return nil, terr, false
		}
	}

	if chunk_step <= 0 || chunk_step >= len(doc) {
		if werr := html.rewriter_write(rw, doc); werr.kind != .None {
			return nil, werr, ctx.overflow
		}
	} else {
		for pos := 0; pos < len(doc); pos += chunk_step {
			end := min(pos + chunk_step, len(doc))
			if werr := html.rewriter_write(rw, doc[pos:end]); werr.kind != .None {
				return nil, werr, ctx.overflow
			}
		}
	}
	if end_err := html.rewriter_end(rw); end_err.kind != .None || ctx.overflow {
		return nil, end_err, ctx.overflow
	}
	ok = true
	return ctx.out[:], {}, false
}

@(private = "file")
run_html_rewrite :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	op, _ := fc.cursor_u8(cur)
	step_b, _ := fc.cursor_u8(cur)
	sel_bytes, doc := fc.cursor_split_nul(cur)
	if len(sel_bytes) > 1024 || len(doc) > 32768 {
		return
	}
	sel := string(sel_bytes)

	out_whole, err_whole, ov_whole := run_rewriter_once(sel, doc, op, 0, alloc)
	if err_whole.kind != .None || ov_whole {
		return
	}
	defer delete(out_whole, alloc)

	// Chunk-boundary invariance: feeding the same document in small arbitrary chunks must yield
	// bit-for-bit identical rewritten HTML (and must not fail with a non-memory error).
	step := max(1 + int(step_b & 0x1F), len(doc) / 128)
	out_chunked, err_chunked, ov_chunked := run_rewriter_once(sel, doc, op, step, alloc)
	if ov_chunked {
		return
	}
	if err_chunked.kind != .None {
		if err_chunked.kind == .Memory_Exceeded || err_chunked.kind == .Out_Of_Memory {
			return
		}
		fc.fuzz_abort("html.Rewriter chunked run failed with %v while whole succeeded (step=%d, op=0x%02x)", err_chunked.kind, step, op)
	}
	defer delete(out_chunked, alloc)

	if !bytes.equal(out_whole, out_chunked) {
		fc.fuzz_abort(
			"html.Rewriter chunk invariance failed (step=%d, op=0x%02x, whole=%q vs chunked=%q)",
			step, op, string(out_whole), string(out_chunked),
		)
	}
}
