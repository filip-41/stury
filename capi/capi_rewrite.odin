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
#assert(size_of(C_Html_Rewriter_Opts) == 3 * size_of(c.size_t))

C_Html_El_Fn :: #type proc "c" (ctx: rawptr, el: ^C_Html_El) -> bool
C_Html_Text_Fn :: #type proc "c" (ctx: rawptr, tc: ^engine.Html_Rewriter_Text) -> bool
C_Html_End_Tag_Fn :: #type proc "c" (ctx: rawptr, et: ^engine.Html_Rewriter_End_Tag) -> bool

@(private = "file")
C_El_Bridge :: struct {
	rw:  ^C_Html_Rewriter,
	fn:  C_Html_El_Fn,
	ctx: rawptr,
}

@(private = "file")
C_Text_Bridge :: struct {
	fn:  C_Html_Text_Fn,
	ctx: rawptr,
}

@(private = "file")
C_End_Bridge :: struct {
	rw:   ^C_Html_Rewriter,
	prev: ^C_End_Bridge,
	next: ^C_End_Bridge,
	fn:   C_Html_End_Tag_Fn,
	ctx:  rawptr,
}

// Element wrapper passed to C callbacks so `stury_html_el_on_end_tag` can attach bridged C end-tag handlers
// whose memory is tracked and freed by `C_Html_Rewriter`.
C_Html_El :: struct {
	rw: ^C_Html_Rewriter,
	el: ^engine.Html_Rewriter_Element,
}

C_Html_Rewriter :: struct {
	inner:        ^engine.Html_Rewriter,
	sink:         Emit_Fn,
	sink_ctx:     rawptr,
	el_bridges:   [dynamic]^C_El_Bridge,
	text_bridges: [dynamic]^C_Text_Bridge,
	end_head:     ^C_End_Bridge, // intrusive list of active end-tag bridges (unlinked on fire or free)
	alloc:        runtime.Allocator,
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
c_rw_sink :: proc(ctx: rawptr, bytes: []u8) -> bool {
	rw := (^C_Html_Rewriter)(ctx)
	if rw == nil || rw.sink == nil {
		return true
	}
	return rw.sink(rw.sink_ctx, raw_data(bytes), c.size_t(len(bytes)))
}

@(private = "file")
c_rw_el_trampoline :: proc(ctx: rawptr, el: ^engine.Html_Rewriter_Element) -> bool {
	b := (^C_El_Bridge)(ctx)
	wrap := C_Html_El{rw = b.rw, el = el}
	return b.fn(b.ctx, &wrap)
}

@(private = "file")
c_rw_text_trampoline :: proc(ctx: rawptr, tc: ^engine.Html_Rewriter_Text) -> bool {
	b := (^C_Text_Bridge)(ctx)
	return b.fn(b.ctx, tc)
}

@(private = "file")
c_rw_end_unlink :: proc "contextless" (b: ^C_End_Bridge) {
	rw := b.rw
	if b.prev != nil {
		b.prev.next = b.next
	} else if rw != nil && rw.end_head == b {
		rw.end_head = b.next
	}
	if b.next != nil {
		b.next.prev = b.prev
	}
	b.prev = nil
	b.next = nil
}

@(private = "file")
c_rw_end_drop :: proc(ctx: rawptr) {
	b := (^C_End_Bridge)(ctx)
	rw := b.rw
	c_rw_end_unlink(b)
	free(b, rw.alloc)
}

@(private = "file")
c_rw_end_trampoline :: proc(ctx: rawptr, et: ^engine.Html_Rewriter_End_Tag) -> bool {
	b := (^C_End_Bridge)(ctx)
	rw := b.rw
	fn := b.fn
	user_ctx := b.ctx
	c_rw_end_unlink(b)
	free(b, rw.alloc)
	return fn(user_ctx, et)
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
	rw.sink = sink
	rw.sink_ctx = sink_ctx
	rw.alloc = alloc
	rw.el_bridges.allocator = alloc
	rw.text_bridges.allocator = alloc

	inner, rerr := engine.html_rewriter_new(c_rw_sink, rw, ropts, alloc)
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
	alloc := rw.alloc
	engine.html_rewriter_free(rw.inner)
	for b in rw.el_bridges { free(b, alloc) }
	delete(rw.el_bridges)
	for b in rw.text_bridges { free(b, alloc) }
	delete(rw.text_bridges)
	for b := rw.end_head; b != nil; {
		next := b.next
		free(b, alloc)
		b = next
	}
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
	sel, ok := c_string(selector, selector_len)
	if !ok {
		return err_static(.Invalid_Arg, "invalid selector buffer or length")
	}
	if rerr := reserve(&rw.el_bridges, len(rw.el_bridges) + 1); rerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	b, aerr := new(C_El_Bridge, rw.alloc)
	if aerr != nil || b == nil {
		return err_static(.No_Memory, "out of memory")
	}
	b^ = {rw = rw, fn = fn, ctx = ctx}
	rerr := engine.html_rewriter_on_element(rw.inner, sel, c_rw_el_trampoline, b)
	if rerr.kind != .None {
		free(b, rw.alloc)
		return err_from_rewriter(a, rerr)
	}
	_, _ = append(&rw.el_bridges, b)
	return err_ok()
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
	sel, ok := c_string(selector, selector_len)
	if !ok {
		return err_static(.Invalid_Arg, "invalid selector buffer or length")
	}
	if rerr := reserve(&rw.text_bridges, len(rw.text_bridges) + 1); rerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	b, aerr := new(C_Text_Bridge, rw.alloc)
	if aerr != nil || b == nil {
		return err_static(.No_Memory, "out of memory")
	}
	b^ = {fn = fn, ctx = ctx}
	rerr := engine.html_rewriter_on_text(rw.inner, sel, c_rw_text_trampoline, b)
	if rerr.kind != .None {
		free(b, rw.alloc)
		return err_from_rewriter(a, rerr)
	}
	_, _ = append(&rw.text_bridges, b)
	return err_ok()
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
	bytes, ok := c_bytes(chunk, n)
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
stury_html_el_tag_name :: proc "c" (el: ^C_Html_El, out: ^[^]u8, out_len: ^c.size_t) {
	if out != nil { out^ = nil }
	if out_len != nil { out_len^ = 0 }
	if el == nil || el.el == nil { return }
	s := engine.html_element_tag_name(el.el)
	if out != nil { out^ = raw_data(s) }
	if out_len != nil { out_len^ = c.size_t(len(s)) }
}

@(export)
stury_html_el_set_tag_name :: proc "c" (el: ^C_Html_El, name: [^]u8, n: c.size_t) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil { return err_static(.Invalid_Arg, "null element") }
	s, ok := c_string(name, n)
	if !ok { return err_static(.Invalid_Arg, "invalid tag name") }
	return err_from_rewriter(nil, engine.html_element_set_tag_name(el.el, s))
}

@(export)
stury_html_el_has_attr :: proc "c" (el: ^C_Html_El, name: [^]u8, n: c.size_t) -> bool {
	if el == nil || el.el == nil { return false }
	s, ok := c_string(name, n)
	if !ok { return false }
	return engine.html_element_has_attr(el.el, s)
}

@(export)
stury_html_el_get_attr :: proc "c" (el: ^C_Html_El, name: [^]u8, name_len: c.size_t, val: ^[^]u8, val_len: ^c.size_t) -> bool {
	if val != nil { val^ = nil }
	if val_len != nil { val_len^ = 0 }
	if el == nil || el.el == nil { return false }
	ns, ok := c_string(name, name_len)
	if !ok { return false }
	v, found := engine.html_element_get_attr(el.el, ns)
	if !found { return false }
	if val != nil { val^ = raw_data(v) }
	if val_len != nil { val_len^ = c.size_t(len(v)) }
	return true
}

@(export)
stury_html_el_set_attr :: proc "c" (el: ^C_Html_El, name: [^]u8, name_len: c.size_t, val: [^]u8, val_len: c.size_t) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil { return err_static(.Invalid_Arg, "null element") }
	ns, nok := c_string(name, name_len)
	vs, vok := c_string(val, val_len)
	if !nok || !vok { return err_static(.Invalid_Arg, "invalid attribute name or value") }
	return err_from_rewriter(nil, engine.html_element_set_attr(el.el, ns, vs))
}

@(export)
stury_html_el_remove_attr :: proc "c" (el: ^C_Html_El, name: [^]u8, name_len: c.size_t) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil { return err_static(.Invalid_Arg, "null element") }
	ns, nok := c_string(name, name_len)
	if !nok { return err_static(.Invalid_Arg, "invalid attribute name") }
	return err_from_rewriter(nil, engine.html_element_remove_attr(el.el, ns))
}

@(export)
stury_html_el_before :: proc "c" (el: ^C_Html_El, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil { return err_static(.Invalid_Arg, "null element") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_element_before(el.el, s, is_html))
}

@(export)
stury_html_el_after :: proc "c" (el: ^C_Html_El, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil { return err_static(.Invalid_Arg, "null element") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_element_after(el.el, s, is_html))
}

@(export)
stury_html_el_prepend :: proc "c" (el: ^C_Html_El, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil { return err_static(.Invalid_Arg, "null element") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_element_prepend(el.el, s, is_html))
}

@(export)
stury_html_el_append :: proc "c" (el: ^C_Html_El, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil { return err_static(.Invalid_Arg, "null element") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_element_append(el.el, s, is_html))
}

@(export)
stury_html_el_set_inner :: proc "c" (el: ^C_Html_El, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil { return err_static(.Invalid_Arg, "null element") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_element_set_inner(el.el, s, is_html))
}

@(export)
stury_html_el_replace :: proc "c" (el: ^C_Html_El, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil { return err_static(.Invalid_Arg, "null element") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_element_replace(el.el, s, is_html))
}

@(export)
stury_html_el_remove :: proc "c" (el: ^C_Html_El) {
	if el == nil || el.el == nil { return }
	engine.html_element_remove(el.el)
}

@(export)
stury_html_el_remove_and_keep_content :: proc "c" (el: ^C_Html_El) {
	if el == nil || el.el == nil { return }
	engine.html_element_remove_and_keep_content(el.el)
}

@(export)
stury_html_el_on_end_tag :: proc "c" (el: ^C_Html_El, fn: C_Html_End_Tag_Fn, ctx: rawptr) -> Err {
	context = runtime.default_context()
	if el == nil || el.el == nil || el.rw == nil || fn == nil {
		return err_static(.Invalid_Arg, "null element or end-tag handler")
	}
	rw := el.rw
	b, aerr := new(C_End_Bridge, rw.alloc)
	if aerr != nil || b == nil {
		return err_static(.No_Memory, "out of memory")
	}
	b^ = {rw = rw, fn = fn, ctx = ctx}
	b.next = rw.end_head
	if rw.end_head != nil {
		rw.end_head.prev = b
	}
	rw.end_head = b
	rerr := engine.html_element_on_end_tag(el.el, c_rw_end_trampoline, b, c_rw_end_drop)
	if rerr.kind != .None {
		c_rw_end_unlink(b)
		free(b, rw.alloc)
		return err_from_rewriter(nil, rerr)
	}
	return err_ok()
}

// ---- Text chunk handle C ABI

@(export)
stury_html_text_bytes :: proc "c" (tc: ^engine.Html_Rewriter_Text, out: ^[^]u8, out_len: ^c.size_t) {
	if out != nil { out^ = nil }
	if out_len != nil { out_len^ = 0 }
	if tc == nil { return }
	b := engine.html_text_bytes(tc)
	if out != nil { out^ = raw_data(b) }
	if out_len != nil { out_len^ = c.size_t(len(b)) }
}

@(export)
stury_html_text_is_last :: proc "c" (tc: ^engine.Html_Rewriter_Text) -> bool {
	return engine.html_text_is_last(tc)
}

@(export)
stury_html_text_before :: proc "c" (tc: ^engine.Html_Rewriter_Text, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if tc == nil { return err_static(.Invalid_Arg, "null text chunk") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_text_before(tc, s, is_html))
}

@(export)
stury_html_text_after :: proc "c" (tc: ^engine.Html_Rewriter_Text, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if tc == nil { return err_static(.Invalid_Arg, "null text chunk") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_text_after(tc, s, is_html))
}

@(export)
stury_html_text_replace :: proc "c" (tc: ^engine.Html_Rewriter_Text, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if tc == nil { return err_static(.Invalid_Arg, "null text chunk") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_text_replace(tc, s, is_html))
}

@(export)
stury_html_text_remove :: proc "c" (tc: ^engine.Html_Rewriter_Text) {
	engine.html_text_remove(tc)
}

// ---- End-tag handle C ABI

@(export)
stury_html_end_tag_name :: proc "c" (et: ^engine.Html_Rewriter_End_Tag, out: ^[^]u8, out_len: ^c.size_t) {
	if out != nil { out^ = nil }
	if out_len != nil { out_len^ = 0 }
	if et == nil { return }
	s := engine.html_end_tag_name(et)
	if out != nil { out^ = raw_data(s) }
	if out_len != nil { out_len^ = c.size_t(len(s)) }
}

@(export)
stury_html_end_tag_before :: proc "c" (et: ^engine.Html_Rewriter_End_Tag, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if et == nil { return err_static(.Invalid_Arg, "null end tag") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_end_tag_before(et, s, is_html))
}

@(export)
stury_html_end_tag_after :: proc "c" (et: ^engine.Html_Rewriter_End_Tag, content: [^]u8, n: c.size_t, is_html: bool) -> Err {
	context = runtime.default_context()
	if et == nil { return err_static(.Invalid_Arg, "null end tag") }
	s, ok := c_string(content, n)
	if !ok { return err_static(.Invalid_Arg, "invalid content") }
	return err_from_rewriter(nil, engine.html_end_tag_after(et, s, is_html))
}

@(export)
stury_html_end_tag_remove :: proc "c" (et: ^engine.Html_Rewriter_End_Tag) {
	engine.html_end_tag_remove(et)
}
