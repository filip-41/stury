package tape_test

import "base:runtime"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(private = "file")
make_decimal_token :: proc(src: []u8, spelled: bool) -> tape.Node {
	sp := tape.number_respell(src, 0, u64(len(src))) if spelled else u16(0)
	return {lo = 0, n = u32(len(src)), kind = .Number, role = .Value, spelling = sp}
}

@(test)
has_fast_text_numbers_checks_flags_and_format :: proc(t: ^testing.T) {
	testkit.deadline(t)

	std_fmt := tape.Format{name = "json", id = tape.FORMAT_ID_JSON, caps = {.Json_Numbers}, number = tape.number_strict}
	bin_fmt := tape.Format{name = "bin", id = tape.FORMAT_ID_ARROW, caps = {.Binary, .Json_Numbers}, number = tape.number_strict}
	non_json_fmt := tape.Format{name = "other", id = 0, caps = {}, number = tape.number_strict}

	doc := tape.Document{format = &std_fmt}
	testing.expect(t, tape.has_fast_text_numbers(&doc))

	doc.flags = {.Held}
	testing.expect(t, !tape.has_fast_text_numbers(&doc))

	doc.flags = {}
	doc.format = nil
	testing.expect(t, !tape.has_fast_text_numbers(&doc))

	doc.format = &bin_fmt
	testing.expect(t, !tape.has_fast_text_numbers(&doc))

	doc.format = &non_json_fmt
	testing.expect(t, !tape.has_fast_text_numbers(&doc))
}

@(test)
classify_short_text_number_spelled_and_unspelled :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		text:             string,
		want_spelled_ok:  bool,
		want_unspelled_ok: bool,
		want_kind:        spell.Number_Kind,
		want_neg:         bool,
	}
	cases := [?]Case{
		// Zero and negative zero: `-0` parses as `i64(0)`, so `is_neg == false` on both paths.
		{"0", true, true, .Int, false},
		{"-0", true, true, .Int, false},
		{"1", true, true, .Int, false},
		{"-1", true, true, .Int, true},
		{"42", true, true, .Int, false},
		{"-42", true, true, .Int, true},
		// 18-digit integer bounds.
		{"999999999999999999", true, true, .Int, false},
		{"-99999999999999999", true, true, .Int, true},
		{"-999999999999999999", true, false, .Int, true}, // 19 bytes: spelled fast path ok, unspelled >18 falls back
		// 19- and 20-digit integer boundaries must fall back to `node_number`.
		{"9223372036854775807", false, false, {}, false},
		{"-9223372036854775808", false, false, {}, false},
		{"9223372036854775808", false, false, {}, false},
		{"-9223372036854775809", false, false, {}, false},
		{"18446744073709551615", false, false, {}, false},
		{"18446744073709551616", false, false, {}, false},
		// Fractions (including `-0.0` and >18-byte non-saturated spelled fractions).
		{"0.0", true, true, .Float, false},
		{"-0.0", true, true, .Float, false},
		{"3.14", true, true, .Float, false},
		{"-3.14", true, true, .Float, false},
		{"0.000000000000001", true, true, .Float, false},
		{"1234567890.1234567890", true, false, .Float, false}, // 21 bytes, idig=10, fdig=10 -> spelled fast float
		// Scientific notation must fall back to `node_number`.
		{"1e0", false, false, {}, false},
		{"1e5", false, false, {}, false},
		{"-1E-5", false, false, {}, false},
		{"1.5e10", false, false, {}, false},
		{"1e308", false, false, {}, false},
		{"1e309", false, false, {}, false},
		{"1e-500", false, false, {}, false},
	}

	for c in cases {
		raw := transmute([]u8)c.text
		num, strict_ok := spell.number_strict(raw, 0, u64(len(raw)))
		testing.expectf(t, strict_ok, "expected valid strict decimal for %q", c.text)

		// Spelled token path.
		sp_tok := make_decimal_token(raw, true)
		sk, sneg, sok := tape.classify_short_text_number(raw, sp_tok)
		testing.expectf(t, sok == c.want_spelled_ok, "spelled %q: ok=%v want %v", c.text, sok, c.want_spelled_ok)
		if sok {
			testing.expectf(t, sk == c.want_kind && sneg == c.want_neg, "spelled %q: got (%v, %v), want (%v, %v)", c.text, sk, sneg, c.want_kind, c.want_neg)
			testing.expectf(t, sk == num.kind && sneg == (num.kind == .Int && i64(num.bits) < 0), "spelled %q disagreed with spell.number_strict", c.text)
		}

		// Unspelled token path (`spelling == 0`).
		un_tok := make_decimal_token(raw, false)
		uk, uneg, uok := tape.classify_short_text_number(raw, un_tok)
		testing.expectf(t, uok == c.want_unspelled_ok, "unspelled %q: ok=%v want %v", c.text, uok, c.want_unspelled_ok)
		if uok {
			testing.expectf(t, uk == c.want_kind && uneg == c.want_neg, "unspelled %q: got (%v, %v), want (%v, %v)", c.text, uk, uneg, c.want_kind, c.want_neg)
			testing.expectf(t, uk == num.kind && uneg == (num.kind == .Int && i64(num.bits) < 0), "unspelled %q disagreed with spell.number_strict", c.text)
		}
	}

	// Non-standard / invalid / flagged / saturated tokens must all return `ok = false`.
	bad_unspelled := [?]string{
		"", "-", "00", "-00", "01", "-01", "0.", "-0.", "1.", ".5", "+5",
		"1.2.3", "NaN", "Infinity", "-Infinity", "0x10", "1_000", "12a",
	}
	for s in bad_unspelled {
		raw := transmute([]u8)s
		_, _, ok := tape.classify_short_text_number(raw, {lo = 0, n = u32(len(raw)), kind = .Number})
		testing.expectf(t, !ok, "unspelled bad %q should return ok=false", s)
	}

	// Non-`.Number` token kind, `NUMBER_KIND != 0`, `NUMBER_POINT`, leading `+`, and out-of-bounds span.
	_, _, str_ok := tape.classify_short_text_number(transmute([]u8)string("42"), {lo = 0, n = 2, kind = .String})
	testing.expect(t, !str_ok)
	_, _, kind_ok := tape.classify_short_text_number(transmute([]u8)string("42"), {lo = 0, n = 2, kind = .Number, spelling = tape.number_spelling(1, 2, 0)})
	testing.expect(t, !kind_ok)
	_, _, pt_ok := tape.classify_short_text_number(transmute([]u8)string("5."), {lo = 0, n = 2, kind = .Number, spelling = tape.number_spelling(0, 1, 0) | tape.NUMBER_POINT})
	testing.expect(t, !pt_ok)
	_, _, plus_ok := tape.classify_short_text_number(transmute([]u8)string("+42"), {lo = 0, n = 3, kind = .Number, spelling = tape.number_spelling(0, 2, 0)})
	testing.expect(t, !plus_ok)
	_, _, oob_ok := tape.classify_short_text_number(transmute([]u8)string("-5"), {lo = 1, n = 2, kind = .Number, spelling = tape.number_spelling(0, 1, 0)})
	testing.expect(t, !oob_ok)
	_, _, oob_un_ok := tape.classify_short_text_number(transmute([]u8)string("5"), {lo = 1, n = 2, kind = .Number})
	testing.expect(t, !oob_un_ok)

	// Saturated fraction digits (`fdig == 31`, >4096 digits -> `.Wide`) and saturated int digits (`idig == 31`)
	// must NOT be fast-classified as `.Float`; they must return `ok = false` so `node_number` detects `.Wide`.
	alloc := runtime.heap_allocator()
	long_frac := make([]u8, 5002, alloc)
	defer delete(long_frac, alloc)
	long_frac[0] = '0'
	long_frac[1] = '.'
	for i in 2 ..< len(long_frac) { long_frac[i] = '1' }
	lf_tok := make_decimal_token(long_frac, true)
	_, _, lf_ok := tape.classify_short_text_number(long_frac, lf_tok)
	testing.expect(t, !lf_ok)

	long_int := make([]u8, 402, alloc)
	defer delete(long_int, alloc)
	for i in 0 ..< 400 { long_int[i] = '9' }
	long_int[400] = '.'
	long_int[401] = '5'
	li_tok := make_decimal_token(long_int, true)
	_, _, li_ok := tape.classify_short_text_number(long_int, li_tok)
	testing.expect(t, !li_ok)
}

@(private = "file")
non_finite_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	s := string(src[t.lo:][:t.n])
	switch s {
	case "NaN":       return {0x7ff8_0000_0000_0000, .Float}
	case "Infinity":  return {0x7ff0_0000_0000_0000, .Float}
	case "-Infinity": return {0xfff0_0000_0000_0000, .Float}
	}
	return tape.number_strict(src, t)
}

@(test)
classify_number_and_widen_number_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	std_fmt := tape.Format{name = "json", id = tape.FORMAT_ID_JSON, caps = {.Json_Numbers}, number = tape.number_strict}
	nf_fmt := tape.Format{name = "json5", id = tape.FORMAT_ID_JSON + 2, caps = {.Json_Numbers}, number = non_finite_number}

	Num_Case :: struct {
		text:      string,
		want_kind: spell.Number_Kind,
		want_neg:  bool,
	}
	cases := [?]Num_Case{
		{"0", .Int, false},
		{"-0", .Int, false},
		{"-1", .Int, true},
		{"9223372036854775807", .Int, false},   // max(i64)
		{"-9223372036854775808", .Int, true},   // min(i64)
		{"9223372036854775808", .Uint, false},  // max(i64) + 1
		{"18446744073709551615", .Uint, false}, // max(u64)
		{"18446744073709551616", .Float, false}, // max(u64) + 1
		{"-9223372036854775809", .Float, false}, // min(i64) - 1
		{"-0.0", .Float, false},
		{"1.5", .Float, false},
		{"1e5", .Float, false},
		{"1e-500", .Float, false},
		{"1e309", .Wide, false},
	}

	for c in cases {
		raw := transmute([]u8)c.text
		for spelled in ([2]bool{true, false}) {
			nodes := [1]tape.Node{make_decimal_token(raw, spelled)}
			doc := tape.Document{src = raw, nodes = nodes[:], format = &std_fmt}
			for fast in ([2]bool{true, false}) {
				nk, is_neg, ok := tape.classify_number(&doc, 0, fast)
				testing.expectf(t, ok && nk == c.want_kind && is_neg == c.want_neg,
					"%q (spelled=%v fast=%v): got (%v, %v, %v), want (%v, %v, true)",
					c.text, spelled, fast, nk, is_neg, ok, c.want_kind, c.want_neg)
			}
		}
	}

	// Non-finite floats (`NaN`, `Infinity`, `-Infinity`) tagged with `NUMBER_KIND != 0` classify as `.Float`.
	for s in ([3]string{"NaN", "Infinity", "-Infinity"}) {
		raw := transmute([]u8)s
		nodes := [1]tape.Node{{lo = 0, n = u32(len(raw)), kind = .Number, role = .Value, spelling = tape.number_spelling(1, 0, 0)}}
		doc := tape.Document{src = raw, nodes = nodes[:], format = &nf_fmt}
		nk, is_neg, ok := tape.classify_number(&doc, 0, true)
		testing.expectf(t, ok && nk == .Float && !is_neg, "%q: got (%v, %v, %v)", s, nk, is_neg, ok)
		dom, wok := tape.widen_number(.Int_Signed, &doc, 0, true)
		testing.expectf(t, wok && dom == .Float, "%q widen: got (%v, %v)", s, dom, wok)
	}

	// Saturated fraction `0.111...` (5000 digits) classifies as `.Wide` and `widen_number` refuses it.
	alloc := runtime.heap_allocator()
	long_frac := make([]u8, 5002, alloc)
	defer delete(long_frac, alloc)
	long_frac[0] = '0'
	long_frac[1] = '.'
	for i in 2 ..< len(long_frac) { long_frac[i] = '1' }
	lf_nodes := [1]tape.Node{make_decimal_token(long_frac, true)}
	lf_doc := tape.Document{src = long_frac, nodes = lf_nodes[:], format = &std_fmt}
	lfk, _, lfok := tape.classify_number(&lf_doc, 0, true)
	testing.expect(t, lfok && lfk == .Wide)
	_, lf_widen_ok := tape.widen_number(.Float, &lf_doc, 0, true)
	testing.expect(t, !lf_widen_ok)

	// Invalid indices and non-number nodes fail cleanly.
	str_nodes := [1]tape.Node{{lo = 0, n = 1, kind = .String, role = .Value}}
	str_doc := tape.Document{src = transmute([]u8)string("1"), nodes = str_nodes[:], format = &std_fmt}
	_, _, no_ok := tape.classify_number(&str_doc, tape.NO_NODE, true)
	_, _, oob_ok := tape.classify_number(&str_doc, 5, true)
	_, _, str_ok := tape.classify_number(&str_doc, 0, true)
	testing.expect(t, !no_ok && !oob_ok && !str_ok)
}

@(test)
widen_number_domain_full_table_and_neg_zero :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Row :: struct {
		cur:    tape.Number_Domain,
		kind:   spell.Number_Kind,
		is_neg: bool,
		want:   tape.Number_Domain,
		ok:     bool,
	}
	table := [?]Row{
		// From .None
		{.None, .Int, false, .Int_Non_Neg, true},
		{.None, .Int, true, .Int_Signed, true},
		{.None, .Uint, false, .Uint, true},
		{.None, .Float, false, .Float, true},
		{.None, .Wide, false, .None, false},
		// From .Int_Non_Neg
		{.Int_Non_Neg, .Int, false, .Int_Non_Neg, true},
		{.Int_Non_Neg, .Int, true, .Int_Signed, true},
		{.Int_Non_Neg, .Uint, false, .Uint, true},
		{.Int_Non_Neg, .Float, false, .Float, true},
		{.Int_Non_Neg, .Wide, false, .Int_Non_Neg, false},
		// From .Int_Signed
		{.Int_Signed, .Int, false, .Int_Signed, true},
		{.Int_Signed, .Int, true, .Int_Signed, true},
		{.Int_Signed, .Uint, false, .Float, true},
		{.Int_Signed, .Float, false, .Float, true},
		{.Int_Signed, .Wide, false, .Int_Signed, false},
		// From .Uint
		{.Uint, .Int, false, .Uint, true},
		{.Uint, .Int, true, .Float, true},
		{.Uint, .Uint, false, .Uint, true},
		{.Uint, .Float, false, .Float, true},
		{.Uint, .Wide, false, .Uint, false},
		// From .Float
		{.Float, .Int, false, .Float, true},
		{.Float, .Int, true, .Float, true},
		{.Float, .Uint, false, .Float, true},
		{.Float, .Float, false, .Float, true},
		{.Float, .Wide, false, .Float, false},
	}

	for r in table {
		got, ok := tape.widen_number_domain(r.cur, r.kind, r.is_neg)
		testing.expectf(t, ok == r.ok && got == r.want,
			"widen(%v, %v, neg=%v): got (%v, %v), want (%v, %v)",
			r.cur, r.kind, r.is_neg, got, ok, r.want, r.ok)
	}

	// Pin `-0` + `u64` widening through `widen_number` in both orders (`[-0, max(u64)]` and `[max(u64), -0]` -> `.Uint`),
	// contrasting with `-1` + `max(u64)` -> `.Float`.
	std_fmt := tape.Format{name = "json", id = tape.FORMAT_ID_JSON, caps = {.Json_Numbers}, number = tape.number_strict}
	src := transmute([]u8)string("-0 18446744073709551615 -1")
	nodes := [3]tape.Node{
		{lo = 0, n = 2, kind = .Number, role = .Value, spelling = tape.number_respell(src, 0, 2)},
		{lo = 3, n = 20, kind = .Number, role = .Value, spelling = tape.number_respell(src, 3, 23)},
		{lo = 24, n = 2, kind = .Number, role = .Value, spelling = tape.number_respell(src, 24, 26)},
	}
	doc := tape.Document{src = src, nodes = nodes[:], format = &std_fmt}

	// `[-0, u64_max]` -> `.Uint`
	d, ok := tape.widen_number(.None, &doc, 0, true)
	testing.expect(t, ok && d == .Int_Non_Neg)
	d, ok = tape.widen_number(d, &doc, 1, true)
	testing.expect(t, ok && d == .Uint)

	// `[u64_max, -0]` -> `.Uint`
	d, ok = tape.widen_number(.None, &doc, 1, true)
	testing.expect(t, ok && d == .Uint)
	d, ok = tape.widen_number(d, &doc, 0, true)
	testing.expect(t, ok && d == .Uint)

	// `[u64_max, -0, -1]` -> `.Float`
	d, ok = tape.widen_number(d, &doc, 2, true)
	testing.expect(t, ok && d == .Float)

	// `[-1, u64_max]` -> `.Float`
	d, ok = tape.widen_number(.None, &doc, 2, true)
	testing.expect(t, ok && d == .Int_Signed)
	d, ok = tape.widen_number(d, &doc, 1, true)
	testing.expect(t, ok && d == .Float)
}
