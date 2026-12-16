package engine

import "base:intrinsics"
import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import "stury:lib/query"

// `query.Embed_Provider` adapter for `~css(...)` over XML/HTML documents, including
// `pup`-style trailing display functions (`json{}`, `text{}`, `attr{name}`, `html{}`).
// Lives in `engine/` so query frontends stay decoupled from markup hooks.

@(private = "file")
Css_Embed_Program :: struct {
	sel:     css.Selector,
	display: css.Display_Spec, // `display.attr` is owned by the compile allocator when `display.kind == .Attr`
}

css_embed_provider :: proc "contextless" () -> query.Embed_Provider {
	return {
		compile       = css_embed_compile,
		destroy       = css_embed_destroy,
		compose_plan  = css_embed_compose_plan,
		static_paths  = css_embed_static_paths,
		output_prefix = css_embed_output_prefix,
		run           = css_embed_run,
	}
}

@(private = "file")
css_compile_fault_err :: proc(f: tape.Fault, allocator: runtime.Allocator) -> query.Embed_Compile_Error {
	off_buf: [24]u8
	off_str := strconv.write_uint(off_buf[:], f.at, 10)
	msg, merr := strings.concatenate({"invalid CSS selector at offset ", off_str, ": ", tape.fault_rule(f).message}, allocator)
	if merr != nil {
		return {kind = .Memory, offset = int(f.at), message = "out of memory compiling CSS selector"}
	}
	return {
		kind          = .Syntax,
		offset        = int(f.at),
		message       = msg,
		message_owned = true,
		allocator     = allocator,
	}
}

@(private = "file")
css_embed_compile :: proc(_: rawptr, req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Embed_Compile_Error) {
	sel_src, disp, derr := css.split_display(req.src)
	if derr != nil {
		if f, is_fault := derr.(tape.Fault); is_fault {
			return {}, css_compile_fault_err(f, req.allocator)
		}
		return {}, {kind = .Syntax, message = "invalid CSS display function"}
	}
	sel, cerr := css.compile(sel_src, req.allocator)
	if cerr != nil {
		if f, is_fault := cerr.(tape.Fault); is_fault {
			return {}, css_compile_fault_err(f, req.allocator)
		}
		return {}, {kind = .Memory, message = "out of memory compiling CSS selector"}
	}
	if disp.kind == .Attr && len(disp.attr) > 0 {
		cl, aerr := strings.clone(disp.attr, req.allocator)
		if aerr != nil {
			css.destroy(&sel)
			return {}, {kind = .Memory, message = "out of memory"}
		}
		disp.attr = cl
	}
	box, aerr := new(Css_Embed_Program, req.allocator)
	if aerr != nil {
		if disp.kind == .Attr {
			delete(disp.attr, req.allocator)
		}
		css.destroy(&sel)
		return {}, {kind = .Memory, message = "out of memory"}
	}
	box^ = {sel = sel, display = disp}
	return {
		handle     = box,
		uses_facts = true,
	}, {}
}

@(private = "file")
css_embed_destroy :: proc(_: rawptr, handle: rawptr, allocator: runtime.Allocator) {
	if handle == nil {
		return
	}
	prog := (^Css_Embed_Program)(handle)
	if prog.display.kind == .Attr {
		delete(prog.display.attr, allocator)
	}
	css.destroy(&prog.sel)
	free(prog, allocator)
}

@(private = "file")
css_embed_compose_plan :: proc(_: rawptr, _: rawptr, _: query.Source_Demand, _: []string, allocator: runtime.Allocator) -> (query.Plan, bool) {
	return query.Plan{
		main      = query.whole_demand(facts = true, reason = .Whole_Op),
		allocator = allocator,
	}, true
}

@(private = "file")
css_embed_static_paths :: proc(_: rawptr, _: rawptr, _: runtime.Allocator) -> ([]query.Demand_Path, runtime.Allocator_Error) {
	return nil, nil
}

@(private = "file")
css_embed_output_prefix :: proc(_: rawptr, _: rawptr, _: runtime.Allocator) -> ([]tape.Step, bool, runtime.Allocator_Error) {
	return nil, false, nil
}

@(private = "file")
ascii_eq_fold :: proc "contextless" (a, b: string, fold: bool) -> bool {
	return spell.ascii_eq_fold(a, b) if fold else a == b
}

@(private = "file")
is_html_void_tag :: proc "contextless" (tag: string) -> bool {
	switch len(tag) {
	case 2:
		return ascii_eq_fold(tag, "br", true) || ascii_eq_fold(tag, "hr", true)
	case 3:
		return ascii_eq_fold(tag, "img", true) || ascii_eq_fold(tag, "col", true) || ascii_eq_fold(tag, "wbr", true)
	case 4:
		return ascii_eq_fold(tag, "area", true) || ascii_eq_fold(tag, "base", true) || ascii_eq_fold(tag, "link", true) || ascii_eq_fold(tag, "meta", true)
	case 5:
		return ascii_eq_fold(tag, "embed", true) || ascii_eq_fold(tag, "input", true) || ascii_eq_fold(tag, "param", true) || ascii_eq_fold(tag, "track", true)
	case 6:
		return ascii_eq_fold(tag, "source", true)
	}
	return false
}

@(private = "file")
is_html_rawtext_tag :: proc "contextless" (tag: string) -> bool {
	switch len(tag) {
	case 3:
		return ascii_eq_fold(tag, "xmp", true)
	case 5:
		return ascii_eq_fold(tag, "style", true)
	case 6:
		return ascii_eq_fold(tag, "script", true) || ascii_eq_fold(tag, "iframe", true)
	case 7:
		return ascii_eq_fold(tag, "noembed", true)
	case 8:
		return ascii_eq_fold(tag, "noframes", true)
	case 9:
		return ascii_eq_fold(tag, "plaintext", true)
	}
	return false
}

@(private = "file")
embed_check_step :: #force_inline proc "contextless" (req: query.Embed_Run_Request) -> query.Embed_End {
	if req.cancel != nil && intrinsics.atomic_load_explicit(req.cancel, .Relaxed) != 0 {
		return .Stopped
	}
	if req.steps_remaining != nil {
		if req.steps_remaining^ == 0 {
			return .Exceeded
		}
		req.steps_remaining^ -= 1
	}
	return .Done
}

@(private = "file")
embed_status_end :: #force_inline proc "contextless" (h: ^query.Heap) -> query.Embed_End {
	return .Exceeded if h.err.kind == .Memory || h.err.kind == .Budget else .Failed
}

@(private = "file")
fail_mem :: #force_inline proc(h: ^query.Heap) -> query.Embed_End {
	_ = query.fail(h, .Memory, .None)
	return .Exceeded
}

@(private = "file")
Elem_Cursor :: struct {
	cur:     tape.Node_Index,
	end:     tape.Node_Index,
	arr_key: tape.Node_Index,
	arr_cur: tape.Node_Index,
	arr_end: tape.Node_Index,
}

@(private = "file")
Elem_Step :: enum u8 {
	Done,
	Text,
	Child,
}

@(private = "file")
next_elem_child :: proc "contextless" (
	doc: ^tape.Document,
	c: ^Elem_Cursor,
	req: query.Embed_Run_Request,
) -> (step: Elem_Step, key_idx, val_idx: tape.Node_Index, end: query.Embed_End) {
	for {
		if st := embed_check_step(req); st != .Done {
			return .Done, tape.NO_NODE, tape.NO_NODE, st
		}
		if c.arr_key != tape.NO_NODE {
			if c.arr_cur < c.arr_end {
				val := c.arr_cur
				c.arr_cur = tape.node_after(doc, val)
				return .Child, c.arr_key, val, .Done
			}
			c.arr_key = tape.NO_NODE
			continue
		}
		if c.cur + 1 >= c.end {
			return .Done, tape.NO_NODE, tape.NO_NODE, .Done
		}
		kn := doc.nodes[c.cur]
		if kn.role != .Key {
			c.cur = tape.node_after(doc, c.cur)
			continue
		}
		kidx := c.cur
		cval := kidx + 1
		next := tape.node_after(doc, cval)
		c.cur = next
		if kn.spelling & tape.SPELLING_TEXT_KEY != 0 {
			if doc.nodes[cval].kind < .Array && doc.nodes[cval].kind != .Null {
				return .Text, kidx, cval, .Done
			}
			continue
		}
		if doc.nodes[cval].kind == .Array {
			c.arr_key, c.arr_cur, c.arr_end = kidx, cval + 1, next
			continue
		}
		return .Child, kidx, cval, .Done
	}
}

@(private = "file")
decode_scalar_into :: proc(doc: ^tape.Document, idx: tape.Node_Index, scratch: ^[dynamic]u8) -> (s: string, ok: bool) {
	t := doc.nodes[idx]
	if t.kind == .Null || t.kind >= .Array {
		return "", true
	}
	if t.kind == .String || t.kind == .Plain {
		ds, st := tape.decode_text_into(doc, idx, scratch)
		return ds, st == .Ok
	}
	// Numbers, booleans, or undecoded bytes: read their literal span.
	raw := tape.span_bytes(doc, t.lo, t.n)
	return string(raw), true
}

@(private = "file")
Pup_Json_Frame :: struct {
	obj:      query.Value,
	children: query.Value, // `query.ABSENT` until first child element
	text_b:   [dynamic]u8,
	cursor:   Elem_Cursor,
}

// Opens one element's `pup` JSON object. Reserved `pup` keys (`tag`, `text`, `children`)
// overwrite any conflicting HTML attribute when present; attributes named `text`/`children`
// are preserved when the element has no direct text/child elements.
@(private = "file")
pup_json_open :: proc(
	h: ^query.Heap,
	doc: ^tape.Document,
	key_idx: tape.Node_Index,
	val_idx: tape.Node_Index,
	scratch_k: ^[dynamic]u8,
	scratch_v: ^[dynamic]u8,
	alloc: runtime.Allocator,
) -> (
	frame: Pup_Json_Frame,
	done_now: bool,
	status: query.Status,
) {
	obj := query.make_object(h, 4) or_return
	ok_ret := false
	defer if !ok_ret {
		query.release(h, obj)
	}

	facts := tape.facts_of(doc, val_idx)
	for f in facts {
		if f.kind != .Attribute {
			continue
		}
		kt, vt := tape.attribute(doc, f)
		aname, nst := tape.decode_text_into(doc, kt, scratch_k)
		if nst != .Ok {
			return {}, false, query.fail(h, .Memory, .None)
		}
		aval, vst := tape.decode_text_into(doc, vt, scratch_v)
		if vst != .Ok {
			return {}, false, query.fail(h, .Memory, .None)
		}
		kv := query.text_value(h, aname) or_return
		vv, vvst := query.text_value(h, aval)
		if vvst != .Ok {
			query.release(h, kv)
			return {}, false, vvst
		}
		query.object_put(h, &obj, kv, vv) or_return
	}

	tag_str, tst := tape.decode_text_into(doc, key_idx, scratch_k)
	if tst != .Ok {
		return {}, false, query.fail(h, .Memory, .None)
	}
	tag_val := query.text_value(h, tag_str) or_return
	query.object_put(h, &obj, query.text_borrowed("tag"), tag_val) or_return

	vnode := doc.nodes[val_idx]
	if vnode.kind == .Object {
		text_b: [dynamic]u8
		text_b.allocator = alloc
		ok_ret = true
		return Pup_Json_Frame{
			obj      = obj,
			children = query.ABSENT,
			text_b   = text_b,
			cursor   = {cur = val_idx + 1, end = tape.node_after(doc, val_idx), arr_key = tape.NO_NODE},
		}, false, .Ok
	}
	if vnode.kind != .Null && vnode.kind < .Array {
		ts, dok := decode_scalar_into(doc, val_idx, scratch_v)
		if !dok {
			return {}, false, query.fail(h, .Memory, .None)
		}
		trimmed := strings.trim_space(ts)
		if len(trimmed) > 0 {
			tv := query.text_value(h, trimmed) or_return
			query.object_put(h, &obj, query.text_borrowed("text"), tv) or_return
		}
	}
	ok_ret = true
	return Pup_Json_Frame{obj = obj, children = query.ABSENT}, true, .Ok
}

@(private = "file")
pup_json_attach_child :: proc(h: ^query.Heap, parent: ^Pup_Json_Frame, child: query.Value) -> query.Status {
	if parent.children.kind == .Absent {
		arr, st := query.make_array(h, 4)
		if st != .Ok {
			query.release(h, child)
			return st
		}
		parent.children = arr
	}
	return query.append_owned(h, &parent.children, child)
}

@(private = "file")
css_pup_json_elem :: proc(
	h: ^query.Heap,
	doc: ^tape.Document,
	root_key: tape.Node_Index,
	root_val: tape.Node_Index,
	scratch_k: ^[dynamic]u8,
	scratch_v: ^[dynamic]u8,
	req: query.Embed_Run_Request,
) -> (
	res: query.Value,
	end: query.Embed_End,
) {
	max_depth := query.depth_limit(h)
	alloc := query.heap_allocator(h)
	stack: [dynamic]Pup_Json_Frame
	stack.allocator = alloc
	defer {
		for &f in stack {
			delete(f.text_b)
			if f.children.kind != .Absent { query.release(h, f.children) }
			if f.obj.kind != .Absent { query.release(h, f.obj) }
		}
		delete(stack)
	}

	root_f, root_done, rst := pup_json_open(h, doc, root_key, root_val, scratch_k, scratch_v, alloc)
	if rst != .Ok {
		return query.NULL, embed_status_end(h)
	}
	if root_done {
		return root_f.obj, .Done
	}
	if _, aerr := append(&stack, root_f); aerr != nil {
		delete(root_f.text_b)
		query.release(h, root_f.obj)
		return query.NULL, fail_mem(h)
	}

	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		step, child_key, child_val, send := next_elem_child(doc, &top.cursor, req)
		if send != .Done {
			return query.NULL, send
		}
		switch step {
		case .Text:
			ts, dok := decode_scalar_into(doc, child_val, scratch_v)
			if !dok { return query.NULL, fail_mem(h) }
			if _, aerr := append(&top.text_b, ..transmute([]u8)ts); aerr != nil {
				return query.NULL, fail_mem(h)
			}
			continue
		case .Child:
			if len(stack) > max_depth {
				_ = query.fail(h, .Budget, .None)
				return query.NULL, .Exceeded
			}
			cf, done_now, cst := pup_json_open(h, doc, child_key, child_val, scratch_k, scratch_v, alloc)
			if cst != .Ok {
				return query.NULL, embed_status_end(h)
			}
			if done_now {
				if pup_json_attach_child(h, top, cf.obj) != .Ok {
					return query.NULL, embed_status_end(h)
				}
			} else if _, aerr := append(&stack, cf); aerr != nil {
				delete(cf.text_b)
				query.release(h, cf.obj)
				return query.NULL, fail_mem(h)
			}
			continue
		case .Done:
		}

		// Finalize completed top frame.
		trimmed := strings.trim_space(string(top.text_b[:]))
		if len(trimmed) > 0 {
			tv, tst := query.text_value(h, trimmed)
			if tst != .Ok {
				return query.NULL, embed_status_end(h)
			}
			if pst := query.object_put(h, &top.obj, query.text_borrowed("text"), tv); pst != .Ok {
				return query.NULL, embed_status_end(h)
			}
		}
		if top.children.kind != .Absent {
			ch := top.children
			top.children = query.ABSENT
			if pst := query.object_put(h, &top.obj, query.text_borrowed("children"), ch); pst != .Ok {
				return query.NULL, embed_status_end(h)
			}
		}
		finished := top.obj
		top.obj = query.ABSENT
		delete(top.text_b)
		_ = pop(&stack)

		if len(stack) == 0 {
			return finished, .Done
		}
		if ast := pup_json_attach_child(h, &stack[len(stack) - 1], finished); ast != .Ok {
			return query.NULL, embed_status_end(h)
		}
	}
	return query.NULL, .Failed
}

@(private = "file")
buf_put_str :: #force_inline proc(b: ^strings.Builder, s: string) -> bool {
	_, err := append(&b.buf, ..transmute([]u8)s)
	return err == nil
}

@(private = "file")
buf_put_byte :: #force_inline proc(b: ^strings.Builder, c: u8) -> bool {
	_, err := append(&b.buf, c)
	return err == nil
}

@(private = "file")
write_escaped_markup :: proc(b: ^strings.Builder, s: string, attr: bool) -> bool {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '&':
			if !buf_put_str(b, "&amp;") { return false }
		case '<':
			if !buf_put_str(b, "&lt;") { return false }
		case '>':
			if !buf_put_str(b, "&gt;") { return false }
		case '"':
			if attr {
				if !buf_put_str(b, "&quot;") { return false }
			} else {
				if !buf_put_byte(b, '"') { return false }
			}
		case:
			if !buf_put_byte(b, s[i]) { return false }
		}
	}
	return true
}

@(private = "file")
Markup_Frame :: struct {
	key_idx: tape.Node_Index,
	cursor:  Elem_Cursor,
	rawtext: bool,
}

@(private = "file")
emit_closing_tag :: proc(b: ^strings.Builder, doc: ^tape.Document, key_idx: tape.Node_Index, scratch_k: ^[dynamic]u8) -> bool {
	tag_str, tst := tape.decode_text_into(doc, key_idx, scratch_k)
	if tst != .Ok {
		return false
	}
	return buf_put_str(b, "</") && buf_put_str(b, tag_str) && buf_put_byte(b, '>')
}

@(private = "file")
markup_open_elem :: proc(
	b: ^strings.Builder,
	doc: ^tape.Document,
	key_idx: tape.Node_Index,
	val_idx: tape.Node_Index,
	is_html: bool,
	scratch_k: ^[dynamic]u8,
	scratch_v: ^[dynamic]u8,
) -> (
	frame: Markup_Frame,
	pushed: bool,
	ok: bool,
) {
	tag_str, tst := tape.decode_text_into(doc, key_idx, scratch_k)
	if tst != .Ok {
		return {}, false, false
	}
	void_elem := is_html && is_html_void_tag(tag_str)
	rawtext := is_html && is_html_rawtext_tag(tag_str)

	if !buf_put_byte(b, '<') || !buf_put_str(b, tag_str) {
		return {}, false, false
	}
	for f in tape.facts_of(doc, val_idx) {
		if f.kind != .Attribute {
			continue
		}
		kt, vt := tape.attribute(doc, f)
		aname, nst := tape.decode_text_into(doc, kt, scratch_k)
		if nst != .Ok { return {}, false, false }
		aval, vst := tape.decode_text_into(doc, vt, scratch_v)
		if vst != .Ok { return {}, false, false }
		if !buf_put_byte(b, ' ') || !buf_put_str(b, aname) || !buf_put_str(b, `="`) {
			return {}, false, false
		}
		if !write_escaped_markup(b, aval, true) || !buf_put_byte(b, '"') {
			return {}, false, false
		}
	}

	if void_elem {
		return {}, false, buf_put_byte(b, '>')
	}

	vnode := doc.nodes[val_idx]
	if vnode.kind == .Null {
		if !is_html {
			return {}, false, buf_put_str(b, "/>")
		}
		if !buf_put_byte(b, '>') {
			return {}, false, false
		}
		return {}, false, emit_closing_tag(b, doc, key_idx, scratch_k)
	}

	if !buf_put_byte(b, '>') {
		return {}, false, false
	}
	if vnode.kind == .Object {
		return Markup_Frame{
			key_idx = key_idx,
			cursor  = {cur = val_idx + 1, end = tape.node_after(doc, val_idx), arr_key = tape.NO_NODE},
			rawtext = rawtext,
		}, true, true
	}
	if vnode.kind < .Array {
		ts, dok := decode_scalar_into(doc, val_idx, scratch_v)
		if !dok {
			return {}, false, false
		}
		if rawtext {
			if !buf_put_str(b, ts) { return {}, false, false }
		} else {
			if !write_escaped_markup(b, ts, false) { return {}, false, false }
		}
	}
	return {}, false, emit_closing_tag(b, doc, key_idx, scratch_k)
}

@(private = "file")
serialize_elem_markup :: proc(
	b: ^strings.Builder,
	h: ^query.Heap,
	doc: ^tape.Document,
	root_key: tape.Node_Index,
	root_val: tape.Node_Index,
	is_html: bool,
	scratch_k: ^[dynamic]u8,
	scratch_v: ^[dynamic]u8,
	req: query.Embed_Run_Request,
) -> query.Embed_End {
	max_depth := query.depth_limit(h)
	alloc := query.heap_allocator(h)
	stack: [dynamic]Markup_Frame
	stack.allocator = alloc
	defer delete(stack)

	rf, pushed, ok := markup_open_elem(b, doc, root_key, root_val, is_html, scratch_k, scratch_v)
	if !ok { return fail_mem(h) }
	if !pushed { return .Done }
	if _, aerr := append(&stack, rf); aerr != nil { return fail_mem(h) }

	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		step, child_key, child_val, send := next_elem_child(doc, &top.cursor, req)
		if send != .Done { return send }
		switch step {
		case .Text:
			ts, dok := decode_scalar_into(doc, child_val, scratch_v)
			if !dok { return fail_mem(h) }
			wrote := buf_put_str(b, ts) if top.rawtext else write_escaped_markup(b, ts, false)
			if !wrote { return fail_mem(h) }
		case .Child:
			if len(stack) > max_depth {
				_ = query.fail(h, .Budget, .None)
				return .Exceeded
			}
			cf, cpushed, cok := markup_open_elem(b, doc, child_key, child_val, is_html, scratch_k, scratch_v)
			if !cok { return fail_mem(h) }
			if cpushed {
				if _, aerr := append(&stack, cf); aerr != nil { return fail_mem(h) }
			}
		case .Done:
			if !emit_closing_tag(b, doc, top.key_idx, scratch_k) { return fail_mem(h) }
			_ = pop(&stack)
		}
	}
	return .Done
}

@(private = "file")
css_embed_run :: proc(_: rawptr, req: query.Embed_Run_Request, emit: query.Embed_Emit_Proc, emit_data: rawptr) -> query.Embed_End {
	prog := (^Css_Embed_Program)(req.handle)
	if prog == nil || req.h == nil {
		return .Failed
	}
	h := req.h
	d: ^query.Doc_Block
	start_node: tape.Node_Index
	mat_val := query.ABSENT
	defer query.release(h, mat_val)

	if req.input.kind == .Node {
		d = (^query.Doc_Block)(req.input.p)
		start_node = tape.Node_Index(req.input.n)
	} else if req.input.kind == .Overlay {
		mv, bd, bn, has_mat, oms := query.overlay_css_origin(h, req.input)
		if oms != .Ok {
			return embed_status_end(h)
		}
		if has_mat {
			mat_val = mv
		}
		if bd != nil && bn != tape.NO_NODE {
			d = bd
			start_node = bn
		}
	}

	opts: css.Options
	is_markup := false
	if d != nil {
		opts, is_markup = markup_hook(nil, &d.doc)
	}
	if !is_markup {
		if req.err_msg != nil {
			req.err_msg^ = "input cannot be selected with ~css(), as it is not an xml or html markup element"
			if req.err_msg_owned != nil {
				req.err_msg_owned^ = false
			}
		}
		return .Failed
	}
	if req.cancel != nil {
		opts.cancel = req.cancel
	}
	opts.no_paths = true

	alloc := query.heap_allocator(h)
	found, serr := css.select(&d.doc, start_node, &prog.sel, opts, alloc)
	if serr != nil {
		#partial switch _ in serr {
		case tape.Exceeded:
			return .Exceeded
		case runtime.Allocator_Error:
			_ = query.fail(h, .Memory, .None)
			return .Exceeded
		}
		return .Failed
	}
	defer css.destroy_found(&found)

	if found.partial {
		h.tainted = true
		return .Tainted
	}

	scratch_k: [dynamic]u8
	scratch_v: [dynamic]u8
	scratch_k.allocator = alloc
	scratch_v.allocator = alloc
	defer delete(scratch_k)
	defer delete(scratch_v)

	html_buf: strings.Builder
	html_buf.buf.allocator = alloc
	defer strings.builder_destroy(&html_buf)

	emitted: u64
	for match in found.matches {
		if step_end := embed_check_step(req); step_end != .Done {
			return step_end
		}

		v: query.Value
		st: query.Status
		emit_this := true

		switch prog.display.kind {
		case .Default:
			v, st = query.node_at(h, d, match.value)
		case .Text:
			txt, ok := tape.markup_content(&d.doc, match.value, alloc)
			if !ok { return fail_mem(h) }
			v, st = query.copy_text_origin(h, d, match.value, txt)
			delete(txt, alloc)
		case .Attr:
			emit_this = false
			facts_slice := tape.facts_of(&d.doc, match.value)
			base_fi := u32(0)
			if len(facts_slice) > 0 && len(d.doc.facts) > 0 {
				base_fi = u32((uintptr(raw_data(facts_slice)) - uintptr(raw_data(d.doc.facts))) / size_of(tape.Fact))
			}
			for f, f_off in facts_slice {
				if f.kind != .Attribute { continue }
				kt, vt := tape.attribute(&d.doc, f)
				aname, nst := tape.decode_text_into(&d.doc, kt, &scratch_k)
				if nst != .Ok { return fail_mem(h) }
				if ascii_eq_fold(aname, prog.display.attr, opts.fold) {
					v, st = query.fact_token_text_value(h, d, vt, base_fi + u32(f_off))
					emit_this = true
					break
				}
			}
		case .Json:
			if match.value == 0 || d.doc.nodes[match.value - 1].role != .Key {
				return .Failed
			}
			jend: query.Embed_End
			v, jend = css_pup_json_elem(h, &d.doc, match.value - 1, match.value, &scratch_k, &scratch_v, req)
			if jend != .Done {
				return jend
			}
			st = .Ok
		case .Html:
			if match.value == 0 || d.doc.nodes[match.value - 1].role != .Key {
				return .Failed
			}
			strings.builder_reset(&html_buf)
			if hend := serialize_elem_markup(&html_buf, h, &d.doc, match.value - 1, match.value, opts.fold, &scratch_k, &scratch_v, req); hend != .Done {
				return hend
			}
			v, st = query.copy_text_origin(h, d, match.value, strings.to_string(html_buf))
		}

		if !emit_this {
			continue
		}
		if st != .Ok {
			return embed_status_end(h)
		}
		if !emit(emit_data, v) {
			return .Stopped
		}
		emitted += 1
		if req.max_outputs > 0 && emitted >= req.max_outputs {
			return .Stopped
		}
	}
	return .Done
}
