package html

import "base:intrinsics"
import "base:runtime"

// HTML5 tree-construction stack operations, scope checks, element/text insertion, and attribute helpers.

@(private)
current :: #force_inline proc(t: ^Html_Tree) -> u32 {
	return t.stack[len(t.stack) - 1]
}

@(private)
current_node :: #force_inline proc(t: ^Html_Tree) -> ^Tree_Node {
	return tree_node(t, t.stack[len(t.stack) - 1])
}

@(private)
clear_frameset_ok :: #force_inline proc "contextless" (t: ^Html_Tree) {
	if t.frameset_ok {
		t.frameset_ok = false
		t.close_gen += 1
	}
}

@(private)
stack_track_push_node :: #force_inline proc "contextless" (t: ^Html_Tree, node: ^Tree_Node) {
	if node.ns == .Html {
		t.tag_counts[node.tag] += 1
		t.open_tags += {node.tag}
	}
}

@(private)
stack_track_pop_node :: #force_inline proc "contextless" (t: ^Html_Tree, node: ^Tree_Node) {
	if node.ns == .Html {
		c := t.tag_counts[node.tag]
		if c <= 1 {
			t.tag_counts[node.tag] = 0
			t.open_tags -= {node.tag}
		} else {
			t.tag_counts[node.tag] = c - 1
		}
	}
}

@(private)
push :: proc(t: ^Html_Tree, n: u32) -> bool {
	if len(t.stack) >= t.max_depth {
		t.too_deep = true
		return false
	}
	if _, err := append(&t.stack, n); err != nil {
		t.oom = true
		return false
	}
	node := tree_node(t, n)
	stack_track_push_node(t, node)
	node.flags += {.Open}
	taken(t)
	return true
}

@(private)
taken :: #force_inline proc "contextless" (t: ^Html_Tree) {
	if t.tok != nil {
		t.taken_to = max(t.taken_to, t.tok.hi)
	}
}

@(private)
pop_current :: #force_inline proc(t: ^Html_Tree) {
	n := pop(&t.stack)
	node := unstacked(t, n)
	if len(t.stack) > 0 {
		t.reclaim_from = min(t.reclaim_from, len(t.stack) - 1)
	}
	if t.selected {
		if node.tag == .Option {
			show_selected_option(t, n)
		} else if node.tag == .Select && n == t.sel_cache.sel {
			t.sel_cache.sel = 0
		}
	}
}

@(private)
unstacked :: #force_inline proc(t: ^Html_Tree, n: u32) -> ^Tree_Node {
	node := tree_node(t, n)
	stack_track_pop_node(t, node)
	taken(t)
	node.flags -= {.Open}
	if node.ns != .Html {
		t.foreign_open -= 1
	}
	// A closed fostered element (or its descendants) sits outside the emitter's current open frontier;
	// protect its attribute slices until EOF so dead-attribute compaction cannot truncate them.
	if intrinsics.expect(.Moved in node.flags, false) {
		t.attrs_floor = max(t.attrs_floor, u32(len(t.attrs)))
		t.reclaim_from = 0
	}
	ended_node(t, node)
	t.close_gen += 1
	return node
}

@(private)
ended_node :: proc "contextless" (t: ^Html_Tree, node: ^Tree_Node) {
	end := t.at
	if tok := t.tok; tok != nil && tok.kind == .End_Tag && node.tag == t.tag && (node.tag != .Other || names_equal_tree(t, node_name(node), tok.name)) {
		end = tok.hi
	} else if t.body_end.n > 0 && node.ns == .Html && node.tag == .Html {
		end = t.html_hi if t.html_hi > 0 else end
	} else if t.body_end.n > 0 && node.ns == .Html && node.tag == .Body {
		end = t.body_end.lo + u64(t.body_end.n)
	} else {
		end = t.body_end.lo if t.body_end.n > 0 else end
		end = min(end, t.tail) if t.tail > 0 else end
	}
	node.end = max(end, node_hi(node))
}

@(private)
pop_to :: proc(t: ^Html_Tree, depth: int) {
	for len(t.stack) > depth {
		pop_current(t)
	}
}

@(private)
pop_until :: proc(t: ^Html_Tree, tags: Tags) {
	for len(t.stack) > 0 {
		node := current_node(t)
		stop := node.tag in tags && node.ns == .Html
		pop_current(t)
		if stop {
			return
		}
	}
}

@(private)
remove_from_stack :: proc(t: ^Html_Tree, n: u32) {
	if i := index_of(t.stack[:], n); i >= 0 {
		ordered_remove(&t.stack, i)
		_ = unstacked(t, n)
		t.reclaim_from = min(t.reclaim_from, max(i - 1, 0))
	}
}

@(private)
stack_index :: #force_inline proc(t: ^Html_Tree, n: u32) -> int {
	return index_of(t.stack[:], n)
}

@(private)
Tags :: bit_set[Tag; u128]

@(private)
SCOPE :: Tag_Classes{.Scope}
@(private)
LIST_SCOPE :: Tag_Classes{.Scope, .List_Scope}
@(private)
BUTTON_SCOPE :: Tag_Classes{.Scope, .Button_Scope}
@(private)
TABLE_SCOPE :: Tag_Classes{.Table_Scope}

@(private)
in_scope :: proc(t: ^Html_Tree, tags: Tags, bound := SCOPE) -> bool {
	if t.open_tags & tags == {} {
		return false
	}
	#reverse for m in t.stack {
		n := tree_node(t, m)
		if n.tag in tags && n.ns == .Html {
			return true
		}
		if classes(n) & bound != {} {
			return false
		}
	}
	return false
}

@(private)
node_in_scope :: proc(t: ^Html_Tree, target: u32, bound := SCOPE) -> bool {
	#reverse for m in t.stack {
		if m == target {
			return true
		}
		if classes(tree_node(t, m)) & bound != {} {
			return false
		}
	}
	return false
}

@(private)
close_implied :: proc(t: ^Html_Tree, except := Tag.Other, class := Tag_Class.Implied_End) {
	for len(t.stack) > 0 {
		n := current_node(t)
		if class not_in classes(n) || n.tag == except {
			return
		}
		pop_current(t)
	}
}

@(private)
pop_closed :: proc(t: ^Html_Tree, tag: Tag, until := Tags{}, except := Tag.Other, class := Tag_Class.Implied_End) {
	close_implied(t, except, class)
	if !is_html(current_node(t), tag) {
		misplaced(t, .Unclosed_Element)
	}
	pop_until(t, until if until != {} else Tags{tag})
}

@(private)
has_template :: #force_inline proc "contextless" (t: ^Html_Tree) -> bool {
	return .Template in t.open_tags
}

@(private)
in_template_contents :: #force_inline proc(t: ^Html_Tree) -> bool {
	return len(t.templates) > 0
}

@(private)
in_select_context :: #force_inline proc(t: ^Html_Tree) -> bool {
	return t.context_element != 0 && is_html(tree_node(t, t.context_element), .Select)
}

@(private)
clear_to :: proc(t: ^Html_Tree, ctx: Tag_Class) {
	for !(ctx in classes(current_node(t))) {
		pop_current(t)
	}
}

@(private)
close_p :: proc(t: ^Html_Tree) {
	pop_closed(t, .P, except = .P)
}

@(private)
close_open_p :: #force_inline proc(t: ^Html_Tree) {
	if in_scope(t, {.P}, BUTTON_SCOPE) {
		close_p(t)
	}
}

@(private)
check_open_at_end :: proc(t: ^Html_Tree) {
	for m in t.stack {
		if .Open_At_End not_in classes(tree_node(t, m)) {
			misplaced(t, .Unclosed_Element)
			return
		}
	}
}

@(private)
place :: proc(t: ^Html_Tree, target: u32 = 0) -> (parent, before: u32, fostered: bool) {
	parent = target if target != 0 else current(t)
	if !t.foster || .Foster not_in classes(tree_node(t, parent)) {
		return parent, 0, false
	}
	#reverse for m, i in t.stack {
		n := tree_node(t, m)
		if is_html(n, .Template) {
			return m, 0, true
		}
		if !is_html(n, .Table) {
			continue
		}
		if p := n.parent; p != 0 {
			return p, m, true
		}
		return t.stack[i - 1], 0, true
	}
	return t.stack[0], 0, true
}

@(private)
insert_node :: proc(t: ^Html_Tree, n: u32) -> bool {
	if t.oom || t.too_deep || n == 0 {
		return false
	}
	parent, before, fostered := place(t)
	link(t, parent, n, before)
	if fostered {
		nn := tree_node(t, n)
		nn.flags += {.Moved}
		if nn.b > 0 {
			t.attrs_floor = max(t.attrs_floor, nn.a + nn.b)
		}
	}
	return push(t, n)
}

@(private)
insert_for :: proc(t: ^Html_Tree, tok: ^Html_Token, ns := Namespace.Html) -> (u32, bool) #optional_ok {
	n := element_for(t, tok, t.tag, ns)
	if !insert_node(t, n) {
		return 0, false
	}
	return n, true
}

@(private)
insert_implied :: proc(t: ^Html_Tree, tag: Tag) -> (u32, bool) #optional_ok {
	n := implied(t, tag)
	if !insert_node(t, n) {
		return 0, false
	}
	return n, true
}

@(private)
insert_text :: proc(t: ^Html_Tree, s: Span) {
	if s.n == 0 || t.oom || s.mode == .Text && only_nul(t, s) {
		return
	}
	parent, before, fostered := place(t)
	pn := tree_node(t, parent)
	if pn.kind == .Document {
		return
	}
	if t.tail == 0 || space_prefix(t, s) < s.n {
		t.taken_to = max(t.taken_to, s.lo + u64(s.n))
	}
	prev := tree_node(t, before).prev if before != 0 else pn.last
	if prev != 0 && tree_node(t, prev).kind == .Text {
		extend_text(t, prev, s)
		return
	}
	piece := add_piece(t, s)
	n := new_node(t, make_node(.Text, s.lo, s.lo + u64(s.n), a = piece, b = piece, flags = {.Moved} if fostered else {}))
	if n != 0 {
		link(t, parent, n, before)
	}
}

@(private, cold)
add_piece_grow :: #force_no_inline proc(t: ^Html_Tree, s: Span) -> u32 {
	if _, err := append(&t.pieces, Text_Piece{span = s}); err != nil {
		t.oom = true
		return 0
	}
	return u32(len(t.pieces) - 1)
}

// `#no_bounds_check` invariant: `t.free_piece` holds valid indices in `1..<len(t.pieces)`,
// and the fast append path checks `n < cap(t.pieces)` before writing `t.pieces[n]`.
@(private)
add_piece :: #force_inline proc(t: ^Html_Tree, s: Span) -> u32 #no_bounds_check {
	if p := t.free_piece; p != 0 {
		t.free_piece = t.pieces[p].next
		t.pieces[p] = Text_Piece{span = s}
		return p
	}
	n := len(t.pieces)
	if intrinsics.expect(n < cap(t.pieces), true) {
		(^runtime.Raw_Dynamic_Array)(&t.pieces).len = n + 1
		t.pieces[n] = Text_Piece{span = s}
		return u32(n)
	}
	return add_piece_grow(t, s)
}

@(private)
extend_text :: proc(t: ^Html_Tree, n: u32, s: Span) {
	text := tree_node(t, n)
	last := &t.pieces[text.b]
	if last.span.lo + u64(last.span.n) == s.lo && last.span.mode == s.mode && u64(last.span.n) + u64(s.n) <= u64(max(u32)) {
		last.span.n += s.n
		last.span.flags += s.flags
	} else {
		p := add_piece(t, s)
		if p == 0 {
			return
		}
		t.pieces[tree_node(t, n).b].next = p
		tree_node(t, n).b = p
	}
	tree_node(t, n).end = s.lo + u64(s.n)
}

@(private)
insert_misc :: proc(t: ^Html_Tree, tok: ^Html_Token, parent: u32 = 0) {
	node := make_node(.Comment, tok.lo, tok.hi, tok.data)
	if tok.kind == .Instruction {
		node = make_node(.Instruction, tok.lo, tok.hi, tok.name, a = add_piece(t, tok.data))
	}
	n := new_node(t, node)
	if n == 0 {
		return
	}
	at, before := parent, u32(0)
	if at == 0 {
		at, before, _ = place(t)
	}
	link(t, at, n, before)
}

@(private)
merge_attrs :: proc(t: ^Html_Tree, n: u32, tok: ^Html_Token) {
	if len(tok.attrs) == 0 {
		return
	}
	node := tree_node(t, n)
	need := len(t.attrs) + len(tok.attrs)
	if int(node.a) + int(node.b) != len(t.attrs) {
		need += int(node.b)
	}
	if err := reserve(&t.attrs, need); err != nil {
		t.oom = true
		return
	}
	for attr in tok.attrs {
		node = tree_node(t, n)
		if has_attr(t, node, attr.name) {
			continue
		}
		if int(node.a) + int(node.b) != len(t.attrs) {
			a := len(t.attrs)
			old_a := int(node.a)
			old_b := int(node.b)
			for i in 0 ..< old_b {
				if _, err := append(&t.attrs, t.attrs[old_a + i]); err != nil {
					t.oom = true
					return
				}
			}
			tree_node(t, n).a = u32(a)
		}
		if _, err := append(&t.attrs, attr); err != nil {
			t.oom = true
			return
		}
		tree_node(t, n).b += 1
		t.merged_attrs = true
		t.close_gen += 1
		taken(t)
	}
}

@(private)
has_attr :: proc(t: ^Html_Tree, n: ^Tree_Node, name: Span) -> bool {
	for a in t.attrs[n.a:][:n.b] {
		if names_equal_tree(t, a.name, name) {
			return true
		}
	}
	return false
}

@(private)
attr_value_is :: proc(t: ^Html_Tree, attrs: []Attribute, name, want: string) -> (found, equal: bool) {
	a := attribute_of(t, attrs, name)
	if a == nil {
		return false, false
	}
	return true, ascii_fold_equal(decoded(t, a.value, 0), want)
}

@(private)
attribute_of :: proc(t: ^Html_Tree, attrs: []Attribute, name: string) -> ^Attribute {
	for &a in attrs {
		src := span_src(t, a.name)
		if a.name.n == u32(len(name)) && fold_equal(raw_data(src)[a.name.lo:], transmute([]u8)name) && a.name.flags & {.Nul, .Invalid} == {} {
			return &a
		}
	}
	return nil
}

@(private)
decode_room_needed :: #force_inline proc "contextless" (s: Span) -> int {
	return 0 if s.flags & ~{.Missing, .Owned} == {} else decode_room(s)
}

@(private)
decoded :: proc(t: ^Html_Tree, s: Span, from: int) -> string {
	src := span_src(t, s)
	if s.flags & ~{.Missing, .Owned} == {} {
		return string(src[s.lo:][:s.n])
	}
	room := decode_room(s)
	if room < 0 || from < 0 || room > max(int) - from || resize(&t.scratch, from + room) != nil {
		t.oom = true
		return ""
	}
	text, _ := decode(src, s, t.scratch[from:])
	return text
}
