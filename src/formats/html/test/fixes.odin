// Regression tests for HTML format decoding, sparse namespaces, records fact marks, and typed unmarshaling.
package html_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:formats/html"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:testkit"

@(test)
attribute_keys_and_values_decode_with_html_rules :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Attribute values use Mode.Value: `&copy=2` must NOT expand `&copy` before `=`.
	doc, ok := built(t, `<a href="x?a=1&copy=2&amp;b=3" data-n="a` + "\x00" + `b" A` + "\x00" + `B="1" C` + "\xE9" + `="2" café="3">ok</a>`, .Fragment)
	if !ok {
		return
	}
	a, found := testkit.member_at(&doc, {"a"})
	testing.expect(t, found)
	attrs := testkit.attributes_of(&doc, a)
	testing.expect_value(t, len(attrs), 5)
	if len(attrs) == 5 {
		testing.expect_value(t, attrs[0].name, "href")
		testing.expect_value(t, attrs[0].value, "x?a=1&copy=2&b=3")
		testing.expect_value(t, attrs[1].name, "data-n")
		testing.expect_value(t, attrs[1].value, "a\uFFFDb")
		testing.expect_value(t, attrs[2].name, "a\uFFFDb")
		testing.expect_value(t, attrs[2].value, "1")
		testing.expect_value(t, attrs[3].name, "c\uFFFD")
		testing.expect_value(t, attrs[3].value, "2")
		testing.expect_value(t, attrs[4].name, "café")
		testing.expect_value(t, attrs[4].value, "3")
	}

	// Valid multi-byte UTF-8 tag names match identically via `same_text` and `key_hash`.
	u_doc, u_ok := built(t, `<CAFé>one</CAFé><café>two</café>`, .Fragment)
	if u_ok {
		first, f1 := html.member(reader(&u_doc), html.ROOT, "café", .First)
		last, f2 := html.member(reader(&u_doc), html.ROOT, "café", .Last)
		testing.expect_value(t, f1, tape.Presence.Found)
		testing.expect_value(t, f2, tape.Presence.Found)
		testing.expect_value(t, testkit.scalar_text(&u_doc, first), "one")
		testing.expect_value(t, testkit.scalar_text(&u_doc, last), "two")
	}
}

@(test)
sparse_namespace_facts_preserve_html_svg_math_and_xmlns :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := `<!DOCTYPE html><html><body><div xmlns="http://example.com"><p>1</p><foo:bar>2</foo:bar><svg VIEWBOX="0 0 1 1"><rect/><foreignObject><span></span></foreignObject></svg><math definitionurl="u"><mi>x</mi></math></div></body></html>`
	doc, ok := built(t, src, .Html)
	if !ok {
		return
	}
	testing.expect(t, .Namespace in doc.present)

	ns_count := 0
	for f in doc.facts {
		if f.kind == .Namespace {
			ns_count += 1
		}
	}
	// Sparse: html (root), div (xmlns override), foo:bar (prefixed), svg (transition), span (transition back to html), math (transition).
	testing.expectf(t, ns_count == 6, "expected 6 sparse .Namespace facts, got %d", ns_count)

	expect_ns :: proc(t: ^testing.T, doc: ^tape.Document, path: []string, want: string, loc := #caller_location) {
		node, found := testkit.member_at(doc, path)
		testing.expectf(t, found, "missing %v", path, loc = loc)
		if found {
			ns, p := tape.namespace(doc, node)
			testing.expect_value(t, p, tape.Presence.Found, loc = loc)
			testing.expect_value(t, ns, want, loc = loc)
		}
	}

	HTML_NS :: "http://www.w3.org/1999/xhtml"
	SVG_NS :: "http://www.w3.org/2000/svg"
	MATH_NS :: "http://www.w3.org/1998/Math/MathML"
	expect_ns(t, &doc, {"html"}, HTML_NS)
	expect_ns(t, &doc, {"html", "body", "div"}, HTML_NS)
	expect_ns(t, &doc, {"html", "body", "div", "p"}, HTML_NS)
	expect_ns(t, &doc, {"html", "body", "div", "foo:bar"}, HTML_NS)
	expect_ns(t, &doc, {"html", "body", "div", "svg"}, SVG_NS)
	expect_ns(t, &doc, {"html", "body", "div", "svg", "rect"}, SVG_NS)
	expect_ns(t, &doc, {"html", "body", "div", "svg", "foreignObject"}, SVG_NS)
	expect_ns(t, &doc, {"html", "body", "div", "svg", "foreignObject", "span"}, HTML_NS)
	expect_ns(t, &doc, {"html", "body", "div", "math"}, MATH_NS)
	expect_ns(t, &doc, {"html", "body", "div", "math", "mi"}, MATH_NS)
}

@(test)
records_members_preserve_attribute_marks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`<wrap><svg VIEWBOX="0 0 1 1" data-x="a&amp;b"><rect/></svg></wrap>`)
	path := [1]html.Step{html.Name("wrap")}
	r := html.records_open(src, .Members, .Fragment, {}, path[:])
	defer html.destroy(&r)

	demand, derr := html.demand_of({{}}, facts = true, allocator = context.temp_allocator)
	testing.expect_value(t, derr, nil)
	recs: [4]html.Record
	docs: [4]html.Document
	n := html.records_scan(&r, &demand, recs[:], docs[:], {}, context.temp_allocator)
	testing.expect_value(t, n, 1)
	if n == 1 {
		testing.expect_value(t, recs[0].err, nil)
		attrs := testkit.attributes_of(&docs[0], html.ROOT)
		testing.expect_value(t, len(attrs), 2)
		if len(attrs) == 2 {
			testing.expect_value(t, attrs[0].name, "viewBox")
			testing.expect_value(t, attrs[0].value, "0 0 1 1")
			testing.expect_value(t, attrs[1].name, "data-x")
			testing.expect_value(t, attrs[1].value, "a&b")
		}
	}
}

@(test)
unmarshal_time_and_required_tags :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Event :: struct {
		id:   string    `html:"id,required"`,
		when_: time.Time `html:"when,required"`,
		at:   time.Time `html:"at"`,
		note: string    `html:"note"`,
	}
	Doc :: struct {
		event: Event `html:"event,required"`,
	}

	// Valid RFC 3339 in both attribute (`at`) and element (`when`), plus all required fields present.
	ok_src := transmute([]u8)string(`<event id="e1" at="2024-06-15T12:30:00Z"><when>2024-01-02T03:04:05+02:00</when><note>hi</note></event>`)
	d: Doc
	err := html.unmarshal(ok_src, &d, .Fragment, {}, {}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, d.event.id, "e1")
	testing.expect_value(t, d.event.note, "hi")
	testing.expect(t, d.event.when_._nsec != 0)
	testing.expect(t, d.event.at._nsec != 0)
	testing.expect(t, d.event.at._nsec > d.event.when_._nsec)

	// Missing required child field returns `.Missing_Field`.
	miss_src := transmute([]u8)string(`<event id="e1"><note>no time</note></event>`)
	d2: Doc
	merr := html.unmarshal(miss_src, &d2, .Fragment, {}, {}, context.temp_allocator)
	mf, is_mf := merr.(tape.Fault)
	testing.expectf(t, is_mf && mf.kind == .Refused && typed.Typed_Refusal(mf.detail) == .Missing_Field, "got %v", merr)

	// Missing required attribute on empty leaf element returns `.Missing_Field`.
	miss_leaf := transmute([]u8)string(`<event></event>`)
	d3: Doc
	lerr := html.unmarshal(miss_leaf, &d3, .Fragment, {}, {}, context.temp_allocator)
	lf, is_lf := lerr.(tape.Fault)
	testing.expectf(t, is_lf && lf.kind == .Refused && typed.Typed_Refusal(lf.detail) == .Missing_Field, "got %v", lerr)

	// Invalid date-time string returns `.Bad_Date_Time`.
	bad_time := transmute([]u8)string(`<event id="e1"><when>not-a-date</when></event>`)
	d4: Doc
	berr := html.unmarshal(bad_time, &d4, .Fragment, {}, {}, context.temp_allocator)
	bf, is_bf := berr.(tape.Fault)
	testing.expectf(t, is_bf && bf.kind == .Refused && typed.Typed_Refusal(bf.detail) == .Bad_Date_Time, "got %v", berr)
}

@(test)
merge_attrs_reallocation_does_not_use_after_free :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Minimal repro: `merge_attrs` relocates `<body>`'s attrs past `<a>`'s attr while reallocating `t.attrs`.
	doc, ok := built(t, `<body a b c d><a a><body e f>`, .Html)
	if !ok {
		return
	}
	body, found := testkit.member_at(&doc, {"html", "body"})
	testing.expect(t, found)
	attrs := testkit.attributes_of(&doc, body)
	testing.expect_value(t, len(attrs), 6)
	want := [6]string{"a", "b", "c", "d", "e", "f"}
	for w, i in want {
		if i < len(attrs) {
			testing.expect_value(t, attrs[i].name, w)
		}
	}

	// Larger attribute counts forcing multiple dynamic array growths during `merge_attrs` on both `<html>` and `<body>`.
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "<html")
	for i in 0 ..< 24 {
		fmt.sbprintf(&sb, " h%d=\"%d\"", i, i)
	}
	strings.write_string(&sb, "><body")
	for i in 0 ..< 32 {
		fmt.sbprintf(&sb, " a%d=\"%d\"", i, i)
	}
	strings.write_string(&sb, "><a x=\"1\" y=\"2\"></a><body")
	for i in 0 ..< 32 {
		fmt.sbprintf(&sb, " b%d=\"%d\"", i, i)
	}
	strings.write_string(&sb, "><html")
	for i in 0 ..< 24 {
		fmt.sbprintf(&sb, " g%d=\"%d\"", i, i)
	}
	strings.write_string(&sb, ">")

	big, bok := built(t, strings.to_string(sb), .Html)
	if !bok {
		return
	}
	big_html, hfound := testkit.member_at(&big, {"html"})
	testing.expect(t, hfound)
	testing.expect_value(t, len(testkit.attributes_of(&big, big_html)), 48)
	big_body, bfound := testkit.member_at(&big, {"html", "body"})
	testing.expect(t, bfound)
	big_attrs := testkit.attributes_of(&big, big_body)
	testing.expect_value(t, len(big_attrs), 64)
	if len(big_attrs) == 64 {
		testing.expect_value(t, big_attrs[0].name, "a0")
		testing.expect_value(t, big_attrs[31].name, "a31")
		testing.expect_value(t, big_attrs[32].name, "b0")
		testing.expect_value(t, big_attrs[63].name, "b31")
	}
}

@(test)
budget_limits_in_adoption_agency_text_pieces_and_selectedcontent :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	cases := [?]string{
		`<b><i><p>hello&amp;world&#x31;</b>after</i></p>`,
		`<select><selectedcontent></selectedcontent><option selected><span>one</span><b>two&amp;three</b></option></select>`,
		`<a><b><c><d><e>text&amp;more&lt;end</e></d></c></b></a>`,
	}

	for src_s in cases {
		src := transmute([]u8)src_s
		for nodes in u32(1) ..= 16 {
			doc, err := html.build(src, .Html, {budget = {nodes = nodes}})
			if err == nil {
				html.destroy(&doc)
			} else {
				_, is_exc := err.(tape.Exceeded)
				testing.expectf(t, is_exc, "nodes=%d err=%v for %s", nodes, err, src_s)
			}
		}
		for depth in u32(1) ..= 8 {
			doc, err := html.build(src, .Html, {budget = {depth = depth}})
			if err == nil {
				html.destroy(&doc)
			} else {
				_, is_exc := err.(tape.Exceeded)
				testing.expectf(t, is_exc, "depth=%d err=%v for %s", depth, err, src_s)
			}
		}
		for mem in ([?]u64{128, 256, 512, 1024, 2048, 4096}) {
			doc, err := html.build(src, .Html, {budget = {memory = mem}})
			if err == nil {
				html.destroy(&doc)
			} else {
				_, is_exc := err.(tape.Exceeded)
				testing.expectf(t, is_exc, "memory=%d err=%v for %s", mem, err, src_s)
			}
		}
	}
}

