package sql

import "core:math"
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

@(private = "file")
MAX_TOPK_HEAP :: 16_384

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
	run.order_seq = 0
	if run.use_groups || run.stream_limit || s.is_distinct || len(s.order_by) == 0 || !s.has_limit || s.limit <= 0 {
		return
	}
	off := s.offset if s.has_offset else 0
	if off < 0 || s.limit > MAX_TOPK_HEAP || off > MAX_TOPK_HEAP - s.limit {
		return
	}
	run.topk_cap = int(off + s.limit)

	can_defer := true
	for item in s.items {
		if item.kind == .Expr && !expr_safe_to_defer(item.expr) {
			can_defer = false
			break
		}
	}
	if can_defer {
		for oi in s.order_by {
			if oi.ordinal > 0 || expr_uses_select_alias(oi.expr) {
				can_defer = false
				break
			}
		}
	}
	run.topk_defer_select = can_defer

	order_safe := true
	for i in 1 ..< len(s.order_by) {
		if !expr_safe_to_defer(s.order_by[i].expr) {
			order_safe = false
			break
		}
	}
	run.topk_order_safe = order_safe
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
compare_output_rows_stable :: proc(run: ^Run, order_by: []Order_Item, a, b: Output_Row) -> (cmp: int, end: Run_End) {
	c, cend := compare_output_rows(run, order_by, a, b)
	if cend != .Done || c != 0 {
		return c, cend
	}
	return int(a.orig_idx > b.orig_idx) - int(a.orig_idx < b.orig_idx), .Done
}

// Sifts element at `pos` upward in max-heap `heap` (`heap[0]` holds the largest/worst row).
@(private = "file")
topk_sift_up :: proc(run: ^Run, order_by: []Order_Item, heap: []Output_Row, start: int) -> Run_End {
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
topk_sift_down :: proc(run: ^Run, order_by: []Order_Item, heap: []Output_Row, start: int) -> Run_End {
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
) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	// Fast key-first pruning when the bounded top-K max-heap is full and `SELECT` projection can be deferred.
	if run.topk_cap > 0 && len(dst^) == run.topk_cap && run.topk_defer_select && !run.ec.has_steps && !tuple_has_partial(tuple) {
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
			value_set_init(&run.distinct_set, h)
		}
		added, st := value_set_insert(&run.distinct_set, out_val)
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
compare_output_rows :: proc(run: ^Run, order_by: []Order_Item, a, b: Output_Row) -> (cmp: int, end: Run_End) {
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
finalize_output_rows :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	rows: ^[dynamic]Output_Row,
	emit: Emit_Proc,
	data: rawptr,
) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	if s.is_distinct && (len(s.order_by) > 0 || run.use_groups || run.deferred_main) {
		dset: Value_Set
		value_set_init(&dset, h)
		defer value_set_destroy(&dset)
		write_i := 0
		for i in 0 ..< len(rows^) {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			added, st := value_set_insert(&dset, rows[i].val)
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
	tmp_order: []int
	defer {
		delete(order, alloc)
		delete(tmp_order, alloc)
	}
	if len(s.order_by) > 0 && n > 1 {
		// Stable iterative bottom-up merge sort over row indices with immediate abort on budget/comparison errors.
		ord, oerr := make([]int, n, alloc)
		if oerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		order = ord
		tmp, terr := make([]int, n, alloc)
		if terr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		tmp_order = tmp
		for i in 0 ..< n {
			order[i] = i
		}
		src, dst := order, tmp_order
		for width := 1; width < n; width *= 2 {
			for lo_i := 0; lo_i < n; lo_i += 2 * width {
				mid := min(lo_i + width, n)
				hi_i := min(lo_i + 2 * width, n)
				i, j, k := lo_i, mid, lo_i
				for i < mid && j < hi_i {
					cmp: int
					cend: Run_End
					if run.topk_cap > 0 {
						cmp, cend = compare_output_rows_stable(run, s.order_by, rows[src[j]], rows[src[i]])
					} else {
						cmp, cend = compare_output_rows(run, s.order_by, rows[src[j]], rows[src[i]])
					}
					if cend != .Done {
						return cend
					}
					if cmp < 0 {
						dst[k], j = src[j], j + 1
					} else {
						dst[k], i = src[i], i + 1
					}
					k += 1
				}
				for ; i < mid; i += 1 { dst[k] = src[i]; k += 1 }
				for ; j < hi_i; j += 1 { dst[k] = src[j]; k += 1 }
			}
			src, dst = dst, src
		}
		if raw_data(src) != raw_data(order) {
			copy(order, src)
		}
	}

	lo := int(min(s.offset, i64(n))) if s.has_offset else 0
	hi := n
	if s.has_limit {
		hi = min(hi, lo + int(min(s.limit, i64(n - lo))))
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
