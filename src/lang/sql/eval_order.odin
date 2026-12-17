package sql

import "core:math"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/query"

// Output row buffering, bounded top-K max-heap (`ORDER BY ... LIMIT K [OFFSET M]`),
// `DISTINCT`, and stable bottom-up merge sort.

@(private)
Output_Row :: struct {
	val:      query.Value,
	keys:     []query.Value,
	orig_idx: int,
}

@(private = "file")
release_output_row_parts :: proc(h: ^query.Heap, val: query.Value, keys: []query.Value) {
	query.release(h, val)
	for k in keys {
		query.release(h, k)
	}
	delete(keys, query.heap_allocator(h))
}

@(private)
MAX_TOPK_HEAP :: 16_384

@(private = "file")
expr_is_flat_col_path :: proc "contextless" (e: ^Expr) -> bool {
	if e == nil {
		return true
	}
	#partial switch e.kind {
	case .Literal:
		return e.lit_num_raw == ""
	case .Param:
		return true
	case .Path:
		if e.alias_ref >= 0 || e.whole_row || e.is_outer || e.table_idx > 0 || len(e.steps) != 1 {
			return false
		}
		_, is_name := e.steps[0].(tape.Name)
		return is_name
	}
	return false
}

@(private = "file")
expr_safe_to_defer :: proc(e: ^Expr, depth := 0) -> bool {
	if e == nil {
		return true
	}
	if depth > 16 {
		return false
	}
	#partial switch e.kind {
	case .Literal:
		return e.lit_num_raw == ""
	case .Param:
		return true
	case .Path:
		return e.alias_ref < 0
	}
	return false
}

@(private = "file")
expr_uses_select_alias :: proc(e: ^Expr) -> bool {
	if e == nil {
		return true
	}
	return expr_any(e, proc(n: ^Expr, _: rawptr) -> (bool, bool) {
		return n.kind == .Path && n.alias_ref >= 0, false
	}, nil, 64, on_depth = true)
}

@(private)
configure_topk :: proc(run: ^Run, s: ^Select_Stmt) {
	run.topk_cap = 0
	run.topk_defer_select = false
	run.topk_order_safe = false
	run.topk_flat_paths_only = false
	run.topk_verified_partial = nil
	run.topk_verified_format = nil
	run.order_seq = 0
	if run.use_groups || run.use_windows || s.has_windows || run.stream_limit || s.is_distinct || len(s.order_by) == 0 || !s.has_limit || run.eff_limit <= 0 {
		return
	}
	off := run.eff_offset if s.has_offset else 0
	if off < 0 || run.eff_limit > MAX_TOPK_HEAP || off > MAX_TOPK_HEAP - run.eff_limit {
		return
	}
	run.topk_cap = int(off + run.eff_limit)

	can_defer := true
	flat_only := true
	for item in s.items {
		if item.kind != .Expr || !expr_safe_to_defer(item.expr) {
			can_defer = false
			flat_only = false
			break
		}
		if !expr_is_flat_col_path(item.expr) {
			flat_only = false
		}
	}
	if can_defer {
		for oi in s.order_by {
			if oi.ordinal > 0 || expr_uses_select_alias(oi.expr) {
				can_defer = false
				flat_only = false
				break
			}
		}
	}
	run.topk_defer_select = can_defer

	order_safe := true
	for i in 1 ..< len(s.order_by) {
		if !expr_safe_to_defer(s.order_by[i].expr) {
			order_safe = false
			flat_only = false
			break
		}
		if !expr_is_flat_col_path(s.order_by[i].expr) {
			flat_only = false
		}
	}
	run.topk_order_safe = order_safe
	run.topk_flat_paths_only = can_defer && flat_only
}

// Verifies that all deferred `SELECT` and secondary `ORDER BY` 1-step column paths are safely
// covered by a partial row document without tainting; caches the verified `tape.Partial` template
// pointer so subsequent rows in the same batch pay a single pointer comparison.
@(private = "file")
topk_partial_defer_ok :: proc(run: ^Run, s: ^Select_Stmt, tuple: []query.Value) -> bool {
	if !run.topk_flat_paths_only || len(tuple) != 1 || tuple[0].kind != .Node {
		return false
	}
	d := (^query.Doc_Block)(tuple[0].p)
	if tape.Node_Index(tuple[0].n) != tape.ROOT || d.doc.partial == nil {
		return false
	}
	if d.doc.partial == run.topk_verified_partial && d.doc.format == run.topk_verified_format {
		return true
	}
	h := run.h
	prev_rows := run.ec.rows
	run.ec.rows = tuple
	defer run.ec.rows = prev_rows
	for item in s.items {
		if item.kind != .Expr || item.expr == nil || item.expr.kind != .Path {
			continue
		}
		v, ok := eval_operand_borrowed(&run.ec, item.expr)
		partial := query.value_has_partial(v)
		if v.held {
			query.release(h, v)
		}
		if !ok || h.tainted || partial {
			h.tainted = false
			run.ec.end = .Done
			return false
		}
	}
	for i in 1 ..< len(s.order_by) {
		e := s.order_by[i].expr
		if e == nil || e.kind != .Path {
			continue
		}
		v, ok := eval_operand_borrowed(&run.ec, e)
		partial := query.value_has_partial(v)
		if v.held {
			query.release(h, v)
		}
		if !ok || h.tainted || partial {
			h.tainted = false
			run.ec.end = .Done
			return false
		}
	}
	run.topk_verified_partial = d.doc.partial
	run.topk_verified_format = d.doc.format
	return true
}

// Materializes plain numeric `.Node` order keys into inline `.Int`/`.Double` values so comparisons
// never re-parse ASCII numbers; falls back to `query.detach_borrowed` for all other values.
@(private = "file")
detach_order_key :: #force_inline proc(h: ^query.Heap, k: query.Value) -> (res: query.Value, status: query.Status) {
	if k.kind == .Node {
		d := (^query.Doc_Block)(k.p)
		at := tape.Node_Index(k.n)
		t := d.doc.nodes[at]
		#partial switch t.kind {
		case .Null:  return query.NULL, .Ok
		case .False: return query.FALSE, .Ok
		case .True:  return query.TRUE, .Ok
		case .Number:
			if n, nok := tape.node_number(&d.doc, at); nok {
				if n.kind == .Int {
					return query.int_value(i64(n.bits)), .Ok
				}
				if n.kind == .Float {
					f := transmute(f64)n.bits
					is_bin := d.doc.format != nil && .Binary in d.doc.format.caps
					if is_bin {
						if (f > -f64(u64(1) << 53) && f < f64(u64(1) << 53)) || f != math.trunc(f) {
							return query.double_value(f), .Ok
						}
					} else if node_float_is_exact(&d.doc, at) {
						return query.double_value(f), .Ok
					}
				}
			}
		}
	}
	return detach_maybe_borrowed(h, k)
}

@(private = "file")
tuple_has_partial :: #force_inline proc(tuple: []query.Value) -> bool {
	for v in tuple {
		if query.value_has_partial(v) {
			return true
		}
	}
	return false
}

@(private = "file")
compare_output_rows_stable :: proc(run: ^Run, order_by: []Order_Item, a, b: Output_Row) -> (cmp: int, end: query.Run_End) {
	c, cend := compare_output_rows(run, order_by, a, b)
	if cend != .Done || c != 0 {
		return c, cend
	}
	return int(a.orig_idx > b.orig_idx) - int(a.orig_idx < b.orig_idx), .Done
}

// Sifts element at `pos` upward in max-heap `heap` (`heap[0]` holds the largest/worst row).
@(private = "file")
topk_sift_up :: proc(run: ^Run, order_by: []Order_Item, heap: []Output_Row, start: int) -> query.Run_End {
	pos := start
	for pos > 0 {
		parent := (pos - 1) >> 1
		cmp, cend := compare_output_rows_stable(run, order_by, heap[pos], heap[parent])
		if cend != .Done {
			return cend
		}
		if cmp <= 0 {
			break
		}
		heap[pos], heap[parent] = heap[parent], heap[pos]
		pos = parent
	}
	return .Done
}

// Sifts element at `start` downward in max-heap `heap`.
@(private = "file")
topk_sift_down :: proc(run: ^Run, order_by: []Order_Item, heap: []Output_Row, start: int) -> query.Run_End {
	n := len(heap)
	pos := start
	for {
		left := pos * 2 + 1
		if left >= n {
			break
		}
		best := left
		right := left + 1
		if right < n {
			rcmp, rend := compare_output_rows_stable(run, order_by, heap[right], heap[left])
			if rend != .Done {
				return rend
			}
			if rcmp > 0 {
				best = right
			}
		}
		cmp, cend := compare_output_rows_stable(run, order_by, heap[best], heap[pos])
		if cend != .Done {
			return cend
		}
		if cmp <= 0 {
			break
		}
		heap[pos], heap[best] = heap[best], heap[pos]
		pos = best
	}
	return .Done
}

@(private)
buffer_output_row :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	tuple: []query.Value,
	agg_vals: []query.Value,
	dst: ^[dynamic]Output_Row,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	// Fast key-first pruning when the bounded top-K max-heap is full and `SELECT` projection can be deferred.
	if run.topk_cap > 0 && len(dst^) == run.topk_cap && run.topk_defer_select && !run.ec.steps.active && (!tuple_has_partial(tuple) || topk_partial_defer_ok(run, s, tuple)) {
		seq := run.order_seq
		run.order_seq += 1

		nk := len(s.order_by)
		stack_keys: [8]query.Value = ---
		heap_keys: []query.Value
		kbuf: []query.Value
		if nk <= len(stack_keys) {
			kbuf = stack_keys[:nk]
		} else {
			hk, hkerr := make([]query.Value, nk, alloc)
			if hkerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			heap_keys = hk
			kbuf = hk
		}
		filled := 0
		defer {
			for i in 0 ..< filled {
				if kbuf[i].held {
					query.release(h, kbuf[i])
				}
			}
			if heap_keys != nil {
				delete(heap_keys, alloc)
			}
		}

		run.ec.rows = tuple
		run.ec.agg_vals = agg_vals
		run.ec.select_vals = nil

		// Evaluate key 0 first; when remaining order keys are pure, reject immediately if key 0 is strictly worse than `dst[0]`.
		oi0 := s.order_by[0]
		k0, k0_ok := eval_operand_borrowed(&run.ec, oi0.expr)
		if !k0_ok {
			return run.ec.end
		}
		if k0.kind == .Absent {
			k0 = query.NULL
		}
		kbuf[0] = k0
		filled = 1

		c0, st0 := sql_order_compare(h, k0, dst[0].keys[0], oi0.desc, oi0.nulls_first)
		if st0 != .Ok {
			return map_heap_end(h)
		}
		if c0 > 0 && (nk == 1 || run.topk_order_safe) {
			return .Done
		}
		if c0 == 0 && nk == 1 {
			// Exact tie with `dst[0]` and `seq > dst[0].orig_idx` -> strictly worse.
			return .Done
		}

		cmp := c0
		for ki in 1 ..< nk {
			oi := s.order_by[ki]
			kv, kok := eval_operand_borrowed(&run.ec, oi.expr)
			if !kok {
				return run.ec.end
			}
			if kv.kind == .Absent {
				kv = query.NULL
			}
			kbuf[ki] = kv
			filled = ki + 1
			if cmp == 0 {
				ck, stk := sql_order_compare(h, kv, dst[0].keys[ki], oi.desc, oi.nulls_first)
				if stk != .Ok {
					return map_heap_end(h)
				}
				cmp = ck
				if cmp > 0 && run.topk_order_safe {
					return .Done
				}
			}
		}
		// Candidate enters the top-K heap only if strictly better than `dst[0]` (ties have `seq > dst[0].orig_idx`).
		if cmp >= 0 {
			return .Done
		}

		out_val, bok := build_select_row(run, s, tuple, agg_vals, nil)
		if !bok {
			return run.ec.end
		}
		dov, dov_st := query.detach_borrowed(h, out_val)
		query.release(h, out_val)
		if dov_st != .Ok {
			return map_heap_end(h)
		}
		out_val = dov

		// Detach keys into `kbuf` before replacing `dst[0]` (reusing `dst[0].keys` slice).
		for ki in 0 ..< nk {
			dk, dk_st := detach_order_key(h, kbuf[ki])
			if kbuf[ki].held {
				query.release(h, kbuf[ki])
			}
			if dk_st != .Ok {
				kbuf[ki] = query.ABSENT
				query.release(h, out_val)
				return map_heap_end(h)
			}
			kbuf[ki] = dk
		}

		// Move `out_val` and `kbuf` into `dst[0]`, releasing old `dst[0]` contents.
		query.release(h, dst[0].val)
		for ki in 0 ..< nk {
			query.release(h, dst[0].keys[ki])
			dst[0].keys[ki] = kbuf[ki]
			kbuf[ki] = query.ABSENT
		}
		filled = 0
		dst[0].val = out_val
		dst[0].orig_idx = seq
		return topk_sift_down(run, s.order_by, dst[:], 0)
	}

	sel_vals := run.select_scratch
	for i in 0 ..< len(sel_vals) {
		sel_vals[i] = query.ABSENT
	}
	defer for i in 0 ..< len(sel_vals) {
		query.release(h, sel_vals[i])
		sel_vals[i] = query.ABSENT
	}

	out_val, bok := build_select_row(run, s, tuple, agg_vals, sel_vals if len(s.order_by) > 0 else nil)
	if !bok {
		return run.ec.end
	}
	dov, dov_st := query.detach_borrowed(h, out_val)
	query.release(h, out_val)
	if dov_st != .Ok {
		return map_heap_end(h)
	}
	out_val = dov
	if s.is_distinct && len(s.order_by) == 0 {
		if run.distinct_set.h == nil {
			query.value_set_init(&run.distinct_set, h)
		}
		_, added, st := query.value_set_add(&run.distinct_set, out_val, detach = true)
		if st != .Ok {
			query.release(h, out_val)
			return map_heap_end(h)
		}
		if !added {
			query.release(h, out_val)
			return .Done
		}
	}

	keys, kok := eval_order_keys(run, s, tuple, agg_vals, sel_vals)
	if !kok {
		query.release(h, out_val)
		return run.ec.end
	}
	for ki in 0 ..< len(keys) {
		dk, dst_st := detach_order_key(h, keys[ki])
		query.release(h, keys[ki])
		if dst_st != .Ok {
			keys[ki] = query.ABSENT
			release_output_row_parts(h, out_val, keys)
			return map_heap_end(h)
		}
		keys[ki] = dk
	}

	if run.topk_cap > 0 {
		seq := run.order_seq
		run.order_seq += 1
		cand := Output_Row{val = out_val, keys = keys, orig_idx = seq}
		if len(dst^) < run.topk_cap {
			if cap(dst^) == 0 {
				if rerr := reserve(dst, min(run.topk_cap, 256)); rerr != nil {
					release_output_row_parts(h, out_val, keys)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			}
			if _, aerr := append(dst, cand); aerr != nil {
				release_output_row_parts(h, out_val, keys)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			return topk_sift_up(run, s.order_by, dst[:], len(dst^) - 1)
		}
		cmp, cend := compare_output_rows_stable(run, s.order_by, cand, dst[0])
		if cend != .Done {
			release_output_row_parts(h, out_val, keys)
			return cend
		}
		if cmp >= 0 {
			release_output_row_parts(h, out_val, keys)
			return .Done
		}
		release_output_row_parts(h, dst[0].val, dst[0].keys)
		dst[0] = cand
		return topk_sift_down(run, s.order_by, dst[:], 0)
	}

	if _, aerr := append(dst, Output_Row{val = out_val, keys = keys, orig_idx = len(dst^)}); aerr != nil {
		release_output_row_parts(h, out_val, keys)
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	return .Done
}

@(private = "file")
compare_output_rows :: proc(run: ^Run, order_by: []Order_Item, a, b: Output_Row) -> (cmp: int, end: query.Run_End) {
	if !tick_step(&run.ec) {
		return 0, run.ec.end
	}
	for oi, ki in order_by {
		c, st := sql_order_compare(run.h, a.keys[ki], b.keys[ki], oi.desc, oi.nulls_first)
		if st != .Ok {
			return 0, map_heap_end(run.h)
		}
		if c != 0 {
			return c, .Done
		}
	}
	return 0, .Done
}

@(private)
Index_Compare_Proc :: #type proc(ctx: rawptr, a, b: int) -> (cmp: int, end: query.Run_End)

// Stable iterative bottom-up merge sort over an index slice with immediate abort on budget/comparison errors.
@(private)
merge_sort_indices :: proc(run: ^Run, order: []int, ctx: rawptr, cmp_fn: Index_Compare_Proc) -> query.Run_End {
	n := len(order)
	if n <= 1 {
		return .Done
	}
	alloc := query.heap_allocator(run.h)
	tmp, terr := make([]int, n, alloc)
	if terr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer delete(tmp, alloc)

	src, dst := order, tmp
	for width := 1; width < n; {
		for lo := 0; lo < n; {
			mid := lo + width if width < n - lo else n
			hi := mid + width if width < n - mid else n
			i, j, k := lo, mid, lo
			for i < mid && j < hi {
				c, cend := cmp_fn(ctx, src[j], src[i])
				if cend != .Done {
					return cend
				}
				if c < 0 {
					dst[k], j = src[j], j + 1
				} else {
					dst[k], i = src[i], i + 1
				}
				k += 1
			}
			for ; i < mid; i += 1 { dst[k] = src[i]; k += 1 }
			for ; j < hi; j += 1 { dst[k] = src[j]; k += 1 }
			lo = hi
		}
		src, dst = dst, src
		if width >= n - width {
			break
		}
		width *= 2
	}
	if raw_data(src) != raw_data(order) {
		copy(order, src)
	}
	return .Done
}

@(private)
finalize_output_rows :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	rows: ^[dynamic]Output_Row,
	emit: query.Emit_Proc,
	data: rawptr,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	if s.is_distinct && (len(s.order_by) > 0 || run.use_groups || run.use_windows || run.deferred_main) {
		dset: query.Value_Set
		query.value_set_init(&dset, h)
		defer query.value_set_destroy(&dset)
		write_i := 0
		for i in 0 ..< len(rows^) {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			_, added, st := query.value_set_add(&dset, rows[i].val, detach = true)
			if st != .Ok {
				return map_heap_end(h)
			}
			if added {
				if write_i != i {
					rows[write_i] = rows[i]
					rows[i] = {}
				}
				write_i += 1
			} else {
				query.release(h, rows[i].val)
				for k in rows[i].keys { query.release(h, k) }
				delete(rows[i].keys, alloc)
				rows[i] = {}
			}
		}
		resize(rows, write_i)
	}

	n := len(rows^)
	order: []int
	defer delete(order, alloc)
	if len(s.order_by) > 0 && n > 1 {
		ord, oerr := make([]int, n, alloc)
		if oerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		order = ord
		for i in 0 ..< n {
			order[i] = i
		}
		Order_Sort_Ctx :: struct {
			run:      ^Run,
			order_by: []Order_Item,
			rows:     []Output_Row,
		}
		sctx := Order_Sort_Ctx{run = run, order_by = s.order_by, rows = rows[:]}
		cmp :: proc(raw: rawptr, a, b: int) -> (int, query.Run_End) {
			c := (^Order_Sort_Ctx)(raw)
			if c.run.topk_cap > 0 {
				return compare_output_rows_stable(c.run, c.order_by, c.rows[a], c.rows[b])
			}
			return compare_output_rows(c.run, c.order_by, c.rows[a], c.rows[b])
		}
		if send := merge_sort_indices(run, order, &sctx, cmp); send != .Done {
			return send
		}
	}

	lo := int(min(run.eff_offset, i64(n))) if s.has_offset else 0
	hi := n
	if s.has_limit {
		hi = min(hi, lo + int(min(run.eff_limit, i64(n - lo))))
	}
	for i in lo ..< hi {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		idx := order[i] if len(order) > 0 else i
		val := rows[idx].val
		rows[idx].val = query.ABSENT
		if end := emit_checked(run, val, emit, data); end != .Done {
			return end
		}
	}
	return .Done
}

// Merges `src`'s bounded top-K max-heap into `dst` in ascending `src.orig_idx` order so deterministic
// stable tie-breaking across chunks matches serial execution.
@(private)
topk_merge_into :: proc(dst, src: ^Run) -> query.Run_End {
	if dst == nil || src == nil || dst.h == nil || src.h == nil || dst.prog == nil || dst.prog.stmt == nil {
		return .Failed
	}
	if src.h.tainted || src.h.err.kind != .None {
		propagate_src_err(dst.h, src.h)
		return map_heap_end(dst.h)
	}
	n := len(src.out_rows)
	if n == 0 {
		return .Done
	}
	dh := dst.h
	sh := src.h
	dalloc := query.heap_allocator(dh)
	s := dst.prog.stmt
	order_by := s.order_by

	// Sort indices of `src.out_rows` by ascending `orig_idx` (`O(K log K)` over <= MAX_TOPK_HEAP rows).
	idx_stack: [64]int = ---
	idx_heap: []int
	idxs: []int
	if n <= len(idx_stack) {
		idxs = idx_stack[:n]
	} else {
		ih, ierr := make([]int, n, dalloc)
		if ierr != nil {
			dst.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		idx_heap = ih
		idxs = ih
	}
	defer if idx_heap != nil { delete(idx_heap, dalloc) }
	for i in 0 ..< n {
		idxs[i] = i
	}
	base_sort.by_with_data(idxs, proc(a, b: int, user: rawptr) -> bool {
		rows := ([^]Output_Row)(user)
		return rows[a].orig_idx < rows[b].orig_idx
	}, raw_data(src.out_rows))

	for si in idxs {
		srow := &src.out_rows[si]
		nk := len(srow.keys)
		ckeys, kerr := make([]query.Value, nk, dalloc)
		if kerr != nil {
			dst.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		k_ok := true
		for ki in 0 ..< nk {
			kv, kst := copy_value_to_heap(dh, sh, srow.keys[ki])
			if kst != .Ok {
				for j in 0 ..< ki { query.release(dh, ckeys[j]) }
				delete(ckeys, dalloc)
				k_ok = false
				break
			}
			ckeys[ki] = kv
		}
		if !k_ok {
			return map_heap_end(dh)
		}

		seq := dst.order_seq
		dst.order_seq += 1

		if len(dst.out_rows) == dst.topk_cap {
			probe := Output_Row{keys = ckeys, orig_idx = seq}
			cmp, cend := compare_output_rows_stable(dst, order_by, probe, dst.out_rows[0])
			if cend != .Done {
				for kv in ckeys { query.release(dh, kv) }
				delete(ckeys, dalloc)
				return cend
			}
			if cmp >= 0 {
				for kv in ckeys { query.release(dh, kv) }
				delete(ckeys, dalloc)
				continue
			}
		}

		cval, vst := copy_value_to_heap(dh, sh, srow.val)
		if vst != .Ok {
			for kv in ckeys { query.release(dh, kv) }
			delete(ckeys, dalloc)
			return map_heap_end(dh)
		}

		cand := Output_Row{val = cval, keys = ckeys, orig_idx = seq}
		if len(dst.out_rows) < dst.topk_cap {
			if cap(dst.out_rows) == 0 {
				if rerr := reserve(&dst.out_rows, min(dst.topk_cap, 256)); rerr != nil {
					release_output_row_parts(dh, cval, ckeys)
					dst.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			}
			if _, aerr := append(&dst.out_rows, cand); aerr != nil {
				release_output_row_parts(dh, cval, ckeys)
				dst.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			if uend := topk_sift_up(dst, order_by, dst.out_rows[:], len(dst.out_rows) - 1); uend != .Done {
				return uend
			}
		} else {
			release_output_row_parts(dh, dst.out_rows[0].val, dst.out_rows[0].keys)
			dst.out_rows[0] = cand
			if dend := topk_sift_down(dst, order_by, dst.out_rows[:], 0); dend != .Done {
				return dend
			}
		}
	}
	return .Done
}
