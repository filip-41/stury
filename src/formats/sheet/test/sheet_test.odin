package sheet_tests

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:compress/deflate"
import "core:hash"
import "core:mem"
import "core:strings"
import "core:testing"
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
import "stury:testkit"

// Helper to assemble arbitrary raw ZIP archives (STORE or DEFLATE) for crafting synthetic
// XLSX/ODS fixtures and adversarial malformed/ZIP-bomb inputs.
@(private = "file")
Raw_Zip_Entry :: struct {
	name:            string,
	data:            []u8,
	deflate_entry:   bool,
	corrupt_crc:     bool,
	override_uncomp: u32,
	override_method: u16,
	truncate_comp:   int,
	lfh_flags:       u16,
	cd_flags:        u16,
}

@(private = "file")
put16 :: proc(buf: ^[dynamic]u8, v: u16) {
	b: [2]u8
	intrinsics.unaligned_store((^u16le)(&b[0]), u16le(v))
	append(buf, ..b[:])
}

@(private = "file")
put32 :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	intrinsics.unaligned_store((^u32le)(&b[0]), u32le(v))
	append(buf, ..b[:])
}

@(private = "file")
build_raw_zip :: proc(entries: []Raw_Zip_Entry, comment := "", allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, allocator)
	Rec :: struct {
		name:      string,
		method:    u16,
		cd_flags:  u16,
		crc:       u32,
		comp_sz:   u32,
		uncomp_sz: u32,
		loc_off:   u32,
	}
	recs := make([dynamic]Rec, allocator)
	defer delete(recs)
	comp_tmp := make([dynamic]u8, allocator)
	defer delete(comp_tmp)

	for e in entries {
		method := u16(0)
		body := e.data
		if e.deflate_entry {
			clear(&comp_tmp)
			_ = deflate.compress_raw_to_dynamic(&comp_tmp, e.data, allocator = allocator)
			method = 8
			body = comp_tmp[:]
		}
		if e.truncate_comp > 0 && e.truncate_comp < len(body) {
			body = body[:len(body) - e.truncate_comp]
		}
		if e.override_method != 0 {
			method = e.override_method
		}
		crc := hash.crc32(e.data)
		if e.corrupt_crc {
			crc ~= 0x0000_0001
		}
		uncomp := e.override_uncomp if e.override_uncomp != 0 else u32(len(e.data))
		loc_off := u32(len(out))

		put32(&out, 0x04034b50)
		put16(&out, 20)
		put16(&out, e.lfh_flags)
		put16(&out, method)
		put16(&out, 0)
		put16(&out, 0)
		put32(&out, crc)
		put32(&out, u32(len(body)))
		put32(&out, uncomp)
		put16(&out, u16(len(e.name)))
		put16(&out, 0)
		append(&out, ..transmute([]u8)e.name)
		append(&out, ..body)

		append(&recs, Rec{
			name      = e.name,
			method    = method,
			cd_flags  = e.cd_flags,
			crc       = crc,
			comp_sz   = u32(len(body)),
			uncomp_sz = uncomp,
			loc_off   = loc_off,
		})
	}

	cd_start := u32(len(out))
	for r in recs {
		put32(&out, 0x02014b50)
		put16(&out, 20)
		put16(&out, 20)
		put16(&out, r.cd_flags)
		put16(&out, r.method)
		put16(&out, 0)
		put16(&out, 0)
		put32(&out, r.crc)
		put32(&out, r.comp_sz)
		put32(&out, r.uncomp_sz)
		put16(&out, u16(len(r.name)))
		put16(&out, 0)
		put16(&out, 0)
		put16(&out, 0)
		put16(&out, 0)
		put32(&out, 0)
		put32(&out, r.loc_off)
		append(&out, ..transmute([]u8)r.name)
	}
	cd_size := u32(len(out)) - cd_start

	put32(&out, 0x06054b50)
	put16(&out, 0)
	put16(&out, 0)
	put16(&out, u16(len(recs)))
	put16(&out, u16(len(recs)))
	put32(&out, cd_size)
	put32(&out, cd_start)
	put16(&out, u16(len(comment)))
	if len(comment) > 0 {
		append(&out, ..transmute([]u8)comment)
	}

	return out[:]
}

@(private = "file")
make_xlsx_raw :: proc(ws_xml: []u8, ss_xml: []u8 = nil, comment := "", allocator := context.allocator) -> []u8 {
	ct := `<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>`
	wb := `<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>`
	if ss_xml != nil {
		return build_raw_zip({
			{name = "[Content_Types].xml", data = transmute([]u8)ct},
			{name = "xl/workbook.xml", data = transmute([]u8)wb},
			{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels},
			{name = "xl/sharedStrings.xml", data = ss_xml},
			{name = "xl/worksheets/sheet1.xml", data = ws_xml},
		}, comment, allocator)
	}
	return build_raw_zip({
		{name = "[Content_Types].xml", data = transmute([]u8)ct},
		{name = "xl/workbook.xml", data = transmute([]u8)wb},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels},
		{name = "xl/worksheets/sheet1.xml", data = ws_xml},
	}, comment, allocator)
}

@(private = "file")
make_ods_raw :: proc(content_xml: []u8, comment := "", allocator := context.allocator) -> []u8 {
	mt := `application/vnd.oasis.opendocument.spreadsheet`
	return build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = content_xml, deflate_entry = true},
	}, comment, allocator)
}

@(private = "file")
doc_to_json :: proc(t: ^testing.T, doc: ^tape.Document) -> string {
	out, _, err := json.write(doc, .Json, {})
	testing.expectf(t, err == nil, "json.write failed: %v", err)
	return string(out)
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
		doc, berr := sheet.build(bin, sp)
		testing.expectf(t, berr == nil, "build %v failed: %v", sp, berr)
		defer tape.destroy(&doc)

		got := doc_to_json(t, &doc)
		defer delete(got)
		testing.expect_value(t, got, src_json)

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
	ct := `<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>`
	wb := `<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Data" sheetId="1" r:id="rId1"/><sheet name="Second" sheetId="2" r:id="rId2"/></sheets></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Target="/xl/worksheets/sheet2.xml"/></Relationships>`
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

	zip_bytes := build_raw_zip({
		{name = "[Content_Types].xml", data = transmute([]u8)ct, deflate_entry = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, deflate_entry = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, deflate_entry = true},
		{name = "xl/sharedStrings.xml", data = transmute([]u8)ss, deflate_entry = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)s1, deflate_entry = true},
		{name = "xl/worksheets/sheet2.xml", data = transmute([]u8)s2, deflate_entry = true},
	})
	defer delete(zip_bytes)

	// Default sheet 0 ("Data").
	doc, err := sheet.build(zip_bytes, .Xlsx)
	testing.expectf(t, err == nil, "build failed: %v", err)
	defer tape.destroy(&doc)
	got := doc_to_json(t, &doc)
	defer delete(got)
	// Column B was empty in header row so it gets column letter "B" and null value.
	testing.expect_value(t, got, `[{"a":"Hello World & ☃","B":null,"c":true,"d":"#DIV/0!","e":9007199254740993,"f":3.125,"g":"a<b&c"}]`)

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
	mt := `application/vnd.oasis.opendocument.spreadsheet`
	content := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" ` +
		`xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" ` +
		`xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
		`<office:body><office:spreadsheet>` +
		`<table:table table:name="Main">` +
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
		`</table:table>` +
		`</office:spreadsheet></office:body></office:document-content>`

	ods_bytes := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt, deflate_entry = false},
		{name = "content.xml", data = transmute([]u8)content, deflate_entry = true},
	})
	defer delete(ods_bytes)

	doc, err := sheet.build(ods_bytes, .Ods)
	testing.expectf(t, err == nil, "ods build failed: %v", err)
	defer tape.destroy(&doc)

	got := doc_to_json(t, &doc)
	defer delete(got)
	EXPECTED_ROW :: `{"txt":"a  b\nc\td","cur":12.5,"pct":0.75,"flag":true,"dt":"2026-12-06","tm":"09:30:00","empty":null}`
	testing.expect_value(t, got, "[" + EXPECTED_ROW + "," + EXPECTED_ROW + "]")

	// Sheet "Extra" with no_header=true -> [[7,7,7]].
	doc2, err2 := sheet.build(ods_bytes, .Ods, {format = sheet.Sheet_Options{sheet = "Extra", no_header = true}})
	testing.expectf(t, err2 == nil, "ods Extra build failed: %v", err2)
	defer tape.destroy(&doc2)
	got2 := doc_to_json(t, &doc2)
	defer delete(got2)
	testing.expect_value(t, got2, `[[7,7,7]]`)

	// Non-empty huge row repeat DoS MUST be rejected cleanly with Exceeded!
	dos_content := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0">` +
		`<office:body><office:spreadsheet><table:table table:name="Bomb">` +
		`<table:table-row table:number-rows-repeated="999999999"><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
		`</table:table></office:spreadsheet></office:body></office:document-content>`
	dos_ods := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)dos_content, deflate_entry = true},
	})
	defer delete(dos_ods)
	_, dos_err := sheet.build(dos_ods, .Ods)
	_, is_ex := dos_err.(tape.Exceeded)
	testing.expectf(t, is_ex, "ODS row-repeat DoS must return Exceeded, got %v", dos_err)
	testing.expect(t, sheet.validate(dos_ods, .Ods) != nil, "validate must also reject ODS row-repeat DoS")

	// Non-empty huge column repeat DoS MUST be rejected cleanly with Exceeded!
	dos_col_content := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0">` +
		`<office:body><office:spreadsheet><table:table table:name="Bomb">` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1" table:number-columns-repeated="9999999"/></table:table-row>` +
		`</table:table></office:spreadsheet></office:body></office:document-content>`
	dos_col_ods := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)dos_col_content, deflate_entry = true},
	})
	defer delete(dos_col_ods)
	_, dos_col_err := sheet.build(dos_col_ods, .Ods)
	_, is_col_ex := dos_col_err.(tape.Exceeded)
	testing.expectf(t, is_col_ex, "ODS col-repeat DoS must return Exceeded, got %v", dos_col_err)
}

@(test)
multi_sheet_all_sheets_and_no_header_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	multi_json := `{"Users":[{"id":1,"name":"Ada"},{"id":2,"name":"Bob"}],"Metrics":[{"k":"cpu","v":0.42}]}`
	jdoc, jerr := json.build(transmute([]u8)multi_json)
	testing.expect(t, jerr == nil, "json.build failed")
	defer tape.destroy(&jdoc)

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin, _, werr := sheet.write(&jdoc, sp)
		testing.expectf(t, werr == nil, "multi-sheet write %v failed: %v", sp, werr)
		defer delete(bin)

		// Default reads first sheet ("Users").
		d0, e0 := sheet.build(bin, sp)
		testing.expect(t, e0 == nil, "build default sheet")
		defer tape.destroy(&d0)
		g0 := doc_to_json(t, &d0)
		defer delete(g0)
		testing.expect_value(t, g0, `[{"id":1,"name":"Ada"},{"id":2,"name":"Bob"}]`)

		// `--sheet Metrics` reads second sheet by name.
		d1, e1 := sheet.build(bin, sp, {format = sheet.Sheet_Options{sheet = "Metrics"}})
		testing.expect(t, e1 == nil, "build Metrics sheet")
		defer tape.destroy(&d1)
		g1 := doc_to_json(t, &d1)
		defer delete(g1)
		testing.expect_value(t, g1, `[{"k":"cpu","v":0.42}]`)

		// `--sheet 1` reads second sheet by index.
		d1i, e1i := sheet.build(bin, sp, {format = sheet.Sheet_Options{sheet = "1"}})
		testing.expect(t, e1i == nil, "build sheet 1")
		defer tape.destroy(&d1i)
		g1i := doc_to_json(t, &d1i)
		defer delete(g1i)
		testing.expect_value(t, g1i, `[{"k":"cpu","v":0.42}]`)

		// `--all-sheets` round-trips exact multi-sheet JSON!
		dall, eall := sheet.build(bin, sp, {format = sheet.Sheet_Options{all_sheets = true}})
		testing.expectf(t, eall == nil, "build all_sheets %v failed: %v", sp, eall)
		defer tape.destroy(&dall)
		gall := doc_to_json(t, &dall)
		defer delete(gall)
		testing.expect_value(t, gall, multi_json)

		// `--no-header` reads raw rows including header row!
		dnh, enh := sheet.build(bin, sp, {format = sheet.Sheet_Options{no_header = true}})
		testing.expect(t, enh == nil, "build no_header")
		defer tape.destroy(&dnh)
		gnh := doc_to_json(t, &dnh)
		defer delete(gnh)
		testing.expect_value(t, gnh, `[["id","name"],[1,"Ada"],[2,"Bob"]]`)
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
	dem, _ := sheet.demand_of([][]tape.Step{{tape.All{}}})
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
scan_records_find_typed_schema_commit_and_cross_format :: proc(t: ^testing.T) {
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
		dem, derr := sheet.demand_of([][]tape.Step{p_name[:]})
		testing.expect(t, derr == nil, "demand_of failed")
		defer tape.destroy(&dem)

		sdoc, serr := sheet.scan(bin, &dem, sp)
		testing.expectf(t, serr == nil, "scan %v failed: %v", sp, serr)
		defer tape.destroy(&sdoc)
		rd := sheet.Reader{doc = &sdoc}
		n2, pres2, _ := sheet.answer(rd, 0, 2)
		testing.expect(t, pres2 == .Found, "answer 2 found")
		tbuf: [32]u8
		s2, _ := tape.node_text(&sdoc, sdoc.nodes[n2], tbuf[:])
		testing.expect_value(t, s2, "Vienna")

		// Find: root, bool scalar, missing, and Not_Addressable on compressed string.
		a_root, f0 := sheet.find(bin, nil, sp)
		testing.expect(t, f0 == nil && a_root.outcome == .Found && a_root.kind == .Array, "find root")
		p_bool := [2]tape.Step{tape.Index(1), tape.Name("ok")}
		a_bool, fb := sheet.find(bin, p_bool[:], sp)
		testing.expect(t, fb == nil && a_bool.outcome == .Found && a_bool.kind == .False, "find bool")
		p_miss := [2]tape.Step{tape.Index(99), tape.Name("ok")}
		a_miss, fm := sheet.find(bin, p_miss[:], sp)
		testing.expect(t, fm == nil && a_miss.outcome == .Missing, "find missing")
		p_str := [2]tape.Step{tape.Index(0), tape.Name("name")}
		_, fs := sheet.find(bin, p_str[:], sp)
		testing.expect(t, fs != nil, "find compressed string must return Not_Addressable fault")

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

		// Commit refuses with .Unsupported.
		doc, berr := sheet.build(bin, sp)
		testing.expect(t, berr == nil, "build for commit")
		defer tape.destroy(&doc)
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc) == nil, "edit.init")
		defer edit.destroy(&ov)
		_, cerr := sheet.commit(&ov, sp)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Unsupported, "commit %v must refuse .Unsupported, got %v", sp, cerr)
	}

	// Cross-format pipeline: csv -> xlsx -> json -> ods -> parquet -> json.
	csv_src := "city,pop\nPrague,1300000\nOslo,700000\n"
	cdoc, ce := dsv.build(transmute([]u8)csv_src, .Csv, {format = dsv.Dsv_Options{infer = true}})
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
	mt := `application/vnd.oasis.opendocument.spreadsheet`
	dup_hdr := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
		`<office:body><office:spreadsheet><table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1"/><table:table-cell office:value-type="float" office:value="2"/></table:table-row>` +
		`</table:table></office:spreadsheet></office:body></office:document-content>`
	ods_b := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)dup_hdr, deflate_entry = true},
	})
	defer delete(ods_b)

	testing.expect(t, sheet.validate(ods_b, .Ods, {dups = .Refuse}) != nil, "validate must refuse dup header")
	_, berr := sheet.build(ods_b, .Ods, {dups = .Refuse})
	testing.expect(t, berr != nil, "build must refuse dup header")

	// Under .Last (default), succeeds and takes second value.
	doc, ok_err := sheet.build(ods_b, .Ods, {dups = .Last})
	testing.expect(t, ok_err == nil, "build with .Last succeeds")
	defer tape.destroy(&doc)
	got := doc_to_json(t, &doc)
	defer delete(got)
	testing.expect_value(t, got, `[{"k":2}]`)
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

	ods_xml := strings.concatenate({
		`<?xml version="1.0" encoding="UTF-8"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">`,
		`<office:body><office:spreadsheet><table:table table:name="S">`,
		`<table:table-row><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>`,
		`<table:table-row><table:table-cell office:value-type="float" office:value="`, dots, `"/></table:table-row>`,
		`</table:table></office:spreadsheet></office:body></office:document-content>`,
	})
	defer delete(ods_xml)
	ods_b := make_ods_raw(transmute([]u8)ods_xml)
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
	jdoc, je := json.build(transmute([]u8)src)
	testing.expect(t, je == nil)
	defer tape.destroy(&jdoc)

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		raw, _, we := sheet.write(&jdoc, sp)
		testing.expect(t, we == nil)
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
	ods_bad_unselected := `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
		`<office:body><office:spreadsheet>` +
		`<table:table table:name="First"><table:table-row><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row></table:table>` +
		`<table:table table:name="Second"><table:table-row><table:table-cell office:value-type="string"><text:p>&bogus;</text:p></table:table-cell></table:table-row></table:table>` +
		`</office:spreadsheet></office:body></office:document-content>`
	ods_b := make_ods_raw(transmute([]u8)ods_bad_unselected)
	defer delete(ods_b)
	testing.expect(t, sheet.validate(ods_b, .Ods) != nil, "bogus entity in unselected ODS table must fail")

	// Lowercase hex char ref `&#x41;` is valid.
	good_hex := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>&#x41;</t></is></c></row></sheetData></worksheet>`
	gz := make_xlsx_raw(transmute([]u8)good_hex)
	defer delete(gz)
	gdoc, gerr := sheet.build(gz, .Xlsx)
	testing.expectf(t, gerr == nil, "lowercase hex ref failed: %v", gerr)
	defer tape.destroy(&gdoc)
	gj := doc_to_json(t, &gdoc)
	defer delete(gj)
	testing.expect_value(t, gj, `[{"k":"A"}]`)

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
	// 1. Wide integer `100000000000000000000` round-trips cleanly as finite f64.
	wide_src := `[{"x":100000000000000000000}]`
	wdoc, wje := json.build(transmute([]u8)wide_src)
	testing.expect(t, wje == nil)
	defer tape.destroy(&wdoc)
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		raw, _, we := sheet.write(&wdoc, sp)
		testing.expectf(t, we == nil, "%v write wide int: %v", sp, we)
		defer delete(raw)
		doc, be := sheet.build(raw, sp)
		testing.expectf(t, be == nil, "%v read wide int: %v", sp, be)
		defer tape.destroy(&doc)
		num, nok := tape.node_number(&doc, 2)
		testing.expect(t, nok && num.kind == .Float, "wide int reads back as finite Float")
		testing.expect_value(t, transmute(f64)num.bits, 1e20)
	}

	// Overflowing float `1e999` is rejected.
	inf_ws := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>x</t></is></c></row><row r="2"><c r="A2"><v>1e999</v></c></row></sheetData></worksheet>`
	inf_z := make_xlsx_raw(transmute([]u8)inf_ws)
	defer delete(inf_z)
	testing.expect(t, sheet.validate(inf_z, .Xlsx) != nil, "1e999 overflow must be rejected")

	// 2. Non-trailing explicit all-null rows are preserved in both headed and no-header modes.
	null_src := `[{"a":null,"b":null},{"a":1,"b":2}]`
	ndoc, nje := json.build(transmute([]u8)null_src)
	testing.expect(t, nje == nil)
	defer tape.destroy(&ndoc)
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		raw, _, we := sheet.write(&ndoc, sp)
		testing.expect(t, we == nil)
		defer delete(raw)
		doc, be := sheet.build(raw, sp)
		testing.expectf(t, be == nil, "%v read null row: %v", sp, be)
		defer tape.destroy(&doc)
		got := doc_to_json(t, &doc)
		defer delete(got)
		testing.expect_value(t, got, null_src)
	}

	nh_src := `[[],["x"]]`
	nhdoc, nhje := json.build(transmute([]u8)nh_src)
	testing.expect(t, nhje == nil)
	defer tape.destroy(&nhdoc)
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		raw, _, we := sheet.write(&nhdoc, sp)
		testing.expect(t, we == nil)
		defer delete(raw)
		doc, be := sheet.build(raw, sp, {format = sheet.Sheet_Options{no_header = true}})
		testing.expect(t, be == nil)
		defer tape.destroy(&doc)
		got := doc_to_json(t, &doc)
		defer delete(got)
		testing.expect_value(t, got, nh_src)
	}

	// 3. ODS huge non-trailing empty row repeat returns Exceeded in O(1), while trailing LibreOffice repeat trims cleanly.
	ods_huge_mid := `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
		`<office:body><office:spreadsheet><table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row>` +
		`<table:table-row table:number-rows-repeated="999999999"/>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="7"/></table:table-row>` +
		`</table:table></office:spreadsheet></office:body></office:document-content>`
	mid_z := make_ods_raw(transmute([]u8)ods_huge_mid)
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
	doc, cerr := sheet.build(comm_zip, .Xlsx)
	testing.expectf(t, cerr == nil, "ZIP with fake EOCD in comment failed: %v", cerr)
	defer tape.destroy(&doc)
	got := doc_to_json(t, &doc)
	defer delete(got)
	testing.expect_value(t, got, `[{"k":5}]`)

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

	// 2. ODS `<text:s text:c="1000"/>` enforces `budget.expansion`.
	ods_sp := `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
		`<office:body><office:spreadsheet><table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>a<text:s text:c="1000"/>b</text:p></table:table-cell></table:table-row>` +
		`</table:table></office:spreadsheet></office:body></office:document-content>`
	ods_sp_z := make_ods_raw(transmute([]u8)ods_sp)
	defer delete(ods_sp_z)
	e_exp := sheet.validate(ods_sp_z, .Ods, {budget = {expansion = 100}})
	ex_e, ok_e := e_exp.(tape.Exceeded)
	testing.expectf(t, ok_e && ex_e.kind == .Expansion, "ODS text:s expected .Expansion, got %v", e_exp)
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
	ods_calc := `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" xmlns:calcext="urn:org:documentfoundation:names:experimental:calc:xmlns:calcext:1.0">` +
		`<office:body><office:spreadsheet><table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>n</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell calcext:value-type="string" office:value-type="float" office:value="42"><text:p>42</text:p></table:table-cell></table:table-row>` +
		`</table:table></office:spreadsheet></office:body></office:document-content>`
	zb := make_ods_raw(transmute([]u8)ods_calc)
	defer delete(zb)
	doc, err := sheet.build(zb, .Ods)
	testing.expectf(t, err == nil, "calcext ods build failed: %v", err)
	defer tape.destroy(&doc)
	got := doc_to_json(t, &doc)
	defer delete(got)
	testing.expect_value(t, got, `[{"n":42}]`)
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
	ws_src := `[{"s":"  lead"},{"s":"trail  "},{"s":"a   b"},{"s":"a\tb"},{"s":" "},{"s":"trail\t"},{"s":"x\ny"}]`
	jdoc, je := json.build(transmute([]u8)ws_src)
	testing.expect(t, je == nil)
	defer tape.destroy(&jdoc)

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		raw, _, we := sheet.write(&jdoc, sp)
		testing.expectf(t, we == nil, "%v write whitespace: %v", sp, we)
		defer delete(raw)
		doc, be := sheet.build(raw, sp)
		testing.expectf(t, be == nil, "%v read whitespace: %v", sp, be)
		defer tape.destroy(&doc)
		got := doc_to_json(t, &doc)
		defer delete(got)
		testing.expect_value(t, got, ws_src)
	}
}

@(test)
ods_dense_rectangle_oom_bomb_rejected_under_default_options :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Compact ~400-byte ODS bomb: 4,000-column header + 1,000,000 repeated empty rows + 1 cell,
	// plus the reverse ordering (1-col header + 1,000,000 empty rows + 4,000-col trailing row).
	cases := [2]string{
		`<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
			`<office:body><office:spreadsheet><table:table table:name="S">` +
			`<table:table-row><table:table-cell table:number-columns-repeated="4000"/><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:number-rows-repeated="1000000"/>` +
			`<table:table-row><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
			`</table:table></office:spreadsheet></office:body></office:document-content>`,
		`<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
			`<office:body><office:spreadsheet><table:table table:name="S">` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:number-rows-repeated="1000000"/>` +
			`<table:table-row><table:table-cell table:number-columns-repeated="4000"/><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
			`</table:table></office:spreadsheet></office:body></office:document-content>`,
	}
	for xml_s, idx in cases {
		ods_b := make_ods_raw(transmute([]u8)xml_s)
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
ods_long_space_run_chunks_cleanly :: proc(t: ^testing.T) {
	testkit.deadline(t)
	spaces := strings.repeat(" ", 65536 + 5)
	defer delete(spaces)
	src := strings.concatenate({`[{"s":"a`, spaces, `b"}]`})
	defer delete(src)

	jdoc, je := json.build(transmute([]u8)src)
	testing.expect(t, je == nil)
	defer tape.destroy(&jdoc)

	ods_b, _, we := sheet.write(&jdoc, .Ods)
	testing.expectf(t, we == nil, "ods write long space run: %v", we)
	defer delete(ods_b)

	doc, be := sheet.build(ods_b, .Ods)
	testing.expectf(t, be == nil, "ods read long space run: %v", be)
	defer tape.destroy(&doc)

	got := doc_to_json(t, &doc)
	defer delete(got)
	testing.expect_value(t, got, src)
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

		ods_xml := strings.concatenate({
			`<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">`,
			`<office:body><office:spreadsheet><table:table table:name="S">`,
			`<table:table-row><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>`,
			`<table:table-row><table:table-cell office:value-type="float" office:value="`, bad_num, `"/></table:table-row>`,
			`</table:table></office:spreadsheet></office:body></office:document-content>`,
		})
		defer delete(ods_xml)
		ob := make_ods_raw(transmute([]u8)ods_xml)
		defer delete(ob)
		_, of := sheet.validate(ob, .Ods).(tape.Fault)
		testing.expectf(t, of, "ods %q must fault", bad_num)
	}

	// B2: Fake EOCD inside ZIP comment with non-zero disk number must not shadow the real EOCD.
	good_ws := `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row><row r="2"><c r="A2"><v>7</v></c></row></sheetData></worksheet>`
	fake_eocd_disk := "PK\x05\x06\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
	comm_z := make_xlsx_raw(transmute([]u8)good_ws, nil, fake_eocd_disk)
	defer delete(comm_z)
	doc_comm, err_comm := sheet.build(comm_z, .Xlsx)
	testing.expectf(t, err_comm == nil, "fake non-zero-disk EOCD in comment failed: %v", err_comm)
	defer tape.destroy(&doc_comm)
	got_comm := doc_to_json(t, &doc_comm)
	defer delete(got_comm)
	testing.expect_value(t, got_comm, `[{"k":7}]`)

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
	doc_ext, err_ext := sheet.build(custom_ss_z, .Xlsx)
	testing.expectf(t, err_ext == nil, "custom sharedStrings + extLst build failed: %v", err_ext)
	defer tape.destroy(&doc_ext)
	got_ext := doc_to_json(t, &doc_ext)
	defer delete(got_ext)
	testing.expect_value(t, got_ext, `[{"k":"ok"}]`)

	// B10: ODS `<table:covered-table-cell>` with cached `<text:p>` must still read as null/empty.
	ods_cov := `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
		`<office:body><office:spreadsheet><table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1"/><table:covered-table-cell><text:p>hidden</text:p></table:covered-table-cell></table:table-row>` +
		`</table:table></office:spreadsheet></office:body></office:document-content>`
	cov_z := make_ods_raw(transmute([]u8)ods_cov)
	defer delete(cov_z)
	doc_cov, err_cov := sheet.build(cov_z, .Ods)
	testing.expectf(t, err_cov == nil, "ods covered-table-cell build failed: %v", err_cov)
	defer tape.destroy(&doc_cov)
	got_cov := doc_to_json(t, &doc_cov)
	defer delete(got_cov)
	testing.expect_value(t, got_cov, `[{"a":1,"b":null}]`)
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

		_, ferr := sheet.find(bin, nil, sp, {}, {}, nil_alloc)
		_, f_oom := ferr.(runtime.Allocator_Error)
		testing.expectf(t, f_oom, "%v find under nil_allocator must return Allocator_Error", sp)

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
	cdoc, ce := dsv.build(transmute([]u8)bad_csv, .Csv, {format = dsv.Dsv_Options{infer = true}})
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
	mt := `application/vnd.oasis.opendocument.spreadsheet`
	content := `<?xml version="1.0" encoding="UTF-8"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:body><office:spreadsheet><table:table table:name="S"><table:table-row><table:table-cell office:value-type="string"><text:p>msg</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>empty_noted</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="string"><office:annotation><text:p>Secret note</text:p></office:annotation><text:p>Public</text:p></table:table-cell><table:table-cell><office:annotation><text:p>Only a note</text:p></office:annotation></table:table-cell></table:table-row></table:table></office:spreadsheet></office:body></office:document-content>`
	ods_zip := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt},
		{name = "content.xml", data = transmute([]u8)content, deflate_entry = true},
	})
	defer delete(ods_zip)
	doc, err := sheet.build(ods_zip, .Ods)
	testing.expectf(t, err == nil, "ods build failed: %v", err)
	defer tape.destroy(&doc)
	got := doc_to_json(t, &doc)
	defer delete(got)
	testing.expect_value(t, got, `[{"msg":"Public","empty_noted":null}]`)
}

@(test)
xlsx_date_time_styles_formatted_as_iso8601 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ct := `<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"></Types>`
	wb := `<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="S1" sheetId="1" r:id="rId1"/></sheets></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>`
	styles := `<?xml version="1.0" encoding="UTF-8"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><numFmts count="2"><numFmt numFmtId="164" formatCode="yyyy-mm-dd"/><numFmt numFmtId="165" formatCode="yyyy-mm-dd hh:mm:ss"/></numFmts><cellXfs count="5"><xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="164"/><xf numFmtId="165"/><xf numFmtId="20"/></cellXfs></styleSheet>`
	// 46024 = 2026-01-02; 46024.5 = 2026-01-02T12:00:00; 0.25 = 06:00:00
	ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>d_builtin</t></is></c><c r="B1" t="inlineStr"><is><t>d_custom</t></is></c><c r="C1" t="inlineStr"><is><t>dt</t></is></c><c r="D1" t="inlineStr"><is><t>tm</t></is></c><c r="E1" t="inlineStr"><is><t>num</t></is></c></row><row r="2"><c r="A2" s="1"><v>46024</v></c><c r="B2" s="2"><v>46024</v></c><c r="C2" s="3"><v>46024.5</v></c><c r="D2" s="4"><v>0.25</v></c><c r="E2" s="0"><v>46024</v></c></row></sheetData></worksheet>`

	xlsx_zip := build_raw_zip({
		{name = "[Content_Types].xml", data = transmute([]u8)ct, deflate_entry = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, deflate_entry = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, deflate_entry = true},
		{name = "xl/styles.xml", data = transmute([]u8)styles, deflate_entry = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, deflate_entry = true},
	})
	defer delete(xlsx_zip)

	doc, err := sheet.build(xlsx_zip, .Xlsx)
	testing.expectf(t, err == nil, "xlsx build failed: %v", err)
	defer tape.destroy(&doc)
	got := doc_to_json(t, &doc)
	defer delete(got)
	testing.expect_value(t, got, `[{"d_builtin":"2026-01-02","d_custom":"2026-01-02","dt":"2026-01-02T12:00:00","tm":"06:00:00","num":46024}]`)
}

@(test)
slurped_multi_sheet_workbook_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	slurped := `[{"S1":[{"a":1}],"S2":[{"b":2}]}]`
	jdoc, jerr := json.build(transmute([]u8)slurped)
	testing.expect(t, jerr == nil, "json.build failed")
	defer tape.destroy(&jdoc)

	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		bin, _, werr := sheet.write(&jdoc, sp)
		testing.expectf(t, werr == nil, "slurped multi-sheet write %v failed: %v", sp, werr)
		defer delete(bin)

		testing.expectf(t, sheet.validate(bin, sp) == nil, "slurped multi-sheet validate %v failed", sp)
		doc, berr := sheet.build(bin, sp, {format = sheet.Sheet_Options{all_sheets = true}})
		testing.expectf(t, berr == nil, "slurped multi-sheet build %v failed: %v", sp, berr)
		defer tape.destroy(&doc)

		got := doc_to_json(t, &doc)
		defer delete(got)
		testing.expect_value(t, got, `{"S1":[{"a":1}],"S2":[{"b":2}]}`)
	}
}

@(test)
ods_time_duration_normalization_and_fallbacks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	mt := `application/vnd.oasis.opendocument.spreadsheet`
	content := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
		`<office:body><office:spreadsheet><table:table table:name="Times">` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string"><text:p>hm</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>zero</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>frac</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>elapsed</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>neg</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>days</text:p></table:table-cell>` +
		`</table:table-row>` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="time" office:time-value="PT12H30M"><text:p>12:30</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time" office:time-value="PT0S"><text:p>00:00</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time" office:time-value="PT12H30M05.250S"><text:p>12:30:05.25</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time" office:time-value="PT25H30M00S"><text:p>25:30:00</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time" office:time-value="-PT01H"><text:p>-01:00</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="time" office:time-value="P1DT02H00M00S"><text:p>26:00</text:p></table:table-cell>` +
		`</table:table-row>` +
		`</table:table></office:spreadsheet></office:body></office:document-content>`

	ods_zip := build_raw_zip({
		{name = "mimetype", data = transmute([]u8)mt, deflate_entry = false},
		{name = "content.xml", data = transmute([]u8)content, deflate_entry = true},
	})
	defer delete(ods_zip)

	doc, err := sheet.build(ods_zip, .Ods)
	testing.expectf(t, err == nil, "ods build failed: %v", err)
	defer tape.destroy(&doc)

	got := doc_to_json(t, &doc)
	defer delete(got)
	testing.expect_value(t, got, `[{"hm":"12:30:00","zero":"00:00:00","frac":"12:30:05.25","elapsed":"PT25H30M00S","neg":"-PT01H","days":"P1DT02H00M00S"}]`)
}
