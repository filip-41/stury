package sql

import "core:strings"
import "stury:lib/query"

// Per-group aggregate accumulator updates (`update_agg_acc`), finalization
// (`finalize_agg_acc`), and `HAVING` / `SELECT` / `ORDER BY` group emission.

@(private)
update_agg_acc :: proc(run: ^Run, acc: ^Agg_Acc, v, delim_val: query.Value) -> Run_End {
	h := run.h
	if acc.spec.kind == .Count_Star {
		acc.count += 1
		return .Done
	}
	if acc.spec.kind == .Array_Agg {
		av := query.NULL if v.kind == .Absent else v
		if acc.spec.is_distinct {
			added, st := value_set_insert(&acc.distinct_set, av)
			if st != .Ok { return map_heap_end(h) }
			if !added { return .Done }
		}
		if !acc.has_val {
			arr, ast := query.make_array(h, 4)
			if ast != .Ok { return map_heap_end(h) }
			acc.arr_val = arr
			acc.has_val = true
		}
		if query.append_owned(h, &acc.arr_val, query.retain(av)) != .Ok {
			return map_heap_end(h)
		}
		return .Done
	}
	if is_sql_null(v) {
		return .Done
	}
	if acc.spec.is_distinct {
		added, st := value_set_insert(&acc.distinct_set, v)
		if st != .Ok {
			return map_heap_end(h)
		}
		if !added {
			return .Done
		}
	}
	switch acc.spec.kind {
	case .Count_Star, .Count:
		acc.count += 1
	case .Sum, .Avg:
		acc.count += 1
		acc.has_val = true
		if !acc.sum_is_dbl {
			if iv, exact := query.as_exact_i64(v); exact {
				overflow := (iv > 0 && acc.sum_int > max(i64) - iv) || (iv < 0 && acc.sum_int < min(i64) - iv)
				if !overflow {
					acc.sum_int += iv
					return .Done
				}
			}
			acc.sum_dbl = f64(acc.sum_int)
			acc.sum_is_dbl = true
		}
		acc.sum_dbl += query.as_f64(v)
	case .Min, .Max:
		if !acc.has_val {
			dv, dst := detach_maybe_borrowed(h, v)
			if dst != .Ok {
				return map_heap_end(h)
			}
			acc.ext_val = dv
			acc.has_val = true
			return .Done
		}
		c, valid, cst := sql_compare_non_null(h, v, acc.ext_val)
		if cst != .Ok {
			return map_heap_end(h)
		}
		if !valid {
			// Fall back to `query.JSON_ORDER` total order so NaN and mixed types remain input-order-independent.
			jc, jst := query.compare(h, v, acc.ext_val, query.JSON_ORDER)
			if jst != .Ok {
				return map_heap_end(h)
			}
			c = jc
		}
		replace := (c < 0) if acc.spec.kind == .Min else (c > 0)
		if replace {
			dv, dst := detach_maybe_borrowed(h, v)
			if dst != .Ok {
				return map_heap_end(h)
			}
			query.release(h, acc.ext_val)
			acc.ext_val = dv
		}
	case .Array_Agg:
	case .String_Agg:
		if !acc.str_init {
			sb, serr := strings.builder_make(0, 32, query.heap_allocator(h))
			if serr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			acc.str_buf = sb
			acc.str_init = true
		}
		if acc.has_val && !is_sql_null(delim_val) {
			if _, werr := strings.write_string(&acc.str_buf, query.text_of(delim_val)); werr != .None {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		if _, werr := strings.write_string(&acc.str_buf, query.text_of(v)); werr != .None {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		acc.has_val = true
	}
	return .Done
}

@(private = "file")
finalize_agg_acc :: proc(h: ^query.Heap, acc: ^Agg_Acc) -> (val: query.Value, ok: bool) {
	switch acc.spec.kind {
	case .Count_Star, .Count:
		return query.int_value(acc.count), true
	case .Sum:
		if !acc.has_val {
			return query.NULL, true
		}
		if acc.sum_is_dbl {
			return query.double_value(acc.sum_dbl), true
		}
		return query.int_value(acc.sum_int), true
	case .Avg:
		if !acc.has_val || acc.count == 0 {
			return query.NULL, true
		}
		total := acc.sum_dbl if acc.sum_is_dbl else f64(acc.sum_int)
		return query.double_value(total / f64(acc.count)), true
	case .Min, .Max:
		if !acc.has_val {
			return query.NULL, true
		}
		return query.retain(acc.ext_val), true
	case .Array_Agg:
		if !acc.has_val {
			return query.NULL, true
		}
		return query.retain(acc.arr_val), true
	case .String_Agg:
		if !acc.has_val {
			return query.NULL, true
		}
		tv, st := query.text_value(h, strings.to_string(acc.str_buf))
		if acc.str_init {
			strings.builder_destroy(&acc.str_buf)
			acc.str_init = false
		}
		if st != .Ok {
			return query.ABSENT, false
		}
		return tv, true
	}
	return query.NULL, true
}

@(private)
finalize_groups_and_emit :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	gt: ^Group_Table,
	emit: Emit_Proc,
	data: rawptr,
) -> Run_End {
	h := run.h
	// SQL rule: ungrouped aggregate or `HAVING` without `GROUP BY` on 0 rows evaluates 1 implicit group.
	if len(s.group_by) == 0 && (len(s.aggregates) > 0 || s.having != nil) && len(gt.entries) == 0 {
		empty_entry, eend := make_group_entry(h, s, 0, nil, nil)
		if eend != .Done {
			if eend == .Exceeded {
				run.err_msg = "memory budget exceeded"
			}
			return eend
		}
		if _, aerr := append(&gt.entries, empty_entry); aerr != nil {
			destroy_one_group_entry(h, &empty_entry)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}

	need_buffer := s.is_distinct || len(s.order_by) > 0
	out_buf: [dynamic]Output_Row
	out_buf.allocator = query.heap_allocator(h)
	defer {
		for &r in out_buf {
			query.release(h, r.val)
			for k in r.keys { query.release(h, k) }
			delete(r.keys, query.heap_allocator(h))
		}
		delete(out_buf)
	}

	emitted_idx := i64(0)
	matched_idx := i64(0)

	for &entry in gt.entries {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		for &acc, ai in entry.aggs {
			av, aok := finalize_agg_acc(h, &acc)
			if !aok {
				for j in 0 ..< ai { query.release(h, run.agg_scratch[j]) }
				return map_heap_end(h)
			}
			run.agg_scratch[ai] = av
		}
		defer for ai in 0 ..< len(entry.aggs) {
			query.release(h, run.agg_scratch[ai])
			run.agg_scratch[ai] = query.ABSENT
		}

		sel_vals := run.select_scratch
		for i in 0 ..< len(sel_vals) {
			sel_vals[i] = query.ABSENT
		}
		defer for i in 0 ..< len(sel_vals) {
			query.release(h, sel_vals[i])
			sel_vals[i] = query.ABSENT
		}

		// Evaluate HAVING BEFORE SELECT; `eval_path` lazily evaluates and memoizes referenced SELECT aliases on demand.
		if s.having != nil {
			run.ec.rows = entry.sample_rows
			run.ec.agg_vals = run.agg_scratch[:len(entry.aggs)]
			run.ec.select_vals = sel_vals
			run.ec.select_stmt = s
			tb, hok := eval_predicate(&run.ec, s.having)
			run.ec.select_stmt = nil
			if !hok {
				return run.ec.end
			}
			if tb != .True {
				continue
			}
		}

		out_val, bok := build_select_row(run, s, entry.sample_rows, run.agg_scratch[:len(entry.aggs)], sel_vals)
		if !bok {
			return run.ec.end
		}

		if !need_buffer {
			if s.has_limit && s.limit == 0 {
				query.release(h, out_val)
				return .Done
			}
			cur_m := matched_idx
			matched_idx += 1
			if s.has_offset && cur_m < s.offset {
				query.release(h, out_val)
				continue
			}
			if end := emit_checked(run, out_val, emit, data); end != .Done {
				return end
			}
			emitted_idx += 1
			if s.has_limit && emitted_idx >= s.limit {
				return .Done
			}
			continue
		}

		keys, kok := eval_order_keys(run, s, entry.sample_rows, run.agg_scratch[:len(entry.aggs)], sel_vals)
		if !kok {
			query.release(h, out_val)
			return run.ec.end
		}
		if _, aerr := append(&out_buf, Output_Row{val = out_val, keys = keys, orig_idx = len(out_buf)}); aerr != nil {
			query.release(h, out_val)
			for k in keys { query.release(h, k) }
			delete(keys, query.heap_allocator(h))
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}

	if !need_buffer {
		return .Done
	}
	return finalize_output_rows(run, s, &out_buf, emit, data)
}
