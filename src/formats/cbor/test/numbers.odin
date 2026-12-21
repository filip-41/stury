package cbor_tests

import "core:fmt"
import "core:math/big"
import "core:math/rand"
import "core:testing"
import "stury:formats/cbor"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:testkit"

// The values and the texts of number nodes.

// Numbers read as `spell.Number` reads a decimal of their value.
@(test)
numbers_read_their_values :: proc(t: ^testing.T) {
	testkit.deadline(t)
	f :: proc(v: f64) -> spell.Number {return {transmute(u64)v, .Float}}
	rows := [?]struct {
		hex:  string,
		want: spell.Number,
	} {
		{"00", {0, .Int}},
		{"38 63", {transmute(u64)i64(-100), .Int}},
		{"1b ffffffffffffffff", {max(u64), .Uint}},
		{"3b 7fffffffffffffff", {transmute(u64)min(i64), .Int}},
		{"3b ffffffffffffffff", f(-18446744073709551616.0)},
		{"3b 8000000000000000", {u64(1) << 63, .Wide}},
		{"3b 7ffffffffffffffe", {transmute(u64)min(i64) + 1, .Int}},
		{"f9 3c00", f(1)},
		{"f9 fc00", {0xfff0000000000000, .Float}},
		{"fa 47c35000", f(100000)},
		{"fb 3ff199999999999a", f(1.1)},
		{"c2 49 010000000000000000", f(18446744073709551616.0)},
		{"c3 49 010000000000000000", {u64(1) << 63, .Wide}},
		{"3b fffffffffffffffe", {u64(1) << 63, .Wide}},
		{"c2 49 010000000000000001", {0, .Wide}},
		{"c3 48 ffffffffffffffff", f(-18446744073709551616.0)},
		{"c3 48 7fffffffffffffff", {transmute(u64)min(i64), .Int}},
		{"c2 41 05", {5, .Int}},
		{"c2 5f 41 01 41 00 ff", {256, .Int}},
		{"c4 82 21 19 6ab3", {0, .Wide}},
		{"c4 82 20 03", {0, .Wide}},
		{"c4 82 00 18 19", f(25)},
		{"c4 82 21 18 19", f(0.25)},
		{"c4 82 21 18 ff", {0, .Wide}},
		{"c4 82 20 19 0100", {0, .Wide}},
		{"c4 82 20 39 0100", {u64(1) << 63, .Wide}},
		{"c5 82 19 ffff 01", {0, .Wide}},
		{"c5 82 19 ffff 20", {u64(1) << 63, .Wide}},
		{"c5 82 39 0800 01", {0, .Wide}},
		{"c5 82 20 03", f(1.5)},
		{"c5 82 3a 00000431 01", f(5e-324)},
		{"c5 82 3a 00000432 03", {0, .Wide}},
		{"c4 82 01 c2 41 05", {0, .Wide}},
	}
	for r in rows {
		doc, err := cbor.build(testkit.hex(r.hex), allocator = context.temp_allocator)
		if !testing.expectf(t, err == nil, "%s: %v", r.hex, err) {
			continue
		}
		n, _ := tape.node_number(&doc, tape.ROOT)
		testing.expectf(t, n == r.want, "%s: want %v, got %v", r.hex, r.want, n)
	}
	big := make([dynamic]u8, context.temp_allocator)
	append(&big, 0xc2, 0x59, 0x00, 0x81)
	for _ in 0 ..< 129 {
		append(&big, 0xff)
	}
	doc, _ := cbor.build(big[:], allocator = context.temp_allocator)
	n, _ := tape.node_number(&doc, tape.ROOT)
	testing.expect_value(t, n.kind, spell.Number_Kind.Wide)
}

// A number's text is its exact value in decimal, in a buffer of the room `text_room` gives: a bignum keeps every digit,
// a float reads as its shortest text, a decimal fraction and a bigfloat of a negative exponent as their digits times a
// power of ten, and a bigfloat of another as an integer.
@(test)
numbers_read_as_their_exact_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	rows := [?]struct {
		hex, want: string,
	} {
		{"00", "0"},
		{"38 63", "-100"},
		{"1b ffffffffffffffff", "18446744073709551615"},
		{"3b ffffffffffffffff", "-18446744073709551616"},
		{"c2 49 010000000000000000", "18446744073709551616"},
		{"c3 49 010000000000000000", "-18446744073709551617"},
		{"c2 40", "0"},
		{"c2 5f 41 01 41 00 ff", "256"},
		{"c2 54 ffffffffffffffffffffffffffffffffffffffff", "1461501637330902918203684832716283019655932542975"},
		{"f9 3c00", "1.0"},
		{"f9 0000", "0.0"},
		{"f9 0001", "5.960464477539063e-08"},
		{"f9 3555", "0.333251953125"},
		{"fb 41d452d9ec000000", "1363896240.0"},
		{"fb 41d452d9ec200000", "1363896240.5"},
		{"fb 3ff199999999999a", "1.1"},
		{"fa 47c35000", "100000.0"},
		{"fb 7fefffffffffffff", "1.7976931348623157e+308"},
		{"fb 4415af1d78b58c40", "1e+20"},
		{"f9 7c00", ""},
		{"c4 82 21 19 6ab3", "27315e-2"},
		{"c4 82 01 c3 41 05", "-6e1"},
		{"c5 82 20 03", "15e-1"},
		{"c5 82 02 03", "12"},
		{"c5 82 21 c2 41 01", "25e-2"},
	}
	for r in rows {
		doc, err := cbor.build(testkit.hex(r.hex), allocator = context.temp_allocator)
		if !testing.expectf(t, err == nil, "%s: %v", r.hex, err) {
			continue
		}
		buf := make([]u8, tape.text_room(&doc, tape.ROOT), context.temp_allocator)
		text, ok := tape.node_text(&doc, tape.ROOT, buf)
		if r.want == "" {
			testing.expectf(t, !ok && text == "", "%s: want refusal, got %q %v", r.hex, text, ok)
			continue
		}
		testing.expectf(t, ok && text == r.want, "%s: want %s, got %s %v", r.hex, r.want, text, ok)
		short := make([]u8, len(r.want) - 1, context.temp_allocator)
		_, fits := tape.node_text(&doc, tape.ROOT, short)
		testing.expectf(t, !fits, "%s: a buffer too short", r.hex)
	}
	// A bigfloat of the largest exponent spelled has its digits (past-cap refusal is tested in `bigfloat_exponent_bounds_and_zero_mantissa`).
	last, lerr := cbor.build(testkit.hex("c5 82 19 1388 01"), allocator = context.temp_allocator)
	testing.expect_value(t, lerr, nil)
	digits := make([]u8, tape.text_room(&last, tape.ROOT), context.temp_allocator)
	text, fits := tape.node_text(&last, tape.ROOT, digits)
	testing.expect_value(t, len(text), 1506)
	testing.expect(t, fits)
	// G007-F01: indefinite tag-4 decimal with indefinite bignum mantissa must not loop on `0xff`.
	indef_d, id_err := cbor.build(testkit.hex("c4 9f 00 c2 5f 41 01 ff ff"), allocator = context.temp_allocator)
	id_num, id_nok := tape.node_number(&indef_d, tape.ROOT)
	id_buf: [16]u8
	id_txt, id_tok := tape.node_text(&indef_d, tape.ROOT, id_buf[:])
	_, _, id_werr := cbor.write(&indef_d, .Preferred, allocator = context.temp_allocator)
	testing.expect(t, id_err == nil && id_nok && id_num == {0, .Wide} && tape.text_room(&indef_d, tape.ROOT) > 0 && id_tok && id_txt == "1e0" && id_werr == nil)
}

// A bignum's text is its magnitude's digits whatever its size, up to `BIGNUM_BYTES_MAX` payload bytes, and one past
// that has no room and no text, so a caller allocates nothing for it.
@(test)
bignum_text_is_exact_to_its_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0xcb6)
	BIGNUM_MAX :: 8192
	for size in ([]int{1, 4, 5, 8, 9, 31, 100, BIGNUM_MAX}) {
		payload := make([]u8, size, context.temp_allocator)
		for &b in payload {
			b = u8(rand.uint32())
		}
		payload[0] |= 1
		item := make([dynamic]u8, context.temp_allocator)
		append(&item, 0xc2, 0x59, u8(size >> 8), u8(size))
		append(&item, ..payload)
		doc, err := cbor.build(item[:], allocator = context.temp_allocator)
		if !testing.expectf(t, err == nil, "%d bytes: %v", size, err) {
			continue
		}
		reference: big.Int
		defer big.destroy(&reference)
		testing.expect_value(t, big.int_from_bytes_big(&reference, payload), nil)
		want, _ := big.int_itoa_string(&reference, 10, false, context.temp_allocator)
		buf := make([]u8, tape.text_room(&doc, tape.ROOT), context.temp_allocator)
		text, ok := tape.node_text(&doc, tape.ROOT, buf)
		testing.expectf(t, ok && text == want, "%d bytes: %d digits, want %d", size, len(text), len(want))
		item[0] = 0xc3
		negative, nerr := cbor.build(item[:], allocator = context.temp_allocator)
		testing.expect_value(t, nerr, nil)
		testing.expect_value(t, big.int_add_digit(&reference, &reference, 1), nil)
		want, _ = big.int_itoa_string(&reference, 10, false, context.temp_allocator)
		text, ok = tape.node_text(&negative, tape.ROOT, buf[:tape.text_room(&negative, tape.ROOT)])
		testing.expectf(t, ok && text == fmt.tprintf("-%s", want), "%d bytes negative", size)
	}
	past := make([dynamic]u8, context.temp_allocator)
	append(&past, 0xc2, 0x59, u8((BIGNUM_MAX + 1) >> 8), u8((BIGNUM_MAX + 1) & 0xff), 1)
	for _ in 0 ..< BIGNUM_MAX {
		append(&past, 0)
	}
	doc, perr := cbor.build(past[:], allocator = context.temp_allocator)
	testing.expect_value(t, perr, nil)
	testing.expect_value(t, tape.text_room(&doc, tape.ROOT), 0)
	buf: [64]u8
	_, ok := tape.node_text(&doc, tape.ROOT, buf[:])
	testing.expect(t, !ok)
}

@(test)
decimal_fraction_large_exponents_do_not_clamp :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	cases := [?]struct {
		hex:  string,
		want: string,
	}{
		// 4([2^62, 1]) -> 1e4611686018427387904
		{"c4 82 1b 4000000000000000 01", "1e4611686018427387904"},
		// 4([2^64-1, 5]) -> 5e18446744073709551615
		{"c4 82 1b ffffffffffffffff 05", "5e18446744073709551615"},
		// 4([-1 - (2^64-1), -2]) -> -2e-18446744073709551616
		{"c4 82 3b ffffffffffffffff 21", "-2e-18446744073709551616"},
	}
	buf: [128]u8
	for c in cases {
		doc, err := cbor.build(testkit.hex(c.hex), allocator = context.temp_allocator)
		testing.expectf(t, err == nil, "%s: %v", c.hex, err)
		if err != nil {
			continue
		}
		text, ok := tape.node_text(&doc, tape.ROOT, buf[:])
		testing.expectf(t, ok && text == c.want, "%s: got %q (ok=%v), want %q", c.hex, text, ok, c.want)
	}
}

@(test)
bigfloat_exponent_bounds_and_zero_mantissa :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	buf: [64]u8

	// Zero-mantissa bigfloats with exponents past EXPONENT_MAX spell as "0" in O(1) room.
	for hex in ([]string {
		"c5 82 1a 000f4240 00",          // 5([1_000_000, 0])
		"c5 82 3a 000f4240 00",          // 5([-1_000_001, 0])
		"c5 82 1a 000f4240 c2 42 00 00", // 5([1_000_000, 2(h'0000')])
	}) {
		doc, err := cbor.build(testkit.hex(hex), allocator = context.temp_allocator)
		testing.expectf(t, err == nil, "%s: %v", hex, err)
		testing.expect_value(t, tape.text_room(&doc, tape.ROOT), 2)
		text, ok := tape.node_text(&doc, tape.ROOT, buf[:])
		testing.expectf(t, ok && text == "0", "%s: got %q (ok=%v)", hex, text, ok)
	}

	// Zero-mantissa bigfloat past EXPONENT_MAX returns exact `{0, .Float}`.
	zdoc, zerr := cbor.build(testkit.hex("c5 82 19 1389 00"), allocator = context.temp_allocator)
	znum, zok := tape.node_number(&zdoc, tape.ROOT)
	testing.expect(t, zerr == nil && zok && znum == {0, .Float})
	// Non-zero bigfloat past EXPONENT_MAX (5001) refuses cleanly with room 0 instead of unbounded expansion.
	doc, err := cbor.build(testkit.hex("c5 82 19 1389 01"), allocator = context.temp_allocator) // 5([5001, 1])
	testing.expect_value(t, err, nil)
	testing.expect_value(t, tape.text_room(&doc, tape.ROOT), 0)
	_, ok := tape.node_text(&doc, tape.ROOT, buf[:])
	testing.expect(t, !ok)
}

@(test)
decimal_exact_no_u128_overflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// 3 * 2^48 * 10^27 has 65 significant bits (inexact in f64) and overflows u128 if multiplied naively by 10^27.
	inexact, err1 := cbor.build(testkit.hex("c4 82 18 1b 1b 0003000000000000"), allocator = context.temp_allocator)
	testing.expect_value(t, err1, nil)
	n1, ok1 := tape.node_number(&inexact, tape.ROOT)
	testing.expectf(t, ok1 && n1.kind == .Wide, "expected .Wide for 3*2^48*10^27, got %v (ok=%v)", n1, ok1)

	// -2^64 * 10^22 = -5^22 * 2^86 has 52 significant bits (exact in f64) despite overflowing u128 if multiplied by 10^22.
	exact, err2 := cbor.build(testkit.hex("c4 82 16 3b ffffffffffffffff"), allocator = context.temp_allocator)
	testing.expect_value(t, err2, nil)
	n2, ok2 := tape.node_number(&exact, tape.ROOT)
	want2 := transmute(u64)f64(-18446744073709551616.0 * 1e22)
	testing.expectf(t, ok2 && n2.kind == .Float && n2.bits == want2, "expected .Float %x for -2^64*10^22, got %v (ok=%v)", want2, n2, ok2)

	// CBOR tag heads (major type 6) decoded as `.Number` tokens must spell their exact tag number without adding `major` (6).
	buf: [32]u8
	for tc in ([?]struct { hex, want: string }{
		{"c0", "0"},
		{"d8 20", "32"},
		{"db ffffffffffffffff", "18446744073709551615"},
	}) {
		raw := testkit.hex(tc.hex)
		tok := tape.Token{lo = 0, n = u32(len(raw)), kind = .Number, role = .Tag_Number}
		s, ok := tape.node_text(cbor.as(.Cbor), raw, tok, buf[:])
		testing.expectf(t, ok && s == tc.want, "tag %s: got %q (ok=%v), want %q", tc.hex, s, ok, tc.want)
	}
}
