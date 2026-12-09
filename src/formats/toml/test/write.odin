package toml_tests

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:formats/msgpack"
import "stury:testkit"
import "stury:formats/toml"
import "stury:formats/yaml"

// The TOML writer: a document is written as a text that reads back as the same values, a table's own keys before its
// subtables.

@(private = "file")
JSON_TEXTS := [?]string{
	`{"a":1,"b":"x\ny\"\\","c":[1,2.5,"s",[true,false]],"d":{"e":{"f":1},"g":[{"h":1},{"h":2}]},"i":{}}`,
	`{"d":{"x":1},"a":2,"k":[{"p":[{"q":1}]},{"p":[]}],"m":[{"a":1},2]}`,
	`{"odd key":1,"é":2,"":3,"a.b":{"c.d":4},"-":{"_":[]}}`,
	`{"big":9223372036854775807,"neg":-0,"f":1e5,"g":-2.5E-3}`,
	`{}`,
}

@(test)
json_objects_write_as_toml_that_reads_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for src, k in JSON_TEXTS {
		doc, err := json.build(transmute([]u8)src)
		defer json.destroy(&doc)
		testing.expectf(t, err == nil, "%s: %v", src, err)
		for spec in toml.Spec {
			text, _, werr := toml.write(&doc, spec)
			defer delete(text)
			testing.expectf(t, werr == nil, "%d: %v", k, werr)
			testing.expectf(t, toml.validate(text, spec) == nil, "%d: %v\n%s", k, toml.validate(text, spec), text)
			back, berr := toml.build(text, spec)
			defer toml.destroy(&back)
			testing.expectf(t, berr == nil, "%d: %v", k, berr)
			again, _, aerr := toml.write(&back, spec)
			defer delete(again)
			testing.expectf(t, aerr == nil && string(again) == string(text), "%d: a write of the text differs:\n%s\n%s", k, text, again)
			// Back through JSON, the values are the document's.
			as_json, _, jerr := json.write(&back, .Json, {sort_keys = true})
			defer delete(as_json)
			want, _, _ := json.write(&doc, .Json, {sort_keys = true})
			defer delete(want)
			testing.expectf(t, jerr == nil && string(as_json) == string(want), "%d: %s\nwant %s", k, as_json, want)
		}
	}
}

@(test)
known_texts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, _ := json.build(transmute([]u8)string(`{"d":{"x":1,"y":{"z":"s"}},"a":2,"k":[{"p":1},{"p":2}],"l":[1,[2]]}`))
	defer json.destroy(&doc)
	text, _, err := toml.write(&doc)
	defer delete(text)
	want := "a = 2\nl = [1, [2]]\n\n[d]\nx = 1\n\n[d.y]\nz = \"s\"\n\n[[k]]\np = 1\n\n[[k]]\np = 2\n"
	testing.expectf(t, err == nil && string(text) == want, "%v\n%s", err, text)
}

@(test)
toml_dates_are_kept :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "a = 1979-05-27T07:32:00Z\nb = 07:32:00\nc = \"1979-05-27\"\n"
	doc, err := toml.build(transmute([]u8)src)
	defer toml.destroy(&doc)
	testing.expect(t, err == nil)
	text, _, werr := toml.write(&doc)
	defer delete(text)
	testing.expectf(t, werr == nil && string(text) == src, "%v\n%s", werr, text)
}

@(test)
values_with_no_toml_spelling_are_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for src in ([?]string{`{"a":123456789012345678901234567890}`, `{"a":18446744073709551615}`, `{"a":null}`, `[1]`, `{"a":{"b":[null]}}`, `"s"`}) {
		doc, _ := json.build(transmute([]u8)src)
		defer json.destroy(&doc)
		_, _, err := toml.write(&doc)
		refused, ok := err.(toml.Refused)
		testing.expectf(t, ok && refused.why == .No_Spelling, "%s: %v", src, err)
	}
	doc, _ := json.build(transmute([]u8)string(`{"a":1}`))
	defer json.destroy(&doc)
	_, _, err := toml.write(&doc, .Toml_1_0, {framing = .Lines})
	testing.expect(t, err != nil)
	_ = tape.ROOT
	_ = testkit.deadline
}

// The writer takes the text of a number read from TOML as a TOML number, with no second check of it: signs, underscores,
// exponents, a leading `+`, the bases and the infinite and not-a-number floats are written as the reader's values say.
@(test)
toml_numbers_write_as_the_reader_read_them :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "a = 1\nb = +1\nc = -17\nd = 1_000\ne = 1e3\nf = 1E+3\ng = 6.626e-34\nh = 1_0.5_5\ni = +inf\nj = -inf\nk = nan\nl = +nan\n" +
		"m = 0xDEAD_BEEF\nn = 0o755\no = 0b1010\np = -0.0\nq = +0\nr = 1e400\ns = -9223372036854775808\nu = 5e+22\n"
	want := "a = 1\nb = 1\nc = -17\nd = 1000\ne = 1e3\nf = 1E+3\ng = 6.626e-34\nh = 10.55\ni = inf\nj = -inf\nk = nan\nl = nan\n" +
		"m = 0xdeadbeef\nn = 0o755\no = 0b1010\np = -0.0\nq = 0\nr = 1e400\ns = -9223372036854775808\nu = 5e+22\n"
	doc, err := toml.build(transmute([]u8)src, .Toml_1_0)
	defer toml.destroy(&doc)
	testing.expectf(t, err == nil, "%v", err)
	text, _, werr := toml.write(&doc)
	defer delete(text)
	testing.expectf(t, werr == nil && string(text) == want, "%v\n%s", werr, text)
	back, berr := toml.build(text, .Toml_1_0)
	defer toml.destroy(&back)
	testing.expectf(t, berr == nil, "%v", berr)
	again, _, rerr := toml.write(&back)
	defer delete(again)
	testing.expectf(t, rerr == nil && string(again) == want, "%v\n%s", rerr, again)
}

@(test)
toml_write_partial_dups_v11_utf8_and_deep_dotted :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Partial documents from `toml.scan` are refused with `.Partial`.
	demand, _ := tape.demand_of([][]tape.Step{{tape.Name("a")}})
	defer tape.destroy(&demand)
	part, perr := toml.scan(transmute([]u8)string("a = 1\nb = 2\n"), &demand)
	defer toml.destroy(&part)
	testing.expect(t, perr == nil)
	_, _, pwerr := toml.write(&part)
	pr, pok := pwerr.(toml.Refused)
	testing.expectf(t, pok && pr.why == .Partial, "partial root: %v", pwerr)

	demand2, _ := tape.demand_of([][]tape.Step{{tape.Name("arr"), tape.Index(0)}})
	defer tape.destroy(&demand2)
	part2, perr2 := toml.scan(transmute([]u8)string("arr = [1, 2, 3]\n"), &demand2)
	defer toml.destroy(&part2)
	testing.expect(t, perr2 == nil)
	_, _, pwerr2 := toml.write(&part2)
	pr2, pok2 := pwerr2.(toml.Refused)
	testing.expectf(t, pok2 && pr2.why == .Partial, "partial array: %v", pwerr2)

	// 2. Duplicate keys from non-TOML docs (e.g. JSON built with `dups = .All`) are refused.
	dup_doc, derr := json.build(transmute([]u8)string(`{"a":1,"a":2}`), .Json, {dups = .All})
	defer json.destroy(&dup_doc)
	testing.expect(t, derr == nil)
	for sort in ([?]bool{false, true}) {
		_, _, dwerr := toml.write(&dup_doc, .Toml_1_0, {sort_keys = sort})
		dr, dok := dwerr.(toml.Refused)
		testing.expectf(t, dok && dr.why == .No_Spelling, "dup sort=%v: %v", sort, dwerr)
	}

	// 3. TOML 1.1 no-seconds times/datetimes gain `:00` when written as TOML 1.0.
	v11_src := "t = 07:32\nld = 1979-05-27T07:32\nod1 = 1979-05-27T07:32Z\nod2 = 1979-05-27 07:32+02:00\nd = 1979-05-27\n"
	v11_doc, v11_err := toml.build(transmute([]u8)v11_src, .Toml_1_1)
	defer toml.destroy(&v11_doc)
	testing.expectf(t, v11_err == nil, "v11 build: %v", v11_err)
	as_10, _, w10_err := toml.write(&v11_doc, .Toml_1_0)
	defer delete(as_10)
	want_10 := "t = 07:32:00\nld = 1979-05-27T07:32:00\nod1 = 1979-05-27T07:32:00Z\nod2 = 1979-05-27 07:32:00+02:00\nd = 1979-05-27\n"
	testing.expectf(t, w10_err == nil && string(as_10) == want_10, "v11->v10: %v\n%s", w10_err, as_10)
	testing.expectf(t, toml.validate(as_10, .Toml_1_0) == nil, "validate v10: %v", toml.validate(as_10, .Toml_1_0))

	// 4. `Comment_Foot` on an inline table in TOML 1.1 written as TOML 1.0 (not broken) is reported in `dropped`.
	foot_src := "t = {\n  a = 1,\n  # foot\n}\n"
	foot_doc, foot_err := toml.build(transmute([]u8)foot_src, .Toml_1_1)
	defer toml.destroy(&foot_doc)
	testing.expectf(t, foot_err == nil, "foot build: %v", foot_err)
	foot_out, foot_dropped, foot_werr := toml.write(&foot_doc, .Toml_1_0)
	defer delete(foot_out)
	testing.expectf(t, foot_werr == nil && .Comment_Foot in foot_dropped, "foot dropped: %v %v %q", foot_werr, foot_dropped, foot_out)

	// 5. Invalid UTF-8 in a comment is dropped cleanly, and invalid UTF-8 in a literal string falls back to basic string.
	cmt_buf := transmute([]u8)strings.clone("// bad X comment\n{\"a\": 1}")
	defer delete(cmt_buf)
	bad_cmt, berr := json.build(cmt_buf, .Jsonc)
	defer json.destroy(&bad_cmt)
	testing.expect(t, berr == nil)
	cmt_buf[7] = 0xff
	bad_out, bad_dropped, bwerr := toml.write(&bad_cmt, .Toml_1_0)
	defer delete(bad_out)
	testing.expectf(t, bwerr == nil && .Comment in bad_dropped && toml.validate(bad_out, .Toml_1_0) == nil, "bad utf8 comment: %v %v %q", bwerr, bad_dropped, bad_out)

	lit_buf := transmute([]u8)strings.clone("a = 'badX'\n")
	defer delete(lit_buf)
	lit_doc, lerr := toml.build(lit_buf, .Toml_1_0)
	defer toml.destroy(&lit_doc)
	testing.expect(t, lerr == nil)
	lit_buf[8] = 0xff
	lit_out, _, lwerr := toml.write(&lit_doc, .Toml_1_0)
	defer delete(lit_out)
	testing.expectf(t, lwerr == nil && toml.validate(lit_out, .Toml_1_0) == nil && string(lit_out) == "a = \"bad\ufffd\"\n", "bad utf8 literal: %v %q", lwerr, lit_out)

	// 6. Deep dotted keys (10,000+ levels) write iteratively without native stack overflow.
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	DEPTH :: 10_000
	for i in 0 ..< DEPTH {
		if i > 0 {
			strings.write_byte(&b, '.')
		}
		strings.write_byte(&b, 'a')
	}
	strings.write_string(&b, " = 1\n")
	deep_src := transmute([]u8)strings.to_string(b)
	deep_doc, deep_err := toml.build(deep_src, .Toml_1_0, {budget = {depth = DEPTH + 16}})
	defer toml.destroy(&deep_doc)
	testing.expectf(t, deep_err == nil, "deep build: %v", deep_err)
	deep_out, _, deep_werr := toml.write(&deep_doc, .Toml_1_0)
	defer delete(deep_out)
	testing.expectf(t, deep_werr == nil && string(deep_out) == string(deep_src), "deep write: %v len=%d", deep_werr, len(deep_out))
}

@(test)
toml_is_v1s_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, err := json.build(transmute([]u8)string(`{"a":1,"b":"x\ny","c":[1,2.5],"d":{"e":true},"f":[{"g":1},{"g":2}]}`))
	defer json.destroy(&doc)
	testing.expect(t, err == nil)
	text, _, werr := toml.write(&doc)
	defer delete(text)
	want := "a = 1\nb = \"x\\ny\"\nc = [1, 2.5]\n\n[d]\ne = true\n\n[[f]]\ng = 1\n\n[[f]]\ng = 2\n"
	testing.expectf(t, werr == nil && string(text) == want, "%v\n%s", werr, text)
}

@(test)
a_header_under_dotted_keys_is_written_as_a_header :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "[fruit]\napple.color = \"red\"\n\n[fruit.apple.texture]\nsmooth = true\n\n[[fruit.apple.seeds]]\nsize = 2\n"
	doc, err := toml.build(transmute([]u8)src, .Toml_1_1)
	defer toml.destroy(&doc)
	testing.expect(t, err == nil)
	text, _, werr := toml.write(&doc, .Toml_1_1)
	defer delete(text)
	testing.expectf(t, werr == nil && string(text) == src, "%v\n%s", werr, text)
}

@(test)
a_table_in_braces_keeps_its_comments_in_toml_1_1 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "a = {# lead\n\tb = 1, # one\n\tc = 2,\n\t# foot\n}\n"
	doc, err := toml.build(transmute([]u8)src, .Toml_1_1)
	defer toml.destroy(&doc)
	testing.expect(t, err == nil)
	text, dropped, werr := toml.write(&doc, .Toml_1_1)
	defer delete(text)
	testing.expectf(t, werr == nil && dropped & tape.COMMENTS == {} && string(text) == "a = {\n# lead\nb = 1, # one\nc = 2,\n# foot\n}\n", "%v %v\n%s", werr, dropped, text)
	// A text of 1.0 cannot break a table in braces, so its comments are reported.
	text10, dropped10, werr10 := toml.write(&doc, .Toml_1_0)
	defer delete(text10)
	testing.expectf(t, werr10 == nil && dropped10 & tape.COMMENTS != {} && string(text10) == "a = {b = 1, c = 2}\n", "%v %v\n%s", werr10, dropped10, text10)
}

@(private = "file")
FACT_TEXTS := [?]string{
	"# head\n\na = 1 # one\nb = 0xFF\nc = 1.0\nd = 'lit'\ne = \"\"\"\nml\nx\"\"\"\nf = '''\nmlit\n'''\ng = 1979-05-27T07:32:00Z\n# lead t\n[t] # on t\nx = [1, 2] # xs\n# foot t\n\n[t.u]\ny = {p = 1, q = 2}\n\n[[arr]]\nk = 1\n\n# second\n[[arr]]\nk = 2\n",
	"a.b = 1\na.c = 2\n\"quoted key\" = 3\n'lit key' = 4\n[x.y.z]\nv = true\n",
	"[t]\nx = 1\n# end of t\n\n[u]\ny = 1\n# file end\n",
	"i = inf\nn = nan\nm = -inf\no = 0o17\nb = 0b101\n",
}

// A description of the facts of `doc`: each node's style and tag names and each fact's kind and text.
describe :: proc(doc: ^tape.Document, unordered := false) -> string {
	b: strings.Builder
	lines := make([dynamic]string, context.temp_allocator)
	for _, i in doc.nodes {
		at := tape.Node_Index(i)
		style := tape.STYLE_NAMES[tape.style(doc, at)]
		tag := tape.DATE_NAMES[tape.date_kind(doc, at)]
		line: strings.Builder
		strings.builder_init(&line, context.temp_allocator)
		fmt.sbprintf(&line, "%d %q %q", 0 if unordered else i, style, tag)
		for f in tape.facts_of(doc, at) {
			fmt.sbprintf(&line, " %v:%q", f.kind, string(tape.span_bytes(doc, f.lo, f.n)))
		}
		append(&lines, strings.to_string(line))
	}
	if unordered {
		slice.sort(lines[:])
	}
	for line in lines {
		strings.write_string(&b, line)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

@(test)
toml_facts_are_written_and_read_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for src, k in FACT_TEXTS {
		doc, err := toml.build(transmute([]u8)src)
		defer toml.destroy(&doc)
		testing.expectf(t, err == nil, "%d: %v", k, err)
		text, dropped, werr := toml.write(&doc)
		defer delete(text)
		testing.expectf(t, werr == nil && dropped == {}, "%d: %v %v\n%s", k, werr, dropped, text)
		back, berr := toml.build(text)
		defer toml.destroy(&back)
		testing.expectf(t, berr == nil, "%d: %v\n%s", k, berr, text)
		want, got := describe(&doc), describe(&back)
		defer delete(want)
		defer delete(got)
		testing.expectf(t, want == got, "%d: facts differ\n%s\nwant\n%s\ngot\n%s", k, text, want, got)
	}
}

@(test)
comments_of_other_formats_are_written :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, err := json.build(transmute([]u8)string("// head\n{\n// lead a\n\"a\": 1, // tail a\n\"b\": {\"c\": 2}\n}\n"), .Jsonc)
	defer json.destroy(&doc)
	testing.expect(t, err == nil)
	text, dropped, werr := toml.write(&doc)
	defer delete(text)
	want := "# head\n\n# lead a\na = 1 # tail a\n\n[b]\nc = 2\n"
	testing.expectf(t, werr == nil && dropped == {} && string(text) == want, "%v %v\n%s", werr, dropped, text)
}

@(test)
indent_and_sorted_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, _ := json.build(transmute([]u8)string(`{"b":1,"a":{"z":1,"y":{"q":[{"k":1}]}},"c":{"w":2,"v":3}}`))
	defer json.destroy(&doc)
	text, _, err := toml.write(&doc, .Toml_1_0, {indent = 2, sort_keys = true})
	defer delete(text)
	want := "b = 1\n\n[a]\n  z = 1\n\n  [a.y]\n\n    [[a.y.q]]\n      k = 1\n\n[c]\n  v = 3\n  w = 2\n"
	testing.expectf(t, err == nil && string(text) == want, "%v\n%s", err, text)
	back, berr := toml.build(text)
	defer toml.destroy(&back)
	testing.expect(t, berr == nil)

	// `sort_keys` over a table containing a large inline array (which grows `Writing.members` mid-loop).
	big_src := "z = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]\na = 1\nm = {x = 2, y = 3}\n"
	big_doc, big_err := toml.build(transmute([]u8)big_src)
	defer toml.destroy(&big_doc)
	testing.expect(t, big_err == nil)
	big_out, _, big_werr := toml.write(&big_doc, .Toml_1_0, {sort_keys = true})
	defer delete(big_out)
	testing.expectf(t, big_werr == nil && toml.validate(big_out, .Toml_1_0) == nil, "%v\n%s", big_werr, big_out)
}

@(test)
suite_texts_write_and_read_back_with_their_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	written := 0
	for dir in SUITE {
		if !strings.has_prefix(dir.prefix, "valid/") {
			continue
		}
		for file in dir.files {
			if !strings.has_suffix(file.name, ".toml") {
				continue
			}
			doc, err := toml.build(file.data, .Toml_1_1)
			defer toml.destroy(&doc)
			if err != nil {
				continue
			}
			text, _, werr := toml.write(&doc, .Toml_1_1)
			defer delete(text)
			if werr != nil {
				// A TOML text holds no null, but a value past 64 bits or a key that is a container is refused too.
				continue
			}
			written += 1
			// Known gaps: a comment inside an inline table, and tables a header made under a table of dotted keys, are not
			// written as they were.
			back, berr := toml.build(text, .Toml_1_1)
			defer toml.destroy(&back)
			testing.expectf(t, berr == nil, "%s%s: %v\n%s", dir.prefix, file.name, berr, text)
			want, got := describe(&doc, true), describe(&back, true)
			defer delete(want)
			defer delete(got)
			testing.expectf(t, berr == nil && want == got, "%s%s: facts differ\n%s\nwant\n%s\ngot\n%s", dir.prefix, file.name, text, want, got)
		}
	}
	testing.expect(t, written > 100)
}

@(test)
ascii_option_escapes_non_ascii_strings_and_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	jdoc, jerr := json.build(transmute([]u8)string(`{"b":"xé","a":1,"emoji":"🚀","café":"ok"}`))
	defer json.destroy(&jdoc)
	testing.expect_value(t, jerr, nil)
	for spec in toml.Spec {
		text, dropped, werr := toml.write(&jdoc, spec, {sort_keys = true, ascii = true})
		defer delete(text)
		want := "a = 1\nb = \"x\\u00e9\"\n\"caf\\u00e9\" = \"ok\"\nemoji = \"\\U0001f680\"\n"
		testing.expectf(t, werr == nil && dropped == {} && string(text) == want, "%v: %v %v\n%q", spec, werr, dropped, text)
		for b in text {
			testing.expectf(t, b < 0x80, "non-ascii byte 0x%02x in %q", b, text)
		}
		testing.expect_value(t, toml.validate(text, spec), nil)
		back, berr := toml.build(text, spec)
		defer toml.destroy(&back)
		testing.expect_value(t, berr, nil)
		j_back, _, _ := json.write(&back, .Json, {sort_keys = true})
		defer delete(j_back)
		j_want, _, _ := json.write(&jdoc, .Json, {sort_keys = true})
		defer delete(j_want)
		testing.expect_value(t, string(j_back), string(j_want))
	}

	// Literal and multiline-literal TOML strings with non-ASCII fall back to escaped basic strings under `ascii = true`.
	tsrc := "a = 'café'\nb = '''\nhello 🚀\n'''\n\"ké\" = 'plain'\n"
	tdoc, terr := toml.build(transmute([]u8)tsrc)
	defer toml.destroy(&tdoc)
	testing.expect_value(t, terr, nil)
	tout, _, twerr := toml.write(&tdoc, .Toml_1_0, {ascii = true})
	defer delete(tout)
	testing.expectf(t, twerr == nil && toml.validate(tout, .Toml_1_0) == nil, "%v\n%s", twerr, tout)
	for b in tout {
		testing.expectf(t, b < 0x80, "non-ascii byte 0x%02x in %q", b, tout)
	}
	testing.expect(t, strings.contains(string(tout), `a = "caf\u00e9"`))
	testing.expect(t, strings.contains(string(tout), `\U0001f680`))
	testing.expect(t, strings.contains(string(tout), `"k\u00e9" = 'plain'`))
	tback, tberr := toml.build(tout)
	defer toml.destroy(&tback)
	testing.expect_value(t, tberr, nil)
	testing.expect(t, testkit.values_agree(t, &tdoc, toml.ROOT, &tback, toml.ROOT, {}, "ascii"))

	// Invalid UTF-8 byte under `ascii = true` writes `\ufffd` so output stays pure ASCII.
	bad_buf := transmute([]u8)strings.clone("a = 'badX'\n")
	defer delete(bad_buf)
	bdoc, berr := toml.build(bad_buf)
	defer toml.destroy(&bdoc)
	testing.expect_value(t, berr, nil)
	bad_buf[8] = 0xff
	bout, _, bwerr := toml.write(&bdoc, .Toml_1_0, {ascii = true})
	defer delete(bout)
	testing.expectf(t, bwerr == nil && string(bout) == "a = \"bad\\ufffd\"\n", "%v %q", bwerr, bout)
}

@(test)
yaml_and_cbor_to_toml_inf_nan_styles_and_datetimes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// YAML `.inf` / `-.inf` / `.nan` write natively to TOML.
	ydoc, yerr := yaml.build(transmute([]u8)string("a: .inf\nb: -.inf\nc: .nan\n"))
	defer yaml.destroy(&ydoc)
	testing.expect_value(t, yerr, nil)
	yout, ydrop, ywerr := toml.write(&ydoc)
	defer delete(yout)
	testing.expectf(t, ywerr == nil && ydrop == {} && string(yout) == "a = inf\nb = -inf\nc = nan\n", "%v %v %q", ywerr, ydrop, yout)
	testing.expect_value(t, toml.validate(yout), nil)

	// YAML styles (`single`, block `|`, `>`, `hex`) carry into TOML.
	sdoc, serr := yaml.build(transmute([]u8)string("a: 'single'\nb: |\n  m\n  l\nc: 0xff\nd: 1\ne: \"dq\"\n"))
	defer yaml.destroy(&sdoc)
	testing.expect_value(t, serr, nil)
	sout, _, swerr := toml.write(&sdoc)
	defer delete(sout)
	want_s := "a = 'single'\nb = '''\nm\nl\n'''\nc = 0xff\nd = 1\ne = \"dq\"\n"
	testing.expectf(t, swerr == nil && string(sout) == want_s, "%v\n%q\nwant\n%q", swerr, sout, want_s)
	testing.expect_value(t, toml.validate(sout), nil)

	// YAML `!!timestamp` writes as bare TOML datetime; non-TOML timestamp spelling falls back to string + drops `.Tag`.
	ts_ok_doc, ts_ok_err := yaml.build(transmute([]u8)string("a: !!timestamp 2013-03-21T20:04:00Z\nb: !!timestamp 2013-03-21\n"))
	defer yaml.destroy(&ts_ok_doc)
	testing.expect_value(t, ts_ok_err, nil)
	ts_ok_out, ts_ok_drop, ts_ok_werr := toml.write(&ts_ok_doc)
	defer delete(ts_ok_out)
	testing.expectf(t, ts_ok_werr == nil && ts_ok_drop == {} && string(ts_ok_out) == "a = 2013-03-21T20:04:00Z\nb = 2013-03-21\n", "%v %v %q", ts_ok_werr, ts_ok_drop, ts_ok_out)

	ts_bad_doc, ts_bad_err := yaml.build(transmute([]u8)string("a: !!timestamp 2013-03-21T20:04:00Z\nc: !!timestamp 2013-03-21 20:04:00 -5\n"))
	defer yaml.destroy(&ts_bad_doc)
	testing.expect_value(t, ts_bad_err, nil)
	ts_bad_out, ts_bad_drop, ts_bad_werr := toml.write(&ts_bad_doc)
	defer delete(ts_bad_out)
	testing.expectf(t, ts_bad_werr == nil && .Tag in ts_bad_drop && string(ts_bad_out) == "a = 2013-03-21T20:04:00Z\nc = \"2013-03-21 20:04:00 -5\"\n", "%v %v %q", ts_bad_werr, ts_bad_drop, ts_bad_out)

	// Foreign hex uint > max(i64) is refused instead of emitting an out-of-range TOML integer.
	big_hex, bherr := yaml.build(transmute([]u8)string("big: 0xffffffffffffffff\n"))
	defer yaml.destroy(&big_hex)
	testing.expect_value(t, bherr, nil)
	_, _, bhwerr := toml.write(&big_hex)
	bh_ref, bh_ok := bhwerr.(toml.Refused)
	testing.expectf(t, bh_ok && bh_ref.why == .No_Spelling, "big hex: %v", bhwerr)

	// CBOR tag 0 (RFC 3339 datetime) and tag 1004 (RFC 8943 full-date) write as bare TOML datetimes with 0 dropped facts.
	cw: cbor.Writer
	testing.expect_value(t, cbor.writer_start(&cw), nil)
	testing.expect_value(t, cbor.token(&cw, .Object), nil)
	testing.expect_value(t, cbor.token(&cw, .Key, "a"), nil)
	testing.expect_value(t, cbor.tag(&cw, 0), nil)
	testing.expect_value(t, cbor.token(&cw, .String, "2013-03-21T20:04:00Z"), nil)
	testing.expect_value(t, cbor.token(&cw, .Key, "b"), nil)
	testing.expect_value(t, cbor.tag(&cw, 1004), nil)
	testing.expect_value(t, cbor.token(&cw, .String, "2013-03-21"), nil)
	testing.expect_value(t, cbor.token(&cw, .Close), nil)
	cbor_bytes, cerr := cbor.writer_end(&cw)
	defer delete(cbor_bytes)
	testing.expect_value(t, cerr, nil)

	cdoc, cberr := cbor.build(cbor_bytes)
	defer cbor.destroy(&cdoc)
	testing.expect_value(t, cberr, nil)
	ctoml, cdrop, cwerr := toml.write(&cdoc)
	defer delete(ctoml)
	testing.expectf(t, cwerr == nil && cdrop == {} && string(ctoml) == "a = 2013-03-21T20:04:00Z\nb = 2013-03-21\n", "%v %v %q", cwerr, cdrop, ctoml)

	// CBOR with non-datetime tag 32 (URI) reports `.Tag_Number` in `dropped`.
	cw2: cbor.Writer
	testing.expect_value(t, cbor.writer_start(&cw2), nil)
	testing.expect_value(t, cbor.token(&cw2, .Object), nil)
	testing.expect_value(t, cbor.token(&cw2, .Key, "a"), nil)
	testing.expect_value(t, cbor.tag(&cw2, 0), nil)
	testing.expect_value(t, cbor.token(&cw2, .String, "2013-03-21T20:04:00Z"), nil)
	testing.expect_value(t, cbor.token(&cw2, .Key, "b"), nil)
	testing.expect_value(t, cbor.tag(&cw2, 32), nil)
	testing.expect_value(t, cbor.token(&cw2, .String, "https://example.com"), nil)
	testing.expect_value(t, cbor.token(&cw2, .Close), nil)
	cbor_bytes2, cerr2 := cbor.writer_end(&cw2)
	defer delete(cbor_bytes2)
	testing.expect_value(t, cerr2, nil)

	cdoc2, cberr2 := cbor.build(cbor_bytes2)
	defer cbor.destroy(&cdoc2)
	testing.expect_value(t, cberr2, nil)
	ctoml2, cdrop2, cwerr2 := toml.write(&cdoc2)
	defer delete(ctoml2)
	testing.expectf(t, cwerr2 == nil && .Tag_Number in cdrop2 && string(ctoml2) == "a = 2013-03-21T20:04:00Z\nb = \"https://example.com\"\n", "%v %v %q", cwerr2, cdrop2, ctoml2)

	// Round-trip: TOML datetimes -> YAML (`!!timestamp`) and TOML datetimes -> CBOR (tag 0 & tag 1004).
	tdoc, terr := toml.build(ctoml)
	defer toml.destroy(&tdoc)
	testing.expect_value(t, terr, nil)
	yaml_out, yaml_drop, yaml_werr := yaml.write(&tdoc, .Yaml_1_2, {indent = 2})
	defer delete(yaml_out)
	testing.expectf(t, yaml_werr == nil && yaml_drop == {} && string(yaml_out) == "a: !!timestamp 2013-03-21T20:04:00Z\nb: !!timestamp 2013-03-21\n", "%v %v %q", yaml_werr, yaml_drop, yaml_out)

	cbor_out, cbor_drop, cbor_werr := cbor.write(&tdoc)
	defer delete(cbor_out)
	testing.expectf(t, cbor_werr == nil && .Tag not_in cbor_drop && string(cbor_out) == "\xA2\x61a\xC0\x74" + "2013-03-21T20:04:00Z" + "\x61b\xD9\x03\xEC\x6A" + "2013-03-21", "%v %v % x", cbor_werr, cbor_drop, cbor_out)
}

@(test)
msgpack_timestamp_writes_valid_toml_datetime :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Map `{"t": timestamp32(1704067200)}` -> `2024-01-01T00:00:00Z`.
	mp := []u8{0x81, 0xa1, 't', 0xd6, 0xff, 0x65, 0x92, 0x00, 0x80}
	doc, berr := msgpack.build(mp)
	defer msgpack.destroy(&doc)
	testing.expect_value(t, berr, nil)

	out, _, werr := toml.write(&doc)
	defer delete(out)
	testing.expectf(t, werr == nil && string(out) == "t = 2024-01-01T00:00:00Z\n", "msgpack timestamp -> toml: err=%v out=%q", werr, out)

	chk, chk_err := toml.build(out)
	defer toml.destroy(&chk)
	testing.expect_value(t, chk_err, nil)
	tn, tp := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "t")
	testing.expect_value(t, tp, tape.Presence.Found)
	testing.expect_value(t, tape.date_kind(&chk, tn), tape.Date_Kind.Datetime)
}

@(test)
cbor_tag1_and_msgpack_ext_timestamp_to_toml :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. CBOR Tag 1 (int, negative int, fractional float epoch) -> TOML UTC offset datetimes with 0 dropped facts.
	{
		cw: cbor.Writer
		testing.expect_value(t, cbor.writer_start(&cw), nil)
		testing.expect_value(t, cbor.token(&cw, .Object), nil)
		testing.expect_value(t, cbor.token(&cw, .Key, "i"), nil)
		testing.expect_value(t, cbor.tag(&cw, 1), nil)
		testing.expect_value(t, cbor.token(&cw, .Number, "1700000000"), nil)
		testing.expect_value(t, cbor.token(&cw, .Key, "neg"), nil)
		testing.expect_value(t, cbor.tag(&cw, 1), nil)
		testing.expect_value(t, cbor.token(&cw, .Number, "-86400"), nil)
		testing.expect_value(t, cbor.token(&cw, .Key, "f"), nil)
		testing.expect_value(t, cbor.tag(&cw, 1), nil)
		testing.expect_value(t, cbor.token(&cw, .Number, "1700000000.25"), nil)
		testing.expect_value(t, cbor.token(&cw, .Close), nil)
		cbytes, cerr := cbor.writer_end(&cw)
		defer delete(cbytes)
		testing.expect_value(t, cerr, nil)

		cdoc, cberr := cbor.build(cbytes)
		defer cbor.destroy(&cdoc)
		testing.expect_value(t, cberr, nil)

		out, drop, werr := toml.write(&cdoc)
		defer delete(out)
		want := "i = 2023-11-14T22:13:20Z\nneg = 1969-12-31T00:00:00Z\nf = 2023-11-14T22:13:20.25Z\n"
		testing.expectf(t, werr == nil && drop == {} && string(out) == want, "cbor tag1->toml: err=%v drop=%v out=%q", werr, drop, string(out))
		testing.expect_value(t, toml.validate(out), nil)
	}

	// 2. CBOR Tag 1 with NaN falls back to `nan` and reports `.Tag_Number` in `dropped`.
	{
		// CBOR: {"x": tag(1, NaN)}
		cbytes := []u8{0xa1, 0x61, 'x', 0xc1, 0xf9, 0x7e, 0x00}
		cdoc, cberr := cbor.build(cbytes)
		defer cbor.destroy(&cdoc)
		testing.expect_value(t, cberr, nil)

		out, drop, werr := toml.write(&cdoc)
		defer delete(out)
		testing.expectf(t, werr == nil && .Tag_Number in drop && string(out) == "x = nan\n", "cbor tag1 nan->toml: err=%v drop=%v out=%q", werr, drop, string(out))
	}

	// 3. MsgPack `ext -1` timestamps (32-bit, 64-bit with nanos, 96-bit negative epoch) decode to valid TOML datetimes
	// and do NOT falsely report `.Tag_Number` as dropped!
	{
		mw: msgpack.Writer
		testing.expect_value(t, msgpack.writer_start(&mw, .Compact), nil)
		testing.expect_value(t, msgpack.token(&mw, .Object), nil)
		testing.expect_value(t, msgpack.token(&mw, .Key, "t32"), nil)
		testing.expect_value(t, msgpack.timestamp(&mw, 1_700_000_000, 0), nil)
		testing.expect_value(t, msgpack.token(&mw, .Key, "t64"), nil)
		testing.expect_value(t, msgpack.timestamp(&mw, 1_700_000_000, 123_456_000), nil)
		testing.expect_value(t, msgpack.token(&mw, .Key, "t96"), nil)
		testing.expect_value(t, msgpack.timestamp(&mw, -86400, 500_000_000), nil)
		testing.expect_value(t, msgpack.token(&mw, .Close), nil)
		mbytes, merr := msgpack.writer_end(&mw)
		defer delete(mbytes)
		testing.expect_value(t, merr, nil)

		mdoc, mberr := msgpack.build(mbytes, .Compact)
		defer msgpack.destroy(&mdoc)
		testing.expect_value(t, mberr, nil)

		out, drop, werr := toml.write(&mdoc)
		defer delete(out)
		want := "t32 = 2023-11-14T22:13:20Z\nt64 = 2023-11-14T22:13:20.123456Z\nt96 = 1969-12-31T00:00:00.5Z\n"
		testing.expectf(t, werr == nil && drop == {} && string(out) == want, "msgpack ts->toml: err=%v drop=%v out=%q", werr, drop, string(out))
		testing.expect_value(t, toml.validate(out), nil)
	}

	// 4. MsgPack doc with BOTH `ext -1` timestamp and custom `ext 42` still reports `.Tag_Number` for `ext 42`.
	{
		mw: msgpack.Writer
		testing.expect_value(t, msgpack.writer_start(&mw, .Compact), nil)
		testing.expect_value(t, msgpack.token(&mw, .Object), nil)
		testing.expect_value(t, msgpack.token(&mw, .Key, "ts"), nil)
		testing.expect_value(t, msgpack.timestamp(&mw, 1_700_000_000, 0), nil)
		testing.expect_value(t, msgpack.token(&mw, .Key, "e"), nil)
		testing.expect_value(t, msgpack.ext(&mw, 42, {0x01, 0x02}), nil)
		testing.expect_value(t, msgpack.token(&mw, .Close), nil)
		mbytes, merr := msgpack.writer_end(&mw)
		defer delete(mbytes)
		testing.expect_value(t, merr, nil)

		mdoc, mberr := msgpack.build(mbytes, .Compact)
		defer msgpack.destroy(&mdoc)
		testing.expect_value(t, mberr, nil)

		out, drop, werr := toml.write(&mdoc)
		defer delete(out)
		testing.expectf(t, werr == nil && .Tag_Number in drop, "msgpack ext42->toml: err=%v drop=%v out=%q", werr, drop, string(out))
		testing.expect(t, strings.contains(string(out), "ts = 2023-11-14T22:13:20Z"))
		testing.expect_value(t, toml.validate(out), nil)
	}
}

@(test)
toml_leap_second_rfc3339_and_binary_conversion :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Non-23:59 UTC offset leap seconds are rejected per RFC 3339 §5.7 so CBOR/MsgPack conversion never loses datetime tags.
	for bad in ([?]string{"t = 1990-01-01T00:00:60Z\n", "t = 2016-12-31T12:00:60Z\n", "t = 2024-01-01T23:59:60+00:01\n"}) {
		testing.expectf(t, toml.validate(transmute([]u8)bad) != nil, "expected bad leap second rejected: %q", bad)
	}
	// Local times/datetimes without an offset keep `:60` (since local 00:00:60 may be UTC 23:59:60).
	for local_ok in ([?]string{"t = 00:00:60\n", "t = 1990-01-01T00:00:60\n"}) {
		testing.expectf(t, toml.validate(transmute([]u8)local_ok) == nil, "expected local leap second accepted: %q", local_ok)
	}
	// Valid UTC 23:59 leap seconds parse in TOML and convert cleanly to CBOR Tag 0 and MessagePack `ext -1`.
	for good in ([?]string{"t = 1990-12-31T23:59:60Z\n", "t = 1991-01-01T00:00:60+00:01\n"}) {
		doc, berr := toml.build(transmute([]u8)good)
		defer toml.destroy(&doc)
		testing.expectf(t, berr == nil, "build %q: %v", good, berr)

		cbytes, cdrop, cwerr := cbor.write(&doc, .Preferred)
		defer delete(cbytes)
		testing.expectf(t, cwerr == nil && .Tag not_in cdrop && .Tag_Number not_in cdrop, "cbor.write %q: err=%v drop=%v", good, cwerr, cdrop)
		testing.expect_value(t, cbor.validate(cbytes, .Preferred), nil)
		// Verify CBOR tag 0 (`0xc0`) was emitted for the datetime value.
		testing.expectf(t, len(cbytes) > 4 && cbytes[3] == 0xC0, "expected CBOR tag 0 for %q, got % x", good, cbytes)

		mbytes, mdrop, mwerr := msgpack.write(&doc, .Compact)
		defer delete(mbytes)
		testing.expectf(t, mwerr == nil && .Tag not_in mdrop && .Tag_Number not_in mdrop, "msgpack.write %q: err=%v drop=%v", good, mwerr, mdrop)
		testing.expect_value(t, msgpack.validate(mbytes, .Compact), nil)
		// Verify MessagePack timestamp `ext -1` (`0xd6 0xff` fixext 4) was emitted for the datetime value.
		testing.expectf(t, len(mbytes) > 5 && mbytes[3] == 0xD6 && mbytes[4] == 0xFF, "expected MsgPack ext -1 for %q, got % x", good, mbytes)
	}
}

@(test)
token_tape_extended_nonfinite_refused_by_json_accepted_by_toml :: proc(t: ^testing.T) {
	testkit.deadline(t)
	tt: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt, false, 0, context.allocator), nil)
	defer write.token_tape_drop(&tt)
	tt.allow_nonfinite = true

	testing.expect_value(t, write.token_tape_take(&tt, .Object, ""), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "a"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Number, "NaN"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "b"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Number, "Inf"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "c"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Number, "-Infinity"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Close, ""), nil)

	doc, derr := write.token_tape_document(&tt)
	testing.expect_value(t, derr, nil)

	// Strict JSON MUST refuse non-finite numbers from `TOKEN_FORMAT_EXTENDED` (never emit raw `NaN`).
	jout, _, jerr := json.write(&doc, .Json)
	defer delete(jout)
	jref, is_jref := jerr.(json.Refused)
	testing.expectf(t, is_jref && jref.why == .No_Spelling, "expected JSON refusal for Token_Tape NaN, got err=%v out=%q", jerr, jout)

	// TOML succeeds and emits native `nan`, `inf`, `-inf`.
	tout, _, terr := toml.write(&doc)
	defer delete(tout)
	testing.expectf(t, terr == nil && string(tout) == "a = nan\nb = inf\nc = -inf\n", "toml.write: err=%v out=%q", terr, tout)
	testing.expect_value(t, toml.validate(tout), nil)
}

@(test)
dotted_inline_write_oom_sweep :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Dotted-key + inline container write OOM sweep: catches `put_inline` `t.dots`/`frame.outer` leak.
	dotted_src := transmute([]u8)string("a.b.c = { x = [1, 2], y = { z = \"hi\" } }\na.b.d = [3, 4]\n")
	doc, derr := toml.build(dotted_src)
	defer toml.destroy(&doc)
	testing.expect_value(t, derr, nil)

	sww := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		d := (^tape.Document)(data)
		out, _, err := toml.write(d, .Toml_1_1, {indent = 2}, a)
		if err == nil {
			delete(out, a)
		}
	}, &doc)
	testing.expectf(t, sww.bad == 0 && sww.refused >= 1, "dotted inline write OOM sweep: %v", sww)
}
