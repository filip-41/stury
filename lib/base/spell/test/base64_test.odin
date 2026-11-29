package spell_tests

import "core:encoding/base64"
import "core:testing"
import "stury:lib/base/spell"
import testkit "stury:test/util"

@(test)
base64_room_bounds :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		n:    int,
		want: int,
		ok:   bool,
	}
	max_in := (max(int) / 4) * 3
	max_out := (max(int) / 4) * 4
	cases := []Case{
		{0, 0, true},
		{1, 4, true},
		{2, 4, true},
		{3, 4, true},
		{4, 8, true},
		{5, 8, true},
		{6, 8, true},
		{64, 88, true},
		{max_in, max_out, true},
		{max_in + 1, 0, false},
		{max(int), 0, false},
		{-1, 0, false},
		{min(int), 0, false},
	}
	for c in cases {
		got, ok := spell.base64_room(c.n)
		testing.expectf(t, ok == c.ok && got == c.want, "base64_room(%d) = (%d, %v), want (%d, %v)", c.n, got, ok, c.want, c.ok)
	}
}

@(test)
base64_encode_matches_stdlib :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Empty slice with nil destination is safe and returns empty slice.
	empty := spell.base64_encode(nil, nil)
	testing.expect_value(t, len(empty), 0)

	// Deterministic byte payload covering full 0..255 spectrum across lengths 0..64.
	input: [64]u8
	for i in 0 ..< len(input) {
		input[i] = u8((i * 37 + 13) & 0xFF)
	}

	dst: [128]u8
	for n in 0 ..= len(input) {
		src := input[:n]
		room, ok := spell.base64_room(n)
		testing.expect(t, ok)

		for &b in dst {
			b = 0xAA
		}
		got := spell.base64_encode(dst[:room], src)
		testing.expect_value(t, len(got), room)
		for i in room ..< len(dst) {
			testing.expect_value(t, dst[i], u8(0xAA))
		}

		expected, err := base64.encode(src)
		testing.expect_value(t, err, nil)
		testing.expectf(t, string(got) == expected, "n=%d: got %q, want %q", n, string(got), expected)
		testing.expectf(t, spell.base64_valid(got), "n=%d: encoded output %q rejected by base64_valid", n, string(got))
		delete(expected)
	}

	// RFC 4648 Section 10 test vectors.
	Vec :: struct {
		raw:  string,
		want: string,
	}
	rfc := []Vec{
		{"", ""},
		{"f", "Zg=="},
		{"fo", "Zm8="},
		{"foo", "Zm9v"},
		{"foob", "Zm9vYg=="},
		{"fooba", "Zm9vYmE="},
		{"foobar", "Zm9vYmFy"},
		{"\x00\x00\x00", "AAAA"},
		{"\xff\xff\xff", "////"},
		{"\xfb\xef\xbe", "++++"},
	}
	for v in rfc {
		got := spell.base64_encode(dst[:], transmute([]u8)v.raw)
		testing.expect_value(t, string(got), v.want)
	}
}

@(test)
base64_encode_group_values :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		a, b, c: u8,
		want:    string,
	}
	cases := []Case{
		{0x00, 0x00, 0x00, "AAAA"},
		{0xFF, 0xFF, 0xFF, "////"},
		{0xFB, 0xEF, 0xBE, "++++"},
		{'f', 'o', 'o', "Zm9v"},
		{'b', 'a', 'r', "YmFy"},
		{0x00, 0x10, 0x83, "ABCD"},
		{0x14, 0xFB, 0x9C, "FPuc"},
	}
	buf: [8]u8
	for tc in cases {
		for &b in buf {
			b = 0xCC
		}
		spell.base64_encode_group(&buf[0], tc.a, tc.b, tc.c)
		testing.expect_value(t, string(buf[:4]), tc.want)
		for i in 4 ..< len(buf) {
			testing.expect_value(t, buf[i], u8(0xCC))
		}
	}
}

@(test)
base64_valid_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		text: string,
		want: bool,
	}
	cases := []Case{
		// Valid standard base64 and ASCII whitespace wrapping.
		{"", true},
		{"   \t\r\n  ", true},
		{"Zg==", true},
		{"Zm8=", true},
		{"Zm9v", true},
		{"Zm9vYmFy", true},
		{"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/", true},
		{"Zm\n9v\r\n Ym\tFy", true},
		{"Zg=\n=  \n", true},
		{"Zm8= \r\n", true},
		// Incomplete quanta / missing padding.
		{"Z", false},
		{"Zg", false},
		{"Zm8", false},
		{"Zg=", false},
		{"Zm9vZ", false},
		// Invalid padding positions or counts.
		{"=", false},
		{"==", false},
		{"===", false},
		{"====", false},
		{"Z===", false},
		{"Zg=A", false},
		{"Zg==Zm9v", false},
		{"Zm8=Zm9v", false},
		{"Zm8==", false},
		{"Zg===", false},
		// Invalid characters (URL-safe alphabet, punctuation, control bytes, non-ASCII).
		{"Pz4_Pg==", false},
		{"Pz4-Pg==", false},
		{"not*base64!", false},
		{"Zm9v\x00", false},
		{"Zm9v\v", false},
		{"Zm9v\f", false},
		{"Zm9v\x80", false},
	}
	for c in cases {
		got := spell.base64_valid(transmute([]u8)c.text)
		testing.expectf(t, got == c.want, "base64_valid(%q) = %v, want %v", c.text, got, c.want)
	}
}
