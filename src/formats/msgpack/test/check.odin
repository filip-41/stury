// Streaming `msgpack.check` vs `check.check_document(msgpack.build)` parity across `.Msgpack` and `.Compact`.
package msgpack_tests

import "core:testing"
import "stury:formats/msgpack"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:testkit"

@(test)
test_msgpack_check_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plan := testkit.rules_compile_object_plan(t, {
		{name = "id", kinds = {.Integer}, rules = {minimum = "1"}, required = true},
		{name = "tag", kinds = {.String}, rules = {min_length = 2}, required = true},
		{name = "ok", kinds = {.Bool}, required = true},
	})
	defer check.plan_destroy(&plan)

	valid_bytes := [?]u8{0x83, 0xa2, 'i', 'd', 0x2a, 0xa3, 't', 'a', 'g', 0xa2, 'g', 'o', 0xa2, 'o', 'k', 0xc3}
	bad_min_bytes := [?]u8{0x83, 0xa2, 'i', 'd', 0xff, 0xa3, 't', 'a', 'g', 0xa2, 'g', 'o', 0xa2, 'o', 'k', 0xc3}
	bad_len_bytes := [?]u8{0x83, 0xa2, 'i', 'd', 0x05, 0xa3, 't', 'a', 'g', 0xa1, 'x', 0xa2, 'o', 'k', 0xc2}
	cases := [?]testkit.Check_Case{{valid_bytes[:], true}, {bad_min_bytes[:], false}, {bad_len_bytes[:], false}}

	testkit.check_parity_cases(t, &plan, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), cases[:], proc(src: []u8, p: ^check.Plan, s: ^check.Sink) -> check.Result {
		return msgpack.check(src, p, .Msgpack, {}, s)
	})
	testkit.check_parity_cases(t, &plan, msgpack.reads(.Compact), msgpack.as(.Compact), cases[:], proc(src: []u8, p: ^check.Plan, s: ^check.Sink) -> check.Result {
		return msgpack.check(src, p, .Compact, {}, s)
	})

	// Refused duplicate keys & bad spec option check.
	dup := []u8{0x83, 0xa2, 'i', 'd', 0x01, 0xa2, 'i', 'd', 0x02, 0xa3, 't', 'a', 'g', 0xa2, 'g', 'o', 0xa2, 'o', 'k', 0xc3}
	r_dup := msgpack.check(dup, &plan, .Compact, {dups = .Refuse})
	defer check.result_destroy(&r_dup)
	testing.expect(t, !r_dup.valid)

	r_bad_spec := msgpack.check(valid_bytes[:], &plan, msgpack.Spec(99))
	defer check.result_destroy(&r_bad_spec)
	testing.expect(t, !r_bad_spec.valid && r_bad_spec.err.kind == .Bad_Option)

	r_bad_fmt := msgpack.check(valid_bytes[:], &plan, .Msgpack, {format = tape.Dsv_Options{}})
	defer check.result_destroy(&r_bad_fmt)
	testing.expect(t, !r_bad_fmt.valid && r_bad_fmt.err.kind == .Bad_Option && r_bad_fmt.err.keyword == "format")
}
