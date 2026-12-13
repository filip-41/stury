package sheet_tests

import "base:intrinsics"
import "core:hash"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:formats/sheet"
import "stury:testkit"

@(private = "file")
Inspect_Zip_Entry :: struct {
	name: string,
	data: string,
}

@(private = "file")
ins_put16 :: proc(buf: ^[dynamic]u8, v: u16) {
	b: [2]u8
	intrinsics.unaligned_store((^u16le)(&b[0]), u16le(v))
	append(buf, ..b[:])
}

@(private = "file")
ins_put32 :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	intrinsics.unaligned_store((^u32le)(&b[0]), u32le(v))
	append(buf, ..b[:])
}

@(private = "file")
make_store_zip :: proc(entries: []Inspect_Zip_Entry) -> []u8 {
	out := make([dynamic]u8)
	Rec :: struct {
		name:    string,
		crc:     u32,
		sz:      u32,
		loc_off: u32,
	}
	recs := make([dynamic]Rec)
	defer delete(recs)

	for e in entries {
		raw := transmute([]u8)e.data
		crc := hash.crc32(raw)
		sz := u32(len(raw))
		off := u32(len(out))
		ins_put32(&out, 0x04034b50)
		ins_put16(&out, 20)
		ins_put16(&out, 0)
		ins_put16(&out, 0) // STORE
		ins_put16(&out, 0)
		ins_put16(&out, 0)
		ins_put32(&out, crc)
		ins_put32(&out, sz)
		ins_put32(&out, sz)
		ins_put16(&out, u16(len(e.name)))
		ins_put16(&out, 0)
		append(&out, ..transmute([]u8)e.name)
		append(&out, ..raw)
		append(&recs, Rec{name = e.name, crc = crc, sz = sz, loc_off = off})
	}

	cd_off := u32(len(out))
	for r in recs {
		ins_put32(&out, 0x02014b50)
		ins_put16(&out, 20)
		ins_put16(&out, 20)
		ins_put16(&out, 0)
		ins_put16(&out, 0)
		ins_put16(&out, 0)
		ins_put16(&out, 0)
		ins_put32(&out, r.crc)
		ins_put32(&out, r.sz)
		ins_put32(&out, r.sz)
		ins_put16(&out, u16(len(r.name)))
		ins_put16(&out, 0)
		ins_put16(&out, 0)
		ins_put16(&out, 0)
		ins_put16(&out, 0)
		ins_put32(&out, 0)
		ins_put32(&out, r.loc_off)
		append(&out, ..transmute([]u8)r.name)
	}
	cd_sz := u32(len(out)) - cd_off
	ins_put32(&out, 0x06054b50)
	ins_put16(&out, 0)
	ins_put16(&out, 0)
	ins_put16(&out, u16(len(recs)))
	ins_put16(&out, u16(len(recs)))
	ins_put32(&out, cd_sz)
	ins_put32(&out, cd_off)
	ins_put16(&out, 0)
	return out[:]
}

@(test)
sheet_inspect_written_xlsx_and_ods :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `{
		"Users": [
			{"id": 1, "name": "Alice", "active": true},
			{"id": 2, "name": "Bob",   "active": false},
			{"id": 3, "name": "Carol", "active": true}
		],
		"Metrics": [
			{"k": "latency_ms", "v": 12.5}
		]
	}`
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for spec in ([?]sheet.Spec{.Xlsx, .Ods}) {
		wb_bytes, _, werr := sheet.write(&jdoc, spec)
		testing.expectf(t, werr == nil, "spec=%v werr=%v", spec, werr)
		defer delete(wb_bytes)

		info, ierr := sheet.inspect(wb_bytes, spec)
		testing.expectf(t, ierr == nil, "spec=%v ierr=%v", spec, ierr)
		defer sheet.workbook_info_destroy(&info)

		testing.expect_value(t, info.spec, spec)
		testing.expect_value(t, info.date_1904, false)
		testing.expect_value(t, len(info.sheets), 2)

		s0 := info.sheets[0]
		testing.expect_value(t, s0.name, "Users")
		testing.expect_value(t, s0.index, 0)
		testing.expect_value(t, s0.state, sheet.Sheet_State.Visible)
		testing.expect_value(t, s0.hidden, false)
		testing.expect_value(t, s0.row_count, 4) // 1 header + 3 data rows
		testing.expect_value(t, s0.col_count, 3)
		testing.expect_value(t, len(s0.headers), 3)
		testing.expect_value(t, s0.headers[0], "id")
		testing.expect_value(t, s0.headers[1], "name")
		testing.expect_value(t, s0.headers[2], "active")
		testing.expect_value(t, s0.has_formulas, false)
		testing.expect_value(t, s0.missing_cached_formulas, 0)

		s1 := info.sheets[1]
		testing.expect_value(t, s1.name, "Metrics")
		testing.expect_value(t, s1.index, 1)
		testing.expect_value(t, s1.row_count, 2)
		testing.expect_value(t, s1.col_count, 2)
		testing.expect_value(t, len(s1.headers), 2)
		testing.expect_value(t, s1.headers[0], "k")
		testing.expect_value(t, s1.headers[1], "v")
	}
}

@(test)
sheet_inspect_xlsx_date1904_hidden_and_formulas :: proc(t: ^testing.T) {
	testkit.deadline(t)
	xlsx := make_store_zip({
		{
			name = "[Content_Types].xml",
			data = `<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>`,
		},
		{
			name = "xl/workbook.xml",
			data = `<?xml version="1.0" encoding="UTF-8"?>` +
				`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
				`<workbookPr date1904="1"/>` +
				`<sheets>` +
				`<sheet name="Sales" sheetId="1" r:id="rId1"/>` +
				`<sheet name="Calc" sheetId="2" state="hidden" r:id="rId2"/>` +
				`<sheet name="Secret" sheetId="3" state="veryHidden" r:id="rId3"/>` +
				`</sheets></workbook>`,
		},
		{
			name = "xl/_rels/workbook.xml.rels",
			data = `<?xml version="1.0" encoding="UTF-8"?>` +
				`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
				`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
				`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>` +
				`<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet3.xml"/>` +
				`<Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>` +
				`</Relationships>`,
		},
		{
			name = "xl/sharedStrings.xml",
			data = `<?xml version="1.0" encoding="UTF-8"?>` +
				`<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
				`<si><t>Item</t></si><si><t>Qty</t></si><si><t>Total</t></si><si><t>Widget</t></si>` +
				`</sst>`,
		},
		{
			name = "xl/worksheets/sheet1.xml",
			data = `<?xml version="1.0" encoding="UTF-8"?>` +
				`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
				`<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="C1" t="s"><v>2</v></c></row>` +
				`<row r="2"><c r="A2" t="s"><v>3</v></c><c r="B2"><v>5</v></c><c r="C2"><f>B2*10</f><v>50</v></c></row>` +
				`<row r="3"><c r="A3" t="inlineStr"><is><t>Gadget</t></is></c><c r="B3"><v>2</v></c><c r="C3"><f>B3*10</f></c></row>` +
				`<row r="4"><c r="C4"><f>SUM(C2:C3)</f></c></row>` +
				`<row r="5"/>` +
				`</sheetData></worksheet>`,
		},
		{
			name = "xl/worksheets/sheet2.xml",
			data = `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData/></worksheet>`,
		},
		{
			name = "xl/worksheets/sheet3.xml",
			data = `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Key</t></is></c></row></sheetData></worksheet>`,
		},
	})
	defer delete(xlsx)

	info, ierr := sheet.inspect(xlsx, .Xlsx)
	testing.expect_value(t, ierr, nil)
	defer sheet.workbook_info_destroy(&info)

	testing.expect_value(t, info.date_1904, true)
	testing.expect_value(t, len(info.sheets), 3)

	s0 := info.sheets[0]
	testing.expect_value(t, s0.name, "Sales")
	testing.expect_value(t, s0.state, sheet.Sheet_State.Visible)
	testing.expect_value(t, s0.hidden, false)
	testing.expect_value(t, s0.row_count, 4)
	testing.expect_value(t, s0.col_count, 3)
	testing.expect_value(t, len(s0.headers), 3)
	testing.expect_value(t, s0.headers[0], "Item")
	testing.expect_value(t, s0.headers[1], "Qty")
	testing.expect_value(t, s0.headers[2], "Total")
	testing.expect_value(t, s0.has_formulas, true)
	testing.expect_value(t, s0.missing_cached_formulas, 2)

	s1 := info.sheets[1]
	testing.expect_value(t, s1.name, "Calc")
	testing.expect_value(t, s1.state, sheet.Sheet_State.Hidden)
	testing.expect_value(t, s1.hidden, true)
	testing.expect_value(t, s1.row_count, 0)
	testing.expect_value(t, s1.col_count, 0)

	s2 := info.sheets[2]
	testing.expect_value(t, s2.name, "Secret")
	testing.expect_value(t, s2.state, sheet.Sheet_State.Very_Hidden)
	testing.expect_value(t, s2.hidden, true)
	testing.expect_value(t, s2.row_count, 1)
	testing.expect_value(t, s2.col_count, 1)
	testing.expect_value(t, s2.headers[0], "Key")
}

@(test)
sheet_inspect_ods_date1904_hidden_and_formulas :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ods := make_store_zip({
		{
			name = "mimetype",
			data = "application/vnd.oasis.opendocument.spreadsheet",
		},
		{
			name = "content.xml",
			data = `<?xml version="1.0" encoding="UTF-8"?>` +
				`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
				`<office:automatic-styles>` +
				`<style:style style:name="ta_vis" style:family="table"><style:table-properties table:display="true"/></style:style>` +
				`<style:style style:name="ta_hid" style:family="table"><style:table-properties table:display="false"/></style:style>` +
				`</office:automatic-styles>` +
				`<office:body><office:spreadsheet>` +
				`<table:calculation-settings><table:null-date table:date-value="1904-01-01"/></table:calculation-settings>` +
				`<table:table table:name="Report" table:style-name="ta_vis">` +
				`<table:table-row><table:table-cell office:value-type="string"><text:p>Name</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>Val</text:p></table:table-cell></table:table-row>` +
				`<table:table-row><table:table-cell office:value-type="string"><text:p>A</text:p></table:table-cell><table:table-cell table:formula="of:=21*2" office:value-type="float" office:value="42"><text:p>42</text:p></table:table-cell></table:table-row>` +
				`<table:table-row><table:table-cell office:value-type="string"><text:p>B</text:p></table:table-cell><table:table-cell table:formula="of:=SUM([.B2:.B2])"/></table:table-row>` +
				`</table:table>` +
				`<table:table table:name="Staging" table:style-name="ta_hid">` +
				`<table:table-row><table:table-cell office:value-type="string"><text:p>Draft</text:p></table:table-cell></table:table-row>` +
				`</table:table>` +
				`</office:spreadsheet></office:body></office:document-content>`,
		},
	})
	defer delete(ods)

	info, ierr := sheet.inspect(ods, .Ods)
	testing.expect_value(t, ierr, nil)
	defer sheet.workbook_info_destroy(&info)

	testing.expect_value(t, info.spec, sheet.Spec.Ods)
	testing.expect_value(t, info.date_1904, true)
	testing.expect_value(t, len(info.sheets), 2)

	s0 := info.sheets[0]
	testing.expect_value(t, s0.name, "Report")
	testing.expect_value(t, s0.state, sheet.Sheet_State.Visible)
	testing.expect_value(t, s0.hidden, false)
	testing.expect_value(t, s0.row_count, 3)
	testing.expect_value(t, s0.col_count, 2)
	testing.expect_value(t, len(s0.headers), 2)
	testing.expect_value(t, s0.headers[0], "Name")
	testing.expect_value(t, s0.headers[1], "Val")
	testing.expect_value(t, s0.has_formulas, true)
	testing.expect_value(t, s0.missing_cached_formulas, 1)

	s1 := info.sheets[1]
	testing.expect_value(t, s1.name, "Staging")
	testing.expect_value(t, s1.state, sheet.Sheet_State.Hidden)
	testing.expect_value(t, s1.hidden, true)
	testing.expect_value(t, s1.row_count, 1)
	testing.expect_value(t, s1.col_count, 1)
	testing.expect_value(t, s1.headers[0], "Draft")
	testing.expect_value(t, s1.has_formulas, false)

	// Invalid input returns clean fault.
	_, bad_err := sheet.inspect(transmute([]u8)string("not a zip"), .Xlsx)
	testing.expect(t, bad_err != nil)
	_, bad_spec := sheet.inspect(ods, sheet.Spec(99))
	_, is_bo := bad_spec.(tape.Bad_Option)
	testing.expect(t, is_bo)
}

@(test)
sheet_inspect_security_and_edge_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. XLSX `ZZZ1` (`col >= MAX_SHEET_COLS`) returns `.Bad_Cell`, and cell past `XFD1` (`col == MAX_SHEET_COLS`) returns `Exceeded{.Memory}`.
	xlsx_zzz := make_store_zip({
		{name = "[Content_Types].xml", data = `<?xml version="1.0"?><Types/>`},
		{name = "xl/workbook.xml", data = `<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>`},
		{name = "xl/_rels/workbook.xml.rels", data = `<?xml version="1.0"?><Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>`},
		{name = "xl/worksheets/sheet1.xml", data = `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="ZZZ1"><v>1</v></c></row></sheetData></worksheet>`},
	})
	defer delete(xlsx_zzz)
	_, zzz_err := sheet.inspect(xlsx_zzz, .Xlsx)
	zzz_f, is_zzz_f := zzz_err.(tape.Fault)
	testing.expectf(t, is_zzz_f && zzz_f.rules != nil && int(zzz_f.detail) < len(zzz_f.rules.details) && zzz_f.rules.details[zzz_f.detail].code == "bad_cell", "got %v", zzz_err)

	xlsx_xfd := make_store_zip({
		{name = "[Content_Types].xml", data = `<?xml version="1.0"?><Types/>`},
		{name = "xl/workbook.xml", data = `<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>`},
		{name = "xl/_rels/workbook.xml.rels", data = `<?xml version="1.0"?><Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>`},
		{name = "xl/worksheets/sheet1.xml", data = `<?xml version="1.0"?><worksheet><sheetData><row r="1"><c r="XFD1"><v>1</v></c><c><v>2</v></c></row></sheetData></worksheet>`},
	})
	defer delete(xlsx_xfd)
	_, xfd_err := sheet.inspect(xlsx_xfd, .Xlsx)
	xfd_ex, is_xfd_ex := xfd_err.(tape.Exceeded)
	testing.expectf(t, is_xfd_ex && xfd_ex.kind == .Memory, "got %v", xfd_err)

	// 2. XLSX 128x shared-string header amplification bomb blocked by `opts.budget.memory`.
	big_hdr := strings.repeat("H", 2048)
	defer delete(big_hdr)
	sst_sb: strings.Builder
	strings.builder_init(&sst_sb)
	defer strings.builder_destroy(&sst_sb)
	strings.write_string(&sst_sb, `<?xml version="1.0"?><sst><si><t>`)
	strings.write_string(&sst_sb, big_hdr)
	strings.write_string(&sst_sb, `</t></si></sst>`)

	ws_sb: strings.Builder
	strings.builder_init(&ws_sb)
	defer strings.builder_destroy(&ws_sb)
	strings.write_string(&ws_sb, `<?xml version="1.0"?><worksheet><sheetData><row r="1">`)
	for _ in 0 ..< 64 {
		strings.write_string(&ws_sb, `<c t="s"><v>0</v></c>`)
	}
	strings.write_string(&ws_sb, `</row></sheetData></worksheet>`)

	xlsx_bomb := make_store_zip({
		{name = "[Content_Types].xml", data = `<?xml version="1.0"?><Types/>`},
		{name = "xl/workbook.xml", data = `<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>`},
		{name = "xl/_rels/workbook.xml.rels", data = `<?xml version="1.0"?><Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/></Relationships>`},
		{name = "xl/sharedStrings.xml", data = strings.to_string(sst_sb)},
		{name = "xl/worksheets/sheet1.xml", data = strings.to_string(ws_sb)},
	})
	defer delete(xlsx_bomb)
	_, xb_err := sheet.inspect(xlsx_bomb, .Xlsx, {budget = {memory = 32 * 1024}})
	xb_ex, is_xb_ex := xb_err.(tape.Exceeded)
	testing.expectf(t, is_xb_ex && xb_ex.kind == .Memory, "got %v", xb_err)

	// 3. ODS 128x repeated-column header bomb blocked by `opts.budget.memory`.
	ods_bomb_sb: strings.Builder
	strings.builder_init(&ods_bomb_sb)
	defer strings.builder_destroy(&ods_bomb_sb)
	strings.write_string(&ods_bomb_sb, `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:body><office:spreadsheet><table:table table:name="S"><table:table-row><table:table-cell office:value-type="string" table:number-columns-repeated="64"><text:p>`)
	strings.write_string(&ods_bomb_sb, big_hdr)
	strings.write_string(&ods_bomb_sb, `</text:p></table:table-cell></table:table-row></table:table></office:spreadsheet></office:body></office:document-content>`)
	ods_bomb := make_store_zip({
		{name = "mimetype", data = "application/vnd.oasis.opendocument.spreadsheet"},
		{name = "content.xml", data = strings.to_string(ods_bomb_sb)},
	})
	defer delete(ods_bomb)
	_, ob_err := sheet.inspect(ods_bomb, .Ods, {budget = {memory = 32 * 1024}})
	ob_ex, is_ob_ex := ob_err.(tape.Exceeded)
	testing.expectf(t, is_ob_ex && ob_ex.kind == .Memory, "got %v", ob_err)

	// 4. ODS huge formula repetition (`16384 * 1048576` = 2^34) does not overflow, and nested `<table:table>` is ignored.
	ods_formula := make_store_zip({
		{name = "mimetype", data = "application/vnd.oasis.opendocument.spreadsheet"},
		{
			name = "content.xml",
			data = `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:body><office:spreadsheet>` +
				`<table:table table:name="BigF"><table:table-row table:number-rows-repeated="1048576"><table:table-cell table:formula="=1" table:number-columns-repeated="16384"/></table:table-row></table:table>` +
				`<table:table table:name="Nested"><table:table-row><table:table-cell office:value-type="string"><text:p>A</text:p><table:table><table:table-row><table:table-cell><text:p>X</text:p></table:table-cell><table:table-cell><text:p>Y</text:p></table:table-cell></table:table-row></table:table></table:table-cell></table:table-row></table:table>` +
				`</office:spreadsheet></office:body></office:document-content>`,
		},
	})
	defer delete(ods_formula)
	finfo, fierr := sheet.inspect(ods_formula, .Ods)
	testing.expect_value(t, fierr, nil)
	defer sheet.workbook_info_destroy(&finfo)
	testing.expect_value(t, len(finfo.sheets), 2)
	testing.expect_value(t, finfo.sheets[0].row_count, 1_048_576)
	testing.expect_value(t, finfo.sheets[0].col_count, 16_384)
	when size_of(int) == 8 {
		testing.expect_value(t, finfo.sheets[0].missing_cached_formulas, 16_384 * 1_048_576)
	} else {
		testing.expect_value(t, finfo.sheets[0].missing_cached_formulas, max(int))
	}
	testing.expect_value(t, finfo.sheets[1].row_count, 1)
	testing.expect_value(t, finfo.sheets[1].col_count, 1)
	testing.expect_value(t, finfo.sheets[1].headers[0], "A")

	// 5. ODS total row_count > MAX_SHEET_ROWS returns `Exceeded{.Nodes}`.
	ods_rows := make_store_zip({
		{name = "mimetype", data = "application/vnd.oasis.opendocument.spreadsheet"},
		{
			name = "content.xml",
			data = `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:body><office:spreadsheet><table:table table:name="TooMany">` +
				`<table:table-row table:number-rows-repeated="1048576"><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
				`<table:table-row><table:table-cell office:value-type="float" office:value="2"/></table:table-row>` +
				`</table:table></office:spreadsheet></office:body></office:document-content>`,
		},
	})
	defer delete(ods_rows)
	_, or_err := sheet.inspect(ods_rows, .Ods)
	or_ex, is_or_ex := or_err.(tape.Exceeded)
	testing.expectf(t, is_or_ex && or_ex.kind == .Nodes, "got %v", or_err)

	// 6. ODS non-empty cell at col >= MAX_SHEET_COLS returns `Exceeded{.Memory}`, while trailing empty cells past MAX_SHEET_COLS succeed.
	ods_wide_nonempty := make_store_zip({
		{name = "mimetype", data = "application/vnd.oasis.opendocument.spreadsheet"},
		{
			name = "content.xml",
			data = `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:body><office:spreadsheet><table:table table:name="Wide">` +
				`<table:table-row><table:table-cell table:number-columns-repeated="16384"/><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
				`</table:table></office:spreadsheet></office:body></office:document-content>`,
		},
	})
	defer delete(ods_wide_nonempty)
	_, ow_err := sheet.inspect(ods_wide_nonempty, .Ods)
	ow_ex, is_ow_ex := ow_err.(tape.Exceeded)
	testing.expectf(t, is_ow_ex && ow_ex.kind == .Memory, "got %v", ow_err)

	ods_wide_empty := make_store_zip({
		{name = "mimetype", data = "application/vnd.oasis.opendocument.spreadsheet"},
		{
			name = "content.xml",
			data = `<?xml version="1.0"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"><office:body><office:spreadsheet><table:table table:name="WideEmpty">` +
				`<table:table-row><table:table-cell table:number-columns-repeated="20000"/></table:table-row>` +
				`</table:table></office:spreadsheet></office:body></office:document-content>`,
		},
	})
	defer delete(ods_wide_empty)
	we_info, we_err := sheet.inspect(ods_wide_empty, .Ods)
	testing.expect_value(t, we_err, nil)
	defer sheet.workbook_info_destroy(&we_info)
	testing.expect_value(t, we_info.sheets[0].col_count, 0)
}

@(test)
sheet_inspect_sparse_xlsx_row_count :: proc(t: ^testing.T) {
	testkit.deadline(t)

	xlsx := make_store_zip({
		{name = "[Content_Types].xml", data = `<?xml version="1.0"?><Types/>`},
		{
			name = "xl/workbook.xml",
			data = `<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>` +
				`<sheet name="Sparse" sheetId="1" r:id="rId1"/>` +
				`<sheet name="SingleFar" sheetId="2" r:id="rId2"/>` +
				`<sheet name="NoRowAttr" sheetId="3" r:id="rId3"/>` +
				`</sheets></workbook>`,
		},
		{
			name = "xl/_rels/workbook.xml.rels",
			data = `<?xml version="1.0"?><Relationships>` +
				`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
				`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>` +
				`<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet3.xml"/>` +
				`</Relationships>`,
		},
		{
			// Header at row 1, value at row 100, trailing empty row at 250 -> row_count must be 100 (not 2).
			name = "xl/worksheets/sheet1.xml",
			data = `<?xml version="1.0"?><worksheet><sheetData>` +
				`<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row>` +
				`<row r="100"><c r="A100"><v>42</v></c></row>` +
				`<row r="250"/>` +
				`</sheetData></worksheet>`,
		},
		{
			// Single non-empty value at row 100 -> row_count must be 100.
			name = "xl/worksheets/sheet2.xml",
			data = `<?xml version="1.0"?><worksheet><sheetData>` +
				`<row r="100"><c r="B100"><v>7</v></c></row>` +
				`</sheetData></worksheet>`,
		},
		{
			// Sparse `<c r="A50">` without `r` attribute on `<row>` -> row_count must be 50.
			name = "xl/worksheets/sheet3.xml",
			data = `<?xml version="1.0"?><worksheet><sheetData>` +
				`<row><c r="A1" t="inlineStr"><is><t>h</t></is></c></row>` +
				`<row><c r="A50"><v>9</v></c></row>` +
				`</sheetData></worksheet>`,
		},
	})
	defer delete(xlsx)

	info, err := sheet.inspect(xlsx, .Xlsx)
	testing.expect_value(t, err, nil)
	defer sheet.workbook_info_destroy(&info)
	testing.expect_value(t, len(info.sheets), 3)

	testing.expect_value(t, info.sheets[0].row_count, 100)
	testing.expect_value(t, info.sheets[0].col_count, 1)
	testing.expect_value(t, info.sheets[0].headers[0], "k")

	testing.expect_value(t, info.sheets[1].row_count, 100)
	testing.expect_value(t, info.sheets[1].col_count, 2)

	testing.expect_value(t, info.sheets[2].row_count, 50)
	testing.expect_value(t, info.sheets[2].col_count, 1)
}

@(test)
sheet_inspect_hidden_rows_and_cols_counts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	xlsx := make_store_zip({
		{name = "[Content_Types].xml", data = `<?xml version="1.0"?><Types/>`},
		{name = "xl/workbook.xml", data = `<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>`},
		{name = "xl/_rels/workbook.xml.rels", data = `<?xml version="1.0"?><Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>`},
		{
			name = "xl/worksheets/sheet1.xml",
			data = `<?xml version="1.0"?><worksheet><cols><col min="2" max="3" hidden="1"/></cols><sheetData>` +
				`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c><c r="C1" t="inlineStr"><is><t>c</t></is></c></row>` +
				`<row r="2" hidden="1"><c r="A2"><v>1</v></c></row>` +
				`<row r="3"><c r="A3"><v>2</v></c></row>` +
				`<row r="4" hidden="1"/>` +
				`<row r="5" hidden="1"></row>` +
				`<row r="6"><c r="A6"><v>3</v></c></row>` +
				`</sheetData></worksheet>`,
		},
	})
	defer delete(xlsx)
	info, ierr := sheet.inspect(xlsx, .Xlsx)
	testing.expect_value(t, ierr, nil)
	defer sheet.workbook_info_destroy(&info)
	testing.expect_value(t, len(info.sheets), 1)
	// Hidden count includes the cell-less hidden rows 4 (self-closing) and 5 (empty element).
	testing.expect_value(t, info.sheets[0].hidden_row_count, 3)
	testing.expect_value(t, info.sheets[0].hidden_col_count, 2)
	testing.expect_value(t, info.sheets[0].row_count, 6)
	testing.expect_value(t, info.sheets[0].col_count, 3)

	ods := make_store_zip({
		{name = "mimetype", data = "application/vnd.oasis.opendocument.spreadsheet"},
		{
			name = "content.xml",
			data = `<?xml version="1.0" encoding="UTF-8"?>` +
				`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
				`<office:automatic-styles>` +
				`<style:style style:name="ro_hid" style:family="table-row"><style:table-row-properties table:visibility="collapse"/></style:style>` +
				`<style:style style:name="co_hid" style:family="table-column"><style:table-column-properties table:visibility="collapse"/></style:style>` +
				`</office:automatic-styles>` +
				`<office:body><office:spreadsheet>` +
				`<table:table table:name="S">` +
				`<table:table-column/>` +
				`<table:table-column table:style-name="co_hid"/>` +
				`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell></table:table-row>` +
				`<table:table-row table:style-name="ro_hid"><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
				`<table:table-row><table:table-cell office:value-type="float" office:value="2"/></table:table-row>` +
				`<table:table-row table:style-name="ro_hid" table:number-rows-repeated="2"/>` +
				`<table:table-row table:style-name="ro_hid"></table:table-row>` +
				`<table:table-row><table:table-cell office:value-type="float" office:value="3"/></table:table-row>` +
				`</table:table></office:spreadsheet></office:body></office:document-content>`,
		},
	})
	defer delete(ods)
	oinfo, oerr := sheet.inspect(ods, .Ods)
	testing.expect_value(t, oerr, nil)
	defer sheet.workbook_info_destroy(&oinfo)
	testing.expect_value(t, len(oinfo.sheets), 1)
	// Hidden count includes the repeated self-closing blank (x2) and the empty hidden row.
	testing.expect_value(t, oinfo.sheets[0].hidden_row_count, 4)
	testing.expect_value(t, oinfo.sheets[0].hidden_col_count, 1)
	testing.expect_value(t, oinfo.sheets[0].row_count, 7)
}

@(test)
sheet_inspect_ods_direct_visibility_and_u64_wraparound :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// ODF 1.2 §19.754: `table:visibility` directly on `<table:table-column>` and `<table:table-row>`,
	// treating "collapse", "filter", and "hidden" as hidden while keeping style fallback.
	ods := make_store_zip({
		{name = "mimetype", data = "application/vnd.oasis.opendocument.spreadsheet"},
		{
			name = "content.xml",
			data = `<?xml version="1.0" encoding="UTF-8"?>` +
				`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
				`<office:automatic-styles>` +
				`<style:style style:name="co_filt" style:family="table-column"><style:table-column-properties table:visibility="filter"/></style:style>` +
				`<style:style style:name="ro_hid" style:family="table-row"><style:table-row-properties table:visibility="hidden"/></style:style>` +
				`</office:automatic-styles>` +
				`<office:body><office:spreadsheet>` +
				`<table:table table:name="DirectVis">` +
				`<table:table-column/>` +
				`<table:table-column table:visibility="collapse"/>` +
				`<table:table-column table:visibility="filter" table:number-columns-repeated="2"/>` +
				`<table:table-column table:visibility="hidden"/>` +
				`<table:table-column table:style-name="co_filt"/>` +
				`<table:table-column table:visibility="visible" table:style-name="co_filt"/>` +
				`<table:table-row><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell></table:table-row>` +
				`<table:table-row table:visibility="collapse"><table:table-cell office:value-type="float" office:value="1"/></table:table-row>` +
				`<table:table-row table:visibility="filter"><table:table-cell office:value-type="float" office:value="2"/></table:table-row>` +
				`<table:table-row table:visibility="hidden"/>` +
				`<table:table-row table:style-name="ro_hid"><table:table-cell office:value-type="float" office:value="3"/></table:table-row>` +
				`<table:table-row table:visibility="visible" table:style-name="ro_hid"><table:table-cell office:value-type="float" office:value="4"/></table:table-row>` +
				`</table:table>` +
				`<table:table table:name="WrapCol">` +
				`<table:table-column/>` +
				`<table:table-column table:visibility="collapse" table:number-columns-repeated="18446744073709551615"/>` +
				`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row>` +
				`</table:table>` +
				`</office:spreadsheet></office:body></office:document-content>`,
		},
	})
	defer delete(ods)

	info, err := sheet.inspect(ods, .Ods)
	testing.expect_value(t, err, nil)
	defer sheet.workbook_info_destroy(&info)
	testing.expect_value(t, len(info.sheets), 2)

	// DirectVis: hidden cols = 1 (collapse) + 2 (filter x2) + 1 (hidden) + 1 (style filter) = 5; visible override does not count.
	testing.expect_value(t, info.sheets[0].hidden_col_count, 5)
	// DirectVis: hidden rows = 1 (collapse) + 1 (filter) + 1 (hidden self-closing) + 1 (style hidden) = 4.
	testing.expect_value(t, info.sheets[0].hidden_row_count, 4)

	// WrapCol: max(u64) repeat saturates cleanly without unsigned wraparound.
	testing.expect_value(t, info.sheets[1].hidden_col_count, 16_384)
	testing.expect_value(t, info.sheets[1].row_count, 1)
}

@(test)
sheet_inspect_xlsx_col_missing_min_does_not_underflow :: proc(t: ^testing.T) {
	testkit.deadline(t)

	xlsx := make_store_zip({
		{name = "[Content_Types].xml", data = `<?xml version="1.0"?><Types/>`},
		{name = "xl/workbook.xml", data = `<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>`},
		{name = "xl/_rels/workbook.xml.rels", data = `<?xml version="1.0"?><Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>`},
		{
			name = "xl/worksheets/sheet1.xml",
			data = `<?xml version="1.0"?><worksheet><cols>` +
				`<col max="3" hidden="1"/>` +
				`<col min="2" max="2" hidden="1"/>` +
				`</cols><sheetData>` +
				`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c></row>` +
				`</sheetData></worksheet>`,
		},
	})
	defer delete(xlsx)

	info, err := sheet.inspect(xlsx, .Xlsx)
	testing.expect_value(t, err, nil)
	defer sheet.workbook_info_destroy(&info)
	testing.expect_value(t, len(info.sheets), 1)
	testing.expect_value(t, info.sheets[0].hidden_col_count, 1)
}
