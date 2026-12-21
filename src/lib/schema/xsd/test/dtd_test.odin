package xsd_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/xml"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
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

	// P2-7: 50-element chain compiles cleanly under default depth limit (128).
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 50 { fmt.sbprintf(&sb, "<!ELEMENT e%d (e%d)>\n", i, i + 1) }
	strings.write_string(&sb, "<!ELEMENT e50 (#PCDATA)>\n")
	cc := must_compile_dtd(t, strings.to_string(sb))
	defer destroy(cc)
	testing.expect(t, cc.description.root >= 0)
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
	xext, is_xml := c.description.ext.(rules.Xml_Schema_Ext)
	testing.expect(t, is_xml)
	testing.expect_value(t, xext.root_element, "memo")
	testing.expect_value(t, xext.root_candidates, 1)
	expect_xml_batch(t, c, {
		`<memo id="m1" priority="high" version="2"><to>Ada</to><body>Hi</body></memo>`,
		`<memo id="m1" priority="high" version="2" tags="a b-1"><to>Ada</to><body>Hi</body></memo>`,
	}, {
		`<memo priority="high"><to>Ada</to><body>Hi</body></memo>`,
		`<memo id="m1" priority="urgent"><to>Ada</to><body>Hi</body></memo>`,
		`<memo id="m1" version="3"><to>Ada</to><body>Hi</body></memo>`,
		`<memo id="1bad"><to>Ada</to><body>Hi</body></memo>`,
	})

	expect_dtd_cases(t, []Dtd_Case{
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
		{src = `<!ENTITY % e ""><!ELEMENT r (%e;%e;%e;%e;) EMPTY>`, opts = {budget = {steps = 2}}, want = .Budget_Exceeded},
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
			ok_xml = {`<doc><br/><img src="a.png"/><box id="b1"><extra>123</extra></box></doc>`, `<doc><br/><img src="a.png"/><box id="b1"/></doc>`},
			bad_xml = {`<doc><br/><img/><box id="b1"/></doc>`, `<doc><br/><img src="a.png"/><box><extra>1</extra></box></doc>`, `<doc><br/><img src="a.png"/><box id="b1"/><box id="b2"/></doc>`},
		},
		{
			dtd = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA #FIXED "&#65;&#x42;">`,
			ok_xml = {`<r v="AB"/>`},
			bad_xml = {`<r v="CD"/>`},
		},
		{
			dtd = "<!ENTITY g \"hi\"><!ENTITY % d \"pe\"><!ELEMENT r EMPTY><!ATTLIST r a CDATA #FIXED \"x&#9;y&g;%d;\" b NMTOKENS #FIXED \"  p\tq  \">",
			ok_xml = {`<r a="x&#9;yhi%d;" b="p q"/>`},
			bad_xml = {`<r a="x yhi%d;" b="p q"/>`},
		},
		{
			dtd = `<!NOTATION png SYSTEM "image/png"><!ENTITY logo SYSTEM "logo.png" NDATA png><!ELEMENT r EMPTY><!ATTLIST r fmt NOTATION (png) "png" img ENTITY #FIXED "logo">`,
			ok_xml = {`<r fmt="png" img="logo"/>`},
			bad_xml = {`<r fmt="gif" img="logo"/>`},
		},
		{
			dtd = `<!ELEMENT title (#PCDATA)><!ELEMENT catalog (title)>`,
			ok_xml = {`<catalog><title>x</title></catalog>`},
		},
	})

	// Syntax / No_Schema / character ref / step-budget / XML 1.0 VC errors.
	expect_dtd_errors(t, []Compile_Err_Case{
		{src = `<!DOCTYPE root [ <!ELEMENT root EMPTY>`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r a CDATA "&foo" b CDATA "ok">`, want = .Syntax},
		{src = `<!DOCTYPE root><root/>`, want = .No_Schema},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#1_0;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#+65;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#0;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#x110000;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#1;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#xFFFE;">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r a1 CDATA #IMPLIED a2 CDATA #IMPLIED a3 CDATA #IMPLIED a4 CDATA #IMPLIED a5 CDATA #IMPLIED>`, opts = {budget = {steps = 3}}, want = .Budget_Exceeded},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r k (a|b|c|d|e|f) #IMPLIED>`, opts = {budget = {steps = 4}}, want = .Budget_Exceeded},
		{src = `<!ENTITY % q '"unterm'><!ELEMENT r EMPTY><!ATTLIST r a CDATA %q;>`, want = .Syntax},
		{src = `<!ENTITY ext SYSTEM "http://e"><!ELEMENT r EMPTY><!ATTLIST r a CDATA "&ext;">`, want = .Syntax},
		{src = `<!ENTITY e "a&b"><!ELEMENT r EMPTY>`, want = .Syntax},
		{src = `<!ENTITY x SYSTEM "x.png" NDATA missing><!ELEMENT r EMPTY>`, want = .Unresolved_Ref},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r f NOTATION (gif) #IMPLIED>`, want = .Unresolved_Ref},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r id ID "bad">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r k (a|b) "c">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r n NMTOKEN "a b">`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r e ENTITY "missing">`, want = .Syntax},
		{src = `<!DOCTYPEr [<!ELEMENT r EMPTY>]>`, want = .Syntax},
		{src = `<!DOCTYPE r SYSTEM"a.dtd" [<!ELEMENT r EMPTY>]>`, want = .Syntax},
		{src = `<!DOCTYPE r PUBLIC"p""s" [<!ELEMENT r EMPTY>]>`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r aCDATA #IMPLIED>`, want = .Syntax},
		{src = `<!NOTATION nSYSTEM "s"><!ELEMENT r EMPTY>`, want = .Syntax},
		{src = `<!NOTATION n SYSTEM "s"><!ENTITY e SYSTEM "x"NDATA n><!ELEMENT r EMPTY>`, want = .Syntax},
		{src = "<!ELEMENT r EMPTY> \x01", want = .Syntax},
		{src = "<!ELEMENT r EMPTY> \xef\xbf\xbe", want = .Syntax},
		{src = "<!ELEMENT r EMPTY> \xff", want = .Syntax},
		{src = `<!ELEMENT r (#PCDATA|a|a)*><!ELEMENT a EMPTY>`, want = .Syntax},
		{src = `<!ELEMENT r EMPTY><!ATTLIST r k (a|a) #IMPLIED>`, want = .Syntax},
		{src = `<![INCLUDE[<!DOCTYPE r [<!ELEMENT r EMPTY>]>]]>`, want = .Syntax},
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
	c := must_compile_dtd(t, dtd)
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
