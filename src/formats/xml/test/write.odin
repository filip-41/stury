package xml_tests

import "core:fmt"
import "core:io"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:formats/dsv"
import "stury:formats/html"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import "stury:testkit"
import "stury:formats/xml"

// The XML writer: a document is written as a text that reads back as the same values, attributes and comments, and a
// value with no element to stand for it is refused.

@(private = "file")
SAME := [?]string{
	`<a/>`,
	`<a>text &amp; &lt;more&gt;</a>`,
	`<a x="1" y='2'><b>1</b><b>2</b><c/><d k="v">t</d></a>`,
	`<a>one<b/>two<b>x</b>three</a>`,
	`<a><b><c><d/></c></b></a>`,
	`<a><!--note--><b/></a>`,
}

@(test)
xml_texts_write_as_themselves :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for src, k in SAME {
		doc, err := xml.build(transmute([]u8)src)
		defer xml.destroy(&doc)
		testing.expectf(t, err == nil, "%s: %v", src, err)
		text, _, werr := xml.write(&doc)
		defer delete(text)
		want := src
		if k == 2 {
			want = `<a x="1" y="2"><b>1</b><b>2</b><c/><d k="v">t</d></a>`
		}
		testing.expectf(t, werr == nil && string(text) == want, "%s: %v\n%s", src, werr, text)
		testing.expectf(t, xml.validate(text) == nil, "%s: %v", text, xml.validate(text))
		back, berr := xml.build(text)
		defer xml.destroy(&back)
		testing.expectf(t, berr == nil, "%v", berr)
		testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {facts = {.Attribute, .Comment}}, "xml")
	}
}

@(test)
json_objects_write_as_xml :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		json, xml: string,
	}
	cases := [?]Case{
		{`{"a":{"b":[1,2],"c":null,"#text":"t<","d":{"e":true}}}`, `<a><b>1</b><b>2</b><c/>t&lt;<d><e>true</e></d></a>`},
		{`{"a":"x"}`, `<a>x</a>`},
		{`{"a":{"b":[{"c":1},{"c":2}]}}`, `<a><b><c>1</c></b><b><c>2</c></b></a>`},
	}
	for c, k in cases {
		doc, _ := json.build(transmute([]u8)c.json)
		defer json.destroy(&doc)
		text, _, err := xml.write(&doc)
		defer delete(text)
		testing.expectf(t, err == nil && string(text) == c.xml, "%d: %v\n%s", k, err, text)
		testing.expectf(t, xml.validate(text) == nil, "%d: %s", k, text)
	}
}

@(test)
json_attribute_and_text_members_write_as_xml :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		json, xml: string,
	}
	cases := [?]Case{
		{`{"a":{"@id":"1","b":"x","#text":"t"}}`, `<a id="1"><b>x</b>t</a>`},
		{`{"a":{"@id":"1","#text":"t"}}`, `<a id="1">t</a>`},
		{`{"a":{"@id":"1"}}`, `<a id="1"/>`},
		{`{"a":{"@n":42,"@b":true,"@z":null}}`, `<a n="42" b="true" z=""/>`},
		{`{"a":{"@x":"a&b<c\"d"}}`, `<a x="a&amp;b&lt;c&quot;d"/>`},
		{`{"a":{"@id":"1","b":[1,2]}}`, `<a id="1"><b>1</b><b>2</b></a>`},
	}
	for c, k in cases {
		doc, jerr := json.build(transmute([]u8)c.json)
		defer json.destroy(&doc)
		testing.expectf(t, jerr == nil, "%d build: %v", k, jerr)
		text, _, err := xml.write(&doc)
		defer delete(text)
		testing.expectf(t, err == nil && string(text) == c.xml, "%d: %v\n%s", k, err, text)
		testing.expectf(t, xml.validate(text) == nil, "%d: %s", k, text)
	}

	for bad in ([?]string{
		`{"a":{"@1bad":"x"}}`,
		`{"a":{"@x":{"b":1}}}`,
		`{"a":{"@x":[1]}}`,
	}) {
		doc, jerr := json.build(transmute([]u8)bad)
		defer json.destroy(&doc)
		testing.expectf(t, jerr == nil, "build %q: %v", bad, jerr)
		_, _, err := xml.write(&doc)
		ref, ok := err.(write.Refused)
		testing.expectf(t, ok && ref.why == .No_Spelling, "%q: %v", bad, err)
	}

	// `--root` carries `@` members as attributes on the synthetic wrapper.
	root_doc, rerr := json.build(transmute([]u8)string(`{"@id":"1","b":"x"}`))
	defer json.destroy(&root_doc)
	testing.expect_value(t, rerr, nil)
	root_out, _, root_werr := xml.write(&root_doc, .Xml, {format = tape.Xml_Options{root = "wrap"}})
	defer delete(root_out)
	testing.expectf(t, root_werr == nil && string(root_out) == `<wrap id="1"><b>x</b></wrap>`, "root: %v %s", root_werr, root_out)
}

@(test)
plain_json_mixed_content_refuses_unless_allowed :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, jerr := json.build(transmute([]u8)string(`{"a":{"#text":["before "," after"],"b":"x"}}`))
	defer json.destroy(&doc)
	testing.expect_value(t, jerr, nil)

	_, _, err := xml.write(&doc)
	ref, ok := err.(write.Refused)
	testing.expectf(t, ok && ref.why == .No_Spelling, "expected mixed-content refusal, got %v", err)

	out, _, werr := xml.write(&doc, .Xml, {format = tape.Xml_Options{allow_mixed = true}})
	defer delete(out)
	testing.expectf(t, werr == nil && string(out) == `<a>before  after<b>x</b></a>`, "allow: %v %s", werr, out)
	testing.expect_value(t, xml.validate(out), nil)
}

@(test)
values_with_no_element_are_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for src in ([?]string{`{"a":[]}`, `{"a":[[1]]}`, `{"a":1,"b":2}`, `[1]`, `{"a b":1}`, `{"1a":1}`, `{"a":"\u0001"}`, `{"a":[1],"#text":2}`, `{"a":{"b":{"#text":{"c":1}}}}`}) {
		doc, _ := json.build(transmute([]u8)src)
		defer json.destroy(&doc)
		text, _, err := xml.write(&doc)
		defer delete(text)
		refused, ok := err.(write.Refused)
		testing.expectf(t, ok && refused.why == .No_Spelling, "%s: %v %s", src, err, text)
	}
	doc, _ := json.build(transmute([]u8)string(`{"a":1}`))
	defer json.destroy(&doc)
	_, _, err := xml.write(&doc, .Xml, {sort_keys = true})
	testing.expect(t, err != nil)
}

// The writer copies a text of an XML read that its reader read with no decode as it stands, so such a text must hold
// no byte that would need a reference: no `<`, `&` or CR, and no control byte but tab and line feed.
@(test)
xml_texts_with_no_decode_hold_no_byte_to_escape :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sources := [?]string{
		"<a>1 > 0</a>",
		"<a>x &gt; y &amp; z</a>",
		"<a><![CDATA[<&>]]></a>",
		"<a>l1\r\nl2</a>",
		"<a>tab\there\nline</a>",
		"<a>a &#60; b<b/>c &#13; d</a>",
		"<a><b>1</b><b>x > y</b><!--c--><b>]]&gt;</b></a>",
	}
	for src in sources {
		doc, err := xml.build(transmute([]u8)src)
		defer xml.destroy(&doc)
		testing.expectf(t, err == nil, "%q: %v", src, err)
		for n, i in doc.nodes {
			if n.kind != .String || n.role != .Value || n.spelling & tape.SPELLING_DECODE != 0 {
				continue
			}
			for c in tape.span_bytes(&doc, n.lo, n.n) {
				bad := c == '<' || c == '&' || c == '\r' || c < 0x20 && c != '\t' && c != '\n'
				testing.expectf(t, !bad, "%q: node %d holds byte %d with no decode", src, i, c)
			}
		}
		text, _, werr := xml.write(&doc)
		defer delete(text)
		testing.expectf(t, werr == nil && xml.validate(text) == nil, "%q: %v\n%s", src, werr, text)
		back, berr := xml.build(text)
		defer xml.destroy(&back)
		testing.expectf(t, berr == nil, "%q: %v", text, berr)
		testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {facts = {.Attribute, .Comment}}, "xml")
	}
}

@(test)
xml_write_hardening_and_consistency :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Spec 0x80 (deleted FROM_TOKENS bit) is refused with Bad_Option{"spec"}.
	doc, _ := json.build(transmute([]u8)string(`{"a":1}`))
	defer json.destroy(&doc)
	_, _, serr := xml.write(&doc, xml.Spec(0x80))
	testing.expect_value(t, serr, xml.Write_Error(xml.Bad_Option{"spec"}))

	// 2. Root `#text`, colons in non-XML names, invalid Unicode name chars, and U+FFFE/U+FFFF are refused.
	for bad in ([?]string{
		`{"#text":"hello"}`,
		`{"a:b":1}`,
		`{":":1}`,
		"{\"\u00a0\":1}",
		"{\"a\":\"\ufffe\"}",
		"{\"a\":\"\uffff\"}",
		"{\"r\":{\"#text\":\"ok\ufffe\"}}",
	}) {
		bdoc, berr := json.build(transmute([]u8)bad)
		defer json.destroy(&bdoc)
		testing.expectf(t, berr == nil, "build %q: %v", bad, berr)
		_, _, werr := xml.write(&bdoc)
		r, ok := werr.(xml.Refused)
		testing.expectf(t, ok && r.why == .No_Spelling, "%q: %v", bad, werr)
	}

	// Valid Unicode XML name succeeds.
	udoc, _ := json.build(transmute([]u8)string(`{"élém":"ok"}`))
	defer json.destroy(&udoc)
	utext, _, uerr := xml.write(&udoc)
	defer delete(utext)
	testing.expectf(t, uerr == nil && string(utext) == "<élém>ok</élém>" && xml.validate(utext) == nil, "unicode name: %v %q", uerr, utext)

	// 3. Comments with U+FFFE/U+FFFF or invalid UTF-8 are dropped cleanly so output validates.
	for csrc in ([?]string{"// bad \ufffe\n{\"r\":1}", "// bad \uffff\n{\"r\":1}"}) {
		cdoc, cerr := json.build(transmute([]u8)csrc, .Jsonc)
		defer json.destroy(&cdoc)
		testing.expect(t, cerr == nil)
		ctext, cdropped, cwerr := xml.write(&cdoc)
		defer delete(ctext)
		testing.expectf(t, cwerr == nil && .Comment in cdropped && xml.validate(ctext) == nil, "%q: %v %v %q", csrc, cwerr, cdropped, ctext)
	}
	bad_cmt := transmute([]u8)strings.clone("// bad X\n{\"r\":1}")
	defer delete(bad_cmt)
	cdoc, cerr := json.build(bad_cmt, .Jsonc)
	defer json.destroy(&cdoc)
	testing.expect(t, cerr == nil)
	bad_cmt[7] = 0xff
	ctext, cdropped, cwerr := xml.write(&cdoc)
	defer delete(ctext)
	testing.expectf(t, cwerr == nil && .Comment in cdropped && xml.validate(ctext) == nil, "bad utf8 comment: %v %v %q", cwerr, cdropped, ctext)

	// 4. `>` is handled consistently between plain leaf elements and attributed/mixed elements on XML reads.
	raw_src := `<r><a k="1">1 > 0</a><b>1 > 0</b><c>1 > 0<d/></c></r>`
	rdoc, rerr := xml.build(transmute([]u8)raw_src)
	defer xml.destroy(&rdoc)
	testing.expect(t, rerr == nil)
	rout, _, rwerr := xml.write(&rdoc)
	defer delete(rout)
	testing.expectf(t, rwerr == nil && string(rout) == raw_src && xml.validate(rout) == nil, "raw > consistency: %v\n%s", rwerr, rout)
}

@(test)
xml_indent_two_is_v1s_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, err := json.build(transmute([]u8)string(`{"r":{"a":1,"b":["x","y"],"c":{"d":true},"e":null}}`))
	defer json.destroy(&doc)
	testing.expect(t, err == nil)
	text, _, werr := xml.write(&doc, .Xml, {indent = 2})
	defer delete(text)
	want := "<r>\n  <a>1</a>\n  <b>x</b>\n  <b>y</b>\n  <c>\n    <d>true</d>\n  </c>\n  <e/>\n</r>\n"
	testing.expectf(t, werr == nil && string(text) == want, "%v\n%s", werr, text)
}

@(private = "file")
FACT_TEXTS := [?]string{
	`<?xml version="1.0"?><!DOCTYPE r><!-- c1 --><r a="1"><!-- c2 --><x>1</x><!-- c3 --><y/>text<?pi z?><!-- c4 --></r><!-- end -->`,
	`<r><a>1</a><!-- after a -->
<b>2</b><!-- foot --></r>`,
	`<r><a>1</a><a>2<!-- in --></a><?go on?></r>`,
}

// A description of the facts of `doc`: each node's facts' kinds and texts.
describe :: proc(doc: ^tape.Document) -> string {
	b: strings.Builder
	for _, i in doc.nodes {
		at := tape.Node_Index(i)
		fmt.sbprintf(&b, "%d", i)
		for f in tape.facts_of(doc, at) {
			fmt.sbprintf(&b, " %v:%q", f.kind, string(tape.span_bytes(doc, f.lo, f.n)))
		}
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

@(test)
xml_facts_are_written_and_read_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for src, k in FACT_TEXTS {
		doc, err := xml.build(transmute([]u8)src)
		defer xml.destroy(&doc)
		testing.expectf(t, err == nil, "%d: %v", k, err)
		text, dropped, werr := xml.write(&doc)
		defer delete(text)
		testing.expectf(t, werr == nil && dropped == {}, "%d: %v %v\n%s", k, werr, dropped, text)
		back, berr := xml.build(text)
		defer xml.destroy(&back)
		testing.expectf(t, berr == nil, "%d: %v\n%s", k, berr, text)
		want, got := describe(&doc), describe(&back)
		defer delete(want)
		defer delete(got)
		testing.expectf(t, want == got, "%d: facts differ\n%s\n%s\nwant\n%s\ngot\n%s", k, src, text, want, got)
	}
}

@(test)
indented_text_reads_back_as_the_same_values :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `<r a="1"><!-- lead --><x><y>1</y><y>2</y></x><z>text<b/>more</z><w/><!-- tail --></r>`
	doc, err := xml.build(transmute([]u8)src)
	defer xml.destroy(&doc)
	testing.expect(t, err == nil)
	text, _, werr := xml.write(&doc, .Xml, {indent = 2})
	defer delete(text)
	want := "<r a=\"1\">\n  <!-- lead -->\n  <x>\n    <y>1</y>\n    <y>2</y>\n  </x>\n  <z>text<b/>more</z>\n  <w/><!-- tail -->\n</r>\n"
	testing.expectf(t, werr == nil && string(text) == want, "%v\n%s", werr, text)
	back, berr := xml.build(text)
	defer xml.destroy(&back)
	testing.expect(t, berr == nil)
	want_facts, got_facts := describe(&doc), describe(&back)
	defer delete(want_facts)
	defer delete(got_facts)
	testing.expectf(t, want_facts == got_facts && len(doc.nodes) == len(back.nodes), "facts differ\n%s\n%s", want_facts, got_facts)
}

@(test)
comments_of_other_formats_are_written :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, err := json.build(transmute([]u8)string(`{"r":{"a":1, /* a tail */ "b":2}}`), .Jsonc)
	defer json.destroy(&doc)
	testing.expect(t, err == nil)
	text, dropped, werr := xml.write(&doc)
	defer delete(text)
	testing.expectf(t, werr == nil && dropped == {} && string(text) == "<r><a>1</a><!-- a tail --><b>2</b></r>", "%v %v\n%s", werr, dropped, text)
}

// What the writer reads back: the facts the writer holds.
@(private = "file")
KEPT :: tape.Facts{.Comment, .Comment_Inline, .Comment_Foot, .Instruction, .Instruction_Foot, .Attribute}

// The documents whose text reads back as other values: an entity that expands to nothing reads as an empty string, which
// is written as an empty element, and that reads as null.
@(private = "file")
EMPTY_ENTITY := [?]string{"xmltest/valid/sa/023.xml", "xmltest/valid/sa/085.xml", "xmltest/valid/sa/086.xml"}

// The documents whose comment stands apart from the root element by a blank line, which makes it the document's, and
// a text written with none between them reads it as the element's.
@(private = "file")
APART := [?]string{"ibm/valid/P18/ibm18v01.xml", "ibm/valid/P20/ibm20v01.xml", "ibm/valid/P20/ibm20v02.xml", "ibm/valid/P21/ibm21v01.xml"}

// The document whose default attribute holds a parameter entity's reference, which a read of the text reads as the
// reference and the first read as the first byte (a reader fault the writer does not make).
@(private = "file")
DEFAULT_PE := "xmltest/valid/sa/094.xml"

@(test)
suite_documents_write_and_read_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	if !os.exists(strings.concatenate({SUITE_DIR, "files"}, context.temp_allocator)) {
		log.info("the suite is not fetched: run python3 src/formats/xml/test/conformance/fetch.py")
		return
	}
	read, written, failures := 0, 0, 0
	rest := CASES
	suite: for line in strings.split_lines_iterator(&rest) {
		fields := strings.split(line, "\t", context.temp_allocator)
		kind, path, entities := fields[0], fields[1], fields[2]
		if kind != "valid" {
			continue
		}
		src, rerr := os.read_entire_file_from_path(strings.concatenate({SUITE_DIR, "files/", path}, context.temp_allocator), context.temp_allocator)
		if rerr != nil {
			continue
		}
		opts: xml.Options
		if entities != "none" {
			opts.tolerate = {.Unread_Entity}
		}
		doc, err := xml.build(src, .Xml, opts, context.temp_allocator)
		if err != nil {
			continue
		}
		read += 1
		text, _, werr := xml.write(&doc, .Xml, {}, context.temp_allocator)
		if werr != nil {
			continue
		}
		written += 1
		back, berr := xml.build(text, .Xml, opts, context.temp_allocator)
		if berr != nil {
			failures += 1
			fmt.eprintfln("%s: the text written does not read: %s\n%s", path, testkit.code_of(berr), text)
			continue
		}
		for known in EMPTY_ENTITY {
			if known == path {
				continue suite
			}
		}
		for known in APART {
			if known == path {
				continue suite
			}
		}
		if path == DEFAULT_PE {
			continue
		}
		// The attributes a document type gives an element, and the comments in the subset a text with external parts
		// leaves unread, are not the writer's to keep.
		same := tape.Facts{} if entities != "none" else KEPT
		if !testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {facts = same}, path) {
			failures += 1
		}
	}
	log.infof("%d valid documents read, %d written", read, written)
	testing.expect(t, read > 100 && written > 100)
	testing.expectf(t, failures == 0, "%d documents", failures)
}

@(test)
tabular_row_writes_header_key_to_xml :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for tc in ([?]struct { src, want: string }{
		{"item\nhello\n", "<item>hello</item>"},
		{"\"item\"\n\"a&b<c\"\n", "<item>a&amp;b&lt;c</item>"},
		{"empty\n\"\"\n", "<empty></empty>"},
	}) {
		doc, err := dsv.build(transmute([]u8)tc.src, .Csv)
		defer dsv.destroy(&doc)
		testing.expect_value(t, err, nil)
		row0, p := dsv.element({&doc, nil}, dsv.ROOT, 0)
		testing.expect_value(t, p, tape.Presence.Found)
		text, _, werr := xml.write(&doc, .Xml, {node = row0})
		defer delete(text)
		testing.expectf(t, werr == nil && string(text) == tc.want, "%q -> %q (%v)", tc.src, text, werr)
	}
	bad, berr := dsv.build(transmute([]u8)string("bad name\n1\n"), .Csv)
	defer dsv.destroy(&bad)
	testing.expect_value(t, berr, nil)
	row0, _ := dsv.element({&bad, nil}, dsv.ROOT, 0)
	_, _, werr := xml.write(&bad, .Xml, {node = row0})
	r, refused := werr.(write.Refused)
	testing.expectf(t, refused && r.why == .No_Spelling, "invalid tabular header name: %v", werr)
}

@(test)
xml_write_ascii_escapes_non_ascii_and_roundtrips :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. JSON -> XML with `ascii = true` escapes BMP and supplementary code points as lowercase hex NCRs.
	jdoc, jerr := json.build(transmute([]u8)string(`{"r":"é€😀&<>\r"}`))
	defer json.destroy(&jdoc)
	testing.expect_value(t, jerr, nil)
	jtxt, _, jwerr := xml.write(&jdoc, .Xml, {ascii = true})
	defer delete(jtxt)
	testing.expect_value(t, jwerr, nil)
	testing.expect_value(t, string(jtxt), `<r>&#xe9;&#x20ac;&#x1f600;&amp;&lt;&gt;&#13;</r>`)

	// 2. XML -> XML with `ascii = true` escapes both text and attribute values (including decoded entities) and round-trips.
	xsrc := `<r k="a &amp; é" q='x"€'><b attr="😀">xé</b><e k="é"/></r>`
	xdoc, xerr := xml.build(transmute([]u8)xsrc)
	defer xml.destroy(&xdoc)
	testing.expect_value(t, xerr, nil)
	xtxt, _, xwerr := xml.write(&xdoc, .Xml, {ascii = true})
	defer delete(xtxt)
	testing.expect_value(t, xwerr, nil)
	testing.expect_value(t, string(xtxt), `<r k="a &amp; &#xe9;" q="x&quot;&#x20ac;"><b attr="&#x1f600;">x&#xe9;</b><e k="&#xe9;"/></r>`)
	for c in xtxt {
		testing.expect(t, c < 0x80)
	}
	back, berr := xml.build(xtxt)
	defer xml.destroy(&back)
	testing.expect_value(t, berr, nil)
	testkit.values_agree(t, &xdoc, tape.ROOT, &back, tape.ROOT, {facts = {.Attribute}}, "xml-ascii")

	// 3. `xml.marshal` honors `ascii = true` as well.
	Msg :: struct {
		r: string,
	}
	m := Msg{r = "café"}
	mtxt, merr := xml.marshal(&m, .Xml, {ascii = true})
	defer delete(mtxt)
	testing.expect_value(t, merr, nil)
	testing.expect_value(t, string(mtxt), `<r>caf&#xe9;</r>`)

	// 4. XML 1.0 noncharacter U+FFFE is still refused under `ascii = true`.
	bad_doc, bad_err := json.build(transmute([]u8)string("{\"r\":\"\ufffe\"}"))
	defer json.destroy(&bad_doc)
	testing.expect_value(t, bad_err, nil)
	_, _, bad_werr := xml.write(&bad_doc, .Xml, {ascii = true})
	ref, is_ref := bad_werr.(write.Refused)
	testing.expect(t, is_ref && ref.why == .No_Spelling)
}

@(test)
xml_to_json_groups_repeated_elements_into_arrays :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?]struct {
		src, want: string,
	}{
		{`<r><a>1</a><b>2</b><b>3</b></r>`, `{"r":{"a":"1","b":["2","3"]}}`},
		{`<r>hello <b>bold</b> tail<b>x</b></r>`, `{"r":{"#text":["hello "," tail"],"b":["bold","x"]}}`},
		{`<r><a>1</a><b>2</b><a>3</a></r>`, `{"r":{"a":["1","3"],"b":"2"}}`},
		{`<r><a><x>1</x><x>2</x></a><a><y>3</y></a></r>`, `{"r":{"a":[{"x":["1","2"]},{"y":"3"}]}}`},
	}
	for c in cases {
		doc, err := xml.build(transmute([]u8)c.src)
		defer xml.destroy(&doc)
		testing.expect_value(t, err, nil)
		jtxt, _, werr := json.write(&doc, .Json)
		defer delete(jtxt)
		testing.expect_value(t, werr, nil)
		testing.expectf(t, string(jtxt) == c.want, "%q -> %q, want %q", c.src, string(jtxt), c.want)
	}
}

@(test)
synthetic_attribute_facts_on_non_xml_document_are_written :: proc(t: ^testing.T) {
	testkit.deadline(t)
	jdoc, jerr := json.build(transmute([]u8)string(`{"r":{}}`))
	defer json.destroy(&jdoc)
	testing.expect_value(t, jerr, nil)

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &jdoc), nil)
	defer edit.destroy(&ov)
	r_n, _ := tape.member(tape.Reader{doc = &jdoc}, tape.ROOT, "r")
	rh, _ := edit.handle_for_base(&ov, r_n)
	testing.expect_value(t, edit.set_fact(&ov, rh, .Attribute, {"1"}, "x"), nil)

	root_h, _ := edit.ensure_root(&ov)
	mat, merr := edit.materialize_subtree(&ov, root_h, tape.ROOT, {flags = {.Attributes, .Include_Root_Comments, .Include_Root_Foot}})
	testing.expect_value(t, merr, nil)
	defer tape.destroy(&mat)

	out, dropped, werr := xml.write(&mat)
	defer delete(out)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, dropped, tape.Facts{})
	testing.expect_value(t, string(out), `<r x="1"/>`)
}

@(test)
html_to_xml_preserves_doctype_pi_and_namespaces :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. HTML -> XML preserves lowercase doctype (normalized to XML uppercase DOCTYPE), HTML PIs (normalized to <?...?>),
	// and XHTML / SVG / MathML / foreignObject namespaces via `xmlns` with zero dropped facts.
	{
		src := `<!doctype html><?lead one><html><head></head><body><?inner two><p>hi</p><svg><circle r="1"></circle><foreignObject><p>in</p></foreignObject></svg><math><mi>x</mi></math><?foot three></body></html>`
		hdoc, herr := html.build(transmute([]u8)src, .Html)
		defer html.destroy(&hdoc)
		testing.expect_value(t, herr, nil)

		xtxt, dropped, xwerr := xml.write(&hdoc, .Xml)
		defer delete(xtxt)
		testing.expectf(t, xwerr == nil && dropped == {}, "html->xml: err=%v dropped=%v out=%q", xwerr, dropped, string(xtxt))
		testing.expectf(t, xml.validate(xtxt) == nil, "invalid xml: %v in %q", xml.validate(xtxt), string(xtxt))
		testing.expect(t, strings.has_prefix(string(xtxt), "<!DOCTYPE html>"))
		testing.expect(t, strings.contains(string(xtxt), "<?lead one?>"))
		testing.expect(t, strings.contains(string(xtxt), "<?inner two?>"))
		testing.expect(t, strings.contains(string(xtxt), "<?foot three?>"))

		xdoc, xberr := xml.build(xtxt, .Xml)
		defer xml.destroy(&xdoc)
		testing.expect_value(t, xberr, nil)
		testing.expect(t, .Doctype in xdoc.present)
		testing.expect(t, .Instruction in xdoc.present)
		testing.expect(t, .Instruction_Foot in xdoc.present)

		html_n, h_ok := testkit.member_at(&xdoc, {"html"})
		svg_n, s_ok := testkit.member_at(&xdoc, {"html", "body", "svg"})
		circ_n, c_ok := testkit.member_at(&xdoc, {"html", "body", "svg", "circle"})
		fo_p_n, fp_ok := testkit.member_at(&xdoc, {"html", "body", "svg", "foreignObject", "p"})
		math_n, m_ok := testkit.member_at(&xdoc, {"html", "body", "math"})
		testing.expect(t, h_ok && s_ok && c_ok && fp_ok && m_ok)

		h_ns, _ := tape.namespace(&xdoc, html_n)
		s_ns, _ := tape.namespace(&xdoc, svg_n)
		c_ns, _ := tape.namespace(&xdoc, circ_n)
		fp_ns, _ := tape.namespace(&xdoc, fo_p_n)
		m_ns, _ := tape.namespace(&xdoc, math_n)
		testing.expect_value(t, h_ns, tape.KNOWN_NAMESPACES[.Html])
		testing.expect_value(t, s_ns, tape.KNOWN_NAMESPACES[.Svg])
		testing.expect_value(t, c_ns, tape.KNOWN_NAMESPACES[.Svg])
		testing.expect_value(t, fp_ns, tape.KNOWN_NAMESPACES[.Html])
		testing.expect_value(t, m_ns, tape.KNOWN_NAMESPACES[.Mathml])
	}

	// 2. HTML with invalid XML doctype (PUBLIC without SYSTEM) or conflicting explicit `xmlns` drops those facts cleanly and still emits valid XML.
	{
		src := `<!DOCTYPE html PUBLIC "-//W3C//DTD HTML 4.01//EN"><html xmlns="http://example.com/alt"><head></head><body><p>ok</p></body></html>`
		hdoc, herr := html.build(transmute([]u8)src, .Html)
		defer html.destroy(&hdoc)
		testing.expect_value(t, herr, nil)

		xtxt, dropped, xwerr := xml.write(&hdoc, .Xml)
		defer delete(xtxt)
		testing.expectf(t, xwerr == nil, "html->xml invalid doctype: %v", xwerr)
		testing.expect_value(t, dropped, tape.Facts{.Doctype, .Namespace})
		testing.expectf(t, xml.validate(xtxt) == nil, "invalid xml: %v in %q", xml.validate(xtxt), string(xtxt))
	}
}

@(test)
write_failing_sink_and_oom_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Fail_Writer :: struct {
		limit: int,
		wrote: int,
	}
	fail_stream :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
		_ = offset
		_ = whence
		if mode != .Write {
			return 0, .Unsupported
		}
		fw := (^Fail_Writer)(stream_data)
		if fw.wrote >= fw.limit {
			return 0, .Short_Write
		}
		fw.wrote += len(p)
		return i64(len(p)), .None
	}

	// Build a >130 KiB document (> 2x `write.SINK_BYTES`) covering leaf elements (`put_leaf`, `put_close_tag`),
	// empty tags (`put_empty_tag`), and attribute-heavy elements (`put_open_and_attrs`) so `write_to` hits
	// mid-stream `write.room` refill failures cleanly.
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<root>")
	for i in 0 ..< 2200 {
		fmt.sbprintf(&b, `<row id="%d" k="val-%d" flag="true"><a/><b>leaf-%d</b><c/></row>`, i, i, i)
	}
	strings.write_string(&b, "</root>")
	doc, berr := xml.build(b.buf[:])
	defer xml.destroy(&doc)
	testing.expect_value(t, berr, nil)

	for lim in ([]int{0, 1, 32768, 65536}) {
		fw := Fail_Writer{limit = lim}
		w := io.Writer{procedure = fail_stream, data = &fw}
		_, werr := xml.write_to(w, &doc)
		testing.expectf(t, werr == xml.Write_Error(io.Error.Short_Write), "limit=%d: got %v", lim, werr)
	}

	// `nil_allocator` on `xml.write` must fail cleanly with `.Out_Of_Memory`, never dereferencing `nil`.
	_, _, oom_err := xml.write(&doc, .Xml, {}, mem.nil_allocator())
	testing.expect_value(t, oom_err, xml.Write_Error(mem.Allocator_Error.Out_Of_Memory))
	free_all(context.temp_allocator)
}

@(test)
namespace_prefixed_xml_roundtrip_and_qname_bindings :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. XML -> XML preserves namespace-prefixed elements and attributes cleanly.
	src := `<r xmlns:p="urn:x"><p:a p:k="v">1</p:a></r>`
	xdoc, xerr := xml.build(transmute([]u8)src)
	defer xml.destroy(&xdoc)
	testing.expect_value(t, xerr, nil)

	xout, _, xwerr := xml.write(&xdoc)
	defer delete(xout)
	testing.expectf(t, xwerr == nil && string(xout) == src && xml.validate(xout) == nil, "xml->xml: %v %s", xwerr, xout)

	// 2. XML -> JSON -> XML refuses unbound prefix `p:a` cleanly (never emitting invalid XML),
	//    pointing at the offending key node.
	jbytes, _, jwerr := json.write(&xdoc)
	defer delete(jbytes)
	testing.expect_value(t, jwerr, nil)
	jdoc, jerr := json.build(jbytes)
	defer json.destroy(&jdoc)
	testing.expect_value(t, jerr, nil)

	_, _, rerr := xml.write(&jdoc)
	ref, is_ref := rerr.(xml.Refused)
	testing.expectf(t, is_ref && ref.why == .No_Spelling, "expected Refused{.No_Spelling}, got %v", rerr)
	if is_ref {
		kbuf: [32]u8
		ktext, kok := tape.node_text(&jdoc, ref.node, kbuf[:])
		testing.expect(t, kok && ktext == "p:a")
	}

	// 3. Non-XML document carrying `xmlns:p="urn:x"` attribute facts in scope writes valid namespace-prefixed XML.
	foreign_doc := xdoc
	foreign_doc.format = json.as(.Json) // force non-XML escaped writer path while retaining facts
	fout, _, fwerr := xml.write(&foreign_doc)
	defer delete(fout)
	testing.expectf(t, fwerr == nil && string(fout) == src && xml.validate(fout) == nil, "foreign-with-xmlns: %v %s", fwerr, fout)

	// 4. Synthetic `--root` carrying `xmlns:p` attribute fact on the root object makes prefix `p` available to children.
	root_val := tape.Node_Index(2) // `<r>`'s value object `{p:a: "1"}` holding `xmlns:p="urn:x"`
	sout, _, swerr := xml.write(&foreign_doc, .Xml, {node = root_val, format = tape.Xml_Options{root = "wrap"}})
	defer delete(sout)
	testing.expectf(t, swerr == nil && string(sout) == `<wrap xmlns:p="urn:x"><p:a p:k="v">1</p:a></wrap>` && xml.validate(sout) == nil, "synthetic-root-xmlns: %v %s", swerr, sout)
}
