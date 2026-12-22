package html

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Token-level HTML5 emission primitives shared by streaming and EOF tree emission:
// `Emitter`, single/multi-piece text emission, key/attribute/namespace token encoding, and whitespace/comment helpers.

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
	give(e, on, .Object, .Value, lo, n, 0, tag)
	if e.stopped {
		return false
	}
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

@(private = "file", cold)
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
		if handled, cont := emit_single_text_infer(e, on, Span{lo = lo, n = u32(hi - lo)}); handled {
			return cont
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
		imp := implied_of(n.tag)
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
keeps_space_tag :: #force_inline proc "contextless" (ns: Namespace, tag: Tag) -> bool {
	return ns == .Html && (tag == .Pre || tag == .Listing || tag == .Textarea)
}

// Known HTML containers where horizontal spaces between sibling elements (e.g. `<p><b>x</b> <i>y</i></p>`)
// are visually significant. Excludes custom/XML tags (`.Other`) and structural layout containers.
@(private)
is_inline_ws_parent :: #force_inline proc "contextless" (node: ^Tree_Node) -> bool {
	if node.ns != .Html || node.tag == .Other {
		return false
	}
	#partial switch node.tag {
	case .Html, .Head, .Table, .Tbody, .Thead, .Tfoot, .Tr, .Colgroup, .Frameset, .Select, .Optgroup, .Datalist:
		return false
	}
	return true
}

@(private)
text_has_bytes :: proc "contextless" (t: ^Html_Tree, n: u32) -> bool {
	node := tree_node(t, n)
	for p := node.a;; p = t.pieces[p].next {
		if t.pieces[p].span.n > 0 {
			return true
		}
		if p == node.b {
			break
		}
	}
	return false
}

// Reports whether text node `n` carries significant content inside a mixed container:
// - inside preformatted (`keeps`) elements: any non-empty text (including whitespace/newlines);
// - between sibling elements in HTML content containers (`inline_ws`): any non-empty text without `\n`/`\r`;
// - otherwise: any non-space byte (`has_char`).
@(private)
text_is_significant :: proc(t: ^Html_Tree, n: u32, keeps, inline_ws: bool) -> bool {
	if !keeps && !inline_ws {
		return has_char(t, n)
	}
	node := tree_node(t, n)
	has_byte := false
	has_nl := false
	for p := node.a;; p = t.pieces[p].next {
		s := t.pieces[p].span
		if s.flags & DECODED == {} {
			for c in t.src[s.lo:s.lo + u64(s.n)] {
				has_byte = true
				if !is_space(c) {
					return true
				}
				if c == '\n' || c == '\r' {
					has_nl = true
				}
			}
		} else {
			text := decoded(t, s, 0)
			if t.oom {
				return false
			}
			for c in transmute([]u8)text {
				has_byte = true
				if !is_space(c) {
					return true
				}
				if c == '\n' || c == '\r' {
					has_nl = true
				}
			}
		}
		if p == node.b {
			break
		}
	}
	return has_byte && (keeps || !has_nl)
}

@(private)
text_has_newline :: proc(t: ^Html_Tree, n: u32) -> bool {
	node := tree_node(t, n)
	for p := node.a;; p = t.pieces[p].next {
		s := t.pieces[p].span
		if s.flags & DECODED == {} {
			for c in t.src[s.lo:s.lo + u64(s.n)] {
				if c == '\n' || c == '\r' {
					return true
				}
			}
		} else {
			text := decoded(t, s, 0)
			if t.oom {
				return false
			}
			for c in transmute([]u8)text {
				if c == '\n' || c == '\r' {
					return true
				}
			}
		}
		if p == node.b {
			break
		}
	}
	return false
}

@(private)
has_char :: proc(t: ^Html_Tree, n: u32) -> bool {
	node := tree_node(t, n)
	for p := node.a;; p = t.pieces[p].next {
		s := t.pieces[p].span
		if s.flags & DECODED == {} {
			for c in t.src[s.lo:s.lo + u64(s.n)] {
				if !is_space(c) {
					return true
				}
			}
		} else {
			text := decoded(t, s, 0)
			if t.oom {
				return false
			}
			for c in transmute([]u8)text {
				if !is_space(c) {
					return true
				}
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
