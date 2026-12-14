// Streaming `cbor.check` vs `check.check_document(cbor.build)` parity across CBOR binary encodings.
package cbor_tests

import "core:testing"
import "stury:formats/cbor"
import "stury:lib/schema/check"
import "stury:testkit"

@(test)
test_cbor_check_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plan := testkit.rules_compile_object_plan(t, {
		{name = "id", kinds = {.Integer}, rules = {minimum = "1"}, required = true},
		{name = "tag", kinds = {.String}, rules = {min_length = 2}, required = true},
		{name = "ok", kinds = {.Bool}, required = true},
	})
	defer check.plan_destroy(&plan)

	// Valid: {"id": 42, "tag": "go", "ok": true}; invalid min: id=-1; invalid len: tag="x".
	valid_bytes := [?]u8{0xA3, 0x62, 'i', 'd', 0x18, 0x2A, 0x63, 't', 'a', 'g', 0x62, 'g', 'o', 0x62, 'o', 'k', 0xF5}
	bad_min_bytes := [?]u8{0xA3, 0x62, 'i', 'd', 0x20, 0x63, 't', 'a', 'g', 0x62, 'g', 'o', 0x62, 'o', 'k', 0xF5}
	bad_len_bytes := [?]u8{0xA3, 0x62, 'i', 'd', 0x05, 0x63, 't', 'a', 'g', 0x61, 'x', 0x62, 'o', 'k', 0xF4}
	cases := [?]testkit.Check_Case{{valid_bytes[:], true}, {bad_min_bytes[:], false}, {bad_len_bytes[:], false}}

	testkit.check_parity_cases(t, &plan, cbor.reads(.Cbor), cbor.as(.Cbor), cases[:], proc(src: []u8, p: ^check.Plan, s: ^check.Sink) -> check.Result {
		return cbor.check(src, p, .Cbor, {}, s)
	})
	testkit.check_parity_cases(t, &plan, cbor.reads(.Preferred), cbor.as(.Preferred), cases[:], proc(src: []u8, p: ^check.Plan, s: ^check.Sink) -> check.Result {
		return cbor.check(src, p, .Preferred, {}, s)
	})
}
