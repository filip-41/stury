package check_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

// `collisionkey0001` and `5dxl3n7uhCETc09p` are distinct 16-byte keys with equal `member_hash64`:
// for a 16-byte key the hash is `((seed ^ 16 ^ a) * C1 ^ b) * C2` over its two halves, so fixing one
// key and the other key's first half determines its second half; both spellings here are alphanumeric.

@(private = "file")
object_with_tail :: proc(tail: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '{')
	for i in 0 ..< 16 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, `"f%d":%d`, i, i)
	}
	strings.write_string(&sb, tail)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// With no `build_last`, a hash collision between distinct keys must not be read as a duplicate:
// the tracker stays exact there, while a true repeat still refuses as `.Unsupported`.
@(test)
test_hash_collision_keys_nil_build_last :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	b.d.root = mock.db_node(&b, mock.db_object(&b, {additional = int_n, keys = rules.NONE}))
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	colliding := object_with_tail(`,"collisionkey0001":1,"5dxl3n7uhCETc09p":2`)
	r := mock.check_text_nil_build(colliding, &plan, nil, {dups = .Last})
	defer check.result_destroy(&r)
	testing.expectf(t, r.valid, "distinct colliding keys under nil build_last: valid=%v err=%v", r.valid, r.err.kind)

	via_build := mock.check_text(colliding, &plan, nil, {dups = .Last})
	defer check.result_destroy(&via_build)
	testing.expectf(t, via_build.valid, "distinct colliding keys via build_last: valid=%v err=%v", via_build.valid, via_build.err.kind)

	via_first := mock.check_text_nil_build(colliding, &plan, nil, {dups = .First})
	defer check.result_destroy(&via_first)
	testing.expectf(t, via_first.valid, "distinct colliding keys under .First: valid=%v err=%v", via_first.valid, via_first.err.kind)

	dup := object_with_tail(`,"collisionkey0001":1,"collisionkey0001":2`)
	rd := mock.check_text_nil_build(dup, &plan, nil, {dups = .Last})
	defer check.result_destroy(&rd)
	testing.expectf(t, !rd.valid && rd.err.kind == .Unsupported, "true repeat under nil build_last: valid=%v err=%v", rd.valid, rd.err.kind)
}

// Reusing a Key_Tracker after a large object must drop the oversized hash table so subsequent
// small objects stay O(1) on `small[16]` while still catching duplicate keys accurately.
@(test)
test_hash_tracker_large_then_small_objects :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	obj_n := mock.db_node(&b, mock.db_object(&b, {additional = int_n, keys = rules.NONE}))
	arr_n := mock.make_node({.Array})
	arr_n.array = mock.db_arr(&b, {items = obj_n, contains = rules.NONE})
	b.d.root = mock.db_node(&b, arr_n)
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	build_seq :: proc(tail_obj: string) -> string {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `[{`)
		for i in 0 ..< 1024 {
			if i > 0 { strings.write_byte(&sb, ',') }
			fmt.sbprintf(&sb, `"k%d":%d`, i, i)
		}
		strings.write_byte(&sb, '}')
		for i in 0 ..< 500 {
			strings.write_string(&sb, `,{"a":`)
			fmt.sbprintf(&sb, `%d,"b":%d`, i, i + 1)
			strings.write_byte(&sb, '}')
		}
		strings.write_byte(&sb, ',')
		strings.write_string(&sb, tail_obj)
		strings.write_byte(&sb, ']')
		return strings.to_string(sb)
	}

	ok_r := mock.check_text(build_seq(`{"x":1,"y":2}`), &plan, nil, {dups = .Last})
	defer check.result_destroy(&ok_r)
	testing.expectf(t, ok_r.valid, "large object then small objects failed: %v", ok_r.err.kind)

	// Last-wins duplicate in a small object after a large object overrides an invalid first value.
	dup_last := mock.check_text(build_seq(`{"x":"bad","x":2}`), &plan, nil, {dups = .Last})
	defer check.result_destroy(&dup_last)
	testing.expectf(t, dup_last.valid, "last-wins duplicate after large object failed: %v", dup_last.err.kind)

	// First-wins duplicate in a small object after a large object rejects an invalid first value.
	dup_first := mock.check_text(build_seq(`{"x":"bad","x":2}`), &plan, nil, {dups = .First})
	defer check.result_destroy(&dup_first)
	testing.expectf(t, !dup_first.valid, "first-wins duplicate after large object unexpectedly passed")
}

@(test)
test_seeded_key_tracker_check_options :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	b.d.root = mock.db_node(&b, mock.db_object(&b, {additional = int_n, keys = rules.NONE}))
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	colliding := object_with_tail(`,"collisionkey0001":1,"5dxl3n7uhCETc09p":2`)
	dup_obj := object_with_tail(`,"dup":1,"dup":2`)
	for seed in ([]u64{0x9E3779B97F4A7C15, tape.random_seed()}) {
		r_last := mock.check_text(colliding, &plan, nil, {dups = .Last, seed = seed})
		defer check.result_destroy(&r_last)
		testing.expectf(t, r_last.valid, "seeded colliding keys failed under .Last: %v", r_last.err.kind)

		r_ref := mock.check_text(dup_obj, &plan, nil, {dups = .Refuse, seed = seed})
		defer check.result_destroy(&r_ref)
		testing.expect(t, !r_ref.valid)
	}
}
