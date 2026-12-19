package sql

import "core:math"
import "stury:lib/query"

// Window function evaluator (`OVER ([PARTITION BY ...] [ORDER BY ...] [ROWS|RANGE ...])`):
// supports ranking (`ROW_NUMBER`, `RANK`, `DENSE_RANK`, `PERCENT_RANK`, `CUME_DIST`, `NTILE`),
// offset/value (`LAG`, `LEAD`, `FIRST_VALUE`, `LAST_VALUE`, `NTH_VALUE`),
// and aggregate-over-window (`SUM`, `COUNT`, `AVG`, `MIN`, `MAX`, `ARRAY_AGG`, `STRING_AGG`, `MEDIAN`).

@(private)
Win_Row_Input :: struct {
	tuple:    []query.Value,
	agg_vals: []query.Value,
}

@(private = "file")
eval_win_nonneg_int :: proc(ec: ^Eval_Ctx, e: ^Expr, err_msg: string) -> (val: i64, is_null: bool, ok: bool) {
	v, vok := eval_expr(ec, e)
	if !vok {
		return 0, false, false
	}
	defer query.release(ec.h, v)
	if is_sql_null(v) {
		return 0, true, true
	}
	if query.type_of(v) != .Number {
		_, _ = ec_fail(ec, .Failed, err_msg)
		return 0, false, false
	}
	if iv, iok := query.as_exact_i64(v); iok && iv >= 0 {
		return iv, false, true
	}
	f := query.as_f64(v)
	if !math.is_nan(f) && !math.is_inf(f, 0) && f >= 0 && math.trunc(f) == f && f < 9223372036854775808.0 {
		return i64(f), false, true
	}
	_, _ = ec_fail(ec, .Failed, err_msg)
	return 0, false, false
}

@(private = "file")
eval_win_pos_int :: proc(ec: ^Eval_Ctx, e: ^Expr, err_msg: string) -> (val: i64, is_null: bool, ok: bool) {
	v, is_n, vok := eval_win_nonneg_int(ec, e, err_msg)
	if !vok {
		return 0, false, false
	}
	if is_n {
		return 0, true, true
	}
	if v <= 0 {
		_, _ = ec_fail(ec, .Failed, err_msg)
		return 0, false, false
	}
	return v, false, true
}

@(private = "file")
eval_win_nonneg_num :: proc(ec: ^Eval_Ctx, e: ^Expr, err_msg: string) -> (val: query.Value, is_null: bool, ok: bool) {
	v, vok := eval_expr(ec, e)
	if !vok {
		return query.ABSENT, false, false
	}
	if is_sql_null(v) {
		query.release(ec.h, v)
		return query.NULL, true, true
	}
	if query.type_of(v) != .Number || query.is_nan_value(v) {
		query.release(ec.h, v)
		_, _ = ec_fail(ec, .Failed, err_msg)
		return query.ABSENT, false, false
	}
	if query.compare_numbers(ec.h, v, query.int_value(0)) < 0 {
		query.release(ec.h, v)
		_, _ = ec_fail(ec, .Failed, err_msg)
		return query.ABSENT, false, false
	}
	return v, false, true
}

@(private = "file")
win_effective_frame :: proc "contextless" (over: ^Window_Spec) -> (mode: Frame_Mode, start, end: Frame_Bound) {
	if over.has_frame {
		return over.frame_mode, over.frame_start, over.frame_end
	}
	if len(over.order_by) > 0 {
		return .Range, {kind = .Unbounded_Preceding}, {kind = .Current_Row}
	}
	return .Rows, {kind = .Unbounded_Preceding}, {kind = .Unbounded_Following}
}

@(private = "file")
eval_rows_bound :: proc(run: ^Run, bound: Frame_Bound, i, P: int, is_start: bool) -> (idx: i64, end_res: query.Run_End) {
	switch bound.kind {
	case .Unbounded_Preceding:
		return 0 if is_start else -1, .Done
	case .Unbounded_Following:
		return i64(P) if is_start else i64(P - 1), .Done
	case .Current_Row:
		return i64(i), .Done
	case .Preceding:
		n, is_n, ok := eval_win_nonneg_int(&run.ec, bound.expr, "window frame offset must be a non-negative integer")
		if !ok { return 0, run.ec.end }
		if is_n {
			run.err_msg = "window frame offset must not be null"
			return 0, .Failed
		}
		if n > i64(i) { return -1, .Done }
		return i64(i) - n, .Done
	case .Following:
		n, is_n, ok := eval_win_nonneg_int(&run.ec, bound.expr, "window frame offset must be a non-negative integer")
		if !ok { return 0, run.ec.end }
		if is_n {
			run.err_msg = "window frame offset must not be null"
			return 0, .Failed
		}
		if n >= i64(P - i) { return i64(P), .Done }
		return i64(i) + n, .Done
	}
	return 0, .Done
}

// Binary-searches `part` (sorted by `over.order_by[0]`) for a `RANGE` offset frame bound.
// Caller precondition: `len(over.order_by) == 1` (enforced by `validate_window_frame`).
@(private = "file")
eval_range_bound :: proc(
	run: ^Run,
	over: ^Window_Spec,
	bound: Frame_Bound,
	is_start: bool,
	part: []int,
	ord_keys: [][]query.Value,
	peer_start, peer_end: []int,
	i: int,
) -> (idx: int, end_res: query.Run_End) {
	P := len(part)
	h := run.h
	switch bound.kind {
	case .Unbounded_Preceding:
		return 0 if is_start else -1, .Done
	case .Unbounded_Following:
		return P if is_start else P - 1, .Done
	case .Current_Row:
		return peer_start[i] if is_start else peer_end[i], .Done
	case .Preceding, .Following:
	}

	off_v, is_n, ok := eval_win_nonneg_num(&run.ec, bound.expr, "RANGE frame offset must be a non-negative number")
	if !ok { return 0, run.ec.end }
	defer query.release(h, off_v)
	if is_n {
		run.err_msg = "window frame offset must not be null"
		return 0, .Failed
	}

	cur_k := ord_keys[part[i]][0]
	if is_sql_null(cur_k) || query.is_nan_value(cur_k) {
		return peer_start[i] if is_start else peer_end[i], .Done
	}
	if query.type_of(cur_k) != .Number {
		run.err_msg = "RANGE offset frame requires a numeric ORDER BY expression"
		return 0, .Failed
	}

	oi := over.order_by[0]
	// ASC PRECEDING -> cur - off; ASC FOLLOWING -> cur + off; DESC flips sign.
	add_sign := (bound.kind == .Following) != oi.desc
	bound_v: query.Value
	bst: query.Status
	if add_sign {
		bound_v, bst = query.num_add(h, cur_k, off_v)
	} else {
		bound_v, bst = query.num_sub(h, cur_k, off_v)
	}
	if bst != .Ok { return 0, map_heap_end(h) }
	defer query.release(h, bound_v)
	if query.is_nan_value(bound_v) {
		return peer_start[i] if is_start else peer_end[i], .Done
	}

	// `part` is sorted by `sql_order_compare(..., oi.desc, oi.nulls_first)`, so NULLs
	// naturally order at -inf (`nf == true`) or +inf (`nf == false`) under the same comparator.
	lo_b, hi_b := 0, P
	for lo_b < hi_b {
		if !tick_step(&run.ec) { return 0, run.ec.end }
		mid := lo_b + (hi_b - lo_b) / 2
		c, cst := sql_order_compare(h, ord_keys[part[mid]][0], bound_v, oi.desc, oi.nulls_first)
		if cst != .Ok { return 0, map_heap_end(h) }
		if (is_start && c < 0) || (!is_start && c <= 0) {
			lo_b = mid + 1
		} else {
			hi_b = mid
		}
	}
	return lo_b if is_start else lo_b - 1, .Done
}

// Precondition: when `mode == .Range` and either bound is `.Preceding`/`.Following`,
// `len(over.order_by) == 1` (enforced at compile time by `validate_window_frame`).
@(private = "file")
compute_frame_bounds :: proc(
	run: ^Run,
	over: ^Window_Spec,
	mode: Frame_Mode,
	fstart, fend: Frame_Bound,
	part: []int,
	ord_keys: [][]query.Value,
	peer_start, peer_end: []int,
	i: int,
) -> (lo, hi: int, end_res: query.Run_End) {
	P := len(part)
	if mode == .Rows {
		lo_i, s_end := eval_rows_bound(run, fstart, i, P, is_start = true)
		if s_end != .Done { return 0, -1, s_end }
		hi_i, e_end := eval_rows_bound(run, fend, i, P, is_start = false)
		if e_end != .Done { return 0, -1, e_end }
		if lo_i < 0 { lo_i = 0 }
		if hi_i >= i64(P) { hi_i = i64(P - 1) }
		if lo_i > hi_i {
			return 1, 0, .Done
		}
		return int(lo_i), int(hi_i), .Done
	}

	s_lo, s_end := eval_range_bound(run, over, fstart, true, part, ord_keys, peer_start, peer_end, i)
	if s_end != .Done { return 0, -1, s_end }
	e_hi, e_end := eval_range_bound(run, over, fend, false, part, ord_keys, peer_start, peer_end, i)
	if e_end != .Done { return 0, -1, e_end }
	if s_lo > e_hi {
		return 1, 0, .Done
	}
	return s_lo, e_hi, .Done
}

@(private = "file")
win_sort_compare :: proc(
	run: ^Run,
	over: ^Window_Spec,
	part_keys: [][]query.Value,
	ord_keys: [][]query.Value,
	a_idx, b_idx: int,
) -> (cmp: int, end: query.Run_End) {
	if !tick_step(&run.ec) {
		return 0, run.ec.end
	}
	h := run.h
	for pk in 0 ..< len(over.partition_by) {
		c, st := sql_order_compare(h, part_keys[a_idx][pk], part_keys[b_idx][pk], desc = false, nulls_first = true)
		if st != .Ok {
			return 0, map_heap_end(h)
		}
		if c != 0 {
			return c, .Done
		}
	}
	for oi, ok in over.order_by {
		c, st := sql_order_compare(h, ord_keys[a_idx][ok], ord_keys[b_idx][ok], oi.desc, oi.nulls_first)
		if st != .Ok {
			return 0, map_heap_end(h)
		}
		if c != 0 {
			return c, .Done
		}
	}
	return 0, .Done
}

@(private = "file")
win_rows_are_peers :: proc(
	h: ^query.Heap,
	over: ^Window_Spec,
	ord_keys: [][]query.Value,
	a_idx, b_idx: int,
) -> (peers: bool, st: query.Status) {
	for oi, k in over.order_by {
		c, cst := sql_order_compare(h, ord_keys[a_idx][k], ord_keys[b_idx][k], oi.desc, oi.nulls_first)
		if cst != .Ok {
			return false, cst
		}
		if c != 0 {
			return false, .Ok
		}
	}
	return true, .Ok
}

@(private = "file")
win_build_agg_spec :: proc "contextless" (spec: Win_Call_Spec) -> Agg_Spec {
	aspec := Agg_Spec{is_distinct = spec.is_distinct, filter = spec.filter}
	#partial switch spec.func_kind {
	case .Count:
		if spec.star {
			aspec.kind = .Count_Star
		} else {
			aspec.kind = .Count
			aspec.arg = spec.args[0]
		}
	case .Sum:         aspec.kind, aspec.arg = .Sum, spec.args[0]
	case .Avg:         aspec.kind, aspec.arg = .Avg, spec.args[0]
	case .Min:         aspec.kind, aspec.arg = .Min, spec.args[0]
	case .Max:         aspec.kind, aspec.arg = .Max, spec.args[0]
	case .Array_Agg:   aspec.kind, aspec.arg = .Array_Agg, spec.args[0]
	case .String_Agg:  aspec.kind, aspec.arg, aspec.delim = .String_Agg, spec.args[0], spec.args[1]
	case .Median:      aspec.kind, aspec.arg = .Median, spec.args[0]
	case .Stddev_Samp: aspec.kind, aspec.arg = .Stddev_Samp, spec.args[0]
	case .Stddev_Pop:  aspec.kind, aspec.arg = .Stddev_Pop, spec.args[0]
	case .Var_Samp:    aspec.kind, aspec.arg = .Var_Samp, spec.args[0]
	case .Var_Pop:     aspec.kind, aspec.arg = .Var_Pop, spec.args[0]
	case .Quantile:    aspec.kind, aspec.arg, aspec.delim = .Quantile, spec.args[0], spec.args[1]
	}
	return aspec
}

@(private = "file")
eval_win_agg_partition :: proc(
	run: ^Run,
	spec: Win_Call_Spec,
	wi: int,
	inputs: []Win_Row_Input,
	part: []int,
	ord_keys: [][]query.Value,
	peer_start, peer_end: []int,
	out_vals: [][]query.Value,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	P := len(part)
	aspec := win_build_agg_spec(spec)

	// Pre-evaluate aggregate arguments once per row in the partition.
	arg_vals, aerr := make([]query.Value, P, alloc)
	if aerr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	delim_vals: []query.Value
	if aspec.kind == .String_Agg || aspec.kind == .Quantile {
		dv, derr := make([]query.Value, P, alloc)
		if derr != nil {
			delete(arg_vals, alloc)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		delim_vals = dv
	}
	skip_vals: []bool
	if aspec.filter != nil {
		sv, serr := make([]bool, P, alloc)
		if serr != nil {
			delete(arg_vals, alloc)
			delete(delim_vals, alloc)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		skip_vals = sv
	}
	filled := 0
	defer {
		for j in 0 ..< filled {
			query.release(h, arg_vals[j])
			if delim_vals != nil {
				query.release(h, delim_vals[j])
			}
		}
		delete(arg_vals, alloc)
		delete(delim_vals, alloc)
		delete(skip_vals, alloc)
	}

	for j in 0 ..< P {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		arg_vals[j] = query.ABSENT
		if delim_vals != nil { delim_vals[j] = query.ABSENT }
		filled = j + 1
		ri := part[j]
		run.ec.rows = inputs[ri].tuple
		run.ec.agg_vals = inputs[ri].agg_vals
		run.ec.select_vals = nil
		run.ec.win_vals = nil
		if aspec.filter != nil {
			fv, fok := eval_expr(&run.ec, aspec.filter)
			if !fok { return run.ec.end }
			keep := fv.kind == .True
			query.release(h, fv)
			if !keep {
				skip_vals[j] = true
				continue
			}
		}
		if aspec.kind == .Count_Star {
			continue
		}
		av, aok := eval_expr(&run.ec, aspec.arg)
		if !aok {
			return run.ec.end
		}
		if aspec.kind == .Array_Agg {
			arg_vals[j] = query.NULL if av.kind == .Absent else av
			continue
		}
		if is_sql_null(av) {
			arg_vals[j] = av
			continue
		}
		if (aspec.kind == .Sum || aspec.kind == .Avg || aspec.kind == .Median ||
		    aspec.kind == .Stddev_Samp || aspec.kind == .Stddev_Pop ||
		    aspec.kind == .Var_Samp || aspec.kind == .Var_Pop || aspec.kind == .Quantile) && query.type_of(av) != .Number {
			query.release(h, av)
			run.err_msg = "numeric aggregate requires numeric values"
			return .Failed
		}
		if aspec.kind == .Quantile {
			pv, pok := eval_expr(&run.ec, aspec.delim)
			if !pok { query.release(h, av); return run.ec.end }
			if is_sql_null(pv) || query.type_of(pv) != .Number {
				query.release(h, pv); query.release(h, av)
				run.err_msg = "QUANTILE requires a numeric fraction in [0, 1]"
				return .Failed
			}
			pf := query.as_f64(pv)
			query.release(h, pv)
			if !(pf >= 0 && pf <= 1) {
				query.release(h, av)
				run.err_msg = "QUANTILE fraction must be between 0 and 1"
				return .Failed
			}
			delim_vals[j] = query.double_value(pf)
		}
		if aspec.kind == .String_Agg {
			tv, tok := value_to_text(&run.ec, av)
			query.release(h, av)
			if !tok { return run.ec.end }
			arg_vals[j] = tv
			dv, dok := eval_expr(&run.ec, aspec.delim)
			if !dok { return run.ec.end }
			if is_sql_null(dv) {
				delim_vals[j] = dv
			} else {
				dtv, dtok := value_to_text(&run.ec, dv)
				query.release(h, dv)
				if !dtok { return run.ec.end }
				delim_vals[j] = dtv
			}
			continue
		}
		arg_vals[j] = av
	}

	fmode, fstart, fend := win_effective_frame(spec.over)

	// Fast path 1: full partition (`UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING`).
	if fstart.kind == .Unbounded_Preceding && fend.kind == .Unbounded_Following {
		acc := Agg_Acc{spec = aspec}
		if aspec.is_distinct { query.value_set_init(&acc.distinct_set, h) }
		defer destroy_agg_acc(h, &acc)
		for j in 0 ..< P {
			if !tick_step(&run.ec) { return run.ec.end }
			if skip_vals != nil && skip_vals[j] { continue }
			dv := delim_vals[j] if delim_vals != nil else query.ABSENT
			if uend := update_agg_acc(run, &acc, arg_vals[j], dv); uend != .Done {
				return uend
			}
		}
		res, fend_r := finalize_agg_acc(run, &acc)
		if fend_r != .Done { return fend_r }
		defer query.release(h, res)
		for j in 0 ..< P {
			out_vals[part[j]][wi] = query.retain(res)
		}
		return .Done
	}

	// Fast path 2: cumulative `UNBOUNDED PRECEDING AND CURRENT ROW` for non-destructive algebraic aggs.
	can_running := fstart.kind == .Unbounded_Preceding && fend.kind == .Current_Row &&
		!aspec.is_distinct &&
		(aspec.kind == .Count_Star || aspec.kind == .Count || aspec.kind == .Sum || aspec.kind == .Avg || aspec.kind == .Min || aspec.kind == .Max)
	if can_running {
		acc := Agg_Acc{spec = aspec}
		defer destroy_agg_acc(h, &acc)
		fed := 0
		for i in 0 ..< P {
			if !tick_step(&run.ec) { return run.ec.end }
			target_hi := i if fmode == .Rows else peer_end[i]
			for fed <= target_hi {
				if skip_vals == nil || !skip_vals[fed] {
					if uend := update_agg_acc(run, &acc, arg_vals[fed], query.ABSENT); uend != .Done {
						return uend
					}
				}
				fed += 1
			}
			res, fend_r := finalize_agg_acc(run, &acc)
			if fend_r != .Done { return fend_r }
			out_vals[part[i]][wi] = res
		}
		return .Done
	}

	// General sliding frame path.
	for i in 0 ..< P {
		if !tick_step(&run.ec) { return run.ec.end }
		ri := part[i]
		run.ec.rows = inputs[ri].tuple
		run.ec.agg_vals = inputs[ri].agg_vals
		run.ec.select_vals = nil
		run.ec.win_vals = nil
		lo, hi, bend := compute_frame_bounds(run, spec.over, fmode, fstart, fend, part, ord_keys, peer_start, peer_end, i)
		if bend != .Done { return bend }
		acc := Agg_Acc{spec = aspec}
		if aspec.is_distinct { query.value_set_init(&acc.distinct_set, h) }
		for j := lo; j <= hi; j += 1 {
			if !tick_step(&run.ec) {
				destroy_agg_acc(h, &acc)
				return run.ec.end
			}
			if skip_vals != nil && skip_vals[j] { continue }
			dv := delim_vals[j] if delim_vals != nil else query.ABSENT
			if uend := update_agg_acc(run, &acc, arg_vals[j], dv); uend != .Done {
				destroy_agg_acc(h, &acc)
				return uend
			}
		}
		res, fend_r := finalize_agg_acc(run, &acc)
		destroy_agg_acc(h, &acc)
		if fend_r != .Done { return fend_r }
		out_vals[ri][wi] = res
	}
	return .Done
}

@(private = "file")
eval_one_window :: proc(
	run: ^Run,
	spec: Win_Call_Spec,
	wi: int,
	inputs: []Win_Row_Input,
	out_vals: [][]query.Value,
) -> query.Run_End {
	n := len(inputs)
	if n == 0 {
		return .Done
	}
	h := run.h
	alloc := query.heap_allocator(h)
	over := spec.over
	n_part := len(over.partition_by)
	n_ord := len(over.order_by)

	part_keys: [][]query.Value
	ord_keys: [][]query.Value
	if n_part > 0 {
		pk, perr := make([][]query.Value, n, alloc)
		if perr != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
		part_keys = pk
	}
	if n_ord > 0 {
		ok_s, oerr := make([][]query.Value, n, alloc)
		if oerr != nil {
			delete(part_keys, alloc)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		ord_keys = ok_s
	}
	defer {
		for ks in part_keys {
			for v in ks { query.release(h, v) }
			delete(ks, alloc)
		}
		delete(part_keys, alloc)
		for ks in ord_keys {
			for v in ks { query.release(h, v) }
			delete(ks, alloc)
		}
		delete(ord_keys, alloc)
	}

	// Evaluate partition and order keys for every input row.
	for ri in 0 ..< n {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		run.ec.rows = inputs[ri].tuple
		run.ec.agg_vals = inputs[ri].agg_vals
		run.ec.select_vals = nil
		run.ec.win_vals = nil
		if n_part > 0 {
			ks, kerr := make([]query.Value, n_part, alloc)
			if kerr != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
			part_keys[ri] = ks
			for pe, k in over.partition_by {
				kv, kok := eval_expr(&run.ec, pe)
				if !kok { return run.ec.end }
				ks[k] = query.NULL if kv.kind == .Absent else kv
			}
		}
		if n_ord > 0 {
			ks, kerr := make([]query.Value, n_ord, alloc)
			if kerr != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
			ord_keys[ri] = ks
			for oi, k in over.order_by {
				kv, kok := eval_expr(&run.ec, oi.expr)
				if !kok { return run.ec.end }
				ks[k] = query.NULL if kv.kind == .Absent else kv
			}
		}
	}

	// Build and stably sort row indices by `(partition_by..., order_by...)`.
	order, oerr1 := make([]int, n, alloc)
	if oerr1 != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
	defer delete(order, alloc)
	for i in 0 ..< n {
		order[i] = i
	}
	if (n_part > 0 || n_ord > 0) && n > 1 {
		Win_Sort_Ctx :: struct {
			run:       ^Run,
			over:      ^Window_Spec,
			part_keys: [][]query.Value,
			ord_keys:  [][]query.Value,
		}
		wctx := Win_Sort_Ctx{run = run, over = over, part_keys = part_keys, ord_keys = ord_keys}
		cmp :: proc(raw: rawptr, a, b: int) -> (int, query.Run_End) {
			c := (^Win_Sort_Ctx)(raw)
			return win_sort_compare(c.run, c.over, c.part_keys, c.ord_keys, a, b)
		}
		if send := merge_sort_indices(run, order, &wctx, cmp); send != .Done {
			return send
		}
	}

	peer_start, ps_err := make([]int, n, alloc)
	peer_end, pe_err := make([]int, n, alloc)
	if ps_err != nil || pe_err != nil {
		delete(peer_start, alloc)
		delete(peer_end, alloc)
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		delete(peer_start, alloc)
		delete(peer_end, alloc)
	}

	// Process each contiguous partition `[p_lo, p_hi)`.
	p_lo := 0
	for p_lo < n {
		p_hi := p_lo + 1
		if n_part == 0 {
			p_hi = n
		} else {
			for p_hi < n {
				eq, eq_st := keys_equal(h, part_keys[order[p_lo]], part_keys[order[p_hi]])
				if eq_st != .Ok { return map_heap_end(h) }
				if !eq { break }
				p_hi += 1
			}
		}

		part := order[p_lo:p_hi]
		P := len(part)
		ps := peer_start[:P]
		pe := peer_end[:P]
		if n_ord == 0 {
			for i in 0 ..< P {
				ps[i] = 0
				pe[i] = P - 1
			}
		} else {
			g_lo := 0
			for g_lo < P {
				g_hi := g_lo + 1
				for g_hi < P {
					same, pst := win_rows_are_peers(h, over, ord_keys, part[g_lo], part[g_hi])
					if pst != .Ok { return map_heap_end(h) }
					if !same { break }
					g_hi += 1
				}
				for k in g_lo ..< g_hi {
					ps[k] = g_lo
					pe[k] = g_hi - 1
				}
				g_lo = g_hi
			}
		}

		if is_agg_func(spec.func_kind) {
			if aend := eval_win_agg_partition(run, spec, wi, inputs, part, ord_keys, ps, pe, out_vals); aend != .Done {
				return aend
			}
			p_lo = p_hi
			continue
		}

		#partial switch spec.func_kind {
		case .Row_Number:
			for i in 0 ..< P {
				out_vals[part[i]][wi] = query.int_value(i64(i + 1))
			}

		case .Rank:
			for i in 0 ..< P {
				out_vals[part[i]][wi] = query.int_value(i64(ps[i] + 1))
			}

		case .Dense_Rank:
			dr := i64(0)
			for i in 0 ..< P {
				if i == ps[i] {
					dr += 1
				}
				out_vals[part[i]][wi] = query.int_value(dr)
			}

		case .Percent_Rank:
			if P <= 1 {
				for i in 0 ..< P {
					out_vals[part[i]][wi] = query.double_value(0.0)
				}
			} else {
				denom := f64(P - 1)
				for i in 0 ..< P {
					out_vals[part[i]][wi] = query.double_value(f64(ps[i]) / denom)
				}
			}

		case .Cume_Dist:
			denom := f64(P)
			for i in 0 ..< P {
				out_vals[part[i]][wi] = query.double_value(f64(pe[i] + 1) / denom)
			}

		case .Ntile:
			for i in 0 ..< P {
				if !tick_step(&run.ec) { return run.ec.end }
				ri := part[i]
				run.ec.rows = inputs[ri].tuple
				run.ec.agg_vals = inputs[ri].agg_vals
				run.ec.select_vals = nil
				run.ec.win_vals = nil
				nb, is_n, ok := eval_win_pos_int(&run.ec, spec.args[0], "NTILE argument must be a positive integer")
				if !ok { return run.ec.end }
				if is_n {
					out_vals[ri][wi] = query.NULL
					continue
				}
				p64 := i64(P)
				base := p64 / nb
				rem := p64 % nb
				bucket: i64
				if i64(i) < rem * (base + 1) {
					bucket = i64(i) / (base + 1) + 1
				} else {
					bucket = rem + (i64(i) - rem * (base + 1)) / base + 1
				}
				out_vals[ri][wi] = query.int_value(bucket)
			}

		case .Lag, .Lead:
			is_lag := spec.func_kind == .Lag
			for i in 0 ..< P {
				if !tick_step(&run.ec) { return run.ec.end }
				ri := part[i]
				run.ec.rows = inputs[ri].tuple
				run.ec.agg_vals = inputs[ri].agg_vals
				run.ec.select_vals = nil
				run.ec.win_vals = nil
				off := i64(1)
				off_null := false
				if len(spec.args) >= 2 {
					ov, is_n, ok := eval_win_nonneg_int(&run.ec, spec.args[1], "LAG/LEAD offset must be a non-negative integer")
					if !ok { return run.ec.end }
					off = ov
					off_null = is_n
				}
				if off_null {
					out_vals[ri][wi] = query.NULL
					continue
				}
				in_bounds := (off <= i64(i)) if is_lag else (off < i64(P - i))
				if !in_bounds {
					if len(spec.args) >= 3 {
						dv, dok := eval_expr(&run.ec, spec.args[2])
						if !dok { return run.ec.end }
						out_vals[ri][wi] = query.NULL if dv.kind == .Absent else dv
					} else {
						out_vals[ri][wi] = query.NULL
					}
				} else {
					target := (i - int(off)) if is_lag else (i + int(off))
					tri := part[target]
					run.ec.rows = inputs[tri].tuple
					run.ec.agg_vals = inputs[tri].agg_vals
					v, vok := eval_expr(&run.ec, spec.args[0])
					if !vok { return run.ec.end }
					out_vals[ri][wi] = query.NULL if v.kind == .Absent else v
				}
			}

		case .First_Value, .Last_Value, .Nth_Value:
			fmode, fstart, fend := win_effective_frame(over)
			for i in 0 ..< P {
				if !tick_step(&run.ec) { return run.ec.end }
				ri := part[i]
				run.ec.rows = inputs[ri].tuple
				run.ec.agg_vals = inputs[ri].agg_vals
				run.ec.select_vals = nil
				run.ec.win_vals = nil
				lo, hi, bend := compute_frame_bounds(run, over, fmode, fstart, fend, part, ord_keys, ps, pe, i)
				if bend != .Done { return bend }
				if lo > hi {
					out_vals[ri][wi] = query.NULL
					continue
				}
				pick := lo
				if spec.func_kind == .Last_Value {
					pick = hi
				} else if spec.func_kind == .Nth_Value {
					nth, is_n, ok := eval_win_pos_int(&run.ec, spec.args[1], "NTH_VALUE argument must be a positive integer")
					if !ok { return run.ec.end }
					if is_n {
						out_vals[ri][wi] = query.NULL
						continue
					}
					if nth - 1 > i64(hi - lo) {
						out_vals[ri][wi] = query.NULL
						continue
					}
					pick = lo + int(nth - 1)
				}
				pri := part[pick]
				run.ec.rows = inputs[pri].tuple
				run.ec.agg_vals = inputs[pri].agg_vals
				v, vok := eval_expr(&run.ec, spec.args[0])
				if !vok { return run.ec.end }
				out_vals[ri][wi] = query.NULL if v.kind == .Absent else v
			}
		}

		p_lo = p_hi
	}
	return .Done
}

// Evaluates all window functions in `s.windows` over `inputs`, populating `out_vals[row_idx][win_idx]`.
@(private)
eval_all_windows :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	inputs: []Win_Row_Input,
	out_vals: [][]query.Value,
) -> query.Run_End {
	for spec, wi in s.windows {
		if end := eval_one_window(run, spec, wi, inputs, out_vals); end != .Done {
			return end
		}
	}
	return .Done
}

// Projects `inputs` with their computed `win_vals`, applies `DISTINCT`/`ORDER BY`/`OFFSET`/`LIMIT`, and emits rows.
@(private)
emit_windowed_rows :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	inputs: []Win_Row_Input,
	emit: query.Emit_Proc,
	data: rawptr,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	n := len(inputs)
	nw := len(s.windows)

	win_vals, werr := make([][]query.Value, n, alloc)
	if werr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	for i in 0 ..< n {
		row_w, rerr := make([]query.Value, nw, alloc)
		if rerr != nil {
			for j in 0 ..< i { delete(win_vals[j], alloc) }
			delete(win_vals, alloc)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		for k in 0 ..< nw {
			row_w[k] = query.ABSENT
		}
		win_vals[i] = row_w
	}
	defer {
		for row_w in win_vals {
			for v in row_w { query.release(h, v) }
			delete(row_w, alloc)
		}
		delete(win_vals, alloc)
	}

	if wend := eval_all_windows(run, s, inputs, win_vals); wend != .Done {
		return wend
	}

	need_buf := s.is_distinct || len(s.order_by) > 0
	if !need_buf && s.has_limit && run.eff_limit == 0 {
		return .Done
	}
	out_buf, berr := make([dynamic]Output_Row, 0, n if need_buf else 0, alloc)
	if berr != nil {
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

	prev_wins := run.ec.win_vals
	defer run.ec.win_vals = prev_wins

	emitted_idx := i64(0)
	matched_idx := i64(0)
	has_order := len(s.order_by) > 0
	sel_vals := run.select_scratch if has_order else nil

	for i in 0 ..< n {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		run.ec.win_vals = win_vals[i]

		if has_order {
			for si in 0 ..< len(sel_vals) {
				sel_vals[si] = query.ABSENT
			}
		}

		out_val, bok := build_select_row(run, s, inputs[i].tuple, inputs[i].agg_vals, sel_vals)
		if !bok {
			if has_order {
				for si in 0 ..< len(sel_vals) {
					query.release(h, sel_vals[si])
					sel_vals[si] = query.ABSENT
				}
			}
			return run.ec.end
		}

		if !need_buf {
			cur_m := matched_idx
			matched_idx += 1
			if s.has_offset && cur_m < run.eff_offset {
				query.release(h, out_val)
				continue
			}
			if end := emit_checked(run, out_val, emit, data); end != .Done {
				return end
			}
			emitted_idx += 1
			if s.has_limit && emitted_idx >= run.eff_limit {
				return .Done
			}
			continue
		}

		keys, kok := eval_order_keys(run, s, inputs[i].tuple, inputs[i].agg_vals, sel_vals)
		if has_order {
			for si in 0 ..< len(sel_vals) {
				query.release(h, sel_vals[si])
				sel_vals[si] = query.ABSENT
			}
		}
		if !kok {
			query.release(h, out_val)
			return run.ec.end
		}
		if _, aerr := append(&out_buf, Output_Row{val = out_val, keys = keys, orig_idx = i}); aerr != nil {
			query.release(h, out_val)
			for k in keys { query.release(h, k) }
			delete(keys, alloc)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}

	if !need_buf {
		return .Done
	}
	return finalize_output_rows(run, s, &out_buf, emit, data)
}
