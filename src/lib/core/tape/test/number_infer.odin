package tape_test

import "base:runtime"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(private = "file")
make_decimal_token :: proc(src: []u8, spelled: bool) -> tape.Node {
	sp, _ := tape.scan_json_number(src, true)
	if !spelled { sp = 0 }
	return {lo = 0, n = u32(len(src)), kind = .Number, role = .Value, spelling = sp}
}

@(test)
has_fast_text_numbers_checks_flags_and_format :: proc(t: ^testing.T) {
	testkit.deadline(t)

	std_fmt := tape.Format{name = "json", id = tape.FORMAT_ID_JSON, caps = {.Json_Numbers}, number = tape.number_strict}
	bin_fmt := tape.Format{name = "bin", id = tape.FORMAT_ID_ARROW, caps = {.Binary, .Json_Numbers}, number = tape.number_strict}
	non_json_fmt := tape.Format{name = "other", id = 0, caps = {}, number = tape.number_strict}
	Case :: struct { flags: tape.Doc_Flags, fmt: ^tape.Format, want: bool }
	for c in ([?]Case{
		{{}, &std_fmt, true},
		{{.Held}, &std_fmt, false},
		{{}, nil, false},
		{{}, &bin_fmt, false},
		{{}, &non_json_fmt, false},
	}) {
		doc := tape.Document{flags = c.flags, format = c.fmt}
		testing.expect_value(t, tape.has_fast_text_numbers(&doc), c.want)
	}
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
		{"1e0", .Float, true},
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

	// Synthetic u64 lo overflow and leading-zero negative `-00` fall back to `widen_number_slow` without OOB or `.Int_Signed`.
	wrap_nodes := [1]tape.Node{{lo = max(u64) - 1, n = 2, kind = .Number, role = .Value, spelling = tape.number_spelling(0, 1, 0)}}
	wrap_doc := tape.Document{src = transmute([]u8)string("-1"), nodes = wrap_nodes[:], format = &std_fmt}
	wrap_dom, wrap_ok := tape.widen_number_node(.None, &wrap_doc, wrap_doc.src, 0, wrap_nodes[0], true)
	testing.expect(t, wrap_ok && wrap_dom == .Int_Non_Neg)
	lz_raw := transmute([]u8)string("-00")
	lz_nodes := [1]tape.Node{{lo = 0, n = 3, kind = .Number, role = .Value, spelling = tape.number_spelling(0, 2, 0)}}
	lz_doc := tape.Document{src = lz_raw, nodes = lz_nodes[:], format = &std_fmt}
	lz_fast_dom, lz_fast_ok := tape.widen_number_node(.None, &lz_doc, lz_raw, 0, lz_nodes[0], true)
	lz_slow_dom, lz_slow_ok := tape.widen_number_node(.None, &lz_doc, lz_raw, 0, lz_nodes[0], false)
	testing.expect(t, lz_fast_ok == lz_slow_ok && lz_fast_dom == lz_slow_dom && lz_fast_dom == .Int_Non_Neg)
}

@(test)
widen_number_domain_full_table_and_neg_zero :: proc(t: ^testing.T) {
	testkit.deadline(t)

	std_fmt := tape.Format{name = "json", id = tape.FORMAT_ID_JSON, caps = {.Json_Numbers}, number = tape.number_strict}
	toks := [5]string{"0", "-1", "18446744073709551615", "1.5", "1e309"}
	want := [5][5]tape.Number_Domain{
		{.Int_Non_Neg, .Int_Signed, .Uint, .Float, .None},
		{.Int_Non_Neg, .Int_Signed, .Uint, .Float, .Int_Non_Neg},
		{.Int_Signed, .Int_Signed, .Float, .Float, .Int_Signed},
		{.Uint, .Float, .Uint, .Float, .Uint},
		{.Float, .Float, .Float, .Float, .Float},
	}
	for di in 0 ..< 5 {
		cur := tape.Number_Domain(di)
		for ti in 0 ..< 5 {
			raw := transmute([]u8)toks[ti]
			nodes := [1]tape.Node{make_decimal_token(raw, true)}
			doc := tape.Document{src = raw, nodes = nodes[:], format = &std_fmt}
			got, ok := tape.widen_number_node(cur, &doc, raw, 0, nodes[0], true)
			testing.expectf(t, ok == (ti != 4) && got == want[di][ti], "widen(%v, %q): got (%v, %v), want (%v, %v)", cur, toks[ti], got, ok, want[di][ti], ti != 4)
		}
	}

	// Pin `-0` + `u64` widening through `widen_number_node` in both orders (`[-0, max(u64)]` and `[max(u64), -0]` -> `.Uint`),
	// contrasting with `-1` + `max(u64)` -> `.Float`.
	src := transmute([]u8)string("-0 18446744073709551615 -1")
	sp0, _ := tape.scan_json_number(src[0:2], true)
	sp1, _ := tape.scan_json_number(src[3:23], true)
	sp2, _ := tape.scan_json_number(src[24:26], true)
	nodes := [3]tape.Node{
		{lo = 0, n = 2, kind = .Number, role = .Value, spelling = sp0},
		{lo = 3, n = 20, kind = .Number, role = .Value, spelling = sp1},
		{lo = 24, n = 2, kind = .Number, role = .Value, spelling = sp2},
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
