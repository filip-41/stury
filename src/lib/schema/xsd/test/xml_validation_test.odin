package xsd_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/xml"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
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
		},
		{
			root = "root",
			body = `<xs:sequence><xs:element name="a" type="xs:string"/><xs:any minOccurs="0" maxOccurs="1" processContents="lax"/></xs:sequence>`,
			ok_xml = {`<root><a/><x/></root>`},
			bad_xml = {`<root><a/><x/><x/></root>`},
			arrays_schema = true,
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
