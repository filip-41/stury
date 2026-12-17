package cbor_tests

import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:testkit"

// The keys of a map: integers, byte strings and text strings by their text, each kept as the kind it is.

@(test)
integer_keys_read_as_their_digits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("a3 01 61 78 38 63 61 79 1b ffffffffffffffff 61 7a")
	testkit.binary_expect_integer_keys(t, cbor.reads(.Cbor), cbor.as(.Cbor), src, check_max_u64_key = true)
}

// A byte string key reads as the base64 of its payload, whose chunks join first.
@(test)
byte_string_keys_read_as_base64 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("a3 43 010203 01 5f 41 01 42 0203 ff 02 41 ff 03")
	testing.expect_value(t, dumped(src), `{"AQID":i:1,"AQID":i:2,"/w==":i:3}`)
	dem, derr := tape.demand_of({{tape.Name("/w==")}, {tape.Name("AQID")}}, allocator = context.temp_allocator)
	testing.expect_value(t, derr, nil)
	sdoc, serr := cbor.scan(src, &dem, allocator = context.temp_allocator)
	testing.expect_value(t, serr, nil)
	a_idx, a_pres, _ := tape.answer({doc = &sdoc}, 0, 0)
	testing.expect_value(t, a_pres, tape.Presence.Found)
	testing.expect_value(t, src[sdoc.nodes[a_idx].lo], 0x03)
	// Both keys read as `AQID`, so under `.Last` the later is taken, and `.Refuse` refuses the text.
	b_idx, b_pres, _ := tape.answer({doc = &sdoc}, 1, 0)
	testing.expect_value(t, b_pres, tape.Presence.Found)
	testing.expect_value(t, src[sdoc.nodes[b_idx].lo], 0x02)
	_, err := cbor.build(src, .Cbor, {dups = .Refuse}, context.temp_allocator)
	testing.expect_value(t, testkit.code_of(err), "duplicate_key")
}

@(test)
keys_of_two_kinds_are_two_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.binary_expect_two_kind_keys(t, cbor.reads(.Cbor), cbor.as(.Cbor), testkit.hex("a2 01 61 78 61 31 61 79"))
}

@(test)
scan_and_member_agree_on_keys_of_two_kinds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	specs := cbor_specs()
	big := make([dynamic]u8, context.temp_allocator)
	append(&big, 0xac)
	for k in 0 ..< 12 {
		if k % 2 == 0 {
			append(&big, 0x61, u8('0' + k % 3))
		} else {
			append(&big, u8(k % 3))
		}
		append(&big, 0x18, u8(k))
	}
	testkit.binary_expect_scan_member_two_kind_keys(t, specs[:], {
		"a2 01 61 61 61 31 61 62",
		"a2 61 31 61 62 01 61 61",
		"a3 01 61 61 61 31 61 62 01 61 63",
		"a4 61 31 61 61 01 61 62 41 31 61 63 61 31 61 64",
		"a1 01 61 61",
	}, big[:])
}
