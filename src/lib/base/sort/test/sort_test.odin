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
