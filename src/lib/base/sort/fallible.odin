package base_sort

// Allocation-free, freestanding-safe parametric merge sort and binary max-heap helpers
// with fallible comparators `(less: bool, err: E)` that abort immediately on non-zero `err`.

// Stable bottom-up merge sort over `items` using caller-provided `scratch` (`len(scratch) >= len(items)`),
// performing zero allocations and aborting immediately on the first non-zero error returned by `less_err`.
// `scratch` must not overlap `items`; on non-zero error, `items` may be left partially modified.
@(require_results)
merge_sort_by :: proc(
	items: []$T,
	scratch: []T,
	ctx: $C,
	less_err: proc(ctx: C, a, b: T) -> (bool, $E),
) -> E {
	zero: E
	n := len(items)
	if n <= 1 {
		return zero
	}
	assert(len(scratch) >= n)
	src := items
	dst := scratch[:n]
	for width := 1; width < n; {
		for lo := 0; lo < n; {
			mid := lo + width if width < n - lo else n
			hi := mid + width if width < n - mid else n
			i, j, k := lo, mid, lo
			for i < mid && j < hi {
				less, err := less_err(ctx, src[j], src[i])
				if err != zero {
					return err
				}
				if less {
					dst[k] = src[j]
					j += 1
				} else {
					dst[k] = src[i]
					i += 1
				}
				k += 1
			}
			if i < mid {
				copy(dst[k:], src[i:mid])
				k += mid - i
			}
			if j < hi {
				copy(dst[k:], src[j:hi])
			}
			lo = hi
		}
		src, dst = dst, src
		if width >= n - width {
			break
		}
		width *= 2
	}
	if raw_data(src) != raw_data(items) {
		copy(items, src)
	}
	return zero
}

// Sifts element at `idx` upward in binary max-heap `heap` ordered by `less_err` (`heap[0]` is maximal),
// aborting immediately on the first non-zero error returned by `less_err`.
@(require_results)
heap_sift_up_by :: proc(
	heap: []$T,
	idx: int,
	ctx: $C,
	less_err: proc(ctx: C, a, b: T) -> (bool, $E),
) -> E {
	zero: E
	if idx <= 0 || idx >= len(heap) {
		return zero
	}
	i := idx
	for i > 0 {
		parent := (i - 1) >> 1
		less, err := less_err(ctx, heap[parent], heap[i])
		if err != zero {
			return err
		}
		if !less {
			break
		}
		heap[i], heap[parent] = heap[parent], heap[i]
		i = parent
	}
	return zero
}

// Sifts element at `idx` downward in binary max-heap `heap` ordered by `less_err` (`heap[0]` is maximal),
// aborting immediately on the first non-zero error returned by `less_err`.
@(require_results)
heap_sift_down_by :: proc(
	heap: []$T,
	idx: int,
	ctx: $C,
	less_err: proc(ctx: C, a, b: T) -> (bool, $E),
) -> E {
	zero: E
	n := len(heap)
	if idx < 0 || idx >= n {
		return zero
	}
	i := idx
	for {
		if i >= n / 2 {
			break
		}
		left := i * 2 + 1
		best := left
		right := left + 1
		if right < n {
			less, err := less_err(ctx, heap[left], heap[right])
			if err != zero {
				return err
			}
			if less {
				best = right
			}
		}
		less, err := less_err(ctx, heap[i], heap[best])
		if err != zero {
			return err
		}
		if !less {
			break
		}
		heap[i], heap[best] = heap[best], heap[i]
		i = best
	}
	return zero
}
