package xsd_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"
import "stury:testkit/util"
import "stury:formats/xml"

@(test)
xsd_xml_zero_flag_scalars_attributes_and_repeated_elements :: proc(t: ^testing.T) {
	util.deadline(t)

	c := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:simpleType name="Currency">
			<xs:restriction base="xs:string">
				<xs:enumeration value="USD"/>
				<xs:enumeration value="EUR"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:simpleType name="TagKind">
			<xs:union memberTypes="xs:integer Currency"/>
		</xs:simpleType>
		<xs:attributeGroup name="ItemAttrs">
			<xs:attribute name="sku" use="required">
				<xs:simpleType>
					<xs:restriction base="xs:string">
						<xs:pattern value="[A-Z][0-9]+"/>
					</xs:restriction>
				</xs:simpleType>
			</xs:attribute>
		</xs:attributeGroup>
		<xs:element name="invoice">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="count" type="xs:integer"/>
					<xs:element name="price">
						<xs:complexType>
							<xs:simpleContent>
								<xs:extension base="xs:decimal">
									<xs:attribute name="currency" type="Currency" use="required"/>
								</xs:extension>
							</xs:simpleContent>
						</xs:complexType>
					</xs:element>
					<xs:element name="active" type="xs:boolean"/>
					<xs:element name="zip">
						<xs:simpleType>
							<xs:restriction base="xs:string">
								<xs:pattern value="[0-9]{5}"/>
							</xs:restriction>
						</xs:simpleType>
					</xs:element>
					<xs:element name="flag" type="xs:string"/>
					<xs:element name="item" minOccurs="1" maxOccurs="unbounded">
						<xs:complexType>
							<xs:simpleContent>
								<xs:extension base="xs:string">
									<xs:attributeGroup ref="ItemAttrs"/>
								</xs:extension>
							</xs:simpleContent>
						</xs:complexType>
					</xs:element>
					<xs:element name="badge" minOccurs="0">
						<xs:complexType>
							<xs:attribute name="code" type="xs:string" use="required"/>
						</xs:complexType>
					</xs:element>
					<xs:element name="meta" minOccurs="0">
						<xs:complexType>
							<xs:anyAttribute processContents="lax"/>
						</xs:complexType>
					</xs:element>
					<xs:element name="note" nillable="true" minOccurs="0">
						<xs:complexType>
							<xs:simpleContent>
								<xs:extension base="xs:string">
									<xs:attribute name="lang" type="xs:string" use="required"/>
								</xs:extension>
							</xs:simpleContent>
						</xs:complexType>
					</xs:element>
					<xs:element name="tag" minOccurs="0">
						<xs:complexType>
							<xs:attribute name="kind" type="TagKind" use="required"/>
						</xs:complexType>
					</xs:element>
					<xs:element name="link" type="xs:anyURI" minOccurs="0"/>
				</xs:sequence>
				<xs:attribute name="id" use="required">
					<xs:simpleType>
						<xs:restriction base="xs:string">
							<xs:pattern value="INV-[0-9]+"/>
						</xs:restriction>
					</xs:simpleType>
				</xs:attribute>
				<xs:attribute name="version" type="xs:string" fixed="1.0"/>
				<xs:attribute name="legacy" type="xs:string" use="prohibited"/>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c)

	// Valid zero-flag XML (single `<item>`, typed scalars `+5`, `.5`, `1`, numeric string `<zip>01234</zip>`, boolean-looking string `<flag>true</flag>`).
	expect_xml(t, c, `<invoice id="INV-1" version="1.0">
		<count>+5</count>
		<price currency="USD">19.99</price>
		<active>true</active>
		<zip>01234</zip>
		<flag>true</flag>
		<item sku="A1">Widget</item>
		<badge code="OK"/>
		<meta foo="bar" baz="123"/>
		<note xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:nil="true" lang="en"/>
		<tag kind="USD"/>
		<link>https://example.com/inv/1</link>
	</invoice>`, true)

	// Valid zero-flag XML with repeated `<item>`, whitespace-padded scalars, `0`/`1` booleans, `.5` decimal, empty `<flag/>`, integer union attr.
	expect_xml(t, c, `<invoice id="INV-42">
		<count>  -12  </count>
		<price currency="EUR">.5</price>
		<active>1</active>
		<zip>90210</zip>
		<flag/>
		<item sku="A1">One</item>
		<item sku="B22">Two</item>
		<tag kind="7"/>
	</invoice>`, true)

	// Valid `0` boolean & trailing dot decimal `5.`.
	expect_xml(t, c, `<invoice id="INV-9"><count>0</count><price currency="USD">5.</price><active>0</active><zip>12345</zip><flag>null</flag><item sku="Z9">x</item></invoice>`, true)

	// Scalar validation failures (without `--infer`).
	expect_xml(t, c, `<invoice id="INV-1"><count>12.5</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>abc</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="USD">not-a-num</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>TRUE</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>yes</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>1234</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item><link>http://bad uri with spaces</link></invoice>`, false)

	// Attribute validation failures (required, pattern, enum, fixed, prohibited, undeclared, repeated 2nd item, empty badge, nillable note, scalar element, union attr).
	expect_xml(t, c, `<invoice><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="BAD"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1" version="2.0"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1" legacy="x"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1" extra="1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count extra="1">1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price>10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="JPY">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">One</item><item sku="bad">Two</item></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">One</item><badge/></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">One</item><note xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:nil="true"/></invoice>`, false)
	expect_xml(t, c, `<invoice id="INV-1"><count>1</count><price currency="USD">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">One</item><tag kind="JPY"/></invoice>`, false)

	// Verify attribute error path reports `@currency` in sink.
	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	rs := xml.check(transmute([]u8)string(`<invoice id="INV-1"><count>1</count><price currency="JPY">10</price><active>true</active><zip>12345</zip><flag>ok</flag><item sku="A1">x</item></invoice>`), &c.plan, sink = &sink)
	defer check.result_destroy(&rs)
	testing.expect(t, !rs.valid)
	found_attr_path := false
	for e in sink.entries {
		if strings.contains(e.instance_location, "@currency") {
			found_attr_path = true
		}
	}
	testing.expectf(t, found_attr_path, "expected @currency in sink entries, got %v", sink.entries)
}

@(test)
dtd_xml_native_attributes_empty_any_and_pcdata :: proc(t: ^testing.T) {
	util.deadline(t)

	c := must_compile_dtd(t, `
	<!ELEMENT doc (img, title, note*, raw?)>
	<!ATTLIST doc version CDATA #FIXED "2" id ID #REQUIRED>
	<!ELEMENT img EMPTY>
	<!ATTLIST img src CDATA #REQUIRED alt CDATA #IMPLIED>
	<!ELEMENT title (#PCDATA)>
	<!ATTLIST title lang (en|de|no) "en">
	<!ELEMENT note (#PCDATA)>
	<!ATTLIST note tag NMTOKEN #REQUIRED>
	<!ELEMENT raw ANY>
	<!ATTLIST raw mode (strict|loose) #IMPLIED>
	`)
	defer destroy(c)

	expect_xml(t, c, `<doc id="d1" version="2"><img src="a.png"/><title lang="no">Hei</title><note tag="v1">first</note><note tag="v2">second</note><raw mode="strict"><anything/></raw></doc>`, true)
	expect_xml(t, c, `<doc id="d2" xmlns:x="urn:x"><img src="a.png" alt="logo"/><title>Hello</title></doc>`, true)
	// Missing required attr on root, EMPTY img, repeated note.
	expect_xml(t, c, `<doc><img src="a.png"/><title>Hello</title></doc>`, false)
	expect_xml(t, c, `<doc id="d1"><img/><title>Hello</title></doc>`, false)
	expect_xml(t, c, `<doc id="d1"><img src="a.png"/><title>Hello</title><note tag="v1">ok</note><note>missing</note></doc>`, false)
	// Invalid fixed/enum/NMTOKEN/undeclared attributes.
	expect_xml(t, c, `<doc id="d1" version="3"><img src="a.png"/><title>Hello</title></doc>`, false)
	expect_xml(t, c, `<doc id="d1"><img src="a.png"/><title lang="fr">Bonjour</title></doc>`, false)
	expect_xml(t, c, `<doc id="d1"><img src="a.png"/><title>Hello</title><note tag="bad space">x</note></doc>`, false)
	expect_xml(t, c, `<doc id="d1"><img src="a.png" bogus="1"/><title>Hello</title></doc>`, false)
	expect_xml(t, c, `<doc id="d1"><img src="a.png"/><title>Hello</title><raw mode="invalid"/></doc>`, false)
	expect_xml(t, c, `<doc id="d1"><img src="a.png"/><title>Hello</title><raw extra="1"/></doc>`, false)
}

@(test)
xsd_target_namespace_prefixed_and_mismatched_xml :: proc(t: ^testing.T) {
	util.deadline(t)

	c := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
	           targetNamespace="urn:example:order"
	           elementFormDefault="qualified">
		<xs:element name="order">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="id" type="xs:positiveInteger"/>
					<xs:element name="item" type="xs:string" minOccurs="1" maxOccurs="unbounded"/>
				</xs:sequence>
				<xs:attribute name="code" type="xs:string" use="required"/>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c)

	// Default namespace, single prefix, repeated prefixed element, and nested rebinding.
	expect_xml(t, c, `<order xmlns="urn:example:order" code="A"><id>7</id><item>x</item></order>`, true)
	expect_xml(t, c, `<ns:order xmlns:ns="urn:example:order" code="A"><ns:id>7</ns:id><ns:item>a</ns:item><ns:item>b</ns:item></ns:order>`, true)
	expect_xml(t, c, `<a:order xmlns:a="urn:example:order" code="A"><b:id xmlns:b="urn:example:order">7</b:id><a:item>only</a:item></a:order>`, true)

	// Wrong or missing namespace must be rejected.
	expect_xml(t, c, `<order xmlns="urn:wrong" code="A"><id>7</id><item>x</item></order>`, false)
	expect_xml(t, c, `<ns:order xmlns:ns="urn:wrong" code="A"><ns:id>7</ns:id><ns:item>x</ns:item></ns:order>`, false)
	expect_xml(t, c, `<order code="A"><id>7</id><item>x</item></order>`, false)
	// Wrong child namespace on prefixed element.
	expect_xml(t, c, `<ns:order xmlns:ns="urn:example:order" xmlns:bad="urn:wrong" code="A"><bad:id>7</bad:id><ns:item>x</ns:item></ns:order>`, false)
	// Missing required attribute on prefixed element.
	expect_xml(t, c, `<ns:order xmlns:ns="urn:example:order"><ns:id>7</ns:id><ns:item>x</ns:item></ns:order>`, false)
}

@(test)
xsd_and_dtd_attribute_compat_compare_and_witness :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Adding a required attribute breaks backward compatibility (`old_in_new == .No` with witness).
	{
		v1 := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="order"><xs:complexType><xs:sequence><xs:element name="id" type="xs:integer"/></xs:sequence><xs:attribute name="currency" type="xs:string"/></xs:complexType></xs:element></xs:schema>`)
		v2 := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="order"><xs:complexType><xs:sequence><xs:element name="id" type="xs:integer"/></xs:sequence><xs:attribute name="currency" type="xs:string" use="required"/></xs:complexType></xs:element></xs:schema>`)
		defer destroy(v1)
		defer destroy(v2)

		cmp, err := schema.compare(&v1.description, &v2.description)
		testing.expect_value(t, err, nil)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, cmp.old_in_new.verdict, schema.Verdict.No)
		testing.expect(t, len(cmp.old_in_new.witness.nodes) > 0, "expected attribute counterexample witness")
		testing.expect_value(t, cmp.new_in_old.verdict, schema.Verdict.Yes)
	}

	// 2. Adding an optional attribute is backward compatible (`old_in_new == .Yes`, `new_in_old == .No`).
	{
		v1 := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="order"><xs:complexType><xs:sequence><xs:element name="id" type="xs:integer"/></xs:sequence></xs:complexType></xs:element></xs:schema>`)
		v2 := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="order"><xs:complexType><xs:sequence><xs:element name="id" type="xs:integer"/></xs:sequence><xs:attribute name="note" type="xs:string"/></xs:complexType></xs:element></xs:schema>`)
		defer destroy(v1)
		defer destroy(v2)

		cmp, err := schema.compare(&v1.description, &v2.description)
		testing.expect_value(t, err, nil)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, cmp.old_in_new.verdict, schema.Verdict.Yes)
		testing.expect_value(t, cmp.new_in_old.verdict, schema.Verdict.No)
	}

	// 3. Narrowing attribute enum on a scalar (`xs:simpleContent`) element breaks backward compat!
	{
		v1 := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="price"><xs:complexType><xs:simpleContent><xs:extension base="xs:decimal"><xs:attribute name="currency" use="required"><xs:simpleType><xs:restriction base="xs:string"><xs:enumeration value="USD"/><xs:enumeration value="EUR"/></xs:restriction></xs:simpleType></xs:attribute></xs:extension></xs:simpleContent></xs:complexType></xs:element></xs:schema>`)
		v2 := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="price"><xs:complexType><xs:simpleContent><xs:extension base="xs:decimal"><xs:attribute name="currency" use="required"><xs:simpleType><xs:restriction base="xs:string"><xs:enumeration value="USD"/></xs:restriction></xs:simpleType></xs:attribute></xs:extension></xs:simpleContent></xs:complexType></xs:element></xs:schema>`)
		defer destroy(v1)
		defer destroy(v2)

		cmp, err := schema.compare(&v1.description, &v2.description)
		testing.expect_value(t, err, nil)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, cmp.old_in_new.verdict, schema.Verdict.No)
		testing.expect(t, len(cmp.old_in_new.witness.nodes) > 0)
		testing.expect_value(t, cmp.new_in_old.verdict, schema.Verdict.Yes)
	}

	// 4. Prohibiting an attribute or removing `xs:anyAttribute` breaks backward compat.
	{
		v1 := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="box"><xs:complexType><xs:anyAttribute processContents="lax"/></xs:complexType></xs:element></xs:schema>`)
		v2 := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="box"><xs:complexType><xs:attribute name="a" type="xs:string"/></xs:complexType></xs:element></xs:schema>`)
		defer destroy(v1)
		defer destroy(v2)

		cmp, err := schema.compare(&v1.description, &v2.description)
		testing.expect_value(t, err, nil)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, cmp.old_in_new.verdict, schema.Verdict.No)
		testing.expect_value(t, cmp.new_in_old.verdict, schema.Verdict.Yes)
	}

	// 5. DTD `#IMPLIED` -> `#REQUIRED` attribute change breaks backward compat.
	{
		d1 := must_compile_dtd(t, "<!ELEMENT item (#PCDATA)>\n<!ATTLIST item kind (a|b) #IMPLIED>\n")
		d2 := must_compile_dtd(t, "<!ELEMENT item (#PCDATA)>\n<!ATTLIST item kind (a|b) #REQUIRED>\n")
		defer destroy(d1)
		defer destroy(d2)

		cmp, err := schema.compare(&d1.description, &d2.description)
		testing.expect_value(t, err, nil)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, cmp.old_in_new.verdict, schema.Verdict.No)
		testing.expect_value(t, cmp.new_in_old.verdict, schema.Verdict.Yes)
	}
}

@(test)
xsd_regex_dot_newlines_and_repeat_cap :: proc(t: ^testing.T) {
	util.deadline(t)

	// XSD `.` matches everything except `\r` and `\n` (and DOES match Unicode U+2028/U+2029!).
	expect_pattern(t, `a.b`,
		{`{"v":"axb"}`, "{\"v\":\"a\u2028b\"}", "{\"v\":\"a\u2029b\"}"},
		{`{"v":"a\nb"}`, `{"v":"a\rb"}`},
	)

	// Quantifiers >= 100,000 fail eagerly with `.Bad_Facet` during `compile_xsd` (never leaking into `check.compile`).
	expect_pattern_error(t, `a{100000}`, .Bad_Facet)
	expect_pattern_error(t, `a{1,100000}`, .Bad_Facet)
	expect_pattern_error(t, `a{0,999999}`, .Bad_Facet)
}

@(test)
xsd_xml_typed_attributes_all_datatypes_and_facets :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Minimal required `xs:integer` attribute on an empty element (external repro).
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="note">
				<xs:complexType>
					<xs:attribute name="id" type="xs:integer" use="required"/>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)

		expect_xml(t, c, `<note id="1"/>`, true)
		expect_xml(t, c, `<note id="+5"/>`, true)
		expect_xml(t, c, `<note id="-7"/>`, true)
		expect_xml(t, c, `<note id=" 42 "/>`, true)
		expect_xml(t, c, `<note id="abc"/>`, false)
		expect_xml(t, c, `<note id="1.5"/>`, false)
		expect_xml(t, c, `<note/>`, false)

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

	// 2. Full matrix of XSD attribute types and facets (`int`, `integer` range/enum/fixed, `decimal`, `double`, `float`, `boolean`, `date`, `dateTime`, `string` + `pattern`).
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="rec">
				<xs:complexType>
					<xs:attribute name="i32" type="xs:int"/>
					<xs:attribute name="dec" type="xs:decimal"/>
					<xs:attribute name="dbl" type="xs:double"/>
					<xs:attribute name="flt" type="xs:float"/>
					<xs:attribute name="ok" type="xs:boolean"/>
					<xs:attribute name="d" type="xs:date"/>
					<xs:attribute name="dt" type="xs:dateTime"/>
					<xs:attribute name="s" type="xs:string"/>
					<xs:attribute name="score">
						<xs:simpleType>
							<xs:restriction base="xs:integer">
								<xs:minInclusive value="1"/>
								<xs:maxInclusive value="100"/>
							</xs:restriction>
						</xs:simpleType>
					</xs:attribute>
					<xs:attribute name="tier">
						<xs:simpleType>
							<xs:restriction base="xs:integer">
								<xs:enumeration value="10"/>
								<xs:enumeration value="20"/>
								<xs:enumeration value="30"/>
							</xs:restriction>
						</xs:simpleType>
					</xs:attribute>
					<xs:attribute name="code">
						<xs:simpleType>
							<xs:restriction base="xs:string">
								<xs:pattern value="[A-Z]{2}-[0-9]+"/>
							</xs:restriction>
						</xs:simpleType>
					</xs:attribute>
					<xs:attribute name="ver" type="xs:integer" fixed="42"/>
					<xs:attribute name="enabled" type="xs:boolean" fixed="true"/>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)

		// Valid lexical variants for every datatype and facet.
		expect_xml(t, c, `<rec i32="-2147483648" dec="19.99" dbl="-1.5e-3" flt="2e4" ok="true" d="2026-12-04" dt="2026-12-04T10:20:30Z" s="" score="1" tier="10" code="AB-12" ver="42" enabled="true"/>`, true)
		expect_xml(t, c, `<rec i32="2147483647" dec=".5" dbl="5." flt="+0.25" ok="1" d="2026-12-04Z" dt="2026-12-04T10:20:30+02:00" s="123" score="100" tier="+20" code="ZZ-0" ver="+42" enabled="1"/>`, true)
		expect_xml(t, c, `<rec ok="0" dec="5."/>`, true)
		expect_xml(t, c, `<rec ok="false"/>`, true)
		expect_xml(t, c, `<rec d="2024-02-29" dt="2024-02-29T10:20:30Z"/>`, true)
		expect_xml(t, c, `<rec d="2000-02-29Z" dt="2000-02-29T10:20:30+02:00"/>`, true)

		// Invalid lexical values, out-of-range bounds, enum/pattern/fixed mismatches.
		expect_xml(t, c, `<rec i32="2147483648"/>`, false)
		expect_xml(t, c, `<rec i32="nope"/>`, false)
		expect_xml(t, c, `<rec dec="not-a-dec"/>`, false)
		expect_xml(t, c, `<rec dbl="xyz"/>`, false)
		expect_xml(t, c, `<rec flt="xyz"/>`, false)
		expect_xml(t, c, `<rec ok="yes"/>`, false)
		expect_xml(t, c, `<rec ok="2"/>`, false)
		expect_xml(t, c, `<rec ok="TRUE"/>`, false)
		expect_xml(t, c, `<rec d="2026-13-45"/>`, false)
		expect_xml(t, c, `<rec d="2025-02-29"/>`, false)
		expect_xml(t, c, `<rec d="1900-02-29"/>`, false)
		expect_xml(t, c, `<rec d="2026-04-31"/>`, false)
		expect_xml(t, c, `<rec dt="2025-02-29T10:20:30Z"/>`, false)
		expect_xml(t, c, `<rec d="not-a-date"/>`, false)
		expect_xml(t, c, `<rec dt="2026-12-04"/>`, false)
		expect_xml(t, c, `<rec score="0"/>`, false)
		expect_xml(t, c, `<rec score="999"/>`, false)
		expect_xml(t, c, `<rec score="abc"/>`, false)
		expect_xml(t, c, `<rec tier="15"/>`, false)
		expect_xml(t, c, `<rec code="ab-12"/>`, false)
		expect_xml(t, c, `<rec ver="43"/>`, false)
		expect_xml(t, c, `<rec enabled="false"/>`, false)
		expect_xml(t, c, `<rec enabled="0"/>`, false)
	}
}

@(test)
xsd_fail_closed_on_unsupported_constructs :: proc(t: ^testing.T) {
	util.deadline(t)

	cases := [?]string{
		// `xs:assert` inside complexType
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:sequence><xs:element name="a" type="xs:integer"/></xs:sequence><xs:assert test="false()"/></xs:complexType></xs:element></xs:schema>`,
		// `xs:assert` inside complexContent extension
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:complexType name="B"><xs:sequence><xs:element name="a" type="xs:string"/></xs:sequence></xs:complexType><xs:element name="r"><xs:complexType><xs:complexContent><xs:extension base="B"><xs:assert test="true()"/></xs:extension></xs:complexContent></xs:complexType></xs:element></xs:schema>`,
		// `xs:assertion` inside simpleType restriction
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:simpleType><xs:restriction base="xs:integer"><xs:assertion test="$value > 0"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`,
		// `xs:assertion` inside simpleContent restriction
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:complexType name="B"><xs:simpleContent><xs:extension base="xs:integer"/></xs:simpleContent></xs:complexType><xs:element name="r"><xs:complexType><xs:simpleContent><xs:restriction base="B"><xs:assertion test="$value > 0"/></xs:restriction></xs:simpleContent></xs:complexType></xs:element></xs:schema>`,
		// `xs:unique`, `xs:key`, `xs:keyref`, `xs:alternative` inside element
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:string"><xs:unique name="u"><xs:selector xpath="."/><xs:field xpath="@id"/></xs:unique></xs:element></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:string"><xs:key name="k"><xs:selector xpath="."/><xs:field xpath="@id"/></xs:key></xs:element></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:string"><xs:keyref name="kr" refer="k"><xs:selector xpath="."/><xs:field xpath="@id"/></xs:keyref></xs:element></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r" type="xs:string"><xs:alternative test="@v = 1" type="xs:integer"/></xs:element></xs:schema>`,
		// `substitutionGroup`, `openContent`, `defaultOpenContent`, `explicitTimezone`
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="base" type="xs:string"/><xs:element name="sub" type="xs:string" substitutionGroup="base"/></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:openContent mode="interleave"><xs:any/></xs:openContent><xs:sequence><xs:element name="a" type="xs:string"/></xs:sequence></xs:complexType></xs:element></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:defaultOpenContent mode="interleave"><xs:any/></xs:defaultOpenContent><xs:element name="r" type="xs:string"/></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:simpleType><xs:restriction base="xs:dateTime"><xs:explicitTimezone value="required"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:simpleContent><xs:restriction base="xs:dateTime"><xs:explicitTimezone value="required"/></xs:restriction></xs:simpleContent></xs:complexType></xs:element></xs:schema>`,
		// Non-flat bounded repetition exceeding 64 Glushkov NFA states: `(a, b){1,40}` = 80 states
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:sequence maxOccurs="40"><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:sequence></xs:complexType></xs:element></xs:schema>`,
	}

	for src in cases {
		e := xsd_compile_error(t, src)
		testing.expectf(t, e.kind == .Unsupported, "expected .Unsupported for %s, got %v (%q)", src, e.kind, e.message)
		xsd.error_destroy(&e)
	}
}

@(test)
xsd_sequence_and_all_child_order_enforcement :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Basic `<xs:sequence>` rejects swapped and interleaved elements.
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="root">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="a" type="xs:string" maxOccurs="unbounded"/>
						<xs:element name="b" type="xs:string"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)

		expect_xml(t, c, `<root><a/><b/></root>`, true)
		expect_xml(t, c, `<root><a/><a/><b/></root>`, true)
		expect_xml(t, c, `<root><b/><a/></root>`, false)
		expect_xml(t, c, `<root><a/><b/><a/></root>`, false)

		// Cloned description preserves content models and still rejects out-of-order XML.
		cloned, cerr := rules.clone_description(&c.description)
		testing.expect_value(t, cerr, nil)
		defer rules.description_destroy(&cloned)
		cplan, perr := check.compile(&cloned)
		testing.expect_value(t, perr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&cplan)
		ok_r := xml.check(transmute([]u8)string(`<root><a/><b/></root>`), &cplan)
		testing.expect(t, ok_r.valid)
		check.result_destroy(&ok_r)
		bad_r := xml.check(transmute([]u8)string(`<root><b/><a/></root>`), &cplan)
		testing.expect(t, !bad_r.valid)
		check.result_destroy(&bad_r)
	}

	// 2. Repeatable sequence `(a, b)+` enforces alternating pairs.
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="root">
				<xs:complexType>
					<xs:sequence maxOccurs="unbounded">
						<xs:element name="a" type="xs:string"/>
						<xs:element name="b" type="xs:string"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)

		expect_xml(t, c, `<root><a/><b/></root>`, true)
		expect_xml(t, c, `<root><a/><b/><a/><b/></root>`, true)
		expect_xml(t, c, `<root><b/><a/></root>`, false)
		expect_xml(t, c, `<root><a/><a/><b/><b/></root>`, false)
		expect_xml(t, c, `<root><a/><b/><a/></root>`, false)
	}

	// 3. Nested choice inside sequence `(a, (b | c)+, d?)` (factored object path!).
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="root">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="a" type="xs:string"/>
						<xs:choice maxOccurs="unbounded">
							<xs:element name="b" type="xs:string"/>
							<xs:element name="c" type="xs:string"/>
						</xs:choice>
						<xs:element name="d" type="xs:string" minOccurs="0"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)

		expect_xml(t, c, `<root><a/><b/></root>`, true)
		expect_xml(t, c, `<root><a/><c/><b/><d/></root>`, true)
		expect_xml(t, c, `<root><b/><a/></root>`, false)
		expect_xml(t, c, `<root><a/><d/><b/></root>`, false)
		expect_xml(t, c, `<root><a/><b/><d/><c/></root>`, false)
	}

	// 4. Mixed `xs:sequence` allows `#text` anywhere while enforcing element order.
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="root">
				<xs:complexType mixed="true">
					<xs:sequence>
						<xs:element name="a" type="xs:string"/>
						<xs:element name="b" type="xs:string"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)

		expect_xml(t, c, `<root>hi<a>1</a>mid<b>2</b>end</root>`, true)
		expect_xml(t, c, `<root>hi<b>2</b>mid<a>1</a>end</root>`, false)
	}

	// 5. `<xs:all>` remains unordered and accepts `<b/><a/>`.
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="root">
				<xs:complexType>
					<xs:all>
						<xs:element name="a" type="xs:string"/>
						<xs:element name="b" type="xs:string"/>
					</xs:all>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)

		expect_xml(t, c, `<root><a/><b/></root>`, true)
		expect_xml(t, c, `<root><b/><a/></root>`, true)
	}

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

		expect_xml(t, c, `<w><f0/><f10/><f50/><f79/></w>`, true)
		expect_xml(t, c, `<w><f0/><f50/><f10/><f79/></w>`, false)
		expect_xml(t, c, `<w><f79/><f0/></w>`, false)
	}

	// 7. Prefixed `targetNamespace` elements obey sequence order.
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:ex" elementFormDefault="qualified">
			<xs:element name="r">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="a" type="xs:string"/>
						<xs:element name="b" type="xs:string"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)

		expect_xml(t, c, `<ns:r xmlns:ns="urn:ex"><ns:a/><ns:b/></ns:r>`, true)
		expect_xml(t, c, `<ns:r xmlns:ns="urn:ex"><ns:b/><ns:a/></ns:r>`, false)
	}

	// 8. `schema.compare` does not falsely claim `.Yes` when sequence order changes or tightens.
	{
		s_ab := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:sequence><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:sequence></xs:complexType></xs:element></xs:schema>`)
		s_ba := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:sequence><xs:element name="b" type="xs:string"/><xs:element name="a" type="xs:string"/></xs:sequence></xs:complexType></xs:element></xs:schema>`)
		s_all := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:all><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:all></xs:complexType></xs:element></xs:schema>`)
		defer destroy(s_ab)
		defer destroy(s_ba)
		defer destroy(s_all)

		c1, e1 := schema.compare(&s_ab.description, &s_ba.description)
		testing.expect_value(t, e1, nil)
		defer schema.comparison_destroy(&c1)
		testing.expect(t, c1.old_in_new.verdict != .Yes)
		testing.expect(t, c1.new_in_old.verdict != .Yes)

		c2, e2 := schema.compare(&s_ab.description, &s_all.description)
		testing.expect_value(t, e2, nil)
		defer schema.comparison_destroy(&c2)
		testing.expect_value(t, c2.old_in_new.verdict, schema.Verdict.Yes)
		testing.expect(t, c2.new_in_old.verdict != .Yes)
	}

	// 9. `xs:any maxOccurs="1"` rejects repeated wildcard elements even after `apply_xml_arrays` + `dups = .All`.
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="root">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="a" type="xs:string"/>
						<xs:any minOccurs="0" maxOccurs="1" processContents="lax"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)

		expect_xml(t, c, `<root><a/><x/></root>`, true)
		expect_xml(t, c, `<root><a/><x/></root>`, true, arrays_schema = true)
		expect_xml(t, c, `<root><a/><x/><x/></root>`, false)
		expect_xml(t, c, `<root><a/><x/><x/></root>`, false, arrays_schema = true)
	}
}

@(test)
dtd_ordered_content_models_and_mixed_unordered :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Ordered DTD sequence `(to, from, body)` rejects out-of-order children.
	{
		c := must_compile_dtd(t, `
		<!ELEMENT note (to, from, body)>
		<!ELEMENT to (#PCDATA)>
		<!ELEMENT from (#PCDATA)>
		<!ELEMENT body (#PCDATA)>
		`)
		defer destroy(c)

		expect_xml(t, c, `<note><to>Alice</to><from>Bob</from><body>Hi</body></note>`, true)
		expect_xml(t, c, `<note><body>Hi</body><to>Alice</to><from>Bob</from></note>`, false)
		expect_xml(t, c, `<note><from>Bob</from><to>Alice</to><body>Hi</body></note>`, false)
	}

	// 2. Complex DTD `(a, (b | c)+, d?)` enforces order across nested repeatable choice.
	{
		c := must_compile_dtd(t, `
		<!ELEMENT doc (a, (b | c)+, d?)>
		<!ELEMENT a (#PCDATA)>
		<!ELEMENT b (#PCDATA)>
		<!ELEMENT c (#PCDATA)>
		<!ELEMENT d (#PCDATA)>
		`)
		defer destroy(c)

		expect_xml(t, c, `<doc><a/><b/></doc>`, true)
		expect_xml(t, c, `<doc><a/><c/><b/><c/><d/></doc>`, true)
		expect_xml(t, c, `<doc><b/><a/></doc>`, false)
		expect_xml(t, c, `<doc><a/><d/><b/></doc>`, false)
		expect_xml(t, c, `<doc><a/><b/><d/><c/></doc>`, false)
		expect_xml(t, c, `<doc><a/></doc>`, false)
	}

	// 3. Repeatable DTD sequence `(a, b)+` rejects grouped non-alternating order.
	{
		c := must_compile_dtd(t, `
		<!ELEMENT pair (a, b)+>
		<!ELEMENT a (#PCDATA)>
		<!ELEMENT b (#PCDATA)>
		`)
		defer destroy(c)

		expect_xml(t, c, `<pair><a/><b/></pair>`, true)
		expect_xml(t, c, `<pair><a/><b/><a/><b/></pair>`, true)
		expect_xml(t, c, `<pair><a/><a/><b/><b/></pair>`, false)
		expect_xml(t, c, `<pair><a/><b/><a/></pair>`, false)
	}

	// 4. DTD mixed content `(#PCDATA | em | strong)*` remains unordered per XML 1.0 §3.2.2.
	{
		c := must_compile_dtd(t, `
		<!ELEMENT para (#PCDATA | em | strong)*>
		<!ELEMENT em (#PCDATA)>
		<!ELEMENT strong (#PCDATA)>
		`)
		defer destroy(c)

		expect_xml(t, c, `<para>hi<em>a</em><strong>b</strong><em>c</em></para>`, true)
		expect_xml(t, c, `<para><strong>b</strong><em>a</em></para>`, true)
	}
}
