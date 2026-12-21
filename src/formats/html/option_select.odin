package html

// Parser steps for `<option>` and `<select>`: copies a selected option's children into its select's enabled
// `<selectedcontent>`. Uses an iterative heap work stack so deeply nested `<option>` DOM never recurses on the native stack.

@(private, cold)
show_selected_option :: proc(t: ^Html_Tree, n: u32) {
	if tree_node(t, n).ns != .Html {
		return
	}
	sel := nearest_select(t, n)
	if sel == 0 {
		return
	}
	sc := &t.sel_cache
	if sc.sel != sel {
		sc^ = {
			sel      = sel,
			multiple = node_has_attr(t, sel, "multiple"),
		}
		if !sc.multiple {
			sc.content = enabled_selectedcontent(t, sel)
			if sc.content != 0 {
				sc.chosen, sc.first = selected_options(t, sel)
			}
		}
	} else if !sc.multiple && sc.content != 0 {
		if node_has_attr(t, n, "selected") {
			sc.chosen = n
		}
		if sc.first == 0 && !option_disabled(t, n) {
			sc.first = n
		}
	}
	if sc.multiple || sc.content == 0 {
		return
	}
	winner := sc.chosen if sc.chosen != 0 else sc.first
	if winner != n {
		return
	}
	content := sc.content
	for c := tree_node(t, content).first; c != 0; c = tree_node(t, content).first {
		unlink(t, c)
	}
	for c := tree_node(t, n).first; c != 0 && !t.oom && !t.too_many; c = tree_node(t, c).next {
		if is_inclusive_ancestor(t, c, content) {
			continue
		}
		copy_tree(t, c, content)
	}
}

@(private = "file")
nearest_select :: proc(t: ^Html_Tree, n: u32) -> u32 {
	optgroup := false
	for a := tree_node(t, n).parent; a != 0; a = tree_node(t, a).parent {
		node := tree_node(t, a)
		if node.ns != .Html {
			continue
		}
		#partial switch node.tag {
		case .Datalist, .Hr, .Option:
			return 0
		case .Optgroup:
			if optgroup {
				return 0
			}
			optgroup = true
		case .Select:
			return a
		}
	}
	return 0
}

@(private = "file")
option_disabled :: proc(t: ^Html_Tree, m: u32) -> bool {
	parent := tree_node(t, m).parent
	return node_has_attr(t, m, "disabled") || (is_html(tree_node(t, parent), .Optgroup) && node_has_attr(t, parent, "disabled"))
}

@(private = "file")
selected_options :: proc(t: ^Html_Tree, sel: u32) -> (chosen, first: u32) {
	for m := next_in(t, sel, sel); m != 0; m = next_in(t, sel, m) {
		node := tree_node(t, m)
		if !is_html(node, .Option) || nearest_select(t, m) != sel {
			continue
		}
		if node_has_attr(t, m, "selected") {
			chosen = m
		}
		if first == 0 && !option_disabled(t, m) {
			first = m
		}
	}
	return
}

@(private = "file")
enabled_selectedcontent :: proc(t: ^Html_Tree, sel: u32) -> u32 {
	for m := next_in(t, sel, sel); m != 0; m = next_in(t, sel, m) {
		if !is_html(tree_node(t, m), .Selectedcontent) {
			continue
		}
		for a := tree_node(t, m).parent; a != 0; a = tree_node(t, a).parent {
			if is_html(tree_node(t, a), .Select) {
				return m if a == sel else 0
			}
		}
	}
	return 0
}

@(private)
next_in :: proc(t: ^Html_Tree, root, m: u32) -> u32 {
	if f := tree_node(t, m).first; f != 0 {
		return f
	}
	for n := m; n != root; n = tree_node(t, n).parent {
		if next := tree_node(t, n).next; next != 0 {
			return next
		}
	}
	return 0
}

@(private = "file")
node_has_attr :: proc(t: ^Html_Tree, n: u32, name: string) -> bool {
	node := tree_node(t, n)
	return attribute_of(t, t.attrs[node.a:][:node.b], name) != nil
}

// Appends a copy of node `n` and its descendants to `parent` iteratively using `t.ctx.allocator`.
@(private = "file")
copy_tree :: proc(t: ^Html_Tree, n, parent: u32) {
	Copy_Item :: struct {
		src:    u32,
		parent: u32,
	}
	stack: [dynamic]Copy_Item
	stack.allocator = t.ctx.allocator
	defer delete(stack)
	if _, err := append(&stack, Copy_Item{src = n, parent = parent}); err != nil {
		t.oom = true
		return
	}
	for len(stack) > 0 && !t.oom && !t.too_many {
		item := pop(&stack)
		c := tree_node(t, item.src)^
		src_last := c.last
		if c.kind == .Element && c.b > 0 {
			t.attrs_floor = max(t.attrs_floor, c.a + c.b)
		}
		c.parent, c.first, c.last, c.prev, c.next, c.elem_c = 0, 0, 0, 0, 0, 0
		c.flags = c.flags - {.Open, .Moved, .Has_Elem, .In_Active} + {.Cloned}
		if c.kind == .Text || c.kind == .Instruction {
			first := add_piece(t, t.pieces[c.a].span)
			if first == 0 {
				return
			}
			if c.kind == .Instruction {
				c.a = first
			} else {
				last := first
				for p := c.a; p != c.b; {
					p = t.pieces[p].next
					q := add_piece(t, t.pieces[p].span)
					if q == 0 {
						return
					}
					t.pieces[last].next = q
					last = q
				}
				c.a, c.b = first, last
			}
		}
		m := new_node(t, c)
		if m == 0 {
			return
		}
		link(t, item.parent, m, 0)
		for k := src_last; k != 0; k = tree_node(t, k).prev {
			if _, err := append(&stack, Copy_Item{src = k, parent = m}); err != nil {
				t.oom = true
				return
			}
		}
	}
}
