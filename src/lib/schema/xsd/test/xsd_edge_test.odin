package xsd_test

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

// Empty XML elements (`<e/>`, `<e></e>`), `nillable` on enums/unions/simpleContent,
// mixed content with required attributes, and empty-capable string patterns.
@(test)
xsd_empty_elements_nillable_and_mixed :: proc(t: ^testing.T) {
	util.deadline(t)

	// Optional-only complexType and wildcard-only optional `<xs:any minOccurs="0"/>`.
	c1 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="user">
			<xs:complexType><xs:sequence><xs:element name="nick" type="xs:string" minOccurs="0"/></xs:sequence></xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c1)
	expect_xml(t, c1, `<user/>`, true)
	expect_xml(t, c1, `<user></user>`, true)
	expect_xml(t, c1, `<user><nick/></user>`, true)
	expect_xml(t, c1, `<user><nick></nick></user>`, true)
	expect_json(t, c1, `{"user":null}`, true)
	expect_json(t, c1, `{"user":{}}`, true)

	c2 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="box">
			<xs:complexType><xs:sequence><xs:any minOccurs="0" maxOccurs="unbounded" processContents="lax"/></xs:sequence></xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c2)
	expect_xml(t, c2, `<box/>`, true)
	expect_xml(t, c2, `<box><anything>1</anything></box>`, true)

	// `nillable="true"` + `<xs:choice>` and `mixed="true"` + `<xs:choice>`.
	c3 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="doc" nillable="true">
			<xs:complexType>
				<xs:choice>
					<xs:element name="a" type="xs:string"/>
					<xs:element name="b" type="xs:string"/>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c3)
	expect_xml(t, c3, `<doc/>`, true)
	expect_json(t, c3, `{"doc":null}`, true)
	expect_json(t, c3, `{"doc":{"a":"hi"}}`, true)
	expect_json(t, c3, `{"doc":{}}`, false)
	expect_json(t, c3, `{"doc":{"a":"hi","b":"no"}}`, false)

	c4 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="note">
			<xs:complexType mixed="true">
				<xs:choice>
					<xs:element name="a" type="xs:string"/>
					<xs:element name="b" type="xs:string"/>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c4)
	expect_xml(t, c4, `<note>plain text only</note>`, true)
	expect_json(t, c4, `{"note":"plain text only"}`, true)
	expect_json(t, c4, `{"note":{"a":"x"}}`, true)
	expect_json(t, c4, `{"note":{"a":"x","b":"y"}}`, false)

	// `mixed="true"` with a required attribute under `.At_Prefix` rejects bare JSON string.
	c_mix_req := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="note">
			<xs:complexType mixed="true">
				<xs:sequence><xs:element name="b" type="xs:string" minOccurs="0"/></xs:sequence>
				<xs:attribute name="id" type="xs:string" use="required"/>
			</xs:complexType>
		</xs:element>
	</xs:schema>`, {attributes = .At_Prefix})
	defer destroy(c_mix_req)
	expect_json(t, c_mix_req, `{"note":{"@id":"n1","#text":"hello"}}`, true)
	expect_json(t, c_mix_req, `{"note":"hello"}`, false)

	// `simpleContent` extending `xs:string` accepts empty text (`{"r":{"@lang":"en"}}`) under `.At_Prefix`.
	c_sc_empty := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:simpleContent>
					<xs:extension base="xs:string">
						<xs:attribute name="lang" type="xs:string" use="required"/>
					</xs:extension>
				</xs:simpleContent>
			</xs:complexType>
		</xs:element>
	</xs:schema>`, {attributes = .At_Prefix})
	defer destroy(c_sc_empty)
	expect_json(t, c_sc_empty, `{"r":{"@lang":"en"}}`, true)
	expect_json(t, c_sc_empty, `{"r":{"@lang":"en","#text":"hi"}}`, true)
	expect_json(t, c_sc_empty, `{"r":{"#text":"hi"}}`, false)

	// `nillable="true"` accepts `<e/>` and `null` on inline enum, inline `xs:union`, and `simpleContent` enum.
	c_nil := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="en" nillable="true">
						<xs:simpleType><xs:restriction base="xs:string"><xs:enumeration value="a"/><xs:enumeration value="b"/></xs:restriction></xs:simpleType>
					</xs:element>
					<xs:element name="un" nillable="true">
						<xs:simpleType><xs:union memberTypes="xs:integer xs:boolean"/></xs:simpleType>
					</xs:element>
					<xs:element name="sc" nillable="true">
						<xs:complexType>
							<xs:simpleContent>
								<xs:restriction base="xs:string">
									<xs:enumeration value="x"/>
									<xs:enumeration value="y"/>
								</xs:restriction>
							</xs:simpleContent>
						</xs:complexType>
					</xs:element>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_nil)
	expect_xml(t, c_nil, `<r><en/><un/><sc/></r>`, true)
	expect_json(t, c_nil, `{"r":{"en":null,"un":null,"sc":null}}`, true)
	expect_json(t, c_nil, `{"r":{"en":"a","un":7,"sc":"x"}}`, true)
	expect_json(t, c_nil, `{"r":{"en":"z","un":7,"sc":"x"}}`, false)
	expect_json(t, c_nil, `{"r":{"en":"a","un":"bad","sc":"x"}}`, false)
	expect_json(t, c_nil, `{"r":{"en":"a","un":7,"sc":"z"}}`, false)

	// Empty-capable XSD string types and empty-matching vs non-empty `<xs:pattern>` facets.
	c5 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:simpleType name="IntList"><xs:list itemType="xs:integer"/></xs:simpleType>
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
		<xs:element name="rec">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="s" type="xs:string" minOccurs="0"/>
					<xs:element name="ns" type="xs:normalizedString" minOccurs="0"/>
					<xs:element name="tok" type="xs:token" minOccurs="0"/>
					<xs:element name="uri" type="xs:anyURI" minOccurs="0"/>
					<xs:element name="b64" type="xs:base64Binary" minOccurs="0"/>
					<xs:element name="hex" type="xs:hexBinary" minOccurs="0"/>
					<xs:element name="lst" type="IntList" minOccurs="0"/>
					<xs:element name="ne" type="NonEmpty" minOccurs="0"/>
					<xs:element name="ap" type="AlphaPlus" minOccurs="0"/>
					<xs:element name="ar" type="AlphaRange" minOccurs="0"/>
					<xs:element name="as" type="AlphaStar" minOccurs="0"/>
					<xs:element name="oc" type="OptChar" minOccurs="0"/>
					<xs:element name="og" type="OptGrp" minOccurs="0"/>
					<xs:element name="zb" type="ZeroBrace" minOccurs="0"/>
					<xs:element name="ea" type="EmptyAlt" minOccurs="0"/>
					<xs:element name="en" type="NoEmptyEnum" minOccurs="0"/>
					<xs:element name="ee" type="WithEmptyEnum" minOccurs="0"/>
					<xs:element name="fx" type="xs:string" fixed="v1" minOccurs="0"/>
					<xs:element name="fxe" type="xs:string" fixed="" minOccurs="0"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c5)
	expect_xml(t, c5, `<rec><s/><ns/><tok/><uri/><b64/><hex/><lst/><as/><oc/><og/><zb/><ea/><ee/><fxe/></rec>`, true)
	expect_xml(t, c5, `<rec><ne/></rec>`, false)
	expect_xml(t, c5, `<rec><ap/></rec>`, false)
	expect_xml(t, c5, `<rec><ar/></rec>`, false)
	expect_xml(t, c5, `<rec><en/></rec>`, false)
	expect_xml(t, c5, `<rec><fx/></rec>`, false)
}

@(test)
xsd_max_occurs_zero_forbids_elements :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="ok" type="xs:string"/>
					<xs:element name="dead" type="xs:string" minOccurs="0" maxOccurs="0"/>
					<xs:sequence minOccurs="0" maxOccurs="0">
						<xs:element name="dead_seq" type="xs:string"/>
					</xs:sequence>
					<xs:choice minOccurs="0" maxOccurs="0">
						<xs:element name="dead_ch" type="xs:string"/>
					</xs:choice>
					<xs:any minOccurs="0" maxOccurs="unbounded"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c)
	expect_json(t, c, `{"r":{"ok":"yes","other":1}}`, true)
	expect_json(t, c, `{"r":{"ok":"yes","dead":"no"}}`, false)
	expect_json(t, c, `{"r":{"ok":"yes","dead_seq":"no"}}`, false)
	expect_json(t, c, `{"r":{"ok":"yes","dead_ch":"no"}}`, false)
}

@(test)
xsd_choices_and_optional_sequences :: proc(t: ^testing.T) {
	util.deadline(t)

	// Nested choices `((a, (b | c)) | d)`.
	c_nest := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice>
					<xs:sequence>
						<xs:element name="a" type="xs:string"/>
						<xs:choice>
							<xs:element name="b" type="xs:string"/>
							<xs:element name="c" type="xs:string"/>
						</xs:choice>
					</xs:sequence>
					<xs:element name="d" type="xs:string"/>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_nest)
	expect_json(t, c_nest, `{"r":{"a":"1","b":"2"}}`, true)
	expect_json(t, c_nest, `{"r":{"a":"1","c":"3"}}`, true)
	expect_json(t, c_nest, `{"r":{"d":"4"}}`, true)
	expect_json(t, c_nest, `{"r":{"a":"1"}}`, false)
	expect_json(t, c_nest, `{"r":{"a":"1","b":"2","c":"3"}}`, false)
	expect_json(t, c_nest, `{"r":{"a":"1","b":"2","d":"4"}}`, false)
	expect_json(t, c_nest, `{"r":{"b":"2","d":"4"}}`, false)

	// Multi-branch exclusivity when a branch has optional siblings: `((a, b?) | c)` and `((a, b?) | (c, d?))`.
	c_opt_sib := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice>
					<xs:sequence>
						<xs:element name="a" type="xs:integer"/>
						<xs:element name="b" type="xs:integer" minOccurs="0"/>
					</xs:sequence>
					<xs:element name="c" type="xs:integer"/>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_opt_sib)
	expect_json(t, c_opt_sib, `{"r":{"a":1}}`, true)
	expect_json(t, c_opt_sib, `{"r":{"a":1,"b":2}}`, true)
	expect_json(t, c_opt_sib, `{"r":{"c":3}}`, true)
	expect_json(t, c_opt_sib, `{"r":{"a":1,"b":2,"c":3}}`, false)
	expect_json(t, c_opt_sib, `{"r":{"b":2,"c":3}}`, false)
	expect_xml(t, c_opt_sib, `<r><a>1</a><b>2</b><c>3</c></r>`, false, infer = true)

	c_opt_sib2 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice>
					<xs:sequence>
						<xs:element name="a" type="xs:integer"/>
						<xs:element name="b" type="xs:integer" minOccurs="0"/>
					</xs:sequence>
					<xs:sequence>
						<xs:element name="c" type="xs:integer"/>
						<xs:element name="d" type="xs:integer" minOccurs="0"/>
					</xs:sequence>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_opt_sib2)
	expect_json(t, c_opt_sib2, `{"r":{"a":1,"b":2}}`, true)
	expect_json(t, c_opt_sib2, `{"r":{"c":3,"d":4}}`, true)
	expect_json(t, c_opt_sib2, `{"r":{"a":1,"b":2,"c":3}}`, false)
	expect_json(t, c_opt_sib2, `{"r":{"a":1,"c":3,"d":4}}`, false)

	// Overlapping branch names/types: `(a, b?) | (a)` and `(a: integer, b) | (a: string, c)`.
	c_ov1 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice>
					<xs:sequence>
						<xs:element name="a" type="xs:integer"/>
						<xs:element name="b" type="xs:string" minOccurs="0"/>
					</xs:sequence>
					<xs:element name="a" type="xs:integer"/>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_ov1)
	expect_json(t, c_ov1, `{"r":{"a":1}}`, true)
	expect_json(t, c_ov1, `{"r":{"a":1,"b":"ok"}}`, true)
	expect_json(t, c_ov1, `{"r":{"b":"ok"}}`, false)

	c_ov2 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice>
					<xs:sequence>
						<xs:element name="a" type="xs:integer"/>
						<xs:element name="b" type="xs:string"/>
					</xs:sequence>
					<xs:sequence>
						<xs:element name="a" type="xs:string"/>
						<xs:element name="c" type="xs:string"/>
					</xs:sequence>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_ov2)
	expect_json(t, c_ov2, `{"r":{"a":42,"b":"ok"}}`, true)
	expect_json(t, c_ov2, `{"r":{"a":"hi","c":"ok"}}`, true)
	expect_json(t, c_ov2, `{"r":{"a":"hi","b":"ok"}}`, false)
	expect_json(t, c_ov2, `{"r":{"a":42,"c":"ok"}}`, false)

	// Shared elements across seq+choice `(a, (a | b))`, two choices `((a | b), (b | c))`,
	// optional choice sharing all names `(a, b, (a | b)?)`, mixed-type shared array `(a:int, (a:str | b))`,
	// branch max_occ cap `((a[1..1], b) | (a[1..3], c))`, and `maxOccurs="0"` inside a choice branch.
	c_sh1 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="a" type="xs:integer"/>
					<xs:choice>
						<xs:element name="a" type="xs:integer"/>
						<xs:element name="b" type="xs:integer"/>
					</xs:choice>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_sh1)
	expect_json(t, c_sh1, `{"r":{"a":[1,2]}}`, true)
	expect_json(t, c_sh1, `{"r":{"a":[1],"b":2}}`, true)
	expect_json(t, c_sh1, `{"r":{"a":[1]}}`, false)
	expect_json(t, c_sh1, `{"r":{"a":[1,2],"b":3}}`, false)
	expect_json(t, c_sh1, `{"r":{"b":2}}`, false)

	c_sh2 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:choice>
						<xs:element name="a" type="xs:integer"/>
						<xs:element name="b" type="xs:integer"/>
					</xs:choice>
					<xs:choice>
						<xs:element name="b" type="xs:integer"/>
						<xs:element name="c" type="xs:integer"/>
					</xs:choice>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_sh2)
	expect_json(t, c_sh2, `{"r":{"a":1,"b":[2]}}`, true)
	expect_json(t, c_sh2, `{"r":{"b":[1],"c":2}}`, true)
	expect_json(t, c_sh2, `{"r":{"a":1,"c":3}}`, true)
	expect_json(t, c_sh2, `{"r":{"b":[1,2]}}`, true)
	expect_json(t, c_sh2, `{"r":{"a":1,"b":[2,3]}}`, false)

	c_sh_opt := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="a" type="xs:integer"/>
					<xs:element name="b" type="xs:integer"/>
					<xs:choice minOccurs="0">
						<xs:element name="a" type="xs:integer"/>
						<xs:element name="b" type="xs:integer"/>
					</xs:choice>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_sh_opt)
	expect_json(t, c_sh_opt, `{"r":{"a":[1],"b":[2]}}`, true)
	expect_json(t, c_sh_opt, `{"r":{"a":[1,2],"b":[2]}}`, true)
	expect_json(t, c_sh_opt, `{"r":{"a":[1],"b":[2,3]}}`, true)
	expect_json(t, c_sh_opt, `{"r":{"a":[1,2],"b":[2,3]}}`, false)

	c_sh_mix := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="a" type="xs:integer"/>
					<xs:choice>
						<xs:element name="a" type="xs:string"/>
						<xs:element name="b" type="xs:string"/>
					</xs:choice>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_sh_mix)
	expect_json(t, c_sh_mix, `{"r":{"a":[1,"hi"]}}`, true)
	expect_json(t, c_sh_mix, `{"r":{"a":[1],"b":"ok"}}`, true)
	expect_json(t, c_sh_mix, `{"r":{"a":[1]}}`, false)

	c_br_cap := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice>
					<xs:sequence>
						<xs:element name="a" type="xs:integer" minOccurs="1" maxOccurs="1"/>
						<xs:element name="b" type="xs:string"/>
					</xs:sequence>
					<xs:sequence>
						<xs:element name="a" type="xs:integer" minOccurs="1" maxOccurs="3"/>
						<xs:element name="c" type="xs:string"/>
					</xs:sequence>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_br_cap)
	expect_json(t, c_br_cap, `{"r":{"a":[1],"b":"x"}}`, true)
	expect_json(t, c_br_cap, `{"r":{"a":[1,2,3],"c":"x"}}`, true)
	expect_json(t, c_br_cap, `{"r":{"a":[1,2,3],"b":"x"}}`, false)

	c_zero_br := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice>
					<xs:element name="a" type="xs:integer" minOccurs="0" maxOccurs="0"/>
					<xs:sequence>
						<xs:element name="a" type="xs:integer"/>
						<xs:element name="b" type="xs:integer"/>
					</xs:sequence>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_zero_br)
	expect_json(t, c_zero_br, `{"r":{}}`, true)
	expect_json(t, c_zero_br, `{"r":{"a":1,"b":2}}`, true)
	expect_json(t, c_zero_br, `{"r":{"a":1}}`, false)

	// Mixed required + optional branch `(a) | (b) | (c?)`, repeatable `(a | b)+`, single-branch choice.
	c_mixopt := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice>
					<xs:element name="a" type="xs:integer"/>
					<xs:element name="b" type="xs:integer"/>
					<xs:element name="c" type="xs:integer" minOccurs="0"/>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_mixopt)
	expect_json(t, c_mixopt, `{"r":{"a":1}}`, true)
	expect_json(t, c_mixopt, `{"r":{"b":2}}`, true)
	expect_json(t, c_mixopt, `{"r":{"c":3}}`, true)
	expect_json(t, c_mixopt, `{"r":{}}`, true)
	expect_json(t, c_mixopt, `{"r":{"a":1,"c":3}}`, false)
	expect_json(t, c_mixopt, `{"r":{"a":1,"b":2}}`, false)

	// Optional single-scalar choice alongside a sibling `(hdr?, (a? | b?))`.
	c_sib_opt := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="hdr" type="xs:string" minOccurs="0"/>
					<xs:choice>
						<xs:element name="a" type="xs:integer" minOccurs="0"/>
						<xs:element name="b" type="xs:integer" minOccurs="0"/>
					</xs:choice>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_sib_opt)
	expect_json(t, c_sib_opt, `{"r":{"hdr":"h"}}`, true)
	expect_json(t, c_sib_opt, `{"r":{"hdr":"h","a":1}}`, true)
	expect_json(t, c_sib_opt, `{"r":{"hdr":"h","a":1,"b":2}}`, false)

	c_rep := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice minOccurs="1" maxOccurs="unbounded">
					<xs:element name="a" type="xs:integer"/>
					<xs:element name="b" type="xs:integer"/>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_rep)
	expect_json(t, c_rep, `{"r":{"a":[1]}}`, true)
	expect_json(t, c_rep, `{"r":{"a":[]}}`, false)
	expect_json(t, c_rep, `{"r":{}}`, false)
	expect_xml(t, c_rep, `<r><a>1</a></r>`, true, infer = true)
	expect_xml(t, c_rep, `<r><a>1</a></r>`, true, infer = true, arrays_schema = true)

	c_one := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice minOccurs="1">
					<xs:element name="a" type="xs:integer" minOccurs="2" maxOccurs="5"/>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_one)
	expect_json(t, c_one, `{"r":{"a":[1,2]}}`, true)
	expect_json(t, c_one, `{"r":{"a":[1]}}`, false)
	expect_json(t, c_one, `{"r":{"a":[1,2,3,4,5,6]}}`, false)

	// Optional sequences: `(a, b)?`, `(a, b?)?`, `((a | b), (c | d))?`, and `(a, (a, b)?)`.
	c_opt1 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence minOccurs="0" maxOccurs="1">
					<xs:element name="a" type="xs:string"/>
					<xs:element name="b" type="xs:string" minOccurs="0"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_opt1)
	expect_json(t, c_opt1, `{"r":{}}`, true)
	expect_json(t, c_opt1, `{"r":null}`, true)
	expect_json(t, c_opt1, `{"r":{"a":"1"}}`, true)
	expect_json(t, c_opt1, `{"r":{"a":"1","b":"2"}}`, true)
	expect_json(t, c_opt1, `{"r":{"b":"2"}}`, false)

	c_opt2 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence minOccurs="0" maxOccurs="1">
					<xs:choice><xs:element name="a" type="xs:integer"/><xs:element name="b" type="xs:integer"/></xs:choice>
					<xs:choice><xs:element name="c" type="xs:integer"/><xs:element name="d" type="xs:integer"/></xs:choice>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_opt2)
	expect_json(t, c_opt2, `{"r":{}}`, true)
	expect_json(t, c_opt2, `{"r":{"a":1,"c":2}}`, true)
	expect_json(t, c_opt2, `{"r":{"a":1}}`, false)
	expect_json(t, c_opt2, `{"r":{"c":2}}`, false)

	c_opt3 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="a" type="xs:integer"/>
					<xs:sequence minOccurs="0" maxOccurs="1">
						<xs:element name="a" type="xs:integer"/>
						<xs:element name="b" type="xs:integer"/>
					</xs:sequence>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_opt3)
	expect_json(t, c_opt3, `{"r":{"a":[1]}}`, true)
	expect_json(t, c_opt3, `{"r":{"a":[1,2],"b":3}}`, true)
	expect_json(t, c_opt3, `{"r":{"a":[1,2]}}`, false)
	expect_json(t, c_opt3, `{"r":{"a":[1],"b":3}}`, false)
}

@(test)
xsd_digit_facets_and_monotonicity :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="v">
			<xs:simpleType>
				<xs:restriction base="xs:decimal">
					<xs:totalDigits value="5"/>
					<xs:fractionDigits value="2"/>
				</xs:restriction>
			</xs:simpleType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c)
	expect_json(t, c, `{"v":99999}`, true)
	expect_json(t, c, `{"v":-99999}`, true)
	expect_json(t, c, `{"v":1234.5}`, true)
	expect_json(t, c, `{"v":0.01}`, true)
	expect_json(t, c, `{"v":100000}`, false)
	expect_json(t, c, `{"v":-100000}`, false)
	expect_json(t, c, `{"v":1.234}`, false)

	// Widening fractionDigits/totalDigits or violating cross-step fractionDigits <= totalDigits fails `.Bad_Facet`.
	for bad in ([?]string{
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="D2"><xs:restriction base="xs:decimal"><xs:fractionDigits value="2"/></xs:restriction></xs:simpleType><xs:simpleType name="D4"><xs:restriction base="D2"><xs:fractionDigits value="4"/></xs:restriction></xs:simpleType><xs:element name="v" type="D4"/></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="T3"><xs:restriction base="xs:decimal"><xs:totalDigits value="3"/></xs:restriction></xs:simpleType><xs:simpleType name="T5"><xs:restriction base="T3"><xs:totalDigits value="5"/></xs:restriction></xs:simpleType><xs:element name="v" type="T5"/></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="I3"><xs:restriction base="xs:integer"><xs:totalDigits value="3"/></xs:restriction></xs:simpleType><xs:simpleType name="I5"><xs:restriction base="I3"><xs:totalDigits value="5"/></xs:restriction></xs:simpleType><xs:element name="v" type="I5"/></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="T3"><xs:restriction base="xs:decimal"><xs:totalDigits value="3"/></xs:restriction></xs:simpleType><xs:simpleType name="F4"><xs:restriction base="T3"><xs:fractionDigits value="4"/></xs:restriction></xs:simpleType><xs:element name="v" type="F4"/></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:simpleType name="F2"><xs:restriction base="xs:decimal"><xs:fractionDigits value="2"/></xs:restriction></xs:simpleType><xs:simpleType name="T1"><xs:restriction base="F2"><xs:totalDigits value="1"/></xs:restriction></xs:simpleType><xs:element name="v" type="T1"/></xs:schema>`,
	}) {
		e := xsd_compile_error(t, bad)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Bad_Facet)
		xsd.error_destroy(&e)
	}
}

@(test)
xsd_regex_classes_subtractions_and_limits :: proc(t: ^testing.T) {
	util.deadline(t)

	expect_pattern(t, `[\ca]+`, {`{"v":"a-b:1"}`}, {`{"v":"@"}`, `{"v":"?"}`})
	expect_pattern(t, `[\c!]+`, {`{"v":"a!_"}`}, {`{"v":"@"}`})
	expect_pattern(t, `a\-b`, {`{"v":"a-b"}`}, {`{"v":"ab"}`})
	expect_pattern(t, `a\sb`, {`{"v":"a b"}`, `{"v":"a\tb"}`, `{"v":"a\nb"}`, `{"v":"a\rb"}`}, {`{"v":"a\fb"}`, `{"v":"a\u00A0b"}`})
	expect_pattern(t, `[\I]`, {`{"v":"0"}`, `{"v":"-"}`}, {`{"v":"a"}`, `{"v":"_"}`})
	expect_pattern(t, `[\C]`, {`{"v":" "}`, `{"v":"@"}`}, {`{"v":"a"}`, `{"v":"-"}`})
	expect_pattern(t, `[a-z-[d-g-[e]]]+`, {`{"v":"abceh"}`}, {`{"v":"d"}`, `{"v":"f"}`, `{"v":"g"}`})
	expect_pattern(t, `[\w-[_]]+`, {`{"v":"abc123"}`}, {`{"v":"a_b"}`})
	expect_pattern(t, `[a-z0-9-[\d]]+`, {`{"v":"abc"}`}, {`{"v":"a5"}`})
	expect_pattern(t, `[^a-z-[0-9]]+`, {`{"v":"ABCé日!"}`}, {`{"v":"a"}`, `{"v":"5"}`})

	// Invalid XSD regexes (including reversed Unicode ranges and excessive paren nesting) fail `.Bad_Facet`.
	for bad_pat in ([?]string{
		`[^]`, `[]`, `[z-a]`, `\p{IsBasicLatin}`, `(abc`, `abc)`, `abc\`, `a{5,2}`,
		`[ω-α]`, `[α-a]`, `[α--]`, `[α-\]]`,
	}) {
		expect_pattern_error(t, bad_pat, .Bad_Facet)
	}
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 60 { strings.write_byte(&sb, '(') }
		strings.write_byte(&sb, 'a')
		for _ in 0 ..< 60 { strings.write_byte(&sb, ')') }
		expect_pattern_error(t, strings.to_string(sb), .Bad_Facet)
	}

	// Valid W3C Unicode class subtraction returns `.Unsupported` (not `.Bad_Facet`).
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
		expect_json(t, c, `{"v":"a"}`, true)
		expect_json(t, c, `{"v":"b"}`, false)
	}
}

@(test)
xsd_complex_types_attributes_and_unions :: proc(t: ^testing.T) {
	util.deadline(t)

	// `.Xml_Facts` attribute `xs:union` referencing global simpleTypes must not corrupt `c.st_nodes` in either order.
	for schema_src in ([?]string{
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:simpleType name="A"><xs:restriction base="xs:string"><xs:enumeration value="alpha"/></xs:restriction></xs:simpleType>
			<xs:simpleType name="B"><xs:restriction base="xs:string"><xs:enumeration value="beta"/></xs:restriction></xs:simpleType>
			<xs:element name="r">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="x" type="A"/>
						<xs:element name="y" type="B"/>
					</xs:sequence>
					<xs:attribute name="u">
						<xs:simpleType><xs:union memberTypes="A B"/></xs:simpleType>
					</xs:attribute>
				</xs:complexType>
			</xs:element>
		</xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:simpleType name="A"><xs:restriction base="xs:string"><xs:enumeration value="alpha"/></xs:restriction></xs:simpleType>
			<xs:simpleType name="B"><xs:restriction base="xs:string"><xs:enumeration value="beta"/></xs:restriction></xs:simpleType>
			<xs:element name="r">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="first">
							<xs:complexType>
								<xs:attribute name="u"><xs:simpleType><xs:union memberTypes="A B"/></xs:simpleType></xs:attribute>
							</xs:complexType>
						</xs:element>
						<xs:element name="x" type="A"/>
						<xs:element name="y" type="B"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`,
	}) {
		c := must_compile_xsd(t, schema_src)
		defer destroy(c)
		if strings.contains(schema_src, `name="first"`) {
			expect_xml(t, c, `<r><first u="alpha"/><x>alpha</x><y>beta</y></r>`, true)
			expect_xml(t, c, `<r><first u="alpha"/><x>beta</x><y>beta</y></r>`, false)
			expect_xml(t, c, `<r><first u="alpha"/><x>alpha</x><y>alpha</y></r>`, false)
		} else {
			expect_xml(t, c, `<r u="alpha"><x>alpha</x><y>beta</y></r>`, true)
			expect_xml(t, c, `<r u="alpha"><x>beta</x><y>beta</y></r>`, false)
		}
	}

	// Attribute restriction omitting `type` preserves inherited `xs:integer` and `fixed`.
	c_attr := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:complexType name="Base">
			<xs:sequence><xs:element name="v" type="xs:string"/></xs:sequence>
			<xs:attribute name="code" type="xs:integer" fixed="7"/>
		</xs:complexType>
		<xs:complexType name="Sub">
			<xs:complexContent>
				<xs:restriction base="Base">
					<xs:sequence><xs:element name="v" type="xs:string"/></xs:sequence>
					<xs:attribute name="code" use="required"/>
				</xs:restriction>
			</xs:complexContent>
		</xs:complexType>
		<xs:element name="r" type="Sub"/>
	</xs:schema>`, {attributes = .At_Prefix})
	defer destroy(c_attr)
	expect_json(t, c_attr, `{"r":{"v":"hi","@code":7}}`, true)
	expect_json(t, c_attr, `{"r":{"v":"hi","@code":8}}`, false)
	expect_json(t, c_attr, `{"r":{"v":"hi","@code":"abc"}}`, false)
	expect_json(t, c_attr, `{"r":{"v":"hi"}}`, false)

	// Local namespace binding on `<xs:attributeGroup xmlns:p="urn:t" ref="p:Attrs"/>`.
	c_ag := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:t">
		<xs:attributeGroup name="Attrs">
			<xs:attribute name="id" type="xs:integer" use="required"/>
		</xs:attributeGroup>
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence><xs:element name="x" type="xs:string"/></xs:sequence>
				<xs:attributeGroup xmlns:p="urn:t" ref="p:Attrs"/>
			</xs:complexType>
		</xs:element>
	</xs:schema>`, {attributes = .At_Prefix})
	defer destroy(c_ag)
	expect_json(t, c_ag, `{"r":{"x":"ok","@id":5}}`, true)
	expect_json(t, c_ag, `{"r":{"x":"ok"}}`, false)

	// `<xs:anyAttribute/>` under `.At_Prefix`.
	c_anyattr := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence><xs:element name="x" type="xs:string"/></xs:sequence>
				<xs:anyAttribute/>
			</xs:complexType>
		</xs:element>
	</xs:schema>`, {attributes = .At_Prefix})
	defer destroy(c_anyattr)
	expect_json(t, c_anyattr, `{"r":{"x":"ok","@custom":"allowed"}}`, true)

	// `.Flat_Members` colliding required attribute reports `.Unsupported`.
	{
		e := xsd_compile_error(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="r">
				<xs:complexType>
					<xs:sequence><xs:element name="id" type="xs:string"/></xs:sequence>
					<xs:attribute name="id" type="xs:integer" use="required"/>
				</xs:complexType>
			</xs:element>
		</xs:schema>`, {attributes = .Flat_Members})
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Unsupported)
		testing.expect_value(t, e.name, "id")
	}

	// Inline `<xs:simpleType>` inside `<xs:simpleContent><xs:restriction>`.
	c_inline_sc := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:complexType name="Base">
			<xs:simpleContent>
				<xs:extension base="xs:string">
					<xs:attribute name="lang" type="xs:string" use="required"/>
				</xs:extension>
			</xs:simpleContent>
		</xs:complexType>
		<xs:complexType name="Short">
			<xs:simpleContent>
				<xs:restriction base="Base">
					<xs:simpleType>
						<xs:restriction base="xs:string">
							<xs:maxLength value="3"/>
						</xs:restriction>
					</xs:simpleType>
				</xs:restriction>
			</xs:simpleContent>
		</xs:complexType>
		<xs:element name="r" type="Short"/>
	</xs:schema>`, {attributes = .At_Prefix})
	defer destroy(c_inline_sc)
	expect_json(t, c_inline_sc, `{"r":{"#text":"abc","@lang":"en"}}`, true)
	expect_json(t, c_inline_sc, `{"r":{"#text":"abcd","@lang":"en"}}`, false)
	expect_json(t, c_inline_sc, `{"r":{"#text":"abc"}}`, false)

	// Invalid `fixed` or `default` literals on elements and attributes fail `.Bad_Facet` in all modes.
	for bad in ([?]string{
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="n" type="xs:integer" fixed="abc"/></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="n" type="xs:integer" default="abc"/></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:attribute name="n" type="xs:integer" fixed="abc"/></xs:complexType></xs:element></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:attribute name="n" type="xs:integer" default="abc"/></xs:complexType></xs:element></xs:schema>`,
	}) {
		e1 := xsd_compile_error(t, bad)
		testing.expect_value(t, e1.kind, xsd.Error_Kind.Bad_Facet)
		xsd.error_destroy(&e1)
		e2 := xsd_compile_error(t, bad, {attributes = .At_Prefix})
		testing.expect_value(t, e2.kind, xsd.Error_Kind.Bad_Facet)
		xsd.error_destroy(&e2)
	}
}

@(test)
xsd_simple_types_lists_temporals_and_facets :: proc(t: ^testing.T) {
	util.deadline(t)

	// `xs:hexBinary` octet length and `xs:list` item counts + itemType pattern.
	c_bin_list := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:simpleType name="Code2">
			<xs:restriction base="xs:string"><xs:pattern value="[A-Z]{2}"/></xs:restriction>
		</xs:simpleType>
		<xs:simpleType name="CodeList">
			<xs:restriction>
				<xs:simpleType><xs:list itemType="Code2"/></xs:simpleType>
				<xs:minLength value="2"/>
				<xs:maxLength value="3"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:simpleType name="Octets4">
			<xs:restriction base="xs:hexBinary"><xs:length value="4"/></xs:restriction>
		</xs:simpleType>
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="hex" type="Octets4"/>
					<xs:element name="codes" type="CodeList"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_bin_list)
	expect_json(t, c_bin_list, `{"r":{"hex":"DEADBEEF","codes":" AA BB "}}`, true)
	expect_json(t, c_bin_list, `{"r":{"hex":"00112233","codes":"AA BB CC"}}`, true)
	expect_json(t, c_bin_list, `{"r":{"hex":"DEAD","codes":"AA BB"}}`, false)
	expect_json(t, c_bin_list, `{"r":{"hex":"DEADBEEF","codes":"AA"}}`, false)
	expect_json(t, c_bin_list, `{"r":{"hex":"DEADBEEF","codes":"AA BB CC DD"}}`, false)
	expect_json(t, c_bin_list, `{"r":{"hex":"DEADBEEF","codes":"AA bb"}}`, false)
	expect_json(t, c_bin_list, `{"r":{"hex":"DEADBEEF","codes":null}}`, false)

	// `xs:list` inline item restriction validates `base="..."` before applying `enumeration`.
	{
		e := xsd_compile_error(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="v">
				<xs:simpleType>
					<xs:list>
						<xs:simpleType>
							<xs:restriction base="NonExistentBase">
								<xs:enumeration value="a"/>
							</xs:restriction>
						</xs:simpleType>
					</xs:list>
				</xs:simpleType>
			</xs:element>
		</xs:schema>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Unresolved_Ref)
	}

	// W3C lexical patterns for date, dateTime, dateTimeStamp, time, duration, multiline base64Binary.
	c_temp := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="d" type="xs:date" minOccurs="0"/>
					<xs:element name="dt" type="xs:dateTime" minOccurs="0"/>
					<xs:element name="dts" type="xs:dateTimeStamp" minOccurs="0"/>
					<xs:element name="t" type="xs:time" minOccurs="0"/>
					<xs:element name="dur" type="xs:duration" minOccurs="0"/>
					<xs:element name="b64" type="xs:base64Binary" minOccurs="0"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_temp)
	expect_json(t, c_temp, `{"r":{"d":"2026-04-01Z","dt":"2026-04-01T12:00:00","dts":"2026-04-01T12:00:00+02:00","t":"08:30:00","dur":"-P1Y2D","b64":"SGVs\nbG8="}}`, true)
	expect_json(t, c_temp, `{"r":{"d":"2026-04-01+02:00","dur":"PT1.5S"}}`, true)
	expect_json(t, c_temp, `{"r":{"d":"2026-13-01"}}`, false)
	// Leap days: the lexical pattern admits 02-29, the scalar calendar check rejects non-leap years.
	expect_json(t, c_temp, `{"r":{"d":"2024-02-29"}}`, true)
	expect_json(t, c_temp, `{"r":{"d":"2000-02-29Z"}}`, true)
	expect_json(t, c_temp, `{"r":{"d":"-0004-02-29"}}`, true)
	expect_json(t, c_temp, `{"r":{"d":"2025-02-29"}}`, false)
	expect_json(t, c_temp, `{"r":{"d":"1900-02-29"}}`, false)
	expect_json(t, c_temp, `{"r":{"d":"2026-04-31"}}`, false)
	expect_json(t, c_temp, `{"r":{"dt":"2024-02-29T12:00:00Z"}}`, true)
	expect_json(t, c_temp, `{"r":{"dt":"2025-02-29T12:00:00Z"}}`, false)
	expect_json(t, c_temp, `{"r":{"dts":"2024-02-29T12:00:00+02:00"}}`, true)
	expect_json(t, c_temp, `{"r":{"dts":"2025-02-29T12:00:00+02:00"}}`, false)
	expect_json(t, c_temp, `{"r":{"dts":"2026-04-01T12:00:00"}}`, false)
	expect_json(t, c_temp, `{"r":{"dur":"P1W"}}`, false)
	expect_json(t, c_temp, `{"r":{"dur":"P"}}`, false)
	expect_json(t, c_temp, `{"r":{"dur":"PT"}}`, false)

	// Temporal range facet returns `.Unsupported`.
	{
		e := xsd_compile_error(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="d"><xs:simpleType><xs:restriction base="xs:date"><xs:minInclusive value="2020-01-01"/></xs:restriction></xs:simpleType></xs:element>
		</xs:schema>`)
		defer xsd.error_destroy(&e)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Unsupported)
	}

	// `enumeration`/`fixed` on `xs:union` and `nillable` + `fixed`.
	c_u := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:simpleType name="Val">
			<xs:union memberTypes="xs:integer xs:boolean xs:string"/>
		</xs:simpleType>
		<xs:simpleType name="ValEnum">
			<xs:restriction base="Val">
				<xs:enumeration value="42"/>
				<xs:enumeration value="true"/>
				<xs:enumeration value="auto"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="u" type="ValEnum"/>
					<xs:element name="f" type="Val" fixed="42" nillable="true"/>
					<xs:element name="nf" type="xs:string" fixed="v1" nillable="true"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_u)
	expect_json(t, c_u, `{"r":{"u":42,"f":42,"nf":"v1"}}`, true)
	expect_json(t, c_u, `{"r":{"u":true,"f":null,"nf":null}}`, true)
	expect_json(t, c_u, `{"r":{"u":"auto","f":42,"nf":null}}`, true)
	expect_json(t, c_u, `{"r":{"u":99,"f":42,"nf":"v1"}}`, false)
	expect_json(t, c_u, `{"r":{"u":42,"f":42,"nf":"v2"}}`, false)

	// Contradictory numeric and length facets fail `.Bad_Facet`.
	for bad_xsd in ([?]string{
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="x"><xs:simpleType><xs:restriction base="xs:integer"><xs:minInclusive value="10"/><xs:maxInclusive value="5"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="x"><xs:simpleType><xs:restriction base="xs:integer"><xs:minExclusive value="5"/><xs:maxInclusive value="5"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`,
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="x"><xs:simpleType><xs:restriction base="xs:string"><xs:minLength value="5"/><xs:maxLength value="2"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`,
	}) {
		e := xsd_compile_error(t, bad_xsd)
		testing.expect_value(t, e.kind, xsd.Error_Kind.Bad_Facet)
		xsd.error_destroy(&e)
	}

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
		strings.write_string(&sb, `<xs:element name="t`)
		// simple unique name from index
		if idx >= 10 { strings.write_byte(&sb, u8('0' + idx / 10)) }
		strings.write_byte(&sb, u8('0' + idx % 10))
		strings.write_string(&sb, `" type="xs:`)
		strings.write_string(&sb, bt)
		strings.write_string(&sb, `" minOccurs="0"/>`)
	}
	strings.write_string(&sb, `</xs:sequence></xs:complexType></xs:element></xs:schema>`)
	c_all := must_compile_xsd(t, strings.to_string(sb))
	defer destroy(c_all)
	expect_json(t, c_all, `{"all":{}}`, true)
}

@(test)
xsd_pattern_particle_attr_ns_and_budget_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Multi-byte UTF-8 atoms before `?`, `*`, `{0,...}` are nullable so empty `<v/>` matches.
	c_utf8 := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="q" minOccurs="0"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="é?"/></xs:restriction></xs:simpleType></xs:element>
					<xs:element name="s" minOccurs="0"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="€*"/></xs:restriction></xs:simpleType></xs:element>
					<xs:element name="b" minOccurs="0"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="é{0,2}"/></xs:restriction></xs:simpleType></xs:element>
					<xs:element name="p" minOccurs="0"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="é+"/></xs:restriction></xs:simpleType></xs:element>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_utf8)
	expect_xml(t, c_utf8, `<r><q/><s/><b/></r>`, true)
	expect_xml(t, c_utf8, `<r><q>é</q><s>€€</s><b>éé</b><p>é</p></r>`, true)
	expect_xml(t, c_utf8, `<r><p/></r>`, false)

	// 2. Dead `maxOccurs="0"` particle must not pollute a live same-named sibling's type.
	c_dead := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="a" type="xs:string" minOccurs="0" maxOccurs="0"/>
					<xs:element name="a" type="xs:integer" minOccurs="1" maxOccurs="1"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_dead)
	expect_json(t, c_dead, `{"r":{"a":42}}`, true)
	expect_json(t, c_dead, `{"r":{"a":"oops"}}`, false)

	c_dead_choice := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:choice>
					<xs:element name="a" type="xs:string" minOccurs="0" maxOccurs="0"/>
					<xs:element name="a" type="xs:integer" minOccurs="1" maxOccurs="1"/>
				</xs:choice>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_dead_choice)
	expect_json(t, c_dead_choice, `{"r":{"a":7}}`, true)
	expect_json(t, c_dead_choice, `{"r":{"a":"oops"}}`, false)

	// 3. Attribute ref with `fixed` must not inherit conflicting `default` from global attribute.
	c_attr_ref := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:attribute name="mode" type="xs:string" default="auto"/>
		<xs:element name="r">
			<xs:complexType>
				<xs:attribute ref="mode" fixed="strict"/>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_attr_ref)
	expect_xml(t, c_attr_ref, `<r mode="strict"/>`, true)
	expect_xml(t, c_attr_ref, `<r mode="auto"/>`, false)

	// 4. Nested `xmlns` override inside a grouped `<xs:element>` array.
	c_ns := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="r">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="a" type="xs:integer"/>
					<xs:element xmlns:xs="http://www.w3.org/2001/XMLSchema" name="b" type="xs:string"/>
					<xs:element xmlns:xs="urn:not-xsd" name="ignored" type="xs:string"/>
				</xs:sequence>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c_ns)
	expect_json(t, c_ns, `{"r":{"a":1,"b":"ok"}}`, true)
	expect_json(t, c_ns, `{"r":{"a":1,"b":"ok","ignored":"no"}}`, false)

	// 5. Large `budget` values (`max(u32)` depth/nodes, `max(u64)` memory) must not overflow/wrap.
	c_bud := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:element name="x" type="xs:string"/>
	</xs:schema>`, {budget = {depth = max(u32), nodes = max(u32), memory = max(u64)}})
	defer destroy(c_bud)
	expect_json(t, c_bud, `{"x":"hi"}`, true)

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
	expect_xml(t, c_deep, `<r><a>1</a><b>2</b></r>`, true)
	expect_xml(t, c_deep, `<r><b>2</b><a>1</a></r>`, false)
}

@(test)
xsd_wildcards_and_root_candidates :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Multi-root XSD populates `meta.root_candidates == 2`; referenced child global leaves `root_candidates == 1`.
	{
		c2 := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="alpha" type="xs:string"/>
			<xs:element name="beta" type="xs:integer"/>
		</xs:schema>`)
		defer destroy(c2)
		testing.expect_value(t, c2.meta.root_candidates, 2)

		c1 := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="parent">
				<xs:complexType><xs:sequence><xs:element ref="child"/></xs:sequence></xs:complexType>
			</xs:element>
			<xs:element name="child" type="xs:string"/>
		</xs:schema>`)
		defer destroy(c1)
		testing.expect_value(t, c1.meta.root_candidates, 1)
	}

	// 2. Invalid `processContents` on `<xs:any>` and `<xs:anyAttribute>` fails with `.Syntax`.
	{
		c_bad1, err1 := compile_xsd(transmute([]u8)string(`
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="r"><xs:complexType><xs:sequence><xs:any processContents="bogus"/></xs:sequence></xs:complexType></xs:element>
		</xs:schema>`))
		testing.expect(t, c_bad1 == nil)
		testing.expect_value(t, err1.kind, xsd.Error_Kind.Syntax)
		xsd.error_destroy(&err1)

		c_bad2, err2 := compile_xsd(transmute([]u8)string(`
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="r"><xs:complexType><xs:anyAttribute processContents="bogus"/></xs:complexType></xs:element>
		</xs:schema>`))
		testing.expect(t, c_bad2 == nil)
		testing.expect_value(t, err2.kind, xsd.Error_Kind.Syntax)
		xsd.error_destroy(&err2)
	}

	// 3. `namespace="urn:foo"` with `strict` (default), `lax`, and `skip`.
	{
		c_strict := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:foo" xmlns:tns="urn:foo">
			<xs:element name="box">
				<xs:complexType><xs:sequence><xs:any namespace="urn:foo" processContents="strict" minOccurs="0" maxOccurs="unbounded"/></xs:sequence></xs:complexType>
			</xs:element>
			<xs:element name="num" type="xs:integer"/>
		</xs:schema>`)
		defer destroy(c_strict)
		expect_xml(t, c_strict, `<box xmlns="urn:foo"><num>42</num></box>`, true)
		expect_xml(t, c_strict, `<box xmlns="urn:foo"><num>not-an-int</num></box>`, false)
		expect_xml(t, c_strict, `<box xmlns="urn:foo"><z/></box>`, false)
		expect_xml(t, c_strict, `<box xmlns="urn:foo"><u:z xmlns:u="urn:foo"/></box>`, false)
		expect_xml(t, c_strict, `<box xmlns="urn:foo"><z xmlns=""/></box>`, false)
		expect_xml(t, c_strict, `<box xmlns="urn:foo"><o:num xmlns:o="urn:other">42</o:num></box>`, false)

		c_lax := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:foo">
			<xs:element name="box">
				<xs:complexType><xs:sequence><xs:any namespace="urn:foo" processContents="lax" minOccurs="0" maxOccurs="unbounded"/></xs:sequence></xs:complexType>
			</xs:element>
			<xs:element name="num" type="xs:integer"/>
		</xs:schema>`)
		defer destroy(c_lax)
		expect_xml(t, c_lax, `<box xmlns="urn:foo"><num>42</num></box>`, true)
		expect_xml(t, c_lax, `<box xmlns="urn:foo"><num>bad</num></box>`, false)
		expect_xml(t, c_lax, `<box xmlns="urn:foo"><u:z xmlns:u="urn:foo">anything</u:z></box>`, true)
		expect_xml(t, c_lax, `<box xmlns="urn:foo"><o:z xmlns:o="urn:other"/></box>`, false)

		c_skip := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:foo">
			<xs:element name="box">
				<xs:complexType><xs:sequence><xs:any namespace="urn:foo" processContents="skip" minOccurs="0" maxOccurs="unbounded"/></xs:sequence></xs:complexType>
			</xs:element>
			<xs:element name="num" type="xs:integer"/>
		</xs:schema>`)
		defer destroy(c_skip)
		expect_xml(t, c_skip, `<box xmlns="urn:foo"><num>even-non-int</num></box>`, true)
		expect_xml(t, c_skip, `<box xmlns="urn:foo"><o:z xmlns:o="urn:other"/></box>`, false)
	}

	// 4. `##other`, `##local`, and `##targetNamespace` on `<xs:any>`.
	{
		c_other := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:main">
			<xs:element name="r">
				<xs:complexType><xs:sequence><xs:any namespace="##other" processContents="skip" minOccurs="0" maxOccurs="unbounded"/></xs:sequence></xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c_other)
		expect_xml(t, c_other, `<r xmlns="urn:main"><ext:x xmlns:ext="urn:ext">ok</ext:x></r>`, true)
		expect_xml(t, c_other, `<r xmlns="urn:main"><same/></r>`, false)
		expect_xml(t, c_other, `<r xmlns="urn:main"><local xmlns=""/></r>`, false)

		c_local := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:main">
			<xs:element name="r">
				<xs:complexType><xs:sequence><xs:any namespace="##local" processContents="skip" minOccurs="0" maxOccurs="unbounded"/></xs:sequence></xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c_local)
		expect_xml(t, c_local, `<r xmlns="urn:main"><local xmlns=""/></r>`, true)
		expect_xml(t, c_local, `<r xmlns="urn:main"><same/></r>`, false)
		expect_xml(t, c_local, `<r xmlns="urn:main"><ext:x xmlns:ext="urn:ext"/></r>`, false)

		c_tns := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:main">
			<xs:element name="r">
				<xs:complexType><xs:sequence><xs:any namespace="##targetNamespace" processContents="skip" minOccurs="0" maxOccurs="unbounded"/></xs:sequence></xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c_tns)
		expect_xml(t, c_tns, `<r xmlns="urn:main"><ok/></r>`, true)
		expect_xml(t, c_tns, `<r xmlns="urn:main"><local xmlns=""/></r>`, false)
		expect_xml(t, c_tns, `<r xmlns="urn:main"><ext:x xmlns:ext="urn:ext"/></r>`, false)
	}

	// 5. `<xs:anyAttribute>` with `namespace` and `processContents` (`strict`, `lax`, `skip`).
	{
		c_aa_other := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:main">
			<xs:element name="r">
				<xs:complexType>
					<xs:anyAttribute namespace="##other" processContents="skip"/>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c_aa_other)
		expect_xml(t, c_aa_other, `<r xmlns="urn:main" xmlns:ext="urn:ext" ext:flag="1"/>`, true)
		expect_xml(t, c_aa_other, `<r xmlns="urn:main" unprefixed="1"/>`, false)
		expect_xml(t, c_aa_other, `<r xmlns="urn:main" xmlns:m="urn:main" m:same="1"/>`, false)

		c_aa_strict := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:attribute name="ver" type="xs:integer"/>
			<xs:element name="r">
				<xs:complexType>
					<xs:anyAttribute namespace="##local" processContents="strict"/>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c_aa_strict)
		expect_xml(t, c_aa_strict, `<r ver="3"/>`, true)
		expect_xml(t, c_aa_strict, `<r ver="abc"/>`, false)
		expect_xml(t, c_aa_strict, `<r undeclared="1"/>`, false)

		c_aa_lax := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:attribute name="ver" type="xs:integer"/>
			<xs:element name="r">
				<xs:complexType>
					<xs:anyAttribute namespace="##local" processContents="lax"/>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c_aa_lax)
		expect_xml(t, c_aa_lax, `<r ver="3" extra="anything"/>`, true)
		expect_xml(t, c_aa_lax, `<r ver="bad"/>`, false)
		expect_xml(t, c_aa_lax, `<r xmlns:ext="urn:ext" ext:a="1"/>`, false)
	}
}

@(test)
xsd_sample_emits_valid_xml_with_ns_and_attrs :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile_xsd(t, `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:example:order">
		<xs:element name="order">
			<xs:complexType>
				<xs:sequence>
					<xs:element name="customer" type="xs:string"/>
					<xs:element name="item" maxOccurs="unbounded">
						<xs:complexType>
							<xs:simpleContent>
								<xs:extension base="xs:string">
									<xs:attribute name="sku" type="xs:string" use="required"/>
									<xs:attribute name="qty" type="xs:integer" use="required"/>
								</xs:extension>
							</xs:simpleContent>
						</xs:complexType>
					</xs:element>
				</xs:sequence>
				<xs:attribute name="id" type="xs:integer" use="required"/>
			</xs:complexType>
		</xs:element>
	</xs:schema>`)
	defer destroy(c)

	docs, serr := schema.sample(&c.description, {seed = 7, count = 3})
	testing.expect_value(t, serr.kind, schema.Error_Kind.None)
	defer {
		for &d in docs { tape.destroy_document(&d) }
		delete(docs)
	}
	testing.expect_value(t, len(docs), 3)

	for &d in docs {
		// Direct document check passes (activates `h.xml_active` & `h.is_xml`).
		dres := check.check_document(&d, &c.plan)
		testing.expectf(t, dres.valid, "direct check_document failed: %v %s %s", dres.err.kind, dres.err.keyword, dres.err.instance_location)
		check.result_destroy(&dres)

		// Round-tripped XML bytes via `xml.write` pass both streaming & document XSD validation.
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
}

@(test)
xsd_calendar_dedup_value_and_bare_leaf :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Two sibling properties with the exact same regex pattern (sharing one compiled
	// `b.programs` pointer) where one has `xsd_calendar = true` and one `false` must NOT
	// be deduplicated into a single leaf in `plan_resolve.leaf_bytes` (in either order).
	for date_first in ([2]bool{false, true}) {
		b := mock.db_init()
		pat := `^[0-9]{4}-[0-9]{2}-[0-9]{2}$`
		raw_n := mock.make_node({.String}, {pattern = pat})
		cal_n := mock.make_node({.String}, {pattern = pat})
		cal_n.xsd_calendar = true
		raw_id := mock.db_node(&b, raw_n)
		cal_id := mock.db_node(&b, cal_n)
		members := [2]rules.Member{
			{name = "real_date", node = cal_id, required = true},
			{name = "raw_pat", node = raw_id, required = true},
		} if date_first else [2]rules.Member{
			{name = "raw_pat", node = raw_id, required = true},
			{name = "real_date", node = cal_id, required = true},
		}
		b.d.root = mock.db_node(&b, mock.db_object(&b, {members = members[:], additional = rules.NONE, keys = rules.NONE}))
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		r_ok := mock.check_text(`{"raw_pat":"2023-02-29","real_date":"2024-02-29"}`, &plan)
		defer check.result_destroy(&r_ok)
		testing.expectf(t, r_ok.valid, "date_first=%v: expected raw_pat=2023-02-29 + real_date=2024-02-29 to pass, got %v", date_first, r_ok.err.kind)

		r_bad := mock.check_text(`{"raw_pat":"2024-02-29","real_date":"2023-02-29"}`, &plan)
		defer check.result_destroy(&r_bad)
		testing.expectf(t, !r_bad.valid, "date_first=%v: expected real_date=2023-02-29 to fail", date_first)
	}

	// 2. XSD `xs:date` enforces calendar leap years across XML, JSON, and `check.check_value`.
	{
		c := must_compile_xsd(t, `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:element name="r">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="raw_pat">
							<xs:simpleType>
								<xs:restriction base="xs:string">
									<xs:pattern value="[0-9]{4}-[0-9]{2}-[0-9]{2}"/>
								</xs:restriction>
							</xs:simpleType>
						</xs:element>
						<xs:element name="real_date" type="xs:date"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`)
		defer destroy(c)
		expect_json(t, c, `{"r":{"raw_pat":"2023-02-29","real_date":"2024-02-29"}}`, true)
		expect_json(t, c, `{"r":{"raw_pat":"2024-02-29","real_date":"2023-02-29"}}`, false)
		expect_xml(t, c, `<r><raw_pat>2023-02-29</raw_pat><real_date>2024-02-29</real_date></r>`, true)
		expect_xml(t, c, `<r><raw_pat>2024-02-29</raw_pat><real_date>2023-02-29</real_date></r>`, false)

		good_inner := [2]rules.Member_Value{
			{key = "raw_pat", value = rules.Value(string("2023-02-29"))},
			{key = "real_date", value = rules.Value(string("2024-02-29"))},
		}
		good_root := [1]rules.Member_Value{{key = "r", value = rules.Value(good_inner[:])}}
		rg := check.check_value(rules.Value(good_root[:]), &c.plan)
		defer check.result_destroy(&rg)
		testing.expect(t, rg.valid)

		bad_inner := [2]rules.Member_Value{
			{key = "raw_pat", value = rules.Value(string("2024-02-29"))},
			{key = "real_date", value = rules.Value(string("2023-02-29"))},
		}
		bad_root := [1]rules.Member_Value{{key = "r", value = rules.Value(bad_inner[:])}}
		rb := check.check_value(rules.Value(bad_root[:]), &c.plan)
		defer check.result_destroy(&rb)
		testing.expect(t, !rb.valid)
	}

	// 3. Bare `xsd_calendar` node without pattern must not hit Pure_String / ASCII fast-path / trivial shortcuts.
	{
		b := mock.db_init()
		n := mock.make_node({.String})
		n.xsd_calendar = true
		b.d.root = mock.db_node(&b, n)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		ok_r := mock.check_text(`"2024-02-29"`, &plan)
		defer check.result_destroy(&ok_r)
		testing.expect(t, ok_r.valid)

		bad_r := mock.check_text(`"2023-02-29"`, &plan)
		defer check.result_destroy(&bad_r)
		testing.expect(t, !bad_r.valid)

		bad_v := check.check_value(rules.Value(string("2023-02-29")), &plan)
		defer check.result_destroy(&bad_v)
		testing.expect(t, !bad_v.valid)
	}
}
