package json_tests

import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:testkit"

@(test)
jcs_write_rfc8785_vectors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		src:  string,
		spec: json.Spec,
		want: string,
	}
	cases := [?]Case{
		// RFC 8785 §3.2.1 & §3.2.3 key ordering (BMP private-use after astral surrogates, short escapes, raw UTF-8).
		{
			`{"\uFB33":1,"\u00f6":2,"1":3,"\r":4,"\uD83D\uDE00":5,"\u0080":6,"\uFFFF":7}`,
			.Json,
			`{"\r":4,"1":3,"` + "\u0080" + `":6,"` + "\u00f6" + `":2,"` + "\U0001F600" + `":5,"` + "\uFB33" + `":1,"` + "\uFFFF" + `":7}`,
		},
		// Escaping §3.2.2.2: raw 0x7F, raw '/', shortest named escapes, lowercase \u00xx for other controls.
		{
			`{"slash":"a\/b\u002fc","del":"\u007f","ctrl":"\u0000\u0008\u0009\u000a\u000b\u000c\u000d\u001f","unicode":"\u00e9\uD83D\uDE80"}`,
			.Json,
			`{"ctrl":"\u0000\b\t\n\u000b\f\r\u001f","del":"` + "\x7f" + `","slash":"a/b/c","unicode":"é🚀"}`,
		},
		// Numbers §3.2.2.3 & Appendix B, including finite integers past 2^53.
		{
			`{"a":1e-6,"b":5e-7,"c":1e20,"d":1e21,"e":-0,"f":-0.0,"g":4.50,"h":333333333.3333333,"i":1.7976931348623157e+308,"j":5e-324}`,
			.Json,
			`{"a":0.000001,"b":5e-7,"c":100000000000000000000,"d":1e+21,"e":0,"f":0,"g":4.5,"h":333333333.3333333,"i":1.7976931348623157e+308,"j":5e-324}`,
		},
		{
			`{"a":1000000000000000128,"b":-9223372036854775808,"c":9007199254740993,"d":-9007199254740993,"e":18446744073709551615,"f":9223372036854775807}`,
			.Json,
			`{"a":1000000000000000100,"b":-9223372036854776000,"c":9007199254740992,"d":-9007199254740992,"e":18446744073709552000,"f":9223372036854776000}`,
		},
		// > 32 B string exercising `put_clean_ascii_mid` -> `put_string_mixed(..., ESCAPE_DEL=false)` with raw 0x7F and UTF-8.
		{
			`{"long":"012345678901234567890123456789012345\u007f\n\/é🚀"}`,
			.Json,
			`{"long":"012345678901234567890123456789012345` + "\x7f" + `\n/é🚀"}`,
		},
	}

	for c in cases {
		doc, err := json.build(transmute([]u8)c.src, c.spec)
		testing.expectf(t, err == nil, "build %q failed: %v", c.src, err)
		defer tape.destroy(&doc)

		out, dropped, werr := json.write(&doc, .Json, {jcs = true})
		testing.expectf(t, werr == nil, "write %q failed: %v", c.src, werr)
		defer delete(out)
		testing.expect_value(t, dropped, tape.Facts{})
		testing.expectf(t, string(out) == c.want, "jcs(%q):\n got  %q\n want %q", c.src, string(out), c.want)
		testing.expectf(t, json.validate_jcs(out) == nil, "validate_jcs rejected canonical output %q", string(out))
	}

	// JSON5 with comments, trailing commas, single quotes, unquoted keys, hex integer, and hex wide integer.
	j5 := `{ /* drop */ z: 'a\/b', a: 0x10, w: 0x10000000000000000, "\uF000": 1, "\uD800\uDC00": 2, }`
	doc5, err5 := json.build(transmute([]u8)j5, .Json5)
	testing.expect_value(t, err5, nil)
	defer tape.destroy(&doc5)
	out5, dropped5, werr5 := json.write(&doc5, .Json, {jcs = true})
	testing.expect_value(t, werr5, nil)
	defer delete(out5)
	testing.expect(t, .Comment in dropped5)
	testing.expect_value(t, string(out5), `{"a":16,"w":18446744073709552000,"z":"a/b","` + "\U00010000" + `":2,"` + "\uF000" + `":1}`)
	testing.expect_value(t, json.validate_jcs(out5), nil)

	// Re-canonicalizing exact verbatim JSON still re-checks numbers/escapes/key-order (never copies verbatim).
	raw := `{"b":1.0,"a":"\/"}`
	doc_raw, err_raw := json.build(transmute([]u8)raw)
	testing.expect_value(t, err_raw, nil)
	defer tape.destroy(&doc_raw)
	out_raw, _, werr_raw := json.write(&doc_raw, .Json, {jcs = true})
	testing.expect_value(t, werr_raw, nil)
	defer delete(out_raw)
	testing.expect_value(t, string(out_raw), `{"a":"/","b":1}`)
}

@(test)
jcs_write_refuses_invalid_options_and_values :: proc(t: ^testing.T) {
	testkit.deadline(t)

	doc, err := json.build(transmute([]u8)string(`{"a":1}`))
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	// Invalid option combinations.
	for bad in ([?]struct {
		spec: json.Spec,
		opts: json.Write_Options,
	}{
		{.Jsonc, {jcs = true}},
		{.Json5, {jcs = true}},
		{.Json, {jcs = true, indent = 2}},
		{.Json, {jcs = true, tab = true}},
		{.Json, {jcs = true, ascii = true}},
		{.Json, {jcs = true, framing = .Lines}},
		{.Json, {jcs = true, framing = .Seq}},
		{.Json, {jcs = true, non_finite = true}},
	}) {
		_, _, werr := json.write(&doc, bad.spec, bad.opts)
		_, is_bad := werr.(tape.Bad_Option)
		testing.expectf(t, is_bad, "expected Bad_Option for %v, got %v", bad, werr)
	}
	// `write_array_records_to` refuses `jcs = true` for non-JSON specs even before checking empty input.
	empty_doc: tape.Document
	sink_buf: strings.Builder
	strings.builder_init(&sink_buf)
	defer strings.builder_destroy(&sink_buf)
	_, arr_err := json.write_array_records_to(strings.to_writer(&sink_buf), &empty_doc, .Json5, {jcs = true})
	_, arr_bad := arr_err.(tape.Bad_Option)
	testing.expect(t, arr_bad)
	// `write_array_records_to`: nested node, non-array fallback, root fact drop, `.Group`, partial refusal.
	adoc, aerr := json.build(transmute([]u8)string(`{"r":[{"x":1},{"x":2}]}`), .Json)
	defer tape.destroy(&adoc)
	testing.expect_value(t, aerr, nil)
	strings.builder_reset(&sink_buf)
	_, warr := json.write_array_records_to(strings.to_writer(&sink_buf), &adoc, .Json, {node = 2, framing = .Seq})
	testing.expectf(t, warr == nil && strings.to_string(sink_buf) == "\x1e{\"x\":1}\n\x1e{\"x\":2}\n", "arr node: %v %q", warr, strings.to_string(sink_buf))
	strings.builder_reset(&sink_buf)
	_, wfb := json.write_array_records_to(strings.to_writer(&sink_buf), &adoc, .Json, {framing = .None, indent = 2})
	testing.expectf(t, wfb == nil && strings.to_string(sink_buf) == "{\"r\":[{\"x\":1},{\"x\":2}]}\n", "non-arr: %v %q", wfb, strings.to_string(sink_buf))
	cut_p := tape.Pieces{so_far = true, allocator = context.allocator}
	defer tape.destroy(&cut_p)
	cdoc, _ := json.build(transmute([]u8)string(`[1,2`), .Json, {pieces = &cut_p})
	defer tape.destroy(&cdoc)
	_, cerr := json.write_array_records_to(strings.to_writer(&sink_buf), &cdoc, .Json)
	cref, is_cref := cerr.(write.Refused)
	testing.expectf(t, is_cref && cref.why == .Partial, "cut arr: %v", cerr)

	// Refused values: non-finite, overflow, duplicates, invalid UTF-8.
	refused_cases := [?]struct {
		src:  string,
		spec: json.Spec,
		opts: json.Options,
	}{
		{`[NaN]`, .Json5, {}},
		{`[Infinity]`, .Json5, {}},
		{`[-Infinity]`, .Json5, {}},
		{`[1e309]`, .Json, {}},
		{`[-1e309]`, .Json, {}},
		{`{"a":1,"a":2}`, .Json, {}},
		{`{"\n":1,"\u000a":2}`, .Json, {}},
		{`["\uD800"]`, .Json, {tolerate = {.Lone_Surrogate}}},
	}
	for rc in refused_cases {
		d, berr := json.build(transmute([]u8)rc.src, rc.spec, rc.opts)
		testing.expectf(t, berr == nil, "build %q failed: %v", rc.src, berr)
		defer tape.destroy(&d)
		_, _, werr := json.write(&d, .Json, {jcs = true})
		_, is_refused := werr.(write.Refused)
		testing.expectf(t, is_refused, "expected Refused for %q, got %v", rc.src, werr)
	}

	// Raw invalid UTF-8 tolerated under `.Invalid_Utf8` is refused by JCS (short and > 32 B SIMD path).
	for bad_utf8 in ([2][]u8{{'"', 0xff, '"'}, {'"', 'a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a','a', 0xff, '"'}}) {
		du, derr := json.build(bad_utf8, .Json, {tolerate = {.Invalid_Utf8}})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&du)
		_, _, uerr := json.write(&du, .Json, {jcs = true})
		_, is_u_ref := uerr.(write.Refused)
		testing.expect(t, is_u_ref)
	}
}

@(test)
validate_jcs_accept_and_reject :: proc(t: ^testing.T) {
	testkit.deadline(t)

	valid := [?]string{
		`null`,
		`true`,
		`false`,
		`0`,
		`1`,
		`-1`,
		`0.000001`,
		`1e-7`,
		`10000000000000000000`,
		`100000000000000000000`,
		`1e+21`,
		`9007199254740992`,
		`""`,
		`"a/b"`,
		`"del:` + "\x7f" + `"`,
		`"\u0000\b\t\n\u000b\f\r\u001f\"\\"`,
		`{}`,
		`[]`,
		`{"a":[1,{"b":2}],"` + "\U00010000" + `":3,"` + "\uE000" + `":4}`,
		`{"a\b":"1","a\n":"2"}`,
	}
	for s in valid {
		err := json.validate_jcs(transmute([]u8)s)
		testing.expectf(t, err == nil, "validate_jcs(%q) rejected: %v", s, err)
	}

	invalid := [?]string{
		``,
		"\xEF\xBB\xBF{}",
		` {}`,
		`{} `,
		"{}\n",
		`{"a": 1}`,
		`{"a" :1}`,
		`[1, 2]`,
		`["\/"]`,
		`["\u007f"]`,
		`["\u0020"]`,
		`["\u00e9"]`,
		`["\u000a"]`,
		`["\u000B"]`,
		`["\uD800"]`,
		`[-0]`,
		`[-0.0]`,
		`[1.0]`,
		`[1e21]`,
		`[1E+21]`,
		`[0.0000001]`,
		`[1e309]`,
		`[9007199254740993]`,
		`[100000000000000000001]`,
		`{"b":1,"a":2}`,
		`{"a":1,"a":2}`,
		`{"\n":1,"\n":2}`,
		`{"\uF000":1,"` + "\U00010000" + `":2}`,
		`{"b":[1,2],"a":3}`,
		`{"a":1,/*c*/"b":2}`,
	}
	for s in invalid {
		err := json.validate_jcs(transmute([]u8)s)
		testing.expectf(t, err != nil, "validate_jcs(%q) unexpectedly accepted", s)
	}

	// Raw invalid UTF-8 byte in string.
	bad_utf8 := []u8{'[', '"', 0x80, '"', ']'}
	testing.expect(t, json.validate_jcs(bad_utf8) != nil)

	// Options rejected on validate_jcs.
	_, tol_bad := json.validate_jcs(transmute([]u8)string(`{}`), {tolerate = {.Invalid_Utf8}}).(tape.Bad_Option)
	testing.expect(t, tol_bad)
	_, dup_bad := json.validate_jcs(transmute([]u8)string(`{}`), {dups = .Last}).(tape.Bad_Option)
	testing.expect(t, dup_bad)

	// Deep nesting (> 64 object levels) with escaped keys exercises heap spill & cleanup.
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	for _ in 0 ..< 80 {
		strings.write_string(&b, `{"\n":`)
	}
	strings.write_string(&b, `1`)
	for _ in 0 ..< 80 {
		strings.write_byte(&b, '}')
	}
	testing.expect_value(t, json.validate_jcs(transmute([]u8)strings.to_string(b)), nil)

	// Unwinding out of 65+ nested objects inside an array then opening a sibling object & 64 nested arrays
	// must not corrupt `objs_len` / `key_buf` on subsequent closes.
	strings.builder_reset(&b)
	strings.write_byte(&b, '[')
	for _ in 0 ..< 65 {
		strings.write_string(&b, `{"\n":`)
	}
	strings.write_string(&b, `1`)
	for _ in 0 ..< 65 {
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `,{"k":1},`)
	for _ in 0 ..< 64 {
		strings.write_byte(&b, '[')
	}
	strings.write_byte(&b, '1')
	for _ in 0 ..< 64 {
		strings.write_byte(&b, ']')
	}
	strings.write_byte(&b, ']')
	testing.expect_value(t, json.validate_jcs(transmute([]u8)strings.to_string(b)), nil)
}
