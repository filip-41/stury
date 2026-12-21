package base_sort

// Polymorphic 3-way Dutch-flag introselect with in-place heapsort fallback.
// Guarantees O(n) average time, O(n) on heavy duplicates, O(n log n) worst-case time, and zero allocations.

// Places the element that sorting `xs` by `cmp` would put at index `k` into `xs[k]`,
// partitioning `xs[:k]` <= `xs[k]` <= `xs[k + 1:]`. Out-of-range `k` is a no-op returning `true`.
// Optional `tick` runs per partition and per heapsort fallback step; returning `false` aborts early.
introselect_by :: proc(
	xs: []$T,
	k: int,
	user: rawptr,
	$cmp: proc(a, b: T, user: rawptr) -> int,
	tick: proc(user: rawptr) -> bool = nil,
) -> bool {
	if len(xs) <= 1 || k < 0 || k >= len(xs) || size_of(T) == 0 {
		return true
	}
	lo, hi := 0, len(xs) - 1
	budget := 0
	for m := len(xs); m > 1; m >>= 1 {
		budget += 2
	}
	for lo < hi {
		if tick != nil && !tick(user) {
			return false
		}
		if hi - lo == 1 {
			if cmp(xs[hi], xs[lo], user) < 0 {
				xs[lo], xs[hi] = xs[hi], xs[lo]
			}
			return true
		}
		if budget == 0 {
			less :: proc(a, b, u: rawptr) -> bool {
				return cmp((^T)(a)^, (^T)(b)^, u) < 0
			}
			return heapsort_bytes(raw_data(xs[lo:hi + 1]), hi - lo + 1, size_of(T), less, user, tick)
		}
		budget -= 1
		mid := lo + (hi - lo) / 2
		if cmp(xs[mid], xs[lo], user) < 0 { xs[lo], xs[mid] = xs[mid], xs[lo] }
		if cmp(xs[hi], xs[lo], user) < 0  { xs[lo], xs[hi] = xs[hi], xs[lo] }
		if cmp(xs[hi], xs[mid], user) < 0 { xs[mid], xs[hi] = xs[hi], xs[mid] }
		pivot := xs[mid]
		lt, i, gt := lo, lo, hi
		for i <= gt {
			c := cmp(xs[i], pivot, user)
			if c < 0 {
				xs[lt], xs[i] = xs[i], xs[lt]
				lt += 1
				i += 1
			} else if c > 0 {
				xs[i], xs[gt] = xs[gt], xs[i]
				gt -= 1
			} else {
				i += 1
			}
		}
		if k < lt {
			hi = lt - 1
		} else if k > gt {
			lo = gt + 1
		} else {
			return true
		}
	}
	return true
}
