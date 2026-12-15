package jq_tests

import "core:mem"
import "core:mem/virtual"
import "core:testing"
import "stury:lang/jq"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
run_native_join :: proc(t: ^testing.T, src, input_json: string, steps := 0, want_end := jq.Run_End.Done, loc := #caller_location) -> string {
	r := eval_jq(t, src, {
		input_json = input_json,
		steps      = steps,
	}, loc = loc)
	testing.expect_value(t, r.end, want_end, loc = loc)
	return r.out
}

@(test)
jq_native_hash_join_semantics_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// 1. Numeric normalization (`0 == -0.0 == 0.0`, `1 == 1.0`, `"1" != 1`), `+Inf` vs `-Inf`, `null == null`, `NaN` skipped.
	testing.expect_value(
		t,
		run_native_join(
			t,
			`([{"id":0,"l":"z"},{"id":(-0.0),"l":"nz"},{"id":infinite,"l":"pinf"},{"id":(-infinite),"l":"ninf"},{"id":null,"l":"n"},{"id":nan,"l":"nan"},{"id":"0","l":"str0"}]) as $l |
			 ([{"id":0.0,"r":"Z"},{"id":infinite,"r":"PINF"},{"id":(-infinite),"r":"NINF"},{"id":null,"r":"N"},{"id":nan,"r":"NAN"},{"id":"0","r":"STR0"}]) as $r |
			 $l | hash_join($r; .id; .id) | map("\(.[0].l):\(.[1].r)")`,
			`null`,
		),
		`["z:Z","nz:Z","pinf:PINF","ninf:NINF","n:N","str0:STR0"]`,
	)

	// 2. `(nan, .k)` skips leading NaN (`first(f | _join_key) // null`), `empty` skipped, canonical object & array keys.
	testing.expect_value(
		t,
		run_native_join(
			t,
			`([{"k":{"b":2,"a":1},"id":1},{"skip":true,"id":2},{"k":[1,2.0],"id":3}]) as $l |
			 ([{"k":{"a":1,"b":2},"r":"obj"},{"skip":true,"r":"skip"},{"k":[1.0,2],"r":"arr"}]) as $r |
			 {
			   hj: ($l | hash_join($r; (if .skip then empty else (nan, .k) end); (if .skip then empty else (nan, .k) end)) | map([.[0].id, .[1].r])),
			   lj: ($l | left_join($r; (if .skip then empty else .k end); (if .skip then empty else .k end)) | map([.[0].id, (.[1].r // null)])),
			   sj: ($l | semi_join($r; (if .skip then empty else .k end); (if .skip then empty else .k end)) | map(.id)),
			   aj: ($l | anti_join($r; (if .skip then empty else .k end); (if .skip then empty else .k end)) | map(.id))
			 }`,
			`null`,
		),
		`{"hj":[[1,"obj"],[3,"arr"]],"lj":[[1,"obj"],[2,null],[3,"arr"]],"sj":[1,3],"aj":[2]}`,
	)

	// 3. Array vs single non-array left input (`_join_rows`), 1-to-many order, and `limit(1; ...)` streaming break.
	testing.expect_value(
		t,
		run_native_join(
			t,
			`([{"id":1,"v":"r1"},{"id":1,"v":"r2"},{"id":2,"v":"r3"}]) as $r |
			 [
			   [({"id":1,"l":"s"} | hash_join($r; .id; .id)) | [.[0].l, .[1].v]],
			   [first({"id":1,"l":"s"} | hash_join($r; .id; .id)) | .[1].v],
			   [({"id":9,"l":"miss"} | left_join($r; .id; .id))],
			   [({"id":1,"l":"s"} | semi_join($r; .id; .id)) | .l],
			   [({"id":9,"l":"miss"} | anti_join($r; .id; .id)) | .l],
			   [(null | left_join([null]; .; .))],
			   [([] | hash_join($r; .id; .id))]
			 ]`,
			`null`,
		),
		`[[["s","r1"],["s","r2"]],["r1"],[[{"id":9,"l":"miss"},null]],["s"],["miss"],[[null,null]],[[]]]`,
	)

	// 4. `$right` as object, closure over outer `$off`, and generator `$right` fallback.
	testing.expect_value(
		t,
		run_native_join(
			t,
			`10 as $off | ({"a":{"id":11,"t":"A"},"b":{"id":12,"t":"B"}}) as $robj |
			 [
			   ([{"k":1},{"k":2}] | hash_join($robj; .k + $off; .id) | map(.[1].t)),
			   ([{"k":1}] | hash_join(([[{"id":1,"v":"x"}], [{"id":1,"v":"y"}]])[]; .k; .id))
			 ]`,
			`null`,
		),
		`[["A","B"],[[{"k":1},{"id":1,"v":"x"}]],[[{"k":1},{"id":1,"v":"y"}]]]`,
	)

	// 5. Errors (`try ... catch`) and invalid `$right` even on empty array left input.
	testing.expect_value(
		t,
		run_native_join(
			t,
			`[
			   (try ([] | hash_join(null; .; .)) catch "bad-right"),
			   (try ([1] | left_join([1]; error("boom"); .)) catch .),
			   (try ([1] | semi_join([1]; .; error("rboom"))) catch .)
			 ]`,
			`null`,
		),
		`["bad-right","boom","rboom"]`,
	)
}

@(test)
jq_native_hash_join_budgets_and_zero_leaks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expectf(
			t,
			len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"leaks=%d bad_frees=%d",
			len(track.allocation_map),
			len(track.bad_free_array),
		)
		mem.tracking_allocator_destroy(&track)
	}
	alloc := mem.tracking_allocator(&track)

	// 1. Step budget enforcement during right-index build and left probe (zero leaks).
	{
		prog, errs := jq.compile(`hash_join([range(20) | {k: .}]; .k; .k)`, {}, alloc)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, alloc)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}

		in_arr, _ := query.make_array(&h, 20)
		for i in 0 ..< 20 {
			o, _ := query.make_object(&h, 1)
			_ = query.object_put(&h, &o, query.text_borrowed("k"), query.int_value(i64(i)))
			_ = query.append_owned(&h, &in_arr, o)
		}
		defer query.release(&h, in_arr)

		run: jq.Run
		jq.run_init(&run, prog, &h, nil, jq.Run_Options{steps = 5})
		defer jq.run_destroy(&run)
		end := jq.run_value(&run, query.retain(in_arr), proc(_: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
			query.release(hp, v)
			return true
		}, nil)
		testing.expect_value(t, end, jq.Run_End.Failed)
		e := query.take_error(&h)
		testing.expect_value(t, e.kind, query.Error_Kind.Budget)
		query.destroy_error(&h, &e)
	}

	// 2. Memory budget enforcement during hash_join (zero leaks).
	{
		prog, errs := jq.compile(`hash_join([range(100) | {k: ., pad: "abcdef"}]; .k; .k)`, {}, alloc)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, alloc, 1024)
		defer {
			query.clear_error(&h)
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}

		run: jq.Run
		jq.run_init(&run, prog, &h, nil)
		defer jq.run_destroy(&run)
		end := jq.run_value(&run, query.NULL, proc(_: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
			query.release(hp, v)
			return true
		}, nil)
		testing.expect_value(t, end, jq.Run_End.Failed)
	}

	// 3. `join_hash_eval` direct API supports `.Anti` cleanly.
	{
		arena: virtual.Arena
		testing.expect(t, suite_arena(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		prev_alloc := context.allocator
		context.allocator = virtual.arena_allocator(&arena)
		defer context.allocator = prev_alloc

		lk_prog, _ := jq.compile(`.uid`, {}, alloc)
		rk_prog, _ := jq.compile(`.id`, {}, alloc)
		defer jq.destroy_program(lk_prog)
		defer jq.destroy_program(rk_prog)

		h: query.Heap
		query.heap_init(&h, alloc)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		lval, _ := read_value(&h, `[{"oid":1,"uid":1},{"oid":2,"uid":99}]`)
		rval, _ := read_value(&h, `[{"id":1}]`)
		defer query.release(&h, lval)
		defer query.release(&h, rval)

		idx, bs := jq.join_index_build(&h, rval, rk_prog)
		testing.expect_value(t, bs, query.Status.Ok)
		defer query.hash_index_destroy(&idx)

		anti, js := jq.join_hash_eval(&h, lval, &idx, lk_prog, .Anti)
		testing.expect_value(t, js, query.Status.Ok)
		defer query.release(&h, anti)
		testing.expect_value(t, show(&h, anti), `[{"oid":2,"uid":99}]`)
	}
}
