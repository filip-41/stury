package tape_test

import "base:runtime"
import "core:math/rand"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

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

	ext, eerr := tape.ext_make({}, alloc)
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

@(test)
place_and_error_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// `place_at(nil, ...)` returns cleanly without nil deref.
	testing.expect(t, !tape.place_at(nil, nil, 0).ok)

	// `place_at(..., NO_BYTE)` returns `{}` on `.Binary`, `.Held`, empty-src (with origin), and normal docs.
	bin_fmt := tape.Format{name = "bin", caps = {.Binary}}
	ext, eerr := tape.ext_make({}, alloc)
	testing.expect(t, eerr == nil)
	ext.origin = {byte = 100, line = 5, col = 2}
	defer free(ext, alloc)
	for d in ([4]tape.Document{
		{src = transmute([]u8)string("abc"), format = &bin_fmt, ext = ext},
		{src = transmute([]u8)string("abc"), flags = {.Held}, ext = ext},
		{src = nil, ext = ext},
		{src = transmute([]u8)string("abc"), ext = ext},
	}) {
		doc := d
		p := tape.place_at(&doc, nil, tape.NO_BYTE)
		testing.expect(t, !p.ok && p == {})
	}

	// `place_cold` under `nil_allocator` updates `lines` cursor on backward jump so subsequent forward reads agree.
	src := transmute([]u8)string("first line\nsecond é line\nthird line\n")
	lines := tape.Line_Index{allocator = mem.nil_allocator()}
	p_end := tape.offset_place(src, &lines, u64(len(src) - 1), allocator = mem.nil_allocator())
	testing.expect_value(t, p_end, brute_place(src, u64(len(src) - 1)))
	p_back := tape.offset_place(src, &lines, 14, allocator = mem.nil_allocator())
	testing.expect_value(t, p_back, brute_place(src, 14))
	testing.expect_value(t, lines.at, u64(14))
	testing.expect_value(t, lines.line, u64(1))
	testing.expect_value(t, lines.line_lo, u64(11))
	p_fwd := tape.offset_place(src, &lines, 24, allocator = mem.nil_allocator())
	testing.expect_value(t, p_fwd, brute_place(src, 24))
	tape.destroy_line_index(nil)
	tape.destroy_line_index(&lines)
	tape.destroy_line_index(&lines)

	// Exact 512/1024-byte block boundaries and `offset > len(src)`.
	blk_src: [1024]u8
	for &b, i in blk_src {
		b = '\n' if i % 64 == 63 else 'a'
	}
	blk_lines: tape.Line_Index
	defer tape.destroy_line_index(&blk_lines)
	for off in ([?]u64{1024, 512, 511, 0, 1024, 1500}) {
		testing.expect_value(t, tape.offset_place(blk_src[:], &blk_lines, off, allocator = alloc), brute_place(blk_src[:], off))
	}

	// `node_offset` resolves `.Alias` + minimum `.Tag_Number` in one `facts_of` pass regardless of order.
	n_src := transmute([]u8)string("0123456789")
	n_nodes := [1]tape.Node{scalar(8, 2, .Number)}
	n_facts := [2]tape.Fact{
		{node = 0, lo = 2, n = 1, kind = .Tag_Number},
		{node = 0, lo = 5, n = 2, kind = .Alias},
	}
	n_doc := tape.Document{src = n_src, nodes = n_nodes[:], facts = n_facts[:], present = {.Alias, .Tag_Number}}
	testing.expect_value(t, tape.node_place(&n_doc, nil, 0).byte, u64(2))

	// `error_snippet`: cap `left_cut` continuation skip to 3 bytes, refuse `\r` soup, strip only single `\r` before `\n`.
	buf: [512]u8
	cont_soup: [103]u8
	for i in 0 ..< 100 {
		cont_soup[i] = 0x80
	}
	cont_soup[100], cont_soup[101], cont_soup[102] = 'a', 'b', 'c'
	_, ok_cont := tape.error_snippet(buf[:], cont_soup[:], 100, 16)
	testing.expect(t, !ok_cont)

	cr_soup: [101]u8
	for i in 0 ..< 100 {
		cr_soup[i] = '\r'
	}
	cr_soup[100] = 'a'
	_, ok_cr := tape.error_snippet(buf[:], cr_soup[:], 0, 16)
	testing.expect(t, !ok_cr)

	dbl_cr := transmute([]u8)string("abc\r\r\n")
	s_dcr, ok_dcr := tape.error_snippet(buf[:], dbl_cr, 0)
	testing.expect(t, ok_dcr)
	testing.expect_value(t, s_dcr, "  abc?\n  ^\n")

	tiny6: [6]u8
	_, ok_tiny6 := tape.error_snippet(tiny6[:], transmute([]u8)string("a"), 0)
	testing.expect(t, !ok_tiny6)

	// `error_message`: distinct `Allocator_Error` messages and unclamped `.Binary` offset when `src == nil`.
	testing.expect_value(t, tape.error_message(buf[:], runtime.Allocator_Error.None, nil), "")
	testing.expect_value(t, tape.error_message(buf[:], runtime.Allocator_Error.Out_Of_Memory, nil), "Out of memory")
	testing.expect(t, tape.error_message(buf[:], runtime.Allocator_Error.Invalid_Argument, nil) != "Out of memory")
	testing.expect(t, tape.error_message(buf[:], runtime.Allocator_Error.Invalid_Pointer, nil) != "Out of memory")
	testing.expect(t, tape.error_message(buf[:], runtime.Allocator_Error.Mode_Not_Implemented, nil) != "Out of memory")
	testing.expect_value(t, tape.error_message(buf[:], tape.Fault{at = 42, kind = .Bad_Char}, nil, &bin_fmt), "byte 42: Unexpected character")

	// Fault with NO_BYTE omits line:col prefix.
	msg := tape.error_message(buf[:], tape.Fault{at = tape.NO_BYTE, kind = .Bad_Char}, transmute([]u8)string("abc"))
	testing.expect_value(t, msg, "Unexpected character")

	// Multi-byte control_char uses "byte 0x.." instead of "U+00.."; ASCII keeps "U+00..".
	rules := tape.Rules {
		format = "yaml",
		details = {
			1 = {code = "control_char", message = "Character not allowed"},
		},
	}
	ascii_src := []u8{0x01}
	testing.expect_value(t, tape.error_message(buf[:], tape.Fault{at = 0, rules = &rules, kind = .Bad_Char, detail = 1}, ascii_src), "1:1: Character not allowed U+0001")
	mb_src := []u8{0xC2, 0x80}
	testing.expect_value(t, tape.error_message(buf[:], tape.Fault{at = 0, rules = &rules, kind = .Bad_Char, detail = 1}, mb_src), "1:1: Character not allowed byte 0xC2")

	// Out-of-range enum kinds & Budget_Kind.None do not panic or return empty string.
	testing.expect_value(t, tape.error_message(buf[:], tape.Exceeded{at = tape.NO_BYTE, kind = .None}, nil), "Exceeds limit")
	testing.expect_value(t, tape.error_message(buf[:], tape.Exceeded{at = tape.NO_BYTE, kind = tape.Budget_Kind(99)}, nil), "Exceeds limit")
	testing.expect_value(t, tape.fault_rule(tape.Fault{kind = tape.Fault_Kind(99)}).code, "none")

	// default_expansion overflow safety.
	testing.expect_value(t, tape.default_expansion(0), u64(1 << 20))
	testing.expect_value(t, tape.default_expansion(max(u64)), max(u64))
}

@(test)
token_fact_and_read_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// `is_text_key` & `is_doc_text_key`: bit-11 collision with `.Number` keys and `.Styles` (YAML/TOML) keys.
	num_key := tape.Token{kind = .Number, role = .Key, spelling = tape.number_spelling(0, 1, 4)} // 4 << 9 == 1 << 11
	testing.expect(t, !tape.is_text_key(num_key))
	str_key := tape.Token{kind = .String, role = .Key, spelling = tape.text_style_bits(.Single)} // 1 << 11 == SPELLING_TEXT_KEY
	testing.expect(t, tape.is_text_key(str_key))
	styled_doc := tape.Document{flags = {.Styles}}
	testing.expect(t, !tape.is_doc_text_key(&styled_doc, str_key))
	non_markup_doc := tape.Document{format = &TWICE}
	testing.expect(t, !tape.is_doc_text_key(&non_markup_doc, str_key))
	markup_fmt := tape.Format{name = "markup", facts = {.Attribute}}
	markup_doc := tape.Document{format = &markup_fmt}
	testing.expect(t, tape.is_doc_text_key(&markup_doc, str_key))
	plain_doc := tape.Document{}
	testing.expect(t, tape.is_doc_text_key(&plain_doc, str_key))
	testing.expect(t, !tape.is_doc_text_key(nil, str_key))

	// `key_word` bijection past `max(u32)`, `number_spelling` kind mask, `number_respell` trailing junk.
	testing.expect(t, tape.key_word(3) != tape.key_word((u64(1) << 32) | 3))
	testing.expect(t, tape.key_word(3) != tape.key_word((u64(0x105) << 32) | 3))
	testing.expect_value(t, tape.number_spelling(0xFF, 2, 3), tape.number_spelling(0xF, 2, 3))
	testing.expect_value(t, tape.number_respell(nil, 0, 0), u16(0))
	testing.expect_value(t, tape.number_respell(transmute([]u8)string("12"), 1, 5), u16(0))
	testing.expect_value(t, tape.number_respell(transmute([]u8)string("123abc"), 0, 6), u16(0))
	testing.expect_value(t, tape.number_respell(transmute([]u8)string("123.45e6"), 0, 8), tape.number_spelling(0, 3, 2) | tape.NUMBER_EXP)

	// `attribute_fact`, `attribute_token`, `attribute` bounds / `.Held` miss, `fact_number(nil)`.
	_, af_bad := tape.attribute_fact(0, 0, 10, 5)
	testing.expect(t, !af_bad)
	_, at_neg := tape.attribute_token(0, 5, -1)
	testing.expect(t, !at_neg)
	_, at_oob := tape.attribute_token(0, 5, 10)
	testing.expect(t, !at_oob)
	held_empty := tape.Document{flags = {.Held}}
	an, av := tape.attribute(&held_empty, {lo = 0, n = 5, spelling = 3, kind = .Attribute})
	testing.expect(t, an.n == 0 && av.n == 0)
	_, fn_nil := tape.fact_number(nil, {kind = .Tag_Number, marks = {.Wide}})
	testing.expect(t, !fn_nil)

	// `number_form` zeroes digit/exp/point fields when `NUMBER_TEXT` is set (e.g. quoted YAML number with `TEXT_STYLE`).
	qnum_nodes := [1]tape.Node{{kind = .Number, role = .Value, spelling = tape.NUMBER_TEXT | tape.text_style_bits(.Double)}}
	qnum_doc := tape.Document{nodes = qnum_nodes[:], flags = {.Styles}}
	nf, nf_ok := tape.number_form(&qnum_doc, 0)
	testing.expect(t, nf_ok && nf == {kind = u8(tape.NUMBER_TEXT)})

	// `markup_content` decodes `.Binary` `.Number` nodes instead of copying raw wire bytes.
	bin_dec_fmt := tape.Format{
		name = "bin-num",
		caps = {.Binary},
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return 8 },
		decode = proc "contextless" (s: []u8, tok: tape.Node, b: []u8, _: ^tape.Format_Ext) -> (string, bool) {
			if len(b) < 2 || tok.n != 1 || s[tok.lo] != 0x2A {
				return "", false
			}
			b[0], b[1] = '4', '2'
			return string(b[:2]), true
		},
	}
	bin_nodes := [1]tape.Node{{lo = 0, n = 1, kind = .Number, role = .Value}}
	bin_doc := tape.Document{src = []u8{0x2A}, nodes = bin_nodes[:], format = &bin_dec_fmt}
	mc, mc_ok := tape.markup_content(&bin_doc, 0, alloc)
	testing.expect(t, mc_ok && mc == "42")
	delete(mc, alloc)

	// Cold readers on empty `Document{}`, nil format, and `.Held` with `ext == nil`.
	empty_doc := tape.Document{}
	buf: [16]u8
	testing.expect_value(t, tape.text_room(&empty_doc, tape.ROOT), 0)
	kr_s, kr_e := tape.key_raw(&empty_doc, tape.ROOT)
	testing.expect(t, kr_s == nil && !kr_e)
	_, nf_e := tape.number_form(&empty_doc, tape.NO_NODE)
	testing.expect(t, !nf_e)
	_, _, _, ne_e := tape.number_exact(&empty_doc, tape.NO_NODE)
	testing.expect(t, !ne_e)
	_, ta_e := tape.text_is_ascii(&empty_doc, tape.ROOT, buf[:])
	testing.expect(t, !ta_e)
	_, nn_nil := tape.node_number(nil, transmute([]u8)string("1"), scalar(0, 1, .Number))
	testing.expect(t, !nn_nil)
	_, ntr_nil := tape.node_text_read(nil, transmute([]u8)string("a"), scalar(0, 1, .String, .Value, tape.SPELLING_DECODE), alloc)
	testing.expect(t, !ntr_nil)

	held_nodes := [2]tape.Node{scalar(4, 2, .String), scalar(4, 1, .Number)}
	held_doc := tape.Document{nodes = held_nodes[:], flags = {.Held}, format = &TWICE}
	_, ht_ok := tape.node_text(&held_doc, 0, buf[:])
	testing.expect(t, !ht_ok)
	_, hn_ok := tape.node_number(&held_doc, 1)
	testing.expect(t, !hn_ok)

	// `shrink_string` fallback under a sized non-resizing allocator frees exact bytes allocated.
	nr := testkit.Sized_Alloc{backing = alloc, no_resize = true}
	nr_alloc := testkit.sized_allocator(&nr)
	mc_nr, mc_nr_ok := tape.markup_content(&bin_doc, 0, nr_alloc)
	testing.expect(t, mc_nr_ok && mc_nr == "42")
	delete(mc_nr, nr_alloc)
	testing.expect_value(t, nr.held, 0)
}

@(test)
origin_spans_place_rebase_and_doc_size :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Document MUST stay 120 bytes on 64-bit targets.
	when size_of(rawptr) == 8 {
		testing.expect_value(t, size_of(tape.Document), 120)
	}

	// Empty spans & NO_BYTE return empty Place.
	testing.expect(t, !tape.origin_map_place(nil, nil, 0).ok)
	spans := [?]tape.Origin_Span{
		// Decoded "café\nworld":
		// [0..5) = "café" (5 UTF-8 bytes, 4 codepoints) starting at source byte 10, line 2, col 5.
		{dec_lo = 0, byte = 10, line = 2, col = 5, fixed = false},
		// [5..6) = "\n" decoded from `\n` escape at source byte 15, line 2, col 9.
		{dec_lo = 5, byte = 15, line = 2, col = 9, fixed = true},
		// [6..11) = "world" starting at source byte 17, line 2, col 11.
		{dec_lo = 6, byte = 17, line = 2, col = 11, fixed = false},
	}
	dec := transmute([]u8)string("café\nworld")
	testing.expect(t, !tape.origin_map_place(spans[:], dec, tape.NO_BYTE).ok)

	// Direct `origin_map_place`: ASCII, UTF-8 multi-byte, fixed escape, and post-escape run.
	testing.expect_value(t, tape.origin_map_place(spans[:], dec, 0), tape.Place{byte = 10, line = 2, col = 5, ok = true})
	testing.expect_value(t, tape.origin_map_place(spans[:], dec, 3), tape.Place{byte = 13, line = 2, col = 8, ok = true})
	// Byte 5 is after 2-byte 'é' (1 codepoint), hitting the fixed `\n` span.
	testing.expect_value(t, tape.origin_map_place(spans[:], dec, 5), tape.Place{byte = 15, line = 2, col = 9, ok = true})
	testing.expect_value(t, tape.origin_map_place(spans[:], dec, 6), tape.Place{byte = 17, line = 2, col = 11, ok = true})
	testing.expect_value(t, tape.origin_map_place(spans[:], dec, 9), tape.Place{byte = 20, line = 2, col = 14, ok = true})

	// Multi-byte fixed escape (e.g. `\uD83D\uDE00` -> 4-byte emoji) maps every interior byte to escape start.
	emoji_spans := [?]tape.Origin_Span{
		{dec_lo = 0, byte = 1, line = 1, col = 2, fixed = true},
		{dec_lo = 4, byte = 13, line = 1, col = 14, fixed = false},
	}
	emoji_dec := transmute([]u8)string("😀ok")
	for k in u64(0) ..< 4 {
		testing.expect_value(t, tape.origin_map_place(emoji_spans[:], emoji_dec, k), tape.Place{byte = 1, line = 1, col = 2, ok = true})
	}
	testing.expect_value(t, tape.origin_map_place(emoji_spans[:], emoji_dec, 4), tape.Place{byte = 13, line = 1, col = 14, ok = true})
	testing.expect_value(t, tape.origin_map_place(emoji_spans[:], emoji_dec, 5), tape.Place{byte = 14, line = 1, col = 15, ok = true})

	// `place_at` uses `doc.ext.origin_spans`, and `clone_document` / `destroy_document` preserve and free it cleanly.
	ext, eerr := tape.ext_make({origin = {byte = 10, line = 1, col = 4}, origin_spans = spans[:]}, alloc)
	testing.expect_value(t, eerr, nil)
	src_copy := make([]u8, len(dec), alloc)
	copy(src_copy, dec)
	nodes := make([]tape.Node, 1, alloc)
	nodes[0] = scalar(6, 5, .String)
	doc := tape.Document{
		src       = src_copy,
		nodes     = nodes,
		ext       = ext,
		flags     = {.Owns_Src},
		allocator = alloc,
	}
	defer tape.destroy_document(&doc)

	testing.expect_value(t, tape.place_at(&doc, nil, 0), tape.Place{byte = 10, line = 2, col = 5, ok = true})
	testing.expect_value(t, tape.place_at(&doc, nil, 5), tape.Place{byte = 15, line = 2, col = 9, ok = true})
	testing.expect_value(t, tape.place_at(&doc, nil, 6), tape.Place{byte = 17, line = 2, col = 11, ok = true})
	testing.expect_value(t, tape.node_place(&doc, nil, 0), tape.Place{byte = 17, line = 2, col = 11, ok = true})

	cloned, cerr := tape.clone_document(&doc, alloc)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy_document(&cloned)
	testing.expect(t, cloned.ext != nil && len(cloned.ext.origin_spans) == len(spans))
	testing.expect_value(t, tape.place_at(&cloned, nil, 8), tape.Place{byte = 19, line = 2, col = 13, ok = true})

	// Binary/held documents zero line/col even when `origin_spans` is set.
	bin_fmt := tape.Format{name = "bin", caps = {.Binary}}
	bin_doc := tape.Document{src = dec, ext = ext, format = &bin_fmt}
	testing.expect_value(t, tape.place_at(&bin_doc, nil, 8), tape.Place{byte = 19, line = 0, col = 0, ok = true})

	// `rebase_origin_spans` over subslice `[3, 9)` ("é\nwor") agrees with `origin_map_place` at every offset.
	rebased, rerr := tape.rebase_origin_spans(spans[:], dec, 3, 9, alloc)
	testing.expect_value(t, rerr, nil)
	defer delete(rebased, alloc)
	sub := dec[3:9]
	for off in u64(0) ..= u64(len(sub)) {
		testing.expect_value(t, tape.origin_map_place(rebased, sub, off), tape.origin_map_place(spans[:], dec, 3 + off))
	}
}
