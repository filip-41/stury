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

	buf: [512]u8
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

	// UTF-8 scalar column in error_message, include_place=false, and Piece_Gap formatting.
	testing.expect_value(t, tape.error_message(buf[:], tape.Fault{at = 7, kind = .Bad_Char}, transmute([]u8)string(`{"é": @}`)), "1:7: Unexpected character")
	testing.expect_value(t, tape.error_message(buf[:], tape.Fault{at = 2, kind = .Bad_Char}, transmute([]u8)string("abc"), include_place = false), "Unexpected character")
	testing.expect(t, strings.contains(tape.error_message(buf[:], tape.Piece_Gap{from = 0, to = 4, keep = 2, at = 6}, nil), "0 to 4"))
}

@(test)
origin_spans_place_rebase_and_doc_size :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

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

	// Saturate u32 line/col on rebase past max(u32).
	sat_spans := [1]tape.Origin_Span{{dec_lo = 0, byte = 0, line = 1, col = max(u32), fixed = false}}
	sat_out, sat_err := tape.rebase_origin_spans(sat_spans[:], dec, 2, 4, alloc)
	testing.expect(t, sat_err == nil && sat_out[0].col == max(u32))
	delete(sat_out, alloc)
}
