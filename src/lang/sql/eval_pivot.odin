package sql

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Execution of `PIVOT`, `UNPIVOT`, `DESCRIBE`, and `SUMMARIZE` table operators.

@(private = "file")
pivot_agg_spec :: proc "contextless" (e: ^Expr) -> Agg_Spec {
	spec := Agg_Spec{is_distinct = e.is_distinct, filter = e.filter}
	#partial switch e.func_kind {
	case .Count:
		if e.star {
			spec.kind = .Count_Star
		} else {
			spec.kind = .Count
			spec.arg = e.list[0]
		}
	case .Sum:         spec.kind, spec.arg = .Sum, e.list[0]
	case .Avg:         spec.kind, spec.arg = .Avg, e.list[0]
	case .Min:         spec.kind, spec.arg = .Min, e.list[0]
	case .Max:         spec.kind, spec.arg = .Max, e.list[0]
	case .Array_Agg:   spec.kind, spec.arg = .Array_Agg, e.list[0]
	case .String_Agg:  spec.kind, spec.arg, spec.delim = .String_Agg, e.list[0], e.list[1]
	case .Median:      spec.kind, spec.arg = .Median, e.list[0]
	case .Stddev_Samp: spec.kind, spec.arg = .Stddev_Samp, e.list[0]
	case .Stddev_Pop:  spec.kind, spec.arg = .Stddev_Pop, e.list[0]
	case .Var_Samp:    spec.kind, spec.arg = .Var_Samp, e.list[0]
	case .Var_Pop:     spec.kind, spec.arg = .Var_Pop, e.list[0]
	case .Quantile:    spec.kind, spec.arg, spec.delim = .Quantile, e.list[0], e.list[1]
	}
	return spec
}

@(private = "file")
pivot_agg_default_label :: proc "contextless" (fk: Func_Kind) -> string {
	#partial switch fk {
	case .Count:       return "count"
	case .Sum:         return "sum"
	case .Avg:         return "avg"
	case .Min:         return "min"
	case .Max:         return "max"
	case .Array_Agg:   return "array_agg"
	case .String_Agg:  return "string_agg"
	case .Median:      return "median"
	case .Stddev_Samp: return "stddev"
	case .Stddev_Pop:  return "stddev_pop"
	case .Var_Samp:    return "variance"
	case .Var_Pop:     return "var_pop"
	case .Quantile:    return "quantile"
	}
	return "agg"
}

@(private = "file")
collect_expr_top_cols :: proc(e: ^Expr, dst: ^[dynamic]string, max_depth: int) -> runtime.Allocator_Error {
	Ctx :: struct {
		dst: ^[dynamic]string,
		err: runtime.Allocator_Error,
	}
	ctx := Ctx{dst = dst}
	pred :: proc(node: ^Expr, raw: rawptr) -> (hit, stop_children: bool) {
		if node.kind == .Path {
			if len(node.steps) > 0 {
				if nm, is_nm := node.steps[0].(tape.Name); is_nm {
					c := (^Ctx)(raw)
					s := string(nm)
					if !in_name_list(c.dst[:], s) {
						if _, err := append(c.dst, s); err != nil {
							c.err = err
							return true, true
						}
					}
				}
			}
			return false, true
		}
		return false, false
	}
	_ = expr_any(e, pred, &ctx, max_depth, on_depth = false)
	return ctx.err
}

// Bottom-up merge sort over an index array so `pvals` is never mutated mid-sort (leak/UAF-free on error).
@(private = "file")
sort_pivot_values :: proc(run: ^Run, pvals: []query.Value) -> query.Run_End {
	n := len(pvals)
	if n <= 1 {
		return .Done
	}
	alloc := query.heap_allocator(run.h)
	order, oerr := make([]int, n, alloc)
	sorted, serr := make([]query.Value, n, alloc)
	if oerr != nil || serr != nil {
		delete(order, alloc)
		delete(sorted, alloc)
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		delete(order, alloc)
		delete(sorted, alloc)
	}
	for i in 0 ..< n {
		order[i] = i
	}
	Pivot_Sort_Ctx :: struct {
		run:   ^Run,
		pvals: []query.Value,
	}
	sctx := Pivot_Sort_Ctx{run = run, pvals = pvals}
	cmp :: proc(raw: rawptr, a, b: int) -> (int, query.Run_End) {
		c := (^Pivot_Sort_Ctx)(raw)
		if !tick_step(&c.run.ec) { return 0, c.run.ec.end }
		res, st := sql_order_compare(c.run.h, c.pvals[a], c.pvals[b], desc = false, nulls_first = false)
		if st != .Ok { return 0, map_heap_end(c.run.h) }
		return res, .Done
	}
	if send := merge_sort_indices(run, order, &sctx, cmp); send != .Done {
		return send
	}
	for i in 0 ..< n {
		sorted[i] = pvals[order[i]]
	}
	copy(pvals, sorted)
	return .Done
}

@(private = "file")
pivot_resolve_values :: proc(
	run: ^Run,
	spec: ^Pivot_Spec,
	src_rows: []query.Value,
	pvals: ^[dynamic]query.Value,
	plabels: ^[dynamic]string,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	if len(spec.in_items) > 0 {
		run.ec.rows = nil
		for ii in spec.in_items {
			if !tick_step(&run.ec) { return run.ec.end }
			v, ok := eval_expr(&run.ec, ii.expr)
			if !ok { return run.ec.end }
			if v.kind == .Absent { v = query.NULL }
			lbl: string
			if ii.has_alias {
				cl, cerr := clone_str(ii.alias, alloc)
				if cerr != nil { query.release(h, v); run.err_msg = "memory budget exceeded"; return .Exceeded }
				lbl = cl
			} else if is_sql_null(v) {
				cl, cerr := clone_str("null", alloc)
				if cerr != nil { query.release(h, v); run.err_msg = "memory budget exceeded"; return .Exceeded }
				lbl = cl
			} else {
				tv, tok := value_to_text(&run.ec, v)
				if !tok { query.release(h, v); return run.ec.end }
				cl, cerr := clone_str(query.text_of(tv), alloc)
				query.release(h, tv)
				if cerr != nil { query.release(h, v); run.err_msg = "memory budget exceeded"; return .Exceeded }
				lbl = cl
			}
			if _, e1 := append(pvals, v); e1 != nil {
				query.release(h, v)
				delete(lbl, alloc)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			if _, e2 := append(plabels, lbl); e2 != nil {
				delete(lbl, alloc)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		return .Done
	}

	// Auto-discover distinct non-null pivot values from `src_rows`, sorted ascending.
	dset: query.Value_Set
	query.value_set_init(&dset, h)
	defer query.value_set_destroy(&dset)
	for row in src_rows {
		if !tick_step(&run.ec) { return run.ec.end }
		local := [1]query.Value{row}
		run.ec.rows = local[:]
		v, ok := eval_expr(&run.ec, spec.on_expr)
		if !ok { return run.ec.end }
		if is_sql_null(v) {
			query.release(h, v)
			continue
		}
		_, _, st := query.value_set_add(&dset, v, detach = true)
		query.release(h, v)
		if st != .Ok { return map_heap_end(h) }
	}
	for entry in dset.entries {
		pv := query.retain(entry.val)
		if _, aerr := append(pvals, pv); aerr != nil {
			query.release(h, pv)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}
	if send := sort_pivot_values(run, pvals[:]); send != .Done {
		return send
	}
	for pv in pvals {
		tv, tok := value_to_text(&run.ec, pv)
		if !tok { return run.ec.end }
		cl, cerr := clone_str(query.text_of(tv), alloc)
		query.release(h, tv)
		if cerr != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
		if _, aerr := append(plabels, cl); aerr != nil {
			delete(cl, alloc)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}
	return .Done
}

@(private = "file")
pivot_build_col_names :: proc(
	run: ^Run,
	spec: ^Pivot_Spec,
	plabels: []string,
) -> (names: []string, end: query.Run_End) {
	alloc := query.heap_allocator(run.h)
	n_pvals := len(plabels)
	n_aggs := len(spec.aggs)
	total_piv_64 := i64(n_pvals) * i64(n_aggs)
	if total_piv_64 > i64(max(int)) {
		run.err_msg = "memory budget exceeded"
		return nil, .Exceeded
	}
	piv_col_names, pnerr := make([]string, int(total_piv_64), alloc)
	if pnerr != nil { run.err_msg = "memory budget exceeded"; return nil, .Exceeded }
	ok := false
	defer if !ok {
		for s in piv_col_names { delete(s, alloc) }
		delete(piv_col_names, alloc)
	}
	for pi in 0 ..< n_pvals {
		for ai in 0 ..< n_aggs {
			pa := spec.aggs[ai]
			idx := pi * n_aggs + ai
			if n_aggs == 1 && !pa.has_alias {
				cl, cerr := clone_str(plabels[pi], alloc)
				if cerr != nil { run.err_msg = "memory budget exceeded"; return nil, .Exceeded }
				piv_col_names[idx] = cl
			} else {
				albl := pa.alias if pa.has_alias else pivot_agg_default_label(pa.expr.func_kind)
				buf, berr := make([]u8, len(plabels[pi]) + 1 + len(albl), alloc)
				if berr != nil { run.err_msg = "memory budget exceeded"; return nil, .Exceeded }
				copy(buf[:len(plabels[pi])], plabels[pi])
				buf[len(plabels[pi])] = '_'
				copy(buf[len(plabels[pi]) + 1:], albl)
				piv_col_names[idx] = string(buf)
			}
		}
	}
	ok = true
	return piv_col_names, .Done
}

@(private = "file")
pivot_resolve_group_cols :: proc(
	run: ^Run,
	spec: ^Pivot_Spec,
	src_rows: []query.Value,
	group_col_names: ^[dynamic]string,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	if spec.has_group_by {
		for ge, gi in spec.group_by {
			gname := ""
			if ge != nil && ge.kind == .Path && len(ge.parts) > 0 {
				for k := len(ge.parts) - 1; k >= 0; k -= 1 {
					if ge.parts[k].kind == .Name {
						gname = ge.parts[k].name
						break
					}
				}
			}
			if gname == "" {
				nbuf: [24]u8
				ns := strconv.write_int(nbuf[:], i64(gi + 1), 10)
				tmp: [32]u8
				copy(tmp[:6], "group_")
				copy(tmp[6:6 + len(ns)], ns)
				gname = string(tmp[:6 + len(ns)])
			}
			cl, cerr := clone_str(gname, alloc)
			if cerr != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
			if _, aerr := append(group_col_names, cl); aerr != nil {
				delete(cl, alloc)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		return .Done
	}

	excluded, ex_err := make([dynamic]string, 0, 8, alloc)
	if ex_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer delete(excluded)
	if collect_expr_top_cols(spec.on_expr, &excluded, run.ec.max_depth) != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	for pa in spec.aggs {
		if collect_expr_top_cols(pa.expr, &excluded, run.ec.max_depth) != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}
	for row in src_rows {
		if !tick_step(&run.ec) { return run.ec.end }
		if query.type_of(row) != .Object { continue }
		cur, cst := query.cursor_open(h, row)
		if h.tainted || cst != .Ok {
			query.cursor_close(&cur)
			return .Tainted if h.tainted else map_heap_end(h)
		}
		for {
			if !tick_step(&run.ec) {
				query.cursor_close(&cur)
				return run.ec.end
			}
			k, v, more, nst := query.cursor_next(h, &cur)
			query.release(h, v)
			if h.tainted || nst != .Ok {
				query.release(h, k)
				query.cursor_close(&cur)
				return .Tainted if h.tainted else map_heap_end(h)
			}
			if !more { break }
			ks := query.text_of(k)
			if !in_name_list_fold(excluded[:], ks) && !in_name_list(group_col_names[:], ks) {
				cl, cerr := clone_str(ks, alloc)
				query.release(h, k)
				if cerr != nil {
					query.cursor_close(&cur)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
				if _, aerr := append(group_col_names, cl); aerr != nil {
					delete(cl, alloc)
					query.cursor_close(&cur)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			} else {
				query.release(h, k)
			}
		}
		query.cursor_close(&cur)
	}
	return .Done
}

@(private = "file")
pivot_update_cell_aggs :: proc(
	run: ^Run,
	aggs: []Agg_Acc,
	matched_pi: int,
	n_aggs: int,
) -> query.Run_End {
	h := run.h
	for ai in 0 ..< n_aggs {
		acc := &aggs[matched_pi * n_aggs + ai]
		if acc.spec.filter != nil {
			fv, fok := eval_expr(&run.ec, acc.spec.filter)
			if !fok { return run.ec.end }
			keep := fv.kind == .True
			query.release(h, fv)
			if !keep { continue }
		}
		if acc.spec.kind == .Count_Star {
			if uend := update_agg_acc(run, acc, query.ABSENT, query.ABSENT); uend != .Done {
				return uend
			}
			continue
		}
		av, aok := eval_expr(&run.ec, acc.spec.arg)
		if !aok { return run.ec.end }
		if acc.spec.kind != .Array_Agg && !is_sql_null(av) {
			if (acc.spec.kind == .Sum || acc.spec.kind == .Avg || acc.spec.kind == .Median ||
			    acc.spec.kind == .Stddev_Samp || acc.spec.kind == .Stddev_Pop ||
			    acc.spec.kind == .Var_Samp || acc.spec.kind == .Var_Pop || acc.spec.kind == .Quantile) && query.type_of(av) != .Number {
				query.release(h, av)
				run.err_msg = "numeric aggregate requires numeric values"
				return .Failed
			}
		}
		dv := query.ABSENT
		if acc.spec.kind == .Quantile && !is_sql_null(av) {
			pval, pok := eval_expr(&run.ec, acc.spec.delim)
			if !pok { query.release(h, av); return run.ec.end }
			if is_sql_null(pval) || query.type_of(pval) != .Number {
				query.release(h, pval); query.release(h, av)
				run.err_msg = "QUANTILE requires a numeric fraction in [0, 1]"
				return .Failed
			}
			pf := query.as_f64(pval)
			query.release(h, pval)
			if !(pf >= 0 && pf <= 1) {
				query.release(h, av)
				run.err_msg = "QUANTILE fraction must be between 0 and 1"
				return .Failed
			}
			dv = query.double_value(pf)
		} else if acc.spec.kind == .String_Agg && !is_sql_null(av) {
			tv, tok := value_to_text(&run.ec, av)
			query.release(h, av)
			if !tok { return run.ec.end }
			av = tv
			dval, dok := eval_expr(&run.ec, acc.spec.delim)
			if !dok { query.release(h, av); return run.ec.end }
			if !is_sql_null(dval) {
				dtv, dtok := value_to_text(&run.ec, dval)
				query.release(h, dval)
				if !dtok { query.release(h, av); return run.ec.end }
				dv = dtv
			} else {
				dv = dval
			}
		}
		uend := update_agg_acc(run, acc, av, dv)
		query.release(h, av)
		query.release(h, dv)
		if uend != .Done { return uend }
	}
	return .Done
}

@(private = "file")
pivot_emit_rows :: proc(
	run: ^Run,
	gt: ^Group_Table,
	group_col_names: []string,
	piv_col_names: []string,
	out: ^[dynamic]query.Value,
) -> query.Run_End {
	h := run.h
	n_gcols := len(group_col_names)
	total_piv_cols := len(piv_col_names)
	if i64(n_gcols) + i64(total_piv_cols) > i64(max(int)) {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	for &g in gt.entries {
		if !tick_step(&run.ec) { return run.ec.end }
		obj, ost := query.make_object(h, n_gcols + total_piv_cols)
		if ost != .Ok { return map_heap_end(h) }
		for gi in 0 ..< n_gcols {
			kv, kst := query.text_value(h, group_col_names[gi])
			if kst != .Ok { query.release(h, obj); return map_heap_end(h) }
			if query.object_put(h, &obj, kv, query.retain(g.keys[gi])) != .Ok {
				query.release(h, obj)
				return map_heap_end(h)
			}
		}
		for ci in 0 ..< total_piv_cols {
			av, aend := finalize_agg_acc(run, &g.aggs[ci])
			if aend != .Done {
				query.release(h, obj)
				return aend
			}
			kv, kst := query.text_value(h, piv_col_names[ci])
			if kst != .Ok {
				query.release(h, av)
				query.release(h, obj)
				return map_heap_end(h)
			}
			if query.object_put(h, &obj, kv, av) != .Ok {
				query.release(h, obj)
				return map_heap_end(h)
			}
		}
		if _, aerr := append(out, obj); aerr != nil {
			query.release(h, obj)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}
	return .Done
}

@(private)
eval_pivot_table :: proc(
	run: ^Run,
	spec: ^Pivot_Spec,
	ctes: []Cte_Table,
	out: ^[dynamic]query.Value,
	depth := 0,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	src_rows, sr_err := make([dynamic]query.Value, 0, 32, alloc)
	if sr_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for r in src_rows { query.release(h, r) }
		delete(src_rows)
	}
	if cend := collect_table_rows(run, spec.input^, ctes, &src_rows, depth); cend != .Done {
		return cend
	}

	prev_rows := run.ec.rows
	prev_aggs := run.ec.agg_vals
	prev_wins := run.ec.win_vals
	prev_sel := run.ec.select_vals
	defer {
		run.ec.rows = prev_rows
		run.ec.agg_vals = prev_aggs
		run.ec.win_vals = prev_wins
		run.ec.select_vals = prev_sel
	}
	run.ec.agg_vals = nil
	run.ec.win_vals = nil
	run.ec.select_vals = nil

	pvals, pv_err := make([dynamic]query.Value, 0, max(len(spec.in_items), 8), alloc)
	plabels, pl_err := make([dynamic]string, 0, max(len(spec.in_items), 8), alloc)
	if pv_err != nil || pl_err != nil {
		delete(pvals)
		delete(plabels)
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for pv in pvals { query.release(h, pv) }
		delete(pvals)
		for pl in plabels { delete(pl, alloc) }
		delete(plabels)
	}
	if end := pivot_resolve_values(run, spec, src_rows[:], &pvals, &plabels); end != .Done {
		return end
	}

	piv_col_names, pn_end := pivot_build_col_names(run, spec, plabels[:])
	if pn_end != .Done { return pn_end }
	defer {
		for s in piv_col_names { delete(s, alloc) }
		delete(piv_col_names, alloc)
	}

	group_col_names, gcn_err := make([dynamic]string, 0, 8, alloc)
	if gcn_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for gn in group_col_names { delete(gn, alloc) }
		delete(group_col_names)
	}
	if end := pivot_resolve_group_cols(run, spec, src_rows[:], &group_col_names); end != .Done {
		return end
	}
	if len(src_rows) == 0 {
		return .Done
	}

	n_pvals := len(pvals)
	n_aggs := len(spec.aggs)
	total_piv_cols := len(piv_col_names)
	agg_specs, as_err := make([]Agg_Spec, total_piv_cols, alloc)
	if as_err != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
	defer delete(agg_specs, alloc)
	for pi in 0 ..< n_pvals {
		for ai in 0 ..< n_aggs {
			agg_specs[pi * n_aggs + ai] = pivot_agg_spec(spec.aggs[ai].expr)
		}
	}
	pivot_stmt := Select_Stmt{aggregates = agg_specs}

	gt: Group_Table
	group_table_init(&gt, h)
	defer group_table_destroy(&gt)

	pval_set: query.Value_Set
	query.value_set_init(&pval_set, h)
	defer query.value_set_destroy(&pval_set)
	pval_pi, ppi_err := make([]int, n_pvals, alloc)
	if ppi_err != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
	defer delete(pval_pi, alloc)
	for pv, pi in pvals {
		if !tick_step(&run.ec) { return run.ec.end }
		idx, added, vst := query.value_set_add(&pval_set, pv)
		if vst != .Ok { return map_heap_end(h) }
		if added {
			pval_pi[idx] = pi
		}
	}

	n_gcols := len(group_col_names)
	key_scratch, kserr := make([]query.Value, max(n_gcols, 1), alloc)
	if kserr != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
	defer delete(key_scratch, alloc)

	for row in src_rows {
		if !tick_step(&run.ec) { return run.ec.end }
		local := [1]query.Value{row}
		run.ec.rows = local[:]

		kh := u64(0x9e3779b97f4a7c15) ~ h.seed
		filled_k := 0
		for gi in 0 ..< n_gcols {
			kv: query.Value
			if spec.has_group_by {
				v, ok := eval_expr(&run.ec, spec.group_by[gi])
				if !ok {
					for j in 0 ..< filled_k { query.release(h, key_scratch[j]) }
					return run.ec.end
				}
				kv = query.NULL if v.kind == .Absent else v
			} else if query.type_of(row) == .Object {
				mv, mst := query.member(h, row, group_col_names[gi])
				if h.tainted || mst != .Ok {
					query.release(h, mv)
					for j in 0 ..< filled_k { query.release(h, key_scratch[j]) }
					return .Tainted if h.tainted else map_heap_end(h)
				}
				kv = query.NULL if mv.kind == .Absent else mv
			} else {
				kv = query.NULL
			}
			key_scratch[gi] = kv
			filled_k = gi + 1
			vh, hst := query.hash(h, kv)
			if hst != .Ok {
				for j in 0 ..< filled_k { query.release(h, key_scratch[j]) }
				return map_heap_end(h)
			}
			kh = spell.mix64(kh ~ vh)
		}

		g_idx, gend := group_locate_or_create(run, &pivot_stmt, &gt, kh, key_scratch[:n_gcols], nil)
		for j in 0 ..< filled_k { query.release(h, key_scratch[j]) }
		if gend != .Done {
			return gend
		}

		on_v, on_ok := eval_expr(&run.ec, spec.on_expr)
		if !on_ok { return run.ec.end }
		slot, found, mst := query.value_set_find(&pval_set, on_v)
		query.release(h, on_v)
		if mst != .Ok {
			return map_heap_end(h)
		}
		if !found {
			continue
		}
		if uend := pivot_update_cell_aggs(run, gt.entries[g_idx].aggs, pval_pi[slot], n_aggs); uend != .Done {
			return uend
		}
	}

	return pivot_emit_rows(run, &gt, group_col_names[:], piv_col_names, out)
}

// ---- UNPIVOT execution

@(private = "file")
is_unpivot_col :: proc "contextless" (cols: []Unpivot_Col, name: string) -> bool {
	for uc in cols {
		if uc.col == name {
			return true
		}
	}
	return false
}

@(private)
eval_unpivot_table :: proc(
	run: ^Run,
	spec: ^Unpivot_Spec,
	ctes: []Cte_Table,
	out: ^[dynamic]query.Value,
	depth := 0,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	src_rows, sr_err := make([dynamic]query.Value, 0, 32, alloc)
	if sr_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for r in src_rows { query.release(h, r) }
		delete(src_rows)
	}
	if cend := collect_table_rows(run, spec.input^, ctes, &src_rows, depth); cend != .Done {
		return cend
	}

	// A column named in UNPIVOT must exist in at least one input row; otherwise a
	// typo silently drops a metric (missing keys otherwise read as NULL).
	if len(src_rows) > 0 && !run.ec.permissive {
		for uc in spec.cols {
			found := false
			for row in src_rows {
				if !tick_step(&run.ec) {
					return run.ec.end
				}
				rt := query.type_of(row)
				if h.tainted {
					return .Tainted
				}
				if rt != .Object {
					continue
				}
				mv, mst := query.member(h, row, uc.col)
				if h.tainted {
					query.release(h, mv)
					return .Tainted
				}
				if mst != .Ok {
					query.release(h, mv)
					return map_heap_end(h)
				}
				if mv.kind != .Absent {
					found = true
				}
				query.release(h, mv)
				if found {
					break
				}
			}
			if !found {
				eval_ctx_destroy_err(&run.ec)
				run.ec.end = .Failed
				msg := fmt.aprintf("unknown UNPIVOT column: %s (no input row has this column; pass --null-missing-columns with --sql to treat missing columns as NULL)", uc.col, allocator = alloc)
				if len(msg) > 0 {
					run.ec.err_msg = msg
					run.ec.err_msg_owned = true
				} else {
					run.ec.err_msg = "unknown UNPIVOT column"
				}
				return .Failed
			}
		}
	}

	for row in src_rows {
		if !tick_step(&run.ec) { return run.ec.end }
		is_obj := query.type_of(row) == .Object
		row_cap := 4
		if is_obj {
			rlen := query.length_of(h, row)
			if h.tainted { return .Tainted }
			row_cap = max(4, rlen + 2)
		}
		for uc in spec.cols {
			if !tick_step(&run.ec) { return run.ec.end }
			val: query.Value = query.NULL
			if is_obj {
				mv, mst := query.member(h, row, uc.col)
				if h.tainted || mst != .Ok {
					query.release(h, mv)
					return .Tainted if h.tainted else map_heap_end(h)
				}
				if mv.kind != .Absent {
					val = mv
				}
			}
			if !spec.include_nulls && is_sql_null(val) {
				query.release(h, val)
				continue
			}

			obj, ost := query.make_object(h, row_cap)
			if ost != .Ok {
				query.release(h, val)
				return map_heap_end(h)
			}
			if is_obj {
				cur, cst := query.cursor_open(h, row)
				if h.tainted || cst != .Ok {
					query.cursor_close(&cur)
					query.release(h, val)
					query.release(h, obj)
					return .Tainted if h.tainted else map_heap_end(h)
				}
				for {
					if !tick_step(&run.ec) {
						query.cursor_close(&cur)
						query.release(h, val)
						query.release(h, obj)
						return run.ec.end
					}
					fk, fv, more, nst := query.cursor_next(h, &cur)
					if h.tainted || nst != .Ok {
						query.release(h, fk)
						query.release(h, fv)
						query.cursor_close(&cur)
						query.release(h, val)
						query.release(h, obj)
						return .Tainted if h.tainted else map_heap_end(h)
					}
					if !more { break }
					if is_unpivot_col(spec.cols, query.text_of(fk)) {
						query.release(h, fk)
						query.release(h, fv)
						continue
					}
					if query.object_put(h, &obj, fk, fv) != .Ok {
						query.cursor_close(&cur)
						query.release(h, val)
						query.release(h, obj)
						return map_heap_end(h)
					}
				}
				query.cursor_close(&cur)
			}
			lbl := uc.alias if uc.has_alias else uc.col
			if query.object_put(h, &obj, query.text_borrowed(spec.name_col), query.text_borrowed(lbl)) != .Ok {
				query.release(h, val)
				query.release(h, obj)
				return map_heap_end(h)
			}
			if query.object_put(h, &obj, query.text_borrowed(spec.value_col), val) != .Ok {
				query.release(h, obj)
				return map_heap_end(h)
			}
			if _, aerr := append(out, obj); aerr != nil {
				query.release(h, obj)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
	}
	return .Done
}

// ---- DESCRIBE and SUMMARIZE execution

@(private = "file")
META_TYPE_INT    :: u8(1 << 0)
@(private = "file")
META_TYPE_FLOAT  :: u8(1 << 1)
@(private = "file")
META_TYPE_TEXT   :: u8(1 << 2)
@(private = "file")
META_TYPE_BOOL   :: u8(1 << 3)
@(private = "file")
META_TYPE_BYTES  :: u8(1 << 4)
@(private = "file")
META_TYPE_ARRAY  :: u8(1 << 5)
@(private = "file")
META_TYPE_OBJECT :: u8(1 << 6)

@(private = "file")
meta_type_name :: proc "contextless" (mask: u8) -> string {
	switch mask {
	case 0:                             return "null"
	case META_TYPE_INT:                 return "integer"
	case META_TYPE_FLOAT, META_TYPE_INT | META_TYPE_FLOAT:
		return "float"
	case META_TYPE_TEXT:                return "text"
	case META_TYPE_BOOL:                return "boolean"
	case META_TYPE_BYTES:               return "bytes"
	case META_TYPE_ARRAY:               return "array"
	case META_TYPE_OBJECT:              return "object"
	}
	return "mixed"
}

@(private = "file")
Col_Stats :: struct {
	name:              string,
	non_null_count:    i64,
	last_non_null_row: int,
	distinct_set:      query.Value_Set,
	min_val:           query.Value,
	max_val:           query.Value,
	avg_acc:           Agg_Acc,
	med_acc:           Agg_Acc,
	type_mask:         u8,
	has_ext:           bool,
}

@(private = "file")
get_or_add_meta_col :: proc(h: ^query.Heap, cols: ^[dynamic]Col_Stats, col_idx: ^map[string]int, name: string, is_summarize: bool) -> (idx: int, ok: bool) {
	if existing, found := col_idx[name]; found {
		return existing, true
	}
	alloc := query.heap_allocator(h)
	cl, cerr := clone_str(name, alloc)
	if cerr != nil {
		return -1, false
	}
	cs := Col_Stats{
		name              = cl,
		last_non_null_row = -1,
		avg_acc           = {spec = {kind = .Avg}},
		med_acc           = {spec = {kind = .Median}},
	}
	if is_summarize {
		query.value_set_init(&cs.distinct_set, h)
	}
	idx = len(cols^)
	if _, aerr := append(cols, cs); aerr != nil {
		query.value_set_destroy(&cs.distinct_set)
		delete(cl, alloc)
		return -1, false
	}
	if _, merr := map_insert(col_idx, cl, idx); merr != nil {
		_ = pop(cols)
		query.value_set_destroy(&cs.distinct_set)
		delete(cl, alloc)
		return -1, false
	}
	return idx, true
}

@(private = "file")
put_fresh_owned :: proc(h: ^query.Heap, obj: ^query.Value, key: string, val: ^query.Value) -> bool {
	v := val^
	val^ = query.ABSENT
	return query.object_put_fresh(h, obj, query.text_borrowed(key), v) == .Ok
}

@(private = "file")
feed_col_stat :: proc(run: ^Run, cs: ^Col_Stats, v: query.Value, is_summarize: bool, row_idx: int) -> query.Run_End {
	h := run.h
	if is_sql_null(v) {
		return .Done
	}
	if cs.last_non_null_row != row_idx {
		cs.non_null_count += 1
		cs.last_non_null_row = row_idx
	}
	vt := query.type_of(v)
	switch vt {
	case .Absent, .Null:
		return .Done
	case .False, .True:
		cs.type_mask |= META_TYPE_BOOL
	case .Number:
		if query.is_integer(v) {
			cs.type_mask |= META_TYPE_INT
		} else {
			cs.type_mask |= META_TYPE_FLOAT
		}
	case .String:
		cs.type_mask |= META_TYPE_TEXT
	case .Bytes:
		cs.type_mask |= META_TYPE_BYTES
	case .Array:
		cs.type_mask |= META_TYPE_ARRAY
	case .Object:
		cs.type_mask |= META_TYPE_OBJECT
	}
	if !is_summarize {
		return .Done
	}

	if _, _, st := query.value_set_add(&cs.distinct_set, v, detach = true); st != .Ok {
		return map_heap_end(h)
	}

	if vt != .Array && vt != .Object {
		if !cs.has_ext {
			dv1, st1 := detach_maybe_borrowed(h, v)
			if st1 != .Ok { return map_heap_end(h) }
			cs.min_val = dv1
			cs.max_val = query.retain(dv1)
			cs.has_ext = true
		} else {
			cmin, vmin, stmin := sql_compare_non_null(h, v, cs.min_val)
			if stmin != .Ok { return map_heap_end(h) }
			if !vmin {
				jc, jst := query.compare(h, v, cs.min_val, query.JSON_ORDER)
				if jst != .Ok { return map_heap_end(h) }
				cmin = jc
			}
			if cmin < 0 {
				dv, dst := detach_maybe_borrowed(h, v)
				if dst != .Ok { return map_heap_end(h) }
				query.release(h, cs.min_val)
				cs.min_val = dv
			}
			cmax, vmax, stmax := sql_compare_non_null(h, v, cs.max_val)
			if stmax != .Ok { return map_heap_end(h) }
			if !vmax {
				jc, jst := query.compare(h, v, cs.max_val, query.JSON_ORDER)
				if jst != .Ok { return map_heap_end(h) }
				cmax = jc
			}
			if cmax > 0 {
				dv, dst := detach_maybe_borrowed(h, v)
				if dst != .Ok { return map_heap_end(h) }
				query.release(h, cs.max_val)
				cs.max_val = dv
			}
		}
	}

	if vt == .Number {
		if (cs.type_mask & ~(META_TYPE_INT | META_TYPE_FLOAT)) == 0 {
			if aend := update_agg_acc(run, &cs.avg_acc, v, query.ABSENT); aend != .Done {
				return aend
			}
			if mend := update_agg_acc(run, &cs.med_acc, v, query.ABSENT); mend != .Done {
				return mend
			}
		}
	} else {
		// Non-numeric value disqualifies avg/median; release accumulated numeric state immediately.
		if cs.avg_acc.has_val {
			destroy_agg_acc(h, &cs.avg_acc)
			cs.avg_acc = {spec = {kind = .Avg}}
		}
		if cs.med_acc.med != nil {
			destroy_agg_acc(h, &cs.med_acc)
			cs.med_acc = {spec = {kind = .Median}}
		}
	}
	return .Done
}

@(private)
eval_meta_table :: proc(
	run: ^Run,
	src_tbl: ^Table_Ref,
	is_summarize: bool,
	ctes: []Cte_Table,
	out: ^[dynamic]query.Value,
	depth := 0,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	src_rows, sr_err := make([dynamic]query.Value, 0, 32, alloc)
	if sr_err != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for r in src_rows { query.release(h, r) }
		delete(src_rows)
	}
	if cend := collect_table_rows(run, src_tbl^, ctes, &src_rows, depth); cend != .Done {
		return cend
	}

	cols, c_err := make([dynamic]Col_Stats, 0, 16, alloc)
	col_idx, ci_err := make(map[string]int, 16, alloc)
	if c_err != nil || ci_err != nil {
		delete(cols)
		delete(col_idx)
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for &cs in cols {
			delete(cs.name, alloc)
			query.value_set_destroy(&cs.distinct_set)
			query.release(h, cs.min_val)
			query.release(h, cs.max_val)
			destroy_agg_acc(h, &cs.avg_acc)
			destroy_agg_acc(h, &cs.med_acc)
		}
		delete(cols)
		delete(col_idx)
	}

	// Pre-seed explicit SELECT column aliases when the source is an empty subquery.
	if len(src_rows) == 0 && src_tbl.source == .Subquery && src_tbl.subquery != nil {
		has_star := false
		for item in src_tbl.subquery.items {
			if item.kind != .Expr { has_star = true; break }
		}
		if !has_star {
			for item in src_tbl.subquery.items {
				if _, ok := get_or_add_meta_col(h, &cols, &col_idx, item.alias, is_summarize); !ok {
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			}
		}
	}

	for row, row_idx in src_rows {
		if !tick_step(&run.ec) { return run.ec.end }
		if query.type_of(row) == .Object {
			cur, cst := query.cursor_open(h, row)
			if h.tainted || cst != .Ok {
				query.cursor_close(&cur)
				return .Tainted if h.tainted else map_heap_end(h)
			}
			for {
				if !tick_step(&run.ec) {
					query.cursor_close(&cur)
					return run.ec.end
				}
				fk, fv, more, nst := query.cursor_next(h, &cur)
				if h.tainted || nst != .Ok {
					query.release(h, fk)
					query.release(h, fv)
					query.cursor_close(&cur)
					return .Tainted if h.tainted else map_heap_end(h)
				}
				if !more { break }
				ci, cok := get_or_add_meta_col(h, &cols, &col_idx, query.text_of(fk), is_summarize)
				query.release(h, fk)
				if !cok {
					query.release(h, fv)
					query.cursor_close(&cur)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
				fend := feed_col_stat(run, &cols[ci], fv, is_summarize, row_idx)
				query.release(h, fv)
				if fend != .Done {
					query.cursor_close(&cur)
					return fend
				}
			}
			query.cursor_close(&cur)
		} else {
			ci, cok := get_or_add_meta_col(h, &cols, &col_idx, "value", is_summarize)
			if !cok {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			if fend := feed_col_stat(run, &cols[ci], row, is_summarize, row_idx); fend != .Done {
				return fend
			}
		}
	}

	total_rows := i64(len(src_rows))
	for &cs in cols {
		if !tick_step(&run.ec) { return run.ec.end }
		col_type := meta_type_name(cs.type_mask)
		null_cnt := total_rows - cs.non_null_count
		cname_v, cst := query.text_value(h, cs.name)
		if cst != .Ok { return map_heap_end(h) }

		if !is_summarize {
			obj, ost := query.make_object(h, 4)
			if ost != .Ok { query.release(h, cname_v); return map_heap_end(h) }
			if !put_fresh_owned(h, &obj, "column_name", &cname_v) ||
			   query.object_put_fresh(h, &obj, query.text_borrowed("column_type"), query.text_borrowed(col_type)) != .Ok ||
			   query.object_put_fresh(h, &obj, query.text_borrowed("null_count"), query.int_value(null_cnt)) != .Ok ||
			   query.object_put_fresh(h, &obj, query.text_borrowed("non_null_count"), query.int_value(cs.non_null_count)) != .Ok {
				query.release(h, cname_v)
				query.release(h, obj)
				return map_heap_end(h)
			}
			if _, aerr := append(out, obj); aerr != nil {
				query.release(h, obj)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			continue
		}

		is_numeric := cs.type_mask != 0 && (cs.type_mask & ~(META_TYPE_INT | META_TYPE_FLOAT)) == 0
		avg_v := query.NULL
		med_v := query.NULL
		if is_numeric && cs.avg_acc.count > 0 {
			av, aend := finalize_agg_acc(run, &cs.avg_acc)
			if aend != .Done {
				query.release(h, cname_v)
				return aend
			}
			avg_v = av
			mv, mend := finalize_agg_acc(run, &cs.med_acc)
			if mend != .Done {
				query.release(h, avg_v)
				query.release(h, cname_v)
				return mend
			}
			med_v = mv
		}
		can_ext := cs.has_ext && (cs.type_mask & (META_TYPE_ARRAY | META_TYPE_OBJECT)) == 0
		min_v := query.retain(cs.min_val) if can_ext else query.NULL
		max_v := query.retain(cs.max_val) if can_ext else query.NULL

		obj, ost := query.make_object(h, 9)
		if ost != .Ok {
			query.release(h, cname_v)
			query.release(h, min_v)
			query.release(h, max_v)
			query.release(h, med_v)
			return map_heap_end(h)
		}
		if !put_fresh_owned(h, &obj, "column_name", &cname_v) ||
		   query.object_put_fresh(h, &obj, query.text_borrowed("column_type"), query.text_borrowed(col_type)) != .Ok ||
		   query.object_put_fresh(h, &obj, query.text_borrowed("count"), query.int_value(total_rows)) != .Ok ||
		   query.object_put_fresh(h, &obj, query.text_borrowed("null_count"), query.int_value(null_cnt)) != .Ok ||
		   query.object_put_fresh(h, &obj, query.text_borrowed("approx_unique"), query.int_value(i64(len(cs.distinct_set.entries)))) != .Ok ||
		   !put_fresh_owned(h, &obj, "min", &min_v) ||
		   !put_fresh_owned(h, &obj, "max", &max_v) ||
		   query.object_put_fresh(h, &obj, query.text_borrowed("avg"), avg_v) != .Ok ||
		   !put_fresh_owned(h, &obj, "median", &med_v) {
			query.release(h, cname_v)
			query.release(h, min_v)
			query.release(h, max_v)
			query.release(h, med_v)
			query.release(h, obj)
			return map_heap_end(h)
		}
		if _, aerr := append(out, obj); aerr != nil {
			query.release(h, obj)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}
	return .Done
}
