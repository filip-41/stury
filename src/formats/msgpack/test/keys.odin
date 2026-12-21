package msgpack_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:testkit"

// Map keys in MessagePack: integers, UTF-8 text strings, and binary blobs, preserving distinct types.

@(test)
integer_keys_read_as_their_digits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("83 01 a1 78 d0 9c a1 79 cf ffffffffffffffff a1 7a")
	testkit.binary_expect_integer_keys(t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), src)
}

@(test)
bin_keys_read_as_base64 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("82 c4 03 010203 01 c4 01 ff 03")
	testing.expect_value(t, dumped(src), `{"AQID":i:1,"/w==":i:3}`)
	dem, derr := tape.demand_of({{tape.Name("/w==")}}, allocator = context.temp_allocator)
	testing.expect_value(t, derr, nil)
	sdoc, serr := msgpack.scan(src, &dem, allocator = context.temp_allocator)
	testing.expect_value(t, serr, nil)
	a_idx, a_pres, _ := tape.answer({doc = &sdoc}, 0, 0)
	testing.expect_value(t, a_pres, tape.Presence.Found)
	testing.expect_value(t, src[sdoc.nodes[a_idx].lo], 0x03)

	dup_bin := testkit.hex("82 c4 03 010203 01 c4 03 010203 02")
	_, err := msgpack.build(dup_bin, .Msgpack, {dups = .Refuse}, context.temp_allocator)
	testing.expect_value(t, testkit.code_of(err), "duplicate_key")
	when size_of(int) == 4 {
		rm := msgpack.as(.Msgpack).room
		testing.expect_value(t, rm(nil, {n = 2_000_000_000, kind = .Bytes, role = .Key}, nil), 0)
		testing.expect_value(t, rm(nil, {n = 800_000_000, kind = .String, spelling = tape.SPELLING_LAX}, nil), 0)
		testing.expect_value(t, rm(nil, {n = 3_000_000_000, kind = .String}, nil), 0)
	}
}

@(test)
keys_of_two_kinds_are_two_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.binary_expect_two_kind_keys(t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), testkit.hex("82 01 a1 78 a1 31 a1 79"))
}

@(test)
scan_and_member_agree_on_keys_of_two_kinds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	specs := msgpack_specs()
	big := make([dynamic]u8, context.temp_allocator)
	append(&big, 0x8c)
	for k in 0 ..< 12 {
		if k % 2 == 0 {
			append(&big, 0xa1, u8('0' + k % 3))
		} else {
			append(&big, u8(k % 3))
		}
		append(&big, u8(k))
	}
	testkit.binary_expect_scan_member_two_kind_keys(t, specs[:], {
		"82 01 a1 61 a1 31 a1 62",
		"82 a1 31 a1 62 01 a1 61",
		"83 01 a1 61 a1 31 a1 62 01 a1 63",
		"84 a1 31 a1 61 01 a1 62 c4 01 31 a1 63 a1 31 a1 64",
		"81 01 a1 61",
	}, big[:])
}
