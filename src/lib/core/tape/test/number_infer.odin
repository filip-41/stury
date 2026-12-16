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
widen_number_node_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	std_fmt := tape.Format{name = "json", id = tape.FORMAT_ID_JSON, caps = {.Json_Numbers}, number = tape.number_strict}
	nf_fmt := tape.Format{name = "json5", id = tape.FORMAT_ID_JSON + 2, caps = {.Json_Numbers}, number = non_finite_number}

	Num_Case :: struct {
		text:    string,
		want:    tape.Number_Domain,
		want_ok: bool,
	}
	cases := [?]Num_Case{
		{"0", .Int_Non_Neg, true},
		{"-0", .Int_Non_Neg, true},
		{"1", .Int_Non_Neg, true},
		{"-1", .Int_Signed, true},
		{"42", .Int_Non_Neg, true},
		{"-42", .Int_Signed, true},
		{"999999999999999999", .Int_Non_Neg, true},
		{"-99999999999999999", .Int_Signed, true},
		{"-999999999999999999", .Int_Signed, true},
		{"9223372036854775807", .Int_Non_Neg, true},  // max(i64)
		{"-9223372036854775808", .Int_Signed, true},  // min(i64)
		{"9223372036854775808", .Uint, true},         // max(i64) + 1
		{"18446744073709551615", .Uint, true},        // max(u64)
		{"18446744073709551616", .Float, true},       // max(u64) + 1
		{"-9223372036854775809", .Float, true},       // min(i64) - 1
		{"0.0", .Float, true},
		{"-0.0", .Float, true},
		{"3.14", .Float, true},
		{"-3.14", .Float, true},
		{"0.000000000000001", .Float, true},
		{"1234567890.1234567890", .Float, true},
		{"1e0", .Float, true},
		{"1e5", .Float, true},
		{"-1E-5", .Float, true},
		{"1.5e10", .Float, true},
		{"1e308", .Float, true},
		{"1e-500", .Float, true},
		{"1e309", .None, false},
	}

	for c in cases {
		raw := transmute([]u8)c.text
		for spelled in ([2]bool{true, false}) {
			nodes := [1]tape.Node{make_decimal_token(raw, spelled)}
			doc := tape.Document{src = raw, nodes = nodes[:], format = &std_fmt}
			for fast in ([2]bool{true, false}) {
				dom, ok := tape.widen_number_node(.None, &doc, raw, 0, nodes[0], fast)
				testing.expectf(t, ok == c.want_ok && (!ok || dom == c.want),
					"%q (spelled=%v fast=%v): got (%v, %v), want (%v, %v)",
					c.text, spelled, fast, dom, ok, c.want, c.want_ok)
			}
		}
	}

	// Non-finite floats (`NaN`, `Infinity`, `-Infinity`) tagged with `NUMBER_KIND != 0` widen to `.Float`.
	for s in ([3]string{"NaN", "Infinity", "-Infinity"}) {
		raw := transmute([]u8)s
		nodes := [1]tape.Node{{lo = 0, n = u32(len(raw)), kind = .Number, role = .Value, spelling = tape.number_spelling(1, 0, 0)}}
		doc := tape.Document{src = raw, nodes = nodes[:], format = &nf_fmt}
		dom, wok := tape.widen_number_node(.Int_Signed, &doc, raw, 0, nodes[0], true)
		testing.expectf(t, wok && dom == .Float, "%q widen: got (%v, %v)", s, dom, wok)
	}

	// Saturated fraction `0.111...` (5000 digits) falls back to `node_number` and refuses `.Wide`.
	alloc := runtime.heap_allocator()
	long_frac := make([]u8, 5002, alloc)
	defer delete(long_frac, alloc)
	long_frac[0] = '0'
	long_frac[1] = '.'
	for i in 2 ..< len(long_frac) { long_frac[i] = '1' }
	lf_nodes := [1]tape.Node{make_decimal_token(long_frac, true)}
	lf_doc := tape.Document{src = long_frac, nodes = lf_nodes[:], format = &std_fmt}
	_, lf_widen_ok := tape.widen_number_node(.Float, &lf_doc, long_frac, 0, lf_nodes[0], true)
	testing.expect(t, !lf_widen_ok)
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

	// Pin `-0` + `u64` widening through `widen_number_node` in both orders (`[-0, max(u64)]` and `[max(u64), -0]` -> `.Uint`),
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
	d, ok := tape.widen_number_node(.None, &doc, src, 0, nodes[0], true)
	testing.expect(t, ok && d == .Int_Non_Neg)
	d, ok = tape.widen_number_node(d, &doc, src, 1, nodes[1], true)
	testing.expect(t, ok && d == .Uint)

	// `[u64_max, -0]` -> `.Uint`
	d, ok = tape.widen_number_node(.None, &doc, src, 1, nodes[1], true)
	testing.expect(t, ok && d == .Uint)
	d, ok = tape.widen_number_node(d, &doc, src, 0, nodes[0], true)
	testing.expect(t, ok && d == .Uint)

	// `[u64_max, -0, -1]` -> `.Float`
	d, ok = tape.widen_number_node(d, &doc, src, 2, nodes[2], true)
	testing.expect(t, ok && d == .Float)

	// `[-1, u64_max]` -> `.Float`
	d, ok = tape.widen_number_node(.None, &doc, src, 2, nodes[2], true)
	testing.expect(t, ok && d == .Int_Signed)
	d, ok = tape.widen_number_node(d, &doc, src, 1, nodes[1], true)
	testing.expect(t, ok && d == .Float)
}
