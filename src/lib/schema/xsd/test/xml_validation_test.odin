package xsd_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/xml"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"
import "stury:testkit/util"

@(test)
xsd_xml_zero_flag_scalars_attributes_and_repeated_elements :: proc(t: ^testing.T) {
	util.deadline(t)

	src := wrap_xsd(`
		<xs:simpleType name="Currency"><xs:restriction base="xs:string"><xs:enumeration value="USD"/><xs:enumeration value="EUR"/></xs:restriction></xs:simpleType>
		<xs:simpleType name="TagKind"><xs:union memberTypes="xs:integer Currency"/></xs:simpleType>
		<xs:attributeGroup name="ItemAttrs"><xs:attribute name="sku" use="required"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="[A-Z][0-9]+"/></xs:restriction></xs:simpleType></xs:attribute></xs:attributeGroup>
		<xs:element name="invoice"><xs:complexType><xs:sequence>
			<xs:element name="count" type="xs:integer"/>
			<xs:element name="price"><xs:complexType><xs:simpleContent><xs:extension base="xs:decimal"><xs:attribute name="currency" type="Currency" use="required"/></xs:extension></xs:simpleContent></xs:complexType></xs:element>
			<xs:element name="active" type="xs:boolean"/>
			<xs:element name="zip"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="[0-9]{5}"/></xs:restriction></xs:simpleType></xs:element>
			<xs:element name="flag" type="xs:string"/>
			<xs:element name="item" minOccurs="1" maxOccurs="unbounded"><xs:complexType><xs:simpleContent><xs:extension base="xs:string"><xs:attributeGroup ref="ItemAttrs"/></xs:extension></xs:simpleContent></xs:complexType></xs:element>
			<xs:element name="badge" minOccurs="0"><xs:complexType><xs:attribute name="code" type="xs:string" use="required"/></xs:complexType></xs:element>
			<xs:element name="meta" minOccurs="0"><xs:complexType><xs:anyAttribute processContents="lax"/></xs:complexType></xs:element>
			<xs:element name="note" nillable="true" minOccurs="0"><xs:complexType><xs:simpleContent><xs:extension base="xs:string"><xs:attribute name="lang" type="xs:string" use="required"/></xs:extension></xs:simpleContent></xs:complexType></xs:element>
			<xs:element name="tag" minOccurs="0"><xs:complexType><xs:attribute name="kind" type="TagKind" use="required"/></xs:complexType></xs:element>
			<xs:element name="link" type="xs:anyURI" minOccurs="0"/>
		</xs:sequence>
		<xs:attribute name="id" use="required"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="INV-[0-9]+"/></xs:restriction></xs:simpleType></xs:attribute>
		<xs:attribute name="version" type="xs:string" fixed="1.0"/>
		<xs:attribute name="legacy" type="xs:string" use="prohibited"/>
		</xs:complexType></xs:element>`)
	defer delete(src)
	c := must_compile_xsd(t, src)
	defer destroy(c)

	expect_xml_batch(t, c, {
		`<invoice id="INV-1" version="1.0"><count>+5</count><price currency="USD">19.99</price><active>true</active><zip>01234</zip><flag>true</flag><item sku="A1">Widget</item><badge code="OK"/><meta foo="bar" baz="123"/><note xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:nil="true" lang="en"/><tag kind="USD"/><link>https://example.com/inv/1</link></invoice>`,
		`<invoice id="INV-42"><count>  -12  </count><price currency="EUR">.5</price><active>1</active><zip>90210</zip><flag/><item sku="A1">One</item><item sku="B22">Two</item><tag kind="7"/></invoice>`,
		`<invoice id="INV-9"><count>0</count><price currency="USD">5.</price><active>0</active><zip>12345</zip><flag>null</flag><item sku="Z9">x</item></invoice>`,
	}, {
		// Scalar failures.
		`<invoice id="INV-1"><count>12.5</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count>abc</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="USD">not-a-num</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>TRUE</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>yes</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>1234</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item><link>http://bad uri with spaces</link></invoice>`,
		// Attribute failures.
		`<invoice><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="BAD"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1" version="2.0"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1" legacy="x"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1" extra="1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count extra="1">1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count>1</count><price>10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="JPY">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">One</item><item sku="bad">Two</item></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">One</item><badge/></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">One</item><note xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:nil="true"/></invoice>`,
		`<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">One</item><tag kind="JPY"/></invoice>`,
	})

	// Verify attribute error path reports `@currency` in sink.
	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	rs := xml.check(transmute([]u8)string(`<invoice id="INV-1"><count>1</count><price currency="JPY">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`), &c.plan, sink = &sink)
	defer check.result_destroy(&rs)
	testing.expect(t, !rs.valid)
	found_attr_path := false
	for e in sink.entries {
		if strings.contains(e.instance_location, "@currency") { found_attr_path = true }
	}
	testing.expectf(t, found_attr_path, "expected @currency in sink entries, got %v", sink.entries)
}

@(test)
dtd_xml_native_attributes_empty_any_and_pcdata :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_dtd_cases(t, []Dtd_Case{{
		dtd = `<!ELEMENT doc (img, title, note*, raw?)>
			<!ATTLIST doc version CDATA #FIXED "2" id ID #REQUIRED>
			<!ELEMENT img EMPTY><!ATTLIST img src CDATA #REQUIRED alt CDATA #IMPLIED>
			<!ELEMENT title (#PCDATA)><!ATTLIST title lang (en|de|no) "en">
			<!ELEMENT note (#PCDATA)><!ATTLIST note tag NMTOKEN #REQUIRED>
			<!ELEMENT raw ANY><!ATTLIST raw mode (strict|loose) #IMPLIED>`,
		ok_xml = {
			`<doc id="d1" version="2"><img src="a.png"/><title lang="no">Hei</title><note tag="v1">first</note><note tag="v2">second</note><raw mode="strict"><anything/></raw></doc>`,
			`<doc id="d2" xmlns:x="urn:x"><img src="a.png" alt="logo"/><title>Hello</title></doc>`,
		},
		bad_xml = {
			`<doc><img src="a.png"/><title>Hello</title></doc>`,
			`<doc id="d1"><img/><title>Hello</title></doc>`,
			`<doc id="d1"><img src="a.png"/><title>Hello</title><note tag="v1">ok</note><note>missing</note></doc>`,
			`<doc id="d1" version="3"><img src="a.png"/><title>Hello</title></doc>`,
			`<doc id="d1"><img src="a.png"/><title lang="fr">Bonjour</title></doc>`,
			`<doc id="d1"><img src="a.png"/><title>Hello</title><note tag="bad space">x</note></doc>`,
			`<doc id="d1"><img src="a.png" bogus="1"/><title>Hello</title></doc>`,
			`<doc id="d1"><img src="a.png"/><title>Hello</title><raw mode="invalid"/></doc>`,
			`<doc id="d1"><img src="a.png"/><title>Hello</title><raw extra="1"/></doc>`,
		},
	}})
}

@(test)
xsd_target_namespace_prefixed_and_mismatched_xml :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_xsd_cases(t, []Xsd_Case{{
		root = "order",
		schema_attrs = `targetNamespace="urn:example:order" elementFormDefault="qualified"`,
		body = `<xs:sequence><xs:element name="id" type="xs:positiveInteger"/><xs:element name="item" type="xs:string" minOccurs="1" maxOccurs="unbounded"/></xs:sequence><xs:attribute name="code" type="xs:string" use="required"/>`,
		ok_xml = {
			`<order xmlns="urn:example:order" code="A"><id>7</id><item>x</item></order>`,
			`<ns:order xmlns:ns="urn:example:order" code="A"><ns:id>7</ns:id><ns:item>a</ns:item><ns:item>b</ns:item></ns:order>`,
			`<a:order xmlns:a="urn:example:order" code="A"><b:id xmlns:b="urn:example:order">7</b:id><a:item>only</a:item></a:order>`,
		},
		bad_xml = {
			`<order xmlns="urn:wrong" code="A"><id>7</id><item>x</item></order>`,
			`<ns:order xmlns:ns="urn:wrong" code="A"><ns:id>7</ns:id><ns:item>x</ns:item></ns:order>`,
			`<order code="A"><id>7</id><item>x</item></order>`,
			`<ns:order xmlns:ns="urn:example:order" xmlns:bad="urn:wrong" code="A"><bad:id>7</bad:id><ns:item>x</ns:item></ns:order>`,
			`<ns:order xmlns:ns="urn:example:order"><ns:id>7</ns:id><ns:item>x</ns:item></ns:order>`,
		},
	}})
}

@(test)
xsd_and_dtd_attribute_compat_compare_and_witness :: proc(t: ^testing.T) {
	util.deadline(t)

	Compat_Case :: struct {
		is_dtd:       bool,
		v1, v2:       string,
		old_in_new:   schema.Verdict,
		new_in_old:   schema.Verdict,
		need_witness: bool,
	}
	for tc in ([?]Compat_Case{
		// 1. Adding a required attribute breaks backward compat (with witness).
		{
			v1 = `<xs:element name="order"><xs:complexType><xs:sequence><xs:element name="id" type="xs:integer"/></xs:sequence><xs:attribute name="currency" type="xs:string"/></xs:complexType></xs:element>`,
			v2 = `<xs:element name="order"><xs:complexType><xs:sequence><xs:element name="id" type="xs:integer"/></xs:sequence><xs:attribute name="currency" type="xs:string" use="required"/></xs:complexType></xs:element>`,
			old_in_new = .No, new_in_old = .Yes, need_witness = true,
		},
		// 2. Adding an optional attribute is backward compatible.
		{
			v1 = `<xs:element name="order"><xs:complexType><xs:sequence><xs:element name="id" type="xs:integer"/></xs:sequence></xs:complexType></xs:element>`,
			v2 = `<xs:element name="order"><xs:complexType><xs:sequence><xs:element name="id" type="xs:integer"/></xs:sequence><xs:attribute name="note" type="xs:string"/></xs:complexType></xs:element>`,
			old_in_new = .Yes, new_in_old = .No,
		},
		// 3. Narrowing attribute enum on a scalar (`xs:simpleContent`) breaks backward compat!
		{
			v1 = `<xs:element name="price"><xs:complexType><xs:simpleContent><xs:extension base="xs:decimal"><xs:attribute name="currency" use="required"><xs:simpleType><xs:restriction base="xs:string"><xs:enumeration value="USD"/><xs:enumeration value="EUR"/></xs:restriction></xs:simpleType></xs:attribute></xs:extension></xs:simpleContent></xs:complexType></xs:element>`,
			v2 = `<xs:element name="price"><xs:complexType><xs:simpleContent><xs:extension base="xs:decimal"><xs:attribute name="currency" use="required"><xs:simpleType><xs:restriction base="xs:string"><xs:enumeration value="USD"/></xs:restriction></xs:simpleType></xs:attribute></xs:extension></xs:simpleContent></xs:complexType></xs:element>`,
			old_in_new = .No, new_in_old = .Yes, need_witness = true,
		},
		// 4. Removing `xs:anyAttribute` breaks backward compat.
		{
			v1 = `<xs:element name="box"><xs:complexType><xs:anyAttribute processContents="lax"/></xs:complexType></xs:element>`,
			v2 = `<xs:element name="box"><xs:complexType><xs:attribute name="a" type="xs:string"/></xs:complexType></xs:element>`,
			old_in_new = .No, new_in_old = .Yes,
		},
		// 5. DTD `#IMPLIED` -> `#REQUIRED` attribute change breaks backward compat.
		{
			is_dtd = true,
			v1 = "<!ELEMENT item (#PCDATA)>\n<!ATTLIST item kind (a|b) #IMPLIED>\n",
			v2 = "<!ELEMENT item (#PCDATA)>\n<!ATTLIST item kind (a|b) #REQUIRED>\n",
			old_in_new = .No, new_in_old = .Yes,
		},
	}) {
		c1, c2: ^Compiled
		if tc.is_dtd {
			c1 = must_compile_dtd(t, tc.v1)
			c2 = must_compile_dtd(t, tc.v2)
		} else {
			s1, s2 := wrap_xsd(tc.v1), wrap_xsd(tc.v2)
			defer { delete(s1); delete(s2) }
			c1 = must_compile_xsd(t, s1)
			c2 = must_compile_xsd(t, s2)
		}
		defer { destroy(c1); destroy(c2) }
		cmp, err := schema.compare(&c1.description, &c2.description)
		testing.expect_value(t, err, nil)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, cmp.old_in_new.verdict, tc.old_in_new)
		testing.expect_value(t, cmp.new_in_old.verdict, tc.new_in_old)
		if tc.need_witness {
			testing.expect(t, len(cmp.old_in_new.witness.nodes) > 0, "expected attribute counterexample witness")
		}
	}
}

@(test)
xsd_regex_dot_newlines_and_repeat_cap :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_pattern(t, `a.b`,
		{`{"v":"axb"}`, "{\"v\":\"a\u2028b\"}", "{\"v\":\"a\u2029b\"}"},
		{`{"v":"a\nb"}`, `{"v":"a\rb"}`},
	)
	expect_pattern_error(t, `a{100000}`, .Bad_Facet)
	expect_pattern_error(t, `a{1,100000}`, .Bad_Facet)
	expect_pattern_error(t, `a{0,999999}`, .Bad_Facet)
}

@(test)
xsd_xml_typed_attributes_all_datatypes_and_facets :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Minimal required `xs:integer` attribute on an empty element + `@id` sink location.
	{
		s := wrap_xsd_root(`<xs:attribute name="id" type="xs:integer" use="required"/>`, root = "note")
		defer delete(s)
		c := must_compile_xsd(t, s)
		defer destroy(c)

		expect_xml_batch(t, c,
			{`<note id="1"/>`, `<note id="+5"/>`, `<note id="-7"/>`, `<note id=" 42 "/>`},
			{`<note id="abc"/>`, `<note id="1.5"/>`, `<note/>`},
		)

		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		rs := xml.check(transmute([]u8)string(`<note id="abc"/>`), &c.plan, sink = &sink)
		defer check.result_destroy(&rs)
		testing.expect(t, !rs.valid)
		found := false
		for e in sink.entries {
			if strings.contains(e.instance_location, "@id") { found = true }
		}
		testing.expectf(t, found, "expected @id error location, got %v", sink.entries)
	}

	// 2. Full matrix of XSD attribute types and facets.
	expect_xsd_cases(t, []Xsd_Case{{
		root = "rec",
		body = `<xs:attribute name="i32" type="xs:int"/><xs:attribute name="dec" type="xs:decimal"/><xs:attribute name="dbl" type="xs:double"/>
			<xs:attribute name="flt" type="xs:float"/><xs:attribute name="ok" type="xs:boolean"/><xs:attribute name="d" type="xs:date"/>
			<xs:attribute name="dt" type="xs:dateTime"/><xs:attribute name="s" type="xs:string"/>
			<xs:attribute name="score"><xs:simpleType><xs:restriction base="xs:integer"><xs:minInclusive value="1"/><xs:maxInclusive value="100"/></xs:restriction></xs:simpleType></xs:attribute>
			<xs:attribute name="tier"><xs:simpleType><xs:restriction base="xs:integer"><xs:enumeration value="10"/><xs:enumeration value="20"/><xs:enumeration value="30"/></xs:restriction></xs:simpleType></xs:attribute>
			<xs:attribute name="code"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="[A-Z]{2}-[0-9]+"/></xs:restriction></xs:simpleType></xs:attribute>
			<xs:attribute name="ver" type="xs:integer" fixed="42"/><xs:attribute name="enabled" type="xs:boolean" fixed="true"/>`,
		ok_xml = {
			`<rec i32="-2147483648" dec="19.99" dbl="-1.5e-3" flt="2e4" ok="true" d="2026-12-04" dt="2026-12-04T10:20:30Z" s="" score="1" tier="10" code="AB-12" ver="42" enabled="true"/>`,
			`<rec i32="2147483647" dec=".5" dbl="5." flt="+0.25" ok="1" d="2026-12-04Z" dt="2026-12-04T10:20:30+02:00" s="123" score="100" tier="+20" code="ZZ-0" ver="+42" enabled="1"/>`,
			`<rec ok="0" dec="5."/>`,
			`<rec ok="false"/>`,
			`<rec d="2024-02-29" dt="2024-02-29T10:20:30Z"/>`,
			`<rec d="2000-02-29Z" dt="2000-02-29T10:20:30+02:00"/>`,
		},
		bad_xml = {
			`<rec i32="2147483648"/>`, `<rec i32="nope"/>`, `<rec dec="not-a-dec"/>`, `<rec dbl="xyz"/>`, `<rec flt="xyz"/>`,
			`<rec ok="yes"/>`, `<rec ok="2"/>`, `<rec ok="TRUE"/>`, `<rec d="2026-13-45"/>`, `<rec d="2025-02-29"/>`,
			`<rec d="1900-02-29"/>`, `<rec d="2026-04-31"/>`, `<rec dt="2025-02-29T10:20:30Z"/>`, `<rec d="not-a-date"/>`,
			`<rec dt="2026-12-04"/>`, `<rec score="0"/>`, `<rec score="999"/>`, `<rec score="abc"/>`, `<rec tier="15"/>`,
			`<rec code="ab-12"/>`, `<rec ver="43"/>`, `<rec enabled="false"/>`, `<rec enabled="0"/>`,
		},
	}})
}

@(test)
xsd_fail_closed_on_unsupported_constructs :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_xsd_errors(t, []Compile_Err_Case{
		{body = `<xs:element name="r"><xs:complexType><xs:sequence><xs:element name="a" type="xs:integer"/></xs:sequence><xs:assert test="false()"/></xs:complexType></xs:element>`, want = .Unsupported},
		{body = `<xs:complexType name="B"><xs:sequence><xs:element name="a" type="xs:string"/></xs:sequence></xs:complexType><xs:element name="r"><xs:complexType><xs:complexContent><xs:extension base="B"><xs:assert test="true()"/></xs:extension></xs:complexContent></xs:complexType></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="r"><xs:simpleType><xs:restriction base="xs:integer"><xs:assertion test="$value > 0"/></xs:restriction></xs:simpleType></xs:element>`, want = .Unsupported},
		{body = `<xs:complexType name="B"><xs:simpleContent><xs:extension base="xs:integer"/></xs:simpleContent></xs:complexType><xs:element name="r"><xs:complexType><xs:simpleContent><xs:restriction base="B"><xs:assertion test="$value > 0"/></xs:restriction></xs:simpleContent></xs:complexType></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="r" type="xs:string"><xs:unique name="u"><xs:selector xpath="."/><xs:field xpath="@id"/></xs:unique></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="r" type="xs:string"><xs:key name="k"><xs:selector xpath="."/><xs:field xpath="@id"/></xs:key></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="r" type="xs:string"><xs:keyref name="kr" refer="k"><xs:selector xpath="."/><xs:field xpath="@id"/></xs:keyref></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="r" type="xs:string"><xs:alternative test="@v = 1" type="xs:integer"/></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="base" type="xs:string"/><xs:element name="sub" type="xs:string" substitutionGroup="base"/>`, want = .Unsupported},
		{body = `<xs:element name="r"><xs:complexType><xs:openContent mode="interleave"><xs:any/></xs:openContent><xs:sequence><xs:element name="a" type="xs:string"/></xs:sequence></xs:complexType></xs:element>`, want = .Unsupported},
		{body = `<xs:defaultOpenContent mode="interleave"><xs:any/></xs:defaultOpenContent><xs:element name="r" type="xs:string"/>`, want = .Unsupported},
		{body = `<xs:element name="r"><xs:simpleType><xs:restriction base="xs:dateTime"><xs:explicitTimezone value="required"/></xs:restriction></xs:simpleType></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="r"><xs:complexType><xs:simpleContent><xs:restriction base="xs:dateTime"><xs:explicitTimezone value="required"/></xs:restriction></xs:simpleContent></xs:complexType></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="r"><xs:complexType><xs:sequence maxOccurs="40"><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:sequence></xs:complexType></xs:element>`, want = .Unsupported},
	})
}

@(test)
xsd_sequence_and_all_child_order_enforcement :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Basic `<xs:sequence>` + cloned description check.
	{
		s := wrap_xsd_root(`<xs:sequence><xs:element name="a" type="xs:string" maxOccurs="unbounded"/><xs:element name="b" type="xs:string"/></xs:sequence>`, root = "root")
		defer delete(s)
		c := must_compile_xsd(t, s)
		defer destroy(c)
		expect_xml_batch(t, c, {`<root><a/><b/></root>`, `<root><a/><a/><b/></root>`}, {`<root><b/><a/></root>`, `<root><a/><b/><a/></root>`})

		cloned, cerr := rules.clone_description(&c.description)
		testing.expect_value(t, cerr, nil)
		defer rules.description_destroy(&cloned)
		cplan, perr := check.compile(&cloned)
		testing.expect_value(t, perr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&cplan)
		ok_r := xml.check(transmute([]u8)string(`<root><a/><b/></root>`), &cplan); testing.expect(t, ok_r.valid); check.result_destroy(&ok_r)
		bad_r := xml.check(transmute([]u8)string(`<root><b/><a/></root>`), &cplan); testing.expect(t, !bad_r.valid); check.result_destroy(&bad_r)
	}

	// 2-5, 7, 9: Repeatable sequence, nested choice in sequence, mixed sequence, `<xs:all>`, prefixed targetNamespace, `xs:any maxOccurs="1"`.
	expect_xsd_cases(t, []Xsd_Case{
		{
			root = "root",
			body = `<xs:sequence maxOccurs="unbounded"><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:sequence>`,
			ok_xml = {`<root><a/><b/></root>`, `<root><a/><b/><a/><b/></root>`},
			bad_xml = {`<root><b/><a/></root>`, `<root><a/><a/><b/><b/></root>`, `<root><a/><b/><a/></root>`},
		},
		{
			root = "root",
			body = `<xs:sequence><xs:element name="a" type="xs:string"/><xs:choice maxOccurs="unbounded"><xs:element name="b" type="xs:string"/><xs:element name="c" type="xs:string"/></xs:choice><xs:element name="d" type="xs:string" minOccurs="0"/></xs:sequence>`,
			ok_xml = {`<root><a/><b/></root>`, `<root><a/><c/><b/><d/></root>`},
			bad_xml = {`<root><b/><a/></root>`, `<root><a/><d/><b/></root>`, `<root><a/><b/><d/><c/></root>`},
		},
		{
			root = "root", ct_attrs = `mixed="true"`,
			body = `<xs:sequence><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:sequence>`,
			ok_xml = {`<root>hi<a>1</a>mid<b>2</b>end</root>`},
			bad_xml = {`<root>hi<b>2</b>mid<a>1</a>end</root>`},
		},
		{
			root = "root",
			body = `<xs:all><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:all>`,
			ok_xml = {`<root><a/><b/></root>`, `<root><b/><a/></root>`},
		},
		{
			root = "r", schema_attrs = `targetNamespace="urn:ex" elementFormDefault="qualified"`,
			body = `<xs:sequence><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:sequence>`,
			ok_xml = {`<ns:r xmlns:ns="urn:ex"><ns:a/><ns:b/></ns:r>`},
			bad_xml = {`<ns:r xmlns:ns="urn:ex"><ns:b/><ns:a/></ns:r>`},
		},
		{
			root = "root",
			body = `<xs:sequence><xs:element name="a" type="xs:string"/><xs:any minOccurs="0" maxOccurs="1" processContents="lax"/></xs:sequence>`,
			ok_xml = {`<root><a/><x/></root>`},
			bad_xml = {`<root><a/><x/><x/></root>`},
			arrays_schema = true,
		},
		// B7: bounded skip wildcard enforces maxOccurs="1".
		{
			root = "root",
			body = `<xs:sequence><xs:any maxOccurs="1" processContents="skip"/></xs:sequence>`,
			ok_xml = {`<root><x>1</x></root>`},
			bad_xml = {`<root/>`, `<root><x>1</x><y>2</y></root>`},
		},
	})

	// 6. Wide flat `<xs:sequence>` (>64 elements -> O(N) linear sequence automaton) enforces order.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="w"><xs:complexType><xs:sequence>`)
		for i in 0 ..< 80 {
			if i == 0 || i == 79 {
				fmt.sbprintf(&sb, `<xs:element name="f%d" type="xs:string"/>`, i)
			} else {
				fmt.sbprintf(&sb, `<xs:element name="f%d" type="xs:string" minOccurs="0"/>`, i)
			}
		}
		strings.write_string(&sb, `</xs:sequence></xs:complexType></xs:element></xs:schema>`)
		c := must_compile_xsd(t, strings.to_string(sb))
		defer destroy(c)
		expect_xml_batch(t, c, {`<w><f0/><f10/><f50/><f79/></w>`}, {`<w><f0/><f50/><f10/><f79/></w>`, `<w><f79/><f0/></w>`})
	}

	// 8. `schema.compare` does not falsely claim `.Yes` when sequence order changes or tightens.
	{
		a := wrap_xsd_root(`<xs:sequence><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:sequence>`)
		b := wrap_xsd_root(`<xs:sequence><xs:element name="b" type="xs:string"/><xs:element name="a" type="xs:string"/></xs:sequence>`)
		all := wrap_xsd_root(`<xs:all><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:all>`)
		defer { delete(a); delete(b); delete(all) }
		s_ab, s_ba, s_all := must_compile_xsd(t, a), must_compile_xsd(t, b), must_compile_xsd(t, all)
		defer { destroy(s_ab); destroy(s_ba); destroy(s_all) }

		c1, e1 := schema.compare(&s_ab.description, &s_ba.description)
		testing.expect_value(t, e1, nil)
		defer schema.comparison_destroy(&c1)
		testing.expect(t, c1.old_in_new.verdict != .Yes && c1.new_in_old.verdict != .Yes)

		c2, e2 := schema.compare(&s_ab.description, &s_all.description)
		testing.expect_value(t, e2, nil)
		defer schema.comparison_destroy(&c2)
		testing.expect_value(t, c2.old_in_new.verdict, schema.Verdict.Yes)
		testing.expect(t, c2.new_in_old.verdict != .Yes)
	}
}

@(test)
dtd_ordered_content_models_and_mixed_unordered :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_dtd_cases(t, []Dtd_Case{
		{
			dtd = `<!ELEMENT note (to, from, body)><!ELEMENT to (#PCDATA)><!ELEMENT from (#PCDATA)><!ELEMENT body (#PCDATA)>`,
			ok_xml = {`<note><to>Alice</to><from>Bob</from><body>Hi</body></note>`},
			bad_xml = {`<note><body>Hi</body><to>Alice</to><from>Bob</from></note>`, `<note><from>Bob</from><to>Alice</to><body>Hi</body></note>`},
		},
		{
			dtd = `<!ELEMENT doc (a, (b | c)+, d?)><!ELEMENT a (#PCDATA)><!ELEMENT b (#PCDATA)><!ELEMENT c (#PCDATA)><!ELEMENT d (#PCDATA)>`,
			ok_xml = {`<doc><a/><b/></doc>`, `<doc><a/><c/><b/><c/><d/></doc>`},
			bad_xml = {`<doc><b/><a/></doc>`, `<doc><a/><d/><b/></doc>`, `<doc><a/><b/><d/><c/></doc>`, `<doc><a/></doc>`},
		},
		{
			dtd = `<!ELEMENT pair (a, b)+><!ELEMENT a (#PCDATA)><!ELEMENT b (#PCDATA)>`,
			ok_xml = {`<pair><a/><b/></pair>`, `<pair><a/><b/><a/><b/></pair>`},
			bad_xml = {`<pair><a/><a/><b/><b/></pair>`, `<pair><a/><b/><a/></pair>`},
		},
		{
			dtd = `<!ELEMENT para (#PCDATA | em | strong)*><!ELEMENT em (#PCDATA)><!ELEMENT strong (#PCDATA)>`,
			ok_xml = {`<para>hi<em>a</em><strong>b</strong><em>c</em></para>`, `<para><strong>b</strong><em>a</em></para>`},
		},
	})
}

@(test)
xsd_xsi_type_polymorphism :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Complex/simple polymorphic substitution, multi-level inheritance, arrays, namespaces, attribute order, and clone_description.
	{
		src := wrap_xsd(`
			<xs:complexType name="Shape" abstract="true">
				<xs:attribute name="color" type="xs:string" use="required"/>
			</xs:complexType>
			<xs:complexType name="Circle">
				<xs:complexContent>
					<xs:extension base="tns:Shape">
						<xs:sequence><xs:element name="radius" type="xs:positiveInteger"/></xs:sequence>
					</xs:extension>
				</xs:complexContent>
			</xs:complexType>
			<xs:complexType name="Square">
				<xs:complexContent>
					<xs:extension base="tns:Shape">
						<xs:sequence><xs:element name="side" type="xs:positiveInteger"/></xs:sequence>
					</xs:extension>
				</xs:complexContent>
			</xs:complexType>
			<xs:complexType name="LabeledCircle">
				<xs:complexContent>
					<xs:extension base="tns:Circle">
						<xs:attribute name="label" type="xs:string"/>
					</xs:extension>
				</xs:complexContent>
			</xs:complexType>
			<xs:complexType name="Unrelated">
				<xs:sequence><xs:element name="other" type="xs:string"/></xs:sequence>
			</xs:complexType>
			<xs:simpleType name="SmallEven">
				<xs:restriction base="xs:int">
					<xs:minInclusive value="2"/>
					<xs:maxInclusive value="10"/>
				</xs:restriction>
			</xs:simpleType>
			<xs:complexType name="BaseNote">
				<xs:simpleContent>
					<xs:extension base="xs:string">
						<xs:attribute name="lang" type="xs:string"/>
					</xs:extension>
				</xs:simpleContent>
			</xs:complexType>
			<xs:complexType name="TaggedNote">
				<xs:simpleContent>
					<xs:extension base="tns:BaseNote">
						<xs:attribute name="tag" type="xs:token" use="required"/>
					</xs:extension>
				</xs:simpleContent>
			</xs:complexType>
			<xs:element name="canvas">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="hero" type="tns:Shape"/>
						<xs:element name="shape" type="tns:Shape" minOccurs="0" maxOccurs="unbounded"/>
						<xs:element name="note" type="tns:BaseNote" minOccurs="0"/>
						<xs:element name="val" type="xs:decimal" minOccurs="0"/>
						<xs:element name="anyBox" minOccurs="0"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		`, `targetNamespace="urn:shapes" xmlns:tns="urn:shapes" elementFormDefault="qualified"`)
		defer delete(src)
		c := must_compile_xsd(t, src)
		defer destroy(c)

		ok_cases := []string{
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
				<hero xsi:type="Circle" color="red"><radius>5</radius></hero>
			</canvas>`,
			// Attribute order independent (xsi:type before xmlns:xsi / xmlns:s), array of heterogeneous subtypes, multi-level extension, built-in subtype, anyType.
			`<s:canvas xmlns:s="urn:shapes">
				<s:hero xsi:type="s:LabeledCircle" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" color="blue" label="top"><s:radius>3</s:radius></s:hero>
				<s:shape xsi:type="s:Circle" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" color="green"><s:radius>2</s:radius></s:shape>
				<s:shape xsi:type="s:Square" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" color="yellow"><s:side>4</s:side></s:shape>
				<s:note xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="s:TaggedNote" lang="en" tag="v1">hello</s:note>
				<s:val xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="s:SmallEven">6</s:val>
				<s:anyBox xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xs="http://www.w3.org/2001/XMLSchema" xsi:type="xs:integer">99</s:anyBox>
			</s:canvas>`,
			`<canvas xmlns="urn:shapes" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
				<hero xsi:type="Circle" color="red"><radius>1</radius></hero>
				<val xsi:type="xs:int">42</val>
			</canvas>`,
		}
		bad_cases := []string{
			// Abstract base type without xsi:type, or explicitly naming abstract type.
			`<canvas xmlns="urn:shapes"><hero color="red"/></canvas>`,
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><hero xsi:type="Shape" color="red"/></canvas>`,
			// Unknown type / wrong namespace / unbound prefix.
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><hero xsi:type="Missing" color="red"/></canvas>`,
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:o="urn:other"><hero xsi:type="o:Circle" color="red"><radius>1</radius></hero></canvas>`,
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><hero xsi:type="nope:Circle" color="red"/></canvas>`,
			// Unrelated type (does not derive from Shape).
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><hero xsi:type="Unrelated"><other>x</other></hero></canvas>`,
			// Invalid content or missing attribute under derived type.
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><hero xsi:type="Circle" color="red"><radius>0</radius></hero></canvas>`,
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><hero xsi:type="Circle"><radius>5</radius></hero></canvas>`,
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><hero xsi:type="Circle" color="red" bad="1"><radius>5</radius></hero></canvas>`,
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><hero xsi:type="Circle" color="red"><radius>1</radius></hero><note xsi:type="TaggedNote">missing-tag</note></canvas>`,
			`<canvas xmlns="urn:shapes" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><hero xsi:type="Circle" color="red"><radius>1</radius></hero><val xsi:type="SmallEven">12</val></canvas>`,
		}
		expect_xml_batch(t, c, ok_cases, bad_cases)

		// `rules.clone_description` and `rules.graft` preserve & rebase `Xml_Schema_Ext.types` cleanly.
		cloned, cerr := rules.clone_description(&c.description)
		testing.expect_value(t, cerr, nil)
		defer rules.description_destroy(&cloned)
		cplan, perr := check.compile(&cloned)
		testing.expect_value(t, perr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&cplan)
		for ok_x in ok_cases {
			ro := xml.check(transmute([]u8)ok_x, &cplan)
			testing.expectf(t, ro.valid, "cloned expected valid: %s (err=%v exp=%q)", ok_x, ro.err.kind, ro.err.expected)
			check.result_destroy(&ro)
		}
		for bad_idx in 0 ..< 2 {
			rb := xml.check(transmute([]u8)bad_cases[bad_idx], &cplan)
			testing.expectf(t, !rb.valid, "cloned expected invalid: %s", bad_cases[bad_idx])
			check.result_destroy(&rb)
		}

		// Graft a second copy into `cloned` (covering the `into.ext != nil` branch of `graft_meta`).
		cloned2, cerr2 := rules.clone_description(&c.description)
		testing.expect_value(t, cerr2, nil)
		defer rules.description_destroy(&cloned2)
		n_before := len(cloned.ext.(rules.Xml_Schema_Ext).types)
		_, gerr := rules.graft(&cloned2, &cloned)
		testing.expect_value(t, gerr, nil)
		testing.expect_value(t, len(cloned2.ext.(rules.Xml_Schema_Ext).types), 2 * n_before)
		gplan, gperr := check.compile(&cloned2)
		testing.expect_value(t, gperr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&gplan)
		gro := xml.check(transmute([]u8)ok_cases[0], &gplan); testing.expect(t, gro.valid); check.result_destroy(&gro)
	}

	// 2. `block` / `blockDefault` runtime rejection on `xsi:type`.
	{
		src := wrap_xsd(`
			<xs:complexType name="Base" block="extension">
				<xs:sequence><xs:element name="a" type="xs:string"/></xs:sequence>
			</xs:complexType>
			<xs:complexType name="D">
				<xs:sequence><xs:element name="a" type="xs:string"/></xs:sequence>
			</xs:complexType>
			<xs:complexType name="MidBlock" block="extension">
				<xs:complexContent><xs:extension base="D"><xs:sequence><xs:element name="b" type="xs:string"/></xs:sequence></xs:extension></xs:complexContent>
			</xs:complexType>
			<xs:complexType name="SubMid">
				<xs:complexContent><xs:extension base="MidBlock"><xs:sequence><xs:element name="c" type="xs:string"/></xs:sequence></xs:extension></xs:complexContent>
			</xs:complexType>
			<xs:complexType name="Ext">
				<xs:complexContent><xs:extension base="Base"><xs:sequence><xs:element name="b" type="xs:string"/></xs:sequence></xs:extension></xs:complexContent>
			</xs:complexType>
			<xs:complexType name="Res">
				<xs:complexContent><xs:restriction base="Base"><xs:sequence><xs:element name="a" type="xs:token"/></xs:sequence></xs:restriction></xs:complexContent>
			</xs:complexType>
			<xs:element name="root">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="item" type="Base"/>
						<xs:element name="closed" type="Base" block="#all" minOccurs="0"/>
						<xs:element name="d_item" type="D" minOccurs="0"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		`)
		defer delete(src)
		c := must_compile_xsd(t, src)
		defer destroy(c)
		expect_xml_batch(t, c,
			{
				`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><item><a>hi</a></item></root>`,
				`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><item xsi:type="Res"><a>hi</a></item></root>`,
				// BUG-8 (G166-F01): intermediate `MidBlock` `block="extension"` does not block `xsi:type="SubMid"` on declared type `D`.
				`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><item><a>hi</a></item><d_item xsi:type="SubMid"><a>1</a><b>2</b><c>3</c></d_item></root>`,
			},
			{
				`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><item xsi:type="Ext"><a>hi</a><b>there</b></item></root>`,
				`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><item><a>hi</a></item><closed xsi:type="Res"><a>hi</a></closed></root>`,
			},
		)

		// Cloned plan preserves `Xml_Type_Decl.flags` (including `block="extension"`).
		cloned_b, cerr_b := rules.clone_description(&c.description)
		testing.expect_value(t, cerr_b, nil)
		defer rules.description_destroy(&cloned_b)
		bplan, bperr := check.compile(&cloned_b)
		testing.expect_value(t, bperr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&bplan)
		ok_r := xml.check(transmute([]u8)string(`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><item xsi:type="Res"><a>hi</a></item></root>`), &bplan)
		testing.expect(t, ok_r.valid); check.result_destroy(&ok_r)
		bad_r := xml.check(transmute([]u8)string(`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><item xsi:type="Ext"><a>hi</a><b>there</b></item></root>`), &bplan)
		testing.expect(t, !bad_r.valid); check.result_destroy(&bad_r)
	}

	// 3. `final` / `finalDefault` compile-time rejection.
	expect_xsd_errors(t, []Compile_Err_Case{
		{body = `<xs:complexType name="B" final="extension"><xs:sequence><xs:element name="a" type="xs:string"/></xs:sequence></xs:complexType><xs:complexType name="D"><xs:complexContent><xs:extension base="B"/></xs:complexContent></xs:complexType><xs:element name="r" type="B"/>`, want = .Syntax},
		{body = `<xs:complexType name="B" final="#all"><xs:sequence><xs:element name="a" type="xs:string"/></xs:sequence></xs:complexType><xs:complexType name="D"><xs:complexContent><xs:restriction base="B"/></xs:complexContent></xs:complexType><xs:element name="r" type="B"/>`, want = .Syntax},
		{body = `<xs:simpleType name="S" final="restriction"><xs:restriction base="xs:string"/></xs:simpleType><xs:simpleType name="D"><xs:restriction base="S"/></xs:simpleType><xs:element name="r" type="S"/>`, want = .Syntax},
		{body = `<xs:simpleType name="S" final="list"><xs:restriction base="xs:string"/></xs:simpleType><xs:simpleType name="L"><xs:list itemType="S"/></xs:simpleType><xs:element name="r" type="S"/>`, want = .Syntax},
		{body = `<xs:simpleType name="S" final="union"><xs:restriction base="xs:string"/></xs:simpleType><xs:simpleType name="U"><xs:union memberTypes="S"/></xs:simpleType><xs:element name="r" type="S"/>`, want = .Syntax},
		// C4, C6a, C8, C9 compile-time syntax rejections.
		{body = `<xs:complexType name="B"><xs:simpleContent><xs:extension base="xs:string"/></xs:simpleContent></xs:complexType><xs:complexType name="D"><xs:complexContent><xs:extension base="B"/></xs:complexContent></xs:complexType><xs:element name="r" type="B"/>`, want = .Syntax},
		{body = `<xs:complexType name="B"><xs:attribute name="a" type="xs:string" use="required"/></xs:complexType><xs:complexType name="D"><xs:complexContent><xs:restriction base="B"><xs:attribute name="a" use="optional"/></xs:restriction></xs:complexContent></xs:complexType><xs:element name="r" type="B"/>`, want = .Syntax},
		{body = `<xs:element name="r"><xs:complexType><xs:sequence><xs:element name="a" type="xs:string" minOccurs="1_0"/></xs:sequence></xs:complexType></xs:element>`, want = .Syntax},
		{body = `<xs:element name="r"><xs:simpleType><xs:restriction base="xs:string"/></xs:simpleType><xs:simpleType><xs:restriction base="xs:string"/></xs:simpleType></xs:element>`, want = .Syntax},
		{body = `<xs:element name="r"><xs:complexType><xs:sequence/><xs:choice/></xs:complexType></xs:element>`, want = .Syntax},
		{body = `<xs:simpleType name="S"><xs:restriction base="xs:string"/><xs:restriction base="xs:string"/></xs:simpleType><xs:element name="r" type="S"/>`, want = .Syntax},
		{body = `<xs:element name="g" type="xs:string"/><xs:element name="r"><xs:complexType><xs:sequence><xs:element ref="g" name="x"/></xs:sequence></xs:complexType></xs:element>`, want = .Syntax},
	})
	// C8 positive check: leading '+' in minOccurs is valid.
	c_plus := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:sequence><xs:element name="a" type="xs:string" minOccurs="+1"/></xs:sequence></xs:complexType></xs:element></xs:schema>`)
	destroy(c_plus)
}

@(test)
xsd_xsi_nil_enforcement :: proc(t: ^testing.T) {
	util.deadline(t)

	src := wrap_xsd(`
		<xs:complexType name="Box">
			<xs:sequence><xs:element name="x" type="xs:int"/></xs:sequence>
			<xs:attribute name="unit" type="xs:string" use="required"/>
		</xs:complexType>
		<xs:complexType name="ColoredBox">
			<xs:complexContent>
				<xs:extension base="Box">
					<xs:attribute name="color" type="xs:string" use="required"/>
				</xs:extension>
			</xs:complexContent>
		</xs:complexType>
		<xs:complexType name="AbsBase" abstract="true"/>
		<xs:element name="root">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="strNil" type="xs:string" nillable="true" minOccurs="0"/>
					<xs:element name="intNil" type="xs:int" nillable="true" minOccurs="0" maxOccurs="unbounded"/>
					<xs:element name="fixedNil" type="xs:string" fixed="CONST" nillable="true" minOccurs="0" maxOccurs="unbounded"/>
					<xs:element name="boxNil" type="Box" nillable="true" minOccurs="0"/>
					<xs:element name="strictEl" type="xs:string" minOccurs="0"/>
					<xs:element name="absNil" type="AbsBase" nillable="true" minOccurs="0"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	`)
	defer delete(src)
	c := must_compile_xsd(t, src)
	defer destroy(c)

	expect_xml_batch(t, c,
		{
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strNil xsi:nil="true"/></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strNil xsi:nil="1"><!-- comment allowed --></strNil></root>`,
			`<root xmlns:i="http://www.w3.org/2001/XMLSchema-instance"><intNil i:nil="true"/><intNil i:nil="false">7</intNil><intNil i:nil="0">-3</intNil></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><fixedNil xsi:nil="true"/><fixedNil xsi:nil="false">CONST</fixedNil></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><boxNil xsi:nil="true" unit="cm"/></root>`,
			// Polymorphic xsi:type combined with xsi:nil="true": skips child element `<x>` but STILL validates required attribute `color`!
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><boxNil xsi:type="ColoredBox" xsi:nil="true" unit="cm" color="red"/></root>`,
			// Attribute order: xsi:nil before xmlns:xsi.
			`<root><strNil xsi:nil="true" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"/></root>`,
		},
		{
			// Non-nillable element rejects xsi:nil (both "true" and "false").
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strictEl xsi:nil="true"/></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strictEl xsi:nil="false">ok</strictEl></root>`,
			// Invalid xsi:nil boolean value.
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strNil xsi:nil="yes"/></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strNil xsi:nil=""/></root>`,
			// Non-empty content under xsi:nil="true" (element children, text, AND whitespace-only text!).
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strNil xsi:nil="true">abc</strNil></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strNil xsi:nil="true">   </strNil></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><intNil xsi:nil="true"> </intNil></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><boxNil xsi:nil="true" unit="cm"><x>1</x></boxNil></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><boxNil xsi:nil="true" unit="cm"> </boxNil></root>`,
			// Attributes still required on nilled complex / polymorphic nilled elements.
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><boxNil xsi:nil="true"/></root>`,
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><boxNil xsi:type="ColoredBox" xsi:nil="true" unit="cm"/></root>`,
			// Abstract base type with xsi:nil="true" still disallowed without concrete xsi:type.
			`<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><absNil xsi:nil="true"/></root>`,
		},
	)
}

@(test)
xsd_decimal_and_gmonthday_validation :: proc(t: ^testing.T) {
	util.deadline(t)

	src := wrap_xsd_root(`
		<xs:sequence>
			<xs:element name="dec" type="xs:decimal" minOccurs="0"/>
			<xs:element name="dbl" type="xs:double" minOccurs="0"/>
			<xs:element name="gmd" type="xs:gMonthDay" minOccurs="0"/>
		</xs:sequence>
		<xs:attribute name="decAttr" type="xs:decimal"/>
		<xs:attribute name="gmdAttr" type="xs:gMonthDay"/>
	`, root = "r")
	defer delete(src)
	c := must_compile_xsd(t, src)
	defer destroy(c)

	expect_xml_batch(t, c,
		{
			`<r decAttr="-0.5" gmdAttr="--02-29"><dec>123.45</dec><dbl>1e3</dbl><gmd>--02-29</gmd></r>`,
			`<r decAttr="+10." gmdAttr="--04-30Z"><dec>.25</dec><dbl>-1.5e-3</dbl><gmd>--12-31+02:00</gmd></r>`,
			`<r><dec>0</dec><dbl>42.5</dbl><gmd>--01-31</gmd></r>`,
		},
		{
			// xs:decimal MUST reject scientific notation, NaN, INF (both element & attribute).
			`<r><dec>1e3</dec></r>`,
			`<r><dec>1E-2</dec></r>`,
			`<r><dec>NaN</dec></r>`,
			`<r><dec>INF</dec></r>`,
			`<r decAttr="1e3"/>`,
			`<r decAttr="1.5E+2"/>`,
			// xs:gMonthDay MUST reject out-of-range days per month (allow --02-29, reject --02-30, --04-31, --06-31, --09-31, --11-31).
			`<r><gmd>--02-30</gmd></r>`,
			`<r><gmd>--02-31</gmd></r>`,
			`<r><gmd>--04-31</gmd></r>`,
			`<r><gmd>--06-31</gmd></r>`,
			`<r><gmd>--09-31</gmd></r>`,
			`<r><gmd>--11-31</gmd></r>`,
			`<r gmdAttr="--02-30"/>`,
			`<r gmdAttr="--04-31"/>`,
		},
	)

	// Compile-time decimal bound facet MUST also reject scientific notation.
	bad_dec_src := wrap_xsd(`<xs:element name="d"><xs:simpleType><xs:restriction base="xs:decimal"><xs:minInclusive value="1e2"/></xs:restriction></xs:simpleType></xs:element>`)
	defer delete(bad_dec_src)
	err := xsd_compile_error(t, bad_dec_src)
	testing.expect_value(t, err.kind, xsd.Error_Kind.Bad_Facet)
	xsd.error_destroy(&err)

	// xs:float and xs:double accept INF, +INF, -INF, NaN (with surrounding whitespace) and honor bounds,
	// while rejecting non-XSD spellings (`inf`, `Infinity`, `nan`).
	nf_src := wrap_xsd_root(`
		<xs:sequence>
			<xs:element name="f" type="xs:float" minOccurs="0"/>
			<xs:element name="d" type="xs:double" minOccurs="0"/>
			<xs:element name="pos" minOccurs="0">
				<xs:simpleType><xs:restriction base="xs:double"><xs:minInclusive value="0"/></xs:restriction></xs:simpleType>
			</xs:element>
			<xs:element name="neg" minOccurs="0">
				<xs:simpleType><xs:restriction base="xs:float"><xs:maxInclusive value="0"/></xs:restriction></xs:simpleType>
			</xs:element>
			<xs:element name="i" type="xs:integer" minOccurs="0"/>
		</xs:sequence>
		<xs:attribute name="fa" type="xs:float"/>
		<xs:attribute name="da" type="xs:double"/>
	`, root = "r")
	defer delete(nf_src)
	nfc := must_compile_xsd(t, nf_src)
	defer destroy(nfc)
	expect_xml_batch(t, nfc,
		{
			`<r fa="INF" da="-INF"><f>INF</f><d>-INF</d></r>`,
			`<r fa=" +INF " da=" NaN "><f>+INF</f><d>NaN</d></r>`,
			`<r><f> NaN </f><d> +INF </d><pos>INF</pos><neg>-INF</neg></r>`,
		},
		{
			`<r><f>inf</f></r>`,
			`<r><f>Infinity</f></r>`,
			`<r><d>nan</d></r>`,
			`<r><pos>-INF</pos></r>`,
			`<r><pos>NaN</pos></r>`,
			`<r><neg>INF</neg></r>`,
			`<r><neg>NaN</neg></r>`,
			`<r><i>INF</i></r>`,
			`<r><i>NaN</i></r>`,
			`<r fa="Infinity"/>`,
			`<r da="nan"/>`,
		},
	)
}

@(test)
xsd_id_idref_idrefs_and_leak_checks :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. XSD attribute & element ID / IDREF / IDREFS (backward, forward, union, nillable, xsi:type) + leak sweep.
	src := wrap_xsd(`
		<xs:simpleType name="IdOrInt">
			<xs:union memberTypes="xs:int xs:ID"/>
		</xs:simpleType>
		<xs:complexType name="Item">
			<xs:sequence>
				<xs:element name="selfId" type="xs:ID" nillable="true" minOccurs="0"/>
				<xs:element name="refEl" type="xs:IDREF" minOccurs="0"/>
				<xs:element name="refsEl" type="xs:IDREFS" minOccurs="0"/>
				<xs:element name="choiceId" type="IdOrInt" minOccurs="0"/>
			</xs:sequence>
			<xs:attribute name="id" type="xs:ID"/>
			<xs:attribute name="ref" type="xs:IDREF"/>
			<xs:attribute name="refs" type="xs:IDREFS"/>
		</xs:complexType>
		<xs:element name="graph">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="node" type="Item" minOccurs="0" maxOccurs="unbounded"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	`)
	defer delete(src)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0)
		mem.tracking_allocator_destroy(&track)
	}
	ta := mem.tracking_allocator(&track)

	c, cerr := compile_xsd(transmute([]u8)src, {}, ta)
	testing.expect_value(t, cerr.kind, xsd.Error_Kind.None)
	defer destroy(c)

	ok_cases := []string{
		// Backward & forward IDREF/IDREFS across attributes & elements, plus nilled xs:ID, plus union.
		`<graph xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
			<node ref="n2" refs="n2 n3"><selfId xsi:nil="true"/><refEl>n3</refEl><refsEl>n1	n2
				n3</refsEl></node>
			<node id="n1"><selfId>n2</selfId></node>
			<node><choiceId>n3</choiceId></node>
		</graph>`,
		`<graph><node id="a"/><node ref="a"/></graph>`,
	}
	bad_cases := []string{
		// Duplicate IDs (attr+attr, attr+elem, elem+elem, union).
		`<graph><node id="dup"/><node id="dup"/></graph>`,
		`<graph><node id="dup"/><node><selfId>dup</selfId></node></graph>`,
		`<graph><node><selfId>dup</selfId></node><node><choiceId>dup</choiceId></node></graph>`,
		// Unresolved forward/backward IDREF & IDREFS (attribute & element).
		`<graph><node id="a" ref="missing"/></graph>`,
		`<graph><node id="a" refs="a missing"/></graph>`,
		`<graph><node id="a"><refEl>missing</refEl></node></graph>`,
		`<graph><node id="a"><refsEl>a nope</refsEl></node></graph>`,
	}

	for x in ok_cases { expect_xml(t, c, x, true, allocator = ta) }
	for x in bad_cases { expect_xml(t, c, x, false, allocator = ta) }

	// Verify Sink error kinds for duplicate ID vs dangling IDREF.
	{
		sink: check.Sink
		defer check.sink_destroy(&sink)
		r1 := xml.check(transmute([]u8)string(`<graph><node id="dup"/><node id="dup" ref="ghost"/></graph>`), &c.plan, sink = &sink)
		defer check.result_destroy(&r1)
		testing.expect(t, !r1.valid)
		saw_dup, saw_fk := false, false
		for e in sink.entries {
			if e.kind == .Not_Unique { saw_dup = true }
			if e.kind == .Foreign_Key { saw_fk = true }
		}
		testing.expectf(t, saw_dup && saw_fk, "expected .Not_Unique and .Foreign_Key in sink, got %v", sink.entries)
	}
}

@(test)
test_xsd_streaming_nillable_factored_and_choice_regressions :: proc(t: ^testing.T) {
	util.deadline(t)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		for _, leak in track.allocation_map {
			testing.expectf(t, false, "memory leak at %v (%v bytes)", leak.location, leak.size)
		}
		mem.tracking_allocator_destroy(&track)
	}
	ta := mem.tracking_allocator(&track)

	// 1. Streaming `xml.check` with `dups = .First` and `dups = .Refuse`, plus `xsi:type` + `xsi:nil="false"` / `"0"`.
	{
		src := wrap_xsd(`
			<xs:complexType name="BaseBox" abstract="true">
				<xs:sequence>
					<xs:element name="v" type="xs:integer"/>
				</xs:sequence>
			</xs:complexType>
			<xs:complexType name="ColoredBox">
				<xs:complexContent>
					<xs:extension base="BaseBox">
						<xs:attribute name="color" type="xs:string" use="required"/>
					</xs:extension>
				</xs:complexContent>
			</xs:complexType>
			<xs:complexType name="NoteBase">
				<xs:simpleContent>
					<xs:extension base="xs:string"/>
				</xs:simpleContent>
			</xs:complexType>
			<xs:complexType name="TaggedNote">
				<xs:simpleContent>
					<xs:extension base="NoteBase">
						<xs:attribute name="tag" type="xs:string" use="required"/>
					</xs:extension>
				</xs:simpleContent>
			</xs:complexType>
			<xs:element name="root">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="box" type="BaseBox" nillable="true"/>
						<xs:element name="plain" type="BaseBox" minOccurs="0"/>
						<xs:element name="note" type="NoteBase" nillable="true" minOccurs="0"/>
						<xs:element name="id_a" type="xs:ID" minOccurs="0"/>
						<xs:element name="id_b" type="xs:ID" minOccurs="0"/>
						<xs:element name="ref_el" type="xs:IDREF" minOccurs="0"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		`, `xmlns:tns="urn:test" targetNamespace="urn:test" elementFormDefault="qualified"`)
		defer delete(src)
		c, cerr := compile_xsd(transmute([]u8)src, {}, ta)
		testing.expect_value(t, cerr.kind, xsd.Error_Kind.None)
		defer destroy(c)

		ok_cases := []string{
			// `xsi:type` combined with `xsi:nil="false"` and `"0"` on `nillable="true"` elements.
			`<root xmlns="urn:test" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
				<box xsi:type="ColoredBox" xsi:nil="false" color="red"><v>1</v></box>
				<note xsi:type="TaggedNote" xsi:nil="0" tag="ok">hello</note>
				<id_a>n1</id_a>
				<ref_el>n1</ref_el>
			</root>`,
			// Concrete `xsi:type` combined with `xsi:nil="true"` on abstract nillable element.
			`<root xmlns="urn:test" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
				<box xsi:type="ColoredBox" xsi:nil="true" color="red"/>
			</root>`,
		}
		bad_cases := []string{
			// Abstract element omitted `xsi:type` (streaming fallback must catch, even with `xsi:nil="true"`).
			`<root xmlns="urn:test"><box><v>1</v></box></root>`,
			`<root xmlns="urn:test" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><box xsi:nil="true"/></root>`,
			`<root xmlns="urn:test" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><box xsi:type="ColoredBox" xsi:nil="true" color="red"/><plain><v>2</v></plain></root>`,
			// Non-nillable element with `xsi:nil="false"`.
			`<root xmlns="urn:test" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><box xsi:type="ColoredBox" xsi:nil="true" color="red"/><plain xsi:type="ColoredBox" xsi:nil="false" color="blue"><v>2</v></plain></root>`,
			// Element-level duplicate `xs:ID` and dangling `xs:IDREF`.
			`<root xmlns="urn:test" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><box xsi:type="ColoredBox" xsi:nil="true" color="red"/><id_a>a</id_a><id_b>a</id_b></root>`,
			`<root xmlns="urn:test" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><box xsi:type="ColoredBox" xsi:nil="true" color="red"/><ref_el>ghost</ref_el></root>`,
		}
		expect_xml_batch(t, c, ok_cases, bad_cases)

		// `dups = .First` falls back cleanly to document mode and matches `dups = .Group`.
		for x in ok_cases {
			r := xml.check(transmute([]u8)x, &c.plan, opts = {dups = .First}, allocator = ta)
			testing.expectf(t, r.valid, "dups=.First expected valid: %s (err=%v exp=%q)", x, r.err.kind, r.err.expected)
			check.result_destroy(&r)
		}
		for x in bad_cases {
			r := xml.check(transmute([]u8)x, &c.plan, opts = {dups = .First}, allocator = ta)
			testing.expectf(t, !r.valid, "dups=.First expected invalid: %s", x)
			check.result_destroy(&r)
		}

		// `dups = .Refuse` has no `build_last`; must fail closed (`.Unsupported`), never silently accept invalid XML.
		for x in bad_cases {
			r := xml.check(transmute([]u8)x, &c.plan, opts = {dups = .Refuse}, allocator = ta)
			testing.expectf(t, !r.valid, "dups=.Refuse expected fail-closed: %s", x)
			testing.expect_value(t, r.err.kind, check.Error_Kind.Unsupported)
			check.result_destroy(&r)
		}
		{
			r := xml.check(transmute([]u8)ok_cases[0], &c.plan, opts = {dups = .Refuse}, allocator = ta)
			testing.expect(t, !r.valid)
			testing.expect_value(t, r.err.kind, check.Error_Kind.Unsupported)
			check.result_destroy(&r)
		}
	}

	// 2. Factored containers (`<xs:choice>` and repeated scalar/empty elements) with `xsi:nil`, `xsi:type`, `abstract`, and element `xs:ID`/`xs:IDREF`.
	{
		src := wrap_xsd(`
			<xs:complexType name="AbsItem" abstract="true">
				<xs:simpleContent><xs:extension base="xs:string"/></xs:simpleContent>
			</xs:complexType>
			<xs:complexType name="RealItem">
				<xs:simpleContent>
					<xs:extension base="AbsItem">
						<xs:attribute name="k" type="xs:string" use="required"/>
					</xs:extension>
				</xs:simpleContent>
			</xs:complexType>
			<xs:element name="doc">
				<xs:complexType>
					<xs:choice maxOccurs="unbounded">
						<xs:element name="nilval" type="xs:string" nillable="true"/>
						<xs:element name="abs" type="AbsItem"/>
						<xs:element name="idnode" type="xs:ID"/>
						<xs:element name="refnode" type="xs:IDREF"/>
						<xs:element name="box">
							<xs:complexType>
								<xs:choice>
									<xs:element name="flag" type="xs:integer" nillable="true"/>
									<xs:element name="code" type="xs:string"/>
								</xs:choice>
							</xs:complexType>
						</xs:element>
					</xs:choice>
				</xs:complexType>
			</xs:element>
		`, `xmlns:tns="urn:fac" targetNamespace="urn:fac" elementFormDefault="qualified"`)
		defer delete(src)
		c, cerr := compile_xsd(transmute([]u8)src, {}, ta)
		testing.expect_value(t, cerr.kind, xsd.Error_Kind.None)
		defer destroy(c)

		ok_cases := []string{
			`<doc xmlns="urn:fac" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
				<nilval xsi:nil="true"/>
				<nilval>ok</nilval>
				<abs xsi:type="RealItem" k="v">hi</abs>
				<idnode>i1</idnode>
				<refnode>i1</refnode>
				<box><flag xsi:nil="true"/></box>
				<box><code>abc</code></box>
			</doc>`,
		}
		bad_cases := []string{
			// Whitespace or text inside `xsi:nil="true"` scalar element inside factored choice.
			`<doc xmlns="urn:fac" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><nilval xsi:nil="true"> </nilval></doc>`,
			`<doc xmlns="urn:fac" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><box><flag xsi:nil="true">42</flag></box></doc>`,
			// Abstract element without `xsi:type` inside factored choice.
			`<doc xmlns="urn:fac"><abs>nope</abs></doc>`,
			// Duplicate element `xs:ID` and dangling `xs:IDREF` inside factored choice.
			`<doc xmlns="urn:fac"><idnode>d1</idnode><idnode>d1</idnode></doc>`,
			`<doc xmlns="urn:fac"><idnode>d1</idnode><refnode>d2</refnode></doc>`,
		}
		expect_xml_batch(t, c, ok_cases, bad_cases)

		// Quiet choice probing on valid `<doc>` must leave sink empty.
		sink: check.Sink
		defer check.sink_destroy(&sink)
		rs := xml.check(transmute([]u8)ok_cases[0], &c.plan, sink = &sink, allocator = ta)
		testing.expect(t, rs.valid)
		testing.expect_value(t, len(sink.entries), 0)
		check.result_destroy(&rs)
	}

	// 3. Speculative combinator (`oneOf`, `allOf`, `not`) ID isolation in XML validation.
	mk_node :: proc(d: ^rules.Description, n: rules.Node) -> rules.Node_Index {
		idx := rules.Node_Index(len(d.nodes))
		v := n
		append(&d.nodes, v)
		return idx
	}
	mk_obj :: proc(d: ^rules.Description, mems: []rules.Member, a: mem.Allocator, extra_attrs: i32 = 0) -> rules.Node_Index {
		obj_idx := i32(len(d.objects))
		mcopy := make([]rules.Member, len(mems), a)
		copy(mcopy, mems)
		append(&d.objects, rules.Object{members = mcopy, additional = rules.NONE, keys = rules.NONE})
		return mk_node(d, {kinds = {.Object}, array = -1, object = obj_idx, attributes = extra_attrs})
	}
	mk_id_attr_blk :: proc(d: ^rules.Description, id_n: rules.Node_Index, a: mem.Allocator) -> i32 {
		obj_idx := i32(len(d.objects))
		mems := make([]rules.Member, 1, a)
		mems[0] = {name = "id", node = id_n, required = true}
		append(&d.objects, rules.Object{members = mems, additional = rules.NONE, keys = rules.NONE})
		return 1 + obj_idx
	}
	{
		// 3a. `oneOf` with overlapping `xs:ID` arms + `xs:IDREF`:
		// - Matching 1 arm commits ID once (`ok`)
		// - Matching 2 arms fails `.Many_Arms` (NOT false duplicate ID!)
		// - Two items with same ID fail
		// - Dangling `xs:IDREF` fails `.Foreign_Key`
		d: rules.Description
		rules.description_set_allocator(&d, ta)
		defer rules.description_destroy(&d)

		str_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1})
		id_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1, xml_id_role = .Id})
		ref_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1, xml_id_role = .Idref})
		attr_blk := mk_id_attr_blk(&d, id_n, ta)

		arm_a := mk_obj(&d, {{name = "a", node = str_n, required = true}}, ta, attr_blk)
		arm_b := mk_obj(&d, {{name = "b", node = str_n, required = true}}, ta, attr_blk)
		one_ids := make([]rules.Node_Index, 2, ta)
		one_ids[0], one_ids[1] = arm_a, arm_b
		item_n := mk_node(&d, {kinds = {.Object}, one_of = one_ids, array = -1, object = -1})

		arr_idx := i32(len(d.arrays))
		append(&d.arrays, rules.Array{items = item_n})
		items_arr := mk_node(&d, {kinds = {.Array}, array = arr_idx, object = -1})

		doc_inner := mk_obj(&d, {
			{name = "item", node = items_arr, required = true},
			{name = "ref", node = ref_n},
		}, ta)
		d.root = mk_obj(&d, {{name = "doc", node = doc_inner, required = true}}, ta)

		plan, perr := check.compile(&d, allocator = ta)
		testing.expect_value(t, perr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		cp := Compiled{plan = plan}
		expect_xml(t, &cp, `<doc><item id="x1"><a>1</a></item><item id="x2"><b>2</b></item><ref>x1</ref></doc>`, true, allocator = ta)
		expect_xml(t, &cp, `<doc><item id="x1"><a>1</a><b>2</b></item><item id="x2"><a>3</a></item></doc>`, false, allocator = ta)
		expect_xml(t, &cp, `<doc><item id="x1"><a>1</a></item><item id="x1"><b>2</b></item></doc>`, false, allocator = ta)
		expect_xml(t, &cp, `<doc><item id="x1"><a>1</a></item><item id="x2"><b>2</b></item><ref>missing</ref></doc>`, false, allocator = ta)

		// Verify `oneOf` matching both arms reports `.Many_Arms` (never false `.Not_Unique`).
		{
			rs := xml.check(transmute([]u8)string(`<doc><item id="x1"><a>1</a><b>2</b></item><item id="x2"><a>3</a></item></doc>`), &plan, allocator = ta)
			testing.expect(t, !rs.valid)
			testing.expect_value(t, rs.err.kind, check.Error_Kind.Many_Arms)
			check.result_destroy(&rs)
		}
	}

	// 3b. Failing `oneOf` arm with `xs:ID` must NOT leak its ID when another `oneOf` arm (`xs:string`) wins.
	{
		d: rules.Description
		rules.description_set_allocator(&d, ta)
		defer rules.description_destroy(&d)

		str_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1})
		id_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1, xml_id_role = .Id})
		ref_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1, xml_id_role = .Idref})

		arm_id := mk_obj(&d, {{name = "a", node = str_n, required = true}}, ta, mk_id_attr_blk(&d, id_n, ta))
		arm_str := mk_obj(&d, {{name = "b", node = str_n, required = true}}, ta, mk_id_attr_blk(&d, str_n, ta))
		one_ids := make([]rules.Node_Index, 2, ta)
		one_ids[0], one_ids[1] = arm_id, arm_str
		item_n := mk_node(&d, {kinds = {.Object}, one_of = one_ids, array = -1, object = -1})

		doc_inner := mk_obj(&d, {
			{name = "item", node = item_n, required = true},
			{name = "ref", node = ref_n, required = true},
		}, ta)
		d.root = mk_obj(&d, {{name = "doc", node = doc_inner, required = true}}, ta)

		plan, perr := check.compile(&d, allocator = ta)
		testing.expect_value(t, perr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// `arm_id` fails (missing `<a>`), `arm_str` succeeds (id as plain xs:string): `"ghost"` must NOT be committed -> `.Foreign_Key`.
		sink: check.Sink
		defer check.sink_destroy(&sink)
		rs := xml.check(transmute([]u8)string(`<doc><item id="ghost"><b>1</b></item><ref>ghost</ref></doc>`), &plan, sink = &sink, allocator = ta)
		testing.expect(t, !rs.valid)
		check.result_destroy(&rs)
		saw_fk := false
		for e in sink.entries {
			if e.kind == .Foreign_Key { saw_fk = true }
		}
		testing.expect(t, saw_fk)
	}

	// 3c. `allOf` overlapping `xs:ID` arms on same element + `not` failing must not leak IDs.
	{
		d: rules.Description
		rules.description_set_allocator(&d, ta)
		defer rules.description_destroy(&d)

		str_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1})
		id_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1, xml_id_role = .Id})
		attr_blk := mk_id_attr_blk(&d, id_n, ta)

		arm1 := mk_obj(&d, nil, ta, attr_blk)
		arm2 := mk_obj(&d, {{name = "v", node = str_n, required = true}}, ta, attr_blk)
		all_ids := make([]rules.Node_Index, 2, ta)
		all_ids[0], all_ids[1] = arm1, arm2
		item_n := mk_node(&d, {kinds = {.Object}, all_of = all_ids, array = -1, object = -1})

		arr_idx := i32(len(d.arrays))
		append(&d.arrays, rules.Array{items = item_n})
		items_arr := mk_node(&d, {kinds = {.Array}, array = arr_idx, object = -1})

		not_bad := mk_node(&d, {kinds = {.Object}, not = arm1, array = -1, object = -1})
		doc_inner := mk_obj(&d, {
			{name = "bad", node = not_bad},
			{name = "item", node = items_arr, required = true},
		}, ta)
		d.root = mk_obj(&d, {{name = "doc", node = doc_inner, required = true}}, ta)

		plan, perr := check.compile(&d, allocator = ta)
		testing.expect_value(t, perr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Overlapping `allOf` arms on same `<item id="k1">` must pass; `<bad><x>1</x></bad>` avoids `arm1` (no `id` attr).
		ok_xml := `<doc><bad><x>1</x></bad><item id="k1"><v>10</v></item><item id="k2"><v>20</v></item></doc>`
		rs := xml.check(transmute([]u8)ok_xml, &plan, allocator = ta)
		testing.expectf(t, rs.valid, "allOf ok expected valid (err=%v exp=%q)", rs.err.kind, rs.err.expected)
		check.result_destroy(&rs)

		// Duplicate across distinct `<item>` elements still fails.
		dup_xml := `<doc><item id="k1"><v>10</v></item><item id="k1"><v>20</v></item></doc>`
		r_dup := xml.check(transmute([]u8)dup_xml, &plan, allocator = ta)
		testing.expect(t, !r_dup.valid)
		check.result_destroy(&r_dup)

		// `<bad id="k1"/>` matches `arm1` (`not` fails), must NOT leak `"k1"` into `ids` and cause a false `.Not_Unique` on `<item id="k1">`.
		not_xml := `<doc><bad id="k1"/><item id="k1"><v>10</v></item><item id="k2"><v>20</v></item></doc>`
		sink: check.Sink
		defer check.sink_destroy(&sink)
		r_not := xml.check(transmute([]u8)not_xml, &plan, sink = &sink, allocator = ta)
		testing.expect(t, !r_not.valid)
		check.result_destroy(&r_not)
		for e in sink.entries {
			testing.expect(t, e.kind != .Not_Unique)
		}
	}

	// 4. Bug #2: `check.check_stream` with `build_last == nil` and `dups == .First` on `is_xml_reread` fails closed (`.Unsupported`).
	{
		src := wrap_xsd(`
			<xs:complexType name="AbsBase" abstract="true">
				<xs:sequence><xs:element name="v" type="xs:string"/></xs:sequence>
			</xs:complexType>
			<xs:element name="root">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="a" type="AbsBase" minOccurs="0"/>
						<xs:element name="n" type="xs:string" nillable="true" minOccurs="0"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		`)
		defer delete(src)
		c, cerr := compile_xsd(transmute([]u8)src, {}, ta)
		testing.expect_value(t, cerr.kind, xsd.Error_Kind.None)
		defer destroy(c)

		walk_xml :: proc "contextless" (s: []u8, opts: tape.Options, h: ^check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			context = ctx^
			return xml.walk(s, .Xml, opts, h, regs, check.checker_hook, a)
		}
		bad_xml := `<root><a/></root>`
		tmp_doc, tmp_err := xml.build(transmute([]u8)bad_xml, .Xml, {}, ta)
		testing.expect_value(t, tmp_err, nil)
		xml_fmt := tmp_doc.format
		tape.destroy_document(&tmp_doc)
		r := check.check_stream(transmute([]u8)bad_xml, &c.plan, xml_fmt, {dups = .First}, {dups = .First}, nil, ta, check.Checker, walk_xml, nil)
		testing.expect(t, !r.valid)
		testing.expect_value(t, r.err.kind, check.Error_Kind.Unsupported)
		check.result_destroy(&r)

		// Also test non-abstract schema where `saw_xsi` triggers `is_xml_reread`.
		src2 := wrap_xsd(`
			<xs:element name="root">
				<xs:complexType>
					<xs:sequence><xs:element name="n" type="xs:string" nillable="true"/></xs:sequence>
				</xs:complexType>
			</xs:element>
		`)
		defer delete(src2)
		c2, cerr2 := compile_xsd(transmute([]u8)src2, {}, ta)
		testing.expect_value(t, cerr2.kind, xsd.Error_Kind.None)
		defer destroy(c2)

		xsi_xml := `<root xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><n xsi:nil="true"/></root>`
		r2 := check.check_stream(transmute([]u8)xsi_xml, &c2.plan, xml_fmt, {dups = .First}, {dups = .First}, nil, ta, check.Checker, walk_xml, nil)
		testing.expect(t, !r2.valid)
		testing.expect_value(t, r2.err.kind, check.Error_Kind.Unsupported)
		check.result_destroy(&r2)
	}

	// 5. Bug #3: Factored `xs:anyType` and plain-leaf scalar `xsi:type`/`xsi:nil`/`.Abstract`/ID checks inside factored containers.
	{
		src := wrap_xsd(`
			<xs:simpleType name="AbsBaseSimple" abstract="true">
				<xs:restriction base="xs:string"/>
			</xs:simpleType>
			<xs:complexType name="AbsPlainBase" abstract="true">
				<xs:simpleContent><xs:extension base="xs:string"/></xs:simpleContent>
			</xs:complexType>
			<xs:complexType name="RealPlain">
				<xs:simpleContent><xs:extension base="AbsPlainBase"/></xs:simpleContent>
			</xs:complexType>
			<xs:simpleType name="ColorEnum">
				<xs:restriction base="xs:string">
					<xs:enumeration value="red"/>
					<xs:enumeration value="blue"/>
				</xs:restriction>
			</xs:simpleType>
			<xs:element name="doc">
				<xs:complexType>
					<xs:choice maxOccurs="unbounded">
						<xs:element name="anyEl"/>
						<xs:element name="plainNil" type="xs:string" nillable="true"/>
						<xs:element name="strictStr" type="xs:string"/>
						<xs:element name="absPlain" type="AbsPlainBase"/>
						<xs:element name="colorNil" type="ColorEnum" nillable="true"/>
						<xs:element name="idEl" type="xs:ID"/>
						<xs:element name="refEl" type="xs:IDREF"/>
					</xs:choice>
				</xs:complexType>
			</xs:element>
		`, `xmlns:tns="urn:f3" targetNamespace="urn:f3" elementFormDefault="qualified"`)
		defer delete(src)
		c, cerr := compile_xsd(transmute([]u8)src, {}, ta)
		testing.expect_value(t, cerr.kind, xsd.Error_Kind.None)
		defer destroy(c)

		ok_cases := []string{
			`<doc xmlns="urn:f3" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
				<anyEl>anything</anyEl>
				<anyEl xsi:type="xs:int">42</anyEl>
				<plainNil xsi:nil="true"/>
				<plainNil xsi:nil="false">ok</plainNil>
				<absPlain xsi:type="RealPlain">hello</absPlain>
				<colorNil xsi:nil="true"/>
				<colorNil>red</colorNil>
				<idEl>id1</idEl>
				<refEl>id1</refEl>
			</doc>`,
		}
		bad_cases := []string{
			// `xs:anyType` inside factored parent must still enforce `xsi:nil="true"` (non-nillable) and `xsi:type`!
			`<doc xmlns="urn:f3" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><anyEl xsi:nil="true"/></doc>`,
			`<doc xmlns="urn:f3" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><anyEl xsi:type="xs:int">notint</anyEl></doc>`,
			`<doc xmlns="urn:f3" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><anyEl xsi:type="Missing">42</anyEl></doc>`,
			// Plain-leaf scalars inside factored parent enforce `nillable`, `xsi:nil` whitespace, `.Abstract`, and enum+nillable!
			`<doc xmlns="urn:f3" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strictStr xsi:nil="true"/></doc>`,
			`<doc xmlns="urn:f3" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><strictStr xsi:nil="false">x</strictStr></doc>`,
			`<doc xmlns="urn:f3" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><plainNil xsi:nil="true"> </plainNil></doc>`,
			`<doc xmlns="urn:f3"><absPlain>nope</absPlain></doc>`,
			`<doc xmlns="urn:f3" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><colorNil xsi:nil="true">red</colorNil></doc>`,
		}
		expect_xml_batch(t, c, ok_cases, bad_cases)
	}

	// 6. Bug #4: Nested choice failing arm + `.Held` child ID isolation + attribute `xs:ID` inside failing choice arm.
	{
		d: rules.Description
		rules.description_set_allocator(&d, ta)
		defer rules.description_destroy(&d)

		str_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1})
		int_n := mk_node(&d, {kinds = {.String}, rules = {pattern = "^[0-9]+$"}, array = -1, object = -1})
		id_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1, xml_id_role = .Id})
		ref_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1, xml_id_role = .Idref})
		id_attr_blk := mk_id_attr_blk(&d, id_n, ta)

		// Held inner choice inside arm1: `sub` is `oneOf` [{@id: ID, n: int}, {@id: ID, w: str}].
		held_a := mk_obj(&d, {{name = "n", node = int_n, required = true}}, ta, id_attr_blk)
		held_b := mk_obj(&d, {{name = "w", node = str_n, required = true}}, ta, id_attr_blk)
		held_ids := make([]rules.Node_Index, 2, ta)
		held_ids[0], held_ids[1] = held_a, held_b
		held_sub := mk_node(&d, {kinds = {.Object}, one_of = held_ids, array = -1, object = -1})

		// Outer factored choice (`anyOf` -> `!direct_errors`) on `<outer>`:
		// - Arm 1: attribute `@id` (`xs:ID`), held `sub`, PLUS required `req` (failing when `<req>` missing -> rolls back BOTH `@id` and `sub`'s `@id`!).
		//   Also tests when `sub` passes Arm 1 (`w`) and fails its inner alternative (`n`) without clobbering `outer`'s own `@id`.
		// - Arm 2: `<fallback>` (`xs:string`) with NO `@id`.
		outer_arm1 := mk_obj(&d, {
			{name = "sub", node = held_sub, required = true},
			{name = "req", node = str_n, required = true},
		}, ta, id_attr_blk)
		outer_arm2 := mk_obj(&d, {
			{name = "fallback", node = id_n, required = true},
		}, ta)
		any_ids := make([]rules.Node_Index, 2, ta)
		any_ids[0], any_ids[1] = outer_arm1, outer_arm2
		outer_n := mk_node(&d, {kinds = {.Object}, any_of = any_ids, array = -1, object = -1})

		doc_inner := mk_obj(&d, {
			{name = "outer", node = outer_n, required = true},
			{name = "other_id", node = id_n},
			{name = "ref", node = ref_n},
		}, ta)
		d.root = mk_obj(&d, {{name = "doc", node = doc_inner, required = true}}, ta)

		plan, perr := check.compile(&d, allocator = ta)
		testing.expect_value(t, perr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		cp := Compiled{plan = plan}
		// Case A: Outer arm1 passes (`id="o1"` attr + `sub` `@id="s1"` via `held_b`, after `held_a` tried & rolled back!), plus `fallback` absent; `<ref>o1</ref>` & `other_id="ok"`.
		expect_xml(t, &cp, `<doc><outer id="o1"><sub id="s1"><w>hi</w></sub><req>1</req></outer><ref>o1</ref></doc>`, true, allocator = ta)
		// Case B: Outer arm1's `@id="o1"` MUST NOT be clobbered when `sub` settles `held_a` failing before `held_b`, so `<other_id>o1</other_id>` detects duplicate `"o1"`!
		expect_xml(t, &cp, `<doc><outer id="o1"><sub id="s1"><w>hi</w></sub><req>1</req></outer><other_id>o1</other_id></doc>`, false, allocator = ta)
		// Case C: Outer arm1's `id="fail1"` + `sub` `id="sub1"` FAIL because `<req/>` is missing; outer arm2 (`<fallback>fail1</fallback>`) WINS cleanly because `fail1` from failing arm1 was rolled back!
		expect_xml(t, &cp, `<doc><outer id="fail1"><sub id="sub1"><w>hi</w></sub><fallback>fail1</fallback></outer><ref>fail1</ref></doc>`, true, allocator = ta)
		// Case D: From Case C, `sub1` from failing arm1 MUST NOT be committed, so `<ref>sub1</ref>` fails!
		expect_xml(t, &cp, `<doc><outer id="fail1"><sub id="sub1"><w>hi</w></sub><fallback>f2</fallback></outer><ref>sub1</ref></doc>`, false, allocator = ta)
	}

	// 7. Element-first `xs:ID` inside `.Held` `allOf` with zero prior attributes (`xml_state == nil` at floor enter).
	{
		d: rules.Description
		rules.description_set_allocator(&d, ta)
		defer rules.description_destroy(&d)

		str_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1})
		id_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1, xml_id_role = .Id})
		ref_n := mk_node(&d, {kinds = {.String}, array = -1, object = -1, xml_id_role = .Idref})

		arm1 := mk_obj(&d, {{name = "eid", node = id_n, required = true}}, ta)
		arm2 := mk_obj(&d, {{name = "eid", node = id_n, required = true}, {name = "v", node = str_n, required = true}}, ta)
		all_ids := make([]rules.Node_Index, 2, ta)
		all_ids[0], all_ids[1] = arm1, arm2
		item_n := mk_node(&d, {kinds = {.Object}, all_of = all_ids, array = -1, object = -1})

		arr_idx := i32(len(d.arrays))
		append(&d.arrays, rules.Array{items = item_n})
		items_arr := mk_node(&d, {kinds = {.Array}, array = arr_idx, object = -1})

		doc_inner := mk_obj(&d, {
			{name = "item", node = items_arr, required = true},
			{name = "ref", node = ref_n},
		}, ta)
		d.root = mk_obj(&d, {{name = "doc", node = doc_inner, required = true}}, ta)

		plan, perr := check.compile(&d, allocator = ta)
		testing.expect_value(t, perr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		ok_xml := `<doc><item><eid>e1</eid><v>10</v></item><item><eid>e2</eid><v>20</v></item><ref>e1</ref></doc>`
		ro := xml.check(transmute([]u8)ok_xml, &plan, allocator = ta)
		testing.expectf(t, ro.valid, "element-first allOf expected valid (err=%v exp=%q)", ro.err.kind, ro.err.expected)
		check.result_destroy(&ro)

		dup_xml := `<doc><item><eid>e1</eid><v>10</v></item><item><eid>e1</eid><v>20</v></item></doc>`
		rd := xml.check(transmute([]u8)dup_xml, &plan, allocator = ta)
		testing.expect(t, !rd.valid)
		check.result_destroy(&rd)
	}

	// B082 C2: strict <xs:any> wildcard inside factored object with non-nil empty class0.
	{
		c2_xsd := wrap_xsd(`
			<xs:element name="r"><xs:complexType><xs:sequence>
				<xs:element name="a" type="xs:string"/>
				<xs:any processContents="strict" minOccurs="0"/>
			</xs:sequence></xs:complexType></xs:element>
			<xs:element name="k" type="xs:integer"/>`)
		defer delete(c2_xsd)
		c2 := must_compile_xsd(t, c2_xsd)
		defer destroy(c2)
		expect_xml_batch(t, c2, {`<r><a/><k>1</k></r>`}, {`<r><a/><k>bad</k></r>`, `<r><a/><unknown/></r>`})
	}

	// B083 C1: XSD ID/IDREF and decimal restricted by enumeration must still reject duplicates, dangling refs, and `1e0` in factored objects.
	{
		c1_xsd := wrap_xsd(`
			<xs:simpleType name="IdE"><xs:restriction base="xs:ID"><xs:enumeration value="x"/></xs:restriction></xs:simpleType>
			<xs:simpleType name="RefE"><xs:restriction base="xs:IDREF"><xs:enumeration value="x"/></xs:restriction></xs:simpleType>
			<xs:simpleType name="DecE"><xs:restriction base="xs:decimal"><xs:enumeration value="1"/></xs:restriction></xs:simpleType>
			<xs:element name="r"><xs:complexType><xs:all>
				<xs:element name="a" type="IdE" minOccurs="0"/>
				<xs:element name="b" type="IdE" minOccurs="0"/>
				<xs:element name="c" type="RefE" minOccurs="0"/>
				<xs:element name="d" type="DecE" minOccurs="0"/>
			</xs:all></xs:complexType></xs:element>`)
		defer delete(c1_xsd)
		c1 := must_compile_xsd(t, c1_xsd)
		defer destroy(c1)
		expect_xml_batch(t, c1, {`<r><a>x</a><c>x</c><d>1</d></r>`}, {`<r><a>x</a><b>x</b></r>`, `<r><c>x</c></r>`, `<r><d>1e0</d></r>`})
	}
	// G301-F02: plain `xs:string` schema under `dups = .Refuse` validates normally (does not fail with `.Unsupported`).
	{
		g_xsd := wrap_xsd(`<xs:element name="root" type="xs:string"/>`)
		defer delete(g_xsd)
		gc := must_compile_xsd(t, g_xsd); defer destroy(gc)
		rg_ok := xml.check(transmute([]u8)string(`<root>hello</root>`), &gc.plan, opts = {dups = .Refuse})
		defer check.result_destroy(&rg_ok)
		testing.expectf(t, rg_ok.valid, "plain xs:string refuse valid=%v err=%v", rg_ok.valid, rg_ok.err.kind)
		rg_bad := xml.check(transmute([]u8)string(`<root><bad/></root>`), &gc.plan, opts = {dups = .Refuse})
		defer check.result_destroy(&rg_bad)
		testing.expect(t, !rg_bad.valid && rg_bad.err.kind != .Unsupported)
	}
	// B085 C5: XML choice container type error under `dups = .Refuse` keeps XML namespace scope intact.
	{
		c5_xsd := wrap_xsd(`<xs:element name="r"><xs:complexType><xs:choice>
			<xs:element name="a" type="xs:string"/>
			<xs:element name="b" type="xs:integer"/>
		</xs:choice></xs:complexType></xs:element>`)
		defer delete(c5_xsd)
		c5 := must_compile_xsd(t, c5_xsd); defer destroy(c5)
		rc5 := xml.check(transmute([]u8)string(`<r><a xmlns:p="urn:t"><p:x/></a></r>`), &c5.plan, opts = {dups = .Refuse})
		defer check.result_destroy(&rc5)
		testing.expect(t, !rc5.valid)
	}
	// B087 BUG-1 (UAF on repeated wildcard .Array) + BUG-10 (.Array wildcard in .Group) + BUG-13 (strictest processContents).
	{
		w_xsd := wrap_xsd(`<xs:element name="r"><xs:complexType><xs:sequence>
			<xs:any namespace="##other" processContents="skip" minOccurs="0" maxOccurs="unbounded"/>
		</xs:sequence></xs:complexType></xs:element>`)
		defer delete(w_xsd)
		wc := must_compile_xsd(t, w_xsd); defer destroy(wc)
		expect_xml_batch(t, wc, {`<r xmlns:p="urn:o"><p:a>1</p:a><p:a>2</p:a><p:x>3</p:x><p:x>4</p:x></r>`}, {`<r><bad/></r>`})
		wd, werr := xml.build(transmute([]u8)string(`<r xmlns:p="urn:o"><p:a>1</p:a><p:a>2</p:a></r>`)); defer tape.destroy(&wd)
		testing.expect_value(t, werr, nil)
		rw := check.check_document(&wd, &wc.plan, {dups = .Last}); defer check.result_destroy(&rw)
		testing.expect(t, rw.valid)
	}
	// B087 BUG-2 (G303-F01): named + `xs:any skip` overlap preserves wildcard continuation.
	{
		d2: rules.Description; d2.allocator = context.allocator; defer rules.description_destroy(&d2)
		any_s := mk_node(&d2, {kinds = rules.EVERY_KIND, array = -1, object = -1})
		r_m := make([]rules.Member, 2); r_m[0] = {name = "a", node = any_s}; r_m[1] = {name = "b", node = any_s}
		r_obj_idx := i32(len(d2.objects))
		append(&d2.objects, rules.Object{members = r_m, additional = any_s, keys = rules.NONE})
		r_node := mk_node(&d2, {kinds = {.Object}, object = r_obj_idx, array = -1})
		root_m := make([]rules.Member, 1); root_m[0] = {name = "r", node = r_node, required = true}
		root_obj_idx := i32(len(d2.objects))
		append(&d2.objects, rules.Object{members = root_m, additional = rules.NONE, keys = rules.NONE})
		d2.root = mk_node(&d2, {kinds = {.Object}, object = root_obj_idx, array = -1})
		pts := make([]rules.Xml_Particle, 4)
		pts[0] = {name = "a", min_occ = 1, max_occ = 1, follow_mask = 1 << 1}
		pts[1] = {name = "a", min_occ = 1, max_occ = 1, follow_mask = 1 << 3}
		pts[2] = {is_any = true, wildcard = {ns_rule = .Any, process = .Skip}, follow_mask = 1 << 3}
		pts[3] = {name = "b", min_occ = 1, max_occ = 1}
		cms := make([]rules.Xml_Content_Model, 1)
		cms[0] = {object = r_obj_idx, particles = pts, first_mask = (1 << 0) | (1 << 2), accept_mask = 1 << 3}
		d2.ext = rules.Xml_Schema_Ext{content_models = cms}
		p2, p2err := check.compile(&d2); defer check.plan_destroy(&p2)
		testing.expect_value(t, p2err.kind, check.Error_Kind.None)
		rb2 := xml.check(transmute([]u8)string(`<r><a>1</a><b>2</b></r>`), &p2); defer check.result_destroy(&rb2)
		testing.expectf(t, rb2.valid, "BUG-2 valid=%v err=%v kw=%q exp=%q loc=%q", rb2.valid, rb2.err.kind, rb2.err.keyword, rb2.err.expected, rb2.err.keyword_location)
		rb2_ok2 := xml.check(transmute([]u8)string(`<r><a>1</a><a>2</a><b>3</b></r>`), &p2); defer check.result_destroy(&rb2_ok2)
		testing.expectf(t, rb2_ok2.valid, "BUG-2 ok2 valid=%v err=%v", rb2_ok2.valid, rb2_ok2.err.kind)
		rb2_bad := xml.check(transmute([]u8)string(`<r><a>1</a><c>2</c></r>`), &p2); defer check.result_destroy(&rb2_bad)
		testing.expect(t, !rb2_bad.valid)
	}
	// B087 BUG-3: unqualified nested child inside `subcheck_node` (`xsi:type`).
	{
		b3_xsd := `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:t" elementFormDefault="unqualified">
			<xs:complexType name="Base"><xs:sequence><xs:element name="x" type="xs:string"/></xs:sequence></xs:complexType>
			<xs:complexType name="Sub"><xs:complexContent><xs:extension base="Base"><xs:sequence><xs:element name="y" type="xs:string"/></xs:sequence></xs:extension></xs:complexContent></xs:complexType>
			<xs:element name="r" type="Base"/>
		</xs:schema>`
		b3 := must_compile_xsd(t, b3_xsd); defer destroy(b3)
		expect_xml_batch(t, b3, {`<r xmlns="urn:t" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="Sub"><x xmlns="">1</x><y xmlns="">2</y></r>`}, nil)
	}
	// B087 BUG-4 (factored IDREF kw path) + BUG-5 (buffering_choice ID parity) + BUG-11 (XML whitespace `\u00a0`).
	{
		b4_xsd := wrap_xsd(`<xs:element name="r"><xs:complexType><xs:all>
			<xs:element name="id" type="xs:ID" minOccurs="0"/>
			<xs:element name="ref" type="xs:IDREF" minOccurs="0"/>
			<xs:element name="refs" type="xs:IDREFS" minOccurs="0"/>
			<xs:element name="opt" type="xs:string" nillable="true" minOccurs="0"/>
		</xs:all></xs:complexType></xs:element>`)
		defer delete(b4_xsd)
		b4 := must_compile_xsd(t, b4_xsd); defer destroy(b4)
		s4: check.Sink; check.sink_init(&s4); defer check.sink_destroy(&s4)
		r4 := xml.check(transmute([]u8)string(`<r><ref>missing</ref></r>`), &b4.plan, sink = &s4); defer check.result_destroy(&r4)
		testing.expect(t, !r4.valid && len(s4.entries) == 1 && s4.entries[0].kind == .Foreign_Key)
		// `\u00a0` is NOT XML whitespace in `xsi:nil` or `IDREFS`.
		rn := xml.check(transmute([]u8)string(`<r xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><opt xsi:nil="` + "\u00a0" + `true"/></r>`), &b4.plan)
		defer check.result_destroy(&rn)
		testing.expect(t, !rn.valid)
		rr := xml.check(transmute([]u8)string(`<r><id>a</id><refs>a` + "\u00a0" + `a</refs></r>`), &b4.plan)
		defer check.result_destroy(&rr)
		testing.expect(t, !rr.valid)
	}
	// B087 BUG-6 (dup expanded attr, unknown xsi:*, prefixed attr kw path) + BUG-7 (foreign-ns prefix in .Group) + BUG-9 (nilled xsi:type extra attr).
	{
		b6_xsd := `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:t" elementFormDefault="qualified">
			<xs:element name="r"><xs:complexType>
				<xs:sequence>
					<xs:element name="a" type="xs:string" minOccurs="0"/>
					<xs:any namespace="##other" processContents="skip" minOccurs="0"/>
				</xs:sequence>
				<xs:attribute name="foo" type="xs:string"/>
			</xs:complexType></xs:element>
		</xs:schema>`
		b6 := must_compile_xsd(t, b6_xsd); defer destroy(b6)
		expect_xml_batch(t, b6,
			{`<r xmlns="urn:t" xmlns:p="urn:o"><p:a>ok</p:a></r>`},
			{
				`<r xmlns="urn:t" xmlns:t="urn:t" foo="1" t:foo="2"/>`,
				`<r xmlns="urn:t" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:bogus="1"/>`,
			},
		)
	}
	// B087 BUG-9: nilled `xsi:type` simple type rejects extra attrs on closed element.
	{
		b9_xsd := wrap_xsd(`<xs:element name="r"><xs:complexType><xs:sequence>
			<xs:element name="v" type="xs:anySimpleType" nillable="true"/>
		</xs:sequence></xs:complexType></xs:element>`)
		defer delete(b9_xsd)
		b9 := must_compile_xsd(t, b9_xsd); defer destroy(b9)
		rb9 := xml.check(transmute([]u8)string(`<r xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xs="http://www.w3.org/2001/XMLSchema"><v xsi:type="xs:int" xsi:nil="true" bogus="1"/></r>`), &b9.plan)
		defer check.result_destroy(&rb9)
		testing.expect(t, !rb9.valid)
	}
}
