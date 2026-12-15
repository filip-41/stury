package sql

import "stury:lib/query"

// Relational hash joins, ISO SQL `UNNEST`, and correlated `LATERAL` subqueries / table-valued embeds.

@(private)
Prepared_Join :: struct {
	has_index:     bool,
	swapped_left:  bool, // true when `index` is built on `left_slice` (ji == 0) instead of `rows`
	shared_index:  ^query.Hash_Index, // borrowed frozen shared index (nil if local `index` used)
	index:         query.Hash_Index,
	rows:          [dynamic]query.Value, // worker-local right rows (for shared index ordinals, RIGHT/FULL tracking, or non-equi fallback)
	right_matched: []bool,               // matched bitset for RIGHT / FULL OUTER joins
	left_matched:  []bool,               // matched bitset for swapped LEFT join
	left_pre_ok:   []bool,               // pre_where pass bitset when `swapped_left && s.pre_where != nil`
	is_correlated: bool,                 // true for UNNEST / LATERAL subquery / LATERAL embed (evaluated per left tuple)
}

// Do NOT pre-filter UNNEST elements: dropping elements before emission shifts WITH ORDINALITY or misaligns zipped columns.
@(private)
eval_unnest_rows :: proc(ec: ^Eval_Ctx, tbl: Table_Ref, out: ^[dynamic]query.Value) -> Run_End {
	h := ec.h
	v, ok := eval_expr(ec, tbl.unnest_expr)
	if !ok {
		return ec.end
	}
	defer query.release(h, v)
	if is_sql_null(v) {
		return .Done
	}
	if query.type_of(v) != .Array {
		_, _ = ec_fail(ec, .Failed, "UNNEST requires an array or NULL")
		return .Failed
	}
	cur, cst := query.cursor_open(h, v)
	if h.tainted || cst != .Ok {
		query.cursor_close(&cur)
		return .Tainted if h.tainted else map_heap_end(h)
	}
	defer query.cursor_close(&cur)

	wrap_obj := tbl.with_ordinality || len(tbl.col_aliases) > 0
	val_key := tbl.col_aliases[0] if len(tbl.col_aliases) >= 1 else "unnest"
	ord_key := tbl.col_aliases[1] if len(tbl.col_aliases) >= 2 else "ordinality"

	ord := i64(1)
	for {
		if !tick_step(ec) {
			return ec.end
		}
		k, elem, more, nst := query.cursor_next(h, &cur)
		query.release(h, k)
		if h.tainted || nst != .Ok {
			query.release(h, elem)
			return .Tainted if h.tainted else map_heap_end(h)
		}
		if !more {
			break
		}
		row_val := elem
		if wrap_obj {
			obj, ost := query.make_object(h, 2 if tbl.with_ordinality else 1)
			if ost != .Ok {
				query.release(h, elem)
				return map_heap_end(h)
			}
			if query.object_put(h, &obj, query.text_borrowed(val_key), elem) != .Ok {
				query.release(h, obj)
				return map_heap_end(h)
			}
			if tbl.with_ordinality {
				if query.object_put(h, &obj, query.text_borrowed(ord_key), query.int_value(ord)) != .Ok {
					query.release(h, obj)
					return map_heap_end(h)
				}
			}
			row_val = obj
		}
		if _, aerr := append(out, row_val); aerr != nil {
			query.release(h, row_val)
			_, _ = ec_fail(ec, .Exceeded, "memory budget exceeded")
			return .Exceeded
		}
		ord += 1
	}
	return .Done
}

@(private)
eval_join_key :: proc(ec: ^Eval_Ctx, keys: []Equi_Key, use_right: bool) -> (val: query.Value, valid: bool, ok: bool) {
	h := ec.h
	if len(keys) == 1 {
		v: query.Value
		vok: bool
		if use_right {
			v, vok = eval_expr(ec, keys[0].right_expr)
		} else {
			v, vok = eval_operand_borrowed(ec, keys[0].left_expr)
		}
		if !vok {
			return query.ABSENT, false, false
		}
		// SQL NULL and IEEE NaN never match in `JOIN ON`.
		if is_sql_null(v) || (query.type_of(v) == .Number && query.is_nan_value(v)) {
			if v.held { query.release(h, v) }
			return query.ABSENT, false, true
		}
		return v, true, true
	}
	arr, ast := query.make_array(h, len(keys))
	if ast != .Ok {
		_, _ = ec_fail_heap(ec)
		return query.ABSENT, false, false
	}
	for ek in keys {
		expr := ek.right_expr if use_right else ek.left_expr
		v, vok := eval_expr(ec, expr)
		if !vok {
			query.release(h, arr)
			return query.ABSENT, false, false
		}
		if is_sql_null(v) || (query.type_of(v) == .Number && query.is_nan_value(v)) {
			query.release(h, v)
			query.release(h, arr)
			return query.ABSENT, false, true
		}
		if query.append_owned(h, &arr, v) != .Ok {
			query.release(h, arr)
			_, _ = ec_fail_heap(ec)
			return query.ABSENT, false, false
		}
	}
	return arr, true, true
}

@(private)
prepare_stmt_joins :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	ctes: []Cte_Table,
	shared: ^Shared_Join_Cache,
	out_joins: ^[]Prepared_Join,
	left_slice: []query.Value = nil,
	allow_left_swap := false,
) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	if len(s.joins) == 0 {
		out_joins^ = nil
		return .Done
	}
	pjoins, jerr := make([]Prepared_Join, len(s.joins), alloc)
	if jerr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	ok := false
	defer if !ok {
		destroy_prepared_joins(h, pjoins)
	}

	tmp_tuple, terr := make([]query.Value, s.table_count, alloc)
	if terr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer delete(tmp_tuple, alloc)

	for j, ji in s.joins {
		if j.table.source == .Unnest ||
		   (j.table.source == .Subquery && j.table.is_lateral) ||
		   (j.table.source == .Embed && j.table.is_lateral) {
			pjoins[ji] = {is_correlated = true}
			continue
		}
		right_idx := ji + 1
		rows := make([dynamic]query.Value, 0, 32, alloc)
		cend := collect_table_rows(run, j.table, ctes, &rows)
		if cend != .Done {
			for r in rows { query.release(h, r) }
			delete(rows)
			return cend
		}
		need_matched := j.kind == .Right || j.kind == .Full
		matched_bits: []bool
		if need_matched && len(rows) > 0 {
			mb, merr := make([]bool, len(rows), alloc)
			if merr != nil {
				for r in rows { query.release(h, r) }
				delete(rows)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			matched_bits = mb
		}

		// Reuse frozen shared read-only Hash_Index if available for this join slot.
		if shared != nil && s == run.prog.stmt && ji < len(shared.slots) && shared.slots[ji].ready {
			pjoins[ji] = {
				has_index     = true,
				shared_index  = &shared.slots[ji].index,
				rows          = rows,
				right_matched = matched_bits,
			}
			continue
		}

		if len(j.equi_keys) == 0 || j.kind == .Cross {
			pjoins[ji] = {has_index = false, rows = rows, right_matched = matched_bits}
			continue
		}

		// Build worker-local `query.Hash_Index` with 0-based row ordinals.
		// Swap build side onto materialized `left_slice` when strictly smaller and profitable.
		swap_left := ji == 0 && allow_left_swap && shared == nil &&
			(j.kind == .Inner || j.kind == .Left || j.kind == .Right) &&
			u64(len(left_slice)) * 2 < u64(len(rows)) && len(rows) > 64 &&
			u64(len(left_slice)) <= u64(max(u32)) && u64(len(rows)) <= u64(max(u32))
		left_matched: []bool
		left_pre_ok: []bool
		if swap_left {
			if j.kind == .Left && len(left_slice) > 0 {
				lm, lerr := make([]bool, len(left_slice), alloc)
				if lerr != nil {
					for r in rows { query.release(h, r) }
					delete(rows)
					delete(matched_bits, alloc)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
				left_matched = lm
			}
			if s.pre_where != nil && len(left_slice) > 0 {
				lp, lperr := make([]bool, len(left_slice), alloc)
				if lperr != nil {
					for r in rows { query.release(h, r) }
					delete(rows)
					delete(matched_bits, alloc)
					delete(left_matched, alloc)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
				left_pre_ok = lp
			}
		}

		build_rows := left_slice if swap_left else rows[:]
		key_slot := 0 if swap_left else right_idx
		use_right := !swap_left
		query.hash_index_init(&pjoins[ji].index, h)
		pjoins[ji].has_index = true
		pjoins[ji].swapped_left = swap_left
		pjoins[ji].rows = rows
		pjoins[ji].right_matched = matched_bits
		pjoins[ji].left_matched = left_matched
		pjoins[ji].left_pre_ok = left_pre_ok
		run.ec.rows = tmp_tuple
		run.ec.agg_vals = nil
		run.ec.select_vals = nil
		for row, idx in build_rows {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			tmp_tuple[key_slot] = row
			if swap_left && s.pre_where != nil {
				tb, pok := eval_predicate(&run.ec, s.pre_where)
				if !pok {
					return run.ec.end
				}
				if tb != .True {
					continue
				}
				left_pre_ok[idx] = true
			}
			k, kvalid, kok := eval_join_key(&run.ec, j.equi_keys, use_right = use_right)
			if !kok {
				return run.ec.end
			}
			if kvalid {
				ist := query.hash_index_add_ordinal(&pjoins[ji].index, k, query.ABSENT, u32(idx))
				query.release(h, k)
				if ist != .Ok {
					return map_heap_end(h)
				}
			}
		}
		if query.hash_index_seal(&pjoins[ji].index) != .Ok {
			return map_heap_end(h)
		}
	}
	out_joins^ = pjoins
	ok = true
	return .Done
}

@(private)
exec_swapped_join_stmt :: proc(
	sub: ^Run,
	s: ^Select_Stmt,
	ctes: []Cte_Table,
	pjoins: []Prepared_Join,
	left_slice: []query.Value,
	need_buf: bool,
	emit: Emit_Proc,
	data: rawptr,
) -> Run_End {
	h := sub.h
	j := &s.joins[0]
	pj := &pjoins[0]
	if len(left_slice) == 0 && j.kind != .Right {
		return .Done
	}
	tuple := sub.row_scratch[:s.table_count]

	if len(pj.index.groups) > 0 {
		for rrow, ri in pj.rows {
			if !tick_step(&sub.ec) {
				return sub.ec.end
			}
			tuple[0] = query.NULL
			tuple[1] = rrow
			sub.ec.rows = tuple[:2]
			sub.ec.agg_vals = nil
			sub.ec.select_vals = nil
			rkey, valid, ok := eval_join_key(&sub.ec, j.equi_keys, use_right = true)
			if !ok {
				return sub.ec.end
			}
			if !valid {
				continue
			}
			cand_ords, mst := query.hash_index_lookup_indices(&pj.index, h, rkey)
			query.release(h, rkey)
			if mst != .Ok {
				return map_heap_end(h)
			}
			for ci in 0 ..< len(cand_ords) {
				if !tick_step(&sub.ec) {
					return sub.ec.end
				}
				li := int(cand_ords[ci])
				tuple[0] = left_slice[li]
				tuple[1] = rrow
				if j.residual != nil {
					sub.ec.rows = tuple[:2]
					tb, rok := eval_predicate(&sub.ec, j.residual)
					if !rok {
						return sub.ec.end
					}
					if tb != .True {
						continue
					}
				}
				if len(pj.left_matched) > li {
					pj.left_matched[li] = true
				}
				if len(pj.right_matched) > ri {
					pj.right_matched[ri] = true
				}
				if end := expand_joins(sub, s, ctes, pjoins, 1, tuple, need_buf, emit, data); end != .Done {
					return end
				}
			}
		}
	}

	if j.kind == .Left {
		for lrow, li in left_slice {
			if !tick_step(&sub.ec) {
				return sub.ec.end
			}
			if s.pre_where != nil && (li >= len(pj.left_pre_ok) || !pj.left_pre_ok[li]) {
				continue
			}
			if li < len(pj.left_matched) && pj.left_matched[li] {
				continue
			}
			tuple[0] = lrow
			tuple[1] = query.NULL
			if end := expand_joins(sub, s, ctes, pjoins, 1, tuple, need_buf, emit, data); end != .Done {
				return end
			}
		}
	}
	return .Done
}

@(private)
destroy_prepared_joins :: proc(h: ^query.Heap, pjoins: []Prepared_Join) {
	if len(pjoins) == 0 {
		return
	}
	alloc := query.heap_allocator(h)
	for &pj in pjoins {
		if pj.has_index && pj.shared_index == nil {
			query.hash_index_destroy(&pj.index)
		}
		for r in pj.rows {
			query.release(h, r)
		}
		delete(pj.rows)
		delete(pj.right_matched, alloc)
		delete(pj.left_matched, alloc)
		delete(pj.left_pre_ok, alloc)
	}
	delete(pjoins, alloc)
}

@(private = "file", cold)
join_expansion_exceeded :: #force_no_inline proc(run: ^Run) -> bool {
	eval_ctx_destroy_err(&run.ec)
	run.ec.end = .Exceeded
	run.ec.err_msg = "join expansion exceeded limit"
	run.err_msg = "join expansion exceeded limit"
	return false
}

@(private = "file")
tick_join_expansion :: #force_inline proc(run: ^Run) -> bool {
	if run.opts.budget.expansion == 0 {
		return true
	}
	run.ec.join_expanded += 1
	if run.ec.join_expanded > run.opts.budget.expansion {
		return join_expansion_exceeded(run)
	}
	return true
}

@(private)
expand_joins :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	ctes: []Cte_Table,
	pjoins: []Prepared_Join,
	ji: int,
	tuple: []query.Value,
	need_buf: bool,
	emit: Emit_Proc,
	data: rawptr,
) -> Run_End {
	if ji > 0 && !tick_join_expansion(run) {
		return .Exceeded
	}
	if ji >= len(s.joins) {
		return process_joined_tuple(run, s, tuple, need_buf, emit, data)
	}
	if !tick_step(&run.ec) {
		run.err_msg = ""
		return run.ec.end
	}
	h := run.h
	alloc := query.heap_allocator(h)
	j := &s.joins[ji]
	pj := &pjoins[ji]
	right_idx := ji + 1

	// Correlated per-tuple UNNEST / LATERAL subquery / LATERAL embed expansion.
	if pj.is_correlated {
		corr_rows := make([dynamic]query.Value, 0, 8, alloc)
		defer {
			for cr in corr_rows { query.release(h, cr) }
			delete(corr_rows)
		}
		if j.table.source == .Unnest {
			run.ec.rows = tuple[:right_idx]
			run.ec.agg_vals = nil
			run.ec.select_vals = nil
			if uend := eval_unnest_rows(&run.ec, j.table, &corr_rows); uend != .Done {
				return uend
			}
		} else if j.table.source == .Subquery {
			// Preserve ancestor outer rows + preceding local tuple slots for nested LATERAL.
			sub_outer := tuple[:right_idx]
			outer_heap: []query.Value
			if len(run.ec.outer_rows) > 0 {
				oh, oerr := make([]query.Value, len(run.ec.outer_rows) + right_idx, alloc)
				if oerr != nil {
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
				copy(oh[:len(run.ec.outer_rows)], run.ec.outer_rows)
				copy(oh[len(run.ec.outer_rows):], tuple[:right_idx])
				outer_heap = oh
				sub_outer = oh
			}
			defer if outer_heap != nil {
				delete(outer_heap, alloc)
			}
			rcap := Row_Capture{h = h, dst = &corr_rows, col_aliases = j.table.col_aliases}
			cend := exec_materialized_stmt(run, j.table.subquery, ctes, sub_outer, row_capture_emit, &rcap)
			if h.tainted || rcap.tainted {
				return .Tainted
			}
			if rcap.oom {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			if cend != .Done && cend != .Stopped {
				return cend
			}
		} else if j.table.source == .Embed {
			if j.table.embed_src_table >= 0 && j.table.embed_src_table < right_idx {
				if eend := run_table_embed_on_value(run, j.table, tuple[j.table.embed_src_table], &corr_rows); eend != .Done {
					return eend
				}
			} else {
				if cend := collect_table_rows(run, j.table, ctes, &corr_rows); cend != .Done {
					return cend
				}
			}
		}

		matched_any := false
		if j.kind == .Semi || j.kind == .Anti {
			for cand in corr_rows {
				if !tick_step(&run.ec) {
					return run.ec.end
				}
				tuple[right_idx] = cand
				if j.on != nil {
					run.ec.rows = tuple[:right_idx + 1]
					tb, ok := eval_predicate(&run.ec, j.on)
					if !ok { return run.ec.end }
					if tb != .True { continue }
				}
				matched_any = true
				break
			}
			tuple[right_idx] = query.NULL
			keep := matched_any if j.kind == .Semi else !matched_any
			if keep {
				return expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data)
			}
			return .Done
		}

		for cand in corr_rows {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			tuple[right_idx] = cand
			if j.on != nil {
				run.ec.rows = tuple[:right_idx + 1]
				tb, ok := eval_predicate(&run.ec, j.on)
				if !ok { return run.ec.end }
				if tb != .True { continue }
			}
			matched_any = true
			if end := expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data); end != .Done {
				return end
			}
		}
		if !matched_any && j.kind == .Left {
			tuple[right_idx] = query.NULL
			return expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data)
		}
		return .Done
	}

	// Indexed or full-scan right candidates (all addressed by 0-based ordinal into `pj.rows`).
	use_ords := false
	cand_ords: []u32
	if pj.has_index {
		use_ords = true
		run.ec.rows = tuple[:right_idx]
		run.ec.agg_vals = nil
		run.ec.select_vals = nil
		lkey, valid, ok := eval_join_key(&run.ec, j.equi_keys, use_right = false)
		if !ok {
			return run.ec.end
		}
		if valid {
			idx_ptr := pj.shared_index if pj.shared_index != nil else &pj.index
			ords, mst := query.hash_index_lookup_indices(idx_ptr, h, lkey)
			query.release(h, lkey)
			if mst != .Ok {
				return map_heap_end(h)
			}
			cand_ords = ords
		}
	}

	pred := j.residual if pj.has_index else j.on
	cand_count := len(cand_ords) if use_ords else len(pj.rows)
	matched_any := false

	switch j.kind {
	case .Cross, .Inner, .Left, .Right, .Full:
		for ci in 0 ..< cand_count {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			ri := int(cand_ords[ci]) if use_ords else ci
			tuple[right_idx] = pj.rows[ri]
			if pred != nil {
				run.ec.rows = tuple[:right_idx + 1]
				tb, ok := eval_predicate(&run.ec, pred)
				if !ok {
					return run.ec.end
				}
				if tb != .True {
					continue
				}
			}
			matched_any = true
			if len(pj.right_matched) > ri {
				pj.right_matched[ri] = true
			}
			if end := expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data); end != .Done {
				return end
			}
		}
		if !matched_any && (j.kind == .Left || j.kind == .Full) {
			tuple[right_idx] = query.NULL
			return expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data)
		}
		return .Done

	case .Semi, .Anti:
		for ci in 0 ..< cand_count {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			ri := int(cand_ords[ci]) if use_ords else ci
			tuple[right_idx] = pj.rows[ri]
			if pred != nil {
				run.ec.rows = tuple[:right_idx + 1]
				tb, ok := eval_predicate(&run.ec, pred)
				if !ok {
					return run.ec.end
				}
				if tb != .True {
					continue
				}
			}
			matched_any = true
			break
		}
		tuple[right_idx] = query.NULL
		keep := matched_any if j.kind == .Semi else !matched_any
		if keep {
			return expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data)
		}
		return .Done
	}
	return .Done
}
