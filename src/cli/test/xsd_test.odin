package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_xsd_and_dtd_end_to_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	order_xsd :: proc(extra: string) -> string {
		return strings.concatenate({
			`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="order"><xs:complexType><xs:sequence>` +
			`<xs:element name="id" type="xs:positiveInteger"/><xs:element name="customer" type="xs:string"/>` +
			`<xs:element name="item" type="xs:string" minOccurs="1" maxOccurs="unbounded"/>`,
			extra,
			`</xs:sequence></xs:complexType></xs:element></xs:schema>`,
		}, context.temp_allocator)
	}
	xsd_v1 := order_xsd("")
	xsd_v2 := order_xsd(`<xs:element name="note" type="xs:string" minOccurs="0"/>`)

	dtd_v1 :: `
	<!ELEMENT catalog (title, book+)>
	<!ELEMENT title (#PCDATA)>
	<!ELEMENT book (name, tag*)>
	<!ELEMENT name (#PCDATA)>
	<!ELEMENT tag (#PCDATA)>
	`

	dtd_v2 :: `
	<!ELEMENT catalog (title, book+, footer?)>
	<!ELEMENT title (#PCDATA)>
	<!ELEMENT book (name, tag*)>
	<!ELEMENT name (#PCDATA)>
	<!ELEMENT tag (#PCDATA)>
	<!ELEMENT footer (#PCDATA)>
	`

	f_xsd1 := write_tmp_file(t, dir, "order_v1.xsd", transmute([]u8)string(xsd_v1)); defer delete(f_xsd1)
	f_xsd2 := write_tmp_file(t, dir, "order_v2.xsd", transmute([]u8)string(xsd_v2)); defer delete(f_xsd2)
	f_dtd1 := write_tmp_file(t, dir, "catalog_v1.dtd", transmute([]u8)string(dtd_v1)); defer delete(f_dtd1)
	f_dtd2 := write_tmp_file(t, dir, "catalog_v2.dtd", transmute([]u8)string(dtd_v2)); defer delete(f_dtd2)

	// 1. `stury check --schema order_v1.xsd` across JSON, YAML, TOML, and XML (`--infer --xml-arrays=schema`).
	{
		rj := invoke_str({"check", "--schema", f_xsd1}, `{"order":{"id":7,"customer":"Ada","item":["book"]}}`); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 0)

		rj_bad := invoke_str({"check", "--schema", f_xsd1}, `{"order":{"id":0,"customer":"Ada","item":["book"]}}`); defer run_out_destroy(&rj_bad)
		testing.expect_value(t, rj_bad.code, 1)

		ry := invoke_str({"check", "--from", "yaml", "--schema", f_xsd1}, "order:\n  id: 7\n  customer: Ada\n  item:\n    - book\n"); defer run_out_destroy(&ry)
		testing.expect_value(t, ry.code, 0)

		rt := invoke_str({"check", "--from", "toml", "--schema", f_xsd1}, "[order]\nid = 7\ncustomer = \"Ada\"\nitem = [\"book\"]\n"); defer run_out_destroy(&rt)
		testing.expect_value(t, rt.code, 0)

		rx := invoke_str({"check", "--from", "xml", "--infer", "--xml-arrays=schema", "--schema", f_xsd1}, `<order><id>7</id><customer>Ada</customer><item>book</item></order>`); defer run_out_destroy(&rx)
		testing.expect_value(t, rx.code, 0)

		// Empty XML element `<customer/>` passes unconstrained `xs:string` out of the box.
		rx_empty := invoke_str({"check", "--from", "xml", "--infer", "--xml-arrays=schema", "--schema", f_xsd1}, `<order><id>7</id><customer/><item>book</item></order>`); defer run_out_destroy(&rx_empty)
		testing.expect_value(t, rx_empty.code, 0)

		rx_bad := invoke_str({"check", "--from", "xml", "--infer", "--xml-arrays=schema", "--schema", f_xsd1}, `<order><id>-1</id><customer>Ada</customer><item>book</item></order>`); defer run_out_destroy(&rx_bad)
		testing.expect_value(t, rx_bad.code, 1)
	}

	// 2. `stury check --schema catalog_v1.dtd` on XML and JSON.
	{
		rx := invoke_str({"check", "--from", "xml", "--xml-arrays=schema", "--schema", f_dtd1}, `<catalog><title>SciFi</title><book><name>Dune</name></book></catalog>`); defer run_out_destroy(&rx)
		testing.expect_value(t, rx.code, 0)

		rx_bad := invoke_str({"check", "--from", "xml", "--xml-arrays=schema", "--schema", f_dtd1}, `<catalog><title>SciFi</title></catalog>`); defer run_out_destroy(&rx_bad)
		testing.expect_value(t, rx_bad.code, 1)

		rj := invoke_str({"check", "--schema", f_dtd1}, `{"catalog":{"title":"SciFi","book":[{"name":"Dune","tag":["classic"]}]}}`); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 0)
	}

	// 3. `--xml-arrays=schema` query & `fmt --to json` driven directly by `.xsd` and `.dtd`!
	{
		rq_xsd := invoke_str({"--from", "xml", "--xml-arrays=schema", "--schema", f_xsd1, "-c", "."}, `<order><id>7</id><customer>Ada</customer><item>only</item></order>`); defer run_out_destroy(&rq_xsd)
		testing.expect_value(t, rq_xsd.code, 0)
		testing.expect_value(t, rq_xsd.stdout, "{\"order\":{\"id\":\"7\",\"customer\":\"Ada\",\"item\":[\"only\"]}}\n")

		rf_dtd := invoke_str({"fmt", "--from", "xml", "--to", "json", "--xml-arrays=schema", "--schema", f_dtd1, "-c"}, `<catalog><title>SciFi</title><book><name>Dune</name><tag>classic</tag></book></catalog>`); defer run_out_destroy(&rf_dtd)
		testing.expect_value(t, rf_dtd.code, 0)
		testing.expect_value(t, rf_dtd.stdout, "{\"catalog\":{\"title\":\"SciFi\",\"book\":[{\"name\":\"Dune\",\"tag\":[\"classic\"]}]}}\n")
	}

	// 4. `stury schema diff ... --compat backward` for both `.xsd` and `.dtd`.
	{
		rd_xsd := invoke({"schema", "diff", f_xsd1, f_xsd2, "--compat", "backward"}); defer run_out_destroy(&rd_xsd)
		testing.expect_value(t, rd_xsd.code, 0)

		rd_xsd_fwd := invoke({"schema", "diff", f_xsd1, f_xsd2, "--compat", "forward"}); defer run_out_destroy(&rd_xsd_fwd)
		testing.expect_value(t, rd_xsd_fwd.code, 1)

		rd_dtd := invoke({"schema", "diff", f_dtd1, f_dtd2, "--compat", "backward"}); defer run_out_destroy(&rd_dtd)
		testing.expect_value(t, rd_dtd.code, 0)
	}

	// 5. `stury schema sample` and `stury schema odin` for both `.xsd` and `.dtd`.
	{
		rs_xsd := invoke({"schema", "sample", f_xsd1}); defer run_out_destroy(&rs_xsd)
		testing.expect_value(t, rs_xsd.code, 0)
		testing.expect(t, strings.contains(rs_xsd.stdout, `"order"`) && strings.contains(rs_xsd.stdout, `"customer"`), rs_xsd.stdout)

		rs_dtd := invoke({"schema", "sample", f_dtd1}); defer run_out_destroy(&rs_dtd)
		testing.expect_value(t, rs_dtd.code, 0)
		testing.expect(t, strings.contains(rs_dtd.stdout, `"catalog"`) && strings.contains(rs_dtd.stdout, `"book"`), rs_dtd.stdout)

		ro_xsd := invoke({"schema", "odin", f_xsd1}); defer run_out_destroy(&ro_xsd)
		testing.expect_value(t, ro_xsd.code, 0)
		testing.expect(t, strings.contains(ro_xsd.stdout, "package order_v1") && strings.contains(ro_xsd.stdout, "customer"), ro_xsd.stdout)

		ro_dtd := invoke({"schema", "odin", f_dtd1}); defer run_out_destroy(&ro_dtd)
		testing.expect_value(t, ro_dtd.code, 0)
		testing.expect(t, strings.contains(ro_dtd.stdout, "package catalog_v1") && strings.contains(ro_dtd.stdout, "title"), ro_dtd.stdout)
	}

	// 6. `stury check --filter` (jq & JSONPath) over `.xsd` and `.dtd`.
	{
		r_ok := invoke({"check", "--filter", ".order.customer", "--schema", f_xsd1}); defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)

		r_bad := invoke({"check", "--filter", ".order.custmoer", "--schema", f_xsd1}); defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 1)
		testing.expect(t, strings.contains(r_bad.stderr, `did you mean "customer"?`), r_bad.stderr)

		r_jp := invoke({"check", "--jsonpath", "--filter", "$.catalog.book[*].nmae", "--schema", f_dtd1}); defer run_out_destroy(&r_jp)
		testing.expect_value(t, r_jp.code, 1)
		testing.expect(t, strings.contains(r_jp.stderr, `did you mean "name"?`), r_jp.stderr)
	}

	// 7. Invalid `.xsd` (`xs:import`) and invalid `.dtd` diagnostics return exit 2 (`EXIT_USAGE`).
	{
		bad_xsd := write_tmp_file(t, dir, "ext.xsd", transmute([]u8)string(`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:import schemaLocation="https://example.com/x.xsd"/></xs:schema>`)); defer delete(bad_xsd)
		re1 := invoke_str({"check", "--schema", bad_xsd}, `{}`); defer run_out_destroy(&re1)
		testing.expect_value(t, re1.code, 2)
		testing.expect(t, strings.contains(re1.stderr, "xs:import"), re1.stderr)

		bad_dtd := write_tmp_file(t, dir, "bad.dtd", transmute([]u8)string(`<!ELEMENT r (a, b | c)>`)); defer delete(bad_dtd)
		re2 := invoke_str({"check", "--schema", bad_dtd}, `{}`); defer run_out_destroy(&re2)
		testing.expect_value(t, re2.code, 2)
		testing.expect(t, strings.contains(re2.stderr, "bad.dtd"), re2.stderr)
	}

	// 8. Zero-flag CLI XML+XSD validation (attributes, scalars, `<zip>12345</zip>`, `xs:anyURI` default format assertion, prefixed `targetNamespace`).
	{
		inv_v1 :: `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
		           targetNamespace="urn:example:inv"
		           elementFormDefault="qualified">
			<xs:element name="invoice">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="id" type="xs:positiveInteger"/>
						<xs:element name="zip" type="xs:string"/>
						<xs:element name="price">
							<xs:complexType>
								<xs:simpleContent>
									<xs:extension base="xs:decimal">
										<xs:attribute name="currency" use="required">
											<xs:simpleType>
												<xs:restriction base="xs:string">
													<xs:enumeration value="USD"/>
													<xs:enumeration value="EUR"/>
												</xs:restriction>
											</xs:simpleType>
										</xs:attribute>
									</xs:extension>
								</xs:simpleContent>
							</xs:complexType>
						</xs:element>
						<xs:element name="link" type="xs:anyURI" minOccurs="0"/>
						<xs:element name="item" type="xs:string" minOccurs="1" maxOccurs="unbounded"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`
		inv_v2 :: `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
		           targetNamespace="urn:example:inv"
		           elementFormDefault="qualified">
			<xs:element name="invoice">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="id" type="xs:positiveInteger"/>
						<xs:element name="zip" type="xs:string"/>
						<xs:element name="price">
							<xs:complexType>
								<xs:simpleContent>
									<xs:extension base="xs:decimal">
										<xs:attribute name="currency" use="required">
											<xs:simpleType>
												<xs:restriction base="xs:string">
													<xs:enumeration value="USD"/>
												</xs:restriction>
											</xs:simpleType>
										</xs:attribute>
									</xs:extension>
								</xs:simpleContent>
							</xs:complexType>
						</xs:element>
						<xs:element name="link" type="xs:anyURI" minOccurs="0"/>
						<xs:element name="item" type="xs:string" minOccurs="1" maxOccurs="unbounded"/>
					</xs:sequence>
				</xs:complexType>
			</xs:element>
		</xs:schema>`
		f_inv1 := write_tmp_file(t, dir, "invoice_v1.xsd", transmute([]u8)string(inv_v1)); defer delete(f_inv1)
		f_inv2 := write_tmp_file(t, dir, "invoice_v2.xsd", transmute([]u8)string(inv_v2)); defer delete(f_inv2)
		f_inv_ok := write_tmp_file(t, dir, "invoice_ok.xml", transmute([]u8)string(`<ns:invoice xmlns:ns="urn:example:inv"><ns:id>+7</ns:id><ns:zip>01234</ns:zip><ns:price currency="USD">19.99</ns:price><ns:link>https://example.com/1</ns:link><ns:item>book</ns:item></ns:invoice>`)); defer delete(f_inv_ok)
		f_inv_bad_attr := write_tmp_file(t, dir, "invoice_bad_attr.xml", transmute([]u8)string(`<ns:invoice xmlns:ns="urn:example:inv"><ns:id>7</ns:id><ns:zip>01234</ns:zip><ns:price currency="JPY">19.99</ns:price><ns:item>book</ns:item></ns:invoice>`)); defer delete(f_inv_bad_attr)
		f_inv_bad_uri := write_tmp_file(t, dir, "invoice_bad_uri.xml", transmute([]u8)string(`<ns:invoice xmlns:ns="urn:example:inv"><ns:id>7</ns:id><ns:zip>01234</ns:zip><ns:price currency="USD">19.99</ns:price><ns:link>http://bad uri</ns:link><ns:item>book</ns:item></ns:invoice>`)); defer delete(f_inv_bad_uri)

		// Zero extra flags: no `--from`, no `--infer`, no `--xml-arrays`, no `--format-assert`!
		r_ok := invoke({"check", "--schema", f_inv1, f_inv_ok}); defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)

		r_bad_attr := invoke({"check", "--schema", f_inv1, f_inv_bad_attr}); defer run_out_destroy(&r_bad_attr)
		testing.expect_value(t, r_bad_attr.code, 1)
		testing.expect(t, strings.contains(r_bad_attr.stderr, "@currency"), r_bad_attr.stderr)

		// `xs:anyURI` is asserted by default without passing `--format-assert`.
		r_bad_uri := invoke({"check", "--schema", f_inv1, f_inv_bad_uri}); defer run_out_destroy(&r_bad_uri)
		testing.expect_value(t, r_bad_uri.code, 1)

		// `schema diff --compat backward` catches breaking attribute enum narrowing (`EUR` removed) with `@attributes` witness.
		rd_attr := invoke({"schema", "diff", f_inv1, f_inv2, "--compat", "backward"}); defer run_out_destroy(&rd_attr)
		testing.expect_value(t, rd_attr.code, 1)
		testing.expect(t, strings.contains(rd_attr.stdout, "backward: No") && strings.contains(rd_attr.stdout, "@attributes"), rd_attr.stdout)

		// Static filter validation: `--from xml --infer` does NOT treat XML as CSV cells, and `.&attr` validates attributes!
		rf_ok := invoke({"check", "--from", "xml", "--infer", "--filter", ".invoice.price.&currency", "--schema", f_inv1}); defer run_out_destroy(&rf_ok)
		testing.expect_value(t, rf_ok.code, 0)

		rf_typo := invoke({"check", "--from", "xml", "--filter", ".invoice.price.&currecny", "--schema", f_inv1}); defer run_out_destroy(&rf_typo)
		testing.expect_value(t, rf_typo.code, 1)
		testing.expect(t, strings.contains(rf_typo.stderr, `did you mean "@currency"?`), rf_typo.stderr)
	}

	// 9. `.xml` & stdin (`-`) schema sniffing: internal `<!DOCTYPE [...]>` subset (`--schema doc.xml doc.xml`), `.xml` XSD, and `--schema -`.
	{
		internal_dtd_ok :: "<!DOCTYPE note [\n  <!ELEMENT note (to, body)>\n  <!ELEMENT to (#PCDATA)>\n  <!ELEMENT body (#PCDATA)>\n  <!ATTLIST note prio (low|high) #REQUIRED>\n]>\n<note prio=\"high\"><to>Ada</to><body>Hi</body></note>\n"
		internal_dtd_bad :: "<!DOCTYPE note [\n  <!ELEMENT note (to, body)>\n  <!ELEMENT to (#PCDATA)>\n  <!ELEMENT body (#PCDATA)>\n  <!ATTLIST note prio (low|high) #REQUIRED>\n]>\n<note prio=\"urgent\"><to>Ada</to><body>Hi</body></note>\n"
		f_doc_ok := write_tmp_file(t, dir, "note_ok.xml", transmute([]u8)string(internal_dtd_ok)); defer delete(f_doc_ok)
		f_doc_bad := write_tmp_file(t, dir, "note_bad.xml", transmute([]u8)string(internal_dtd_bad)); defer delete(f_doc_bad)
		f_xsd_xml := write_tmp_file(t, dir, "order_schema.xml", transmute([]u8)string(xsd_v1)); defer delete(f_xsd_xml)
		f_order_xml := write_tmp_file(t, dir, "order_one.xml", transmute([]u8)string(`<order><id>7</id><customer>Ada</customer><item>book</item></order>`)); defer delete(f_order_xml)

		r_self_ok := invoke({"check", "--schema", f_doc_ok, f_doc_ok}); defer run_out_destroy(&r_self_ok)
		testing.expect_value(t, r_self_ok.code, 0)

		r_self_bad := invoke({"check", "--schema", f_doc_bad, f_doc_bad}); defer run_out_destroy(&r_self_bad)
		testing.expect_value(t, r_self_bad.code, 1)

		r_xml_xsd := invoke({"check", "--schema", f_xsd_xml, f_order_xml}); defer run_out_destroy(&r_xml_xsd)
		testing.expect_value(t, r_xml_xsd.code, 0)

		// Stdin schema sniffing (`--schema -` with XSD and DTD).
		r_stdin_xsd := invoke_str({"check", "--schema", "-", f_order_xml}, xsd_v1); defer run_out_destroy(&r_stdin_xsd)
		testing.expect_value(t, r_stdin_xsd.code, 0)

		// 10. Multi-root XSD emits a warning on stderr identifying the chosen root element.
		multi_root_xsd :: `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="first" type="xs:string"/><xs:element name="second" type="xs:integer"/></xs:schema>`
		f_mr := write_tmp_file(t, dir, "multi_root.xsd", transmute([]u8)string(multi_root_xsd)); defer delete(f_mr)
		f_first := write_tmp_file(t, dir, "first.xml", transmute([]u8)string(`<first>ok</first>`)); defer delete(f_first)
		r_mr := invoke({"check", "--schema", f_mr, f_first}); defer run_out_destroy(&r_mr)
		testing.expect_value(t, r_mr.code, 0)
		testing.expect(t, strings.contains(r_mr.stderr, "warning:") && strings.contains(r_mr.stderr, "defines 2 root elements") && strings.contains(r_mr.stderr, `"first"`), r_mr.stderr)

		// 11. `schema sample --to xml` on XSD with `targetNamespace` + required attributes passes `check --schema` round-trip.
		ns_attr_xsd :: `
		<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:example:ns" elementFormDefault="qualified">
			<xs:element name="widget">
				<xs:complexType>
					<xs:sequence>
						<xs:element name="name" type="xs:string"/>
					</xs:sequence>
					<xs:attribute name="id" type="xs:string" use="required"/>
				</xs:complexType>
			</xs:element>
		</xs:schema>`
		f_nsa := write_tmp_file(t, dir, "widget.xsd", transmute([]u8)string(ns_attr_xsd)); defer delete(f_nsa)
		r_samp := invoke({"schema", "sample", "--seed", "7", "--to", "xml", f_nsa}); defer run_out_destroy(&r_samp)
		testing.expectf(t, r_samp.code == 0, "schema sample --to xml failed: %s", r_samp.stderr)
		f_samp := write_tmp_file(t, dir, "widget_sample.xml", transmute([]u8)r_samp.stdout); defer delete(f_samp)
		r_rt := invoke({"check", "--schema", f_nsa, f_samp}); defer run_out_destroy(&r_rt)
		testing.expectf(t, r_rt.code == 0, "sample XML failed check --schema: out=%s err=%s", r_samp.stdout, r_rt.stderr)

		// 12. Plain `stury check file.xml` validates internal DOCTYPE subset automatically, treating entity-only subsets as valid.
		r_plain_ok := invoke({"check", f_doc_ok}); defer run_out_destroy(&r_plain_ok)
		testing.expect_value(t, r_plain_ok.code, 0)
		r_plain_bad := invoke({"check", f_doc_bad}); defer run_out_destroy(&r_plain_bad)
		testing.expect_value(t, r_plain_bad.code, 1)
		f_ent_only := write_tmp_file(t, dir, "ent_only.xml", transmute([]u8)string("<!DOCTYPE note [<!ENTITY hi \"hello\">]><note>&hi;</note>\n")); defer delete(f_ent_only)
		r_ent_only := invoke({"check", f_ent_only}); defer run_out_destroy(&r_ent_only)
		testing.expect_value(t, r_ent_only.code, 0)
	}
}
