package sql

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/query"

// Parallel algebraic `Group_Table` cross-heap reduction (`group_table_merge`).
// Uses an explicit heap stack in `query.copy_to_heap` and propagates `src_h` taint, budget, and depth errors onto `dst_h`.

@(private = "file")
merge_median_state :: proc(dst_h, src_h: ^query.Heap, dacc, sacc: ^Agg_Acc) -> query.Run_End {
	dms, dok := ensure_median_state(dst_h, dacc)
	if !dok {
		return .Exceeded
	}
	sms := sacc.med
	alloc := query.heap_allocator(dst_h)
	if sms.has_q_p && !dms.has_q_p {
		dms.q_p, dms.has_q_p = sms.q_p, true
	}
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
			dv, cst := query.copy_to_heap(dst_h, src_h, sv)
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
}

@(private)
merge_algebraic_acc :: proc(dst_h, src_h: ^query.Heap, dacc, sacc: ^Agg_Acc, err_msg: ^string = nil) -> query.Run_End {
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
			dacc.sum_is_dec = sacc.sum_is_dec
			dacc.sum_dec_scale = sacc.sum_dec_scale
			if sacc.sum_is_big {
				sv, sst := query.copy_to_heap(dst_h, src_h, sacc.sum_big)
				if sst != .Ok {
					return map_heap_end(dst_h)
				}
				dacc.sum_big = sv
				dacc.sum_is_big = true
			}
			return .Done
		}
		if !dacc.sum_is_dbl && !sacc.sum_is_dbl {
			if (dacc.sum_is_dec || sacc.sum_is_dec) && !dacc.sum_is_big && !sacc.sum_is_big {
				ds := dacc.sum_dec_scale if dacc.sum_is_dec else i8(0)
				ss := sacc.sum_dec_scale if sacc.sum_is_dec else i8(0)
				if next, ns, ok := dec_i128_add(dacc.sum_int, ds, sacc.sum_int, ss); ok {
					dacc.sum_int = next
					dacc.sum_dec_scale = ns
					dacc.sum_is_dec = ns > 0
					return .Done
				}
				dacc.sum_dbl = agg_sum_as_f64(dacc) + agg_sum_as_f64(sacc)
				dacc.sum_is_dec = false
				dacc.sum_is_dbl = true
				return .Done
			}
			if !dacc.sum_is_big && !sacc.sum_is_big && !dacc.sum_is_dec && !sacc.sum_is_dec {
				iv := sacc.sum_int
				overflow := (iv > 0 && dacc.sum_int > max(i128) - iv) || (iv < 0 && dacc.sum_int < min(i128) - iv)
				if !overflow {
					dacc.sum_int += iv
					return .Done
				}
			}
			if dacc.sum_is_dec || sacc.sum_is_dec {
				if dacc.sum_is_big {
					dacc.sum_dbl = query.as_f64(dacc.sum_big)
					query.release(dst_h, dacc.sum_big)
					dacc.sum_big = {}
					dacc.sum_is_big = false
				} else {
					dacc.sum_dbl = agg_sum_as_f64(dacc)
				}
				dacc.sum_dbl += agg_sum_as_f64(sacc)
				dacc.sum_is_dec = false
				dacc.sum_is_dbl = true
				return .Done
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
				sv, sst = query.copy_to_heap(dst_h, src_h, sacc.sum_big)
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
				dacc.sum_dbl = agg_sum_as_f64(dacc)
				dacc.sum_is_dec = false
			}
			dacc.sum_is_dbl = true
		}
		dacc.sum_dbl += agg_sum_as_f64(sacc)
		return .Done
	case .Min, .Max:
		if !sacc.has_val {
			return .Done
		}
		sv, sst := query.copy_to_heap(dst_h, src_h, sacc.ext_val)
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
	case .Median, .Quantile:
		if !sacc.has_val || sacc.med == nil {
			return .Done
		}
		return merge_median_state(dst_h, src_h, dacc, sacc)
	case .Stddev_Samp, .Stddev_Pop, .Var_Samp, .Var_Pop:
		if !sacc.has_val || sacc.count == 0 {
			return .Done
		}
		if !dacc.has_val || dacc.count == 0 {
			dacc.count = sacc.count
			dacc.w_mean = sacc.w_mean
			dacc.w_m2 = sacc.w_m2
			dacc.has_val = true
			return .Done
		}
		na, nb := f64(dacc.count), f64(sacc.count)
		tot := na + nb
		delta := sacc.w_mean - dacc.w_mean
		dacc.w_mean += delta * (nb / tot)
		dacc.w_m2 += sacc.w_m2 + delta * delta * (na * nb / tot)
		dacc.count += sacc.count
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
group_table_merge :: proc(dst, src: ^Group_Table, err_msg: ^string = nil) -> query.Run_End {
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
			kerr: runtime.Allocator_Error
			dst_keys, heap_keys, kerr = batch_scratch(key_stack[:], n_keys, alloc)
			if kerr != nil {
				return .Exceeded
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
			dk, dst_st := query.copy_to_heap(dst_h, src_h, sk)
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
				dr, rst := query.copy_to_heap(dst_h, src_h, sr)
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
					spec          = sacc.spec,
					count         = sacc.count,
					sum_int       = sacc.sum_int,
					sum_dbl       = sacc.sum_dbl,
					w_mean        = sacc.w_mean,
					w_m2          = sacc.w_m2,
					sum_is_dbl    = sacc.sum_is_dbl,
					sum_is_dec    = sacc.sum_is_dec,
					sum_dec_scale = sacc.sum_dec_scale,
					has_val       = sacc.has_val,
				}
				if sacc.has_val && sacc.sum_is_big {
					sv, sst := query.copy_to_heap(dst_h, src_h, sacc.sum_big)
					if sst != .Ok {
						destroy_one_group_entry(dst_h, &entry)
						return map_heap_end(dst_h)
					}
					entry.aggs[ai].sum_big = sv
					entry.aggs[ai].sum_is_big = true
				}
				if sacc.has_val && (sacc.spec.kind == .Min || sacc.spec.kind == .Max) {
					ev, est := query.copy_to_heap(dst_h, src_h, sacc.ext_val)
					if est != .Ok {
						destroy_one_group_entry(dst_h, &entry)
						return map_heap_end(dst_h)
					}
					entry.aggs[ai].ext_val = ev
				} else if sacc.has_val && (sacc.spec.kind == .Median || sacc.spec.kind == .Quantile) && sacc.med != nil {
					entry.aggs[ai].has_val = false
					if mend := merge_median_state(dst_h, src_h, &entry.aggs[ai], &sacc); mend != .Done {
						destroy_one_group_entry(dst_h, &entry)
						return mend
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
