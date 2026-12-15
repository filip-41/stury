package html

import "base:intrinsics"
import "base:runtime"

// Chunked `Tree_Node` arena (`Node_Chunks`), node creation/linking, and streaming window span detachment.

@(private)
span_src :: #force_inline proc "contextless" (t: ^Html_Tree, s: Span) -> []u8 {
	return t.owned[:] if .Owned in s.flags else t.src
}

@(private)
names_equal_tree :: #force_inline proc "contextless" (t: ^Html_Tree, a, b: Span) -> bool {
	return names_equal_two(raw_data(span_src(t, a)), a, raw_data(span_src(t, b)), b)
}

@(private = "file")
tree_own_span :: proc(t: ^Html_Tree, s: ^Span) {
	if s.n == 0 || .Owned in s.flags {
		return
	}
	off := u64(len(t.owned))
	if _, err := append(&t.owned, ..t.src[s.lo:][:s.n]); err != nil {
		t.oom = true
		return
	}
	s.lo = off
	s.flags += {.Owned}
}

@(private = "file")
tree_own_node_name :: proc(t: ^Html_Tree, n: ^Tree_Node) {
	s := node_name(n)
	tree_own_span(t, &s)
	set_node_name(n, s)
}

@(private)
tree_detach_window :: proc(t: ^Html_Tree) {
	for m, si in t.stack {
		n := tree_node(t, m)
		if n.tag == .Other {
			tree_own_node_name(t, n)
		}
		if si <= 1 && n.b > 0 {
			for &a in t.attrs[n.a:][:n.b] {
				tree_own_span(t, &a.name)
			}
		}
	}
	for e in t.active {
		if e == 0 {
			continue
		}
		n := tree_node(t, e)
		if n.tag == .Other {
			tree_own_node_name(t, n)
		}
		for &a in t.attrs[n.a:][:n.b] {
			tree_own_span(t, &a.name)
			tree_own_span(t, &a.value)
		}
	}
	if .Select in t.open_tags {
		for m in t.stack {
			if is_html(tree_node(t, m), .Select) {
				sel_node := tree_node(t, m)
				for &a in t.attrs[sel_node.a:][:sel_node.b] {
					tree_own_span(t, &a.name)
				}
				for k := next_in(t, m, m); k != 0; k = next_in(t, m, k) {
					kn := tree_node(t, k)
					if kn.ns == .Html && (kn.tag == .Option || kn.tag == .Optgroup) {
						for &a in t.attrs[kn.a:][:kn.b] {
							tree_own_span(t, &a.name)
						}
					}
				}
			}
		}
	}
}

@(private)
Node_Chunks :: [32 - CHUNK_SHIFT][^]Tree_Node

// Chunk 0 holds 256 nodes (16 KiB, L1-resident) so streaming frontiers stay in chunk 0 without `clz` lookups.
@(private)
CHUNK_SHIFT :: 8

@(private)
chunk_size :: #force_inline proc "contextless" (k: int) -> int {
	return 1 << uint(CHUNK_SHIFT + k)
}

// `#no_bounds_check` invariant: `n` is a valid node index returned by `new_node` (`0 <= n < t.count`),
// so chunk `k` is allocated (`t.nodes[k] != nil`) and `m - (1 << CHUNK_SHIFT << k) < chunk_size(k)`.
@(private)
tree_node :: #force_inline proc "contextless" (t: ^Html_Tree, n: u32) -> ^Tree_Node #no_bounds_check {
	if intrinsics.expect(n < (1 << CHUNK_SHIFT), true) {
		return &t.nodes[0][n]
	}
	m := u64(n) + (1 << CHUNK_SHIFT)
	k := 63 - intrinsics.count_leading_zeros(m) - CHUNK_SHIFT
	return &t.nodes[k][m - (1 << CHUNK_SHIFT << k)]
}

@(private, cold)
alloc_node_chunk :: #force_no_inline proc(t: ^Html_Tree, k: int) -> bool {
	if k >= len(t.nodes) {
		t.oom = true
		return false
	}
	chunk, err := runtime.mem_alloc_non_zeroed(chunk_size(k) * size_of(Tree_Node), align_of(Tree_Node), t.ctx.allocator)
	if err != nil {
		t.oom = true
		return false
	}
	t.nodes[k] = ([^]Tree_Node)(raw_data(chunk))
	return true
}

// `#no_bounds_check` invariant: called from `new_node` when `t.free_node == 0 && t.count >= (1 << CHUNK_SHIFT)`.
// `t.free_node_hi` only holds valid recycled slots `>= (1 << CHUNK_SHIFT)`; chunk `k` is bounds-checked and allocated before indexing.
@(private = "file", cold)
new_node_slow :: #force_no_inline proc(t: ^Html_Tree, n: Tree_Node) -> u32 #no_bounds_check {
	if i := t.free_node_hi; i != 0 {
		slot := tree_node(t, i)
		t.free_node_hi = slot.next
		slot^ = n
		return i
	}
	i := t.count
	m := u64(i) + (1 << CHUNK_SHIFT)
	k := int(63 - intrinsics.count_leading_zeros(m) - CHUNK_SHIFT)
	if intrinsics.expect(k >= len(t.nodes), false) {
		t.oom = true
		return 0
	}
	chunk := t.nodes[k]
	if intrinsics.expect(chunk == nil, false) {
		if !alloc_node_chunk(t, k) {
			return 0
		}
		chunk = t.nodes[k]
	}
	t.count = i + 1
	chunk[m - (1 << CHUNK_SHIFT << uint(k))] = n
	return i
}

// `#no_bounds_check` invariant: `tree_init` pre-allocates `t.nodes[0]` of `1 << CHUNK_SHIFT` slots,
// and `t.free_node` only holds recycled chunk-0 indices (`1 <= i < 1 << CHUNK_SHIFT`).
@(private)
new_node :: proc(t: ^Html_Tree, n: Tree_Node) -> u32 #no_bounds_check {
	if intrinsics.expect(t.oom || t.too_many, false) {
		return 0
	}
	if n.kind == .Element {
		// Every emitted element produces 2 tape nodes (key + value); allow 3 setup/unlinked elements
		// (fragment context, implied html, and at most one body replaced by frameset) so exact node
		// budgets never false-positive while quadratic active-formatting clones abort immediately.
		if intrinsics.expect(t.max_nodes != 0 && u64(t.elem_count) >= u64(t.max_nodes) / 2 + 3, false) {
			t.too_many = true
			t.oom = true
			return 0
		}
		t.elem_count += 1
	}
	if i := t.free_node; i != 0 {
		slot := &t.nodes[0][i]
		t.free_node = slot.next
		slot^ = n
		return i
	}
	i := t.count
	if intrinsics.expect(i < (1 << CHUNK_SHIFT), true) {
		t.count = i + 1
		t.nodes[0][i] = n
		return i
	}
	return new_node_slow(t, n)
}

@(private)
element_for :: proc(t: ^Html_Tree, tok: ^Html_Token, tag: Tag, ns := Namespace.Html) -> u32 {
	if t.oom || t.too_many {
		return 0
	}
	a := u32(0)
	if len(tok.attrs) > 0 {
		a = u32(len(t.attrs))
		if _, err := append(&t.attrs, ..tok.attrs); err != nil {
			t.oom = true
			return 0
		}
	}
	return new_node(t, make_node(.Element, tok.lo, tok.hi, tok.name, ns = ns, tag = tag, a = a, b = u32(len(tok.attrs))))
}

@(private)
implied :: proc(t: ^Html_Tree, tag: Tag) -> u32 {
	return new_node(t, make_node(.Element, t.at, t.at, tag = tag, flags = {.Implied}))
}

@(private)
clone_node :: proc(t: ^Html_Tree, n: u32) -> u32 {
	if t.oom || t.too_many || t.too_deep {
		return 0
	}
	c := tree_node(t, n)^
	if c.b > 0 {
		t.attrs_floor = max(t.attrs_floor, c.a + c.b)
	}
	c.parent, c.first, c.last, c.prev, c.next, c.elem_c = 0, 0, 0, 0, 0, 0
	c.flags = c.flags - {.Open, .Moved, .Has_Elem, .In_Active} + {.Cloned}
	return new_node(t, c)
}

@(private)
link :: proc(t: ^Html_Tree, parent, n, before: u32) {
	nn := tree_node(t, n)
	pn := tree_node(t, parent)
	if nn.kind == .Element {
		taken(t)
		pn.flags += {.Has_Elem}
		if intrinsics.expect(pn.elem_c < 254, true) {
			pn.elem_c += 1
		} else {
			elem_count_inc_slow(t, parent, pn)
		}
	}
	nn.parent = parent
	nn.next = before
	bn := tree_node(t, before) if before != 0 else nil
	prev := bn.prev if bn != nil else pn.last
	nn.prev = prev
	if prev != 0 {
		tree_node(t, prev).next = n
	} else {
		pn.first = n
	}
	if bn != nil {
		bn.prev = n
	} else {
		pn.last = n
	}
}

@(private = "file", cold)
elem_count_inc_slow :: #force_no_inline proc(t: ^Html_Tree, parent: u32, pn: ^Tree_Node) {
	if pn.elem_c == 254 {
		if _, err := map_insert(&t.elem_overflow, parent, u32(255)); err != nil {
			t.oom = true
			return
		}
		pn.elem_c = 255
		return
	}
	if cnt, ok := t.elem_overflow[parent]; ok {
		t.elem_overflow[parent] = cnt + 1
	}
}

@(private = "file", cold)
elem_count_dec_slow :: #force_no_inline proc "contextless" (t: ^Html_Tree, parent: u32, pn: ^Tree_Node, $CLEAR_HAS_ELEM: bool) {
	context = t.ctx
	if cnt, ok := t.elem_overflow[parent]; ok {
		cnt -= 1
		if cnt <= 254 {
			pn.elem_c = u8(cnt)
			delete_key(&t.elem_overflow, parent)
			when CLEAR_HAS_ELEM {
				if cnt == 0 {
					pn.flags -= {.Has_Elem}
				}
			}
		} else {
			t.elem_overflow[parent] = cnt
		}
	}
}

@(private)
dec_elem_count :: #force_inline proc "contextless" (t: ^Html_Tree, parent: u32, pn: ^Tree_Node, $CLEAR_HAS_ELEM: bool) {
	if intrinsics.expect(pn.elem_c < 255, true) {
		if pn.elem_c > 0 {
			pn.elem_c -= 1
		}
		when CLEAR_HAS_ELEM {
			if pn.elem_c == 0 {
				pn.flags -= {.Has_Elem}
			}
		}
	} else {
		elem_count_dec_slow(t, parent, pn, CLEAR_HAS_ELEM)
	}
}

@(private)
unlink :: proc(t: ^Html_Tree, n: u32) {
	node := tree_node(t, n)
	parent := node.parent
	if parent == 0 {
		return
	}
	pn := tree_node(t, parent)
	is_elem := node.kind == .Element
	prev, next := node.prev, node.next
	if prev != 0 {
		tree_node(t, prev).next = next
	} else {
		pn.first = next
	}
	if next != 0 {
		tree_node(t, next).prev = prev
	} else {
		pn.last = prev
	}
	node.parent, node.prev, node.next = 0, 0, 0
	if is_elem {
		dec_elem_count(t, parent, pn, true)
	}
}

@(private)
is_inclusive_ancestor :: proc(t: ^Html_Tree, a, n: u32) -> bool {
	for m := n; m != 0; m = tree_node(t, m).parent {
		if m == a {
			return true
		}
	}
	return false
}
