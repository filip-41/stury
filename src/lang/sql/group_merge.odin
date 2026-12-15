package sql

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/query"

// Parallel algebraic `Group_Table` cross-heap reduction (`group_table_merge`).
// Uses an explicit heap stack in `copy_value_to_heap` and propagates `src_h` taint, budget, and depth errors onto `dst_h`.

@(private)
propagate_src_err :: proc(dst_h, src_h: ^query.Heap) {
	if src_h.tainted {
		dst_h.tainted = true
	} else if dst_h.err.kind == .None && src_h.err.kind != .None {
		_ = query.fail(dst_h, src_h.err.kind, src_h.err.op)
	}
}

@(private = "file")
copy_scalar_to_heap :: proc(dst_h: ^query.Heap, v: query.Value) -> (out: query.Value, st: query.Status) {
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
	case .Array, .Object:
		return query.NULL, .Error
	}
	return query.NULL, .Ok
}

// Iterative deep copy of `v` from `src_h` onto `dst_h`.
@(private)
copy_value_to_heap :: proc(dst_h, src_h: ^query.Heap, v: query.Value) -> (out: query.Value, st: query.Status) {
	if dst_h == src_h {
		return query.retain(v), .Ok
	}
	vt := query.type_of(v)
	if src_h.tainted {
		dst_h.tainted = true
		return query.ABSENT, .Error
	}
	if vt != .Array && vt != .Object {
		return copy_scalar_to_heap(dst_h, v)
	}

	Copy_Frame :: struct {
		src:    query.Value, // held on src_h
		dst:    query.Value, // held on dst_h
		key:    query.Value, // held on dst_h (for object parent)
		cur:    query.Cursor,
		is_obj: bool,
	}
	alloc := query.heap_allocator(dst_h)
	limit := query.depth_limit(dst_h)
	stack := make([dynamic]Copy_Frame, 0, 8, alloc)
	defer {
		for &f in stack {
			query.cursor_close(&f.cur)
			query.release(src_h, f.src)
			query.release(dst_h, f.dst)
			query.release(dst_h, f.key)
		}
		delete(stack)
	}

	open_frame :: proc(
		dst_h, src_h: ^query.Heap,
		stack: ^[dynamic]Copy_Frame,
		limit: int,
		src_val: query.Value,
		dst_key: query.Value,
	) -> query.Status {
		if len(stack^) > limit {
			query.release(src_h, src_val)
			query.release(dst_h, dst_key)
			return query.fail(dst_h, .Depth, .None)
		}
		is_obj := query.type_of(src_val) == .Object
		n := query.length_of(src_h, src_val)
		if src_h.tainted {
			query.release(src_h, src_val)
			query.release(dst_h, dst_key)
			dst_h.tainted = true
			return .Error
		}
		dst_val: query.Value
		dst_st: query.Status
		if is_obj {
			dst_val, dst_st = query.make_object(dst_h, n)
		} else {
			dst_val, dst_st = query.make_array(dst_h, n)
		}
		if dst_st != .Ok {
			query.release(src_h, src_val)
			query.release(dst_h, dst_key)
			return dst_st
		}
		cur, cst := query.cursor_open(src_h, src_val)
		if src_h.tainted || cst != .Ok {
			query.cursor_close(&cur)
			query.release(src_h, src_val)
			query.release(dst_h, dst_val)
			query.release(dst_h, dst_key)
			propagate_src_err(dst_h, src_h)
			return .Error
		}
		if _, aerr := append(stack, Copy_Frame{
			src    = src_val,
			dst    = dst_val,
			key    = dst_key,
			cur    = cur,
			is_obj = is_obj,
		}); aerr != nil {
			query.cursor_close(&cur)
			query.release(src_h, src_val)
			query.release(dst_h, dst_val)
			query.release(dst_h, dst_key)
			return query.fail(dst_h, .Memory, .None)
		}
		return .Ok
	}

	if ost := open_frame(dst_h, src_h, &stack, limit, query.retain(v), query.ABSENT); ost != .Ok {
		return query.ABSENT, ost
	}

	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		k, elem, more, nst := query.cursor_next(src_h, &f.cur)
		if src_h.tainted || nst != .Ok {
			query.release(src_h, k)
			query.release(src_h, elem)
			propagate_src_err(dst_h, src_h)
			return query.ABSENT, .Error
		}
		if !more {
			query.release(src_h, k)
			query.release(src_h, elem)
			query.cursor_close(&f.cur)
			query.release(src_h, f.src)
			done_val := f.dst
			done_key := f.key
			pop(&stack)
			if len(stack) == 0 {
				return done_val, .Ok
			}
			parent := &stack[len(stack) - 1]
			pst := query.object_put(dst_h, &parent.dst, done_key, done_val) if parent.is_obj else query.append_owned(dst_h, &parent.dst, done_val)
			if pst != .Ok {
				return query.ABSENT, pst
			}
			continue
		}

		dk := query.ABSENT
		if f.is_obj {
			kst: query.Status
			dk, kst = query.text_value(dst_h, query.text_of(k))
			query.release(src_h, k)
			if kst != .Ok {
				query.release(src_h, elem)
				return query.ABSENT, kst
			}
		} else {
			query.release(src_h, k)
		}

		et := query.type_of(elem)
		if src_h.tainted {
			query.release(src_h, elem)
			query.release(dst_h, dk)
			dst_h.tainted = true
			return query.ABSENT, .Error
		}
		if et == .Array || et == .Object {
			if ost := open_frame(dst_h, src_h, &stack, limit, elem, dk); ost != .Ok {
				return query.ABSENT, ost
			}
			continue
		}
		dv, vst := copy_scalar_to_heap(dst_h, elem)
		query.release(src_h, elem)
		if vst != .Ok {
			query.release(dst_h, dk)
			return query.ABSENT, vst
		}
		pst := query.object_put(dst_h, &f.dst, dk, dv) if f.is_obj else query.append_owned(dst_h, &f.dst, dv)
		if pst != .Ok {
			return query.ABSENT, pst
		}
	}
	return query.NULL, .Ok
}

@(private = "file")
merge_algebraic_acc :: proc(dst_h, src_h: ^query.Heap, dacc, sacc: ^Agg_Acc, err_msg: ^string = nil) -> Run_End {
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
			if sacc.sum_is_big {
				sv, sst := copy_value_to_heap(dst_h, src_h, sacc.sum_big)
				if sst != .Ok {
					return map_heap_end(dst_h)
				}
				dacc.sum_big = sv
				dacc.sum_is_big = true
			}
			return .Done
		}
		if !dacc.sum_is_dbl && !sacc.sum_is_dbl {
			if !dacc.sum_is_big && !sacc.sum_is_big {
				iv := sacc.sum_int
				overflow := (iv > 0 && dacc.sum_int > max(i128) - iv) || (iv < 0 && dacc.sum_int < min(i128) - iv)
				if !overflow {
					dacc.sum_int += iv
					return .Done
				}
			}
			dv: query.Value
			if dacc.sum_is_big {
				dv = query.retain(dacc.sum_big)
			} else {
				dst: query.Status
				dv, dst = i128_to_query_value(dst_h, dacc.sum_int)
				if dst != .Ok { return map_heap_end(dst_h) }
			}
			defer query.release(dst_h, dv)
			sv: query.Value
			if sacc.sum_is_big {
				sst: query.Status
				sv, sst = copy_value_to_heap(dst_h, src_h, sacc.sum_big)
				if sst != .Ok { return map_heap_end(dst_h) }
			} else {
				sst: query.Status
				sv, sst = i128_to_query_value(dst_h, sacc.sum_int)
				if sst != .Ok { return map_heap_end(dst_h) }
			}
			defer query.release(dst_h, sv)
			next, nst := query.num_add(dst_h, dv, sv)
			if nst != .Ok { return map_heap_end(dst_h) }
			if dacc.sum_is_big {
				query.release(dst_h, dacc.sum_big)
			}
			dacc.sum_big = next
			dacc.sum_is_big = true
			return .Done
		}
		if !dacc.sum_is_dbl {
			if dacc.sum_is_big {
				dacc.sum_dbl = query.as_f64(dacc.sum_big)
				query.release(dst_h, dacc.sum_big)
				dacc.sum_big = {}
				dacc.sum_is_big = false
			} else {
				dacc.sum_dbl = f64(dacc.sum_int)
			}
			dacc.sum_is_dbl = true
		}
		dacc.sum_dbl += agg_sum_as_f64(sacc)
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
			if query.type_of(sv) != .Number || query.type_of(dacc.ext_val) != .Number {
				query.release(dst_h, sv)
				if err_msg != nil && err_msg^ == "" {
					err_msg^ = "MIN/MAX cannot compare mixed types"
				}
				return .Failed
			}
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
	case .Median:
		if !sacc.has_val || sacc.med == nil {
			return .Done
		}
		alloc := query.heap_allocator(dst_h)
		dms, dok := ensure_median_state(dst_h, dacc)
		if !dok {
			return .Exceeded
		}
		sms := sacc.med
		if !dms.use_exact && !sms.use_exact {
			dms.not_int = dms.not_int || sms.not_int
			dms.has_nan = dms.has_nan || sms.has_nan
			if dms.f64s.allocator.procedure == nil {
				dms.f64s.allocator = alloc
			}
			if _, aerr := append(&dms.f64s, ..sms.f64s[:]); aerr != nil {
				return .Exceeded
			}
			dacc.has_val = true
			return .Done
		}
		if !spill_median_to_exact(dst_h, dacc) {
			return .Exceeded
		}
		dms.not_int = dms.not_int || sms.not_int
		dms.has_nan = dms.has_nan || sms.has_nan
		if sms.use_exact {
			if rerr := reserve(&dms.exact, len(dms.exact) + len(sms.exact)); rerr != nil {
				return .Exceeded
			}
			for sv in sms.exact {
				dv, cst := copy_value_to_heap(dst_h, src_h, sv)
				if cst != .Ok {
					return map_heap_end(dst_h)
				}
				if _, aerr := append(&dms.exact, dv); aerr != nil {
					query.release(dst_h, dv)
					return .Exceeded
				}
			}
		} else {
			if rerr := reserve(&dms.exact, len(dms.exact) + len(sms.f64s)); rerr != nil {
				return .Exceeded
			}
			for x in sms.f64s {
				dv := query.int_value(i64(x)) if !sms.not_int else query.double_value(x)
				if _, aerr := append(&dms.exact, dv); aerr != nil {
					return .Exceeded
				}
			}
		}
		dacc.has_val = true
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
group_table_merge :: proc(dst, src: ^Group_Table, err_msg: ^string = nil) -> Run_End {
	if src == nil || len(src.entries) == 0 {
		return .Done
	}
	if dst == nil || dst.h == nil || src.h == nil {
		return .Failed
	}
	dst_h := dst.h
	src_h := src.h
	alloc := query.heap_allocator(dst_h)

	key_stack: [16]query.Value = ---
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

		kh := se.hash
		if dst_h.seed != src_h.seed {
			kh = u64(0x9e3779b97f4a7c15) ~ dst_h.seed
			for dk in dst_keys {
				vh, hst := query.hash(dst_h, dk)
				if hst != .Ok {
					release_tmp_keys(dst_h, dst_keys, heap_keys, filled_keys, alloc)
					return map_heap_end(dst_h)
				}
				kh = spell.mix64(kh ~ vh)
			}
		}

		gi := -1
		if len(dst.buckets) > 0 {
			mask := len(dst.buckets) - 1
			for at := int(kh) & mask; ; at = (at + 1) & mask {
				slot := dst.buckets[at]
				if slot == 0 {
					break
				}
				cand := int(slot - 1)
				if dst.entries[cand].hash == kh {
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
				if mend := merge_algebraic_acc(dst_h, src_h, &dacc, &se.aggs[ai], err_msg); mend != .Done {
					return mend
				}
			}
			continue
		}

		// New group in `dst`: clone keys, sample_rows, and algebraic accumulators into `dst_h`.
		entry := Group_Entry{hash = kh}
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
				if sacc.has_val && sacc.sum_is_big {
					sv, sst := copy_value_to_heap(dst_h, src_h, sacc.sum_big)
					if sst != .Ok {
						destroy_one_group_entry(dst_h, &entry)
						return map_heap_end(dst_h)
					}
					entry.aggs[ai].sum_big = sv
					entry.aggs[ai].sum_is_big = true
				}
				if sacc.has_val && (sacc.spec.kind == .Min || sacc.spec.kind == .Max) {
					ev, est := copy_value_to_heap(dst_h, src_h, sacc.ext_val)
					if est != .Ok {
						destroy_one_group_entry(dst_h, &entry)
						return map_heap_end(dst_h)
					}
					entry.aggs[ai].ext_val = ev
				} else if sacc.has_val && sacc.spec.kind == .Median && sacc.med != nil {
					dms, dok := ensure_median_state(dst_h, &entry.aggs[ai])
					if !dok {
						destroy_one_group_entry(dst_h, &entry)
						return .Exceeded
					}
					sms := sacc.med
					dms.not_int = sms.not_int
					dms.has_nan = sms.has_nan
					if !sms.use_exact {
						dms.f64s.allocator = alloc
						if _, maerr := append(&dms.f64s, ..sms.f64s[:]); maerr != nil {
							destroy_one_group_entry(dst_h, &entry)
							return .Exceeded
						}
					} else {
						dms.use_exact = true
						dms.exact.allocator = alloc
						if rerr := reserve(&dms.exact, len(sms.exact)); rerr != nil {
							destroy_one_group_entry(dst_h, &entry)
							return .Exceeded
						}
						for sv in sms.exact {
							dv, cst := copy_value_to_heap(dst_h, src_h, sv)
							if cst != .Ok {
								destroy_one_group_entry(dst_h, &entry)
								return map_heap_end(dst_h)
							}
							if _, maerr := append(&dms.exact, dv); maerr != nil {
								query.release(dst_h, dv)
								destroy_one_group_entry(dst_h, &entry)
								return .Exceeded
							}
						}
					}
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
		at := int(kh) & mask
		for dst.buckets[at] != 0 {
			at = (at + 1) & mask
		}
		dst.buckets[at] = i32(new_gi + 1)
	}
	return .Done
}
