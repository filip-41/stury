package html

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// Streaming tree frontier reclamation, dead-attribute compaction, and streaming HTML5 validation.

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

// Reclaims a finalized detached element node slot unless still referenced by `t.form`, `t.head`, or `t.active`.
@(private)
reclaim_elem_slot :: #force_inline proc "contextless" (t: ^Html_Tree, n: u32, node: ^Tree_Node) {
	if intrinsics.expect(n == t.form || n == t.head || .In_Active in node.flags, false) {
		return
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
// Caller guarantees `node.b > 0`.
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

@(private = "file")
Validate_Driver :: struct {
	tree:   Html_Tree,
	stride: u32,
}

// Streaming HTML5 validation when `budget.steps == 0`: builds the WHATWG tree while periodically
// reclaiming closed non-barrier subtrees and dead attributes so peak memory stays O(depth).
@(private)
validate_tree_stream :: proc(
	src: []u8,
	tree_spec: Tree_Spec,
	opts: Options,
	fopts: Fragment_Options,
	allocator: runtime.Allocator,
) -> (
	first_err: Parse_Error,
	has_err: bool,
	terr: tape.Error,
) {
	d: Validate_Driver
	from, start, ierr := tree_start_sniff(&d.tree, src, tree_spec, opts, fopts, 0, .First, allocator, streaming = true)
	if ierr != nil {
		return {}, false, ierr
	}
	defer tree_destroy(&d.tree)
	d.stride = STREAM_BATCH_BUDGET if opts.budget.memory != 0 else STREAM_BATCH_DEFAULT
	d.tree.flush_ctx = &d
	d.tree.flush_cb = validate_reclaim_cb
	d.tree.flush_at = d.stride

	_, tok_err, _ := tokenize(src, &d.tree, on_token, start, from = from, in_foreign = d.tree.in_foreign, allocator = allocator, ctx = &d.tree.ctx)
	if ferr := tree_finish(&d.tree, u64(len(src)), tok_err); ferr != nil {
		return {}, false, ferr
	}
	if len(d.tree.errors) > 0 {
		return d.tree.errors[0], true, nil
	}
	return {}, false, nil
}

@(private = "file", cold)
validate_reclaim_cb :: proc "contextless" (ctx: rawptr) -> bool {
	d := (^Validate_Driver)(ctx)
	t := &d.tree
	if d.stride == STREAM_BATCH_DEFAULT && t.at + 256 >= u64(len(t.src)) {
		t.flush_at = max(u32)
		return false
	}
	t.flush_at = t.close_gen + d.stride
	if .Select in t.open_tags {
		return false
	}
	start := min(t.reclaim_from, len(t.stack))
	t.reclaim_from = max(int)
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
	if len(t.attrs) >= int(t.attrs_trunc_at) {
		tree_truncate_attrs(t, false)
	}
	return false
}
