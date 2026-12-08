package xsd_test

import "core:strings"
import "core:testing"
import "stury:lib/schema/rules"
import "stury:lib/schema/xsd"
import "stury:testkit/util"

@(test)
xsd_namespace_prefixes_and_default_ns :: proc(t: ^testing.T) {
	util.deadline(t)
	schemas := [?]string{
		// xs: prefix
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="user">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="name" type="xs:string"/>
						<xs:element name="age" type="xs:integer"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`,
		// xsd: prefix
		`<xsd:schema xmlns:xsd="http://www.w3.org/2001/XMLSchema">
			<xsd:element name="user">
				<xsd:complexType>
					<xsd:sequence>
						<xsd:element name="name" type="xsd:string"/>
						<xsd:element name="age" type="xsd:integer"/>
					</xsd:sequence>
				</xsd:complexType>
			</xsd:element>
		</xsd:schema>`,
		// custom prefix + targetNamespace
		`<s:schema xmlns:s="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:example:users" xmlns:tns="urn:example:users">
			<s:element name="user" type="tns:UserType"/>
			<s:complexType name="UserType">
				<s:sequence>
					<s:element name="name" type="s:string"/>
					<s:element name="age" type="s:integer"/>
				</s:sequence>
			</s:complexType>
		</s:schema>`,
		// default XMLSchema namespace (no prefix)
		`<schema xmlns="http://www.w3.org/2001/XMLSchema">
			<element name="user">
				<complexType>
					<sequence>
						<element name="name" type="string"/>
						<element name="age" type="integer"/>
					</sequence>
				</complexType>
			</element>
		</schema>`,
	}
	for src, idx in schemas {
		c := must_compile_xsd(t, src)
		defer destroy(c)
		expect_json(t, c, `{"user":{"name":"Ada","age":36}}`, true)
		expect_json(t, c, `{"user":{"name":"Ada","age":"36"}}`, false)
		expect_json(t, c, `{"user":{"name":"Ada"}}`, false)
		expect_json(t, c, `{"user":{"name":"Ada","age":36,"extra":1}}`, false)
		if idx == 2 {
			// Schema 2 declares `targetNamespace="urn:example:users"`: XML root must match it.
			expect_xml(t, c, `<tns:user xmlns:tns="urn:example:users"><name>Ada</name><age>36</age></tns:user>`, true, infer = true)
			expect_xml(t, c, `<user xmlns="urn:example:users"><name>Ada</name><age>36</age></user>`, true, infer = true)
			expect_xml(t, c, `<user><name>Ada</name><age>36</age></user>`, false, infer = true)
			expect_xml(t, c, `<tns:user xmlns:tns="urn:example:users"><name>Ada</name><age>abc</age></tns:user>`, false, infer = true)
		} else {
			expect_xml(t, c, `<user><name>Ada</name><age>36</age></user>`, true, infer = true)
			expect_xml(t, c, `<user><name>Ada</name><age>abc</age></user>`, false, infer = true)
		}
	}
}

@(test)
xsd_occurrences_arrays_nillable_fixed_default :: proc(t: ^testing.T) {
	util.deadline(t)
	src :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="order">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="version" type="xs:string" fixed="1.0"/>
					<xs:element name="note" type="xs:string" minOccurs="0" nillable="true"/>
					<xs:element name="currency" type="xs:string" minOccurs="0" default="USD"/>
					<xs:element name="item" type="xs:string" minOccurs="1" maxOccurs="unbounded"/>
					<xs:element name="tag" type="xs:string" minOccurs="0" maxOccurs="3"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`
	c := must_compile_xsd(t, src)
	defer destroy(c)

	expect_json(t, c, `{"order":{"version":"1.0","item":["a"]}}`, true)
	expect_json(t, c, `{"order":{"version":"1.0","note":null,"item":["a","b"],"tag":["x","y","z"]}}`, true)
	expect_json(t, c, `{"order":{"version":"2.0","item":["a"]}}`, false) // violates fixed
	expect_json(t, c, `{"order":{"version":"1.0","item":[]}}`, false) // minOccurs=1
	expect_json(t, c, `{"order":{"version":"1.0","item":["a"],"tag":["1","2","3","4"]}}`, false) // maxOccurs=3

	// XML streaming & `--xml-arrays=schema` wrap single `<item>` into array!
	expect_xml(t, c, `<order><version>1.0</version><item>book</item></order>`, true)
	expect_xml(t, c, `<order><version>1.0</version><item>book</item></order>`, true, arrays_schema = true)
	expect_xml(t, c, `<order><version>1.0</version><note/><item>a</item><item>b</item><tag>t1</tag></order>`, true, arrays_schema = true)

	j := xml_normalized_json(t, c, `<order><version>1.0</version><item>only</item><tag>one</tag></order>`)
	defer delete(j)
	testing.expect_value(t, j, `{"order":{"version":"1.0","item":["only"],"tag":["one"]}}`)
}

@(test)
xsd_choice_all_groups_and_wildcards :: proc(t: ^testing.T) {
	util.deadline(t)
	// Exclusive choice + sequence + reusable xs:group + optional choice.
	src :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:group name="AuditGroup">
			<xs:sequence>
				<xs:element name="created" type="xs:date"/>
			</xs:sequence>
		</xs:group>
		<xs:element name="contact">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="name" type="xs:string"/>
					<xs:choice>
						<xs:element name="email" type="xs:string"/>
						<xs:element name="phone" type="xs:string"/>
					</xs:choice>
					<xs:group ref="AuditGroup"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`
	c := must_compile_xsd(t, src)
	defer destroy(c)

	expect_json(t, c, `{"contact":{"name":"Ada","email":"a@b.com","created":"2026-01-15"}}`, true)
	expect_json(t, c, `{"contact":{"name":"Ada","phone":"555-0100","created":"2026-01-15"}}`, true)
	expect_json(t, c, `{"contact":{"name":"Ada","created":"2026-01-15"}}`, false) // missing choice
	expect_json(t, c, `{"contact":{"name":"Ada","email":"a@b.com","phone":"555","created":"2026-01-15"}}`, false) // both branches
	expect_json(t, c, `{"contact":{"name":"Ada","email":"a@b.com","created":"not-a-date"}}`, false) // bad xs:date

	// Optional choice (`minOccurs="0"`), repeatable choice (`maxOccurs="unbounded"`), and `<xs:all>` + `<xs:any>`.
	src2 :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="bag">
			<xs:complexType>
				<xs:sequence>
					<xs:choice minOccurs="0">
						<xs:element name="a" type="xs:string"/>
						<xs:element name="b" type="xs:string"/>
					</xs:choice>
					<xs:choice minOccurs="1" maxOccurs="unbounded">
						<xs:element name="x" type="xs:integer"/>
						<xs:element name="y" type="xs:integer"/>
					</xs:choice>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`
	c2 := must_compile_xsd(t, src2)
	defer destroy(c2)

	expect_json(t, c2, `{"bag":{"x":[1,2]}}`, true)
	expect_json(t, c2, `{"bag":{"a":"hi","y":[3]}}`, true)
	expect_json(t, c2, `{"bag":{"a":"hi","b":"no","x":[1]}}`, false) // exclusive optional choice
	expect_json(t, c2, `{"bag":{"a":"hi"}}`, false) // repeatable choice requires minOccurs=1

	// `<xs:all>` and `<xs:any>` wildcard.
	src3 :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="cfg">
			<xs:complexType>
				<xs:all>
					<xs:element name="host" type="xs:string"/>
					<xs:element name="port" type="xs:unsignedShort" minOccurs="0"/>
				</xs:all>
			</xs:complexType>
		</xs:element>
	</xs:schema>`
	c3 := must_compile_xsd(t, src3)
	defer destroy(c3)
	expect_json(t, c3, `{"cfg":{"port":8080,"host":"localhost"}}`, true)
	expect_json(t, c3, `{"cfg":{"host":"localhost"}}`, true)
	expect_json(t, c3, `{"cfg":{"host":"localhost","port":70000}}`, false)

	src4 :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="ext">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="id" type="xs:integer"/>
					<xs:any minOccurs="0" maxOccurs="unbounded"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`
	c4 := must_compile_xsd(t, src4)
	defer destroy(c4)
	expect_json(t, c4, `{"ext":{"id":1,"custom":"anything"}}`, true)
}

@(test)
xsd_complex_and_simple_content_inheritance_and_mixed :: proc(t: ^testing.T) {
	util.deadline(t)
	src :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:complexType name="BaseEntity">
			<xs:sequence>
				<xs:element name="id" type="xs:positiveInteger"/>
			</xs:sequence>
		</xs:complexType>
		<xs:complexType name="Money">
			<xs:simpleContent>
				<xs:extension base="xs:decimal">
					<xs:attribute name="currency" type="xs:string" use="required"/>
				</xs:extension>
			</xs:simpleContent>
		</xs:complexType>
		<xs:complexType name="RichText" mixed="true">
			<xs:sequence>
				<xs:element name="b" type="xs:string" minOccurs="0" maxOccurs="unbounded"/>
			</xs:sequence>
		</xs:complexType>
		<xs:complexType name="Product">
			<xs:complexContent>
				<xs:extension base="BaseEntity">
					<xs:sequence>
						<xs:element name="price" type="Money"/>
						<xs:element name="desc" type="RichText" minOccurs="0"/>
					</xs:sequence>
				</xs:extension>
			</xs:complexContent>
		</xs:complexType>
		<xs:element name="product" type="Product"/>
	</xs:schema>`

	// Default `.Xml_Facts`: real XML `<price currency="USD">19.99</price>` validates directly!
	c := must_compile_xsd(t, src)
	defer destroy(c)
	expect_xml(t, c, `<product><id>7</id><price currency="USD">19.99</price><desc>Hello <b>world</b>!</desc></product>`, true, infer = true, arrays_schema = true)
	expect_xml(t, c, `<product><id>7</id><price currency="USD">19.99</price><desc>Plain text only</desc></product>`, true, infer = true)
	expect_xml(t, c, `<product><id>0</id><price currency="USD">19.99</price></product>`, false, infer = true) // id must be positiveInteger >= 1

	// Metadata records `currency` attribute on `Money` even in `.Xml_Facts` mode!
	testing.expect_value(t, len(c.meta.attributes), 1)
	testing.expect_value(t, c.meta.attributes[0].name, "currency")
	testing.expect_value(t, c.meta.attributes[0].use, xsd.Attr_Use.Required)

	// `.At_Prefix` mode enforces `"@currency"` + `"#text"` on JSON/YAML projections!
	ca := must_compile_xsd(t, src, {attributes = .At_Prefix})
	defer destroy(ca)
	expect_json(t, ca, `{"product":{"id":7,"price":{"#text":19.99,"@currency":"USD"}}}`, true)
	expect_json(t, ca, `{"product":{"id":7,"price":{"#text":19.99}}}`, false) // missing required @currency
}

@(test)
xsd_simple_types_facets_list_union_and_builtins :: proc(t: ^testing.T) {
	util.deadline(t)
	src :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:simpleType name="SkuCode">
			<xs:restriction base="xs:string">
				<xs:pattern value="[A-Z]{3}-[0-9]{4}"/>
				<xs:length value="8"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:simpleType name="NoVowelWord">
			<xs:restriction base="xs:string">
				<xs:pattern value="[a-z-[aeiou]]+"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:simpleType name="MultiPat">
			<xs:restriction base="xs:string">
				<xs:pattern value="foo[0-9]+"/>
				<xs:pattern value="bar[0-9]+"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:simpleType name="Status">
			<xs:restriction base="xs:string">
				<xs:enumeration value="new"/>
				<xs:enumeration value="paid"/>
				<xs:enumeration value="shipped"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:simpleType name="Percent">
			<xs:restriction base="xs:decimal">
				<xs:minExclusive value="0"/>
				<xs:maxInclusive value="100"/>
				<xs:totalDigits value="5"/>
				<xs:fractionDigits value="2"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:simpleType name="IntList">
			<xs:list itemType="xs:integer"/>
		</xs:simpleType>
		<xs:simpleType name="IdOrCode">
			<xs:union memberTypes="xs:positiveInteger Status"/>
		</xs:simpleType>
		<xs:element name="rec">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="sku" type="SkuCode"/>
					<xs:element name="nv" type="NoVowelWord"/>
					<xs:element name="mp" type="MultiPat"/>
					<xs:element name="status" type="Status"/>
					<xs:element name="pct" type="Percent"/>
					<xs:element name="nums" type="IntList"/>
					<xs:element name="ref" type="IdOrCode"/>
					<xs:element name="b8" type="xs:byte"/>
					<xs:element name="u8" type="xs:unsignedByte"/>
					<xs:element name="ok" type="xs:boolean"/>
					<xs:element name="dt" type="xs:dateTime"/>
					<xs:element name="tm" type="xs:time"/>
					<xs:element name="uri" type="xs:anyURI"/>
					<xs:element name="b64" type="xs:base64Binary"/>
					<xs:element name="hex" type="xs:hexBinary"/>
					<xs:element name="nc" type="xs:NCName"/>
					<xs:element name="nmt" type="xs:NMTOKEN"/>
					<xs:element name="qn" type="xs:QName"/>
					<xs:element name="tok" type="xs:token"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`
	c := must_compile_xsd(t, src)
	defer destroy(c)

	good :: `{"rec":{"sku":"ABC-1234","nv":"rhythm","mp":"bar42","status":"paid","pct":99.25,"nums":"1 -2 30","ref":5,"b8":-128,"u8":255,"ok":true,"dt":"2026-04-01T12:00:00Z","tm":"08:30:00Z","uri":"https://example.com/a","b64":"SGVsbG8=","hex":"deadBEEF","nc":"my_id-1","nmt":"123:abc","qn":"xs:string","tok":"hello world"}}`
	expect_json(t, c, good, true)

	// Union second arm (Status enum) also passes.
	good_u :: `{"rec":{"sku":"ABC-1234","nv":"sky","mp":"foo1","status":"new","pct":0.01,"nums":"","ref":"shipped","b8":127,"u8":0,"ok":false,"dt":"2026-04-01T12:00:00+02:00","tm":"08:30:00Z","uri":"/rel/path","b64":"","hex":"00","nc":"_ok","nmt":"x","qn":"localOnly","tok":"one"}}`
	expect_json(t, c, good_u, true)

	// Verify each facet / built-in rejects invalid inputs by mutating a single base JSON literal.
	base :: `{"rec":{"sku":"ABC-1234","nv":"sky","mp":"foo1","status":"new","pct":1,"nums":"1","ref":1,"b8":0,"u8":0,"ok":true,"dt":"2026-04-01T12:00:00Z","tm":"08:30:00Z","uri":"a","b64":"","hex":"","nc":"a","nmt":"a","qn":"a","tok":"a"}}`
	expect_json(t, c, base, true)
	for bad in ([?][2]string{
		{`"sku":"ABC-1234"`, `"sku":"XABC-1234"`}, // whole-string XSD pattern anchoring rejects substring match
		{`"nv":"sky"`,       `"nv":"cat"`},         // character class subtraction rejects vowel 'a'
		{`"mp":"foo1"`,      `"mp":"baz1"`},        // multi-pattern rejects non-matching
		{`"pct":1`,          `"pct":0`},            // minExclusive=0 rejects 0
		{`"pct":1`,          `"pct":1.234`},        // fractionDigits=2 rejects 1.234
		{`"nums":"1"`,       `"nums":"1 nope 3"`},  // xs:list rejects non-integer token
		{`"b8":0`,           `"b8":128`},           // xs:byte bounds reject 128
		{`"u8":0`,           `"u8":-1`},            // xs:unsignedByte rejects -1
		{`"hex":""`,         `"hex":"abc"`},        // xs:hexBinary rejects odd-length hex
		{`"nc":"a"`,         `"nc":"a:b"`},         // xs:NCName rejects colon
		{`"tok":"a"`,        `"tok":"a  b"`},       // xs:token rejects double space
	}) {
		mut, _ := strings.replace(base, bad[0], bad[1], 1)
		defer delete(mut)
		expect_json(t, c, mut, false)
	}
}

@(test)
xsd_recursive_types_and_global_element_refs :: proc(t: ^testing.T) {
	util.deadline(t)
	src :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:complexType name="TreeNode">
			<xs:sequence>
				<xs:element name="label" type="xs:string"/>
				<xs:element name="child" type="TreeNode" minOccurs="0" maxOccurs="unbounded"/>
			</xs:sequence>
		</xs:complexType>
		<xs:element name="tree" type="TreeNode"/>
	</xs:schema>`
	c := must_compile_xsd(t, src)
	defer destroy(c)

	expect_json(t, c, `{"tree":{"label":"root","child":[{"label":"a"},{"label":"b","child":[{"label":"c"}]}]}}`, true)
	expect_json(t, c, `{"tree":{"label":"root","child":[{"child":[]}]}}`, false) // missing label in nested child
	expect_xml(t, c, `<tree><label>r</label><child><label>a</label><child><label>b</label></child></child></tree>`, true, arrays_schema = true)

	// Recursive global element `ref="..."`.
	src_ref :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="item">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="name" type="xs:string"/>
					<xs:element ref="item" minOccurs="0" maxOccurs="unbounded"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`
	cr := must_compile_xsd(t, src_ref)
	defer destroy(cr)
	expect_json(t, cr, `{"item":{"name":"top","item":[{"name":"sub"}]}}`, true)
	expect_json(t, cr, `{"item":{"name":"top","item":[{"name":123}]}}`, false)
}

@(test)
xsd_attribute_groups_and_prohibited_attributes :: proc(t: ^testing.T) {
	util.deadline(t)
	src :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:attributeGroup name="CommonAttrs">
			<xs:attribute name="id" type="xs:positiveInteger" use="required"/>
			<xs:attribute name="lang" type="xs:language" default="en"/>
		</xs:attributeGroup>
		<xs:complexType name="Base">
			<xs:sequence>
				<xs:element name="title" type="xs:string"/>
			</xs:sequence>
			<xs:attributeGroup ref="CommonAttrs"/>
			<xs:attribute name="legacy" type="xs:string"/>
		</xs:complexType>
		<xs:complexType name="Strict">
			<xs:complexContent>
				<xs:restriction base="Base">
					<xs:sequence>
						<xs:element name="title" type="xs:string"/>
					</xs:sequence>
					<xs:attribute name="legacy" use="prohibited"/>
				</xs:restriction>
			</xs:complexContent>
		</xs:complexType>
		<xs:element name="doc" type="Strict"/>
	</xs:schema>`

	// `.Flat_Members`: attributes appear as plain members; `legacy` is prohibited (`false` schema).
	cf := must_compile_xsd(t, src, {attributes = .Flat_Members})
	defer destroy(cf)
	expect_json(t, cf, `{"doc":{"title":"Hello","id":1,"lang":"en-US"}}`, true)
	expect_json(t, cf, `{"doc":{"title":"Hello"}}`, false) // missing required id
	expect_json(t, cf, `{"doc":{"title":"Hello","id":1,"legacy":"no"}}`, false) // prohibited
}

@(test)
xsd_diagnostics_refusals_cycles_and_budgets :: proc(t: ^testing.T) {
	util.deadline(t)

	// External xs:import / xs:include refused cleanly with line/col.
	{
		e := xsd_compile_error(t, "<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\">\n  <xs:import namespace=\"urn:ext\" schemaLocation=\"https://example.com/a.xsd\"/>\n</xs:schema>")
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Unsupported)
		testing.expect_value(t, e.line, u32(2))
		testing.expect_value(t, e.name, "https://example.com/a.xsd")
	}
	{
		e := xsd_compile_error(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:include schemaLocation="common.xsd"/></xs:schema>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Unsupported)
	}
	// Non-schema root element.
	{
		e := xsd_compile_error(t, `<notASchema/>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.No_Schema)
	}
	// Circular complexContent inheritance.
	{
		e := xsd_compile_error(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:complexType name="A"><xs:complexContent><xs:extension base="B"/></xs:complexContent></xs:complexType>
			<xs:complexType name="B"><xs:complexContent><xs:extension base="A"/></xs:complexContent></xs:complexType>
			<xs:element name="r" type="A"/>
		</xs:schema>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Cycle)
	}
	// Circular xs:group reference.
	{
		e := xsd_compile_error(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:group name="G1"><xs:sequence><xs:group ref="G2"/></xs:sequence></xs:group>
			<xs:group name="G2"><xs:sequence><xs:group ref="G1"/></xs:sequence></xs:group>
			<xs:element name="r"><xs:complexType><xs:group ref="G1"/></xs:complexType></xs:element>
		</xs:schema>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Cycle)
	}
	// Circular xs:attributeGroup reference.
	{
		e := xsd_compile_error(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:attributeGroup name="AG1"><xs:attributeGroup ref="AG2"/></xs:attributeGroup>
			<xs:attributeGroup name="AG2"><xs:attributeGroup ref="AG1"/></xs:attributeGroup>
			<xs:element name="r"><xs:complexType><xs:attributeGroup ref="AG1"/></xs:complexType></xs:element>
		</xs:schema>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Cycle)
	}
	// Circular xs:simpleType restriction.
	{
		e := xsd_compile_error(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:simpleType name="S1"><xs:restriction base="S2"/></xs:simpleType>
			<xs:simpleType name="S2"><xs:restriction base="S1"/></xs:simpleType>
			<xs:element name="r" type="S1"/>
		</xs:schema>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Cycle)
	}
	// Invalid XSD regex pattern -> `.Bad_Facet`.
	{
		e := xsd_compile_error(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="r">
				<xs:simpleType>
					<xs:restriction base="xs:string">
						<xs:pattern value="[unclosed"/>
					</xs:restriction>
				</xs:simpleType>
			</xs:element>
		</xs:schema>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Bad_Facet)
	}
	// Node budget limit -> `.Budget_Exceeded`.
	{
		e := xsd_compile_error(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="r">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="a" type="xs:string"/>
						<xs:element name="b" type="xs:string"/>
						<xs:element name="c" type="xs:string"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`, {budget = {nodes = 2}})
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Budget_Exceeded)
	}
	// Explicit root_element and unwrap_root options.
	{
		multi :: `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="a" type="xs:string"/>
			<xs:element name="b" type="xs:integer"/>
		</xs:schema>`
		cb := must_compile_xsd(t, multi, {root_element = "b", unwrap_root = true})
		defer destroy(cb)
		expect_json(t, cb, `42`, true)
		expect_json(t, cb, `"hi"`, false)
		testing.expect_value(t, cb.description.root >= 0, true)
		_, has_b := rules.find_root(&cb.description, "b")
		testing.expect(t, has_b)
	}
}
