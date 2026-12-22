package cli_tests

import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
error_snippet_basic_crlf_tabs_and_utf8 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [1024]u8
	Case :: struct { src: string, at: u64, want: string }
	for c in ([?]Case{
		{`{"a": [1, }`, 10, "  {\"a\": [1, }\n            ^\n"},
		{"{\r\n  \"x\": @\r\n}\r\n", 10, "    \"x\": @\n         ^\n"},
		{"{\n\t\"k\": ]\n}", 8, "      \"k\": ]\n           ^\n"},
		{`{"é中😀": ]}`, u64(len(`{"é中😀": ]}`) - 2), "  {\"é中😀\": ]}\n          ^\n"},
		{`{"a": 1`, u64(len(`{"a": 1`)), "  {\"a\": 1\n         ^\n"},
		{"{\"a\": 1\r\n", u64(len("{\"a\": 1\r\n")), "  {\"a\": 1\n         ^\n"},
		{"foo\rbar", 1, "  foo?bar\n   ^\n"},
		{"foo\rbar", 5, "  foo?bar\n       ^\n"},
		{"abc\r\ndef", 3, "  abc\n     ^\n"},
		{"abc\r\r\n", 0, "  abc?\n  ^\n"},
		{`{"a": 1`, max(u64) - 1, "  {\"a\": 1\n         ^\n"},
	}) {
		snip, ok := cli.error_snippet(buf[:], transmute([]u8)c.src, c.at)
		testing.expect(t, ok)
		testing.expect_value(t, snip, c.want)
	}
	s_hi_cols, ok_cols := cli.error_snippet(buf[:], transmute([]u8)string(`{"a": 1`), 2, max(int))
	testing.expect(t, ok_cols)
	testing.expect_value(t, s_hi_cols, "  {\"a\": 1\n    ^\n")
}

@(test)
error_snippet_eof_windowing_and_binary_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [1024]u8

	check_win :: proc(t: ^testing.T, buf: []u8, src: []u8, at: u64, want_left, want_right: bool) -> (string, int) {
		s, ok := cli.error_snippet(buf, src, at, 40)
		testing.expect(t, ok)
		lines := strings.split_lines(strings.trim_right(s, "\n"))
		defer delete(lines)
		testing.expect_value(t, len(lines), 2)
		testing.expect_value(t, strings.has_prefix(lines[0], "  ..."), want_left)
		testing.expect_value(t, strings.has_suffix(lines[0], "..."), want_right)
		return strings.clone(lines[0], context.temp_allocator), strings.index_byte(lines[1], '^')
	}
	defer free_all(context.temp_allocator)

	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 200 {
		strings.write_byte(&sb, 'a' + u8(i % 26))
	}
	long_line := transmute([]u8)strings.to_string(sb)

	l1, c1 := check_win(t, buf[:], long_line, 5, false, true)
	testing.expect(t, len(l1) == 42 && c1 == 7)
	l2, c2 := check_win(t, buf[:], long_line, 100, true, true)
	testing.expect(t, len(l2) == 42 && c2 >= 5 && c2 < len(l2) && l2[c2] == long_line[100])
	l3, c3 := check_win(t, buf[:], long_line, 198, true, false)
	testing.expect(t, l3[c3] == long_line[198])
	l4, c4 := check_win(t, buf[:], long_line, 200, true, false)
	testing.expect_value(t, c4, len(l4))

	cont_soup: [103]u8
	for i in 0 ..< 100 { cont_soup[i] = 0x80 }
	cont_soup[100], cont_soup[101], cont_soup[102] = 'a', 'b', 'c'
	cr_soup: [101]u8
	for i in 0 ..< 100 { cr_soup[i] = '\r' }
	cr_soup[100] = 'a'
	cut_c0, cut_f5: [120]u8
	for &c in cut_c0 { c = 'a' }
	cut_f5 = cut_c0
	cut_c0[95], cut_f5[95] = 0xC0, 0xF5
	tiny4: [4]u8
	tiny6: [6]u8

	Guard :: struct { out: []u8, src: []u8, at: u64, cols: int }
	for g in ([?]Guard{
		{buf[:], []u8{0xA2, 0x61, 0x61, 0x01, 0x61, 0x62, 0x82, 0x01, 0x02}, 3, 120},
		{buf[:], []u8{'{', '"', 'a', 0x00, '"', '}'}, 3, 120},
		{buf[:], []u8{'a', 0xFF, 0xFE, 'b'}, 1, 120},
		{buf[:], cut_c0[:], 0, 16},
		{buf[:], cut_f5[:], 0, 16},
		{buf[:], []u8{0x01, 0x02, 0x03, 0x04}, 1, 120},
		{buf[:], nil, 0, 120},
		{buf[:], transmute([]u8)string("{}"), tape.NO_BYTE, 120},
		{tiny4[:], transmute([]u8)string(`{"a":1}`), 2, 120},
		{buf[:], cont_soup[:], 100, 16},
		{buf[:], cr_soup[:], 0, 16},
		{tiny6[:], transmute([]u8)string("a"), 0, 120},
	}) {
		_, ok := cli.error_snippet(g.out, g.src, g.at, g.cols)
		testing.expect(t, !ok)
	}
}

@(test)
error_snippet_span_underlines :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [1024]u8
	s1, ok1 := cli.error_snippet(buf[:], transmute([]u8)string("let x = foo + 1"), 8, end_at = 11)
	testing.expect(t, ok1)
	testing.expect_value(t, s1, "  let x = foo + 1\n          ^~~\n")

	// Single-byte or empty end_at emits a single caret.
	s2, ok2 := cli.error_snippet(buf[:], transmute([]u8)string("abc"), 1, end_at = 2)
	testing.expect(t, ok2)
	testing.expect_value(t, s2, "  abc\n   ^\n")

	// Clamps underline at newline boundary.
	s3, ok3 := cli.error_snippet(buf[:], transmute([]u8)string("abc\ndef"), 1, end_at = 6)
	testing.expect(t, ok3)
	testing.expect_value(t, s3, "  abc\n   ^~\n")

	// Multi-byte UTF-8 columns align properly.
	s4, ok4 := cli.error_snippet(buf[:], transmute([]u8)string("a é中 b"), 2, end_at = u64(len("a é中")))
	testing.expect(t, ok4)
	testing.expect_value(t, s4, "  a é中 b\n    ^~\n")
}
