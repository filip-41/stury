package ops_diff

import "core:mem"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// RFC 6902 JSON Patch generation from two `tape.Document`s (explicit stack),
// emitting `.Move` for intra-array and cross-container exact hash-matched subtrees.

Patch_Op_Kind :: enum u8 {
	Add,
	Remove,
	Replace,
	Move,
	Copy,
	Test,
}

// One RFC 6902 JSON Patch operation.
// For `.Add`, `.Replace`, and `.Test`, `(doc, node)` references a single value in a `tape.Document`, or `(doc, nodes)`
// references a virtual grouped array of 2+ nodes (XML `.Group` repeated elements) backed by `Patch.arena`.
Patch_Op :: struct {
	path:  string,
	from:  string,
	nodes: []tape.Node_Index,
	doc:   ^tape.Document,
	node:  tape.Node_Index,
	op:    Patch_Op_Kind,
}

when size_of(int) == 8 {
	#assert(size_of(Patch_Op) == 64)
}

// A generated RFC 6902 JSON Patch. Paths live in `arena`; free with `destroy_patch`.
// `ops` borrow `b`'s nodes via `(op.doc, op.node / op.nodes)`, so `b` must outlive `Patch` while ops are read.
// `partial` is true when either document holds only part of its values (`.Cut` or partial path read) and could not be patched.
Patch :: struct {
	ops:       []Patch_Op,
	truncated: bool,
	too_deep:  bool,
	partial:   bool,
	arena:     ^mem.Dynamic_Arena,
}

destroy_patch :: proc(p: ^Patch) {
	if p == nil {
		return
	}
	destroy_arena(&p.arena)
	p^ = {}
}

@(private = "file")
Patch_Task_Kind :: enum u8 {
	Diff,
	Emit_Op,
	Pop,
}

@(private = "file")
Patch_Task :: struct {
	a, b:     Val,
	step:     tape.Step,
	from_idx: int,
	depth:    u32,
	kind:     Patch_Task_Kind,
	op:       Patch_Op_Kind,
	has_s:    bool,
	has_from: bool,
}

when size_of(int) == 8 {
	#assert(size_of(Patch_Task) == 88)
}

@(private = "file")
Raw_Op :: struct {
	a_val:    Val,
	b_val:    Val,
	hash:     u64,
	path_off: u32,
	path_len: u32,
	from_off: u32,
	from_len: u32,
	depth:    u32,
	op:       Patch_Op_Kind,
	dead:     bool,
}

when size_of(int) == 8 {
	#assert(size_of(Raw_Op) == 80)
}

@(private = "file")
Patch_Sink :: struct {
	raw_ops:   [dynamic]Raw_Op,
	step_pool: [dynamic]tape.Step,
	has_rem:   bool,
	has_add:   bool,
}

@(private = "file")
op_steps :: #force_inline proc "contextless" (pool: []tape.Step, off, n: u32) -> []tape.Step #no_bounds_check {
	return pool[off:off + n] if n > 0 else nil
}

@(private = "file", require_results)
append_steps :: proc(pool: ^[dynamic]tape.Step, base: []tape.Step, extra: tape.Step, has_extra: bool) -> (off, n: u32, err: Error) #no_bounds_check {
	total := len(base) + (1 if has_extra else 0)
	if total == 0 {
		return 0, 0, nil
	}
	off_int := len(pool)
	need := off_int + total
	if need > cap(pool^) {
		reserve(pool, max(max(64, cap(pool^) * 2), need)) or_return
	}
	non_zero_resize(pool, need) or_return
	copy(pool[off_int:off_int + len(base)], base)
	if has_extra {
		pool[off_int + len(base)] = extra
	}
	return u32(off_int), u32(total), nil
}

@(private = "file", require_results)
emit_raw_op :: proc(
	d: ^Differ,
	sink: ^Patch_Sink,
	op: Patch_Op_Kind,
	a_val, b_val: Val,
	depth: u32,
	step: tape.Step = {},
	has_s := false,
	from_idx := 0,
	has_from := false,
) -> Error {
	if d.opts.max_changes > 0 {
		// Allow headroom so `(Remove, Add)` pairs can collapse into `.Move` before applying `max_changes`.
		cap_raw := max(int) if d.opts.max_changes > max(int) / 2 else d.opts.max_changes * 2
		if len(sink.raw_ops) >= cap_raw {
			d.truncated = true
			return nil
		}
	}
	if op == .Remove {
		sink.has_rem = true
	} else if op == .Add {
		sink.has_add = true
	}
	path_off, path_len := append_steps(&sink.step_pool, d.new[:], step, has_s) or_return
	from_off, from_len: u32
	if op == .Move {
		from_off, from_len = append_steps(&sink.step_pool, d.new[:], tape.Index(from_idx), has_from) or_return
	}
	append(&sink.raw_ops, Raw_Op{
		op       = op,
		path_off = path_off,
		path_len = path_len,
		from_off = from_off,
		from_len = from_len,
		a_val    = a_val,
		b_val    = b_val,
		depth    = depth,
	}) or_return
	return nil
}

// Generates a minimal sequential RFC 6902 JSON Patch turning document `a` into document `b`.
// Uses live array indices along LCS/Patience anchoring and collapses exact hash-matched subtrees into `.Move`
// ops so applying `patch.ops` in order to `a` always yields `b`.
// Honors `Options.max_edits`, `Options.max_changes`, `Options.max_depth`, and `Options.seed`; ignores `arrays`, `keys`, and `facts`.
@(require_results)
diff_to_patch :: proc(a, b: ^tape.Document, opts := Options{}, allocator := context.allocator) -> (p: Patch, err: Error) {
	if a == nil || b == nil {
		return {}, nil
	}
	if tape.is_partial_doc(a) || tape.is_partial_doc(b) {
		return {partial = true}, nil
	}
	d: Differ
	popts := Options{
		max_edits   = opts.max_edits,
		max_changes = opts.max_changes,
		max_depth   = opts.max_depth,
		seed        = opts.seed,
	}
	out_arena := open_differ(&d, a, b, popts, allocator) or_return
	defer mem.dynamic_arena_destroy(&d.scratch_arena)
	defer if out_arena != nil {
		destroy_arena(&out_arena)
	}

	sink: Patch_Sink
	sink.raw_ops.allocator = d.scratch
	sink.step_pool.allocator = d.scratch
	ra, pa := tape.root(d.readers[0])
	rb, pb := tape.root(d.readers[1])
	switch {
	case pa != .Found && pb != .Found:
	case pa != .Found:
		emit_raw_op(&d, &sink, .Add, {}, val_node(rb), 0) or_return
	case pb != .Found:
		emit_raw_op(&d, &sink, .Remove, val_node(ra), {}, 0) or_return
	case:
		alloc_hashes(&d, ra, rb) or_return
		stack := make([dynamic]Patch_Task, 0, 32, d.scratch) or_return
		append(&stack, Patch_Task{kind = .Diff, a = val_node(ra), b = val_node(rb), depth = 0}) or_return

		patch_loop: for len(stack) > 0 {
			if d.scratch_gate.refused {
				return {}, .Out_Of_Memory
			}
			if d.too_deep || d.truncated {
				break patch_loop
			}
			task := pop(&stack)
			switch task.kind {
			case .Pop:
				pop(&d.new)
			case .Emit_Op:
				emit_raw_op(&d, &sink, task.op, task.a, task.b, task.depth, task.step, task.has_s, task.from_idx, task.has_from) or_return
			case .Diff:
				if task.has_s {
					append(&stack, Patch_Task{kind = .Pop}) or_return
					append(&d.new, task.step) or_return
				}
				na, nb, depth := task.a, task.b, int(task.depth)
				ca, cb := val_class(a, na), val_class(b, nb)
				if ca != cb {
					emit_raw_op(&d, &sink, .Replace, {}, nb, u32(depth)) or_return
					continue
				}
				if ca != .Array && ca != .Object {
					if !scalars_equal(&d, na.node, nb.node, ca, 0, 1) {
						if d.scratch_gate.refused {
							return {}, .Out_Of_Memory
						}
						emit_raw_op(&d, &sink, .Replace, {}, nb, u32(depth)) or_return
					}
					continue
				}
				if depth >= d.opts.max_depth {
					if !vals_equal_exact(&d, na, nb, depth, 0, 1) {
						if d.scratch_gate.refused {
							return {}, .Out_Of_Memory
						}
						if d.too_deep {
							break patch_loop
						}
						emit_raw_op(&d, &sink, .Replace, {}, nb, u32(depth)) or_return
					}
					continue
				}
				if vals_equal(&d, na, nb, depth) {
					continue
				}
				if d.scratch_gate.refused {
					return {}, .Out_Of_Memory
				}
				if d.too_deep {
					break patch_loop
				}
				if ca == .Object {
					push_patch_object(&d, &stack, na.node, nb.node, depth, &sink) or_return
				} else {
					push_patch_array(&d, &stack, na, nb, depth, &sink) or_return
				}
			}
		}
	}

	if d.scratch_gate.refused {
		return {}, .Out_Of_Memory
	}
	if !d.too_deep && !d.truncated && sink.has_rem && sink.has_add {
		collapse_cross_moves(&d, &sink) or_return
		if d.scratch_gate.refused {
			return {}, .Out_Of_Memory
		}
	}
	if len(sink.raw_ops) == 0 {
		destroy_arena(&out_arena)
		return {truncated = d.truncated, too_deep = d.too_deep}, nil
	}

	op_cap := min(len(sink.raw_ops), d.opts.max_changes) if d.opts.max_changes > 0 else len(sink.raw_ops)
	ops := make([dynamic]Patch_Op, 0, op_cap, d.allocator) or_return
	pool := sink.step_pool[:]
	for ro in sink.raw_ops {
		if ro.dead {
			continue
		}
		if d.opts.max_changes > 0 && len(ops) >= d.opts.max_changes {
			d.truncated = true
			break
		}
		ptr := tape.pointer_of(op_steps(pool, ro.path_off, ro.path_len), d.allocator) or_return
		po := Patch_Op{op = ro.op, path = ptr, node = tape.NO_NODE}
		if ro.op == .Move {
			po.from = tape.pointer_of(op_steps(pool, ro.from_off, ro.from_len), d.allocator) or_return
		} else if ro.op != .Remove {
			po.doc = d.docs[1]
			if len(ro.b_val.group) > 0 {
				po.nodes = slice.clone(ro.b_val.group, d.allocator) or_return
			} else {
				po.node = ro.b_val.node
			}
		}
		append(&ops, po) or_return
	}

	if len(ops) == 0 {
		destroy_arena(&out_arena)
	}
	p = {
		ops       = ops[:],
		truncated = d.truncated,
		too_deep  = d.too_deep,
		arena     = out_arena,
	}
	out_arena = nil
	return p, nil
}

@(private = "file", require_results)
push_patch_object :: proc(d: ^Differ, stack: ^[dynamic]Patch_Task, a, b: tape.Node_Index, depth: int, sink: ^Patch_Sink) -> Error {
	members, undecodable := collect_object_members(d, a, b) or_return
	if undecodable {
		emit_raw_op(d, sink, .Replace, val_node(a), val_node(b), u32(depth)) or_return
		d.truncated = true
		return nil
	}
	#reverse for m in members {
		step := tape.Step(tape.Name(m.name))
		switch {
		case m.has[0] && m.has[1]:
			append(stack, Patch_Task{kind = .Diff, a = m.vals[0], b = m.vals[1], step = step, has_s = true, depth = u32(depth + 1)}) or_return
		case m.has[0]:
			append(stack, Patch_Task{kind = .Emit_Op, op = .Remove, a = m.vals[0], step = step, has_s = true, depth = u32(depth + 1)}) or_return
		case m.has[1]:
			append(stack, Patch_Task{kind = .Emit_Op, op = .Add, b = m.vals[1], step = step, has_s = true, depth = u32(depth + 1)}) or_return
		}
	}
	return nil
}

// Live array position tracker: inline flat array for `<= 128` total elements,
// O(log N) iterative parent/size implicit treap for larger arrays.
@(private = "file")
LIVE_INLINE_CAP :: 128

@(private = "file")
LIVE_FINALIZED :: -1

@(private = "file")
TREAP_NIL :: i32(-1)

@(private = "file")
Treap_Node :: struct {
	left, right, parent: i32,
	size:                i32,
	id:                  i32,
	prio:                u32,
}

@(private = "file")
Live_Seq :: struct {
	small:     [LIVE_INLINE_CAP]int,
	nodes:     [dynamic]Treap_Node,
	node_of:   []i32,
	root:      i32,
	total:     int,
	use_treap: bool,
}

@(private = "file")
treap_prio :: #force_inline proc "contextless" (u: i32) -> u32 {
	return u32(spell.mix64(u64(u) + 0x9E3779B97F4A7C15) >> 32)
}

@(private = "file")
treap_sz :: #force_inline proc "contextless" (nodes: []Treap_Node, u: i32) -> i32 #no_bounds_check {
	return nodes[u].size if u >= 0 else 0
}

@(private = "file")
treap_pull :: #force_inline proc "contextless" (nodes: []Treap_Node, u: i32) #no_bounds_check {
	nodes[u].size = 1 + treap_sz(nodes, nodes[u].left) + treap_sz(nodes, nodes[u].right)
}

@(private = "file")
treap_at_node :: proc "contextless" (nodes: []Treap_Node, root: i32, pos: int) -> i32 #no_bounds_check {
	cur := root
	rem := i32(pos)
	for cur >= 0 {
		lsz := treap_sz(nodes, nodes[cur].left)
		if rem < lsz {
			cur = nodes[cur].left
		} else if rem == lsz {
			return cur
		} else {
			rem -= lsz + 1
			cur = nodes[cur].right
		}
	}
	return TREAP_NIL
}

@(private = "file")
treap_split :: proc "contextless" (nodes: []Treap_Node, root: i32, k: int) -> (l_root, r_root: i32) #no_bounds_check {
	l_root, r_root = TREAP_NIL, TREAP_NIL
	l_last, r_last := TREAP_NIL, TREAP_NIL
	lp, rp := &l_root, &r_root
	cur, rem := root, i32(k)
	for cur >= 0 {
		lsz := treap_sz(nodes, nodes[cur].left)
		if rem <= lsz {
			rp^ = cur; nodes[cur].parent = r_last; r_last = cur
			rp = &nodes[cur].left; cur = nodes[cur].left
		} else {
			rem -= lsz + 1
			lp^ = cur; nodes[cur].parent = l_last; l_last = cur
			lp = &nodes[cur].right; cur = nodes[cur].right
		}
	}
	lp^ = TREAP_NIL; rp^ = TREAP_NIL
	for p := l_last; p >= 0; p = nodes[p].parent { treap_pull(nodes, p) }
	for p := r_last; p >= 0; p = nodes[p].parent { treap_pull(nodes, p) }
	return
}

@(private = "file")
treap_merge :: proc "contextless" (nodes: []Treap_Node, a_in, b_in: i32) -> i32 #no_bounds_check {
	root, last, a, b := TREAP_NIL, TREAP_NIL, a_in, b_in
	dst := &root
	for a >= 0 && b >= 0 {
		if nodes[a].prio >= nodes[b].prio {
			dst^ = a; nodes[a].parent = last; last = a
			dst = &nodes[a].right; a = nodes[a].right
		} else {
			dst^ = b; nodes[b].parent = last; last = b
			dst = &nodes[b].left; b = nodes[b].left
		}
	}
	tail := a if a >= 0 else b
	dst^ = tail
	if tail >= 0 { nodes[tail].parent = last }
	for p := last; p >= 0; p = nodes[p].parent { treap_pull(nodes, p) }
	return root
}

@(private = "file")
treap_extract :: proc "contextless" (nodes: []Treap_Node, root: ^i32, pos: int) -> i32 #no_bounds_check {
	left, rest := treap_split(nodes, root^, pos)
	mid, right := treap_split(nodes, rest, 1)
	root^ = treap_merge(nodes, left, right)
	return mid
}

@(private = "file", require_results)
live_init :: proc(d: ^Differ, n, m: int) -> (l: Live_Seq, err: Error) #no_bounds_check {
	l.root = TREAP_NIL
	l.total = n
	if n + m <= LIVE_INLINE_CAP {
		for i in 0 ..< n { l.small[i] = i }
		return l, nil
	}
	l.use_treap = true
	l.nodes = make([dynamic]Treap_Node, n, n + m, d.scratch) or_return
	l.node_of = make([]i32, n, d.scratch) or_return
	last := TREAP_NIL
	for i in 0 ..< n {
		u := i32(i)
		l.node_of[i] = u
		l.nodes[u] = {left = TREAP_NIL, right = TREAP_NIL, parent = TREAP_NIL, size = 1, id = u, prio = treap_prio(u)}
		prev := TREAP_NIL
		for last >= 0 && l.nodes[last].prio < l.nodes[u].prio {
			treap_pull(l.nodes[:], last)
			prev = last
			last = l.nodes[last].parent
		}
		l.nodes[u].left = prev
		if prev >= 0 { l.nodes[prev].parent = u }
		l.nodes[u].parent = last
		if last >= 0 { l.nodes[last].right = u } else { l.root = u }
		last = u
	}
	for p := last; p >= 0; p = l.nodes[p].parent { treap_pull(l.nodes[:], p) }
	return l, nil
}

@(private = "file")
live_at :: proc "contextless" (l: ^Live_Seq, pos: int) -> int #no_bounds_check {
	return int(l.nodes[treap_at_node(l.nodes[:], l.root, pos)].id) if l.use_treap else l.small[pos]
}

@(private = "file")
live_pos_of :: proc "contextless" (l: ^Live_Seq, id: int) -> int #no_bounds_check {
	if !l.use_treap {
		for k in 0 ..< l.total {
			if l.small[k] == id { return k }
		}
		return l.total
	}
	u := l.node_of[id]
	if u < 0 {
		return l.total
	}
	pos := int(treap_sz(l.nodes[:], l.nodes[u].left))
	for l.nodes[u].parent >= 0 {
		p := l.nodes[u].parent
		if l.nodes[p].right == u { pos += int(treap_sz(l.nodes[:], l.nodes[p].left)) + 1 }
		u = p
	}
	return pos
}

@(private = "file")
live_finalize_at :: proc "contextless" (l: ^Live_Seq, pos: int) #no_bounds_check {
	if !l.use_treap {
		l.small[pos] = LIVE_FINALIZED
		return
	}
	u := treap_at_node(l.nodes[:], l.root, pos)
	if old := l.nodes[u].id; old >= 0 { l.node_of[old] = TREAP_NIL }
	l.nodes[u].id = LIVE_FINALIZED
}

@(private = "file")
live_remove_at :: proc "contextless" (l: ^Live_Seq, pos: int) #no_bounds_check {
	l.total -= 1
	if !l.use_treap {
		if pos < l.total { copy(l.small[pos:l.total], l.small[pos + 1:l.total + 1]) }
		return
	}
	mid := treap_extract(l.nodes[:], &l.root, pos)
	if mid >= 0 && l.nodes[mid].id >= 0 { l.node_of[l.nodes[mid].id] = TREAP_NIL }
}

@(private = "file", require_results)
live_insert_finalized :: proc(l: ^Live_Seq, pos: int) -> Error #no_bounds_check {
	if !l.use_treap {
		if pos < l.total { copy(l.small[pos + 1:l.total + 1], l.small[pos:l.total]) }
		l.small[pos] = LIVE_FINALIZED
		l.total += 1
		return nil
	}
	u := i32(len(l.nodes))
	append(&l.nodes, Treap_Node{left = TREAP_NIL, right = TREAP_NIL, parent = TREAP_NIL, size = 1, id = LIVE_FINALIZED, prio = treap_prio(u)}) or_return
	ns := l.nodes[:]
	left, right := treap_split(ns, l.root, pos)
	l.root = treap_merge(ns, treap_merge(ns, left, u), right)
	l.total += 1
	return nil
}

@(private = "file")
live_move :: proc "contextless" (l: ^Live_Seq, from_pos, to_pos: int) #no_bounds_check {
	if !l.use_treap {
		id := l.small[from_pos]
		if from_pos < to_pos {
			copy(l.small[from_pos:to_pos], l.small[from_pos + 1:to_pos + 1])
		} else if to_pos < from_pos {
			copy(l.small[to_pos + 1:from_pos + 1], l.small[to_pos:from_pos])
		}
		l.small[to_pos] = id
		return
	}
	ns := l.nodes[:]
	mid := treap_extract(ns, &l.root, from_pos)
	l2, r2 := treap_split(ns, l.root, to_pos)
	l.root = treap_merge(ns, treap_merge(ns, l2, mid), r2)
}

@(private = "file", require_results)
push_patch_array :: proc(
	d: ^Differ,
	stack: ^[dynamic]Patch_Task,
	a, b: Val,
	depth: int,
	sink: ^Patch_Sink,
) -> Error {
	xs := val_elements(d, 0, a) or_return
	ys := val_elements(d, 1, b) or_return
	seq, ok := sequence_align(d, xs, ys, depth, for_patch = true) or_return
	if d.too_deep {
		return nil
	}
	if !ok {
		emit_raw_op(d, sink, .Replace, {}, b, u32(depth)) or_return
		d.truncated = true
		return nil
	}
	if len(xs) == 0 {
		for j := len(ys) - 1; j >= 0; j -= 1 {
			append(stack, Patch_Task{kind = .Emit_Op, op = .Add, b = val_node(ys[j]), step = tape.Index(j), has_s = true, depth = u32(depth + 1)}) or_return
		}
		return nil
	}
	if len(ys) == 0 {
		for i := len(xs) - 1; i >= 0; i -= 1 {
			append(stack, Patch_Task{kind = .Emit_Op, op = .Remove, a = val_node(xs[i]), step = tape.Index(0), has_s = true, depth = u32(depth + 1)}) or_return
		}
		return nil
	}

	live := live_init(d, len(xs), len(ys)) or_return
	base := len(stack)
	for j in 0 ..< len(ys) {
		switch {
		case seq.pair_x[j] >= 0:
			target_i := seq.pair_x[j]
			target_pos := live_pos_of(&live, target_i)
			for {
				cur_id := live_at(&live, j)
				if cur_id == target_i {
					break
				}
				if cur_id >= 0 && seq.move_src[cur_id] >= 0 {
					if seq.move_src[cur_id] >= target_pos && live.total <= 256 {
						dest := min(seq.move_src[cur_id], live.total - 1)
						append(stack, Patch_Task{kind = .Emit_Op, op = .Move, from_idx = j, step = tape.Index(dest), has_from = true, has_s = true, depth = u32(depth + 1)}) or_return
						live_move(&live, j, dest)
						target_pos -= 1
					} else {
						// Move `target_i` directly to `j` so `cur_id` never cycles in front of `target_i`.
						append(stack, Patch_Task{kind = .Emit_Op, op = .Move, from_idx = target_pos, step = tape.Index(j), has_from = true, has_s = true, depth = u32(depth + 1)}) or_return
						live_move(&live, target_pos, j)
						break
					}
				} else {
					a_val := val_node(xs[cur_id])
					append(stack, Patch_Task{kind = .Emit_Op, op = .Remove, a = a_val, step = tape.Index(j), has_s = true, depth = u32(depth + 1)}) or_return
					live_remove_at(&live, j)
					target_pos -= 1
				}
			}
			live_finalize_at(&live, j)
			if !seq.exact[j] {
				append(stack, Patch_Task{kind = .Diff, a = val_node(xs[target_i]), b = val_node(ys[j]), step = tape.Index(j), has_s = true, depth = u32(depth + 1)}) or_return
			}

		case seq.move_dst[j] >= 0:
			src_i := seq.move_dst[j]
			pos := live_pos_of(&live, src_i)
			if pos != j {
				append(stack, Patch_Task{kind = .Emit_Op, op = .Move, from_idx = pos, step = tape.Index(j), has_from = true, has_s = true, depth = u32(depth + 1)}) or_return
				live_move(&live, pos, j)
			}
			live_finalize_at(&live, j)

		case:
			if j < live.total {
				cur_id := live_at(&live, j)
				if cur_id >= 0 && seq.pair_y[cur_id] < 0 && seq.move_src[cur_id] < 0 {
					live_finalize_at(&live, j)
					append(stack, Patch_Task{kind = .Diff, a = val_node(xs[cur_id]), b = val_node(ys[j]), step = tape.Index(j), has_s = true, depth = u32(depth + 1)}) or_return
					continue
				}
			}
			append(stack, Patch_Task{kind = .Emit_Op, op = .Add, b = val_node(ys[j]), step = tape.Index(j), has_s = true, depth = u32(depth + 1)}) or_return
			live_insert_finalized(&live, j) or_return
		}
	}

	for live.total > len(ys) {
		cur_id := live_at(&live, len(ys))
		a_val := val_node(xs[cur_id])
		append(stack, Patch_Task{kind = .Emit_Op, op = .Remove, a = a_val, step = tape.Index(len(ys)), has_s = true, depth = u32(depth + 1)}) or_return
		live_remove_at(&live, len(ys))
	}

	slice.reverse(stack[base:])
	return nil
}

// Cross-container `.Move` collapsing with exact hash+value verification and sequential ancestor-array path invariants.

@(private = "file")
steps_has_prefix :: proc "contextless" (path, prefix: []tape.Step) -> bool #no_bounds_check {
	return len(path) >= len(prefix) && tape.steps_equal(path[:len(prefix)], prefix)
}

@(private = "file")
path_has_index :: proc "contextless" (path: []tape.Step) -> bool #no_bounds_check {
	for s in path {
		if _, is_idx := s.(tape.Index); is_idx {
			return true
		}
	}
	return false
}

@(private = "file")
path_touches_arr :: proc "contextless" (p, parent: []tape.Step, min_idx: int, len_mut: bool) -> bool #no_bounds_check {
	if !steps_has_prefix(p, parent) || len(p) <= len(parent) {
		return false
	}
	// A length-changing op at `len(parent) + 1` shifts every index in `parent` (even `< min_idx`);
	// nested/replace ops only depend on `parent` at indices `>= min_idx`.
	if len_mut && len(p) == len(parent) + 1 {
		return true
	}
	iv, is_idx := p[len(parent)].(tape.Index)
	return !is_idx || int(iv) >= min_idx
}

// Returns true iff `op` changes the length or membership of any array prefix of `target`,
// touches `target`'s parent array at index `>= idx` (or mutates its length at any index), or mutates an ancestor of `target`.
@(private = "file")
op_affects_path :: proc "contextless" (op: Raw_Op, pool, target: []tape.Step) -> bool #no_bounds_check {
	op_path := op_steps(pool, op.path_off, op.path_len)
	op_from := op_steps(pool, op.from_off, op.from_len)
	if steps_has_prefix(target, op_path) || (op.op == .Move && steps_has_prefix(target, op_from)) {
		return true
	}
	mut_len := op.op == .Add || op.op == .Remove || op.op == .Move
	n := len(target)
	if n > 0 {
		if idx_step, is_arr_elem := target[n - 1].(tape.Index); is_arr_elem {
			parent := target[:n - 1]
			idx := int(idx_step)
			if path_touches_arr(op_path, parent, idx, mut_len) || (op.op == .Move && path_touches_arr(op_from, parent, idx, true)) {
				return true
			}
		}
	}
	if !mut_len {
		return false
	}
	for s, k in target[:max(0, n - 1)] {
		if _, is_idx := s.(tape.Index); !is_idx {
			continue
		}
		arr_pfx := target[:k]
		if len(op_path) == k + 1 && steps_has_prefix(op_path, arr_pfx) {
			return true
		}
		if op.op == .Move && len(op_from) == k + 1 && steps_has_prefix(op_from, arr_pfx) {
			return true
		}
	}
	return false
}

@(private = "file")
range_unaffected :: proc "contextless" (raw_ops: []Raw_Op, pool: []tape.Step, lo, hi: int, target: []tape.Step, budget: ^int) -> bool #no_bounds_check {
	if lo >= hi {
		return true
	}
	if !path_has_index(target) {
		return true
	}
	for k in lo ..< hi {
		if budget^ <= 0 {
			return false
		}
		budget^ -= 1
		op := raw_ops[k]
		if !op.dead && op_affects_path(op, pool, target) {
			return false
		}
	}
	return true
}

@(private = "file")
can_defer_arr_remove :: proc "contextless" (
	raw_ops: []Raw_Op,
	pool: []tape.Step,
	lo, hi: int,
	r_parent: []tape.Step,
	idx_r: int,
	a_path: []tape.Step,
	budget: ^int,
) -> bool #no_bounds_check {
	if path_has_index(r_parent) || steps_has_prefix(a_path, r_parent) {
		return false
	}
	for k in lo ..< hi {
		if budget^ <= 0 {
			return false
		}
		budget^ -= 1
		op := raw_ops[k]
		if op.dead {
			continue
		}
		if path_blocks_remove(op_steps(pool, op.path_off, op.path_len), r_parent, idx_r, op.op == .Add || op.op == .Move) {
			return false
		}
		if op.op == .Move && path_blocks_remove(op_steps(pool, op.from_off, op.from_len), r_parent, idx_r, false) {
			return false
		}
	}
	return true
}

@(private = "file")
path_blocks_remove :: #force_inline proc "contextless" (path, parent: []tape.Step, idx_r: int, block_add_move: bool) -> bool #no_bounds_check {
	if !steps_has_prefix(path, parent) {
		return false
	}
	if len(path) == len(parent) {
		return true
	}
	iv, is_idx := path[len(parent)].(tape.Index)
	return !is_idx || int(iv) < idx_r || block_add_move
}

@(private = "file")
shift_step_at :: #force_inline proc "contextless" (path, prefix: []tape.Step, min_idx, delta: int) #no_bounds_check {
	if steps_has_prefix(path, prefix) && len(path) > len(prefix) {
		if iv, is_idx := path[len(prefix)].(tape.Index); is_idx && int(iv) >= min_idx {
			path[len(prefix)] = tape.Index(int(iv) + delta)
		}
	}
}

@(private = "file")
shift_arr_indices :: proc "contextless" (raw_ops: []Raw_Op, pool: []tape.Step, lo, hi: int, prefix: []tape.Step, min_idx, delta: int) #no_bounds_check {
	for k in lo ..< hi {
		op := raw_ops[k]
		if op.dead {
			continue
		}
		shift_step_at(op_steps(pool, op.path_off, op.path_len), prefix, min_idx, delta)
		if op.op == .Move {
			shift_step_at(op_steps(pool, op.from_off, op.from_len), prefix, min_idx, delta)
		}
	}
}

@(private = "file", require_results)
collapse_cross_moves :: proc(d: ^Differ, sink: ^Patch_Sink) -> Error #no_bounds_check {
	raw_ops := sink.raw_ops[:]
	pool := sink.step_pool[:]
	rem_classes, add_classes: bit_set[Class]
	rem_count, add_count := 0, 0
	for op in raw_ops {
		if op.dead || op.path_len == 0 {
			continue
		}
		if op.op == .Remove {
			rem_classes += {val_class(d.docs[0], op.a_val)}
			rem_count += 1
		} else if op.op == .Add {
			add_classes += {val_class(d.docs[1], op.b_val)}
			add_count += 1
		}
	}
	common := rem_classes & add_classes
	if common == {} {
		return nil
	}

	rem_idxs := make([dynamic]int, 0, rem_count, d.scratch) or_return
	add_idxs := make([dynamic]int, 0, add_count, d.scratch) or_return
	for op, i in raw_ops {
		if op.dead || op.path_len == 0 {
			continue
		}
		if op.op == .Remove {
			if val_class(d.docs[0], op.a_val) in common {
				append(&rem_idxs, i) or_return
			}
		} else if op.op == .Add {
			if val_class(d.docs[1], op.b_val) in common {
				append(&add_idxs, i) or_return
			}
		}
	}

	for r in rem_idxs {
		raw_ops[r].hash = hash_val(d, 0, raw_ops[r].a_val, int(raw_ops[r].depth))
		if d.scratch_gate.refused {
			return .Out_Of_Memory
		}
		if d.too_deep {
			d.too_deep = false
			return nil
		}
	}
	for a in add_idxs {
		raw_ops[a].hash = hash_val(d, 1, raw_ops[a].b_val, int(raw_ops[a].depth))
		if d.scratch_gate.refused {
			return .Out_Of_Memory
		}
		if d.too_deep {
			d.too_deep = false
			return nil
		}
	}

	if len(rem_idxs) > int(max(i32)) || len(add_idxs) > int(max(i32)) {
		return nil
	}
	cap_b := next_pow2(2 * len(rem_idxs))
	buckets := make([]Hash_Bucket, cap_b, d.scratch) or_return
	next_r := make([]int, len(rem_idxs), d.scratch) or_return
	used_r := make([]bool, len(rem_idxs), d.scratch) or_return
	mask := u64(cap_b - 1)

	Probe_Ctx :: struct {
		raw_ops:  []Raw_Op,
		rem_idxs: []int,
	}
	get_rem_val :: proc(ctx: rawptr, ri: int) -> Val #no_bounds_check {
		c := (^Probe_Ctx)(ctx)
		return c.raw_ops[c.rem_idxs[ri]].a_val
	}
	pctx := Probe_Ctx{raw_ops = raw_ops, rem_idxs = rem_idxs[:]}

	#reverse for r, ri in rem_idxs {
		ro := raw_ops[r]
		slot, found := hash_bucket_probe(d, buckets, mask, ro.hash, true, 0, ro.a_val, int(ro.depth), get_rem_val, &pctx) or_return
		if d.too_deep || d.work <= 0 {
			d.too_deep = false
			return nil
		}
		if slot < 0 {
			continue
		}
		hash_bucket_insert(buckets, next_r, slot, found, ro.hash, ri)
	}

	Move_Pair :: struct {
		r, a: int,
	}
	pairs := make([dynamic]Move_Pair, 0, min(len(rem_idxs), len(add_idxs)), d.scratch) or_return
	for a in add_idxs {
		ao := raw_ops[a]
		a_path := op_steps(pool, ao.path_off, ao.path_len)
		slot, found := hash_bucket_probe(d, buckets, mask, ao.hash, true, 1, ao.b_val, int(ao.depth), get_rem_val, &pctx) or_return
		if d.too_deep || d.work <= 0 {
			d.too_deep = false
			break
		}
		if !found {
			continue
		}
		b := &buckets[slot]
		// Advance head past already-consumed `used_r` entries to prevent O(M^2) duplicate scans.
		for b.first_x >= 0 && used_r[b.first_x] {
			b.first_x = i32(next_r[b.first_x])
		}
		best_ri := -1
		best_dist := max(int)
		steps := 0
		for ri := int(b.first_x); ri >= 0 && steps < 8; ri = next_r[ri] {
			steps += 1
			if used_r[ri] {
				continue
			}
			r := rem_idxs[ri]
			r_path := op_steps(pool, raw_ops[r].path_off, raw_ops[r].path_len)
			if steps_has_prefix(a_path, r_path) {
				continue
			}
			dist := abs(a - r)
			if dist < best_dist {
				best_dist = dist
				best_ri = ri
			}
		}
		if best_ri >= 0 {
			used_r[best_ri] = true
			if best_ri == int(b.first_x) {
				b.first_x = i32(next_r[best_ri])
			}
			append(&pairs, Move_Pair{r = rem_idxs[best_ri], a = a}) or_return
		}
	}

	if len(pairs) == 0 {
		return nil
	}
	base_sort.by(pairs[:], proc(x, y: Move_Pair) -> bool {
		dx, dy := abs(x.a - x.r), abs(y.a - y.r)
		if dx != dy {
			return dx < dy
		}
		return min(x.r, x.a) < min(y.r, y.a)
	})

	scan_budget := 64 << 10
	for pr in pairs {
		r, a := pr.r, pr.a
		if raw_ops[r].dead || raw_ops[a].dead {
			continue
		}
		ro, ao := raw_ops[r], raw_ops[a]
		r_path := op_steps(pool, ro.path_off, ro.path_len)
		a_path := op_steps(pool, ao.path_off, ao.path_len)
		if steps_has_prefix(a_path, r_path) {
			continue
		}
		r_parent := r_path[:len(r_path) - 1]
		r_idx_step, r_is_arr := r_path[len(r_path) - 1].(tape.Index)

		at_a_lo := r + 1 if r < a else a
		at_a_hi := a if r < a else r
		at_r_lo := r if r < a else a + 1
		at_r_hi := a if r < a else r + 1

		if range_unaffected(raw_ops, pool, at_a_lo, at_a_hi, r_path, &scan_budget) {
			raw_ops[a].op = .Move
			raw_ops[a].from_off = ro.path_off
			raw_ops[a].from_len = ro.path_len
			raw_ops[r].dead = true
		} else if range_unaffected(raw_ops, pool, at_r_lo, at_r_hi, a_path, &scan_budget) {
			raw_ops[r].op = .Move
			raw_ops[r].from_off = ro.path_off
			raw_ops[r].from_len = ro.path_len
			raw_ops[r].path_off = ao.path_off
			raw_ops[r].path_len = ao.path_len
			raw_ops[a].dead = true
		} else if r < a && a - r <= 512 && r_is_arr && can_defer_arr_remove(raw_ops, pool, r + 1, a, r_parent, int(r_idx_step), a_path, &scan_budget) {
			shift_arr_indices(raw_ops, pool, r + 1, a, r_parent, int(r_idx_step), 1)
			raw_ops[a].op = .Move
			raw_ops[a].from_off = ro.path_off
			raw_ops[a].from_len = ro.path_len
			raw_ops[r].dead = true
		}
	}
	return nil
}
