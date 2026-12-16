package xsd_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/xml"
import "stury:lib/schema/check"
import "stury:testkit/util"

@(test)
dtd_elements_occurrences_choices_mixed_and_recursion :: proc(t: ^testing.T) {
	util.deadline(t)
	dtd_src :: `
	<!-- Book catalog DTD -->
	<?app version="1"?>
	<!ELEMENT catalog (title, book+, note?)>
	<!ELEMENT title (#PCDATA)>
	<!ELEMENT book (name, (isbn | issn), tag*, summary?, br?)>
	<!ELEMENT name (#PCDATA)>
	<!ELEMENT isbn (#PCDATA)>
	<!ELEMENT issn (#PCDATA)>
	<!ELEMENT tag (#PCDATA)>
	<!ELEMENT summary (#PCDATA | em | code)*>
	<!ELEMENT em (#PCDATA)>
	<!ELEMENT code (#PCDATA)>
	<!ELEMENT br EMPTY>
	<!ELEMENT note ANY>
	`
	c := must_compile_dtd(t, dtd_src)
	defer destroy(c)

	expect_xml_batch(t, c, {
		`<catalog><title>SciFi</title><book><name>Dune</name><isbn>978-0441172719</isbn></book></catalog>`,
		`<catalog><title>SciFi</title><book><name>Dune</name><issn>1234-5678</issn><tag>classic</tag><summary>A <em>great</em> read</summary><br/></book><note><anything>ok</anything></note></catalog>`,
	}, {
		`<catalog><title>Empty</title></catalog>`,
		`<catalog><title>SciFi</title><book><name>Dune</name><isbn>1</isbn><issn>2</issn></book></catalog>`,
		`<catalog><title>SciFi</title><book><name>Dune</name></book></catalog>`,
		`<catalog><title>SciFi</title><book><name>Dune</name><isbn>1</isbn><br>bad</br></book></catalog>`,
		`<catalog><title>SciFi</title><book><name>Dune</name><isbn>1</isbn><summary><u>no</u></summary></book></catalog>`,
	}, arrays_schema = true)

	// `--xml-arrays=schema` wraps single `<book>` and `<tag>` into arrays while keeping scalar `<title>`/`<name>` unwrapped.
	j := xml_normalized_json(t, c, `<catalog><title>SciFi</title><book><name>Dune</name><isbn>1</isbn><tag>classic</tag></book></catalog>`)
	defer delete(j)
	testing.expect_value(t, j, `{"catalog":{"title":"SciFi","book":[{"name":"Dune","isbn":"1","tag":["classic"]}]}}`)

	// Recursive DTD element (`<!ELEMENT node (label, node*)>`).
	expect_dtd_cases(t, []Dtd_Case{{
		dtd = `<!ELEMENT node (label, node*)><!ELEMENT label (#PCDATA)>`,
		ok_xml = {`<node><label>root</label><node><label>c1</label><node><label>c2</label></node></node></node>`},
		ok_json = {`{"node":{"label":"root","node":[{"label":"a"},{"label":"b","node":[{"label":"c"}]}]}}`},
		bad_json = {`{"node":{"label":"root","node":[{"node":[]}]}}`},
		arrays_schema = true,
	}})
}

@(test)
dtd_internal_subset_attlists_and_conditional_sections :: proc(t: ^testing.T) {
	util.deadline(t)
	internal :: `
	<!DOCTYPE memo [
		<!ELEMENT body (#PCDATA)>
		<!ELEMENT memo (to, body)>
		<!ELEMENT to (#PCDATA)>
		<!ATTLIST memo
			id ID #REQUIRED
			priority (low | normal | high) "normal"
			version CDATA #FIXED "2"
			tags NMTOKENS #IMPLIED>
	]>`
	c := must_compile_dtd(t, internal)
	defer destroy(c)
	testing.expect_value(t, c.meta.root_element, "memo")
	testing.expect_value(t, len(c.meta.attributes), 4)
	expect_xml(t, c, `<memo id="m1" priority="high" version="2"><to>Ada</to><body>Hi</body></memo>`, true)

	expect_dtd_cases(t, []Dtd_Case{
		// `.At_Prefix` mode validates required/enum/fixed/tokenized DTD attributes on JSON projections!
		{
			dtd = internal,
			opts = {attributes = .At_Prefix},
			ok_json = {`{"memo":{"to":"Ada","body":"Hi","@id":"m1","@priority":"high","@version":"2","@tags":"a b-1"}}`},
			bad_json = {
				`{"memo":{"to":"Ada","body":"Hi","@priority":"high"}}`,
				`{"memo":{"to":"Ada","body":"Hi","@id":"m1","@priority":"urgent"}}`,
				`{"memo":{"to":"Ada","body":"Hi","@id":"m1","@version":"3"}}`,
				`{"memo":{"to":"Ada","body":"Hi","@id":"1bad"}}`,
			},
		},
		// Parameter entities + conditional sections (`INCLUDE` & `IGNORE`, including PE-driven keyword & nested IGNORE).
		{
			dtd = `
			<!ENTITY % inc "INCLUDE">
			<!ENTITY % ign "IGNORE">
			<!ENTITY % common "title, author">
			<!ELEMENT doc (%common;, extra?)>
			<!ELEMENT title (#PCDATA)>
			<!ELEMENT author (#PCDATA)>
			<![ %inc; [ <!ELEMENT extra (#PCDATA)> ]]>
			<![ %ign; [ <!ELEMENT broken (not valid at all <![ nested ]]> <!ELEMENT extra EMPTY> ]]>`,
			ok_xml = {`<doc><title>T</title><author>A</author><extra>more</extra></doc>`, `<doc><title>T</title><author>A</author></doc>`},
		},
	})
}

@(test)
dtd_parameter_entity_security_cycles_and_errors :: proc(t: ^testing.T) {
	util.deadline(t)

	bomb :: `
	<!ENTITY % a "aaaaaaaaaa">
	<!ENTITY % b "%a;%a;%a;%a;%a;%a;%a;%a;%a;%a;">
	<!ENTITY % c "%b;%b;%b;%b;%b;%b;%b;%b;%b;%b;">
	<!ENTITY % d "%c;%c;%c;%c;%c;%c;%c;%c;%c;%c;">
	<!ELEMENT r (#PCDATA)>`
	expect_dtd_errors(t, []Compile_Err_Case{
		{src = bomb, opts = {budget = {expansion = 512}}, want = .Budget_Exceeded},
		{src = `<!ENTITY % a "%b;"><!ENTITY % b "%a;"><!ELEMENT r (%a;)>`, want = .Unresolved_Ref},
		{src = `<!ENTITY % a "&#37;b;"><!ENTITY % b "&#37;a;"><!ELEMENT r (%a;)>`, want = .Cycle},
		{src = `<!ENTITY % ext SYSTEM "http://evil.example/a.dtd"><!ELEMENT r EMPTY>`, want = .Unsupported},
		{src = `<!ELEMENT r (a, b | c)><!ELEMENT a EMPTY><!ELEMENT b EMPTY><!ELEMENT c EMPTY>`, want = .Syntax},
		{src = `<!ELEMENT r (missing)>`, want = .Unresolved_Ref, want_name = "missing"},
		{src = `<!-- bad -- comment --><!ELEMENT r EMPTY>`, want = .Syntax},
	})
}

@(test)
dtd_empty_any_choices_and_syntax_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	expect_dtd_cases(t, []Dtd_Case{
		{
			dtd = `<!ELEMENT doc (item*)><!ELEMENT item (#PCDATA)>`,
			ok_xml = {`<doc/>`, `<doc></doc>`, `<doc><item/></doc>`},
			arrays_schema = true,
		},
		{
			dtd = `<!ELEMENT doc (a, b)*><!ELEMENT a (#PCDATA)><!ELEMENT b (#PCDATA)>`,
			ok_xml = {`<doc/>`},
			arrays_schema = true,
		},
		{
			dtd = `<!ELEMENT r ((a | b) | c)><!ELEMENT a (#PCDATA)><!ELEMENT b (#PCDATA)><!ELEMENT c (#PCDATA)>`,
			ok_json = {`{"r":{"a":"1"}}`, `{"r":{"b":"2"}}`, `{"r":{"c":"3"}}`},
			bad_json = {`{"r":{"a":"1","b":"2"}}`, `{"r":{}}`},
		},
		{
			dtd = `<!ELEMENT sec (title, (para | list)+)><!ELEMENT title (#PCDATA)><!ELEMENT para (#PCDATA)><!ELEMENT list (#PCDATA)>`,
			ok_xml = {`<sec><title>T</title><para>Hi</para></sec>`, `<sec><title>T</title><para>Hi</para><list>One</list></sec>`},
			bad_xml = {`<sec><title>T</title></sec>`},
		},
		{
			dtd = `<![IGNORE[ stuff ]]]><!ELEMENT doc (item)><!ELEMENT item (#PCDATA)>`,
			ok_xml = {`<doc><item>ok</item></doc>`},
		},
		{
			dtd = `<!ELEMENT doc (br, img, box)><!ELEMENT br EMPTY><!ELEMENT img EMPTY><!ATTLIST img src CDATA #REQUIRED><!ELEMENT box ANY><!ATTLIST box id ID #REQUIRED>`,
			opts = {attributes = .At_Prefix},
			ok_json = {`{"doc":{"br":null,"img":{"@src":"a.png"},"box":{"@id":"b1","extra":123}}}`, `{"doc":{"br":{},"img":{"@src":"a.png"},"box":{"@id":"b1"}}}`},
			bad_json = {`{"doc":{"br":null,"img":null,"box":{"@id":"b1"}}}`, `{"doc":{"br":null,"img":{"@src":"a.png"},"box":{"extra":1}}}`},
		},
		{
			dtd = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA #FIXED "&#65;&#x42;">`,
			ok_xml = {`<r v="AB"/>`},
			bad_xml = {`<r v="CD"/>`},
		},
	})

	// Wide ATTLIST (>8 attrs) promotes to hash-set dedup while preserving XML 1.0 §3.3 first-declaration-wins.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<!ELEMENT wide EMPTY>\n<!ATTLIST wide\n")
	for i in 0 ..< 16 { fmt.sbprintf(&sb, "  a%d CDATA #IMPLIED\n", i) }
	strings.write_string(&sb, "  a0 CDATA #REQUIRED\n  a12 CDATA #REQUIRED\n>\n")
	cw := must_compile_dtd(t, strings.to_string(sb), {attributes = .At_Prefix})
	defer destroy(cw)
	testing.expect_value(t, len(cw.meta.attributes), 16)
	expect_json(t, cw, `{"wide":{}}`, true)

	// Syntax / No_Schema / character ref / step-budget errors.
	expect_dtd_errors(t, []Compile_Err_Case{
		{src = `<!DOCTYPE root [ <!ELEMENT root EMPTY>`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r a CDATA "&foo" b CDATA "ok">`, want = .Syntax},
		{src = `<!DOCTYPE root><root/>`, want = .No_Schema},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#1_0;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#+65;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#0;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#x110000;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r a1 CDATA #IMPLIED a2 CDATA #IMPLIED a3 CDATA #IMPLIED a4 CDATA #IMPLIED a5 CDATA #IMPLIED>`, opts = {budget = {steps = 3}}, want = .Budget_Exceeded},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r k (a|b|c|d|e|f) #IMPLIED>`, opts = {budget = {steps = 4}}, want = .Budget_Exceeded},
	})
}

@(test)
dtd_id_idref_idrefs_uniqueness_and_resolution :: proc(t: ^testing.T) {
	util.deadline(t)

	dtd := `
		<!ELEMENT doc (node+)>
		<!ELEMENT node EMPTY>
		<!ATTLIST node
			id ID #REQUIRED
			ref IDREF #IMPLIED
			refs IDREFS #IMPLIED>
	`
	expect_dtd_cases(t, []Dtd_Case{{
		dtd = dtd,
		ok_xml = {
			`<doc><node id="a" ref="b" refs="a b"/><node id="b" ref="a"/></doc>`,
			`<doc><node id="x1"/><node id="x2" refs="x1 x2"/></doc>`,
		},
		bad_xml = {
			// Duplicate IDs.
			`<doc><node id="a"/><node id="a"/></doc>`,
			// Unresolved IDREF (backward / forward) and partial dangling IDREFS.
			`<doc><node id="a" ref="missing"/></doc>`,
			`<doc><node id="a" refs="a missing"/></doc>`,
		},
	}})

	// Verify Sink error reporting on streaming DTD check.
	c := must_compile_dtd(t, dtd, {attributes = .Xml_Facts})
	defer destroy(c)
	sink: check.Sink
	defer check.sink_destroy(&sink)
	r := xml.check(transmute([]u8)string(`<doc><node id="a"/><node id="a" ref="ghost"/></doc>`), &c.plan, sink = &sink)
	defer check.result_destroy(&r)
	testing.expect(t, !r.valid)
	saw_dup, saw_fk := false, false
	for e in sink.entries {
		if e.kind == .Not_Unique { saw_dup = true }
		if e.kind == .Foreign_Key { saw_fk = true }
	}
	testing.expectf(t, saw_dup && saw_fk, "expected .Not_Unique and .Foreign_Key in DTD sink, got %v", sink.entries)
}
