package sheet_tests

import "base:intrinsics"
import "core:bytes"
import "core:strings"
import "core:testing"
import "stury:formats/sheet"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(test)
zip64_xlsx_read_and_inspect :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<sheets><sheet name="Data" sheetId="1" r:id="rId1"/></sheets></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`</Relationships>`
	ws := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>item</t></is></c><c r="B1" t="inlineStr"><is><t>qty</t></is></c></row>` +
		`<row r="2"><c r="A2" t="inlineStr"><is><t>apple</t></is></c><c r="B2"><v>42</v></c></row>` +
		`</sheetData></worksheet>`

	entries := [?]Zip_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, deflate_entry = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, deflate_entry = false, data_desc = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, deflate_entry = true, data_desc = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, deflate_entry = true},
	}
	z64 := build_zip(entries[:], force_zip64 = true, comment = "zip64-test")
	defer delete(z64)

	doc, err := sheet.build(z64, .Xlsx)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	row0, p0 := tape.element(r, tape.ROOT, 0)
	testing.expect_value(t, p0, tape.Presence.Found)
	item_n, p1 := tape.member(r, row0, "item")
	testing.expect_value(t, p1, tape.Presence.Found)
	testing.expect_value(t, string(doc.src[doc.nodes[item_n].lo:][:doc.nodes[item_n].n]), "apple")
	qty_n, p2 := tape.member(r, row0, "qty")
	testing.expect_value(t, p2, tape.Presence.Found)
	qv, qok := tape.node_number(&doc, qty_n)
	testing.expect(t, qok)
	testing.expect_value(t, qv.kind, spell.Number_Kind.Int)
	testing.expect_value(t, i64(qv.bits), i64(42))

	info, ierr := sheet.inspect(z64, .Xlsx)
	testing.expect_value(t, ierr, nil)
	defer sheet.workbook_info_destroy(&info)
	testing.expect_value(t, len(info.sheets), 1)
	testing.expect_value(t, info.sheets[0].name, "Data")
	testing.expect_value(t, info.sheets[0].row_count, 2)
}

@(test)
zip64_rejects_missing_locator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Sentinel EOCD with no ZIP64 locator before it must fail cleanly with Bad_Zip.
	bad := [22]u8{}
	intrinsics.unaligned_store((^u32le)(&bad[0]), u32le(0x06054b50))
	intrinsics.unaligned_store((^u16le)(&bad[8]), u16le(0xFFFF))
	intrinsics.unaligned_store((^u16le)(&bad[10]), u16le(0xFFFF))
	intrinsics.unaligned_store((^u32le)(&bad[12]), u32le(0xFFFFFFFF))
	intrinsics.unaligned_store((^u32le)(&bad[16]), u32le(0xFFFFFFFF))
	_, err := sheet.build(bad[:], .Xlsx)
	testing.expect(t, err != nil)
}

@(private = "file")
build_rich_ooxml_fixture :: proc(allocator := context.allocator) -> []u8 {
	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Default Extension="bin" ContentType="application/vnd.ms-office.vbaProject"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.ms-excel.sheet.macroEnabled.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/tables/table1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"/>` +
		`<Override PartName="/xl/comments1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"/>` +
		`<Override PartName="/xl/threadedComments/threadedComment1.xml" ContentType="application/vnd.ms-excel.threadedcomments+xml"/>` +
		`<Override PartName="/xl/calcChain.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.calcChain+xml"/>` +
		`<Override PartName="/xl/pivotCache/pivotCacheDefinition1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.pivotCacheDefinition+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<sheets><sheet name="Sales" sheetId="1" r:id="rId1"/></sheets>` +
		`<definedNames><definedName name="TaxRate">Sales!$B$2:$D$4</definedName><definedName name="LocalRef" localSheetId="0">B2:C3</definedName></definedNames>` +
		`<calcPr calcId="191029" fullCalcOnLoad="0"/>` +
		`</workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/calcChain" Target="calcChain.xml"/>` +
		`<Relationship Id="rId3" Type="http://schemas.microsoft.com/office/2006/relationships/vbaProject" Target="vbaProject.bin"/>` +
		`<Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/pivotCacheDefinition" Target="pivotCache/pivotCacheDefinition1.xml"/>` +
		`</Relationships>`
	ws_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../comments1.xml"/>` +
		`<Relationship Id="rId3" Type="http://schemas.microsoft.com/office/2017/10/relationships/threadedComment" Target="../threadedComments/threadedComment1.xml"/>` +
		`</Relationships>`
	ws := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<dimension ref="A1:E5"/>` +
		`<sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>Banner</t></is></c></row>` +
		`<row r="2"><c r="B2" t="inlineStr"><is><t>item</t></is></c><c r="C2" t="inlineStr"><is><t>qty</t></is></c><c r="D2" t="inlineStr"><is><t>total</t></is></c><c r="E2" t="inlineStr"><is><t>err</t></is></c></row>` +
		`<row r="3"><c r="B3" t="inlineStr"><is><t>apple</t></is></c><c r="C3"><v>5</v></c><c r="D3"><f t="shared" ref="D3:D4" si="0">C3*$C$2+LOG10(C3)</f><v>50</v></c><c r="E3" t="e"><v>#DIV/0!</v></c></row>` +
		`<row r="4"><c r="B4" t="inlineStr"><is><t>pear</t></is></c><c r="C4"><v>7</v></c><c r="D4"><f t="shared" si="0"/><v>70</v></c><c r="E4"><f>SUM(C3:C4)</f><v>12</v></c></row>` +
		`<row r="5"><c r="B5" t="inlineStr"><is><t>Total</t></is></c><c r="C5"><f>SUBTOTAL(109,C3:C4)</f><v>12</v></c><c r="D5"><f>SUBTOTAL(109,D3:D4)</f><v>120</v></c></row>` +
		`</sheetData>` +
		`<autoFilter ref="B2:E4"/>` +
		`<mergeCells count="1"><mergeCell ref="B3:B3"/></mergeCells>` +
		`<dataValidations count="1"><dataValidation type="whole" sqref="C3:C4"><formula1>1</formula1></dataValidation></dataValidations>` +
		`<tableParts count="1"><tablePart r:id="rId1"/></tableParts>` +
		`</worksheet>`
	tbl := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="SalesTable" displayName="SalesTable" ref="B2:D5" headerRowCount="1" totalsRowCount="1">` +
		`<tableColumns count="3"><tableColumn id="1" name="item"/><tableColumn id="2" name="qty"/><tableColumn id="3" name="total"/></tableColumns>` +
		`</table>`
	cmt := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><authors><author>Filip</author></authors>` +
		`<commentList><comment ref="B3" authorId="0"><text><t>Fresh stock</t></text></comment></commentList></comments>`
	tcmt := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<ThreadedComments xmlns="http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments">` +
		`<threadedComment ref="D4" id="{1}"><text>Check formula</text></threadedComment></ThreadedComments>`
	cc := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><calcChain xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><c r="D3" i="1"/></calcChain>`
	pc := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><pivotCacheDefinition xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" recordCount="2"/>`
	vba := []u8{0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0xDE, 0xAD, 0xBE, 0xEF}

	entries := [?]Zip_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, deflate_entry = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, deflate_entry = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, deflate_entry = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, deflate_entry = true},
		{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)ws_rels, deflate_entry = true},
		{name = "xl/tables/table1.xml", data = transmute([]u8)tbl, deflate_entry = true},
		{name = "xl/comments1.xml", data = transmute([]u8)cmt, deflate_entry = true},
		{name = "xl/threadedComments/threadedComment1.xml", data = transmute([]u8)tcmt, deflate_entry = true},
		{name = "xl/calcChain.xml", data = transmute([]u8)cc, deflate_entry = true},
		{name = "xl/pivotCache/pivotCacheDefinition1.xml", data = transmute([]u8)pc, deflate_entry = true},
		{name = "xl/vbaProject.bin", data = vba, deflate_entry = false},
	}
	return build_zip(entries[:], false, "", allocator)
}

@(test)
phase2_rich_inspect_facts_and_selectors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	zb := build_rich_ooxml_fixture()
	defer delete(zb)

	// 1. Rich inspect metadata.
	info, ierr := sheet.inspect(zb, .Xlsx)
	testing.expect_value(t, ierr, nil)
	defer sheet.workbook_info_destroy(&info)

	testing.expect_value(t, info.has_macros, true)
	testing.expect_value(t, info.has_calc_chain, true)
	testing.expect_value(t, info.pivot_cache_count, 1)
	testing.expect_value(t, info.full_calc_on_load, false)
	testing.expect_value(t, len(info.defined_names), 2)
	testing.expect_value(t, info.defined_names[0].name, "TaxRate")
	testing.expect_value(t, info.defined_names[0].local_sheet_id, -1)
	testing.expect_value(t, info.defined_names[1].name, "LocalRef")
	testing.expect_value(t, info.defined_names[1].local_sheet_id, 0)

	testing.expect_value(t, len(info.sheets), 1)
	sh := &info.sheets[0]
	testing.expect_value(t, sh.has_formulas, true)
	testing.expect_value(t, sh.error_cell_count, 1)
	testing.expect_value(t, sh.merge_count, 1)
	testing.expect_value(t, sh.comment_count, 2)
	testing.expect_value(t, sh.data_validation_count, 1)
	testing.expect_value(t, sh.has_auto_filter, true)
	testing.expect_value(t, sh.auto_filter_ref, "B2:E4")
	testing.expect_value(t, len(sh.tables), 1)
	testing.expect_value(t, sh.tables[0].name, "SalesTable")
	testing.expect_value(t, sh.tables[0].ref, "B2:D5")
	testing.expect_value(t, sh.tables[0].totals_row_count, 1)
	testing.expect_value(t, len(sh.tables[0].columns), 3)

	// 2. Table selector (case-insensitive, excludes totalsRowCount=1) + Formula/Comment/Merge facts.
	tdoc, terr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{sheet = "salestable", selector = .Table}})
	testing.expect_value(t, terr, nil)
	defer tape.destroy(&tdoc)

	r := tape.Reader{doc = &tdoc}
	n_rows, np, _ := tape.length(r, tape.ROOT, context.allocator)
	testing.expect_value(t, np, tape.Presence.Found)
	testing.expect_value(t, n_rows, 2) // rows 3 and 4 only; row 5 is totals row

	// Row 0 (physical row 3): B3="apple" (has comment + merge), D3 formula master `=C3*$C$2+LOG10(C3)`.
	row0, _ := tape.element(r, tape.ROOT, 0)
	b3_n, _ := tape.member(r, row0, "item")
	testing.expect_value(t, string(tdoc.src[tdoc.nodes[b3_n].lo:][:tdoc.nodes[b3_n].n]), "apple")
	found_b3_cmt, found_b3_merge := false, false
	for f in tape.facts_of(&tdoc, b3_n) {
		if f.kind == .Comment {
			testing.expect_value(t, string(tape.fact_body(&tdoc, f)), "Fresh stock")
			found_b3_cmt = true
		} else if f.kind == .Merge {
			testing.expect_value(t, string(tape.fact_body(&tdoc, f)), "B3:B3")
			found_b3_merge = true
		}
	}
	testing.expect(t, found_b3_cmt && found_b3_merge, "expected comment and merge facts on B3")

	d3_n, _ := tape.member(r, row0, "total")
	found_d3_f := false
	for f in tape.facts_of(&tdoc, d3_n) {
		if f.kind == .Formula {
			testing.expect_value(t, string(tape.fact_body(&tdoc, f)), "=C3*$C$2+LOG10(C3)")
			found_d3_f = true
		}
	}
	testing.expect(t, found_d3_f, "expected master formula fact on D3")

	// Row 1 (physical row 4): D4 shared-formula slave translated to `=C4*$C$2+LOG10(C4)` + threaded comment.
	row1, _ := tape.element(r, tape.ROOT, 1)
	d4_n, _ := tape.member(r, row1, "total")
	found_d4_f, found_d4_cmt := false, false
	for f in tape.facts_of(&tdoc, d4_n) {
		if f.kind == .Formula {
			testing.expect_value(t, string(tape.fact_body(&tdoc, f)), "=C4*$C$2+LOG10(C4)")
			found_d4_f = true
		} else if f.kind == .Comment {
			testing.expect_value(t, string(tape.fact_body(&tdoc, f)), "Check formula")
			found_d4_cmt = true
		}
	}
	testing.expect(t, found_d4_f && found_d4_cmt, "expected translated slave formula and threaded comment on D4")

	// 3. Range selector (`Sales!B2:E4`) reads error cell `#DIV/0!` as string + regular formula `=SUM(C3:C4)`.
	rdoc, rerr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{sheet = "Sales!B2:E4", selector = .Range}})
	testing.expect_value(t, rerr, nil)
	defer tape.destroy(&rdoc)
	rr := tape.Reader{doc = &rdoc}
	r0, _ := tape.element(rr, tape.ROOT, 0)
	e3_n, _ := tape.member(rr, r0, "err")
	testing.expect_value(t, string(rdoc.src[rdoc.nodes[e3_n].lo:][:rdoc.nodes[e3_n].n]), "#DIV/0!")
	r1, _ := tape.element(rr, tape.ROOT, 1)
	e4_n, _ := tape.member(rr, r1, "err")
	found_e4_f := false
	for f in tape.facts_of(&rdoc, e4_n) {
		if f.kind == .Formula {
			testing.expect_value(t, string(tape.fact_body(&rdoc, f)), "=SUM(C3:C4)")
			found_e4_f = true
		}
	}
	testing.expect(t, found_e4_f, "expected regular formula fact on E4")

	// 4. Defined_Name selector (`TaxRate` -> `Sales!$B$2:$D$4`).
	ddoc, derr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{sheet = "TaxRate", selector = .Defined_Name}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&ddoc)
	dn_rows, _, _ := tape.length(tape.Reader{doc = &ddoc}, tape.ROOT, context.allocator)
	testing.expect_value(t, dn_rows, 2)
}

@(test)
phase3_surgical_edit_zip_invariance_and_invalidation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Default Extension="bin" ContentType="application/vnd.ms-office.vbaProject"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.ms-excel.sheet.macroEnabled.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>` +
		`<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>` +
		`<Override PartName="/xl/calcChain.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.calcChain+xml"/>` +
		`<Override PartName="/xl/pivotCache/pivotCacheDefinition1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.pivotCacheDefinition+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<sheets><sheet name="Sales" sheetId="1" r:id="rId1"/><sheet name="Untouched" sheetId="2" r:id="rId2"/></sheets>` +
		`<calcPr calcId="191029"/>` +
		`</workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>` +
		`<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>` +
		`<Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>` +
		`<Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/calcChain" Target="calcChain.xml"/>` +
		`<Relationship Id="rId6" Type="http://schemas.microsoft.com/office/2006/relationships/vbaProject" Target="vbaProject.bin"/>` +
		`<Relationship Id="rId7" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/pivotCacheDefinition" Target="pivotCache/pivotCacheDefinition1.xml"/>` +
		`</Relationships>`
	styles := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<fonts count="2"><font/><font><b/></font></fonts>` +
		`<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>` +
		`<borders count="1"><border/></borders>` +
		`<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>` +
		`<cellXfs count="3">` +
		`<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>` +
		`<xf numFmtId="14" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>` +
		`<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>` +
		`</cellXfs></styleSheet>`
	// Index 0: rich-text "apple" (MUST NOT be reused when writing plain string "apple"!), Index 1: plain "pear".
	sst := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="3" uniqueCount="2">` +
		`<si><r><rPr><b/></rPr><t>apple</t></r></si>` +
		`<si><t>pear</t></si>` +
		`</sst>`
	UNTOUCHED_ROW :: `<row r="3" customHeight="1" ht="20"><c r="A3" t="s" s="2"><v>1</v></c><c r="B3"><v>7</v></c><c r="C3" s="1"><v>45659</v></c><c r="D3" t="inlineStr"><is><t>keep</t></is></c></row>`
	ws1 := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" mc:Ignorable="x14ac">` +
		`<dimension ref="A1:D3"/>` +
		`<sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>item</t></is></c><c r="B1" t="inlineStr"><is><t>qty</t></is></c><c r="C1" t="inlineStr"><is><t>when</t></is></c><c r="D1" t="inlineStr"><is><t>note</t></is></c></row>` +
		`<row r="2" spans="1:4"><c r="A2" t="s" s="2"><v>1</v></c><c r="B2" s="2"><v>5</v></c><c r="C2" s="1"><v>45658</v></c><c r="D2" t="inlineStr"><is><t>dropme</t></is></c></row>` +
		UNTOUCHED_ROW +
		`</sheetData>` +
		`<conditionalFormatting sqref="B2:B3"><cfRule type="cellIs" operator="greaterThan" priority="1"><formula>0</formula></cfRule></conditionalFormatting>` +
		`<extLst><ext uri="{1234}"/></extLst>` +
		`</worksheet>`
	ws2 := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>untouched</t></is></c></row>` +
		`</sheetData></worksheet>`
	cc := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><calcChain xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><c r="B2" i="1"/></calcChain>`
	pc_def := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><pivotCacheDefinition xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" recordCount="2"/>`
	pc_rec := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><pivotCacheRecords xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="0"/>`
	chart := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><chartSpace><title>Sales</title></chartSpace>`
	vba := []u8{0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 1, 2, 3, 4, 5, 6, 7, 8}
	custom_extra := []u8{0xAA, 0xBB, 0xCC, 0xDD}

	entries := [?]Zip_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, deflate_entry = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, deflate_entry = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, deflate_entry = true},
		{name = "xl/styles.xml", data = transmute([]u8)styles, deflate_entry = true, data_desc = true, mod_time = 0x5234, mod_date = 0x5A21, ext_attrs = 0x81A40000, extra_tag = 0x5455, extra_val = custom_extra, comment = "keep-style"},
		{name = "xl/sharedStrings.xml", data = transmute([]u8)sst, deflate_entry = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws1, deflate_entry = true},
		{name = "xl/worksheets/sheet2.xml", data = transmute([]u8)ws2, deflate_entry = true},
		{name = "xl/calcChain.xml", data = transmute([]u8)cc, deflate_entry = true},
		{name = "xl/pivotCache/pivotCacheDefinition1.xml", data = transmute([]u8)pc_def, deflate_entry = true},
		{name = "xl/pivotCache/pivotCacheRecords1.xml", data = transmute([]u8)pc_rec, deflate_entry = true},
		{name = "xl/charts/chart1.xml", data = transmute([]u8)chart, deflate_entry = true},
		{name = "xl/vbaProject.bin", data = vba, deflate_entry = false},
	}
	orig_zip := build_zip(entries[:], false, "archive-note")
	defer delete(orig_zip)

	// Edit row 0: item -> "apple" (plain string), qty -> 99 (keep s="2"), note -> null (unstyled removed).
	// Also append row 2 with item="cherry", qty=12, when="2026-03-04" (tagged local-date -> inherits s="1" from row above!).
	cres, ok := testkit.run_edit(t, xlsx_ops(), orig_zip, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, rerr := edit.ensure_root(ov)
		testing.expect_value(t, rerr, nil)
		_, e1 := edit.set_path(ov, {tape.Index(0), tape.Name("item")}, {kind = .String, text = "apple"})
		testing.expect_value(t, e1, nil)
		_, e2 := edit.set_path(ov, {tape.Index(0), tape.Name("qty")}, {kind = .Int, i = 99})
		testing.expect_value(t, e2, nil)
		_, e3 := edit.set_path(ov, {tape.Index(0), tape.Name("note")}, {kind = .Null})
		testing.expect_value(t, e3, nil)

		new_row_h, nrerr := edit.insert_element(ov, root_h, -1, {kind = .Object})
		testing.expect_value(t, nrerr, nil)
		_, im1 := edit.insert_member(ov, new_row_h, -1, "item", {kind = .String, text = "cherry"})
		testing.expect_value(t, im1, nil)
		_, im2 := edit.insert_member(ov, new_row_h, -1, "qty", {kind = .Int, i = 12})
		testing.expect_value(t, im2, nil)
		v_when, im3 := edit.insert_member(ov, new_row_h, -1, "when", {kind = .String, text = "2026-03-04"})
		testing.expect_value(t, im3, nil)
		testing.expect_value(t, edit.set_fact(ov, v_when, .Tag, {"date-local"}), nil)
	})
	if !ok { return }
	defer edit.destroy_commit_result(&cres)

	// Verify ZIP raw invariance for every untouched entry!
	orig_map := parse_zip_entries_raw(orig_zip)
	defer delete(orig_map)
	new_map := parse_zip_entries_raw(cres.bytes)
	defer delete(new_map)

	for untouched_name in ([?]string{
		"xl/styles.xml",
		"xl/vbaProject.bin",
		"xl/charts/chart1.xml",
		"xl/pivotCache/pivotCacheRecords1.xml",
		"xl/worksheets/sheet2.xml",
	}) {
		oe, ok1 := orig_map[untouched_name]
		ne, ok2 := new_map[untouched_name]
		testing.expectf(t, ok1 && ok2, "missing untouched entry %s", untouched_name)
		testing.expectf(t, bytes.equal(oe.raw_comp_bytes, ne.raw_comp_bytes), "raw compressed bytes drifted for %s", untouched_name)
		testing.expect_value(t, ne.crc32, oe.crc32)
		testing.expect_value(t, ne.method, oe.method)
	}

	// Verify bit-3 data descriptor was cleared on copied `xl/styles.xml` while timestamps/attrs/extra/comment survived.
	st_new := new_map["xl/styles.xml"]
	testing.expect_value(t, st_new.lfh_flags & 8, u16(0))
	testing.expect_value(t, st_new.flags & 8, u16(0))
	testing.expect_value(t, st_new.mod_time, u16(0x5234))
	testing.expect_value(t, st_new.mod_date, u16(0x5A21))
	testing.expect_value(t, st_new.ext_attrs, u32(0x81A40000))
	testing.expect_value(t, st_new.comment, "keep-style")
	testing.expect(t, len(st_new.lfh_extra) >= 8, "non-ZIP64 extra field must survive raw copy")

	// Verify `calcChain.xml` removed from ZIP, `workbook.xml.rels`, and `[Content_Types].xml`.
	_, has_cc_zip := new_map["xl/calcChain.xml"]
	testing.expect(t, !has_cc_zip, "calcChain.xml must be omitted from patched ZIP")
	rels_xml := zip_entry_xml(t, cres.bytes, "xl/_rels/workbook.xml.rels")
	defer delete(rels_xml)
	testing.expect(t, !strings.contains(rels_xml, "calcChain"), "calcChain rel must be removed")
	ct_xml := zip_entry_xml(t, cres.bytes, "[Content_Types].xml")
	defer delete(ct_xml)
	testing.expect(t, !strings.contains(ct_xml, "calcChain"), "calcChain Content_Types override must be removed")

	// Verify `fullCalcOnLoad="1"` and `refreshOnLoad="1"`.
	wb_xml := zip_entry_xml(t, cres.bytes, "xl/workbook.xml")
	defer delete(wb_xml)
	testing.expect(t, strings.contains(wb_xml, `fullCalcOnLoad="1"`), wb_xml)
	pc_xml := zip_entry_xml(t, cres.bytes, "xl/pivotCache/pivotCacheDefinition1.xml")
	defer delete(pc_xml)
	testing.expect(t, strings.contains(pc_xml, `refreshOnLoad="1"`), pc_xml)

	// Verify rich-text `<si>` in `sharedStrings.xml` untouched and plain "apple" appended as new index 2!
	sst_xml := zip_entry_xml(t, cres.bytes, "xl/sharedStrings.xml")
	defer delete(sst_xml)
	testing.expect(t, strings.contains(sst_xml, `<si><r><rPr><b/></rPr><t>apple</t></r></si>`), sst_xml)
	testing.expect(t, strings.contains(sst_xml, `<si><t>apple</t></si>`), sst_xml)
	testing.expect(t, strings.contains(sst_xml, `<si><t>cherry</t></si>`), sst_xml)
	testing.expect(t, strings.contains(sst_xml, `uniqueCount="4"`), sst_xml)

	// Verify untouched row 3 and preserved style `s="2"` + updated `<dimension ref="A1:D4"/>` in `sheet1.xml`.
	ws1_s := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
	defer delete(ws1_s)
	testing.expect(t, strings.contains(ws1_s, UNTOUCHED_ROW), "untouched row 3 must remain byte-identical")
	testing.expect(t, strings.contains(ws1_s, `<c r="A2" s="2" t="s"><v>2</v></c>`), ws1_s)
	testing.expect(t, strings.contains(ws1_s, `<c r="B2" s="2"><v>99</v></c>`), ws1_s)
	testing.expect(t, !strings.contains(ws1_s, `r="D2"`), "unstyled cleared cell D2 must be removed")
	testing.expect(t, strings.contains(ws1_s, `ref="A1:D4"`), ws1_s)
	testing.expect(t, strings.contains(ws1_s, `<c r="C4" s="1"><v>46085</v></c>`), ws1_s) // inherited date style s="1"!

	// Round-trip read back the patched `.xlsm`.
	doc2, berr2 := sheet.build(cres.bytes, .Xlsx)
	testing.expect_value(t, berr2, nil)
	defer tape.destroy(&doc2)
	r2 := tape.Reader{doc = &doc2}
	n_rows, _, _ := tape.length(r2, tape.ROOT, context.allocator)
	testing.expect_value(t, n_rows, 3)
	nr2, _ := tape.element(r2, tape.ROOT, 2)
	when_n, _ := tape.member(r2, nr2, "when")
	testing.expect_value(t, string(doc2.src[doc2.nodes[when_n].lo:][:doc2.nodes[when_n].n]), "2026-03-04")
	testing.expect_value(t, tape.date_kind(&doc2, when_n), tape.Date_Kind.Local_Date)
}

@(test)
phase3_formula_protection_and_override :: proc(t: ^testing.T) {
	testkit.deadline(t)
	zb := build_rich_ooxml_fixture()
	defer delete(zb)

	ctx := Sheet_Edit_Ctx{spec = .Xlsx, opts = {format = sheet.Sheet_Options{sheet = "Sales!B2:E4", selector = .Range}}}
	ops := sheet_ops(&ctx)

	// 1. Regular formula cell E4 refuses without `overwrite_formulas`, succeeds with `overwrite_formulas = true`.
	edit_e4 :: proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, se := edit.set_path(ov, {tape.Index(1), tape.Name("err")}, {kind = .Int, i = 777})
		testing.expect_value(t, se, nil)
	}
	testkit.expect_edit_refusal(t, ops, zb, edit_e4, .Formula_Protected, .Formula_Cell)
	if cres, ok := testkit.run_edit(t, ops, zb, edit_e4, {overwrite_formulas = true}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Xlsx, ctx.opts)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		rr2 := tape.Reader{doc = &doc2}
		row1, _ := tape.element(rr2, tape.ROOT, 1)
		e4_n, _ := tape.member(rr2, row1, "err")
		nv, nok := tape.node_number(&doc2, e4_n)
		testing.expect(t, nok && i64(nv.bits) == 777)
		testing.expect_value(t, len(tape.facts_of(&doc2, e4_n)), 0) // `<f>` stripped!
	}

	// 2. Shared-formula slave D4 refuses by default, succeeds under `overwrite_formulas = true`.
	edit_d4 :: proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, se := edit.set_path(ov, {tape.Index(1), tape.Name("total")}, {kind = .Int, i = 123})
		testing.expect_value(t, se, nil)
	}
	testkit.expect_edit_refusal(t, ops, zb, edit_d4, .Formula_Protected, .Formula_Cell)
	if cres, ok := testkit.run_edit(t, ops, zb, edit_d4, {overwrite_formulas = true}); ok {
		edit.destroy_commit_result(&cres)
	}

	// 3. Shared-formula MASTER D3 is ALWAYS refused (`Format_Impossible`), even under `overwrite_formulas = true`!
	testkit.expect_edit_refusal(t, ops, zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, se := edit.set_path(ov, {tape.Index(0), tape.Name("total")}, {kind = .Int, i = 999})
		testing.expect_value(t, se, nil)
	}, .Format_Impossible, opts = {overwrite_formulas = true})
}

@(test)
phase3_table_append_1904_dates_and_clone :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Excel Table (totalsRowCount=0) edit & append expands `ref` on `<table>` and `<autoFilter>`,
	//    plus 1904 date epoch serialization and `t="d"` ISO fallback on unstyled column.
	ws_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/>` +
		`</Relationships>`
	styles := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<fonts count="1"><font/></fonts><fills count="1"><fill/></fills><borders count="1"><border/></borders>` +
		`<cellXfs count="2"><xf numFmtId="0"/><xf numFmtId="14" applyNumberFormat="1"/></cellXfs></styleSheet>`
	// 1904 serial 0 = 1904-01-01; 2026-01-01 in 1904 epoch = 44560.
	ws := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<dimension ref="B2:D3"/><sheetData>` +
		`<row r="2"><c r="B2" t="inlineStr"><is><t>id</t></is></c><c r="C2" t="inlineStr"><is><t>ordered</t></is></c><c r="D2" t="inlineStr"><is><t>shipped</t></is></c></row>` +
		`<row r="3"><c r="B3"><v>1</v></c><c r="C3" s="1"><v>44560</v></c><c r="D3" t="inlineStr"><is><t>pending</t></is></c></row>` +
		`</sheetData><tableParts count="1"><tablePart r:id="rId1"/></tableParts></worksheet>`
	tbl := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="OrdersTbl" displayName="OrdersTbl" ref="B2:D3" headerRowCount="1" totalsRowCount="0">` +
		`<autoFilter ref="B2:D3"/>` +
		`<tableColumns count="3"><tableColumn id="1" name="id"/><tableColumn id="2" name="ordered"/><tableColumn id="3" name="shipped"/></tableColumns>` +
		`</table>`

	zb := make_xlsx_book(
		{{name = "Orders", xml = ws}},
		styles_xml = styles,
		date_1904 = true,
		extra_ct = `<Override PartName="/xl/tables/table1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"/>`,
		extra_entries = {
			{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)ws_rels, deflate_entry = true},
			{name = "xl/tables/table1.xml", data = transmute([]u8)tbl, deflate_entry = true},
		},
	)

	// Build, adopt `zb` onto `doc_orig`, clone_document, then destroy `doc_orig` (freeing `zb`)
	// to prove `clone_document` deep-copies owned archives into the cloned `Doc_Ext` block!
	doc_orig, berr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{sheet = "OrdersTbl", selector = .Table}})
	testing.expect_value(t, berr, nil)
	testing.expect(t, tape.adopt_src(&doc_orig, zb), "adopt_src must transfer archive ownership")
	doc, clerr := tape.clone_document(&doc_orig)
	testing.expect_value(t, clerr, nil)
	tape.destroy(&doc_orig)
	defer tape.destroy(&doc)

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), nil)
	defer edit.destroy(&ov)
	rh, _ := edit.ensure_root(&ov)

	// Update row 0: ordered -> "2026-06-15" (1904 serial!), shipped -> "2026-06-20" (unstyled -> `t="d"` fallback!).
	ord0, e_o := edit.set_path(&ov, {tape.Index(0), tape.Name("ordered")}, {kind = .String, text = "2026-06-15"})
	testing.expect_value(t, e_o, nil)
	testing.expect_value(t, edit.set_fact(&ov, ord0, .Tag, {"date-local"}), nil)
	shp0, e_s := edit.set_path(&ov, {tape.Index(0), tape.Name("shipped")}, {kind = .String, text = "2026-06-20"})
	testing.expect_value(t, e_s, nil)
	testing.expect_value(t, edit.set_fact(&ov, shp0, .Tag, {"date-local"}), nil)

	// Append row 1 to table -> expands table ref from `B2:D3` to `B2:D4`!
	nr, e_nr := edit.insert_element(&ov, rh, -1, {kind = .Object})
	testing.expect_value(t, e_nr, nil)
	_, e_i1 := edit.insert_member(&ov, nr, -1, "id", {kind = .Int, i = 2})
	testing.expect_value(t, e_i1, nil)
	v_ord, e_i2 := edit.insert_member(&ov, nr, -1, "ordered", {kind = .String, text = "2026-07-01"})
	testing.expect_value(t, e_i2, nil)
	testing.expect_value(t, edit.set_fact(&ov, v_ord, .Tag, {"date-local"}), nil)

	doc2, cres, cerr := sheet.commit_document(&ov, .Xlsx, {own_src = true})
	testing.expect_value(t, cerr, nil)
	defer edit.destroy_commit_result(&cres)
	defer tape.destroy(&doc2)

	// Verify `doc2` took ownership of `archive` (`cres.bytes == nil`) and reads back 1904 dates + ISO `t="d"`!
	testing.expect(t, cres.bytes == nil, "own_src = true must transfer archive ownership to doc2")
	r2 := tape.Reader{doc = &doc2}
	n_rows, _, _ := tape.length(r2, tape.ROOT, context.allocator)
	testing.expect_value(t, n_rows, 2)
	row0, _ := tape.element(r2, tape.ROOT, 0)
	ord_n, _ := tape.member(r2, row0, "ordered")
	shp_n, _ := tape.member(r2, row0, "shipped")
	testing.expect_value(t, string(doc2.src[doc2.nodes[ord_n].lo:][:doc2.nodes[ord_n].n]), "2026-06-15")
	testing.expect_value(t, string(doc2.src[doc2.nodes[shp_n].lo:][:doc2.nodes[shp_n].n]), "2026-06-20")
	row1, _ := tape.element(r2, tape.ROOT, 1)
	ord1_n, _ := tape.member(r2, row1, "ordered")
	testing.expect_value(t, string(doc2.src[doc2.nodes[ord1_n].lo:][:doc2.nodes[ord1_n].n]), "2026-07-01")

	// Verify table ref expanded to `B2:D4` and `t="d"` used for D3.
	tbl_xml := zip_entry_xml(t, doc2.ext.sheet.archive, "xl/tables/table1.xml")
	defer delete(tbl_xml)
	testing.expect(t, strings.contains(tbl_xml, `ref="B2:D4"`), tbl_xml)
	testing.expect(t, strings.contains(tbl_xml, `<autoFilter ref="B2:D4"/>`), tbl_xml)
	ws_xml := zip_entry_xml(t, doc2.ext.sheet.archive, "xl/worksheets/sheet1.xml")
	defer delete(ws_xml)
	testing.expect(t, strings.contains(ws_xml, `<c r="D3" t="d"><v>2026-06-20</v></c>`), ws_xml)
}

@(test)
phase3_bounded_refusals_and_trailing_delete :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ws := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:B4"/><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c><c r="B1" t="inlineStr"><is><t>v</t></is></c></row>` +
		`<row r="2"><c r="A2" t="inlineStr"><is><t>a</t></is></c><c r="B2"><v>1</v></c></row>` +
		`<row r="3"><c r="A3" t="inlineStr"><is><t>b</t></is></c><c r="B3"><v>2</v></c></row>` +
		`<row r="4"><c r="A4" t="inlineStr"><is><t>c</t></is></c><c r="B4"><v>3</v></c></row>` +
		`</sheetData></worksheet>`
	zb := make_minimal_xlsx(ws, name = "S1")
	defer delete(zb)

	// 1. Mid-sheet row delete (row 0) on a plain formula-free, merge-free sheet -> succeeds and compacts rows!
	if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_element(ov, rh, 0), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Xlsx)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		testing.expect_value(t, tape.child_count(&doc2, tape.ROOT, doc2.nodes[tape.ROOT]), 2)
		r2 := tape.Reader{doc = &doc2}
		row0, _ := tape.element(r2, tape.ROOT, 0)
		kn, _ := tape.member(r2, row0, "k")
		kbuf: [32]u8
		ks, _ := tape.node_text(&doc2, doc2.nodes[kn], kbuf[:])
		testing.expect_value(t, ks, "b")

		ws_s := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
		defer delete(ws_s)
		testing.expect(t, strings.contains(ws_s, `ref="A1:B3"`), ws_s)
		testing.expect(t, strings.contains(ws_s, `<row r="2">`) && !strings.contains(ws_s, `<row r="4">`), ws_s)
	}

	// 2. Adding a new column key on a plain headed sheet -> succeeds (writes header + cell)!
	if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, se := edit.set_path(ov, {tape.Index(0), tape.Name("extra_col")}, {kind = .Int, i = 9})
		testing.expect_value(t, se, nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Xlsx)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		r2 := tape.Reader{doc = &doc2}
		row0, _ := tape.element(r2, tape.ROOT, 0)
		en, ok_e := tape.member(r2, row0, "extra_col")
		testing.expect(t, ok_e == .Found, "new column must read back")
		nv, nok := tape.node_number(&doc2, en)
		testing.expect(t, nok && i64(nv.bits) == 9)
	}

	// 3. Trailing row delete (row 2 -> physical row 4) -> succeeds and updates dimension to `A1:B3`!
	if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_element(ov, rh, 2), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		ws_s := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
		defer delete(ws_s)
		testing.expect(t, strings.contains(ws_s, `ref="A1:B3"`), ws_s)
		testing.expect(t, !strings.contains(ws_s, `r="4"`), ws_s)
	}
}

@(test)
phase3_all_sheets_edit_and_sheet_structure_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ws1 := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:B2"/><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>name</t></is></c><c r="B1" t="inlineStr"><is><t>age</t></is></c></row>` +
		`<row r="2"><c r="A2" t="inlineStr"><is><t>Ada</t></is></c><c r="B2"><v>36</v></c></row>` +
		`</sheetData></worksheet>`
	ws2 := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:B2"/><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>oid</t></is></c><c r="B1" t="inlineStr"><is><t>sum</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>10</v></c><c r="B2"><v>500</v></c></row>` +
		`</sheetData></worksheet>`
	zb := make_xlsx_book({{name = "Users", xml = ws1}, {name = "Orders", xml = ws2}})
	defer delete(zb)

	ctx := Sheet_Edit_Ctx{spec = .Xlsx, opts = {format = sheet.Sheet_Options{all_sheets = true}}}
	ops := sheet_ops(&ctx)

	// 1. Edit Users[0].age while leaving Orders untouched -> sheet2.xml raw compressed bytes stay identical.
	if cres, ok := testkit.run_edit(t, ops, zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, se := edit.set_path(ov, {tape.Name("Users"), tape.Index(0), tape.Name("age")}, {kind = .Int, i = 37})
		testing.expect_value(t, se, nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		orig_map := parse_zip_entries_raw(zb)
		defer delete(orig_map)
		new_map := parse_zip_entries_raw(cres.bytes)
		defer delete(new_map)
		testing.expect(t, bytes.equal(orig_map["xl/worksheets/sheet2.xml"].raw_comp_bytes, new_map["xl/worksheets/sheet2.xml"].raw_comp_bytes), "untouched sheet2.xml must keep identical compressed bytes")

		doc2, berr2 := sheet.build(cres.bytes, .Xlsx, ctx.opts)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		r2 := tape.Reader{doc = &doc2}
		u_n, _ := tape.member(r2, tape.ROOT, "Users")
		u0, _ := tape.element(r2, u_n, 0)
		age_n, _ := tape.member(r2, u0, "age")
		nv, nok := tape.node_number(&doc2, age_n)
		testing.expect(t, nok && i64(nv.bits) == 37)
	}

	// 2. Adding a worksheet succeeds and preserves existing worksheets byte-identically.
	if cres, ok := testkit.run_edit(t, ops, zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		arr_h, ie := edit.insert_member(ov, rh, -1, "Extra", {kind = .Array})
		testing.expect_value(t, ie, nil)
		nr, _ := edit.insert_element(ov, arr_h, -1, {kind = .Object})
		_, _ = edit.insert_member(ov, nr, -1, "tag", {kind = .String, text = "ok"})
	}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Xlsx, ctx.opts)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		r2 := tape.Reader{doc = &doc2}
		ex_n, ex_p := tape.member(r2, tape.ROOT, "Extra")
		testing.expect_value(t, ex_p, tape.Presence.Found)
		ex0, _ := tape.element(r2, ex_n, 0)
		tag_n, _ := tape.member(r2, ex0, "tag")
		tbuf: [32]u8
		ts, _ := tape.node_text(&doc2, doc2.nodes[tag_n], tbuf[:])
		testing.expect_value(t, ts, "ok")
	}

	// 3. Deleting one worksheet succeeds (leaving surviving sheet intact), while deleting ALL sheets refuses.
	if cres, ok := testkit.run_edit(t, ops, zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "Orders"), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Xlsx, ctx.opts)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		testing.expect_value(t, tape.child_count(&doc2, tape.ROOT, doc2.nodes[tape.ROOT]), 1)
		_, op := tape.member(tape.Reader{doc = &doc2}, tape.ROOT, "Orders")
		testing.expect_value(t, op, tape.Presence.Missing)
	}
	testkit.expect_edit_refusal(t, ops, zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "Users"), nil)
		testing.expect_value(t, edit.del_member(ov, rh, "Orders"), nil)
	}, .Format_Impossible)
}

@(test)
review_duplicate_non_monotonic_rows_and_array_formula_slaves :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1 & 2. Duplicate `<row r="2">` and non-monotonic `<row r="3">` followed by `<row r="2">` must fail Fault.
	Bad_Row_Case :: struct { label, ws: string }
	for bc in ([?]Bad_Row_Case{
		{"duplicate row r", `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row><row r="2"><c r="A2"><f>1+2</f><v>3</v></c></row><row r="2"><c r="A2"><v>4</v></c></row></sheetData></worksheet>`},
		{"non-monotonic row r", `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row><row r="3"><c r="A3"><v>3</v></c></row><row r="2"><c r="A2"><v>2</v></c></row></sheetData></worksheet>`},
	}) {
		zb := make_minimal_xlsx(bc.ws)
		defer delete(zb)
		_, berr := sheet.build(zb, .Xlsx)
		_, is_flt := berr.(tape.Fault)
		testing.expectf(t, is_flt, "%s must fail Fault, got %v", bc.label, berr)
	}

	// 3. Self-closing `<sheetData/>` with hidden `<col>` ranges still finalizes hidden_col_count.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
			`<cols><col min="2" max="3" hidden="1"/></cols><sheetData/></worksheet>`
		zb := make_minimal_xlsx(ws)
		defer delete(zb)
		info, ierr := sheet.inspect(zb, .Xlsx)
		testing.expect_value(t, ierr, nil)
		defer sheet.workbook_info_destroy(&info)
		testing.expect_value(t, len(info.sheets), 1)
		testing.expect_value(t, info.sheets[0].hidden_col_count, 2)
		doc, berr := sheet.build(zb, .Xlsx)
		testing.expect_value(t, berr, nil)
		tape.destroy(&doc)
	}

	// 4. Multi-cell CSE/array formula `<f t="array" ref="B2:B4">` protects slave cells B3/B4.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:B4"/><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>x</t></is></c><c r="B1" t="inlineStr"><is><t>y</t></is></c></row>` +
			`<row r="2"><c r="A2"><v>1</v></c><c r="B2"><f t="array" ref="B2:B4">A2:A4*2</f><v>2</v></c></row>` +
			`<row r="3"><c r="A3"><v>2</v></c><c r="B3"><v>4</v></c></row>` +
			`<row r="4"><c r="A4"><v>3</v></c><c r="B4"><v>6</v></c></row>` +
			`</sheetData></worksheet>`
		zb := make_minimal_xlsx(ws)
		defer delete(zb)
		edit_slave :: proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, se := edit.set_path(ov, {tape.Index(1), tape.Name("y")}, {kind = .Int, i = 99})
			testing.expect_value(t, se, nil)
		}
		testkit.expect_edit_refusal(t, xlsx_ops(), zb, edit_slave, .Format_Impossible, .Invalid_Result)
		testkit.expect_edit_refusal(t, xlsx_ops(), zb, edit_slave, .Format_Impossible, .Invalid_Result, {overwrite_formulas = true})
	}

	// 5. Out-of-range `Sheet_Selector` rejected by `options_refused`.
	{
		zb := make_minimal_xlsx(`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData/></worksheet>`)
		defer delete(zb)
		_, berr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{selector = sheet.Sheet_Selector(99)}})
		bo, is_bo := berr.(tape.Bad_Option)
		testing.expect(t, is_bo && bo.option == "format", "invalid Sheet_Selector must return Bad_Option{format}")
	}
}

@(test)
review_archive_ownership_and_commit_document_options :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ws1 := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>h</t></is></c></row><row r="2"><c r="A2"><v>1</v></c></row></sheetData></worksheet>`
	ws2 := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row><row r="2"><c r="A2"><v>10</v></c></row></sheetData></worksheet>`
	zb := make_xlsx_book({{name = "Hidden", xml = ws1, state = "hidden"}, {name = "Visible", xml = ws2}})
	defer delete(zb)

	// 1. Cloning a borrowed-archive doc keeps `.Borrowed` (no unnecessary copy).
	ctx := Sheet_Edit_Ctx{spec = .Xlsx, opts = {format = sheet.Sheet_Options{flags = {.Skip_Hidden_Sheets}}}}
	doc, berr := sheet.build(zb, .Xlsx, ctx.opts)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)
	testing.expect_value(t, doc.ext.sheet.archive_mode, tape.Sheet_Archive_Mode.Borrowed)
	cloned, clerr := tape.clone_document(&doc)
	testing.expect_value(t, clerr, nil)
	defer tape.destroy(&cloned)
	testing.expect_value(t, cloned.ext.sheet.archive_mode, tape.Sheet_Archive_Mode.Borrowed)

	// 2. `commit_document(own_src = false)` clears `d.ext.sheet.archive` so freeing `cres` leaves no dangling pointer,
	//    AND round-trips `.Skip_Hidden_Sheets` so `Visible` (not `Hidden`) is rebuilt!
	doc2, cres, ok := testkit.run_edit_doc(t, sheet_ops(&ctx), zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, se := edit.set_path(ov, {tape.Index(0), tape.Name("v")}, {kind = .Int, i = 77})
		testing.expect_value(t, se, nil)
	}, {own_src = false})
	if !ok { return }
	defer tape.destroy(&doc2)
	testing.expect(t, len(cres.bytes) > 0, "own_src = false must return cres.bytes")
	testing.expect_value(t, len(doc2.ext.sheet.archive), 0)
	edit.destroy_commit_result(&cres)

	r2 := tape.Reader{doc = &doc2}
	row0, _ := tape.element(r2, tape.ROOT, 0)
	vn, pres := tape.member(r2, row0, "v")
	testing.expect_value(t, pres, tape.Presence.Found)
	nv, nok := tape.node_number(&doc2, vn)
	testing.expect(t, nok && i64(nv.bits) == 77)
}

@(test)
review_append_row_collision_and_header_only_append :: proc(t: ^testing.T) {
	testkit.deadline(t)

	styles := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<fonts count="1"><font/></fonts><fills count="1"><fill/></fills><borders count="1"><border/></borders>` +
		`<cellXfs count="3"><xf numFmtId="0"/><xf numFmtId="0" applyFont="1"/><xf numFmtId="0" applyFill="1"/></cellXfs></styleSheet>`
	append_kv :: proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		nr, _ := edit.insert_element(ov, rh, -1, {kind = .Object})
		_, _ = edit.insert_member(ov, nr, -1, "k", {kind = .String, text = "b"})
		_, _ = edit.insert_member(ov, nr, -1, "v", {kind = .Int, i = 2})
	}

	// 1. Trailing styled empty placeholder `<row r="3">` -> append merges into `<row r="3">`, preserving `s="1"`/`s="2"` with NO duplicate `<row r="3">`.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:B3"/><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c><c r="B1" t="inlineStr"><is><t>v</t></is></c></row>` +
			`<row r="2"><c r="A2" t="inlineStr"><is><t>a</t></is></c><c r="B2"><v>1</v></c></row>` +
			`<row r="3" spans="1:2"><c r="A3" s="1"/><c r="B3" s="2"/></row>` +
			`</sheetData></worksheet>`
		zb := make_minimal_xlsx(ws, styles = styles)
		defer delete(zb)

		if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, append_kv); ok {
			defer edit.destroy_commit_result(&cres)
			ws_s := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
			defer delete(ws_s)
			testing.expect_value(t, strings.count(ws_s, `<row r="3"`), 1)
			testing.expect(t, strings.contains(ws_s, `r="A3" s="1"`), ws_s)
			testing.expect(t, strings.contains(ws_s, `r="B3" s="2"><v>2</v>`), ws_s)

			doc2, berr2 := sheet.build(cres.bytes, .Xlsx)
			testing.expect_value(t, berr2, nil)
			tape.destroy(&doc2)
		}
	}

	// 2. Full-sheet append colliding with an existing uncached formula row (`<row r="3"><c r="B3"><f>1+1</f></c></row>`) must refuse!
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:B3"/><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c><c r="B1" t="inlineStr"><is><t>v</t></is></c></row>` +
			`<row r="2"><c r="A2" t="inlineStr"><is><t>a</t></is></c><c r="B2"><v>1</v></c></row>` +
			`<row r="3"><c r="B3"><f>1+1</f></c></row>` +
			`</sheetData></worksheet>`
		zb := make_minimal_xlsx(ws)
		defer delete(zb)
		testkit.expect_edit_refusal(t, xlsx_ops(), zb, append_kv, .Formula_Protected)
	}

	// 3. Header-only empty Excel Table (`nrows == 0`) supports appending the first data row and expands `ref`!
	{
		ws_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
			`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/>` +
			`</Relationships>`
		tbl := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="EmptyTbl" displayName="EmptyTbl" ref="B2:C2" headerRowCount="1" totalsRowCount="0">` +
			`<tableColumns count="2"><tableColumn id="1" name="id"/><tableColumn id="2" name="name"/></tableColumns></table>`
		// Also include sibling-column note at `E3` (outside table cols B..C) -> must merge into `<row r="3">` without duplicating `<row r="3">`!
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
			`<dimension ref="B2:E3"/><sheetData>` +
			`<row r="2"><c r="B2" t="inlineStr"><is><t>id</t></is></c><c r="C2" t="inlineStr"><is><t>name</t></is></c></row>` +
			`<row r="3"><c r="E3" t="inlineStr"><is><t>side-note</t></is></c></row>` +
			`</sheetData><tableParts count="1"><tablePart r:id="rId1"/></tableParts></worksheet>`
		extra := [?]Zip_Entry{
			{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)ws_rels, deflate_entry = true},
			{name = "xl/tables/table1.xml", data = transmute([]u8)tbl, deflate_entry = true},
		}
		zb := make_minimal_xlsx(ws, extra_entries = extra[:])
		defer delete(zb)

		tctx := Sheet_Edit_Ctx{spec = .Xlsx, opts = {format = sheet.Sheet_Options{sheet = "EmptyTbl", selector = .Table}}}
		if cres, ok := testkit.run_edit(t, sheet_ops(&tctx), zb, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			nr, _ := edit.insert_element(ov, rh, -1, {kind = .Object})
			_, _ = edit.insert_member(ov, nr, -1, "id", {kind = .Int, i = 1})
			_, _ = edit.insert_member(ov, nr, -1, "name", {kind = .String, text = "first"})
		}); ok {
			defer edit.destroy_commit_result(&cres)
			ws_s := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
			defer delete(ws_s)
			testing.expect_value(t, strings.count(ws_s, `<row r="3"`), 1)
			testing.expect(t, strings.contains(ws_s, `side-note`), ws_s)
			tbl_xml := zip_entry_xml(t, cres.bytes, "xl/tables/table1.xml")
			defer delete(tbl_xml)
			testing.expect(t, strings.contains(tbl_xml, `ref="B2:C3"`), tbl_xml)
		}
	}
}

@(test)
review_rless_rows_cells_headerless_replace_and_dup_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Clearing an unstyled `<c r="A2">` before an `r`-less `<c>` emits `<c r="A2"/>` so B2 stays in col B!
	//    And editing an `r`-less `<row>` whose `row_num` resolves mid-row from `<c r="B5">` updates A5!
	{
		sst := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="1" uniqueCount="1"><si><t/></si></sst>`
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c></row>` +
			`<row r="2"><c r="A2"><v>1</v></c><c><v>99</v></c></row>` +
			`<row><c><v>5</v></c><c r="B5"><v>6</v></c></row>` +
			`</sheetData></worksheet>`
		zb := make_minimal_xlsx(ws, sst = sst)
		defer delete(zb)

		// Clear A2 (index 0, "a") -> null; set A5 (index 1, "a") -> "" (should dedupe against `<si><t/></si>` index 0!).
		if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("a")}, {kind = .Null})
			_, _ = edit.set_path(ov, {tape.Index(1), tape.Name("a")}, {kind = .String, text = ""})
		}); ok {
			defer edit.destroy_commit_result(&cres)
			ws_xml := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
			defer delete(ws_xml)
			testing.expect(t, strings.contains(ws_xml, `<c r="A2"/>`), ws_xml)
			sst_xml := zip_entry_xml(t, cres.bytes, "xl/sharedStrings.xml")
			defer delete(sst_xml)
			testing.expect(t, strings.contains(sst_xml, `uniqueCount="1"`), sst_xml)

			doc2, berr2 := sheet.build(cres.bytes, .Xlsx)
			testing.expect_value(t, berr2, nil)
			defer tape.destroy(&doc2)
			r2 := tape.Reader{doc = &doc2}
			r0, _ := tape.element(r2, tape.ROOT, 0)
			b0, _ := tape.member(r2, r0, "b")
			nv0, ok0 := tape.node_number(&doc2, b0)
			testing.expect(t, ok0 && i64(nv0.bits) == 99) // B2 did NOT shift into A2!
			r1, _ := tape.element(r2, tape.ROOT, 1)
			a1, _ := tape.member(r2, r1, "a")
			testing.expect_value(t, doc2.nodes[a1].kind, tape.Kind.String)
			testing.expect_value(t, doc2.nodes[a1].n, u32(0))
		}
	}

	// 2. Headerless row delete+append replacement at same slot (no overlapping splice) + duplicate key refusal in headed mode.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c><c r="B1" t="inlineStr"><is><t>v</t></is></c></row>` +
			`<row r="2"><c r="A2"><v>10</v></c><c r="B2"><v>20</v></c></row>` +
			`</sheetData></worksheet>`
		zb := make_minimal_xlsx(ws)
		defer delete(zb)

		// Headerless: delete index 1 and append replacement 77 at index 1!
		nh_ctx := Sheet_Edit_Ctx{spec = .Xlsx, opts = {format = sheet.Sheet_Options{no_header = true, flags = {.Skip_Hidden_Cols}}}}
		if cres, ok := testkit.run_edit(t, sheet_ops(&nh_ctx), zb, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			row1_h := sheet_row_handle(ov, doc, 1)
			testing.expect_value(t, edit.del_element(ov, row1_h, 1), nil)
			_, _ = edit.insert_element(ov, row1_h, -1, {kind = .Int, i = 77})
		}); ok {
			edit.destroy_commit_result(&cres)
		}

		// Headed: duplicate column key on existing row -> Bad_Name refusal!
		testkit.expect_edit_refusal(t, xlsx_ops(), zb, proc(_: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			_, _ = edit.insert_member(ov, sheet_row_handle(ov, doc, 0), -1, "k", {kind = .Int, i = 1})
		}, .Format_Impossible, .Bad_Name)
	}
}

@(test)
review_date_kind_matching_multi_append_calcpr_and_calcchain_case :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Styles: s=1 is `.Date` (numFmtId=14), s=2 is `.Elapsed` (`[h]:mm:ss`).
	styles := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<numFmts count="1"><numFmt numFmtId="164" formatCode="[h]:mm:ss"/></numFmts>` +
		`<fonts count="1"><font/></fonts><fills count="1"><fill/></fills><borders count="1"><border/></borders>` +
		`<cellXfs count="3"><xf numFmtId="0"/><xf numFmtId="14" applyNumberFormat="1"/><xf numFmtId="164" applyNumberFormat="1"/></cellXfs></styleSheet>`
	// No formulas in sheet1, `<pivotCaches>` present, and mixed-case `xl/CalcChain.xml`!
	ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:C2"/><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>d</t></is></c><c r="B1" t="inlineStr"><is><t>tm</t></is></c><c r="C1" t="inlineStr"><is><t>el</t></is></c></row>` +
		`<row r="2"><c r="A2" s="1"><v>45658</v></c><c r="B2" s="1"><v>45658</v></c><c r="C2" s="2"><v>0.5</v></c></row>` +
		`</sheetData></worksheet>`
	cc := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><calcChain xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>`
	zb := make_xlsx_book(
		{{name = "S1", xml = ws}},
		styles_xml = styles,
		wb_extra = `<pivotCaches/><extLst/>`,
		extra_ct = `<Override PartName="/xl/CalcChain.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.calcChain+xml"/>`,
		extra_rels = `<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/calcChain" Target="calcChain.xml"/>`,
		extra_entries = {{name = "xl/CalcChain.xml", data = transmute([]u8)cc, deflate_entry = true}},
	)
	defer delete(zb)

	// Append TWO rows:
	// - col `d`: `date-local` should inherit `s="1"` on BOTH row 3 AND row 4!
	// - col `tm`: `time-local` must NOT inherit `.Date` `s="1"` -> falls back to `t="d"`!
	// - col `el`: `time-local` must NOT inherit `.Elapsed` `s="2"` -> falls back to `t="d"`!
	cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		for d_iso in ([2]string{"2026-03-04", "2026-03-05"}) {
			nr, _ := edit.insert_element(ov, rh, -1, {kind = .Object})
			vd, _ := edit.insert_member(ov, nr, -1, "d", {kind = .String, text = d_iso})
			_ = edit.set_fact(ov, vd, .Tag, {"date-local"})
			vt, _ := edit.insert_member(ov, nr, -1, "tm", {kind = .String, text = "09:30:00"})
			_ = edit.set_fact(ov, vt, .Tag, {"time-local"})
			ve, _ := edit.insert_member(ov, nr, -1, "el", {kind = .String, text = "09:30:00"})
			_ = edit.set_fact(ov, ve, .Tag, {"time-local"})
		}
	})
	if !ok { return }
	defer edit.destroy_commit_result(&cres)

	parsed := parse_zip_entries_raw(cres.bytes)
	defer delete(parsed)

	// 1. Mixed-case `xl/CalcChain.xml` dropped from ZIP!
	_, has_cc := parsed["xl/CalcChain.xml"]
	testing.expect(t, !has_cc, "case-insensitive calcChain.xml must be dropped from ZIP")

	// 2. `<calcPr fullCalcOnLoad="1"/>` inserted unconditionally AND before `<pivotCaches/>` (ECMA-376 order)!
	wb_s := zip_entry_xml(t, cres.bytes, "xl/workbook.xml")
	defer delete(wb_s)
	cp_pos := strings.index(wb_s, `<calcPr fullCalcOnLoad="1"/>`)
	pc_pos := strings.index(wb_s, `<pivotCaches/>`)
	testing.expect(t, cp_pos > 0 && pc_pos > cp_pos, wb_s)

	// 3. Multi-row date inheritance (`s="1"` on A3 AND A4) + strict kind rejection (`t="d"` on B3/C3)!
	ws_s := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
	defer delete(ws_s)
	testing.expect(t, strings.contains(ws_s, `<c r="A3" s="1"><v>46085</v></c>`), ws_s)
	testing.expect(t, strings.contains(ws_s, `<c r="A4" s="1"><v>46086</v></c>`), ws_s)
	testing.expect(t, strings.contains(ws_s, `<c r="B3" t="d"><v>09:30:00</v></c>`), ws_s)
	testing.expect(t, strings.contains(ws_s, `<c r="C3" t="d"><v>09:30:00</v></c>`), ws_s)
}

@(test)
xlsx_formula_and_array_master_surgical_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:D3"/><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>f</t></is></c><c r="C1" t="inlineStr"><is><t>lbl</t></is></c><c r="D1" t="inlineStr"><is><t>arr</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>10</v></c><c r="B2" t="str"><f>A2*2</f><v>stale</v></c><c r="C2" t="inlineStr"><is><t>hi</t></is></c><c r="D2"><f t="array" ref="D2:D3">A2:A3*3</f><v>30</v></c></row>` +
		`<row r="3"><c r="A3"><v>20</v></c><c r="B3"><f>A3+1</f><v>21</v></c><c r="C3" t="inlineStr"><is><t>ok</t></is></c><c r="D3"><v>60</v></c></row>` +
		`</sheetData></worksheet>`
	cc := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><calcChain xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>`
	zb := make_xlsx_book(
		{{name = "S1", xml = ws}},
		extra_ct = `<Override PartName="/xl/calcChain.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.calcChain+xml"/>`,
		extra_rels = `<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/calcChain" Target="calcChain.xml"/>`,
		extra_entries = {{name = "xl/calcChain.xml", data = transmute([]u8)cc, deflate_entry = true}},
	)
	defer delete(zb)

	// 1. Formula-only set on B2 (allowed WITHOUT overwrite_formulas; strips stale t="str" & <v>),
	//    value+formula set on C2 (string result uses t="str"),
	//    and del(.@formula) on B3 (keeps cached 21 as literal).
	if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set_fact(ov, sheet_cell_handle(ov, doc, 0, "f"), .Formula, {"=A2*5"}), nil)
		c2_h := sheet_cell_handle(ov, doc, 0, "lbl")
		testing.expect_value(t, edit.set(ov, c2_h, edit.val_string("YES")), nil)
		testing.expect_value(t, edit.set_fact(ov, c2_h, .Formula, {`UPPER("yes")`}), nil)
		testing.expect_value(t, edit.del_fact(ov, sheet_cell_handle(ov, doc, 1, "f"), .Formula), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		_, has_cc := parsed["xl/calcChain.xml"]
		testing.expect(t, !has_cc, "calcChain.xml must be dropped")
		ws_s := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
		defer delete(ws_s)
		testing.expect(t, strings.contains(ws_s, `<c r="B2"><f>A2*5</f></c>`), ws_s)
		testing.expect(t, strings.contains(ws_s, `<c r="C2" t="str"><f>UPPER(&quot;yes&quot;)</f><v>YES</v></c>`), ws_s)
		testing.expect(t, strings.contains(ws_s, `<c r="B3"><v>21</v></c>`), ws_s)

		// Rebuild and verify facts/values read back accurately.
		doc2, berr2 := sheet.build(cres.bytes, .Xlsx)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		r0_2, _ := tape.element(tape.Reader{doc = &doc2}, tape.ROOT, 0)
		c2_2, _ := tape.member(tape.Reader{doc = &doc2}, r0_2, "lbl", .Last)
		tbuf: [32]u8
		txt, _ := tape.node_text(&doc2, doc2.nodes[c2_2], tbuf[:])
		testing.expect_value(t, txt, "YES")
		found_f := false
		for f in tape.facts_of(&doc2, c2_2) {
			if f.kind == .Formula {
				testing.expect_value(t, string(tape.fact_body(&doc2, f)), `=UPPER("yes")`)
				found_f = true
			}
		}
		testing.expect(t, found_f, "C2 formula fact must round-trip")
	}

	// 2. Value-only overwrite on B2 still refuses without overwrite_formulas.
	testkit.expect_edit_refusal(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set(ov, sheet_cell_handle(ov, doc, 0, "f"), edit.val_int(99)), nil)
	}, .Formula_Protected, .Formula_Cell)

	// 3 & 4. CSE array-formula master (D2) and slave (D3) unconditionally refuse value overwrite,
	//        explicit `.@formula` edit, and row deletion even with `overwrite_formulas = true`.
	for mut in ([?]testkit.Edit_Mutate_Proc{
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			testing.expect_value(t, edit.set_fact(ov, sheet_cell_handle(ov, doc, 0, "arr"), .Formula, {"=A2*4"}), nil)
		},
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			testing.expect_value(t, edit.set(ov, sheet_cell_handle(ov, doc, 1, "arr"), edit.val_int(999)), nil)
		},
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			testing.expect_value(t, edit.set_fact(ov, sheet_cell_handle(ov, doc, 1, "arr"), .Formula, {"=A3*9"}), nil)
		},
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			testing.expect_value(t, edit.del_element(ov, rh, 1), nil)
		},
	}) {
		testkit.expect_edit_refusal(t, xlsx_ops(), zb, mut, .Format_Impossible, .Invalid_Result, {overwrite_formulas = true})
	}

	// 5. No-op `del(.@formula)` on plain non-formula cells (A2 & C2) leaves worksheet XML intact and preserves `xl/calcChain.xml`.
	if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_fact(ov, sheet_cell_handle(ov, doc, 0, "a"), .Formula), nil)
		testing.expect_value(t, edit.del_fact(ov, sheet_cell_handle(ov, doc, 0, "lbl"), .Formula), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		_, has_cc := parsed["xl/calcChain.xml"]
		testing.expect(t, has_cc, "no-op del(.@formula) on plain cell must NOT drop calcChain.xml")
		ws_xml := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
		defer delete(ws_xml)
		testing.expect_value(t, ws_xml, ws)
	}
}

@(test)
xlsx_comment_update_delete_vml_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ws_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../comments1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/vmlDrawing" Target="../drawings/vmlDrawing1.vml"/>` +
		`<Relationship Id="rId3" Type="http://schemas.microsoft.com/office/2017/10/relationships/threadedComment" Target="../threadedComments/threadedComment1.xml"/>` +
		`</Relationships>`
	ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c><c r="C1" t="inlineStr"><is><t>c</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>1</v></c><c r="B2"><v>2</v></c><c r="C2"><v>3</v></c></row>` +
		`</sheetData><legacyDrawing r:id="rId2"/></worksheet>`
	comments := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<authors><author>Ada</author></authors><commentList>` +
		`<comment ref="A2" authorId="0"><text><t>note A</t></text></comment>` +
		`<comment ref="B2" authorId="0"><text><t>note B</t></text></comment>` +
		`</commentList></comments>`
	vml := `<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:x="urn:schemas-microsoft-com:office:excel">` +
		`<v:shape id="_x0000_s1025"><x:ClientData ObjectType="Note"><x:Row>1</x:Row><x:Column>0</x:Column></x:ClientData></v:shape>` +
		`<v:shape id="_x0000_s9999"><x:ClientData ObjectType="Checkbox"><x:Row>1</x:Row><x:Column>0</x:Column></x:ClientData></v:shape>` +
		`<v:shape id="_x0000_s1026"><x:ClientData ObjectType="Note"><x:Row>1</x:Row><x:Column>1</x:Column></x:ClientData></v:shape>` +
		`</xml>`
	threaded := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<ThreadedComments xmlns="http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments">` +
		`<threadedComment ref="C2" id="{1}"><text>modern thread</text></threadedComment>` +
		`</ThreadedComments>`

	make_book :: proc(vml_str, ws_rels, ws, comments, threaded: string) -> []u8 {
		return make_xlsx_book(
			{{name = "S1", xml = ws}},
			extra_ct =
				`<Default Extension="vml" ContentType="application/vnd.openxmlformats-officedocument.vmlDrawing"/>` +
				`<Override PartName="/xl/comments1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"/>` +
				`<Override PartName="/xl/threadedComments/threadedComment1.xml" ContentType="application/vnd.ms-excel.threadedcomments+xml"/>`,
			extra_entries = {
				{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)ws_rels, deflate_entry = true},
				{name = "xl/comments1.xml", data = transmute([]u8)comments, deflate_entry = true},
				{name = "xl/drawings/vmlDrawing1.vml", data = transmute([]u8)vml_str, deflate_entry = true},
				{name = "xl/threadedComments/threadedComment1.xml", data = transmute([]u8)threaded, deflate_entry = true},
			},
		)
	}

	zb := make_book(vml, ws_rels, ws, comments, threaded)
	defer delete(zb)

	// 1. Update legacy comment on A2: updates comments1.xml ONLY; VML and sheet1.xml stay byte-identical!
	if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set_fact(ov, sheet_cell_handle(ov, doc, 0, "a"), .Comment, {"updated note A"}), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		c_xml := zip_entry_xml(t, cres.bytes, "xl/comments1.xml")
		defer delete(c_xml)
		testing.expect(t, strings.contains(c_xml, `<comment ref="A2" authorId="0"><text><t>updated note A</t></text></comment>`), c_xml)
		v_xml := zip_entry_xml(t, cres.bytes, "xl/drawings/vmlDrawing1.vml")
		defer delete(v_xml)
		testing.expect_value(t, v_xml, vml)
		ws_xml := zip_entry_xml(t, cres.bytes, "xl/worksheets/sheet1.xml")
		defer delete(ws_xml)
		testing.expect_value(t, ws_xml, ws)
	}

	// 2. Delete legacy comment on A2: removes `<comment ref="A2">` AND matching `<v:shape>` (Row=1, Column=0), keeping B2's comment & shape!
	if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_fact(ov, sheet_cell_handle(ov, doc, 0, "a"), .Comment), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		c_xml := zip_entry_xml(t, cres.bytes, "xl/comments1.xml")
		defer delete(c_xml)
		testing.expect(t, !strings.contains(c_xml, `ref="A2"`), c_xml)
		testing.expect(t, strings.contains(c_xml, `ref="B2"`), c_xml)
		v_xml := zip_entry_xml(t, cres.bytes, "xl/drawings/vmlDrawing1.vml")
		defer delete(v_xml)
		testing.expect(t, !strings.contains(v_xml, `_x0000_s1025`), v_xml)
		testing.expect(t, strings.contains(v_xml, `_x0000_s9999`), "non-Note VML Form Control shape at same cell must be preserved")
		testing.expect(t, strings.contains(v_xml, `_x0000_s1026`), v_xml)
	}

	// 3. Refuse threaded comment edit/delete on C2 with `.Fact_No_Place`.
	testkit.expect_edit_refusal(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_fact(ov, sheet_cell_handle(ov, doc, 0, "c"), .Comment), nil)
	}, .Format_Impossible, .Fact_No_Place)

	// 4. Brand-new legacy comment insert on an appended row succeeds and round-trips via `.@comment`.
	if cres, ok := testkit.run_edit(t, xlsx_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		nr, _ := edit.insert_element(ov, rh, -1, {kind = .Object})
		va, _ := edit.insert_member(ov, nr, -1, "a", {kind = .Int, i = 9})
		testing.expect_value(t, edit.set_fact(ov, va, .Comment, {"brand new"}), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Xlsx)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		r2 := tape.Reader{doc = &doc2}
		row1, _ := tape.element(r2, tape.ROOT, 1)
		a1, _ := tape.member(r2, row1, "a")
		got_cf := ""
		for f in tape.facts_of(&doc2, a1) {
			if f.kind == .Comment {
				got_cf = string(tape.span_bytes(&doc2, f.lo, f.n))
			}
		}
		testing.expect_value(t, got_cf, "brand new")
	}

	// 5. Corrupt VML drawing refuses cleanly when deleting a legacy comment.
	{
		bad_zb := make_book(`<xml><v:shape><unclosed></xml>`, ws_rels, ws, comments, threaded)
		defer delete(bad_zb)
		testkit.expect_edit_refusal(t, xlsx_ops(), bad_zb, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			testing.expect_value(t, edit.del_fact(ov, sheet_cell_handle(ov, doc, 0, "b"), .Comment), nil)
		}, .Format_Impossible, .Invalid_Result)
	}
}

@(test)
ods_surgical_edit_repeat_split_formula_comment_merges_and_odf_zip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Minimal ODS without `xmlns:of`, with:
	// - `<table:table-header-rows>` header row
	// - `<table:table-row-group>` data rows + repeated columns (`table:number-columns-repeated="5"`)
	// - `calcext:value-type` + `table:style-name="ce1"`
	// - existing formula (`of:=A2*2`), existing `<office:annotation>` with `<dc:creator>` & `<dc:date>` and nested `<table:table>`
	// - top-left merged cell (`number-columns-spanned="2"`) + `<table:covered-table-cell/>`
	// - huge trailing repeated empty rows (`table:number-rows-repeated="10000"`)
	// - extra untouched ZIP parts (`styles.xml`, `meta.xml`, `META-INF/manifest.xml`)
	// - input `mimetype` placed AFTER `styles.xml` to prove reassembly moves `mimetype` to entry 0 STORE no-extra!
	content := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" ` +
		`xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" ` +
		`xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" ` +
		`xmlns:dc="http://purl.org/dc/elements/1.1/" ` +
		`xmlns:calcext="urn:org:documentfoundation:names:experimental:calc:xmlns:calcext:1.0" office:version="1.2">` +
		`<office:body><office:spreadsheet>` +
		`<table:table table:name="Data">` +
		`<table:table-header-rows>` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>c</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>d</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>e</text:p></table:table-cell>` +
		`</table:table-row>` +
		`</table:table-header-rows>` +
		`<table:table-row-group>` +
		`<table:table-row>` +
		`<table:table-cell table:style-name="ce1" office:value-type="float" calcext:value-type="float" office:value="10">` +
		`<office:annotation><dc:creator>Ada</dc:creator><dc:date>2026-01-01</dc:date><text:p>orig note</text:p></office:annotation>` +
		`<text:p>10</text:p></table:table-cell>` +
		`<table:table-cell table:formula="of:=A2*2" office:value-type="float" calcext:value-type="float" office:value="20"><text:p>20</text:p></table:table-cell>` +
		`<table:table-cell table:number-columns-repeated="3" office:value-type="float" office:value="7"><text:p>7</text:p></table:table-cell>` +
		`</table:table-row>` +
		`<table:table-row>` +
		`<table:table-cell table:number-columns-spanned="2" office:value-type="string"><text:p>merged</text:p></table:table-cell>` +
		`<table:covered-table-cell/>` +
		`<table:table-cell office:value-type="float" office:value="3"><text:p>3</text:p></table:table-cell>` +
		`<table:table-cell table:number-columns-repeated="2" office:value-type="string"><text:p>x</text:p></table:table-cell>` +
		`</table:table-row>` +
		`</table:table-row-group>` +
		`<table:table-row table:number-rows-repeated="10000"><table:table-cell table:number-columns-repeated="5"/></table:table-row>` +
		`</table:table>` +
		`</office:spreadsheet></office:body></office:document-content>`
	styles_xml := `<?xml version="1.0" encoding="UTF-8"?><office:document-styles xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"/>`
	meta_xml := `<?xml version="1.0" encoding="UTF-8"?><office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"/>`
	manifest := `<?xml version="1.0" encoding="UTF-8"?><manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0"/>`

	entries := [?]Zip_Entry{
		{name = "styles.xml", data = transmute([]u8)styles_xml, deflate_entry = true},
		{name = "mimetype", data = transmute([]u8)string(ODS_MIMETYPE), deflate_entry = false},
		{name = "meta.xml", data = transmute([]u8)meta_xml, deflate_entry = true},
		{name = "META-INF/manifest.xml", data = transmute([]u8)manifest, deflate_entry = true},
		{name = "content.xml", data = transmute([]u8)content, deflate_entry = true},
	}
	ods_in := build_zip(entries[:], false)
	defer delete(ods_in)

	// Verify ODS facts populated on build: formula on row0.b, comment on row0.a, merge on row1.a!
	{
		doc, berr := sheet.build(ods_in, .Ods)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		r := tape.Reader{doc = &doc}
		r0_n, _ := tape.element(r, tape.ROOT, 0)
		r1_n, _ := tape.element(r, tape.ROOT, 1)
		a0_n, _ := tape.member(r, r0_n, "a", .Last)
		b0_n, _ := tape.member(r, r0_n, "b", .Last)
		a1_n, _ := tape.member(r, r1_n, "a", .Last)

		saw_orig_comment, saw_orig_formula, saw_orig_merge := false, false, false
		for f in tape.facts_of(&doc, a0_n) {
			if f.kind == .Comment {
				testing.expect_value(t, string(tape.fact_body(&doc, f)), "orig note")
				saw_orig_comment = true
			}
		}
		for f in tape.facts_of(&doc, b0_n) {
			if f.kind == .Formula {
				testing.expect_value(t, string(tape.fact_body(&doc, f)), "=A2*2")
				saw_orig_formula = true
			}
		}
		for f in tape.facts_of(&doc, a1_n) {
			if f.kind == .Merge {
				testing.expect_value(t, string(tape.fact_body(&doc, f)), "A3:B3")
				saw_orig_merge = true
			}
		}
		testing.expect(t, saw_orig_comment && saw_orig_formula && saw_orig_merge, "ODS must expose comment, formula, and merge facts")
	}

	// 1. Editing covered merged cell (row1.b) must refuse!
	testkit.expect_edit_refusal(t, ods_ops(), ods_in, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set(ov, sheet_cell_handle(ov, doc, 1, "b"), edit.val_int(999)), nil)
	}, .Format_Impossible, .Invalid_Result)

	// 2. Value-only overwrite on formula cell (row0.b) without overwrite_formulas must refuse .Formula_Cell!
	testkit.expect_edit_refusal(t, ods_ops(), ods_in, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set(ov, sheet_cell_handle(ov, doc, 0, "b"), edit.val_int(55)), nil)
	}, .Formula_Protected, .Formula_Cell)

	// 3. Full surgical commit:
	//    - row0.a: rewrite value to string "ten" (strips calcext:value-type, preserves table:style-name="ce1") AND update comment (preserves <dc:creator>/<dc:date>)
	//    - row0.b: del(.@formula) (strips table:formula, keeps cached 20!)
	//    - row0.d (middle of repeated col span [c,d,e]): set formula-only "=A2+1" (splits repeat span into [1, edited, 1], splices xmlns:of!) + insert brand-new comment!
	//    - row1.a (top-left merged cell): update value to "MERGED" (preserves table:number-columns-spanned="2")
	//    - append a new row (splits trailing table:number-rows-repeated="10000" into [new row, repeated="9999"]!)
	if cres, ok := testkit.run_edit(t, ods_ops(), ods_in, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		a0_h := sheet_cell_handle(ov, doc, 0, "a")
		testing.expect_value(t, edit.set(ov, a0_h, edit.val_string("ten")), nil)
		testing.expect_value(t, edit.set_fact(ov, a0_h, .Comment, {"updated note"}), nil)

		testing.expect_value(t, edit.del_fact(ov, sheet_cell_handle(ov, doc, 0, "b"), .Formula), nil)

		d0_h := sheet_cell_handle(ov, doc, 0, "d")
		testing.expect_value(t, edit.set_fact(ov, d0_h, .Formula, {"=A2+1"}), nil)
		testing.expect_value(t, edit.set_fact(ov, d0_h, .Comment, {"fresh comment"}), nil)

		testing.expect_value(t, edit.set(ov, sheet_cell_handle(ov, doc, 1, "a"), edit.val_string("MERGED")), nil)

		rh, _ := edit.ensure_root(ov)
		nr, _ := edit.insert_element(ov, rh, -1, {kind = .Object})
		_, _ = edit.insert_member(ov, nr, -1, "a", {kind = .Int, i = 42})
	}); ok {
		defer edit.destroy_commit_result(&cres)

		// ODF 1.2 §3.3 check: first local file header MUST be `mimetype`, STORE (method 0), extra len 0!
		testing.expect(t, len(cres.bytes) > 38 && string(cres.bytes[30:38]) == "mimetype", "entry 0 must be mimetype")
		method0 := u16(cres.bytes[8]) | (u16(cres.bytes[9]) << 8)
		extra0 := u16(cres.bytes[28]) | (u16(cres.bytes[29]) << 8)
		testing.expect_value(t, method0, u16(0))
		testing.expect_value(t, extra0, u16(0))

		// Untouched entries copied verbatim!
		orig_raw := parse_zip_entries_raw(ods_in)
		defer delete(orig_raw)
		new_raw := parse_zip_entries_raw(cres.bytes)
		defer delete(new_raw)
		testing.expect_value(t, string(new_raw["styles.xml"].raw_comp_bytes), string(orig_raw["styles.xml"].raw_comp_bytes))
		testing.expect_value(t, string(new_raw["meta.xml"].raw_comp_bytes), string(orig_raw["meta.xml"].raw_comp_bytes))
		testing.expect_value(t, string(new_raw["META-INF/manifest.xml"].raw_comp_bytes), string(orig_raw["META-INF/manifest.xml"].raw_comp_bytes))

		c_xml := inflate_raw_entry(new_raw["content.xml"])
		defer delete(c_xml)
		cs := string(c_xml)
		testing.expect(t, strings.contains(cs, `xmlns:of="urn:oasis:names:tc:opendocument:xmlns:of:1.2"`), cs)
		testing.expect(t, strings.contains(cs, `table:style-name="ce1" office:value-type="string"`), cs)
		testing.expect(t, strings.contains(cs, `<dc:creator>Ada</dc:creator><dc:date>2026-01-01</dc:date><text:p>updated note</text:p>`), cs)
		testing.expect(t, !strings.contains(cs, `table:formula="of:=A2*2"`), cs)
		testing.expect(t, strings.contains(cs, `<table:table-cell table:formula="of:=A2+1"><office:annotation><text:p>fresh comment</text:p></office:annotation></table:table-cell>`), cs)
		testing.expect(t, strings.contains(cs, `table:number-columns-spanned="2" office:value-type="string"><text:p>MERGED</text:p>`), cs)
		testing.expect(t, strings.contains(cs, `table:number-rows-repeated="9999"`), cs)
		testing.expect(t, len(cs) < 4096, "huge repeated blank rows must not be expanded")

		// Rebuild and verify full round-trip + delete comment!
		doc2, berr2 := sheet.build(cres.bytes, .Ods)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		testing.expect_value(t, tape.child_count(&doc2, tape.ROOT, doc2.nodes[tape.ROOT]), 3)

		if cres2, ok2 := testkit.run_edit(t, ods_ops(), cres.bytes, proc(t: ^testing.T, ov2: ^edit.Overlay, doc: ^tape.Document) {
			testing.expect_value(t, edit.del_fact(ov2, sheet_cell_handle(ov2, doc, 0, "d"), .Comment), nil)
		}); ok2 {
			defer edit.destroy_commit_result(&cres2)
			c_xml2 := zip_entry_xml(t, cres2.bytes, "content.xml")
			defer delete(c_xml2)
			testing.expect(t, !strings.contains(c_xml2, `fresh comment`), c_xml2)
			testing.expect(t, strings.contains(c_xml2, `table:formula="of:=A2+1"`), c_xml2)
		}
	}
}

@(test)
ods_review_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. ODS row deletion preceding a surviving hidden row emits `<table:table-row/>` placeholder
	//    instead of shifting the hidden row upward; strictly trailing deletes remove the element.
	{
		zb := make_ods_book(
			`<table:table table:name="S1">` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="2"><text:p>2</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:visibility="collapse"><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="99"><text:p>99</text:p></table:table-cell></table:table-row>` +
			`</table:table>`,
			with_manifest = true,
		)
		defer delete(zb)

		ctx := Sheet_Edit_Ctx{spec = .Ods, opts = {format = sheet.Sheet_Options{flags = {.Skip_Hidden_Rows}}}}
		// Delete visible row index 1 (physical row 3: "b"). Hidden row at physical row 4 ("h") must stay at row 4!
		if cres, ok := testkit.run_edit(t, sheet_ops(&ctx), zb, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			testing.expect_value(t, edit.del_element(ov, rh, 1), nil)
		}); ok {
			defer edit.destroy_commit_result(&cres)
			out_s := zip_entry_xml(t, cres.bytes, "content.xml")
			defer delete(out_s)
			testing.expect(t, strings.contains(out_s, `<table:table-row/><table:table-row table:visibility="collapse">`), out_s)

			// Verify reading back all rows sees physical row 4 preserved for "h".
			doc_all, berr_all := sheet.build(cres.bytes, .Ods, {format = sheet.Sheet_Options{no_header = true}})
			testing.expect_value(t, berr_all, nil)
			defer tape.destroy(&doc_all)
			testing.expect_value(t, tape.child_count(&doc_all, tape.ROOT, doc_all.nodes[tape.ROOT]), 4)
			r3_n, _ := tape.element(tape.Reader{doc = &doc_all}, tape.ROOT, 3)
			c0_n, _ := tape.element(tape.Reader{doc = &doc_all}, r3_n, 0)
			tbuf: [16]u8
			hv, _ := tape.node_text(&doc_all, doc_all.nodes[c0_n], tbuf[:])
			testing.expect_value(t, hv, "h")
		}
	}

	// 2. ODS attribute escaping (`\n` -> `&#10;`, `\t` -> `&#9;`) in `office:string-value` and `table:formula`,
	//    AND appending inside `<table:table-rows>...</table:table-rows>`, AND `table:visibility="visible"` overriding hidden style.
	{
		zb := make_ods_book(
			`<table:table table:name="S1"><table:table-rows>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:visibility="visible" table:style-name="ro_hid"><table:table-cell office:value-type="string"><text:p>old</text:p></table:table-cell></table:table-row>` +
			`</table:table-rows></table:table>`,
			auto_styles = `<style:style style:name="ro_hid" style:family="table-row"><style:table-row-properties style:display="false"/></style:style>`,
			with_manifest = true,
		)
		defer delete(zb)

		if cres, ok := testkit.run_edit(t, ods_ops(), zb, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			k0_h := sheet_cell_handle(ov, doc, 0, "k")
			testing.expect_value(t, edit.set(ov, k0_h, edit.val_string("line1\n\tline2")), nil)
			testing.expect_value(t, edit.set_fact(ov, k0_h, .Formula, {"=A1&\n\"\t\""}), nil)
			rh, _ := edit.ensure_root(ov)
			nr, _ := edit.insert_element(ov, rh, -1, {kind = .Object})
			_, _ = edit.insert_member(ov, nr, -1, "k", edit.val_string("appended"))
		}); ok {
			defer edit.destroy_commit_result(&cres)
			out_s := zip_entry_xml(t, cres.bytes, "content.xml")
			defer delete(out_s)
			testing.expect(t, strings.contains(out_s, `office:string-value="line1&#10;&#9;line2"`), out_s)
			testing.expect(t, strings.contains(out_s, `table:formula="of:=A1&amp;&#10;&quot;&#9;&quot;"`), out_s)
			// Appended row MUST appear BEFORE `</table:table-rows>`, not after!
			app_idx := strings.index(out_s, `<text:p>appended</text:p>`)
			close_idx := strings.index(out_s, `</table:table-rows>`)
			testing.expect(t, app_idx >= 0 && close_idx >= 0 && app_idx < close_idx, out_s)

			// Round-trip verifies XML 1.0 §3.3.3 attribute normalization preserves `\n` and `\t`.
			doc2, berr2 := sheet.build(cres.bytes, .Ods)
			testing.expect_value(t, berr2, nil)
			defer tape.destroy(&doc2)
			r0_2, _ := tape.element(tape.Reader{doc = &doc2}, tape.ROOT, 0)
			k0_2, _ := tape.member(tape.Reader{doc = &doc2}, r0_2, "k", .Last)
			found_f := false
			for f in tape.facts_of(&doc2, k0_2) {
				if f.kind == .Formula {
					testing.expect_value(t, string(tape.fact_body(&doc2, f)), "=A1&\n\"\t\"")
					found_f = true
				}
			}
			testing.expect(t, found_f, "formula with \\n and \\t must round-trip via &#10; / &#9;")
		}
	}

	// 3. ODS u64 wraparound & merge mem_limit guard in `ods_flush_row`.
	{
		// Huge `number-columns-repeated`, `number-rows-spanned`, `number-columns-spanned` (max u64).
		zb := make_ods_book(
			`<table:table table:name="S1"><table:table-row>` +
			`<table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell>` +
			`<table:table-cell table:number-columns-repeated="18446744073709551615" table:number-rows-spanned="18446744073709551615" table:number-columns-spanned="18446744073709551615" table:formula="of:=1+1" office:value-type="float" office:value="2"><text:p>2</text:p></table:table-cell>` +
			`</table:table-row></table:table>`,
			with_manifest = true,
		)
		defer delete(zb)

		// Tight memory budget must cleanly return `tape.Exceeded{kind = .Memory}` without u64 wraparound or OOM.
		doc, berr := sheet.build(zb, .Ods, {format = sheet.Sheet_Options{no_header = true}, budget = {memory = 4096}})
		if berr == nil {
			tape.destroy(&doc)
		}
		ex, is_ex := berr.(tape.Exceeded)
		testing.expect(t, is_ex && (ex.kind == .Memory || ex.kind == .Nodes), "huge repeated ODS merge/formula under tight memory must cleanly return tape.Exceeded")
	}

	// 4. ODS delete + append reusing the same physical `row_num` before a trailing surviving/hidden row
	//    must NOT emit a duplicate placeholder row or shift the trailing surviving/hidden row downward.
	when ODIN_TEST {
		Reuse_Case :: struct {
			cxml:       string,
			new_k:      string,
			new_v:      i64,
			want_r2_k:  string,
			want_r3_k:  string,
		}
		cases := [?]Reuse_Case{
			{
				// 4a. Trailing hidden row at physical row 4, deleting & appending at physical row 3.
				cxml = `<?xml version="1.0" encoding="UTF-8"?>` +
					`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
					`<office:body><office:spreadsheet><table:table table:name="S1">` +
					`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>` +
					`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row>` +
					`<table:table-row><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="2"><text:p>2</text:p></table:table-cell></table:table-row>` +
					`<table:table-row table:visibility="collapse"><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="99"><text:p>99</text:p></table:table-cell></table:table-row>` +
					`</table:table></office:spreadsheet></office:body></office:document-content>`,
				new_k = "new_b", new_v = 22, want_r2_k = "new_b", want_r3_k = "h",
			},
			{
				// 4b. Repeated-row span (physical rows 3..4) where row 3 is deleted & appended while row 4 survives.
				cxml = `<?xml version="1.0" encoding="UTF-8"?>` +
					`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
					`<office:body><office:spreadsheet><table:table table:name="S1">` +
					`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>` +
					`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row>` +
					`<table:table-row table:number-rows-repeated="2"><table:table-cell office:value-type="string"><text:p>rep</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="5"><text:p>5</text:p></table:table-cell></table:table-row>` +
					`</table:table></office:spreadsheet></office:body></office:document-content>`,
				new_k = "reused", new_v = 77, want_r2_k = "reused", want_r3_k = "rep",
			},
		}
		for rc in cases {
			patched, perr := sheet.test_ods_patch_delete_and_append_same_row(transmute([]u8)rc.cxml, 3, rc.new_k, rc.new_v)
			testing.expect_value(t, perr, nil)
			defer delete(patched)

			zb_p := make_ods_raw(patched, with_manifest = true)
			defer delete(zb_p)
			doc_p, berr_p := sheet.build(zb_p, .Ods, {format = sheet.Sheet_Options{no_header = true}})
			testing.expect_value(t, berr_p, nil)
			defer tape.destroy(&doc_p)
			testing.expect_value(t, tape.child_count(&doc_p, tape.ROOT, doc_p.nodes[tape.ROOT]), 4)
			r2_n, _ := tape.element(tape.Reader{doc = &doc_p}, tape.ROOT, 2)
			r2_c0, _ := tape.element(tape.Reader{doc = &doc_p}, r2_n, 0)
			r3_n, _ := tape.element(tape.Reader{doc = &doc_p}, tape.ROOT, 3)
			r3_c0, _ := tape.element(tape.Reader{doc = &doc_p}, r3_n, 0)
			tbuf: [16]u8
			v2, _ := tape.node_text(&doc_p, doc_p.nodes[r2_c0], tbuf[:])
			testing.expect_value(t, v2, rc.want_r2_k)
			v3, _ := tape.node_text(&doc_p, doc_p.nodes[r3_c0], tbuf[:])
			testing.expect_value(t, v3, rc.want_r3_k)
		}
	}

	// 5. Wide sheet (> 16 columns) exercises `col_map` O(1) header lookup in `plan_sheet_edits`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `<table:table table:name="Wide"><table:table-row>`)
		for ci in 0 ..< 20 {
			strings.write_string(&sb, `<table:table-cell office:value-type="string"><text:p>c`)
			strings.write_int(&sb, ci)
			strings.write_string(&sb, `</text:p></table:table-cell>`)
		}
		strings.write_string(&sb, `</table:table-row><table:table-row>`)
		for ci in 0 ..< 20 {
			strings.write_string(&sb, `<table:table-cell office:value-type="float" office:value="`)
			strings.write_int(&sb, ci)
			strings.write_string(&sb, `"><text:p>`)
			strings.write_int(&sb, ci)
			strings.write_string(&sb, `</text:p></table:table-cell>`)
		}
		strings.write_string(&sb, `</table:table-row></table:table>`)
		zb := make_ods_book(strings.to_string(sb), with_manifest = true)
		defer delete(zb)

		if cres, ok := testkit.run_edit(t, ods_ops(), zb, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			nr, _ := edit.insert_element(ov, rh, -1, {kind = .Object})
			_, _ = edit.insert_member(ov, nr, -1, "c0", edit.val_int(100))
			_, _ = edit.insert_member(ov, nr, -1, "c19", edit.val_int(999))
		}); ok {
			defer edit.destroy_commit_result(&cres)
			doc2, berr2 := sheet.build(cres.bytes, .Ods)
			testing.expect_value(t, berr2, nil)
			defer tape.destroy(&doc2)
			testing.expect_value(t, tape.child_count(&doc2, tape.ROOT, doc2.nodes[tape.ROOT]), 2)
			r1_n, _ := tape.element(tape.Reader{doc = &doc2}, tape.ROOT, 1)
			c19_n, p19 := tape.member(tape.Reader{doc = &doc2}, r1_n, "c19", .Last)
			testing.expect_value(t, p19, tape.Presence.Found)
			num19, exact19 := tape.node_number(&doc2, c19_n)
			testing.expect(t, exact19 && num19.kind == .Int && i64(num19.bits) == 999)
		}
	}

	// 6. G047-F01: `commit_document` error path must not leak `res.bytes` (verified by test runner tracking allocator).
	{
		zb := make_minimal_xlsx(`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c></row><row r="2"><c r="A2"><v>1</v></c></row></sheetData></worksheet>`)
		defer delete(zb)
		doc, berr := sheet.build(zb, .Xlsx)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("a")}, edit.val_int(2))
		d2, r2, cerr := sheet.commit_document(&ov, .Xlsx, {budget = {nodes = 1}})
		testing.expect(t, cerr != nil, "expected budget refusal on rebuild")
		if cerr == nil { tape.destroy(&d2); edit.destroy_commit_result(&r2) }
	}

	// 7. G075-F03: XLSX rename rewrites `<definedName>` body; ODS rename rewrites & delete drops `<table:named-range>`.
	{
		zb := make_xlsx_book(
			{{name = "S1", xml = `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c></row><row r="2"><c r="A2"><v>1</v></c></row></sheetData></worksheet>`}},
			wb_extra = `<definedNames><definedName name="R1">S1!$A$1:$A$2</definedName></definedNames>`,
		)
		defer delete(zb)
		ctx := Sheet_Edit_Ctx{spec = .Xlsx, opts = {format = sheet.Sheet_Options{all_sheets = true}}}
		if cres, ok := testkit.run_edit(t, sheet_ops(&ctx), zb, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			_ = edit.rename_member(ov, rh, "S1", "Renamed")
		}); ok {
			defer edit.destroy_commit_result(&cres)
			wb_s := zip_entry_xml(t, cres.bytes, "xl/workbook.xml")
			defer delete(wb_s)
			testing.expect(t, strings.contains(wb_s, `Renamed!$A$1:$A$2`), wb_s)
		}
		ods := make_ods_book(
			`<table:table table:name="S1"><table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row></table:table>` +
			`<table:table table:name="S2"><table:table-row><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="float" office:value="2"><text:p>2</text:p></table:table-cell></table:table-row></table:table>` +
			`<table:named-expressions><table:named-range table:name="NR1" table:cell-range-address="$S1.$A$1:$A$2"/><table:named-range table:name="NR2" table:cell-range-address="$S2.$A$1:$A$2"/></table:named-expressions>`,
			with_manifest = true,
		)
		defer delete(ods)
		octx := Sheet_Edit_Ctx{spec = .Ods, opts = {format = sheet.Sheet_Options{all_sheets = true}}}
		if cres, ok := testkit.run_edit(t, sheet_ops(&octx), ods, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			_ = edit.rename_member(ov, rh, "S1", "NewS1")
			_ = edit.del_member(ov, rh, "S2")
		}); ok {
			defer edit.destroy_commit_result(&cres)
			cs := zip_entry_xml(t, cres.bytes, "content.xml")
			defer delete(cs)
			testing.expect(t, strings.contains(cs, `$NewS1.$A$1:$A$2`) && !strings.contains(cs, `NR2`), cs)
		}
	}

	// 8. G047-F02: headerless append past XFD (16384) refuses with `.Bad_Position`.
	{
		ods := make_ods_book(`<table:table table:name="T"><table:table-row><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row></table:table>`, with_manifest = true)
		defer delete(ods)
		octx := Sheet_Edit_Ctx{spec = .Ods, opts = {format = sheet.Sheet_Options{no_header = true}}}
		testkit.expect_edit_refusal(t, sheet_ops(&octx), ods, proc(_: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			rh := sheet_row_handle(ov, doc, 0)
			for _ in 0 ..< 16384 {
				_, _ = edit.insert_element(ov, rh, -1, edit.val_int(1))
			}
		}, .Format_Impossible, .Bad_Position)
	}
}
