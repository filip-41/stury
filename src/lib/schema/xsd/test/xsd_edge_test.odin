package xsd_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/xml"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"
import "stury:testkit/mock"
import "stury:testkit/util"

@(test)
xsd_empty_elements_nillable_and_mixed :: proc(t: ^testing.T) {
	util.deadline(t)

	expect_xsd_cases(t, []Xsd_Case{
		// Optional-only complexType and wildcard-only optional `<xs:any minOccurs="0"/>`.
		{
			root = "user",
			body = `<xs:sequence><xs:element name="nick" type="xs:string" minOccurs="0"/></xs:sequence>`,
			ok_xml = {`<user/>`, `<user></user>`, `<user><nick/></user>`, `<user><nick></nick></user>`},
			ok_json = {`{"user":null}`, `{"user":{}}`},
		},
		{
			root = "box",
			body = `<xs:sequence><xs:any minOccurs="0" maxOccurs="unbounded" processContents="lax"/></xs:sequence>`,
			ok_xml = {`<box/>`, `<box><anything>1</anything></box>`},
		},
		// `nillable="true"` + `<xs:choice>` and `mixed="true"` + `<xs:choice>`.
		{
			root = "doc", elem_attrs = `nillable="true"`,
			body = `<xs:choice><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:choice>`,
			ok_xml = {`<doc/>`},
			ok_json = {`{"doc":null}`, `{"doc":{"a":"hi"}}`},
			bad_json = {`{"doc":{}}`, `{"doc":{"a":"hi","b":"no"}}`},
		},
		{
			root = "note", ct_attrs = `mixed="true"`,
			body = `<xs:choice><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:choice>`,
			ok_json = {`{"note":{"a":"x"}}`},
			bad_xml = {`<note>plain text only</note>`},
			bad_json = {`{"note":"plain text only"}`, `{"note":{"a":"x","b":"y"}}`},
		},
		// `mixed="true"` with a required attribute rejects missing attribute in XML.
		{
			root = "note", ct_attrs = `mixed="true"`,
			body = `<xs:sequence><xs:element name="b" type="xs:string" minOccurs="0"/></xs:sequence><xs:attribute name="id" type="xs:string" use="required"/>`,
			ok_xml = {`<note id="n1">hello</note>`},
			bad_xml = {`<note>hello</note>`},
		},
		{
			root = "r",
			body = `<xs:sequence>
				<xs:element name="v" fixed="5"><xs:complexType><xs:simpleContent><xs:extension base="xs:int"/></xs:simpleContent></xs:complexType></xs:element>
				<xs:element name="vn" fixed="5" nillable="true"><xs:complexType><xs:simpleContent><xs:extension base="xs:int"/></xs:simpleContent></xs:complexType></xs:element>
			</xs:sequence>`,
			ok_xml = {`<r xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><v>5</v><vn xsi:nil="true"/></r>`},
			bad_xml = {`<r><v>7</v><vn>5</vn></r>`},
		},
		// `simpleContent` extending `xs:string` accepts empty text with required attribute.
		{
			root = "r",
			body = `<xs:simpleContent><xs:extension base="xs:string"><xs:attribute name="lang" type="xs:string" use="required"/></xs:extension></xs:simpleContent>`,
			ok_xml = {`<r lang="en"/>`, `<r lang="en">hi</r>`},
			bad_xml = {`<r>hi</r>`},
		},
		// `nillable="true"` accepts `<e/>` and `null` on inline enum, inline `xs:union`, and `simpleContent` enum.
		{
			root = "r",
			body = `<xs:sequence>
				<xs:element name="en" nillable="true"><xs:simpleType><xs:restriction base="xs:string"><xs:enumeration value="a"/><xs:enumeration value="b"/></xs:restriction></xs:simpleType></xs:element>
				<xs:element name="un" nillable="true"><xs:simpleType><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType></xs:element>
				<xs:element name="sc" nillable="true"><xs:complexType><xs:simpleContent><xs:restriction base="xs:string"><xs:enumeration value="x"/><xs:enumeration value="y"/></xs:restriction></xs:simpleContent></xs:complexType></xs:element>
			</xs:sequence>`,
			ok_xml = {`<r><en/><un/><sc/></r>`},
			ok_json = {`{"r":{"en":null,"un":null,"sc":null}}`, `{"r":{"en":"a","un":7,"sc":"x"}}`},
			bad_json = {`{"r":{"en":"z","un":7,"sc":"x"}}`, `{"r":{"en":"a","un":"bad","sc":"x"}}`, `{"r":{"en":"a","un":7,"sc":"z"}}`},
		},
		// Empty-capable XSD string types and empty-matching vs non-empty `<xs:pattern>` facets.
		{
			body = `<xs:simpleType name="IntList"><xs:list itemType="xs:integer"/></xs:simpleType>
				<xs:simpleType name="NonEmpty"><xs:restriction base="xs:string"><xs:minLength value="1"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="AlphaPlus"><xs:restriction base="xs:string"><xs:pattern value="[a-z]+"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="AlphaRange"><xs:restriction base="xs:string"><xs:pattern value="a{1,3}"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="AlphaStar"><xs:restriction base="xs:string"><xs:pattern value="[a-z]*"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="OptChar"><xs:restriction base="xs:string"><xs:pattern value="a?"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="OptGrp"><xs:restriction base="xs:string"><xs:pattern value="(abc)?"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="ZeroBrace"><xs:restriction base="xs:string"><xs:pattern value="[a-z]{0,5}"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="EmptyAlt"><xs:restriction base="xs:string"><xs:pattern value="a|"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="NoEmptyEnum"><xs:restriction base="xs:string"><xs:enumeration value="a"/><xs:enumeration value="b"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="WithEmptyEnum"><xs:restriction base="xs:string"><xs:enumeration value=""/><xs:enumeration value="a"/></xs:restriction></xs:simpleType>
				<xs:element name="rec"><xs:complexType><xs:sequence>
					<xs:element name="s" type="xs:string" minOccurs="0"/><xs:element name="ns" type="xs:normalizedString" minOccurs="0"/>
					<xs:element name="tok" type="xs:token" minOccurs="0"/><xs:element name="uri" type="xs:anyURI" minOccurs="0"/>
					<xs:element name="b64" type="xs:base64Binary" minOccurs="0"/><xs:element name="hex" type="xs:hexBinary" minOccurs="0"/>
					<xs:element name="lst" type="IntList" minOccurs="0"/><xs:element name="ne" type="NonEmpty" minOccurs="0"/>
					<xs:element name="ap" type="AlphaPlus" minOccurs="0"/><xs:element name="ar" type="AlphaRange" minOccurs="0"/>
					<xs:element name="as" type="AlphaStar" minOccurs="0"/><xs:element name="oc" type="OptChar" minOccurs="0"/>
					<xs:element name="og" type="OptGrp" minOccurs="0"/><xs:element name="zb" type="ZeroBrace" minOccurs="0"/>
					<xs:element name="ea" type="EmptyAlt" minOccurs="0"/><xs:element name="en" type="NoEmptyEnum" minOccurs="0"/>
					<xs:element name="ee" type="WithEmptyEnum" minOccurs="0"/><xs:element name="fx" type="xs:string" fixed="v1" minOccurs="0"/>
					<xs:element name="fxe" type="xs:string" fixed="" minOccurs="0"/>
				</xs:sequence></xs:complexType></xs:element>`,
			ok_xml = {`<rec><s/><ns/><tok/><uri/><b64/><hex/><lst/><as/><oc/><og/><zb/><ea/><ee/><fxe/></rec>`},
			bad_xml = {`<rec><ne/></rec>`, `<rec><ap/></rec>`, `<rec><ar/></rec>`, `<rec><en/></rec>`, `<rec><fx/></rec>`},
		},
	})
}

@(test)
xsd_max_occurs_zero_forbids_elements :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_xsd_cases(t, []Xsd_Case{{
		root = "r",
		body = `<xs:sequence>
			<xs:element name="ok" type="xs:string"/>
			<xs:element name="dead" type="xs:string" minOccurs="0" maxOccurs="0"/>
			<xs:sequence minOccurs="0" maxOccurs="0"><xs:element name="dead_seq" type="xs:string"/></xs:sequence>
			<xs:choice minOccurs="0" maxOccurs="0"><xs:element name="dead_ch" type="xs:string"/></xs:choice>
			<xs:any minOccurs="0" maxOccurs="unbounded"/>
		</xs:sequence>`,
		ok_json = {`{"r":{"ok":"yes","other":1}}`},
		bad_json = {`{"r":{"ok":"yes","dead":"no"}}`, `{"r":{"ok":"yes","dead_seq":"no"}}`, `{"r":{"ok":"yes","dead_ch":"no"}}`},
	}})
}

@(test)
xsd_choices_and_optional_sequences :: proc(t: ^testing.T) {
	util.deadline(t)

	expect_xsd_cases(t, []Xsd_Case{
		// Nested choices `((a, (b | c)) | d)`.
		{
			root = "r",
			body = `<xs:choice><xs:sequence><xs:element name="a" type="xs:string"/><xs:choice><xs:element name="b" type="xs:string"/><xs:element name="c" type="xs:string"/></xs:choice></xs:sequence><xs:element name="d" type="xs:string"/></xs:choice>`,
			ok_json = {`{"r":{"a":"1","b":"2"}}`, `{"r":{"a":"1","c":"3"}}`, `{"r":{"d":"4"}}`},
			bad_json = {`{"r":{"a":"1"}}`, `{"r":{"a":"1","b":"2","c":"3"}}`, `{"r":{"a":"1","b":"2","d":"4"}}`, `{"r":{"b":"2","d":"4"}}`},
		},
		// Multi-branch exclusivity with optional siblings: `((a, b?) | c)` and `((a, b?) | (c, d?))`.
		{
			root = "r",
			body = `<xs:choice><xs:sequence><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer" minOccurs="0"/></xs:sequence><xs:element name="c" type="xs:integer"/></xs:choice>`,
			ok_json = {`{"r":{"a":1}}`, `{"r":{"a":1,"b":2}}`, `{"r":{"c":3}}`},
			bad_json = {`{"r":{"a":1,"b":2,"c":3}}`, `{"r":{"b":2,"c":3}}`},
			bad_xml = {`<r><a>1</a><b>2</b><c>3</c></r>`}, infer = true,
		},
		{
			root = "r",
			body = `<xs:choice><xs:sequence><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer" minOccurs="0"/></xs:sequence><xs:sequence><xs:element name="c" type="xs:integer"/><xs:element name="d" type="xs:integer" minOccurs="0"/></xs:sequence></xs:choice>`,
			ok_json = {`{"r":{"a":1,"b":2}}`, `{"r":{"c":3,"d":4}}`},
			bad_json = {`{"r":{"a":1,"b":2,"c":3}}`, `{"r":{"a":1,"c":3,"d":4}}`},
		},
		// Overlapping branch names/types.
		{
			root = "r",
			body = `<xs:choice><xs:sequence><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:string" minOccurs="0"/></xs:sequence><xs:element name="a" type="xs:integer"/></xs:choice>`,
			ok_json = {`{"r":{"a":1}}`, `{"r":{"a":1,"b":"ok"}}`},
			bad_json = {`{"r":{"b":"ok"}}`},
		},
		{
			root = "r",
			body = `<xs:choice><xs:sequence><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:string"/></xs:sequence><xs:sequence><xs:element name="a" type="xs:string"/><xs:element name="c" type="xs:string"/></xs:sequence></xs:choice>`,
			ok_json = {`{"r":{"a":42,"b":"ok"}}`, `{"r":{"a":"hi","c":"ok"}}`},
			bad_json = {`{"r":{"a":"hi","b":"ok"}}`, `{"r":{"a":42,"c":"ok"}}`},
		},
		// Shared elements across seq+choice, two choices, optional choice sharing all names, mixed-type shared array, branch max_occ cap, maxOccurs="0" branch.
		{
			root = "r",
			body = `<xs:sequence><xs:element name="a" type="xs:integer"/><xs:choice><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/></xs:choice></xs:sequence>`,
			ok_json = {`{"r":{"a":[1,2]}}`, `{"r":{"a":[1],"b":2}}`},
			bad_json = {`{"r":{"a":[1]}}`, `{"r":{"a":[1,2],"b":3}}`, `{"r":{"b":2}}`},
		},
		{
			root = "r",
			body = `<xs:sequence><xs:choice><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/></xs:choice><xs:choice><xs:element name="b" type="xs:integer"/><xs:element name="c" type="xs:integer"/></xs:choice></xs:sequence>`,
			ok_json = {`{"r":{"a":1,"b":[2]}}`, `{"r":{"b":[1],"c":2}}`, `{"r":{"a":1,"c":3}}`, `{"r":{"b":[1,2]}}`},
			bad_json = {`{"r":{"a":1,"b":[2,3]}}`},
		},
		{
			root = "r",
			body = `<xs:sequence><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/><xs:choice minOccurs="0"><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/></xs:choice></xs:sequence>`,
			ok_json = {`{"r":{"a":[1],"b":[2]}}`, `{"r":{"a":[1,2],"b":[2]}}`, `{"r":{"a":[1],"b":[2,3]}}`},
			bad_json = {`{"r":{"a":[1,2],"b":[2,3]}}`},
		},
		{
			root = "r",
			body = `<xs:sequence><xs:element name="a" type="xs:integer"/><xs:choice><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/></xs:choice></xs:sequence>`,
			ok_json = {`{"r":{"a":[1,"hi"]}}`, `{"r":{"a":[1],"b":"ok"}}`},
			bad_json = {`{"r":{"a":[1]}}`},
		},
		{
			root = "r",
			body = `<xs:choice><xs:sequence><xs:element name="a" type="xs:integer" minOccurs="1" maxOccurs="1"/><xs:element name="b" type="xs:string"/></xs:sequence><xs:sequence><xs:element name="a" type="xs:integer" minOccurs="1" maxOccurs="3"/><xs:element name="c" type="xs:string"/></xs:sequence></xs:choice>`,
			ok_json = {`{"r":{"a":[1],"b":"x"}}`, `{"r":{"a":[1,2,3],"c":"x"}}`},
			bad_json = {`{"r":{"a":[1,2,3],"b":"x"}}`},
		},
		{
			root = "r",
			body = `<xs:choice><xs:element name="a" type="xs:integer" minOccurs="0" maxOccurs="0"/><xs:sequence><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/></xs:sequence></xs:choice>`,
			ok_json = {`{"r":{}}`, `{"r":{"a":1,"b":2}}`},
			bad_json = {`{"r":{"a":1}}`},
		},
		// Mixed required + optional branch, optional single-scalar choice with sibling, repeatable choice, single-branch choice.
		{
			root = "r",
			body = `<xs:choice><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/><xs:element name="c" type="xs:integer" minOccurs="0"/></xs:choice>`,
			ok_json = {`{"r":{"a":1}}`, `{"r":{"b":2}}`, `{"r":{"c":3}}`, `{"r":{}}`},
			bad_json = {`{"r":{"a":1,"c":3}}`, `{"r":{"a":1,"b":2}}`},
		},
		{
			root = "r",
			body = `<xs:sequence><xs:element name="hdr" type="xs:string" minOccurs="0"/><xs:choice><xs:element name="a" type="xs:integer" minOccurs="0"/><xs:element name="b" type="xs:integer" minOccurs="0"/></xs:choice></xs:sequence>`,
			ok_json = {`{"r":{"hdr":"h"}}`, `{"r":{"hdr":"h","a":1}}`},
			bad_json = {`{"r":{"hdr":"h","a":1,"b":2}}`},
		},
		{
			root = "r",
			body = `<xs:choice minOccurs="1" maxOccurs="unbounded"><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/></xs:choice>`,
			ok_json = {`{"r":{"a":[1]}}`},
			bad_json = {`{"r":{"a":[]}}`, `{"r":{}}`},
			ok_xml = {`<r><a>1</a></r>`}, infer = true, arrays_schema = true,
		},
		// B1: dead maxOccurs="0" element must not inflate supply_count and break choice exclusivity.
		{
			root = "r",
			body = `<xs:sequence><xs:element name="a" type="xs:integer" minOccurs="0" maxOccurs="0"/><xs:choice><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/></xs:choice></xs:sequence>`,
			ok_json = {`{"r":{"a":42}}`, `{"r":{"b":99}}`}, bad_json = {`{"r":{"a":42,"b":99}}`},
		},
		// B6: xs:anyType maxOccurs="1" rejects repeated elements.
		{
			root = "r",
			body = `<xs:sequence><xs:element name="a" type="xs:anyType" maxOccurs="1"/></xs:sequence>`,
			ok_xml = {`<r><a>1</a></r>`}, bad_xml = {`<r><a>1</a><a>2</a></r>`},
		},
		// B7: repeatable choice with <xs:any/> accepts unknown element in JSON bag mode.
		{
			root = "r",
			body = `<xs:choice minOccurs="1" maxOccurs="unbounded"><xs:element name="a" type="xs:string"/><xs:any/></xs:choice>`,
			ok_json = {`{"r":{"a":["x"]}}`, `{"r":{"other":"ok"}}`},
		},
		{
			root = "r",
			body = `<xs:choice minOccurs="1"><xs:element name="a" type="xs:integer" minOccurs="2" maxOccurs="5"/></xs:choice>`,
			ok_json = {`{"r":{"a":[1,2]}}`},
			bad_json = {`{"r":{"a":[1]}}`, `{"r":{"a":[1,2,3,4,5,6]}}`},
		},
		// Optional sequences: `(a, b?)?`, `((a | b), (c | d))?`, `(a, (a, b)?)`.
		{
			root = "r",
			body = `<xs:sequence minOccurs="0" maxOccurs="1"><xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string" minOccurs="0"/></xs:sequence>`,
			ok_json = {`{"r":{}}`, `{"r":null}`, `{"r":{"a":"1"}}`, `{"r":{"a":"1","b":"2"}}`},
			bad_json = {`{"r":{"b":"2"}}`},
		},
		{
			root = "r",
			body = `<xs:sequence minOccurs="0" maxOccurs="1"><xs:choice><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/></xs:choice><xs:choice><xs:element name="c" type="xs:integer"/><xs:element name="d" type="xs:integer"/></xs:choice></xs:sequence>`,
			ok_json = {`{"r":{}}`, `{"r":{"a":1,"c":2}}`},
			bad_json = {`{"r":{"a":1}}`, `{"r":{"c":2}}`},
		},
		{
			root = "r",
			body = `<xs:sequence><xs:element name="a" type="xs:integer"/><xs:sequence minOccurs="0" maxOccurs="1"><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/></xs:sequence></xs:sequence>`,
			ok_json = {`{"r":{"a":[1]}}`, `{"r":{"a":[1,2],"b":3}}`},
			bad_json = {`{"r":{"a":[1,2]}}`, `{"r":{"a":[1],"b":3}}`},
		},
	})
}

@(test)
xsd_digit_facets_and_monotonicity :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_xsd_cases(t, []Xsd_Case{{
		body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:decimal"><xs:totalDigits value="5"/><xs:fractionDigits value="2"/></xs:restriction></xs:simpleType></xs:element>`,
		ok_json = {`{"v":99999}`, `{"v":-99999}`, `{"v":1234.5}`, `{"v":0.01}`},
		bad_json = {`{"v":100000}`, `{"v":-100000}`, `{"v":1.234}`},
	}})

	expect_xsd_errors(t, []Compile_Err_Case{
		{body = `<xs:simpleType name="D2"><xs:restriction base="xs:decimal"><xs:fractionDigits value="2"/></xs:restriction></xs:simpleType><xs:simpleType name="D4"><xs:restriction base="D2"><xs:fractionDigits value="4"/></xs:restriction></xs:simpleType><xs:element name="v" type="D4"/>`, want = .Bad_Facet},
		{body = `<xs:simpleType name="T3"><xs:restriction base="xs:decimal"><xs:totalDigits value="3"/></xs:restriction></xs:simpleType><xs:simpleType name="T5"><xs:restriction base="T3"><xs:totalDigits value="5"/></xs:restriction></xs:simpleType><xs:element name="v" type="T5"/>`, want = .Bad_Facet},
		{body = `<xs:simpleType name="I3"><xs:restriction base="xs:integer"><xs:totalDigits value="3"/></xs:restriction></xs:simpleType><xs:simpleType name="I5"><xs:restriction base="I3"><xs:totalDigits value="5"/></xs:restriction></xs:simpleType><xs:element name="v" type="I5"/>`, want = .Bad_Facet},
		{body = `<xs:simpleType name="T3"><xs:restriction base="xs:decimal"><xs:totalDigits value="3"/></xs:restriction></xs:simpleType><xs:simpleType name="F4"><xs:restriction base="T3"><xs:fractionDigits value="4"/></xs:restriction></xs:simpleType><xs:element name="v" type="F4"/>`, want = .Bad_Facet},
		{body = `<xs:simpleType name="F2"><xs:restriction base="xs:decimal"><xs:fractionDigits value="2"/></xs:restriction></xs:simpleType><xs:simpleType name="T1"><xs:restriction base="F2"><xs:totalDigits value="1"/></xs:restriction></xs:simpleType><xs:element name="v" type="T1"/>`, want = .Bad_Facet},
		// B4, B8, B9, B11, B12 facet validation & DoS bounds.
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:decimal"><xs:totalDigits value="5"/><xs:totalDigits value="3"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:double"><xs:totalDigits value="5"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:decimal"><xs:totalDigits value="39"/></xs:restriction></xs:simpleType></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:decimal"><xs:fractionDigits value="39"/></xs:restriction></xs:simpleType></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:string"><xs:minLength value="1_0"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:string"><xs:minLength value="+3"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:decimal"><xs:minInclusive value="1_000"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="v"><xs:simpleType><xs:list><xs:simpleType><xs:list itemType="xs:string"/></xs:simpleType></xs:list></xs:simpleType></xs:element>`, want = .Syntax},
		{body = `<xs:element name="v"><xs:simpleType><xs:list itemType="xs:IDREFS"/></xs:simpleType></xs:element>`, want = .Syntax},
		{body = `<xs:element name="v"><xs:simpleType><xs:list itemType="xs:NMTOKENS"/></xs:simpleType></xs:element>`, want = .Syntax},
		{body = `<xs:element name="v"><xs:simpleType><xs:list itemType="xs:ENTITIES"/></xs:simpleType></xs:element>`, want = .Syntax},
		{body = `<xs:element name="v"><xs:simpleType><xs:list><xs:simpleType><xs:restriction base="xs:string"><xs:enumeration value="a"/><xs:pattern value="[unclosed"/></xs:restriction></xs:simpleType></xs:list></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction><xs:simpleType><xs:list itemType="xs:string"/></xs:simpleType><xs:maxLength value="1000000"/></xs:restriction></xs:simpleType></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:base64Binary"><xs:maxLength value="4"/></xs:restriction></xs:simpleType></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:string"><xs:minInclusive value="1"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:integer"><xs:minInclusive value="1.5"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="v"><xs:simpleType><xs:restriction base="xs:integer"><xs:minLength value="1"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="r"><xs:complexType><xs:all><xs:element name="a" type="xs:string"/><xs:any namespace="##other" processContents="strict"/></xs:all></xs:complexType></xs:element>`, want = .Unsupported},
	})
	// B10: empty-capable union enum allows <v/>.
	{
		c_u := must_compile_xsd(t, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="U"><xs:union memberTypes="xs:int xs:string"/></xs:simpleType><xs:element name="v"><xs:simpleType><xs:restriction base="U"><xs:enumeration value=""/><xs:enumeration value="1"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`)
		defer destroy(c_u)
		expect_xml(t, c_u, `<v/>`, true)
	}
	// B2 + B3: exponential union DAGs in xs:list itemType and enumeration literal parsing terminate fast.
	{
		sb_l := strings.builder_make(); defer strings.builder_destroy(&sb_l)
		strings.write_string(&sb_l, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="U0"><xs:restriction base="xs:string"><xs:pattern value="a"/></xs:restriction></xs:simpleType>`)
		for i in 1 ..= 25 { fmt.sbprintf(&sb_l, `<xs:simpleType name="U%d"><xs:union memberTypes="U%d U%d"/></xs:simpleType>`, i, i - 1, i - 1) }
		strings.write_string(&sb_l, `<xs:element name="v"><xs:simpleType><xs:list itemType="U25"/></xs:simpleType></xs:element></xs:schema>`)
		c_l := must_compile_xsd(t, strings.to_string(sb_l)); defer destroy(c_l)
		expect_json(t, c_l, `{"v":"a a"}`, true)
		sb_e := strings.builder_make(); defer strings.builder_destroy(&sb_e)
		strings.write_string(&sb_e, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="T0"><xs:union memberTypes="xs:int xs:boolean"/></xs:simpleType>`)
		for i in 1 ..= 26 { fmt.sbprintf(&sb_e, `<xs:simpleType name="T%d"><xs:union memberTypes="T%d T%d"/></xs:simpleType>`, i, i - 1, i - 1) }
		strings.write_string(&sb_e, `<xs:element name="v"><xs:simpleType><xs:restriction base="T26"><xs:enumeration value="abc"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`)
		e_u := xsd_compile_error(t, strings.to_string(sb_e)); defer xsd.error_destroy(&e_u)
		testing.expect_value(t, e_u.kind, xsd.Error_Kind.Bad_Facet)
	}
}

@(test)
xsd_regex_classes_subtractions_and_limits :: proc(t: ^testing.T) {
	util.deadline(t)

	Pat_Case :: struct { pat: string, ok, bad: []string }
	for pc in ([?]Pat_Case{
		{`[\ca]+`, {`{"v":"a-b:1"}`}, {`{"v":"@"}`, `{"v":"?"}`}},
		{`[\c!]+`, {`{"v":"a!_"}`}, {`{"v":"@"}`}},
		{`a\-b`, {`{"v":"a-b"}`}, {`{"v":"ab"}`}},
		{`a\sb`, {`{"v":"a b"}`, `{"v":"a\tb"}`, `{"v":"a\nb"}`, `{"v":"a\rb"}`}, {`{"v":"a\fb"}`, `{"v":"a\u00A0b"}`}},
		{`[\I]`, {`{"v":"0"}`, `{"v":"-"}`}, {`{"v":"a"}`, `{"v":"_"}`}},
		{`[\C]`, {`{"v":" "}`, `{"v":"@"}`}, {`{"v":"a"}`, `{"v":"-"}`}},
		{`[a-z-[d-g-[e]]]+`, {`{"v":"abceh"}`}, {`{"v":"d"}`, `{"v":"f"}`, `{"v":"g"}`}},
		{`[\w-[_]]+`, {`{"v":"abc123"}`}, {`{"v":"a_b"}`}},
		{`[a-z0-9-[\d]]+`, {`{"v":"abc"}`}, {`{"v":"a5"}`}},
		{`[^a-z-[0-9]]+`, {`{"v":"ABCé日!"}`}, {`{"v":"a"}`, `{"v":"5"}`}},
		{`\d+`, {`{"v":"42"}`, `{"v":"٣"}`}, {`{"v":"a"}`}},
		{`\w+`, {`{"v":"éa1"}`}, {`{"v":"_"}`}},
		{`\W+`, {`{"v":"_ "}`}, {`{"v":"€"}`, `{"v":"a"}`}},
		{`[\d]+`, {`{"v":"٣9"}`}, {`{"v":"a"}`}},
	}) {
		expect_pattern(t, pc.pat, pc.ok, pc.bad)
	}

	for bad_pat in ([?]string{`[^]`, `[]`, `[z-a]`, `\p{IsBasicLatin}`, `(abc`, `abc)`, `abc\`, `a{5,2}`, `[ω-α]`, `[α-a]`, `[α--]`, `[α-\]]`}) {
		expect_pattern_error(t, bad_pat, .Bad_Facet)
	}
	{
		raw := transmute([]u8)wrap_pattern_xsd("aXb")
		defer delete(raw)
		doc, berr := xml.build(raw, .Xml, {dups = .Group})
		testing.expect(t, berr == nil)
		defer tape.destroy_document(&doc)
		raw[strings.index(string(raw), "aXb") + 1] = 0xff
		_, xerr := xsd.compile_xsd(&doc)
		testing.expect_value(t, xerr.kind, xsd.Error_Kind.Bad_Facet)
		xsd.error_destroy(&xerr)
	}
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 50 { strings.write_byte(&sb, '(') }
		strings.write_byte(&sb, 'a')
		for _ in 0 ..< 50 { strings.write_byte(&sb, ')') }
		expect_pattern_error(t, strings.to_string(sb), .Bad_Facet)
	}
	for unsup_pat in ([?]string{`[\p{L}-[a-z]]`, `[α-ω-[β]]`, `[a-z-[α-ω]]`}) {
		expect_pattern_error(t, unsup_pat, .Unsupported)
	}

	// >32,767 non-nested groups emit `(?:` (non-capturing) so both `compile_xsd` and `check.compile` succeed cleanly.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="v"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="`)
		for i in 0 ..< 33000 {
			if i > 0 { strings.write_byte(&sb, '|') }
			strings.write_string(&sb, `(a)`)
		}
		strings.write_string(&sb, `"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`)
		c := must_compile_xsd(t, strings.to_string(sb))
		defer destroy(c)
		expect_json_batch(t, c, {`{"v":"a"}`}, {`{"v":"b"}`})
	}
}

@(test)
xsd_complex_types_attributes_and_unions :: proc(t: ^testing.T) {
	util.deadline(t)

	expect_xsd_cases(t, []Xsd_Case{
		// Attribute `xs:union` referencing global simpleTypes in either order.
		{
			body = `<xs:simpleType name="A"><xs:restriction base="xs:string"><xs:enumeration value="alpha"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="B"><xs:restriction base="xs:string"><xs:enumeration value="beta"/></xs:restriction></xs:simpleType>
				<xs:element name="r"><xs:complexType><xs:sequence><xs:element name="x" type="A"/><xs:element name="y" type="B"/></xs:sequence><xs:attribute name="u"><xs:simpleType><xs:union memberTypes="A B"/></xs:simpleType></xs:attribute></xs:complexType></xs:element>`,
			ok_xml = {`<r u="alpha"><x>alpha</x><y>beta</y></r>`},
			bad_xml = {`<r u="alpha"><x>beta</x><y>beta</y></r>`},
		},
		{
			body = `<xs:simpleType name="A"><xs:restriction base="xs:string"><xs:enumeration value="alpha"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="B"><xs:restriction base="xs:string"><xs:enumeration value="beta"/></xs:restriction></xs:simpleType>
				<xs:element name="r"><xs:complexType><xs:sequence><xs:element name="first"><xs:complexType><xs:attribute name="u"><xs:simpleType><xs:union memberTypes="A B"/></xs:simpleType></xs:attribute></xs:complexType></xs:element><xs:element name="x" type="A"/><xs:element name="y" type="B"/></xs:sequence></xs:complexType></xs:element>`,
			ok_xml = {`<r><first u="alpha"/><x>alpha</x><y>beta</y></r>`},
			bad_xml = {`<r><first u="alpha"/><x>beta</x><y>beta</y></r>`, `<r><first u="alpha"/><x>alpha</x><y>alpha</y></r>`},
		},
		// Attribute restriction omitting `type` preserves inherited `xs:integer` and `fixed`.
		{
			body = `<xs:complexType name="Base"><xs:sequence><xs:element name="v" type="xs:string"/></xs:sequence><xs:attribute name="code" type="xs:integer" fixed="7"/></xs:complexType>
				<xs:complexType name="Sub"><xs:complexContent><xs:restriction base="Base"><xs:sequence><xs:element name="v" type="xs:string"/></xs:sequence><xs:attribute name="code" use="required"/></xs:restriction></xs:complexContent></xs:complexType>
				<xs:element name="r" type="Sub"/>`,
			ok_xml = {`<r code="7"><v>hi</v></r>`},
			bad_xml = {`<r code="8"><v>hi</v></r>`, `<r code="abc"><v>hi</v></r>`, `<r><v>hi</v></r>`},
		},
		// Local namespace binding on `<xs:attributeGroup xmlns:p="urn:t" ref="p:Attrs"/>`.
		{
			schema_attrs = `targetNamespace="urn:t"`,
			body = `<xs:attributeGroup name="Attrs"><xs:attribute name="id" type="xs:integer" use="required"/></xs:attributeGroup>
				<xs:element name="r"><xs:complexType><xs:sequence><xs:element name="x" type="xs:string"/></xs:sequence><xs:attributeGroup xmlns:p="urn:t" ref="p:Attrs"/></xs:complexType></xs:element>`,
			ok_xml = {`<r xmlns="urn:t" id="5"><x>ok</x></r>`},
			bad_xml = {`<r xmlns="urn:t"><x>ok</x></r>`},
		},
		// `<xs:anyAttribute processContents="skip"/>` wildcard.
		{
			root = "r",
			body = `<xs:sequence><xs:element name="x" type="xs:string"/></xs:sequence><xs:anyAttribute processContents="skip"/>`,
			ok_xml = {`<r custom="allowed"><x>ok</x></r>`},
		},
		// Inline `<xs:simpleType>` inside `<xs:simpleContent><xs:restriction>`.
		{
			body = `<xs:complexType name="Base"><xs:simpleContent><xs:extension base="xs:string"><xs:attribute name="lang" type="xs:string" use="required"/></xs:extension></xs:simpleContent></xs:complexType>
				<xs:complexType name="Short"><xs:simpleContent><xs:restriction base="Base"><xs:simpleType><xs:restriction base="xs:string"><xs:maxLength value="3"/></xs:restriction></xs:simpleType></xs:restriction></xs:simpleContent></xs:complexType>
				<xs:element name="r" type="Short"/>`,
			ok_xml = {`<r lang="en">abc</r>`},
			bad_xml = {`<r lang="en">abcd</r>`, `<r>abc</r>`},
		},
	})

	// Invalid `fixed`/`default` literals on elements and attributes.
	expect_xsd_errors(t, []Compile_Err_Case{
		{body = `<xs:element name="n" type="xs:integer" fixed="abc"/>`, want = .Bad_Facet},
		{body = `<xs:element name="n" type="xs:integer" default="abc"/>`, want = .Bad_Facet},
		{body = `<xs:element name="r"><xs:complexType><xs:attribute name="n" type="xs:integer" fixed="abc"/></xs:complexType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="r"><xs:complexType><xs:attribute name="n" type="xs:integer" default="abc"/></xs:complexType></xs:element>`, want = .Bad_Facet},
	})
}

@(test)
xsd_simple_types_lists_temporals_and_facets :: proc(t: ^testing.T) {
	util.deadline(t)

	expect_xsd_cases(t, []Xsd_Case{
		// `xs:hexBinary` octet length and `xs:list` item counts + itemType pattern.
		{
			body = `<xs:simpleType name="Code2"><xs:restriction base="xs:string"><xs:pattern value="[A-Z]{2}"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="CodeList"><xs:restriction><xs:simpleType><xs:list itemType="Code2"/></xs:simpleType><xs:minLength value="2"/><xs:maxLength value="3"/></xs:restriction></xs:simpleType>
				<xs:simpleType name="Octets4"><xs:restriction base="xs:hexBinary"><xs:length value="4"/></xs:restriction></xs:simpleType>
				<xs:element name="r"><xs:complexType><xs:sequence><xs:element name="hex" type="Octets4"/><xs:element name="codes" type="CodeList"/></xs:sequence></xs:complexType></xs:element>`,
			ok_json = {`{"r":{"hex":"DEADBEEF","codes":" AA BB "}}`, `{"r":{"hex":"00112233","codes":"AA BB CC"}}`},
			bad_json = {
				`{"r":{"hex":"DEAD","codes":"AA BB"}}`,
				`{"r":{"hex":"DEADBEEF","codes":"AA"}}`,
				`{"r":{"hex":"DEADBEEF","codes":"AA BB CC DD"}}`,
				`{"r":{"hex":"DEADBEEF","codes":"AA bb"}}`,
				`{"r":{"hex":"DEADBEEF","codes":null}}`,
			},
		},
		// W3C lexical patterns for date, dateTime, dateTimeStamp, time, duration, multiline base64Binary + leap days.
		{
			root = "r",
			body = `<xs:sequence><xs:element name="d" type="xs:date" minOccurs="0"/><xs:element name="dt" type="xs:dateTime" minOccurs="0"/><xs:element name="dts" type="xs:dateTimeStamp" minOccurs="0"/><xs:element name="t" type="xs:time" minOccurs="0"/><xs:element name="dur" type="xs:duration" minOccurs="0"/><xs:element name="b64" type="xs:base64Binary" minOccurs="0"/><xs:element name="gy" type="xs:gYear" minOccurs="0"/><xs:element name="gym" type="xs:gYearMonth" minOccurs="0"/></xs:sequence>`,
			ok_json = {
				`{"r":{"d":"2026-04-01Z","dt":"2026-04-01T12:00:00","dts":"2026-04-01T12:00:00+02:00","t":"08:30:00","dur":"-P1Y2D","b64":"SGVs\nbG8="}}`,
				`{"r":{"d":"2026-04-01+02:00","dur":"PT1.5S","b64":"AQ==","gy":"2026","gym":"2026-04"}}`,
				`{"r":{"d":"2024-02-29"}}`, `{"r":{"d":"2000-02-29Z"}}`, `{"r":{"d":"-0004-02-29"}}`,
				`{"r":{"dt":"2024-02-29T12:00:00Z"}}`, `{"r":{"dts":"2024-02-29T12:00:00+02:00"}}`,
			},
			bad_json = {
				`{"r":{"d":"2026-13-01"}}`, `{"r":{"d":"2025-02-29"}}`, `{"r":{"d":"1900-02-29"}}`, `{"r":{"d":"2026-04-31"}}`,
				`{"r":{"dt":"2025-02-29T12:00:00Z"}}`, `{"r":{"dts":"2025-02-29T12:00:00+02:00"}}`,
				`{"r":{"dts":"2026-04-01T12:00:00"}}`, `{"r":{"dur":"P1W"}}`, `{"r":{"dur":"P"}}`, `{"r":{"dur":"PT"}}`,
				`{"r":{"b64":"AB=="}}`, `{"r":{"b64":"SGVsbG9="}}`, `{"r":{"gy":"00001"}}`, `{"r":{"gym":"-00001-01"}}`,
			},
		},
		// Built-in `xs:list` item patterns: temporal, nonPositiveInteger, float/double +INF.
		{
			body = `<xs:simpleType name="DL"><xs:list itemType="xs:date"/></xs:simpleType><xs:simpleType name="NPL"><xs:list itemType="xs:nonPositiveInteger"/></xs:simpleType><xs:simpleType name="FL"><xs:list itemType="xs:float"/></xs:simpleType><xs:element name="r"><xs:complexType><xs:sequence><xs:element name="dl" type="DL" minOccurs="0"/><xs:element name="np" type="NPL" minOccurs="0"/><xs:element name="fl" type="FL" minOccurs="0"/></xs:sequence></xs:complexType></xs:element>`,
			ok_json = {`{"r":{"dl":"2026-01-01 2026-02-02Z","np":"+0 00 +000 -5","fl":"+INF -INF NaN"}}`},
			bad_json = {`{"r":{"dl":"2026-13-01"}}`, `{"r":{"np":"1"}}`, `{"r":{"fl":"bad"}}`},
		},
		// `enumeration`/`fixed` on `xs:union` and `nillable` + `fixed`.
		{
			body = `<xs:simpleType name="Val"><xs:union memberTypes="xs:integer xs:boolean xs:string"/></xs:simpleType>
				<xs:simpleType name="ValEnum"><xs:restriction base="Val"><xs:enumeration value="42"/><xs:enumeration value="true"/><xs:enumeration value="auto"/></xs:restriction></xs:simpleType>
				<xs:element name="r"><xs:complexType><xs:sequence><xs:element name="u" type="ValEnum"/><xs:element name="f" type="Val" fixed="42" nillable="true"/><xs:element name="nf" type="xs:string" fixed="v1" nillable="true"/></xs:sequence></xs:complexType></xs:element>`,
			ok_json = {`{"r":{"u":42,"f":42,"nf":"v1"}}`, `{"r":{"u":true,"f":null,"nf":null}}`, `{"r":{"u":"auto","f":42,"nf":null}}`},
			bad_json = {`{"r":{"u":99,"f":42,"nf":"v1"}}`, `{"r":{"u":42,"f":42,"nf":"v2"}}`},
		},
	})

	expect_xsd_errors(t, []Compile_Err_Case{
		{body = `<xs:element name="v"><xs:simpleType><xs:list><xs:simpleType><xs:restriction base="NonExistentBase"><xs:enumeration value="a"/></xs:restriction></xs:simpleType></xs:list></xs:simpleType></xs:element>`, want = .Unresolved_Ref},
		{body = `<xs:element name="d"><xs:simpleType><xs:restriction base="xs:date"><xs:minInclusive value="2020-01-01"/></xs:restriction></xs:simpleType></xs:element>`, want = .Unsupported},
		{body = `<xs:element name="x"><xs:simpleType><xs:restriction base="xs:integer"><xs:minInclusive value="10"/><xs:maxInclusive value="5"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="x"><xs:simpleType><xs:restriction base="xs:integer"><xs:minExclusive value="5"/><xs:maxInclusive value="5"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
		{body = `<xs:element name="x"><xs:simpleType><xs:restriction base="xs:string"><xs:minLength value="5"/><xs:maxLength value="2"/></xs:restriction></xs:simpleType></xs:element>`, want = .Bad_Facet},
	})

	// All 50 built-in XSD datatypes resolve cleanly via the sorted lookup table.
	all_builtins := [?]string{
		"ENTITIES", "ENTITY", "ID", "IDREF", "IDREFS", "NCName", "NMTOKEN", "NMTOKENS", "NOTATION", "Name", "QName",
		"anyAtomicType", "anySimpleType", "anyType", "anyURI", "base64Binary", "boolean", "byte",
		"date", "dateTime", "dateTimeStamp", "dayTimeDuration", "decimal", "double", "duration", "float",
		"gDay", "gMonth", "gMonthDay", "gYear", "gYearMonth", "hexBinary", "int", "integer", "language", "long",
		"negativeInteger", "nonNegativeInteger", "nonPositiveInteger", "normalizedString", "positiveInteger",
		"short", "string", "time", "token", "unsignedByte", "unsignedInt", "unsignedLong", "unsignedShort",
		"yearMonthDuration",
	}
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="all"><xs:complexType><xs:sequence>`)
	for bt, idx in all_builtins {
		fmt.sbprintf(&sb, `<xs:element name="t%d" type="xs:%s" minOccurs="0"/>`, idx, bt)
	}
	strings.write_string(&sb, `</xs:sequence></xs:complexType></xs:element></xs:schema>`)
	c_all := must_compile_xsd(t, strings.to_string(sb))
	defer destroy(c_all)
	expect_json(t, c_all, `{"all":{}}`, true)
}

@(test)
xsd_pattern_particle_attr_ns_and_budget_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	expect_xsd_cases(t, []Xsd_Case{
		// 1. Multi-byte UTF-8 atoms before `?`, `*`, `{0,...}` are nullable.
		{
			root = "r",
			body = `<xs:sequence>
				<xs:element name="q" minOccurs="0"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="é?"/></xs:restriction></xs:simpleType></xs:element>
				<xs:element name="s" minOccurs="0"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="€*"/></xs:restriction></xs:simpleType></xs:element>
				<xs:element name="b" minOccurs="0"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="é{0,2}"/></xs:restriction></xs:simpleType></xs:element>
				<xs:element name="p" minOccurs="0"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="é+"/></xs:restriction></xs:simpleType></xs:element>
			</xs:sequence>`,
			ok_xml = {`<r><q/><s/><b/></r>`, `<r><q>é</q><s>€€</s><b>éé</b><p>é</p></r>`},
			bad_xml = {`<r><p/></r>`},
		},
		// 2. Dead `maxOccurs="0"` particle must not pollute a live same-named sibling's type.
		{
			root = "r",
			body = `<xs:sequence><xs:element name="a" type="xs:string" minOccurs="0" maxOccurs="0"/><xs:element name="a" type="xs:integer" minOccurs="1" maxOccurs="1"/></xs:sequence>`,
			ok_json = {`{"r":{"a":42}}`}, bad_json = {`{"r":{"a":"oops"}}`},
		},
		{
			root = "r",
			body = `<xs:choice><xs:element name="a" type="xs:string" minOccurs="0" maxOccurs="0"/><xs:element name="a" type="xs:integer" minOccurs="1" maxOccurs="1"/></xs:choice>`,
			ok_json = {`{"r":{"a":7}}`}, bad_json = {`{"r":{"a":"oops"}}`},
		},
		// 3. Attribute ref with `fixed` must not inherit conflicting `default` from global attribute.
		{
			body = `<xs:attribute name="mode" type="xs:string" default="auto"/><xs:element name="r"><xs:complexType><xs:attribute ref="mode" fixed="strict"/></xs:complexType></xs:element>`,
			ok_xml = {`<r mode="strict"/>`}, bad_xml = {`<r mode="auto"/>`},
		},
		// 4. Nested `xmlns` override inside a grouped `<xs:element>` array.
		{
			root = "r",
			body = `<xs:sequence><xs:element name="a" type="xs:integer"/><xs:element xmlns:xs="http://www.w3.org/2001/XMLSchema" name="b" type="xs:string"/><xs:element xmlns:xs="urn:not-xsd" name="ignored" type="xs:string"/></xs:sequence>`,
			ok_json = {`{"r":{"a":1,"b":"ok"}}`}, bad_json = {`{"r":{"a":1,"b":"ok","ignored":"no"}}`},
		},
		// 5. Large `budget` values must not overflow/wrap.
		{
			body = `<xs:element name="x" type="xs:string"/>`,
			opts = {budget = {depth = max(u32), nodes = max(u32), memory = max(u64)}},
			ok_json = {`{"x":"hi"}`},
		},
	})
	expect_xsd_errors(t, {{body = `<xs:element name="x" type="xs:string"/>`, opts = {budget = {memory = 256}}, want = .Budget_Exceeded}})

	// 6. Raised `budget.depth > 128` preserves XML element ordering inside deep nested sequences.
	deep_sb := strings.builder_make()
	defer strings.builder_destroy(&deep_sb)
	strings.write_string(&deep_sb, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType>`)
	for _ in 0 ..< 135 { strings.write_string(&deep_sb, `<xs:sequence>`) }
	strings.write_string(&deep_sb, `<xs:element name="a" type="xs:string"/><xs:element name="b" type="xs:string"/>`)
	for _ in 0 ..< 135 { strings.write_string(&deep_sb, `</xs:sequence>`) }
	strings.write_string(&deep_sb, `</xs:complexType></xs:element></xs:schema>`)
	c_deep := must_compile_xsd(t, strings.to_string(deep_sb), {budget = {depth = 200}})
	defer destroy(c_deep)
	expect_xml_batch(t, c_deep, {`<r><a>1</a><b>2</b></r>`}, {`<r><b>2</b><a>1</a></r>`})
}

@(test)
xsd_wildcards_and_root_candidates :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Multi-root XSD populates `Xml_Schema_Ext.root_candidates == 2`; referenced child global leaves `root_candidates == 1`.
	for tc in ([?]struct{ body: string, want: int, want_root: string }{
		{`<xs:element name="alpha" type="xs:string"/><xs:element name="beta" type="xs:integer"/>`, 2, "alpha"},
		{`<xs:element name="parent"><xs:complexType><xs:sequence><xs:element ref="child"/></xs:sequence></xs:complexType></xs:element><xs:element name="child" type="xs:string"/>`, 1, "parent"},
	}) {
		s := wrap_xsd(tc.body); defer delete(s)
		c := must_compile_xsd(t, s); defer destroy(c)
		xext, is_xml := c.description.ext.(rules.Xml_Schema_Ext)
		testing.expect(t, is_xml)
		testing.expect_value(t, xext.root_candidates, tc.want)
		testing.expect_value(t, xext.root_element, tc.want_root)
	}

	// 2. Invalid `processContents` on `<xs:any>` and `<xs:anyAttribute>` fails with `.Syntax`.
	expect_xsd_errors(t, []Compile_Err_Case{
		{body = `<xs:element name="r"><xs:complexType><xs:sequence><xs:any processContents="bogus"/></xs:sequence></xs:complexType></xs:element>`, want = .Syntax},
		{body = `<xs:element name="r"><xs:complexType><xs:anyAttribute processContents="bogus"/></xs:complexType></xs:element>`, want = .Syntax},
	})

	// 3-5. `xs:any` (`strict`/`lax`/`skip`, `##other`/`##local`/`##targetNamespace`) and `xs:anyAttribute`.
	expect_xsd_cases(t, []Xsd_Case{
		{
			schema_attrs = `targetNamespace="urn:foo" xmlns:tns="urn:foo"`,
			body = `<xs:element name="box"><xs:complexType><xs:sequence><xs:any namespace="urn:foo" processContents="strict" minOccurs="0" maxOccurs="unbounded"/></xs:sequence></xs:complexType></xs:element><xs:element name="num" type="xs:integer"/>`,
			ok_xml = {`<box xmlns="urn:foo"><num>42</num></box>`},
			bad_xml = {`<box xmlns="urn:foo"><num>not-an-int</num></box>`, `<box xmlns="urn:foo"><z/></box>`, `<box xmlns="urn:foo"><u:z xmlns:u="urn:foo"/></box>`, `<box xmlns="urn:foo"><z xmlns=""/></box>`, `<box xmlns="urn:foo"><o:num xmlns:o="urn:other">42</o:num></box>`},
		},
		{
			schema_attrs = `targetNamespace="urn:foo"`,
			body = `<xs:element name="box"><xs:complexType><xs:sequence><xs:any namespace="urn:foo" processContents="lax" minOccurs="0" maxOccurs="unbounded"/></xs:sequence></xs:complexType></xs:element><xs:element name="num" type="xs:integer"/>`,
			ok_xml = {`<box xmlns="urn:foo"><num>42</num></box>`, `<box xmlns="urn:foo"><u:z xmlns:u="urn:foo">anything</u:z></box>`},
			bad_xml = {`<box xmlns="urn:foo"><num>bad</num></box>`, `<box xmlns="urn:foo"><o:z xmlns:o="urn:other"/></box>`},
		},
		{
			schema_attrs = `targetNamespace="urn:foo"`,
			body = `<xs:element name="box"><xs:complexType><xs:sequence><xs:any namespace="urn:foo" processContents="skip" minOccurs="0" maxOccurs="unbounded"/></xs:sequence></xs:complexType></xs:element><xs:element name="num" type="xs:integer"/>`,
			ok_xml = {`<box xmlns="urn:foo"><num>even-non-int</num></box>`},
			bad_xml = {`<box xmlns="urn:foo"><o:z xmlns:o="urn:other"/></box>`},
		},
		{
			root = "r", schema_attrs = `targetNamespace="urn:main"`,
			body = `<xs:sequence><xs:any namespace="##other" processContents="skip" minOccurs="0" maxOccurs="unbounded"/></xs:sequence>`,
			ok_xml = {`<r xmlns="urn:main"><ext:x xmlns:ext="urn:ext">ok</ext:x></r>`},
			bad_xml = {`<r xmlns="urn:main"><same/></r>`, `<r xmlns="urn:main"><local xmlns=""/></r>`},
		},
		{
			root = "r", schema_attrs = `targetNamespace="urn:main"`,
			body = `<xs:sequence><xs:any namespace="##local" processContents="skip" minOccurs="0" maxOccurs="unbounded"/></xs:sequence>`,
			ok_xml = {`<r xmlns="urn:main"><local xmlns=""/></r>`},
			bad_xml = {`<r xmlns="urn:main"><same/></r>`, `<r xmlns="urn:main"><ext:x xmlns:ext="urn:ext"/></r>`},
		},
		{
			root = "r", schema_attrs = `targetNamespace="urn:main"`,
			body = `<xs:sequence><xs:any namespace="##targetNamespace" processContents="skip" minOccurs="0" maxOccurs="unbounded"/></xs:sequence>`,
			ok_xml = {`<r xmlns="urn:main"><ok/></r>`},
			bad_xml = {`<r xmlns="urn:main"><local xmlns=""/></r>`, `<r xmlns="urn:main"><ext:x xmlns:ext="urn:ext"/></r>`},
		},
		{
			root = "r", schema_attrs = `targetNamespace="urn:main"`,
			body = `<xs:anyAttribute namespace="##other" processContents="skip"/>`,
			ok_xml = {`<r xmlns="urn:main" xmlns:ext="urn:ext" ext:flag="1"/>`},
			bad_xml = {`<r xmlns="urn:main" unprefixed="1"/>`, `<r xmlns="urn:main" xmlns:m="urn:main" m:same="1"/>`},
		},
		{
			body = `<xs:attribute name="ver" type="xs:integer"/><xs:element name="r"><xs:complexType><xs:anyAttribute namespace="##local" processContents="strict"/></xs:complexType></xs:element>`,
			ok_xml = {`<r ver="3"/>`},
			bad_xml = {`<r ver="abc"/>`, `<r undeclared="1"/>`},
		},
		{
			body = `<xs:attribute name="ver" type="xs:integer"/><xs:element name="r"><xs:complexType><xs:anyAttribute namespace="##local" processContents="lax"/></xs:complexType></xs:element>`,
			ok_xml = {`<r ver="3" extra="anything"/>`},
			bad_xml = {`<r ver="bad"/>`, `<r xmlns:ext="urn:ext" ext:a="1"/>`},
		},
		// G163-F05: strict wildcard inside xsi:type-reachable named type compiles global elements.
		{
			body = `<xs:element name="r" type="xs:anyType"/><xs:element name="g" type="xs:string"/><xs:complexType name="T"><xs:sequence><xs:any processContents="strict"/></xs:sequence></xs:complexType>`,
			ok_xml = {`<r xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="T"><g>x</g></r>`},
			bad_xml = {`<r xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="T"><nope>x</nope></r>`},
		},
		// C5 + C13 + G154-F04: direct attr beats group, extension wildcard union, group wildcard intersection.
		{
			body = `<xs:attributeGroup name="G"><xs:attribute name="a" type="xs:string" use="optional"/></xs:attributeGroup>
				<xs:element name="r"><xs:complexType><xs:attributeGroup ref="G"/><xs:attribute name="a" type="xs:string" use="required"/></xs:complexType></xs:element>`,
			ok_xml = {`<r a="ok"/>`}, bad_xml = {`<r/>`},
		},
		{
			body = `<xs:complexType name="B"><xs:anyAttribute namespace="urn:a" processContents="skip"/></xs:complexType>
				<xs:complexType name="D"><xs:complexContent><xs:extension base="B"><xs:anyAttribute namespace="urn:b" processContents="skip"/></xs:extension></xs:complexContent></xs:complexType>
				<xs:element name="r" type="D"/>`,
			ok_xml = {`<r xmlns:a="urn:a" xmlns:b="urn:b" a:x="1" b:y="2"/>`},
			bad_xml = {`<r xmlns:c="urn:c" c:z="3"/>`},
		},
		{
			body = `<xs:attributeGroup name="GA"><xs:anyAttribute namespace="urn:a" processContents="skip"/></xs:attributeGroup>
				<xs:attributeGroup name="GB"><xs:anyAttribute namespace="urn:b" processContents="skip"/></xs:attributeGroup>
				<xs:element name="r"><xs:complexType><xs:attributeGroup ref="GA"/><xs:attributeGroup ref="GB"/></xs:complexType></xs:element>`,
			ok_xml = {`<r/>`},
			bad_xml = {`<r xmlns:a="urn:a" a:x="1"/>`, `<r xmlns:b="urn:b" b:y="2"/>`},
		},
	})
}

@(test)
xsd_sample_emits_valid_xml_with_ns_and_attrs :: proc(t: ^testing.T) {
	util.deadline(t)
	s := wrap_xsd_root(`
		<xs:sequence>
			<xs:element name="customer" type="xs:string"/>
			<xs:element name="item" maxOccurs="unbounded"><xs:complexType><xs:simpleContent><xs:extension base="xs:string"><xs:attribute name="sku" type="xs:string" use="required"/><xs:attribute name="qty" type="xs:integer" use="required"/></xs:extension></xs:simpleContent></xs:complexType></xs:element>
		</xs:sequence>
		<xs:attribute name="id" type="xs:integer" use="required"/>`,
		root = "order", schema_attrs = `targetNamespace="urn:example:order"`,
	)
	defer delete(s)
	c := must_compile_xsd(t, s)
	defer destroy(c)

	docs, serr := schema.sample(&c.description, {seed = 7, count = 3})
	testing.expect_value(t, serr.kind, schema.Error_Kind.None)
	defer { for &d in docs { tape.destroy_document(&d) }; delete(docs) }
	testing.expect_value(t, len(docs), 3)

	for &d in docs {
		dres := check.check_document(&d, &c.plan)
		testing.expectf(t, dres.valid, "direct check_document failed: %v %s %s", dres.err.kind, dres.err.keyword, dres.err.instance_location)
		check.result_destroy(&dres)

		xml_bytes, _, werr := xml.write(&d)
		testing.expectf(t, werr == nil, "xml.write failed: %v", werr)
		defer delete(xml_bytes)
		xml_str := string(xml_bytes)
		testing.expectf(t, strings.contains(xml_str, `xmlns="urn:example:order"`), "missing targetNamespace xmlns in %s", xml_str)
		testing.expectf(t, strings.contains(xml_str, `id="`), "missing required root attr id in %s", xml_str)
		testing.expectf(t, strings.contains(xml_str, `sku="`), "missing required item attr sku in %s", xml_str)
		testing.expectf(t, strings.contains(xml_str, `qty="`), "missing required item attr qty in %s", xml_str)
		expect_xml(t, c, xml_str, true)
	}
	// C4: XML `--invalid` samples must never emit empty arrays refused by `xml.write`.
	bad_docs, berr := schema.sample(&c.description, {seed = 7, count = 3, invalid = true})
	testing.expect_value(t, berr.kind, schema.Error_Kind.None)
	defer { for &d in bad_docs { tape.destroy_document(&d) }; delete(bad_docs) }
	for &bd in bad_docs {
		xml_bytes, _, werr := xml.write(&bd)
		testing.expectf(t, werr == nil, "invalid xml.write failed: %v", werr)
		delete(xml_bytes)
	}
}

@(test)
xsd_calendar_dedup_value_and_bare_leaf :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Two sibling properties with identical regex pattern where one has `xsd_calendar = true` must NOT dedup.
	for date_first in ([2]bool{false, true}) {
		b := mock.db_init()
		pat := `^[0-9]{4}-[0-9]{2}-[0-9]{2}$`
		raw_n := mock.make_node({.String}, {pattern = pat})
		cal_n := mock.make_node({.String}, {pattern = pat}); cal_n.xsd_calendar = true
		raw_id, cal_id := mock.db_node(&b, raw_n), mock.db_node(&b, cal_n)
		members := [2]rules.Member{{name = "real_date", node = cal_id, required = true}, {name = "raw_pat", node = raw_id, required = true}} if date_first else [2]rules.Member{{name = "raw_pat", node = raw_id, required = true}, {name = "real_date", node = cal_id, required = true}}
		b.d.root = mock.db_node(&b, mock.db_object(&b, {members = members[:], additional = rules.NONE, keys = rules.NONE}))
		plan := mock.db_compile(t, &b); defer check.plan_destroy(&plan)

		r_ok := mock.check_text(`{"raw_pat":"2023-02-29","real_date":"2024-02-29"}`, &plan); defer check.result_destroy(&r_ok)
		testing.expectf(t, r_ok.valid, "date_first=%v: expected pass, got %v", date_first, r_ok.err.kind)
		r_bad := mock.check_text(`{"raw_pat":"2024-02-29","real_date":"2023-02-29"}`, &plan); defer check.result_destroy(&r_bad)
		testing.expectf(t, !r_bad.valid, "date_first=%v: expected fail", date_first)
	}

	// 2. XSD `xs:date` enforces calendar leap years across XML, JSON, and `check.check_value`.
	{
		s := wrap_xsd_root(`<xs:sequence><xs:element name="raw_pat"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="[0-9]{4}-[0-9]{2}-[0-9]{2}"/></xs:restriction></xs:simpleType></xs:element><xs:element name="real_date" type="xs:date"/></xs:sequence>`)
		defer delete(s)
		c := must_compile_xsd(t, s); defer destroy(c)
		expect_json_batch(t, c, {`{"r":{"raw_pat":"2023-02-29","real_date":"2024-02-29"}}`}, {`{"r":{"raw_pat":"2024-02-29","real_date":"2023-02-29"}}`})
		expect_xml_batch(t, c, {`<r><raw_pat>2023-02-29</raw_pat><real_date>2024-02-29</real_date></r>`}, {`<r><raw_pat>2024-02-29</raw_pat><real_date>2023-02-29</real_date></r>`})

		good_inner := [2]rules.Member_Value{{key = "raw_pat", value = rules.Value(string("2023-02-29"))}, {key = "real_date", value = rules.Value(string("2024-02-29"))}}
		good_root := [1]rules.Member_Value{{key = "r", value = rules.Value(good_inner[:])}}
		rg := check.check_value(rules.Value(good_root[:]), &c.plan); defer check.result_destroy(&rg)
		testing.expect(t, rg.valid)

		bad_inner := [2]rules.Member_Value{{key = "raw_pat", value = rules.Value(string("2024-02-29"))}, {key = "real_date", value = rules.Value(string("2023-02-29"))}}
		bad_root := [1]rules.Member_Value{{key = "r", value = rules.Value(bad_inner[:])}}
		rb := check.check_value(rules.Value(bad_root[:]), &c.plan); defer check.result_destroy(&rb)
		testing.expect(t, !rb.valid)
	}

	// 3. Bare `xsd_calendar` node without pattern must not hit Pure_String / ASCII fast-path / trivial shortcuts.
	{
		b := mock.db_init()
		n := mock.make_node({.String}); n.xsd_calendar = true
		b.d.root = mock.db_node(&b, n)
		plan := mock.db_compile(t, &b); defer check.plan_destroy(&plan)

		ok_r := mock.check_text(`"2024-02-29"`, &plan); defer check.result_destroy(&ok_r); testing.expect(t, ok_r.valid)
		bad_r := mock.check_text(`"2023-02-29"`, &plan); defer check.result_destroy(&bad_r); testing.expect(t, !bad_r.valid)
		bad_v := check.check_value(rules.Value(string("2023-02-29")), &plan); defer check.result_destroy(&bad_v); testing.expect(t, !bad_v.valid)
	}
}

@(test)
xsd_attr_ns_qualification_and_sequence_wording :: proc(t: ^testing.T) {
	util.deadline(t)

	// G154-F05: attributeFormDefault="qualified", form="unqualified", and global attr ref.
	{
		sch_src := `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:ex" attributeFormDefault="qualified" elementFormDefault="qualified">
			<xs:attribute name="gattr" type="xs:string"/>
			<xs:element name="r">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="a" type="xs:string"/>
						<xs:element name="b" type="xs:string"/>
					</xs:sequence>
					<xs:attribute name="qattr" type="xs:string" use="required"/>
					<xs:attribute name="uattr" type="xs:string" form="unqualified"/>
					<xs:attribute ref="gattr"/>
				</xs:complexType>
			</xs:element>
		</xs:schema>`
		c := must_compile_xsd(t, sch_src); defer destroy(c)

		expect_xml_batch(t, c,
			{`<p:r xmlns:p="urn:ex" p:qattr="1" uattr="2" p:gattr="3"><p:a>ok</p:a><p:b>ok</p:b></p:r>`},
			{
				`<p:r xmlns:p="urn:ex" qattr="1"><p:a>ok</p:a><p:b>ok</p:b></p:r>`,
				`<p:r xmlns:p="urn:ex" p:qattr="1" p:uattr="2"><p:a>ok</p:a><p:b>ok</p:b></p:r>`,
				`<p:r xmlns:p="urn:ex" p:qattr="1" gattr="3"><p:a>ok</p:a><p:b>ok</p:b></p:r>`,
			},
		)

		// Sequence wording: missing required element & unexpected element.
		d_miss, err_miss := xml.build(transmute([]u8)string(`<p:r xmlns:p="urn:ex" p:qattr="1"><p:a>ok</p:a></p:r>`), .Xml); defer tape.destroy(&d_miss)
		testing.expect(t, err_miss == nil)
		r_miss := check.check_document(&d_miss, &c.plan); defer check.result_destroy(&r_miss)
		testing.expect(t, !r_miss.valid)
		{
			m, merr := check.error_message(r_miss.err); defer delete(m)
			testing.expect(t, merr == nil)
			testing.expectf(t, strings.contains(m, "missing required element"), "got %q", m)
		}

		d_extra, err_extra := xml.build(transmute([]u8)string(`<p:r xmlns:p="urn:ex" p:qattr="1"><p:a>ok</p:a><p:b>ok</p:b><p:a>dup</p:a></p:r>`), .Xml); defer tape.destroy(&d_extra)
		testing.expect(t, err_extra == nil)
		r_extra := check.check_document(&d_extra, &c.plan); defer check.result_destroy(&r_extra)
		testing.expect(t, !r_extra.valid)
		{
			m, merr := check.error_message(r_extra.err); defer delete(m)
			testing.expect(t, merr == nil)
			testing.expectf(t, strings.contains(m, "unexpected element"), "got %q", m)
		}
	}
}
