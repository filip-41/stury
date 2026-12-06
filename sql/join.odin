package sql

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/query"

// Relational hash joins, frozen shared read-only `Shared_Join_Cache`,
// ISO SQL `UNNEST`, and correlated `LATERAL` subqueries / table-valued embeds.

// Frozen, immutable, read-only join-index cache built once over shared `--with` aux sources
// and probed concurrently by worker threads via `query.hash_index_lookup_indices` with zero locks.
Shared_Join_Slot :: struct {
	ready: bool,
	index: query.Hash_Index,
}

Shared_Join_Cache :: struct {
	h:         query.Heap,
	slots:     []Shared_Join_Slot,
	allocator: runtime.Allocator,
}

// Callback that materializes `Aux_Table` values directly onto `h` so every value touched
// during `shared_join_cache_build` belongs to `c.h` (zero cross-heap refcounting).
Aux_Load_Proc :: #type proc(ctx: rawptr, h: ^query.Heap, allocator: runtime.Allocator) -> (aux: []Aux_Table, ok: bool)

@(private = "file")
expr_uses_param_or_embed :: proc(e: ^Expr, depth, max_depth: int) -> bool {
	if e == nil || depth > max_depth {
		return true
	}
	switch e.kind {
	case .Param, .Embed, .Array_Embed, .Exists_Embed:
		return true
	case .Literal, .Path:
		return false
	case .Unary, .Is_Null, .Is_Bool, .Cast:
		return expr_uses_param_or_embed(e.a, depth + 1, max_depth)
	case .Binary, .Like:
		return expr_uses_param_or_embed(e.a, depth + 1, max_depth) ||
			expr_uses_param_or_embed(e.b, depth + 1, max_depth)
	case .Between:
		return expr_uses_param_or_embed(e.a, depth + 1, max_depth) ||
			expr_uses_param_or_embed(e.b, depth + 1, max_depth) ||
			expr_uses_param_or_embed(e.c, depth + 1, max_depth)
	case .In_List:
		if expr_uses_param_or_embed(e.a, depth + 1, max_depth) { return true }
		for item in e.list {
			if expr_uses_param_or_embed(item, depth + 1, max_depth) { return true }
		}
		return false
	case .Case:
		if expr_uses_param_or_embed(e.a, depth + 1, max_depth) ||
		   expr_uses_param_or_embed(e.b, depth + 1, max_depth) {
			return true
		}
		for w in e.whens {
			if expr_uses_param_or_embed(w.cond, depth + 1, max_depth) ||
			   expr_uses_param_or_embed(w.then, depth + 1, max_depth) {
				return true
			}
		}
		return false
	case .Call:
		for arg in e.list {
			if expr_uses_param_or_embed(arg, depth + 1, max_depth) { return true }
		}
		return false
	}
	return false
}

@(private = "file")
join_is_shareable :: proc(j: Join_Clause) -> bool {
	if j.table.source != .Aux || len(j.equi_keys) == 0 || j.kind == .Cross || j.kind == .Right || j.kind == .Full {
		return false
	}
	for ek in j.equi_keys {
		if expr_uses_param_or_embed(ek.right_expr, 0, DEFAULT_MAX_DEPTH) {
			return false
		}
	}
	return true
}

// Builds a frozen shared `Shared_Join_Cache` for all static `.Aux` equi-joins in `prog`.
// Returns `(nil, .Done)` when `prog` has no shareable aux equi-joins.
shared_join_cache_build :: proc(
	prog: ^Program,
	load_aux: Aux_Load_Proc,
	load_ctx: rawptr,
	budget := tape.Budget{},
	allocator := context.allocator,
) -> (cache: ^Shared_Join_Cache, end: Run_End) {
	if prog == nil || prog.stmt == nil || load_aux == nil || len(prog.stmt.joins) == 0 {
		return nil, .Done
	}
	if prog.exec_mode != .Row_Stream_With_Aux && !is_parallel_algebraic_group(prog) && !is_parallel_stream_limit(prog) {
		return nil, .Done
	}
	s := prog.stmt
	has_any := false
	for j in s.joins {
		if join_is_shareable(j) {
			has_any = true
			break
		}
	}
	if !has_any {
		return nil, .Done
	}
	c, aerr := new(Shared_Join_Cache, allocator)
	if aerr != nil {
		return nil, .Exceeded
	}
	c.allocator = allocator
	query.heap_init(&c.h, allocator, budget.memory, depth = int(budget.depth))
	ok := false
	defer if !ok {
		shared_join_cache_destroy(c)
	}
	slots, serr := make([]Shared_Join_Slot, len(s.joins), allocator)
	if serr != nil {
		return nil, .Exceeded
	}
	c.slots = slots

	h_alloc := query.heap_allocator(&c.h)
	aux, loaded := load_aux(load_ctx, &c.h, h_alloc)
	defer {
		for a in aux {
			query.release(&c.h, a.value)
		}
		delete(aux, h_alloc)
	}
	if !loaded {
		return nil, map_heap_end(&c.h)
	}

	tmp_run := Run{prog = prog, h = &c.h, aux = aux}
	eval_ctx_init(&tmp_run.ec, prog, &c.h, {budget = budget}, aux)
	defer eval_ctx_destroy_err(&tmp_run.ec)

	tmp_tuple, terr := make([]query.Value, s.table_count, h_alloc)
	if terr != nil {
		return nil, .Exceeded
	}
	defer delete(tmp_tuple, h_alloc)

	for j, ji in s.joins {
		if !join_is_shareable(j) {
			continue
		}
		right_idx := ji + 1
		rows := make([dynamic]query.Value, 0, 32, h_alloc)
		cend := collect_table_rows(&tmp_run, j.table, nil, &rows)
		if cend != .Done {
			for r in rows { query.release(&c.h, r) }
			delete(rows)
			return nil, cend
		}
		query.hash_index_init(&c.slots[ji].index, &c.h)
		c.slots[ji].ready = true
		tmp_run.ec.rows = tmp_tuple
		for r, ri in rows {
			if !tick_step(&tmp_run.ec) {
				for rr in rows { query.release(&c.h, rr) }
				delete(rows)
				return nil, tmp_run.ec.end
			}
			tmp_tuple[right_idx] = r
			k, kvalid, kok := eval_join_key(&tmp_run.ec, j.equi_keys, use_right = true)
			if !kok {
				for rr in rows { query.release(&c.h, rr) }
				delete(rows)
				return nil, tmp_run.ec.end
			}
			if kvalid {
				ist := query.hash_index_add_ordinal(&c.slots[ji].index, k, query.ABSENT, u32(ri))
				query.release(&c.h, k)
				if ist != .Ok {
					for rr in rows { query.release(&c.h, rr) }
					delete(rows)
					return nil, map_heap_end(&c.h)
				}
			}
		}
		for r in rows { query.release(&c.h, r) }
		delete(rows)
		if query.hash_index_freeze(&c.slots[ji].index, drop_packed_rows = true) != .Ok {
			return nil, map_heap_end(&c.h)
		}
	}
	ok = true
	return c, .Done
}

shared_join_cache_destroy :: proc(cache: ^Shared_Join_Cache) {
	if cache == nil {
		return
	}
	alloc := cache.allocator
	for &sl in cache.slots {
		if sl.ready {
			query.hash_index_destroy(&sl.index)
		}
	}
	delete(cache.slots, alloc)
	query.heap_destroy(&cache.h)
	free(cache, alloc)
}

@(private)
Prepared_Join :: struct {
	has_index:     bool,
	shared_index:  ^query.Hash_Index, // borrowed frozen shared index (nil if local `index` used)
	index:         query.Hash_Index,
	rows:          [dynamic]query.Value, // worker-local right rows (for shared index ordinals, RIGHT/FULL tracking, or non-equi fallback)
	right_matched: []bool,               // matched bitset for RIGHT / FULL OUTER joins
	is_correlated: bool,                 // true for UNNEST / LATERAL subquery / LATERAL embed (evaluated per left tuple)
}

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
		expr := keys[0].right_expr if use_right else keys[0].left_expr
		v, vok := eval_expr(ec, expr)
		if !vok {
			return query.ABSENT, false, false
		}
		// SQL NULL and IEEE NaN never match in `JOIN ON`!
		if is_sql_null(v) || (query.type_of(v) == .Number && query.is_nan_value(v)) {
			query.release(h, v)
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

		// Reuse frozen shared read-only Hash_Index if available for this join slot!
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

		// Build worker-local `query.Hash_Index` with 0-based row ordinals!
		query.hash_index_init(&pjoins[ji].index, h)
		pjoins[ji].has_index = true
		pjoins[ji].rows = rows
		pjoins[ji].right_matched = matched_bits
		run.ec.rows = tmp_tuple
		run.ec.agg_vals = nil
		run.ec.select_vals = nil
		for r, ri in pjoins[ji].rows {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			tmp_tuple[right_idx] = r
			k, kvalid, kok := eval_join_key(&run.ec, j.equi_keys, use_right = true)
			if !kok {
				return run.ec.end
			}
			if kvalid {
				ist := query.hash_index_add_ordinal(&pjoins[ji].index, k, query.ABSENT, u32(ri))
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
	}
	delete(pjoins, alloc)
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

	// Correlated per-tuple UNNEST / LATERAL subquery / LATERAL embed expansion!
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
