package base_sort

// Polymorphic 3-way Dutch-flag introselect with in-place heapsort fallback.
// Guarantees O(n) average time, O(n) on heavy duplicates, O(n log n) worst-case time, and zero allocations.

@(private = "file")
heapsort_slice_by :: proc(
	xs: []$T,
	user: rawptr,
	$cmp: proc(a, b: T, user: rawptr) -> int,
) {
	n := len(xs)
	if n <= 1 {
		return
	}
	sift :: proc(a: []T, start, end: int, u: rawptr) {
		root := start
		for {
			child := root * 2 + 1
			if child > end {
				break
			}
			if child + 1 <= end && cmp(a[child], a[child + 1], u) < 0 {
				child += 1
			}
			if cmp(a[root], a[child], u) < 0 {
				a[root], a[child] = a[child], a[root]
				root = child
			} else {
				break
			}
		}
	}
	for start := (n - 2) / 2; start >= 0; start -= 1 {
		sift(xs, start, n - 1, user)
	}
	for end := n - 1; end > 0; end -= 1 {
		xs[end], xs[0] = xs[0], xs[end]
		sift(xs, 0, end - 1, user)
	}
}

// Places the element that sorting `xs` by `cmp` would put at index `k` into `xs[k]`,
// partitioning `xs[:k]` <= `xs[k]` <= `xs[k + 1:]`.
// Optional `tick` runs once per partition; returning `false` aborts early and returns `false`.
introselect_by :: proc(
	xs: []$T,
	k: int,
	user: rawptr,
	$cmp: proc(a, b: T, user: rawptr) -> int,
	tick: proc(user: rawptr) -> bool = nil,
) -> bool {
	if len(xs) <= 1 || k < 0 || k >= len(xs) {
		return true
	}
	lo, hi := 0, len(xs) - 1
	budget := 64
	for lo < hi {
		if tick != nil && !tick(user) {
			return false
		}
		if budget == 0 {
			heapsort_slice_by(xs[lo:hi + 1], user, cmp)
			return true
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
