package xsd_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/xsd"
import "stury:testkit/mock"
import "stury:formats/xml"

// `lib/schema/xsd` probe covering XSD 1.0/1.1 compilation (from pre-built XML doc and end-to-end from XML bytes),
// DTD compilation (with parameter entities, conditional sections, mixed content, and wide schemas), and
// validation throughput across XML streaming, XML document + `--xml-arrays=schema`, and JSON streaming.

@(private = "file")
fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
INVOICE_XSD :: `<?xml version="1.0" encoding="UTF-8"?>
<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
           targetNamespace="urn:stury:bench:invoice"
           xmlns:tns="urn:stury:bench:invoice">
  <xs:simpleType name="Currency">
    <xs:restriction base="xs:string">
      <xs:enumeration value="USD"/>
      <xs:enumeration value="EUR"/>
      <xs:enumeration value="GBP"/>
      <xs:enumeration value="PLN"/>
      <xs:enumeration value="CHF"/>
    </xs:restriction>
  </xs:simpleType>

  <xs:simpleType name="SkuCode">
    <xs:restriction base="xs:string">
      <xs:pattern value="SKU-[0-9]{6}"/>
      <xs:length value="10"/>
    </xs:restriction>
  </xs:simpleType>

  <xs:simpleType name="MoneyDecimal">
    <xs:restriction base="xs:decimal">
      <xs:minInclusive value="0"/>
      <xs:totalDigits value="12"/>
      <xs:fractionDigits value="2"/>
    </xs:restriction>
  </xs:simpleType>

  <xs:attributeGroup name="AuditAttrs">
    <xs:attribute name="version" type="xs:token" default="1.0"/>
    <xs:attribute name="source" type="xs:NCName" use="optional"/>
  </xs:attributeGroup>

  <xs:group name="AddressFields">
    <xs:sequence>
      <xs:element name="street" type="xs:string"/>
      <xs:element name="city" type="xs:string"/>
      <xs:element name="postal" type="xs:token"/>
      <xs:element name="country">
        <xs:simpleType>
          <xs:restriction base="xs:string">
            <xs:pattern value="[A-Z]{2}"/>
          </xs:restriction>
        </xs:simpleType>
      </xs:element>
    </xs:sequence>
  </xs:group>

  <xs:complexType name="EntityBase">
    <xs:sequence>
      <xs:element name="id" type="xs:positiveInteger"/>
      <xs:element name="created" type="xs:dateTime"/>
    </xs:sequence>
  </xs:complexType>

  <xs:complexType name="Customer">
    <xs:complexContent>
      <xs:extension base="tns:EntityBase">
        <xs:sequence>
          <xs:element name="name" type="xs:string"/>
          <xs:choice>
            <xs:element name="email" type="xs:string"/>
            <xs:element name="phone" type="xs:token"/>
          </xs:choice>
          <xs:group ref="tns:AddressFields"/>
        </xs:sequence>
      </xs:extension>
    </xs:complexContent>
  </xs:complexType>

  <xs:complexType name="LineItem">
    <xs:sequence>
      <xs:element name="sku" type="tns:SkuCode"/>
      <xs:element name="title" type="xs:string"/>
      <xs:element name="qty" type="xs:positiveInteger"/>
      <xs:element name="unit_price" type="tns:MoneyDecimal"/>
      <xs:element name="tag" type="xs:token" minOccurs="0" maxOccurs="unbounded"/>
    </xs:sequence>
  </xs:complexType>

  <xs:complexType name="Amount">
    <xs:simpleContent>
      <xs:extension base="tns:MoneyDecimal">
        <xs:attribute name="currency" type="tns:Currency" use="required"/>
      </xs:extension>
    </xs:simpleContent>
  </xs:complexType>

  <xs:element name="invoice">
    <xs:complexType>
      <xs:complexContent>
        <xs:extension base="tns:EntityBase">
          <xs:sequence>
            <xs:element name="number" type="xs:token"/>
            <xs:element name="paid" type="xs:boolean"/>
            <xs:element name="currency" type="tns:Currency"/>
            <xs:element name="customer" type="tns:Customer"/>
            <xs:element name="line" type="tns:LineItem" minOccurs="1" maxOccurs="unbounded"/>
            <xs:element name="total" type="tns:Amount"/>
            <xs:element name="notes" type="xs:string" minOccurs="0" nillable="true"/>
          </xs:sequence>
          <xs:attributeGroup ref="tns:AuditAttrs"/>
        </xs:extension>
      </xs:complexContent>
    </xs:complexType>
  </xs:element>
</xs:schema>`

@(private = "file")
DOCBOOK_DTD :: `<!-- Structured article DTD with parameter entities & conditional sections -->
<!ENTITY % common.attrs "id ID #IMPLIED lang NMTOKEN #IMPLIED">
<!ENTITY % inline "em | strong | code | link">
<!ENTITY % block "para | list | note | figure">
<!ENTITY % include_meta "INCLUDE">
<!ENTITY % ignore_legacy "IGNORE">

<!ELEMENT article (header, section+, appendix*, footer?)>
<!ATTLIST article %common.attrs; status (draft | review | published) "draft" version CDATA #FIXED "2.0">

<!ELEMENT header (title, subtitle?, author+, published_date?)>
<!ELEMENT title (#PCDATA)>
<!ELEMENT subtitle (#PCDATA)>
<!ELEMENT author (name, (email | handle))>
<!ELEMENT name (#PCDATA)>
<!ELEMENT email (#PCDATA)>
<!ELEMENT handle (#PCDATA)>
<!ELEMENT published_date (#PCDATA)>

<!ELEMENT section (title, (%block;)+, section*)>
<!ATTLIST section %common.attrs;>

<!ELEMENT para (#PCDATA | %inline;)*>
<!ELEMENT em (#PCDATA)>
<!ELEMENT strong (#PCDATA)>
<!ELEMENT code (#PCDATA)>
<!ELEMENT link (#PCDATA)>
<!ATTLIST link href CDATA #REQUIRED>

<!ELEMENT list (item+)>
<!ATTLIST list ordered (yes | no) "no">
<!ELEMENT item (#PCDATA | %inline;)*>

<!ELEMENT note (title?, para+)>
<!ELEMENT figure (caption?, graphic)>
<!ELEMENT caption (#PCDATA)>
<!ELEMENT graphic EMPTY>
<!ATTLIST graphic src CDATA #REQUIRED alt CDATA #IMPLIED>

<![ %include_meta; [
<!ELEMENT appendix (title, (%block;)+)>
<!ELEMENT footer (#PCDATA)>
]]>

<![ %ignore_legacy; [
<!ELEMENT legacy_removed (broken content <![ nested ]]>
]]>
`

@(private = "file")
wide_xsd :: proc() -> string {
	FIELDS :: 500
	types := [?]string{"xs:int", "xs:string", "xs:decimal", "xs:boolean", "xs:date", "xs:dateTime", "xs:token", "xs:anyURI"}
	sb := strings.builder_make()
	strings.write_string(&sb, `<?xml version="1.0"?><xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="wide"><xs:complexType><xs:sequence>`)
	for i in 0 ..< FIELDS {
		if i % 5 == 0 {
			fmt.sbprintf(&sb, `<xs:element name="f%d" type="%s" minOccurs="0" maxOccurs="unbounded"/>`, i, types[i % len(types)])
		} else {
			fmt.sbprintf(&sb, `<xs:element name="f%d" type="%s"/>`, i, types[i % len(types)])
		}
	}
	strings.write_string(&sb, `</xs:sequence></xs:complexType></xs:element></xs:schema>`)
	return strings.to_string(sb)
}

@(private = "file")
wide_dtd :: proc() -> string {
	ELEMS :: 300
	sb := strings.builder_make()
	strings.write_string(&sb, "<!ELEMENT root (")
	for i in 0 ..< ELEMS {
		if i > 0 { strings.write_string(&sb, ", ") }
		occ := "*" if i % 4 == 0 else ("?" if i % 4 == 1 else "")
		fmt.sbprintf(&sb, "e%d%s", i, occ)
	}
	strings.write_string(&sb, ")>\n")
	for i in 0 ..< ELEMS {
		fmt.sbprintf(&sb, "<!ELEMENT e%d (#PCDATA)>\n<!ATTLIST e%d id ID #IMPLIED kind (a | b | c) \"a\">\n", i, i)
	}
	return strings.to_string(sb)
}

// ---------------------------------------------------------------------------
// Compile cases
// ---------------------------------------------------------------------------

Xsd_Compile_Case :: struct {
	src: []u8,
	doc: tape.Document,
}

bench_xsd_desc :: proc(c: ^Xsd_Compile_Case) -> u64 {
	d, err := xsd.compile_xsd(&c.doc)
	n := u64(len(d.nodes)) << 8 + u64(err.kind)
	xsd.error_destroy(&err)
	rules.description_destroy(&d)
	return n
}

bench_xsd_full_plan :: proc(c: ^Xsd_Compile_Case) -> u64 {
	doc, berr := xml.build(c.src, .Xml, {dups = .Group})
	if berr != nil { return 1 }
	defer tape.destroy_document(&doc)
	d, err := xsd.compile_xsd(&doc)
	if err.kind != .None {
		xsd.error_destroy(&err)
		return 1
	}
	plan, cerr := check.compile(&d)
	n := u64(len(plan.records)) << 8 + u64(cerr.kind)
	check.plan_destroy(&plan)
	rules.description_destroy(&d)
	return n
}

Dtd_Compile_Case :: struct {
	src: []u8,
}

bench_dtd_desc :: proc(c: ^Dtd_Compile_Case) -> u64 {
	d, err := xsd.compile_dtd(c.src)
	n := u64(len(d.nodes)) << 8 + u64(err.kind)
	xsd.error_destroy(&err)
	rules.description_destroy(&d)
	return n
}

bench_dtd_plan :: proc(c: ^Dtd_Compile_Case) -> u64 {
	d, err := xsd.compile_dtd(c.src)
	if err.kind != .None {
		xsd.error_destroy(&err)
		return 1
	}
	plan, cerr := check.compile(&d)
	n := u64(len(plan.records)) << 8 + u64(cerr.kind)
	check.plan_destroy(&plan)
	rules.description_destroy(&d)
	return n
}

// ---------------------------------------------------------------------------
// Validation cases
// ---------------------------------------------------------------------------

Check_Dataset :: struct {
	desc:        rules.Description,
	plan:        check.Plan,
	json_valid:  []string,
	json_bad:    []string,
	xml_valid:   []string,
	xml_bad:     []string,
	xml_docs:    []tape.Document,
	json_bytes:  int,
	xml_bytes:   int,
}

bench_json_stream :: proc(ds: ^Check_Dataset) -> u64 {
	n: u64
	for row in ds.json_valid {
		res := mock.check_text(row, &ds.plan)
		n += u64(res.valid)
		check.result_destroy(&res)
	}
	return n
}

bench_json_first_bad :: proc(ds: ^Check_Dataset) -> u64 {
	n: u64
	for row in ds.json_bad {
		res := mock.check_text(row, &ds.plan)
		n += u64(res.valid)
		check.result_destroy(&res)
	}
	return n
}

bench_json_errors :: proc(ds: ^Check_Dataset) -> u64 {
	sum: u64
	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	for row in ds.json_bad {
		res := mock.check_text(row, &ds.plan, sink = &sink)
		sum = sum * 31 + u64(res.valid) + u64(len(sink.entries)) << 1
		check.result_destroy(&res)
		check.sink_clear(&sink)
	}
	return sum
}

bench_xml_stream :: proc(ds: ^Check_Dataset) -> u64 {
	n: u64
	for row in ds.xml_valid {
		res := xml.check(transmute([]u8)row, &ds.plan)
		n += u64(res.valid)
		check.result_destroy(&res)
	}
	return n
}

bench_xml_doc :: proc(ds: ^Check_Dataset) -> u64 {
	n: u64
	for &doc in ds.xml_docs {
		res := check.check_document(&doc, &ds.plan)
		n += u64(res.valid)
		check.result_destroy(&res)
	}
	return n
}

bench_xml_arrays_and_check :: proc(ds: ^Check_Dataset) -> u64 {
	n: u64
	for row in ds.xml_valid {
		doc, berr := xml.build(transmute([]u8)row, .Xml)
		if berr != nil { continue }
		if engine.apply_xml_arrays(&doc, .Schema, &ds.desc) == nil {
			res := check.check_document(&doc, &ds.plan, {dups = .All})
			n += u64(res.valid)
			check.result_destroy(&res)
		}
		tape.destroy_document(&doc)
	}
	return n
}

@(private = "file")
load_invoice_dataset :: proc() -> ^Check_Dataset {
	N :: 512
	ds := new(Check_Dataset)
	xdoc, xberr := xml.build(transmute([]u8)string(INVOICE_XSD), .Xml, {dups = .Group})
	if xberr != nil { fail("invoice XSD xml.build failed: %v", xberr) }
	defer tape.destroy_document(&xdoc)
	err: xsd.Error
	ds.desc, err = xsd.compile_xsd(&xdoc)
	if err.kind != .None { fail("invoice XSD compile failed: %v %s", err.kind, err.message) }
	cerr: check.Compile_Error
	ds.plan, cerr = check.compile(&ds.desc)
	if cerr.kind != .None { fail("invoice XSD check.compile failed: %v", cerr.kind) }

	currencies := [?]string{"USD", "EUR", "GBP", "PLN", "CHF"}
	ds.json_valid = make([]string, N)
	ds.json_bad = make([]string, N)
	for i in 0 ..< N {
		cur := currencies[i % len(currencies)]
		contact_good := fmt.tprintf(`"email":"user%d@example.com"`, i) if i % 2 == 0 else fmt.tprintf(`"phone":"555-%04d"`, i)
		ds.json_valid[i] = fmt.aprintf(
			`{{"invoice":{{"id":%d,"created":"2026-04-%02dT10:00:00Z","number":"INV-%06d","paid":%v,"currency":"%s","customer":{{"id":%d,"created":"2026-01-01T00:00:00Z","name":"Customer %d",%s,"street":"Main %d","city":"Warsaw","postal":"00-001","country":"PL"}},"line":[{{"sku":"SKU-%06d","title":"Item %d","qty":%d,"unit_price":%d.50,"tag":["a","b"]}}],"total":%d.50,"notes":null}}}}`,
			i + 1, i % 28 + 1, i + 1, i % 2 == 0, cur, i + 100, i, contact_good, i, i, i, i % 5 + 1, 10 + i % 100, 10 + i % 100,
		)
		bad_sku := "BAD-SKU" if i % 2 == 0 else fmt.tprintf("SKU-%06d", i)
		bad_cur := "ZZZ" if i % 2 == 1 else cur
		ds.json_bad[i] = fmt.aprintf(
			`{{"invoice":{{"id":%d,"created":"2026-04-%02dT10:00:00Z","number":"INV-%06d","paid":%v,"currency":"%s","customer":{{"id":%d,"created":"2026-01-01T00:00:00Z","name":"Customer %d",%s,"street":"Main %d","city":"Warsaw","postal":"00-001","country":"PL"}},"line":[{{"sku":"%s","title":"Item %d","qty":%d,"unit_price":%d.50}}],"total":%d.50}}}}`,
			i + 1, i % 28 + 1, i + 1, i % 2 == 0, bad_cur, i + 100, i, contact_good, i, bad_sku, i, i % 5 + 1, 10 + i % 100, 10 + i % 100,
		)
		ds.json_bytes += len(ds.json_valid[i])
		rv := mock.check_text(ds.json_valid[i], &ds.plan)
		if !rv.valid { fail("valid invoice rejected at %d: %v", i, rv.err.kind) }
		check.result_destroy(&rv)
		rb := mock.check_text(ds.json_bad[i], &ds.plan)
		if rb.valid { fail("bad invoice accepted at %d", i) }
		check.result_destroy(&rb)
	}
	return ds
}

@(private = "file")
load_article_dataset :: proc() -> ^Check_Dataset {
	N :: 512
	ds := new(Check_Dataset)
	err: xsd.Error
	ds.desc, err = xsd.compile_dtd(transmute([]u8)string(DOCBOOK_DTD))
	if err.kind != .None { fail("article DTD compile failed: %v %s", err.kind, err.message) }
	cerr: check.Compile_Error
	ds.plan, cerr = check.compile(&ds.desc)
	if cerr.kind != .None { fail("article DTD check.compile failed: %v", cerr.kind) }

	ds.xml_valid = make([]string, N)
	ds.xml_docs = make([]tape.Document, N)
	for i in 0 ..< N {
		contact := fmt.tprintf("<email>a%d@example.com</email>", i) if i % 2 == 0 else fmt.tprintf("<handle>@u%d</handle>", i)
		ds.xml_valid[i] = fmt.aprintf(
			`<article id="a%d" status="published" version="2.0"><header><title>Doc %d</title><author><name>Ada %d</name>%s</author></header><section id="s%d"><title>Intro</title><para>Hello <em>world</em> %d</para><list><item>One</item><item>Two</item></list></section><footer>End</footer></article>`,
			i, i, i, contact, i, i,
		)
		ds.xml_bytes += len(ds.xml_valid[i])
		berr: tape.Error
		if ds.xml_docs[i], berr = xml.build(transmute([]u8)ds.xml_valid[i], .Xml); berr != nil {
			fail("article xml.build failed: %v", berr)
		}
		rv := xml.check(transmute([]u8)ds.xml_valid[i], &ds.plan)
		if !rv.valid { fail("valid article rejected at %d: %v", i, rv.err.kind) }
		check.result_destroy(&rv)
	}
	return ds
}

main :: proc() {
	xsd_cases := [?]struct {
		name: string,
		text: proc() -> string,
	}{
		{"invoice", proc() -> string { return INVOICE_XSD }},
		{"wide", wide_xsd},
	}
	for c in xsd_cases {
		dn := fmt.tprintf("xsd_desc_%s", c.name)
		pn := fmt.tprintf("xsd_plan_%s", c.name)
		if !bench.selected(dn, pn) { continue }
		data := new(Xsd_Compile_Case)
		data.src = transmute([]u8)c.text()
		berr: tape.Error
		if data.doc, berr = xml.build(data.src, .Xml, {dups = .Group}); berr != nil {
			fail("%s xml.build failed: %v", c.name, berr)
		}
		d, err := xsd.compile_xsd(&data.doc)
		if err.kind != .None { fail("%s: %v %q", c.name, err.kind, err.message) }
		rules.description_destroy(&d)
		bench.run_with(fmt.aprintf("xsd_desc_%s", c.name), len(data.src), data, bench_xsd_desc)
		bench.run_with(fmt.aprintf("xsd_plan_%s", c.name), len(data.src), data, bench_xsd_full_plan)
	}

	dtd_cases := [?]struct {
		name: string,
		text: proc() -> string,
	}{
		{"article", proc() -> string { return DOCBOOK_DTD }},
		{"wide", wide_dtd},
	}
	for c in dtd_cases {
		dn := fmt.tprintf("dtd_desc_%s", c.name)
		pn := fmt.tprintf("dtd_plan_%s", c.name)
		if !bench.selected(dn, pn) { continue }
		data := new(Dtd_Compile_Case)
		data.src = transmute([]u8)c.text()
		d, err := xsd.compile_dtd(data.src)
		if err.kind != .None { fail("%s: %v %q", c.name, err.kind, err.message) }
		rules.description_destroy(&d)
		bench.run_with(fmt.aprintf("dtd_desc_%s", c.name), len(data.src), data, bench_dtd_desc)
		bench.run_with(fmt.aprintf("dtd_plan_%s", c.name), len(data.src), data, bench_dtd_plan)
	}

	if bench.selected("xsd_invoice_json_stream", "xsd_invoice_json_first", "xsd_invoice_json_errors") {
		ds := load_invoice_dataset()
		bench.run_with("xsd_invoice_json_stream", ds.json_bytes, ds, bench_json_stream)
		bench.run_with("xsd_invoice_json_first", ds.json_bytes, ds, bench_json_first_bad)
		bench.run_with("xsd_invoice_json_errors", ds.json_bytes, ds, bench_json_errors)
	}

	if bench.selected("dtd_article_xml_stream", "dtd_article_xml_doc", "dtd_article_xml_arrays") {
		ds := load_article_dataset()
		bench.run_with("dtd_article_xml_stream", ds.xml_bytes, ds, bench_xml_stream)
		bench.run_with("dtd_article_xml_doc", ds.xml_bytes, ds, bench_xml_doc)
		bench.run_with("dtd_article_xml_arrays", ds.xml_bytes, ds, bench_xml_arrays_and_check)
	}
}
