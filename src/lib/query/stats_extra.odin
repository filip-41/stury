package query

import "base:runtime"
import "core:math"
import base_sort "stury:lib/base/sort"

// Shared descriptive, tabular profiling, histogram, scaling, and bivariate statistics:
// `summary`, `histogram`, `bivariate` (`corr`, `cov`, `linreg`), `scale_array`
// (`fractions`, `zscore`, `minmax_scale`), `mad`, and `mode`.

Bivariate_Op :: enum u8 {
	Corr,
	Cov,
	Linreg,
}

Scale_Op :: enum u8 {
	Fractions,
	Zscore,
	Minmax,
}

@(private = "file")
f64_total_less :: proc(a, b: f64) -> bool {
	if math.is_nan(a) {
		return !math.is_nan(b)
	}
	if math.is_nan(b) {
		return false
	}
	return a < b
}

@(private = "file")
extract_f64_slice :: proc(h: ^Heap, v: Value, skip_nulls := true) -> (nums: []f64, ok: bool, status: Status) {
	if type_of(v) != .Array {
		return nil, false, fail(h, .Types, .Iterate, v)
	}
	xs := built(h, v) or_return
	defer release(h, xs)
	items := items_of(xs)
	if len(items) == 0 {
		return nil, true, .Ok
	}
	count := 0
	for it in items {
		if skip_nulls && is_null_or_absent(it) {
			continue
		}
		if !is_number(it) {
			return nil, false, fail(h, .Types, .Aggregate, it)
		}
		count += 1
	}
	if count == 0 {
		return nil, true, .Ok
	}
	alloc := heap_allocator(h)
	out, aerr := make([]f64, count, alloc)
	if aerr != nil {
		return nil, false, fail_memory(h)
	}
	n := 0
	for it in items {
		if skip_nulls && is_null_or_absent(it) {
			continue
		}
		out[n] = as_f64(it)
		n += 1
	}
	return out, true, .Ok
}

// Type-7 linear interpolation quantile over a **sorted** non-empty `[]f64` (handles `Inf` endpoints cleanly).
@(private = "file")
sorted_quantile :: proc "contextless" (sorted: []f64, p: f64) -> f64 {
	n := len(sorted)
	if n == 1 {
		return sorted[0]
	}
	if p_num, p_den, exact := quantile_decimal_ratio(p); exact && u64(n - 1) <= max(u64) / p_den {
		prod := u64(n - 1) * p_num
		lo := int(prod / p_den)
		rem := prod % p_den
		if rem == 0 || sorted[lo] == sorted[lo + 1] {
			return sorted[lo]
		}
		lo_v, hi_v := sorted[lo], sorted[lo + 1]
		if math.abs(lo_v) < 1e200 && math.abs(hi_v) < 1e200 {
			return (lo_v * f64(p_den - rem) + hi_v * f64(rem)) / f64(p_den)
		}
		return lo_v + (hi_v - lo_v) * (f64(rem) / f64(p_den))
	}
	at := f64(n - 1) * p
	lo := int(math.floor(at))
	hi := int(math.ceil(at))
	if lo == hi || sorted[lo] == sorted[hi] {
		return sorted[lo]
	}
	t := at - f64(lo)
	return sorted[lo] + (sorted[hi] - sorted[lo]) * t
}

// Inserts static rodata key `k` cleanly via `text_borrowed` + `object_put_fresh` (zero Str_Block alloc).
@(private = "file")
put_static_kv :: proc(h: ^Heap, obj: ^Value, k: string, v: Value) -> Status {
	return object_put_fresh(h, obj, text_borrowed(k), v)
}

@(private = "file")
type_label :: proc "contextless" (t: Type) -> string {
	switch t {
	case .Absent, .Null: return "null"
	case .False, .True:  return "boolean"
	case .Number:        return "number"
	case .String:        return "string"
	case .Bytes:         return "bytes"
	case .Array:         return "array"
	case .Object:        return "object"
	}
	return "null"
}

// Summarizes either a numeric array into `{count, min, p25, median, p75, max, mean, stddev, sum}`
// or an array of objects into per-column profiles aligned with SQL `SUMMARIZE`.
@(require_results)
summary :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	xs := built(h, v) or_return
	defer release(h, xs)
	items := items_of(xs)
	if len(items) == 0 {
		return make_array(h, 0)
	}

	all_objects := true
	for it in items {
		if type_of(it) != .Object {
			all_objects = false
			break
		}
	}
	if all_objects {
		return summary_table(h, items)
	}
	return summary_numeric(h, items)
}

@(private = "file")
summary_numeric :: proc(h: ^Heap, items: []Value) -> (res: Value, status: Status) {
	alloc := heap_allocator(h)
	vals, aerr := make([]f64, len(items), alloc)
	if aerr != nil {
		return NULL, fail_memory(h)
	}
	defer delete(vals, alloc)

	has_nan := false
	has_inf := false
	w_mean := f64(0)
	w_m2 := f64(0)
	sum := f64(0)
	n := 0
	for it in items {
		if is_null_or_absent(it) {
			continue
		}
		if !is_number(it) {
			return NULL, fail(h, .Types, .Aggregate, it)
		}
		x := as_f64(it)
		vals[n] = x
		n += 1
		sum += x
		if math.is_nan(x) {
			has_nan = true
		} else if math.is_inf(x, 0) {
			has_inf = true
		} else {
			delta := x - w_mean
			w_mean += delta / f64(n)
			w_m2 += delta * (x - w_mean)
		}
	}
	if n == 0 {
		return NULL, .Ok
	}
	used := vals[:n]

	mean_v := sum / f64(n) if (has_nan || has_inf) else w_mean
	sd_v := math.nan_f64() if (has_nan || has_inf) else math.sqrt(w_m2 / f64(n))

	min_v, p25_v, med_v, p75_v, max_v: f64
	if has_nan {
		nan := math.nan_f64()
		min_v, p25_v, med_v, p75_v, max_v = nan, nan, nan, nan, nan
	} else {
		base_sort.by(used, f64_total_less)
		min_v = used[0]
		p25_v = sorted_quantile(used, 0.25)
		med_v = sorted_quantile(used, 0.50)
		p75_v = sorted_quantile(used, 0.75)
		max_v = used[n - 1]
	}

	obj := make_object(h, 9) or_return
	defer if status != .Ok { release(h, obj) }
	put_static_kv(h, &obj, "count", int_value(i64(n))) or_return
	put_static_kv(h, &obj, "min", double_value(min_v)) or_return
	put_static_kv(h, &obj, "p25", double_value(p25_v)) or_return
	put_static_kv(h, &obj, "median", double_value(med_v)) or_return
	put_static_kv(h, &obj, "p75", double_value(p75_v)) or_return
	put_static_kv(h, &obj, "max", double_value(max_v)) or_return
	put_static_kv(h, &obj, "mean", double_value(mean_v)) or_return
	put_static_kv(h, &obj, "stddev", double_value(sd_v)) or_return
	put_static_kv(h, &obj, "sum", double_value(sum)) or_return
	return obj, .Ok
}

@(private = "file")
summary_table :: proc(h: ^Heap, items: []Value) -> (res: Value, status: Status) {
	Col_Acc :: struct {
		name:         Value, // owned string
		non_null:     i64,
		col_type:     string,
		mixed:        bool,
		min_v:        Value,
		max_v:        Value,
		has_minmax:   bool,
		has_nan:      bool,
		has_inf:      bool,
		sum_f:        f64,
		w_mean:       f64,
		w_m2:         f64,
		num_count:    i64,
		nums:         [dynamic]f64,
		distinct_set: Value_Set,
	}

	alloc := heap_allocator(h)
	cols := make([dynamic]Col_Acc, 0, 16, alloc)
	defer {
		for &c in cols {
			release(h, c.name)
			release(h, c.min_v)
			release(h, c.max_v)
			delete(c.nums)
			value_set_destroy(&c.distinct_set)
		}
		delete(cols)
	}
	col_map := make_object(h, 16) or_return
	defer release(h, col_map)

	n_rows := i64(len(items))
	for it in items {
		row := built(h, it) or_return
		defer release(h, row)
		for e in entries_of(row) {
			ks := text_of(e.key)
			ci := find_key((^Object_Block)(col_map.p), ks)
			if ci < 0 {
				ci = len(cols)
				acc := Col_Acc{name = retain(e.key), min_v = ABSENT, max_v = ABSENT}
				acc.nums.allocator = alloc
				value_set_init(&acc.distinct_set, h)
				if _, aerr := append(&cols, acc); aerr != nil {
					release(h, acc.name)
					value_set_destroy(&acc.distinct_set)
					return NULL, fail_memory(h)
				}
				object_put_fresh(h, &col_map, retain(e.key), int_value(i64(ci))) or_return
			} else {
				ci = int(entries_of(col_map)[ci].value.i)
			}
			c := &cols[ci]
			vt := type_of(e.value)
			if vt == .Null || vt == .Absent {
				continue
			}
			c.non_null += 1
			lbl := type_label(vt)
			if c.col_type == "" {
				c.col_type = lbl
			} else if !c.mixed && c.col_type != lbl {
				c.mixed = true
				// Free buffered numbers immediately once column becomes mixed.
				delete(c.nums)
				c.nums = {}
			}
			_, _ = value_set_add(&c.distinct_set, e.value) or_return

			if !c.mixed && (vt == .Number || vt == .String || vt == .Bytes || vt == .False || vt == .True) {
				if !c.has_minmax {
					c.min_v = retain(e.value)
					c.max_v = retain(e.value)
					c.has_minmax = true
				} else {
					cmp_min := compare(h, e.value, c.min_v, JSON_ORDER) or_return
					if cmp_min < 0 {
						release(h, c.min_v)
						c.min_v = retain(e.value)
					}
					cmp_max := compare(h, e.value, c.max_v, JSON_ORDER) or_return
					if cmp_max > 0 {
						release(h, c.max_v)
						c.max_v = retain(e.value)
					}
				}
			}
			if !c.mixed && vt == .Number {
				fv := as_f64(e.value)
				c.num_count += 1
				c.sum_f += fv
				if math.is_nan(fv) {
					c.has_nan = true
				} else if math.is_inf(fv, 0) {
					c.has_inf = true
				} else {
					delta := fv - c.w_mean
					c.w_mean += delta / f64(c.num_count)
					c.w_m2 += delta * (fv - c.w_mean)
				}
				if _, aerr := append(&c.nums, fv); aerr != nil {
					return NULL, fail_memory(h)
				}
			}
		}
	}

	out := make_array(h, len(cols)) or_return
	defer if status != .Ok { release(h, out) }

	for &c in cols {
		null_cnt := n_rows - c.non_null
		ctype := "null"
		if c.mixed {
			ctype = "mixed"
		} else if c.col_type != "" {
			ctype = c.col_type
		}

		obj := build_summary_col_obj(h, &c, ctype, null_cnt) or_return
		append_owned(h, &out, obj) or_return
	}
	return out, .Ok
}

@(private = "file")
build_summary_col_obj :: proc(h: ^Heap, c: ^$Col, ctype: string, null_cnt: i64) -> (res: Value, status: Status) {
	obj := make_object(h, 10) or_return
	defer if status != .Ok { release(h, obj) }
	put_static_kv(h, &obj, "column_name", retain(c.name)) or_return
	put_static_kv(h, &obj, "column_type", text_borrowed(ctype)) or_return
	put_static_kv(h, &obj, "count", int_value(c.non_null)) or_return
	put_static_kv(h, &obj, "null_count", int_value(null_cnt)) or_return
	put_static_kv(h, &obj, "distinct_count", int_value(i64(len(c.distinct_set.entries)))) or_return

	if !c.mixed && c.has_minmax {
		put_static_kv(h, &obj, "min", retain(c.min_v)) or_return
		put_static_kv(h, &obj, "max", retain(c.max_v)) or_return
	} else {
		put_static_kv(h, &obj, "min", NULL) or_return
		put_static_kv(h, &obj, "max", NULL) or_return
	}

	if ctype == "number" && c.num_count > 0 {
		avg_v := c.sum_f / f64(c.num_count) if (c.has_nan || c.has_inf) else c.w_mean
		sd_v := math.nan_f64() if (c.has_nan || c.has_inf) else math.sqrt(c.w_m2 / f64(c.num_count))
		med_v: f64
		if c.has_nan {
			med_v = math.nan_f64()
		} else {
			base_sort.by(c.nums[:], f64_total_less)
			med_v = sorted_quantile(c.nums[:], 0.50)
		}
		put_static_kv(h, &obj, "avg", double_value(avg_v)) or_return
		put_static_kv(h, &obj, "median", double_value(med_v)) or_return
		put_static_kv(h, &obj, "stddev", double_value(sd_v)) or_return
	} else {
		put_static_kv(h, &obj, "avg", NULL) or_return
		put_static_kv(h, &obj, "median", NULL) or_return
		put_static_kv(h, &obj, "stddev", NULL) or_return
	}
	return obj, .Ok
}

// Equal-width histogram over a numeric array returning `[{lo, hi, count}]`.
// Scales via half-span so finite wide ranges like `[-1e308, 1e308]` never overflow.
@(require_results)
histogram :: proc(h: ^Heap, v: Value, bins: int) -> (res: Value, status: Status) {
	if bins < 1 {
		return NULL, raise_text(h, "histogram: bin count must be a positive integer")
	}
	nums, ok := extract_f64_slice(h, v) or_return
	if !ok {
		return NULL, .Error
	}
	alloc := heap_allocator(h)
	defer if nums != nil { delete(nums, alloc) }
	if len(nums) == 0 {
		return make_array(h, 0)
	}
	lo, hi := nums[0], nums[0]
	for x in nums {
		if math.is_nan(x) || math.is_inf(x, 0) {
			return NULL, raise_text(h, "histogram: values must be finite numbers")
		}
		if x < lo { lo = x }
		if x > hi { hi = x }
	}
	counts, cerr := make([]i64, bins, alloc)
	if cerr != nil {
		return NULL, fail_memory(h)
	}
	defer delete(counts, alloc)

	half_span := hi * 0.5 - lo * 0.5
	if half_span == 0 {
		counts[0] = i64(len(nums))
	} else {
		for x in nums {
			frac := (x * 0.5 - lo * 0.5) / half_span
			b := int(math.floor(frac * f64(bins)))
			if b < 0 { b = 0 }
			if b >= bins { b = bins - 1 }
			counts[b] += 1
		}
	}

	out := make_array(h, bins) or_return
	defer if status != .Ok { release(h, out) }
	half_step := half_span / f64(bins)
	for i in 0 ..< bins {
		b_lo := lo + f64(i) * half_step * 2.0
		b_hi := hi if i == bins - 1 else lo + f64(i + 1) * half_step * 2.0
		obj := build_hist_bin(h, b_lo, b_hi, counts[i]) or_return
		append_owned(h, &out, obj) or_return
	}
	return out, .Ok
}

@(private = "file")
build_hist_bin :: proc(h: ^Heap, lo, hi: f64, cnt: i64) -> (res: Value, status: Status) {
	obj := make_object(h, 3) or_return
	defer if status != .Ok { release(h, obj) }
	put_static_kv(h, &obj, "lo", double_value(lo)) or_return
	put_static_kv(h, &obj, "hi", double_value(hi)) or_return
	put_static_kv(h, &obj, "count", int_value(cnt)) or_return
	return obj, .Ok
}

// Bivariate statistics (`corr`, `cov`, `linreg`) over parallel numeric arrays `xs` and `ys`.
// Divides by `sqrt(sxx)` and `sqrt(syy)` separately to avoid overflow/underflow in `sxx * syy`.
// When `skip_nulls` is true, drops any index where either array has `null`/`absent` (still requiring equal lengths
// and rejecting non-numeric non-null elements).
@(require_results)
bivariate :: proc(h: ^Heap, xs_v, ys_v: Value, op: Bivariate_Op, skip_nulls := false) -> (res: Value, status: Status) {
	alloc := heap_allocator(h)
	xs, ys: []f64
	defer if xs != nil { delete(xs, alloc) }
	defer if ys != nil { delete(ys, alloc) }
	n := 0

	if !skip_nulls {
		ok1, ok2: bool
		xs, ok1 = extract_f64_slice(h, xs_v, skip_nulls = false) or_return
		if !ok1 { return NULL, .Error }
		ys, ok2 = extract_f64_slice(h, ys_v, skip_nulls = false) or_return
		if !ok2 { return NULL, .Error }
		if len(xs) != len(ys) {
			return NULL, raise_text(h, "bivariate stats: arrays must have equal length")
		}
		n = len(xs)
	} else {
		if type_of(xs_v) != .Array {
			return NULL, fail(h, .Types, .Iterate, xs_v)
		}
		if type_of(ys_v) != .Array {
			return NULL, fail(h, .Types, .Iterate, ys_v)
		}
		xa := built(h, xs_v) or_return
		defer release(h, xa)
		ya := built(h, ys_v) or_return
		defer release(h, ya)
		ia, ib := items_of(xa), items_of(ya)
		if len(ia) != len(ib) {
			return NULL, raise_text(h, "bivariate stats: arrays must have equal length")
		}
		if len(ia) > 0 {
			err1, err2: runtime.Allocator_Error
			xs, err1 = make([]f64, len(ia), alloc)
			if err1 != nil {
				return NULL, fail_memory(h)
			}
			ys, err2 = make([]f64, len(ib), alloc)
			if err2 != nil {
				return NULL, fail_memory(h)
			}
			for i in 0 ..< len(ia) {
				va, vb := ia[i], ib[i]
				na, nb := is_null_or_absent(va), is_null_or_absent(vb)
				if !na && !is_number(va) {
					return NULL, fail(h, .Types, .Aggregate, va)
				}
				if !nb && !is_number(vb) {
					return NULL, fail(h, .Types, .Aggregate, vb)
				}
				if na || nb {
					continue
				}
				xs[n] = as_f64(va)
				ys[n] = as_f64(vb)
				n += 1
			}
		}
	}
	if n == 0 || (op != .Cov && n < 2) {
		return NULL, .Ok
	}

	mx, my := f64(0), f64(0)
	for i in 0 ..< n {
		mx += xs[i]
		my += ys[i]
	}
	mx /= f64(n)
	my /= f64(n)

	sxx, syy, sxy := f64(0), f64(0), f64(0)
	for i in 0 ..< n {
		dx := xs[i] - mx
		dy := ys[i] - my
		sxx += dx * dx
		syy += dy * dy
		sxy += dx * dy
	}

	pearson_r :: #force_inline proc "contextless" (sxx, syy, sxy: f64) -> f64 {
		prod := sxx * syy
		r := sxy / math.sqrt(prod) if (prod >= 1e-300 && !math.is_inf(prod, 0)) else (sxy / math.sqrt(sxx)) / math.sqrt(syy)
		return r if math.is_nan(r) else clamp(r, -1.0, 1.0)
	}

	switch op {
	case .Cov:
		return double_value(sxy / f64(n)), .Ok
	case .Corr:
		if sxx == 0 || syy == 0 {
			return NULL, .Ok
		}
		return double_value(pearson_r(sxx, syy, sxy)), .Ok
	case .Linreg:
		if sxx == 0 {
			return NULL, .Ok
		}
		slope := sxy / sxx
		intercept := my - slope * mx
		r2: f64 = 1
		if syy != 0 {
			r := pearson_r(sxx, syy, sxy)
			r2 = r * r
		}
		obj := make_object(h, 3) or_return
		defer if status != .Ok { release(h, obj) }
		put_static_kv(h, &obj, "slope", double_value(slope)) or_return
		put_static_kv(h, &obj, "intercept", double_value(intercept)) or_return
		put_static_kv(h, &obj, "r2", double_value(r2)) or_return
		return obj, .Ok
	}
	return NULL, .Ok
}

// Array normalizers (`fractions`, `zscore`, `minmax_scale`), NaN-order-independent and overflow-safe.
@(require_results)
scale_array :: proc(h: ^Heap, v: Value, op: Scale_Op) -> (res: Value, status: Status) {
	nums, ok := extract_f64_slice(h, v) or_return
	if !ok { return NULL, .Error }
	alloc := heap_allocator(h)
	defer if nums != nil { delete(nums, alloc) }
	n := len(nums)
	out := make_array(h, n) or_return
	defer if status != .Ok { release(h, out) }
	if n == 0 {
		return out, .Ok
	}

	switch op {
	case .Fractions:
		total := f64(0)
		for x in nums { total += x }
		for x in nums {
			val := NULL if total == 0 else double_value(x / total)
			append_owned(h, &out, val) or_return
		}
	case .Zscore:
		mean := f64(0)
		for x in nums { mean += x }
		mean /= f64(n)
		m2 := f64(0)
		for x in nums {
			d := x - mean
			m2 += d * d
		}
		sd := math.sqrt(m2 / f64(n))
		for x in nums {
			z := f64(0) if sd == 0 else (x - mean) / sd
			append_owned(h, &out, double_value(z)) or_return
		}
	case .Minmax:
		has_nan := false
		lo, hi := nums[0], nums[0]
		for x in nums {
			if math.is_nan(x) {
				has_nan = true
				break
			}
			if x < lo { lo = x }
			if x > hi { hi = x }
		}
		if has_nan {
			for _ in nums {
				append_owned(h, &out, double_value(math.nan_f64())) or_return
			}
		} else {
			half_span := hi * 0.5 - lo * 0.5
			for x in nums {
				s := f64(0) if half_span == 0 else (x * 0.5 - lo * 0.5) / half_span
				append_owned(h, &out, double_value(s)) or_return
			}
		}
	}
	return out, .Ok
}

// Median absolute deviation `median(|x_i - median(x)|)` of a numeric array; `null` for empty.
@(require_results)
mad :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	nums, ok := extract_f64_slice(h, v) or_return
	if !ok { return NULL, .Error }
	alloc := heap_allocator(h)
	defer if nums != nil { delete(nums, alloc) }
	if len(nums) == 0 {
		return NULL, .Ok
	}
	for x in nums {
		if math.is_nan(x) {
			return double_value(math.nan_f64()), .Ok
		}
	}
	base_sort.by(nums, f64_total_less)
	med := sorted_quantile(nums, 0.50)
	for &x in nums {
		x = abs(x - med)
	}
	base_sort.by(nums, f64_total_less)
	return double_value(sorted_quantile(nums, 0.50)), .Ok
}

// Most frequent value in an array (ties broken by first occurrence, NaN-safe); `null` for empty.
@(require_results)
mode :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	xs := built(h, v) or_return
	defer release(h, xs)
	items := items_of(xs)
	if len(items) == 0 {
		return NULL, .Ok
	}
	seen: Value_Set
	value_set_init(&seen, h)
	defer value_set_destroy(&seen)
	for it in items {
		_, _ = value_set_add(&seen, it) or_return
	}
	best_i := 0
	best_cnt := u32(0)
	for e, i in seen.entries {
		if e.count > best_cnt {
			best_cnt = e.count
			best_i = i
		}
	}
	return retain(seen.entries[best_i].val), .Ok
}
