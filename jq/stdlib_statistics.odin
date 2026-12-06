package jq

import "core:math"
import "stury:lib/query"

// Statistics over arrays of numbers: the sum, the mean, the population variance and deviation, quantiles, and how often
// each value occurs. Integers stay exact wherever the answer is one.

// The elements of array `v`, built, each a number read out of any document or overlay, so that no later step parses
// text: another value is a `.Types` error of `.Aggregate` naming it, a non-array one of `.Iterate`.
@(private = "file", require_results)
numbers_in :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	if query.type_of(v) != .Array {
		return query.NULL, query.fail(h, .Types, .Iterate, v)
	}
	xs := query.built(h, v) or_return
	held := false
	for x in query.items_of(xs) {
		if !query.is_number(x) {
			query.release(h, xs)
			return query.NULL, query.fail(h, .Types, .Aggregate, x)
		}
		held ||= x.kind == .Node || x.kind == .Overlay
	}
	if !held {
		return xs, .Ok
	}
	defer query.release(h, xs)
	out := query.make_array(h, query.length_of(h, xs)) or_return
	for x in query.items_of(xs) {
		n, s := query.number_of(h, x)
		if s == .Ok {
			s = query.append_owned(h, &out, n)
		}
		if s != .Ok {
			query.release(h, out)
			return query.NULL, s
		}
	}
	return out, .Ok
}

// The mean of the numbers of array `v`, an integer when it is one; null for none.
@(require_results)
mean :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	xs := numbers_in(h, v) or_return
	defer query.release(h, xs)
	return mean_of(h, query.items_of(xs))
}

// The population variance of the numbers of array `v`, over their count; null for none.
@(require_results)
variance :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	xs := numbers_in(h, v) or_return
	defer query.release(h, xs)
	items := query.items_of(xs)
	if len(items) == 0 {
		return query.NULL, .Ok
	}
	m := mean_of(h, items) or_return
	defer query.release(h, m)
	acc := query.int_value(0)
	defer query.release(h, acc)
	for x in items {
		d := query.num_sub(h, x, m) or_return
		sq, s := query.num_mul(h, d, d)
		query.release(h, d)
		if s == .Ok {
			next: query.Value
			next, s = query.num_add(h, acc, sq)
			query.release(h, sq)
			query.release(h, acc)
			acc = next
		}
		if s != .Ok {
			return query.NULL, s
		}
	}
	return query.num_div(h, acc, query.int_value(i64(len(items))))
}

// The population standard deviation of the numbers of array `v`, a double; null for none.
@(require_results)
deviation :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	r := variance(h, v) or_return
	if r.kind == .Null {
		return r, .Ok
	}
	defer query.release(h, r)
	return query.double_value(math.sqrt(query.as_f64(r))), .Ok
}

// The value at `p`, from 0 to 1, of the numbers of array `v` in order, interpolated linearly between neighbours
// (Hyndman and Fan's type 7); null for none. Another `p` is a `.Range` error of `.Aggregate`.
@(require_results)
quantile :: proc(h: ^query.Heap, v: query.Value, p: query.Value) -> (res: query.Value, status: query.Status) {
	if !query.is_number(p) || !(query.as_f64(p) >= 0 && query.as_f64(p) <= 1) {
		return query.NULL, query.fail(h, .Range, .Aggregate, p, detail = "quantile")
	}
	xs := numbers_in(h, v) or_return
	defer query.release(h, xs)
	n := len(query.items_of(xs))
	if n == 0 {
		return query.NULL, .Ok
	}
	alloc := query.heap_allocator(h)
	items := make([]query.Value, n, alloc)
	if items == nil {
		return query.NULL, query.fail_memory(h)
	}
	defer delete(items, alloc)
	copy(items, query.items_of(xs))
	at := f64(n - 1) * query.as_f64(p)
	lo, hi := int(math.floor(at)), int(math.ceil(at))
	select_nth(h, items, lo)
	if lo == hi {
		return query.number_of(h, items[lo])
	}
	// After the selection every element past `lo` is at least `items[lo]`, and `hi` is the least of them.
	hi = lo + 1
	for i in lo + 2 ..< n {
		if query.compare_numbers(h, items[i], items[hi]) < 0 {
			hi = i
		}
	}
	gap := query.num_sub(h, items[hi], items[lo]) or_return
	part, s := query.num_mul(h, gap, query.double_value(at - f64(lo)))
	query.release(h, gap)
	if s != .Ok {
		return query.NULL, s
	}
	defer query.release(h, part)
	return query.num_add(h, items[lo], part)
}

// Moves the element that a sort of numbers `xs` would put at `k` to `xs[k]`, with no smaller one after it and no larger
// one before it, in the order `compare_numbers` has (NaN first).
@(private = "file")
select_nth :: proc(h: ^query.Heap, xs: []query.Value, k: int) {
	lo, hi := 0, len(xs) - 1
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if query.compare_numbers(h, xs[mid], xs[lo]) < 0 { xs[mid], xs[lo] = xs[lo], xs[mid] }
		if query.compare_numbers(h, xs[hi], xs[lo]) < 0  { xs[hi], xs[lo] = xs[lo], xs[hi] }
		if query.compare_numbers(h, xs[hi], xs[mid]) < 0 { xs[hi], xs[mid] = xs[mid], xs[hi] }
		pivot := xs[mid]
		i, j := lo, hi
		for i <= j {
			for query.compare_numbers(h, xs[i], pivot) < 0 { i += 1 }
			for query.compare_numbers(h, xs[j], pivot) > 0 { j -= 1 }
			if i <= j {
				xs[i], xs[j] = xs[j], xs[i]
				i, j = i + 1, j - 1
			}
		}
		if k <= j {
			hi = j
		} else if k >= i {
			lo = i
		} else {
			return
		}
	}
}

// The median of the numbers of array `v`: its quantile at one half.
@(require_results)
median :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	return quantile(h, v, query.double_value(0.5))
}

// `[{value, count}]` of the elements of array `v`: each distinct one by `coll` and how often it occurs, the largest
// count first, equal counts in the order of their values.
@(require_results)
frequency :: proc(h: ^query.Heap, v: query.Value, coll := query.JSON_ORDER) -> (res: query.Value, status: query.Status) {
	runs := query.runs_by(h, v, query.ABSENT, .Group, coll) or_return
	defer query.release(h, runs)
	groups := query.items_of(runs)
	out := query.make_array(h, len(groups)) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	alloc := query.heap_allocator(h)
	counts := make([]query.Value, len(groups), alloc)
	if counts == nil && len(groups) > 0 {
		return query.NULL, query.fail_memory(h)
	}
	defer delete(counts, alloc)
	for g, i in groups {
		counts[i] = query.int_value(i64(query.length_of(h, g)))
		row, s := query.make_object(h, 2)
		if s == .Ok {
			s = query.object_put(h, &row, query.text_borrowed("value"), query.retain(query.items_of(g)[0]))
		}
		if s == .Ok {
			s = query.object_put(h, &row, query.text_borrowed("count"), counts[i])
		}
		if s != .Ok {
			query.release(h, row)
			return query.NULL, s
		}
		query.append_owned(h, &out, row) or_return
	}
	query.sort_values(h, query.items_of(out), counts, coll, descending = true) or_return
	return out, .Ok
}

@(private = "file")
sum_of :: proc(h: ^query.Heap, xs: []query.Value) -> (res: query.Value, status: query.Status) {
	if len(xs) == 0 {
		return query.NULL, .Ok
	}
	acc := query.number_of(h, xs[0]) or_return
	for x in xs[1:] {
		next, s := query.num_add(h, acc, x)
		query.release(h, acc)
		if s != .Ok {
			return query.NULL, s
		}
		acc = next
	}
	return acc, .Ok
}

@(private = "file")
mean_of :: proc(h: ^query.Heap, xs: []query.Value) -> (res: query.Value, status: query.Status) {
	if len(xs) == 0 {
		return query.NULL, .Ok
	}
	total := sum_of(h, xs) or_return
	defer query.release(h, total)
	return query.num_div(h, total, query.int_value(i64(len(xs))))
}

// Where `x` is in sorted array `v` under collation `coll`: its index when an element equals it, else minus one
// minus the index where it would go. The probe is the middle of the half-open range still open, rounded down, so the
// element found among equal ones is the same whatever the caller.
search_sorted :: proc(h: ^query.Heap, v: query.Value, x: query.Value, coll := query.JSON_ORDER) -> (res: i64, status: query.Status) {
	if query.type_of(v) != .Array {
		return 0, query.fail(h, .Types, .Search, v)
	}
	lo, hi := 0, query.length_of(h, v)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		e := query.element(h, v, mid) or_return
		order, s := query.compare(h, e, x, coll)
		query.release(h, e)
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
