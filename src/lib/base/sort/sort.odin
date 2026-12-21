package base_sort

import "base:intrinsics"
import "base:runtime"

// Compact, allocation-free, type-erased sorting helpers.
//
// Avoids monomorphizing `core:slice`'s large polymorphic `hodgepodge_sort` per distinct element type
// (~45-55 KiB of code per type in `-o:speed`). Each generic wrapper emits only a tiny comparator thunk
// calling the shared `sort_bytes` (introsort) or `merge_sort` (stack-buffered / in-place merge sort).

@(private)
Compare_Proc :: #type proc(a, b, user: rawptr) -> bool

@(private = "file")
SWAP_BUF_BYTES :: 256

@(private = "file")
MERGE_BUF_BYTES :: 4096

@(private = "file")
INSERTION_LIMIT :: 16

@(private = "file")
BUF_ALIGN :: 16

@(private = "file")
Swap_Buf :: struct #align(BUF_ALIGN) {
	data: [SWAP_BUF_BYTES]u8,
}

@(private = "file")
Merge_Buf :: struct #align(BUF_ALIGN) {
	data: [MERGE_BUF_BYTES]u8,
}

// Loads a `T` from `p`, using a byte copy only when `align_of(T) > BUF_ALIGN`
// (scratch buffers are guaranteed 16-byte aligned; standard ABI stack alignment).
@(private = "file")
load_elem :: #force_inline proc "contextless" (p: rawptr, $T: typeid) -> T {
	when align_of(T) <= BUF_ALIGN {
		return (^T)(p)^
	} else {
		v: T = ---
		intrinsics.mem_copy_non_overlapping(&v, p, size_of(T))
		return v
	}
}

// Sorts `s` in ascending order using `<`.
ordered :: proc(s: []$T) where intrinsics.type_is_ordered(T) {
	if len(s) <= 1 || size_of(T) == 0 {
		return
	}
	cmp :: proc(a, b, _: rawptr) -> bool {
		return (^T)(a)^ < (^T)(b)^
	}
	sort_bytes(raw_data(s), len(s), size_of(T), cmp, nil)
}

// Sorts `s` in place (not guaranteed stable) according to `less`.
by :: proc(s: []$T, less: proc(a, b: T) -> bool) {
	if len(s) <= 1 || size_of(T) == 0 {
		return
	}
	cmp :: proc(a, b, user: rawptr) -> bool {
		fn := (proc(a, b: T) -> bool)(user)
		return fn(load_elem(a, T), load_elem(b, T))
	}
	sort_bytes(raw_data(s), len(s), size_of(T), cmp, rawptr(less))
}

// Sorts `s` in place according to `less`, passing `user` to each comparison.
// Set `stable = true` to preserve the relative order of equal elements.
by_with_data :: proc(s: []$T, less: proc(a, b: T, user: rawptr) -> bool, user: rawptr, stable := false) {
	if len(s) <= 1 || size_of(T) == 0 {
		return
	}
	Ctx :: struct {
		fn:   proc(a, b: T, user: rawptr) -> bool,
		user: rawptr,
	}
	ctx := Ctx{fn = less, user = user}
	cmp :: proc(a, b, p: rawptr) -> bool {
		c := (^Ctx)(p)
		return c.fn(load_elem(a, T), load_elem(b, T), c.user)
	}
	if stable {
		merge_sort(([^]u8)(raw_data(s)), 0, len(s), size_of(T), cmp, &ctx)
	} else {
		sort_bytes(raw_data(s), len(s), size_of(T), cmp, &ctx)
	}
}

// Stably sorts `s` in place according to `less`, preserving the relative order of equal elements.
stable_by :: proc(s: []$T, less: proc(a, b: T) -> bool) {
	if len(s) <= 1 || size_of(T) == 0 {
		return
	}
	cmp :: proc(a, b, user: rawptr) -> bool {
		fn := (proc(a, b: T) -> bool)(user)
		return fn(load_elem(a, T), load_elem(b, T))
	}
	merge_sort(([^]u8)(raw_data(s)), 0, len(s), size_of(T), cmp, rawptr(less))
}

// In-place O(n log n) worst-case introsort over `count` elements of `size` bytes at `base`.
@(private = "file")
sort_bytes :: proc(base: rawptr, count, size: int, less: Compare_Proc, user: rawptr) {
	p := ([^]u8)(base)
	depth := 0
	for n := count; n > 1; n >>= 1 {
		depth += 2
	}
	introsort(p, 0, count, size, depth, less, user)
}

@(private = "file")
elem_ptr :: #force_inline proc "contextless" (base: [^]u8, i, size: int) -> [^]u8 #no_bounds_check {
	return base[i * size:]
}

@(private = "file")
swap_bytes :: proc "contextless" (a, b: [^]u8, size: int) #no_bounds_check {
	if a == b {
		return
	}
	tmp: [SWAP_BUF_BYTES]u8 = ---
	if size <= SWAP_BUF_BYTES {
		intrinsics.mem_copy_non_overlapping(&tmp[0], a, size)
		intrinsics.mem_copy_non_overlapping(a, b, size)
		intrinsics.mem_copy_non_overlapping(b, &tmp[0], size)
		return
	}
	rem := size
	pa, pb := a, b
	for rem > 0 {
		chunk := min(rem, SWAP_BUF_BYTES)
		intrinsics.mem_copy_non_overlapping(&tmp[0], pa, chunk)
		intrinsics.mem_copy_non_overlapping(pa, pb, chunk)
		intrinsics.mem_copy_non_overlapping(pb, &tmp[0], chunk)
		pa = pa[chunk:]
		pb = pb[chunk:]
		rem -= chunk
	}
}

@(private = "file")
insertion_sort :: proc(base: [^]u8, lo, hi, size: int, less: Compare_Proc, user: rawptr) #no_bounds_check {
	if size <= SWAP_BUF_BYTES {
		tmp: Swap_Buf = ---
		for i := lo + 1; i < hi; i += 1 {
			cur := elem_ptr(base, i, size)
			if !less(cur, elem_ptr(base, i - 1, size), user) {
				continue
			}
			intrinsics.mem_copy_non_overlapping(&tmp.data[0], cur, size)
			j := i - 1
			for j > lo && less(&tmp.data[0], elem_ptr(base, j - 1, size), user) {
				j -= 1
			}
			dst := elem_ptr(base, j, size)
			intrinsics.mem_copy(elem_ptr(base, j + 1, size), dst, (i - j) * size)
			intrinsics.mem_copy_non_overlapping(dst, &tmp.data[0], size)
		}
		return
	}
	for i := lo + 1; i < hi; i += 1 {
		for j := i; j > lo && less(elem_ptr(base, j, size), elem_ptr(base, j - 1, size), user); j -= 1 {
			swap_bytes(elem_ptr(base, j - 1, size), elem_ptr(base, j, size), size)
		}
	}
}

@(private = "file")
sift_down :: proc(base: [^]u8, root, count, size: int, less: Compare_Proc, user: rawptr) #no_bounds_check {
	r := root
	for {
		if r >= count / 2 {
			return
		}
		child := 2 * r + 1
		if child + 1 < count && less(elem_ptr(base, child, size), elem_ptr(base, child + 1, size), user) {
			child += 1
		}
		if !less(elem_ptr(base, r, size), elem_ptr(base, child, size), user) {
			return
		}
		swap_bytes(elem_ptr(base, r, size), elem_ptr(base, child, size), size)
		r = child
	}
}

// In-place O(n log n) heapsort over `count` elements of `size` bytes at `base`.
// If `tick` is non-nil, calls it once per heapify/extract iteration and returns `false` on abort.
@(private)
heapsort_bytes :: proc(
	base: rawptr, count, size: int, less: Compare_Proc, user: rawptr,
	tick: proc(user: rawptr) -> bool = nil,
) -> bool #no_bounds_check {
	p := ([^]u8)(base)
	for i := count / 2 - 1; i >= 0; i -= 1 {
		if tick != nil && !tick(user) { return false }
		sift_down(p, i, count, size, less, user)
	}
	for end := count - 1; end > 0; end -= 1 {
		if tick != nil && !tick(user) { return false }
		swap_bytes(p, elem_ptr(p, end, size), size)
		sift_down(p, 0, end, size, less, user)
	}
	return true
}

@(private = "file")
introsort :: proc(base: [^]u8, lo0, hi0, size, depth0: int, less: Compare_Proc, user: rawptr) #no_bounds_check {
	lo, hi, depth := lo0, hi0, depth0
	for hi - lo > INSERTION_LIMIT {
		if depth <= 0 {
			_ = heapsort_bytes(elem_ptr(base, lo, size), hi - lo, size, less, user)
			return
		}
		depth -= 1

		// Median-of-three pivot selection placed at `lo`.
		mid := lo + (hi - lo) / 2
		last := hi - 1
		if less(elem_ptr(base, mid, size), elem_ptr(base, lo, size), user) {
			swap_bytes(elem_ptr(base, lo, size), elem_ptr(base, mid, size), size)
		}
		if less(elem_ptr(base, last, size), elem_ptr(base, lo, size), user) {
			swap_bytes(elem_ptr(base, lo, size), elem_ptr(base, last, size), size)
		}
		if less(elem_ptr(base, last, size), elem_ptr(base, mid, size), user) {
			swap_bytes(elem_ptr(base, mid, size), elem_ptr(base, last, size), size)
		}
		swap_bytes(elem_ptr(base, lo, size), elem_ptr(base, mid, size), size)

		pivot := elem_ptr(base, lo, size)
		i, j := lo, hi
		for {
			i += 1
			for i < hi && less(elem_ptr(base, i, size), pivot, user) {
				i += 1
			}
			j -= 1
			for j > lo && less(pivot, elem_ptr(base, j, size), user) {
				j -= 1
			}
			if i >= j {
				break
			}
			swap_bytes(elem_ptr(base, i, size), elem_ptr(base, j, size), size)
		}
		swap_bytes(pivot, elem_ptr(base, j, size), size)

		// Recurse on the smaller half and loop on the larger half to bound stack depth to O(log n).
		if j - lo < hi - (j + 1) {
			introsort(base, lo, j, size, depth, less, user)
			lo = j + 1
		} else {
			introsort(base, j + 1, hi, size, depth, less, user)
			hi = j
		}
	}
	insertion_sort(base, lo, hi, size, less, user)
}

@(private = "file")
reverse_range :: proc "contextless" (base: [^]u8, lo, hi, size: int) #no_bounds_check {
	i, j := lo, hi - 1
	for i < j {
		swap_bytes(elem_ptr(base, i, size), elem_ptr(base, j, size), size)
		i += 1
		j -= 1
	}
}

@(private = "file")
rotate_range :: proc "contextless" (base: [^]u8, lo, mid, hi, size: int) #no_bounds_check {
	if lo == mid || mid == hi {
		return
	}
	reverse_range(base, lo, mid, size)
	reverse_range(base, mid, hi, size)
	reverse_range(base, lo, hi, size)
}

@(private = "file")
lower_bound :: proc(base: [^]u8, lo, hi, size: int, val: [^]u8, less: Compare_Proc, user: rawptr) -> int #no_bounds_check {
	l, r := lo, hi
	for l < r {
		m := l + (r - l) / 2
		if less(elem_ptr(base, m, size), val, user) {
			l = m + 1
		} else {
			r = m
		}
	}
	return l
}

@(private = "file")
upper_bound :: proc(base: [^]u8, lo, hi, size: int, val: [^]u8, less: Compare_Proc, user: rawptr) -> int #no_bounds_check {
	l, r := lo, hi
	for l < r {
		m := l + (r - l) / 2
		if less(val, elem_ptr(base, m, size), user) {
			r = m
		} else {
			l = m + 1
		}
	}
	return l
}

// Caller guarantees `(mid - lo) * size <= MERGE_BUF_BYTES`.
@(private = "file")
merge_buffered :: #force_no_inline proc(base: [^]u8, lo, mid, hi, size: int, less: Compare_Proc, user: rawptr) #no_bounds_check {
	n1 := mid - lo
	buf: Merge_Buf = ---
	intrinsics.mem_copy_non_overlapping(&buf.data[0], elem_ptr(base, lo, size), n1 * size)
	l := 0
	r := mid
	out := lo
	for l < n1 && r < hi {
		lp := elem_ptr(&buf.data[0], l, size)
		rp := elem_ptr(base, r, size)
		if less(rp, lp, user) {
			intrinsics.mem_copy_non_overlapping(elem_ptr(base, out, size), rp, size)
			r += 1
		} else {
			intrinsics.mem_copy_non_overlapping(elem_ptr(base, out, size), lp, size)
			l += 1
		}
		out += 1
	}
	if l < n1 {
		intrinsics.mem_copy_non_overlapping(elem_ptr(base, out, size), elem_ptr(&buf.data[0], l, size), (n1 - l) * size)
	}
}

@(private = "file")
merge_in_place :: proc(base: [^]u8, lo, mid, hi, size: int, less: Compare_Proc, user: rawptr) #no_bounds_check {
	n1 := mid - lo
	n2 := hi - mid
	if n1 == 0 || n2 == 0 {
		return
	}
	if !less(elem_ptr(base, mid, size), elem_ptr(base, mid - 1, size), user) {
		return
	}
	if n1 + n2 == 2 {
		swap_bytes(elem_ptr(base, lo, size), elem_ptr(base, mid, size), size)
		return
	}
	if n1 * size <= MERGE_BUF_BYTES {
		merge_buffered(base, lo, mid, hi, size, less, user)
		return
	}
	first_cut, second_cut, new_mid: int
	if n1 >= n2 {
		first_cut = lo + n1 / 2
		second_cut = lower_bound(base, mid, hi, size, elem_ptr(base, first_cut, size), less, user)
		rotate_range(base, first_cut, mid, second_cut, size)
		new_mid = first_cut + (second_cut - mid)
		merge_in_place(base, lo, first_cut, new_mid, size, less, user)
		merge_in_place(base, new_mid + 1, second_cut, hi, size, less, user)
	} else {
		second_cut = mid + n2 / 2
		first_cut = upper_bound(base, lo, mid, size, elem_ptr(base, second_cut, size), less, user)
		rotate_range(base, first_cut, mid, second_cut, size)
		new_mid = first_cut + (second_cut - mid)
		merge_in_place(base, lo, first_cut, new_mid, size, less, user)
		merge_in_place(base, new_mid, second_cut, hi, size, less, user)
	}
}

@(private = "file")
merge_sort :: proc(base: [^]u8, lo, hi, size: int, less: Compare_Proc, user: rawptr) #no_bounds_check {
	if hi - lo <= INSERTION_LIMIT {
		insertion_sort(base, lo, hi, size, less, user)
		return
	}
	mid := lo + (hi - lo) / 2
	merge_sort(base, lo, mid, size, less, user)
	merge_sort(base, mid, hi, size, less, user)
	merge_in_place(base, lo, mid, hi, size, less, user)
}

// O(M log M) Patience LIS over non-negative entries of `values` (entries `< 0` are ignored).
// Writes the increasing subsequence of indices into `out_k`.
@(require_results)
lis_indices :: proc(values: []int, tails, prev_k, out_k: ^[dynamic]int) -> runtime.Allocator_Error #no_bounds_check {
	clear(tails)
	clear(prev_k)
	clear(out_k)
	if len(values) == 0 {
		return nil
	}
	resize(prev_k, len(values)) or_return
	for v, k in values {
		prev_k[k] = -1
		if v < 0 {
			continue
		}
		lo, hi := 0, len(tails)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if values[tails[mid]] < v {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo > 0 {
			prev_k[k] = tails[lo - 1]
		}
		if lo == len(tails) {
			append(tails, k) or_return
		} else {
			tails[lo] = k
		}
	}
	if len(tails) == 0 {
		return nil
	}
	for cur := tails[len(tails) - 1]; cur >= 0; cur = prev_k[cur] {
		append(out_k, cur) or_return
	}
	for i, j := 0, len(out_k) - 1; i < j; i, j = i + 1, j - 1 {
		out_k[i], out_k[j] = out_k[j], out_k[i]
	}
	return nil
}
