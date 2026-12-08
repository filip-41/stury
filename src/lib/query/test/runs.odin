package query_test

import "base:runtime"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

// A group or a first of keyed items, or a containment, that runs out of memory gives every block back once.
@(test)
runs_by_and_contains_under_allocation_failure_free_each_block_once :: proc(t: ^testing.T) {
	util.deadline(t)
	run :: proc(_: rawptr, alloc: runtime.Allocator) {
		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)
		read :: proc(h: ^query.Heap, text: string, alloc: runtime.Allocator) -> (query.Value, bool) {
			doc, err := build_text(text, allocator = alloc)
			if err != nil {
				return query.NULL, false
			}
			v, s := query.document_value(h, doc, true)
			if s != .Ok {
				tape.destroy(&doc)
			}
			return v, s == .Ok
		}
		xs, xok := read(&h, `[{"a":1},{"a":2},{"a":3},{"a":4},{"a":5}]`, alloc)
		if !xok {
			return
		}
		defer query.release(&h, xs)
		ks, kok := read(&h, `["b","a","b","c","a"]`, alloc)
		if !kok {
			return
		}
		defer query.release(&h, ks)
		for pick in query.Run_Pick {
			if r, s := query.runs_by(&h, xs, ks, pick); s == .Ok {
				query.release(&h, r)
			} else {
				query.clear_error(&h)
			}
		}
		a, aok := read(&h, `{"p":[1,2,[3,[4,5]]],"q":{"r":"xyz","s":[{"t":1}]}}`, alloc)
		if !aok {
			return
		}
		defer query.release(&h, a)
		b, bok := read(&h, `{"p":[[3,[5]]],"q":{"s":[{"t":1}],"r":"y"}}`, alloc)
		if !bok {
			return
		}
		defer query.release(&h, b)
		if _, s := query.contains(&h, a, b); s != .Ok {
			query.clear_error(&h)
		}
	}
	sweep := util.sweep_failures(run, nil)
	testing.expect(t, sweep.runs > 5)
	testing.expectf(t, sweep.bad == 0, "run %d gave a block back twice or not at all", sweep.first_bad)
}

// `.First` of items with equal keys picks the first of each group, in key order.
@(test)
runs_by_first_picks_the_first_of_each_group_of_equal_keys :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	xs := read_text(t, h, `[1,2,3,4,5,6]`)
	ks := read_text(t, h, `["b","a","b","c","a","b"]`)
	defer query.release(h, xs)
	defer query.release(h, ks)
	first, fs := query.runs_by(h, xs, ks, .First)
	testing.expect_value(t, fs, query.Status.Ok)
	defer query.release(h, first)
	testing.expect_value(t, as_json(h, first), `[2,1,4]`)
}
