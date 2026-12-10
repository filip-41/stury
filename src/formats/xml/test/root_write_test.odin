package xml_tests

import "core:testing"
import "stury:formats/dsv"
import "stury:formats/html"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/xml"

@(test)
xml_root_option_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Read-side rejects write-only `Xml_Options.root`.
	src := transmute([]u8)string(`<a/>`)
	_, berr := xml.build(src, .Xml, {format = tape.Xml_Options{root = "wrap"}})
	testing.expect_value(t, berr, tape.Error(tape.Bad_Option{"format"}))
	testing.expect_value(t, xml.validate(src, .Xml, {format = tape.Xml_Options{root = "wrap"}}), tape.Error(tape.Bad_Option{"format"}))
	_, herr := html.build(src, .Html, {format = tape.Xml_Options{root = "wrap"}})
	testing.expect_value(t, herr, tape.Error(tape.Bad_Option{"format"}))

	// Write-side rejects read-only `Xml_Options` fields and invalid XML names.
	doc, derr := json.build(transmute([]u8)string(`{"a":1}`))
	defer json.destroy(&doc)
	testing.expect(t, derr == nil)

	_, _, e_infer := xml.write(&doc, .Xml, {format = tape.Xml_Options{infer = true}})
	testing.expect_value(t, e_infer, xml.Write_Error(tape.Bad_Option{"format"}))

	_, _, e_arr := xml.write(&doc, .Xml, {format = tape.Xml_Options{arrays = .Always}})
	testing.expect_value(t, e_arr, xml.Write_Error(tape.Bad_Option{"format"}))

	_, _, e_trans := xml.write(&doc, .Xml, {format = tape.Xml_Options{transcoded = true}})
	testing.expect_value(t, e_trans, xml.Write_Error(tape.Bad_Option{"format"}))

	for bad in ([]string{"123", "a:b", "#text", "a b", "<x>"}) {
		_, _, err := xml.write(&doc, .Xml, {format = tape.Xml_Options{root = bad}})
		testing.expectf(t, err == xml.Write_Error(tape.Bad_Option{"root"}), "root %q: got %v", bad, err)
	}

	// Token writer rejects invalid root and read-only fields too.
	w: xml.Writer
	testing.expect_value(t, xml.writer_start(&w, .Xml, {format = tape.Xml_Options{root = "1bad"}}), xml.Write_Error(tape.Bad_Option{"root"}))
	testing.expect_value(t, xml.writer_start(&w, .Xml, {format = tape.Xml_Options{infer = true}}), xml.Write_Error(tape.Bad_Option{"format"}))
	testing.expect_value(t, xml.writer_start(&w, .Xml, {format = tape.Xml_Options{transcoded = true}}), xml.Write_Error(tape.Bad_Option{"format"}))
}

@(test)
xml_root_wraps_json_values :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		json_in: string,
		root:    string,
		want:    string,
	}
	cases := [?]Case{
		// Objects: 0, 1, N keys, nested arrays, mixed #text
		{`{}`, "root", `<root/>`},
		{`{"a":1}`, "root", `<root><a>1</a></root>`},
		{`{"a":1,"b":"x&y"}`, "root", `<root><a>1</a><b>x&amp;y</b></root>`},
		{`{"a":[1,2]}`, "root", `<root><a>1</a><a>2</a></root>`},
		{`{"#text":"hi","b":"x"}`, "root", `<root>hi<b>x</b></root>`},
		// Scalars & null
		{`null`, "val", `<val/>`},
		{`true`, "val", `<val>true</val>`},
		{`42`, "val", `<val>42</val>`},
		{`"a<b&c>d"`, "val", `<val>a&lt;b&amp;c&gt;d</val>`},
		// Arrays
		{`[]`, "items", `<items/>`},
		{`[1,"x",null]`, "items", `<items><item>1</item><item>x</item><item/></items>`},
		{`[{"a":1},{"b":2}]`, "items", `<items><item><a>1</a></item><item><b>2</b></item></items>`},
	}

	for c in cases {
		doc, derr := json.build(transmute([]u8)c.json_in)
		defer json.destroy(&doc)
		testing.expectf(t, derr == nil, "parse %s: %v", c.json_in, derr)

		out, _, werr := xml.write(&doc, .Xml, {format = tape.Xml_Options{root = c.root}})
		defer delete(out)
		testing.expectf(t, werr == nil && string(out) == c.want, "%s with root=%s: err=%v got=%q want=%q", c.json_in, c.root, werr, string(out), c.want)
		testing.expectf(t, xml.validate(out) == nil, "invalid xml output %q", string(out))
	}

	// Nested array inside wrapped root array is still refused.
	nested, nerr := json.build(transmute([]u8)string(`[[1,2]]`))
	defer json.destroy(&nested)
	testing.expect(t, nerr == nil)
	_, _, rerr := xml.write(&nested, .Xml, {format = tape.Xml_Options{root = "items"}})
	r, is_refused := rerr.(xml.Refused)
	testing.expectf(t, is_refused && r.why == .No_Spelling, "nested array: got %v", rerr)
}

@(test)
xml_root_pretty_and_ascii :: proc(t: ^testing.T) {
	testkit.deadline(t)

	doc, derr := json.build(transmute([]u8)string(`[{"a":"é"},{"b":2}]`))
	defer json.destroy(&doc)
	testing.expect(t, derr == nil)

	out, _, werr := xml.write(&doc, .Xml, {indent = 2, ascii = true, format = tape.Xml_Options{root = "list"}})
	defer delete(out)
	want := "<list>\n  <item>\n    <a>&#xe9;</a>\n  </item>\n  <item>\n    <b>2</b>\n  </item>\n</list>\n"
	testing.expectf(t, werr == nil && string(out) == want, "err=%v\ngot:\n%s\nwant:\n%s", werr, string(out), want)
}

@(test)
xml_root_preserves_prolog_epilog_and_subtrees :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Existing XML with prolog (directive, doctype) and epilog wrapped in synthetic root.
	src := "<?xml version=\"1.0\"?><!--pre--><a k=\"1\">hi</a>\n<!--post-->"
	xdoc, xerr := xml.build(transmute([]u8)src)
	defer xml.destroy(&xdoc)
	testing.expect(t, xerr == nil)

	out, dropped, werr := xml.write(&xdoc, .Xml, {format = tape.Xml_Options{root = "wrap"}})
	defer delete(out)
	want := "<?xml version=\"1.0\"?><wrap><!--pre--><a k=\"1\">hi</a></wrap>\n<!--post-->"
	testing.expectf(t, werr == nil && dropped == {} && string(out) == want, "err=%v dropped=%v got=%q", werr, dropped, string(out))
	testing.expect(t, xml.validate(out) == nil)

	// Writing a non-root subtree node with `--root`.
	jdoc, jerr := json.build(transmute([]u8)string(`{"users":[{"name":"Ada"},{"name":"Grace"}]}`))
	defer json.destroy(&jdoc)
	testing.expect(t, jerr == nil)
	users_node, pres := tape.member(tape.Reader{doc = &jdoc}, tape.ROOT, "users")
	testing.expect(t, pres == .Found)

	sub_out, _, serr := xml.write(&jdoc, .Xml, {node = users_node, format = tape.Xml_Options{root = "users"}})
	defer delete(sub_out)
	testing.expectf(t, serr == nil && string(sub_out) == `<users><item><name>Ada</name></item><item><name>Grace</name></item></users>`, "err=%v got=%q", serr, string(sub_out))

	// Token writer with `Xml_Options{root = "rows"}` writing an array.
	w: xml.Writer
	testing.expect(t, xml.writer_start(&w, .Xml, {format = tape.Xml_Options{root = "rows"}}) == nil)
	for s in ([]struct{kind: xml.Token_Kind, text: string}{
		{.Array, ""},
		{.Object, ""}, {.Key, "id"}, {.Number, "1"}, {.Close, ""},
		{.Object, ""}, {.Key, "id"}, {.Number, "2"}, {.Close, ""},
		{.Close, ""},
	}) {
		testing.expect(t, xml.token(&w, s.kind, s.text) == nil)
	}
	tout, terr := xml.writer_end(&w)
	defer delete(tout)
	testing.expectf(t, terr == nil && string(tout) == `<rows><item><id>1</id></item><item><id>2</id></item></rows>`, "err=%v got=%q", terr, string(tout))
}

@(test)
xml_root_tabular_and_subtree_foot_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Tabular CSV document with `--root` must emit real column names inside `<item>`, not `<item>` for each cell.
	cdoc, cerr := dsv.build(transmute([]u8)string("a,b\n1,2\n3,4\n"), .Csv)
	defer dsv.destroy(&cdoc)
	testing.expect(t, cerr == nil)

	cout, _, cwerr := xml.write(&cdoc, .Xml, {format = tape.Xml_Options{root = "rows"}})
	defer delete(cout)
	testing.expectf(t, cwerr == nil && string(cout) == `<rows><item><a>1</a><b>2</b></item><item><a>3</a><b>4</b></item></rows>`, "err=%v got=%q", cwerr, string(cout))
	testing.expect(t, xml.validate(cout) == nil)

	// Tabular column names must still be validated as XML names.
	bad_csv, bcerr := dsv.build(transmute([]u8)string("bad col,b\n1,2\n"), .Csv)
	defer dsv.destroy(&bad_csv)
	testing.expect(t, bcerr == nil)
	_, _, brerr := xml.write(&bad_csv, .Xml, {format = tape.Xml_Options{root = "rows"}})
	_, is_refused := brerr.(xml.Refused)
	testing.expectf(t, is_refused, "expected Refused on invalid CSV column name, got %v", brerr)

	// Non-root subtree write with `root` keeps element-interior `.Comment_Foot` inside `</root>`
	// and does not self-close `.Null` elements that hold a foot comment.
	xdoc, xerr := xml.build(transmute([]u8)string(`<doc><p>hi<!--inner--></p><q><!--only--></q></doc>`))
	defer xml.destroy(&xdoc)
	testing.expect(t, xerr == nil)

	root_doc, rres := tape.member(tape.Reader{doc = &xdoc}, tape.ROOT, "doc")
	testing.expect(t, rres == .Found)
	p_node, pres := tape.member(tape.Reader{doc = &xdoc}, root_doc, "p")
	testing.expect(t, pres == .Found)
	q_node, qres := tape.member(tape.Reader{doc = &xdoc}, root_doc, "q")
	testing.expect(t, qres == .Found)

	p_out, _, perr := xml.write(&xdoc, .Xml, {node = p_node, format = tape.Xml_Options{root = "p"}})
	defer delete(p_out)
	testing.expectf(t, perr == nil && string(p_out) == `<p>hi<!--inner--></p>`, "err=%v got=%q", perr, string(p_out))

	q_out, _, qerr := xml.write(&xdoc, .Xml, {node = q_node, format = tape.Xml_Options{root = "q"}})
	defer delete(q_out)
	testing.expectf(t, qerr == nil && string(q_out) == `<q><!--only--></q>`, "err=%v got=%q", qerr, string(q_out))
}
