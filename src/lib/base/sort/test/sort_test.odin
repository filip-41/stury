package sort_test

import "core:testing"
import sort "stury:lib/base/sort"
import util "stury:testkit/util"

@(private = "file")
Test_Err :: enum u8 { Ok, Budget }

@(private = "file")
Test_Ctx :: struct { calls, limit: int }

@(private = "file")
test_less_int :: proc(c: ^Test_Ctx, a, b: int) -> (bool, Test_Err) {
	c.calls += 1
	if c.limit > 0 && c.calls >= c.limit { return false, .Budget }
	return a < b, .Ok
}

@(test)
test_ordered_and_by :: proc(t: ^testing.T) {
	util.deadline(t)
	empty: []int
	sort.ordered(empty)

	one := []int{42}
	sort.ordered(one)
	testing.expect_value(t, one[0], 42)

	// Reversed, duplicates, and pseudo-random.
	n := 2048
	xs := make([]int, n)
	defer delete(xs)
	for i in 0 ..< n {
		xs[i] = n - i
	}
	sort.ordered(xs)
	for i in 1 ..< n {
		testing.expect(t, xs[i - 1] <= xs[i])
	}

	// All equal (degenerate pivot killer).
	for i in 0 ..< n {
		xs[i] = 7
	}
	sort.ordered(xs)
	for v in xs {
		testing.expect_value(t, v, 7)
	}

	// Pseudo-random with `by` descending.
	state := u64(0x9E3779B97F4A7C15)
	for i in 0 ..< n {
		state = state * 6364136223846793005 + 1442695040888963407
		xs[i] = int(i32(state >> 33))
	}
	sort.by(xs, proc(a, b: int) -> bool { return a > b })
	for i in 1 ..< n {
		testing.expect(t, xs[i - 1] >= xs[i])
	}
}

@(test)
test_by_with_data :: proc(t: ^testing.T) {
	util.deadline(t)
	weights := []int{30, 10, 40, 20, 10}
	idxs := []int{0, 1, 2, 3, 4}
	sort.by_with_data(idxs, proc(a, b: int, user: rawptr) -> bool {
		w := (^[]int)(user)^
		if w[a] != w[b] {
			return w[a] < w[b]
		}
		return a < b
	}, &weights)
	want := []int{1, 4, 3, 0, 2}
	for v, i in want {
		testing.expect_value(t, idxs[i], v)
	}
}

@(test)
test_stable_by_small_and_large :: proc(t: ^testing.T) {
	util.deadline(t)
	Item :: struct {
		key: int,
		seq: int,
	}
	for n in ([]int{0, 1, 2, 17, 64, 600, 2500}) {
		items := make([]Item, n)
		defer delete(items)
		state := u64(0x123456789ABCDEF) + u64(n)
		for i in 0 ..< n {
			state = state * 6364136223846793005 + 1
			items[i] = {key = int((state >> 32) % 23), seq = i}
		}
		sort.stable_by(items, proc(a, b: Item) -> bool { return a.key < b.key })
		for i in 1 ..< n {
			a, b := items[i - 1], items[i]
			testing.expect(t, a.key < b.key || (a.key == b.key && a.seq < b.seq))
		}
	}
}

@(test)
test_large_struct_elements :: proc(t: ^testing.T) {
	util.deadline(t)
	Big :: struct {
		key: int,
		seq: int,
		pad: [320]u8, // > SWAP_BUF_BYTES
	}
	items := make([]Big, 40)
	defer delete(items)
	for i in 0 ..< len(items) {
		items[i].key = (37 - i) % 7
		items[i].seq = i
		items[i].pad[0] = u8(i)
		items[i].pad[319] = u8(i ~ 0xAA)
	}
	sort.stable_by(items, proc(a, b: Big) -> bool { return a.key < b.key })
	for i in 1 ..< len(items) {
		a, b := items[i - 1], items[i]
		testing.expect(t, a.key < b.key || (a.key == b.key && a.seq < b.seq))
		testing.expect_value(t, a.pad[0], u8(a.seq))
		testing.expect_value(t, a.pad[319], u8(a.seq ~ 0xAA))
	}
	Simd16 :: struct #align(16) { key: int, v: #simd[4]f32 }
	s16: [24]Simd16
	for &e, i in s16 { e = {key = 24 - i, v = {f32(i), 0, 0, 0}} }
	sort.stable_by(s16[:], proc(a, b: Simd16) -> bool { return a.key < b.key })
	for i in 1 ..< len(s16) { testing.expect(t, s16[i - 1].key < s16[i].key) }
	sort.by(s16[:12], proc(a, b: Simd16) -> bool { return a.key > b.key })
	for i in 1 ..< 12 { testing.expect(t, s16[i - 1].key > s16[i].key) }
	Over32 :: struct #align(32) { key: int, pad: [24]u8 }
	o32: [12]Over32
	for &e, i in o32 { e.key = 12 - i }
	sort.by(o32[:], proc(a, b: Over32) -> bool { return a.key < b.key })
	for i in 1 ..< len(o32) { testing.expect(t, o32[i - 1].key < o32[i].key) }
}

@(test)
test_merge_sort_by_stable_and_abort :: proc(t: ^testing.T) {
	util.deadline(t)
	Item :: struct { key, seq: int }
	cmp :: proc(c: ^Test_Ctx, a, b: Item) -> (bool, Test_Err) {
		c.calls += 1
		if c.limit > 0 && c.calls >= c.limit { return false, .Budget }
		return a.key < b.key, .Ok
	}

	// Empty and single element need no scratch and perform zero comparisons.
	{
		c: Test_Ctx
		empty: []Item
		testing.expect_value(t, sort.merge_sort_by(empty, nil, &c, cmp), Test_Err.Ok)
		one := []Item{{key = 5, seq = 0}}
		testing.expect_value(t, sort.merge_sort_by(one, nil, &c, cmp), Test_Err.Ok)
		testing.expect_value(t, c.calls, 0)
	}

	// Stability across power-of-two, odd, and larger sizes.
	for n in ([]int{2, 3, 4, 5, 7, 8, 9, 17, 63, 64, 65, 513}) {
		items := make([]Item, n)
		scratch := make([]Item, n)
		defer {
			delete(items)
			delete(scratch)
		}
		state := u64(0xCAFEBABE12345678) + u64(n)
		for i in 0 ..< n {
			state = state * 6364136223846793005 + 1442695040888963407
			items[i] = {key = int((state >> 32) % 11), seq = i}
		}
		c: Test_Ctx
		testing.expect_value(t, sort.merge_sort_by(items, scratch, &c, cmp), Test_Err.Ok)
		for i in 1 ..< n {
			a, b := items[i - 1], items[i]
			testing.expect(t, a.key < b.key || (a.key == b.key && a.seq < b.seq))
		}
	}

	// Immediate abort on error stops comparisons immediately.
	{
		items := []Item{{5, 0}, {1, 1}, {4, 2}, {2, 3}, {3, 4}, {0, 5}, {6, 6}, {2, 7}}
		scratch: [8]Item
		c := Test_Ctx{limit = 3}
		testing.expect_value(t, sort.merge_sort_by(items, scratch[:], &c, cmp), Test_Err.Budget)
		testing.expect_value(t, c.calls, 3)
	}
}

@(test)
test_heap_sift_top_k_and_abort :: proc(t: ^testing.T) {
	util.deadline(t)

	// Maintain smallest-K elements using a max-heap ordered by `<` (`heap[0]` is worst/largest).
	input := []int{42, 7, 19, 3, 88, 12, 5, 1, 99, 7, 25, 0, 14}
	K :: 5
	heap: [K]int
	size := 0
	c: Test_Ctx
	for v in input {
		if size < K {
			heap[size] = v
			size += 1
			testing.expect_value(t, sort.heap_sift_up_by(heap[:size], size - 1, &c, test_less_int), Test_Err.Ok)
		} else {
			better, err := test_less_int(&c, v, heap[0])
			testing.expect_value(t, err, Test_Err.Ok)
			if better {
				heap[0] = v
				testing.expect_value(t, sort.heap_sift_down_by(heap[:size], 0, &c, test_less_int), Test_Err.Ok)
			}
		}
	}

	// Sort the top-K slice using the exact same comparator.
	scratch: [K]int
	testing.expect_value(t, sort.merge_sort_by(heap[:size], scratch[:size], &c, test_less_int), Test_Err.Ok)
	want := []int{0, 1, 3, 5, 7}
	for v, i in want {
		testing.expect_value(t, heap[i], v)
	}

	// Out-of-bounds indices are safe no-ops.
	testing.expect_value(t, sort.heap_sift_up_by(heap[:], 0, &c, test_less_int), Test_Err.Ok)
	testing.expect_value(t, sort.heap_sift_up_by(heap[:], -1, &c, test_less_int), Test_Err.Ok)
	testing.expect_value(t, sort.heap_sift_up_by(heap[:], K, &c, test_less_int), Test_Err.Ok)
	testing.expect_value(t, sort.heap_sift_down_by(heap[:], -1, &c, test_less_int), Test_Err.Ok)
	testing.expect_value(t, sort.heap_sift_down_by(heap[:], K - 1, &c, test_less_int), Test_Err.Ok)
	testing.expect_value(t, sort.heap_sift_down_by(heap[:], K, &c, test_less_int), Test_Err.Ok)

	// Immediate abort on error in both sift_up and sift_down.
	{
		h := []int{10, 5, 3, 2, 100}
		fc := Test_Ctx{limit = 1}
		testing.expect_value(t, sort.heap_sift_up_by(h, 4, &fc, test_less_int), Test_Err.Budget)
		testing.expect_value(t, fc.calls, 1)

		h2 := []int{1, 10, 9, 5, 4}
		fc2 := Test_Ctx{limit = 2}
		testing.expect_value(t, sort.heap_sift_down_by(h2, 0, &fc2, test_less_int), Test_Err.Budget)
		testing.expect_value(t, fc2.calls, 2)
	}
}

@(test)
test_introselect_tick_fallback :: proc(t: ^testing.T) {
	util.deadline(t)
	base := [40]int{1, 34, 36, 3, 22, 15, 5, 29, 23, 7, 24, 33, 9, 40, 19, 11, 26, 38, 13, 0, 35, 2, 28, 4, 17, 6, 31, 8, 30, 10, 21, 12, 27, 14, 32, 16, 25, 18, 37, 20}
	cmp :: proc(a, b: int, _: rawptr) -> int { return -1 if a < b else (1 if a > b else 0) }
	tick :: proc(u: rawptr) -> bool { c := (^Test_Ctx)(u); c.calls += 1; return c.limit == 0 || c.calls < c.limit }
	a := base; c := Test_Ctx{limit = 22}
	testing.expect(t, !sort.introselect_by(a[:], 39, &c, cmp, tick))
	testing.expect_value(t, c.calls, 22)
	b := base; c = {}
	testing.expect(t, sort.introselect_by(b[:], 39, &c, cmp, tick))
	testing.expect_value(t, b[39], 40)
	for v in b[:39] { testing.expect(t, v <= 40) }
}
