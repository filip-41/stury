package sq

import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/query"

// Streaming comprehension engine (`for`), grouping (`group`), algebraic group fast paths,
// ordering barriers, and stable total-order sorting.

// ---------------------------------------------------------------------------
// Order-by row snapshots, stable sort, and unified top-k Order_Collector
// ---------------------------------------------------------------------------

@(private)
Row_Snapshot :: struct {
	frame:       Ctx_Slots_Frame,
	keys:        []query.Value,
	group_index: int,
	seq:         i64,
}

@(private)
snapshot_row :: proc(ctx: ^Eval_Ctx, keys: []query.Value, group_index := -1, seq: i64 = 0) -> (Row_Snapshot, query.Status) {
	snap := Row_Snapshot{keys = keys, group_index = group_index, seq = seq}
	if st := ctx_frame_save(ctx, &snap.frame, save_seqs = false); st != .Ok {
		return {}, st
	}
	return snap, .Ok
}

@(private)
release_keys_slice :: proc(ctx: ^Eval_Ctx, keys: []query.Value) {
	for k in keys { query.release(ctx.h, k) }
	if keys != nil { delete(keys, query.heap_allocator(ctx.h)) }
}

@(private)
release_snapshot :: proc(ctx: ^Eval_Ctx, snap: ^Row_Snapshot) {
	ctx_frame_destroy(ctx, &snap.frame)
	release_keys_slice(ctx, snap.keys)
	snap^ = {}
}

@(private)
compare_order_keys :: proc(ctx: ^Eval_Ctx, ka, kb: []query.Value, items: []Order_Item) -> (int, query.Status) {
	for item, i in items {
		if st := ctx_step(ctx); st != .Ok { return 0, st }
		if i >= len(ka) || i >= len(kb) { break }
		cmp, cst := compare_order_key(ctx, ka[i], kb[i], item.has_nulls && item.nulls_first, item.descending)
		if cst != .Ok || cmp != 0 { return cmp, cst }
	}
	return 0, .Ok
}

@(private = "file")
Snap_Sort_Ctx :: struct {
	ctx:   ^Eval_Ctx,
	items: []Order_Item,
}

@(private = "file")
snap_less :: proc(sc: ^Snap_Sort_Ctx, a, b: Row_Snapshot) -> (bool, query.Status) {
	cmp, cst := compare_order_keys(sc.ctx, a.keys, b.keys, sc.items)
	if cst != .Ok { return false, cst }
	if cmp != 0 { return cmp < 0, .Ok }
	return a.seq < b.seq, .Ok
}

@(private = "file")
single_order_collation :: proc(snaps: []Row_Snapshot, item: Order_Item) -> (coll: query.Collation, ok: bool) {
	if item.has_nulls && item.nulls_first {
		return SQ_ORDER_NULLS_FIRST, true
	}
	for sn in snaps {
		if len(sn.keys) == 0 || is_nullish(sn.keys[0]) { return {}, false }
	}
	return SQ_VALUE_COLL, true
}

@(private)
sort_snapshots :: proc(ctx: ^Eval_Ctx, snaps: []Row_Snapshot, items: []Order_Item, preserve_seq := true) -> query.Status {
	n := len(snaps)
	if n < 2 { return .Ok }
	alloc := query.heap_allocator(ctx.h)
	tmp, err := make([]Row_Snapshot, n, alloc)
	if err != nil { return query.fail_memory(ctx.h) }
	defer delete(tmp, alloc)

	// Fast path: single order key in arrival order delegates to `query.order_values` (LSD radix + shape ranking).
	if !preserve_seq && len(items) == 1 {
		if coll, ok := single_order_collation(snaps, items[0]); ok {
			keys, kerr := make([]query.Value, n, alloc)
			order, oerr := make([]int, n, alloc)
			defer {
				delete(keys, alloc)
				delete(order, alloc)
			}
			if kerr == nil && oerr == nil {
				for sn, i in snaps { keys[i] = sn.keys[0] }
				if ost := query.order_values(ctx.h, keys, order, coll, items[0].descending, nil, ctx.steps); ost != .Ok {
					return ost
				}
				for src_i, dst_i in order { tmp[dst_i] = snaps[src_i] }
				copy(snaps, tmp)
				return .Ok
			}
		}
	}

	work, werr := make([]Row_Snapshot, n, alloc)
	if werr != nil { return query.fail_memory(ctx.h) }
	defer delete(work, alloc)
	copy(work, snaps)
	sc := Snap_Sort_Ctx{ctx = ctx, items = items}
	st := base_sort.merge_sort_by(work, tmp, &sc, snap_less)
	if st == .Ok { copy(snaps, work) }
	return st
}

@(private)
Order_Collector :: struct {
	ctx:     ^Eval_Ctx,
	items:   []Order_Item,
	snaps:   [dynamic]Row_Snapshot,
	top_k:   bool,
	top_cap: int,
	seq:     i64,
}

@(private)
order_collector_init :: proc(oc: ^Order_Collector, ctx: ^Eval_Ctx, items: []Order_Item, has_limit: bool, limit: i64, has_offset: bool, offset: i64) {
	oc^ = {ctx = ctx, items = items}
	oc.snaps.allocator = query.heap_allocator(ctx.h)
	if has_limit {
		cap64 := limit
		if has_offset {
			cap64 = max(i64) if offset > max(i64) - cap64 else cap64 + offset
		}
		if cap64 <= i64(max(int)) {
			oc.top_k = true
			oc.top_cap = int(cap64)
			if oc.top_cap > 0 { _ = reserve(&oc.snaps, min(oc.top_cap, 256)) }
		}
	}
}

@(private)
order_collector_destroy :: proc(oc: ^Order_Collector) {
	if oc.ctx == nil { return }
	for &sn in oc.snaps { release_snapshot(oc.ctx, &sn) }
	delete(oc.snaps)
	oc^ = {}
}

@(private)
order_collector_add :: proc(oc: ^Order_Collector, group_index := -1) -> query.Status {
	ctx := oc.ctx
	h := ctx.h
	seq := oc.seq
	oc.seq += 1
	if oc.top_k && oc.top_cap == 0 { return .Ok }

	n := len(oc.items)
	stack_keys: [8]query.Value
	heap_keys: []query.Value
	keys_buf: []query.Value
	if n <= len(stack_keys) {
		keys_buf = stack_keys[:n]
	} else {
		arr, err := make([]query.Value, n, query.heap_allocator(h))
		if err != nil { return query.fail_memory(h) }
		heap_keys = arr
		keys_buf = arr
	}
	eval_ok := false
	defer if !eval_ok {
		for k in keys_buf { query.release(h, k) }
		if heap_keys != nil { delete(heap_keys, query.heap_allocator(h)) }
	}
	for item, i in oc.items {
		v, vst := eval_value_expr(ctx, item.expr)
		if vst != .Ok {
			keys_buf = keys_buf[:i]
			return vst
		}
		keys_buf[i] = v
	}

	if oc.top_k && len(oc.snaps) >= oc.top_cap {
		root := &oc.snaps[0]
		cmp, cst := compare_order_keys(ctx, keys_buf, root.keys, oc.items)
		if cst != .Ok { return cst }
		if cmp == 0 { cmp = int(seq > root.seq) - int(seq < root.seq) }
		if cmp >= 0 { return .Ok }
	}

	owned_keys: []query.Value
	if heap_keys != nil {
		owned_keys = heap_keys
		heap_keys = nil
	} else if n > 0 {
		arr, err := make([]query.Value, n, query.heap_allocator(h))
		if err != nil { return query.fail_memory(h) }
		copy(arr, keys_buf)
		owned_keys = arr
	}
	eval_ok = true

	snap, sst := snapshot_row(ctx, owned_keys, group_index, seq)
	if sst != .Ok {
		release_keys_slice(ctx, owned_keys)
		return sst
	}
	if oc.top_k && len(oc.snaps) >= oc.top_cap {
		release_snapshot(ctx, &oc.snaps[0])
		oc.snaps[0] = snap
		sc := Snap_Sort_Ctx{ctx = ctx, items = oc.items}
		return base_sort.heap_sift_down_by(oc.snaps[:], 0, &sc, snap_less)
	}
	if _, aerr := append(&oc.snaps, snap); aerr != nil {
		release_snapshot(ctx, &snap)
		return query.fail_memory(h)
	}
	if oc.top_k {
		sc := Snap_Sort_Ctx{ctx = ctx, items = oc.items}
		return base_sort.heap_sift_up_by(oc.snaps[:], len(oc.snaps) - 1, &sc, snap_less)
	}
	return .Ok
}

@(private)
order_collector_finish :: proc(oc: ^Order_Collector, has_limit: bool, limit: i64, has_offset: bool, offset: i64) -> (start, end: int, status: query.Status) {
	if st := sort_snapshots(oc.ctx, oc.snaps[:], oc.items, preserve_seq = oc.top_k); st != .Ok {
		return 0, 0, st
	}
	end = len(oc.snaps)
	if has_offset {
		start = end if offset >= i64(end) else int(offset)
	}
	if has_limit {
		if limit <= 0 {
			end = start
		} else if limit < i64(end - start) {
			end = start + int(limit)
		}
	}
	return start, end, .Ok
}

// ---------------------------------------------------------------------------
// Limit / offset parsing
// ---------------------------------------------------------------------------

@(private)
eval_nonneg_int_expr :: proc(ctx: ^Eval_Ctx, e: ^Expr, what: string) -> (i64, query.Status) {
	v, vst := eval_value_expr(ctx, e)
	if vst != .Ok { return 0, vst }
	defer query.release(ctx.h, v)
	if v.kind == .Absent {
		return 0, ctx_raise(ctx, what, " cannot be absent")
	}
	if !query.is_number(v) || query.is_nan_value(v) || !query.is_integer(v) {
		return 0, ctx_raise(ctx, what, " must be a non-negative integer")
	}
	if i, ok := query.as_i64(v); ok {
		if i < 0 { return 0, ctx_raise(ctx, what, " must not be negative") }
		return i, .Ok
	}
	if query.compare_numbers(ctx.h, v, query.int_value(0)) < 0 {
		return 0, ctx_raise(ctx, what, " must not be negative")
	}
	return max(i64), .Ok
}

// ---------------------------------------------------------------------------
// For blocks (flat fast path + general path)
// ---------------------------------------------------------------------------

@(private = "file")
for_simple_row :: #force_inline proc(
	ctx: ^Eval_Ctx,
	fb: ^For_Block,
	slot: int,
	elem: query.Value,
	yield_self: bool,
	is_top: bool,
	sink: Emit_Proc,
	user: rawptr,
) -> (bool, query.Status) #no_bounds_check {
	if elem.kind == .Absent {
		return false, ctx_raise(ctx, "for pattern did not match row value")
	}
	ctx.slots[slot] = elem
	for &cl in fb.clauses {
		if cl.kind == .Where {
			cond, cst := eval_condition_value(ctx, cl.expr)
			if cst != .Ok { return false, cst }
			if !cond { return true, .Ok }
		} else {
			if lst := eval_let_clause(ctx, &cl); lst != .Ok { return false, lst }
		}
	}
	if yield_self {
		if elem.mark == SQ_PATTERN_MARK {
			return false, ctx_raise(ctx, "pattern values cannot be emitted")
		}
		if is_top {
			te := (^Top_Emit_Ctx)(user)
			if te.emit == nil { return true, .Ok }
			keep, st := te.emit(te.user, query.retain(elem))
			if st != .Ok { return false, st }
			return keep, .Ok
		}
		return sink(user, elem)
	}
	v, vst := eval_value_expr(ctx, fb.terminal_expr)
	if vst != .Ok { return false, vst }
	return emit_single_value(ctx, v, sink, user)
}

@(private = "file")
Simple_For_Ctx :: struct {
	ctx:        ^Eval_Ctx,
	fb:         ^For_Block,
	slot:       int,
	yield_self: bool,
	is_top:     bool,
	sink:       Emit_Proc,
	user:       rawptr,
}

@(private = "file")
for_simple_cb :: proc(raw: rawptr, elem: query.Value) -> (bool, query.Status) {
	sc := (^Simple_For_Ctx)(raw)
	if st := ctx_step(sc.ctx); st != .Ok { return false, st }
	return for_simple_row(sc.ctx, sc.fb, sc.slot, elem, sc.yield_self, sc.is_top, sc.sink, sc.user)
}

@(private = "file")
eval_for_simple :: proc(ctx: ^Eval_Ctx, fb: ^For_Block, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	h := ctx.h
	slot := fb.bind_slot
	prev_slot := ctx.slots[slot]
	prev_seq := ctx.seq_exprs[slot]
	ctx.slots[slot] = query.ABSENT
	ctx.seq_exprs[slot] = nil
	defer {
		ctx.slots[slot] = prev_slot
		ctx.seq_exprs[slot] = prev_seq
	}
	is_top := sink == top_emit_sink
	yield_self := fb.terminal_expr.kind == .Ident && !fb.terminal_expr.is_builtin && fb.terminal_expr.slot == slot

	src_expr := fb.source
	if src_expr == nil { return true, .Ok }

	// Zero-overhead `[input]` source (`for r in [input] { ... }`).
	if src_expr.kind == .Array && len(src_expr.items) == 1 && !src_expr.items[0].spread {
		item_e := src_expr.items[0].expr
		if sq_is_input_ident(item_e) {
			if st := ctx_step(ctx); st != .Ok { return false, st }
			elem := ctx.opts.input
			if elem.kind == .Absent {
				return false, ctx_raise(ctx, "array literal cannot contain absent")
			}
			if is_pattern_marker(elem) {
				return false, ctx_raise(ctx, "array literal cannot contain a pattern value")
			}
			return for_simple_row(ctx, fb, slot, elem, yield_self, is_top, sink, user)
		}
		if !expr_is_seq_runtime(ctx, item_e) {
			if st := ctx_step(ctx); st != .Ok { return false, st }
			elem, est := eval_value_expr(ctx, item_e)
			if est != .Ok { return false, est }
			defer query.release(h, elem)
			if elem.kind == .Absent {
				return false, ctx_raise(ctx, "array literal cannot contain absent")
			}
			if is_pattern_marker(elem) {
				return false, ctx_raise(ctx, "array literal cannot contain a pattern value")
			}
			return for_simple_row(ctx, fb, slot, elem, yield_self, is_top, sink, user)
		}
	}

	if expr_is_seq_runtime(ctx, src_expr) {
		sc := Simple_For_Ctx{ctx = ctx, fb = fb, slot = slot, yield_self = yield_self, is_top = is_top, sink = sink, user = user}
		return eval_seq_expr(ctx, src_expr, for_simple_cb, &sc)
	}

	src: query.Value
	src_owned := false
	if sq_is_input_ident(src_expr) {
		src = ctx.opts.input
	} else {
		sv, sst := eval_value_expr(ctx, src_expr)
		if sst != .Ok { return false, sst }
		src = sv
		src_owned = true
	}
	defer if src_owned { query.release(h, src) }

	if src.kind == .Absent || query.type_of(src) == .Null {
		return true, .Ok
	}
	if query.type_of(src) != .Array {
		return false, ctx_raise(ctx, "cannot iterate value: expected an array or sequence")
	}

	if src.kind == .Array {
		for elem in query.items_of(src) {
			if st := ctx_step(ctx); st != .Ok { return false, st }
			if elem.kind == .Absent { continue }
			keep, rst := for_simple_row(ctx, fb, slot, elem, yield_self, is_top, sink, user)
			if rst != .Ok || !keep { return keep, rst }
		}
		return true, .Ok
	}

	if d, start_at, end_at, ok := tape_array_bounds(src); ok {
		nodes := raw_data(d.doc.nodes)
		for at := start_at; at < end_at; {
			if st := ctx_step(ctx); st != .Ok { return false, st }
			elem_node := nodes[at]
			next_at := at + (tape.Node_Index(elem_node.n) if elem_node.kind > .Plain else 1)
			keep: bool
			rst: query.Status
			if elem_node.kind >= .Array {
				elem := query.Value{p = d, n = u32(at), kind = .Node, held = true}
				keep, rst = for_simple_row(ctx, fb, slot, elem, yield_self, is_top, sink, user)
			} else {
				elem, est := query.node_at(h, d, at)
				if est != .Ok { return false, est }
				if elem.kind != .Absent {
					keep, rst = for_simple_row(ctx, fb, slot, elem, yield_self, is_top, sink, user)
				} else {
					keep, rst = true, .Ok
				}
				query.release(h, elem)
			}
			if rst != .Ok || !keep { return keep, rst }
			at = next_at
		}
		return true, .Ok
	}

	c, cst := query.cursor_open(h, src)
	if cst != .Ok { return false, cst }
	defer query.cursor_close(&c)
	for {
		if st := ctx_step(ctx); st != .Ok { return false, st }
		k, elem, more, nst := query.cursor_next(h, &c)
		query.release(h, k)
		if nst != .Ok {
			query.release(h, elem)
			return false, nst
		}
		if !more {
			query.release(h, elem)
			return true, .Ok
		}
		if elem.kind == .Absent {
			query.release(h, elem)
			continue
		}
		keep, rst := for_simple_row(ctx, fb, slot, elem, yield_self, is_top, sink, user)
		query.release(h, elem)
		if rst != .Ok || !keep { return keep, rst }
	}
}

@(private)
For_Row_State :: struct {
	ctx:          ^Eval_Ctx,
	fb:           ^For_Block,
	sink:         Emit_Proc,
	user:         rawptr,
	order_mode:   bool,
	order_idx:    int,
	nested_group: ^Group_Engine,
	has_limit:    bool,
	limit:        i64,
	has_offset:   bool,
	offset:       i64,
	row_count:    i64,
	taken:        i64,
	limit_done:   bool,
	order:        ^Order_Collector,
	join_caches:  [dynamic]^Join_Cache,
	block_slots:  []int,
}

@(private)
for_terminal_emit :: proc(st: ^For_Row_State) -> (bool, query.Status) {
	ctx := st.ctx
	fb := st.fb
	#partial switch fb.terminal {
	case .Yield:
		return for_yield_value(ctx, fb.terminal_expr, st.sink, st.user)
	case .Nested:
		if fb.nested == nil { return true, .Ok }
		if st.nested_group != nil {
			elem, est := eval_value_expr(ctx, fb.nested.group_block.element)
			if est != .Ok { return false, est }
			if elem.kind == .Absent {
				query.release(ctx.h, elem)
				return false, ctx_raise(ctx, "group element expression evaluated to absent")
			}
			if ast := group_engine_add(st.nested_group, elem, elem_owned = true); ast != .Ok {
				return false, ast
			}
			return true, .Ok
		}
		if expr_is_seq_runtime(ctx, fb.nested) {
			return eval_seq_expr(ctx, fb.nested, st.sink, st.user)
		}
		v, vst := eval_value_expr(ctx, fb.nested)
		if vst != .Ok { return false, vst }
		return emit_single_value(ctx, v, st.sink, st.user, check_pattern = false)
	}
	return true, .Ok
}

@(private)
for_yield_value :: proc(ctx: ^Eval_Ctx, e: ^Expr, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if e == nil { return true, .Ok }
	if expr_is_seq_runtime(ctx, e) {
		return eval_seq_expr(ctx, e, sink, user)
	}
	v, vst := eval_value_expr(ctx, e)
	if vst != .Ok { return false, vst }
	return emit_single_value(ctx, v, sink, user)
}

@(private = "file")
flow_take :: #force_inline proc "contextless" (row_count, taken: ^i64, has_offset: bool, offset: i64, has_limit: bool, limit: i64) -> (emit, stop: bool) {
	if has_offset && row_count^ < offset {
		row_count^ += 1
		return false, false
	}
	row_count^ += 1
	if has_limit && taken^ >= limit { return false, true }
	taken^ += 1
	return true, false
}

@(private)
for_emit_row :: proc(st: ^For_Row_State) -> (bool, query.Status) {
	emit, stop := flow_take(&st.row_count, &st.taken, st.has_offset, st.offset, st.has_limit, st.limit)
	if stop {
		st.limit_done = true
		return false, .Ok
	}
	if !emit { return true, .Ok }
	keep, est := for_terminal_emit(st)
	if est != .Ok || !keep { return false, est }
	if st.has_limit && st.taken >= st.limit {
		st.limit_done = true
		return false, .Ok
	}
	return keep, est
}

@(private)
for_clauses_next :: proc(st: ^For_Row_State, ci: int) -> (bool, query.Status) {
	ctx := st.ctx
	fb := st.fb
	if st.order_mode {
		if ci == st.order_idx {
			if ost := order_collector_add(st.order); ost != .Ok { return false, ost }
			return true, .Ok
		}
	} else if ci >= len(fb.clauses) || fb.clauses[ci].kind >= .Order {
		return for_emit_row(st)
	}
	if ci >= len(fb.clauses) { return true, .Ok }
	cl := &fb.clauses[ci]
	#partial switch cl.kind {
	case .Let:
		if lst := eval_let_clause(ctx, cl); lst != .Ok { return false, lst }
		return for_clauses_next(st, ci + 1)
	case .Where:
		cond, cst := eval_condition_value(ctx, cl.expr)
		if cst != .Ok { return false, cst }
		if !cond { return true, .Ok }
		return for_clauses_next(st, ci + 1)
	case .Join:
		return for_handle_join(st, cl, ci + 1)
	case .Order, .Limit, .Offset:
		return for_clauses_next(st, ci + 1)
	}
	return true, .Ok
}

// Evaluates a `for` block as a streaming sequence. A false return means the downstream sink
// asked to stop; natural exhaustion (including the block's own `limit`) returns true.
@(private)
eval_for_stream :: proc(ctx: ^Eval_Ctx, fb: ^For_Block, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if fb == nil { return true, .Ok }
	if fb.is_simple_filter_map {
		return eval_for_simple(ctx, fb, sink, user)
	}
	h := ctx.h
	st := For_Row_State{
		ctx        = ctx,
		fb         = fb,
		sink       = sink,
		user       = user,
		order_idx  = fb.order_idx,
		order_mode = fb.order_idx >= 0,
	}
	st.join_caches.allocator = query.heap_allocator(h)
	block_slots_dyn: [dynamic]int
	if fb.has_join {
		block_slots_dyn.allocator = query.heap_allocator(h)
		if !collect_pattern_slots(fb.pattern, &block_slots_dyn) {
			delete(block_slots_dyn)
			return false, query.fail_memory(h)
		}
		for cl in fb.clauses {
			if cl.kind == .Let {
				if cl.pattern != nil && cl.pattern.kind != .Bind {
					if !collect_pattern_slots(cl.pattern, &block_slots_dyn) {
						delete(block_slots_dyn)
						return false, query.fail_memory(h)
					}
				} else if cl.slot >= 0 {
					if _, aerr := append(&block_slots_dyn, cl.slot); aerr != nil {
						delete(block_slots_dyn)
						return false, query.fail_memory(h)
					}
				}
			} else if cl.kind == .Join {
				if !collect_pattern_slots(cl.pattern, &block_slots_dyn) {
					delete(block_slots_dyn)
					return false, query.fail_memory(h)
				}
			}
		}
		st.block_slots = block_slots_dyn[:]
	}
	defer {
		for c in st.join_caches { join_cache_destroy(c) }
		delete(st.join_caches)
		delete(block_slots_dyn)
	}
	if fb.limit_expr != nil {
		l, lst := eval_nonneg_int_expr(ctx, fb.limit_expr, "limit")
		if lst != .Ok { return false, lst }
		st.has_limit = true
		st.limit = l
	}
	if fb.offset_expr != nil {
		o, ost := eval_nonneg_int_expr(ctx, fb.offset_expr, "offset")
		if ost != .Ok { return false, ost }
		st.has_offset = true
		st.offset = o
	}
	prev_alg_engine := ctx.alg_engine
	prev_alg_group := ctx.alg_group
	nested_engine_ptr: ^Group_Engine
	if fb.terminal == .Nested && fb.nested != nil && fb.nested.kind == .Group && fb.nested.group_block != nil && fb.nested.group_block.is_nested {
		ea := query.heap_allocator(h)
		ne := new(Group_Engine, ea)
		if ne == nil { return false, query.fail_memory(h) }
		nested_engine_ptr = ne
		if ist := group_engine_init(nested_engine_ptr, ctx, fb.nested.group_block); ist != .Ok {
			free(ne, ea)
			return false, ist
		}
		st.nested_group = nested_engine_ptr
	}
	defer if nested_engine_ptr != nil {
		ctx.alg_engine = prev_alg_engine
		ctx.alg_group = prev_alg_group
		group_engine_destroy(nested_engine_ptr)
		free(nested_engine_ptr, query.heap_allocator(h))
	}
	if !st.order_mode && st.has_limit && st.limit == 0 {
		if !expr_is_seq_runtime(ctx, fb.source) {
			sv, svst := eval_value_expr(ctx, fb.source)
			if svst != .Ok { return false, svst }
			kind_ok := sv.kind == .Absent || query.type_of(sv) == .Null || query.type_of(sv) == .Array
			if !kind_ok {
				t := type_name_of(ctx, sv)
				query.release(h, sv)
				return false, ctx_raise(ctx, "cannot iterate value: expected an array or sequence, got ", t)
			}
			query.release(h, sv)
		}
		if nested_engine_ptr != nil {
			return group_engine_emit(nested_engine_ptr, sink, user)
		}
		return true, .Ok
	}

	if st.order_mode && st.has_limit && st.limit == 0 {
		if nested_engine_ptr != nil { return group_engine_emit(nested_engine_ptr, sink, user) }
		return true, .Ok
	}

	// When the `for` source is a non-sequence value and clause 0 is a store-indexed join (and not
	// an un-ordered `limit` that can short-circuit early), evaluate the source array once and
	// batch-prefetch all matched right rows in a single probe.
	prefetched_src := query.ABSENT
	has_prefetched_src := false
	defer if has_prefetched_src { query.release(h, prefetched_src) }
	if ctx.opts.store_join != nil && len(fb.clauses) > 0 && fb.clauses[0].kind == .Join &&
	   !(st.has_limit && !st.order_mode) && !expr_is_seq_runtime(ctx, fb.source) {
		sv, svst := eval_value_expr(ctx, fb.source)
		if svst != .Ok { return false, svst }
		prefetched_src = sv
		has_prefetched_src = true
		if sv.kind != .Absent && query.type_of(sv) != .Null {
			if query.type_of(sv) != .Array {
				return false, ctx_raise(ctx, "cannot iterate value: expected an array or sequence")
			}
			if pfst := try_prefetch_for_store_join(&st, sv); pfst != .Ok {
				return false, pfst
			}
		}
	}

	source_cb_state := For_Source_Ctx{st = &st}
	if !st.order_mode {
		if has_prefetched_src {
			if prefetched_src.kind != .Absent && query.type_of(prefetched_src) == .Array {
				_, sst := eval_array_items(ctx, prefetched_src, for_source_cb, &source_cb_state)
				if sst != .Ok { return false, sst }
			}
		} else {
			_, sst := eval_source_seq(ctx, fb.source, for_source_cb, &source_cb_state)
			if sst != .Ok { return false, sst }
		}
		if source_cb_state.stopped_sink { return false, .Ok }
		if nested_engine_ptr != nil {
			return group_engine_emit(nested_engine_ptr, sink, user)
		}
		return true, .Ok
	}

	oc: Order_Collector
	order_collector_init(&oc, ctx, fb.clauses[fb.order_idx].order_items, st.has_limit, st.limit, st.has_offset, st.offset)
	defer order_collector_destroy(&oc)
	st.order = &oc
	if has_prefetched_src {
		if prefetched_src.kind != .Absent && query.type_of(prefetched_src) == .Array {
			_, sst := eval_array_items(ctx, prefetched_src, for_source_cb, &source_cb_state)
			if sst != .Ok { return false, sst }
		}
	} else {
		_, sst := eval_source_seq(ctx, fb.source, for_source_cb, &source_cb_state)
		if sst != .Ok { return false, sst }
	}
	if source_cb_state.stopped_sink { return false, .Ok }
	start, end, fst := order_collector_finish(&oc, st.has_limit, st.limit, st.has_offset, st.offset)
	if fst != .Ok { return false, fst }
	for i in start ..< end {
		ctx_frame_restore(ctx, &oc.snaps[i].frame)
		keep, est := for_terminal_emit(&st)
		if est != .Ok || !keep { return keep, est }
	}
	if nested_engine_ptr != nil {
		return group_engine_emit(nested_engine_ptr, sink, user)
	}
	return true, .Ok
}

@(private)
For_Source_Ctx :: struct {
	st:           ^For_Row_State,
	stopped_sink: bool,
}

@(private)
for_source_cb :: proc(raw: rawptr, elem: query.Value) -> (bool, query.Status) {
	sc := (^For_Source_Ctx)(raw)
	st := sc.st
	ctx := st.ctx
	if slot := st.fb.bind_slot; slot >= 0 {
		if elem.kind == .Absent {
			return false, ctx_raise(ctx, "for pattern did not match row value")
		}
		ctx_set_slot(ctx, slot, query.retain(elem))
	} else {
		ok, mst := match_pattern(ctx, st.fb.pattern, elem, 0, true)
		if mst != .Ok { return false, mst }
		if !ok {
			return false, ctx_raise(ctx, "for pattern did not match row value")
		}
	}
	keep, cst := for_clauses_next(st, 0)
	if cst != .Ok { return false, cst }
	if !keep {
		if !st.limit_done { sc.stopped_sink = true }
		return false, .Ok
	}
	return true, .Ok
}

// ---------------------------------------------------------------------------
// Algebraic aggregates and group engine
// ---------------------------------------------------------------------------

@(private)
Agg_Op :: enum u8 {
	Count,
	Sum,
	Avg,
	Min,
	Max,
	First,
	Last,
	Any,
	All,
}

@(private)
Alg_Spec :: struct {
	call:       ^Expr,
	op:         Agg_Op,
	direct:     bool,
	chain_expr: ^Expr,
}

@(private)
Alg_State :: struct {
	op:        Agg_Op,
	count:     i64,
	num:       query.Num_Accum,
	has_value: bool,
	best:      query.Value,
	any_true:  bool,
	all_true:  bool,
}

@(private)
Group_State :: struct {
	key_vals: []query.Value,
	rows:     query.Value, // general path
	accs:     []Alg_State, // algebraic path
}

@(private)
Group_Engine :: struct {
	ctx:            ^Eval_Ctx,
	gb:             ^Group_Block,
	algebraic:      bool,
	specs:          []Alg_Spec,
	groups:         [dynamic]Group_State,
	key_set:        query.Value_Set,
	has_keys:       bool,
	body_order_idx: int,
	has_limit:      bool,
	limit:          i64,
	has_offset:     bool,
	offset:         i64,
}

@(private)
alg_scan_rows_chain :: proc(e: ^Expr, rows_slot: int) -> bool {
	cur := e
	for cur != nil && (cur.kind == .Member || cur.kind == .Opt_Member || cur.kind == .Fact || cur.kind == .Attr) {
		cur = cur.base
	}
	return cur != nil && cur.kind == .Projection && sq_is_slot_ident(cur.base, rows_slot)
}

@(private)
alg_op_for_call :: proc(id: Builtin_Id) -> (Agg_Op, bool) {
	#partial switch id {
	case .Count: return .Count, true
	case .Sum:   return .Sum, true
	case .Avg:   return .Avg, true
	case .Min:   return .Min, true
	case .Max:   return .Max, true
	case .First: return .First, true
	case .Last:  return .Last, true
	case .Any:   return .Any, true
	case .All:   return .All, true
	}
	return .Count, false
}

@(private)
Alg_Detect :: struct {
	rows_slot: int,
	max_depth: int,
	specs:     ^[dynamic]Alg_Spec,
}

@(private = "file")
alg_scan_visit :: proc(e: ^Expr, user: rawptr) -> Walk_Action {
	d := (^Alg_Detect)(user)
	slots := [1]int{d.rows_slot}
	#partial switch e.kind {
	case .Ident:
		if !e.is_builtin && e.slot == d.rows_slot { return .Stop }
	case .If:
		if expr_uses_slot_set(e.then_expr, slots[:]) || (e.has_else && expr_uses_slot_set(e.else_expr, slots[:])) {
			return .Stop
		}
		if expr_walk(e.cond, alg_scan_visit, d, d.max_depth) != .Done {
			return .Stop
		}
		return .Skip_Children
	case .Match:
		for arm in e.arms {
			if (arm.has_guard && expr_uses_slot_set(arm.guard, slots[:])) || expr_uses_slot_set(arm.body, slots[:]) {
				return .Stop
			}
		}
		if expr_walk(e.subject, alg_scan_visit, d, d.max_depth) != .Done {
			return .Stop
		}
		return .Skip_Children
	case .Binary:
		if e.op == .And || e.op == .Or || e.op == .Coalesce {
			if expr_uses_slot_set(e.b, slots[:]) { return .Stop }
			if expr_walk(e.a, alg_scan_visit, d, d.max_depth) != .Done {
				return .Stop
			}
			return .Skip_Children
		}
	case .For, .Group:
		if expr_uses_slot_set(e, slots[:]) { return .Stop }
		return .Skip_Children
	case .Call:
		if e.call_is_builtin && len(e.args) == 1 {
			if op, ok := alg_op_for_call(e.call_builtin); ok {
				arg := e.args[0]
				direct := sq_is_slot_ident(arg, d.rows_slot)
				if direct || alg_scan_rows_chain(arg, d.rows_slot) {
					if _, err := append(d.specs, Alg_Spec{call = e, op = op, direct = direct, chain_expr = arg}); err != nil {
						return .Stop
					}
					return .Skip_Children
				}
			}
		}
	}
	return .Continue
}

@(private)
group_body_uses_rows_ok :: proc(ctx: ^Eval_Ctx, gb: ^Group_Block, rows_slot: int, specs: ^[dynamic]Alg_Spec) -> bool {
	for cl in gb.clauses {
		// Per-group type errors must be filtered by `where` before surfacing, so use the general path.
		if cl.kind == .Join || cl.kind == .Where { return false }
	}
	d := Alg_Detect{rows_slot = rows_slot, max_depth = ctx.max_depth, specs = specs}
	if expr_walk_clauses(gb.clauses, alg_scan_visit, &d, ctx.max_depth) != .Done {
		return false
	}
	return expr_walk(gb.terminal_expr, alg_scan_visit, &d, ctx.max_depth) == .Done
}

@(private)
alg_acc_init :: proc(acc: ^Alg_State, op: Agg_Op) {
	acc^ = {op = op, best = query.ABSENT, all_true = true}
}

@(private)
agg_same_kind :: proc(ctx: ^Eval_Ctx, a, b: query.Value) -> bool {
	ta, tb := query.type_of(a), query.type_of(b)
	if (ta == .False || ta == .True) && (tb == .False || tb == .True) { return true }
	if ta != tb { return false }
	if ta == .String {
		return value_temporal_kind(ctx, a) == value_temporal_kind(ctx, b)
	}
	return true
}

@(private)
alg_acc_update :: proc(ctx: ^Eval_Ctx, acc: ^Alg_State, v: query.Value) -> query.Status {
	t := query.type_of(v)
	if t == .Absent { return .Ok }
	#partial switch acc.op {
	case .Count:
		acc.count += 1
	case .Any, .All:
		if t == .Null { return .Ok }
		if t != .True && t != .False {
			return ctx_raise(ctx, "any/all requires booleans")
		}
		if t == .True { acc.any_true = true } else { acc.all_true = false }
	case .Sum, .Avg:
		if t == .Null { return .Ok }
		if !query.is_number(v) {
			return ctx_raise(ctx, "'sum'/'avg' requires numbers, got ", type_name_of(ctx, v))
		}
		query.num_accum_add_value(&acc.num, v)
	case .Min, .Max:
		if t == .Null { return .Ok }
		if t == .Array || t == .Object {
			return ctx_raise(ctx, "'min'/'max' requires scalar values")
		}
		if !acc.has_value {
			acc.best = query.retain(v)
			acc.has_value = true
			return .Ok
		}
		if !agg_same_kind(ctx, acc.best, v) {
			return ctx_raise(ctx, "'min'/'max' values must have the same kind")
		}
		cmp, cst := query.compare(ctx.h, acc.best, v, SQ_VALUE_COLL, ctx.steps)
		if cst != .Ok { return cst }
		if (acc.op == .Min && cmp > 0) || (acc.op == .Max && cmp < 0) {
			query.release(ctx.h, acc.best)
			acc.best = query.retain(v)
		}
	case .First:
		if !acc.has_value {
			acc.best = query.retain(v)
			acc.has_value = true
		}
	case .Last:
		if acc.has_value { query.release(ctx.h, acc.best) }
		acc.best = query.retain(v)
		acc.has_value = true
	}
	return .Ok
}

@(private)
alg_acc_value :: proc(ctx: ^Eval_Ctx, acc: ^Alg_State) -> (query.Value, query.Status) {
	#partial switch acc.op {
	case .Count:      return query.int_value(acc.count), .Ok
	case .Sum:        return query.num_accum_sum(&acc.num), .Ok
	case .Avg:        return query.num_accum_avg(&acc.num), .Ok
	case .Min, .Max:  return (query.retain(acc.best) if acc.has_value else query.NULL), .Ok
	case .First, .Last: return (query.retain(acc.best) if acc.has_value else query.ABSENT), .Ok
	case .Any:        return query.bool_value(acc.any_true), .Ok
	case .All:        return query.bool_value(acc.all_true), .Ok
	}
	return query.NULL, .Ok
}

@(private)
alg_try_intercept :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (val: query.Value, handled: bool, status: query.Status) {
	ge, gs := ctx.alg_engine, ctx.alg_group
	if ge == nil || gs == nil { return query.ABSENT, false, .Ok }
	for spec, i in ge.specs {
		if spec.call == e && i < len(gs.accs) {
			v, st := alg_acc_value(ctx, &gs.accs[i])
			return v, true, st
		}
	}
	return query.ABSENT, false, .Ok
}

@(private)
eval_projection_chain_value :: proc(ctx: ^Eval_Ctx, chain: ^Expr, elem: query.Value, depth: int) -> (query.Value, query.Status) {
	if chain == nil || chain.kind == .Projection { return query.retain(elem), .Ok }
	if depth > ctx.max_depth { return query.NULL, query.fail(ctx.h, .Depth, .None) }
	base, bst := eval_projection_chain_value(ctx, chain.base, elem, depth + 1)
	if bst != .Ok { return query.NULL, bst }
	return apply_access_value(ctx, chain, base, Access_Args{})
}

@(private = "file")
eval_projection_chain_borrowed :: #force_inline proc(ctx: ^Eval_Ctx, chain: ^Expr, elem: query.Value) -> (query.Value, bool, query.Status) #no_bounds_check {
	if chain != nil && (chain.kind == .Member || chain.kind == .Opt_Member) && chain.base != nil && chain.base.kind == .Projection {
		if elem.kind == .Absent || elem.kind == .Null {
			return query.ABSENT, false, .Ok
		}
		if query.type_of(elem) != .Object {
			if chain.kind == .Opt_Member { return query.ABSENT, false, .Ok }
			return query.ABSENT, false, ctx_raise(ctx, "cannot access member '", chain.name, "' of ", type_name_of(ctx, elem))
		}
		v, owned, st := query.member_fast(ctx.h, elem, chain.name, false)
		if !owned && v.kind == .Node { v.held = true }
		return v, owned, st
	}
	v, vst := eval_projection_chain_value(ctx, chain, elem, 0)
	return v, true, vst
}

@(private)
group_key_value_ok :: proc(ctx: ^Eval_Ctx, v: query.Value) -> query.Status {
	if v.kind == .Absent { return .Ok }
	t := query.type_of(v)
	if t == .Array || t == .Object || v.mark == SQ_PATTERN_MARK {
		return ctx_raise(ctx, "group keys must be scalar values")
	}
	return .Ok
}

@(private)
group_state_destroy :: proc(ge: ^Group_Engine, gs: ^Group_State) {
	h := ge.ctx.h
	alloc := query.heap_allocator(h)
	for &v in gs.key_vals { query.release(h, v); v = query.ABSENT }
	if gs.key_vals != nil { delete(gs.key_vals, alloc) }
	if gs.rows.kind != .Absent { query.release(h, gs.rows) }
	for &acc in gs.accs {
		if acc.has_value { query.release(h, acc.best); acc.has_value = false }
	}
	if gs.accs != nil { delete(gs.accs, alloc) }
	gs^ = {}
}

@(private)
group_state_init :: proc(ge: ^Group_Engine, gs: ^Group_State, key_vals: []query.Value) -> query.Status {
	h := ge.ctx.h
	gs^ = {key_vals = key_vals}
	if ge.algebraic {
		if len(ge.specs) > 0 {
			accs, aerr := make([]Alg_State, len(ge.specs), query.heap_allocator(h))
			if aerr != nil { return query.fail_memory(h) }
			gs.accs = accs
			for spec, i in ge.specs { alg_acc_init(&gs.accs[i], spec.op) }
		}
	} else {
		rows, rst := query.make_array(h, 0)
		if rst != .Ok { return rst }
		gs.rows = rows
	}
	return .Ok
}

@(private)
group_engine_init :: proc(ge: ^Group_Engine, ctx: ^Eval_Ctx, gb: ^Group_Block) -> query.Status {
	h := ctx.h
	ge^ = {ctx = ctx, gb = gb, body_order_idx = -1, has_keys = len(gb.keys) > 0}
	for &cl, i in gb.clauses {
		#partial switch cl.kind {
		case .Order:
			if ge.body_order_idx < 0 { ge.body_order_idx = i }
		case .Limit:
			l, lst := eval_nonneg_int_expr(ctx, cl.expr, "limit")
			if lst != .Ok { return lst }
			ge.has_limit, ge.limit = true, l
		case .Offset:
			o, ost := eval_nonneg_int_expr(ctx, cl.expr, "offset")
			if ost != .Ok { return ost }
			ge.has_offset, ge.offset = true, o
		}
	}
	specs: [dynamic]Alg_Spec
	specs.allocator = query.heap_allocator(h)
	defer delete(specs)
	if !(ge.has_limit && ge.limit == 0) && gb.into_has_name && gb.into_slot >= 0 && group_body_uses_rows_ok(ctx, gb, gb.into_slot, &specs) {
		ge.algebraic = true
		if len(specs) > 0 {
			arr, aerr := make([]Alg_Spec, len(specs), query.heap_allocator(h))
			if aerr != nil { return query.fail_memory(h) }
			copy(arr, specs[:])
			ge.specs = arr
		}
	}
	ge.groups.allocator = query.heap_allocator(h)
	query.value_set_init(&ge.key_set, h, SQ_KEY_MODE)
	if !ge.has_keys {
		initial: Group_State
		if ist := group_state_init(ge, &initial, nil); ist != .Ok {
			group_engine_destroy(ge)
			return ist
		}
		if _, aerr := append(&ge.groups, initial); aerr != nil {
			group_state_destroy(ge, &initial)
			group_engine_destroy(ge)
			return query.fail_memory(h)
		}
	}
	return .Ok
}

@(private)
group_engine_destroy :: proc(ge: ^Group_Engine) {
	if ge == nil || ge.ctx == nil { return }
	alloc := query.heap_allocator(ge.ctx.h)
	for &gs in ge.groups { group_state_destroy(ge, &gs) }
	delete(ge.groups)
	query.value_set_destroy(&ge.key_set)
	if ge.specs != nil { delete(ge.specs, alloc) }
	ge^ = {}
}

// Adds one grouped row. When `elem_owned` is true, takes ownership of `elem`.
@(private)
group_engine_add :: proc(ge: ^Group_Engine, elem: query.Value, elem_owned := false) -> query.Status {
	ctx := ge.ctx
	h := ctx.h
	alloc := query.heap_allocator(h)
	gb := ge.gb
	nkeys := len(gb.keys)
	consumed := false
	defer if elem_owned && !consumed { query.release(h, elem) }

	gi := 0
	if ge.has_keys {
		stack_keys: [8]query.Value
		stack_owned: [8]bool
		heap_keys: []query.Value
		heap_owned: []bool
		key_vals: []query.Value
		key_owned: []bool
		if nkeys <= len(stack_keys) {
			key_vals = stack_keys[:nkeys]
			key_owned = stack_owned[:nkeys]
		} else {
			arr, aerr := make([]query.Value, nkeys, alloc)
			if aerr != nil { return query.fail_memory(h) }
			oarr, oerr := make([]bool, nkeys, alloc)
			if oerr != nil {
				delete(arr, alloc)
				return query.fail_memory(h)
			}
			heap_keys = arr
			heap_owned = oarr
			key_vals = arr
			key_owned = oarr
		}
		keys_kept := false
		eval_n := 0
		defer {
			if !keys_kept {
				for i in 0 ..< eval_n {
					if key_owned[i] { query.release(h, key_vals[i]) }
				}
				if heap_keys != nil { delete(heap_keys, alloc) }
			}
			if heap_owned != nil { delete(heap_owned, alloc) }
		}
		for key, i in gb.keys {
			v, owned, vst := eval_borrowed_leaf(ctx, key.expr)
			if vst != .Ok { return vst }
			if kst := group_key_value_ok(ctx, v); kst != .Ok {
				if owned { query.release(h, v) }
				return kst
			}
			if !owned && v.kind == .Node {
				v.held = true
			}
			key_vals[i] = v
			key_owned[i] = owned
			eval_n = i + 1
		}
		lookup_key: query.Value
		lookup_owned := false
		if nkeys == 1 {
			lookup_key = key_vals[0]
		} else {
			tup, tst := make_key_tuple(ctx, key_vals)
			if tst != .Ok { return tst }
			lookup_key, lookup_owned = tup, true
		}
		idx, added, ast := query.value_set_add(&ge.key_set, lookup_key, detach = h.detach_scalars)
		if lookup_owned { query.release(h, lookup_key) }
		if ast != .Ok { return ast }
		gi = idx
		if added {
			owned_keys: []query.Value
			if heap_keys != nil {
				owned_keys = heap_keys
				heap_keys = nil
			} else {
				arr, aerr := make([]query.Value, nkeys, alloc)
				if aerr != nil { return query.fail_memory(h) }
				owned_keys = arr
			}
			for i in 0 ..< nkeys {
				if key_owned[i] {
					owned_keys[i] = key_vals[i]
					key_owned[i] = false
				} else if h.detach_scalars && key_vals[i].kind == .Node {
					dv, dst := query.detach_borrowed(h, key_vals[i])
					if dst != .Ok {
						for j in 0 ..< i { query.release(h, owned_keys[j]) }
						for j in i ..< nkeys {
							if key_owned[j] { query.release(h, key_vals[j]) }
						}
						delete(owned_keys, alloc)
						keys_kept = true
						return dst
					}
					owned_keys[i] = dv
				} else {
					owned_keys[i] = query.retain(key_vals[i])
				}
			}
			keys_kept = true
			gs: Group_State
			if ist := group_state_init(ge, &gs, owned_keys); ist != .Ok {
				for k in owned_keys { query.release(h, k) }
				delete(owned_keys, alloc)
				return ist
			}
			if _, aerr := append(&ge.groups, gs); aerr != nil {
				group_state_destroy(ge, &gs)
				return query.fail_memory(h)
			}
		}
	}

	gs := &ge.groups[gi]
	if ge.algebraic {
		for spec, i in ge.specs {
			if i >= len(gs.accs) { break }
			if spec.direct {
				if ust := alg_acc_update(ctx, &gs.accs[i], elem); ust != .Ok { return ust }
			} else {
				val, owned, vst := eval_projection_chain_borrowed(ctx, spec.chain_expr, elem)
				if vst != .Ok { return vst }
				if val.kind == .Absent { continue }
				ust := alg_acc_update(ctx, &gs.accs[i], val)
				if owned { query.release(h, val) }
				if ust != .Ok { return ust }
			}
		}
	} else {
		row := elem if elem_owned else query.retain(elem)
		consumed = true
		if ast := query.append_owned(h, &gs.rows, row); ast != .Ok {
			return ast
		}
	}
	return .Ok
}

@(private)
group_bind_context :: proc(ge: ^Group_Engine, gs: ^Group_State) {
	ctx := ge.ctx
	gb := ge.gb
	for key, i in gb.keys {
		if key.has_name && key.slot >= 0 {
			ctx_set_slot(ctx, key.slot, query.retain(gs.key_vals[i]))
		}
	}
	if gb.into_has_name && gb.into_slot >= 0 {
		if ge.algebraic {
			ctx_bind_slot_absent(ctx, gb.into_slot)
		} else {
			ctx_set_slot(ctx, gb.into_slot, query.retain(gs.rows))
		}
	}
	ctx.alg_engine = ge if ge.algebraic else nil
	ctx.alg_group = gs if ge.algebraic else nil
}

@(private)
group_body_clause_let_where :: proc(ge: ^Group_Engine, stop_at_order: bool) -> (bool, query.Status) {
	ctx := ge.ctx
	for &cl in ge.gb.clauses {
		if stop_at_order && cl.kind == .Order { return true, .Ok }
		#partial switch cl.kind {
		case .Let:
			if lst := eval_let_clause(ctx, &cl); lst != .Ok { return false, lst }
		case .Where:
			cond, cst := eval_condition_value(ctx, cl.expr)
			if cst != .Ok { return false, cst }
			if !cond { return false, .Ok }
		}
	}
	return true, .Ok
}

@(private)
group_terminal_emit :: proc(ge: ^Group_Engine, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	#partial switch ge.gb.terminal {
	case .Yield:
		return for_yield_value(ge.ctx, ge.gb.terminal_expr, sink, user)
	}
	return true, .Ok
}

@(private)
group_engine_emit :: proc(ge: ^Group_Engine, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	ctx := ge.ctx
	gb := ge.gb
	prev_alg_engine := ctx.alg_engine
	prev_alg_group := ctx.alg_group
	defer {
		ctx.alg_engine = prev_alg_engine
		ctx.alg_group = prev_alg_group
	}
	if ge.body_order_idx >= 0 {
		oc: Order_Collector
		order_collector_init(&oc, ctx, gb.clauses[ge.body_order_idx].order_items, ge.has_limit, ge.limit, ge.has_offset, ge.offset)
		defer order_collector_destroy(&oc)
		for &gs, gi in ge.groups {
			if sst := ctx_step(ctx); sst != .Ok { return false, sst }
			group_bind_context(ge, &gs)
			ok, wst := group_body_clause_let_where(ge, true)
			if wst != .Ok { return false, wst }
			if !ok { continue }
			if ost := order_collector_add(&oc, gi); ost != .Ok { return false, ost }
		}
		ctx.alg_engine = nil
		ctx.alg_group = nil
		start, end, fst := order_collector_finish(&oc, ge.has_limit, ge.limit, ge.has_offset, ge.offset)
		if fst != .Ok { return false, fst }
		for i in start ..< end {
			ctx_frame_restore(ctx, &oc.snaps[i].frame)
			gi := oc.snaps[i].group_index
			if ge.algebraic && gi >= 0 && gi < len(ge.groups) {
				ctx.alg_engine = ge
				ctx.alg_group = &ge.groups[gi]
			} else {
				ctx.alg_engine = nil
				ctx.alg_group = nil
			}
			keep, est := group_terminal_emit(ge, sink, user)
			if est != .Ok || !keep { return keep, est }
		}
		return true, .Ok
	}

	row_count: i64 = 0
	taken: i64 = 0
	for &gs in ge.groups {
		if sst := ctx_step(ctx); sst != .Ok { return false, sst }
		group_bind_context(ge, &gs)
		ok, wst := group_body_clause_let_where(ge, false)
		if wst != .Ok { return false, wst }
		if !ok { continue }
		emit, stop := flow_take(&row_count, &taken, ge.has_offset, ge.offset, ge.has_limit, ge.limit)
		if stop { return true, .Ok }
		if !emit { continue }
		keep, est := group_terminal_emit(ge, sink, user)
		if est != .Ok || !keep { return keep, est }
		if ge.has_limit && taken >= ge.limit { return true, .Ok }
	}
	return true, .Ok
}

// ---------------------------------------------------------------------------
// Group expressions
// ---------------------------------------------------------------------------

@(private)
group_source_cb :: proc(raw: rawptr, elem: query.Value) -> (bool, query.Status) #no_bounds_check {
	ge := (^Group_Engine)(raw)
	ctx := ge.ctx
	if slot := ge.gb.bind_slot; slot >= 0 {
		if elem.kind == .Absent {
			return false, ctx_raise(ctx, "group pattern did not match row value")
		}
		ctx.slots[slot] = elem
	} else {
		ok, mst := match_pattern(ctx, ge.gb.pattern, elem, 0, true)
		if mst != .Ok { return false, mst }
		if !ok {
			return false, ctx_raise(ctx, "group pattern did not match row value")
		}
	}
	if ast := group_engine_add(ge, elem, elem_owned = false); ast != .Ok {
		return false, ast
	}
	return true, .Ok
}

@(private)
eval_group_stream :: proc(ctx: ^Eval_Ctx, gb: ^Group_Block, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if gb == nil { return true, .Ok }
	ge := new(Group_Engine, query.heap_allocator(ctx.h))
	if ge == nil { return false, query.fail_memory(ctx.h) }
	prev_alg_engine := ctx.alg_engine
	prev_alg_group := ctx.alg_group
	if ist := group_engine_init(ge, ctx, gb); ist != .Ok {
		free(ge, query.heap_allocator(ctx.h))
		return false, ist
	}
	defer {
		ctx.alg_engine = prev_alg_engine
		ctx.alg_group = prev_alg_group
		group_engine_destroy(ge)
		free(ge, query.heap_allocator(ctx.h))
	}
	sst: query.Status
	if slot := gb.bind_slot; slot >= 0 && slot < len(ctx.slots) {
		prev_slot := ctx.slots[slot]
		prev_seq := ctx.seq_exprs[slot]
		ctx.slots[slot] = query.ABSENT
		ctx.seq_exprs[slot] = nil
		_, sst = eval_source_seq(ctx, gb.source, group_source_cb, ge)
		ctx.slots[slot] = prev_slot
		ctx.seq_exprs[slot] = prev_seq
	} else {
		_, sst = eval_source_seq(ctx, gb.source, group_source_cb, ge)
	}
	if sst != .Ok { return false, sst }
	return group_engine_emit(ge, sink, user)
}
