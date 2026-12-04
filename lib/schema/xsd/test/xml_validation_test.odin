package xsd_test

import "core:strings"
import "core:testing"
import "stury:lib/schema/check"
import "stury:lib/schema/schema"
import "stury:test/util"
import "stury:xml"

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
