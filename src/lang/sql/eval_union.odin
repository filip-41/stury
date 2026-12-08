package sql

import "stury:lib/core/tape"
import "stury:lib/query"

// Compound set-operation execution (`UNION` and `UNION ALL`), supporting streaming execution
// with early `LIMIT` short-circuiting when no compound `ORDER BY` is present, and sorted
// materialization when compound `ORDER BY` is specified.

@(private = "file")
Union_Ctx :: struct {
	run:              ^Run,
	h:                ^query.Heap,
	lead_cols:        [dynamic]string,
	lead_cols_owned:  bool, // false when strings borrow `prog.arena`
	lead_key_vals:    [dynamic]query.Value,
	has_lead_cols:    bool,
	need_rename:      bool,
	dedup_active:     bool,
	seen:             Value_Set,
	ordered:          bool,
	order_by:         []Order_Item,
	out_rows:         [dynamic]Output_Row,
	emit:             Emit_Proc,
	data:             rawptr,
	is_root:          bool,
	has_offset:       bool,
	offset:           i64,
	has_limit:        bool,
	limit:            i64,
	emitted:          i64,
	skipped:          i64,
	steps_used:       u64,
	stop_limit:       bool,
	stop_max_outputs: bool,
	end_err:          Run_End,
	err_msg:          string,
}

@(private = "file")
union_remap_row :: proc(uc: ^Union_Ctx, val: query.Value) -> (out: query.Value, end: Run_End) {
	h := uc.h
	if query.type_of(val) != .Object {
		if uc.has_lead_cols && len(uc.lead_cols) != 1 {
			uc.err_msg = "UNION queries must have the same number of columns"
			return query.ABSENT, .Failed
		}
		return query.retain(val), .Done
	}

	ncols := query.length_of(h, val)
	if !uc.has_lead_cols {
		cur, cst := query.cursor_open(h, val)
		if cst != .Ok {
			return query.ABSENT, map_heap_end(h)
		}
		defer query.cursor_close(&cur)
		for {
			k, ev, more, nst := query.cursor_next(h, &cur)
			if nst != .Ok {
				query.release(h, k)
				query.release(h, ev)
				return query.ABSENT, map_heap_end(h)
			}
			if !more {
				break
			}
			ks, kerr := clone_str(query.text_of(k), query.heap_allocator(h))
			kv, kvst := query.text_value(h, query.text_of(k))
			query.release(h, k)
			query.release(h, ev)
			if kerr != nil || kvst != .Ok {
				delete(ks, query.heap_allocator(h))
				query.release(h, kv)
				uc.err_msg = "memory budget exceeded"
				return query.ABSENT, .Exceeded
			}
			if _, aerr := append(&uc.lead_cols, ks); aerr != nil {
				delete(ks, query.heap_allocator(h))
				query.release(h, kv)
				uc.err_msg = "memory budget exceeded"
				return query.ABSENT, .Exceeded
			}
			if _, aerr := append(&uc.lead_key_vals, kv); aerr != nil {
				query.release(h, kv)
				uc.err_msg = "memory budget exceeded"
				return query.ABSENT, .Exceeded
			}
		}
		uc.lead_cols_owned = true
		uc.has_lead_cols = true
		// The branch that just established `lead_cols` already has matching key names.
		uc.need_rename = false
		return query.retain(val), .Done
	}

	if ncols != len(uc.lead_cols) {
		uc.err_msg = "UNION queries must have the same number of columns"
		return query.ABSENT, .Failed
	}
	if !uc.need_rename {
		return query.retain(val), .Done
	}

	obj, ost := query.make_object(h, ncols)
	if ost != .Ok {
		return query.ABSENT, map_heap_end(h)
	}
	cur, cst := query.cursor_open(h, val)
	if cst != .Ok {
		query.release(h, obj)
		return query.ABSENT, map_heap_end(h)
	}
	defer query.cursor_close(&cur)
	ci := 0
	for {
		k, ev, more, nst := query.cursor_next(h, &cur)
		if nst != .Ok {
			query.release(h, k)
			query.release(h, ev)
			query.release(h, obj)
			return query.ABSENT, map_heap_end(h)
		}
		if !more {
			break
		}
		query.release(h, k)
		if ci >= len(uc.lead_key_vals) {
			query.release(h, ev)
			query.release(h, obj)
			uc.err_msg = "UNION queries must have the same number of columns"
			return query.ABSENT, .Failed
		}
		pst := query.object_put_fresh(h, &obj, query.retain(uc.lead_key_vals[ci]), ev)
		if pst != .Ok {
			query.release(h, obj)
			return query.ABSENT, map_heap_end(h)
		}
		ci += 1
	}
	return obj, .Done
}

@(private = "file")
union_eval_order_keys :: proc(uc: ^Union_Ctx, row: query.Value) -> (keys: []query.Value, end: Run_End) {
	h := uc.h
	alloc := query.heap_allocator(h)
	ks, kerr := make([]query.Value, len(uc.order_by), alloc)
	if kerr != nil {
		uc.err_msg = "memory budget exceeded"
		return nil, .Exceeded
	}
	for oi, ki in uc.order_by {
		v: query.Value = query.NULL
		if oi.ordinal > 0 {
			idx := oi.ordinal - 1
			if uc.has_lead_cols && idx >= len(uc.lead_cols) {
				for j in 0 ..< ki { query.release(h, ks[j]) }
				delete(ks, alloc)
				uc.err_msg = "ORDER BY ordinal is out of range"
				return nil, .Failed
			}
			if idx < len(uc.lead_cols) && query.type_of(row) == .Object {
				mv, mst := query.member(h, row, uc.lead_cols[idx])
				if mst != .Ok {
					for j in 0 ..< ki { query.release(h, ks[j]) }
					delete(ks, alloc)
					return nil, map_heap_end(h)
				}
				if mv.kind != .Absent {
					v = mv
				}
			}
		} else if oi.expr != nil && len(oi.expr.steps) == 1 {
			if nm, is_nm := oi.expr.steps[0].(tape.Name); is_nm && query.type_of(row) == .Object {
				target := string(nm)
				mv, mst := query.member(h, row, target)
				if mst != .Ok {
					for j in 0 ..< ki { query.release(h, ks[j]) }
					delete(ks, alloc)
					return nil, map_heap_end(h)
				}
				if mv.kind == .Absent {
					// Case-insensitive fallback over `lead_cols`, matching non-star SQL resolution.
					for lc in uc.lead_cols {
						if ascii_eq_fold(lc, target) {
							mv2, mst2 := query.member(h, row, lc)
							if mst2 != .Ok {
								for j in 0 ..< ki { query.release(h, ks[j]) }
								delete(ks, alloc)
								return nil, map_heap_end(h)
							}
							mv = mv2
							break
						}
					}
				}
				if mv.kind != .Absent {
					v = mv
				}
			}
		}
		dv, dst := query.detach_borrowed(h, v)
		query.release(h, v)
		if dst != .Ok {
			for j in 0 ..< ki { query.release(h, ks[j]) }
			delete(ks, alloc)
			return nil, map_heap_end(h)
		}
		ks[ki] = dv
	}
	return ks, .Done
}

@(private = "file")
union_row_emit :: proc(data: rawptr, val: query.Value) -> bool {
	uc := (^Union_Ctx)(data)
	h := uc.h
	defer query.release(h, val)
	uc.steps_used += 1
	if uc.run.opts.budget.steps > 0 && uc.steps_used > uc.run.opts.budget.steps {
		uc.err_msg = "step budget or cancellation limit exceeded"
		uc.end_err = .Exceeded
		return false
	}

	row, rend := union_remap_row(uc, val)
	if rend != .Done {
		uc.end_err = rend
		return false
	}

	if uc.dedup_active {
		// `uc.seen` is destroyed before `exec_union_stmt` returns, and every backing doc in `run.aux` /
		// detached `run.main_rows` outlives `exec_union_stmt`, so retaining avoids deep-cloning every row.
		added, st := value_set_insert(&uc.seen, row, detach = false)
		if st != .Ok {
			query.release(h, row)
			uc.end_err = map_heap_end(h)
			return false
		}
		if !added {
			query.release(h, row)
			return true
		}
	}

	if uc.ordered {
		keys, kend := union_eval_order_keys(uc, row)
		if kend != .Done {
			query.release(h, row)
			uc.end_err = kend
			return false
		}
		if _, aerr := append(&uc.out_rows, Output_Row{val = row, keys = keys, orig_idx = len(uc.out_rows)}); aerr != nil {
			query.release(h, row)
			for k in keys { query.release(h, k) }
			delete(keys, query.heap_allocator(h))
			uc.err_msg = "memory budget exceeded"
			uc.end_err = .Exceeded
			return false
		}
		return true
	}

	// Streaming path: apply compound OFFSET / LIMIT directly with early short-circuit.
	if uc.has_offset && uc.skipped < uc.offset {
		uc.skipped += 1
		query.release(h, row)
		return true
	}
	if uc.has_limit && uc.emitted >= uc.limit {
		query.release(h, row)
		uc.stop_limit = true
		return false
	}
	uc.emitted += 1
	ok := uc.emit(uc.data, row)
	if !ok {
		return false
	}
	if uc.has_limit && uc.emitted >= uc.limit {
		uc.stop_limit = true
		return false
	}
	if uc.is_root && uc.run.opts.max_outputs > 0 && u64(uc.emitted) >= uc.run.opts.max_outputs {
		uc.stop_max_outputs = true
		return false
	}
	return true
}

@(private = "file")
branch_matches_lead_cols :: proc "contextless" (stmt: ^Select_Stmt, lead_cols: []string) -> bool {
	if len(stmt.items) != len(lead_cols) {
		return false
	}
	for item, i in stmt.items {
		if item.kind != .Expr || item.alias != lead_cols[i] {
			return false
		}
	}
	return true
}

@(private)
exec_union_stmt :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	local_ctes: []Cte_Table,
	outer_rows: []query.Value,
	emit: Emit_Proc,
	data: rawptr,
) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	is_root := s == run.prog.stmt

	// Left-to-right SQL set-op semantics: `(A UNION_op1 B) UNION_op2 C ...`
	// Since UNION is associative & idempotent over earlier results, all branches up to and
	// including the last `.Union` branch deduplicate through one `Value_Set`; any trailing
	// `.Union_All` branches after `last_union_branch` bypass deduplication.
	last_union_branch := -1
	for br, bi in s.set_branches {
		if br.op == .Union {
			last_union_branch = bi + 1
		}
	}

	eff_set_limit := s.set_limit
	if s.has_set_limit {
		v, ok := resolve_limit_param_val(&run.ec, s.set_limit_param, s.set_limit, true)
		if !ok {
			run.err_msg = run.ec.err_msg
			return .Failed
		}
		eff_set_limit = v
	}
	eff_set_offset := s.set_offset
	if s.has_set_offset {
		v, ok := resolve_limit_param_val(&run.ec, s.set_offset_param, s.set_offset, false)
		if !ok {
			run.err_msg = run.ec.err_msg
			return .Failed
		}
		eff_set_offset = v
	}

	uc := Union_Ctx{
		run        = run,
		h          = h,
		ordered    = len(s.set_order_by) > 0,
		order_by   = s.set_order_by,
		emit       = emit,
		data       = data,
		is_root    = is_root,
		has_offset = s.has_set_offset,
		offset     = eff_set_offset,
		has_limit  = s.has_set_limit,
		limit      = eff_set_limit,
	}
	uc.lead_cols.allocator = alloc
	uc.lead_key_vals.allocator = alloc
	uc.out_rows.allocator = alloc
	if last_union_branch >= 0 {
		value_set_init(&uc.seen, h)
	}
	defer {
		if uc.lead_cols_owned {
			for cname in uc.lead_cols {
				delete(cname, alloc)
			}
		}
		delete(uc.lead_cols)
		for kv in uc.lead_key_vals {
			query.release(h, kv)
		}
		delete(uc.lead_key_vals)
		value_set_destroy(&uc.seen)
		for &orow in uc.out_rows {
			query.release(h, orow.val)
			for k in orow.keys { query.release(h, k) }
			delete(orow.keys, alloc)
		}
		delete(uc.out_rows)
	}

	// Pre-populate `lead_cols` and borrowed `lead_key_vals` when lead branch has no `*`/`t.*`.
	lead_has_star := false
	for item in s.items {
		if item.kind != .Expr {
			lead_has_star = true
			break
		}
	}
	if !lead_has_star && len(s.items) > 0 {
		if reserve(&uc.lead_cols, len(s.items)) != nil || reserve(&uc.lead_key_vals, len(s.items)) != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		for item in s.items {
			append(&uc.lead_cols, item.alias)
			append(&uc.lead_key_vals, query.text_borrowed(item.alias))
		}
		uc.has_lead_cols = true
	}

	// Execute branch 0 (lead `s`, with `set_branches` temporarily detached via shallow copy)
	// followed by each `s.set_branches[i]`.
	lead_single := s^
	lead_single.set_branches = nil
	lead_single.set_order_by = nil
	lead_single.has_set_limit = false
	lead_single.has_set_offset = false
	lead_single.ctes = nil // CTEs already materialized in `local_ctes`

	total_branches := 1 + len(s.set_branches)
	for bi in 0 ..< total_branches {
		if uc.stop_limit || uc.stop_max_outputs {
			break
		}
		if !uc.ordered && uc.has_limit && uc.limit == 0 {
			break
		}
		br_stmt := &lead_single if bi == 0 else s.set_branches[bi - 1].stmt
		uc.dedup_active = bi <= last_union_branch
		uc.need_rename = bi > 0 && (!uc.has_lead_cols || !branch_matches_lead_cols(br_stmt, uc.lead_cols[:]))

		bend := exec_materialized_stmt(run, br_stmt, local_ctes, outer_rows, union_row_emit, &uc)
		if uc.err_msg != "" {
			run.err_msg = uc.err_msg
		}
		if uc.end_err != .Done {
			return uc.end_err
		}
		if uc.stop_max_outputs {
			return .Stopped
		}
		if uc.stop_limit {
			return .Done
		}
		if bend == .Stopped {
			return .Stopped
		}
		if bend != .Done {
			return bend
		}
	}

	if uc.ordered {
		order_stub := Select_Stmt{
			order_by   = s.set_order_by,
			limit      = uc.limit,
			has_limit  = uc.has_limit,
			offset     = uc.offset,
			has_offset = uc.has_offset,
		}
		if !is_root {
			sub := Run{
				prog       = run.prog,
				h          = h,
				opts       = run.opts,
				ec         = run.ec,
				eff_limit  = uc.limit,
				eff_offset = uc.offset,
			}
			sub.opts.max_outputs = 0
			fend := finalize_output_rows(&sub, &order_stub, &uc.out_rows, emit, data)
			run.ec = sub.ec
			if sub.err_msg != "" {
				run.err_msg = sub.err_msg
			}
			return fend
		}
		prev_lim, prev_off := run.eff_limit, run.eff_offset
		run.eff_limit, run.eff_offset = uc.limit, uc.offset
		defer { run.eff_limit, run.eff_offset = prev_lim, prev_off }
		return finalize_output_rows(run, &order_stub, &uc.out_rows, emit, data)
	}
	return .Done
}
