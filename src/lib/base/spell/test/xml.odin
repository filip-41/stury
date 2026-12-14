package spell_tests

import "core:testing"
import "stury:lib/base/spell"
import testkit "stury:testkit/util"

@(test)
xml_char_legal_and_ctrl_boundaries :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// XML 1.0 and 1.1 Char production boundaries.
	Case :: struct {
		cp:     u32,
		ok_10:  bool,
		ok_11:  bool,
	}
	for c in ([?]Case{
		{0x0000, false, false},
		{0x0001, false, true},
		{0x0008, false, true},
		{0x0009, true, true},
		{0x000A, true, true},
		{0x000B, false, true},
		{0x000C, false, true},
		{0x000D, true, true},
		{0x000E, false, true},
		{0x001F, false, true},
		{0x0020, true, true},
		{0x007F, true, true},
		{0xD7FF, true, true},
		{0xD800, false, false},
		{0xDFFF, false, false},
		{0xE000, true, true},
		{0xFFFD, true, true},
		{0xFFFE, false, false},
		{0xFFFF, false, false},
		{0x10000, true, true},
		{0x10FFFF, true, true},
		{0x110000, false, false},
	}) {
		testing.expectf(t, spell.xml_char_legal(c.cp, false) == c.ok_10, "xml10 U+%04X", c.cp)
		testing.expectf(t, spell.xml_char_legal(c.cp, true) == c.ok_11, "xml11 U+%04X", c.cp)
	}

	// Literal ASCII control bytes.
	for b in 0 ..< 0x80 {
		c := u8(b)
		want10 := c < 0x20 && c != '\t' && c != '\n' && c != '\r'
		want11 := want10 || c == 0x7f
		testing.expectf(t, spell.xml_is_illegal_ctrl(c, false) == want10, "ctrl10 0x%02X", c)
		testing.expectf(t, spell.xml_is_illegal_ctrl(c, true) == want11, "ctrl11 0x%02X", c)
	}
}

@(test)
xml_non_char_and_scan_ctrl_and_high :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Exact U+FFFE / U+FFFF detection without over-matching U+FFFD or invalid UTF-8 tail bytes.
	non_cases := [?]struct {
		bytes: []u8,
		want:  bool,
	}{
		{{0xEF, 0xBF, 0xBE}, true},
		{{0xEF, 0xBF, 0xBF}, true},
		{{0xEF, 0xBF, 0xBD}, false},
		{{0xEF, 0xBF, 0xC0}, false},
		{{0xEF, 0xBF}, false},
		{{0xEF}, false},
		{{0xEF, 0xBB, 0xBF}, false},
	}
	for c in non_cases {
		p := raw_data(c.bytes)
		testing.expectf(t, spell.xml_non_char(p, p[len(c.bytes):]) == c.want, "xml_non_char(%x)", c.bytes)
	}

	// Empty and clean ASCII (both short and > 16 bytes for SIMD path).
	pos, high := spell.xml_scan_ctrl_and_high(nil)
	testing.expect_value(t, pos, -1)
	testing.expect_value(t, high, false)

	clean_ascii := transmute([]u8)string("0123456789abcdef\t\n\rhello world 0123456789")
	pos, high = spell.xml_scan_ctrl_and_high(clean_ascii)
	testing.expect_value(t, pos, -1)
	testing.expect_value(t, high, false)

	// Valid UTF-8 with high bytes reports has_high=true, bad_pos=-1.
	utf8_ok := transmute([]u8)string("0123456789abcdefé中\U0001F600")
	pos, high = spell.xml_scan_ctrl_and_high(utf8_ok)
	testing.expect_value(t, pos, -1)
	testing.expect_value(t, high, true)

	// Illegal control byte in both SIMD chunk and scalar tail.
	bad_ctrl := transmute([]u8)string("0123456789abcdef\x01tail")
	pos, high = spell.xml_scan_ctrl_and_high(bad_ctrl)
	testing.expect_value(t, pos, 16)
	testing.expect_value(t, high, false)

	bad_ctrl_tail := transmute([]u8)string("0123456789abcdef01\x0b")
	pos, high = spell.xml_scan_ctrl_and_high(bad_ctrl_tail)
	testing.expect_value(t, pos, 18)

	// U+FFFE straddling a 16-byte SIMD chunk boundary (0xEF at index 15).
	straddle := [?]u8{'a', 'a', 'a', 'a', 'a', 'a', 'a', 'a', 'a', 'a', 'a', 'a', 'a', 'a', 'a', 0xEF, 0xBF, 0xBE, 'z'}
	pos, high = spell.xml_scan_ctrl_and_high(straddle[:])
	testing.expect_value(t, pos, 15)
	testing.expect_value(t, high, true)

	// Invalid UTF-8 `EF BF C0` is NOT a non-char (left for UTF-8 validator / lax_utf8).
	not_nonchar := [?]u8{'a', 0xEF, 0xBF, 0xC0}
	pos, high = spell.xml_scan_ctrl_and_high(not_nonchar[:])
	testing.expect_value(t, pos, -1)
	testing.expect_value(t, high, true)
}

@(test)
xml_entities_and_char_refs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Predefined entity lookup by name.
	for c in ([?]struct {
		name: string,
		want: rune,
		ok:   bool,
	}{
		{"lt", '<', true},
		{"gt", '>', true},
		{"amp", '&', true},
		{"apos", '\'', true},
		{"quot", '"', true},
		{"nbsp", 0, false},
		{"", 0, false},
		{"LT", 0, false},
	}) {
		r, ok := spell.xml_predefined_entity(transmute([]u8)c.name)
		testing.expectf(t, ok == c.ok && r == c.want, "predefined(%q) = (%v, %v)", c.name, r, ok)
	}

	// Standalone basic references (predefined + numeric char refs).
	Ref_Case :: struct {
		src:    string,
		xml_11: bool,
		want_n: int,
		want_r: rune,
		status: spell.Xml_Char_Ref_Status,
	}
	for c in ([?]Ref_Case{
		{"&lt;", false, 4, '<', .Ok},
		{"&gt;x", false, 4, '>', .Ok},
		{"&amp;", false, 5, '&', .Ok},
		{"&apos;", false, 6, '\'', .Ok},
		{"&quot;", false, 6, '"', .Ok},
		{"&#65;", false, 5, 'A', .Ok},
		{"&#x41;", false, 6, 'A', .Ok},
		{"&#x2603;", false, 8, '\u2603', .Ok},
		{"&#x10FFFF;", false, 10, 0x10FFFF, .Ok},
		{"&#00000000000000000065;", false, 23, 'A', .Ok},
		{"&#1;", false, 0, 0, .Illegal},
		{"&#1;", true, 4, 1, .Ok},
		{"&#0;", false, 0, 0, .Illegal},
		{"&#0;", true, 0, 0, .Illegal},
		{"&#xD800;", false, 0, 0, .Illegal},
		{"&#xFFFE;", false, 0, 0, .Illegal},
		{"&#xFFFF;", false, 0, 0, .Illegal},
		{"&#x110000;", false, 0, 0, .Illegal},
		{"&#99999999999999999999;", false, 0, 0, .Illegal},
		{"&#X41;", false, 0, 0, .Syntax},
		{"&#;", false, 0, 0, .Syntax},
		{"&#x;", false, 0, 0, .Syntax},
		{"&#65a;", false, 0, 0, .Syntax},
		{"&bogus;", false, 0, 0, .Syntax},
		{"&", false, 0, 0, .Truncated},
		{"&#", false, 0, 0, .Truncated},
		{"&#x", false, 0, 0, .Truncated},
		{"&#65", false, 0, 0, .Truncated},
	}) {
		b := transmute([]u8)c.src
		p := raw_data(b)
		n, r, st := spell.xml_basic_ref(p, p[len(b):], c.xml_11)
		testing.expectf(t, st == c.status && n == c.want_n && r == c.want_r, "%q (xml11=%v) -> (%d, %v, %v), want (%d, %v, %v)", c.src, c.xml_11, n, r, st, c.want_n, c.want_r, c.status)
	}

	// Whole-span validation helper.
	testing.expect_value(t, spell.xml_validate_basic_entities(nil), -1)
	testing.expect_value(t, spell.xml_validate_basic_entities(transmute([]u8)string("a &amp; &#65; &#x2603; &lt;&gt;&quot;&apos;")), -1)
	testing.expect_value(t, spell.xml_validate_basic_entities(transmute([]u8)string("ok &amp; &bad; tail")), 9)
	testing.expect_value(t, spell.xml_validate_basic_entities(transmute([]u8)string("ok &#0;")), 3)
}
