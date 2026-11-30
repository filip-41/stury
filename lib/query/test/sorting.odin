package query_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/query"
import "stury:test/util"

// Keys read out of a document sort as their numbers do: integers and doubles together, -0 beside 0, equal keys in
// their first order.
@(test)
sort_by_document_numbers_orders_integers_and_doubles :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	items := read_text(t, h, `["a","b","c","d","e","f","g","h"]`)
	keys := read_text(t, h, `[3,1.5,2,0,-0.0,1e2,1,2.0]`)
	defer query.release(h, items)
	defer query.release(h, keys)
	sorted, s := query.sort_by(h, items, keys)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, sorted)
	testing.expect_value(t, as_json(h, sorted), `["d","e","g","b","c","h","a","f"]`)
}

@(test)
sort_by_document_integers_past_two_to_the_53_stays_exact :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	items := read_text(t, h, `["a","b","c","d"]`)
	keys := read_text(t, h, `[9007199254740993,9007199254740992.0,9007199254740992,9007199254740991]`)
	defer query.release(h, items)
	defer query.release(h, keys)
	sorted, s := query.sort_by(h, items, keys)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, sorted)
	testing.expect_value(t, as_json(h, sorted), `["d","b","c","a"]`)
}

@(test)
sort_by_keys_in_one_element_arrays :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	items := read_text(t, h, `["a","b","c"]`)
	keys := read_text(t, h, `[[3],[1],[2]]`)
	defer query.release(h, items)
	defer query.release(h, keys)
	sorted, s := query.sort_by(h, items, keys)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, sorted)
	testing.expect_value(t, as_json(h, sorted), `["b","c","a"]`)
}

// A long list of strings with few distinct values groups in the order of the values, members in their first order.
@(test)
runs_by_many_equal_strings_groups_in_key_order :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	names := [?]string{"pear", "apple", "fig", "kiwi", "banana"}
	items, keys: strings.Builder
	strings.builder_init(&items, context.temp_allocator)
	strings.builder_init(&keys, context.temp_allocator)
	strings.write_byte(&items, '[')
	strings.write_byte(&keys, '[')
	for i in 0 ..< 200 {
		sep := "," if i > 0 else ""
		fmt.sbprintf(&items, `%s%d`, sep, i)
		fmt.sbprintf(&keys, `%s"%s"`, sep, names[(i * 7) % len(names)])
	}
	strings.write_byte(&items, ']')
	strings.write_byte(&keys, ']')
	xs := read_text(t, h, strings.to_string(items))
	ks := read_text(t, h, strings.to_string(keys))
	defer query.release(h, xs)
	defer query.release(h, ks)
	groups, s := query.runs_by(h, xs, ks, .Group)
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, groups)
	want: strings.Builder
	strings.builder_init(&want, context.temp_allocator)
	strings.write_byte(&want, '[')
	for name, g in ([?]string{"apple", "banana", "fig", "kiwi", "pear"}) {
		strings.write_string(&want, "," if g > 0 else "")
		strings.write_byte(&want, '[')
		first := true
		for i in 0 ..< 200 {
			if names[(i * 7) % len(names)] == name {
				fmt.sbprintf(&want, "%s%d", "" if first else ",", i)
				first = false
			}
		}
		strings.write_byte(&want, ']')
	}
	strings.write_byte(&want, ']')
	testing.expect_value(t, as_json(h, groups), strings.to_string(want))
	firsts, fs := query.runs_by(h, xs, ks, .First)
	testing.expect_value(t, fs, query.Status.Ok)
	defer query.release(h, firsts)
	testing.expect_value(t, as_json(h, firsts), `[3,2,1,4,0]`)
}

// The quantiles of a long unsorted array of document numbers are those of the sorted array.
@(test)
quantile_by_selection_equals_the_sorted_array :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	text: strings.Builder
	strings.builder_init(&text, context.temp_allocator)
	strings.write_byte(&text, '[')
	seed := u32(12345)
	for i in 0 ..< 301 {
		seed = seed * 1664525 + 1013904223
		strings.write_string(&text, "," if i > 0 else "")
		if seed % 3 == 0 {
			fmt.sbprintf(&text, "%d.5", seed >> 20)
		} else {
			fmt.sbprintf(&text, "%d", seed >> 20)
		}
	}
	strings.write_byte(&text, ']')
	nums := read_text(t, h, strings.to_string(text))
	defer query.release(h, nums)
	sorted, ss := query.sort_by(h, nums)
	testing.expect_value(t, ss, query.Status.Ok)
	defer query.release(h, sorted)
	items := query.items_of(sorted)
	for p in ([?]f64{0, 0.1, 0.25, 0.5, 0.75, 0.9, 1}) {
		got, s := query.quantile(h, nums, query.double_value(p))
		testing.expect_value(t, s, query.Status.Ok)
		at := f64(len(items) - 1) * p
		lo := int(at)
		want := query.as_f64(items[lo])
		if f64(lo) < at {
			want += (query.as_f64(items[lo + 1]) - want) * (at - f64(lo))
		}
		testing.expectf(t, abs(query.as_f64(got) - want) < 1e-9, "p=%v got %v want %v", p, query.as_f64(got), want)
		query.release(h, got)
	}
	small := read_text(t, h, `[5,1,4,2]`)
	defer query.release(h, small)
	m, ms := query.median(h, small)
	testing.expect_value(t, ms, query.Status.Ok)
	testing.expect_value(t, as_json(h, m), `3`)
}
