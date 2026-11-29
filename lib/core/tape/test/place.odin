package tape_test

import "base:runtime"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import testkit "stury:test/util"

@(private = "file")
brute_place :: proc(src: []u8, offset: u64, base_byte: u64 = 0, base_line: u64 = 1, base_col: u64 = 0) -> tape.Place {
	off := min(offset, u64(len(src)))
	line := base_line
	col := u64(1) + base_col
	for i := u64(0); i < off; i += 1 {
		b := src[i]
		if b == '\n' {
			line += 1
			col = 1
		} else if b & 0xC0 != 0x80 {
			col += 1
		}
	}
	return {byte = base_byte + offset, line = line, col = col, ok = true}
}

@(test)
offset_place_ascii_utf8_crlf_and_empty :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Empty input.
	{
		lines: tape.Line_Index
		defer tape.destroy_line_index(&lines)
		p := tape.offset_place(nil, &lines, 0, allocator = alloc)
		testing.expect(t, p.ok && p.byte == 0 && p.line == 1 && p.col == 1)
	}

	// Mixed ASCII, 2/3/4-byte UTF-8, LF, and CRLF.
	src := transmute([]u8)string("aé中😀b\r\nnext\n😀\r\nend")
	lines: tape.Line_Index
	defer tape.destroy_line_index(&lines)

	// Sequential forward pass.
	for off in u64(0) ..= u64(len(src)) {
		if off < u64(len(src)) && src[off] & 0xC0 == 0x80 {
			continue
		}
		got := tape.offset_place(src, &lines, off, allocator = alloc)
		want := brute_place(src, off)
		testing.expectf(t, got == want, "seq off %d: got %v, want %v", off, got, want)
	}
	// Sequential backward pass (exercises same-line backward and block lookup).
	for off := i64(len(src)); off >= 0; off -= 1 {
		if off < i64(len(src)) && src[off] & 0xC0 == 0x80 {
			continue
		}
		got := tape.offset_place(src, &lines, u64(off), allocator = alloc)
		want := brute_place(src, u64(off))
		testing.expectf(t, got == want, "rev off %d: got %v, want %v", off, got, want)
	}

	// Stateless (`lines == nil`) with base_byte and base_line.
	got_base := tape.offset_place(src, nil, 13, base_byte = 100, base_line = 10)
	want_base := brute_place(src, 13, base_byte = 100, base_line = 10)
	testing.expect_value(t, got_base, want_base)

	// NO_BYTE returns ok == false without wraparound.
	no_b := tape.offset_place(src, &lines, tape.NO_BYTE, base_byte = 100, base_line = 10, allocator = alloc)
	testing.expect(t, !no_b.ok && no_b == {})
	no_b_stateless := tape.offset_place(src, nil, tape.NO_BYTE, base_byte = 100, base_line = 10)
	testing.expect(t, !no_b_stateless.ok && no_b_stateless == {})
}

@(test)
offset_place_large_random_matches_bruteforce :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Build a > 40 KiB text with varying line lengths, CRLF/LF, a > 10 KiB single line, and UTF-8.
	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 600 {
		if i == 150 {
			for _ in 0 ..< 1100 {
				strings.write_string(&sb, "ab😀cdé")
			}
			strings.write_byte(&sb, '\n')
			continue
		}
		if i % 3 == 0 {
			strings.write_string(&sb, "héllo, world — 日本語 🎉\r\n")
		} else {
			strings.write_string(&sb, "plain ascii line with some padding 0123456789abcdef\n")
		}
	}
	src := transmute([]u8)strings.to_string(sb)
	testing.expect(t, len(src) > 32 * 1024)

	lines: tape.Line_Index
	defer tape.destroy_line_index(&lines)

	// Sequential lookups must not allocate the block table.
	for off := u64(0); off < u64(len(src)); off += 509 {
		for off < u64(len(src)) && src[off] & 0xC0 == 0x80 {
			off += 1
		}
		got := tape.offset_place(src, &lines, off, allocator = alloc)
		want := brute_place(src, off)
		testing.expectf(t, got == want, "seq off %d: got %v, want %v", off, got, want)
	}
	testing.expect(t, len(lines.blocks) == 0)

	// Random out-of-order lookups trigger lazy block checkpoints and agree 100% with brute-force.
	state := rand.create(0x12345)
	rng := rand.default_random_generator(&state)
	for _ in 0 ..< 500 {
		off := u64(rand.int_max(len(src) + 1, rng))
		for off < u64(len(src)) && src[off] & 0xC0 == 0x80 {
			off += 1
		}
		got := tape.offset_place(src, &lines, off, allocator = alloc)
		want := brute_place(src, off)
		testing.expectf(t, got == want, "rand off %d: got %v, want %v", off, got, want)
	}
	testing.expect(t, len(lines.blocks) > 8)
}

@(test)
node_place_synthetic_origin_held_and_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Synthetic document with origin propagation, clone_document preservation, .Held, SPELLING_PLACED, and NO_NODE.
	src := transmute([]u8)string("{\n  \"é\": \"val\",\n  \"n\": 42\n}\n")
	nodes := [5]tape.Node{
		container(0, 5, 2, .Object),
		scalar(5, 2, .String, .Key),
		scalar(11, 3, .String),
		scalar(20, 1, .String, .Key),
		scalar(24, 2, .Number),
	}
	doc := tape.Document{src = src, nodes = nodes[:], format = &TWICE}
	idx := tape.Doc_Index{allocator = alloc}
	defer tape.destroy_index(&idx)

	root_p := tape.node_place(&doc, &idx, tape.ROOT)
	testing.expect(t, root_p.ok && root_p.byte == 0 && root_p.line == 1 && root_p.col == 1)
	n_p := tape.node_place(&doc, &idx, 4)
	testing.expect(t, n_p.ok && n_p.line == 3 && n_p.col == 8 && n_p.byte == 24)

	ext, eerr := tape.ext_make(nil, nil, alloc)
	testing.expect(t, eerr == nil)
	ext.origin = {byte = 500, line = 20, col = 4}
	doc.ext = ext
	defer free(ext, alloc)

	cloned, cerr := tape.clone_document(&doc, alloc)
	testing.expect(t, cerr == nil)
	defer tape.destroy_document(&cloned)
	c_root := tape.node_place(&cloned, nil, tape.ROOT)
	testing.expect(t, c_root.ok && c_root.byte == 500 && c_root.line == 21 && c_root.col == 5)
	c_n := tape.node_place(&cloned, nil, 4)
	testing.expect(t, c_n.ok && c_n.byte == 524 && c_n.line == 23 && c_n.col == 8)

	held_doc := doc
	held_doc.flags += {.Held}
	hp := tape.node_place(&held_doc, nil, 4)
	testing.expect(t, hp.ok && hp.line == 0 && hp.col == 0 && hp.byte == 524)

	placed_nodes := [1]tape.Node{{kind = .String, spelling = tape.SPELLING_PLACED, lo = 3, n = 0}}
	placed_doc := tape.Document{src = transmute([]u8)string("a,b,c"), nodes = placed_nodes[:]}
	testing.expect(t, !tape.node_place(&placed_doc, nil, tape.ROOT).ok)

	no_np := tape.node_place(&doc, &idx, tape.NO_NODE)
	testing.expect(t, !no_np.ok && no_np == {})
	when size_of(uintptr) == 8 {
		testing.expect_value(t, size_of(tape.Line_Index), 64)
	}
}

@(test)
error_snippet_basic_crlf_tabs_and_utf8 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	buf: [1024]u8

	{
		src := transmute([]u8)string(`{"a": [1, }`)
		snip, ok := tape.error_snippet(buf[:], src, 10)
		testing.expect(t, ok)
		testing.expect_value(t, snip, "  {\"a\": [1, }\n            ^\n")
	}

	{
		src := transmute([]u8)string("{\r\n  \"x\": @\r\n}\r\n")
		snip, ok := tape.error_snippet(buf[:], src, 10)
		testing.expect(t, ok)
		testing.expect_value(t, snip, "    \"x\": @\n         ^\n")
	}

	{
		src := transmute([]u8)string("{\n\t\"k\": ]\n}")
		snip, ok := tape.error_snippet(buf[:], src, 8)
		testing.expect(t, ok)
		testing.expect_value(t, snip, "      \"k\": ]\n           ^\n")
	}

	{
		src := transmute([]u8)string(`{"é中😀": ]}`)
		at := u64(len(src) - 2)
		snip, ok := tape.error_snippet(buf[:], src, at)
		testing.expect(t, ok)
		testing.expect_value(t, snip, "  {\"é中😀\": ]}\n          ^\n")
	}
}

@(test)
error_snippet_eof_windowing_and_binary_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	buf: [1024]u8

	{
		src := transmute([]u8)string(`{"a": 1`)
		snip, ok := tape.error_snippet(buf[:], src, u64(len(src)))
		testing.expect(t, ok)
		testing.expect_value(t, snip, "  {\"a\": 1\n         ^\n")
	}

	{
		src := transmute([]u8)string("{\"a\": 1\r\n")
		snip, ok := tape.error_snippet(buf[:], src, u64(len(src)))
		testing.expect(t, ok)
		testing.expect_value(t, snip, "  {\"a\": 1\n         ^\n")
	}

	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 200 {
			strings.write_byte(&sb, 'a' + u8(i % 26))
		}
		long_line := transmute([]u8)strings.to_string(sb)

		s_start, ok1 := tape.error_snippet(buf[:], long_line, 5, 40)
		testing.expect(t, ok1)
		lines1 := strings.split_lines(strings.trim_right(s_start, "\n"))
		defer delete(lines1)
		testing.expect_value(t, len(lines1), 2)
		testing.expect(t, !strings.has_prefix(lines1[0], "  ..."), s_start)
		testing.expect(t, strings.has_suffix(lines1[0], "..."), s_start)
		testing.expect_value(t, len(lines1[0]), 2 + 40)
		testing.expect_value(t, strings.index_byte(lines1[1], '^'), 2 + 5)

		s_mid, ok2 := tape.error_snippet(buf[:], long_line, 100, 40)
		testing.expect(t, ok2)
		lines2 := strings.split_lines(strings.trim_right(s_mid, "\n"))
		defer delete(lines2)
		testing.expect_value(t, len(lines2), 2)
		testing.expect(t, strings.has_prefix(lines2[0], "  ..."), s_mid)
		testing.expect(t, strings.has_suffix(lines2[0], "..."), s_mid)
		testing.expect_value(t, len(lines2[0]), 2 + 40)
		caret2 := strings.index_byte(lines2[1], '^')
		testing.expect(t, caret2 >= 5 && caret2 < len(lines2[0]), s_mid)
		testing.expect_value(t, lines2[0][caret2], long_line[100])

		s_end, ok3 := tape.error_snippet(buf[:], long_line, 198, 40)
		testing.expect(t, ok3)
		lines3 := strings.split_lines(strings.trim_right(s_end, "\n"))
		defer delete(lines3)
		testing.expect_value(t, len(lines3), 2)
		testing.expect(t, strings.has_prefix(lines3[0], "  ..."), s_end)
		testing.expect(t, !strings.has_suffix(lines3[0], "..."), s_end)
		caret3 := strings.index_byte(lines3[1], '^')
		testing.expect_value(t, lines3[0][caret3], long_line[198])

		s_eof, ok4 := tape.error_snippet(buf[:], long_line, 200, 40)
		testing.expect(t, ok4)
		lines4 := strings.split_lines(strings.trim_right(s_eof, "\n"))
		defer delete(lines4)
		testing.expect_value(t, len(lines4), 2)
		testing.expect_value(t, strings.index_byte(lines4[1], '^'), len(lines4[0]))
	}

	{
		cbor_bytes := []u8{0xA2, 0x61, 0x61, 0x01, 0x61, 0x62, 0x82, 0x01, 0x02}
		_, ok_cbor := tape.error_snippet(buf[:], cbor_bytes, 3)
		testing.expect(t, !ok_cbor)

		nul_bytes := []u8{'{', '"', 'a', 0x00, '"', '}'}
		_, ok_nul := tape.error_snippet(buf[:], nul_bytes, 3)
		testing.expect(t, !ok_nul)

		bad_utf8 := []u8{'a', 0xFF, 0xFE, 'b'}
		_, ok_u8 := tape.error_snippet(buf[:], bad_utf8, 1)
		testing.expect(t, !ok_u8)

		for lead in ([]u8{0xC0, 0xF5}) {
			cut_lead: [120]u8
			for &c in cut_lead {
				c = 'a'
			}
			cut_lead[95] = lead
			_, ok_lead := tape.error_snippet(buf[:], cut_lead[:], 0, 16)
			testing.expect(t, !ok_lead)
		}

		ctrl_soup := []u8{0x01, 0x02, 0x03, 0x04}
		_, ok_ctrl := tape.error_snippet(buf[:], ctrl_soup, 1)
		testing.expect(t, !ok_ctrl)

		_, ok_empty := tape.error_snippet(buf[:], nil, 0)
		testing.expect(t, !ok_empty)

		_, ok_nob := tape.error_snippet(buf[:], transmute([]u8)string("{}"), tape.NO_BYTE)
		testing.expect(t, !ok_nob)

		tiny: [4]u8
		_, ok_tiny := tape.error_snippet(tiny[:], transmute([]u8)string(`{"a":1}`), 2)
		testing.expect(t, !ok_tiny)
	}

	{
		src := transmute([]u8)string(`{"a": 1`)
		s_hi_at, ok_at := tape.error_snippet(buf[:], src, max(u64) - 1)
		testing.expect(t, ok_at)
		testing.expect_value(t, s_hi_at, "  {\"a\": 1\n         ^\n")

		s_hi_cols, ok_cols := tape.error_snippet(buf[:], src, 2, max(int))
		testing.expect(t, ok_cols)
		testing.expect_value(t, s_hi_cols, "  {\"a\": 1\n    ^\n")
	}

	{
		bare := transmute([]u8)string("foo\rbar")
		s1, ok1 := tape.error_snippet(buf[:], bare, 1)
		testing.expect(t, ok1)
		testing.expect_value(t, s1, "  foo?bar\n   ^\n")
		s2, ok2 := tape.error_snippet(buf[:], bare, 5)
		testing.expect(t, ok2)
		testing.expect_value(t, s2, "  foo?bar\n       ^\n")

		crlf := transmute([]u8)string("abc\r\ndef")
		sc, okc := tape.error_snippet(buf[:], crlf, 3)
		testing.expect(t, okc)
		testing.expect_value(t, sc, "  abc\n     ^\n")
	}
}
