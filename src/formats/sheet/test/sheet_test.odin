package sheet_tests

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/schema"
import "stury:formats/parquet"
import "stury:formats/sheet"
import "stury:formats/toml"
import "stury:formats/yaml"
import "stury:testkit"

@(private = "file")
doc_to_json :: proc(t: ^testing.T, doc: ^tape.Document) -> string {
	out, _, err := json.write(doc, .Json, {})
	testing.expectf(t, err == nil, "json.write failed: %v", err)
	return string(out)
}

@(private = "package")
write_json_sheet :: proc(t: ^testing.T, src_json: string, sp: sheet.Spec, opts := ops_write.Options{}, loc := #caller_location) -> []u8 {
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expectf(t, jerr == nil, "json.build failed: %v", jerr, loc = loc)
	defer tape.destroy(&jdoc)
	bin, _, werr := sheet.write(&jdoc, sp, opts)
	testing.expectf(t, werr == nil, "sheet.write %v failed: %v", sp, werr, loc = loc)
	return bin
}

@(private = "file")
roundtrip_json_sheet :: proc(t: ^testing.T, src_json: string, opts := sheet.Sheet_Options{}, loc := #caller_location) {
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin := write_json_sheet(t, src_json, sp, loc = loc)
		defer delete(bin)
		expect_sheet_json(t, bin, sp, src_json, opts, loc = loc)
	}
}

@(private = "file")
expect_sheet_json :: proc(
	t: ^testing.T,
	bin: []u8,
	sp: sheet.Spec,
	want: string,
	sopts := sheet.Sheet_Options{},
	opts := sheet.Options{},
	loc := #caller_location,
) -> tape.Doc_Flags {
	o := opts
	if o.format == nil {
		o.format = sopts
	}
	doc, err := sheet.build(bin, sp, o)
	if !testing.expectf(t, err == nil, "build %v failed: %v", sp, err, loc = loc) {
		return {}
	}
	defer tape.destroy(&doc)
	got := doc_to_json(t, &doc)
	defer delete(got)
	testing.expect_value(t, got, want, loc = loc)
	return doc.flags
}

@(test)
xlsx_and_ods_roundtrip_all_scalar_types :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_json := `[{"id":1,"name":"Alice & Bob","score":98.5,"active":true,"note":null},{"id":-42,"name":"Line1\nLine2","score":0.25,"active":false,"note":"<ok>"}]`
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect(t, jerr == nil, "json.build failed")
	defer tape.destroy(&jdoc)

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin, dropped, werr := sheet.write(&jdoc, sp)
		testing.expectf(t, werr == nil, "sheet.write %v failed: %v", sp, werr)
		testing.expect(t, dropped == {}, "no facts dropped")
		defer delete(bin)

		// Detect identifies exact spec.
		det, dok := sheet.detect(bin)
		testing.expectf(t, dok && det == sp, "detect %v got (%v, %v)", sp, det, dok)

		// Validate succeeds.
		verr := sheet.validate(bin, sp)
		testing.expectf(t, verr == nil, "validate %v failed: %v", sp, verr)

		// Build round-trips identically to JSON.
		expect_sheet_json(t, bin, sp, src_json)

		// write_to produces identical readable bytes.
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 512, context.allocator)
		defer bytes.buffer_destroy(&buf)
		_, wterr := sheet.write_to(bytes.buffer_to_stream(&buf), &jdoc, sp)
		testing.expectf(t, wterr == nil, "write_to %v failed: %v", sp, wterr)
		testing.expectf(t, sheet.validate(bytes.buffer_to_bytes(&buf), sp) == nil, "write_to %v validate failed", sp)
	}
}

@(test)
xlsx_shared_strings_rich_text_sparse_cols_and_cell_types :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ss := `<?xml version="1.0" encoding="UTF-8"?><sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<si><t>a</t></si>` +
		`<si><r><t>Hello </t></r><r><t>World &amp; &#x2603;</t></r><rPh sb="0" eb="1"><t>IGNORE</t></rPh></si>` +
		`<si><t>c</t></si>` +
		`<si><t>d</t></si>` +
		`<si><t>e</t></si>` +
		`</sst>`
	// Columns A, C (sparse B=null), Z, AA plus inlineStr, str, b, e, n (int + float), CDATA, comments.
	s1 := `<?xml version="1.0" encoding="UTF-8"?><!-- sheet comment -->` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1" t="s"><v>2</v></c><c r="D1" t="s"><v>3</v></c><c r="E1" t="s"><v>4</v></c><c r="F1" t="inlineStr"><is><t>f</t></is></c><c r="G1" t="str"><v>g</v></c></row>` +
		`<row r="2"><c r="A2" t="s"><v>1</v></c><c r="C2" t="b"><v>1</v></c><c r="D2" t="e"><v>#DIV/0!</v></c><c r="E2" t="n"><v>9007199254740993</v></c><c r="F2"><v>3.125</v></c><c r="G2" t="inlineStr"><is><r><t><![CDATA[a<b&c]]></t></r></is></c></row>` +
		`</sheetData></worksheet>`
	// Second sheet tests column letters Z and AA.
	s2 := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>first</t></is></c><c r="Z1" t="inlineStr"><is><t>colZ</t></is></c><c r="AA1" t="inlineStr"><is><t>colAA</t></is></c></row>` +
		`</sheetData></worksheet>`

	zip_bytes := make_xlsx_book({
		{name = "Data", xml = s1},
		{name = "Second", xml = s2, target = "/xl/worksheets/sheet2.xml"},
	}, ss_xml = ss)
	defer delete(zip_bytes)

	// Default sheet 0 ("Data"); column B was empty in header row so it gets column letter "B" and null value.
	expect_sheet_json(t, zip_bytes, .Xlsx, `[{"a":"Hello World & ☃","B":null,"c":true,"d":"#DIV/0!","e":9007199254740993,"f":3.125,"g":"a<b&c"}]`)

	// Select sheet 2 by index ("1") with no_header=true to check A, Z (25), AA (26).
	doc2, err2 := sheet.build(zip_bytes, .Xlsx, {format = sheet.Sheet_Options{sheet = "1", no_header = true}})
	testing.expectf(t, err2 == nil, "build sheet 1 failed: %v", err2)
	defer tape.destroy(&doc2)
	r := tape.Reader{doc = &doc2}
	row0, p0 := tape.element(r, tape.ROOT, 0)
	testing.expect(t, p0 == .Found, "row0 found")
	row_len, _, _ := tape.length(r, row0, context.allocator)
	testing.expect_value(t, row_len, 27)
	c0, _ := tape.element(r, row0, 0)
	c24, _ := tape.element(r, row0, 24)
	c25, _ := tape.element(r, row0, 25)
	c26, _ := tape.element(r, row0, 26)
	tbuf: [32]u8
	s_0, _ := tape.node_text(&doc2, doc2.nodes[c0], tbuf[:])
	testing.expect_value(t, s_0, "first")
	testing.expect_value(t, doc2.nodes[c24].kind, tape.Kind.Null)
	s_25, _ := tape.node_text(&doc2, doc2.nodes[c25], tbuf[:])
	testing.expect_value(t, s_25, "colZ")
	s_26, _ := tape.node_text(&doc2, doc2.nodes[c26], tbuf[:])
	testing.expect_value(t, s_26, "colAA")

	// Select by exact sheet name ("Second").
	doc_by_name, err_n := sheet.build(zip_bytes, .Xlsx, {format = sheet.Sheet_Options{sheet = "Second", no_header = true}})
	testing.expect(t, err_n == nil, "build by name failed")
	defer tape.destroy(&doc_by_name)

	// Unknown sheet name and out-of-range index fail cleanly.
	_, err_missing := sheet.build(zip_bytes, .Xlsx, {format = sheet.Sheet_Options{sheet = "NoSuch"}})
	testing.expect(t, err_missing != nil, "missing sheet must fail")
	_, err_oor := sheet.build(zip_bytes, .Xlsx, {format = sheet.Sheet_Options{sheet = "99"}})
	testing.expect(t, err_oor != nil, "out-of-range sheet must fail")

	// sheet + all_sheets is Bad_Option.
	_, err_both := sheet.build(zip_bytes, .Xlsx, {format = sheet.Sheet_Options{sheet = "Data", all_sheets = true}})
	_, is_bad := err_both.(tape.Bad_Option)
	testing.expect(t, is_bad, "sheet + all_sheets must return Bad_Option")
}

@(test)
ods_types_paragraphs_repeats_and_dos_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)
	tables := `<table:table table:name="Main">` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string"><text:p>txt</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>cur</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>pct</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>flag</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>dt</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>tm</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>empty</text:p></table:table-cell>` +
		`<table:table-cell table:number-columns-repeated="100000000"/>` +
		`</table:table-row>` +
		`<table:table-row table:number-rows-repeated="2">` +
		`<table:table-cell office:value-type="string"><text:p>a<text:s text:c="2"/>b</text:p><text:p>c<text:tab/>d</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="currency" office:value="12.50"><text:p>$12.50</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="percentage" office:value="0.75"><text:p>75%</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="boolean" office:boolean-value="true"><text:p>TRUE</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="date" office:date-value="2026-12-06"><text:p>2026-12-06</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time" office:time-value="PT09H30M00S"><text:p>09:30</text:p></table:table-cell>` +
		`<table:covered-table-cell/>` +
		`<table:table-cell office:value-type="void" table:number-columns-repeated="50000000"/>` +
		`</table:table-row>` +
		// Huge LibreOffice-style trailing empty rows must trim in O(1)!
		`<table:table-row table:number-rows-repeated="1048570"><table:table-cell table:number-columns-repeated="16384"/></table:table-row>` +
		`</table:table>` +
		`<table:table table:name="Extra">` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="7" table:number-columns-repeated="3"/></table:table-row>` +
		`</table:table>`

	ods_bytes := make_ods_book(tables)
	defer delete(ods_bytes)

	EXPECTED_ROW :: `{"txt":"a  b\nc\td","cur":12.5,"pct":0.75,"flag":true,"dt":"2026-12-06","tm":"09:30:00","empty":null}`
	expect_sheet_json(t, ods_bytes, .Ods, "[" + EXPECTED_ROW + "," + EXPECTED_ROW + "]")
	expect_sheet_json(t, ods_bytes, .Ods, `[[7,7,7]]`, {sheet = "Extra", no_header = true})

	// Non-empty huge row repeat DoS MUST be rejected cleanly with Exceeded!
	dos_ods := make_ods_book(`<table:table table:name="Bomb"><table:table-row table:number-rows-repeated="999999999"><table:table-cell office:value-type="float" office:value="1"/></table:table-row></table:table>`)
	defer delete(dos_ods)
	_, dos_err := sheet.build(dos_ods, .Ods)
	_, is_ex := dos_err.(tape.Exceeded)
	testing.expectf(t, is_ex, "ODS row-repeat DoS must return Exceeded, got %v", dos_err)
	testing.expect(t, sheet.validate(dos_ods, .Ods) != nil, "validate must also reject ODS row-repeat DoS")

	// Non-empty huge column repeat DoS MUST be rejected cleanly with Exceeded!
	dos_col_ods := make_ods_book(`<table:table table:name="Bomb"><table:table-row><table:table-cell office:value-type="float" office:value="1" table:number-columns-repeated="9999999"/></table:table-row></table:table>`)
	defer delete(dos_col_ods)
	_, dos_col_err := sheet.build(dos_col_ods, .Ods)
	_, is_col_ex := dos_col_err.(tape.Exceeded)
	testing.expectf(t, is_col_ex, "ODS col-repeat DoS must return Exceeded, got %v", dos_col_err)
}

@(test)
multi_sheet_all_sheets_and_no_header_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	multi_json := `{"Users":[{"id":1,"name":"Ada"},{"id":2,"name":"Bob"}],"Metrics":[{"k":"cpu","v":0.42}]}`
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin := write_json_sheet(t, multi_json, sp)
		defer delete(bin)
		expect_sheet_json(t, bin, sp, `[{"id":1,"name":"Ada"},{"id":2,"name":"Bob"}]`)
		expect_sheet_json(t, bin, sp, `[{"k":"cpu","v":0.42}]`, {sheet = "Metrics"})
		expect_sheet_json(t, bin, sp, `[{"k":"cpu","v":0.42}]`, {sheet = "1"})
		expect_sheet_json(t, bin, sp, multi_json, {all_sheets = true})
		expect_sheet_json(t, bin, sp, `[["id","name"],[1,"Ada"],[2,"Bob"]]`, {no_header = true})
	}
}

@(test)
security_zip_bomb_crc_truncation_malformed_xml_and_goal1_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	mt := `application/vnd.oasis.opendocument.spreadsheet`
	good_content := `<?xml version="1.0" encoding="UTF-8"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0"><office:body><office:spreadsheet><table:table table:name="S"><table:table-row><table:table-cell office:value-type="float" office:value="1"/></table:table-row></table:table></office:spreadsheet></office:body></office:document-content>`

	// 1. Bad CRC32.
	bad_crc := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)good_content, deflate_entry = true, corrupt_crc = true},
	})
	defer delete(bad_crc)

	// 2. Truncated deflate stream.
	trunc_def := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)good_content, deflate_entry = true, truncate_comp = 10},
	})
	defer delete(trunc_def)

	// 3. Unsupported compression method (99).
	bad_method := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)good_content, override_method = 99},
	})
	defer delete(bad_method)

	// 4. Wrong ODS mimetype.
	bad_mt := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)string("application/vnd.oasis.opendocument.text")},
		{name = "content.xml", data = transmute([]u8)good_content, deflate_entry = true},
	})
	defer delete(bad_mt)

	// 5. Malformed XML (mismatched end tag).
	bad_xml := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)string(`<office:document-content><office:body></office:wrong></office:document-content>`), deflate_entry = true},
	})
	defer delete(bad_xml)

	// 6. ZIP bomb: lying uncompressed size (claims 10 bytes, actually inflates to >100 bytes).
	lying_bomb := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)good_content, deflate_entry = true, override_uncomp = 10},
	})
	defer delete(lying_bomb)

	// 7. ZIP bomb: huge declared uncompressed size exceeds budget.memory.
	huge_decl := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)good_content, deflate_entry = true, override_uncomp = 100_000_000},
	})
	defer delete(huge_decl)

	// 8. Truncated archive (cut off EOCD).
	trunc_zip := bad_crc[:len(bad_crc) - 10]

	// 9. Plain non-spreadsheet ZIP must not detect as XLSX or ODS.
	plain_zip := build_raw_zip({
		{name = "hello.txt", data = transmute([]u8)string("hello world"), deflate_entry = true},
	})
	defer delete(plain_zip)
	_, det_plain := sheet.detect(plain_zip)
	testing.expect(t, !det_plain, "plain ZIP must not detect as spreadsheet")

	// Goal 1 parity: EVERY bad case must be refused by validate, build, scan, and records_validate!
	dem, _ := tape.demand_of([][]tape.Step{{tape.All{}}})
	defer tape.destroy(&dem)

	bad_cases := [?][]u8{bad_crc, trunc_def, bad_method, bad_mt, bad_xml, lying_bomb, huge_decl, trunc_zip, plain_zip}
	for bc, idx in bad_cases {
		opts := sheet.Options{budget = {memory = 4 << 20}}
		ve := sheet.validate(bc, .Ods, opts)
		_, be := sheet.build(bc, .Ods, opts)
		_, se := sheet.scan(bc, &dem, .Ods, {}, opts)
		testing.expectf(t, ve != nil, "case %d: validate must fail", idx)
		testing.expectf(t, be != nil, "case %d: build must fail", idx)
		testing.expectf(t, se != nil, "case %d: scan must fail", idx)

		rec := sheet.records_open(bc, .Elements, .Ods, opts)
		defer tape.destroy_records(&rec)
		r_out: [4]tape.Record
		_ = sheet.records_validate(&rec, r_out[:])
		testing.expectf(t, rec.err != nil, "case %d: records_validate must fail", idx)
	}
}

@(test)
scan_records_typed_schema_commit_and_cross_format :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Person :: struct {
		id:   i64    `sheet:"id"`,
		name: string `sheet:"name"`,
		ok:   bool   `sheet:"ok"`,
	}
	people := [3]Person{
		{id = 10, name = "Prague", ok = true},
		{id = 20, name = "Oslo", ok = false},
		{id = 30, name = "Vienna", ok = true},
	}
	ps := people[:]

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		// Marshal + Unmarshal round-trip.
		bin, merr := sheet.marshal(&ps, sp)
		testing.expectf(t, merr == nil, "marshal %v failed: %v", sp, merr)
		defer delete(bin)

		back: []Person
		uerr := sheet.unmarshal(bin, &back, sp)
		testing.expectf(t, uerr == nil, "unmarshal %v failed: %v", sp, uerr)
		defer {
			for p in back { delete(p.name) }
			delete(back)
		}
		testing.expect_value(t, len(back), 3)
		testing.expect_value(t, back[0].id, i64(10))
		testing.expect_value(t, back[0].name, "Prague")
		testing.expect_value(t, back[1].ok, false)
		testing.expect_value(t, back[2].name, "Vienna")

		// Demand scan.
		p_name := [2]tape.Step{tape.All{}, tape.Name("name")}
		dem, derr := tape.demand_of([][]tape.Step{p_name[:]})
		testing.expect(t, derr == nil, "demand_of failed")
		defer tape.destroy(&dem)

		sdoc, serr := sheet.scan(bin, &dem, sp)
		testing.expectf(t, serr == nil, "scan %v failed: %v", sp, serr)
		defer tape.destroy(&sdoc)
		rd := tape.Reader{doc = &sdoc}
		n2, pres2, _ := tape.answer(rd, 0, 2)
		testing.expect(t, pres2 == .Found, "answer 2 found")
		tbuf: [32]u8
		s2, _ := tape.node_text(&sdoc, sdoc.nodes[n2], tbuf[:])
		testing.expect_value(t, s2, "Vienna")

		// Streaming records_scan in batches of 2.
		rec := sheet.records_open(bin, .Elements, sp)
		defer tape.destroy_records(&rec)
		r_out: [2]tape.Record
		d_out: [2]tape.Document
		n_b1 := sheet.records_scan(&rec, nil, r_out[:], d_out[:])
		testing.expect_value(t, n_b1, 2)
		n_b2 := sheet.records_scan(&rec, nil, r_out[:], d_out[:])
		testing.expect_value(t, n_b2, 1)
		n_b3 := sheet.records_scan(&rec, nil, r_out[:], d_out[:])
		testing.expect_value(t, n_b3, 0)
		testing.expect(t, rec.err == nil, "records_scan clean EOF")

		// Schema check.
		sc_src := `{"type":"array","items":{"type":"object","required":["id","name","ok"],"properties":{"id":{"type":"integer"},"name":{"type":"string"},"ok":{"type":"boolean"}}}}`
		sc, scerr := schema.compile_text(transmute([]u8)sc_src, {reader = {format = json.as(.Json), reads = json.reads(.Json)}})
		testing.expect(t, scerr.kind == .None, "schema compile")
		defer schema.destroy(sc)
		cres := sheet.check(bin, &sc.plan, sp)
		defer schema_check.result_destroy(&cres)
		testing.expectf(t, cres.valid, "schema check %v failed", sp)

		// `opts.format` accepts `tape.Sheet_Options` and rejects foreign format options.
		cres_opt := sheet.check(bin, &sc.plan, sp, {format = tape.Sheet_Options{}})
		defer schema_check.result_destroy(&cres_opt)
		testing.expectf(t, cres_opt.valid, "schema check %v with Sheet_Options failed", sp)
		cres_bad := sheet.check(bin, &sc.plan, sp, {format = tape.Dsv_Options{}})
		defer schema_check.result_destroy(&cres_bad)
		testing.expect(t, !cres_bad.valid && cres_bad.err.kind == .Bad_Option && cres_bad.err.keyword == "format")
		testing.expect_value(t, cres_bad.err.walk_err, tape.Error(tape.Bad_Option{"format"}))

		// Commit succeeds surgically on both XLSX and ODS.
		doc, berr := sheet.build(bin, sp)
		testing.expect(t, berr == nil, "build for commit")
		defer tape.destroy(&doc)
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc) == nil, "edit.init")
		defer edit.destroy(&ov)
		cm_res, cerr := sheet.commit(&ov, sp)
		defer edit.destroy_commit_result(&cm_res)
		testing.expectf(t, cerr == nil, "commit %v failed: %v", sp, cerr)
		testing.expect_value(t, len(cm_res.bytes), len(bin))
	}

	// Cross-format pipeline: csv -> xlsx -> json -> ods -> parquet -> json.
	csv_src := "city,pop\nPrague,1300000\nOslo,700000\n"
	cdoc, ce := dsv.build(transmute([]u8)csv_src, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect(t, ce == nil, "csv build")
	defer tape.destroy(&cdoc)

	xlsx_b, _, xe := sheet.write(&cdoc, .Xlsx)
	testing.expect(t, xe == nil, "csv->xlsx")
	defer delete(xlsx_b)

	xdoc, xbe := sheet.build(xlsx_b, .Xlsx)
	testing.expect(t, xbe == nil, "xlsx build")
	defer tape.destroy(&xdoc)

	json_b, _, je := json.write(&xdoc)
	testing.expect(t, je == nil, "xlsx->json")
	defer delete(json_b)

	jdoc2, jbe2 := json.build(json_b)
	testing.expect(t, jbe2 == nil, "json build")
	defer tape.destroy(&jdoc2)

	ods_b, _, oe := sheet.write(&jdoc2, .Ods)
	testing.expect(t, oe == nil, "json->ods")
	defer delete(ods_b)

	odoc, obe := sheet.build(ods_b, .Ods)
	testing.expect(t, obe == nil, "ods build")
	defer tape.destroy(&odoc)

	pq_b, _, pe := parquet.write(&odoc)
	testing.expect(t, pe == nil, "ods->parquet")
	defer delete(pq_b)

	pdoc, pbe := parquet.build(pq_b)
	testing.expect(t, pbe == nil, "parquet build")
	defer tape.destroy(&pdoc)

	final_json := doc_to_json(t, &pdoc)
	defer delete(final_json)
	testing.expect_value(t, final_json, `[{"city":"Prague","pop":1300000},{"city":"Oslo","pop":700000}]`)
}

@(test)
duplicate_headers_refused_in_validate_and_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ods_b := make_ods_book(`<table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1"/><table:table-cell office:value-type="float" office:value="2"/></table:table-row>` +
		`</table:table>`)
	defer delete(ods_b)

	testing.expect(t, sheet.validate(ods_b, .Ods, {dups = .Refuse}) != nil, "validate must refuse dup header")
	_, berr := sheet.build(ods_b, .Ods, {dups = .Refuse})
	testing.expect(t, berr != nil, "build must refuse dup header")

	// Under .Last (default), succeeds and takes second value.
	expect_sheet_json(t, ods_b, .Ods, `[{"k":2}]`, opts = {dups = .Last})
}

@(test)
float_many_dots_rejected_without_overflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dots := "......................................................................"
	xlsx_ws := strings.concatenate({
		`<?xml version="1.0" encoding="UTF-8"?><worksheet><sheetData>`,
		`<row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row>`,
		`<row r="2"><c r="A2"><v>`, dots, `</v></c></row>`,
		`</sheetData></worksheet>`,
	})
	defer delete(xlsx_ws)
	xlsx_b := make_xlsx_raw(transmute([]u8)xlsx_ws)
	defer delete(xlsx_b)

	_, xf := sheet.validate(xlsx_b, .Xlsx).(tape.Fault)
	testing.expect(t, xf, "xlsx 70 dots must fault cleanly")
	_, xbe := sheet.build(xlsx_b, .Xlsx)
	_, xbf := xbe.(tape.Fault)
	testing.expect(t, xbf, "xlsx build 70 dots must fault cleanly")

	ods_tbl := strings.concatenate({
		`<table:table table:name="S">`,
		`<table:table-row><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>`,
		`<table:table-row><table:table-cell office:value-type="float" office:value="`, dots, `"/></table:table-row>`,
		`</table:table>`,
	})
	defer delete(ods_tbl)
	ods_b := make_ods_book(ods_tbl)
	defer delete(ods_b)

	_, of := sheet.validate(ods_b, .Ods).(tape.Fault)
	testing.expect(t, of, "ods 70 dots must fault cleanly")
	_, obe := sheet.build(ods_b, .Ods)
	_, obf := obe.(tape.Fault)
	testing.expect(t, obf, "ods build 70 dots must fault cleanly")
}

@(test)
validate_and_build_memory_budget_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[{"title":"alpha-long-string-value","count":42,"ratio":3.5},{"title":"beta-second-string","count":99,"ratio":1.25}]`
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		raw := write_json_sheet(t, src, sp)
		defer delete(raw)

		// Sweep tight memory budgets around the tape+slab boundary; validate, build, scan, and records_validate must agree.
		saw_fail := false
		saw_pass := false
		for mem in ([?]u64{64, 128, 192, 220, 240, 260, 280, 300, 320, 360, 400, 512, 1024, 4096, 65536}) {
			opts := sheet.Options{budget = {memory = mem}}
			ve := sheet.validate(raw, sp, opts)
			bdoc, be := sheet.build(raw, sp, opts)
			if be == nil { tape.destroy(&bdoc) }
			sdoc, se := sheet.scan(raw, nil, sp, {}, opts)
			if se == nil { tape.destroy(&sdoc) }
			rec := sheet.records_open(raw, .Elements, sp, opts)
			out: [4]tape.Record
			_ = sheet.records_validate(&rec, out[:])
			re := rec.err
			tape.destroy_records(&rec)

			testing.expectf(t, (ve == nil) == (be == nil), "%v mem=%d: validate=%v vs build=%v", sp, mem, ve, be)
			testing.expectf(t, (ve == nil) == (se == nil), "%v mem=%d: validate=%v vs scan=%v", sp, mem, ve, se)
			testing.expectf(t, (ve == nil) == (re == nil), "%v mem=%d: validate=%v vs records_validate=%v", sp, mem, ve, re)
			if ve != nil {
				saw_fail = true
			} else {
				saw_pass = true
			}
		}
		testing.expect(t, saw_fail && saw_pass, "budget sweep must cross pass/fail boundary")
	}
}

@(test)
tolerated_invalid_utf8_marks_spelling_lax_for_json :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bad_xlsx := make([dynamic]u8)
	defer delete(bad_xlsx)
	append(&bad_xlsx, ..transmute([]u8)string(`<?xml version="1.0" encoding="UTF-8"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k`))
	append(&bad_xlsx, 0xFF)
	append(&bad_xlsx, ..transmute([]u8)string(`</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>v`))
	append(&bad_xlsx, 0xFE)
	append(&bad_xlsx, ..transmute([]u8)string(`</t></is></c></row></sheetData></worksheet>`))
	xlsx_b := make_xlsx_raw(bad_xlsx[:])
	defer delete(xlsx_b)

	// Strict fails.
	testing.expect(t, sheet.validate(xlsx_b, .Xlsx) != nil, "strict rejects invalid UTF-8")
	// Tolerated succeeds, marks SPELLING_LAX, and json.write emits valid UTF-8 with U+FFFD.
	doc, err := sheet.build(xlsx_b, .Xlsx, {tolerate = {.Invalid_Utf8}})
	testing.expectf(t, err == nil, "tolerated build failed: %v", err)
	defer tape.destroy(&doc)
	testing.expect(t, .Tolerated in doc.flags, "must set .Tolerated")
	saw_lax := false
	for n in doc.nodes {
		if n.kind == .String && n.spelling & tape.SPELLING_LAX != 0 {
			saw_lax = true
		}
	}
	testing.expect(t, saw_lax, "string/key nodes with invalid UTF-8 must set SPELLING_LAX")
	jb, _, jerr := json.write(&doc)
	testing.expectf(t, jerr == nil, "json.write failed: %v", jerr)
	defer delete(jb)
	testing.expect(t, utf8.valid_string(string(jb)), "json output must be valid UTF-8")
	testing.expect(t, strings.contains(string(jb), "\uFFFD"), "json output must replace bad bytes with U+FFFD")
}

@(test)
xml_strictness_controls_entities_dup_attrs_and_hex_case :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bad_cases := [?]string{
		// Raw illegal XML 1.0 control byte 0x01.
		`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>a` + "\x01" + `b</t></is></c></row></sheetData></worksheet>`,
		// Forbidden Unicode non-character U+FFFE (EF BF BE) and U+FFFF (EF BF BF).
		`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>a` + "\xEF\xBF\xBE" + `</t></is></c></row></sheetData></worksheet>`,
		`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>a` + "\xEF\xBF\xBF" + `</t></is></c></row></sheetData></worksheet>`,
		// Invalid entity inside skipped attribute (`row/@r`, `c/@s`) and skipped element (`<f>`, `<rPh>`).
		`<?xml version="1.0"?><worksheet><sheetData><row r="&bogus;"><c r="A1"><v>1</v></c></row></sheetData></worksheet>`,
		`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" s="&#0;"><v>1</v></c></row></sheetData></worksheet>`,
		`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1"><f>&bad;</f><v>1</v></c></row></sheetData></worksheet>`,
		`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>ok</t><rPh><t>&bad;</t></rPh></is></c></row></sheetData></worksheet>`,
		// Duplicate attribute name on the same start tag.
		`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" r="B1"><v>1</v></c></row></sheetData></worksheet>`,
		// Uppercase hex char ref `&#X41;` (XML 1.0 requires lowercase `x`).
		`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>&#X41;</t></is></c></row></sheetData></worksheet>`,
	}
	for xml_s, idx in bad_cases {
		zb := make_xlsx_raw(transmute([]u8)xml_s)
		defer delete(zb)
		ve := sheet.validate(zb, .Xlsx)
		testing.expectf(t, ve != nil, "bad XML case %d must be rejected", idx)
	}

	// Unselected ODS table with bogus entity must still be rejected by XML parser.
	ods_b := make_ods_book(
		`<table:table table:name="First"><table:table-row><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row></table:table>` +
		`<table:table table:name="Second"><table:table-row><table:table-cell office:value-type="string"><text:p>&bogus;</text:p></table:table-cell></table:table-row></table:table>`,
	)
	defer delete(ods_b)
	testing.expect(t, sheet.validate(ods_b, .Ods) != nil, "bogus entity in unselected ODS table must fail")

	// Lowercase hex char ref `&#x41;` is valid.
	good_hex := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>&#x41;</t></is></c></row></sheetData></worksheet>`
	gz := make_xlsx_raw(transmute([]u8)good_hex)
	defer delete(gz)
	expect_sheet_json(t, gz, .Xlsx, `[{"k":"A"}]`)

	// Writer must refuse U+FFFE and U+FFFF non-characters.
	nonchar_json := `[{"s":"bad` + "\xEF\xBF\xBE" + `"}]`
	ndoc, ne := json.build(transmute([]u8)nonchar_json)
	testing.expect(t, ne == nil)
	defer tape.destroy(&ndoc)
	_, _, nwerr := sheet.write(&ndoc, .Xlsx)
	_, is_ref := nwerr.(ops_write.Refused)
	testing.expectf(t, is_ref, "writer must refuse U+FFFE, got %v", nwerr)
}

@(test)
wide_integer_roundtrip_and_non_trailing_all_null_rows :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Wide integer `100000000000000000000` round-trips cleanly as finite f64,
	// while exact 64-bit unsigned integers in `(max(i64) ..= max(u64)]` stay lossless `.Uint`.
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		raw := write_json_sheet(t, `[{"x":100000000000000000000}]`, sp)
		defer delete(raw)
		doc, be := sheet.build(raw, sp)
		testing.expectf(t, be == nil, "%v read wide int: %v", sp, be)
		defer tape.destroy(&doc)
		num, nok := tape.node_number(&doc, 2)
		testing.expect(t, nok && num.kind == .Float, "wide int reads back as finite Float")
		testing.expect_value(t, transmute(f64)num.bits, 1e20)

		// Boundary values: max(i64), max(i64)+1, max(u64), plus rewrite (fmt-style round-trip).
		u64_src := `[{"i64max":9223372036854775807,"u64lo":9223372036854775808,"u64max":18446744073709551615}]`
		uraw := write_json_sheet(t, u64_src, sp)
		defer delete(uraw)
		udoc, ube := sheet.build(uraw, sp)
		testing.expectf(t, ube == nil, "%v read u64 boundary: %v", sp, ube)
		defer tape.destroy(&udoc)

		rewritten, _, rwerr := sheet.write(&udoc, sp)
		testing.expectf(t, rwerr == nil, "%v rewrite u64 boundary: %v", sp, rwerr)
		defer delete(rewritten)
		udoc2, ube2 := sheet.build(rewritten, sp)
		testing.expectf(t, ube2 == nil, "%v re-read u64 boundary: %v", sp, ube2)
		defer tape.destroy(&udoc2)

		for d in ([2]^tape.Document{&udoc, &udoc2}) {
			r := tape.Reader{doc = d}
			n0, p0 := tape.member(r, 1, "i64max")
			n1, p1 := tape.member(r, 1, "u64lo")
			n2, p2 := tape.member(r, 1, "u64max")
			testing.expect(t, p0 == .Found && p1 == .Found && p2 == .Found)
			v0, ok0 := tape.node_number(d, n0)
			v1, ok1 := tape.node_number(d, n1)
			v2, ok2 := tape.node_number(d, n2)
			testing.expectf(t, ok0 && v0.kind == .Int && i64(v0.bits) == max(i64), "%v i64max got %v", sp, v0)
			testing.expectf(t, ok1 && v1.kind == .Uint && v1.bits == u64(max(i64)) + 1, "%v u64lo got %v", sp, v1)
			testing.expectf(t, ok2 && v2.kind == .Uint && v2.bits == max(u64), "%v u64max got %v", sp, v2)
		}
	}

	// Overflowing float `1e999` is rejected.
	inf_ws := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>x</t></is></c></row><row r="2"><c r="A2"><v>1e999</v></c></row></sheetData></worksheet>`
	inf_z := make_xlsx_raw(transmute([]u8)inf_ws)
	defer delete(inf_z)
	testing.expect(t, sheet.validate(inf_z, .Xlsx) != nil, "1e999 overflow must be rejected")

	// 2. Non-trailing explicit all-null rows are preserved in both headed and no-header modes.
	roundtrip_json_sheet(t, `[{"a":null,"b":null},{"a":1,"b":2}]`)
	roundtrip_json_sheet(t, `[[],["x"]]`, {no_header = true})

	// 3. ODS huge non-trailing empty row repeat returns Exceeded in O(1), while trailing LibreOffice repeat trims cleanly.
	mid_z := make_ods_book(`<table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row>` +
		`<table:table-row table:number-rows-repeated="999999999"/>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="7"/></table:table-row>` +
		`</table:table>`)
	defer delete(mid_z)
	_, mid_ex := sheet.validate(mid_z, .Ods).(tape.Exceeded)
	testing.expect(t, mid_ex, "huge non-trailing empty row repeat must return Exceeded")
}

@(test)
zip_duplicate_entry_fake_eocd_and_flag_mismatch :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ws := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row><row r="2"><c r="A2"><v>5</v></c></row></sheetData></worksheet>`
	ct := `<?xml version="1.0"?><Types/>`
	wb := `<?xml version="1.0"?><workbook><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>`
	rels := `<?xml version="1.0"?><Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>`

	// 1. Duplicate entry name in Central Directory is rejected.
	dup_zip := build_raw_zip({
		{name = "[Content_Types].xml", data = transmute([]u8)ct},
		{name = "xl/workbook.xml", data = transmute([]u8)wb},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws},
	})
	defer delete(dup_zip)
	_, dup_f := sheet.validate(dup_zip, .Xlsx).(tape.Fault)
	testing.expect(t, dup_f, "duplicate ZIP entry must fault")

	// 2. EOCD comment containing fake PK\x05\x06 signature still locates the real EOCD.
	fake_comment := "prefix PK\x05\x06\x00\x00\x00\x00\x01\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
	comm_zip := make_xlsx_raw(transmute([]u8)ws, nil, fake_comment)
	defer delete(comm_zip)
	expect_sheet_json(t, comm_zip, .Xlsx, `[{"k":5}]`)

	// 3. Mismatched bit-3 data-descriptor flag between LFH and CDFH is rejected.
	flag_zip := build_raw_zip({
		{name = "[Content_Types].xml", data = transmute([]u8)ct, lfh_flags = 8, cd_flags = 0},
		{name = "xl/workbook.xml", data = transmute([]u8)wb},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws},
	})
	defer delete(flag_zip)
	_, fl_f := sheet.validate(flag_zip, .Xlsx).(tape.Fault)
	testing.expect(t, fl_f, "mismatched LFH/CDFH bit-3 flag must fault")
}

@(test)
sparse_wide_row_and_ods_space_expansion_budgets :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Sparse XLSX cell at XFD1 (col 16383) with tight node/memory budget returns Exceeded before resizing.
	sparse_ws := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="XFD1"><v>1</v></c></row></sheetData></worksheet>`
	sparse_z := make_xlsx_raw(transmute([]u8)sparse_ws)
	defer delete(sparse_z)
	e_nodes := sheet.validate(sparse_z, .Xlsx, {budget = {nodes = 16}})
	ex_n, ok_n := e_nodes.(tape.Exceeded)
	testing.expectf(t, ok_n && ex_n.kind == .Nodes, "sparse XLSX nodes budget expected .Nodes, got %v", e_nodes)

	e_mem := sheet.validate(sparse_z, .Xlsx, {budget = {memory = 4096}})
	ex_m, ok_m := e_mem.(tape.Exceeded)
	testing.expectf(t, ok_m && ex_m.kind == .Memory, "sparse XLSX mem budget expected .Memory, got %v", e_mem)

	// 2. ODS `<text:s text:c="1000"/>` enforces `budget.expansion`, and >64K space runs round-trip cleanly within default expansion.
	ods_sp_z := make_ods_book(`<table:table table:name="S"><table:table-row><table:table-cell office:value-type="string"><text:p>a<text:s text:c="1000"/>b</text:p></table:table-cell></table:table-row></table:table>`)
	defer delete(ods_sp_z)
	ex_e, ok_e := sheet.validate(ods_sp_z, .Ods, {budget = {expansion = 100}}).(tape.Exceeded)
	testing.expectf(t, ok_e && ex_e.kind == .Expansion, "ODS text:s expected .Expansion, got %v", ex_e)

	// G283-F02: default expansion cap enforced when budget.expansion == 0, while 65541 spaces succeed.
	spaces := strings.repeat(" ", 65541)
	defer delete(spaces)
	sp_src := strings.concatenate({`[{"s":"a`, spaces, `b"}]`})
	defer delete(sp_src)
	ods_long := write_json_sheet(t, sp_src, .Ods)
	defer delete(ods_long)
	expect_sheet_json(t, ods_long, .Ods, sp_src)
	ods_def_exp := make_ods_book(`<table:table table:name="S"><table:table-row><table:table-cell office:value-type="string"><text:p><text:s text:c="2000000"/></text:p></table:table-cell></table:table-row></table:table>`)
	defer delete(ods_def_exp)
	de_ex, de_ok := sheet.validate(ods_def_exp, .Ods).(tape.Exceeded)
	testing.expect(t, de_ok && de_ex.kind == .Expansion, "default ODS expansion cap must fire")

	// G284-F01: cumulative array-formula slave count hits budget.nodes cap.
	arr_ws := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1"><f t="array" ref="A1:A10">1</f><v>1</v></c><c r="B1"><f t="array" ref="B1:B10">1</f><v>1</v></c></row></sheetData></worksheet>`
	arr_z := make_xlsx_raw(transmute([]u8)arr_ws)
	defer delete(arr_z)
	arr_ex, arr_ok := sheet.validate(arr_z, .Xlsx, {budget = {nodes = 15}}).(tape.Exceeded)
	testing.expect(t, arr_ok && arr_ex.kind == .Memory, "cumulative array slaves must exceed cap")

	// G076-F02 + G283-F01: inline annotation inside <text:p> & list-nested <text:p>.
	ods_nest := make_ods_book(`<table:table table:name="S"><table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="string"><text:p>hi<office:annotation><text:p>note</text:p></office:annotation>!</text:p><text:list><text:list-item><text:p>li</text:p></text:list-item></text:list></table:table-cell></table:table-row></table:table>`)
	defer delete(ods_nest)
	expect_sheet_json(t, ods_nest, .Ods, `[{"k":"hi!\nli"}]`)
	nd, nerr := sheet.build(ods_nest, .Ods)
	testing.expect_value(t, nerr, nil); defer tape.destroy(&nd)
	testing.expect(t, .Comment in nd.present, "inline annotation captured as comment")

	// G079-F02 + G079-F01: 1-row range parity & stream widening past undersized <dimension>.
	r1_z := make_xlsx_raw(transmute([]u8)string(`<?xml version="1.0"?><worksheet><dimension ref="A1:B1"/><sheetData><row r="1"><c r="A1"><v>1</v></c><c r="B1"><v>2</v></c></row></sheetData></worksheet>`))
	defer delete(r1_z)
	expect_sheet_json(t, r1_z, .Xlsx, `[{"A":1,"B":2}]`, {selector = .Range, sheet = "A1:B1"})
	rec1 := sheet.records_open(r1_z, .Elements, .Xlsx, {format = sheet.Sheet_Options{selector = .Range, sheet = "A1:B1"}})
	defer tape.destroy_records(&rec1)
	r1_r: [1]tape.Record; r1_d: [1]tape.Document
	r1_n := sheet.records_scan(&rec1, nil, r1_r[:], r1_d[:])
	r1_j := doc_to_json(t, &r1_d[0]); defer delete(r1_j)
	testing.expect(t, r1_n == 1 && r1_j == `{"A":1,"B":2}`, "stream 1-row range parity")
	w_z := make_xlsx_raw(transmute([]u8)string(`<?xml version="1.0"?><worksheet><dimension ref="A1:B1"/><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c></row><row r="2"><c r="A2"><v>1</v></c><c r="B2"><v>2</v></c><c r="C2"><v>3</v></c></row><row r="3"><c r="A3"><v>4</v></c></row></sheetData></worksheet>`))
	defer delete(w_z)
	recw := sheet.records_open(w_z, .Elements, .Xlsx)
	defer tape.destroy_records(&recw)
	wr: [2]tape.Record; wd: [2]tape.Document
	wn := sheet.records_scan(&recw, nil, wr[:], wd[:])
	wj := doc_to_json(t, &wd[1]); defer delete(wj)
	testing.expect(t, wn == 2 && wj == `{"a":4,"b":null,"C":null}`, "stream widen persists on later row")

	// G075-F02: lossy_extras allowlist flags xl/embeddings/ and xl/slicers/.
	emb_z := build_zip({{name = "xl/workbook.xml", data = nil}, {name = "xl/embeddings/obj1.bin", data = nil}})
	defer delete(emb_z)
	hv, he := sheet.lossy_extras(emb_z, .Xlsx)
	testing.expect(t, !hv && he, "xl/embeddings/ must trigger lossy_extras")
}

@(test)
xlsx_self_closing_bad_cell_type_and_bad_root :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bad_self := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="INVALID"/></row></sheetData></worksheet>`
	z1 := make_xlsx_raw(transmute([]u8)bad_self)
	defer delete(z1)
	_, f1 := sheet.validate(z1, .Xlsx).(tape.Fault)
	testing.expect(t, f1, "self-closing <c t='INVALID'/> must fault")

	bad_root := `<?xml version="1.0"?><notWorksheet><sheetData/></notWorksheet>`
	z2 := make_xlsx_raw(transmute([]u8)bad_root)
	defer delete(z2)
	_, f2 := sheet.validate(z2, .Xlsx).(tape.Fault)
	testing.expect(t, f2, "non-<worksheet> root must fault")
}

@(test)
ods_calcext_value_type_prefers_office_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	zb := make_ods_book(
		`<table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>n</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell calcext:value-type="string" office:value-type="float" office:value="42"><text:p>42</text:p></table:table-cell></table:table-row>` +
		`</table:table>`,
		extra_ns = `xmlns:calcext="urn:org:documentfoundation:names:experimental:calc:xmlns:calcext:1.0"`,
	)
	defer delete(zb)
	expect_sheet_json(t, zb, .Ods, `[{"n":42}]`)
}

@(test)
writer_whitespace_interop_and_marshal_options_check :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. `sheet.marshal` rejects `opts.node != 0` immediately as Bad_Option.
	Row :: struct { a: int }
	rows := []Row{{a = 1}}
	_, merr := sheet.marshal(&rows, .Xlsx, {node = 1})
	bo, is_bo := merr.(tape.Bad_Option)
	testing.expectf(t, is_bo && bo.option == "node", "marshal with node=1 expected Bad_Option{'node'}, got %v", merr)

	// 2. Leading, trailing, consecutive interior spaces, tabs, and newlines round-trip cleanly in both XLSX and ODS.
	roundtrip_json_sheet(t, `[{"s":"  lead"},{"s":"trail  "},{"s":"a   b"},{"s":"a\tb"},{"s":" "},{"s":"trail\t"},{"s":"x\ny"}]`)
}

@(test)
ods_dense_rectangle_oom_bomb_rejected_under_default_options :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Compact ~400-byte ODS bomb: 4,000-column header + 1,000,000 repeated empty rows + 1 cell,
	// plus the reverse ordering (1-col header + 1,000,000 empty rows + 4,000-col trailing row).
	cases := [2]string{
		`<table:table table:name="S">` +
			`<table:table-row><table:table-cell table:number-columns-repeated="4000"/><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:number-rows-repeated="1000000"/>` +
			`<table:table-row><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
			`</table:table>`,
		`<table:table table:name="S">` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:number-rows-repeated="1000000"/>` +
			`<table:table-row><table:table-cell table:number-columns-repeated="4000"/><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
			`</table:table>`,
	}
	for tbl_s, idx in cases {
		ods_b := make_ods_book(tbl_s)
		defer delete(ods_b)

		ve := sheet.validate(ods_b, .Ods)
		_, vex := ve.(tape.Exceeded)
		testing.expectf(t, vex, "case %d: validate must return Exceeded under default Options, got %v", idx, ve)

		bdoc, be := sheet.build(ods_b, .Ods)
		if be == nil { tape.destroy(&bdoc) }
		_, bex := be.(tape.Exceeded)
		testing.expectf(t, bex, "case %d: build must return Exceeded under default Options, got %v", idx, be)

		sdoc, se := sheet.scan(ods_b, nil, .Ods)
		if se == nil { tape.destroy(&sdoc) }
		_, sex := se.(tape.Exceeded)
		testing.expectf(t, sex, "case %d: scan must return Exceeded under default Options, got %v", idx, se)

		rec := sheet.records_open(ods_b, .Elements, .Ods)
		out: [4]tape.Record
		_ = sheet.records_validate(&rec, out[:])
		re := rec.err
		tape.destroy_records(&rec)
		_, rex := re.(tape.Exceeded)
		testing.expectf(t, rex, "case %d: records_validate must return Exceeded under default Options, got %v", idx, re)
	}
}

@(test)
sheet_numbers_xml_eocd_depth_and_ods_covered :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// B1: Double signs like `+-5`, `+-3.14`, `++1` must be rejected cleanly in XLSX and ODS.
	for bad_num in ([?]string{"+-5", "+-3.14", "++1", "--1"}) {
		ws := strings.concatenate({
			`<?xml version="1.0"?><worksheet><sheetData>`,
			`<row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row>`,
			`<row r="2"><c r="A2"><v>`, bad_num, `</v></c></row>`,
			`</sheetData></worksheet>`,
		})
		defer delete(ws)
		zb := make_xlsx_raw(transmute([]u8)ws)
		defer delete(zb)
		_, xf := sheet.validate(zb, .Xlsx).(tape.Fault)
		testing.expectf(t, xf, "xlsx %q must fault", bad_num)

		ods_tbl := strings.concatenate({
			`<table:table table:name="S">`,
			`<table:table-row><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>`,
			`<table:table-row><table:table-cell office:value-type="float" office:value="`, bad_num, `"/></table:table-row>`,
			`</table:table>`,
		})
		defer delete(ods_tbl)
		ob := make_ods_book(ods_tbl)
		defer delete(ob)
		_, of := sheet.validate(ob, .Ods).(tape.Fault)
		testing.expectf(t, of, "ods %q must fault", bad_num)
	}

	// B2: Fake EOCD inside ZIP comment with non-zero disk number must not shadow the real EOCD.
	good_ws := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row><row r="2"><c r="A2"><v>7</v></c></row></sheetData></worksheet>`
	fake_eocd_disk := "PK\x05\x06\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
	comm_z := make_xlsx_raw(transmute([]u8)good_ws, nil, fake_eocd_disk)
	defer delete(comm_z)
	expect_sheet_json(t, comm_z, .Xlsx, `[{"k":7}]`)

	// B3: `budget.steps` is enforced during ZIP central directory parsing.
	step_err := sheet.validate(comm_z, .Xlsx, {budget = {steps = 1}})
	ex_st, is_st := step_err.(tape.Exceeded)
	testing.expectf(t, is_st && ex_st.kind == .Steps, "zip_open tight steps expected .Steps, got %v", step_err)

	// B4: >32 attributes triggers O(A) hash-set duplicate check; unique succeeds, duplicate faults, steps enforced.
	attr_b: strings.Builder
	strings.builder_init(&attr_b)
	defer strings.builder_destroy(&attr_b)
	strings.write_string(&attr_b, `<?xml version="1.0"?><worksheet `)
	for i in 0 ..< 48 {
		strings.write_string(&attr_b, `a`)
		strings.write_int(&attr_b, i)
		strings.write_string(&attr_b, `="1" `)
	}
	strings.write_string(&attr_b, `><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row></sheetData></worksheet>`)
	many_z := make_xlsx_raw(transmute([]u8)strings.to_string(attr_b))
	defer delete(many_z)
	testing.expect(t, sheet.validate(many_z, .Xlsx) == nil, "48 unique attributes must succeed")

	strings.builder_reset(&attr_b)
	strings.write_string(&attr_b, `<?xml version="1.0"?><worksheet `)
	for i in 0 ..< 40 {
		strings.write_string(&attr_b, `a`)
		strings.write_int(&attr_b, i)
		strings.write_string(&attr_b, `="1" `)
	}
	strings.write_string(&attr_b, `a5="dup"><sheetData/></worksheet>`)
	dup_many_z := make_xlsx_raw(transmute([]u8)strings.to_string(attr_b))
	defer delete(dup_many_z)
	_, dup_many_f := sheet.validate(dup_many_z, .Xlsx).(tape.Fault)
	testing.expect(t, dup_many_f, "duplicate attribute past 32-attr threshold must fault")

	// B5: Malformed PI targets and DOCTYPE without whitespace must fault.
	for bad_xml in ([?]string{
		`<??><worksheet><sheetData/></worksheet>`,
		`<? 123 ?><worksheet><sheetData/></worksheet>`,
		`<!DOCTYPEworksheet><worksheet><sheetData/></worksheet>`,
	}) {
		bz := make_xlsx_raw(transmute([]u8)bad_xml)
		defer delete(bz)
		_, bf := sheet.validate(bz, .Xlsx).(tape.Fault)
		testing.expectf(t, bf, "malformed XML %q must fault", bad_xml)
	}

	// B8 + B9: Nested `<extLst><v>/<t>` ignored; custom `sharedStrings` rel target resolved.
	ct := `<?xml version="1.0"?><Types/>`
	wb := `<?xml version="1.0"?><workbook><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>`
	rels := `<?xml version="1.0"?><Relationships>` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="custom/Strings.xml"/>` +
		`</Relationships>`
	ss := `<?xml version="1.0"?><sst><si><t>k</t><extLst><t>BAD</t></extLst></si><si><r><t>ok</t></r><extLst><t>NOPE</t></extLst></si></sst>`
	ws_ext := `<?xml version="1.0"?><worksheet><sheetData>` +
		`<row r="1"><c r="A1" t="s"><v>0</v><extLst><v>99</v></extLst></c></row>` +
		`<row r="2"><c r="A2" t="s"><v>1</v><extLst><v>99</v></extLst></c></row>` +
		`</sheetData></worksheet>`
	custom_ss_z := build_raw_zip({
		{name = "[Content_Types].xml", data = transmute([]u8)ct},
		{name = "xl/workbook.xml", data = transmute([]u8)wb},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels},
		{name = "xl/custom/Strings.xml", data = transmute([]u8)ss},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws_ext},
	})
	defer delete(custom_ss_z)
	expect_sheet_json(t, custom_ss_z, .Xlsx, `[{"k":"ok"}]`)

	// B10: ODS `<table:covered-table-cell>` with cached `<text:p>` must still read as null/empty.
	cov_z := make_ods_book(`<table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1"/><table:covered-table-cell><text:p>hidden</text:p></table:covered-table-cell></table:table-row>` +
		`</table:table>`)
	defer delete(cov_z)
	expect_sheet_json(t, cov_z, .Ods, `[{"a":1,"b":null}]`)
}

@(test)
sheet_nil_allocator_oom_and_atomic_write_to :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_json := `[{"id":1,"name":"Ada"},{"id":2,"name":"Bob"}]`
	jdoc, je := json.build(transmute([]u8)src_json)
	testing.expect(t, je == nil)
	defer tape.destroy(&jdoc)

	Row :: struct {
		id:   i64    `sheet:"id"`,
		name: string `sheet:"name"`,
	}
	rows := []Row{{id = 1, name = "Ada"}}
	nil_alloc := mem.nil_allocator()

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin, _, we := sheet.write(&jdoc, sp)
		testing.expect(t, we == nil)
		defer delete(bin)

		_, v_oom := sheet.validate(bin, sp, {}, nil_alloc).(runtime.Allocator_Error)
		testing.expectf(t, v_oom, "%v validate under nil_allocator must return Allocator_Error", sp)

		_, berr := sheet.build(bin, sp, {}, nil_alloc)
		_, b_oom := berr.(runtime.Allocator_Error)
		testing.expectf(t, b_oom, "%v build under nil_allocator must return Allocator_Error", sp)

		_, serr := sheet.scan(bin, nil, sp, {}, {}, nil_alloc)
		_, s_oom := serr.(runtime.Allocator_Error)
		testing.expectf(t, s_oom, "%v scan under nil_allocator must return Allocator_Error", sp)

		_, _, werr := sheet.write(&jdoc, sp, {}, nil_alloc)
		_, w_oom := werr.(runtime.Allocator_Error)
		testing.expectf(t, w_oom, "%v write under nil_allocator must return Allocator_Error", sp)

		_, merr := sheet.marshal(&rows, sp, {}, nil, nil_alloc)
		_, m_oom := merr.(runtime.Allocator_Error)
		testing.expectf(t, m_oom, "%v marshal under nil_allocator must return Allocator_Error", sp)

		back: []Row
		uerr := sheet.unmarshal(bin, &back, sp, {}, {}, nil_alloc)
		_, u_oom := uerr.(runtime.Allocator_Error)
		testing.expectf(t, u_oom, "%v unmarshal under nil_allocator must return Allocator_Error", sp)

		rec := sheet.records_open(bin, .Elements, sp)
		defer tape.destroy_records(&rec)
		r_out: [2]tape.Record
		_ = sheet.records_validate(&rec, r_out[:], nil_alloc)
		_, r_oom := rec.err.(runtime.Allocator_Error)
		testing.expectf(t, r_oom, "%v records_validate under nil_allocator must return Allocator_Error", sp)
	}

	// Verify `write_to` emits 0 bytes to sink when a cell fails validation on tabular fast path.
	bad_csv := "a,b\n1,ok\x01bad\n"
	cdoc, ce := dsv.build(transmute([]u8)bad_csv, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect(t, ce == nil)
	defer tape.destroy(&cdoc)
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 64, context.allocator)
		defer bytes.buffer_destroy(&buf)
		_, werr := sheet.write_to(bytes.buffer_to_stream(&buf), &cdoc, sp)
		_, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref, "%v write_to illegal ctrl must refuse, got %v", sp, werr)
		testing.expectf(t, len(bytes.buffer_to_bytes(&buf)) == 0, "%v write_to on error must write 0 bytes, wrote %d", sp, len(bytes.buffer_to_bytes(&buf)))
	}
}

@(test)
ods_annotation_comments_not_mixed_into_cell_values :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ods_zip := make_ods_book(`<table:table table:name="S"><table:table-row><table:table-cell office:value-type="string"><text:p>msg</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>empty_noted</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="string"><office:annotation><text:p>Secret note</text:p></office:annotation><text:p>Public</text:p></table:table-cell><table:table-cell><office:annotation><text:p>Only a note</text:p></office:annotation></table:table-cell></table:table-row></table:table>`)
	defer delete(ods_zip)
	expect_sheet_json(t, ods_zip, .Ods, `[{"msg":"Public","empty_noted":null}]`)
}

@(test)
xlsx_date_time_styles_formatted_as_iso8601 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	styles := `<?xml version="1.0" encoding="UTF-8"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><numFmts count="2"><numFmt numFmtId="164" formatCode="yyyy-mm-dd"/><numFmt numFmtId="165" formatCode="yyyy-mm-dd hh:mm:ss"/></numFmts><cellXfs count="5"><xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="164"/><xf numFmtId="165"/><xf numFmtId="20"/></cellXfs></styleSheet>`
	// 46024 = 2026-01-02; 46024.5 = 2026-01-02T12:00:00; 0.25 = 06:00:00
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>d_builtin</t></is></c><c r="B1" t="inlineStr"><is><t>d_custom</t></is></c><c r="C1" t="inlineStr"><is><t>dt</t></is></c><c r="D1" t="inlineStr"><is><t>tm</t></is></c><c r="E1" t="inlineStr"><is><t>num</t></is></c></row><row r="2"><c r="A2" s="1"><v>46024</v></c><c r="B2" s="2"><v>46024</v></c><c r="C2" s="3"><v>46024.5</v></c><c r="D2" s="4"><v>0.25</v></c><c r="E2" s="0"><v>46024</v></c></row></sheetData></worksheet>`

	xlsx_zip := make_xlsx_book({{name = "S1", xml = ws}}, styles_xml = styles)
	defer delete(xlsx_zip)
	expect_sheet_json(t, xlsx_zip, .Xlsx, `[{"d_builtin":"2026-01-02","d_custom":"2026-01-02","dt":"2026-01-02T12:00:00","tm":"06:00:00","num":46024}]`)
}

@(test)
slurped_multi_sheet_workbook_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	slurped := `[{"S1":[{"a":1}],"S2":[{"b":2}]}]`
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin := write_json_sheet(t, slurped, sp)
		defer delete(bin)
		testing.expectf(t, sheet.validate(bin, sp) == nil, "slurped multi-sheet validate %v failed", sp)
		expect_sheet_json(t, bin, sp, `{"S1":[{"a":1}],"S2":[{"b":2}]}`, {all_sheets = true})
	}
}

@(test)
ods_time_duration_normalization_and_fallbacks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ods_zip := make_ods_book(`<table:table table:name="Times">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>hm</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>zero</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>frac</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>elapsed</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>neg</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>days</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="time" office:time-value="PT12H30M"><text:p>12:30</text:p></table:table-cell><table:table-cell office:value-type="time" office:time-value="PT0S"><text:p>00:00</text:p></table:table-cell><table:table-cell office:value-type="time" office:time-value="PT12H30M05.250S"><text:p>12:30:05.25</text:p></table:table-cell><table:table-cell office:value-type="time" office:time-value="PT25H30M00S"><text:p>25:30:00</text:p></table:table-cell><table:table-cell office:value-type="time" office:time-value="-PT01H"><text:p>-01:00</text:p></table:table-cell><table:table-cell office:value-type="time" office:time-value="P1DT02H00M00S"><text:p>26:00</text:p></table:table-cell></table:table-row></table:table>`)
	defer delete(ods_zip)
	// Elapsed durations (>= 24h) normalize to cumulative `H:MM:SS` text (a plain string, not a
	// time of day); negative and day-bearing durations keep their raw form as before.
	expect_sheet_json(t, ods_zip, .Ods, `[{"hm":"12:30:00","zero":"00:00:00","frac":"12:30:05.25","elapsed":"25:30:00","neg":"-PT01H","days":"P1DT02H00M00S"}]`)
}

// ---- Phase 1: native dates, hidden state, `--header-row`, explicit multi-sheet handling ----

@(private = "file")
p1_row0 :: proc(t: ^testing.T, doc: ^tape.Document) -> tape.Node_Index {
	r := tape.Reader{doc = doc}
	row0, pres := tape.element(r, tape.ROOT, 0)
	testing.expectf(t, pres == .Found, "row 0 must exist")
	return row0
}

@(private = "file")
p1_member :: proc(t: ^testing.T, doc: ^tape.Document, row: tape.Node_Index, key: string) -> tape.Node_Index {
	r := tape.Reader{doc = doc}
	n, pres := tape.member(r, row, key)
	testing.expectf(t, pres == .Found, "member %q must exist", key)
	return n
}

@(private = "file")
p1_expect_date :: proc(t: ^testing.T, doc: ^tape.Document, row: tape.Node_Index, key, want_text: string, want_kind: tape.Date_Kind) {
	n := p1_member(t, doc, row, key)
	tbuf: [128]u8
	s, ok := tape.node_text(doc, doc.nodes[n], tbuf[:])
	testing.expect(t, ok, "node text must decode")
	testing.expect_value(t, s, want_text)
	testing.expect_value(t, tape.date_kind(doc, n), want_kind)
}

// XLSX fixture with 1900/1904-selected styles: xf 0 General, 1 builtin date(14), 2 custom time
// (165 `hh:mm:ss`), 3 custom datetime (166), 4 custom elapsed (167 `[h]:mm:ss`), 5 percent (168),
// 6 builtin elapsed `[h]:mm:ss` (46).
@(private = "file")
make_p1_xlsx :: proc(ws_xml: string, date_1904: bool, allocator := context.allocator) -> []u8 {
	styles := `<?xml version="1.0" encoding="UTF-8"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<numFmts count="4"><numFmt numFmtId="165" formatCode="hh:mm:ss"/><numFmt numFmtId="166" formatCode="yyyy-mm-dd hh:mm:ss"/><numFmt numFmtId="167" formatCode="[h]:mm:ss"/><numFmt numFmtId="168" formatCode="0%"/></numFmts>` +
		`<cellXfs count="7"><xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="165"/><xf numFmtId="166"/><xf numFmtId="167"/><xf numFmtId="168"/><xf numFmtId="46"/></cellXfs></styleSheet>`
	return make_xlsx_book({{xml = ws_xml}}, styles_xml = styles, date_1904 = date_1904, allocator = allocator)
}

@(test)
xlsx_native_date_kinds_elapsed_and_typed_cells :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1">` +
		`<c r="A1" t="inlineStr"><is><t>d</t></is></c><c r="B1" t="inlineStr"><is><t>tm</t></is></c>` +
		`<c r="C1" t="inlineStr"><is><t>dt</t></is></c><c r="D1" t="inlineStr"><is><t>el</t></is></c>` +
		`<c r="E1" t="inlineStr"><is><t>ele</t></is></c><c r="F1" t="inlineStr"><is><t>td</t></is></c>` +
		`<c r="G1" t="inlineStr"><is><t>fic</t></is></c><c r="H1" t="inlineStr"><is><t>pct</t></is></c>` +
		`</row>` +
		`<row r="2">` +
		`<c r="A2" s="1"><v>46024</v></c>` + // 2026-01-02
		`<c r="B2" s="2"><v>0.375</v></c>` + // 09:00:00
		`<c r="C2" s="3"><v>46024.5</v></c>` + // 2026-01-02T12:00:00
		`<c r="D2" s="4"><v>1.5</v></c>` + // elapsed 36:00:00 (plain string, >= 24h)
		`<c r="E2" s="6"><v>0.25</v></c>` + // builtin [h]:mm:ss -> 06:00:00 (time of day, zero-padded)
		`<c r="F2" t="d"><v>2026-03-04</v></c>` + // typed ISO date cell
		`<c r="G2" s="1"><v>60</v></c>` + // fictitious 1900-02-29 (plain string, no date tag)
		`<c r="H2" s="5"><v>0.25</v></c>` + // percent-styled number stays a number
		`</row></sheetData></worksheet>`
	zb := make_p1_xlsx(ws, false)
	defer delete(zb)

	doc, err := sheet.build(zb, .Xlsx)
	testing.expectf(t, err == nil, "build failed: %v", err)
	defer tape.destroy(&doc)

	testing.expect(t, .Dates in doc.flags, "doc must be flagged .Dates")
	testing.expect(t, .Tag in doc.present, "doc.present must carry .Tag for spelled dates")
	testing.expect(t, .Styled_Cells in doc.flags, "percent style must be recorded")
	testing.expect(t, .Formulas not_in doc.flags, "no formulas in fixture")

	row0 := p1_row0(t, &doc)
	Expect_Date :: struct { k, v: string, kind: tape.Date_Kind }
	for ex in ([?]Expect_Date{
		{"d", "2026-01-02", .Local_Date}, {"tm", "09:00:00", .Local_Time},
		{"dt", "2026-01-02T12:00:00", .Local_Datetime}, {"el", "36:00:00", .None},
		{"ele", "06:00:00", .Local_Time}, {"td", "2026-03-04", .Local_Date}, {"fic", "1900-02-29", .None},
	}) { p1_expect_date(t, &doc, row0, ex.k, ex.v, ex.kind) }
	pct_n := p1_member(t, &doc, row0, "pct")
	testing.expect_value(t, doc.nodes[pct_n].kind, tape.Kind.Number)
	testing.expect_value(t, tape.date_kind(&doc, pct_n), tape.Date_Kind.None)

	got := doc_to_json(t, &doc)
	defer delete(got)
	testing.expect_value(t, got, `[{"d":"2026-01-02","tm":"09:00:00","dt":"2026-01-02T12:00:00","el":"36:00:00","ele":"06:00:00","td":"2026-03-04","fic":"1900-02-29","pct":0.25}]`)
}

@(test)
xlsx_native_dates_1904_epoch :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>d</t></is></c><c r="B1" t="inlineStr"><is><t>el</t></is></c></row>` +
		`<row r="2"><c r="A2" s="1"><v>0</v></c><c r="B2" s="6"><v>2.5</v></c></row>` +
		`</sheetData></worksheet>`
	zb := make_p1_xlsx(ws, true)
	defer delete(zb)

	doc, err := sheet.build(zb, .Xlsx)
	testing.expectf(t, err == nil, "build 1904 failed: %v", err)
	defer tape.destroy(&doc)

	row0 := p1_row0(t, &doc)
	p1_expect_date(t, &doc, row0, "d", "1904-01-01", .Local_Date)
	p1_expect_date(t, &doc, row0, "el", "60:00:00", .None)
}

@(test)
ods_native_date_and_time_kinds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	zb := make_ods_book(`<table:table table:name="D">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>d</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>dt</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>tm</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>el</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>disp</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="date" office:date-value="2026-12-06"><text:p>12/06/26</text:p></table:table-cell><table:table-cell office:value-type="date" office:date-value="2026-12-06T09:30:00"><text:p>2026-12-06 09:30</text:p></table:table-cell><table:table-cell office:value-type="time" office:time-value="PT09H30M00S"><text:p>09:30</text:p></table:table-cell><table:table-cell office:value-type="time" office:time-value="PT36H00M00S"><text:p>36:00:00</text:p></table:table-cell><table:table-cell office:value-type="date"><text:p>2026-12-06</text:p></table:table-cell></table:table-row></table:table>`)
	defer delete(zb)

	doc, err := sheet.build(zb, .Ods)
	testing.expectf(t, err == nil, "ods build failed: %v", err)
	defer tape.destroy(&doc)

	testing.expect(t, .Dates in doc.flags, "ods doc must be flagged .Dates")
	row0 := p1_row0(t, &doc)
	p1_expect_date(t, &doc, row0, "d", "2026-12-06", .Local_Date)
	p1_expect_date(t, &doc, row0, "dt", "2026-12-06T09:30:00", .Local_Datetime)
	p1_expect_date(t, &doc, row0, "tm", "09:30:00", .Local_Time)
	p1_expect_date(t, &doc, row0, "el", "36:00:00", .None)
	// Display-text-only date cells carry no machine value to tag.
	p1_expect_date(t, &doc, row0, "disp", "2026-12-06", .None)
}

@(test)
dates_roundtrip_xlsx_ods_and_cross_format :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>d</t></is></c><c r="B1" t="inlineStr"><is><t>tm</t></is></c><c r="C1" t="inlineStr"><is><t>el</t></is></c><c r="D1" t="inlineStr"><is><t>ele</t></is></c></row>` +
		`<row r="2"><c r="A2" s="1"><v>46024</v></c><c r="B2" s="2"><v>0.375</v></c><c r="C2" s="4"><v>1.5</v></c><c r="D2" s="6"><v>0.25</v></c></row>` +
		`</sheetData></worksheet>`
	zb := make_p1_xlsx(ws, false)
	defer delete(zb)
	doc, err := sheet.build(zb, .Xlsx)
	testing.expectf(t, err == nil, "build failed: %v", err)
	defer tape.destroy(&doc)

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin, dropped, werr := sheet.write(&doc, sp)
		testing.expectf(t, werr == nil, "write %v failed: %v", sp, werr)
		defer delete(bin)
		testing.expect_value(t, dropped, tape.Facts{})
		testing.expectf(t, sheet.validate(bin, sp) == nil, "validate written %v", sp)

		back, berr := sheet.build(bin, sp)
		testing.expectf(t, berr == nil, "rebuild %v failed: %v", sp, berr)
		defer tape.destroy(&back)
		testing.expect(t, .Dates in back.flags, "round-tripped doc keeps .Dates")
		row0 := p1_row0(t, &back)
		p1_expect_date(t, &back, row0, "d", "2026-01-02", .Local_Date)
		p1_expect_date(t, &back, row0, "tm", "09:00:00", .Local_Time)
		p1_expect_date(t, &back, row0, "el", "36:00:00", .None)
		// Elapsed below 24h zero-pads to HH:MM:SS and round-trips as a native time.
		p1_expect_date(t, &back, row0, "ele", "06:00:00", .Local_Time)
	}

	// YAML spells the dates as unquoted timestamps; Parquet keeps the date column typed.
	yaml_text, _, yerr := yaml.write(&doc, .Yaml_1_2, {indent = 2})
	testing.expectf(t, yerr == nil, "yaml write failed: %v", yerr)
	defer delete(yaml_text)
	testing.expect(t, strings.contains(string(yaml_text), "2026-01-02") && !strings.contains(string(yaml_text), `"2026-01-02"`), string(yaml_text))
	testing.expect(t, strings.contains(string(yaml_text), "09:00:00"), string(yaml_text))

	// TOML native dates become XLSX date serials that read back with their kinds intact.
	tdoc, tberr := toml.build(transmute([]u8)string("d = 2026-01-02\nt = 09:00:00\ndt = 2026-01-02T12:00:00\n"))
	testing.expectf(t, tberr == nil, "toml build failed: %v", tberr)
	defer tape.destroy(&tdoc)
	tbin, _, twerr := sheet.write(&tdoc, .Xlsx)
	testing.expectf(t, twerr == nil, "toml->xlsx write failed: %v", twerr)
	defer delete(tbin)
	tback, tberr2 := sheet.build(tbin, .Xlsx)
	testing.expectf(t, tberr2 == nil, "toml->xlsx rebuild failed: %v", tberr2)
	defer tape.destroy(&tback)
	// The TOML root table reads back as a single-row object keyed by the TOML keys.
	trow := p1_row0(t, &tback)
	p1_expect_date(t, &tback, trow, "d", "2026-01-02", .Local_Date)
	p1_expect_date(t, &tback, trow, "t", "09:00:00", .Local_Time)
	p1_expect_date(t, &tback, trow, "dt", "2026-01-02T12:00:00", .Local_Datetime)

	pq_b, _, pe := parquet.write(&doc)
	testing.expectf(t, pe == nil, "parquet write failed: %v", pe)
	defer delete(pq_b)
	pdoc, pbe := parquet.build(pq_b)
	testing.expectf(t, pbe == nil, "parquet build failed: %v", pbe)
	defer tape.destroy(&pdoc)
	prow0 := p1_row0(t, &pdoc)
	p1_expect_date(t, &pdoc, prow0, "d", "2026-01-02", .Local_Date)
}

@(test)
hidden_sheets_rows_cols_skip_include_and_refuse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	s1 := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<cols><col min="2" max="2" hidden="1"/></cols>` +
		`<sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c><c r="C1" t="inlineStr"><is><t>c</t></is></c></row>` +
		`<row r="2" hidden="1"><c r="A2"><v>1</v></c><c r="B2"><v>2</v></c><c r="C2"><v>3</v></c></row>` +
		`<row r="3"><c r="A3"><v>4</v></c><c r="B3"><v>5</v></c><c r="C3"><v>6</v></c></row>` +
		`</sheetData></worksheet>`
	s2 := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>secret</t></is></c></row><row r="2"><c r="A2"><v>9</v></c></row></sheetData></worksheet>`
	s3 := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>deep</t></is></c></row></sheetData></worksheet>`
	zb := make_xlsx_book({
		{name = "Vis", xml = s1},
		{name = "Hid", xml = s2, state = "hidden"},
		{name = "Very", xml = s3, state = "veryHidden"},
	})
	defer delete(zb)

	// Default: hidden rows/cols are included (no silent data loss); doc flags the extras.
	expect_sheet_json(t, zb, .Xlsx, `[{"a":1,"b":2,"c":3},{"a":4,"b":5,"c":6}]`)
	expect_sheet_json(t, zb, .Xlsx, `{"Vis":[{"a":1,"b":2,"c":3},{"a":4,"b":5,"c":6}],"Hid":[{"secret":9}],"Very":[]}`, {all_sheets = true})

	// Explicit skip filters.
	expect_sheet_json(t, zb, .Xlsx, `[{"a":4,"b":5,"c":6}]`, {flags = {.Skip_Hidden_Rows}})
	expect_sheet_json(t, zb, .Xlsx, `[{"a":1,"c":3},{"a":4,"c":6}]`, {flags = {.Skip_Hidden_Cols}})
	expect_sheet_json(t, zb, .Xlsx, `{"Vis":[{"a":1,"b":2,"c":3},{"a":4,"b":5,"c":6}]}`, {all_sheets = true, flags = {.Skip_Hidden_Sheets}})

	// Explicit selection of a hidden sheet still works by default…
	expect_sheet_json(t, zb, .Xlsx, `[{"secret":9}]`, {sheet = "Hid"})

	// …but is refused when hidden sheets are being skipped.
	_, herr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{sheet = "Hid", flags = {.Skip_Hidden_Sheets}}})
	hf, is_f := herr.(tape.Fault)
	testing.expectf(t, is_f && hf.rules != nil && int(hf.detail) < len(hf.rules.details) && hf.rules.details[hf.detail].code == "sheet_not_found", "hidden selection with skip must refuse sheet_not_found, got %v", herr)

	// ODS parity: hidden sheet/row/col styles (display=false / visibility=collapse).
	ozb := make_ods_book(
		`<table:table table:name="Vis">` +
		`<table:table-column table:style-name="co_hid"/>` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell></table:table-row>` +
		`<table:table-row table:style-name="ro_hid"><table:table-cell office:value-type="float" office:value="1"/><table:table-cell office:value-type="float" office:value="2"/></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="3"/><table:table-cell office:value-type="float" office:value="4"/></table:table-row>` +
		`</table:table>` +
		`<table:table table:name="Hid" table:style-name="ta_hid"><table:table-row><table:table-cell office:value-type="string"><text:p>secret</text:p></table:table-cell></table:table-row></table:table>`,
		auto_styles =
			`<style:style style:name="ta_hid" style:family="table"><style:table-properties table:display="false"/></style:style>` +
			`<style:style style:name="ro_hid" style:family="table-row"><style:table-row-properties table:visibility="collapse"/></style:style>` +
			`<style:style style:name="co_hid" style:family="table-column"><style:table-column-properties table:visibility="collapse"/></style:style>`,
	)
	defer delete(ozb)

	oflags := expect_sheet_json(t, ozb, .Ods, `[{"a":1,"b":2},{"a":3,"b":4}]`)
	testing.expect(t, .Hidden_Content in oflags, "ods doc must flag hidden content")
	expect_sheet_json(t, ozb, .Ods, `[{"b":4}]`, {flags = {.Skip_Hidden_Rows, .Skip_Hidden_Cols}})
}

@(test)
header_row_sparse_alignment_and_empty_headers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>Quarterly Report</t></is></c></row>` +
		`<row r="2"/>` +
		`<row r="4"><c r="A4" t="inlineStr"><is><t>k</t></is></c><c r="B4" t="inlineStr"><is><t>v</t></is></c></row>` +
		`<row r="5"><c r="A5" t="inlineStr"><is><t>x</t></is></c><c r="B5"><v>1</v></c></row>` +
		`<row r="9"><c r="A9" t="inlineStr"><is><t>y</t></is></c><c r="B9"><v>2</v></c></row>` +
		`</sheetData></worksheet>`
	zb := make_p1_xlsx(ws, false)
	defer delete(zb)

	expect_sheet_json(t, zb, .Xlsx, `[{"k":"x","v":1},{"k":"y","v":2}]`, {header_row = 4})
	// An absent header row is a virtual empty header: letter names, data starts after it
	// (the sheet's real row 4 becomes the first data row).
	expect_sheet_json(t, zb, .Xlsx, `[{"A":"k","B":"v"},{"A":"x","B":1},{"A":"y","B":2}]`, {header_row = 3})
	expect_sheet_json(t, zb, .Xlsx, `[]`, {header_row = 99})
	expect_sheet_json(t, zb, .Xlsx, `[["k","v"],["x",1],["y",2]]`, {no_header = true, header_row = 4})

	// Streaming records honor the same header alignment.
	{
		rec := sheet.records_open(zb, .Elements, .Xlsx, {format = sheet.Sheet_Options{header_row = 4}})
		defer tape.destroy_records(&rec)
		r_out: [4]tape.Record
		d_out: [4]tape.Document
		n := sheet.records_scan(&rec, nil, r_out[:], d_out[:])
		testing.expect_value(t, n, 2)
		testing.expect(t, rec.err == nil, "records_scan must be clean")
		for i in 0 ..< n {
			j := doc_to_json(t, &d_out[i])
			defer delete(j)
			testing.expect_value(t, j, `{"k":"x","v":1}` if i == 0 else `{"k":"y","v":2}`)
		}
	}

	// Zero-row sheet and header-only sheet read as empty headed tables, never a fault.
	ezb := make_p1_xlsx(`<?xml version="1.0"?><worksheet><sheetData></sheetData></worksheet>`, false)
	defer delete(ezb)
	expect_sheet_json(t, ezb, .Xlsx, `[]`)
	expect_sheet_json(t, ezb, .Xlsx, `[]`, {no_header = true})

	hzb := make_p1_xlsx(`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>only</t></is></c></row></sheetData></worksheet>`, false)
	defer delete(hzb)
	expect_sheet_json(t, hzb, .Xlsx, `[]`)
	expect_sheet_json(t, hzb, .Xlsx, `[["only"]]`, {no_header = true})
}

@(test)
write_refusals_and_dropped_workbook_extras :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<cols><col min="3" max="3" hidden="1"/></cols><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>n</t></is></c><c r="B1" t="inlineStr"><is><t>f</t></is></c><c r="C1" t="inlineStr"><is><t>h</t></is></c><c r="D1" t="inlineStr"><is><t>d</t></is></c></row>` +
		`<row r="2"><c r="A2" s="5"><v>0.25</v></c><c r="B2"><f>1+2</f><v>3</v></c><c r="C2"><v>7</v></c><c r="D2" s="1"><v>46024</v></c></row>` +
		`</sheetData><mergeCells count="1"><mergeCell ref="A1:B1"/></mergeCells></worksheet>`
	zb := make_p1_xlsx(ws, false)
	defer delete(zb)

	doc, err := sheet.build(zb, .Xlsx)
	testing.expectf(t, err == nil, "build failed: %v", err)
	defer tape.destroy(&doc)
	testing.expect(t, .Formulas in doc.flags, "formula flag")
	testing.expect(t, .Merged_Cells in doc.flags, "merge flag")
	testing.expect(t, .Styled_Cells in doc.flags, "style flag")
	testing.expect(t, .Hidden_Content in doc.flags, "hidden flag")
	testing.expect(t, .Dates in doc.flags, "dates flag")

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin, dropped, werr := sheet.write(&doc, sp)
		testing.expectf(t, werr == nil, "write %v failed: %v", sp, werr)
		defer delete(bin)
		testing.expectf(t, dropped == {.Merge, .Style, .Hidden}, "dropped %v must report unspelled workbook extras only (got %v)", sp, dropped)
		rt, rerr := sheet.build(bin, sp)
		testing.expectf(t, rerr == nil, "round-trip build %v failed: %v", sp, rerr)
		defer tape.destroy(&rt)
		testing.expect(t, .Formula in rt.present, "formula fact must survive write round-trip")
	}

	// `all_sheets` is a read selector; writes refuse it.
	_, _, werr := sheet.write(&doc, .Xlsx, {format = sheet.Sheet_Options{all_sheets = true}})
	bo, is_bo := werr.(tape.Bad_Option)
	testing.expectf(t, is_bo && bo.option == "all_sheets", "all_sheets write must refuse, got %v", werr)

	// An explicit sheet name refuses multi-sheet documents (member names win there).
	multi := `{"A":[{"x":1}],"B":[{"y":2}]}`
	mdoc, merr := json.build(transmute([]u8)multi)
	testing.expect(t, merr == nil, "json build")
	defer tape.destroy(&mdoc)
	_, _, mwerr := sheet.write(&mdoc, .Xlsx, {format = sheet.Sheet_Options{sheet = "Only"}})
	mbo, m_is_bo := mwerr.(tape.Bad_Option)
	testing.expectf(t, m_is_bo && mbo.option == "sheet", "named multi-sheet write must refuse, got %v", mwerr)

	// …and is accepted (as the sheet name) for single-sheet documents.
	bin1 := write_json_sheet(t, `[{"x":1}]`, .Xlsx, {format = sheet.Sheet_Options{sheet = "Only"}})
	defer delete(bin1)
	back, berr := sheet.build(bin1, .Xlsx, {format = sheet.Sheet_Options{sheet = "Only"}})
	testing.expectf(t, berr == nil, "named sheet rebuild failed: %v", berr)
	defer tape.destroy(&back)
}

@(test)
invalid_calendar_dates_stay_plain_strings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Impossible dates must not normalize (2026-02-31 -> Mar 3): they stay plain strings.
	// Real leap dates and the fictitious 1900-02-29 (Excel serial 60) stay tagged.
	zb := make_ods_book(`<table:table table:name="D">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>feb31</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>feb29</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>apr31</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>fic</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>leap</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>y2k</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="date" office:date-value="2026-02-31"><text:p>2026-02-31</text:p></table:table-cell><table:table-cell office:value-type="date" office:date-value="2026-02-29"><text:p>2026-02-29</text:p></table:table-cell><table:table-cell office:value-type="date" office:date-value="2026-04-31"><text:p>2026-04-31</text:p></table:table-cell><table:table-cell office:value-type="date" office:date-value="1900-02-29"><text:p>1900-02-29</text:p></table:table-cell><table:table-cell office:value-type="date" office:date-value="2024-02-29"><text:p>2024-02-29</text:p></table:table-cell><table:table-cell office:value-type="date" office:date-value="2000-02-29"><text:p>2000-02-29</text:p></table:table-cell></table:table-row></table:table>`)
	defer delete(zb)

	doc, err := sheet.build(zb, .Ods)
	testing.expectf(t, err == nil, "ods build failed: %v", err)
	defer tape.destroy(&doc)

	row0 := p1_row0(t, &doc)
	p1_expect_date(t, &doc, row0, "feb31", "2026-02-31", .None)
	p1_expect_date(t, &doc, row0, "feb29", "2026-02-29", .None)
	p1_expect_date(t, &doc, row0, "apr31", "2026-04-31", .None)
	p1_expect_date(t, &doc, row0, "fic", "1900-02-29", .Local_Date)
	p1_expect_date(t, &doc, row0, "leap", "2024-02-29", .Local_Date)
	p1_expect_date(t, &doc, row0, "y2k", "2000-02-29", .Local_Date)

	// Round-trip through XLSX: invalid texts survive verbatim (never rolled to March/May),
	// the fictitious date serializes to serial 60 as a plain string on the way back.
	bin, _, werr := sheet.write(&doc, .Xlsx)
	testing.expectf(t, werr == nil, "xlsx write failed: %v", werr)
	defer delete(bin)
	back, berr := sheet.build(bin, .Xlsx)
	testing.expectf(t, berr == nil, "xlsx rebuild failed: %v", berr)
	defer tape.destroy(&back)
	brow0 := p1_row0(t, &back)
	p1_expect_date(t, &back, brow0, "feb31", "2026-02-31", .None)
	p1_expect_date(t, &back, brow0, "feb29", "2026-02-29", .None)
	p1_expect_date(t, &back, brow0, "apr31", "2026-04-31", .None)
	p1_expect_date(t, &back, brow0, "fic", "1900-02-29", .None)
	p1_expect_date(t, &back, brow0, "leap", "2024-02-29", .Local_Date)
}

@(test)
ods_duration_thousand_hours_falls_back_to_raw :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ods_zip := make_ods_book(`<table:table table:name="Times">` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>max</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>small</text:p></table:table-cell>` +
		`</table:table-row>` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="time" office:time-value="PT1000H00M00S"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time" office:time-value="PT999H00M00S"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time" office:time-value="PT6H00M00S"><text:p>x</text:p></table:table-cell>` +
		`</table:table-row></table:table>`)
	defer delete(ods_zip)

	doc, err := sheet.build(ods_zip, .Ods)
	testing.expectf(t, err == nil, "ods build failed: %v", err)
	defer tape.destroy(&doc)
	got := doc_to_json(t, &doc)
	defer delete(got)
	// >=1000h components keep their raw duration text (no garbage digits); 999h renders
	// cumulatively; <24h renders zero-padded (and is a native time of day).
	testing.expect_value(t, got, `[{"k":"PT1000H00M00S","max":"999:00:00","small":"06:00:00"}]`)
	row0 := p1_row0(t, &doc)
	p1_expect_date(t, &doc, row0, "small", "06:00:00", .Local_Time)
	p1_expect_date(t, &doc, row0, "max", "999:00:00", .None)
}

@(test)
xlsx_serial_fractional_seconds_emitted :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>tm</t></is></c><c r="B1" t="inlineStr"><is><t>dt</t></is></c><c r="C1" t="inlineStr"><is><t>exact</t></is></c></row>` +
		`<row r="2"><c r="A2" s="2"><v>0.37500578703703703</v></c><c r="B2" s="3"><v>46024.37500578703703703</v></c><c r="C2" s="2"><v>0.375</v></c></row>` +
		`</sheetData></worksheet>`
	zb := make_p1_xlsx(ws, false)
	defer delete(zb)

	doc, err := sheet.build(zb, .Xlsx)
	testing.expectf(t, err == nil, "build failed: %v", err)
	defer tape.destroy(&doc)

	row0 := p1_row0(t, &doc)
	p1_expect_date(t, &doc, row0, "tm", "09:00:00.5", .Local_Time)
	p1_expect_date(t, &doc, row0, "dt", "2026-01-02T09:00:00.5", .Local_Datetime)
	p1_expect_date(t, &doc, row0, "exact", "09:00:00", .Local_Time)
}

@(test)
hidden_blank_rows_keep_hidden_marking :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Interior blank rows (self-closing and empty-element forms) keep their hidden flag:
	// default reads keep a null row; `--skip-hidden-rows` drops exactly the hidden one.
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>1</v></c><c r="B2"><v>2</v></c></row>` +
		`<row r="3" hidden="1"/>` +
		`<row r="4"/>` +
		`<row r="5" hidden="1"></row>` +
		`<row r="6"><c r="A6"><v>3</v></c><c r="B6"><v>4</v></c></row>` +
		`</sheetData></worksheet>`
	zb := make_p1_xlsx(ws, false)
	defer delete(zb)

	flags := expect_sheet_json(t, zb, .Xlsx, `[{"a":1,"b":2},{"a":null,"b":null},{"a":null,"b":null},{"a":null,"b":null},{"a":3,"b":4}]`)
	testing.expect(t, .Hidden_Content in flags, "interior hidden blanks must flag hidden content")

	sflags := expect_sheet_json(t, zb, .Xlsx, `[{"a":1,"b":2},{"a":null,"b":null},{"a":3,"b":4}]`, {flags = {.Skip_Hidden_Rows}})
	testing.expect(t, .Hidden_Content not_in sflags, "skipped hidden rows must not flag hidden content")

	// ODS parity: hidden repeated blank row between data rows.
	ozb := make_ods_book(
		`<table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
		`<table:table-row table:style-name="ro_hid"/>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="2"/></table:table-row>` +
		`</table:table>`,
		auto_styles = `<style:style style:name="ro_hid" style:family="table-row"><style:table-row-properties table:visibility="collapse"/></style:style>`,
	)
	defer delete(ozb)
	expect_sheet_json(t, ozb, .Ods, `[{"a":1},{"a":2}]`, {flags = {.Skip_Hidden_Rows}})
}

@(test)
skip_hidden_sheets_default_selector_picks_first_visible :: proc(t: ^testing.T) {
	testkit.deadline(t)
	s1 := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>secret</t></is></c></row><row r="2"><c r="A2"><v>9</v></c></row></sheetData></worksheet>`
	s2 := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>shown</t></is></c></row><row r="2"><c r="A2"><v>7</v></c></row></sheetData></worksheet>`
	zb := make_xlsx_book({{name = "Hid", xml = s1, state = "hidden"}, {name = "Vis", xml = s2}})
	defer delete(zb)

	expect_sheet_json(t, zb, .Xlsx, `[{"shown":7}]`, {flags = {.Skip_Hidden_Sheets}})

	_, herr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{sheet = "Hid", flags = {.Skip_Hidden_Sheets}}})
	testing.expectf(t, herr != nil, "explicit hidden selection with skip must refuse")

	// ODS parity: first table hidden by style, second visible.
	ozb := make_ods_book(
		`<table:table table:name="Hid" table:style-name="ta_hid"><table:table-row><table:table-cell office:value-type="string"><text:p>secret</text:p></table:table-cell></table:table-row></table:table>` +
		`<table:table table:name="Vis"><table:table-row><table:table-cell office:value-type="string"><text:p>shown</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="float" office:value="7"/></table:table-row></table:table>`,
		auto_styles = `<style:style style:name="ta_hid" style:family="table"><style:table-properties table:display="false"/></style:style>`,
	)
	defer delete(ozb)
	expect_sheet_json(t, ozb, .Ods, `[{"shown":7}]`, {flags = {.Skip_Hidden_Sheets}})
}

@(test)
style_accounting_counts_all_cell_types_and_pure_date_xfs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// xfs: 0 default, 1 date(14), 2 percent(custom 168), 3 font-only, 4 duplicate default.
	styles := `<?xml version="1.0" encoding="UTF-8"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<fonts count="2"><font/><font><b/></font></fonts>` +
		`<numFmts count="1"><numFmt numFmtId="168" formatCode="0%"/></numFmts>` +
		`<cellXfs count="5">` +
		`<xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>` +
		`<xf numFmtId="14" fontId="0" fillId="0" borderId="0"/>` +
		`<xf numFmtId="168" fontId="0" fillId="0" borderId="0"/>` +
		`<xf numFmtId="0" fontId="1" fillId="0" borderId="0"/>` +
		`<xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>` +
		`</cellXfs></styleSheet>`
	build_flags :: proc(t: ^testing.T, zb: []u8, sp := sheet.Spec.Xlsx) -> tape.Doc_Flags {
		doc, err := sheet.build(zb, sp)
		testing.expectf(t, err == nil, "build failed: %v", err)
		defer tape.destroy(&doc)
		return doc.flags
	}

	// Styled string + styled bool + styled date cell count; date xf alone does not.
	ws_styled := `<?xml version="1.0"?><worksheet><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>s</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c><c r="C1" t="inlineStr"><is><t>d</t></is></c></row>` +
		`<row r="2"><c r="A2" s="3" t="inlineStr"><is><t>bold</t></is></c><c r="B2" s="2" t="b"><v>1</v></c><c r="C2" s="1"><v>46024</v></c></row>` +
		`</sheetData></worksheet>`
	zb1 := make_xlsx_book({{xml = ws_styled}}, styles_xml = styles)
	defer delete(zb1)
	testing.expect(t, .Styled_Cells in build_flags(t, zb1), "styled string/bool cells must count as styles")

	// Only a date xf and a duplicate-default xf: no dropped styling.
	ws_plain := `<?xml version="1.0"?><worksheet><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>d</t></is></c><c r="B1" t="inlineStr"><is><t>s</t></is></c></row>` +
		`<row r="2"><c r="A2" s="1"><v>46024</v></c><c r="B2" s="4" t="inlineStr"><is><t>plain</t></is></c></row>` +
		`</sheetData></worksheet>`
	zb2 := make_xlsx_book({{xml = ws_plain}}, styles_xml = styles)
	defer delete(zb2)
	testing.expect(t, .Styled_Cells not_in build_flags(t, zb2), "pure date/default xfs must not count as styles")

	// ODS: a pure date cell style does not count; a properties-bearing cell style does.
	ods_styles := `<number:date-style style:name="N1"><number:year style:long="true"/></number:date-style>` +
		`<style:style style:name="ce_date" style:family="table-cell" style:data-style-name="N1"/>` +
		`<style:style style:name="ce_font" style:family="table-cell"><style:text-properties style:font-name="Liberation Sans"/></style:style>`
	ods_base :: `<table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>d</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>x</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell table:style-name="ce_date" office:value-type="date" office:date-value="2026-01-02"><text:p>2026-01-02</text:p></table:table-cell>`
	ozb1 := make_ods_book(ods_base + `</table:table-row></table:table>`, auto_styles = ods_styles)
	defer delete(ozb1)
	testing.expect(t, .Styled_Cells not_in build_flags(t, ozb1, .Ods), "pure ODS date style must not count as dropped styling")

	ozb2 := make_ods_book(ods_base + `<table:table-cell table:style-name="ce_font" office:value-type="string"><text:p>bad</text:p></table:table-cell></table:table-row></table:table>`, auto_styles = ods_styles)
	defer delete(ozb2)
	testing.expect(t, .Styled_Cells in build_flags(t, ozb2, .Ods), "ODS properties-bearing cell style must count")
}

@(test)
token_tape_preserves_workbook_extra_flags_for_sheet_write :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<cols><col min="3" max="3" hidden="1"/></cols><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>n</t></is></c><c r="B1" t="inlineStr"><is><t>f</t></is></c><c r="C1" t="inlineStr"><is><t>h</t></is></c></row>` +
		`<row r="2"><c r="A2" s="5"><v>0.25</v></c><c r="B2"><f>1+2</f><v>3</v></c><c r="C2"><v>7</v></c></row>` +
		`</sheetData><mergeCells count="1"><mergeCell ref="A1:B1"/></mergeCells></worksheet>`
	zb := make_p1_xlsx(ws, false)
	defer delete(zb)
	doc, err := sheet.build(zb, .Xlsx)
	testing.expectf(t, err == nil, "build failed: %v", err)
	defer tape.destroy(&doc)

	tt: ops_write.Token_Tape
	testing.expect_value(t, ops_write.token_tape_start(&tt, false, 0, context.allocator), nil)
	defer ops_write.token_tape_drop(&tt)
	testing.expect_value(t, ops_write.tokens_of(&doc, tape.ROOT, &tt, ops_write.token_tape_take, context.allocator), nil)
	ops_write.token_tape_absorb_flags(&tt, doc.flags)
	tdoc, derr := ops_write.token_tape_document(&tt)
	testing.expectf(t, derr == nil, "token tape document failed: %v", derr)
	testing.expect(t, .Formulas in tdoc.flags && .Merged_Cells in tdoc.flags && .Styled_Cells in tdoc.flags && .Hidden_Content in tdoc.flags, "tape document must carry workbook-extra flags")

	bin, dropped, werr := sheet.write(&tdoc, .Xlsx)
	defer delete(bin)
	testing.expectf(t, werr == nil, "tape sheet write failed: %v", werr)
	testing.expect_value(t, dropped, tape.Facts{.Formula, .Merge, .Style, .Hidden})

	// Without absorbing, the same tape write reports nothing (the regression being fixed).
	tt2: ops_write.Token_Tape
	testing.expect_value(t, ops_write.token_tape_start(&tt2, false, 0, context.allocator), nil)
	defer ops_write.token_tape_drop(&tt2)
	testing.expect_value(t, ops_write.tokens_of(&doc, tape.ROOT, &tt2, ops_write.token_tape_take, context.allocator), nil)
	tdoc2, derr2 := ops_write.token_tape_document(&tt2)
	testing.expectf(t, derr2 == nil, "plain tape document failed: %v", derr2)
	bin2, dropped2, werr2 := sheet.write(&tdoc2, .Xlsx)
	defer delete(bin2)
	testing.expectf(t, werr2 == nil, "plain tape sheet write failed: %v", werr2)
	testing.expect_value(t, dropped2, tape.Facts{})
}

@(test)
records_streaming_large_sheet_stays_linear :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Regression for the O(n^2) streaming reader: row geometry/flags are computed once, so
	// scanning 8k rows is linear. The old per-row rescans took orders of magnitude longer.
	n_rows := 8_000
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>`)
	strings.write_string(&sb, `<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c></row>`)
	for i in 2 ..= n_rows {
		fmt.sbprintf(&sb, `<row r="%d"><c r="A%d"><v>%d</v></c><c r="B%d"><v>%d</v></c></row>`, i, i, i, i, i * 2)
	}
	strings.write_string(&sb, `</sheetData></worksheet>`)
	zb := make_p1_xlsx(strings.to_string(sb), false)
	defer delete(zb)

	rec := sheet.records_open(zb, .Elements, .Xlsx)
	defer tape.destroy_records(&rec)
	r_out: [64]tape.Record
	d_out: [64]tape.Document
	count := 0
	start := time.tick_now()
	for {
		n := sheet.records_scan(&rec, nil, r_out[:], d_out[:])
		testing.expectf(t, rec.err == nil, "records_scan failed: %v", rec.err)
		if count == 0 && n > 0 {
			j := doc_to_json(t, &d_out[0])
			defer delete(j)
			testing.expect_value(t, j, `{"a":2,"b":4}`)
		}
		count += n
		if n == 0 { break }
	}
	elapsed := time.tick_since(start)
	testing.expect_value(t, count, n_rows - 1)
	testing.expectf(t, elapsed < 60 * time.Second, "streaming %d rows took %v (per-row rescan regression?)", n_rows, elapsed)
}

@(test)
ods_direct_table_visibility_hidden_rows_and_cols :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// ODF 1.2 §19.754: `table:visibility` ("collapse", "filter", "hidden") directly on
	// `<table:table-column>` and `<table:table-row>`, plus style-property fallback including "filter".
	ozb := make_ods_book(
		`<table:table table:name="S">` +
		`<table:table-column/>` +
		`<table:table-column table:visibility="collapse"/>` +
		`<table:table-column table:visibility="filter"/>` +
		`<table:table-column table:visibility="hidden"/>` +
		`<table:table-column table:style-name="co_filt"/>` +
		`<table:table-column table:visibility="visible" table:style-name="co_filt"/>` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>c1</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>c2</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>c3</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>c4</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell>` +
		`</table:table-row>` +
		`<table:table-row table:visibility="collapse"><table:table-cell office:value-type="float" office:value="1"/><table:table-cell office:value-type="float" office:value="10"/><table:table-cell office:value-type="float" office:value="20"/><table:table-cell office:value-type="float" office:value="30"/><table:table-cell office:value-type="float" office:value="40"/><table:table-cell office:value-type="float" office:value="50"/></table:table-row>` +
		`<table:table-row table:visibility="filter"><table:table-cell office:value-type="float" office:value="2"/><table:table-cell office:value-type="float" office:value="11"/><table:table-cell office:value-type="float" office:value="21"/><table:table-cell office:value-type="float" office:value="31"/><table:table-cell office:value-type="float" office:value="41"/><table:table-cell office:value-type="float" office:value="51"/></table:table-row>` +
		`<table:table-row table:visibility="hidden"><table:table-cell office:value-type="float" office:value="3"/><table:table-cell office:value-type="float" office:value="12"/><table:table-cell office:value-type="float" office:value="22"/><table:table-cell office:value-type="float" office:value="32"/><table:table-cell office:value-type="float" office:value="42"/><table:table-cell office:value-type="float" office:value="52"/></table:table-row>` +
		`<table:table-row table:style-name="ro_filt"><table:table-cell office:value-type="float" office:value="4"/><table:table-cell office:value-type="float" office:value="13"/><table:table-cell office:value-type="float" office:value="23"/><table:table-cell office:value-type="float" office:value="33"/><table:table-cell office:value-type="float" office:value="43"/><table:table-cell office:value-type="float" office:value="53"/></table:table-row>` +
		`<table:table-row table:visibility="visible" table:style-name="ro_filt"><table:table-cell office:value-type="float" office:value="5"/><table:table-cell office:value-type="float" office:value="14"/><table:table-cell office:value-type="float" office:value="24"/><table:table-cell office:value-type="float" office:value="34"/><table:table-cell office:value-type="float" office:value="44"/><table:table-cell office:value-type="float" office:value="54"/></table:table-row>` +
		`</table:table>`,
		auto_styles =
			`<style:style style:name="ro_filt" style:family="table-row"><style:table-row-properties table:visibility="filter"/></style:style>` +
			`<style:style style:name="co_filt" style:family="table-column"><style:table-column-properties table:visibility="filter"/></style:style>`,
	)
	defer delete(ozb)

	doc, err := sheet.build(ozb, .Ods)
	testing.expectf(t, err == nil, "ods build failed: %v", err)
	defer tape.destroy(&doc)
	testing.expect(t, .Hidden_Content in doc.flags, "direct table:visibility must flag hidden content")

	sflags := expect_sheet_json(t, ozb, .Ods, `[{"k":5,"v":54}]`, {flags = {.Skip_Hidden_Rows, .Skip_Hidden_Cols}})
	testing.expect(t, .Hidden_Content not_in sflags, "skipping all hidden rows/cols must clear hidden flag")
}

@(test)
deferred_blank_row_queue_mixed_trailing_and_sparse_row_nums :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. XLSX mixed trailing hidden + visible blank rows must NOT emit phantom null rows,
	//    yet must still flag `.Hidden_Content` unless `.Skip_Hidden_Rows` is set.
	ws_trail := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>1</v></c></row>` +
		`<row r="3" hidden="1"/>` +
		`<row r="4"/>` +
		`<row r="5" hidden="1"></row>` +
		`<row r="6"></row>` +
		`</sheetData></worksheet>`
	zb_trail := make_p1_xlsx(ws_trail, false)
	defer delete(zb_trail)

	ft := expect_sheet_json(t, zb_trail, .Xlsx, `[{"a":1}]`)
	testing.expect(t, .Hidden_Content in ft, "trailing hidden blanks must flag hidden content")
	fts := expect_sheet_json(t, zb_trail, .Xlsx, `[{"a":1}]`, {flags = {.Skip_Hidden_Rows}})
	testing.expect(t, .Hidden_Content not_in fts, "skipped trailing hidden blanks must not flag hidden content")

	// 2. ODS huge trailing mixed hidden/visible repeat runs stay O(1) without DoS or phantom rows.
	ozb_trail := make_ods_book(`<table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="7"/></table:table-row>` +
		`<table:table-row table:visibility="collapse" table:number-rows-repeated="1000000"/>` +
		`<table:table-row table:number-rows-repeated="1000000"/>` +
		`</table:table>`)
	defer delete(ozb_trail)

	oft := expect_sheet_json(t, ozb_trail, .Ods, `[{"a":7}]`)
	testing.expect(t, .Hidden_Content in oft, "ods trailing huge hidden blanks must flag hidden content")

	// 3. XLSX sparse non-contiguous empty `<row r>` preserves exact row_num on flush.
	ws_sparse := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>Banner</t></is></c></row>` +
		`<row r="2"/>` +
		`<row r="5"/>` +
		`<row r="8" hidden="1"/>` +
		`<row r="10"><c r="A10" t="inlineStr"><is><t>k</t></is></c><c r="B10" t="inlineStr"><is><t>v</t></is></c></row>` +
		`<row r="11"><c r="A11" t="inlineStr"><is><t>x</t></is></c><c r="B11"><v>9</v></c></row>` +
		`</sheetData></worksheet>`
	zb_sparse := make_p1_xlsx(ws_sparse, false)
	defer delete(zb_sparse)

	// Row 5 exists as an explicit empty row -> header_row=5 finds row 5 (not virtual), with data starting at row 8.
	expect_sheet_json(t, zb_sparse, .Xlsx, `[{"A":"k","B":"v"},{"A":"x","B":9}]`, {header_row = 5, flags = {.Skip_Hidden_Rows}})
	// Row 6 is absent (between empty row 5 and hidden row 8) -> virtual header, skipping hidden row 8.
	expect_sheet_json(t, zb_sparse, .Xlsx, `[{"A":"k","B":"v"},{"A":"x","B":9}]`, {header_row = 6, flags = {.Skip_Hidden_Rows}})
	// Row 5 without Skip_Hidden_Rows keeps hidden empty row 8 before row 10.
	expect_sheet_json(t, zb_sparse, .Xlsx, `[{"A":null,"B":null},{"A":"k","B":"v"},{"A":"x","B":9}]`, {header_row = 5})
	// Headerless with header_row=5 proves row 5 itself kept row_num == 5 (not collapsed to 3).
	expect_sheet_json(t, zb_sparse, .Xlsx, `[[],[],["k","v"],["x",9]]`, {no_header = true, header_row = 5})

	// 4. Budgeted alternating trailing blanks stay bounded under tight node budget,
	//    while a following non-empty row surfaces Exceeded{.Nodes}.
	sb_alt := strings.builder_make()
	defer strings.builder_destroy(&sb_alt)
	strings.write_string(&sb_alt, `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c></row><row r="2"><c r="A2"><v>1</v></c></row>`)
	for i in 0 ..< 80 {
		if i % 2 == 0 {
			fmt.sbprintf(&sb_alt, `<row r="%d" hidden="1"/>`, 3 + i)
		} else {
			fmt.sbprintf(&sb_alt, `<row r="%d"/>`, 3 + i)
		}
	}
	alt_tail := strings.to_string(sb_alt)
	ws_alt_ok := strings.concatenate({alt_tail, `</sheetData></worksheet>`})
	defer delete(ws_alt_ok)
	zb_alt_ok := make_p1_xlsx(ws_alt_ok, false)
	defer delete(zb_alt_ok)
	doc_alt, err_alt := sheet.build(zb_alt_ok, .Xlsx, {budget = {nodes = 20}})
	testing.expectf(t, err_alt == nil, "trailing alternating blanks under tight node budget must succeed, got %v", err_alt)
	defer tape.destroy(&doc_alt)
	testing.expect(t, .Hidden_Content in doc_alt.flags, "overflowed trailing hidden blanks still flag hidden content")

	ws_alt_fail := strings.concatenate({alt_tail, `<row r="90"><c r="A90"><v>2</v></c></row></sheetData></worksheet>`})
	defer delete(ws_alt_fail)
	zb_alt_fail := make_p1_xlsx(ws_alt_fail, false)
	defer delete(zb_alt_fail)
	_, err_alt_fail := sheet.build(zb_alt_fail, .Xlsx, {budget = {nodes = 20}})
	ex_alt, is_ex_alt := err_alt_fail.(tape.Exceeded)
	testing.expectf(t, is_ex_alt && ex_alt.kind == .Nodes, "interior blanks past node budget must return Exceeded.Nodes, got %v", err_alt_fail)
}

@(private = "file")
expect_oom_clean :: proc(t: ^testing.T, label: string, data: []u8, run: proc(data: []u8, alloc: runtime.Allocator) -> bool) {
	for limit in 0 ..< 512 {
		ta: mem.Tracking_Allocator
		mem.tracking_allocator_init(&ta, context.allocator)
		fa := testkit.Failing{backing = mem.tracking_allocator(&ta), fail_at = limit, sticky = true}
		done := run(data, testkit.failing_allocator(&fa))
		testing.expectf(t, len(ta.bad_free_array) == 0, "%s OOM at limit=%d had %d bad frees", label, limit, len(ta.bad_free_array))
		testing.expectf(t, len(ta.allocation_map) == 0, "%s OOM at limit=%d leaked %d allocations", label, limit, len(ta.allocation_map))
		mem.tracking_allocator_destroy(&ta)
		if done {
			break
		}
	}
}

@(test)
oom_cleanup_no_double_free_or_leak :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// ODS fixture with multiple styles (table, row, col, self-closing cell, open cell) and two sheets.
	ozb := make_ods_book(
		`<table:table table:name="S1" table:style-name="ta1">` +
		`<table:table-column table:style-name="co1"/><table:table-column/>` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell table:style-name="ce1" office:value-type="float" office:value="1"/><table:table-cell table:style-name="ce2" office:value-type="float" office:value="2"/></table:table-row>` +
		`</table:table>` +
		`<table:table table:name="S2" table:style-name="ta2">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row>` +
		`</table:table>`,
		auto_styles =
			`<number:date-style style:name="N1"><number:year style:long="true"/></number:date-style>` +
			`<style:style style:name="ta1" style:family="table"><style:table-properties table:display="true"/></style:style>` +
			`<style:style style:name="ta2" style:family="table"><style:table-properties table:display="false"/></style:style>` +
			`<style:style style:name="ro1" style:family="table-row"><style:table-row-properties table:visibility="collapse"/></style:style>` +
			`<style:style style:name="co1" style:family="table-column"><style:table-column-properties table:visibility="hidden"/></style:style>` +
			`<style:style style:name="ce1" style:family="table-cell" style:data-style-name="N1"/>` +
			`<style:style style:name="ce2" style:family="table-cell" style:data-style-name="N1"><style:text-properties style:font-name="Sans"/></style:style>`,
	)
	defer delete(ozb)

	// 1. ODS build with explicit sheet selector (exercises both `ods_collect_table_names` and `ods_parse_content_xml` + `apply_hidden_filters`).
	expect_oom_clean(t, "ods build", ozb, proc(data: []u8, alloc: runtime.Allocator) -> bool {
		doc, err := sheet.build(data, .Ods, {format = sheet.Sheet_Options{sheet = "S1", flags = {.Skip_Hidden_Cols}}}, alloc)
		if err == nil { tape.destroy(&doc) }
		return err == nil
	})

	// 2. ODS inspect under incremental OOM.
	expect_oom_clean(t, "ods inspect", ozb, proc(data: []u8, alloc: runtime.Allocator) -> bool {
		info, err := sheet.inspect(data, .Ods, {}, alloc)
		if err == nil { sheet.workbook_info_destroy(&info) }
		return err == nil
	})

	// 3. XLSX build with `.Skip_Hidden_Cols` (exercises `apply_hidden_filters` `new_cells` OOM cleanup).
	ws := `<?xml version="1.0"?><worksheet><cols><col min="2" max="2" hidden="1"/></cols><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c><c r="C1" t="inlineStr"><is><t>c</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>1</v></c><c r="B2"><v>2</v></c><c r="C2"><v>3</v></c></row>` +
		`<row r="3"><c r="A3"><v>4</v></c><c r="B3"><v>5</v></c><c r="C3"><v>6</v></c></row>` +
		`</sheetData></worksheet>`
	xzb := make_p1_xlsx(ws, false)
	defer delete(xzb)
	expect_oom_clean(t, "xlsx skip-cols", xzb, proc(data: []u8, alloc: runtime.Allocator) -> bool {
		doc, err := sheet.build(data, .Xlsx, {format = sheet.Sheet_Options{flags = {.Skip_Hidden_Cols}}}, alloc)
		if err == nil { tape.destroy(&doc) }
		return err == nil
	})
}

@(test)
date_strict_parsing_lotus_tz_and_range_fallbacks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Malformed offsets, 1-digit hours, display-only ODS `.Time`, and >320 fractional digits.
	zeros_350 := strings.repeat("0", 350)
	defer delete(zeros_350)
	long_dt := strings.concatenate({"2026-01-02T12:00:00.5", zeros_350})
	defer delete(long_dt)

	ods_edge := strings.concatenate({
		`<table:table table:name="D">` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string"><text:p>colons</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>bad99</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>short_off</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>one_hr</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>t_one_hr</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>t_disp</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>long_frac</text:p></table:table-cell>` +
		`</table:table-row>` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="date" office:date-value="2026-01-02T12:00:00+:::::"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="date" office:date-value="2026-01-02T12:00:00+99:99"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="date" office:date-value="2026-01-02T12:00:00+12:3"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="date" office:date-value="2026-01-02T6:00:00"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time" office:time-value="6:00:00"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time"><text:p>09:30:00</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="date" office:date-value="`, long_dt, `"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell table:number-columns-repeated="18446744073709551615"/>` +
		`</table:table-row></table:table>`,
	})
	defer delete(ods_edge)
	ozb := make_ods_book(ods_edge)
	defer delete(ozb)

	odoc, oerr := sheet.build(ozb, .Ods)
	testing.expectf(t, oerr == nil, "ods edge date build failed: %v", oerr)
	defer tape.destroy(&odoc)
	orow0 := p1_row0(t, &odoc)
	p1_expect_date(t, &odoc, orow0, "colons", "2026-01-02T12:00:00+:::::", .None)
	p1_expect_date(t, &odoc, orow0, "bad99", "2026-01-02T12:00:00+99:99", .None)
	p1_expect_date(t, &odoc, orow0, "short_off", "2026-01-02T12:00:00+12:3", .None)
	p1_expect_date(t, &odoc, orow0, "one_hr", "2026-01-02T6:00:00", .None)
	p1_expect_date(t, &odoc, orow0, "t_one_hr", "6:00:00", .None)
	p1_expect_date(t, &odoc, orow0, "t_disp", "09:30:00", .None)
	p1_expect_date(t, &odoc, orow0, "long_frac", long_dt, .Local_Datetime)

	// >350 fractional digits must round-trip cleanly through XLSX without NaN corruption.
	xbin_long, _, xw_err := sheet.write(&odoc, .Xlsx)
	testing.expectf(t, xw_err == nil, "xlsx write long_frac failed: %v", xw_err)
	defer delete(xbin_long)
	xback_long, xb_err := sheet.build(xbin_long, .Xlsx)
	testing.expectf(t, xb_err == nil, "xlsx rebuild long_frac failed: %v", xb_err)
	defer tape.destroy(&xback_long)
	p1_expect_date(t, &xback_long, p1_row0(t, &xback_long), "long_frac", "2026-01-02T12:00:00.5", .Local_Datetime)

	// Display-only ODS `.Time` alone must NOT set `.Dates` on the document.
	ozb_td := make_ods_book(`<table:table table:name="T"><table:table-row><table:table-cell office:value-type="string"><text:p>tm</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="time"><text:p>09:30:00</text:p></table:table-cell></table:table-row></table:table>`)
	defer delete(ozb_td)
	td_doc, td_err := sheet.build(ozb_td, .Ods)
	testing.expectf(t, td_err == nil, "ods display-only time build failed: %v", td_err)
	defer tape.destroy(&td_doc)
	testing.expect(t, .Dates not_in td_doc.flags, "display-only ODS time must not set .Dates")

	// 2. Timezone normalization across the 1900-02-29 Lotus leap-day boundary.
	lotus_toml := "back = 1900-03-01T00:30:00+02:00\nfwd = 1900-02-28T23:30:00-02:00\n"
	ltdoc, lterr := toml.build(transmute([]u8)lotus_toml)
	testing.expectf(t, lterr == nil, "toml lotus build failed: %v", lterr)
	defer tape.destroy(&ltdoc)
	lbin, ldrop, lwerr := sheet.write(&ltdoc, .Xlsx)
	testing.expectf(t, lwerr == nil, "lotus xlsx write failed: %v", lwerr)
	defer delete(lbin)
	testing.expect(t, .Tag not_in ldrop, "in-range lotus boundary datetimes must not drop .Tag")
	lback, lberr := sheet.build(lbin, .Xlsx)
	testing.expectf(t, lberr == nil, "lotus xlsx rebuild failed: %v", lberr)
	defer tape.destroy(&lback)
	lrow0 := p1_row0(t, &lback)
	p1_expect_date(t, &lback, lrow0, "back", "1900-02-28T22:30:00", .Local_Datetime)
	p1_expect_date(t, &lback, lrow0, "fwd", "1900-03-01T01:30:00", .Local_Datetime)

	// 3. Out-of-range dates fall back to inline strings on XLSX (never corrupted to numbers) and report dropped `.Tag`.
	oor_toml := "pre_d = 1899-12-31\npre_dt = 1899-12-31T12:00:00\npre_tz = 1900-01-01T00:30:00+02:00\npost_tz = 9999-12-31T23:30:00-02:00\n"
	od_toml, od_err := toml.build(transmute([]u8)oor_toml)
	testing.expectf(t, od_err == nil, "toml out-of-range build failed: %v", od_err)
	defer tape.destroy(&od_toml)
	obin, odrop, owerr := sheet.write(&od_toml, .Xlsx)
	testing.expectf(t, owerr == nil, "out-of-range xlsx write failed: %v", owerr)
	defer delete(obin)
	testing.expect(t, .Tag in odrop, "out-of-range dates falling back to string must report dropped .Tag")
	oback, oberr := sheet.build(obin, .Xlsx)
	testing.expectf(t, oberr == nil, "out-of-range xlsx rebuild failed: %v", oberr)
	defer tape.destroy(&oback)
	orow := p1_row0(t, &oback)
	p1_expect_date(t, &oback, orow, "pre_d", "1899-12-31", .None)
	p1_expect_date(t, &oback, orow, "pre_dt", "1899-12-31T12:00:00", .None)
	p1_expect_date(t, &oback, orow, "pre_tz", "1900-01-01T00:30:00+02:00", .None)
	p1_expect_date(t, &oback, orow, "post_tz", "9999-12-31T23:30:00-02:00", .None)

	// 4. ODS `office:date-value` normalization ('T', 'Z', `±HH:MM`).
	ozb_in := make_ods_book(`<table:table table:name="N">` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string"><text:p>sp</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>lz</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>hh</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>hhmm</text:p></table:table-cell>` +
		`</table:table-row>` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="date" office:date-value="2026-01-02 12:30:00"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="date" office:date-value="2026-01-02t12:30:00z"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="date" office:date-value="2026-01-02 12:30:00+02"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="date" office:date-value="2026-01-02T12:30:00-0530"><text:p>x</text:p></table:table-cell>` +
		`</table:table-row></table:table>`)
	defer delete(ozb_in)
	ndoc, nerr := sheet.build(ozb_in, .Ods)
	testing.expectf(t, nerr == nil, "ods norm source build failed: %v", nerr)
	defer tape.destroy(&ndoc)
	nbin, ndrop, nwerr := sheet.write(&ndoc, .Ods)
	testing.expectf(t, nwerr == nil, "ods norm write failed: %v", nwerr)
	defer delete(nbin)
	testing.expect_value(t, ndrop, tape.Facts{})
	nback, nberr := sheet.build(nbin, .Ods)
	testing.expectf(t, nberr == nil, "ods norm rebuild failed: %v", nberr)
	defer tape.destroy(&nback)
	nrow0 := p1_row0(t, &nback)
	p1_expect_date(t, &nback, nrow0, "sp", "2026-01-02T12:30:00", .Local_Datetime)
	p1_expect_date(t, &nback, nrow0, "lz", "2026-01-02T12:30:00Z", .Datetime)
	p1_expect_date(t, &nback, nrow0, "hh", "2026-01-02T12:30:00+02:00", .Datetime)
	p1_expect_date(t, &nback, nrow0, "hhmm", "2026-01-02T12:30:00-05:30", .Datetime)
}

@(test)
ods_repeat_cursor_u64_wraparound_safe :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ozb := make_ods_book(`<table:table table:name="Wrap">` +
		`<table:table-column/>` +
		`<table:table-column table:visibility="collapse" table:number-columns-repeated="18446744073709551615"/>` +
		`<table:table-column/>` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1"/><table:table-cell office:value-type="float" office:value="2"/></table:table-row>` +
		`<table:table-row table:number-rows-repeated="18446744073709551615"/>` +
		`</table:table>`)
	defer delete(ozb)
	expect_sheet_json(t, ozb, .Ods, `[{"a":1}]`, {flags = {.Skip_Hidden_Cols}})
}

@(test)
xlsx_date_xf_with_font_fill_or_border_flags_styled :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// xfs: 0 default, 1 pure date, 2 date+font, 3 date+fill, 4 date+border.
	styles := `<?xml version="1.0" encoding="UTF-8"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<fonts count="2"><font/><font><b/></font></fonts>` +
		`<fills count="2"><fill/><fill><patternFill patternType="solid"/></fill></fills>` +
		`<borders count="2"><border/><border><left style="thin"/></border></borders>` +
		`<cellXfs count="5">` +
		`<xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>` +
		`<xf numFmtId="14" fontId="0" fillId="0" borderId="0"/>` +
		`<xf numFmtId="14" fontId="1" fillId="0" borderId="0"/>` +
		`<xf numFmtId="14" fontId="0" fillId="1" borderId="0"/>` +
		`<xf numFmtId="14" fontId="0" fillId="0" borderId="1"/>` +
		`</cellXfs></styleSheet>`

	for s_idx in 1 ..= 4 {
		ws := fmt.aprintf(`<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>d</t></is></c></row><row r="2"><c r="A2" s="%d"><v>46024</v></c></row></sheetData></worksheet>`, s_idx)
		defer delete(ws)
		zb := make_xlsx_book({{xml = ws}}, styles_xml = styles)
		defer delete(zb)
		doc, err := sheet.build(zb, .Xlsx)
		testing.expectf(t, err == nil, "build s=%d failed: %v", s_idx, err)
		defer tape.destroy(&doc)
		testing.expect(t, .Dates in doc.flags, "date xf must still set .Dates")
		want_styled := s_idx > 1
		testing.expectf(t, (.Styled_Cells in doc.flags) == want_styled, "s=%d styled expected=%v got=%v", s_idx, want_styled, .Styled_Cells in doc.flags)
		bin, dropped, werr := sheet.write(&doc, .Xlsx)
		testing.expectf(t, werr == nil, "write s=%d failed: %v", s_idx, werr)
		defer delete(bin)
		testing.expectf(t, (.Style in dropped) == want_styled, "s=%d dropped .Style expected=%v got=%v", s_idx, want_styled, .Style in dropped)
	}
}

@(test)
all_sheets_skip_hidden_sheets_prefilters_flags_and_blanks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// XLSX: visible sheet is completely plain; hidden sheet has formulas, merges, styles, dates, and trailing hidden blanks.
	styles := `<?xml version="1.0"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><cellXfs count="3"><xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="10"/></cellXfs></styleSheet>`
	s1 := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c></row><row r="2"><c r="A2"><v>1</v></c></row></sheetData></worksheet>`
	s2 := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>d</t></is></c><c r="B1" t="inlineStr"><is><t>f</t></is></c></row><row r="2"><c r="A2" s="1"><v>46024</v></c><c r="B2" s="2"><f>1+1</f><v>2</v></c></row><row r="3" hidden="1"/></sheetData><mergeCells count="1"><mergeCell ref="A1:B1"/></mergeCells></worksheet>`
	xzb := make_xlsx_book({{name = "Vis", xml = s1}, {name = "Hid", xml = s2, state = "hidden"}}, styles_xml = styles)
	defer delete(xzb)

	xdoc, xerr := sheet.build(xzb, .Xlsx, {format = sheet.Sheet_Options{all_sheets = true, flags = {.Skip_Hidden_Sheets}}})
	testing.expectf(t, xerr == nil, "xlsx all_sheets+skip build failed: %v", xerr)
	defer tape.destroy(&xdoc)
	testing.expect(t, .Formulas not_in xdoc.flags, "hidden sheet formulas must not leak into doc.flags")
	testing.expect(t, .Merged_Cells not_in xdoc.flags, "hidden sheet merges must not leak into doc.flags")
	testing.expect(t, .Styled_Cells not_in xdoc.flags, "hidden sheet styles must not leak into doc.flags")
	testing.expect(t, .Dates not_in xdoc.flags, "hidden sheet dates must not leak into doc.flags")
	testing.expect(t, .Hidden_Content not_in xdoc.flags, "hidden sheet blanks must not leak into doc.flags")

	// ODS parity for `all_sheets` + `.Skip_Hidden_Sheets` pre-filter.
	ozb := make_ods_book(
		`<table:table table:name="Vis"><table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="float" office:value="1"/></table:table-row></table:table>` +
		`<table:table table:name="Hid" table:style-name="ta_hid">` +
		`<table:table-row><table:table-cell table:number-columns-spanned="2" office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell table:style-name="ce_bold" table:formula="=1" office:value-type="date" office:date-value="2026-01-02"><text:p>2026-01-02</text:p></table:table-cell></table:table-row>` +
		`<table:table-row table:visibility="collapse"/>` +
		`</table:table>`,
		auto_styles =
			`<style:style style:name="ta_hid" style:family="table"><style:table-properties table:display="false"/></style:style>` +
			`<style:style style:name="ce_bold" style:family="table-cell"><style:text-properties style:font-name="Sans"/></style:style>`,
	)
	defer delete(ozb)

	odoc, oerr := sheet.build(ozb, .Ods, {format = sheet.Sheet_Options{all_sheets = true, flags = {.Skip_Hidden_Sheets}}})
	testing.expectf(t, oerr == nil, "ods all_sheets+skip build failed: %v", oerr)
	defer tape.destroy(&odoc)
	testing.expect(t, .Formulas not_in odoc.flags, "ods hidden sheet formulas must not leak")
	testing.expect(t, .Merged_Cells not_in odoc.flags, "ods hidden sheet merges must not leak")
	testing.expect(t, .Styled_Cells not_in odoc.flags, "ods hidden sheet styles must not leak")
	testing.expect(t, .Dates not_in odoc.flags, "ods hidden sheet dates must not leak")
	testing.expect(t, .Hidden_Content not_in odoc.flags, "ods hidden sheet blanks must not leak")

	// All sheets hidden with `.Skip_Hidden_Sheets` + `.Skip_Hidden_Rows` yields `{}` with no `.Hidden_Content`.
	ozb_ah := make_ods_book(
		`<table:table table:name="Hid" table:style-name="ta_hid"><table:table-row table:visibility="collapse"/></table:table>`,
		auto_styles = `<style:style style:name="ta_hid" style:family="table"><style:table-properties table:display="false"/></style:style>`,
	)
	defer delete(ozb_ah)
	ah_flags := expect_sheet_json(t, ozb_ah, .Ods, `{}`, {all_sheets = true, flags = {.Skip_Hidden_Sheets, .Skip_Hidden_Rows}})
	testing.expect(t, .Hidden_Content not_in ah_flags, "all-hidden skipped must not flag hidden content")
}

@(test)
xlsx_col_missing_min_skip_hidden_cols_trim_and_explicit_tag_dropped :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `<col max="3" hidden="1"/>` (missing `min`) must not underflow or hide columns;
	//    and `.Skip_Hidden_Cols` trims trailing `.Empty` cells exposed when the rightmost col is hidden.
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<cols><col max="3" hidden="1"/><col min="3" max="3" hidden="1"/></cols>` +
		`<sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="C1" t="inlineStr"><is><t>hid</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>42</v></c><c r="C2"><v>99</v></c></row>` +
		`</sheetData></worksheet>`
	zb := make_p1_xlsx(ws, false)
	defer delete(zb)

	expect_sheet_json(t, zb, .Xlsx, `[{"a":42}]`, {flags = {.Skip_Hidden_Cols}})
	expect_sheet_json(t, zb, .Xlsx, `[["a"],[42]]`, {no_header = true, flags = {.Skip_Hidden_Cols}})

	// 2. Document with BOTH native `.Dates` AND an explicit non-date `.Tag` fact must keep `.Tag` in `dropped`.
	yaml_src := "- d: 2026-01-02\n  v: !custom hello\n"
	ydoc, yerr := yaml.build(transmute([]u8)yaml_src, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	testing.expectf(t, yerr == nil, "yaml build failed: %v", yerr)
	defer tape.destroy(&ydoc)
	testing.expect(t, .Dates in ydoc.flags && .Tag in ydoc.present, "yaml doc must have both .Dates and .Tag")

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin, dropped, werr := sheet.write(&ydoc, sp)
		testing.expectf(t, werr == nil, "sheet.write %v failed: %v", sp, werr)
		defer delete(bin)
		testing.expectf(t, .Tag in dropped, "sheet.write %v must preserve .Tag in dropped when explicit non-date tags exist", sp)
	}
}

@(test)
workbook_tables_defined_names_and_autofilter_drop_flags :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. XLSX full build + write + token_tape + streaming records all surface `.Tables`,
	//    `.Defined_Names`, `.Auto_Filter` (and report `.Table`, `.Defined_Name`, `.Auto_Filter`).
	tbl_xml := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="SalesTbl" displayName="SalesTbl" ref="A1:B2" headerRowCount="1" totalsRowCount="0"><tableColumns count="2"><tableColumn id="1" name="item"/><tableColumn id="2" name="qty"/></tableColumns></table>`
	s1_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/></Relationships>`
	ws_rich := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<dimension ref="A1:B2"/><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>item</t></is></c><c r="B1" t="inlineStr"><is><t>qty</t></is></c></row>` +
		`<row r="2"><c r="A2" t="inlineStr"><is><t>apple</t></is></c><c r="B2"><v>5</v></c></row>` +
		`</sheetData><autoFilter ref="A1:B2"/><tableParts count="1"><tablePart r:id="rId1"/></tableParts></worksheet>`
	zb := make_minimal_xlsx(
		ws_rich,
		wb_extra = `<definedNames><definedName name="SalesArea">Sales!$A$1:$B$2</definedName></definedNames>`,
		extra_entries = {
			{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)s1_rels, deflate_entry = true},
			{name = "xl/tables/table1.xml", data = transmute([]u8)tbl_xml, deflate_entry = true},
		},
		name = "Sales",
	)
	defer delete(zb)

	doc, berr := sheet.build(zb, .Xlsx)
	testing.expectf(t, berr == nil, "build failed: %v", berr)
	defer tape.destroy(&doc)
	testing.expect(t, .Tables in doc.flags && .Defined_Names in doc.flags && .Auto_Filter in doc.flags, "all 3 flags must be set")

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin, dropped, werr := sheet.write(&doc, sp)
		testing.expectf(t, werr == nil, "write %v failed: %v", sp, werr)
		defer delete(bin)
		testing.expect_value(t, dropped, tape.Facts{.Table, .Defined_Name, .Auto_Filter})
	}
	bin_af, dropped_af, werr_af := sheet.write(&doc, .Xlsx, {format = sheet.Sheet_Options{flags = {.Auto_Filter}}})
	testing.expectf(t, werr_af == nil, "write xlsx with autofilter failed: %v", werr_af)
	defer delete(bin_af)
	testing.expect_value(t, dropped_af, tape.Facts{.Table, .Defined_Name, .Auto_Filter})

	tt: ops_write.Token_Tape
	testing.expect_value(t, ops_write.token_tape_start(&tt, false, 0, context.allocator), nil)
	defer ops_write.token_tape_drop(&tt)
	testing.expect_value(t, ops_write.tokens_of(&doc, tape.ROOT, &tt, ops_write.token_tape_take, context.allocator), nil)
	ops_write.token_tape_absorb_flags(&tt, doc.flags)
	tdoc, derr := ops_write.token_tape_document(&tt)
	testing.expectf(t, derr == nil, "token_tape_document failed: %v", derr)
	tbin, tdropped, twerr := sheet.write(&tdoc, .Xlsx)
	defer delete(tbin)
	testing.expectf(t, twerr == nil, "token tape write failed: %v", twerr)
	testing.expect_value(t, tdropped, tape.Facts{.Table, .Defined_Name, .Auto_Filter})

	// Streaming `records_open` preserves all 3 flags, ignores literal `"autoFilter"`/`"tablePart"` text,
	// and does not leak hidden-sheet tables/autoFilter when `.Skip_Hidden_Sheets` is set.
	rec := sheet.records_open(zb, .Elements, .Xlsx)
	defer tape.destroy(&rec)
	sdocs: [2]tape.Document
	ssrc: [2]tape.Record
	sn := sheet.records_scan(&rec, nil, ssrc[:], sdocs[:])
	testing.expectf(t, rec.err == nil && sn == 1, "expected 1 streamed row, got sn=%d err=%v", sn, rec.err)
	if sn >= 1 {
		testing.expect(t, .Tables in sdocs[0].flags && .Defined_Names in sdocs[0].flags && .Auto_Filter in sdocs[0].flags, "streamed doc must carry all 3 flags")
	}

	zb_lit := make_minimal_xlsx(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:B2"/><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>col</t></is></c><c r="B1" t="inlineStr"><is><t>v</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>autoFilter</t></is></c><c r="B2" t="inlineStr"><is><t>tablePart</t></is></c></row></sheetData></worksheet>`)
	defer delete(zb_lit)
	rec_lit := sheet.records_open(zb_lit, .Elements, .Xlsx)
	defer tape.destroy(&rec_lit)
	sn_lit := sheet.records_scan(&rec_lit, nil, ssrc[:], sdocs[:])
	testing.expect(t, rec_lit.err == nil && sn_lit == 1 && .Tables not_in sdocs[0].flags && .Auto_Filter not_in sdocs[0].flags, "literal text must not false-positive")

	zb_cmt := make_minimal_xlsx(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:A2"/><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row><row r="2"><c r="A2"><v>1</v></c></row></sheetData><autoFilter ref="A1:A2"/><!-- </sheetData> --></worksheet>`)
	defer delete(zb_cmt)
	rec_cmt := sheet.records_open(zb_cmt, .Elements, .Xlsx)
	defer tape.destroy(&rec_cmt)
	sn_cmt := sheet.records_scan(&rec_cmt, nil, ssrc[:], sdocs[:])
	testing.expect(t, rec_cmt.err == nil && sn_cmt == 1 && .Auto_Filter in sdocs[0].flags, "trailing comment containing </sheetData> must still detect autoFilter")

	ws_vis := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:A2"/><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>x</t></is></c></row><row r="2"><c r="A2"><v>1</v></c></row></sheetData></worksheet>`
	zb_hid := make_xlsx_book({{name = "Hid", xml = ws_rich, state = "hidden"}, {name = "Vis", xml = ws_vis}})
	defer delete(zb_hid)
	hdoc, herr := sheet.build(zb_hid, .Xlsx, {format = sheet.Sheet_Options{all_sheets = true, flags = {.Skip_Hidden_Sheets}}})
	testing.expectf(t, herr == nil, "hidden skip build failed: %v", herr)
	defer tape.destroy(&hdoc)
	testing.expect(t, .Tables not_in hdoc.flags && .Auto_Filter not_in hdoc.flags, "skipped hidden sheet must not leak flags")

	rec_hid := sheet.records_open(zb_hid, .Elements, .Xlsx, {format = sheet.Sheet_Options{flags = {.Skip_Hidden_Sheets}}})
	defer tape.destroy(&rec_hid)
	sn_hid := sheet.records_scan(&rec_hid, nil, ssrc[:], sdocs[:])
	testing.expect(t, rec_hid.err == nil && sn_hid == 1 && .Tables not_in sdocs[0].flags && .Auto_Filter not_in sdocs[0].flags, "streamed skip-hidden must not leak flags")

	// 2. ODS `<table:named-expressions>` and `<table:database-ranges>` with filter buttons.
	ozb := make_ods_book(
		`<table:table table:name="Vis"><table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="float" office:value="1"/></table:table-row></table:table>` +
		`<table:table table:name="Hid" table:style-name="ta_hid"><table:table-row><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="float" office:value="2"/></table:table-row></table:table>` +
		`<table:named-expressions><table:named-range table:name="MyRange" table:cell-range-address="$Vis.$A$1:$A$2"/></table:named-expressions>` +
		`<table:database-ranges><table:database-range table:name="db_off" table:display-filter-buttons="false" table:target-range-address="Vis.A1:Vis.A2"/><table:database-range table:name="db_hid" table:display-filter-buttons="true" table:target-range-address="Hid.A1:Hid.A2"/></table:database-ranges>`,
		auto_styles = `<style:style style:name="ta_hid" style:family="table"><style:table-properties table:display="false"/></style:style>`,
	)
	defer delete(ozb)
	odoc_vis, oerr_vis := sheet.build(ozb, .Ods, {format = sheet.Sheet_Options{all_sheets = true, flags = {.Skip_Hidden_Sheets}}})
	testing.expectf(t, oerr_vis == nil, "ods vis build failed: %v", oerr_vis)
	defer tape.destroy(&odoc_vis)
	testing.expect(t, .Defined_Names in odoc_vis.flags && .Auto_Filter not_in odoc_vis.flags, "ods skip-hidden must ignore disabled/hidden db ranges")

	ozb_af := make_ods_book(
		`<table:table table:name="Vis"><table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="float" office:value="1"/></table:table-row></table:table>` +
		`<table:named-expressions><table:named-expression table:name="Tax" table:expression="0.2"/></table:named-expressions>` +
		`<table:database-ranges><table:database-range table:name="db_vis" table:display-filter-buttons="true" table:target-range-address="Vis.A1:Vis.A2"/></table:database-ranges>`,
	)
	defer delete(ozb_af)
	odoc_af, oerr_af := sheet.build(ozb_af, .Ods)
	testing.expectf(t, oerr_af == nil, "ods af build failed: %v", oerr_af)
	defer tape.destroy(&odoc_af)
	testing.expect(t, .Defined_Names in odoc_af.flags && .Auto_Filter in odoc_af.flags, "ods named-expression + filter-button range must flag")
	obin, odropped, owerr := sheet.write(&odoc_af, .Xlsx)
	defer delete(obin)
	testing.expectf(t, owerr == nil, "ods -> xlsx write failed: %v", owerr)
	testing.expect_value(t, odropped, tape.Facts{.Defined_Name, .Auto_Filter})
}

@(test)
sheet_write_wide_number_overflow_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	mem.tracking_allocator_init(&ta, context.allocator)
	defer {
		testing.expect_value(t, len(ta.allocation_map), 0)
		testing.expect_value(t, len(ta.bad_free_array), 0)
		mem.tracking_allocator_destroy(&ta)
	}
	a := mem.tracking_allocator(&ta)

	overflow_src := `[{"v":312E922222222222222222222222222222222222222222222229}]`
	odoc, oerr := json.build(transmute([]u8)overflow_src, allocator = a)
	testing.expect_value(t, oerr, nil)
	defer tape.destroy(&odoc)
	for sp in ([2]sheet.Spec{.Ods, .Xlsx}) {
		bin, _, werr := sheet.write(&odoc, sp, allocator = a)
		defer delete(bin, a)
		ref, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref && ref.why == .No_Spelling, "%v overflowing .Wide must refuse with .No_Spelling, got %v", sp, werr)
	}

	finite_src := `[{"v":123456789012345678901234567890}]`
	fdoc, ferr := json.build(transmute([]u8)finite_src, allocator = a)
	testing.expect_value(t, ferr, nil)
	defer tape.destroy(&fdoc)
	for sp in ([2]sheet.Spec{.Ods, .Xlsx}) {
		bin, _, werr := sheet.write(&fdoc, sp, allocator = a)
		defer delete(bin, a)
		testing.expectf(t, werr == nil, "%v finite .Wide write failed: %v", sp, werr)
		testing.expectf(t, sheet.validate(bin, sp, allocator = a) == nil, "%v finite .Wide validate failed", sp)
	}
}

@(test)
sheet_edit_bad_reorder_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	zb := write_json_sheet(t, `[{"a":1,"b":2},{"a":3,"b":4}]`, .Xlsx)
	defer delete(zb)
	doc, berr := sheet.build(zb, .Xlsx)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)
	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), nil)
	defer edit.destroy(&ov)
	rh, herr := edit.handle_for_base(&ov, tape.ROOT)
	testing.expect_value(t, herr, nil)
	testing.expect_value(t, edit.reorder(&ov, rh, {0, 0}), nil)
	cm_res, cerr := sheet.commit(&ov, .Xlsx)
	defer edit.destroy_commit_result(&cm_res)
	ref, is_ref := cerr.(edit.Refusal)
	testing.expectf(t, is_ref && ref.kind == .Bad_Order, "expected Refused{.Bad_Order}, got %v", cerr)
}
