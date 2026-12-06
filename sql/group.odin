package sql

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/query"

// Streaming O(|groups|) hash aggregation (`GROUP BY`, `HAVING`, `COUNT`/`SUM`/`AVG`/`MIN`/`MAX`/
// `ARRAY_AGG`/`STRING_AGG`) and open-addressed `Value_Set` for `DISTINCT` & `COUNT(DISTINCT)`.

@(private)
Value_Set :: struct {
	h:       ^query.Heap,
	items:   [dynamic]query.Value,
	hashes:  [dynamic]u64,
	buckets: []i32, // (item_idx + 1), 0 = empty
}

@(private)
Agg_Acc :: struct {
	spec:         Agg_Spec,
	count:        i64,
	sum_int:      i64,
	sum_dbl:      f64,
	sum_is_dbl:   bool,
	has_val:      bool,
	ext_val:      query.Value,
	arr_val:      query.Value,
	str_buf:      strings.Builder,
	str_init:     bool,
	distinct_set: Value_Set,
}

@(private)
Group_Entry :: struct {
	hash:        u64,
	keys:        []query.Value,
	sample_rows: []query.Value,
	aggs:        []Agg_Acc,
}

@(private)
Group_Table :: struct {
	h:       ^query.Heap,
	entries: [dynamic]Group_Entry,
	buckets: []i32,
}

@(private)
group_table_init :: proc(gt: ^Group_Table, h: ^query.Heap) {
	gt^ = {h = h}
	gt.entries.allocator = query.heap_allocator(h)
}

@(private)
group_table_destroy :: proc(gt: ^Group_Table) {
	if gt == nil || gt.h == nil {
		return
	}
	h := gt.h
	alloc := query.heap_allocator(h)
	for &e in gt.entries {
		destroy_one_group_entry(h, &e)
	}
	delete(gt.entries)
	delete(gt.buckets, alloc)
	gt^ = {}
}

@(private = "file")
group_table_rehash :: proc(gt: ^Group_Table, new_cap: int) -> query.Status {
	alloc := query.heap_allocator(gt.h)
	buckets, err := make([]i32, new_cap, alloc)
	if err != nil {
		return .Error
	}
	mask := new_cap - 1
	for e, idx in gt.entries {
		at := int(e.hash) & mask
		for buckets[at] != 0 {
			at = (at + 1) & mask
		}
		buckets[at] = i32(idx + 1)
	}
	delete(gt.buckets, alloc)
	gt.buckets = buckets
	return .Ok
}

@(private = "file")
keys_equal :: proc(h: ^query.Heap, a, b: []query.Value) -> (eq: bool, st: query.Status) {
	if len(a) != len(b) {
		return false, .Ok
	}
	for i in 0 ..< len(a) {
		item_eq := sql_group_equal(h, a[i], b[i]) or_return
		if !item_eq {
			return false, .Ok
		}
	}
	return true, .Ok
}

@(private)
group_table_feed :: proc(run: ^Run, s: ^Select_Stmt, gt: ^Group_Table, tuple: []query.Value) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	run.ec.rows = tuple
	run.ec.agg_vals = nil
	run.ec.select_vals = nil

	n_keys := len(s.group_by)
	key_buf: [16]query.Value
	keys: []query.Value
	keys_heap := false
	if n_keys > 0 {
		if n_keys <= len(key_buf) {
			keys = key_buf[:n_keys]
		} else {
			kslice, kerr := make([]query.Value, n_keys, alloc)
			if kerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			keys = kslice
			keys_heap = true
		}
	}
	filled_keys := 0
	defer {
		for i in 0 ..< filled_keys {
			query.release(h, keys[i])
		}
		if keys_heap {
			delete(keys, alloc)
		}
	}

	kh := u64(0x9e3779b97f4a7c15)
	for ge, i in s.group_by {
		kv, kok := eval_expr(&run.ec, ge)
		if !kok {
			return run.ec.end
		}
		if kv.kind == .Absent {
			kv = query.NULL
		}
		dk, dst := query.detach_borrowed(h, kv)
		query.release(h, kv)
		if dst != .Ok {
			return map_heap_end(h)
		}
		keys[i] = dk
		filled_keys = i + 1
		vh, hst := query.hash(h, dk)
		if hst != .Ok {
			return map_heap_end(h)
		}
		kh = spell.mix64(kh ~ vh)
	}

	// Pre-evaluate, type-check, detach, and stringify ALL aggregate arguments (and STRING_AGG delimiters)
	// BEFORE mutating `gt` or any `Agg_Acc` so a single-record `.Tainted` or runtime error leaves
	// accumulated group state 100% intact!
	n_aggs := len(s.aggregates)
	arg_stack: [16]query.Value
	del_stack: [16]query.Value
	agg_args: []query.Value
	agg_delims: []query.Value
	agg_heap := false
	if n_aggs > 0 {
		if n_aggs <= len(arg_stack) {
			agg_args = arg_stack[:n_aggs]
			agg_delims = del_stack[:n_aggs]
		} else {
			as1, ae1 := make([]query.Value, n_aggs, alloc)
			if ae1 != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			as2, ae2 := make([]query.Value, n_aggs, alloc)
			if ae2 != nil {
				delete(as1, alloc)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			agg_args, agg_delims = as1, as2
			agg_heap = true
		}
	}
	filled_aggs := 0
	defer {
		for i in 0 ..< filled_aggs {
			query.release(h, agg_args[i])
			query.release(h, agg_delims[i])
		}
		if agg_heap {
			delete(agg_args, alloc)
			delete(agg_delims, alloc)
		}
	}
	for spec, ai in s.aggregates {
		agg_args[ai] = query.ABSENT
		agg_delims[ai] = query.ABSENT
		filled_aggs = ai + 1
		if spec.kind == .Count_Star {
			continue
		}
		av, aok := eval_expr(&run.ec, spec.arg)
		if !aok {
			return run.ec.end
		}
		if spec.kind == .Array_Agg {
			norm := query.NULL if av.kind == .Absent else av
			dav, dst := query.detach_borrowed(h, norm)
			query.release(h, av)
			if dst != .Ok {
				return map_heap_end(h)
			}
			agg_args[ai] = dav
			continue
		}
		if is_sql_null(av) {
			agg_args[ai] = av
			continue
		}
		switch spec.kind {
		case .Count_Star, .Array_Agg:
		case .Count:
			if spec.is_distinct {
				dav, dst := query.detach_borrowed(h, av)
				query.release(h, av)
				if dst != .Ok {
					return map_heap_end(h)
				}
				agg_args[ai] = dav
			} else {
				agg_args[ai] = av
			}
		case .Sum, .Avg:
			if query.type_of(av) != .Number {
				query.release(h, av)
				run.err_msg = "SUM/AVG requires numeric values"
				return .Failed
			}
			if spec.is_distinct {
				dav, dst := query.detach_borrowed(h, av)
				query.release(h, av)
				if dst != .Ok {
					return map_heap_end(h)
				}
				agg_args[ai] = dav
			} else {
				agg_args[ai] = av
			}
		case .Min, .Max:
			dav, dst := query.detach_borrowed(h, av)
			query.release(h, av)
			if dst != .Ok {
				return map_heap_end(h)
			}
			agg_args[ai] = dav
		case .String_Agg:
			tv, tok := value_to_text(&run.ec, av)
			query.release(h, av)
			if !tok {
				return run.ec.end
			}
			dtv, dst := query.detach_borrowed(h, tv)
			query.release(h, tv)
			if dst != .Ok {
				return map_heap_end(h)
			}
			agg_args[ai] = dtv
			dv, dok := eval_expr(&run.ec, spec.delim)
			if !dok {
				return run.ec.end
			}
			if is_sql_null(dv) {
				agg_delims[ai] = dv
			} else {
				dtv2, dtok := value_to_text(&run.ec, dv)
				query.release(h, dv)
				if !dtok {
					return run.ec.end
				}
				agg_delims[ai] = dtv2
			}
		}
	}
	if h.tainted {
		return .Tainted
	}

	gi := -1
	if len(gt.buckets) > 0 {
		mask := len(gt.buckets) - 1
		for at := int(kh) & mask; ; at = (at + 1) & mask {
			slot := gt.buckets[at]
			if slot == 0 {
				break
			}
			cand := int(slot - 1)
			if gt.entries[cand].hash == kh {
				eq, est := keys_equal(h, gt.entries[cand].keys, keys)
				if est != .Ok {
					return map_heap_end(h)
				}
				if eq {
					gi = cand
					break
				}
			}
		}
	}

	if gi < 0 {
		// Construct the new group entry (including detaching `sample_rows`) BEFORE mutating `gt`!
		entry, eend := make_group_entry(h, s, kh, keys, tuple)
		if eend != .Done {
			if eend == .Exceeded {
				run.err_msg = "memory budget exceeded"
			}
			return eend
		}
		if (len(gt.entries) + 1) * 2 > len(gt.buckets) {
			if group_table_rehash(gt, max(16, len(gt.buckets) * 2)) != .Ok {
				destroy_one_group_entry(h, &entry)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		gi = len(gt.entries)
		if _, aerr := append(&gt.entries, entry); aerr != nil {
			destroy_one_group_entry(h, &entry)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		mask := len(gt.buckets) - 1
		at := int(kh) & mask
		for gt.buckets[at] != 0 {
			at = (at + 1) & mask
		}
		gt.buckets[at] = i32(gi + 1)
	}

	entry := &gt.entries[gi]
	for &acc, ai in entry.aggs {
		if uend := update_agg_acc(run, &acc, agg_args[ai], agg_delims[ai]); uend != .Done {
			return uend
		}
	}
	return .Done
}

@(private = "file")
make_group_entry :: proc(
	h: ^query.Heap,
	s: ^Select_Stmt,
	kh: u64,
	keys: []query.Value,
	tuple: []query.Value,
) -> (entry: Group_Entry, end: Run_End) {
	alloc := query.heap_allocator(h)
	entry.hash = kh
	if len(keys) > 0 {
		kslice, kerr := make([]query.Value, len(keys), alloc)
		if kerr != nil {
			return {}, .Exceeded
		}
		entry.keys = kslice
		for k, i in keys {
			entry.keys[i] = query.retain(k)
		}
	}
	if len(tuple) > 0 {
		srows, serr := make([]query.Value, len(tuple), alloc)
		if serr != nil {
			destroy_one_group_entry(h, &entry)
			return {}, .Exceeded
		}
		entry.sample_rows = srows
		for r, i in tuple {
			dr: query.Value
			dst: query.Status
			if i < len(s.slot_demands) {
				dr, dst = detach_row_for_pipeline(h, s.slot_demands[i], r)
			} else {
				dr, dst = query.detach_borrowed(h, r)
			}
			if dst != .Ok {
				destroy_one_group_entry(h, &entry)
				return {}, map_heap_end(h)
			}
			entry.sample_rows[i] = dr
		}
	}
	if len(s.aggregates) > 0 {
		aggs, aerr := make([]Agg_Acc, len(s.aggregates), alloc)
		if aerr != nil {
			destroy_one_group_entry(h, &entry)
			return {}, .Exceeded
		}
		entry.aggs = aggs
		for spec, i in s.aggregates {
			entry.aggs[i] = {spec = spec}
			if spec.is_distinct {
				value_set_init(&entry.aggs[i].distinct_set, h)
			}
		}
	}
	return entry, .Done
}

@(private = "file")
destroy_one_group_entry :: proc(h: ^query.Heap, e: ^Group_Entry) {
	alloc := query.heap_allocator(h)
	for k in e.keys { query.release(h, k) }
	delete(e.keys, alloc)
	for r in e.sample_rows { query.release(h, r) }
	delete(e.sample_rows, alloc)
	for &acc in e.aggs {
		query.release(h, acc.ext_val)
		query.release(h, acc.arr_val)
		if acc.str_init {
			strings.builder_destroy(&acc.str_buf)
		}
		value_set_destroy(&acc.distinct_set)
	}
	delete(e.aggs, alloc)
	e^ = {}
}

@(private = "file")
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
			acc.ext_val = query.retain(v)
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
			query.release(h, acc.ext_val)
			acc.ext_val = query.retain(v)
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

// ---- Parallel Algebraic Group_Table Merge ----

@(private = "file")
copy_value_to_heap :: proc(dst_h, src_h: ^query.Heap, v: query.Value, depth := 0) -> (out: query.Value, st: query.Status) {
	if dst_h == src_h {
		return query.retain(v), .Ok
	}
	if depth > query.depth_limit(dst_h) {
		return query.ABSENT, query.fail(dst_h, .Depth, .None)
	}
	switch query.type_of(v) {
	case .Absent:
		return query.ABSENT, .Ok
	case .Null:
		return query.NULL, .Ok
	case .False:
		return query.FALSE, .Ok
	case .True:
		return query.TRUE, .Ok
	case .Number:
		if v.kind == .Int {
			return query.int_value(v.i), .Ok
		}
		if v.kind == .Double {
			return query.double_value(v.f), .Ok
		}
		return query.built_deep(dst_h, v)
	case .String:
		return query.text_value(dst_h, query.text_of(v))
	case .Bytes:
		return query.bytes_value(dst_h, query.bytes_of(v))
	case .Array:
		n := query.length_of(src_h, v)
		arr := query.make_array(dst_h, n) or_return
		cur, cst := query.cursor_open(src_h, v)
		if cst != .Ok {
			query.release(dst_h, arr)
			return query.ABSENT, cst
		}
		defer query.cursor_close(&cur)
		for {
			k, elem, more, nst := query.cursor_next(src_h, &cur)
			query.release(src_h, k)
			if nst != .Ok {
				query.release(src_h, elem)
				query.release(dst_h, arr)
				return query.ABSENT, nst
			}
			if !more {
				break
			}
			de, dst := copy_value_to_heap(dst_h, src_h, elem, depth + 1)
			query.release(src_h, elem)
			if dst != .Ok {
				query.release(dst_h, arr)
				return query.ABSENT, dst
			}
			if query.append_owned(dst_h, &arr, de) != .Ok {
				query.release(dst_h, arr)
				return query.ABSENT, .Error
			}
		}
		return arr, .Ok
	case .Object:
		n := query.length_of(src_h, v)
		obj := query.make_object(dst_h, n) or_return
		cur, cst := query.cursor_open(src_h, v)
		if cst != .Ok {
			query.release(dst_h, obj)
			return query.ABSENT, cst
		}
		defer query.cursor_close(&cur)
		for {
			k, val, more, nst := query.cursor_next(src_h, &cur)
			if nst != .Ok {
				query.release(src_h, k)
				query.release(src_h, val)
				query.release(dst_h, obj)
				return query.ABSENT, nst
			}
			if !more {
				query.release(src_h, k)
				break
			}
			dk, kst := query.text_value(dst_h, query.text_of(k))
			query.release(src_h, k)
			if kst != .Ok {
				query.release(src_h, val)
				query.release(dst_h, obj)
				return query.ABSENT, kst
			}
			dv, vst := copy_value_to_heap(dst_h, src_h, val, depth + 1)
			query.release(src_h, val)
			if vst != .Ok {
				query.release(dst_h, dk)
				query.release(dst_h, obj)
				return query.ABSENT, vst
			}
			if query.object_put(dst_h, &obj, dk, dv) != .Ok {
				query.release(dst_h, obj)
				return query.ABSENT, .Error
			}
		}
		return obj, .Ok
	}
	return query.NULL, .Ok
}

@(private = "file")
merge_algebraic_acc :: proc(dst_h, src_h: ^query.Heap, dacc, sacc: ^Agg_Acc) -> Run_End {
	if dacc.spec.kind != sacc.spec.kind || dacc.spec.is_distinct || sacc.spec.is_distinct {
		return .Failed
	}
	switch dacc.spec.kind {
	case .Count_Star, .Count:
		dacc.count += sacc.count
		return .Done
	case .Sum, .Avg:
		if !sacc.has_val {
			return .Done
		}
		dacc.count += sacc.count
		if !dacc.has_val {
			dacc.has_val = true
			dacc.sum_int = sacc.sum_int
			dacc.sum_dbl = sacc.sum_dbl
			dacc.sum_is_dbl = sacc.sum_is_dbl
			return .Done
		}
		if !dacc.sum_is_dbl && !sacc.sum_is_dbl {
			iv := sacc.sum_int
			overflow := (iv > 0 && dacc.sum_int > max(i64) - iv) || (iv < 0 && dacc.sum_int < min(i64) - iv)
			if !overflow {
				dacc.sum_int += iv
				return .Done
			}
			dacc.sum_dbl = f64(dacc.sum_int) + f64(iv)
			dacc.sum_is_dbl = true
			return .Done
		}
		if !dacc.sum_is_dbl {
			dacc.sum_dbl = f64(dacc.sum_int)
			dacc.sum_is_dbl = true
		}
		dacc.sum_dbl += sacc.sum_dbl if sacc.sum_is_dbl else f64(sacc.sum_int)
		return .Done
	case .Min, .Max:
		if !sacc.has_val {
			return .Done
		}
		sv, sst := copy_value_to_heap(dst_h, src_h, sacc.ext_val)
		if sst != .Ok {
			return map_heap_end(dst_h)
		}
		if !dacc.has_val {
			dacc.ext_val = sv
			dacc.has_val = true
			return .Done
		}
		c, valid, cst := sql_compare_non_null(dst_h, sv, dacc.ext_val)
		if cst != .Ok {
			query.release(dst_h, sv)
			return map_heap_end(dst_h)
		}
		if !valid {
			jc, jst := query.compare(dst_h, sv, dacc.ext_val, query.JSON_ORDER)
			if jst != .Ok {
				query.release(dst_h, sv)
				return map_heap_end(dst_h)
			}
			c = jc
		}
		replace := (c < 0) if dacc.spec.kind == .Min else (c > 0)
		if replace {
			query.release(dst_h, dacc.ext_val)
			dacc.ext_val = sv
		} else {
			query.release(dst_h, sv)
		}
		return .Done
	case .Array_Agg, .String_Agg:
		return .Failed
	}
	return .Failed
}

// Deterministically merges a worker's algebraic `src` Group_Table into `dst` in insertion order.
// Supports both same-heap and cross-heap merges (`dst.h != src.h`), preserving exact integer-overflow
// promotion to double, earliest-seen key insertion order, earliest sample rows, and earliest MIN/MAX ties.
@(private)
group_table_merge :: proc(dst, src: ^Group_Table) -> Run_End {
	if src == nil || len(src.entries) == 0 {
		return .Done
	}
	if dst == nil || dst.h == nil || src.h == nil {
		return .Failed
	}
	dst_h := dst.h
	src_h := src.h
	alloc := query.heap_allocator(dst_h)

	key_stack: [16]query.Value
	for &se in src.entries {
		n_keys := len(se.keys)
		dst_keys: []query.Value
		heap_keys: []query.Value
		if n_keys > 0 {
			if n_keys <= len(key_stack) {
				dst_keys = key_stack[:n_keys]
			} else {
				ks, kerr := make([]query.Value, n_keys, alloc)
				if kerr != nil {
					return .Exceeded
				}
				heap_keys = ks
				dst_keys = heap_keys
			}
		}
		filled_keys := 0
		release_tmp_keys :: proc(h: ^query.Heap, keys, heap_keys: []query.Value, filled: int, alloc: runtime.Allocator) {
			for i in 0 ..< filled {
				query.release(h, keys[i])
			}
			if heap_keys != nil {
				delete(heap_keys, alloc)
			}
		}

		for sk, i in se.keys {
			dk, dst_st := copy_value_to_heap(dst_h, src_h, sk)
			if dst_st != .Ok {
				release_tmp_keys(dst_h, dst_keys, heap_keys, filled_keys, alloc)
				return map_heap_end(dst_h)
			}
			dst_keys[i] = dk
			filled_keys = i + 1
		}

		gi := -1
		if len(dst.buckets) > 0 {
			mask := len(dst.buckets) - 1
			for at := int(se.hash) & mask; ; at = (at + 1) & mask {
				slot := dst.buckets[at]
				if slot == 0 {
					break
				}
				cand := int(slot - 1)
				if dst.entries[cand].hash == se.hash {
					eq, est := keys_equal(dst_h, dst.entries[cand].keys, dst_keys)
					if est != .Ok {
						release_tmp_keys(dst_h, dst_keys, heap_keys, filled_keys, alloc)
						return map_heap_end(dst_h)
					}
					if eq {
						gi = cand
						break
					}
				}
			}
		}

		if gi >= 0 {
			release_tmp_keys(dst_h, dst_keys, heap_keys, filled_keys, alloc)
			de := &dst.entries[gi]
			if len(de.aggs) != len(se.aggs) {
				return .Failed
			}
			for &dacc, ai in de.aggs {
				if mend := merge_algebraic_acc(dst_h, src_h, &dacc, &se.aggs[ai]); mend != .Done {
					return mend
				}
			}
			continue
		}

		// New group in `dst`: clone keys, sample_rows, and algebraic accumulators into `dst_h`.
		entry := Group_Entry{hash = se.hash}
		if n_keys > 0 {
			if heap_keys != nil {
				entry.keys = heap_keys
				heap_keys = nil
				filled_keys = 0
			} else {
				kslice, kerr := make([]query.Value, n_keys, alloc)
				if kerr != nil {
					release_tmp_keys(dst_h, dst_keys, heap_keys, filled_keys, alloc)
					return .Exceeded
				}
				copy(kslice, dst_keys)
				entry.keys = kslice
				filled_keys = 0
			}
		}
		if len(se.sample_rows) > 0 {
			srows, serr := make([]query.Value, len(se.sample_rows), alloc)
			if serr != nil {
				destroy_one_group_entry(dst_h, &entry)
				return .Exceeded
			}
			entry.sample_rows = srows
			for sr, i in se.sample_rows {
				dr, rst := copy_value_to_heap(dst_h, src_h, sr)
				if rst != .Ok {
					destroy_one_group_entry(dst_h, &entry)
					return map_heap_end(dst_h)
				}
				entry.sample_rows[i] = dr
			}
		}
		if len(se.aggs) > 0 {
			aggs, aerr := make([]Agg_Acc, len(se.aggs), alloc)
			if aerr != nil {
				destroy_one_group_entry(dst_h, &entry)
				return .Exceeded
			}
			entry.aggs = aggs
			for &sacc, ai in se.aggs {
				if sacc.spec.is_distinct || sacc.spec.kind == .Array_Agg || sacc.spec.kind == .String_Agg {
					destroy_one_group_entry(dst_h, &entry)
					return .Failed
				}
				entry.aggs[ai] = {
					spec       = sacc.spec,
					count      = sacc.count,
					sum_int    = sacc.sum_int,
					sum_dbl    = sacc.sum_dbl,
					sum_is_dbl = sacc.sum_is_dbl,
					has_val    = sacc.has_val,
				}
				if sacc.has_val && (sacc.spec.kind == .Min || sacc.spec.kind == .Max) {
					ev, est := copy_value_to_heap(dst_h, src_h, sacc.ext_val)
					if est != .Ok {
						destroy_one_group_entry(dst_h, &entry)
						return map_heap_end(dst_h)
					}
					entry.aggs[ai].ext_val = ev
				}
			}
		}

		if (len(dst.entries) + 1) * 2 > len(dst.buckets) {
			if group_table_rehash(dst, max(16, len(dst.buckets) * 2)) != .Ok {
				destroy_one_group_entry(dst_h, &entry)
				return .Exceeded
			}
		}
		new_gi := len(dst.entries)
		if _, aerr := append(&dst.entries, entry); aerr != nil {
			destroy_one_group_entry(dst_h, &entry)
			return .Exceeded
		}
		mask := len(dst.buckets) - 1
		at := int(se.hash) & mask
		for dst.buckets[at] != 0 {
			at = (at + 1) & mask
		}
		dst.buckets[at] = i32(new_gi + 1)
	}
	return .Done
}

// ---- Value_Set (Open-Addressed Hash Set for DISTINCT & COUNT(DISTINCT)) ----

@(private)
value_set_init :: proc(vs: ^Value_Set, h: ^query.Heap) {
	alloc := query.heap_allocator(h)
	vs^ = {h = h}
	vs.items.allocator = alloc
	vs.hashes.allocator = alloc
}

@(private)
value_set_destroy :: proc(vs: ^Value_Set) {
	if vs == nil || vs.h == nil {
		return
	}
	h := vs.h
	alloc := query.heap_allocator(h)
	for v in vs.items {
		query.release(h, v)
	}
	delete(vs.items)
	delete(vs.hashes)
	delete(vs.buckets, alloc)
	vs^ = {}
}

@(private = "file")
value_set_rehash :: proc(vs: ^Value_Set, new_cap: int) -> query.Status {
	alloc := query.heap_allocator(vs.h)
	buckets, err := make([]i32, new_cap, alloc)
	if err != nil {
		return .Error
	}
	mask := new_cap - 1
	for hv, idx in vs.hashes {
		at := int(hv) & mask
		for buckets[at] != 0 {
			at = (at + 1) & mask
		}
		buckets[at] = i32(idx + 1)
	}
	delete(vs.buckets, alloc)
	vs.buckets = buckets
	return .Ok
}

@(private)
value_set_insert :: proc(vs: ^Value_Set, val: query.Value) -> (added: bool, st: query.Status) {
	h := vs.h
	v := query.NULL if val.kind == .Absent else val
	hv := query.hash(h, v) or_return

	if len(vs.buckets) > 0 {
		mask := len(vs.buckets) - 1
		for at := int(hv) & mask; ; at = (at + 1) & mask {
			slot := vs.buckets[at]
			if slot == 0 {
				break
			}
			idx := int(slot - 1)
			if vs.hashes[idx] == hv {
				if sql_group_equal(h, vs.items[idx], v) or_return {
					return false, .Ok
				}
			}
		}
	}

	if (len(vs.items) + 1) * 2 > len(vs.buckets) {
		value_set_rehash(vs, max(16, len(vs.buckets) * 2)) or_return
	}
	dv := query.detach_borrowed(h, v) or_return
	if _, e1 := append(&vs.items, dv); e1 != nil {
		query.release(h, dv)
		return false, .Error
	}
	if _, e2 := append(&vs.hashes, hv); e2 != nil {
		query.release(h, pop(&vs.items))
		return false, .Error
	}
	mask := len(vs.buckets) - 1
	at := int(hv) & mask
	for vs.buckets[at] != 0 {
		at = (at + 1) & mask
	}
	vs.buckets[at] = i32(len(vs.items))
	return true, .Ok
}
