package encoding_tests

import "base:runtime"
import "core:testing"
import "stury:lib/base/encoding"
import testkit "stury:testkit/util"

@(test)
encoding_parse_and_names :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		input: string,
		want:  encoding.Encoding,
	}
	cases := [?]Case {
		{"auto",         .Auto},
		{"AUTO",         .Auto},
		{"utf-8",        .Utf_8},
		{"utf8",         .Utf_8},
		{"UTF_8",        .Utf_8},
		{"utf-16",       .Utf_16},
		{"utf16",        .Utf_16},
		{"utf-16le",     .Utf_16_Le},
		{"UTF-16-LE",    .Utf_16_Le},
		{"utf16_le",     .Utf_16_Le},
		{"utf-16be",     .Utf_16_Be},
		{"UTF-16-BE",    .Utf_16_Be},
		{"utf-32",       .Utf_32},
		{"utf-32le",     .Utf_32_Le},
		{"utf-32be",     .Utf_32_Be},
		{"latin1",       .Latin1},
		{"latin-1",      .Latin1},
		{"ISO-8859-1",   .Latin1},
		{"iso_8859_1",   .Latin1},
		{"windows-1252", .Windows_1252},
		{"cp1252",       .Windows_1252},
		{"CP-1252",      .Windows_1252},
		{"win1252",      .Windows_1252},
	}
	for c in cases {
		got, ok := encoding.parse_encoding(c.input)
		testing.expectf(t, ok, "expected parse_encoding(%q) to succeed", c.input)
		testing.expect_value(t, got, c.want)
	}

	for bad in ([?]string{"", "---", " \t\r\n", "shift_jis", "ebcdic", "utf-7", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}) {
		_, ok := encoding.parse_encoding(bad)
		testing.expectf(t, !ok, "expected parse_encoding(%q) to fail", bad)
	}

	// Whitespace including CR/LF is ignored.
	ws_enc, ws_ok := encoding.parse_encoding(" \tutf-8\r\n")
	testing.expect(t, ws_ok)
	testing.expect_value(t, ws_enc, encoding.Encoding.Utf_8)

	Name_Case :: struct {
		enc:  encoding.Encoding,
		want: string,
	}
	name_cases := [?]Name_Case {
		{.Auto,         "auto"},
		{.Utf_8,        "utf-8"},
		{.Utf_16,       "utf-16"},
		{.Utf_16_Le,    "utf-16le"},
		{.Utf_16_Be,    "utf-16be"},
		{.Utf_32,       "utf-32"},
		{.Utf_32_Le,    "utf-32le"},
		{.Utf_32_Be,    "utf-32be"},
		{.Latin1,       "latin1"},
		{.Windows_1252, "windows-1252"},
		{encoding.Encoding(255), "unknown"},
	}
	for nc in name_cases {
		testing.expect_value(t, encoding.encoding_name(nc.enc), nc.want)
	}
}

@(test)
encoding_detect_bom_precedence :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// UTF-32 LE BOM starts with FF FE 00 00, which shares the FF FE prefix of UTF-16 LE.
	// Precedence MUST choose UTF-32 LE before UTF-16 LE.
	utf32_le := [?]u8{0xFF, 0xFE, 0x00, 0x00, 'A', 0, 0, 0}
	enc, n := encoding.detect_bom(utf32_le[:])
	testing.expect_value(t, enc, encoding.Encoding.Utf_32_Le)
	testing.expect_value(t, n, 4)

	utf32_be := [?]u8{0x00, 0x00, 0xFE, 0xFF, 0, 0, 0, 'A'}
	enc, n = encoding.detect_bom(utf32_be[:])
	testing.expect_value(t, enc, encoding.Encoding.Utf_32_Be)
	testing.expect_value(t, n, 4)

	utf8_bom := [?]u8{0xEF, 0xBB, 0xBF, '{', '}'}
	enc, n = encoding.detect_bom(utf8_bom[:])
	testing.expect_value(t, enc, encoding.Encoding.Utf_8)
	testing.expect_value(t, n, 3)

	utf16_le := [?]u8{0xFF, 0xFE, 'A', 0x00}
	enc, n = encoding.detect_bom(utf16_le[:])
	testing.expect_value(t, enc, encoding.Encoding.Utf_16_Le)
	testing.expect_value(t, n, 2)

	utf16_be := [?]u8{0xFE, 0xFF, 0x00, 'A'}
	enc, n = encoding.detect_bom(utf16_be[:])
	testing.expect_value(t, enc, encoding.Encoding.Utf_16_Be)
	testing.expect_value(t, n, 2)

	plain := [?]u8{'{', '}'}
	enc, n = encoding.detect_bom(plain[:])
	testing.expect_value(t, enc, encoding.Encoding.Auto)
	testing.expect_value(t, n, 0)
}

@(test)
encoding_utf8_zero_copy_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Valid UTF-8 -> zero-copy (owned == false).
	valid := transmute([]u8)string("hello café 🚀!")
	out, det, owned, err := encoding.transcode_to_utf8(valid, .Auto)
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect_value(t, det, encoding.Encoding.Utf_8)
	testing.expect(t, !owned)
	testing.expect_value(t, string(out), "hello café 🚀!")

	// UTF-8 BOM stripped zero-copy.
	bom_src := [?]u8{0xEF, 0xBB, 0xBF, 'o', 'k'}
	out, det, owned, err = encoding.transcode_to_utf8(bom_src[:], .Auto)
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect_value(t, det, encoding.Encoding.Utf_8)
	testing.expect(t, !owned)
	testing.expect_value(t, string(out), "ok")

	// Invalid UTF-8 strict reports exact byte offset.
	bad := [?]u8{'a', 'b', 'c', 0xFF, 'd'}
	_, _, owned, err = encoding.transcode_to_utf8(bad[:], .Utf_8)
	testing.expect(t, !owned)
	testing.expect_value(t, err.kind, encoding.Error_Kind.Invalid_Sequence)
	testing.expect_value(t, err.offset, 3)

	// Truncated UTF-8 sequence.
	trunc := [?]u8{'a', 0xE2, 0x82}
	_, _, owned, err = encoding.transcode_to_utf8(trunc[:], .Utf_8)
	testing.expect(t, !owned)
	testing.expect_value(t, err.kind, encoding.Error_Kind.Truncated_Sequence)
	testing.expect_value(t, err.offset, 1)

	// Overlong and surrogate rejected.
	overlong := [?]u8{0xC0, 0xAF}
	_, _, _, err = encoding.transcode_to_utf8(overlong[:], .Utf_8)
	testing.expect_value(t, err.kind, encoding.Error_Kind.Invalid_Sequence)
	testing.expect_value(t, err.offset, 0)

	surrogate := [?]u8{0xED, 0xA0, 0x80}
	_, _, _, err = encoding.transcode_to_utf8(surrogate[:], .Utf_8)
	testing.expect_value(t, err.kind, encoding.Error_Kind.Invalid_Sequence)
	testing.expect_value(t, err.offset, 0)

	// Lossy replacement emits U+FFFD.
	out, det, owned, err = encoding.transcode_to_utf8(bad[:], .Utf_8, {replace_invalid = true})
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect(t, owned)
	defer delete(out)
	testing.expect_value(t, string(out), "abc\uFFFDd")
}

@(test)
encoding_utf16_and_utf32_transcode :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// UTF-16 LE with BOM + ASCII + BMP (€ = U+20AC) + surrogate pair (🚀 = U+1F680 = D83D DE80).
	u16le := [?]u8{
		0xFF, 0xFE,
		'h', 0x00, 'i', 0x00,
		0xAC, 0x20,
		0x3D, 0xD8, 0x80, 0xDE,
	}
	out, det, owned, err := encoding.transcode_to_utf8(u16le[:], .Auto)
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect_value(t, det, encoding.Encoding.Utf_16_Le)
	testing.expect(t, owned)
	testing.expect_value(t, string(out), "hi€🚀")
	delete(out)

	// UTF-16 BE with BOM.
	u16be := [?]u8{
		0xFE, 0xFF,
		0x00, 'O', 0x00, 'K',
		0xD8, 0x3D, 0xDE, 0x80,
	}
	out, det, owned, err = encoding.transcode_to_utf8(u16be[:], .Utf_16)
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect_value(t, det, encoding.Encoding.Utf_16_Be)
	testing.expect(t, owned)
	testing.expect_value(t, string(out), "OK🚀")
	delete(out)

	// Lone high surrogate strict vs replace.
	bad_u16 := [?]u8{0x00, 'A', 0xD8, 0x00, 0x00, 'B'}
	_, _, _, err = encoding.transcode_to_utf8(bad_u16[:], .Utf_16_Be)
	testing.expect_value(t, err.kind, encoding.Error_Kind.Invalid_Sequence)
	testing.expect_value(t, err.offset, 2)

	out, _, owned, err = encoding.transcode_to_utf8(bad_u16[:], .Utf_16_Be, {replace_invalid = true})
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect(t, owned)
	testing.expect_value(t, string(out), "A\uFFFDB")
	delete(out)

	// Truncated trailing byte in UTF-16.
	odd_u16 := [?]u8{'A', 0x00, 'B'}
	_, _, _, err = encoding.transcode_to_utf8(odd_u16[:], .Utf_16_Le)
	testing.expect_value(t, err.kind, encoding.Error_Kind.Truncated_Sequence)
	testing.expect_value(t, err.offset, 2)

	// UTF-32 LE with BOM + 🚀.
	u32le := [?]u8{
		0xFF, 0xFE, 0x00, 0x00,
		'X', 0x00, 0x00, 0x00,
		0x80, 0xF6, 0x01, 0x00,
	}
	out, det, owned, err = encoding.transcode_to_utf8(u32le[:], .Auto)
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect_value(t, det, encoding.Encoding.Utf_32_Le)
	testing.expect(t, owned)
	testing.expect_value(t, string(out), "X🚀")
	delete(out)

	// UTF-32 BE with invalid codepoint > 0x10FFFF.
	bad_u32 := [?]u8{0x00, 0x11, 0x00, 0x00}
	_, _, _, err = encoding.transcode_to_utf8(bad_u32[:], .Utf_32_Be)
	testing.expect_value(t, err.kind, encoding.Error_Kind.Invalid_Sequence)
	testing.expect_value(t, err.offset, 0)

	out, _, owned, err = encoding.transcode_to_utf8(bad_u32[:], .Utf_32_Be, {replace_invalid = true})
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect(t, owned)
	testing.expect_value(t, string(out), "\uFFFD")
	delete(out)
}

@(test)
encoding_latin1_windows1252_and_limits :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Pure ASCII -> zero-copy for both Latin1 and Windows-1252.
	ascii := transmute([]u8)string("plain ascii 0123456789")
	out, _, owned, err := encoding.transcode_to_utf8(ascii, .Latin1)
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect(t, !owned)
	testing.expect_value(t, string(out), "plain ascii 0123456789")

	// Latin1 high bytes.
	l1 := [?]u8{'c', 'a', 'f', 0xE9, ' ', 0xA3}
	out, _, owned, err = encoding.transcode_to_utf8(l1[:], .Latin1)
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect(t, owned)
	testing.expect_value(t, string(out), "café £")
	delete(out)

	// Windows-1252 C1 range (€ = 0x80, em-dash = 0x97, ™ = 0x99, Ÿ = 0x9F).
	cp := [?]u8{0x80, '1', '0', 0x97, 0x99, 0x9F}
	out, _, owned, err = encoding.transcode_to_utf8(cp[:], .Windows_1252)
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect(t, owned)
	testing.expect_value(t, string(out), "€10—™Ÿ")
	delete(out)

	// Windows-1252 undefined byte (0x81) strict vs replace.
	cp_bad := [?]u8{'a', 0x81, 'b'}
	_, _, _, err = encoding.transcode_to_utf8(cp_bad[:], .Windows_1252)
	testing.expect_value(t, err.kind, encoding.Error_Kind.Invalid_Sequence)
	testing.expect_value(t, err.offset, 1)

	out, _, owned, err = encoding.transcode_to_utf8(cp_bad[:], .Windows_1252, {replace_invalid = true})
	testing.expect_value(t, err.kind, encoding.Error_Kind.None)
	testing.expect(t, owned)
	testing.expect_value(t, string(out), "a\uFFFDb")
	delete(out)

	// max_output_bytes enforced (2-byte UTF-8 expansion from Latin1).
	_, _, owned, err = encoding.transcode_to_utf8(l1[:], .Latin1, {max_output_bytes = 5})
	testing.expect(t, !owned)
	testing.expect_value(t, err.kind, encoding.Error_Kind.Output_Limit_Exceeded)
}

@(test)
encoding_regression_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. All 5 undefined Windows-1252 bytes rejected in strict mode and replaced in lossy mode.
	for bad_b in ([?]u8{0x81, 0x8D, 0x8F, 0x90, 0x9D}) {
		src := [?]u8{'x', bad_b, 'y'}
		_, _, _, err := encoding.transcode_to_utf8(src[:], .Windows_1252)
		testing.expect_value(t, err.kind, encoding.Error_Kind.Invalid_Sequence)
		testing.expect_value(t, err.offset, 1)

		out, _, owned, rerr := encoding.transcode_to_utf8(src[:], .Windows_1252, {replace_invalid = true})
		testing.expect_value(t, rerr.kind, encoding.Error_Kind.None)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "x\uFFFDy")
		delete(out)
	}

	// 2. UTF-16 lone low surrogate, high surrogate at EOF, and [high, high, low] resync.
	{
		lone_lo := [?]u8{0x00, 0xDC}
		_, _, _, e1 := encoding.transcode_to_utf8(lone_lo[:], .Utf_16_Le)
		testing.expect_value(t, e1.kind, encoding.Error_Kind.Invalid_Sequence)

		hi_eof := [?]u8{0x3D, 0xD8}
		_, _, _, e2 := encoding.transcode_to_utf8(hi_eof[:], .Utf_16_Le)
		testing.expect_value(t, e2.kind, encoding.Error_Kind.Truncated_Sequence)

		resync := [?]u8{0x00, 0xD8, 0x3D, 0xD8, 0x80, 0xDE}
		out, _, owned, e3 := encoding.transcode_to_utf8(resync[:], .Utf_16_Le, {replace_invalid = true})
		testing.expect_value(t, e3.kind, encoding.Error_Kind.None)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "\uFFFD🚀")
		delete(out)
	}

	// 3. UTF-32 surrogate code point (U+D800) rejected / replaced.
	{
		u32_surr := [?]u8{0x00, 0xD8, 0x00, 0x00}
		_, _, _, err := encoding.transcode_to_utf8(u32_surr[:], .Utf_32_Le)
		testing.expect_value(t, err.kind, encoding.Error_Kind.Invalid_Sequence)

		out, _, owned, rerr := encoding.transcode_to_utf8(u32_surr[:], .Utf_32_Le, {replace_invalid = true})
		testing.expect_value(t, rerr.kind, encoding.Error_Kind.None)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "\uFFFD")
		delete(out)
	}

	// 4. keep_bom = true preserves BOM across UTF-8 and UTF-16 LE.
	{
		bom8 := [?]u8{0xEF, 0xBB, 0xBF, 'a', 'b'}
		out8, _, owned8, e8 := encoding.transcode_to_utf8(bom8[:], .Auto, {keep_bom = true})
		testing.expect_value(t, e8.kind, encoding.Error_Kind.None)
		testing.expect(t, !owned8)
		testing.expect_value(t, len(out8), 5)

		bom16 := [?]u8{0xFF, 0xFE, 'A', 0x00}
		out16, _, owned16, e16 := encoding.transcode_to_utf8(bom16[:], .Auto, {keep_bom = true})
		testing.expect_value(t, e16.kind, encoding.Error_Kind.None)
		testing.expect(t, owned16)
		testing.expect_value(t, string(out16), "\uFEFFA")
		delete(out16)
	}

	// 5. SWAR fast scan across >= 32 ASCII bytes + multibyte + late invalid byte.
	{
		long_valid := transmute([]u8)string("0123456789abcdef0123456789abcdef_café_0123456789abcdef")
		out, _, owned, err := encoding.transcode_to_utf8(long_valid, .Utf_8)
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect(t, !owned)
		testing.expect_value(t, len(out), len(long_valid))

		late_bad := [?]u8{
			'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h',
			'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p',
			'q', 0xFF, 'r',
		}
		_, _, _, berr := encoding.transcode_to_utf8(late_bad[:], .Utf_8)
		testing.expect_value(t, berr.kind, encoding.Error_Kind.Invalid_Sequence)
		testing.expect_value(t, berr.offset, 17)
	}

	// 6. runtime.nil_allocator() returns .Out_Of_Memory (never silent empty output).
	{
		bad_utf8 := [?]u8{'a', 0xFF, 'b'}
		_, _, _, e1 := encoding.transcode_to_utf8(bad_utf8[:], .Utf_8, {replace_invalid = true}, runtime.nil_allocator())
		testing.expect_value(t, e1.kind, encoding.Error_Kind.Out_Of_Memory)

		u16 := [?]u8{'h', 0x00, 'i', 0x00}
		_, _, _, e2 := encoding.transcode_to_utf8(u16[:], .Utf_16_Le, {}, runtime.nil_allocator())
		testing.expect_value(t, e2.kind, encoding.Error_Kind.Out_Of_Memory)

		u32 := [?]u8{'X', 0x00, 0x00, 0x00}
		_, _, _, e3 := encoding.transcode_to_utf8(u32[:], .Utf_32_Le, {}, runtime.nil_allocator())
		testing.expect_value(t, e3.kind, encoding.Error_Kind.Out_Of_Memory)

		l1 := [?]u8{'c', 'a', 'f', 0xE9}
		_, _, _, e4 := encoding.transcode_to_utf8(l1[:], .Latin1, {}, runtime.nil_allocator())
		testing.expect_value(t, e4.kind, encoding.Error_Kind.Out_Of_Memory)

		cp := [?]u8{0x80, '1'}
		_, _, _, e5 := encoding.transcode_to_utf8(cp[:], .Windows_1252, {}, runtime.nil_allocator())
		testing.expect_value(t, e5.kind, encoding.Error_Kind.Out_Of_Memory)
	}
}

@(private = "file")
One_Shot_Allocator :: struct {
	backing: runtime.Allocator,
	budget:  int,
}

@(private = "file")
one_shot_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	s := (^One_Shot_Allocator)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if s.budget <= 0 {
			return nil, .Out_Of_Memory
		}
		s.budget -= 1
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
encoding_empty_bom_and_explicit_utf16_utf32 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty input is zero-copy (owned == false) across all encodings, even under nil_allocator.
	Empty_Case :: struct {
		enc:  encoding.Encoding,
		want: encoding.Encoding,
	}
	empty_cases := [?]Empty_Case {
		{.Auto,         .Utf_8},
		{.Utf_8,        .Utf_8},
		{.Utf_16,       .Utf_16_Be},
		{.Utf_16_Le,    .Utf_16_Le},
		{.Utf_16_Be,    .Utf_16_Be},
		{.Utf_32,       .Utf_32_Be},
		{.Utf_32_Le,    .Utf_32_Le},
		{.Utf_32_Be,    .Utf_32_Be},
		{.Latin1,       .Latin1},
		{.Windows_1252, .Windows_1252},
	}
	for c in empty_cases {
		for keep in ([?]bool{false, true}) {
			out, det, owned, err := encoding.transcode_to_utf8(nil, c.enc, {keep_bom = keep}, runtime.nil_allocator())
			testing.expect_value(t, err.kind, encoding.Error_Kind.None)
			testing.expect_value(t, det, c.want)
			testing.expect(t, !owned)
			testing.expect_value(t, len(out), 0)
		}
	}

	// 2. BOM-only inputs: keep_bom = false -> zero-copy empty under nil_allocator; keep_bom = true -> U+FEFF.
	Bom_Case :: struct {
		bytes:          []u8,
		enc:            encoding.Encoding,
		want_det:       encoding.Encoding,
		keep_bom_owned: bool,
	}
	bom_u8 := [?]u8{0xEF, 0xBB, 0xBF}
	bom_u16le := [?]u8{0xFF, 0xFE}
	bom_u16be := [?]u8{0xFE, 0xFF}
	bom_u32le := [?]u8{0xFF, 0xFE, 0x00, 0x00}
	bom_u32be := [?]u8{0x00, 0x00, 0xFE, 0xFF}
	bom_cases := [?]Bom_Case {
		{bom_u8[:],    .Auto,      .Utf_8,     false},
		{bom_u8[:],    .Utf_8,     .Utf_8,     false},
		{bom_u16le[:], .Auto,      .Utf_16_Le, true},
		{bom_u16le[:], .Utf_16,    .Utf_16_Le, true},
		{bom_u16le[:], .Utf_16_Le, .Utf_16_Le, true},
		{bom_u16be[:], .Auto,      .Utf_16_Be, true},
		{bom_u16be[:], .Utf_16,    .Utf_16_Be, true},
		{bom_u16be[:], .Utf_16_Be, .Utf_16_Be, true},
		{bom_u32le[:], .Auto,      .Utf_32_Le, true},
		{bom_u32le[:], .Utf_32,    .Utf_32_Le, true},
		{bom_u32le[:], .Utf_32_Le, .Utf_32_Le, true},
		{bom_u32be[:], .Auto,      .Utf_32_Be, true},
		{bom_u32be[:], .Utf_32,    .Utf_32_Be, true},
		{bom_u32be[:], .Utf_32_Be, .Utf_32_Be, true},
	}
	for bc in bom_cases {
		out, det, owned, err := encoding.transcode_to_utf8(bc.bytes, bc.enc, {}, runtime.nil_allocator())
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect_value(t, det, bc.want_det)
		testing.expect(t, !owned)
		testing.expect_value(t, len(out), 0)

		kout, kdet, kowned, kerr := encoding.transcode_to_utf8(bc.bytes, bc.enc, {keep_bom = true})
		testing.expect_value(t, kerr.kind, encoding.Error_Kind.None)
		testing.expect_value(t, kdet, bc.want_det)
		testing.expect_value(t, kowned, bc.keep_bom_owned)
		testing.expect_value(t, string(kout), "\uFEFF")
		if kowned {
			delete(kout)
		}
	}

	// 3. Explicit .Utf_16 / .Utf_16_Le on FF FE 00 00 strips only 2 bytes and preserves U+0000.
	for enc in ([?]encoding.Encoding{.Utf_16, .Utf_16_Le}) {
		out, det, owned, err := encoding.transcode_to_utf8(bom_u32le[:], enc)
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect_value(t, det, encoding.Encoding.Utf_16_Le)
		testing.expect(t, owned)
		testing.expect_value(t, len(out), 1)
		testing.expect_value(t, out[0], u8(0))
		delete(out)
	}

	// 4. BOM-less .Utf_16 and .Utf_32 default to big-endian.
	{
		u16_be_nobom := [?]u8{0x00, 'H', 0x00, 'i'}
		out, det, owned, err := encoding.transcode_to_utf8(u16_be_nobom[:], .Utf_16)
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect_value(t, det, encoding.Encoding.Utf_16_Be)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "Hi")
		delete(out)

		u32_be_nobom := [?]u8{0x00, 0x00, 0x00, 'Z'}
		out, det, owned, err = encoding.transcode_to_utf8(u32_be_nobom[:], .Utf_32)
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect_value(t, det, encoding.Encoding.Utf_32_Be)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "Z")
		delete(out)
	}

	// 5. Opposite-endian BOM under explicit UTF-16LE / UTF-16BE is preserved as U+FFFE, not stripped.
	{
		be_bom_in_le := [?]u8{0xFE, 0xFF, 'A', 0x00}
		out, det, owned, err := encoding.transcode_to_utf8(be_bom_in_le[:], .Utf_16_Le)
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect_value(t, det, encoding.Encoding.Utf_16_Le)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "\uFFFEA")
		delete(out)

		le_bom_in_be := [?]u8{0xFF, 0xFE, 0x00, 'A'}
		out, det, owned, err = encoding.transcode_to_utf8(le_bom_in_be[:], .Utf_16_Be)
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect_value(t, det, encoding.Encoding.Utf_16_Be)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "\uFFFEA")
		delete(out)
	}
}

@(test)
encoding_malformed_subparts_and_utf32_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. UTF-16 3-byte [high_surrogate, odd_byte] in strict and lossy modes (LE and BE).
	{
		le_hi_odd := [?]u8{0x3D, 0xD8, 0x41}
		_, _, _, err := encoding.transcode_to_utf8(le_hi_odd[:], .Utf_16_Le)
		testing.expect_value(t, err.kind, encoding.Error_Kind.Truncated_Sequence)
		testing.expect_value(t, err.offset, 0)

		out, _, owned, rerr := encoding.transcode_to_utf8(le_hi_odd[:], .Utf_16_Le, {replace_invalid = true})
		testing.expect_value(t, rerr.kind, encoding.Error_Kind.None)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "\uFFFD\uFFFD")
		delete(out)

		be_hi_odd := [?]u8{0xD8, 0x3D, 0x41}
		_, _, _, berr := encoding.transcode_to_utf8(be_hi_odd[:], .Utf_16_Be)
		testing.expect_value(t, berr.kind, encoding.Error_Kind.Truncated_Sequence)
		testing.expect_value(t, berr.offset, 0)

		bout, _, bowned, brerr := encoding.transcode_to_utf8(be_hi_odd[:], .Utf_16_Be, {replace_invalid = true})
		testing.expect_value(t, brerr.kind, encoding.Error_Kind.None)
		testing.expect(t, bowned)
		testing.expect_value(t, string(bout), "\uFFFD\uFFFD")
		delete(bout)
	}

	// 2. UTF-32 trailing 1, 2, 3 bytes, 0xFFFFFFFF (high-bit), and max valid 0x0010FFFF.
	{
		full := [?]u8{'A', 0, 0, 0, 0x42, 0x00, 0x00}
		for tail_len in 1 ..= 3 {
			slice := full[:4 + tail_len]
			_, _, _, err := encoding.transcode_to_utf8(slice, .Utf_32_Le)
			testing.expect_value(t, err.kind, encoding.Error_Kind.Truncated_Sequence)
			testing.expect_value(t, err.offset, 4)

			out, _, owned, rerr := encoding.transcode_to_utf8(slice, .Utf_32_Le, {replace_invalid = true})
			testing.expect_value(t, rerr.kind, encoding.Error_Kind.None)
			testing.expect(t, owned)
			testing.expect_value(t, string(out), "A\uFFFD")
			delete(out)
		}

		all_ff := [?]u8{0xFF, 0xFF, 0xFF, 0xFF}
		for enc in ([?]encoding.Encoding{.Utf_32_Le, .Utf_32_Be}) {
			_, _, _, err := encoding.transcode_to_utf8(all_ff[:], enc)
			testing.expect_value(t, err.kind, encoding.Error_Kind.Invalid_Sequence)
			testing.expect_value(t, err.offset, 0)

			out, _, owned, rerr := encoding.transcode_to_utf8(all_ff[:], enc, {replace_invalid = true})
			testing.expect_value(t, rerr.kind, encoding.Error_Kind.None)
			testing.expect(t, owned)
			testing.expect_value(t, string(out), "\uFFFD")
			delete(out)
		}

		max_le := [?]u8{0xFF, 0xFF, 0x10, 0x00}
		out_le, _, owned_le, ele := encoding.transcode_to_utf8(max_le[:], .Utf_32_Le)
		testing.expect_value(t, ele.kind, encoding.Error_Kind.None)
		testing.expect(t, owned_le)
		testing.expect_value(t, string(out_le), "\U0010FFFF")
		delete(out_le)

		max_be := [?]u8{0x00, 0x10, 0xFF, 0xFF}
		out_be, _, owned_be, ebe := encoding.transcode_to_utf8(max_be[:], .Utf_32_Be)
		testing.expect_value(t, ebe.kind, encoding.Error_Kind.None)
		testing.expect(t, owned_be)
		testing.expect_value(t, string(out_be), "\U0010FFFF")
		delete(out_be)
	}

	// 3. UTF-8 multi-byte maximal-subpart lossy replacement.
	Subpart_Case :: struct {
		src:  []u8,
		want: string,
	}
	s_trunc := [?]u8{0xE2, 0x82}
	s_overlong := [?]u8{0xE0, 0x80, 0xAF}
	s_surr := [?]u8{0xED, 0xA0, 0x80}
	s_above := [?]u8{0xF4, 0x90, 0x80, 0x80}
	s_mixed := [?]u8{'x', 0xC3, 0xA9, 0xE2, 0x82, 'a', 'b', 'c', 0xF0, 0x9F, 0x9A, 0x80}
	subparts := [?]Subpart_Case {
		{s_trunc[:],    "\uFFFD"},
		{s_overlong[:], "\uFFFD\uFFFD\uFFFD"},
		{s_surr[:],     "\uFFFD\uFFFD\uFFFD"},
		{s_above[:],    "\uFFFD\uFFFD\uFFFD\uFFFD"},
		{s_mixed[:],    "xé\uFFFDabc🚀"},
	}
	for sc in subparts {
		out, _, owned, err := encoding.transcode_to_utf8(sc.src, .Utf_8, {replace_invalid = true})
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), sc.want)
		delete(out)
	}
}

@(test)
encoding_limits_and_partial_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Exact equality passes and limit-1 fails with exact byte offsets (including bulk ASCII runs).
	{
		// UTF-8 valid fast path with BOM.
		bom_abc := [?]u8{0xEF, 0xBB, 0xBF, 'a', 'b', 'c'}
		out, _, owned, err := encoding.transcode_to_utf8(bom_abc[:], .Utf_8, {max_output_bytes = 3})
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect(t, !owned)
		testing.expect_value(t, string(out), "abc")

		_, _, _, err = encoding.transcode_to_utf8(bom_abc[:], .Utf_8, {max_output_bytes = 2})
		testing.expect_value(t, err.kind, encoding.Error_Kind.Output_Limit_Exceeded)
		testing.expect_value(t, err.offset, 5)

		// UTF-8 lossy: prefix bulk copy and post-replacement bulk ASCII run report exact offsets.
		bad_run := [?]u8{'a', 'b', 0xFF, 'c', 'd', 'e'}
		// "ab" (2) + U+FFFD (3) + "cde" (3) = 8 bytes.
		out, _, owned, err = encoding.transcode_to_utf8(bad_run[:], .Utf_8, {replace_invalid = true, max_output_bytes = 8})
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "ab\uFFFDcde")
		delete(out)

		// Fails inside initial valid prefix at index 1 ('b').
		_, _, _, err = encoding.transcode_to_utf8(bad_run[:], .Utf_8, {replace_invalid = true, max_output_bytes = 1})
		testing.expect_value(t, err.kind, encoding.Error_Kind.Output_Limit_Exceeded)
		testing.expect_value(t, err.offset, 1)

		// Fails inside trailing ASCII run "cde" at index 4 ('d'): 2 + 3 + 1 = 6 allowed, 'd' is 7th byte.
		_, _, _, err = encoding.transcode_to_utf8(bad_run[:], .Utf_8, {replace_invalid = true, max_output_bytes = 6})
		testing.expect_value(t, err.kind, encoding.Error_Kind.Output_Limit_Exceeded)
		testing.expect_value(t, err.offset, 4)

		// UTF-16 exact boundary vs exceeded.
		u16 := [?]u8{'a', 0, 0xAC, 0x20} // "a€" = 4 UTF-8 bytes.
		out, _, owned, err = encoding.transcode_to_utf8(u16[:], .Utf_16_Le, {max_output_bytes = 4})
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "a€")
		delete(out)

		_, _, _, err = encoding.transcode_to_utf8(u16[:], .Utf_16_Le, {max_output_bytes = 3})
		testing.expect_value(t, err.kind, encoding.Error_Kind.Output_Limit_Exceeded)
		testing.expect_value(t, err.offset, 2)

		// UTF-32 exact boundary vs exceeded.
		u32 := [?]u8{'a', 0, 0, 0, 0x80, 0xF6, 0x01, 0x00} // "a🚀" = 5 UTF-8 bytes.
		out, _, owned, err = encoding.transcode_to_utf8(u32[:], .Utf_32_Le, {max_output_bytes = 5})
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "a🚀")
		delete(out)

		_, _, _, err = encoding.transcode_to_utf8(u32[:], .Utf_32_Le, {max_output_bytes = 4})
		testing.expect_value(t, err.kind, encoding.Error_Kind.Output_Limit_Exceeded)
		testing.expect_value(t, err.offset, 4)

		// Windows-1252: exact boundary + exact offset on bulk ASCII runs before and after C1 byte.
		cp := [?]u8{'a', 'b', 0x80, 'c', 'd', 'e'} // "ab" (2) + "€" (3) + "cde" (3) = 8 bytes.
		out, _, owned, err = encoding.transcode_to_utf8(cp[:], .Windows_1252, {max_output_bytes = 8})
		testing.expect_value(t, err.kind, encoding.Error_Kind.None)
		testing.expect(t, owned)
		testing.expect_value(t, string(out), "ab€cde")
		delete(out)

		// Initial ASCII prefix crossing limit at index 1 ('b').
		_, _, _, err = encoding.transcode_to_utf8(cp[:], .Windows_1252, {max_output_bytes = 1})
		testing.expect_value(t, err.kind, encoding.Error_Kind.Output_Limit_Exceeded)
		testing.expect_value(t, err.offset, 1)

		// Trailing ASCII run "cde" crossing limit at index 4 ('d').
		_, _, _, err = encoding.transcode_to_utf8(cp[:], .Windows_1252, {max_output_bytes = 6})
		testing.expect_value(t, err.kind, encoding.Error_Kind.Output_Limit_Exceeded)
		testing.expect_value(t, err.offset, 4)
	}

	// 2. Partial OOM: make_transcode_buf succeeds (alloc #1), growth during append fails (alloc #2);
	// defer delete(dst) must roll back with zero leaks under the test tracking allocator.
	{
		Oom_Case :: struct {
			src:  []u8,
			enc:  encoding.Encoding,
			opts: encoding.Options,
		}
		// Each input expands past its initial capacity estimate to force a second allocation.
		u8_bad := [16]u8{
			0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
			0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
		}
		u16_euro := [?]u8{0xAC, 0x20, 0xAC, 0x20, 0xAC, 0x20, 0xAC, 0x20}
		u32_emoji := [?]u8{0x80, 0xF6, 0x01, 0x00, 0x80, 0xF6, 0x01, 0x00}
		cp_euro := [?]u8{0x80, 0x80, 0x80, 0x80}
		cases := [?]Oom_Case {
			{u8_bad[:],    .Utf_8,        {replace_invalid = true}},
			{u16_euro[:],  .Utf_16_Le,    {}},
			{u32_emoji[:], .Utf_32_Le,    {}},
			{cp_euro[:],   .Windows_1252, {}},
		}
		for c in cases {
			state := One_Shot_Allocator{backing = context.allocator, budget = 1}
			alloc := runtime.Allocator{procedure = one_shot_alloc_proc, data = &state}
			_, _, owned, err := encoding.transcode_to_utf8(c.src, c.enc, c.opts, alloc)
			testing.expect(t, !owned)
			testing.expect_value(t, err.kind, encoding.Error_Kind.Out_Of_Memory)
			testing.expect_value(t, state.budget, 0)
		}
	}
}
