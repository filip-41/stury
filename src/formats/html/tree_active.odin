package html

// Active formatting elements list, Noah's Ark deduplication, adoption agency algorithm, and insertion mode reset.

@(private = "file")
same_attrs :: proc(t: ^Html_Tree, x, y: ^Tree_Node) -> bool {
	if x.b != y.b {
		return false
	}
	outer: for a in t.attrs[x.a:][:x.b] {
		for b in t.attrs[y.a:][:y.b] {
			if !names_equal_tree(t, a.name, b.name) {
				continue
			}
			ra, rb := decode_room_needed(a.value), decode_room_needed(b.value)
			if ra < 0 || rb < 0 || ra > max(int) - rb {
				t.oom = true
				return false
			}
			if total := ra + rb; total > 0 {
				if err := resize(&t.scratch, total); err != nil {
					t.oom = true
					return false
				}
			}
			va, _ := decode(span_src(t, a.value), a.value, t.scratch[0:])
			vb, _ := decode(span_src(t, b.value), b.value, t.scratch[ra:])
			if va == vb {
				continue outer
			}
			return false
		}
		return false
	}
	return true
}

@(private)
active_remove :: #force_inline proc(t: ^Html_Tree, i: int) {
	if e := t.active[i]; e != 0 {
		tree_node(t, e).flags -= {.In_Active}
	}
	ordered_remove(&t.active, i)
}

@(private = "file")
active_replace :: #force_inline proc(t: ^Html_Tree, i: int, c: u32) {
	if e := t.active[i]; e != 0 {
		tree_node(t, e).flags -= {.In_Active}
	}
	t.active[i] = c
	if c != 0 {
		tree_node(t, c).flags += {.In_Active}
	}
}

@(private)
push_active :: proc(t: ^Html_Tree, n: u32) {
	if n == 0 || t.oom || t.too_deep {
		return
	}
	same, earliest := 0, -1
	y := tree_node(t, n)
	#reverse for e, i in t.active {
		if e == 0 {
			break
		}
		x := tree_node(t, e)
		if x.tag == y.tag && x.ns == y.ns && (x.tag != .Other || names_equal_tree(t, node_name(x), node_name(y))) && same_attrs(t, x, y) {
			same += 1
			earliest = i
		}
	}
	if same >= 3 {
		active_remove(t, earliest)
	}
	if _, err := append(&t.active, n); err != nil {
		t.oom = true
		return
	}
	y.flags += {.In_Active}
}

@(private)
push_marker :: proc(t: ^Html_Tree) {
	if _, err := append(&t.active, 0); err != nil {
		t.oom = true
	}
}

@(private)
clear_to_marker :: proc(t: ^Html_Tree) {
	for len(t.active) > 0 {
		e := pop(&t.active)
		if e == 0 {
			return
		}
		tree_node(t, e).flags -= {.In_Active}
	}
}

@(private)
index_of :: #force_inline proc "contextless" (xs: []u32, n: u32) -> int {
	#reverse for e, i in xs {
		if e == n {
			return i
		}
	}
	return -1
}

@(private)
active_index :: #force_inline proc(t: ^Html_Tree, n: u32) -> int {
	return index_of(t.active[:], n)
}

@(private)
active_after_marker :: proc(t: ^Html_Tree, tag: Tag) -> int {
	#reverse for e, i in t.active {
		if e == 0 {
			return -1
		}
		if is_html(tree_node(t, e), tag) {
			return i
		}
	}
	return -1
}

@(private)
reconstruct :: proc(t: ^Html_Tree) {
	n := len(t.active)
	if n == 0 {
		return
	}
	last := t.active[n - 1]
	if last == 0 || .Open in tree_node(t, last).flags {
		return
	}
	i := n - 1
	for i > 0 {
		e := t.active[i - 1]
		if e == 0 || .Open in tree_node(t, e).flags {
			break
		}
		i -= 1
	}
	taken_to := t.taken_to
	for ; i < n && !t.oom && !t.too_many && !t.too_deep; i += 1 {
		c := clone_node(t, t.active[i])
		if c == 0 || !insert_node(t, c) {
			break
		}
		active_replace(t, i, c)
	}
	t.taken_to = taken_to
}

@(private)
adoption_agency :: proc(t: ^Html_Tree, tag: Tag) -> (other: bool) {
	if n := current_node(t); is_html(n, tag) && .In_Active not_in n.flags {
		pop_current(t)
		return false
	}
	for _ in 0 ..< 8 {
		fi := active_after_marker(t, tag)
		if fi < 0 {
			return true
		}
		formatting := t.active[fi]
		si := stack_index(t, formatting)
		if si < 0 {
			misplaced(t, .Misnested_Tag)
			active_remove(t, fi)
			return false
		}
		if !node_in_scope(t, formatting) {
			misplaced(t, .Misnested_Tag)
			return false
		}
		if formatting != current(t) {
			misplaced(t, .Misnested_Tag)
		}
		furthest := u32(0)
		for m in t.stack[si + 1:] {
			if .Special in classes(tree_node(t, m)) {
				furthest = m
				break
			}
		}
		if furthest == 0 {
			pop_to(t, si)
			active_remove(t, fi)
			return false
		}
		common := t.stack[si - 1]
		bookmark := u32(0)
		last := furthest
		ni := stack_index(t, furthest)
		for inner := 1;; inner += 1 {
			ni -= 1
			node := t.stack[ni]
			if node == formatting {
				break
			}
			ai := active_index(t, node)
			if inner > 3 && ai >= 0 {
				active_remove(t, ai)
				ai = -1
			}
			if ai < 0 {
				ordered_remove(&t.stack, ni)
				_ = unstacked(t, node)
				continue
			}
			c := clone_node(t, node)
			if c == 0 {
				return false
			}
			old_n := tree_node(t, node)
			old_n.flags -= {.Open}
			ended_node(t, old_n)
			t.close_gen += 1
			new_n := tree_node(t, c)
			new_n.flags += {.Open}
			active_replace(t, ai, c)
			stack_track_pop_node(t, old_n)
			t.stack[ni] = c
			stack_track_push_node(t, new_n)
			if bookmark == 0 {
				bookmark = c
			}
			unlink(t, last)
			link(t, c, last, 0)
			tree_node(t, last).flags += {.Moved}
			last = c
		}
		parent, before, fostered := place(t, common)
		unlink(t, last)
		if !is_inclusive_ancestor(t, last, parent) {
			link(t, parent, last, before)
			tree_node(t, last).flags += {.Moved}
			if fostered {
				t.attrs_floor = max(t.attrs_floor, u32(len(t.attrs)))
			}
		}
		fresh := clone_node(t, formatting)
		if fresh == 0 {
			return false
		}
		if bookmark == 0 {
			active_replace(t, active_index(t, formatting), fresh)
		} else {
			if _, err := inject_at(&t.active, active_index(t, bookmark) + 1, fresh); err != nil {
				t.oom = true
				return false
			}
			tree_node(t, fresh).flags += {.In_Active}
			active_remove(t, active_index(t, formatting))
		}
		remove_from_stack(t, formatting)
		if _, err := inject_at(&t.stack, stack_index(t, furthest) + 1, fresh); err != nil {
			t.oom = true
			return false
		}
		fresh_n := tree_node(t, fresh)
		stack_track_push_node(t, fresh_n)
		fresh_n.flags += {.Open}
		for child := tree_node(t, furthest).first; child != 0; child = tree_node(t, furthest).first {
			unlink(t, child)
			link(t, fresh, child, 0)
			tree_node(t, child).flags += {.Moved}
		}
		link(t, furthest, fresh, 0)
	}
	return false
}

@(private)
reset_insertion_mode :: proc(t: ^Html_Tree) {
	#reverse for m, i in t.stack {
		last := i == 0
		n := tree_node(t, t.context_element if last && t.context_element != 0 else m)
		if n.ns != .Html {
			continue
		}
		#partial switch n.tag {
		case .Td, .Th:
			if !last {
				t.mode = .In_Cell
				return
			}
		case .Tr:
			t.mode = .In_Row
			return
		case .Tbody, .Thead, .Tfoot:
			t.mode = .In_Table_Body
			return
		case .Caption:
			t.mode = .In_Caption
			return
		case .Colgroup:
			t.mode = .In_Column_Group
			return
		case .Table:
			t.mode = .In_Table
			return
		case .Template:
			if len(t.templates) > 0 {
				t.mode = t.templates[len(t.templates) - 1]
				return
			}
		case .Head:
			if !last {
				t.mode = .In_Head
				return
			}
		case .Body:
			t.mode = .In_Body
			return
		case .Frameset:
			t.mode = .In_Frameset
			return
		case .Html:
			t.mode = .Before_Head if t.head == 0 else .After_Head
			return
		}
	}
	t.mode = .In_Body
}
