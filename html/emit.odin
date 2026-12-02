package html

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Emits an `Html_Tree` into any hook (`Builder`, `Finder`, `Scanner`, `Checker`, etc.) in document preorder,
// keeping zero native recursion and respecting every hook capability (`.Rooms`, `.Levels`, `.Skips`, `.Keeps`,
// `.Unspelled`, `Budget.steps`, cooperative stop/cancel).

#assert(int(Namespace.Html) == int(tape.Known_Namespace.Html))
#assert(int(Namespace.Svg) == int(tape.Known_Namespace.Svg))
#assert(int(Namespace.Math) == int(tape.Known_Namespace.Mathml))

@(private)
CONTAINER_ROOT :: max(u64) - 1

@(private)
Emitter :: struct($H: typeid, $LAX: bool) {
	t:           ^Html_Tree,
	h:           ^H,
	regs:        hook.Regs,
	spec:        Tree_Spec,
	keep_state:  ^Kept,
	run:         [dynamic]Span,
	stopped:     bool,
	no_memory:   bool,
	wide:        bool,
	hi:          u64,
	fault_at:    u64,
	steps:       u64,
	open_depth:  int, // open containers currently held by outer or kept hook
	held_levels: int, // outer or kept hook's levels capacity
	rooms:       uintptr,
	mute:        u64, // > 0 when skipping current container (1-based `open_at`, `max(u64)` for `.Rest`)
	mute_end:    bool,
	skip_value:  bool,
	keep:        u64, // > 0 when delegating container to `.Keeps` inner hook
	keep_stubs:  bool,
	infer:       bool,
}

@(private)
emit_tree_walk :: proc(
	t: ^Html_Tree,
	tree_spec: Tree_Spec,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	steps: u64,
	keep_state: ^Kept,
	$LAX: bool,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> u64 {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	infer := false
	if xo, is_xml := opts.format.(tape.Xml_Options); is_xml {
		infer = xo.infer
	}
	e := Emitter(H, LAX) {
		t          = t,
		h          = h,
		regs       = regs^,
		spec       = tree_spec,
		keep_state = keep_state,
		steps      = steps,
		infer      = infer,
	}
	e.run.allocator = t.ctx.allocator
	defer delete(e.run)
	when .Levels in C {
		e.held_levels = hook.levels_held(h)
	}
	when .Rooms in C {
		e.rooms = hook.rooms_end(h)
	}
	defer regs^ = e.regs

	emit_tree(&e, on)

	if e.wide {
		return u64(hook.walk_result(e.fault_at, u8(tape.Fault_Kind.Too_Wide)))
	}
	if e.no_memory {
		return u64(hook.walk_result(e.hi, hook.WALK_NO_MEMORY))
	}
	if e.stopped {
		return u64(hook.steps_result(hook.walk_result(e.hi, hook.WALK_STOPPED), e.steps))
	}
	return u64(hook.walk_result(u64(len(t.src)), 0))
}

@(private)
emit_tree :: proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) {
	t := e.t
	top := DOCUMENT
	if e.spec == .Fragment {
		top = tree_node(t, DOCUMENT).first
	}
	parent := top
	child := tree_node(t, top).first
	prev, opening := false, true
	for !e.stopped {
		when !LAX {
			if e.mute == max(u64) {
				flush_kept_open(e)
				return
			}
		}
		next, shut := emit_content(e, on, parent, child, prev, opening, top)
		if e.stopped {
			return
		}
		if next == 0 {
			if !shut {
				lo := u64(len(t.src)) if parent == top else tree_node(t, parent).end
				tag := CONTAINER_ROOT if parent == top else u64(parent)
				_ = emit_close(e, on, tag, lo)
				if e.stopped {
					return
				}
				if e.keep_state != nil && parent != top {
					if ko := &e.keep_state.open; len(ko) > 0 && ko[len(ko) - 1].tag == tag {
						entry := pop(ko)
						if _, err := append(&e.keep_state.ends, tape.Html_End{node = entry.node, end = lo}); err != nil {
							e.keep_state.oom = true
							e.no_memory = true
							e.stopped = true
							return
						}
					}
				}
			}
			if parent == top {
				return
			}
			child, parent = tree_node(t, parent).next, tree_node(t, parent).parent
			prev, opening = true, false
			continue
		}
		if !emit_element(e, on, next, parent == top, tree_node(t, parent).ns) {
			child, prev, opening = tree_node(t, next).next, true, false
			continue
		}
		parent, child = next, tree_node(t, next).first
		prev, opening = false, true
	}
}

@(private)
emit_content :: proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	parent, from: u32,
	prev, opening: bool,
	top: u32,
) -> (next: u32, shut: bool) {
	t := e.t
	if e.mute != 0 {
		count_skipped_children(e, from)
		return 0, false
	}
	end := from
	last_text := u32(0)
	for end != 0 && tree_node(t, end).kind != .Element {
		if tree_node(t, end).kind == .Text && has_char(t, end) {
			last_text = end
		}
		end = tree_node(t, end).next
	}
	if opening && parent != top && end != 0 {
		if !give_open(e, on, parent, end, top) {
			return 0, true
		}
		if e.mute != 0 {
			when !LAX {
				if e.mute == max(u64) {
					flush_kept_open(e)
					return 0, true
				}
			}
			count_skipped_children(e, end)
			return 0, false
		}
	}
	lead := head_end(e, from, end) if opening && parent == top else max(u32)
	seen := last_text == 0
	text_seen := false
	next_line := !prev
	for k := from; k != end; k = tree_node(t, k).next {
		if k == lead {
			if !give_open(e, on, parent, end, top) {
				return 0, true
			}
			if e.mute != 0 {
				when !LAX {
					if e.mute == max(u64) {
						flush_kept_open(e)
						return 0, true
					}
				}
				count_skipped_children(e, end)
				return 0, false
			}
		}
		n := tree_node(t, k)
		switch n.kind {
		case .Text:
			if k == last_text {
				seen = true
				text_seen = true
			} else if !text_seen && last_text != 0 && has_char(t, k) {
				text_seen = true
			}
		case .Comment:
			foot := end == 0 && seen && !opening
			role := tape.Role.Comment_Foot if foot else .Comment
			if prev && !text_seen {
				if !next_line && newline_before(t.src, n.lo) {
					next_line = true
				}
				if !next_line {
					role = .Comment_Inline
				}
			}
			n_hi := node_hi(n)
			nm := node_name(n)
			if give_fact(e, on, .Plain, role, n.lo, n_hi - n.lo, markers(n.lo, n_hi, nm.lo, nm.lo + u64(nm.n))) == .Stop {
				return 0, true
			}
			if has_newline(t.src[n.lo:n_hi]) {
				next_line = true
			}
		case .Instruction:
			foot := end == 0 && seen && !opening
			role := tape.Role.Instruction_Foot if foot else .Instruction
			data := t.pieces[n.a].span
			n_hi := node_hi(n)
			nm := node_name(n)
			body_end := data.lo + u64(data.n) if data.n > 0 else nm.lo + u64(nm.n)
			if give_fact(e, on, .Plain, role, n.lo, n_hi - n.lo, markers(n.lo, n_hi, nm.lo, body_end)) == .Stop {
				return 0, true
			}
		case .Doctype:
			if give_fact(e, on, .Plain, .Doctype, n.lo, node_hi(n) - n.lo) == .Stop {
				return 0, true
			}
		case .Document, .Element:
		}
	}
	if lead == end {
		if !give_open(e, on, parent, end, top) {
			return 0, true
		}
		if e.mute != 0 {
			when !LAX {
				if e.mute == max(u64) {
					flush_kept_open(e)
					return 0, true
				}
			}
			count_skipped_children(e, end)
			return 0, false
		}
	}
	if last_text != 0 {
		if give(e, on, .String, .Key, tree_node(t, last_text).lo, 0, tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY) == .Stop {
			return 0, true
		}
		if !text_value(e, on, from, end, 0, tree_node(t, parent).end if parent != top else max(u64)) {
			return 0, true
		}
	}
	return end, false
}

@(private)
head_end :: proc(e: ^Emitter($H, $LAX), from, end: u32) -> u32 {
	lead := from
	for k := from; k != end; k = tree_node(e.t, k).next {
		kn := tree_node(e.t, k)
		next := kn.next
		if kn.kind == .Doctype {
			lead = next
		} else if next != 0 {
			k_hi := node_hi(kn)
			if tree_node(e.t, next).lo > k_hi && kernel.count_byte(e.t.src[k_hi:tree_node(e.t, next).lo], '\n') > 1 {
				lead = next
			}
		}
	}
	return lead
}

@(private)
give_open :: #force_inline proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	parent, end, top: u32,
) -> bool {
	lo, n: u64
	if parent == top {
		lo = tree_node(e.t, end).lo if end != 0 && e.spec == .Document else 0
	} else {
		p := tree_node(e.t, parent)
		lo, n = p.lo, node_hi(p) - p.lo
	}
	tag := CONTAINER_ROOT if parent == top else u64(parent)
	prev_c := e.regs.c
	a := give(e, on, .Object, .Value, lo, n, 0, tag)
	if e.stopped {
		return false
	}
	_ = a
	if e.keep_state != nil && parent != top && e.regs.c > prev_c {
		if _, err := append(&e.keep_state.open, Open_Entry{tag = tag, node = tape.Node_Index(e.regs.b >> 32)}); err != nil {
			e.keep_state.oom = true
			e.no_memory = true
			e.stopped = true
			return false
		}
	}
	return true
}

@(private)
emit_element :: proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	n: u32,
	at_root: bool,
	parent_ns: Namespace,
) -> bool {
	t := e.t
	node := tree_node(t, n)
	key := key_of(t, node)
	key_action := give(e, on, key.kind, key.role, key.lo, u64(key.n), key.spelling)
	if e.stopped {
		return false
	}
	_ = key_action
	has_xmlns := false
	for a in t.attrs[node.a:][:node.b] {
		if !has_xmlns && a.name.n == 5 && string(t.src[a.name.lo:][:5]) == "xmlns" {
			has_xmlns = true
		}
		tok, ok := attribute_token_of(t.src, node.ns, a)
		if !ok {
			e.fault_at = a.name.lo
			e.wide = true
			e.stopped = true
			return false
		}
		if give_fact(e, on, tok.kind, tok.role, tok.lo, u64(tok.n), tok.spelling) == .Stop {
			return false
		}
	}
	if at_root || node.ns != parent_ns || has_xmlns || name_has_colon(t, node) {
		if give_fact(e, on, .Plain, .Namespace, node.lo, 0, u16(node.ns)) == .Stop {
			return false
		}
	}
	if .Has_Elem in node.flags {
		// If `skip_value` skipped this `.Object` at its key, either count its steps (when `LAX`) and jump over its
		// subtree without emitting its tokens or closing `.End`, or traverse when `mute == 0`.
		if e.skip_value || e.mute != 0 {
			when LAX {
				if e.skip_value {
					e.skip_value = false
					count_skipped_objects(e, n)
					return false
				}
			}
			if e.skip_value {
				e.skip_value = false
				return false
			}
		}
		return true
	}
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	if node.first == 0 {
		when .Skips in C {
			if e.skip_value {
				e.skip_value = false
				return false
			}
		}
		empty_at := node.lo if .Implied in node.flags else node_hi(node)
		_ = give(e, on, .Null, .Value, empty_at, 0, 0)
		return false
	}
	first := tree_node(t, node.first)
	if first.kind == .Text && first.next == 0 && first.a == first.b {
		when .Skips in C {
			if e.skip_value {
				e.skip_value = false
				return false
			}
		}
		_ = emit_single_text(e, on, first)
		return false
	}
	for c := node.first; c != 0; c = tree_node(t, c).next {
		child := tree_node(t, c)
		#partial switch child.kind {
		case .Comment:
			c_hi := node_hi(child)
			cn := node_name(child)
			if give_fact(e, on, .Plain, .Comment_Foot, child.lo, c_hi - child.lo, markers(child.lo, c_hi, cn.lo, cn.lo + u64(cn.n))) == .Stop {
				return false
			}
		case .Instruction:
			data := t.pieces[child.a].span
			c_hi := node_hi(child)
			cn := node_name(child)
			body_end := data.lo + u64(data.n) if data.n > 0 else cn.lo + u64(cn.n)
			if give_fact(e, on, .Plain, .Instruction_Foot, child.lo, c_hi - child.lo, markers(child.lo, c_hi, cn.lo, body_end)) == .Stop {
				return false
			}
		}
	}
	when .Skips in C {
		if e.skip_value {
			e.skip_value = false
			return false
		}
	}
	empty_at := node.lo if .Implied in node.flags else node_hi(node)
	_ = text_value(e, on, node.first, 0, empty_at, node.end)
	return false
}

@(private, cold)
emit_single_text_infer :: #force_no_inline proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	s: Span,
) -> (handled, cont: bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	tok := tape.infer_token(raw_data(e.t.src), s.lo, s.n)
	if tok.kind == .True || tok.kind == .False {
		return true, give(e, on, tok.kind, .Value, s.lo, u64(s.n), 0) != .Stop
	}
	if tok.kind == .Number {
		sp := u16(0) if .Unspelled in C else tok.spelling
		return true, give(e, on, .Number, .Value, s.lo, u64(s.n), sp) != .Stop
	}
	return false, true
}

@(private)
emit_single_text :: #force_inline proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	n: ^Tree_Node,
) -> bool {
	s := e.t.pieces[n.a].span
	decoded_any := s.flags & DECODED != {}
	if intrinsics.expect(e.infer, false) && !decoded_any && s.n > 0 {
		if handled, cont := emit_single_text_infer(e, on, s); handled {
			return cont
		}
	}
	spelling := u16(0)
	if decoded_any {
		spelling = tape.SPELLING_DECODE | tape.SPELLING_LAX | u16(s.mode) << TEXT_MODE_SHIFT
	}
	if .Moved in n.flags {
		spelling |= TEXT_FROZEN
	}
	return give(e, on, .Plain, .Value, s.lo, u64(s.n), spelling) != .Stop
}

@(private)
text_value :: proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	from, end: u32,
	empty_at, limit: u64,
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	t := e.t
	if from != end {
		first := tree_node(t, from)
		if first.kind == .Text && first.next == end && first.a == first.b {
			return emit_single_text(e, on, first)
		}
	}
	clear(&e.run)
	lo, hi := empty_at, empty_at
	decoded_any := false
	has_misc := false
	frozen := false
	for k := from; k != end; k = tree_node(t, k).next {
		n := tree_node(t, k)
		if n.kind != .Text {
			has_misc = true
			continue
		}
		frozen ||= .Moved in n.flags
		for p := n.a;; p = t.pieces[p].next {
			s := t.pieces[p].span
			if len(e.run) == 0 {
				lo, hi = s.lo, s.lo
			}
			lo, hi = min(lo, s.lo), max(hi, s.lo + u64(s.n))
			decoded_any ||= s.flags & DECODED != {}
			if _, err := append(&e.run, s); err != nil {
				e.no_memory = true
				e.stopped = true
				return false
			}
			if p == n.b {
				break
			}
		}
	}
	if len(e.run) == 0 {
		// Empty leaf HTML element (no text runs, no child elements) emits `.Null`.
		return give(e, on, .Null, .Value, empty_at, 0, 0) != .Stop
	}
	if lo < limit && hi > limit {
		hi = 0
		for s in e.run {
			if s.lo < limit {
				hi = max(hi, s.lo + u64(s.n))
			}
		}
	}
	if e.infer && len(e.run) == 1 && !decoded_any && !has_misc && hi > lo {
		tok := tape.infer_token(raw_data(t.src), lo, u32(hi - lo))
		if tok.kind == .True || tok.kind == .False {
			return give(e, on, tok.kind, .Value, lo, hi - lo, 0) != .Stop
		}
		if tok.kind == .Number {
			sp := u16(0) if .Unspelled in C else tok.spelling
			return give(e, on, .Number, .Value, lo, hi - lo, sp) != .Stop
		}
	}
	spelling := u16(0)
	if len(e.run) > 1 {
		spelling = tape.SPELLING_DECODE | tape.SPELLING_LAX | TEXT_PIECES
		if k := e.keep_state; k != nil && e.mute == 0 {
			_, err := append(&k.texts, tape.Html_Text{lo = lo, first = u32(len(k.pieces)), count = u32(len(e.run))})
			rerr := reserve(&k.pieces, len(k.pieces) + len(e.run))
			if err != nil || rerr != nil {
				k.oom = true
				e.no_memory = true
				e.stopped = true
				return false
			}
			for s in e.run {
				if _, perr := append(&k.pieces, to_html_span(s)); perr != nil {
					k.oom = true
					e.no_memory = true
					e.stopped = true
					return false
				}
			}
		}
	} else if decoded_any {
		spelling = tape.SPELLING_DECODE | tape.SPELLING_LAX
	}
	if spelling != 0 {
		spelling |= u16(e.run[0].mode) << TEXT_MODE_SHIFT
	}
	if frozen {
		spelling |= TEXT_FROZEN
	}
	return give(e, on, .Plain, .Value, lo, hi - lo, spelling) != .Stop
}

@(private)
key_of :: proc(t: ^Html_Tree, n: ^Tree_Node) -> tape.Token {
	if n.name_n == 0 {
		imp, _ := implied_of(n.tag)
		return {
			lo       = n.lo,
			n        = 0,
			kind     = .String,
			role     = .Key,
			spelling = tape.SPELLING_DECODE | KEY_TABLE | u16(imp) << KEY_IMPLIED_SHIFT,
		}
	}
	nm := node_name(n)
	spelling := u16(n.ns) << KEY_NS_SHIFT
	if n.flags & {.Implied, .Cloned, .Moved} != {} {
		spelling |= KEY_FROZEN
	}
	key := tape.Token{lo = nm.lo, n = nm.n, kind = .String, role = .Key}
	if n.ns == .Svg {
		i := foreign_of(raw_data(t.src)[nm.lo:], nm.n)
		if nm.flags & {.Nul, .Invalid} == {} && .Svg_Element in FOREIGN_NAMES[i].kinds {
			key.spelling = spelling | tape.SPELLING_DECODE | KEY_TABLE
			return key
		}
	}
	if n.tag != .Other && int(nm.n) != len(TAG_NAMES[n.tag]) {
		key.spelling = spelling | tape.SPELLING_DECODE | KEY_TABLE
		return key
	}
	key.spelling = spelling | name_spelling(nm.flags)
	return key
}

@(private)
attribute_token_of :: proc "contextless" (src: []u8, ns: Namespace, a: Attribute) -> (tok: tape.Token, ok: bool) {
	lo := a.name.lo
	name_hi := lo + u64(a.name.n)
	hi := name_hi
	has_val := a.value.lo > name_hi
	if has_val {
		end_pos := a.value.lo + u64(a.value.n)
		q := src[a.value.lo - 1]
		if (q == '"' || q == '\'') && end_pos < u64(len(src)) && src[end_pos] == q {
			hi = end_pos + 1
		} else {
			hi = end_pos
		}
	}
	if hi - lo > u64(max(u32)) {
		return {}, false
	}
	marks: tape.Fact_Marks
	if has_val && a.value.flags & {.Ref, .Nul, .Cr, .Invalid} != {} {
		marks += {.Decodes}
	}
	fmt_bits: u8
	if ns != .Html && a.name.flags & {.Nul, .Invalid} == {} {
		kinds := FOREIGN_NAMES[foreign_of(raw_data(src)[lo:], a.name.n)].kinds
		if (.Svg_Attribute in kinds && ns == .Svg) || (.Math_Attribute in kinds && ns == .Math) {
			marks += {.Name_Decodes}
			fmt_bits = u8(ns) << 4 | 0x80
		}
	}
	if .Name_Decodes not_in marks && a.name.flags & {.Upper, .Nul, .Invalid} != {} {
		marks += {.Name_Decodes}
	}
	if fmt_bits != 0 {
		marks = transmute(tape.Fact_Marks)(transmute(u8)marks | fmt_bits)
	}
	return tape.attribute_token(lo, u32(hi - lo), int(a.name.n), marks)
}

@(private)
name_has_colon :: proc "contextless" (t: ^Html_Tree, n: ^Tree_Node) -> bool {
	if n.tag != .Other || n.name_n == 0 {
		return false
	}
	nm := node_name(n)
	for b in t.src[nm.lo:][:nm.n] {
		if b == ':' {
			return true
		}
	}
	return false
}

@(private)
markers :: proc "contextless" (lo, hi, body_lo, body_hi: u64) -> u16 {
	if body_lo < lo || body_hi > hi || body_lo > body_hi {
		return 0
	}
	return tape.fact_spelling(u8(min(body_lo - lo, 255)), u8(min(hi - body_hi, 255)))
}

@(private)
has_char :: proc(t: ^Html_Tree, n: u32) -> bool {
	node := tree_node(t, n)
	for p := node.a;; p = t.pieces[p].next {
		s := t.pieces[p].span
		text := t.src[s.lo:s.lo + u64(s.n)] if s.flags & DECODED == {} else transmute([]u8)decoded(t, s, 0)
		for c in text {
			if !is_space(c) {
				return true
			}
		}
		if p == node.b {
			break
		}
	}
	return false
}

@(private)
newline_before :: proc "contextless" (src: []u8, at: u64) -> bool {
	lo := at
	for lo > 0 && is_space(src[lo - 1]) {
		lo -= 1
		if src[lo] == '\n' {
			return true
		}
	}
	return false
}

@(private)
has_newline :: proc "contextless" (b: []u8) -> bool {
	for c in b {
		if c == '\n' {
			return true
		}
	}
	return false
}
