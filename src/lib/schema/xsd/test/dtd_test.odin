package xsd_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/schema/xsd"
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

	expect_xml(t, c, `<catalog><title>SciFi</title><book><name>Dune</name><isbn>978-0441172719</isbn></book></catalog>`, true, arrays_schema = true)
	expect_xml(t, c, `<catalog><title>SciFi</title><book><name>Dune</name><issn>1234-5678</issn><tag>classic</tag><summary>A <em>great</em> read</summary><br/></book><note><anything>ok</anything></note></catalog>`, true, arrays_schema = true)
	// Missing required `book+`.
	expect_xml(t, c, `<catalog><title>Empty</title></catalog>`, false, arrays_schema = true)
	// Exclusive choice `(isbn | issn)` violated when both appear or neither appears.
	expect_xml(t, c, `<catalog><title>SciFi</title><book><name>Dune</name><isbn>1</isbn><issn>2</issn></book></catalog>`, false, arrays_schema = true)
	expect_xml(t, c, `<catalog><title>SciFi</title><book><name>Dune</name></book></catalog>`, false, arrays_schema = true)
	// `EMPTY` element rejects text or child elements.
	expect_xml(t, c, `<catalog><title>SciFi</title><book><name>Dune</name><isbn>1</isbn><br>bad</br></book></catalog>`, false, arrays_schema = true)
	// Mixed content rejects undeclared child `<u>`.
	expect_xml(t, c, `<catalog><title>SciFi</title><book><name>Dune</name><isbn>1</isbn><summary><u>no</u></summary></book></catalog>`, false, arrays_schema = true)

	// `--xml-arrays=schema` wraps single `<book>` and `<tag>` into arrays while keeping scalar `<title>`/`<name>` unwrapped.
	j := xml_normalized_json(t, c, `<catalog><title>SciFi</title><book><name>Dune</name><isbn>1</isbn><tag>classic</tag></book></catalog>`)
	defer delete(j)
	testing.expect_value(t, j, `{"catalog":{"title":"SciFi","book":[{"name":"Dune","isbn":"1","tag":["classic"]}]}}`)

	// Recursive DTD element (`<!ELEMENT node (label, node*)>`).
	rec_dtd :: `
	<!ELEMENT node (label, node*)>
	<!ELEMENT label (#PCDATA)>
	`
	cr := must_compile_dtd(t, rec_dtd)
	defer destroy(cr)
	expect_xml(t, cr, `<node><label>root</label><node><label>c1</label><node><label>c2</label></node></node></node>`, true, arrays_schema = true)
	expect_json(t, cr, `{"node":{"label":"root","node":[{"label":"a"},{"label":"b","node":[{"label":"c"}]}]}}`, true)
	expect_json(t, cr, `{"node":{"label":"root","node":[{"node":[]}]}}`, false)
}

@(test)
dtd_internal_subset_attlists_and_conditional_sections :: proc(t: ^testing.T) {
	util.deadline(t)
	// Internal DTD subset `<!DOCTYPE memo [ ... ]>` selects `memo` as root automatically even if declared second!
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

	// `.At_Prefix` mode validates required/enum/fixed/tokenized DTD attributes on JSON projections!
	ca := must_compile_dtd(t, internal, {attributes = .At_Prefix})
	defer destroy(ca)
	expect_json(t, ca, `{"memo":{"to":"Ada","body":"Hi","@id":"m1","@priority":"high","@version":"2","@tags":"a b-1"}}`, true)
	expect_json(t, ca, `{"memo":{"to":"Ada","body":"Hi","@priority":"high"}}`, false) // missing @id
	expect_json(t, ca, `{"memo":{"to":"Ada","body":"Hi","@id":"m1","@priority":"urgent"}}`, false) // bad enum
	expect_json(t, ca, `{"memo":{"to":"Ada","body":"Hi","@id":"m1","@version":"3"}}`, false) // violates #FIXED
	expect_json(t, ca, `{"memo":{"to":"Ada","body":"Hi","@id":"1bad"}}`, false) // invalid ID NCName

	// Parameter entities + conditional sections (`INCLUDE` & `IGNORE`, including PE-driven keyword & nested IGNORE).
	cond_dtd :: `
	<!ENTITY % inc "INCLUDE">
	<!ENTITY % ign "IGNORE">
	<!ENTITY % common "title, author">
	<!ELEMENT doc (%common;, extra?)>
	<!ELEMENT title (#PCDATA)>
	<!ELEMENT author (#PCDATA)>
	<![ %inc; [
		<!ELEMENT extra (#PCDATA)>
	]]>
	<![ %ign; [
		<!ELEMENT broken (not valid at all <![ nested ]]>
		<!ELEMENT extra EMPTY>
	]]>
	`
	cc := must_compile_dtd(t, cond_dtd)
	defer destroy(cc)
	expect_xml(t, cc, `<doc><title>T</title><author>A</author><extra>more</extra></doc>`, true)
	expect_xml(t, cc, `<doc><title>T</title><author>A</author></doc>`, true)
}

@(test)
dtd_parameter_entity_security_cycles_and_errors :: proc(t: ^testing.T) {
	util.deadline(t)

	// Billion-laughs exponential parameter entity bomb stopped cleanly by `budget.expansion`!
	bomb :: `
	<!ENTITY % a "aaaaaaaaaa">
	<!ENTITY % b "%a;%a;%a;%a;%a;%a;%a;%a;%a;%a;">
	<!ENTITY % c "%b;%b;%b;%b;%b;%b;%b;%b;%b;%b;">
	<!ENTITY % d "%c;%c;%c;%c;%c;%c;%c;%c;%c;%c;">
	<!ELEMENT r (#PCDATA)>
	`
	{
		e := dtd_compile_error(t, bomb, {budget = {expansion = 512}})
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Budget_Exceeded)
	}
	// Direct circular parameter entity reference -> `.Cycle`.
	{
		e := dtd_compile_error(t, `<!ENTITY % a "%b;"><!ENTITY % b "%a;"><!ELEMENT r (%a;)>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Unresolved_Ref) // `%b;` is undefined at `%a;` decl time
	}
	{
		// Deferred PE cycle via `&#37;` character reference per XML 1.0 §4.4.5.
		e := dtd_compile_error(t, `<!ENTITY % a "&#37;b;"><!ENTITY % b "&#37;a;"><!ELEMENT r (%a;)>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Cycle)
	}
	// External parameter entity refused cleanly with `.Unsupported`.
	{
		e := dtd_compile_error(t, `<!ENTITY % ext SYSTEM "http://evil.example/a.dtd"><!ELEMENT r EMPTY>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Unsupported)
	}
	// Mixed `,` and `|` in the same group -> `.Syntax`.
	{
		e := dtd_compile_error(t, `<!ELEMENT r (a, b | c)><!ELEMENT a EMPTY><!ELEMENT b EMPTY><!ELEMENT c EMPTY>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Syntax)
	}
	// Undeclared child element in content model -> `.Unresolved_Ref`.
	{
		e := dtd_compile_error(t, `<!ELEMENT r (missing)>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Unresolved_Ref)
		testing.expect_value(t, e.name, "missing")
	}
	// `--` inside comment -> `.Syntax`.
	{
		e := dtd_compile_error(t, `<!-- bad -- comment --><!ELEMENT r EMPTY>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Syntax)
	}
}

@(test)
dtd_empty_any_choices_and_syntax_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// Optional-only DTD models accept empty XML elements `<doc/>` and `<doc></doc>`.
	cd1 := must_compile_dtd(t, `<!ELEMENT doc (item*)><!ELEMENT item (#PCDATA)>`)
	defer destroy(cd1)
	expect_xml(t, cd1, `<doc/>`, true, arrays_schema = true)
	expect_xml(t, cd1, `<doc></doc>`, true, arrays_schema = true)
	expect_xml(t, cd1, `<doc><item/></doc>`, true, arrays_schema = true)

	cd2 := must_compile_dtd(t, `<!ELEMENT doc (a, b)*><!ELEMENT a (#PCDATA)><!ELEMENT b (#PCDATA)>`)
	defer destroy(cd2)
	expect_xml(t, cd2, `<doc/>`, true, arrays_schema = true)

	// Nested choice `((a | b) | c)` and repeatable choice `(title, (para | list)+)`.
	cd_nest := must_compile_dtd(t, `<!ELEMENT r ((a | b) | c)><!ELEMENT a (#PCDATA)><!ELEMENT b (#PCDATA)><!ELEMENT c (#PCDATA)>`)
	defer destroy(cd_nest)
	expect_json(t, cd_nest, `{"r":{"a":"1"}}`, true)
	expect_json(t, cd_nest, `{"r":{"b":"2"}}`, true)
	expect_json(t, cd_nest, `{"r":{"c":"3"}}`, true)
	expect_json(t, cd_nest, `{"r":{"a":"1","b":"2"}}`, false)
	expect_json(t, cd_nest, `{"r":{}}`, false)

	cd_rep := must_compile_dtd(t, `<!ELEMENT sec (title, (para | list)+)><!ELEMENT title (#PCDATA)><!ELEMENT para (#PCDATA)><!ELEMENT list (#PCDATA)>`)
	defer destroy(cd_rep)
	expect_xml(t, cd_rep, `<sec><title>T</title><para>Hi</para></sec>`, true)
	expect_xml(t, cd_rep, `<sec><title>T</title><para>Hi</para><list>One</list></sec>`, true)
	expect_xml(t, cd_rep, `<sec><title>T</title></sec>`, false)

	// `]]]>` closes IGNORE conditional section cleanly without eating following declarations.
	c_ign := must_compile_dtd(t, `
	<![IGNORE[ stuff ]]]>
	<!ELEMENT doc (item)>
	<!ELEMENT item (#PCDATA)>`)
	defer destroy(c_ign)
	expect_xml(t, c_ign, `<doc><item>ok</item></doc>`, true)

	// Unterminated `<!DOCTYPE root [`, malformed `&foo` in literal, and bare `<!DOCTYPE root><root/>`.
	{
		e := dtd_compile_error(t, `<!DOCTYPE root [ <!ELEMENT root EMPTY>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Syntax)
	}
	{
		e := dtd_compile_error(t, `<!ELEMENT r EMPTY><!ATTLIST r a CDATA "&foo" b CDATA "ok">`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Syntax)
	}
	{
		e := dtd_compile_error(t, `<!DOCTYPE root><root/>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.No_Schema)
	}

	// `EMPTY` + `#REQUIRED` attr rejects `null` under `.At_Prefix`; bare `EMPTY` accepts `{}` & `null`;
	// `ANY` + `#REQUIRED` attr enforces `@id` while allowing arbitrary children.
	c_emp := must_compile_dtd(t, `
	<!ELEMENT doc (br, img, box)>
	<!ELEMENT br EMPTY>
	<!ELEMENT img EMPTY>
	<!ATTLIST img src CDATA #REQUIRED>
	<!ELEMENT box ANY>
	<!ATTLIST box id ID #REQUIRED>`, {attributes = .At_Prefix})
	defer destroy(c_emp)
	expect_json(t, c_emp, `{"doc":{"br":null,"img":{"@src":"a.png"},"box":{"@id":"b1","extra":123}}}`, true)
	expect_json(t, c_emp, `{"doc":{"br":{},"img":{"@src":"a.png"},"box":{"@id":"b1"}}}`, true)
	expect_json(t, c_emp, `{"doc":{"br":null,"img":null,"box":{"@id":"b1"}}}`, false)
	expect_json(t, c_emp, `{"doc":{"br":null,"img":{"@src":"a.png"},"box":{"extra":1}}}`, false)

	// Wide ATTLIST (>8 attrs) promotes to hash-set dedup while preserving XML 1.0 §3.3 first-declaration-wins.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<!ELEMENT wide EMPTY>\n<!ATTLIST wide\n")
	for i in 0 ..< 16 {
		fmt.sbprintf(&sb, "  a%d CDATA #IMPLIED\n", i)
	}
	strings.write_string(&sb, "  a0 CDATA #REQUIRED\n  a12 CDATA #REQUIRED\n>\n")
	cw := must_compile_dtd(t, strings.to_string(sb), {attributes = .At_Prefix})
	defer destroy(cw)
	testing.expect_value(t, len(cw.meta.attributes), 16)
	expect_json(t, cw, `{"wide":{}}`, true) // first #IMPLIED decl won over later #REQUIRED duplicates

	// Strict DTD character reference parsing (rejects `_`, `+`, `&#0;`, out-of-range; accepts valid decimal/hex).
	c_cr := must_compile_dtd(t, `<!ELEMENT r EMPTY><!ATTLIST r v CDATA #FIXED "&#65;&#x42;">`)
	defer destroy(c_cr)
	expect_xml(t, c_cr, `<r v="AB"/>`, true)
	expect_xml(t, c_cr, `<r v="CD"/>`, false)
	for bad_cr in ([?]string{
		`<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#1_0;">`,
		`<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#+65;">`,
		`<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#0;">`,
		`<!ELEMENT r EMPTY><!ATTLIST r v CDATA "&#x110000;">`,
	}) {
		e := dtd_compile_error(t, bad_cr)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Syntax)
		xsd.error_destroy(&e)
	}

	// `budget.steps` is enforced inside single large `<!ATTLIST>` and pipe-list declarations.
	{
		e := dtd_compile_error(t, `<!ELEMENT r EMPTY><!ATTLIST r a1 CDATA #IMPLIED a2 CDATA #IMPLIED a3 CDATA #IMPLIED a4 CDATA #IMPLIED a5 CDATA #IMPLIED>`, {budget = {steps = 3}})
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Budget_Exceeded)
	}
	{
		e := dtd_compile_error(t, `<!ELEMENT r EMPTY><!ATTLIST r k (a|b|c|d|e|f) #IMPLIED>`, {budget = {steps = 4}})
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Budget_Exceeded)
	}
}
