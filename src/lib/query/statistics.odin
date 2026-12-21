package query

import "core:math"
import base_sort "stury:lib/base/sort"

// Statistics over arrays of numbers: the sum, the mean, the population and sample variance and deviation, quantiles,
// and how often each value occurs. Integers stay exact wherever the answer is one.

// The elements of array `v`, built, each a number read out of any document or overlay, so that no later step parses
// text: another value is a `.Types` error of `.Aggregate` naming it, a non-array one of `.Iterate`.
// When `skip_nulls` is true, `.Null` and `.Absent` elements are omitted instead of failing.
@(private, require_results)
numbers_in :: proc(h: ^Heap, v: Value, skip_nulls := false) -> (res: Value, status: Status) {
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	xs := built(h, v) or_return
	held := false
	has_null := false
	for x in items_of(xs) {
		if skip_nulls && is_null_or_absent(x) {
			has_null = true
			continue
		}
		if !is_number(x) {
			release(h, xs)
			return NULL, fail(h, .Types, .Aggregate, x)
		}
		held ||= x.kind == .Node || x.kind == .Overlay
	}
	if !held && !has_null {
		return xs, .Ok
	}
	defer release(h, xs)
	out := make_array(h, length_of(h, xs)) or_return
	for x in items_of(xs) {
		if skip_nulls && is_null_or_absent(x) {
			continue
		}
		n, s := number_of(h, x)
		if s == .Ok {
			s = append_owned(h, &out, n)
		}
		if s != .Ok {
			release(h, out)
			return NULL, s
		}
	}
	return out, .Ok
}

// The mean of the numbers of array `v`, an integer when it is one; null for none.
@(require_results)
mean :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	xs := numbers_in(h, v, skip_nulls = true) or_return
	defer release(h, xs)
	return mean_of(h, items_of(xs))
}

// The variance of the numbers of array `v`, over their count (or count - 1 when `sample` is true);
// null for empty (or fewer than two when `sample` is true).
@(require_results)
variance :: proc(h: ^Heap, v: Value, sample := false) -> (res: Value, status: Status) {
	xs := numbers_in(h, v, skip_nulls = true) or_return
	defer release(h, xs)
	items := items_of(xs)
	if len(items) < (2 if sample else 1) {
		return NULL, .Ok
	}
	m := mean_of(h, items) or_return
	defer release(h, m)
	acc := int_value(0)
	defer release(h, acc)
	for x in items {
		d := num_sub(h, x, m) or_return
		sq, s := num_mul(h, d, d)
		release(h, d)
		if s == .Ok {
			next: Value
			next, s = num_add(h, acc, sq)
			release(h, sq)
			release(h, acc)
			acc = next
		}
		if s != .Ok {
			return NULL, s
		}
	}
	denom := i64(len(items) - 1) if sample else i64(len(items))
	if m.kind == .Double && acc.kind == .Double && math.is_inf(acc.f, 0) {
		mv := m.f
		s := f64(0)
		all_finite := !math.is_nan(mv) && !math.is_inf(mv, 0)
		for x in items {
			xf := as_f64(x)
			if math.is_nan(xf) || math.is_inf(xf, 0) {
				all_finite = false
				break
			}
			d := math.abs(xf - mv)
			if d > s { s = d }
		}
		if all_finite && s > 0 {
			ss := f64(0)
			for x in items {
				d := (as_f64(x) - mv) / s
				ss += d * d
			}
			return double_value((ss / f64(denom)) * s * s), .Ok
		}
	}
	return num_div(h, acc, int_value(denom))
}

// The standard deviation of the numbers of array `v`, a double; null for empty (or fewer than two when `sample`).
@(require_results)
stddev :: proc(h: ^Heap, v: Value, sample := false) -> (res: Value, status: Status) {
	r := variance(h, v, sample) or_return
	if r.kind == .Null {
		return r, .Ok
	}
	defer release(h, r)
	return double_value(math.sqrt(as_f64(r))), .Ok
}

// Expresses clean decimal quantiles (up to 6 fractional digits, e.g. 0.95 -> 950000/1000000) as an exact ratio
// so linear interpolation avoids binary float drift like `9.549999999999999` for `0.95` on `1..10`.
quantile_decimal_ratio :: proc "contextless" (p: f64) -> (num, den: u64, ok: bool) {
	SCALE :: u64(1_000_000)
	scaled := p * f64(SCALE)
	rounded := math.round(scaled)
	if math.abs(scaled - rounded) <= 1e-9 && rounded >= 0 && rounded <= f64(SCALE) && (rounded != 0 || p == 0) && (rounded != f64(SCALE) || p == 1) {
		return u64(rounded), SCALE, true
	}
	return 0, 0, false
}

// Overflow-safe linear interpolation between `lo` and `hi` (preserving exact decimal ratio when both fit `|v| < 1e200`).
quantile_lerp_f64 :: proc "contextless" (lo, hi: f64, rem, den: u64, exact_dec: bool, t: f64) -> f64 {
	if lo == hi { return lo }
	if exact_dec {
		if math.abs(lo) < 1e200 && math.abs(hi) < 1e200 {
			return (lo * f64(den - rem) + hi * f64(rem)) / f64(den)
		}
		w := f64(rem) / f64(den)
		return lo * (f64(den - rem) / f64(den)) + hi * w
	}
	if math.is_inf(lo, 0) || math.is_inf(hi, 0) {
		return lo + (hi - lo) * t
	}
	return lo * (1.0 - t) + hi * t
}

// Type-7 linear interpolation quantile over a mutable non-empty slice of already-validated numbers, partitioning in place.
@(private = "file", require_results)
quantile_from_slice :: proc(h: ^Heap, items: []Value, p: f64) -> (res: Value, status: Status) {
	n := len(items)
	p_num, p_den, exact_dec := quantile_decimal_ratio(p)
	exact_dec &&= u64(n - 1) <= max(u64) / p_den
	lo, hi: int
	rem: u64
	at: f64
	if exact_dec {
		prod := u64(n - 1) * p_num
		lo = int(prod / p_den)
		rem = prod % p_den
		hi = lo if rem == 0 else lo + 1
	} else {
		at = f64(n - 1) * p
		lo, hi = int(math.floor(at)), int(math.ceil(at))
	}
	select_nth(h, items, lo)
	if lo == hi {
		return number_of(h, items[lo])
	}
	// After the selection every element past `lo` is at least `items[lo]`, and `hi` is the least of them.
	hi = lo + 1
	for i in lo + 2 ..< n {
		if compare_numbers(h, items[i], items[hi]) < 0 {
			hi = i
		}
	}
	if items[lo].kind == .Double || items[hi].kind == .Double {
		lo_v, hi_v := as_f64(items[lo]), as_f64(items[hi])
		if math.abs(lo_v) >= 1e200 || math.abs(hi_v) >= 1e200 {
			return double_value(quantile_lerp_f64(lo_v, hi_v, rem, p_den, exact_dec, at - f64(lo))), .Ok
		}
	}
	gap := num_sub(h, items[hi], items[lo]) or_return
	part: Value
	s: Status
	if exact_dec {
		scaled: Value
		scaled, s = num_mul(h, gap, int_value(i64(rem)))
		release(h, gap)
		if s != .Ok { return NULL, s }
		part, s = num_div(h, scaled, int_value(i64(p_den)))
		release(h, scaled)
		if s != .Ok { return NULL, s }
	} else {
		part, s = num_mul(h, gap, double_value(at - f64(lo)))
		release(h, gap)
		if s != .Ok { return NULL, s }
	}
	defer release(h, part)
	return num_add(h, items[lo], part)
}

// The value at `p`, from 0 to 1, of the numbers of array `v` in order, interpolated linearly between neighbours
// (Hyndman and Fan's type 7); null for none. Another `p` is a `.Range` error of `.Aggregate`.
@(require_results)
quantile :: proc(h: ^Heap, v: Value, p: Value) -> (res: Value, status: Status) {
	if !is_number(p) || !(as_f64(p) >= 0 && as_f64(p) <= 1) {
		return NULL, fail(h, .Range, .Aggregate, p, detail = "quantile")
	}
	xs := numbers_in(h, v, skip_nulls = true) or_return
	defer release(h, xs)
	n := len(items_of(xs))
	if n == 0 {
		return NULL, .Ok
	}
	alloc := heap_allocator(h)
	items := make([]Value, n, alloc)
	if items == nil {
		return NULL, fail_memory(h)
	}
	defer delete(items, alloc)
	copy(items, items_of(xs))
	return quantile_from_slice(h, items, as_f64(p))
}

// Moves the element that a sort of numbers `xs` would put at `k` to `xs[k]`, with no smaller one after it and no larger
// one before it, in the order `compare_numbers` has (NaN first).
@(private = "file")
select_nth :: proc(h: ^Heap, xs: []Value, k: int) {
	cmp :: #force_inline proc(a, b: Value, raw: rawptr) -> int {
		return compare_numbers((^Heap)(raw), a, b)
	}
	_ = base_sort.introselect_by(xs, k, h, cmp)
}

// The median of the numbers of array `v`: its quantile at one half.
@(require_results)
median :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	return quantile(h, v, double_value(0.5))
}

// The interquartile range of the numbers of array `v`: its quantile at three quarters minus its quantile at one
// quarter; null for none. Extracts and copies once, partitioning twice in place.
@(require_results)
iqr :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	xs := numbers_in(h, v, skip_nulls = true) or_return
	defer release(h, xs)
	n := len(items_of(xs))
	if n == 0 {
		return NULL, .Ok
	}
	alloc := heap_allocator(h)
	items := make([]Value, n, alloc)
	if items == nil {
		return NULL, fail_memory(h)
	}
	defer delete(items, alloc)
	copy(items, items_of(xs))
	hi := quantile_from_slice(h, items, 0.75) or_return
	defer release(h, hi)
	lo := quantile_from_slice(h, items, 0.25) or_return
	defer release(h, lo)
	return num_sub(h, hi, lo)
}

// `[{value, count}]` of the elements of array `v`: each distinct one by `coll` and how often it occurs, the largest
// count first, equal counts in the order of their values.
@(require_results)
frequency :: proc(h: ^Heap, v: Value, coll := JSON_ORDER) -> (res: Value, status: Status) {
	runs := runs_by(h, v, ABSENT, .Group, coll) or_return
	defer release(h, runs)
	groups := items_of(runs)
	out := make_array(h, len(groups)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	alloc := heap_allocator(h)
	counts := make([]Value, len(groups), alloc)
	if counts == nil && len(groups) > 0 {
		return NULL, fail_memory(h)
	}
	defer delete(counts, alloc)
	for g, i in groups {
		counts[i] = int_value(i64(length_of(h, g)))
		row, s := make_object(h, 2)
		if s == .Ok {
			s = object_put_fresh(h, &row, text_borrowed("value"), retain(items_of(g)[0]))
		}
		if s == .Ok {
			s = object_put_fresh(h, &row, text_borrowed("count"), counts[i])
		}
		if s != .Ok {
			release(h, row)
			return NULL, s
		}
		append_owned(h, &out, row) or_return
	}
	sort_values(h, items_of(out), counts, coll, descending = true) or_return
	return out, .Ok
}

@(private = "file")
sum_of :: proc(h: ^Heap, xs: []Value) -> (res: Value, status: Status) {
	if len(xs) == 0 {
		return NULL, .Ok
	}
	acc := number_of(h, xs[0]) or_return
	for x in xs[1:] {
		next, s := num_add(h, acc, x)
		release(h, acc)
		if s != .Ok {
			return NULL, s
		}
		acc = next
	}
	return acc, .Ok
}

@(private = "file")
mean_of :: proc(h: ^Heap, xs: []Value) -> (res: Value, status: Status) {
	if len(xs) == 0 {
		return NULL, .Ok
	}
	has_double := false
	for x in xs {
		if x.kind == .Double {
			has_double = true
			break
		}
	}
	if !has_double {
		total := sum_of(h, xs) or_return
		defer release(h, total)
		return num_div(h, total, int_value(i64(len(xs))))
	}
	acc: Num_Accum
	all_finite := true
	max_abs := f64(0)
	for x in xs {
		fv := as_f64(x)
		if math.is_nan(fv) || math.is_inf(fv, 0) {
			all_finite = false
		} else if a := math.abs(fv); a > max_abs {
			max_abs = a
		}
		num_accum_add_value(&acc, x)
	}
	res = num_accum_avg(&acc)
	if all_finite && max_abs > 0 && res.kind == .Double && math.is_inf(res.f, 0) {
		sum_s := f64(0)
		for x in xs {
			sum_s += as_f64(x) / max_abs
		}
		return double_value((sum_s / f64(len(xs))) * max_abs), .Ok
	}
	return res, .Ok
}

// Where `x` is in sorted array `v` under collation `coll`: its index when an element equals it, else minus one
// minus the index where it would go. The probe is the middle of the half-open range still open, rounded down, so the
// element found among equal ones is the same whatever the caller.
search_sorted :: proc(h: ^Heap, v: Value, x: Value, coll := JSON_ORDER) -> (res: i64, status: Status) {
	if type_of(v) != .Array {
		return 0, fail(h, .Types, .Search, v)
	}
	lo, hi := 0, length_of(h, v)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		e := element(h, v, mid) or_return
		order, s := compare(h, e, x, coll)
		release(h, e)
		if s != .Ok {
			return 0, s
		}
		switch {
		case order == 0:
			return i64(mid), .Ok
		case order < 0:
			lo = mid + 1
		case:
			hi = mid
		}
	}
	return i64(-1 - lo), .Ok
}

// Exponentially weighted moving average of the numbers of array `v` with weight `alpha` in `(0, 1]`; null for none.
@(require_results)
ewma :: proc(h: ^Heap, v: Value, alpha: Value) -> (res: Value, status: Status) {
	if !is_number(alpha) {
		return NULL, fail(h, .Types, .Aggregate, alpha, detail = "ewma alpha must be a number in (0, 1]")
	}
	a := as_f64(alpha)
	if !(a > 0 && a <= 1) {
		return NULL, fail(h, .Range, .Aggregate, alpha, detail = "ewma alpha must be a number in (0, 1]")
	}
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	cur, cst := cursor_open(h, v)
	if cst != .Ok {
		return NULL, cst
	}
	defer cursor_close(&cur)
	started := false
	acc := f64(0)
	for {
		_, elem, ok, nst := cursor_next(h, &cur)
		if nst != .Ok {
			return NULL, nst
		}
		if !ok {
			break
		}
		defer release(h, elem)
		if is_null_or_absent(elem) {
			continue
		}
		if !is_number(elem) {
			return NULL, fail(h, .Types, .Aggregate, elem)
		}
		x := as_f64(elem)
		acc = x if (!started || a == 1) else a * x + (1 - a) * acc
		started = true
	}
	if !started {
		return NULL, .Ok
	}
	return double_value(acc), .Ok
}
