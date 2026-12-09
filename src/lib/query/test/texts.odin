package query_test

import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

// The engine's operations on texts: base/hex encodings, UTF-8/grapheme handling, splitting, trimming, and JSON
// text writing. Each test checks the heap gave back every block.

@(private)
text_answer :: proc(x: ^Test_Heap, t: ^testing.T, v: query.Value, s: query.Status, loc := #caller_location) -> string {
	testing.expect(t, s == .Ok, loc = loc)
	defer query.release(&x.h, v)
	return as_json(&x.h, v)
}

@(test)
hex_and_base64url_read_back_what_they_wrote :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	v, s := query.encode_base(h, "?>?>", .Base64_Url, false)
	testing.expect_value(t, text_answer(&x, t, v, s), `"Pz4_Pg"`)
	for padded in ([]string{"Pz4_Pg", "Pz4_Pg=="}) {
		decoded, none, st := query.decode_base(h, padded, .Base64_Url)
		testing.expect_value(t, none, query.Decode_Fault.None)
		testing.expect_value(t, text_answer(&x, t, decoded, st), `"?>?>"`)
	}
	// A byte that is no UTF-8 is read as U+FFFD.
	fault: query.Decode_Fault
	v, fault, s = query.decode_base(h, "_w", .Base64_Url)
	testing.expect_value(t, text_answer(&x, t, v, s), `"�"`)
	hex, ok, st := query.decode_hex(h, "6A6b")
	testing.expect(t, ok)
	testing.expect_value(t, text_answer(&x, t, hex, st), `"jk"`)
	for bad in ([]string{"abc", "6", "zz"}) {
		_, ok, _ = query.decode_hex(h, bad)
		testing.expect(t, !ok, bad)
	}
}

@(test)
base_decoding_names_the_first_fault_jq_would :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text:  string,
		base:  query.Base,
		fault: query.Decode_Fault,
	}
	cases := [?]Case {
		{"", .Base64, .None},
		{"====", .Base64, .None},
		{"YQ", .Base64, .None},
		{"YQ=====", .Base64, .None},
		{"Y", .Base64, .Lone_Digit},
		{"YWJjZ", .Base64, .Lone_Digit},
		{"YWJj$", .Base64, .Bad_Digit},
		{"YW$jZ", .Base64, .Bad_Digit},
		{"YW=j", .Base64, .Bad_Digit},
		{"Pz4/Pg", .Base64, .None},
		{"Pz4/Pg", .Base64_Url, .Bad_Digit},
		{"Pz4_Pg", .Base64, .Bad_Digit},
		{"MY", .Base32, .None},
		{"MY======", .Base32, .None},
		{"MFRGG", .Base32, .None},
		{"M", .Base32, .Lone_Digit},
		{"MFR", .Base32, .Lone_Digit},
		{"MFRGGZ", .Base32, .Lone_Digit},
		{"MFRGGZ1", .Base32, .Bad_Digit},
		{"mfrgg", .Base32, .Bad_Digit},
		{"M1R", .Base32, .Bad_Digit},
	}
	for c in cases {
		v, fault, s := query.decode_base(h, c.text, c.base)
		testing.expect_value(t, fault, c.fault)
		if fault == .None {
			query.release(h, v)
		}
		testing.expect_value(t, s, query.Status.Ok)
	}
	v, fault, s := query.decode_base(h, "MFRGG===", .Base32)
	testing.expect_value(t, fault, query.Decode_Fault.None)
	testing.expect_value(t, text_answer(&x, t, v, s), `"abc"`)
	v, s = query.encode_base(h, "abc", .Base32, true)
	testing.expect_value(t, text_answer(&x, t, v, s), `"MFRGG==="`)
	v, s = query.encode_base(h, "abcd", .Base64, false)
	testing.expect_value(t, text_answer(&x, t, v, s), `"YWJjZA"`)
	v, s = query.encode_base(h, "", .Base64_Url, true)
	testing.expect_value(t, text_answer(&x, t, v, s), `""`)
}

@(test)
decoded_bytes_that_are_not_text_count_as_jq_counts_them :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	Case :: struct {
		text:    string,
		base:    query.Base,
		answer:  string,
	}
	cases := [?]Case {
		{"wIA=", .Base64, "\"\ufffd\ufffd\""},
		{"wYA=", .Base64, "\"\ufffd\ufffd\""},
		{"9YCAgA==", .Base64, "\"\ufffd\ufffd\ufffd\ufffd\""},
		{"8ICAgA==", .Base64, "\"\ufffd\""},
		{"4IA=", .Base64, "\"\ufffd\""},
		{"4kE=", .Base64, "\"\ufffd\""},
		{"4oIq", .Base64, "\"\ufffd*\""},
		{"7aCA", .Base64, "\"\ufffd\""},
		{"9JCAgA==", .Base64, "\"\ufffd\""},
		{"QfCfQQ==", .Base64, "\"A\ufffd\""},
		{"+IiAgIA=", .Base64, "\"\ufffd\ufffd\ufffd\ufffd\ufffd\""},
	}
	for c in cases {
		v, fault, s := query.decode_base(&x.h, c.text, c.base)
		testing.expect_value(t, fault, query.Decode_Fault.None)
		testing.expect_value(t, text_answer(&x, t, v, s), c.answer)
	}
}

// Fails the allocation numbered `fail_at` and no other.
@(private)
Stingy :: struct {
	inner:  mem.Allocator,
	fail_at: int,
	count:   int,
}

@(private)
stingy_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	a := (^Stingy)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		a.count += 1
		if a.count == a.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return a.inner.procedure(a.inner.data, mode, size, alignment, old, old_size, loc)
}

@(test)
text_of_decoded_bytes_is_whole_or_a_memory_error :: proc(t: ^testing.T) {
	util.deadline(t)
	for fail_at in 1 ..< 8 {
		x: Test_Heap
		heap_start(&x)
		stingy := Stingy{inner = mem.tracking_allocator(&x.track), fail_at = fail_at}
		query.heap_init(&x.h, mem.Allocator{stingy_proc, &stingy})
		v, fault, s := query.decode_base(&x.h, "oKCgoKCgoKCgoKCgoKCg", .Base64)
		if s == .Ok {
			testing.expect_value(t, fault, query.Decode_Fault.None)
			testing.expect_value(t, len(query.text_of(v)), 45)
			query.release(&x.h, v)
		} else {
			testing.expect_value(t, x.h.err.kind, query.Error_Kind.Memory)
			query.clear_error(&x.h)
		}
		heap_done(t, &x)
	}
}

@(test)
repeating_an_empty_text_returns_at_once :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	empty, st := query.text_value(&x.h, "")
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(&x.h, empty)
	v, s := query.text_repeat(&x.h, empty, 1 << 40)
	testing.expect_value(t, text_answer(&x, t, v, s), `""`)
}

@(test)
writing_json_gives_back_what_it_held_when_the_output_fails :: proc(t: ^testing.T) {
	util.deadline(t)
	for fail_at in 1 ..< 30 {
		x: Test_Heap
		heap_start(&x)
		root := read_text(t, &x.h, `{"a":[1,{"b":"x"}],"c":"y"}`)
		stingy := Stingy{inner = context.allocator, fail_at = fail_at}
		out := make([dynamic]u8, mem.Allocator{stingy_proc, &stingy})
		s := query.write_json(&x.h, &out, root, {indent = 2})
		if s != .Ok {
			query.clear_error(&x.h)
		}
		delete(out)
		query.release(&x.h, root)
		testing.expect_value(t, query.heap_live(&x.h), 0)
		heap_done(t, &x)
	}
}

@(test)
grapheme_clusters_count_slice_and_split :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Empty and plain ASCII.
	testing.expect_value(t, query.grapheme_count(""), 0)
	testing.expect_value(t, query.grapheme_count("hello"), 5)
	testing.expect_value(t, query.grapheme_slice("hello", 1, 4), "ell")
	testing.expect_value(t, query.grapheme_slice("hello", -2, 5), "lo")
	testing.expect_value(t, query.grapheme_slice("hello", 3, 2), "")
	testing.expect_value(t, query.grapheme_slice("hello", 0, 99), "hello")
	testing.expect_value(t, query.grapheme_slice("hello", min(int), 2), "he")

	// Text a document holds counts by its lead bytes, and any other text is validated first.
	LONG :: "\u00e9" + "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" + "\u65e5\u672c\u8a9e\U0001d11e"
	testing.expect_value(t, query.codepoint_count(LONG), 83)
	testing.expect_value(t, query.codepoint_count("\xE2\x82"), 1)
	testing.expect_value(t, query.codepoint_count("a\xF0\x9F\x98"), 2)
	{
		doc := read_text(t, h, `["", "abc", "\u00e9", "ab\u00e9", "` + LONG + `"]`)
		defer query.release(h, doc)
		for want, i in ([]int{0, 3, 1, 3, 83}) {
			s, _ := query.element(h, doc, i)
			testing.expect_value(t, query.codepoint_count_of(s), want)
			query.release(h, s)
		}
	}

	// Combining mark: "e\u0301" is 2 code points, 1 grapheme cluster.
	accented := "cafe\u0301"
	testing.expect_value(t, query.codepoint_count(accented), 5)
	testing.expect_value(t, query.grapheme_count(accented), 4)
	testing.expect_value(t, query.grapheme_slice(accented, 3, 4), "e\u0301")
	testing.expect_value(t, query.grapheme_slice(accented, -1, 4), "e\u0301")

	// ZWJ emoji sequence: family (7 code points, 1 grapheme cluster).
	FAMILY :: "👨‍👩‍👧‍👦"
	testing.expect_value(t, query.grapheme_count(FAMILY), 1)
	testing.expect_value(t, query.grapheme_count("a👨‍👩‍👧‍👦b"), 3)
	testing.expect_value(t, query.grapheme_slice("a👨‍👩‍👧‍👦b", 1, 2), FAMILY)

	// Regional indicator flags: Poland (2 code points, 1 grapheme) and two adjacent flags (2 graphemes).
	FLAG_PL :: "🇵🇱"
	testing.expect_value(t, query.grapheme_count(FLAG_PL), 1)
	testing.expect_value(t, query.grapheme_count("🇵🇱🇺🇸"), 2)
	testing.expect_value(t, query.grapheme_slice("🇵🇱🇺🇸", 0, 1), FLAG_PL)
	testing.expect_value(t, query.grapheme_slice("🇵🇱🇺🇸", 1, 2), "🇺🇸")

	// Mixed string split.
	MIXED :: "A" + "e\u0301" + FAMILY + FLAG_PL + "Z"
	testing.expect_value(t, query.grapheme_count(MIXED), 5)
	testing.expect_value(t, query.grapheme_slice(MIXED, 1, 4), "e\u0301" + FAMILY + FLAG_PL)
	testing.expect_value(t, query.grapheme_slice(MIXED, -2, -1), FLAG_PL)
	testing.expect_value(t, query.grapheme_slice(MIXED, 10, 20), "")

	v, ok := query.grapheme_split(h, MIXED)
	testing.expect(t, ok)
	testing.expect_value(t, text_answer(&x, t, v, .Ok), `["A","é","👨‍👩‍👧‍👦","🇵🇱","Z"]`)

	ve, oke := query.grapheme_split(h, "")
	testing.expect(t, oke)
	testing.expect_value(t, text_answer(&x, t, ve, .Ok), `[]`)

	va, oka := query.grapheme_split(h, "abc")
	testing.expect(t, oka)
	testing.expect_value(t, text_answer(&x, t, va, .Ok), `["a","b","c"]`)

	// OOM-safety: tight heap budget returns `(NULL, false)` and leaks zero bytes.
	tight: Test_Heap
	heap_start(&tight)
	tight.h.limit = 64
	defer heap_done(t, &tight)
	_, ok_oom := query.grapheme_split(&tight.h, "abcdefghij")
	testing.expect(t, !ok_oom)
	testing.expect_value(t, tight.h.err.kind, query.Error_Kind.Memory)
	query.clear_error(&tight.h)
}

@(test)
text_splits_on_a_separator_or_into_code_points :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text, sep, want: string,
	}
	for c in ([]Case{
		{"a,b,,c", ",", `["a","b","","c"]`},
		{",a,", ",", `["","a",""]`},
		{"abc", "x", `["abc"]`},
		{"aXYbXYc", "XY", `["a","b","c"]`},
		{"aaa", "aa", `["","a"]`},
		{"é€𝄞", "", `["é","€","𝄞"]`},
		{"", ",", `[]`},
		{"", "", `[]`},
		{"a", ",,", `["a"]`},
	}) {
		parts, s := query.text_split(h, query.text_borrowed(c.text), c.sep)
		testing.expect_value(t, s, query.Status.Ok)
		testing.expect_value(t, as_json(h, parts), c.want)
		query.release(h, parts)
	}
}

@(test)
code_points_explode_and_implode_back :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	cps, s := query.explode(h, "aé€𝄞")
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, cps)
	testing.expect_value(t, as_json(h, cps), "[97,233,8364,119070]")
	text, bad, s2 := query.implode(h, []i64{97, 233, 8364, 119070})
	testing.expect_value(t, s2, query.Status.Ok)
	testing.expect_value(t, bad, -1)
	testing.expect_value(t, query.text_of(text), "aé€𝄞")
	query.release(h, text)
	for c in ([][]i64{{97, -1}, {0x110000}, {0xD800}, {0xDFFF, 97}, {97, 98, 0xE000 - 1}}) {
		_, bad, s2 = query.implode(h, c)
		testing.expect_value(t, s2, query.Status.Ok)
		testing.expect(t, bad >= 0 && bad < len(c))
	}
	_, bad, _ = query.implode(h, []i64{97, 0xD800})
	testing.expect_value(t, bad, 1)
	empty, bad2, _ := query.implode(h, nil)
	testing.expect_value(t, bad2, -1)
	testing.expect_value(t, query.text_of(empty), "")
	query.release(h, empty)
}

@(test)
ascii_case_leaves_other_bytes_and_repeat_refuses_overflow :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	up, _ := query.ascii_case(h, query.text_borrowed("abcÀé1z"), true)
	testing.expect_value(t, query.text_of(up), "ABCÀé1Z")
	query.release(h, up)
	low, _ := query.ascii_case(h, query.text_borrowed("ABCÀÉ1Z"), false)
	testing.expect_value(t, query.text_of(low), "abcÀÉ1z")
	query.release(h, low)

	rep, s := query.text_repeat(h, query.text_borrowed("ab"), 3)
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect_value(t, query.text_of(rep), "ababab")
	query.release(h, rep)
	none, s2 := query.text_repeat(h, query.text_borrowed("ab"), 0)
	testing.expect_value(t, s2, query.Status.Ok)
	testing.expect_value(t, query.text_of(none), "")
	query.release(h, none)
	_, s3 := query.text_repeat(h, query.text_borrowed("abc"), 1 << 40)
	testing.expect_value(t, s3, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Range)
	query.clear_error(h)
}

@(test)
grapheme_clusters_join_crlf_and_hangul_jamo :: proc(t: ^testing.T) {
	util.deadline(t)
	testing.expect_value(t, query.grapheme_count("a\r\nb"), 3)
	testing.expect_value(t, query.grapheme_count("각"), 1)
	testing.expect_value(t, query.grapheme_count("각가"), 2)
	testing.expect_value(t, query.grapheme_slice("a\r\nb", 1, 2), "\r\n")
	testing.expect_value(t, query.codepoint_count("a\r\nb"), 4)
}

@(test)
code_point_offsets_count_ill_formed_bytes_one_each :: proc(t: ^testing.T) {
	util.deadline(t)
	testing.expect_value(t, query.codepoint_offset("a\xE2\x82z", 0), 0)
	testing.expect_value(t, query.codepoint_offset("a\xE2\x82z", 2), 3)
	testing.expect_value(t, query.codepoint_offset("a\xE2\x82z", 3), 4)
	testing.expect_value(t, query.codepoint_offset("a\xE2\x82z", 99), 4)
	testing.expect_value(t, query.codepoint_offset("é€x", 2), 5)
	testing.expect_value(t, query.codepoint_offset("é€x", 3), 6)
}

// The answers are jq 1.8.2's for the same bytes decoded from base64: `length`, `explode`, `.[1:3]|explode`,
// `.[2:]|explode` and `split("")`.
@(test)
ill_formed_text_counts_explodes_slices_and_splits_as_jq_does :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text:   string,
		count:  int,
		cps:    string,
		middle: string,
		tail:   string,
		split:  string,
	}
	cases := [?]Case {
		{"\x80", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\x80\x80", 2, `[65533,65533]`, `[65533]`, `[]`, `["�","�"]`},
		{"\xC0\x80", 2, `[65533,65533]`, `[65533]`, `[]`, `["�","�"]`},
		{"\xC1\xBF", 2, `[65533,65533]`, `[65533]`, `[]`, `["�","�"]`},
		{"\xC2", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xC2\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\x61\xC2", 2, `[97,65533]`, `[65533]`, `[]`, `["a","�"]`},
		{"\xE2\x82", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xE2\x82\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\xE2\x41", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xE0\x80\x80", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xE0\x80\x80\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\xED\xA0\x80", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xF0\x9F\x98", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xF0\x9F\x98\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\xF0\x9F\x41\x42", 3, `[65533,65,66]`, `[65,66]`, `[66]`, `["�","A","B"]`},
		{"\xF4\x90\x80\x80", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\xF4\x80\x80\x80", 1, `[1048576]`, `[]`, `[]`, `["􀀀"]`},
		{"\xF5\x80\x80\x80", 4, `[65533,65533,65533,65533]`, `[65533,65533]`, `[65533,65533]`, `["�","�","�","�"]`},
		{"\xFF", 1, `[65533]`, `[]`, `[]`, `["�"]`},
		{"\x41\xFF\x42", 3, `[65,65533,66]`, `[65533,66]`, `[66]`, `["A","�","B"]`},
		{"\xE2\x82\xAC\x80", 2, `[8364,65533]`, `[65533]`, `[]`, `["€","�"]`},
		{"\x41\x80\xE2\x82\xAC", 3, `[65,65533,8364]`, `[65533,8364]`, `[8364]`, `["A","�","€"]`},
		{"\xC3\xA9\xC3", 2, `[233,65533]`, `[65533]`, `[]`, `["é","�"]`},
		{"\xF0\x9F\x98\x80\x80", 2, `[128512,65533]`, `[65533]`, `[]`, `["😀","�"]`},
		{"\xE2\x82\xE2\x82\xAC", 2, `[65533,8364]`, `[8364]`, `[]`, `["�","€"]`},
		{"\xF0\x80\x80\x80\x41", 2, `[65533,65]`, `[65]`, `[]`, `["�","A"]`},
		{"\xF8\x88\x80\x80\x80", 5, `[65533,65533,65533,65533,65533]`, `[65533,65533]`, `[65533,65533,65533]`, `["�","�","�","�","�"]`},
	}
	exploded :: proc(h: ^query.Heap, s: string) -> string {
		cps, st := query.explode(h, s)
		defer query.release(h, cps)
		return strings.clone(as_json(h, cps), context.temp_allocator) if st == .Ok else ""
	}
	for c in cases {
		testing.expectf(t, query.codepoint_count(c.text) == c.count, "%q counts %d, want %d", c.text, query.codepoint_count(c.text), c.count)
		got := exploded(h, c.text)
		testing.expectf(t, got == c.cps, "%q explodes to %s, want %s", c.text, got, c.cps)
		lo := query.codepoint_offset(c.text, 1)
		hi := lo + query.codepoint_offset(c.text[lo:], 2)
		got = exploded(h, c.text[lo:hi])
		testing.expectf(t, got == c.middle, "%q [1:3] is %s, want %s", c.text, got, c.middle)
		got = exploded(h, c.text[query.codepoint_offset(c.text, 2):])
		testing.expectf(t, got == c.tail, "%q [2:] is %s, want %s", c.text, got, c.tail)
		parts, st := query.text_split(h, query.text_borrowed(c.text), "")
		testing.expect_value(t, st, query.Status.Ok)
		got = strings.clone(as_json(h, parts), context.temp_allocator)
		testing.expectf(t, got == c.split, "%q splits to %s, want %s", c.text, got, c.split)
		query.release(h, parts)
	}
}

// The answers are jq 1.8.2's `tojson` and its ASCII-only output for the same bytes decoded from base64.
@(test)
ill_formed_text_writes_one_replacement_per_sequence_as_jq_does :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	Case :: struct {
		text, plain, ascii: string,
	}
	cases := [?]Case {
		{"\x80\x80", `"��"`, `"\ufffd\ufffd"`},
		{"\xC0\x80", `"��"`, `"\ufffd\ufffd"`},
		{"\xE2\x82", `"�"`, `"\ufffd"`},
		{"\xE2\x82\x41", `"�A"`, `"\ufffdA"`},
		{"\xE2\x41", `"�"`, `"\ufffd"`},
		{"\xE0\x80\x80\x41", `"�A"`, `"\ufffdA"`},
		{"\xED\xA0\x80", `"�"`, `"\ufffd"`},
		{"\xF0\x9F\x98\x41", `"�A"`, `"\ufffdA"`},
		{"\xF0\x9F\x41\x42", `"�AB"`, `"\ufffdAB"`},
		{"\xF4\x90\x80\x80", `"�"`, `"\ufffd"`},
		{"\xF4\x80\x80\x80", `"􀀀"`, `"\udbc0\udc00"`},
		{"\xF5\x80\x80\x80", `"����"`, `"\ufffd\ufffd\ufffd\ufffd"`},
		{"\x41\xFF\x42", `"A�B"`, `"A\ufffdB"`},
		{"\xE2\x82\xAC\x80", `"€�"`, `"\u20ac\ufffd"`},
		{"\xC3\xA9\xC3", `"é�"`, `"\u00e9\ufffd"`},
		{"\x22\xE2\x82\x5C", `"\"�\\"`, `"\"\ufffd\\"`},
		{"\xF8\x88\x80\x80\x80", `"�����"`, `"\ufffd\ufffd\ufffd\ufffd\ufffd"`},
	}
	for c in cases {
		for ascii in ([2]bool{false, true}) {
			got := make([dynamic]u8)
			testing.expect_value(t, query.write_text(&x.h, &got, c.text, ascii), query.Status.Ok)
			want := c.ascii if ascii else c.plain
			testing.expectf(t, string(got[:]) == want, "%q ascii %v: %s, want %s", c.text, ascii, string(got[:]), want)
			delete(got)
		}
	}
}

// The answers are jq 1.8.2's `[trim, ltrim, rtrim]` for the same bytes decoded from base64.
@(test)
ill_formed_text_trims_as_jq_does :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text, want: string,
	}
	cases := [?]Case {
		{"\x20\xE2\x82\x20", `["�","� "," �"]`},
		{"\xE2\x20", `["�","�","�"]`},
		{"\x20\xE2\x20", `["�","�"," �"]`},
		{"\xE2\x82\x20\x20", `["�","�  ","�"]`},
		{"\x20\xF0\x9F\x98\x20", `["�","� "," �"]`},
		{"\xF0\x20\x20", `["�","�","�"]`},
		{"\xF0\xC3\xA9", `["�","�","�"]`},
		{"\x20\xF0\xC3\xA9", `["�","�"," �"]`},
		{"\xE3\x80\x80\x80\x80", `["��","��","　��"]`},
		{"\x20\x80\x20", `["�","� "," �"]`},
		{"\xC2\xA0\xE2\x82", `["�","�"," �"]`},
		{"\x41\x20\xE2\x41", `["A �","A �","A �"]`},
	}
	for c in cases {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for side, i in ([3][2]bool{{true, true}, {true, false}, {false, true}}) {
			v, st := query.text_trim(h, query.text_borrowed(c.text), side[0], side[1])
			testing.expect_value(t, st, query.Status.Ok)
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			strings.write_string(&b, as_json(h, v))
			query.release(h, v)
		}
		strings.write_byte(&b, ']')
		testing.expectf(t, strings.to_string(b) == c.want, "%q trims to %s, want %s", c.text, strings.to_string(b), c.want)
	}
}

// The answers are jq 1.8.2's `[split("A"), split("*"), split("B")]` for the same bytes decoded from base64.
@(test)
ill_formed_text_splits_on_a_separator_as_jq_does :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	Case :: struct {
		text, want: string,
	}
	cases := [?]Case {
		{"\xE2\x82\x2A\x42", `[["�*B"],["�","B"],["�*",""]]`},
		{"\xE2\x41", `[["�"],["�"],["�"]]`},
		{"\x41\xE2\x82\x41\x42", `[["","�","B"],["A�AB"],["A�A",""]]`},
		{"\xF0\x9F\x41\x42", `[["�","B"],["�AB"],["�A",""]]`},
		{"\x80\x41", `[["�",""],["�A"],["�A"]]`},
		{"\xF0\x9F\x98\x41\x42", `[["�","B"],["�AB"],["�A",""]]`},
		{"\x41\x41", `[["","",""],["AA"],["AA"]]`},
		{"\xC3\xA9\x41\xE2", `[["é","�"],["éA�"],["éA�"]]`},
	}
	for c in cases {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for sep, i in ([3]string{"A", "*", "B"}) {
			v, st := query.text_split(h, query.text_borrowed(c.text), sep)
			testing.expect_value(t, st, query.Status.Ok)
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			strings.write_string(&b, as_json(h, v))
			query.release(h, v)
		}
		strings.write_byte(&b, ']')
		testing.expectf(t, strings.to_string(b) == c.want, "%q splits to %s, want %s", c.text, strings.to_string(b), c.want)
	}
}

@(private)
reference_json_text :: proc(b: ^strings.Builder, s: string, ascii: bool) {
	unit :: proc(b: ^strings.Builder, u: u32) {
		HEX := "0123456789abcdef"
		strings.write_string(b, `\u`)
		for shift := int(12); shift >= 0; shift -= 4 {
			strings.write_byte(b, HEX[u >> uint(shift) & 15])
		}
	}
	strings.write_byte(b, '"')
	for i := 0; i < len(s); {
		c := s[i]
		switch {
		case c == '"':  strings.write_string(b, `\"`)
		case c == '\\': strings.write_string(b, `\\`)
		case c == '\n': strings.write_string(b, `\n`)
		case c == '\t': strings.write_string(b, `\t`)
		case c == '\r': strings.write_string(b, `\r`)
		case c == '\b': strings.write_string(b, `\b`)
		case c == '\f': strings.write_string(b, `\f`)
		case c < 0x20 || c == 0x7F: unit(b, u32(c))
		case c < 0x7F: strings.write_byte(b, c)
		case:
			r, w, ok := query.utf8_sequence(s, i)
			switch {
			case ascii && r < 0x10000: unit(b, u32(r))
			case ascii:
				unit(b, 0xD800 + (u32(r) - 0x10000) >> 10)
				unit(b, 0xDC00 + (u32(r) - 0x10000) & 0x3FF)
			case !ok: strings.write_string(b, "�")
			case: strings.write_string(b, s[i:i + w])
			}
			i += w
			continue
		}
		i += 1
	}
	strings.write_byte(b, '"')
}

@(test)
json_text_matches_a_byte_by_byte_writer_at_every_length :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)

	specials := [?]string{"", "\"", "\\", "\n", "\x00", "\x1f", "\x7f", "\xff", "\xc3\xa9", "\xf0\x9f\x98\x80", "\xe2\x82"}
	for length in 0 ..= 46 {
		for sp in specials {
			if len(sp) > length {
				continue
			}
			for at in 0 ..< 3 {
				buf := make([]u8, length)
				for i in 0 ..< length {
					buf[i] = 'a' + u8(i % 26)
				}
				pos := 0 if at == 0 else length - len(sp) if at == 1 else (length - len(sp)) / 2
				copy(buf[pos:], sp)
				for ascii in ([2]bool{false, true}) {
					want: strings.Builder
					strings.builder_init(&want)
					reference_json_text(&want, string(buf), ascii)
					got := make([dynamic]u8)
					testing.expect_value(t, query.write_text(&x.h, &got, string(buf), ascii), query.Status.Ok)
					testing.expectf(t, string(got[:]) == strings.to_string(want), "length %d special %q at %d ascii %v: %q, want %q", length, sp, at, ascii, string(got[:]), strings.to_string(want))
					delete(got)
					strings.builder_destroy(&want)
				}
				delete(buf)
			}
		}
	}
}

@(test)
encode_and_fact_errors_honor_heap_memory_limit :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Tight memory limit: temporary scratch in decode_base, decode_hex, text_lossy, fail_unknown_fact must fail cleanly.
	h.limit = 32
	defer { h.limit = 0 }

	big_b64 := strings.repeat("AAAA", 64, context.temp_allocator)
	_, _, s1 := query.decode_base(h, big_b64, .Base64)
	testing.expect_value(t, s1, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	big_hex := strings.repeat("41", 128, context.temp_allocator)
	_, _, s2 := query.decode_hex(h, big_hex)
	testing.expect_value(t, s2, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	bad_utf8 := make([]u8, 64, context.temp_allocator)
	for i in 0 ..< len(bad_utf8) {
		bad_utf8[i] = 0xFF
	}
	_, s3 := query.text_lossy(h, bad_utf8)
	testing.expect_value(t, s3, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	s4 := query.fail_unknown_fact(h, strings.repeat("x", 64, context.temp_allocator))
	testing.expect_value(t, s4, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
}

@(test)
write_node_json_direct_edge_cases :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	src := `[{"a":"plain","b":"line\n\"q\"\\b\u007f","u":"caf\u00e9","n":123.45,"t":true,"f":false,"z":null,"e":{},"l":[]},{"k":1,"k":2,"nested":{"x":[1,{"y":"ok"}]}}]`
	doc_v := read_text(t, h, src)
	defer query.release(h, doc_v)
	deep_v, ds := query.built_deep(h, doc_v)
	testing.expect_value(t, ds, query.Status.Ok)
	defer query.release(h, deep_v)

	opts_list := [?]query.Json_Options{
		{},
		{ascii = true},
		{indent = 2},
		{tab = true, ascii = true},
	}
	for opts in opts_list {
		a_buf, b_buf := make([dynamic]u8), make([dynamic]u8)
		defer {
			delete(a_buf)
			delete(b_buf)
		}
		testing.expect_value(t, query.write_json(h, &a_buf, doc_v, opts), query.Status.Ok)
		testing.expect_value(t, query.write_json(h, &b_buf, deep_v, opts), query.Status.Ok)
		testing.expect_value(t, string(a_buf[:]), string(b_buf[:]))
	}

	// Depth limit on flat object's empty container and nested containers matches generic path.
	h.depth = 2
	defer { h.depth = 0 }
	a_deep, b_deep := make([dynamic]u8), make([dynamic]u8)
	defer {
		delete(a_deep)
		delete(b_deep)
	}
	testing.expect_value(t, query.write_json(h, &a_deep, doc_v, {too_deep = "<deep>"}), query.Status.Ok)
	testing.expect_value(t, query.write_json(h, &b_deep, deep_v, {too_deep = "<deep>"}), query.Status.Ok)
	testing.expect_value(t, string(a_deep[:]), string(b_deep[:]))

	err_buf := make([dynamic]u8)
	defer delete(err_buf)
	testing.expect_value(t, query.write_json(h, &err_buf, doc_v), query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Depth)
	query.clear_error(h)
}

@(test)
token_text_value_right_aligned_decode_no_uaf :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Mock format whose `decode` writes right-aligned inside `dst` for both small (slab) and >64KiB (direct heap) buffers.
	right_room :: proc "contextless" (src: []u8, tok: tape.Token, ext: ^tape.Format_Ext) -> int {
		_, _ = src, ext
		return 70000 if tok.n == 2 else 32
	}
	right_decode :: proc "contextless" (src: []u8, tok: tape.Token, dst: []u8, ext: ^tape.Format_Ext) -> (string, bool) {
		_, _ = src, ext
		val := "65535" if tok.n == 1 else "99999999999999999999"
		if len(dst) < len(val) {
			return "", false
		}
		start := len(dst) - len(val)
		copy(dst[start:], val)
		return string(dst[start:]), true
	}
	fmt_right := MOCK
	fmt_right.name = "mock_right"
	fmt_right.room = right_room
	fmt_right.decode = right_decode

	// Object with 2 right-aligned keys: small (32 B slab) and large (70000 B direct heap block).
	nodes, nerr := make([]tape.Node, 5, h.allocator)
	testing.expect_value(t, nerr, nil)
	src, serr := make([]u8, 4, h.allocator)
	testing.expect_value(t, serr, nil)
	nodes[0] = {lo = 0, n = 5, kind = .Object, role = .Value, spelling = 2}
	nodes[1] = {lo = 0, n = 1, kind = .Number, role = .Key, spelling = tape.SPELLING_DECODE}
	nodes[2] = {lo = 0, n = 1, kind = .True, role = .Value}
	nodes[3] = {lo = 1, n = 2, kind = .Number, role = .Key, spelling = tape.SPELLING_DECODE}
	nodes[4] = {lo = 0, n = 1, kind = .False, role = .Value}
	doc := tape.Document{src = src, nodes = nodes, format = &fmt_right, flags = {.Owns_Src}, allocator = h.allocator}

	root, rs := query.document_value(h, doc, true)
	testing.expect_value(t, rs, query.Status.Ok)
	defer query.release(h, root)

	c, cs := query.cursor_open(h, root)
	testing.expect_value(t, cs, query.Status.Ok)
	defer query.cursor_close(&c)

	k0, v0, m0, s0 := query.cursor_next(h, &c)
	testing.expect(t, s0 == .Ok && m0)
	testing.expect_value(t, query.text_of(k0), "65535")
	query.release(h, k0)
	query.release(h, v0)

	k1, v1, m1, s1 := query.cursor_next(h, &c)
	testing.expect(t, s1 == .Ok && m1)
	testing.expect_value(t, query.text_of(k1), "99999999999999999999")
	query.release(h, k1)
	query.release(h, v1)
}
