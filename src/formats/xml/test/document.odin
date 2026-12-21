// The document an XML text builds and the reads over it: values, text, attributes, namespaces and paths.
package xml_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:lib/base/spell"
import "stury:formats/xml"

@(test)
elements_whitespace_and_inference_values :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Check :: struct {
		path: []string,
		text: string,
		kind: tape.Kind,
	}
	Case :: struct {
		src:    string,
		opts:   xml.Options,
		checks: []Check,
	}
	infer_opts := xml.Options{format = tape.Xml_Options{infer = true}}
	infer_src := `<a><n>12</n><t>true</t><s> 1</s><e><!--x--></e></a>`
	decoded_num_src := strings.concatenate({"<a><d>&#49;2</d><p><?", strings.repeat("x", 200, context.temp_allocator), "?>7.5</p></a>"}, context.temp_allocator)
	for tc in ([?]Case{
		{
			src = `<?xml version="1.0"?><a><b>x &amp; y</b><c/><d><![CDATA[<z>]]></d><e>1<!--c-->2</e></a>`,
			checks = {
				{{"a", "b"}, "x & y", .String},
				{{"a", "c"}, "", .Null},
				{{"a", "d"}, "<z>", .String},
				{{"a", "e"}, "12", .String},
			},
		},
		{
			src = "<r><a>\r\n</a><b> \r \r\n</b></r>",
			checks = {
				{{"r", "a"}, "\n", .String},
				{{"r", "b"}, " \n \n", .String},
			},
		},
		{
			src = infer_src,
			checks = {
				{{"a", "n"}, "12", .String},
				{{"a", "e"}, "", .Null},
			},
		},
		{
			src = infer_src,
			opts = infer_opts,
			checks = {
				{{"a", "n"}, "", .Number},
				{{"a", "t"}, "", .True},
				{{"a", "s"}, " 1", .String},
			},
		},
		// A text that holds a reference or markup is not one span of digits, so an inferring read leaves it a string.
		{
			src = decoded_num_src,
			opts = infer_opts,
			checks = {
				{{"a", "d"}, "12", .String},
				{{"a", "p"}, "7.5", .String},
			},
		},
	}) {
		doc, ok := built(t, tc.src, tc.opts)
		if !ok {
			continue
		}
		for ch in tc.checks {
			s, k := testkit.text_at(&doc, ..ch.path)
			testing.expect_value(t, k, ch.kind)
			if ch.text != "" {
				testing.expect_value(t, s, ch.text)
			}
		}
	}

	if inferred, ok := built(t, infer_src, infer_opts); ok {
		n, _ := testkit.member_at(&inferred, {"a", "n"})
		num, nok := tape.node_number(&inferred, n)
		testing.expect_value(t, nok, true)
		testing.expect_value(t, num, spell.Number{12, .Int})
	}
	if plain, ok := built(t, "<a><d>12</d><p>7.5</p></a>", infer_opts); ok {
		_, k := testkit.text_at(&plain, "a", "d")
		testing.expect_value(t, k, tape.Kind.Number)
		p, _ := testkit.member_at(&plain, {"a", "p"})
		num, _ := tape.node_number(&plain, p)
		testing.expect_value(t, num.kind, spell.Number_Kind.Float)
		testing.expect_value(t, transmute(f64)num.bits, 7.5)
	}
}

// A repeated name reads as a group, which the default policy takes by its first member, and `.Last` by its last.
@(test)
text_between_children_is_the_text_member :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := built(t, "<r>t<c>x</c>u\r\nv</r>")
	if !ok {
		return
	}
	r, _ := testkit.member_at(&doc, {"r"})
	testing.expect_value(t, int(doc.nodes[r].spelling & tape.MAX_CHILDREN), 3)
	n, p, err := tape.length(reader(&doc), r, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, p, tape.Presence.Found)
	testing.expect_value(t, n, 2)
	hash, found := tape.member(reader(&doc), r, tape.TEXT_KEY)
	testing.expect_value(t, found, tape.Presence.Found)
	testing.expect_value(t, testkit.scalar_text(&doc, hash), "t")
	hash, found = tape.member(reader(&doc), r, tape.TEXT_KEY, .First)
	testing.expect_value(t, found, tape.Presence.Found)
	testing.expect_value(t, testkit.scalar_text(&doc, hash), "t")
	hash, found = tape.member(reader(&doc), r, tape.TEXT_KEY, .Last)
	testing.expect_value(t, found, tape.Presence.Found)
	testing.expect_value(t, testkit.scalar_text(&doc, hash), "u\nv")
	c, _ := tape.named(reader(&doc), r, tape.TEXT_KEY)
	runs := make([dynamic]string, context.temp_allocator)
	for {
		_, v, more := tape.next_child(reader(&doc), &c)
		if more != .Found {
			break
		}
		append(&runs, testkit.scalar_text(&doc, v))
	}
	testing.expect_value(t, len(runs), 2)
	testing.expect(t, len(runs) == 2 && runs[0] == "t" && runs[1] == "u\nv")
}

@(test)
attributes_are_facts_of_the_element :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := built(t, `<a x="1 &amp; 2" y = 'b&#10;c&#xA;' z="t	u"><b k="v"/></a>`)
	if !ok {
		return
	}
	a, _ := testkit.member_at(&doc, {"a"})
	n, _, _ := tape.length(reader(&doc), a, context.temp_allocator)
	testing.expect_value(t, n, 1)
	got := testkit.attributes_of(&doc, a)
	want := [?]testkit.Attribute{{"x", "1 & 2"}, {"y", "b\nc\n"}, {"z", "t u"}}
	testing.expect_value(t, len(got), len(want))
	for w, i in want {
		testing.expectf(t, i < len(got) && got[i] == w, "attribute %d: %v, want %v", i, got, w)
	}
	v, has := testkit.attribute_value(&doc, a, "y")
	testing.expect_value(t, has, true)
	testing.expect_value(t, v, "b\nc\n")
	_, has = testkit.attribute_value(&doc, a, "w")
	testing.expect_value(t, has, false)
}

@(test)
names_and_content_are_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := built(t, `<a xmlns="u" xmlns:p="v"><b>x<p:c>y</p:c>z</b></a>`)
	if !ok {
		return
	}
	a, _ := testkit.member_at(&doc, {"a"})
	b, _ := testkit.member_at(&doc, {"a", "b"})
	testing.expect_value(t, testkit.scalar_text(&doc, b - 1), "b")
	ns, p := tape.namespace(&doc, b)
	testing.expect_value(t, p, tape.Presence.Found)
	testing.expect_value(t, ns, "u")
	content, cst := tape.markup_content(&doc, b, context.temp_allocator)
	testing.expect_value(t, cst, tape.Text_Decode_Status.Ok)
	testing.expect_value(t, content, "xyz")
	c, found := tape.member(reader(&doc), b, "p:c")
	testing.expect_value(t, found, tape.Presence.Found)
	ns, _ = tape.namespace(&doc, c)
	testing.expect_value(t, ns, "v")
	ns, _ = tape.namespace(&doc, a)
	testing.expect_value(t, ns, "u")
}

// A name steps by its spelling as written, a prefix included, and the namespace of an element is read from its place.
@(test)
a_name_reads_as_written_and_its_namespace_by_place :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := built(t, `<feed xmlns="http://a" xmlns:x="http://x"><entry>1</entry><x:entry>2</x:entry><entry xmlns="">3</entry></feed>`)
	if !ok {
		return
	}
	feed, _ := testkit.member_at(&doc, {"feed"})
	r := reader(&doc)
	got, found := tape.member(r, feed, "x:entry")
	testing.expect_value(t, found, tape.Presence.Found)
	testing.expect_value(t, testkit.scalar_text(&doc, got), "2")
	got, found = tape.member(r, feed, "{http://x}entry")
	testing.expect_value(t, found, tape.Presence.Found)
	testing.expect_value(t, testkit.scalar_text(&doc, got), "2")
	c, _ := tape.named(r, feed, "entry")
	want := [?]struct {
		text, uri: string,
	}{{"1", "http://a"}, {"3", ""}}
	for w in want {
		_, v, p := tape.next_child(r, &c)
		testing.expect_value(t, p, tape.Presence.Found)
		uri, in_ns := tape.namespace(&doc, v)
		testing.expect_value(t, testkit.scalar_text(&doc, v), w.text)
		testing.expect_value(t, uri, w.uri)
		testing.expect_value(t, in_ns, tape.Presence.Found if len(w.uri) > 0 else .Missing)
	}
	_, _, p := tape.next_child(r, &c)
	testing.expect_value(t, p, tape.Presence.Missing)
	x, _ := tape.member(r, feed, "x:entry")
	uri, _ := tape.namespace(&doc, x)
	testing.expect_value(t, uri, "http://x")
}

// A partial document reads the namespace of an element when its facts hold the declarations around it, and otherwise
// says it did not keep them: a scan with no facts, and a member record for a prefix the root binds.
@(test)
a_partial_document_says_when_it_lacks_a_namespace :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`<r xmlns="d" xmlns:p="u"><a q="1"><p:b xmlns:s="w"><s:c/><e xmlns=""/></p:b></a></r>`)
	Want :: struct {
		a, b, c, e: tape.Presence,
	}
	found := Want{.Found, .Found, .Found, .Missing}
	check :: proc(t: ^testing.T, doc: ^tape.Document, want: Want, member := false, loc := #caller_location) {
		names := [?]string{"a", "p:b", "s:c", "e"}
		uris := [?]string{"d", "u", "w", ""}
		wants := [?]tape.Presence{want.a, want.b, want.c, want.e}
		for name, i in names {
			// A member's record holds its member as its root, with no key.
			at := tape.ROOT if member && name == "a" else tape.NO_NODE
			for n, k in doc.nodes {
				if n.role == .Key && string(doc.src[n.lo:][:n.n]) == name {
					at = tape.Node_Index(k + 1)
				}
			}
			uri, p := tape.namespace(doc, at)
			testing.expectf(t, p == wants[i], "%s: %v, want %v", name, p, wants[i], loc = loc)
			testing.expect_value(t, uri, uris[i] if p == .Found else "", loc = loc)
		}
	}
	doc, ok := built(t, string(src))
	if !ok {
		return
	}
	check(t, &doc, found)
	for facts in ([]bool{false, true}) {
		d, _ := tape.demand_of({{tape.Name("r"), tape.Name("a")}}, facts = facts, allocator = context.temp_allocator)
		scanned, err := xml.scan(src, &d)
		testing.expect_value(t, err, nil)
		check(t, &scanned, found if facts else {.Not_Loaded, .Not_Loaded, .Not_Loaded, .Not_Loaded})
		tape.destroy(&scanned)
		pieces := tape.Pieces{last = true}
		held, herr := xml.scan(src, &d, .Xml, {}, {pieces = &pieces})
		testing.expect_value(t, herr, nil)
		check(t, &held, found if facts else {.Not_Loaded, .Not_Loaded, .Not_Loaded, .Not_Loaded})
		tape.destroy(&held)
		tape.destroy(&pieces)
	}
	whole, _ := tape.demand_of({{}}, facts = true, allocator = context.temp_allocator)
	for framing in ([]tape.Framing{.Concatenated, .Members}) {
		r := xml.records_open(src, framing)
		out: [1]tape.Record
		docs: [1]tape.Document
		testing.expect_value(t, xml.records_scan(&r, &whole, out[:], docs[:]), 1)
		testing.expect_value(t, out[0].err, nil)
		check(t, &docs[0], found if framing == .Concatenated else {.Not_Loaded, .Not_Loaded, .Found, .Missing}, framing == .Members)
		tape.destroy(&docs[0])
		tape.destroy_records(&r)
	}
}

// A name in `{uri}local` form reads an element by its namespace and local name, through the readers of a document and
// of a scan's document where its facts hold the declarations. A path read refuses it.
@(test)
an_expanded_name_reads_an_element_by_its_namespace :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := `<!DOCTYPE r [<!ENTITY u "urn:&#x75;">]><r xmlns:p="urn:p" xmlns:q="urn&#x3A;p"><p:a>1</p:a><q:a>2</q:a><a>3</a><b xmlns="&u;"><a>4</a></b><p:a xmlns:p="urn:other">5</p:a></r>`
	doc, ok := built(t, text)
	if !ok {
		return
	}
	rd := reader(&doc)
	r, _ := testkit.member_at(&doc, {"r"})
	b, _ := testkit.member_at(&doc, {"r", "b"})
	Want :: struct {
		at:   tape.Node_Index,
		name: string,
		text: string,
	}
	for w in ([]Want{{r, "{urn:p}a", "1"}, {r, "{}a", "3"}, {r, "{urn:other}a", "5"}, {b, "{urn:u}a", "4"}, {r, "{urn:u}b", ""}}) {
		got, p := tape.member(rd, w.at, w.name)
		ok_text := p == .Found && (w.text == "" && doc.nodes[got].kind > .Plain || doc.nodes[got].kind <= .Plain && testkit.scalar_text(&doc, got) == w.text)
		testing.expectf(t, ok_text, "%s: %v", w.name, p)
	}
	_, p := tape.member(rd, r, "{urn:q}a")
	testing.expect_value(t, p, tape.Presence.Missing)
	_, p = tape.member(rd, r, "{urn:p}a}")
	testing.expect_value(t, p, tape.Presence.Missing)
	uri, bound := tape.namespace(&doc, b)
	testing.expect_value(t, bound, tape.Presence.Found)
	testing.expect_value(t, uri, "urn:u")
	c, named := tape.named(rd, r, "{urn:p}a")
	testing.expect_value(t, named, tape.Presence.Found)
	texts: [dynamic]string
	texts.allocator = context.temp_allocator
	for {
		_, v, vp := tape.next_child(rd, &c)
		if vp != .Found {
			break
		}
		append(&texts, testkit.scalar_text(&doc, v))
	}
	testing.expect_value(t, strings.join(texts[:], " ", context.temp_allocator), "1 2")
	src := transmute([]u8)text
	for facts in ([]bool{false, true}) {
		d, _ := tape.demand_of({{tape.Name("r")}}, facts = facts, allocator = context.temp_allocator)
		scanned, err := xml.scan(src, &d)
		testing.expect_value(t, err, nil)
		sr, _ := testkit.member_at(&scanned, {"r"})
		got, sp := tape.member(reader(&scanned), sr, "{urn:p}a")
		testing.expect_value(t, sp, tape.Presence.Found if facts else .Not_Loaded)
		if facts {
			testing.expect_value(t, testkit.scalar_text(&scanned, got), "1")
		}
		tape.destroy(&scanned)
	}
	path := []tape.Step{tape.Name("r"), tape.Name("{urn:p}a")}
	d, _ := tape.demand_of({path}, allocator = context.temp_allocator)
	_, serr := xml.scan(src, &d)
	testing.expect_value(t, serr, tape.Error(tape.Bad_Option{"path"}))
	records := xml.records_open(src)
	defer tape.destroy_records(&records)
	out: [1]tape.Record
	docs: [1]tape.Document
	testing.expect_value(t, xml.records_scan(&records, &d, out[:], docs[:]), 0)
	testing.expect_value(t, records.err, tape.Error(tape.Bad_Option{"path"}))
}

@(test)
a_container_ends_at_its_end_tag :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := "<a><b x='1'>t<c/>u<!--k--></b> <d><e/></d><!--z--></a><!--tail-->"
	doc, ok := built(t, text)
	if !ok {
		return
	}
	a, _ := testkit.member_at(&doc, {"a"})
	b, _ := testkit.member_at(&doc, {"a", "b"})
	d, _ := testkit.member_at(&doc, {"a", "d"})
	span :: proc(doc: ^tape.Document, at: tape.Node_Index) -> string {
		end, ok := doc.format.close_end(doc, at)
		return string(doc.src[doc.nodes[at].lo:end]) if ok else "?"
	}
	testing.expect_value(t, span(&doc, b), "<b x='1'>t<c/>u<!--k--></b>")
	testing.expect_value(t, span(&doc, d), "<d><e/></d>")
	testing.expect_value(t, span(&doc, a), "<a><b x='1'>t<c/>u<!--k--></b> <d><e/></d><!--z--></a>")

	// `tape.node_raw_span` returns full element tags for containers, leaf elements, and self-closing tags.
	c, _ := testkit.member_at(&doc, {"a", "b", "c"})
	e, _ := testkit.member_at(&doc, {"a", "d", "e"})
	raw_of :: proc(doc: ^tape.Document, at: tape.Node_Index) -> string {
		lo, hi, ok := tape.node_raw_span(doc, at)
		return string(doc.src[lo:hi]) if ok else "?"
	}
	testing.expect_value(t, raw_of(&doc, b), "<b x='1'>t<c/>u<!--k--></b>")
	testing.expect_value(t, raw_of(&doc, c), "<c/>")
	testing.expect_value(t, raw_of(&doc, e), "<e/>")
}

@(test)
a_scan_answers_one_path_without_building_the_rest :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := `<a><b><c>1</c></b><b><c>2</c></b><d x="y">z</d></a>`
	src := transmute([]u8)text
	path := []tape.Step{tape.Name("a"), tape.Name("d")}
	demand, _ := tape.demand_of([][]tape.Step{path}, allocator = context.temp_allocator)
	doc, serr := xml.scan(src, &demand, allocator = context.temp_allocator)
	testing.expect_value(t, serr, nil)
	at, p, _ := tape.answer({doc = &doc}, 0, 0)
	testing.expect_value(t, p, tape.Presence.Found)
	testing.expect_value(t, testkit.scalar_text(&doc, at), "z")
	bad := `<a><d>z</d><e></f></a>`
	_, err := xml.scan(transmute([]u8)bad, &demand, allocator = context.temp_allocator)
	testing.expect_value(t, testkit.code_of(err), "mismatched_tag")
}

// An attribute fact's span runs from its name through its closing quote, its body is its value as written, and its name
// and value are the tokens `tape.attribute` gives.
@(test)
an_attribute_fact_holds_its_value_between_its_markers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := built(t, `<a x="1 &amp; 2" y = 'b'/>`)
	if !ok {
		return
	}
	a, _ := testkit.member_at(&doc, {"a"})
	names := make([dynamic]string, context.temp_allocator)
	values := make([dynamic]tape.Token, context.temp_allocator)
	for f in tape.facts_of(&doc, a) {
		if f.kind != .Attribute {
			continue
		}
		name, value := tape.attribute(&doc, f)
		testing.expect_value(t, name.role, tape.Role.Key)
		testing.expect_value(t, value.kind, tape.Kind.String)
		testing.expect_value(t, u32(f.spelling), name.n)
		append(&names, string(doc.src[name.lo:name.lo + u64(name.n)]))
		append(&values, value)
	}
	testing.expect_value(t, len(names), 2)
	if len(names) != 2 {
		return
	}
	testing.expect_value(t, names[0], "x")
	testing.expect_value(t, names[1], "y")
	testing.expect_value(t, string(doc.src[values[0].lo:values[0].lo + u64(values[0].n)]), "1 &amp; 2")
	testing.expect_value(t, string(doc.src[values[1].lo:values[1].lo + u64(values[1].n)]), "b")
	testing.expect(t, values[0].spelling & tape.SPELLING_DECODE != 0)
	testing.expect_value(t, values[1].spelling, 0)
	testing.expect_value(t, testkit.scalar_text(&doc, a - 1), "a")
}

// A value that starts more than 255 bytes past its name's first byte is past what the fact's lead holds.
@(test)
an_attribute_far_from_its_name_is_read :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for width in ([]int{250, 251, 252, 253, 254, 255, 256, 300, 70000}) {
		name := strings.repeat("n", width, context.temp_allocator)
		gap := strings.repeat(" ", width, context.temp_allocator)
		for text in ([]string{strings.concatenate({"<a ", name, "='v\"w'/>"}, context.temp_allocator), strings.concatenate({"<a k", gap, "=", gap, "\"v'w\"/>"}, context.temp_allocator)}) {
			if width > int(max(u16)) && text[3] == 'n' {
				continue
			}
			doc, ok := built(t, text)
			if !ok {
				continue
			}
			a, _ := testkit.member_at(&doc, {"a"})
			got := testkit.attributes_of(&doc, a)
			if !testing.expect_value(t, len(got), 1) {
				continue
			}
			testing.expect_value(t, len(got[0].name), width if text[3] == 'n' else 1)
			testing.expect_value(t, got[0].value, "v\"w" if text[3] == 'n' else "v'w")
		}
	}
	long := strings.concatenate({"<!DOCTYPE a [<!ATTLIST a k (", strings.repeat("x|", 200, context.temp_allocator), "y) 'y'>]><a/>"}, context.temp_allocator)
	doc, ok := built(t, long)
	if !ok {
		return
	}
	a, _ := testkit.member_at(&doc, {"a"})
	v, has := testkit.attribute_value(&doc, a, "k")
	testing.expect(t, has)
	testing.expect_value(t, v, "y")
}

// A name an element's members repeat is read as a group, each member in document order, and the document keeps a member
// for each.
@(test)
a_repeated_name_reads_as_a_group_of_its_elements :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := built(t, `<r>hello <b k="1">bold</b> tail<b>x</b><c>y</c></r>`)
	if !ok {
		return
	}
	r, _ := testkit.member_at(&doc, {"r"})
	reads := reader(&doc)
	testing.expect_value(t, int(doc.nodes[r].spelling & tape.MAX_CHILDREN), 5)
	n, _, _ := tape.length(reads, r, context.temp_allocator)
	testing.expect_value(t, n, 3)
	read_group :: proc(doc: ^tape.Document, r: tape.Node_Index, name: string) -> string {
		c, _ := tape.named(reader(doc), r, name)
		b := strings.builder_make(context.temp_allocator)
		for {
			_, v, p := tape.next_child(reader(doc), &c)
			if p != .Found {
				break
			}
			strings.write_string(&b, testkit.scalar_text(doc, v))
			strings.write_byte(&b, '|')
		}
		return strings.to_string(b)
	}
	testing.expect_value(t, read_group(&doc, r, "b"), "bold|x|")
	testing.expect_value(t, read_group(&doc, r, tape.TEXT_KEY), "hello | tail|")
	testing.expect_value(t, read_group(&doc, r, "c"), "y|")
	// Each distinct name is one member of the value, taken by its first element, and as written all five appear.
	c, _, _ := tape.children(reads, r, context.temp_allocator)
	defer tape.destroy(&c)
	keys := make([dynamic]string, context.temp_allocator)
	for {
		k, _, p := tape.next_child(reads, &c)
		if p != .Found {
			break
		}
		append(&keys, testkit.scalar_text(&doc, k))
	}
	testing.expect_value(t, strings.join(keys[:], ",", context.temp_allocator), "#text,b,#text,b,c")
	last, p := tape.member(reads, r, "b", .Last)
	testing.expect_value(t, p, tape.Presence.Found)
	testing.expect_value(t, testkit.scalar_text(&doc, last), "x")
}

// An instruction after an element's last child is the element's foot, as a comment there is, one before an element
// marks it, and one past the root element is the document's foot.
@(test)
an_instruction_after_the_last_child_is_its_elements_foot :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := built(t, "<r><a><b>1</b><?p d?>\n<!--c--></a><?q e?><c/></r><?z?>")
	if !ok {
		return
	}
	a, _ := testkit.member_at(&doc, {"r", "a"})
	c, _ := testkit.member_at(&doc, {"r", "c"})
	b := strings.builder_make(context.temp_allocator)
	for f in doc.facts {
		node := "a" if f.node == a else "c" if f.node == c else "root" if f.node == tape.ROOT else "other"
		fmt.sbprintf(&b, "%v@%s:%s ", f.kind, node, doc.src[f.lo:][:f.n])
	}
	testing.expect_value(t, strings.to_string(b), "Instruction_Foot@root:<?z?> Instruction_Foot@a:<?p d?> Comment_Foot@a:<!--c--> Instruction@c:<?q e?> ")
	// G019-F02 + G019-F03: raw_span on .Array, self-closing array, #text array children, and Key token.
	asrc := `<r>hi<a/>bye<a>1</a></r>`
	adoc, aerr := xml.build(transmute([]u8)asrc, .Xml, {format = tape.Xml_Options{arrays = .Always}})
	defer tape.destroy(&adoc)
	testing.expect_value(t, aerr, nil)
	rv, _ := tape.member(reader(&adoc), tape.ROOT, "r")
	a_arr, _ := tape.member(reader(&adoc), rv, "a")
	t_arr, _ := tape.member(reader(&adoc), rv, tape.TEXT_KEY)
	lo, hi, ok_s := adoc.format.raw_span(&adoc, a_arr)
	testing.expect(t, ok_s && lo < hi && asrc[lo:lo + 4] == "<a/>")
	lo, hi, ok_s = adoc.format.raw_span(&adoc, t_arr + 1)
	testing.expect(t, ok_s && asrc[lo:hi] == "hi")
	lo, hi, ok_s = adoc.format.raw_span(&adoc, a_arr - 1)
	testing.expect(t, ok_s && asrc[lo:hi] == "a")
	// G082-F02: close_end on CONTAINER_PARTIAL scanned doc returns true end past </a> and </r>.
	ssrc := transmute([]u8)string(`<r><a><b>1</b><x/></a><y/></r>`)
	dem, _ := tape.demand_of({{tape.Name("r"), tape.Name("a"), tape.Name("b")}})
	defer tape.destroy_demand(&dem)
	sdoc, serr := xml.scan(ssrc, &dem); defer tape.destroy(&sdoc)
	testing.expect_value(t, serr, nil)
	srv, _ := tape.member(reader(&sdoc), tape.ROOT, "r")
	ce, cok := sdoc.format.close_end(&sdoc, srv)
	testing.expect(t, cok && ce == u64(len(ssrc)))
}
