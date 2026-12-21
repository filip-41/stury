// The internal subset: its grammar, general and parameter entities, the expansion budget, attribute defaults and the
// rule that stops reading declarations.
package xml_tests

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/xml"

@(test)
declarations_of_every_kind_are_accepted :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for text in ([]string {
			"<!DOCTYPE a []><a/>",
			"<!DOCTYPE a [ ]><a/>",
			"<!DOCTYPE a SYSTEM 'a.dtd' [<!ENTITY e 'x'>]><a>&e;</a>",
			"<!DOCTYPE a [<!ELEMENT a EMPTY><!ELEMENT b ANY>]><a/>",
			"<!DOCTYPE a [<!ELEMENT a (#PCDATA|b|c)*><!ELEMENT b (c,(d|e)+,f?)>]><a/>",
			"<!DOCTYPE a [<!ELEMENT a (#PCDATA)>]><a/>",
			"<!DOCTYPE a [<!ATTLIST a b CDATA #IMPLIED c ID #REQUIRED d (x|y) 'x' e NOTATION (n) #FIXED 'n'>]><a c='1'/>",
			"<!DOCTYPE a [<!NOTATION n SYSTEM 'n'><!NOTATION m PUBLIC '-//M'>]><a/>",
			"<!DOCTYPE a [<!ENTITY u SYSTEM 'u.bin' NDATA n><!ENTITY x PUBLIC '-//X' 'x.xml'>]><a/>",
			"<!DOCTYPE a [<!ENTITY % p 'x'><!ENTITY % q SYSTEM 'q.dtd'>]><a/>",
			"<!DOCTYPE a [<!-- c --><?p x?>]><a/>",
			"<!DOCTYPE a [<!ENTITY % d '<!ENTITY e \"y\">'>%d;]><a>&e;</a>",
			"<!DOCTYPE a [<!ENTITY e '&#38;#60;b/>'>]><a>&e;</a>",
			"<!DOCTYPE a [<!ENTITY e '<b>&f;</b>'><!ENTITY f 'x'>]><a>&e;</a>",
		}) {
		testing.expect_value(t, refusal(text), "")
	}
}

@(test)
ill_formed_declarations_are_refused_at_their_byte :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_refusals(t, []Refusal_Case{
		{"<!DOCTYPE a [<!ELEMENT a (b|c,d)>]><a/>", "element_declaration@29"},
		{"<!DOCTYPE a [<!ELEMENT a (#PCDATA|b)>]><a/>", "element_declaration@35"},
		{"<!DOCTYPE a [<!ATTLIST a b BOGUS #IMPLIED>]><a/>", "attribute_declaration@27"},
		{"<!DOCTYPE a [<!ATTLIST a b CDATA '<'>]><a/>", "attribute_lt@34"},
		{"<!DOCTYPE a [<!ENTITY e 'x' >]><a/>", ""},
		{"<!DOCTYPE a [<!ENTITY e x>]><a/>", "entity_declaration@24"},
		{"<!DOCTYPE a [<!ENTITY e '%p;'>]><a/>", "parameter_reference@25"},
		{"<!DOCTYPE a [<!ENTITY % p '<!ENTITY'>%p; e 'x'>]><a/>", "entity_boundary@37"},
		{"<!DOCTYPE a [<!ENTITY % q SYSTEM 'q.dtd'>%q;%p:q;]><a/>", "qualified_name@45"},
		{"<!DOCTYPE a [<!NOTATION n>]><a/>", "notation_declaration@25"},
		{"<!DOCTYPE a [x]><a/>", "subset@13"},
		{"<!DOCTYPE a [<!ENTITY e 'x'>]><a>&f;</a>", "undeclared_entity@33"},
		{"<!DOCTYPE a [<!ENTITY e '&e;'>]><a>&e;</a>", "recursion@35"},
		{"<!DOCTYPE a [<!ENTITY e '<b>'>]><a>&e;</b></a>", "entity_boundary@35"},
		{"<!DOCTYPE a [<!ENTITY e 'x</a>'>]><a>&e;</a>", "entity_boundary@37"},
		{"<!DOCTYPE a [<!NOTATION n SYSTEM 'n'><!ENTITY u SYSTEM 'u' NDATA n>]><a>&u;</a>", "unparsed_entity@72"},
		{"<!DOCTYPE a [<!ENTITY x SYSTEM 'x.xml'>]><a b='&x;'/>", "external_entity@47"},
		{"<!DOCTYPE a [<!ENTITY e '<'>]><a b='&e;'/>", "attribute_lt@36"},
		{"<!DOCTYPE a [<!ENTITY e '&#60;'>]><a b='&e;'/>", "attribute_lt@40"},
		{"<!DOCTYPE a [<!ENTITY e '&#60;b>'>]><a>&e;</b></a>", "entity_boundary@39"},
		// Default namespace / prefixed default attribute checks.
		{"<!DOCTYPE p:a [<!ATTLIST p:a xmlns:q CDATA #FIXED 'urn:q'>]><p:a/>", "unbound_prefix@60"},
		{"<!DOCTYPE a [<!ATTLIST a q:k CDATA 'v'>]><a/>", "unbound_prefix@41"},
		{`<!DOCTYPE a [<!ATTLIST a q:k CDATA 'v'>]><a xmlns:p="u" xmlns:q="u" p:k="1"/>`, "duplicate_expanded@41"},
		{`<!DOCTYPE a [<!ATTLIST a k CDATA 'v'>]><a xmlns:p="u" p:k="1"/>`, ""},
		// Parameter entity and external subset unread vs standalone undeclared checks.
		{"<!DOCTYPE a [<!ENTITY % p ''>%p;]><a>&e;</a>", "unread_entity@37"},
		{"<?xml version='1.0' standalone='yes'?><!DOCTYPE a [<!ENTITY % p ''>%p;]><a>&e;</a>", "undeclared_entity@75"},
		{"<!DOCTYPE a [<!ENTITY e 'x'>]><a>&e;</a>", ""},
	})
}

@(test)
dtd_entity_expansion_attributes_and_namespaces :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Check :: struct {
		path: []string,
		text: string,
		kind: tape.Kind,
		attr: testkit.Attribute,
		ns:   string,
	}
	Case :: struct {
		src:       string,
		checks:    []Check,
		child_len: struct { path: []string, n: int },
	}
	for tc in ([?]Case{
		// Entity text replacement (nested + char ref).
		{
			src = "<!DOCTYPE a [<!ENTITY e 'x &#38;amp; y'><!ENTITY f '&e;!'>]><a><b>&f;</b><c>&#38;</c></a>",
			checks = {
				{path = {"a", "b"}, text = "x & y!", kind = .String},
				{path = {"a", "c"}, text = "&"},
			},
		},
		// Markup in replacement text builds elements.
		{
			src = `<!DOCTYPE a [<!ENTITY e '<b>1</b><c k="v"/>'>]><a>&e;<d>2</d></a>`,
			checks = {
				{path = {"a", "b"}, text = "1"},
				{path = {"a", "d"}, text = "2"},
				{path = {"a", "c"}, attr = {"k", "v"}},
			},
			child_len = {{"a"}, 3},
		},
		// Parameter entity declares what follows.
		{
			src = `<!DOCTYPE a [<!ENTITY % d '<!ENTITY e "from &#38;#37;">'>%d;]><a>&e;</a>`,
			checks = {{path = {"a"}, text = "from %"}},
		},
		// First binding of entity and attribute wins.
		{
			src = "<!DOCTYPE a [<!ENTITY e '1'><!ENTITY e '2'><!ATTLIST a k CDATA 'x' k CDATA 'y'>]><a>&e;</a>",
			checks = {{path = {"a"}, text = "1", attr = {"k", "x"}}},
		},
		// Attribute values normalized by declared type.
		{
			src = "<!DOCTYPE a [<!ENTITY s 'p&#9;q'><!ATTLIST a t NMTOKENS #IMPLIED c CDATA #IMPLIED d CDATA '  x\ty  '>]><a t='  one \r\n two  ' c=' &s;&#9;\r\nz' u='a&#10;b'/>",
			checks = {
				{path = {"a"}, attr = {"t", "one two"}},
				{path = {"a"}, attr = {"c", " p q\t z"}},
				{path = {"a"}, attr = {"u", "a\nb"}},
				{path = {"a"}, attr = {"d", "  x y  "}},
			},
		},
		// Default declares a namespace; normalized namespace URI via entity.
		{
			src = "<!DOCTYPE p:a [<!ATTLIST p:a xmlns:p CDATA #FIXED 'urn:p'>]><p:a/>",
			checks = {{path = {"p:a"}, ns = "urn:p"}},
		},
		{
			src = `<!DOCTYPE p:a [<!ENTITY u "urn:x">]><p:a xmlns:p="&u;&#58;y"/>`,
			checks = {{path = {"p:a"}, ns = "urn:x:y"}},
		},
		// HTML names under XHTML public ID.
		{
			src = "<!DOCTYPE html PUBLIC '-//W3C//DTD XHTML 1.0 Strict//EN' 'http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd'><html>&nbsp;&eacute;</html>",
			checks = {{path = {"html"}, text = " é"}},
		},
		// XML 1.0 §4.4.5: respelled markup entities expand per spec.
		{
			src = "<!DOCTYPE a [<!ENTITY e '&#60;b/>'>]><a>&e;</a>",
			checks = {{path = {"a", "b"}}},
		},
		{
			src = `<!DOCTYPE a [<!ENTITY e '&#60;b k="v">hi&#60;/b>'>]><a>&e;<d>2</d></a>`,
			checks = {
				{path = {"a", "b"}, text = "hi", attr = {"k", "v"}},
				{path = {"a", "d"}, text = "2"},
			},
		},
		{
			src = `<!DOCTYPE a [<!ENTITY f '&#60;c>2&#60;/c>'><!ENTITY e '&#60;b>&f;&#60;/b>'>]><a>&e;</a>`,
			checks = {{path = {"a", "b", "c"}, text = "2"}},
		},
		{
			src = `<!DOCTYPE a [<!ENTITY e '&#60;!-- note -->hello'>]><a>&e;</a>`,
			checks = {{path = {"a"}, text = "hello"}},
		},
	}) {
		doc, ok := built(t, tc.src)
		if !ok {
			continue
		}
		for ch in tc.checks {
			node, found := testkit.member_at(&doc, ch.path)
			testing.expectf(t, found, "missing %v in %s", ch.path, tc.src)
			if !found {
				continue
			}
			if ch.text != "" || ch.kind != .Null {
				s, k := testkit.text_at(&doc, ..ch.path)
				if ch.text != "" {
					testing.expect_value(t, s, ch.text)
				}
				if ch.kind != .Null {
					testing.expect_value(t, k, ch.kind)
				}
			}
			if ch.attr.name != "" {
				v, has := testkit.attribute_value(&doc, node, ch.attr.name)
				testing.expect_value(t, has, true)
				testing.expect_value(t, v, ch.attr.value)
			}
			if ch.ns != "" {
				uri, p := tape.namespace(&doc, node)
				testing.expect_value(t, p, tape.Presence.Found)
				testing.expect_value(t, uri, ch.ns)
			}
		}
		if len(tc.child_len.path) > 0 {
			parent, _ := testkit.member_at(&doc, tc.child_len.path)
			n, _, _ := tape.length(reader(&doc), parent, context.temp_allocator)
			testing.expect_value(t, n, tc.child_len.n)
		}
	}

	// Declared defaults fill absent attributes on each repeated element.
	{
		text := "<!DOCTYPE r [<!ATTLIST e d CDATA 'dx' f CDATA #FIXED 'fx' i CDATA #IMPLIED q CDATA #REQUIRED>]><r><e q='1'/><e q='2' d='own'/></r>"
		if doc, ok := built(t, text); ok {
			r, _ := testkit.member_at(&doc, {"r"})
			want := [2][]testkit.Attribute{{{"q", "1"}, {"d", "dx"}, {"f", "fx"}}, {{"q", "2"}, {"d", "own"}, {"f", "fx"}}}
			c, _ := tape.named(reader(&doc), r, "e")
			for row in want {
				_, e, p := tape.next_child(reader(&doc), &c)
				testing.expect_value(t, p, tape.Presence.Found)
				got := testkit.attributes_of(&doc, e)
				testing.expectf(t, len(got) == len(row), "%v, want %v", got, row)
				for w, i in row {
					testing.expectf(t, i < len(got) && got[i] == w, "attribute %d: %v, want %v", i, got, w)
				}
			}
		}
	}

	// Replacement nodes are views of the subset.
	{
		text := "<!DOCTYPE a [<!ENTITY e '<b>1</b>'><!ATTLIST c k CDATA 'v'>]><a>&e;<c>2</c></a>"
		if doc, ok := built(t, text); ok {
			subset_hi := u64(strings.index(text, "]>"))
			b, _ := testkit.member_at(&doc, {"a", "b"})
			c, _ := testkit.member_at(&doc, {"a", "c"})
			testing.expect(t, doc.nodes[b].lo < subset_hi)
			testing.expect(t, doc.nodes[c].lo > subset_hi)
			v, found := testkit.attribute_value(&doc, c, "k")
			testing.expect(t, found)
			testing.expect_value(t, v, "v")
		}
	}
}

// A text that refers to the DTD's entities decodes by the DTD its document holds, with no memory, both for a build
// and for a scan's document.
@(test)
an_entity_text_decodes_by_the_dtd_its_document_holds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("<!DOCTYPE a [<!ENTITY e 'xyz'>]><a>&e;&e;</a>")
	doc, err := xml.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	a, _ := testkit.member_at(&doc, {"a"})
	buf: [16]u8
	text, ok := tape.node_text(&doc, a, buf[:])
	testing.expect(t, ok && text == "xyzxyz")
	d, _ := tape.demand_of({{tape.Name("a")}}, allocator = context.temp_allocator)
	s, serr := xml.scan(src, &d)
	defer tape.destroy(&s)
	testing.expect_value(t, serr, nil)
	at, _ := tape.member({&s, nil}, tape.ROOT, "a")
	scanned, scanned_ok := tape.node_text(&s, at, buf[:])
	testing.expect(t, scanned_ok && scanned == "xyzxyz")
	// G082-F01: markup entity at walk-stack grow depth (512/1025) must not use stale frame pointer.
	for depth in ([?]int{512, 1025}) {
		s := strings.concatenate({"<!DOCTYPE a [<!ENTITY e '<b/>'>]>", strings.repeat("<a>", depth, context.temp_allocator), "&e;", strings.repeat("</a>", depth, context.temp_allocator)}, context.temp_allocator)
		d, derr := xml.build(transmute([]u8)s, .Xml, {budget = {depth = u32(depth + 16)}})
		testing.expectf(t, derr == nil, "G082-F01 depth %d: %v", depth, derr)
		tape.destroy(&d)
	}
	// G020-F01: 5k general entities build linearly without O(N^2) re-measure stall.
	eb := strings.builder_make(context.temp_allocator)
	strings.write_string(&eb, "<!DOCTYPE r [")
	for i in 0 ..< 5000 { fmt.sbprintf(&eb, "<!ENTITY e%d 'v'>", i) }
	strings.write_string(&eb, "]><r>&e4999;</r>")
	if ed, eok := built(t, strings.to_string(eb)); eok { testing.expect_value(t, testkit.scalar_text(&ed, 2), "v") }
	free_all(context.temp_allocator)
}

@(test)
billion_laughs_and_quadratic_blowup_refused_by_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Billion laughs.
	{
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "<!DOCTYPE a [<!ENTITY l0 'lol'>")
		for i in 1 ..= 9 {
			fmt.sbprintf(&b, "<!ENTITY l%d '", i)
			for _ in 0 ..< 10 {
				fmt.sbprintf(&b, "&l%d;", i - 1)
			}
			strings.write_string(&b, "'>")
		}
		strings.write_string(&b, "]><a>&l9;</a>")
		testing.expect_value(t, testkit.code_of(xml.validate(b.buf[:], .Xml)), "exceeded Expansion")
	}
	// Quadratic blowup (refused under default budget, accepted with large budget).
	{
		big := strings.repeat("x", 40_000, context.temp_allocator)
		refs := strings.repeat("&e;", 4_000, context.temp_allocator)
		text := strings.concatenate({"<!DOCTYPE a [<!ENTITY e '", big, "'>]><a b='", refs, "'>", refs, "</a>"}, context.temp_allocator)
		testing.expect_value(t, testkit.code_of(xml.validate(transmute([]u8)text, .Xml)), "exceeded Expansion")
		testing.expect_value(t, xml.validate(transmute([]u8)text, .Xml, {budget = {expansion = 1 << 30}}), nil)
	}
	// G019-F01: explicit expansion > default must lift node_bound in build too.
	eb := strings.builder_make(context.temp_allocator)
	strings.write_string(&eb, "<!DOCTYPE a [<!ENTITY l0 'x'>")
	for i in 1 ..= 20 { fmt.sbprintf(&eb, "<!ENTITY l%d '&l%d;&l%d;'>", i, i - 1, i - 1) }
	strings.write_string(&eb, "]><a>&l20;</a>")
	eopts := xml.Options{budget = {expansion = 16 << 20}}
	testing.expect_value(t, xml.validate(eb.buf[:], .Xml, eopts), nil)
	ed, eerr := xml.build(eb.buf[:], .Xml, eopts)
	testing.expect_value(t, eerr, nil)
	tape.destroy(&ed)
}

@(test)
unread_parameter_entity_and_external_subset_rules :: proc(t: ^testing.T) {
	testkit.deadline(t)
	stopped := "<!DOCTYPE a [<!ENTITY % ext SYSTEM 'x.dtd'>%ext;<!ENTITY e 'late'><!ATTLIST a k CDATA 'd'>]><a>&e;</a>"
	testing.expect_value(t, refusal(stopped), "unread_entity@95")
	if doc, ok := built(t, stopped, {tolerate = {.Unread_Entity}}); ok {
		a, _ := testkit.member_at(&doc, {"a"})
		_, has := testkit.attribute_value(&doc, a, "k")
		testing.expect_value(t, has, false)
		testing.expect_value(t, testkit.scalar_text(&doc, a), "&e;")
	}

	unread := "<!DOCTYPE a SYSTEM 'a.dtd'><a>&e;</a>"
	expect_refusals(t, []Refusal_Case{
		{unread, "unread_entity@30"},
		{"<?xml version='1.0' standalone='yes'?><!DOCTYPE a SYSTEM 'a.dtd'><a>&e;</a>", "undeclared_entity@68"},
	})
	_, _, err := tokens_of(unread, {tolerate = {.Unread_Entity}})
	testing.expect_value(t, err, nil)
	if doc, ok := built(t, unread, {tolerate = {.Unread_Entity}}); ok {
		a, _ := testkit.member_at(&doc, {"a"})
		testing.expect_value(t, testkit.scalar_text(&doc, a), "&e;")
	}
}

// A document holds its DTD's tables, so the texts that refer to its entities decode with no memory, from threads at
// once, and the documents of a scan in pieces and of member records decode them as the whole build does.
@(test)
entity_texts_decode_with_no_memory_on_threads :: proc(t: ^testing.T) {
	testkit.deadline(t)
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	strings.write_string(&b, "<!DOCTYPE r [")
	for i in 0 ..< 300 {
		fmt.sbprintf(&b, "<!ENTITY e%d 'value %d'>", i, i)
	}
	strings.write_string(&b, "]><r>")
	for i in 0 ..< 300 {
		fmt.sbprintf(&b, "<a k='&e%d;'>&e%d;&amp;</a>", i, i)
	}
	strings.write_string(&b, "</r>")
	src := transmute([]u8)strings.to_string(b)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	doc, err := xml.build(src, .Xml, {}, mem.tracking_allocator(&track))
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	made := track.total_allocation_count
	Reading :: struct {
		doc:  ^tape.Document,
		read: int,
	}
	read_all :: proc(r: ^Reading) {
		buf: [64]u8
		for at in 0 ..< len(r.doc.nodes) {
			if text, ok := tape.node_text(r.doc, tape.Node_Index(at), buf[:]); ok && strings.has_prefix(text, "value ") {
				r.read += 1
			}
		}
		for f in r.doc.facts {
			if f.kind != .Attribute {
				continue
			}
			_, value := tape.attribute(r.doc, f)
			if text, ok := tape.node_text(r.doc, value, buf[:]); ok && strings.has_prefix(text, "value ") {
				r.read += 1
			}
		}
	}
	readings: [4]Reading
	threads: [4]^thread.Thread
	for &r, i in readings {
		r.doc = &doc
		threads[i] = thread.create_and_start_with_poly_data(&r, read_all)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for r in readings {
		testing.expect_value(t, r.read, 600)
	}
	testing.expect_value(t, track.total_allocation_count, made)
	whole := texts_of(&doc)
	d, _ := tape.demand_of({{tape.Name("r")}}, allocator = context.temp_allocator)
	pieces := tape.Pieces{last = true}
	defer tape.destroy(&pieces)
	held, herr := xml.scan(src, &d, .Xml, {}, {pieces = &pieces})
	defer tape.destroy(&held)
	testing.expect_value(t, herr, nil)
	testing.expect_value(t, texts_of(&held), whole)
	r := xml.records_open(src, .Members)
	defer tape.destroy_records(&r)
	member: [1]tape.Record
	docs: [1]tape.Document
	whole_member, _ := tape.demand_of({{}}, allocator = context.temp_allocator)
	got := 0
	for xml.records_scan(&r, &whole_member, member[:], docs[:]) == 1 {
		got += strings.count(texts_of(&docs[0]), "value ")
		tape.destroy(&docs[0])
	}
	testing.expect_value(t, r.err, nil)
	testing.expect_value(t, got, 300)
}

// The texts of the string nodes of `doc`, one after another.
@(private = "file")
texts_of :: proc(doc: ^tape.Document) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	buf: [64]u8
	for at in 0 ..< len(doc.nodes) {
		if doc.nodes[at].kind == .String && doc.nodes[at].role == .Value {
			text, _ := tape.node_text(doc, tape.Node_Index(at), buf[:])
			strings.write_string(&b, text)
		}
	}
	return strings.to_string(b)
}

@(test)
entity_close_tag_near_src_end_does_not_overread :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Opening `<a>` sits within 6 bytes of the end of a freshly allocated buffer while the entity literal has >8 bytes;
	// `st_end`'s load8 fast path must not read past `src` on `f.tag[1:]`.
	lit := `<!DOCTYPE a [<!ENTITY e "</a>        ">]><a>&e;`
	buf := make([]u8, len(lit))
	defer delete(buf)
	copy(buf, lit)
	testing.expect(t, xml.validate(buf) != nil)
}

@(test)
attlist_entity_bomb_is_refused_in_linear_time :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Bomb :: struct {
		base:   string,
		fanout: int,
		levels: int,
		root:   string,
	}
	for c in ([]Bomb {
			{base = "lol", fanout = 10, levels = 9, root = "<a/>"},
			{base = "lol", fanout = 2, levels = 30, root = "<a/>"},
			{base = "", fanout = 2, levels = 30, root = "<a/>"},
			{base = "lol", fanout = 2, levels = 30, root = "<unused/>"},
		}) {
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "<!DOCTYPE a [<!ENTITY l0 '%s'>", c.base)
		for i in 1 ..= c.levels {
			fmt.sbprintf(&b, "<!ENTITY l%d '", i)
			for _ in 0 ..< c.fanout {
				fmt.sbprintf(&b, "&l%d;", i - 1)
			}
			strings.write_string(&b, "'>")
		}
		fmt.sbprintf(&b, "<!ATTLIST a x CDATA '&l%d;'>]>%s", c.levels, c.root)
		start := time.tick_now()
		err := xml.validate(b.buf[:], .Xml)
		elapsed := time.tick_since(start)
		testing.expect_value(t, testkit.code_of(err), "exceeded Expansion")
		testing.expectf(t, elapsed < 10 * time.Millisecond, "ATTLIST bomb (%dx%d, %q) took %v", c.fanout, c.levels, c.base, elapsed)
	}
}

@(test)
parameter_entity_billion_laughs_trips_expansion_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `<!DOCTYPE r [<!ENTITY % p0 "&#x3c;!--x--&#x3e;">`)
	for lvl in 1 ..= 12 {
		fmt.sbprintf(&sb, `<!ENTITY %% p%d "`, lvl)
		for _ in 0 ..< 10 {
			fmt.sbprintf(&sb, `&#37;p%d;`, lvl - 1)
		}
		strings.write_string(&sb, `">`)
	}
	strings.write_string(&sb, `%p12;]><r/>`)
	err := xml.validate(transmute([]u8)strings.to_string(sb), .Xml, {budget = {expansion = 4096}})
	ex, is_ex := err.(tape.Exceeded)
	testing.expectf(t, is_ex && ex.kind == .Expansion, "expected Expansion budget error, got %v", err)
}

@(test)
unread_entity_tolerance_keeps_undeclared_entities_literal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	opts := xml.Options{tolerate = {.Unread_Entity}}

	// Without tolerance, bare DOCTYPE / no-DOCTYPE / complete internal-subset undeclared entities are refused.
	for bad in ([?]string{
		`<!DOCTYPE r><r>&unknown;</r>`,
		`<r>&unknown;</r>`,
		`<!DOCTYPE r [<!ENTITY a 'ok'>]><r>&a;-&unknown;</r>`,
	}) {
		testing.expectf(t, strings.has_prefix(refusal(bad), "undeclared_entity@"), "%q -> %s", bad, refusal(bad))
	}

	// With `.Unread_Entity`, all of them succeed, mark `.Tolerated`, and preserve `&unknown;` verbatim.
	for tc in ([?][2]string{
		{`<!DOCTYPE r><r>&unknown;</r>`, "&unknown;"},
		{`<r a="x&unknown;y">hi &foo; &amp; &bar;</r>`, "hi &foo; & &bar;"},
		{`<!DOCTYPE r [<!ENTITY a 'ok'>]><r>&a;-&unknown;</r>`, "ok-&unknown;"},
	}) {
		if doc, ok := built(t, tc[0], opts); ok {
			testing.expect(t, .Tolerated in doc.flags)
			s, _ := testkit.text_at(&doc, "r")
			testing.expect_value(t, s, tc[1])
			if strings.contains(tc[0], `a="`) {
				r, _ := testkit.member_at(&doc, {"r"})
				v, has := testkit.attribute_value(&doc, r, "a")
				testing.expect(t, has && v == "x&unknown;y")
				out, _, werr := xml.write(&doc)
				defer delete(out)
				testing.expectf(t, werr == nil && xml.validate(out) == nil, "write %v: %s", werr, out)
			}
		}
	}

	// Explicit `standalone='yes'` still enforces WFC: Entity Declared even under `.Unread_Entity`.
	testing.expect_value(
		t,
		refusal("<?xml version='1.0' standalone='yes'?><!DOCTYPE a SYSTEM 'a.dtd'><a>&e;</a>", opts),
		"undeclared_entity@68",
	)
	testing.expect_value(
		t,
		refusal("<?xml version='1.0' standalone='yes'?><a>&e;</a>", opts),
		"undeclared_entity@41",
	)

	// Under `.Members` streaming records, `.Tolerated` is scoped per record (not sticky onto subsequent clean records).
	{
		src := transmute([]u8)string(`<r><a>&foo;</a><b>ok</b></r>`)
		rec := xml.records_open(src, .Members, .Xml, opts)
		defer tape.destroy(&rec)
		d, _ := tape.demand_of({{}}, allocator = context.temp_allocator)
		rinfo: [4]tape.Record
		docs: [4]tape.Document
		n := xml.records_scan(&rec, &d, rinfo[:], docs[:])
		defer for i in 0 ..< n { tape.destroy(&docs[i]) }
		testing.expect_value(t, n, 2)
		if n == 2 {
			testing.expect(t, .Tolerated in docs[0].flags)
			testing.expect(t, .Tolerated not_in docs[1].flags)
		}
	}
}

@(test)
dtd_and_wide_attrs_seeded :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build XML with internal DTD (`<!ENTITY>` + `<!ATTLIST>`) and >16 attributes (wide attribute hash table).
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `<!DOCTYPE root [<!ENTITY greet "hi"><!ATTLIST item def CDATA "defaulted">]><root><item`)
	for i in 0 ..< 20 {
		fmt.sbprintf(&sb, ` a%02d="v%02d"`, i, i)
	}
	strings.write_string(&sb, `>&greet;</item></root>`)
	ok_xml := transmute([]u8)strings.to_string(sb)

	for seed in ([]u64{0xFACE_B00C_4242_1337, tape.random_seed()}) {
		opts := tape.Options{seed = seed}
		testing.expect_value(t, xml.validate(ok_xml, .Xml, opts), nil)
		doc, err := xml.build(ok_xml, .Xml, opts)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		txt, _ := testkit.text_at(&doc, "root", "item")
		testing.expect_value(t, txt, "hi")
		item_node, iok := testkit.member_at(&doc, {"root", "item"})
		testing.expect(t, iok)
		v_def, has_def := testkit.attribute_value(&doc, item_node, "def")
		testing.expect(t, has_def && v_def == "defaulted")
		v_18, has_18 := testkit.attribute_value(&doc, item_node, "a18")
		testing.expect(t, has_18 && v_18 == "v18")

		// Wide duplicate attribute (hashed table in `states.odin`) is still refused under seeded hashing.
		sb_dup: strings.Builder
		strings.builder_init(&sb_dup)
		defer strings.builder_destroy(&sb_dup)
		strings.write_string(&sb_dup, `<root><item`)
		for i in 0 ..< 20 {
			fmt.sbprintf(&sb_dup, ` a%02d="v%02d"`, i, i)
		}
		strings.write_string(&sb_dup, ` a12="dup"/></root>`)
		got_dup := refusal(strings.to_string(sb_dup), opts)
		testing.expectf(t, strings.has_prefix(got_dup, "duplicate_attribute@"), "got %q", got_dup)
	}
}
