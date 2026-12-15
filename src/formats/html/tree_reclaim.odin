package html

import "base:intrinsics"
import "base:runtime"

// Streaming tree frontier reclamation and dead-attribute compaction.

@(private)
STREAM_BATCH_DEFAULT :: u32(96)

@(private)
STREAM_BATCH_BUDGET :: u32(8)

// Pushes a detached node slot onto the chunk-0 fast free list (`t.free_node`) or the overflow free list (`t.free_node_hi`).
// `#no_bounds_check` invariant: `node` is `&t.nodes[k][off]` for valid slot `n`.
@(private)
reclaim_slot :: #force_inline proc "contextless" (t: ^Html_Tree, n: u32, node: ^Tree_Node) #no_bounds_check {
	if intrinsics.expect(n < (1 << CHUNK_SHIFT), true) {
		node.next = t.free_node
		t.free_node = n
	} else {
		node.next = t.free_node_hi
		t.free_node_hi = n
	}
}

@(private = "file", cold)
elem_overflow_delete :: #force_no_inline proc "contextless" (t: ^Html_Tree, n: u32) {
	context = t.ctx
	delete_key(&t.elem_overflow, n)
}

// Reclaims a finalized detached element node slot unless still referenced by `t.form`, `t.head`, or `t.active`.
@(private)
reclaim_elem_slot :: #force_inline proc "contextless" (t: ^Html_Tree, n: u32, node: ^Tree_Node) {
	if intrinsics.expect(n == t.form || n == t.head || .In_Active in node.flags, false) {
		return
	}
	if intrinsics.expect(node.elem_c == 255, false) {
		elem_overflow_delete(t, n)
	}
	reclaim_slot(t, n, node)
}

// Fast-reclaims a single-piece `.Text` child of finalized `elem` (`elem.first == elem.last`, `text_node.a == text_node.b`).
// `#no_bounds_check` invariant: `text_node.a < len(t.pieces)` for any text node with `a != 0`.
@(private)
reclaim_single_text :: #force_inline proc "contextless" (t: ^Html_Tree, elem, text_node: ^Tree_Node) #no_bounds_check {
	if text_node.a != 0 {
		t.pieces[text_node.a].next = t.free_piece
		t.free_piece = text_node.a
	}
	reclaim_slot(t, elem.first, text_node)
	elem.first = 0
	elem.last = 0
}

// Reclaims a finalized detached node's text pieces (if any) and returns its node slot to the free list.
// `#no_bounds_check` invariant: `node` is `tree_node(t, n)`; piece indices `node.a`/`node.b` are `< len(t.pieces)`.
@(private)
reclaim_node_ptr :: #force_inline proc "contextless" (t: ^Html_Tree, n: u32, node: ^Tree_Node) #no_bounds_check {
	#partial switch node.kind {
	case .Text:
		if node.a != 0 {
			t.pieces[node.b].next = t.free_piece
			t.free_piece = node.a
		}
		reclaim_slot(t, n, node)
		return
	case .Instruction:
		if node.a != 0 {
			t.pieces[node.a].next = t.free_piece
			t.free_piece = node.a
		}
		reclaim_slot(t, n, node)
		return
	case .Comment, .Doctype:
		reclaim_slot(t, n, node)
		return
	}
	reclaim_elem_slot(t, n, node)
}

@(private)
reclaim_node :: #force_inline proc "contextless" (t: ^Html_Tree, n: u32) {
	reclaim_node_ptr(t, n, tree_node(t, n))
}

@(private)
reclaim_range :: #force_inline proc "contextless" (t: ^Html_Tree, from, end: u32) {
	for k := from; k != end; {
		kn := tree_node(t, k)
		nxt := kn.next
		reclaim_node_ptr(t, k, kn)
		k = nxt
	}
}

// Iteratively reclaims all descendants of finalized `root` without recursion or allocation.
// `#no_bounds_check` invariant: every reachable descendant index is a valid node in `t.nodes`, and text piece indices are `< len(t.pieces)`.
@(private)
reclaim_children :: proc "contextless" (t: ^Html_Tree, root: u32, root_node: ^Tree_Node) #no_bounds_check {
	cur := root_node.first
	if cur == 0 {
		return
	}
	root_node.first = 0
	root_node.last = 0
	for cur != 0 {
		node := tree_node(t, cur)
		if first_c := node.first; first_c != 0 {
			if first_c == node.last {
				child := tree_node(t, first_c)
				if child.kind == .Text && child.a == child.b {
					reclaim_single_text(t, node, child)
					nxt := node.next
					par := node.parent
					reclaim_node_ptr(t, cur, node)
					if nxt != 0 {
						cur = nxt
					} else if par == root {
						break
					} else {
						cur = par
					}
					continue
				}
			}
			node.first = 0
			node.last = 0
			cur = first_c
			continue
		}
		nxt := node.next
		par := node.parent
		reclaim_node_ptr(t, cur, node)
		if nxt != 0 {
			cur = nxt
		} else if par == root {
			break
		} else {
			cur = par
		}
	}
}

// Releases `n`'s attribute range once emitted, popping LIFO from `t.attrs` when at the tail.
// Requires `node.b > 0`.
@(private)
stream_release_attrs :: #force_inline proc "contextless" (t: ^Html_Tree, n: u32, node: ^Tree_Node, open: bool) {
	if open && ((len(t.stack) > 0 && n == t.stack[0]) || (len(t.stack) > 1 && n == t.stack[1])) {
		return
	}
	if intrinsics.expect(.In_Active in node.flags, false) {
		return
	}
	a, b := node.a, node.b
	node.a, node.b = 0, 0
	if a >= t.attrs_floor && int(a) + int(b) == len(t.attrs) {
		(^runtime.Raw_Dynamic_Array)(&t.attrs).len = int(a)
	}
}

// Compacts non-LIFO dead attributes from the tail of `t.attrs` while preserving all live attributes.
// When `for_emit` is true, protects open elements, `<form>`, and floor-protected slices needed for
// emission; when false (validation), only `html`/`body` (`merge_attrs`) and `t.active` (`same_attrs`)
// can still inspect attributes (`validate_reclaim_cb` already skips while `<select>` is open).
@(private, cold)
tree_truncate_attrs :: #force_no_inline proc "contextless" (t: ^Html_Tree, for_emit: bool) {
	if for_emit && ((t.head != 0 && !t.head_done) || (t.frameset_ok && len(t.stack) > 1 && is_html(tree_node(t, t.stack[1]), .Body))) {
		t.attrs_trunc_at = u32(len(t.attrs)) + 64
		return
	}
	hi := t.attrs_floor
	if for_emit {
		for m in t.stack {
			mn := tree_node(t, m)
			// An open fostered element may have closed unemitted descendants whose attrs are still live.
			if .Moved in mn.flags {
				t.attrs_trunc_at = u32(len(t.attrs)) + 64
				return
			}
			if mn.b > 0 {
				hi = max(hi, mn.a + mn.b)
			}
		}
		if t.form != 0 {
			fn := tree_node(t, t.form)
			if fn.b > 0 {
				hi = max(hi, fn.a + fn.b)
			}
		}
	} else {
		for m in t.stack[:min(len(t.stack), 2)] {
			mn := tree_node(t, m)
			if mn.b > 0 {
				hi = max(hi, mn.a + mn.b)
			}
		}
	}
	for e in t.active {
		if e == 0 {
			continue
		}
		en := tree_node(t, e)
		if en.b > 0 {
			hi = max(hi, en.a + en.b)
		}
	}
	if int(hi) < len(t.attrs) {
		(^runtime.Raw_Dynamic_Array)(&t.attrs).len = int(hi)
	}
	t.attrs_trunc_at = u32(len(t.attrs)) + 64
}

// Reclaims every node in sibling range `[from ..< end)`, including descendants of `.Element` nodes.
@(private)
reclaim_subtrees_range :: proc "contextless" (t: ^Html_Tree, from, end: u32) {
	for k := from; k != end; {
		kn := tree_node(t, k)
		nxt := kn.next
		kn.parent, kn.prev, kn.next = 0, 0, 0
		if kn.kind == .Element {
			if kn.first != 0 {
				first := tree_node(t, kn.first)
				if kn.first == kn.last && first.kind == .Text && first.a == first.b {
					reclaim_single_text(t, kn, first)
				} else {
					reclaim_children(t, k, kn)
				}
			}
			reclaim_elem_slot(t, k, kn)
		} else {
			reclaim_node_ptr(t, k, kn)
		}
		k = nxt
	}
}

// Reclaims leading closed non-barrier children of open elements from `t.stack[start:]`.
@(private)
reclaim_stack_from :: proc "contextless" (t: ^Html_Tree, start: int) {
	for i in start ..< len(t.stack) {
		pn := tree_node(t, t.stack[i])
		c := pn.first
		for c != 0 {
			cn := tree_node(t, c)
			if .Open in cn.flags || (!t.head_done && c == t.head) || c == t.form {
				break
			}
			if c == pn.last && cn.kind == .Text {
				break
			}
			nxt := cn.next
			pn.first = nxt
			if nxt != 0 {
				tree_node(t, nxt).prev = 0
			} else {
				pn.last = 0
			}
			cn.parent, cn.prev, cn.next = 0, 0, 0
			if cn.kind == .Element {
				dec_elem_count(t, t.stack[i], pn, false)
				if cn.first != 0 {
					first := tree_node(t, cn.first)
					if cn.first == cn.last && first.kind == .Text && first.a == first.b {
						reclaim_single_text(t, cn, first)
					} else {
						reclaim_children(t, c, cn)
					}
				}
				reclaim_elem_slot(t, c, cn)
			} else {
				reclaim_node_ptr(t, c, cn)
			}
			c = nxt
		}
	}
}

// Reclaims closed non-barrier children inside an open `<table>` (`tbl`) while waiting for `</table>`
// after a speculative step-budget hit. Never touches `tbl`'s parent (preserving fostered siblings before `tbl`).
@(private, cold)
reclaim_open_table_subtree :: #force_no_inline proc "contextless" (t: ^Html_Tree, tbl: u32) {
	if .Select in t.open_tags {
		return
	}
	tbl_idx := -1
	for m, i in t.stack {
		if m == tbl {
			tbl_idx = i
			break
		}
	}
	if tbl_idx < 0 {
		return
	}
	reclaim_stack_from(t, tbl_idx)
	if len(t.attrs) >= int(t.attrs_trunc_at) {
		tree_truncate_attrs(t, false)
	}
}

// Counts `.Has_Elem` containers in sibling range `[first ..< end)` (pre-order) against `steps_in`.
// Returns `(hit_at, exceeded, consumed)` where `consumed` is the count of `.Has_Elem` elements visited.
@(private)
count_steps_range :: proc "contextless" (t: ^Html_Tree, first, end: u32, steps_in: u64) -> (hit_at: u64, exceeded: bool, consumed: u64) {
	steps := steps_in
	for top_sib := first; top_sib != end; top_sib = tree_node(t, top_sib).next {
		sn := tree_node(t, top_sib)
		if sn.kind != .Element || .Has_Elem not_in sn.flags {
			continue
		}
		cur := top_sib
		for cur != 0 {
			cn := tree_node(t, cur)
			if .Has_Elem in cn.flags {
				c := cn.first
				for c != 0 && tree_node(t, c).kind != .Element {
					c = tree_node(t, c).next
				}
				if c != 0 {
					consumed += 1
					steps -= 1
					if steps == 0 {
						return cn.lo, true, consumed
					}
					cur = c
					continue
				}
			}
			if cur == top_sib {
				break
			}
			for {
				nxt := tree_node(t, cur).next
				for nxt != 0 && tree_node(t, nxt).kind != .Element {
					nxt = tree_node(t, nxt).next
				}
				if nxt != 0 {
					cur = nxt
					break
				}
				cur = tree_node(t, cur).parent
				if cur == top_sib || cur == 0 {
					cur = 0
					break
				}
			}
		}
	}
	return 0, false, consumed
}
