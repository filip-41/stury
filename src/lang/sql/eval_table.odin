package sql

import "base:runtime"
import "core:strings"
import "stury:lib/query"

// Materialized table collection (CTEs, aux tables, subqueries, UNNEST, table embeds)
// and deferred / RIGHT+FULL join statement execution.

@(private)
Cte_Table :: struct {
	rows: [dynamic]query.Value,
}

@(private = "file")
lookup_aux_value :: proc(run: ^Run, name: string) -> (val: query.Value, found: bool, end: query.Run_End) {
	// Exact match first, then case-insensitive fallback on caller-supplied aux tables.
	for a in run.aux {
		if a.name == name {
			return a.value, true, .Done
		}
	}
	for a in run.aux {
		if ascii_eq_fold(a.name, name) {
			return a.value, true, .Done
		}
	}
	// Prefer explicit `--with` / URI aux entries (`pv.is_aux`) over lexical `$var` / arg-2 bindings.
	for pv in run.opts.params {
		if pv.is_aux && ascii_eq_fold(pv.name, name) {
			return pv.value, true, .Done
		}
	}
	for pv in run.opts.params {
		if !pv.is_aux && ascii_eq_fold(pv.name, name) {
			return pv.value, true, .Done
		}
	}
	// Check previously lazily loaded catalog tables.
	if run.lazy_aux != nil {
		for a in run.lazy_aux^ {
			if a.name == name {
				return a.value, true, .Done
			}
		}
	}
	// Lazy store catalog fallback (`stury db query --sql`).
	if sp := run.opts.store_join; sp != nil && sp.load_table != nil {
		lv, lok, st := sp.load_table(sp.ctx, name, .Sql, run.h)
		if st != .Ok {
			return query.ABSENT, false, map_heap_end(run.h)
		}
		if lok {
			alloc := query.heap_allocator(run.h)
			if run.lazy_aux == nil {
				la, aerr := new([dynamic]Aux_Table, alloc)
				if aerr != nil {
					query.release(run.h, lv)
					run.err_msg = "memory budget exceeded"
					return query.ABSENT, false, .Exceeded
				}
				la.allocator = alloc
				run.lazy_aux = la
			}
			cl_name, nerr := strings.clone(name, alloc)
			if nerr != nil {
				query.release(run.h, lv)
				run.err_msg = "memory budget exceeded"
				return query.ABSENT, false, .Exceeded
			}
			if _, perr := append(run.lazy_aux, Aux_Table{name = cl_name, value = lv}); perr != nil {
				delete(cl_name, alloc)
				query.release(run.h, lv)
				run.err_msg = "memory budget exceeded"
				return query.ABSENT, false, .Exceeded
			}
			return lv, true, .Done
		}
	}
	return query.ABSENT, false, .Done
}

@(private = "file")
eval_embed_row_pred :: proc(ec: ^Eval_Ctx, pred: ^Expr, row: query.Value) -> (keep: bool, ok: bool) {
	if pred == nil {
		return true, true
	}
	prev_rows := ec.rows
	prev_aggs := ec.agg_vals
	prev_sel := ec.select_vals
	defer {
		ec.rows = prev_rows
		ec.agg_vals = prev_aggs
		ec.select_vals = prev_sel
	}
	local_row := [1]query.Value{row}
	ec.rows = local_row[:]
	ec.agg_vals = nil
	ec.select_vals = nil
	tb := eval_predicate(ec, pred) or_return
	return tb == .True, true
}

@(private)
Embed_Row_Emit_Ctx :: struct {
	run:      ^Run,
	filter:   ^Expr,
	wrap_col: string,
	dst:      ^[dynamic]query.Value,
	emit:     query.Emit_Proc,
	data:     rawptr,
	end:      query.Run_End,
	oom:      bool,
	tainted:  bool,
}

@(private)
embed_row_emit_cb :: proc(d: rawptr, v: query.Value) -> bool {
	c := (^Embed_Row_Emit_Ctx)(d)
	h := c.run.h
	row := v
	if c.wrap_col != "" {
		wobj, wst := wrap_single_col_object(h, c.wrap_col, v)
		if wst != .Ok {
			if h.tainted { c.tainted = true } else { c.oom = true }
			return false
		}
		row = wobj
	}
	if c.filter != nil {
		keep, ok := eval_embed_row_pred(&c.run.ec, c.filter, row)
		if !ok {
			query.release(h, row)
			c.end = c.run.ec.end
			return false
		}
		if !keep {
			query.release(h, row)
			return true
		}
	}
	if c.dst != nil {
		if _, aerr := append(c.dst, row); aerr != nil {
			query.release(h, row)
			c.oom = true
			return false
		}
		return true
	}
	end := run_row(c.run, row, c.emit, c.data)
	query.release(h, row)
	if end != .Done {
		c.end = end
		return false
	}
	return true
}

@(private)
embed_run_finish :: proc(run: ^Run, ectx: ^Embed_Row_Emit_Ctx, eend: query.Run_End) -> query.Run_End {
	if run.h.tainted || ectx.tainted { return .Tainted }
	if ectx.oom { run.err_msg = "memory budget exceeded"; return .Exceeded }
	if ectx.end != .Done { return ectx.end }
	if eend != .Done && eend != .Stopped { return eend }
	return .Done
}

@(private)
append_array_elems :: proc(run: ^Run, target: query.Value, out: ^[dynamic]query.Value) -> query.Run_End {
	h := run.h
	cur, cst := query.cursor_open(h, target)
	if h.tainted || cst != .Ok {
		query.cursor_close(&cur)
		return .Tainted if h.tainted else map_heap_end(h)
	}
	defer query.cursor_close(&cur)
	for {
		if !tick_step(&run.ec) {
			return run.ec.end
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
		if _, aerr := append(out, elem); aerr != nil {
			query.release(h, elem)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}
	return .Done
}

@(private)
run_table_embed_on_value :: proc(
	run: ^Run,
	tbl: Table_Ref,
	base: query.Value,
	out: ^[dynamic]query.Value,
	filter: ^Expr = nil,
	emit: query.Emit_Proc = nil,
	data: rawptr = nil,
) -> query.Run_End {
	h := run.h
	src_in := query.retain(base)
	if tbl.embed_src != nil && len(tbl.embed_src.path) > 0 {
		next, ok_p, _, ok_e := eval_path_on_row(&run.ec, base, tbl.embed_src.path)
		query.release(h, src_in)
		if !ok_e { return run.ec.end }
		if !ok_p || is_sql_null(next) { query.release(h, next); return .Done }
		src_in = next
	}
	defer query.release(h, src_in)
	ectx := Embed_Row_Emit_Ctx{
		run      = run,
		filter   = filter,
		wrap_col = tbl.col_aliases[0] if len(tbl.col_aliases) == 1 else "",
		dst      = out,
		emit     = emit,
		data     = data,
		end      = .Done,
	}
	stream_embed_raw_cb :: proc(d: rawptr, v: query.Value) -> bool {
		c := (^Embed_Row_Emit_Ctx)(d)
		end := run_row(c.run, v, c.emit, c.data)
		query.release(c.run.h, v)
		if end != .Done {
			c.end = end
			return false
		}
		return true
	}
	cb := stream_embed_raw_cb if (out == nil && filter == nil && len(tbl.col_aliases) != 1) else embed_row_emit_cb
	eend := run_embed_program(&run.ec, tbl.embed_idx, src_in, max_outputs = 0, emit = cb, emit_data = &ectx)
	return embed_run_finish(run, &ectx, eend)
}

@(private)
collect_table_rows :: proc(
	run: ^Run,
	tbl: Table_Ref,
	ctes: []Cte_Table,
	out: ^[dynamic]query.Value,
	depth := 0,
	filter: ^Expr = nil,
) -> query.Run_End {
	if depth > run.ec.max_depth {
		run.err_msg = "maximum nesting depth exceeded"
		return .Failed
	}
	h := run.h
	switch tbl.source {
	case .Cte:
		if tbl.cte_idx >= 0 && tbl.cte_idx < len(ctes) {
			for r in ctes[tbl.cte_idx].rows {
				if !tick_step(&run.ec) {
					return run.ec.end
				}
				rv := query.retain(r)
				if _, aerr := append(out, rv); aerr != nil {
					query.release(h, rv)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			}
		}
		return .Done

	case .Main:
		for mr in run.main_rows {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			target := query.retain(mr)
			if len(tbl.path) > 0 {
				next, ok_p, _, ok_e := eval_path_on_row(&run.ec, mr, tbl.path)
				query.release(h, target)
				if !ok_e {
					return run.ec.end
				}
				if !ok_p || is_sql_null(next) {
					query.release(h, next)
					continue
				}
				target = next
			}
			unwrap_arr := (!run.main_is_framed || len(tbl.path) > 0) && query.type_of(target) == .Array
			if unwrap_arr {
				aend := append_array_elems(run, target, out)
				query.release(h, target)
				if aend != .Done {
					return aend
				}
			} else if target.kind != .Absent {
				if _, aerr := append(out, target); aerr != nil {
					query.release(h, target)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			} else {
				query.release(h, target)
			}
		}
		return .Done

	case .Subquery:
		rcap := Row_Capture{h = h, dst = out, col_aliases = tbl.col_aliases}
		sub_outer := run.ec.outer_rows if tbl.is_lateral else nil
		cend := exec_materialized_stmt(run, tbl.subquery, ctes, sub_outer, row_capture_emit, &rcap)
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
		return .Done

	case .Unnest:
		// Standalone `FROM UNNEST(...)` inside a LATERAL subquery evaluates against `outer_rows`;
		// inside a top-level CTE/subquery, evaluates against buffered `main_rows` using a local 1-slot slice
		// so outer `run.row_scratch` is never clobbered.
		prev_rows := run.ec.rows
		prev_aggs := run.ec.agg_vals
		prev_sel := run.ec.select_vals
		run.ec.agg_vals = nil
		run.ec.select_vals = nil
		defer {
			run.ec.rows = prev_rows
			run.ec.agg_vals = prev_aggs
			run.ec.select_vals = prev_sel
		}
		if len(run.ec.outer_rows) > 0 {
			run.ec.rows = nil
			return eval_unnest_rows(&run.ec, tbl, out)
		}
		for mr in run.main_rows {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			if !run.main_is_framed && query.type_of(mr) == .Array && expr_refs_local_path(tbl.unnest_expr, run.ec.max_depth) {
				cur, cst := query.cursor_open(h, mr)
				if h.tainted || cst != .Ok {
					query.cursor_close(&cur)
					return .Tainted if h.tainted else map_heap_end(h)
				}
				for {
					if !tick_step(&run.ec) {
						query.cursor_close(&cur)
						return run.ec.end
					}
					k, elem, more, nst := query.cursor_next(h, &cur)
					query.release(h, k)
					if h.tainted || nst != .Ok {
						query.release(h, elem)
						query.cursor_close(&cur)
						return .Tainted if h.tainted else map_heap_end(h)
					}
					if !more {
						break
					}
					local_row := [1]query.Value{elem}
					run.ec.rows = local_row[:]
					uend := eval_unnest_rows(&run.ec, tbl, out)
					query.release(h, elem)
					if uend != .Done {
						query.cursor_close(&cur)
						return uend
					}
				}
				query.cursor_close(&cur)
			} else {
				local_row := [1]query.Value{mr}
				run.ec.rows = local_row[:]
				if uend := eval_unnest_rows(&run.ec, tbl, out); uend != .Done {
					return uend
				}
			}
		}
		return .Done

	case .Embed:
		if tbl.embed_src == nil || tbl.embed_src.source == .Main {
			for mr in run.main_rows {
				if !tick_step(&run.ec) {
					return run.ec.end
				}
				if rend := run_table_embed_on_value(run, tbl, mr, out, filter); rend != .Done {
					return rend
				}
			}
			return .Done
		}
		if tbl.embed_src.source == .Aux {
			av, found, lend := lookup_aux_value(run, tbl.embed_src.name)
			if lend != .Done { return lend }
			if !found {
				if tbl.embed_src.is_uri {
					run.err_msg = "unbound external source URI in FROM/JOIN"
					return .Failed
				}
				run.err_msg = "unknown table in FROM/JOIN"
				return .Failed
			}
			return run_table_embed_on_value(run, tbl, av, out, filter)
		}
		if tbl.embed_src.source == .Cte && tbl.embed_src.cte_idx >= 0 && tbl.embed_src.cte_idx < len(ctes) {
			arr, ast := query.make_array(h, len(ctes[tbl.embed_src.cte_idx].rows))
			if ast != .Ok { return map_heap_end(h) }
			for cr in ctes[tbl.embed_src.cte_idx].rows {
				if !tick_step(&run.ec) {
					query.release(h, arr)
					return run.ec.end
				}
				if query.append_owned(h, &arr, query.retain(cr)) != .Ok {
					query.release(h, arr)
					return map_heap_end(h)
				}
			}
			defer query.release(h, arr)
			return run_table_embed_on_value(run, tbl, arr, out, filter)
		}
		return .Done

	case .Pivot:
		if tbl.pivot != nil {
			return eval_pivot_table(run, tbl.pivot, ctes, out, depth + 1)
		}
		return .Done

	case .Unpivot:
		if tbl.unpivot != nil {
			return eval_unpivot_table(run, tbl.unpivot, ctes, out, depth + 1)
		}
		return .Done

	case .Describe:
		if tbl.meta_src != nil {
			return eval_meta_table(run, tbl.meta_src, is_summarize = false, ctes = ctes, out = out, depth = depth + 1)
		}
		return .Done

	case .Summarize:
		if tbl.meta_src != nil {
			return eval_meta_table(run, tbl.meta_src, is_summarize = true, ctes = ctes, out = out, depth = depth + 1)
		}
		return .Done

	case .Aux:
		val, found, lend := lookup_aux_value(run, tbl.name)
		if lend != .Done { return lend }
		if !found {
			if tbl.is_uri {
				run.err_msg = "unbound external source URI in FROM/JOIN"
				return .Failed
			}
			run.err_msg = "unknown table in FROM/JOIN"
			return .Failed
		}
		if is_sql_null(val) {
			return .Done
		}
		target := query.retain(val)
		if len(tbl.path) > 0 {
			next, ok_p, _, ok_e := eval_path_on_row(&run.ec, val, tbl.path)
			query.release(h, target)
			if !ok_e {
				return run.ec.end
			}
			if !ok_p || is_sql_null(next) {
				query.release(h, next)
				return .Done
			}
			target = next
		}
		defer query.release(h, target)
		if query.type_of(target) == .Array {
			return append_array_elems(run, target, out)
		} else if !is_sql_null(target) {
			tv := query.retain(target)
			if _, aerr := append(out, tv); aerr != nil {
				query.release(h, tv)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		return .Done
	}
	return .Done
}

// ---- Deferred CTE, aux, and self-join execution

@(private)
exec_deferred_query :: proc(run: ^Run, emit: query.Emit_Proc, data: rawptr) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	s := run.prog.stmt

	ctes, cerr := make([]Cte_Table, len(s.ctes), alloc)
	if cerr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for &ct in ctes {
			for r in ct.rows { query.release(h, r) }
			delete(ct.rows)
		}
		delete(ctes, alloc)
	}

	for cte, ci in s.ctes {
		ctes[ci].rows.allocator = alloc
		if cte.is_recursive {
			cend := exec_recursive_cte(run, cte, ctes[:ci + 1], ci)
			if cend != .Done {
				return cend
			}
			continue
		}
		rcap := Row_Capture{h = h, dst = &ctes[ci].rows, col_aliases = cte.col_aliases}
		cend := exec_materialized_stmt(run, cte.query, ctes[:ci], nil, row_capture_emit, &rcap)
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
	}

	return exec_materialized_stmt(run, s, ctes, nil, emit, data)
}

@(private)
exec_materialized_stmt :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	ctes: []Cte_Table,
	outer_rows: []query.Value,
	emit: query.Emit_Proc,
	data: rawptr,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	prev_outer := run.ec.outer_rows
	run.ec.outer_rows = outer_rows
	defer run.ec.outer_rows = prev_outer

	// Support CTEs local to a derived subquery, extending outer `ctes`.
	local_ctes := ctes
	owned_ctes: []Cte_Table
	combined_ctes: []Cte_Table
	defer {
		if len(owned_ctes) > 0 {
			for &ct in owned_ctes {
				for r in ct.rows { query.release(h, r) }
				delete(ct.rows)
			}
			delete(owned_ctes, alloc)
		}
		delete(combined_ctes, alloc)
	}
	if len(s.ctes) > 0 && s != run.prog.stmt {
		oc, cerr := make([]Cte_Table, len(s.ctes), alloc)
		if cerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		owned_ctes = oc
		comb, ccerr := make([]Cte_Table, len(ctes) + len(s.ctes), alloc)
		if ccerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		combined_ctes = comb
		copy(combined_ctes[:len(ctes)], ctes)
		for cte, ci in s.ctes {
			owned_ctes[ci].rows.allocator = alloc
			self_idx := len(ctes) + ci
			if cte.is_recursive {
				cend := exec_recursive_cte(run, cte, combined_ctes[:self_idx + 1], self_idx)
				if cend != .Done {
					return cend
				}
				owned_ctes[ci].rows = combined_ctes[self_idx].rows
				continue
			}
			rcap := Row_Capture{h = h, dst = &owned_ctes[ci].rows, col_aliases = cte.col_aliases}
			cend := exec_materialized_stmt(run, cte.query, combined_ctes[:self_idx], nil, row_capture_emit, &rcap)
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
			combined_ctes[self_idx] = owned_ctes[ci]
		}
		local_ctes = combined_ctes
	}

	prev_ctes := run.ec.ctes
	run.ec.ctes = local_ctes
	defer run.ec.ctes = prev_ctes

	if len(s.set_branches) > 0 {
		return exec_union_stmt(run, s, local_ctes, outer_rows, emit, data)
	}

	left_rows: [dynamic]query.Value
	left_rows.allocator = alloc
	defer {
		for r in left_rows { query.release(h, r) }
		delete(left_rows)
	}
	// Borrowed view over an aux array when `FROM aux` has no path and no joins, skipping a full-table copy.
	left_slice: []query.Value
	borrowed_aux_val := query.ABSENT
	defer query.release(h, borrowed_aux_val)
	if !s.has_from {
		if len(s.slot_demands) > 0 && s.slot_demands[0].mode != .None && len(run.main_rows) > 0 {
			if rerr := reserve(&left_rows, len(run.main_rows)); rerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			for mr in run.main_rows {
				append(&left_rows, query.retain(mr))
			}
		} else if _, aerr := append(&left_rows, query.NULL); aerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		left_slice = left_rows[:]
	} else if s.from.source == .Aux && len(s.from.path) == 0 && len(s.joins) == 0 {
		val, found, lend := lookup_aux_value(run, s.from.name)
		if lend != .Done { return lend }
		if !found {
			if s.from.is_uri {
				run.err_msg = "unbound external source URI in FROM/JOIN"
				return .Failed
			}
			run.err_msg = "unknown table in FROM/JOIN"
			return .Failed
		} else if val.kind == .Array {
			borrowed_aux_val = query.retain(val)
			left_slice = query.items_of(borrowed_aux_val)
		} else if !is_sql_null(val) {
			cend := collect_table_rows(run, s.from, local_ctes, &left_rows)
			if cend != .Done {
				return cend
			}
			left_slice = left_rows[:]
		}
	} else {
		cend := collect_table_rows(run, s.from, local_ctes, &left_rows, filter = s.embed_where)
		if cend != .Done {
			return cend
		}
		left_slice = left_rows[:]
	}

	pjoins: []Prepared_Join
	if jend := prepare_stmt_joins(run, s, local_ctes, nil, &pjoins, left_slice, allow_left_swap = true); jend != .Done {
		return jend
	}
	defer destroy_prepared_joins(h, pjoins)

	sub_uses_groups := s.has_aggregates || len(s.group_by) > 0 || s.having != nil
	sub_uses_windows := !sub_uses_groups && s.has_windows
	sub := Run{
		prog           = run.prog,
		h              = h,
		opts           = run.opts,
		aux            = run.aux,
		lazy_aux       = run.lazy_aux,
		main_rows      = run.main_rows, // borrowed read-only view for nested `.Main` / LATERAL subqueries
		main_is_framed = run.main_is_framed,
		use_groups     = sub_uses_groups,
		use_windows    = sub_uses_windows,
		stream_limit   = !sub_uses_groups && !sub_uses_windows && !s.is_distinct && len(s.order_by) == 0 && (s.has_limit || s.has_offset),
		subquery_cache = run.subquery_cache,
		rec_cte_depth  = run.rec_cte_depth,
		top_cte_n      = sub_top_cte_count(run, s, len(ctes)),
	}
	if s != run.prog.stmt {
		sub.opts.max_outputs = 0
	}
	prev_saw := run.ec.saw_str_num_cmp
	sub.ec = run.ec
	sub.ec.run = &sub
	sub.ec.ctes = local_ctes
	sub.ec.outer_rows = outer_rows
	sub.out_rows.allocator = alloc
	sub.win_inputs.allocator = alloc
	if lend := resolve_run_limit_offset(&sub, s); lend != .Done {
		run.subquery_cache = sub.subquery_cache
		run.lazy_aux = sub.lazy_aux
		run.ec = sub.ec
		run.ec.run = run
		run.ec.ctes = prev_ctes
		run.ec.outer_rows = prev_outer
		if prev_saw { run.ec.saw_str_num_cmp = true }
		if sub.err_msg != "" { run.err_msg = sub.err_msg }
		return lend
	}
	configure_topk(&sub, s)
	defer {
		run.subquery_cache = sub.subquery_cache
		run.lazy_aux = sub.lazy_aux
		run.ec = sub.ec
		run.ec.run = run
		run.ec.ctes = prev_ctes
		run.ec.outer_rows = prev_outer
		if prev_saw { run.ec.saw_str_num_cmp = true }
		if sub.err_msg != "" { run.err_msg = sub.err_msg }
		group_table_destroy(&sub.groups)
		query.value_set_destroy(&sub.distinct_set)
		for &orow in sub.out_rows {
			query.release(h, orow.val)
			for k in orow.keys { query.release(h, k) }
			delete(orow.keys, alloc)
		}
		delete(sub.out_rows)
		for wi in sub.win_inputs {
			for rv in wi.tuple { query.release(h, rv) }
			delete(wi.tuple, alloc)
			for av in wi.agg_vals { query.release(h, av) }
			delete(wi.agg_vals, alloc)
		}
		delete(sub.win_inputs)
		delete(sub.row_scratch, alloc)
		delete(sub.select_scratch, alloc)
		delete(sub.agg_scratch, alloc)
	}

	if sub.use_groups {
		group_table_init(&sub.groups, h)
	}
	rb, e1 := make([]query.Value, max(s.table_count, 1), alloc)
	sb, e2 := make([]query.Value, len(s.items), alloc)
	ab: []query.Value
	e3: runtime.Allocator_Error
	if len(s.aggregates) > 0 {
		ab, e3 = make([]query.Value, len(s.aggregates), alloc)
	}
	sub.row_scratch, sub.select_scratch, sub.agg_scratch = rb, sb, ab
	if e1 != nil || e2 != nil || e3 != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}

	need_buf := !sub.use_groups && !sub.stream_limit && (s.is_distinct || len(s.order_by) > 0)
	if len(pjoins) > 0 && pjoins[0].swapped_left {
		end := exec_swapped_join_stmt(&sub, s, local_ctes, pjoins, left_slice, need_buf, emit, data)
		if end != .Done {
			if end == .Stopped && sub.limit_reached {
				return .Done
			}
			return end
		}
	} else {
		// Expand every left row through all joins (recording `right_matched` for RIGHT/FULL joins).
		for row in left_slice {
			if !tick_step(&sub.ec) {
				return sub.ec.end
			}
			sub.row_scratch[0] = row
			end: query.Run_End
			if len(s.joins) == 0 {
				end = process_joined_tuple(&sub, s, sub.row_scratch[:1], need_buf, emit, data)
			} else if s.pre_where != nil {
				sub.ec.rows = sub.row_scratch[:1]
				sub.ec.agg_vals = nil
				sub.ec.select_vals = nil
				tb, pok := eval_predicate(&sub.ec, s.pre_where)
				if !pok {
					return sub.ec.end
				}
				if tb == .True {
					end = expand_joins(&sub, s, local_ctes, pjoins, 0, sub.row_scratch[:s.table_count], need_buf, emit, data)
				}
			} else {
				end = expand_joins(&sub, s, local_ctes, pjoins, 0, sub.row_scratch[:s.table_count], need_buf, emit, data)
			}
			if end != .Done {
				if end == .Stopped && sub.limit_reached {
					return .Done
				}
				return end
			}
		}
	}

	// Emit unmatched right rows for any `RIGHT [OUTER]` or `FULL [OUTER]` join.
	for j, ji in s.joins {
		if j.kind != .Right && j.kind != .Full {
			continue
		}
		pj := &pjoins[ji]
		for k in 0 ..= ji {
			sub.row_scratch[k] = query.NULL
		}
		for r, ri in pj.rows {
			if !tick_step(&sub.ec) {
				return sub.ec.end
			}
			if ri < len(pj.right_matched) && pj.right_matched[ri] {
				continue
			}
			sub.row_scratch[ji + 1] = r
			if end := expand_joins(&sub, s, local_ctes, pjoins, ji + 1, sub.row_scratch[:s.table_count], need_buf, emit, data); end != .Done {
				if end == .Stopped && sub.limit_reached {
					return .Done
				}
				return end
			}
		}
	}

	if sub.use_groups {
		return finalize_groups_and_emit(&sub, s, &sub.groups, emit, data)
	}
	if sub.use_windows {
		return emit_windowed_rows(&sub, s, sub.win_inputs[:], emit, data)
	}
	if need_buf {
		return finalize_output_rows(&sub, s, &sub.out_rows, emit, data)
	}
	return .Done
}
