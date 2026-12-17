package stury_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/gen"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"
import "stury:stury"
import "stury:testkit"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

@(private = "file")
ORDER_XSD_V1 :: `
<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
	<xs:element name="order">
		<xs:complexType>
			<xs:sequence>
				<xs:element name="id" type="xs:positiveInteger"/>
				<xs:element name="customer" type="xs:string"/>
				<xs:element name="item" type="xs:string" minOccurs="1" maxOccurs="unbounded"/>
			</xs:sequence>
		</xs:complexType>
	</xs:element>
</xs:schema>`

@(private = "file")
ORDER_XSD_V2 :: `
<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
	<xs:element name="order">
		<xs:complexType>
			<xs:sequence>
				<xs:element name="id" type="xs:positiveInteger"/>
				<xs:element name="customer" type="xs:string"/>
				<xs:element name="item" type="xs:string" minOccurs="1" maxOccurs="unbounded"/>
				<xs:element name="coupon" type="xs:string" minOccurs="0"/>
			</xs:sequence>
		</xs:complexType>
	</xs:element>
</xs:schema>`

@(private = "file")
BOOK_DTD_V1 :: `
<!ELEMENT book (title, author, tag*)>
<!ELEMENT title (#PCDATA)>
<!ELEMENT author (#PCDATA)>
<!ELEMENT tag (#PCDATA)>
`

@(private = "file")
BOOK_DTD_V2 :: `
<!ELEMENT book (title, author, tag*, subtitle?)>
<!ELEMENT title (#PCDATA)>
<!ELEMENT author (#PCDATA)>
<!ELEMENT tag (#PCDATA)>
<!ELEMENT subtitle (#PCDATA)>
`

@(test)
xsd_and_dtd_cross_format_facade_diff_sample_odin_and_filter :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `stury.schema_compile_xsd` (bytes) & `stury.schema_compile_dtd` across JSON, YAML, TOML, XML.
	sc_xsd, xerr := stury.schema_compile_xsd(transmute([]u8)string(ORDER_XSD_V1), {budget = {nodes = 50_000}})
	testing.expect_value(t, xerr.kind, xsd.Error_Kind.None)
	defer stury.destroy(sc_xsd)
	xext, is_xml := sc_xsd.description.ext.(rules.Xml_Schema_Ext)
	testing.expect(t, is_xml)
	testing.expect_value(t, xext.root_element, "order")
	testing.expect_value(t, sc_xsd.opts.budget.nodes, u32(50_000))

	r_json := stury.check_schema(transmute([]u8)string(`{"order":{"id":10,"customer":"Ada","item":["book"]}}`), json.Spec.Json, sc_xsd)
	r_yaml := stury.check_schema(transmute([]u8)string("order:\n  id: 10\n  customer: Ada\n  item:\n    - book\n"), yaml.Spec.Yaml_1_2, sc_xsd)
	r_toml := stury.check_schema(transmute([]u8)string("[order]\nid = 10\ncustomer = \"Ada\"\nitem = [\"book\"]\n"), toml.Spec.Toml_1_1, sc_xsd)
	// Zero-flag XML validation (schema-guided scalar + single/repeated item) AND streaming `opts.format = tape.Xml_Options{infer = true}`.
	r_xml := stury.check_schema(transmute([]u8)string(`<order><id>10</id><customer>12345</customer><item>book</item></order>`), xml.Spec.Xml, sc_xsd)
	r_xml_inf := stury.check_schema(transmute([]u8)string(`<order><id>10</id><customer>Ada</customer><item>book</item></order>`), xml.Spec.Xml, sc_xsd, {format = tape.Xml_Options{infer = true}})
	r_bad := stury.check_schema(transmute([]u8)string(`{"order":{"id":0,"customer":"Ada","item":["book"]}}`), json.Spec.Json, sc_xsd)
	defer {
		stury.destroy(&r_json)
		stury.destroy(&r_yaml)
		stury.destroy(&r_toml)
		stury.destroy(&r_xml)
		stury.destroy(&r_xml_inf)
		stury.destroy(&r_bad)
	}
	testing.expect(t, r_json.valid && r_yaml.valid && r_toml.valid && r_xml.valid && r_xml_inf.valid && !r_bad.valid)

	// Overloaded `stury.schema_compile_xsd(&xdoc)` directly from a pre-built XML document.
	xdoc, xberr := xml.build(transmute([]u8)string(ORDER_XSD_V2))
	testing.expect_value(t, xberr, tape.Error(nil))
	defer tape.destroy_document(&xdoc)
	sc_xsd_v2, xerr2 := stury.schema_compile_xsd(&xdoc)
	testing.expect_value(t, xerr2.kind, xsd.Error_Kind.None)
	defer stury.destroy(sc_xsd_v2)

	// 2. Schema compatibility diff (`schema.compare`): v1 -> v2 adding optional `coupon` is backward compatible.
	cmp_xsd, cerr := schema.compare(sc_xsd.description, sc_xsd_v2.description)
	testing.expect_value(t, cerr, nil)
	defer schema.comparison_destroy(&cmp_xsd)
	testing.expect_value(t, cmp_xsd.old_in_new.verdict, schema.Verdict.Yes)
	testing.expect_value(t, cmp_xsd.new_in_old.verdict, schema.Verdict.No)

	sc_dtd1, derr1 := stury.schema_compile_dtd(transmute([]u8)string(BOOK_DTD_V1))
	testing.expect_value(t, derr1.kind, xsd.Error_Kind.None)
	defer stury.destroy(sc_dtd1)
	sc_dtd2, derr2 := stury.schema_compile_dtd(transmute([]u8)string(BOOK_DTD_V2))
	testing.expect_value(t, derr2.kind, xsd.Error_Kind.None)
	defer stury.destroy(sc_dtd2)

	cmp_dtd, dcerr := schema.compare(sc_dtd1.description, sc_dtd2.description)
	testing.expect_value(t, dcerr, nil)
	defer schema.comparison_destroy(&cmp_dtd)
	testing.expect_value(t, cmp_dtd.old_in_new.verdict, schema.Verdict.Yes)

	// 3. `schema.sample` generates valid samples for both XSD and DTD.
	xsamps, xserr := schema.sample(sc_xsd.description, {seed = 7, count = 2})
	testing.expect_value(t, xserr.kind, schema.Error_Kind.None)
	defer {
		for &d in xsamps { tape.destroy_document(&d) }
		delete(xsamps)
	}
	testing.expect_value(t, len(xsamps), 2)
	for &d in xsamps {
		cr := stury.check_document(&d, sc_xsd)
		testing.expect(t, cr.valid)
		stury.destroy(&cr)
	}

	dsamps, dserr := schema.sample(sc_dtd1.description, {seed = 9, count = 2})
	testing.expect_value(t, dserr.kind, schema.Error_Kind.None)
	defer {
		for &d in dsamps { tape.destroy_document(&d) }
		delete(dsamps)
	}
	testing.expect_value(t, len(dsamps), 2)

	// 4. `gen.write_odin` generates clean Odin types for both XSD and DTD.
	odin_xsd, oerr1 := gen.write_odin(sc_xsd.description, "order_types")
	testing.expect_value(t, oerr1, nil)
	defer delete(odin_xsd)
	testing.expect(t, strings.contains(odin_xsd, "package order_types") && strings.contains(odin_xsd, "customer"), odin_xsd)

	odin_dtd, oerr2 := gen.write_odin(sc_dtd1.description, "book_types")
	testing.expect_value(t, oerr2, nil)
	defer delete(odin_dtd)
	testing.expect(t, strings.contains(odin_dtd, "package book_types") && strings.contains(odin_dtd, "title"), odin_dtd)

	// 5. Static filter checking (`engine.check_filter_paths`) catches typos against XSD & DTD.
	prog_bad, jperrs := jq.compile(".order.custmoer")
	testing.expect_value(t, len(jperrs), 0)
	defer jq.destroy_program(prog_bad)
	paths, p_err := jq.static_paths(prog_bad)
	testing.expect_value(t, p_err, nil)
	defer query.destroy_demand_paths(paths, context.allocator)
	fc_res, fc_err := engine.check_filter_paths(paths, sc_xsd.description, {lang = .Jq})
	testing.expect_value(t, fc_err, nil)
	defer engine.filter_check_result_destroy(&fc_res)
	testing.expect(t, !fc_res.valid && len(fc_res.errors) == 1 && fc_res.errors[0].suggestion == "customer")
}
