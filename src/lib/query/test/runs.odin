package query_test

import "base:runtime"
import "core:testing"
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
		xs, xok := read_for_sweep(&h, `[{"a":1},{"a":2},{"a":3},{"a":4},{"a":5}]`, alloc)
		if !xok {
			return
		}
		defer query.release(&h, xs)
		ks, kok := read_for_sweep(&h, `["b","a","b","c","a"]`, alloc)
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
		a, aok := read_for_sweep(&h, `{"p":[1,2,[3,[4,5]]],"q":{"r":"xyz","s":[{"t":1}]}}`, alloc)
		if !aok {
			return
		}
		defer query.release(&h, a)
		b, bok := read_for_sweep(&h, `{"p":[[3,[5]]],"q":{"s":[{"t":1}],"r":"y"}}`, alloc)
		if !bok {
			return
		}
		defer query.release(&h, b)
		if _, s := query.contains(&h, a, b); s != .Ok {
			query.clear_error(&h)
		}
		wide, wok := read_for_sweep(&h, `{"k0":0,"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":[1,{"n":2}],"k9":9}`, alloc)
		if !wok {
			return
		}
		defer query.release(&h, wide)
		if bd, bs := query.built_deep(&h, wide); bs == .Ok {
			query.release(&h, bd)
		} else {
			query.clear_error(&h)
		}
	}
	sweep := util.sweep_failures(run, nil)
	testing.expect(t, sweep.runs > 5)
	testing.expectf(t, sweep.bad == 0, "run %d gave a block back twice or not at all", sweep.first_bad)
}
