package html

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/css"

// Streaming `lol_html`-style HTML rewriter over WHATWG §13.2.5 tokenization and the single-pass CSS subset.
// Untouched tokens pass through verbatim with zero re-serialization; mutated elements and text chunks stream
// through bounded `carry`, `stack`, and tracked memory without panicking.

DEFAULT_REWRITER_MAX_DEPTH        :: 512
DEFAULT_REWRITER_MAX_BUFFER_BYTES :: 1024 * 1024      // 1 MiB
DEFAULT_REWRITER_MAX_MEMORY       :: 32 * 1024 * 1024 // 32 MiB

Rewriter_Error_Kind :: enum u8 {
	None,
	Invalid_Arg,
	Syntax,
	Unsupported,      // lookahead CSS pseudo-class (`:has`, `:last-*`, `:nth-last-*`, `:only-*`, `:empty`)
	Depth_Exceeded,   // element nesting exceeded `max_depth`
	Buffer_Exceeded,  // unclosed token / carry exceeded `max_buffer_bytes`
	Memory_Exceeded,  // tracked allocations exceeded `max_memory`
	Out_Of_Memory,
	Stopped,          // output sink returned false
	Handler_Failed,   // element/text/end-tag callback returned false
}

Rewriter_Error :: struct {
	kind:    Rewriter_Error_Kind,
	at:      u64,
	message: string,
}

Rewriter_Sink_Proc :: #type proc(ctx: rawptr, bytes: []u8) -> bool
Rewriter_Element_Proc :: #type proc(ctx: rawptr, el: ^Rewriter_Element) -> bool
Rewriter_Text_Proc :: #type proc(ctx: rawptr, tc: ^Rewriter_Text) -> bool
Rewriter_End_Tag_Proc :: #type proc(ctx: rawptr, et: ^Rewriter_End_Tag) -> bool
Rewriter_End_Tag_Drop_Proc :: #type proc(ctx: rawptr)

Rewriter_Options :: struct {
	max_depth:        int, // 0 => DEFAULT_REWRITER_MAX_DEPTH (512)
	max_buffer_bytes: int, // 0 => DEFAULT_REWRITER_MAX_BUFFER_BYTES (1 MiB)
	max_memory:       int, // 0 => DEFAULT_REWRITER_MAX_MEMORY (32 MiB)
}

@(private)
Rw_Insert :: struct {
	text:    string, // owned by `r.alloc`
	is_html: bool,
}

@(private)
Rw_Attr :: struct {
	name:  string, // owned by `r.alloc`
	value: string, // owned by `r.alloc`
}

@(private)
Rw_End_Handler :: struct {
	fn:   Rewriter_End_Tag_Proc,
	ctx:  rawptr,
	drop: Rewriter_End_Tag_Drop_Proc,
}

@(private)
Rw_Element_Handler :: struct {
	sel: css.Selector,
	fn:  Rewriter_Element_Proc,
	ctx: rawptr,
}

@(private)
Rw_Text_Handler :: struct {
	sel: css.Selector,
	fn:  Rewriter_Text_Proc,
	ctx: rawptr,
}

@(private)
Rw_Frame_Flag :: enum u8 {
	Suppress_Inner,   // `set_inner`, `replace`, or `remove`
	Suppress_End_Tag, // `replace`, `remove`, or `remove_and_keep_content`
	Suppress_Append,  // `replace` or `remove` (NOT `remove_and_keep_content`)
	In_Text_Run,
}

@(private)
Rw_Elem_Flag :: enum u8 {
	Self_Closing,
	Void_Elem,
	Dirty_Tag,
	Tag_Renamed,
	Has_Inner,
	Has_Replace,
	Removed,
	Remove_Keep,
}

@(private)
Rw_Frame :: struct {
	tag:                  string, // original lowercased tag name (owned)
	new_tag:              string, // non-empty when renamed via `set_tag_name` (owned)
	attrs:                []css.Stream_Attr, // owned name+value strings for ancestor/sibling CSS matching
	index:                u32,    // 1-based child index in parent
	of_type:              u32,    // 1-based same-tag child index in parent
	child_count:          u32,    // number of direct child elements seen so far
	child_type_counts:    map[string]u32,
	prev_siblings:        [dynamic]css.Stream_Sibling,
	active_text_handlers: [dynamic]int, // indices into `r.text_handlers` matched on this element
	append_list:          [dynamic]Rw_Insert,
	after_list:           [dynamic]Rw_Insert,
	end_handlers:         [dynamic]Rw_End_Handler,
	flags:                bit_set[Rw_Frame_Flag; u8],
}

@(private)
Rw_Mem_Tracker :: struct {
	parent:    runtime.Allocator,
	used:      int,
	limit:     int,
	limit_hit: bool,
}

@(private = "file")
rw_mem_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, runtime.Allocator_Error) {
	tr := (^Rw_Mem_Tracker)(allocator_data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if tr.limit > 0 && size > 0 && size > tr.limit - tr.used {
			tr.limit_hit = true
			return nil, .Out_Of_Memory
		}
		mem, err := tr.parent.procedure(tr.parent.data, mode, size, alignment, old_memory, old_size, location)
		if err == nil {
			tr.used += len(mem)
		}
		return mem, err
	case .Resize, .Resize_Non_Zeroed:
		delta := size - old_size
		if tr.limit > 0 && delta > 0 && delta > tr.limit - tr.used {
			tr.limit_hit = true
			return nil, .Out_Of_Memory
		}
		mem, err := tr.parent.procedure(tr.parent.data, mode, size, alignment, old_memory, old_size, location)
		if err == nil {
			tr.used += len(mem) - old_size
			if tr.used < 0 { tr.used = 0 }
		}
		return mem, err
	case .Free:
		mem, err := tr.parent.procedure(tr.parent.data, mode, size, alignment, old_memory, old_size, location)
		tr.used -= old_size
		if tr.used < 0 { tr.used = 0 }
		return mem, err
	case .Free_All:
		tr.used = 0
		return tr.parent.procedure(tr.parent.data, mode, size, alignment, old_memory, old_size, location)
	case .Query_Features, .Query_Info:
		return tr.parent.procedure(tr.parent.data, mode, size, alignment, old_memory, old_size, location)
	}
	return nil, nil
}

// Streaming HTML rewriter. Created via `rewriter_new` and freed via `rewriter_free`.
Rewriter :: struct {
	parent_alloc:      runtime.Allocator,
	mem:               Rw_Mem_Tracker,
	alloc:             runtime.Allocator,
	sink:              Rewriter_Sink_Proc,
	sink_ctx:          rawptr,
	max_depth:         int,
	max_buffer_bytes:  int,
	elem_handlers:     [dynamic]Rw_Element_Handler,
	text_handlers:     [dynamic]Rw_Text_Handler,
	need_siblings:     bool,
	started:           bool,
	ended:             bool,
	carry:             [dynamic]u8,
	stream:            Stream_Pause,
	stack:             [dynamic]Rw_Frame,
	root_child_count:  u32,
	root_type_counts:  map[string]u32,
	root_siblings:     [dynamic]css.Stream_Sibling,
	suppress_depth:    int, // > 0 when inside `set_inner`/`replace`/`remove`
	active_src:        []u8,
	err:               Rewriter_Error,
	ctx_cache:         runtime.Context,
	scratch_mstack:    [dynamic]css.Stream_Element,
	scratch_attrs:     [dynamic]css.Stream_Attr,
	scratch_elem_hits: [dynamic]int,
	scratch_text_hits: [dynamic]int,
	scratch_decode:    [dynamic]u8,
	scratch_emit:      [dynamic]u8,
}

// Mutable element handle passed to `Rewriter_Element_Proc` callbacks.
Rewriter_Element :: struct {
	r:            ^Rewriter,
	tag:          string, // current tag name (owned by `r.alloc`)
	attrs:        [dynamic]Rw_Attr,
	before_list:  [dynamic]Rw_Insert,
	after_list:   [dynamic]Rw_Insert,
	prepend_list: [dynamic]Rw_Insert,
	append_list:  [dynamic]Rw_Insert,
	end_handlers: [dynamic]Rw_End_Handler,
	inner_val:    Rw_Insert,
	replace_val:  Rw_Insert,
	flags:        bit_set[Rw_Elem_Flag; u8],
}

// Mutable text chunk handle passed to `Rewriter_Text_Proc` callbacks.
Rewriter_Text :: struct {
	r:           ^Rewriter,
	raw:         []u8, // borrowed for callback duration
	last:        bool,
	before_list: [dynamic]Rw_Insert,
	after_list:  [dynamic]Rw_Insert,
	has_replace: bool,
	replace_val: Rw_Insert,
	removed:     bool,
}

// Mutable end-tag handle passed to `Rewriter_End_Tag_Proc` callbacks.
Rewriter_End_Tag :: struct {
	r:           ^Rewriter,
	tag:         string,
	before_list: [dynamic]Rw_Insert,
	after_list:  [dynamic]Rw_Insert,
	removed:     bool,
}

@(require_results)
rewriter_new :: proc(
	sink: Rewriter_Sink_Proc,
	sink_ctx: rawptr = nil,
	opts := Rewriter_Options{},
	allocator := context.allocator,
) -> (
	r: ^Rewriter,
	err: Rewriter_Error,
) {
	if sink == nil {
		return nil, {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil rewriter output sink"}
	}
	if opts.max_depth < 0 || opts.max_buffer_bytes < 0 || opts.max_memory < 0 {
		return nil, {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "negative rewriter option"}
	}
	box, aerr := new(Rewriter, allocator)
	if aerr != nil || box == nil {
		return nil, {kind = .Out_Of_Memory, at = tape.NO_BYTE, message = "out of memory"}
	}
	box.parent_alloc = allocator
	box.mem = {
		parent = allocator,
		limit  = opts.max_memory if opts.max_memory > 0 else DEFAULT_REWRITER_MAX_MEMORY,
	}
	box.alloc = runtime.Allocator{procedure = rw_mem_proc, data = &box.mem}
	box.sink = sink
	box.sink_ctx = sink_ctx
	box.max_depth = opts.max_depth if opts.max_depth > 0 else DEFAULT_REWRITER_MAX_DEPTH
	box.max_buffer_bytes = opts.max_buffer_bytes if opts.max_buffer_bytes > 0 else DEFAULT_REWRITER_MAX_BUFFER_BYTES
	box.elem_handlers.allocator = box.alloc
	box.text_handlers.allocator = box.alloc
	box.carry.allocator = box.alloc
	box.stack.allocator = box.alloc
	box.root_type_counts = make(map[string]u32, box.alloc)
	box.root_siblings.allocator = box.alloc
	box.scratch_mstack.allocator = box.alloc
	box.scratch_attrs.allocator = box.alloc
	box.scratch_elem_hits.allocator = box.alloc
	box.scratch_text_hits.allocator = box.alloc
	box.scratch_decode.allocator = box.alloc
	box.scratch_emit.allocator = box.alloc
	return box, {}
}

rewriter_free :: proc(r: ^Rewriter) {
	if r == nil {
		return
	}
	for &h in r.elem_handlers {
		css.destroy(&h.sel)
	}
	delete(r.elem_handlers)
	for &h in r.text_handlers {
		css.destroy(&h.sel)
	}
	delete(r.text_handlers)
	for &f in r.stack {
		rw_frame_destroy(r, &f)
	}
	delete(r.stack)
	for k in r.root_type_counts {
		delete(k, r.alloc)
	}
	delete(r.root_type_counts)
	for &sb in r.root_siblings {
		rw_sibling_destroy(r, &sb)
	}
	delete(r.root_siblings)
	delete(r.carry)
	delete(r.scratch_mstack)
	delete(r.scratch_attrs)
	delete(r.scratch_elem_hits)
	delete(r.scratch_text_hits)
	delete(r.scratch_decode)
	delete(r.scratch_emit)
	free(r, r.parent_alloc)
}

@(require_results)
rewriter_on_element :: proc(
	r: ^Rewriter,
	selector: string,
	fn: Rewriter_Element_Proc,
	ctx: rawptr = nil,
) -> Rewriter_Error {
	if r == nil || fn == nil {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "invalid rewriter or element handler"}
	}
	if r.started {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "cannot register handlers after write() has started"}
	}
	sel, serr := rw_compile_stream_selector(r, selector)
	if serr.kind != .None {
		return serr
	}
	if css.uses_sibling_combinator(&sel) {
		r.need_siblings = true
	}
	if _, aerr := append(&r.elem_handlers, Rw_Element_Handler{sel = sel, fn = fn, ctx = ctx}); aerr != nil {
		css.destroy(&sel)
		return rw_oom_err(r)
	}
	return {}
}

@(require_results)
rewriter_on_text :: proc(
	r: ^Rewriter,
	selector: string,
	fn: Rewriter_Text_Proc,
	ctx: rawptr = nil,
) -> Rewriter_Error {
	if r == nil || fn == nil {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "invalid rewriter or text handler"}
	}
	if r.started {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "cannot register handlers after write() has started"}
	}
	sel, serr := rw_compile_stream_selector(r, selector)
	if serr.kind != .None {
		return serr
	}
	if css.uses_sibling_combinator(&sel) {
		r.need_siblings = true
	}
	if _, aerr := append(&r.text_handlers, Rw_Text_Handler{sel = sel, fn = fn, ctx = ctx}); aerr != nil {
		css.destroy(&sel)
		return rw_oom_err(r)
	}
	return {}
}

// Feeds a chunk of HTML bytes into `r`, emitting rewritten bytes through `r.sink`.
@(require_results)
rewriter_write :: proc(r: ^Rewriter, chunk: []u8) -> Rewriter_Error {
	if r == nil {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil rewriter"}
	}
	if r.ended {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "cannot write after rewriter_end()"}
	}
	if r.err.kind != .None {
		return r.err
	}
	r.started = true
	if len(chunk) == 0 {
		return {}
	}
	return rw_process_chunk(r, chunk, false)
}

// Flushes any buffered bytes and finalizes all open handlers.
@(require_results)
rewriter_end :: proc(r: ^Rewriter) -> Rewriter_Error {
	if r == nil {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil rewriter"}
	}
	if r.ended {
		return r.err
	}
	r.started = true
	r.ended = true
	if r.err.kind != .None {
		return r.err
	}
	return rw_process_chunk(r, nil, true)
}

// ---- Element mutation API

@(private = "file")
rw_valid_tag_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	c0 := name[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z')) {
		return false
	}
	for i in 1 ..< len(name) {
		c := name[i]
		if c <= 0x20 || c == 0x7F || c == '/' || c == '>' || c == '=' || c == '"' || c == '\'' || c == '<' {
			return false
		}
	}
	return true
}

@(private = "file")
rw_valid_attr_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	for i in 0 ..< len(name) {
		c := name[i]
		if c <= 0x20 || c == 0x7F || c == '"' || c == '\'' || c == '>' || c == '/' || c == '=' || c == '<' {
			return false
		}
	}
	return true
}

element_tag_name :: proc "contextless" (el: ^Rewriter_Element) -> string {
	return el.tag if el != nil else ""
}

@(require_results)
element_set_tag_name :: proc(el: ^Rewriter_Element, name: string) -> Rewriter_Error {
	if el == nil || el.r == nil || !rw_valid_tag_name(name) {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "invalid element or tag name"}
	}
	cl, err := strings.clone(name, el.r.alloc)
	if err != nil {
		return rw_oom_err(el.r)
	}
	delete(el.tag, el.r.alloc)
	el.tag = cl
	el.flags += {.Dirty_Tag, .Tag_Renamed}
	return {}
}

element_has_attr :: proc "contextless" (el: ^Rewriter_Element, name: string) -> bool {
	if el == nil { return false }
	for a in el.attrs {
		if spell.ascii_eq_fold(a.name, name) {
			return true
		}
	}
	return false
}

element_get_attr :: proc "contextless" (el: ^Rewriter_Element, name: string) -> (val: string, ok: bool) {
	if el == nil { return "", false }
	for a in el.attrs {
		if spell.ascii_eq_fold(a.name, name) {
			return a.value, true
		}
	}
	return "", false
}

@(require_results)
element_set_attr :: proc(el: ^Rewriter_Element, name, value: string) -> Rewriter_Error {
	if el == nil || el.r == nil || !rw_valid_attr_name(name) {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "invalid element or attribute name"}
	}
	for &a in el.attrs {
		if spell.ascii_eq_fold(a.name, name) {
			vc, verr := strings.clone(value, el.r.alloc)
			if verr != nil { return rw_oom_err(el.r) }
			delete(a.value, el.r.alloc)
			a.value = vc
			el.flags += {.Dirty_Tag}
			return {}
		}
	}
	nc, nerr := strings.clone(name, el.r.alloc)
	if nerr != nil { return rw_oom_err(el.r) }
	vc, verr := strings.clone(value, el.r.alloc)
	if verr != nil {
		delete(nc, el.r.alloc)
		return rw_oom_err(el.r)
	}
	if _, aerr := append(&el.attrs, Rw_Attr{name = nc, value = vc}); aerr != nil {
		delete(nc, el.r.alloc)
		delete(vc, el.r.alloc)
		return rw_oom_err(el.r)
	}
	el.flags += {.Dirty_Tag}
	return {}
}

@(require_results)
element_remove_attr :: proc(el: ^Rewriter_Element, name: string) -> Rewriter_Error {
	if el == nil || el.r == nil {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil element"}
	}
	for i := 0; i < len(el.attrs); i += 1 {
		if spell.ascii_eq_fold(el.attrs[i].name, name) {
			delete(el.attrs[i].name, el.r.alloc)
			delete(el.attrs[i].value, el.r.alloc)
			ordered_remove(&el.attrs, i)
			el.flags += {.Dirty_Tag}
			return {}
		}
	}
	return {}
}

@(private = "file", require_results)
rw_push_insert :: proc(r: ^Rewriter, list: ^[dynamic]Rw_Insert, content: string, is_html: bool) -> Rewriter_Error {
	cl, err := strings.clone(content, r.alloc)
	if err != nil { return rw_oom_err(r) }
	if _, aerr := append(list, Rw_Insert{text = cl, is_html = is_html}); aerr != nil {
		delete(cl, r.alloc)
		return rw_oom_err(r)
	}
	return {}
}

@(require_results)
element_before :: proc(el: ^Rewriter_Element, content: string, is_html := false) -> Rewriter_Error {
	if el == nil || el.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil element"} }
	return rw_push_insert(el.r, &el.before_list, content, is_html)
}

@(require_results)
element_after :: proc(el: ^Rewriter_Element, content: string, is_html := false) -> Rewriter_Error {
	if el == nil || el.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil element"} }
	return rw_push_insert(el.r, &el.after_list, content, is_html)
}

@(require_results)
element_prepend :: proc(el: ^Rewriter_Element, content: string, is_html := false) -> Rewriter_Error {
	if el == nil || el.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil element"} }
	return rw_push_insert(el.r, &el.prepend_list, content, is_html)
}

@(require_results)
element_append :: proc(el: ^Rewriter_Element, content: string, is_html := false) -> Rewriter_Error {
	if el == nil || el.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil element"} }
	return rw_push_insert(el.r, &el.append_list, content, is_html)
}

@(require_results)
element_set_inner :: proc(el: ^Rewriter_Element, content: string, is_html := false) -> Rewriter_Error {
	if el == nil || el.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil element"} }
	cl, err := strings.clone(content, el.r.alloc)
	if err != nil { return rw_oom_err(el.r) }
	delete(el.inner_val.text, el.r.alloc)
	el.flags += {.Has_Inner}
	el.inner_val = {text = cl, is_html = is_html}
	return {}
}

@(require_results)
element_replace :: proc(el: ^Rewriter_Element, content: string, is_html := false) -> Rewriter_Error {
	if el == nil || el.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil element"} }
	cl, err := strings.clone(content, el.r.alloc)
	if err != nil { return rw_oom_err(el.r) }
	delete(el.replace_val.text, el.r.alloc)
	el.flags += {.Has_Replace, .Removed}
	el.flags -= {.Remove_Keep}
	el.replace_val = {text = cl, is_html = is_html}
	return {}
}

element_remove :: proc "contextless" (el: ^Rewriter_Element) {
	if el == nil { return }
	el.flags += {.Removed}
	el.flags -= {.Remove_Keep, .Has_Replace}
}

element_remove_and_keep_content :: proc "contextless" (el: ^Rewriter_Element) {
	if el == nil { return }
	el.flags += {.Remove_Keep}
	el.flags -= {.Removed, .Has_Replace}
}

@(require_results)
element_on_end_tag :: proc(
	el: ^Rewriter_Element,
	fn: Rewriter_End_Tag_Proc,
	ctx: rawptr = nil,
	drop: Rewriter_End_Tag_Drop_Proc = nil,
) -> Rewriter_Error {
	if el == nil || el.r == nil || fn == nil {
		return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "invalid element or end-tag handler"}
	}
	if _, aerr := append(&el.end_handlers, Rw_End_Handler{fn = fn, ctx = ctx, drop = drop}); aerr != nil {
		return rw_oom_err(el.r)
	}
	return {}
}

// ---- Text chunk mutation API

text_bytes :: proc "contextless" (tc: ^Rewriter_Text) -> []u8 {
	return tc.raw if tc != nil else nil
}

text_is_last :: proc "contextless" (tc: ^Rewriter_Text) -> bool {
	return tc.last if tc != nil else false
}

@(require_results)
text_before :: proc(tc: ^Rewriter_Text, content: string, is_html := false) -> Rewriter_Error {
	if tc == nil || tc.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil text chunk"} }
	return rw_push_insert(tc.r, &tc.before_list, content, is_html)
}

@(require_results)
text_after :: proc(tc: ^Rewriter_Text, content: string, is_html := false) -> Rewriter_Error {
	if tc == nil || tc.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil text chunk"} }
	return rw_push_insert(tc.r, &tc.after_list, content, is_html)
}

@(require_results)
text_replace :: proc(tc: ^Rewriter_Text, content: string, is_html := false) -> Rewriter_Error {
	if tc == nil || tc.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil text chunk"} }
	cl, err := strings.clone(content, tc.r.alloc)
	if err != nil { return rw_oom_err(tc.r) }
	delete(tc.replace_val.text, tc.r.alloc)
	tc.has_replace = true
	tc.replace_val = {text = cl, is_html = is_html}
	tc.removed = true
	return {}
}

text_remove :: proc "contextless" (tc: ^Rewriter_Text) {
	if tc == nil { return }
	tc.removed = true
	tc.has_replace = false
}

// ---- End-tag mutation API

end_tag_name :: proc "contextless" (et: ^Rewriter_End_Tag) -> string {
	return et.tag if et != nil else ""
}

@(require_results)
end_tag_before :: proc(et: ^Rewriter_End_Tag, content: string, is_html := false) -> Rewriter_Error {
	if et == nil || et.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil end tag"} }
	return rw_push_insert(et.r, &et.before_list, content, is_html)
}

@(require_results)
end_tag_after :: proc(et: ^Rewriter_End_Tag, content: string, is_html := false) -> Rewriter_Error {
	if et == nil || et.r == nil { return {kind = .Invalid_Arg, at = tape.NO_BYTE, message = "nil end tag"} }
	return rw_push_insert(et.r, &et.after_list, content, is_html)
}

end_tag_remove :: proc "contextless" (et: ^Rewriter_End_Tag) {
	if et == nil { return }
	et.removed = true
}

@(private)
rw_oom_err :: proc "contextless" (r: ^Rewriter) -> Rewriter_Error {
	err: Rewriter_Error
	if r != nil && r.mem.limit_hit {
		r.mem.limit_hit = false
		err = {kind = .Memory_Exceeded, at = tape.NO_BYTE, message = "HTML rewriter max_memory limit exceeded"}
	} else {
		err = {kind = .Out_Of_Memory, at = tape.NO_BYTE, message = "out of memory"}
	}
	if r != nil && r.started && r.err.kind == .None {
		r.err = err
	}
	return err
}
