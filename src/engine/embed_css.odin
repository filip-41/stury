package engine

import "base:intrinsics"
import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:formats/html"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import "stury:lib/query"

// `query.Embed_Provider` adapter for `~css(...)` over XML/HTML documents, including
// `pup`-style trailing display functions (`json{}`, `text{}`, `attr{name}`, `html{}`).
// Lives in `engine/` so query frontends stay decoupled from markup hooks.

@(private = "file")
Display_Kind :: enum u8 {
	Default,
	Json,
	Text,
	Attr,
	Html,
}

@(private = "file")
Display_Spec :: struct {
	kind: Display_Kind,
	attr: string, // borrowed slice of the input expression when `kind == .Attr`
}

// Splits an optional trailing `pup`-style display function (`json{}`, `text{}`, `attr{name}`, `html{}`)
// from `expr`. Returns `(expr, {kind = .Default}, -1)` when no trailing `{...}` suffix is present,
// or `err_at >= 0` on a syntax fault. Zero allocations; returned slices borrow `expr`.
@(private = "file", require_results)
split_display :: proc "contextless" (expr: string) -> (selector: string, spec: Display_Spec, err_at: int) {
	hi := len(expr)
	for hi > 0 && kernel.is_markup_ws(expr[hi - 1]) {
		hi -= 1
	}
	if hi == 0 || expr[hi - 1] != '}' {
		return expr, {kind = .Default}, -1
	}
	// An odd run of preceding backslashes escapes the trailing `}` (e.g. `.foo\}`, `.w-\{10\}`).
	bs := 0
	for i := hi - 2; i >= 0 && expr[i] == '\\'; i -= 1 {
		bs += 1
	}
	if bs & 1 != 0 {
		return expr, {kind = .Default}, -1
	}

	open := hi - 2
	for open >= 0 && expr[open] != '{' {
		if expr[open] == '}' {
			return "", {}, open
		}
		open -= 1
	}
	if open < 0 {
		return "", {}, hi - 1
	}

	fn_end := open
	fn_start := fn_end
	for fn_start > 0 {
		c := expr[fn_start - 1]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-' || c == '_' {
			fn_start -= 1
		} else {
			break
		}
	}
	if fn_start == fn_end {
		return "", {}, open
	}
	if fn_start == 0 || !kernel.is_markup_ws(expr[fn_start - 1]) {
		return "", {}, fn_start
	}

	sel_hi := fn_start
	for sel_hi > 0 && kernel.is_markup_ws(expr[sel_hi - 1]) {
		sel_hi -= 1
	}
	if sel_hi == 0 {
		return "", {}, fn_start
	}

	fn_name := expr[fn_start:fn_end]
	arg_raw := expr[open + 1 : hi - 1]
	arg_off := 0
	for arg_off < len(arg_raw) && kernel.is_markup_ws(arg_raw[arg_off]) {
		arg_off += 1
	}
	arg_hi := len(arg_raw)
	for arg_hi > arg_off && kernel.is_markup_ws(arg_raw[arg_hi - 1]) {
		arg_hi -= 1
	}
	arg := arg_raw[arg_off:arg_hi]

	kind := Display_Kind.Default
	switch {
	case spell.ascii_eq_fold(fn_name, "json"):
		kind = .Json
	case spell.ascii_eq_fold(fn_name, "text"):
		kind = .Text
	case spell.ascii_eq_fold(fn_name, "html"):
		kind = .Html
	case spell.ascii_eq_fold(fn_name, "attr"):
		if len(arg) == 0 {
			return "", {}, open + 1
		}
		for i in 0 ..< len(arg) {
			c := arg[i]
			if kernel.is_markup_ws(c) || c == '{' || c == '}' {
				return "", {}, open + 1 + arg_off + i
			}
		}
		return expr[:sel_hi], {kind = .Attr, attr = arg}, -1
	case:
		return "", {}, fn_start
	}
	if len(arg) != 0 {
		return "", {}, open + 1 + arg_off
	}
	return expr[:sel_hi], {kind = kind}, -1
}

@(private = "file")
Css_Embed_Program :: struct {
	sel:     css.Selector,
	display: Display_Spec, // `display.attr` is owned by the compile allocator when `display.kind == .Attr`
}

css_embed_provider :: proc "contextless" () -> query.Embed_Provider {
	return {
		compile      = css_embed_compile,
		destroy      = css_embed_destroy,
		compose_plan = css_embed_compose_plan,
		run          = css_embed_run,
	}
}

@(private = "file")
css_compile_fault_err :: proc(at: u64, reason: string, allocator: runtime.Allocator) -> query.Compile_Error {
	off_buf: [24]u8
	off_str := strconv.write_uint(off_buf[:], at, 10)
	msg, merr := strings.concatenate({"invalid CSS selector at offset ", off_str, ": ", reason}, allocator)
	if merr != nil {
		return {kind = .Memory, offset = int(at), message = "out of memory compiling CSS selector"}
	}
	return {
		kind          = .Syntax,
		offset        = int(at),
		message       = msg,
		message_owned = true,
		allocator     = allocator,
	}
}

@(private = "file")
css_embed_compile :: proc(req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Compile_Error) {
	sel_src, disp, err_at := split_display(req.src)
	if err_at >= 0 {
		return {}, css_compile_fault_err(u64(err_at), "Invalid selector", req.allocator)
	}
	sel, cerr := css.compile(sel_src, req.allocator)
	if cerr != nil {
		if f, is_fault := cerr.(tape.Fault); is_fault {
			return {}, css_compile_fault_err(f.at, tape.fault_rule(f).message, req.allocator)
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
css_embed_destroy :: proc(handle: rawptr, allocator: runtime.Allocator) {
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
css_embed_compose_plan :: proc(_: rawptr, _: query.Source_Demand, _: []string, allocator: runtime.Allocator) -> (query.Plan, bool) {
	return query.Plan{
		main      = query.whole_demand(facts = true, reason = .Whole_Op),
		allocator = allocator,
	}, true
}

@(private = "file")
embed_check_step :: #force_inline proc "contextless" (req: query.Embed_Run_Request) -> query.Run_End {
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
embed_status_end :: #force_inline proc "contextless" (h: ^query.Heap) -> query.Run_End {
	return .Exceeded if h.err.kind == .Memory || h.err.kind == .Budget else .Failed
}

@(private = "file")
fail_mem :: #force_inline proc(h: ^query.Heap) -> query.Run_End {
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
) -> (step: Elem_Step, key_idx, val_idx: tape.Node_Index, end: query.Run_End) {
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
	if t.kind == .True {
		return "true", true
	}
	if t.kind == .False {
		return "false", true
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
	end: query.Run_End,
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
append_markup_escaped :: proc(b: ^[dynamic]u8, s: string, attr, is_xml: bool) -> bool {
	start := 0
	for i in 0 ..< len(s) {
		esc := ""
		switch s[i] {
		case '&':  esc = "&amp;"
		case '<':  esc = "&lt;"
		case '>':  esc = "&gt;"
		case '"':  if attr { esc = "&quot;" }
		case '\r': if is_xml { esc = "&#13;" }
		case '\n': if attr && is_xml { esc = "&#10;" }
		case '\t': if attr && is_xml { esc = "&#9;" }
		}
		if len(esc) == 0 { continue }
		if i > start && jb_str(b, s[start:i]) != nil { return false }
		if jb_str(b, esc) != nil { return false }
		start = i + 1
	}
	return start == len(s) || jb_str(b, s[start:]) == nil
}

@(private = "file")
Markup_Frame :: struct {
	key_idx: tape.Node_Index,
	cursor:  Elem_Cursor,
	rawtext: bool,
}

@(private = "file")
emit_closing_tag :: proc(b: ^[dynamic]u8, doc: ^tape.Document, key_idx: tape.Node_Index, scratch_k: ^[dynamic]u8) -> bool {
	tag_str, tst := tape.decode_text_into(doc, key_idx, scratch_k)
	if tst != .Ok {
		return false
	}
	return jb_str(b, "</") == nil && jb_str(b, tag_str) == nil && jb_byte(b, '>') == nil
}

@(private = "file")
markup_open_elem :: proc(
	b: ^[dynamic]u8,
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
	void_elem := is_html && html.is_void_ci(tag_str)
	rawtext := is_html && html.is_raw_ci(tag_str)

	if jb_byte(b, '<') != nil || jb_str(b, tag_str) != nil {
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
		if jb_byte(b, ' ') != nil || jb_str(b, aname) != nil || jb_str(b, `="`) != nil {
			return {}, false, false
		}
		if !append_markup_escaped(b, aval, true, !is_html) || jb_byte(b, '"') != nil {
			return {}, false, false
		}
	}

	if void_elem {
		return {}, false, jb_byte(b, '>') == nil
	}

	vnode := doc.nodes[val_idx]
	if vnode.kind == .Null {
		if !is_html {
			return {}, false, jb_str(b, "/>") == nil
		}
		if jb_byte(b, '>') != nil {
			return {}, false, false
		}
		return {}, false, emit_closing_tag(b, doc, key_idx, scratch_k)
	}

	if jb_byte(b, '>') != nil {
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
			if jb_str(b, ts) != nil { return {}, false, false }
		} else {
			if !append_markup_escaped(b, ts, false, !is_html) { return {}, false, false }
		}
	}
	return {}, false, emit_closing_tag(b, doc, key_idx, scratch_k)
}

@(private = "file")
serialize_elem_markup :: proc(
	b: ^[dynamic]u8,
	h: ^query.Heap,
	doc: ^tape.Document,
	root_key: tape.Node_Index,
	root_val: tape.Node_Index,
	is_html: bool,
	scratch_k: ^[dynamic]u8,
	scratch_v: ^[dynamic]u8,
	req: query.Embed_Run_Request,
) -> query.Run_End {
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
			wrote := jb_str(b, ts) == nil if top.rawtext else append_markup_escaped(b, ts, false, !is_html)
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
css_embed_run :: proc(req: query.Embed_Run_Request, emit: query.Emit_Proc, emit_data: rawptr) -> query.Run_End {
	prog := (^Css_Embed_Program)(req.handle)
	if prog == nil || req.h == nil {
		return .Failed
	}
	if _, bok := query.embed_step_budget(req.steps_remaining); !bok {
		return .Exceeded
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
		mv, bd, bn, oms := query.overlay_doc_origin(h, req.input)
		if oms != .Ok {
			return embed_status_end(h)
		}
		mat_val = mv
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
	if req.steps_remaining != nil {
		opts.budget.steps = req.steps_remaining^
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

	html_buf: [dynamic]u8
	html_buf.allocator = alloc
	defer delete(html_buf)

	is_html := d.doc.format != nil && d.doc.format.options == .Html
	wrap := query.Embed_Emit_Limit{emit = emit, emit_data = emit_data, max_outputs = req.max_outputs}
	emit_match_node :: proc(
		node: tape.Node_Index, h: ^query.Heap, d: ^query.Doc_Block, prog: ^Css_Embed_Program,
		opts: css.Options, is_html: bool, req: query.Embed_Run_Request, wrap: ^query.Embed_Emit_Limit,
		scratch_k, scratch_v, html_buf: ^[dynamic]u8,
	) -> query.Run_End {
		if step_end := embed_check_step(req); step_end != .Done {
			return step_end
		}
		v: query.Value
		st: query.Status
		emit_this := true
		switch prog.display.kind {
		case .Default:
			v, st = query.node_at(h, d, node)
		case .Text:
			txt, mst := tape.markup_content(&d.doc, node, query.heap_allocator(h))
			if mst != .Ok { return fail_mem(h) }
			v, st = query.copy_text_origin(h, d, node, txt)
			delete(txt, query.heap_allocator(h))
		case .Attr:
			emit_this = false
			facts_slice := tape.facts_of(&d.doc, node)
			base_fi := tape.facts_base_index(&d.doc, facts_slice)
			for f, f_off in facts_slice {
				if f.kind != .Attribute { continue }
				kt, vt := tape.attribute(&d.doc, f)
				aname, nst := tape.decode_text_into(&d.doc, kt, scratch_k)
				if nst != .Ok { return fail_mem(h) }
				matched := spell.ascii_eq_fold(aname, prog.display.attr) if opts.fold else aname == prog.display.attr
				if matched {
					v, st = query.fact_token_text_value(h, d, vt, base_fi + u32(f_off))
					emit_this = true
					break
				}
			}
		case .Json:
			key_idx, kok := tape.element_key(&d.doc, node)
			if !kok { return .Failed }
			jend: query.Run_End
			v, jend = css_pup_json_elem(h, &d.doc, key_idx, node, scratch_k, scratch_v, req)
			if jend != .Done { return jend }
			st = .Ok
		case .Html:
			key_idx, kok := tape.element_key(&d.doc, node)
			if !kok { return .Failed }
			clear(html_buf)
			if hend := serialize_elem_markup(html_buf, h, &d.doc, key_idx, node, is_html, scratch_k, scratch_v, req); hend != .Done {
				return hend
			}
			v, st = query.copy_text_origin(h, d, node, string(html_buf[:]))
		}
		if !emit_this { return .Done }
		if st != .Ok { return embed_status_end(h) }
		return .Done if query.embed_emit_limited(wrap, v) else .Stopped
	}
	for match in found.matches {
		if d.doc.nodes[match.value].kind == .Array {
			end_n := tape.node_after(&d.doc, match.value)
			for elem := match.value + 1; elem < end_n; elem = tape.node_after(&d.doc, elem) {
				if r := emit_match_node(elem, h, d, prog, opts, is_html, req, &wrap, &scratch_k, &scratch_v, &html_buf); r != .Done {
					return r
				}
			}
		} else if r := emit_match_node(match.value, h, d, prog, opts, is_html, req, &wrap, &scratch_k, &scratch_v, &html_buf); r != .Done {
			return r
		}
	}
	return .Done
}
