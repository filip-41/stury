package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"

// C ABI wrapper for the streaming HTML rewrite API (`stury_html_rewriter_*`, `stury_html_el_*`,
// `stury_html_text_*`, `stury_html_end_tag_*`).

C_Html_Rewriter_Opts :: struct {
	max_depth:        c.size_t,
	max_buffer_bytes: c.size_t,
	max_memory:       c.size_t,
}

STURY_HTML_POS_BEFORE    :: u32(0)
STURY_HTML_POS_AFTER     :: u32(1)
STURY_HTML_POS_PREPEND   :: u32(2)
STURY_HTML_POS_APPEND    :: u32(3)
STURY_HTML_POS_SET_INNER :: u32(4)
STURY_HTML_POS_REPLACE   :: u32(5)

C_Html_El_Fn :: #type proc "c" (ctx: rawptr, el: ^engine.Html_Rewriter_Element) -> bool
C_Html_Text_Fn :: #type proc "c" (ctx: rawptr, tc: ^engine.Html_Rewriter_Text) -> bool
C_Html_End_Tag_Fn :: #type proc "c" (ctx: rawptr, et: ^engine.Html_Rewriter_End_Tag) -> bool

@(private = "file")
C_Bridge :: struct($F: typeid) {
	fn:  F,
	ctx: rawptr,
}

C_Html_Rewriter :: struct {
	inner:   ^engine.Html_Rewriter,
	sink:    Emit_Bridge,
	bridges: [dynamic]rawptr,
}

@(private = "file")
err_from_rewriter :: proc(a: ^Arena, e: engine.Html_Rewriter_Error) -> Err {
	switch e.kind {
	case .None:
		return err_ok()
	case .Invalid_Arg:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, e.message, "invalid argument")}
	case .Syntax:
		return {code = .Syntax, at = e.at, message = arena_cstring(a, e.message, "invalid CSS selector")}
	case .Unsupported:
		return {code = .Unsupported, at = tape.NO_BYTE, message = arena_cstring(a, e.message, "unsupported streaming CSS selector")}
	case .Depth_Exceeded, .Buffer_Exceeded, .Memory_Exceeded:
		return {code = .Budget, at = e.at, message = arena_cstring(a, e.message, "rewriter budget exceeded")}
	case .Out_Of_Memory:
		return err_static(.No_Memory, "out of memory")
	case .Stopped:
		return err_static(.Stopped, "stopped by callback")
	case .Handler_Failed:
		return {code = .Query_Runtime, at = e.at, message = arena_cstring(a, e.message, "rewriter handler failed")}
	}
	return err_static(.Query_Runtime, "rewriter error")
}

@(private = "file")
c_rw_el_trampoline :: proc(ctx: rawptr, el: ^engine.Html_Rewriter_Element) -> bool {
	b := (^C_Bridge(C_Html_El_Fn))(ctx)
	return b.fn(b.ctx, el)
}

@(private = "file")
c_rw_text_trampoline :: proc(ctx: rawptr, tc: ^engine.Html_Rewriter_Text) -> bool {
	b := (^C_Bridge(C_Html_Text_Fn))(ctx)
	return b.fn(b.ctx, tc)
}

// Pass `runtime.default_allocator()` explicitly because the HTML rewriter invokes
// callbacks with its memory-tracked allocator in `context.allocator`.
@(private = "file")
c_rw_end_drop :: proc(ctx: rawptr) {
	free((^C_Bridge(C_Html_End_Tag_Fn))(ctx), runtime.default_allocator())
}

@(private = "file")
c_rw_end_trampoline :: proc(ctx: rawptr, et: ^engine.Html_Rewriter_End_Tag) -> bool {
	b := (^C_Bridge(C_Html_End_Tag_Fn))(ctx)
	fn, user_ctx := b.fn, b.ctx
	free(b, runtime.default_allocator())
	return fn(user_ctx, et)
}

@(private = "file")
set_bytes_out :: proc "contextless" (out: ^[^]u8, out_len: ^c.size_t, data: [^]u8, n: int) {
	if out != nil { out^ = data }
	if out_len != nil { out_len^ = c.size_t(n) }
}

@(private = "file")
rw_register_bridge :: proc(
	a: ^Arena,
	rw: ^C_Html_Rewriter,
	selector: [^]u8,
	selector_len: c.size_t,
	fn: $F,
	ctx: rawptr,
	reg: proc(^engine.Html_Rewriter, string, $T, rawptr) -> engine.Html_Rewriter_Error,
	tramp: T,
) -> Err {
	sel, ok := c_string(selector, selector_len)
	if !ok { return err_static(.Invalid_Arg, "invalid selector buffer or length") }
	if rerr := reserve(&rw.bridges, len(rw.bridges) + 1); rerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	alloc := runtime.default_allocator()
	b, aerr := new(C_Bridge(F), alloc)
	if aerr != nil || b == nil {
		return err_static(.No_Memory, "out of memory")
	}
	b^ = {fn = fn, ctx = ctx}
	if rerr := reg(rw.inner, sel, tramp, b); rerr.kind != .None {
		free(b, alloc)
		return err_from_rewriter(a, rerr)
	}
	_, _ = append(&rw.bridges, b)
	return err_ok()
}

@(private = "file")
rw_content_op :: proc "c" (
	handle: ^$H,
	null_msg: cstring,
	content: [^]u8,
	n: c.size_t,
	is_html: bool,
	op: proc(^H, string, bool) -> engine.Html_Rewriter_Error,
) -> Err {
	context = runtime.default_context()
	if handle == nil { return err_static(.Invalid_Arg, null_msg) }
	s, ok := c_string(content, n, allow_null = true)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, op(handle, s, is_html))
}

@(export)
stury_html_rewriter_new :: proc "c" (
	a: ^Arena,
	opts: ^C_Html_Rewriter_Opts,
	sink: Emit_Fn,
	sink_ctx: rawptr,
	out: ^^C_Html_Rewriter,
) -> Err {
	context = runtime.default_context()
	if out == nil {
		return err_static(.Invalid_Arg, "null output rewriter pointer")
	}
	out^ = nil
	if sink == nil {
		return err_static(.Invalid_Arg, "null rewriter sink callback")
	}
	ropts := engine.Html_Rewriter_Options{}
	if opts != nil {
		max_i := c.size_t(max(int))
		if opts.max_depth > max_i || opts.max_buffer_bytes > max_i || opts.max_memory > max_i {
			return err_static(.Invalid_Arg, "rewriter option exceeds maximum supported size")
		}
		ropts.max_depth = int(opts.max_depth)
		ropts.max_buffer_bytes = int(opts.max_buffer_bytes)
		ropts.max_memory = int(opts.max_memory)
	}
	alloc := runtime.default_allocator()
	rw, aerr := new(C_Html_Rewriter, alloc)
	if aerr != nil || rw == nil {
		return err_static(.No_Memory, "out of memory")
	}
	rw.sink = {fn = sink, ctx = sink_ctx}
	rw.bridges.allocator = alloc

	inner, rerr := engine.html_rewriter_new(c_emit_bridge, &rw.sink, ropts, alloc)
	if rerr.kind != .None {
		free(rw, alloc)
		return err_from_rewriter(a, rerr)
	}
	rw.inner = inner
	out^ = rw
	return err_ok()
}

@(export)
stury_html_rewriter_free :: proc "c" (rw: ^C_Html_Rewriter) {
	if rw == nil {
		return
	}
	context = runtime.default_context()
	alloc := runtime.default_allocator()
	engine.html_rewriter_free(rw.inner)
	for b in rw.bridges { free(b, alloc) }
	delete(rw.bridges)
	free(rw, alloc)
}

@(export)
stury_html_rewriter_on_element :: proc "c" (
	a: ^Arena,
	rw: ^C_Html_Rewriter,
	selector: [^]u8,
	selector_len: c.size_t,
	fn: C_Html_El_Fn,
	ctx: rawptr,
) -> Err {
	context = runtime.default_context()
	if rw == nil || fn == nil {
		return err_static(.Invalid_Arg, "null rewriter or element handler")
	}
	return rw_register_bridge(a, rw, selector, selector_len, fn, ctx, engine.html_rewriter_on_element, c_rw_el_trampoline)
}

@(export)
stury_html_rewriter_on_text :: proc "c" (
	a: ^Arena,
	rw: ^C_Html_Rewriter,
	selector: [^]u8,
	selector_len: c.size_t,
	fn: C_Html_Text_Fn,
	ctx: rawptr,
) -> Err {
	context = runtime.default_context()
	if rw == nil || fn == nil {
		return err_static(.Invalid_Arg, "null rewriter or text handler")
	}
	return rw_register_bridge(a, rw, selector, selector_len, fn, ctx, engine.html_rewriter_on_text, c_rw_text_trampoline)
}

@(export)
stury_html_rewriter_write :: proc "c" (
	a: ^Arena,
	rw: ^C_Html_Rewriter,
	chunk: [^]u8,
	n: c.size_t,
) -> Err {
	context = runtime.default_context()
	if rw == nil {
		return err_static(.Invalid_Arg, "null rewriter")
	}
	bytes, ok := c_bytes(chunk, n, allow_null = true)
	if !ok {
		return err_static(.Invalid_Arg, "invalid chunk buffer or length")
	}
	return err_from_rewriter(a, engine.html_rewriter_write(rw.inner, bytes))
}

@(export)
stury_html_rewriter_end :: proc "c" (
	a: ^Arena,
	rw: ^C_Html_Rewriter,
) -> Err {
	context = runtime.default_context()
	if rw == nil {
		return err_static(.Invalid_Arg, "null rewriter")
	}
	return err_from_rewriter(a, engine.html_rewriter_end(rw.inner))
}

// ---- Element handle C ABI

@(export)
stury_html_el_tag_name :: proc "c" (el: ^engine.Html_Rewriter_Element, out: ^[^]u8, out_len: ^c.size_t) {
	set_bytes_out(out, out_len, nil, 0)
	if el == nil { return }
	s := engine.html_element_tag_name(el)
	set_bytes_out(out, out_len, raw_data(s), len(s))
}

@(export)
stury_html_el_set_tag_name :: proc "c" (el: ^engine.Html_Rewriter_Element, name: [^]u8, n: c.size_t) -> Err {
	context = runtime.default_context()
	if el == nil { return err_static(.Invalid_Arg, "null element") }
	s, ok := c_string(name, n)
	if !ok { return err_static(.Invalid_Arg, "invalid tag name") }
	return err_from_rewriter(nil, engine.html_element_set_tag_name(el, s))
}

@(export)
stury_html_el_get_attr :: proc "c" (el: ^engine.Html_Rewriter_Element, name: [^]u8, name_len: c.size_t, val: ^[^]u8, val_len: ^c.size_t) -> bool {
	set_bytes_out(val, val_len, nil, 0)
	if el == nil { return false }
	ns, ok := c_string(name, name_len)
	if !ok { return false }
	v, found := engine.html_element_get_attr(el, ns)
	if !found { return false }
	set_bytes_out(val, val_len, raw_data(v), len(v))
	return true
}

@(export)
stury_html_el_set_attr :: proc "c" (el: ^engine.Html_Rewriter_Element, name: [^]u8, name_len: c.size_t, val: [^]u8, val_len: c.size_t) -> Err {
	context = runtime.default_context()
	if el == nil { return err_static(.Invalid_Arg, "null element") }
	ns, nok := c_string(name, name_len)
	vs, vok := c_string(val, val_len, allow_null = true)
	if !nok || !vok { return err_static(.Invalid_Arg, "invalid attribute name or value") }
	return err_from_rewriter(nil, engine.html_element_set_attr(el, ns, vs))
}

@(export)
stury_html_el_remove_attr :: proc "c" (el: ^engine.Html_Rewriter_Element, name: [^]u8, name_len: c.size_t) -> Err {
	context = runtime.default_context()
	if el == nil { return err_static(.Invalid_Arg, "null element") }
	ns, nok := c_string(name, name_len)
	if !nok { return err_static(.Invalid_Arg, "invalid attribute name") }
	return err_from_rewriter(nil, engine.html_element_remove_attr(el, ns))
}

@(export)
stury_html_el_insert :: proc "c" (el: ^engine.Html_Rewriter_Element, pos: u32, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	switch pos {
	case STURY_HTML_POS_BEFORE:    return rw_content_op(el, "null element", content, n, is_html, engine.html_element_before)
	case STURY_HTML_POS_AFTER:     return rw_content_op(el, "null element", content, n, is_html, engine.html_element_after)
	case STURY_HTML_POS_PREPEND:   return rw_content_op(el, "null element", content, n, is_html, engine.html_element_prepend)
	case STURY_HTML_POS_APPEND:    return rw_content_op(el, "null element", content, n, is_html, engine.html_element_append)
	case STURY_HTML_POS_SET_INNER: return rw_content_op(el, "null element", content, n, is_html, engine.html_element_set_inner)
	case STURY_HTML_POS_REPLACE:   return rw_content_op(el, "null element", content, n, is_html, engine.html_element_replace)
	}
	return err_static(.Invalid_Arg, "invalid HTML insert position")
}

@(export)
stury_html_el_remove :: proc "c" (el: ^engine.Html_Rewriter_Element) {
	engine.html_element_remove(el)
}

@(export)
stury_html_el_remove_and_keep_content :: proc "c" (el: ^engine.Html_Rewriter_Element) {
	engine.html_element_remove_and_keep_content(el)
}

@(export)
stury_html_el_on_end_tag :: proc "c" (el: ^engine.Html_Rewriter_Element, fn: C_Html_End_Tag_Fn, ctx: rawptr) -> Err {
	context = runtime.default_context()
	if el == nil || fn == nil {
		return err_static(.Invalid_Arg, "null element or end-tag handler")
	}
	alloc := runtime.default_allocator()
	b, aerr := new(C_Bridge(C_Html_End_Tag_Fn), alloc)
	if aerr != nil || b == nil {
		return err_static(.No_Memory, "out of memory")
	}
	b^ = {fn = fn, ctx = ctx}
	if rerr := engine.html_element_on_end_tag(el, c_rw_end_trampoline, b, c_rw_end_drop); rerr.kind != .None {
		free(b, alloc)
		return err_from_rewriter(nil, rerr)
	}
	return err_ok()
}

// ---- Text chunk handle C ABI

@(export)
stury_html_text_bytes :: proc "c" (tc: ^engine.Html_Rewriter_Text, out: ^[^]u8, out_len: ^c.size_t) {
	set_bytes_out(out, out_len, nil, 0)
	if tc == nil { return }
	b := engine.html_text_bytes(tc)
	set_bytes_out(out, out_len, raw_data(b), len(b))
}

@(export)
stury_html_text_is_last :: proc "c" (tc: ^engine.Html_Rewriter_Text) -> bool {
	return engine.html_text_is_last(tc)
}

@(export)
stury_html_text_insert :: proc "c" (tc: ^engine.Html_Rewriter_Text, pos: u32, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	switch pos {
	case STURY_HTML_POS_BEFORE:  return rw_content_op(tc, "null text chunk", content, n, is_html, engine.html_text_before)
	case STURY_HTML_POS_AFTER:   return rw_content_op(tc, "null text chunk", content, n, is_html, engine.html_text_after)
	case STURY_HTML_POS_REPLACE: return rw_content_op(tc, "null text chunk", content, n, is_html, engine.html_text_replace)
	}
	return err_static(.Invalid_Arg, "invalid HTML insert position")
}

@(export)
stury_html_text_remove :: proc "c" (tc: ^engine.Html_Rewriter_Text) {
	engine.html_text_remove(tc)
}

// ---- End-tag handle C ABI

@(export)
stury_html_end_tag_name :: proc "c" (et: ^engine.Html_Rewriter_End_Tag, out: ^[^]u8, out_len: ^c.size_t) {
	set_bytes_out(out, out_len, nil, 0)
	if et == nil { return }
	s := engine.html_end_tag_name(et)
	set_bytes_out(out, out_len, raw_data(s), len(s))
}

@(export)
stury_html_end_tag_insert :: proc "c" (et: ^engine.Html_Rewriter_End_Tag, pos: u32, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	switch pos {
	case STURY_HTML_POS_BEFORE: return rw_content_op(et, "null end tag", content, n, is_html, engine.html_end_tag_before)
	case STURY_HTML_POS_AFTER:  return rw_content_op(et, "null end tag", content, n, is_html, engine.html_end_tag_after)
	}
	return err_static(.Invalid_Arg, "invalid HTML insert position")
}

@(export)
stury_html_end_tag_remove :: proc "c" (et: ^engine.Html_Rewriter_End_Tag) {
	engine.html_end_tag_remove(et)
}
