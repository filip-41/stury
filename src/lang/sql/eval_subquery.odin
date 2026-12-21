package sql

import "stury:lib/core/tape"
import "stury:lib/query"

// Scalar/IN/EXISTS (including correlated) subquery evaluation and `WITH RECURSIVE` CTE materialization.

// Caps `WITH RECURSIVE` fixed-point iterations alongside the step and memory budgets to stop runaway recursion.
@(private)
MAX_RECURSIVE_CTE_DEPTH :: 1024

@(private)
propagate_subquery_end :: proc "contextless" (ec: ^Eval_Ctx, run: ^Run, cend: query.Run_End) -> (query.Value, bool) {
	if ec.end == .Done {
		ec.end = cend
		if run.err_msg != "" && ec.err_msg == "" {
			ec.err_msg = run.err_msg
		}
	}
	return query.ABSENT, false
}

@(private)
extract_single_col :: proc(h: ^query.Heap, row: query.Value, is_in: bool) -> (val: query.Value, ok: bool, err_msg: string, heap_err: bool) {
	if query.type_of(row) != .Object {
		return query.retain(row), true, "", false
	}
	n := query.length_of(h, row)
	if h.tainted {
		return query.ABSENT, false, "", true
	}
	if n != 1 {
		msg := "IN subquery must return a single column" if is_in else "scalar subquery must return a single column"
		return query.ABSENT, false, msg, false
	}
	cur, cst := query.cursor_open(h, row)
	if h.tainted || cst != .Ok {
		query.cursor_close(&cur)
		return query.ABSENT, false, "", true
	}
	defer query.cursor_close(&cur)
	k, v, more, nst := query.cursor_next(h, &cur)
	query.release(h, k)
	if h.tainted || nst != .Ok {
		query.release(h, v)
		return query.ABSENT, false, "", true
	}
	if !more || v.kind == .Absent {
		query.release(h, v)
		return query.NULL, true, "", false
	}
	return v, true, "", false
}

@(private)
collect_exists_subquery :: proc(run: ^Run, s: ^Select_Stmt, saved_ctes: []Cte_Table, sub_outer: []query.Value) -> (hit: bool, end: query.Run_End) {
	Exists_Sub_Sink :: struct {
		h:   ^query.Heap,
		hit: bool,
	}
	sink := Exists_Sub_Sink{h = run.h}
	cb :: proc(d: rawptr, v: query.Value) -> bool {
		s := (^Exists_Sub_Sink)(d)
		query.release(s.h, v)
		s.hit = true
		return false
	}
	cend := exec_materialized_stmt(run, s, saved_ctes, sub_outer, cb, &sink)
	return sink.hit, cend
}

@(private)
collect_scalar_subquery :: proc(run: ^Run, s: ^Select_Stmt, saved_ctes: []Cte_Table, sub_outer: []query.Value) -> (val: query.Value, too_many: bool, err_msg: string, heap_err: bool, end: query.Run_End) {
	Scalar_Sub_Sink :: struct {
		h:        ^query.Heap,
		val:      query.Value,
		count:    int,
		too_many: bool,
		heap_err: bool,
		err_msg:  string,
	}
	sink := Scalar_Sub_Sink{h = run.h, val = query.NULL}
	cb :: proc(d: rawptr, v: query.Value) -> bool {
		s := (^Scalar_Sub_Sink)(d)
		defer query.release(s.h, v)
		s.count += 1
		if s.count > 1 {
			s.too_many = true
			return false
		}
		cv, cok, emsg, herr := extract_single_col(s.h, v, is_in = false)
		if !cok {
			s.err_msg = emsg
			s.heap_err = herr
			return false
		}
		s.val = cv
		return true
	}
	cend := exec_materialized_stmt(run, s, saved_ctes, sub_outer, cb, &sink)
	if sink.too_many || sink.err_msg != "" || sink.heap_err || (cend != .Done && cend != .Stopped) {
		query.release(run.h, sink.val)
		sink.val = query.ABSENT
	}
	return sink.val, sink.too_many, sink.err_msg, sink.heap_err, cend
}

@(private)
eval_subquery_expr :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	run := ec.run
	if run == nil {
		return ec_fail(ec, .Failed, "subquery evaluation requires relational pipeline context")
	}
	h := ec.h
	alloc := query.heap_allocator(h)

	// Evaluate LHS of `expr [NOT] IN (SELECT ...)` before entering subquery scope.
	lv := query.ABSENT
	lv_null := false
	if e.kind == .In_Subquery {
		v, ok1 := eval_expr(ec, e.a)
		if !ok1 {
			return query.ABSENT, false
		}
		lv = v
		lv_null = is_sql_null(lv)
	}
	defer query.release(h, lv)

	// Build outer correlated row slice `[ec.outer_rows..., ec.rows...]`.
	sub_outer: []query.Value
	outer_heap: []query.Value
	if len(ec.outer_rows) == 0 {
		sub_outer = ec.rows
	} else if len(ec.rows) == 0 {
		sub_outer = ec.outer_rows
	} else {
		oh, oerr := make([]query.Value, len(ec.outer_rows) + len(ec.rows), alloc)
		if oerr != nil {
			return ec_fail(ec, .Exceeded, "memory budget exceeded")
		}
		copy(oh[:len(ec.outer_rows)], ec.outer_rows)
		copy(oh[len(ec.outer_rows):], ec.rows)
		outer_heap = oh
		sub_outer = oh
	}
	defer if outer_heap != nil {
		delete(outer_heap, alloc)
	}

	// Preserve caller's Eval_Ctx bindings across nested `exec_materialized_stmt`.
	saved_rows := ec.rows
	saved_outer := ec.outer_rows
	saved_aggs := ec.agg_vals
	saved_wins := ec.win_vals
	saved_sel := ec.select_vals
	saved_stmt := ec.select_stmt
	saved_ctes := ec.ctes
	saved_tab_doc := ec.tab_doc
	saved_tab_tbl := ec.tab_tbl
	saved_tab_end := ec.tab_end
	saved_tab_n := ec.tab_cache_n
	defer {
		ec.rows = saved_rows
		ec.outer_rows = saved_outer
		ec.agg_vals = saved_aggs
		ec.win_vals = saved_wins
		ec.select_vals = saved_sel
		ec.select_stmt = saved_stmt
		ec.ctes = saved_ctes
		ec.tab_doc = saved_tab_doc
		ec.tab_tbl = saved_tab_tbl
		ec.tab_end = saved_tab_end
		ec.tab_cache_n = saved_tab_n
		ec.run = run
	}
	ec.tab_doc = nil
	ec.tab_cache_n = 0

	if cached_val, handled, cok := eval_subquery_cached_or_decorr(ec, e, saved_ctes, sub_outer, lv, lv_null); handled {
		return cached_val, cok
	}

	#partial switch e.kind {
	case .Exists_Subquery:
		hit, cend := collect_exists_subquery(run, e.subquery, saved_ctes, sub_outer)
		if cend != .Done && cend != .Stopped {
			return propagate_subquery_end(ec, run, cend)
		}
		return query.bool_value(hit), true

	case .Subquery:
		val, too_many, emsg, herr, cend := collect_scalar_subquery(run, e.subquery, saved_ctes, sub_outer)
		if too_many {
			return ec_fail(ec, .Failed, "scalar subquery returned more than one row")
		}
		if emsg != "" {
			return ec_fail(ec, .Failed, emsg)
		}
		if herr {
			return ec_fail_heap(ec)
		}
		if cend != .Done && cend != .Stopped {
			return propagate_subquery_end(ec, run, cend)
		}
		return val, true

	case .In_Subquery:
		In_Sub_Sink :: struct {
			h:           ^query.Heap,
			lv:          query.Value,
			lv_null:     bool,
			saw_any:     bool,
			matched:     bool,
			saw_null:    bool,
			saw_str_num: bool,
			heap_err:    bool,
			err_msg:     string,
		}
		sink := In_Sub_Sink{h = h, lv = lv, lv_null = lv_null}
		cb :: proc(d: rawptr, v: query.Value) -> bool {
			s := (^In_Sub_Sink)(d)
			defer query.release(s.h, v)
			rv, rok, emsg, herr := extract_single_col(s.h, v, is_in = true)
			if !rok {
				s.err_msg = emsg
				s.heap_err = herr
				return false
			}
			defer query.release(s.h, rv)
			s.saw_any = true
			if s.lv_null {
				return false
			}
			if is_sql_null(rv) {
				s.saw_null = true
				return true
			}
			eq, est := sql_equal(s.h, s.lv, rv, &s.saw_str_num)
			if est != .Ok {
				s.heap_err = true
				return false
			}
			if eq {
				s.matched = true
				return false
			}
			return true
		}
		cend := exec_materialized_stmt(run, e.subquery, saved_ctes, sub_outer, cb, &sink)
		if sink.saw_str_num {
			ec.saw_str_num_cmp = true
		}
		if sink.err_msg != "" {
			return ec_fail(ec, .Failed, sink.err_msg)
		}
		if sink.heap_err {
			return ec_fail_heap(ec)
		}
		if cend != .Done && cend != .Stopped {
			return propagate_subquery_end(ec, run, cend)
		}
		if !sink.saw_any {
			return query.bool_value(e.negated), true
		}
		if lv_null {
			return query.NULL, true
		}
		if sink.matched {
			return query.bool_value(!e.negated), true
		}
		if sink.saw_null {
			return query.NULL, true
		}
		return query.bool_value(e.negated), true
	}
	return query.NULL, true
}

// ---- CTE & WITH RECURSIVE execution

@(private = "file")
extract_row_col_names :: proc(h: ^query.Heap, row: query.Value, out: ^[dynamic]string) -> query.Run_End {
	if query.type_of(row) != .Object {
		return .Done
	}
	alloc := query.heap_allocator(h)
	cur, cst := query.cursor_open(h, row)
	if h.tainted || cst != .Ok {
		query.cursor_close(&cur)
		return .Tainted if h.tainted else map_heap_end(h)
	}
	defer query.cursor_close(&cur)
	for {
		k, v, more, nst := query.cursor_next(h, &cur)
		query.release(h, v)
		if h.tainted || nst != .Ok {
			query.release(h, k)
			return .Tainted if h.tainted else map_heap_end(h)
		}
		if !more {
			break
		}
		ks, kerr := clone_str(query.text_of(k), alloc)
		query.release(h, k)
		if kerr != nil {
			return .Exceeded
		}
		if _, aerr := append(out, ks); aerr != nil {
			delete(ks, alloc)
			return .Exceeded
		}
	}
	return .Done
}

@(private)
resolve_set_limit_offset :: proc(run: ^Run, q: ^Select_Stmt) -> (eff_lim, eff_off: i64, ok: bool) {
	eff_lim = q.set_limit
	if q.has_set_limit {
		v, lok := resolve_limit_param_val(&run.ec, q.set_limit_param, q.set_limit, true)
		if !lok {
			run.err_msg = run.ec.err_msg
			return 0, 0, false
		}
		eff_lim = v
	}
	eff_off = q.set_offset
	if q.has_set_offset {
		v, ook := resolve_limit_param_val(&run.ec, q.set_offset_param, q.set_offset, false)
		if !ook {
			run.err_msg = run.ec.err_msg
			return 0, 0, false
		}
		eff_off = v
	}
	return eff_lim, eff_off, true
}

apply_recursive_cte_tail :: proc(run: ^Run, cte: Cte, rows: ^[dynamic]query.Value) -> query.Run_End {
	q := cte.query
	if len(q.set_order_by) == 0 && !q.has_set_limit && !q.has_set_offset {
		return .Done
	}
	h := run.h
	alloc := query.heap_allocator(h)

	eff_lim, eff_off, lok := resolve_set_limit_offset(run, q)
	if !lok {
		return .Failed
	}

	// Build `Output_Row` array with order keys from the materialized CTE rows.
	out_buf, ob_err := make([dynamic]Output_Row, 0, len(rows^), alloc)
	if ob_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for &r in out_buf {
			query.release(h, r.val)
			for k in r.keys { query.release(h, k) }
			delete(r.keys, alloc)
		}
		delete(out_buf)
	}

	// Determine column names for ordinal ORDER BY.
	col_names, cn_err := make([dynamic]string, 0, 8, alloc)
	if cn_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	cols_owned := false
	defer {
		if cols_owned {
			for cn in col_names { delete(cn, alloc) }
		}
		delete(col_names)
	}
	if len(cte.col_aliases) > 0 {
		for ca in cte.col_aliases {
			if _, aerr := append(&col_names, ca); aerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
	} else if len(rows^) > 0 {
		cols_owned = true
		if rend := extract_row_col_names(h, rows[0], &col_names); rend != .Done {
			if rend == .Exceeded { run.err_msg = "memory budget exceeded" }
			return rend
		}
	}

	for row, ri in rows^ {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		keys: []query.Value
		if len(q.set_order_by) > 0 {
			ks, kerr := make([]query.Value, len(q.set_order_by), alloc)
			if kerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			for oi, ki in q.set_order_by {
				v: query.Value = query.NULL
				if oi.ordinal > 0 {
					idx := oi.ordinal - 1
					if idx < len(col_names) && query.type_of(row) == .Object {
						mv, mst := query.member(h, row, col_names[idx])
						if mst != .Ok {
							for j in 0 ..< ki { query.release(h, ks[j]) }
							delete(ks, alloc)
							return map_heap_end(h)
						}
						if mv.kind != .Absent { v = mv }
					}
				} else if oi.expr != nil && len(oi.expr.steps) == 1 {
					if nm, is_nm := oi.expr.steps[0].(tape.Name); is_nm && query.type_of(row) == .Object {
						mv, mst := query.member(h, row, string(nm))
						if mst != .Ok {
							for j in 0 ..< ki { query.release(h, ks[j]) }
							delete(ks, alloc)
							return map_heap_end(h)
						}
						if mv.kind != .Absent { v = mv }
					}
				}
				ks[ki] = v
			}
			keys = ks
		}
		if _, aerr := append(&out_buf, Output_Row{val = query.retain(row), keys = keys, orig_idx = ri}); aerr != nil {
			query.release(h, row)
			for k in keys { query.release(h, k) }
			delete(keys, alloc)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}

	final_rows, fr_err := make([dynamic]query.Value, 0, len(rows^), alloc)
	if fr_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	rcap := Row_Capture{h = h, dst = &final_rows}
	order_stub := Select_Stmt{
		order_by   = q.set_order_by,
		limit      = eff_lim,
		has_limit  = q.has_set_limit,
		offset     = eff_off,
		has_offset = q.has_set_offset,
	}
	sub := Run{
		prog       = run.prog,
		h          = h,
		opts       = run.opts,
		ec         = run.ec,
		eff_limit  = eff_lim,
		eff_offset = eff_off,
	}
	sub.opts.max_outputs = 0
	fend := finalize_output_rows(&sub, &order_stub, &out_buf, row_capture_emit, &rcap)
	run.ec = sub.ec
	run.ec.run = run
	if sub.err_msg != "" { run.err_msg = sub.err_msg }
	if fend != .Done && fend != .Stopped {
		for r in final_rows { query.release(h, r) }
		delete(final_rows)
		return fend
	}
	if rcap.oom {
		for r in final_rows { query.release(h, r) }
		delete(final_rows)
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	for r in rows^ { query.release(h, r) }
	delete(rows^)
	rows^ = final_rows
	return .Done
}

@(private = "file")
check_rec_capture :: proc(run: ^Run, rcap: ^Row_Capture, end: query.Run_End) -> query.Run_End {
	if run.h.tainted || rcap.tainted { return .Tainted }
	if rcap.col_mismatch {
		run.err_msg = "UNION queries must have the same number of columns"
		return .Failed
	}
	if rcap.oom {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	if end != .Done && end != .Stopped { return end }
	return .Done
}

@(private = "file")
append_rec_rows :: proc(
	run: ^Run,
	src: []query.Value,
	use_dedup: bool,
	seen: ^query.Value_Set,
	result_rows: ^[dynamic]query.Value,
	delta_rows: ^[dynamic]query.Value,
) -> query.Run_End {
	h := run.h
	for r in src {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		if use_dedup {
			_, added, st := query.value_set_add(seen, r)
			if st != .Ok { return map_heap_end(h) }
			if !added { continue }
		}
		rv := query.retain(r)
		if _, e1 := append(result_rows, rv); e1 != nil {
			query.release(h, rv)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		wv := query.retain(r)
		if _, e2 := append(delta_rows, wv); e2 != nil {
			query.release(h, wv)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}
	return .Done
}

@(private = "file")
learn_and_validate_rec_cols :: proc(
	run: ^Run,
	rows: []query.Value,
	learned_cols: ^[dynamic]string,
	learned_owned: ^bool,
	eff_cols: ^[]string,
) -> query.Run_End {
	if len(eff_cols^) > 0 || len(rows) == 0 {
		return .Done
	}
	h := run.h
	learned_owned^ = true
	if rend := extract_row_col_names(h, rows[0], learned_cols); rend != .Done {
		if rend == .Exceeded { run.err_msg = "memory budget exceeded" }
		return rend
	}
	eff_cols^ = learned_cols[:]
	if len(eff_cols^) > 0 {
		for r in rows[1:] {
			if query.type_of(r) == .Object {
				rn := query.length_of(h, r)
				if h.tainted { return .Tainted }
				if rn != len(eff_cols^) {
					run.err_msg = "UNION queries must have the same number of columns"
					return .Failed
				}
			} else if len(eff_cols^) != 1 {
				run.err_msg = "UNION queries must have the same number of columns"
				return .Failed
			}
		}
	}
	return .Done
}

@(private)
exec_recursive_cte :: proc(run: ^Run, cte: Cte, ctes: []Cte_Table, self_idx: int) -> query.Run_End {
	run.rec_cte_depth += 1
	defer run.rec_cte_depth -= 1
	h := run.h
	alloc := query.heap_allocator(h)
	q := cte.query

	// Left-associative SQL set-op semantics: `UNION` deduplicates everything up to and including
	// the last `UNION` branch; subsequent `UNION ALL` branches skip deduplication.
	last_union := -1
	for br, bi in q.set_branches {
		if br.op == .Union {
			last_union = bi
		}
	}

	seen: query.Value_Set
	if last_union >= 0 {
		query.value_set_init(&seen, h)
	}
	defer query.value_set_destroy(&seen)

	result_rows, rr_err := make([dynamic]query.Value, 0, 16, alloc)
	working_rows, wr_err := make([dynamic]query.Value, 0, 16, alloc)
	next_rows, nr_err := make([dynamic]query.Value, 0, 16, alloc)
	if rr_err != nil || wr_err != nil || nr_err != nil {
		delete(result_rows)
		delete(working_rows)
		delete(next_rows)
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	ok := false
	defer {
		if !ok {
			ctes[self_idx].rows = {}
		}
		for r in working_rows { query.release(h, r) }
		delete(working_rows)
		for r in next_rows { query.release(h, r) }
		delete(next_rows)
		if !ok {
			for r in result_rows { query.release(h, r) }
			delete(result_rows)
		}
	}

	// Materialize CTEs local to `q` at indices `self_idx + 1 ..` (matching `analyze_cte_list`)
	// so both anchor and recursive branches share aligned `cte_idx` slots.
	exec_ctes := ctes[:self_idx + 1]
	local_owned: []Cte_Table
	ext_ctes: []Cte_Table
	defer {
		if len(local_owned) > 0 {
			for &ct in local_owned {
				for r in ct.rows { query.release(h, r) }
				delete(ct.rows)
			}
			delete(local_owned, alloc)
		}
		delete(ext_ctes, alloc)
	}
	if len(q.ctes) > 0 {
		lo, lo_err := make([]Cte_Table, len(q.ctes), alloc)
		if lo_err != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		local_owned = lo
		ec_buf, ec_err := make([]Cte_Table, self_idx + 1 + len(q.ctes), alloc)
		if ec_err != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		ext_ctes = ec_buf
		copy(ext_ctes[:self_idx + 1], ctes[:self_idx + 1])
		ext_ctes[self_idx].rows = {}
		for lcte, lci in q.ctes {
			local_owned[lci].rows.allocator = alloc
			lself := self_idx + 1 + lci
			if lcte.is_recursive {
				lend := exec_recursive_cte(run, lcte, ext_ctes[:lself + 1], lself)
				if lend != .Done { return lend }
				local_owned[lci].rows = ext_ctes[lself].rows
				continue
			}
			lcap := Row_Capture{h = h, dst = &local_owned[lci].rows, col_aliases = lcte.col_aliases}
			lend := exec_materialized_stmt(run, lcte.query, ext_ctes[:lself], nil, row_capture_emit, &lcap)
			if cend := check_rec_capture(run, &lcap, lend); cend != .Done {
				return cend
			}
			ext_ctes[lself] = local_owned[lci]
		}
		exec_ctes = ext_ctes
	}
	exec_ctes[self_idx].rows = {}

	// Determine effective column names for remapping recursive branches to match the anchor schema.
	eff_cols := cte.col_aliases
	learned_cols, lc_err := make([dynamic]string, 0, 8, alloc)
	if lc_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	learned_owned := false
	defer {
		if learned_owned {
			for cn in learned_cols { delete(cn, alloc) }
		}
		delete(learned_cols)
	}
	if len(eff_cols) == 0 {
		if !items_have_star(q.items) && len(q.items) > 0 {
			for item in q.items {
				if _, aerr := append(&learned_cols, item.alias); aerr != nil {
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			}
			eff_cols = learned_cols[:]
		}
	}

	// Phase 1: execute anchor (base) branch(es) — lead branch + any non-self-referencing set branches.
	anchor_raw, ar_err := make([dynamic]query.Value, 0, 16, alloc)
	if ar_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for r in anchor_raw { query.release(h, r) }
		delete(anchor_raw)
	}

	lead_single := q^
	lead_single.ctes = nil
	lead_single.set_branches = nil
	lead_single.set_order_by = nil
	lead_single.has_set_limit = false
	lead_single.has_set_offset = false

	rcap_anchor := Row_Capture{h = h, dst = &anchor_raw, col_aliases = eff_cols, copy_col_aliases = true, strict_cols = len(eff_cols) > 0}
	aend := exec_materialized_stmt(run, &lead_single, exec_ctes, nil, row_capture_emit, &rcap_anchor)
	if cend := check_rec_capture(run, &rcap_anchor, aend); cend != .Done {
		return cend
	}

	if lend := learn_and_validate_rec_cols(run, anchor_raw[:], &learned_cols, &learned_owned, &eff_cols); lend != .Done {
		return lend
	}

	if ares := append_rec_rows(run, anchor_raw[:], last_union >= 0, &seen, &result_rows, &working_rows); ares != .Done {
		return ares
	}

	for br, bi in q.set_branches {
		if stmt_uses_cte(br.stmt, self_idx, include_branches = true, max_depth = run.ec.max_depth) {
			continue
		}
		for r in anchor_raw { query.release(h, r) }
		clear(&anchor_raw)
		rcap_b := Row_Capture{h = h, dst = &anchor_raw, col_aliases = eff_cols, copy_col_aliases = true, strict_cols = len(eff_cols) > 0}
		bend := exec_materialized_stmt(run, br.stmt, exec_ctes, nil, row_capture_emit, &rcap_b)
		if cend := check_rec_capture(run, &rcap_b, bend); cend != .Done {
			return cend
		}
		if lend := learn_and_validate_rec_cols(run, anchor_raw[:], &learned_cols, &learned_owned, &eff_cols); lend != .Done {
			return lend
		}
		if ares := append_rec_rows(run, anchor_raw[:], bi <= last_union, &seen, &result_rows, &working_rows); ares != .Done {
			return ares
		}
	}

	// Phase 2: iterative fixed-point evaluation of recursive branch(es).
	early_stop := false
	stop_at := 0
	if q.has_set_limit && len(q.set_order_by) == 0 {
		eff_lim, eff_off, lok := resolve_set_limit_offset(run, q)
		if !lok {
			return .Failed
		}
		if eff_lim >= 0 && eff_off >= 0 && eff_off <= i64(max(int)) - eff_lim {
			early_stop = true
			stop_at = int(eff_off + eff_lim)
		}
	}
	max_iters := int(min(u64(run.opts.budget.depth), u64(max(int)))) if run.opts.budget.depth > 0 else MAX_RECURSIVE_CTE_DEPTH
	iter := 0
	for len(working_rows) > 0 && (!early_stop || len(result_rows) < stop_at) {
		iter += 1
		if iter > max_iters {
			run.err_msg = "recursive CTE exceeded maximum recursion depth"
			return .Exceeded
		}
		if !tick_step(&run.ec) {
			return run.ec.end
		}

		new_working, nw_err := make([dynamic]query.Value, 0, len(working_rows), alloc)
		if nw_err != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}

		// Expose ONLY the current delta (`working_rows`) as `exec_ctes[self_idx]`.
		exec_ctes[self_idx].rows = working_rows
		rec_ok := true
		rec_end := query.Run_End.Done
		for br, bi in q.set_branches {
			if !stmt_uses_cte(br.stmt, self_idx, include_branches = true, max_depth = run.ec.max_depth) {
				continue
			}
			for r in next_rows { query.release(h, r) }
			clear(&next_rows)
			rcap_r := Row_Capture{h = h, dst = &next_rows, col_aliases = eff_cols, copy_col_aliases = true, strict_cols = len(eff_cols) > 0}
			rend := exec_materialized_stmt(run, br.stmt, exec_ctes, nil, row_capture_emit, &rcap_r)
			if cend := check_rec_capture(run, &rcap_r, rend); cend != .Done {
				rec_ok = false
				rec_end = cend
				break
			}
			if ares := append_rec_rows(run, next_rows[:], bi <= last_union, &seen, &result_rows, &new_working); ares != .Done {
				rec_ok = false
				rec_end = ares
				break
			}
		}
		exec_ctes[self_idx].rows = {}
		if !rec_ok {
			for wr in new_working { query.release(h, wr) }
			delete(new_working)
			return rec_end
		}

		for r in working_rows { query.release(h, r) }
		delete(working_rows)
		working_rows = new_working
	}

	if tend := apply_recursive_cte_tail(run, cte, &result_rows); tend != .Done {
		return tend
	}

	ok = true
	ctes[self_idx].rows = result_rows
	return .Done
}
