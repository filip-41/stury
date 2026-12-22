package html

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/css"

// Chunked boundary scanning, WHATWG §13.2.5 tokenizer integration, verbatim pass-through fast path,
// and element/text/end-tag mutation emission for `html.Rewriter`.

@(private = "file")
rw_emit_raw :: proc(r: ^Rewriter, data: []u8) -> bool {
	if len(data) == 0 || r.err.kind != .None {
		return r.err.kind == .None
	}
	if !r.sink(r.sink_ctx, data) {
		r.err = {kind = .Stopped, at = tape.NO_BYTE, message = "rewriter output sink stopped"}
		return false
	}
	return true
}

@(private = "file")
rw_put :: #force_inline proc(r: ^Rewriter, buf: ^[dynamic]u8, data: []u8) -> bool {
	if buf != nil {
		_, err := append(buf, ..data)
		return err == nil
	}
	return rw_emit_raw(r, data)
}

@(private = "file")
rw_put_escaped :: proc(r: ^Rewriter, buf: ^[dynamic]u8, s: string, attr: bool) -> bool {
	quote := u8('"') if attr else 0
	run := 0
	for i := 0; i < len(s); i += 1 {
		if rep := html_escape_ascii(s[i], quote); len(rep) > 0 {
			if i > run && !rw_put(r, buf, transmute([]u8)s[run:i]) { return false }
			if !rw_put(r, buf, transmute([]u8)rep) { return false }
			run = i + 1
		}
	}
	return run >= len(s) || rw_put(r, buf, transmute([]u8)s[run:])
}

@(private = "file")
rw_emit_insert :: proc(r: ^Rewriter, ins: Rw_Insert) -> bool {
	if len(ins.text) == 0 {
		return true
	}
	if ins.is_html {
		return rw_emit_raw(r, transmute([]u8)ins.text)
	}
	return rw_put_escaped(r, nil, ins.text, false)
}

@(private = "file")
rw_emit_inserts :: proc(r: ^Rewriter, list: []Rw_Insert) -> bool {
	for ins in list {
		if !rw_emit_insert(r, ins) { return false }
	}
	return true
}

@(private = "file")
rw_decode_span :: proc(r: ^Rewriter, src: []u8, sp: Span) -> (s: string, ok: bool) {
	if sp.flags & ~{.Missing, .Owned} == {} {
		cl, err := strings.clone(string(src[sp.lo : sp.lo + u64(sp.n)]), r.alloc)
		return cl, err == nil
	}
	room := decode_room(sp)
	if room < 0 || resize(&r.scratch_decode, room) != nil {
		return "", false
	}
	decoded_s, _ := decode(src, sp, r.scratch_decode[:room])
	cl, cerr := strings.clone(decoded_s, r.alloc)
	return cl, cerr == nil
}

// Flushes a final empty `is_last = true` text chunk to active text handlers on the top open element
// when a text run ends (before a tag/comment/EOF).
@(private = "file")
rw_finish_text_run :: proc(r: ^Rewriter) -> bool {
	if len(r.stack) == 0 {
		return true
	}
	top := &r.stack[len(r.stack) - 1]
	if .In_Text_Run not_in top.flags {
		return true
	}
	top.flags -= {.In_Text_Run}
	if r.suppress_depth > 0 || len(top.active_text_handlers) == 0 {
		return true
	}
	return rw_dispatch_text(r, top.active_text_handlers[:], nil, true)
}

@(private = "file")
rw_dispatch_text :: proc(r: ^Rewriter, handler_ids: []int, raw: []u8, is_last: bool) -> bool {
	tc := Rewriter_Text{r = r, raw = raw, last = is_last}
	tc.before_list.allocator = r.alloc
	tc.after_list.allocator = r.alloc
	defer {
		for ins in tc.before_list { delete(ins.text, r.alloc) }
		delete(tc.before_list)
		for ins in tc.after_list { delete(ins.text, r.alloc) }
		delete(tc.after_list)
		delete(tc.replace_val.text, r.alloc)
	}

	for hid in handler_ids {
		h := &r.text_handlers[hid]
		if !h.fn(h.ctx, &tc) {
			if r.err.kind == .None {
				r.err = {kind = .Handler_Failed, at = tape.NO_BYTE, message = "text handler returned error"}
			}
			return false
		}
		if r.err.kind != .None {
			return false
		}
	}

	if !rw_emit_inserts(r, tc.before_list[:]) { return false }
	if tc.has_replace {
		if !rw_emit_insert(r, tc.replace_val) { return false }
	} else if !tc.removed {
		if !rw_emit_raw(r, raw) { return false }
	}
	if !rw_emit_inserts(r, tc.after_list[:]) { return false }
	return true
}

@(private = "file")
rw_write_start_tag :: proc(r: ^Rewriter, el: ^Rewriter_Element, buf: ^[dynamic]u8) -> bool {
	if !rw_put(r, buf, []u8{'<'}) || !rw_put(r, buf, transmute([]u8)el.tag) {
		return false
	}
	for a in el.attrs {
		if !rw_put(r, buf, []u8{' '}) || !rw_put(r, buf, transmute([]u8)a.name) ||
		   !rw_put(r, buf, transmute([]u8)string(`="`)) ||
		   !rw_put_escaped(r, buf, a.value, true) || !rw_put(r, buf, []u8{'"'}) {
			return false
		}
	}
	if .Self_Closing in el.flags && .Void_Elem not_in el.flags {
		return rw_put(r, buf, transmute([]u8)string("/>"))
	}
	return rw_put(r, buf, []u8{'>'})
}

@(private = "file")
rw_emit_start_tag_mutated :: proc(r: ^Rewriter, el: ^Rewriter_Element) -> bool {
	clear(&r.scratch_emit)
	if rw_write_start_tag(r, el, &r.scratch_emit) {
		return rw_emit_raw(r, r.scratch_emit[:])
	}
	// Fallback to unbuffered sink writes if scratch buffer hits `max_memory`.
	r.mem.limit_hit = false
	return rw_write_start_tag(r, el, nil)
}

@(private = "file")
rw_handle_start_tag :: proc(r: ^Rewriter, tok: ^Html_Token) -> Token_Action {
	if !rw_finish_text_run(r) {
		return .Stop
	}

	src := r.active_src
	raw_tag_span := src[tok.lo:tok.hi]
	orig_name, nok := rw_decode_span(r, src, tok.name)
	if !nok {
		r.err = rw_oom_err(r)
		return .Stop
	}
	lower_tag, lok := rw_clone_tag_lower(r, orig_name)
	if !lok {
		delete(orig_name, r.alloc)
		r.err = rw_oom_err(r)
		return .Stop
	}
	lower_moved := false
	defer if !lower_moved {
		delete(lower_tag, r.alloc)
	}

	parent_ns := Namespace.Html
	if len(r.stack) > 0 {
		top := &r.stack[len(r.stack) - 1]
		if .Html_Integration not_in top.flags {
			parent_ns = top.ns
		}
	}
	ns := elem_ns(parent_ns, lower_tag)
	is_html_int := false
	if ns != .Html {
		fn_entry := foreign_name(src, tok.name)
		html_ann := false
		if .Math_Annotation in fn_entry.kinds {
			for a in tok.attrs {
				aname := src[a.name.lo : a.name.lo + u64(a.name.n)]
				if spell.ascii_eq_fold(string(aname), "encoding") {
					aval := string(src[a.value.lo : a.value.lo + u64(a.value.n)])
					html_ann = spell.ascii_eq_fold(aval, "text/html") || spell.ascii_eq_fold(aval, "application/xhtml+xml")
					break
				}
			}
		}
		is_html_int = foreign_flags(fn_entry, ns, html_ann) & {.Integration, .Text_Integration} != {}
	}
	is_void := parent_ns == .Html && (is_void_name(lower_tag) || lower_tag == "image")
	self_closing := .Self_Closing in tok.flags
	no_push := is_void || (self_closing && parent_ns != .Html)
	next_mode := Content.Data if ns != .Html else content_mode_for_tag(tag_of(transmute([]u8)lower_tag, Span{n = u32(len(lower_tag))}), false)
	action := Token_Action.Next
	#partial switch next_mode {
	case .Rcdata:      action = .Rcdata
	case .Rawtext:     action = .Rawtext
	case .Script_Data: action = .Script_Data
	case .Plaintext:   action = .Plaintext
	}

	// Fast path when suppressed inside `set_inner`/`replace`/`remove`, or when no handlers are registered.
	if r.suppress_depth > 0 || (len(r.elem_handlers) == 0 && len(r.text_handlers) == 0) {
		delete(orig_name, r.alloc)
		if r.suppress_depth == 0 {
			if !rw_emit_raw(r, raw_tag_span) {
				return .Stop
			}
		}
		if no_push {
			return action
		}
		if len(r.stack) >= r.max_depth {
			r.err = {kind = .Depth_Exceeded, at = tok.lo, message = "HTML rewriter max_depth exceeded"}
			return .Stop
		}
		ff: bit_set[Rw_Frame_Flag; u8]
		if is_html_int { ff += {.Html_Integration} }
		if _, aerr := append(&r.stack, Rw_Frame{tag = lower_tag, ns = ns, flags = ff}); aerr != nil {
			r.err = rw_oom_err(r)
			return .Stop
		}
		lower_moved = true
		return action
	}

	// Decode attributes for CSS matching and handler inspection.
	el := Rewriter_Element{
		r   = r,
		tag = orig_name,
	}
	if self_closing { el.flags += {.Self_Closing} }
	if is_void { el.flags += {.Void_Elem} }
	el.attrs.allocator = r.alloc
	el.before_list.allocator = r.alloc
	el.after_list.allocator = r.alloc
	el.prepend_list.allocator = r.alloc
	el.append_list.allocator = r.alloc
	el.end_handlers.allocator = r.alloc
	defer {
		delete(el.tag, r.alloc)
		for a in el.attrs {
			delete(a.name, r.alloc)
			delete(a.value, r.alloc)
		}
		delete(el.attrs)
		for ins in el.before_list { delete(ins.text, r.alloc) }
		delete(el.before_list)
		for ins in el.after_list { delete(ins.text, r.alloc) }
		delete(el.after_list)
		for ins in el.prepend_list { delete(ins.text, r.alloc) }
		delete(el.prepend_list)
		for ins in el.append_list { delete(ins.text, r.alloc) }
		delete(el.append_list)
		rw_drop_end_handlers(&el.end_handlers)
		delete(el.inner_val.text, r.alloc)
		delete(el.replace_val.text, r.alloc)
	}

	for a in tok.attrs {
		an, anok := rw_decode_span(r, src, a.name)
		if !anok {
			r.err = rw_oom_err(r)
			return .Stop
		}
		av, avok := rw_decode_span(r, src, a.value)
		if !avok {
			delete(an, r.alloc)
			r.err = rw_oom_err(r)
			return .Stop
		}
		if _, aerr := append(&el.attrs, Rw_Attr{name = an, value = av}); aerr != nil {
			delete(an, r.alloc)
			delete(av, r.alloc)
			r.err = rw_oom_err(r)
			return .Stop
		}
	}

	// Compute sibling indices and match ALL element & text selectors against original attributes
	// BEFORE invoking any mutating handler (prevents UAF when a handler mutates/removes attributes).
	idx, of_type, pos_ok := rw_next_child_pos(r, lower_tag)
	if !pos_ok {
		r.err = rw_oom_err(r)
		return .Stop
	}

	clear(&r.scratch_attrs)
	for a in el.attrs {
		if _, aerr := append(&r.scratch_attrs, css.Stream_Attr{name = a.name, value = a.value}); aerr != nil {
			r.err = rw_oom_err(r)
			return .Stop
		}
	}

	if !rw_build_match_stack(r, lower_tag, r.scratch_attrs[:], idx, of_type, &r.scratch_mstack) {
		r.err = rw_oom_err(r)
		return .Stop
	}

	clear(&r.scratch_elem_hits)
	for &h, hid in r.elem_handlers {
		if css.match_stream(&h.sel, r.scratch_mstack[:]) {
			if _, aerr := append(&r.scratch_elem_hits, hid); aerr != nil {
				r.err = rw_oom_err(r)
				return .Stop
			}
		}
	}

	// Inherit parent's active text handlers (deduplicated) so `on_text("div", ...)` covers descendant text.
	clear(&r.scratch_text_hits)
	if len(r.stack) > 0 {
		for hid in r.stack[len(r.stack) - 1].active_text_handlers {
			if _, aerr := append(&r.scratch_text_hits, hid); aerr != nil {
				r.err = rw_oom_err(r)
				return .Stop
			}
		}
	}
	for &h, hid in r.text_handlers {
		if css.match_stream(&h.sel, r.scratch_mstack[:]) {
			dup := false
			for existing in r.scratch_text_hits {
				if existing == hid { dup = true; break }
			}
			if !dup {
				if _, aerr := append(&r.scratch_text_hits, hid); aerr != nil {
					r.err = rw_oom_err(r)
					return .Stop
				}
			}
		}
	}

	// Record original sibling snapshot for subsequent `+`/`~` matching before mutations.
	if !rw_record_sibling(r, lower_tag, el.attrs[:], idx, of_type) {
		r.err = rw_oom_err(r)
		return .Stop
	}

	// Run matched element handlers (`scratch_mstack`/`scratch_attrs` are no longer read).
	for hid in r.scratch_elem_hits {
		h := &r.elem_handlers[hid]
		if !h.fn(h.ctx, &el) {
			if r.err.kind == .None {
				r.err = {kind = .Handler_Failed, at = tok.lo, message = "element handler returned error"}
			}
			return .Stop
		}
		if r.err.kind != .None {
			return .Stop
		}
	}

	// Emit `before` insertions.
	if !rw_emit_inserts(r, el.before_list[:]) {
		return .Stop
	}

	// Emit start tag (verbatim fast path when untouched!).
	if .Removed in el.flags {
		if .Has_Replace in el.flags && !rw_emit_insert(r, el.replace_val) {
			return .Stop
		}
	} else {
		if .Remove_Keep not_in el.flags {
			if .Dirty_Tag in el.flags {
				if !rw_emit_start_tag_mutated(r, &el) { return .Stop }
			} else if !rw_emit_raw(r, raw_tag_span) {
				return .Stop
			}
		}
		if !is_void {
			if !rw_emit_inserts(r, el.prepend_list[:]) { return .Stop }
			if .Has_Inner in el.flags && !rw_emit_insert(r, el.inner_val) { return .Stop }
		}
	}

	// For void elements and foreign self-closing elements (no closing tag), emit `after` immediately and do not push.
	if no_push {
		if !rw_emit_inserts(r, el.after_list[:]) {
			return .Stop
		}
		return action
	}

	// Push frame onto open-element stack (bounded by `max_depth`).
	if len(r.stack) >= r.max_depth {
		r.err = {kind = .Depth_Exceeded, at = tok.lo, message = "HTML rewriter max_depth exceeded"}
		return .Stop
	}

	frame_attrs, faok := rw_clone_stream_attrs(r, el.attrs[:])
	if !faok {
		r.err = rw_oom_err(r)
		return .Stop
	}
	new_tag := ""
	if .Tag_Renamed in el.flags {
		nt, nterr := strings.clone(el.tag, r.alloc)
		if nterr != nil {
			for a in frame_attrs { delete(a.name, r.alloc); delete(a.value, r.alloc) }
			delete(frame_attrs, r.alloc)
			r.err = rw_oom_err(r)
			return .Stop
		}
		new_tag = nt
	}

	fflags: bit_set[Rw_Frame_Flag; u8]
	if .Removed in el.flags || .Has_Inner in el.flags {
		fflags += {.Suppress_Inner}
	}
	if .Removed in el.flags || .Remove_Keep in el.flags {
		fflags += {.Suppress_End_Tag}
	}
	if .Removed in el.flags {
		fflags += {.Suppress_Append}
	}
	if is_html_int {
		fflags += {.Html_Integration}
	}

	frame := Rw_Frame{
		tag                  = lower_tag,
		new_tag              = new_tag,
		attrs                = frame_attrs,
		index                = idx,
		of_type              = of_type,
		child_type_counts    = make(map[string]u32, r.alloc),
		prev_siblings        = make([dynamic]css.Stream_Sibling, r.alloc),
		active_text_handlers = make([dynamic]int, r.alloc),
		append_list          = el.append_list,
		after_list           = el.after_list,
		ns                   = ns,
		flags                = fflags,
	}
	// Ownership of lower_tag/append_list/after_list moved to `frame`.
	// Keep `end_handlers` on `el` when the end tag is suppressed so `defer` drops them immediately.
	lower_moved = true
	el.append_list = {}
	el.after_list = {}
	if .Suppress_End_Tag not_in fflags {
		frame.end_handlers = el.end_handlers
		el.end_handlers = {}
	}

	if len(r.scratch_text_hits) > 0 {
		if _, aerr := append(&frame.active_text_handlers, ..r.scratch_text_hits[:]); aerr != nil {
			rw_frame_destroy(r, &frame)
			r.err = rw_oom_err(r)
			return .Stop
		}
	}

	if .Suppress_Inner in frame.flags {
		r.suppress_depth += 1
	}
	if _, aerr := append(&r.stack, frame); aerr != nil {
		if .Suppress_Inner in frame.flags { r.suppress_depth -= 1 }
		rw_frame_destroy(r, &frame)
		r.err = rw_oom_err(r)
		return .Stop
	}
	return action
}

@(private = "file")
rw_close_frame :: proc(r: ^Rewriter, raw_end_tag: []u8, has_raw: bool) -> bool {
	if len(r.stack) == 0 {
		if has_raw && r.suppress_depth == 0 {
			return rw_emit_raw(r, raw_end_tag)
		}
		return true
	}
	if !rw_finish_text_run(r) {
		return false
	}

	frame := pop(&r.stack)
	defer rw_frame_destroy(r, &frame)

	if .Suppress_Inner in frame.flags && r.suppress_depth > 0 {
		r.suppress_depth -= 1
	}
	if r.suppress_depth > 0 {
		return true
	}

	if .Suppress_Append not_in frame.flags {
		if !rw_emit_inserts(r, frame.append_list[:]) { return false }
	}

	if .Suppress_End_Tag not_in frame.flags {
		et := Rewriter_End_Tag{
			r   = r,
			tag = frame.new_tag if len(frame.new_tag) > 0 else frame.tag,
		}
		et.before_list.allocator = r.alloc
		et.after_list.allocator = r.alloc
		defer {
			for ins in et.before_list { delete(ins.text, r.alloc) }
			delete(et.before_list)
			for ins in et.after_list { delete(ins.text, r.alloc) }
			delete(et.after_list)
		}

		for &eh in frame.end_handlers {
			fn, ctx := eh.fn, eh.ctx
			eh.drop = nil
			if !fn(ctx, &et) {
				if r.err.kind == .None {
					r.err = {kind = .Handler_Failed, at = tape.NO_BYTE, message = "end-tag handler returned error"}
				}
				return false
			}
			if r.err.kind != .None {
				return false
			}
		}

		if !rw_emit_inserts(r, et.before_list[:]) { return false }
		if !et.removed && has_raw {
			if len(frame.new_tag) > 0 {
				if !rw_emit_raw(r, transmute([]u8)string("</")) { return false }
				if !rw_emit_raw(r, transmute([]u8)frame.new_tag) { return false }
				if !rw_emit_raw(r, []u8{'>'}) { return false }
			} else {
				if !rw_emit_raw(r, raw_end_tag) { return false }
			}
		}
		if !rw_emit_inserts(r, et.after_list[:]) { return false }
	}

	return rw_emit_inserts(r, frame.after_list[:])
}

@(private = "file")
rw_handle_end_tag :: proc(r: ^Rewriter, tok: ^Html_Token) -> Token_Action {
	src := r.active_src
	raw_span := src[tok.lo:tok.hi]
	ename, ok := rw_decode_span(r, src, tok.name)
	if !ok {
		r.err = rw_oom_err(r)
		return .Stop
	}
	defer delete(ename, r.alloc)

	// Find matching open element on `r.stack`.
	match_idx := -1
	for i := len(r.stack) - 1; i >= 0; i -= 1 {
		if spell.ascii_eq_fold(r.stack[i].tag, ename) {
			match_idx = i
			break
		}
	}
	if match_idx < 0 {
		// Unmatched stray end tag: pass through verbatim when not suppressed.
		if r.suppress_depth == 0 {
			if !rw_finish_text_run(r) { return .Stop }
			if !rw_emit_raw(r, raw_span) { return .Stop }
		}
		return .Next
	}

	// Close implicitly unclosed inner tags first (without fabricating raw end tags), then close the matched tag!
	for len(r.stack) - 1 > match_idx {
		if !rw_close_frame(r, nil, false) { return .Stop }
	}
	if !rw_close_frame(r, raw_span, true) { return .Stop }
	return .Next
}

@(private = "file")
rw_handle_text :: proc(r: ^Rewriter, tok: ^Html_Token) -> Token_Action {
	if r.suppress_depth > 0 {
		return .Next
	}
	raw := r.active_src[tok.lo:tok.hi]
	if len(raw) == 0 {
		return .Next
	}
	if len(r.stack) == 0 || len(r.stack[len(r.stack) - 1].active_text_handlers) == 0 {
		if !rw_emit_raw(r, raw) { return .Stop }
		return .Next
	}
	top := &r.stack[len(r.stack) - 1]
	// Always keep the text run open until a non-text token or EOF calls `rw_finish_text_run`,
	// so consecutive flushes across chunk pauses, `</>` parse errors, or CDATA boundaries
	// deliver a single logical text node regardless of chunking.
	top.flags += {.In_Text_Run}
	if !rw_dispatch_text(r, top.active_text_handlers[:], raw, false) {
		return .Stop
	}
	return .Next
}

@(private)
rw_on_token :: proc "contextless" (r: ^Rewriter, tok: ^Html_Token) -> Token_Action {
	context = r.ctx_cache
	if r.err.kind != .None {
		return .Stop
	}
	switch tok.kind {
	case .Start_Tag:
		return rw_handle_start_tag(r, tok)
	case .End_Tag:
		return rw_handle_end_tag(r, tok)
	case .Text:
		return rw_handle_text(r, tok)
	case .Comment, .Doctype, .Instruction:
		if r.suppress_depth == 0 {
			if !rw_finish_text_run(r) { return .Stop }
			if !rw_emit_raw(r, r.active_src[tok.lo:tok.hi]) { return .Stop }
		}
		return .Next
	case .Error:
		return .Next
	}
	return .Next
}

@(private = "file")
rw_tokenize_chunk :: proc(r: ^Rewriter, slice: []u8, eof: bool) -> (consumed: int, ok: bool) {
	r.active_src = slice
	r.stream.pos = 0
	r.stream.judged = 0
	terr := tokenize_chunk_with(slice, r, &r.stream, u64(len(slice)), eof, r.alloc, rw_on_token)
	r.active_src = nil
	if r.err.kind != .None {
		return 0, false
	}
	if terr != nil {
		if _, is_oom := terr.(runtime.Allocator_Error); is_oom {
			r.err = rw_oom_err(r)
		} else if f, is_fault := terr.(tape.Fault); is_fault {
			r.err = {kind = .Syntax, at = f.at, message = tape.fault_rule(f).message}
		} else {
			r.err = {kind = .Buffer_Exceeded, at = tape.NO_BYTE, message = "HTML tokenizer limit exceeded"}
		}
		return 0, false
	}
	return int(r.stream.pos), true
}

@(private)
rw_process_chunk :: proc(r: ^Rewriter, chunk: []u8, eof: bool) -> Rewriter_Error {
	r.ctx_cache = context
	r.ctx_cache.allocator = r.alloc

	rem_chunk := chunk
	for len(r.carry) > 0 && len(rem_chunk) > 0 {
		if len(r.carry) >= r.max_buffer_bytes {
			r.err = {kind = .Buffer_Exceeded, at = tape.NO_BYTE, message = "HTML rewriter max_buffer_bytes exceeded"}
			return r.err
		}
		orig_carry := len(r.carry)
		take := min(len(rem_chunk), r.max_buffer_bytes - orig_carry)
		if _, aerr := append(&r.carry, ..rem_chunk[:take]); aerr != nil {
			r.err = rw_oom_err(r)
			return r.err
		}
		safe, ok := rw_tokenize_chunk(r, r.carry[:], false)
		if !ok {
			return r.err
		}
		if safe == 0 {
			if take < len(rem_chunk) {
				r.err = {kind = .Buffer_Exceeded, at = tape.NO_BYTE, message = "HTML rewriter max_buffer_bytes exceeded"}
				return r.err
			}
			rem_chunk = nil
			break
		}
		if safe >= orig_carry {
			used := safe - orig_carry
			clear(&r.carry)
			rem_chunk = rem_chunk[used:]
		} else {
			left := orig_carry - safe
			copy(r.carry[:left], r.carry[safe:orig_carry])
			(^runtime.Raw_Dynamic_Array)(&r.carry).len = left
		}
	}

	if len(r.carry) == 0 && len(rem_chunk) > 0 {
		safe, ok := rw_tokenize_chunk(r, rem_chunk, eof)
		if !ok {
			return r.err
		}
		tail := rem_chunk[safe:]
		if len(tail) > 0 {
			if len(tail) > r.max_buffer_bytes {
				r.err = {kind = .Buffer_Exceeded, at = tape.NO_BYTE, message = "HTML rewriter max_buffer_bytes exceeded"}
				return r.err
			}
			if _, aerr := append(&r.carry, ..tail); aerr != nil {
				r.err = rw_oom_err(r)
				return r.err
			}
		}
	}

	if eof {
		if len(r.carry) > 0 {
			if _, ok := rw_tokenize_chunk(r, r.carry[:], true); !ok {
				return r.err
			}
			clear(&r.carry)
		}
		return rw_finalize(r)
	}
	return {}
}

@(private = "file")
rw_finalize :: proc(r: ^Rewriter) -> Rewriter_Error {
	if !rw_finish_text_run(r) {
		return r.err
	}
	for len(r.stack) > 0 {
		if !rw_close_frame(r, nil, false) {
			return r.err
		}
	}
	return r.err
}
