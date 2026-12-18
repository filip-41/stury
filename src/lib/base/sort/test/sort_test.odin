package sort_test

import "core:testing"
import sort "stury:lib/base/sort"
import util "stury:testkit/util"

@(test)
test_ordered_and_by :: proc(t: ^testing.T) {
	util.deadline(t)
	empty: []int
	sort.ordered(empty)

	one := []int{42}
	sort.ordered(one)
	testing.expect_value(t, one[0], 42)

	// Reversed, duplicates, organ-pipe, and pseudo-random.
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
}

@(test)
test_merge_sort_by_stable_and_abort :: proc(t: ^testing.T) {
	util.deadline(t)
	Err :: enum u8 { Ok, Budget }
	Item :: struct {
		key: int,
		seq: int,
	}
	Ctx :: struct {
		calls: int,
		limit: int,
	}
	cmp :: proc(c: ^Ctx, a, b: Item) -> (bool, Err) {
		c.calls += 1
		if c.limit > 0 && c.calls >= c.limit {
			return false, .Budget
		}
		return a.key < b.key, .Ok
	}

	// Empty and single element need no scratch and perform zero comparisons.
	{
		c: Ctx
		empty: []Item
		testing.expect_value(t, sort.merge_sort_by(empty, nil, &c, cmp), Err.Ok)
		one := []Item{{key = 5, seq = 0}}
		testing.expect_value(t, sort.merge_sort_by(one, nil, &c, cmp), Err.Ok)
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
		c: Ctx
		testing.expect_value(t, sort.merge_sort_by(items, scratch, &c, cmp), Err.Ok)
		for i in 1 ..< n {
			a, b := items[i - 1], items[i]
			testing.expect(t, a.key < b.key || (a.key == b.key && a.seq < b.seq))
		}
	}

	// Immediate abort on error stops comparisons immediately.
	{
		items := []Item{{5, 0}, {1, 1}, {4, 2}, {2, 3}, {3, 4}, {0, 5}, {6, 6}, {2, 7}}
		scratch: [8]Item
		c := Ctx{limit = 3}
		testing.expect_value(t, sort.merge_sort_by(items, scratch[:], &c, cmp), Err.Budget)
		testing.expect_value(t, c.calls, 3)
	}
}

@(test)
test_heap_sift_top_k_and_abort :: proc(t: ^testing.T) {
	util.deadline(t)
	Err :: enum u8 { Ok, Failed }
	Ctx :: struct {
		calls: int,
		limit: int,
	}
	less_int :: proc(c: ^Ctx, a, b: int) -> (bool, Err) {
		c.calls += 1
		if c.limit > 0 && c.calls >= c.limit {
			return false, .Failed
		}
		return a < b, .Ok
	}

	// Maintain smallest-K elements using a max-heap ordered by `<` (`heap[0]` is worst/largest).
	input := []int{42, 7, 19, 3, 88, 12, 5, 1, 99, 7, 25, 0, 14}
	K :: 5
	heap: [K]int
	size := 0
	c: Ctx
	for v in input {
		if size < K {
			heap[size] = v
			size += 1
			testing.expect_value(t, sort.heap_sift_up_by(heap[:size], size - 1, &c, less_int), Err.Ok)
		} else {
			better, err := less_int(&c, v, heap[0])
			testing.expect_value(t, err, Err.Ok)
			if better {
				heap[0] = v
				testing.expect_value(t, sort.heap_sift_down_by(heap[:size], 0, &c, less_int), Err.Ok)
			}
		}
	}

	// Sort the top-K slice using the exact same comparator.
	scratch: [K]int
	testing.expect_value(t, sort.merge_sort_by(heap[:size], scratch[:size], &c, less_int), Err.Ok)
	want := []int{0, 1, 3, 5, 7}
	for v, i in want {
		testing.expect_value(t, heap[i], v)
	}

	// Out-of-bounds indices are safe no-ops.
	testing.expect_value(t, sort.heap_sift_up_by(heap[:], 0, &c, less_int), Err.Ok)
	testing.expect_value(t, sort.heap_sift_up_by(heap[:], -1, &c, less_int), Err.Ok)
	testing.expect_value(t, sort.heap_sift_up_by(heap[:], K, &c, less_int), Err.Ok)
	testing.expect_value(t, sort.heap_sift_down_by(heap[:], -1, &c, less_int), Err.Ok)
	testing.expect_value(t, sort.heap_sift_down_by(heap[:], K, &c, less_int), Err.Ok)

	// Immediate abort on error in both sift_up and sift_down.
	{
		h := []int{10, 5, 3, 2, 100}
		fc := Ctx{limit = 1}
		testing.expect_value(t, sort.heap_sift_up_by(h, 4, &fc, less_int), Err.Failed)
		testing.expect_value(t, fc.calls, 1)

		h2 := []int{1, 10, 9, 5, 4}
		fc2 := Ctx{limit = 2}
		testing.expect_value(t, sort.heap_sift_down_by(h2, 0, &fc2, less_int), Err.Failed)
		testing.expect_value(t, fc2.calls, 2)
	}
}
