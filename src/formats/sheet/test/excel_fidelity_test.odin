package sheet_tests

import "base:intrinsics"
import "core:bytes"
import "core:compress"
import "core:compress/deflate"
import "core:hash"
import "core:strings"
import "core:testing"
import "stury:formats/sheet"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private = "file")
put_u16 :: proc(buf: ^[dynamic]u8, v: u16) {
	b: [2]u8
	intrinsics.unaligned_store((^u16le)(&b[0]), u16le(v))
	append(buf, ..b[:])
}

@(private = "file")
put_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	intrinsics.unaligned_store((^u32le)(&b[0]), u32le(v))
	append(buf, ..b[:])
}

@(private = "file")
put_u64 :: proc(buf: ^[dynamic]u8, v: u64) {
	b: [8]u8
	intrinsics.unaligned_store((^u64le)(&b[0]), u64le(v))
	append(buf, ..b[:])
}

@(private = "file")
Zip64_Input_Entry :: struct {
	name:      string,
	data:      []u8,
	compress:  bool,
	data_desc: bool, // emit bit-3 data descriptor with 0 sizes/crc in LFH
	mod_time:  u16,
	mod_date:  u16,
	ext_attrs: u32,
	extra_tag: u16,  // optional custom non-ZIP64 extra field tag
	extra_val: []u8,
	comment:   string,
}

@(private = "file")
build_zip64 :: proc(entries: []Zip64_Input_Entry, force_zip64: bool, comment := "", allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, allocator)
	Rec :: struct {
		name:      string,
		comment:   string,
		extra_tag: u16,
		extra_val: []u8,
		method:    u16,
		flags:     u16,
		mod_time:  u16,
		mod_date:  u16,
		ext_attrs: u32,
		crc:       u32,
		comp_sz:   u64,
		uncomp_sz: u64,
		loc_off:   u64,
	}
	recs := make([dynamic]Rec, allocator)
	defer delete(recs)
	comp_tmp := make([dynamic]u8, allocator)
	defer delete(comp_tmp)

	for e in entries {
		method := u16(0)
		body := e.data
		if e.compress {
			clear(&comp_tmp)
			_ = deflate.compress_raw_to_dynamic(&comp_tmp, e.data, allocator = allocator)
			method = 8
			body = comp_tmp[:]
		}
		crc := hash.crc32(e.data)
		flags := u16(8) if e.data_desc else u16(0)
		loc_off := u64(len(out))

		lfh_extra := make([dynamic]u8, allocator)
		defer delete(lfh_extra)
		if e.extra_tag != 0 {
			put_u16(&lfh_extra, e.extra_tag)
			put_u16(&lfh_extra, u16(len(e.extra_val)))
			append(&lfh_extra, ..e.extra_val)
		}
		if force_zip64 && !e.data_desc {
			put_u16(&lfh_extra, 0x0001)
			put_u16(&lfh_extra, 16)
			put_u64(&lfh_extra, u64(len(e.data)))
			put_u64(&lfh_extra, u64(len(body)))
		}

		put_u32(&out, 0x04034b50)
		put_u16(&out, 45 if force_zip64 else 20)
		put_u16(&out, flags)
		put_u16(&out, method)
		put_u16(&out, e.mod_time)
		put_u16(&out, e.mod_date)
		if e.data_desc {
			put_u32(&out, 0)
			put_u32(&out, 0)
			put_u32(&out, 0)
		} else {
			put_u32(&out, crc)
			put_u32(&out, 0xFFFFFFFF if force_zip64 else u32(len(body)))
			put_u32(&out, 0xFFFFFFFF if force_zip64 else u32(len(e.data)))
		}
		put_u16(&out, u16(len(e.name)))
		put_u16(&out, u16(len(lfh_extra)))
		append(&out, ..transmute([]u8)e.name)
		append(&out, ..lfh_extra[:])
		append(&out, ..body)
		if e.data_desc {
			put_u32(&out, 0x08074b50)
			put_u32(&out, crc)
			if force_zip64 {
				put_u64(&out, u64(len(body)))
				put_u64(&out, u64(len(e.data)))
			} else {
				put_u32(&out, u32(len(body)))
				put_u32(&out, u32(len(e.data)))
			}
		}

		append(&recs, Rec{
			name      = e.name,
			comment   = e.comment,
			extra_tag = e.extra_tag,
			extra_val = e.extra_val,
			method    = method,
			flags     = flags,
			mod_time  = e.mod_time,
			mod_date  = e.mod_date,
			ext_attrs = e.ext_attrs,
			crc       = crc,
			comp_sz   = u64(len(body)),
			uncomp_sz = u64(len(e.data)),
			loc_off   = loc_off,
		})
	}

	cd_start := u64(len(out))
	for r in recs {
		cd_extra := make([dynamic]u8, allocator)
		defer delete(cd_extra)
		if r.extra_tag != 0 {
			put_u16(&cd_extra, r.extra_tag)
			put_u16(&cd_extra, u16(len(r.extra_val)))
			append(&cd_extra, ..r.extra_val)
		}
		if force_zip64 {
			put_u16(&cd_extra, 0x0001)
			put_u16(&cd_extra, 24)
			put_u64(&cd_extra, r.uncomp_sz)
			put_u64(&cd_extra, r.comp_sz)
			put_u64(&cd_extra, r.loc_off)
		}
		put_u32(&out, 0x02014b50)
		put_u16(&out, 45 if force_zip64 else 20)
		put_u16(&out, 45 if force_zip64 else 20)
		put_u16(&out, r.flags)
		put_u16(&out, r.method)
		put_u16(&out, r.mod_time)
		put_u16(&out, r.mod_date)
		put_u32(&out, r.crc)
		put_u32(&out, 0xFFFFFFFF if force_zip64 else u32(r.comp_sz))
		put_u32(&out, 0xFFFFFFFF if force_zip64 else u32(r.uncomp_sz))
		put_u16(&out, u16(len(r.name)))
		put_u16(&out, u16(len(cd_extra)))
		put_u16(&out, u16(len(r.comment)))
		put_u16(&out, 0)
		put_u16(&out, 0)
		put_u32(&out, r.ext_attrs)
		put_u32(&out, 0xFFFFFFFF if force_zip64 else u32(r.loc_off))
		append(&out, ..transmute([]u8)r.name)
		append(&out, ..cd_extra[:])
		append(&out, ..transmute([]u8)r.comment)
	}
	cd_size := u64(len(out)) - cd_start

	if force_zip64 {
		eocd64_off := u64(len(out))
		put_u32(&out, 0x06064b50)
		put_u64(&out, 44)
		put_u16(&out, 45)
		put_u16(&out, 45)
		put_u32(&out, 0)
		put_u32(&out, 0)
		put_u64(&out, u64(len(recs)))
		put_u64(&out, u64(len(recs)))
		put_u64(&out, cd_size)
		put_u64(&out, cd_start)

		put_u32(&out, 0x07064b50)
		put_u32(&out, 0)
		put_u64(&out, eocd64_off)
		put_u32(&out, 1)
	}

	put_u32(&out, 0x06054b50)
	put_u16(&out, 0)
	put_u16(&out, 0)
	put_u16(&out, 0xFFFF if force_zip64 else u16(len(recs)))
	put_u16(&out, 0xFFFF if force_zip64 else u16(len(recs)))
	put_u32(&out, 0xFFFFFFFF if force_zip64 else u32(cd_size))
	put_u32(&out, 0xFFFFFFFF if force_zip64 else u32(cd_start))
	put_u16(&out, u16(len(comment)))
	append(&out, ..transmute([]u8)comment)
	return out[:]
}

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

	entries := [?]Zip64_Input_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = false, data_desc = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true, data_desc = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, compress = true},
	}
	z64 := build_zip64(entries[:], true, "zip64-test")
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
	testing.expect_value(t, qv.kind, sheet.Number_Kind.Int)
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

	entries := [?]Zip64_Input_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, compress = true},
		{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)ws_rels, compress = true},
		{name = "xl/tables/table1.xml", data = transmute([]u8)tbl, compress = true},
		{name = "xl/comments1.xml", data = transmute([]u8)cmt, compress = true},
		{name = "xl/threadedComments/threadedComment1.xml", data = transmute([]u8)tcmt, compress = true},
		{name = "xl/calcChain.xml", data = transmute([]u8)cc, compress = true},
		{name = "xl/pivotCache/pivotCacheDefinition1.xml", data = transmute([]u8)pc, compress = true},
		{name = "xl/vbaProject.bin", data = vba, compress = false},
	}
	return build_zip64(entries[:], false, "", allocator)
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
	dr := tape.Reader{doc = &ddoc}
	dn_rows, _, _ := tape.length(dr, tape.ROOT, context.allocator)
	testing.expect_value(t, dn_rows, 2)
}

// Helper to inspect raw ZIP entries (compressed bytes, CRC32, flags, timestamps, attrs, extra, comment).
@(private = "file")
Raw_Parsed_Entry :: struct {
	name:           string,
	method:         u16,
	flags:          u16,
	lfh_flags:      u16,
	mod_time:       u16,
	mod_date:       u16,
	crc32:          u32,
	ext_attrs:      u32,
	raw_comp_bytes: []u8,
	uncomp_size:    u64,
	lfh_extra:      []u8,
	cd_extra:       []u8,
	comment:        string,
}

@(private = "file")
rd16 :: proc(b: []u8, off: int) -> u16 {
	return u16(intrinsics.unaligned_load((^u16le)(raw_data(b)[off:])))
}

@(private = "file")
rd32 :: proc(b: []u8, off: int) -> u32 {
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(b)[off:])))
}

@(private = "file")
parse_zip_entries_raw :: proc(src: []u8, allocator := context.allocator) -> map[string]Raw_Parsed_Entry {
	res := make(map[string]Raw_Parsed_Entry, 16, allocator)
	eocd := -1
	for p := len(src) - 22; p >= 0; p -= 1 {
		if rd32(src, p) == 0x06054b50 && int(rd16(src, p + 20)) == len(src) - p - 22 {
			eocd = p
			break
		}
	}
	if eocd < 0 { return res }
	n_entries := int(rd16(src, eocd + 10))
	cd_pos := int(rd32(src, eocd + 16))
	for _ in 0 ..< n_entries {
		flags := rd16(src, cd_pos + 8)
		method := rd16(src, cd_pos + 10)
		mod_time := rd16(src, cd_pos + 12)
		mod_date := rd16(src, cd_pos + 14)
		crc := rd32(src, cd_pos + 16)
		comp_sz := int(rd32(src, cd_pos + 20))
		uncomp_sz := u64(rd32(src, cd_pos + 24))
		nlen := int(rd16(src, cd_pos + 28))
		elen := int(rd16(src, cd_pos + 30))
		clen := int(rd16(src, cd_pos + 32))
		ext_attrs := rd32(src, cd_pos + 38)
		loff := int(rd32(src, cd_pos + 42))

		name := string(src[cd_pos + 46:][:nlen])
		cd_extra := src[cd_pos + 46 + nlen:][:elen]
		comment := string(src[cd_pos + 46 + nlen + elen:][:clen])

		lfh_flags := rd16(src, loff + 6)
		lfh_nlen := int(rd16(src, loff + 26))
		lfh_elen := int(rd16(src, loff + 28))
		lfh_extra := src[loff + 30 + lfh_nlen:][:lfh_elen]
		data_off := loff + 30 + lfh_nlen + lfh_elen
		raw_comp := src[data_off:][:comp_sz]

		res[name] = Raw_Parsed_Entry{
			name           = name,
			method         = method,
			flags          = flags,
			lfh_flags      = lfh_flags,
			mod_time       = mod_time,
			mod_date       = mod_date,
			crc32          = crc,
			ext_attrs      = ext_attrs,
			raw_comp_bytes = raw_comp,
			uncomp_size    = uncomp_sz,
			lfh_extra      = lfh_extra,
			cd_extra       = cd_extra,
			comment        = comment,
		}
		cd_pos += 46 + nlen + elen + clen
	}
	return res
}

@(private = "file")
inflate_raw_entry :: proc(e: Raw_Parsed_Entry, allocator := context.allocator) -> []u8 {
	if e.method == 0 {
		out := make([]u8, len(e.raw_comp_bytes), allocator)
		copy(out, e.raw_comp_bytes)
		return out
	}
	buf := make([dynamic]u8, allocator)
	inp := e.raw_comp_bytes
	zctx := compress.init_context_from_slice(&inp, output = &buf)
	_ = deflate.decompress_raw_from_context(&zctx, expected_output_size = int(e.uncomp_size), allocator = allocator)
	return buf[:]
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

	entries := [?]Zip64_Input_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true},
		{name = "xl/styles.xml", data = transmute([]u8)styles, compress = true, data_desc = true, mod_time = 0x5234, mod_date = 0x5A21, ext_attrs = 0x81A40000, extra_tag = 0x5455, extra_val = custom_extra, comment = "keep-style"},
		{name = "xl/sharedStrings.xml", data = transmute([]u8)sst, compress = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws1, compress = true},
		{name = "xl/worksheets/sheet2.xml", data = transmute([]u8)ws2, compress = true},
		{name = "xl/calcChain.xml", data = transmute([]u8)cc, compress = true},
		{name = "xl/pivotCache/pivotCacheDefinition1.xml", data = transmute([]u8)pc_def, compress = true},
		{name = "xl/pivotCache/pivotCacheRecords1.xml", data = transmute([]u8)pc_rec, compress = true},
		{name = "xl/charts/chart1.xml", data = transmute([]u8)chart, compress = true},
		{name = "xl/vbaProject.bin", data = vba, compress = false},
	}
	orig_zip := build_zip64(entries[:], false, "archive-note")
	defer delete(orig_zip)

	doc, berr := sheet.build(orig_zip, .Xlsx)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), nil)
	defer edit.destroy(&ov)

	// Edit row 0: item -> "apple" (plain string), qty -> 99 (keep s="2"), note -> null (unstyled removed).
	// Also append row 2 with item="cherry", qty=12, when="2026-03-04" (tagged local-date -> inherits s="1" from row above!).
	root_h, rerr := edit.ensure_root(&ov)
	testing.expect_value(t, rerr, nil)
	_, e1 := edit.set_path(&ov, {tape.Index(0), tape.Name("item")}, {kind = .String, text = "apple"})
	testing.expect_value(t, e1, nil)
	_, e2 := edit.set_path(&ov, {tape.Index(0), tape.Name("qty")}, {kind = .Int, i = 99})
	testing.expect_value(t, e2, nil)
	_, e3 := edit.set_path(&ov, {tape.Index(0), tape.Name("note")}, {kind = .Null})
	testing.expect_value(t, e3, nil)

	new_row_h, nrerr := edit.insert_element(&ov, root_h, -1, {kind = .Object})
	testing.expect_value(t, nrerr, nil)
	_, im1 := edit.insert_member(&ov, new_row_h, -1, "item", {kind = .String, text = "cherry"})
	testing.expect_value(t, im1, nil)
	_, im2 := edit.insert_member(&ov, new_row_h, -1, "qty", {kind = .Int, i = 12})
	testing.expect_value(t, im2, nil)
	v_when, im3 := edit.insert_member(&ov, new_row_h, -1, "when", {kind = .String, text = "2026-03-04"})
	testing.expect_value(t, im3, nil)
	testing.expect_value(t, edit.set_fact(&ov, v_when, .Tag, {"date-local"}), nil)

	cres, cerr := sheet.commit(&ov, .Xlsx)
	testing.expect_value(t, cerr, nil)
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
	rels_xml := inflate_raw_entry(new_map["xl/_rels/workbook.xml.rels"])
	defer delete(rels_xml)
	testing.expect(t, !strings.contains(string(rels_xml), "calcChain"), "calcChain rel must be removed")
	ct_xml := inflate_raw_entry(new_map["[Content_Types].xml"])
	defer delete(ct_xml)
	testing.expect(t, !strings.contains(string(ct_xml), "calcChain"), "calcChain Content_Types override must be removed")

	// Verify `fullCalcOnLoad="1"` and `refreshOnLoad="1"`.
	wb_xml := inflate_raw_entry(new_map["xl/workbook.xml"])
	defer delete(wb_xml)
	testing.expect(t, strings.contains(string(wb_xml), `fullCalcOnLoad="1"`), string(wb_xml))
	pc_xml := inflate_raw_entry(new_map["xl/pivotCache/pivotCacheDefinition1.xml"])
	defer delete(pc_xml)
	testing.expect(t, strings.contains(string(pc_xml), `refreshOnLoad="1"`), string(pc_xml))

	// Verify rich-text `<si>` in `sharedStrings.xml` untouched and plain "apple" appended as new index 2!
	sst_xml := inflate_raw_entry(new_map["xl/sharedStrings.xml"])
	defer delete(sst_xml)
	testing.expect(t, strings.contains(string(sst_xml), `<si><r><rPr><b/></rPr><t>apple</t></r></si>`), string(sst_xml))
	testing.expect(t, strings.contains(string(sst_xml), `<si><t>apple</t></si>`), string(sst_xml))
	testing.expect(t, strings.contains(string(sst_xml), `<si><t>cherry</t></si>`), string(sst_xml))
	testing.expect(t, strings.contains(string(sst_xml), `uniqueCount="4"`), string(sst_xml))

	// Verify untouched row 3 and preserved style `s="2"` + updated `<dimension ref="A1:D4"/>` in `sheet1.xml`.
	ws1_xml := inflate_raw_entry(new_map["xl/worksheets/sheet1.xml"])
	defer delete(ws1_xml)
	ws1_s := string(ws1_xml)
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

	doc, berr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{sheet = "Sales!B2:E4", selector = .Range}})
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	// 1. Regular formula cell E4 refuses without `overwrite_formulas`, succeeds with `overwrite_formulas = true`.
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		_, se := edit.set_path(&ov, {tape.Index(1), tape.Name("err")}, {kind = .Int, i = 777})
		testing.expect_value(t, se, nil)

		_, cerr := sheet.commit(&ov, .Xlsx)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Formula_Cell && ref.group == .Formula_Protected, "expected Formula_Cell refusal")

		cres, cerr2 := sheet.commit(&ov, .Xlsx, {overwrite_formulas = true})
		testing.expect_value(t, cerr2, nil)
		defer edit.destroy_commit_result(&cres)

		doc2, berr2 := sheet.build(cres.bytes, .Xlsx, {format = sheet.Sheet_Options{sheet = "Sales!B2:E4", selector = .Range}})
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
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		_, se := edit.set_path(&ov, {tape.Index(1), tape.Name("total")}, {kind = .Int, i = 123})
		testing.expect_value(t, se, nil)

		_, cerr := sheet.commit(&ov, .Xlsx)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Formula_Cell && ref.group == .Formula_Protected, "expected Formula_Cell refusal on slave")

		cres, cerr2 := sheet.commit(&ov, .Xlsx, {overwrite_formulas = true})
		testing.expect_value(t, cerr2, nil)
		defer edit.destroy_commit_result(&cres)
	}

	// 3. Shared-formula MASTER D3 is ALWAYS refused (`Format_Impossible`), even under `overwrite_formulas = true`!
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		_, se := edit.set_path(&ov, {tape.Index(0), tape.Name("total")}, {kind = .Int, i = 999})
		testing.expect_value(t, se, nil)

		_, cerr := sheet.commit(&ov, .Xlsx, {overwrite_formulas = true})
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.group == .Format_Impossible, "shared-formula master must always refuse Format_Impossible")
	}
}

@(test)
phase3_table_append_1904_dates_and_clone :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Excel Table (totalsRowCount=0) edit & append expands `ref` on `<table>` and `<autoFilter>`,
	//    plus 1904 date epoch serialization and `t="d"` ISO fallback on unstyled column.
	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>` +
		`<Override PartName="/xl/tables/table1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<workbookPr date1904="1"/>` +
		`<sheets><sheet name="Orders" sheetId="1" r:id="rId1"/></sheets></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>` +
		`</Relationships>`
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

	entries := [?]Zip64_Input_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, compress = true},
		{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)ws_rels, compress = true},
		{name = "xl/styles.xml", data = transmute([]u8)styles, compress = true},
		{name = "xl/tables/table1.xml", data = transmute([]u8)tbl, compress = true},
	}
	zb := build_zip64(entries[:], false)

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
	parsed := parse_zip_entries_raw(doc2.ext.sheet.archive)
	defer delete(parsed)
	tbl_xml := inflate_raw_entry(parsed["xl/tables/table1.xml"])
	defer delete(tbl_xml)
	testing.expect(t, strings.contains(string(tbl_xml), `ref="B2:D4"`), string(tbl_xml))
	testing.expect(t, strings.contains(string(tbl_xml), `<autoFilter ref="B2:D4"/>`), string(tbl_xml))
	ws_xml := inflate_raw_entry(parsed["xl/worksheets/sheet1.xml"])
	defer delete(ws_xml)
	testing.expect(t, strings.contains(string(ws_xml), `<c r="D3" t="d"><v>2026-06-20</v></c>`), string(ws_xml))
}

@(test)
phase3_bounded_refusals_and_trailing_delete :: proc(t: ^testing.T) {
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
		`<sheets><sheet name="S1" sheetId="1" r:id="rId1"/></sheets></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`</Relationships>`
	ws := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:B4"/><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c><c r="B1" t="inlineStr"><is><t>v</t></is></c></row>` +
		`<row r="2"><c r="A2" t="inlineStr"><is><t>a</t></is></c><c r="B2"><v>1</v></c></row>` +
		`<row r="3"><c r="A3" t="inlineStr"><is><t>b</t></is></c><c r="B3"><v>2</v></c></row>` +
		`<row r="4"><c r="A4" t="inlineStr"><is><t>c</t></is></c><c r="B4"><v>3</v></c></row>` +
		`</sheetData></worksheet>`
	entries := [?]Zip64_Input_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, compress = true},
	}
	zb := build_zip64(entries[:], false)
	defer delete(zb)

	doc, berr := sheet.build(zb, .Xlsx)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	// 1. Mid-sheet row delete (row 0) -> refused (.Bad_Order).
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_element(&ov, rh, 0), nil)
		_, cerr := sheet.commit(&ov, .Xlsx)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Order, "mid-sheet delete must refuse")
	}

	// 2. Adding a new column key -> refused (.Bad_Name).
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		_, se := edit.set_path(&ov, {tape.Index(0), tape.Name("extra_col")}, {kind = .Int, i = 9})
		testing.expect_value(t, se, nil)
		_, cerr := sheet.commit(&ov, .Xlsx)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Name, "adding column must refuse")
	}

	// 3. Trailing row delete (row 2 -> physical row 4) -> succeeds and updates dimension to `A1:B3`!
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_element(&ov, rh, 2), nil)
		cres, cerr := sheet.commit(&ov, .Xlsx)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		ws_xml := inflate_raw_entry(parsed["xl/worksheets/sheet1.xml"])
		defer delete(ws_xml)
		testing.expect(t, strings.contains(string(ws_xml), `ref="A1:B3"`), string(ws_xml))
		testing.expect(t, !strings.contains(string(ws_xml), `r="4"`), string(ws_xml))
	}
}

@(test)
phase3_all_sheets_edit_and_sheet_structure_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<sheets><sheet name="Users" sheetId="1" r:id="rId1"/><sheet name="Orders" sheetId="2" r:id="rId2"/></sheets></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>` +
		`</Relationships>`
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
	entries := [?]Zip64_Input_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws1, compress = true},
		{name = "xl/worksheets/sheet2.xml", data = transmute([]u8)ws2, compress = true},
	}
	zb := build_zip64(entries[:], false)
	defer delete(zb)

	doc, berr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{all_sheets = true}})
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	// 1. Edit Users[0].age while leaving Orders untouched -> sheet2.xml raw compressed bytes stay identical.
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		_, se := edit.set_path(&ov, {tape.Name("Users"), tape.Index(0), tape.Name("age")}, {kind = .Int, i = 37})
		testing.expect_value(t, se, nil)

		cres, cerr := sheet.commit(&ov, .Xlsx)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		orig_map := parse_zip_entries_raw(zb)
		defer delete(orig_map)
		new_map := parse_zip_entries_raw(cres.bytes)
		defer delete(new_map)
		testing.expect(t, bytes.equal(orig_map["xl/worksheets/sheet2.xml"].raw_comp_bytes, new_map["xl/worksheets/sheet2.xml"].raw_comp_bytes), "untouched sheet2.xml must keep identical compressed bytes")

		doc2, berr2 := sheet.build(cres.bytes, .Xlsx, {format = sheet.Sheet_Options{all_sheets = true}})
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		r2 := tape.Reader{doc = &doc2}
		u_n, _ := tape.member(r2, tape.ROOT, "Users")
		u0, _ := tape.element(r2, u_n, 0)
		age_n, _ := tape.member(r2, u0, "age")
		nv, nok := tape.node_number(&doc2, age_n)
		testing.expect(t, nok && i64(nv.bits) == 37)
	}

	// 2. Adding a sheet is refused.
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, ie := edit.insert_member(&ov, rh, -1, "Extra", {kind = .Array})
		testing.expect_value(t, ie, nil)
		_, cerr := sheet.commit(&ov, .Xlsx)
		_, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref, "adding a sheet must refuse")
	}

	// 3. Deleting a sheet is refused.
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_member(&ov, rh, "Orders"), nil)
		_, cerr := sheet.commit(&ov, .Xlsx)
		_, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref, "deleting a sheet must refuse")
	}
}

@(private = "file")
make_minimal_xlsx :: proc(ws: string, styles := "", sst := "", wb_extra := "", extra_entries: []Zip64_Input_Entry = nil) -> []u8 {
	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`</Types>`
	wb := strings.concatenate({
		`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>`,
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">`,
		`<sheets><sheet name="S1" sheetId="1" r:id="rId1"/></sheets>`,
		wb_extra,
		`</workbook>`,
	}, context.temp_allocator)
	rels_sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&rels_sb, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">`)
	strings.write_string(&rels_sb, `<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>`)
	if len(styles) > 0 {
		strings.write_string(&rels_sb, `<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>`)
	}
	if len(sst) > 0 {
		strings.write_string(&rels_sb, `<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>`)
	}
	strings.write_string(&rels_sb, `</Relationships>`)
	rels := strings.to_string(rels_sb)

	list := make([dynamic]Zip64_Input_Entry, context.temp_allocator)
	append(&list, Zip64_Input_Entry{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true})
	append(&list, Zip64_Input_Entry{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true})
	append(&list, Zip64_Input_Entry{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true})
	append(&list, Zip64_Input_Entry{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, compress = true})
	if len(styles) > 0 {
		append(&list, Zip64_Input_Entry{name = "xl/styles.xml", data = transmute([]u8)styles, compress = true})
	}
	if len(sst) > 0 {
		append(&list, Zip64_Input_Entry{name = "xl/sharedStrings.xml", data = transmute([]u8)sst, compress = true})
	}
	for ee in extra_entries {
		append(&list, ee)
	}
	return build_zip64(list[:], false)
}

@(test)
review_duplicate_non_monotonic_rows_and_array_formula_slaves :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Duplicate `<row r="2">` with formula facts must fail cleanly with Bad_Workbook (no heap overflow).
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row>` +
			`<row r="2"><c r="A2"><f>1+2</f><v>3</v></c></row>` +
			`<row r="2"><c r="A2"><v>4</v></c></row>` +
			`</sheetData></worksheet>`
		zb := make_minimal_xlsx(ws)
		defer delete(zb)
		_, berr := sheet.build(zb, .Xlsx)
		_, is_flt := berr.(tape.Fault)
		testing.expect(t, is_flt, "duplicate row r must fail Fault")
	}

	// 2. Non-monotonic `<row r="3">` followed by `<row r="2">` must fail Fault.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row>` +
			`<row r="3"><c r="A3"><v>3</v></c></row>` +
			`<row r="2"><c r="A2"><v>2</v></c></row>` +
			`</sheetData></worksheet>`
		zb := make_minimal_xlsx(ws)
		defer delete(zb)
		_, berr := sheet.build(zb, .Xlsx)
		_, is_flt := berr.(tape.Fault)
		testing.expect(t, is_flt, "non-monotonic row r must fail Fault")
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
		doc, berr := sheet.build(zb, .Xlsx)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		_, se := edit.set_path(&ov, {tape.Index(1), tape.Name("y")}, {kind = .Int, i = 99})
		testing.expect_value(t, se, nil)

		_, cerr := sheet.commit(&ov, .Xlsx)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Invalid_Result && ref.group == .Format_Impossible, "CSE array slave cell must unconditionally refuse .Invalid_Result")

		_, cerr2 := sheet.commit(&ov, .Xlsx, {overwrite_formulas = true})
		ref2, is_ref2 := cerr2.(edit.Refusal)
		testing.expect(t, is_ref2 && ref2.kind == .Invalid_Result && ref2.group == .Format_Impossible, "CSE array slave cell must refuse even with --overwrite-formulas")
	}

	// 5. Out-of-range `Sheet_Selector` rejected by `options_refused`.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData/></worksheet>`
		zb := make_minimal_xlsx(ws)
		defer delete(zb)
		_, berr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{selector = sheet.Sheet_Selector(99)}})
		bo, is_bo := berr.(tape.Bad_Option)
		testing.expect(t, is_bo && bo.option == "format", "invalid Sheet_Selector must return Bad_Option{format}")
	}
}

@(test)
review_archive_ownership_and_commit_document_options :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<sheets><sheet name="Hidden" sheetId="1" state="hidden" r:id="rId1"/><sheet name="Visible" sheetId="2" r:id="rId2"/></sheets></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>` +
		`</Relationships>`
	ws1 := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>h</t></is></c></row><row r="2"><c r="A2"><v>1</v></c></row></sheetData></worksheet>`
	ws2 := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row><row r="2"><c r="A2"><v>10</v></c></row></sheetData></worksheet>`
	entries := [?]Zip64_Input_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws1, compress = true},
		{name = "xl/worksheets/sheet2.xml", data = transmute([]u8)ws2, compress = true},
	}
	zb := build_zip64(entries[:], false)
	defer delete(zb)

	// 1. Cloning a borrowed-archive doc keeps `.Borrowed` (no unnecessary copy).
	doc, berr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{flags = {.Skip_Hidden_Sheets}}})
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)
	testing.expect_value(t, doc.ext.sheet.archive_mode, tape.Sheet_Archive_Mode.Borrowed)
	cloned, clerr := tape.clone_document(&doc)
	testing.expect_value(t, clerr, nil)
	defer tape.destroy(&cloned)
	testing.expect_value(t, cloned.ext.sheet.archive_mode, tape.Sheet_Archive_Mode.Borrowed)

	// 2. `commit_document(own_src = false)` clears `d.ext.sheet.archive` so freeing `cres` leaves no dangling pointer,
	//    AND round-trips `.Skip_Hidden_Sheets` so `Visible` (not `Hidden`) is rebuilt!
	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), nil)
	defer edit.destroy(&ov)
	_, se := edit.set_path(&ov, {tape.Index(0), tape.Name("v")}, {kind = .Int, i = 77})
	testing.expect_value(t, se, nil)

	doc2, cres, cerr := sheet.commit_document(&ov, .Xlsx, {own_src = false})
	testing.expect_value(t, cerr, nil)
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

	// 1. Trailing styled empty placeholder `<row r="3">` -> append merges into `<row r="3">`, preserving `s="1"`/`s="2"` with NO duplicate `<row r="3">`.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:B3"/><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c><c r="B1" t="inlineStr"><is><t>v</t></is></c></row>` +
			`<row r="2"><c r="A2" t="inlineStr"><is><t>a</t></is></c><c r="B2"><v>1</v></c></row>` +
			`<row r="3" spans="1:2"><c r="A3" s="1"/><c r="B3" s="2"/></row>` +
			`</sheetData></worksheet>`
		zb := make_minimal_xlsx(ws, styles = styles)
		defer delete(zb)
		doc, berr := sheet.build(zb, .Xlsx)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		nr, _ := edit.insert_element(&ov, rh, -1, {kind = .Object})
		_, _ = edit.insert_member(&ov, nr, -1, "k", {kind = .String, text = "b"})
		_, _ = edit.insert_member(&ov, nr, -1, "v", {kind = .Int, i = 2})

		cres, cerr := sheet.commit(&ov, .Xlsx)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		ws_xml := inflate_raw_entry(parsed["xl/worksheets/sheet1.xml"])
		defer delete(ws_xml)
		ws_s := string(ws_xml)
		testing.expect_value(t, strings.count(ws_s, `<row r="3"`), 1)
		testing.expect(t, strings.contains(ws_s, `r="A3" s="1"`), ws_s)
		testing.expect(t, strings.contains(ws_s, `r="B3" s="2"><v>2</v>`), ws_s)

		doc2, berr2 := sheet.build(cres.bytes, .Xlsx)
		testing.expect_value(t, berr2, nil)
		tape.destroy(&doc2)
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
		doc, berr := sheet.build(zb, .Xlsx)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		nr, _ := edit.insert_element(&ov, rh, -1, {kind = .Object})
		_, _ = edit.insert_member(&ov, nr, -1, "k", {kind = .String, text = "b"})
		_, _ = edit.insert_member(&ov, nr, -1, "v", {kind = .Int, i = 2})

		_, cerr := sheet.commit(&ov, .Xlsx)
		_, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref, "append onto uncached formula row must refuse")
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
		extra := [?]Zip64_Input_Entry{
			{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)ws_rels, compress = true},
			{name = "xl/tables/table1.xml", data = transmute([]u8)tbl, compress = true},
		}
		zb := make_minimal_xlsx(ws, extra_entries = extra[:])
		defer delete(zb)

		doc, berr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{sheet = "EmptyTbl", selector = .Table}})
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		nr, _ := edit.insert_element(&ov, rh, -1, {kind = .Object})
		_, _ = edit.insert_member(&ov, nr, -1, "id", {kind = .Int, i = 1})
		_, _ = edit.insert_member(&ov, nr, -1, "name", {kind = .String, text = "first"})

		cres, cerr := sheet.commit(&ov, .Xlsx)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		ws_xml := inflate_raw_entry(parsed["xl/worksheets/sheet1.xml"])
		defer delete(ws_xml)
		ws_s := string(ws_xml)
		testing.expect_value(t, strings.count(ws_s, `<row r="3"`), 1)
		testing.expect(t, strings.contains(ws_s, `side-note`), ws_s)
		tbl_xml := inflate_raw_entry(parsed["xl/tables/table1.xml"])
		defer delete(tbl_xml)
		testing.expect(t, strings.contains(string(tbl_xml), `ref="B2:C3"`), string(tbl_xml))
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

		doc, berr := sheet.build(zb, .Xlsx)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		// Clear A2 (index 0, "a") -> null; set A5 (index 1, "a") -> "" (should dedupe against `<si><t/></si>` index 0!).
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("a")}, {kind = .Null})
		_, _ = edit.set_path(&ov, {tape.Index(1), tape.Name("a")}, {kind = .String, text = ""})

		cres, cerr := sheet.commit(&ov, .Xlsx)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		ws_xml := inflate_raw_entry(parsed["xl/worksheets/sheet1.xml"])
		defer delete(ws_xml)
		testing.expect(t, strings.contains(string(ws_xml), `<c r="A2"/>`), string(ws_xml))
		sst_xml := inflate_raw_entry(parsed["xl/sharedStrings.xml"])
		defer delete(sst_xml)
		testing.expect(t, strings.contains(string(sst_xml), `uniqueCount="1"`), string(sst_xml))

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

	// 2. Headerless row delete+append replacement at same slot (no overlapping splice) + duplicate key refusal in headed mode.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c><c r="B1" t="inlineStr"><is><t>v</t></is></c></row>` +
			`<row r="2"><c r="A2"><v>10</v></c><c r="B2"><v>20</v></c></row>` +
			`</sheetData></worksheet>`
		zb := make_minimal_xlsx(ws)
		defer delete(zb)

		// Headerless: delete index 1 and append replacement 77 at index 1!
		doc_nh, berr := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{no_header = true, flags = {.Skip_Hidden_Cols}}})
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc_nh)
		ov_nh: edit.Overlay
		testing.expect_value(t, edit.init(&ov_nh, &doc_nh), nil)
		defer edit.destroy(&ov_nh)
		row1_n, _ := tape.element(tape.Reader{doc = &doc_nh}, tape.ROOT, 1)
		row1_h, _ := edit.handle_for_base(&ov_nh, row1_n)
		testing.expect_value(t, edit.del_element(&ov_nh, row1_h, 1), nil)
		_, _ = edit.insert_element(&ov_nh, row1_h, -1, {kind = .Int, i = 77})
		cres, cerr := sheet.commit(&ov_nh, .Xlsx)
		testing.expect_value(t, cerr, nil)
		edit.destroy_commit_result(&cres)

		// Headed: duplicate column key on existing row -> Bad_Name refusal!
		doc_h, berr2 := sheet.build(zb, .Xlsx)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc_h)
		ov_h: edit.Overlay
		testing.expect_value(t, edit.init(&ov_h, &doc_h), nil)
		defer edit.destroy(&ov_h)
		row0_n, _ := tape.element(tape.Reader{doc = &doc_h}, tape.ROOT, 0)
		row0_h, _ := edit.handle_for_base(&ov_h, row0_n)
		_, _ = edit.insert_member(&ov_h, row0_h, -1, "k", {kind = .Int, i = 1})
		_, cerr2 := sheet.commit(&ov_h, .Xlsx)
		ref2, is_ref2 := cerr2.(edit.Refusal)
		testing.expect(t, is_ref2 && ref2.kind == .Bad_Name, "duplicate column in headed row must refuse Bad_Name")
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
	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>` +
		`<Override PartName="/xl/CalcChain.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.calcChain+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<sheets><sheet name="S1" sheetId="1" r:id="rId1"/></sheets><pivotCaches/><extLst/></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>` +
		`<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/calcChain" Target="calcChain.xml"/>` +
		`</Relationships>`
	ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:C2"/><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>d</t></is></c><c r="B1" t="inlineStr"><is><t>tm</t></is></c><c r="C1" t="inlineStr"><is><t>el</t></is></c></row>` +
		`<row r="2"><c r="A2" s="1"><v>45658</v></c><c r="B2" s="1"><v>45658</v></c><c r="C2" s="2"><v>0.5</v></c></row>` +
		`</sheetData></worksheet>`
	cc := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><calcChain xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>`
	entries := [?]Zip64_Input_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true},
		{name = "xl/styles.xml", data = transmute([]u8)styles, compress = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, compress = true},
		{name = "xl/CalcChain.xml", data = transmute([]u8)cc, compress = true},
	}
	zb := build_zip64(entries[:], false)
	defer delete(zb)

	doc, berr := sheet.build(zb, .Xlsx)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), nil)
	defer edit.destroy(&ov)
	rh, _ := edit.ensure_root(&ov)

	// Append TWO rows:
	// - col `d`: `date-local` should inherit `s="1"` on BOTH row 3 AND row 4!
	// - col `tm`: `time-local` must NOT inherit `.Date` `s="1"` -> falls back to `t="d"`!
	// - col `el`: `time-local` must NOT inherit `.Elapsed` `s="2"` -> falls back to `t="d"`!
	for d_iso in ([2]string{"2026-03-04", "2026-03-05"}) {
		nr, _ := edit.insert_element(&ov, rh, -1, {kind = .Object})
		vd, _ := edit.insert_member(&ov, nr, -1, "d", {kind = .String, text = d_iso})
		_ = edit.set_fact(&ov, vd, .Tag, {"date-local"})
		vt, _ := edit.insert_member(&ov, nr, -1, "tm", {kind = .String, text = "09:30:00"})
		_ = edit.set_fact(&ov, vt, .Tag, {"time-local"})
		ve, _ := edit.insert_member(&ov, nr, -1, "el", {kind = .String, text = "09:30:00"})
		_ = edit.set_fact(&ov, ve, .Tag, {"time-local"})
	}

	cres, cerr := sheet.commit(&ov, .Xlsx)
	testing.expect_value(t, cerr, nil)
	defer edit.destroy_commit_result(&cres)

	parsed := parse_zip_entries_raw(cres.bytes)
	defer delete(parsed)

	// 1. Mixed-case `xl/CalcChain.xml` dropped from ZIP!
	_, has_cc := parsed["xl/CalcChain.xml"]
	testing.expect(t, !has_cc, "case-insensitive calcChain.xml must be dropped from ZIP")

	// 2. `<calcPr fullCalcOnLoad="1"/>` inserted unconditionally AND before `<pivotCaches/>` (ECMA-376 order)!
	wb_xml := inflate_raw_entry(parsed["xl/workbook.xml"])
	defer delete(wb_xml)
	wb_s := string(wb_xml)
	cp_pos := strings.index(wb_s, `<calcPr fullCalcOnLoad="1"/>`)
	pc_pos := strings.index(wb_s, `<pivotCaches/>`)
	testing.expect(t, cp_pos > 0 && pc_pos > cp_pos, wb_s)

	// 3. Multi-row date inheritance (`s="1"` on A3 AND A4) + strict kind rejection (`t="d"` on B3/C3)!
	ws_xml := inflate_raw_entry(parsed["xl/worksheets/sheet1.xml"])
	defer delete(ws_xml)
	ws_s := string(ws_xml)
	testing.expect(t, strings.contains(ws_s, `<c r="A3" s="1"><v>46085</v></c>`), ws_s)
	testing.expect(t, strings.contains(ws_s, `<c r="A4" s="1"><v>46086</v></c>`), ws_s)
	testing.expect(t, strings.contains(ws_s, `<c r="B3" t="d"><v>09:30:00</v></c>`), ws_s)
	testing.expect(t, strings.contains(ws_s, `<c r="C3" t="d"><v>09:30:00</v></c>`), ws_s)
}

@(test)
xlsx_formula_and_array_master_surgical_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/calcChain.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.calcChain+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<sheets><sheet name="S1" sheetId="1" r:id="rId1"/></sheets></workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/calcChain" Target="calcChain.xml"/>` +
		`</Relationships>`
	ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:D3"/><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>f</t></is></c><c r="C1" t="inlineStr"><is><t>lbl</t></is></c><c r="D1" t="inlineStr"><is><t>arr</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>10</v></c><c r="B2" t="str"><f>A2*2</f><v>stale</v></c><c r="C2" t="inlineStr"><is><t>hi</t></is></c><c r="D2"><f t="array" ref="D2:D3">A2:A3*3</f><v>30</v></c></row>` +
		`<row r="3"><c r="A3"><v>20</v></c><c r="B3"><f>A3+1</f><v>21</v></c><c r="C3" t="inlineStr"><is><t>ok</t></is></c><c r="D3"><v>60</v></c></row>` +
		`</sheetData></worksheet>`
	cc := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><calcChain xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>`
	entries := [?]Zip64_Input_Entry{
		{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
		{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true},
		{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)rels, compress = true},
		{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, compress = true},
		{name = "xl/calcChain.xml", data = transmute([]u8)cc, compress = true},
	}
	zb := build_zip64(entries[:], false)
	defer delete(zb)

	doc, berr := sheet.build(zb, .Xlsx)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	// 1. Formula-only set on B2 (allowed WITHOUT overwrite_formulas; strips stale t="str" & <v>),
	//    value+formula set on C2 (string result uses t="str"),
	//    and del(.@formula) on B3 (keeps cached 21 as literal).
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		r0_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
		b2_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "f", .Last)
		b2_h, _ := edit.handle_for_base(&ov, b2_n)
		testing.expect_value(t, edit.set_fact(&ov, b2_h, .Formula, {"=A2*5"}), nil)

		c2_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "lbl", .Last)
		c2_h, _ := edit.handle_for_base(&ov, c2_n)
		testing.expect_value(t, edit.set(&ov, c2_h, edit.val_string("YES")), nil)
		testing.expect_value(t, edit.set_fact(&ov, c2_h, .Formula, {`UPPER("yes")`}), nil)

		r1_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 1)
		b3_n, _ := tape.member(tape.Reader{doc = &doc}, r1_n, "f", .Last)
		b3_h, _ := edit.handle_for_base(&ov, b3_n)
		testing.expect_value(t, edit.del_fact(&ov, b3_h, .Formula), nil)

		cres, cerr := sheet.commit(&ov, .Xlsx)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		_, has_cc := parsed["xl/calcChain.xml"]
		testing.expect(t, !has_cc, "calcChain.xml must be dropped")
		ws_xml := inflate_raw_entry(parsed["xl/worksheets/sheet1.xml"])
		defer delete(ws_xml)
		ws_s := string(ws_xml)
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
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		r0_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
		b2_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "f", .Last)
		b2_h, _ := edit.handle_for_base(&ov, b2_n)
		testing.expect_value(t, edit.set(&ov, b2_h, edit.val_int(99)), nil)
		_, cerr := sheet.commit(&ov, .Xlsx)
		ref, ok := cerr.(edit.Refusal)
		testing.expect(t, ok && ref.kind == .Formula_Cell, "value-only overwrite on formula must refuse .Formula_Cell")
	}

	// 3. CSE array-formula master (D2: `<f t="array" ref="D2:D3">`) unconditionally refuses even with explicit `.@formula` or `overwrite_formulas`.
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		r0_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
		d2_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "arr", .Last)
		d2_h, _ := edit.handle_for_base(&ov, d2_n)
		testing.expect_value(t, edit.set_fact(&ov, d2_h, .Formula, {"=A2*4"}), nil)
		_, cerr := sheet.commit(&ov, .Xlsx, {overwrite_formulas = true})
		ref, ok := cerr.(edit.Refusal)
		testing.expect(t, ok && ref.kind == .Invalid_Result, "CSE array master must always refuse")
	}

	// 4. CSE array-formula slave (D3 inside `ref="D2:D3"`) also unconditionally refuses value overwrite,
	//    explicit `.@formula` edit, and row deletion even with `overwrite_formulas = true`.
	{
		r1_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 1)
		d3_n, _ := tape.member(tape.Reader{doc = &doc}, r1_n, "arr", .Last)

		// 4a. Value overwrite with overwrite_formulas = true.
		ov1: edit.Overlay
		testing.expect_value(t, edit.init(&ov1, &doc), nil)
		defer edit.destroy(&ov1)
		d3_h1, _ := edit.handle_for_base(&ov1, d3_n)
		testing.expect_value(t, edit.set(&ov1, d3_h1, edit.val_int(999)), nil)
		_, cerr1 := sheet.commit(&ov1, .Xlsx, {overwrite_formulas = true})
		ref1, ok1 := cerr1.(edit.Refusal)
		testing.expect(t, ok1 && ref1.kind == .Invalid_Result, "CSE array slave value overwrite must refuse .Invalid_Result")

		// 4b. Explicit `.@formula` edit.
		ov2: edit.Overlay
		testing.expect_value(t, edit.init(&ov2, &doc), nil)
		defer edit.destroy(&ov2)
		d3_h2, _ := edit.handle_for_base(&ov2, d3_n)
		testing.expect_value(t, edit.set_fact(&ov2, d3_h2, .Formula, {"=A3*9"}), nil)
		_, cerr2 := sheet.commit(&ov2, .Xlsx, {overwrite_formulas = true})
		ref2, ok2 := cerr2.(edit.Refusal)
		testing.expect(t, ok2 && ref2.kind == .Invalid_Result, "CSE array slave formula edit must refuse .Invalid_Result")

		// 4c. Deleting row 3 containing the CSE array slave.
		ov3: edit.Overlay
		testing.expect_value(t, edit.init(&ov3, &doc), nil)
		defer edit.destroy(&ov3)
		rh3, _ := edit.ensure_root(&ov3)
		testing.expect_value(t, edit.del_element(&ov3, rh3, 1), nil)
		_, cerr3 := sheet.commit(&ov3, .Xlsx, {overwrite_formulas = true})
		ref3, ok3 := cerr3.(edit.Refusal)
		testing.expect(t, ok3 && ref3.kind == .Invalid_Result, "deleting row containing CSE array slave must refuse .Invalid_Result")
	}

	// 5. No-op `del(.@formula)` on plain non-formula cells (A2 & C2) leaves worksheet XML intact and preserves `xl/calcChain.xml`.
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		r0_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
		a2_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "a", .Last)
		a2_h, _ := edit.handle_for_base(&ov, a2_n)
		testing.expect_value(t, edit.del_fact(&ov, a2_h, .Formula), nil)
		c2_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "lbl", .Last)
		c2_h, _ := edit.handle_for_base(&ov, c2_n)
		testing.expect_value(t, edit.del_fact(&ov, c2_h, .Formula), nil)

		cres, cerr := sheet.commit(&ov, .Xlsx)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		_, has_cc := parsed["xl/calcChain.xml"]
		testing.expect(t, has_cc, "no-op del(.@formula) on plain cell must NOT drop calcChain.xml")
		ws_xml := inflate_raw_entry(parsed["xl/worksheets/sheet1.xml"])
		defer delete(ws_xml)
		testing.expect_value(t, string(ws_xml), ws)
	}
}

@(test)
xlsx_comment_update_delete_vml_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Default Extension="vml" ContentType="application/vnd.openxmlformats-officedocument.vmlDrawing"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/comments1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"/>` +
		`<Override PartName="/xl/threadedComments/threadedComment1.xml" ContentType="application/vnd.ms-excel.threadedcomments+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<sheets><sheet name="S1" sheetId="1" r:id="rId1"/></sheets></workbook>`
	wb_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`</Relationships>`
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

	make_book :: proc(vml_str: string, ct, wb, wb_rels, ws_rels, ws, comments, threaded: string) -> []u8 {
		entries := [?]Zip64_Input_Entry{
			{name = "[Content_Types].xml", data = transmute([]u8)ct, compress = true},
			{name = "xl/workbook.xml", data = transmute([]u8)wb, compress = true},
			{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)wb_rels, compress = true},
			{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws, compress = true},
			{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)ws_rels, compress = true},
			{name = "xl/comments1.xml", data = transmute([]u8)comments, compress = true},
			{name = "xl/drawings/vmlDrawing1.vml", data = transmute([]u8)vml_str, compress = true},
			{name = "xl/threadedComments/threadedComment1.xml", data = transmute([]u8)threaded, compress = true},
		}
		return build_zip64(entries[:], false)
	}

	zb := make_book(vml, ct, wb, wb_rels, ws_rels, ws, comments, threaded)
	defer delete(zb)
	doc, berr := sheet.build(zb, .Xlsx)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	r0_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
	a2_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "a", .Last)
	b2_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "b", .Last)
	c2_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "c", .Last)

	// 1. Update legacy comment on A2: updates comments1.xml ONLY; VML and sheet1.xml stay byte-identical!
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		a2_h, _ := edit.handle_for_base(&ov, a2_n)
		testing.expect_value(t, edit.set_fact(&ov, a2_h, .Comment, {"updated note A"}), nil)

		cres, cerr := sheet.commit(&ov, .Xlsx)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		c_xml := inflate_raw_entry(parsed["xl/comments1.xml"])
		defer delete(c_xml)
		testing.expect(t, strings.contains(string(c_xml), `<comment ref="A2" authorId="0"><text><t>updated note A</t></text></comment>`), string(c_xml))
		v_xml := inflate_raw_entry(parsed["xl/drawings/vmlDrawing1.vml"])
		defer delete(v_xml)
		testing.expect_value(t, string(v_xml), vml)
		ws_xml := inflate_raw_entry(parsed["xl/worksheets/sheet1.xml"])
		defer delete(ws_xml)
		testing.expect_value(t, string(ws_xml), ws)
	}

	// 2. Delete legacy comment on A2: removes `<comment ref="A2">` AND matching `<v:shape>` (Row=1, Column=0), keeping B2's comment & shape!
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		a2_h, _ := edit.handle_for_base(&ov, a2_n)
		testing.expect_value(t, edit.del_fact(&ov, a2_h, .Comment), nil)

		cres, cerr := sheet.commit(&ov, .Xlsx)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		parsed := parse_zip_entries_raw(cres.bytes)
		defer delete(parsed)
		c_xml := inflate_raw_entry(parsed["xl/comments1.xml"])
		defer delete(c_xml)
		testing.expect(t, !strings.contains(string(c_xml), `ref="A2"`), string(c_xml))
		testing.expect(t, strings.contains(string(c_xml), `ref="B2"`), string(c_xml))
		v_xml := inflate_raw_entry(parsed["xl/drawings/vmlDrawing1.vml"])
		defer delete(v_xml)
		testing.expect(t, !strings.contains(string(v_xml), `_x0000_s1025`), string(v_xml))
		testing.expect(t, strings.contains(string(v_xml), `_x0000_s9999`), "non-Note VML Form Control shape at same cell must be preserved")
		testing.expect(t, strings.contains(string(v_xml), `_x0000_s1026`), string(v_xml))
	}

	// 3. Refuse threaded comment edit/delete on C2 with `.Fact_No_Place`.
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		c2_h, _ := edit.handle_for_base(&ov, c2_n)
		testing.expect_value(t, edit.del_fact(&ov, c2_h, .Comment), nil)
		_, cerr := sheet.commit(&ov, .Xlsx)
		ref, ok := cerr.(edit.Refusal)
		testing.expect(t, ok && ref.kind == .Fact_No_Place, "threaded comment delete must refuse .Fact_No_Place")
	}

	// 4. Refuse brand-new comment insert on a cell without an existing comment (on an appended row) with `.Fact_No_Place`.
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		nr, _ := edit.insert_element(&ov, rh, -1, {kind = .Object})
		va, _ := edit.insert_member(&ov, nr, -1, "a", {kind = .Int, i = 9})
		testing.expect_value(t, edit.set_fact(&ov, va, .Comment, {"brand new"}), nil)
		_, cerr := sheet.commit(&ov, .Xlsx)
		ref, ok := cerr.(edit.Refusal)
		testing.expect(t, ok && ref.kind == .Fact_No_Place, "new XLSX comment insert must refuse .Fact_No_Place")
	}

	// 5. Corrupt VML drawing refuses cleanly when deleting a legacy comment.
	{
		bad_zb := make_book(`<xml><v:shape><unclosed></xml>`, ct, wb, wb_rels, ws_rels, ws, comments, threaded)
		defer delete(bad_zb)
		bdoc, berr2 := sheet.build(bad_zb, .Xlsx)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&bdoc)
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &bdoc), nil)
		defer edit.destroy(&ov)
		r0_b, _ := tape.element(tape.Reader{doc = &bdoc}, tape.ROOT, 0)
		b2_b, _ := tape.member(tape.Reader{doc = &bdoc}, r0_b, "b", .Last)
		b2_h, _ := edit.handle_for_base(&ov, b2_b)
		testing.expect_value(t, edit.del_fact(&ov, b2_h, .Comment), nil)
		_, cerr := sheet.commit(&ov, .Xlsx)
		ref, ok := cerr.(edit.Refusal)
		testing.expect(t, ok && ref.kind == .Invalid_Result, "corrupt VML on comment delete must refuse .Invalid_Result")
	}
	_ = b2_n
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

	entries := [?]Zip64_Input_Entry{
		{name = "styles.xml", data = transmute([]u8)styles_xml, compress = true},
		{name = "mimetype", data = transmute([]u8)string("application/vnd.oasis.opendocument.spreadsheet"), compress = false},
		{name = "meta.xml", data = transmute([]u8)meta_xml, compress = true},
		{name = "META-INF/manifest.xml", data = transmute([]u8)manifest, compress = true},
		{name = "content.xml", data = transmute([]u8)content, compress = true},
	}
	ods_in := build_zip64(entries[:], false)
	defer delete(ods_in)

	doc, berr := sheet.build(ods_in, .Ods)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	// Verify ODS facts populated on build: formula on row0.b, comment on row0.a, merge on row1.a!
	r0_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
	r1_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 1)
	a0_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "a", .Last)
	b0_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "b", .Last)
	d0_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "d", .Last)
	a1_n, _ := tape.member(tape.Reader{doc = &doc}, r1_n, "a", .Last)
	b1_n, _ := tape.member(tape.Reader{doc = &doc}, r1_n, "b", .Last)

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

	// 1. Editing covered merged cell (row1.b) must refuse!
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		b1_h, _ := edit.handle_for_base(&ov, b1_n)
		testing.expect_value(t, edit.set(&ov, b1_h, edit.val_int(999)), nil)
		_, cerr := sheet.commit(&ov, .Ods)
		ref, ok := cerr.(edit.Refusal)
		testing.expect(t, ok && ref.kind == .Invalid_Result, "editing covered merged ODS cell must refuse")
	}

	// 2. Value-only overwrite on formula cell (row0.b) without overwrite_formulas must refuse .Formula_Cell!
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		b0_h, _ := edit.handle_for_base(&ov, b0_n)
		testing.expect_value(t, edit.set(&ov, b0_h, edit.val_int(55)), nil)
		_, cerr := sheet.commit(&ov, .Ods)
		ref, ok := cerr.(edit.Refusal)
		testing.expect(t, ok && ref.kind == .Formula_Cell, "value-only overwrite on ODS formula must refuse .Formula_Cell")
	}

	// 3. Full surgical commit:
	//    - row0.a: rewrite value to string "ten" (strips calcext:value-type, preserves table:style-name="ce1") AND update comment (preserves <dc:creator>/<dc:date>)
	//    - row0.b: del(.@formula) (strips table:formula, keeps cached 20!)
	//    - row0.d (middle of repeated col span [c,d,e]): set formula-only "=A2+1" (splits repeat span into [1, edited, 1], splices xmlns:of!) + insert brand-new comment!
	//    - row1.a (top-left merged cell): update value to "MERGED" (preserves table:number-columns-spanned="2")
	//    - append a new row (splits trailing table:number-rows-repeated="10000" into [new row, repeated="9999"]!)
	{
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)

		a0_h, _ := edit.handle_for_base(&ov, a0_n)
		testing.expect_value(t, edit.set(&ov, a0_h, edit.val_string("ten")), nil)
		testing.expect_value(t, edit.set_fact(&ov, a0_h, .Comment, {"updated note"}), nil)

		b0_h, _ := edit.handle_for_base(&ov, b0_n)
		testing.expect_value(t, edit.del_fact(&ov, b0_h, .Formula), nil)

		d0_h, _ := edit.handle_for_base(&ov, d0_n)
		testing.expect_value(t, edit.set_fact(&ov, d0_h, .Formula, {"=A2+1"}), nil)
		testing.expect_value(t, edit.set_fact(&ov, d0_h, .Comment, {"fresh comment"}), nil)

		a1_h, _ := edit.handle_for_base(&ov, a1_n)
		testing.expect_value(t, edit.set(&ov, a1_h, edit.val_string("MERGED")), nil)

		rh, _ := edit.ensure_root(&ov)
		nr, _ := edit.insert_element(&ov, rh, -1, {kind = .Object})
		_, _ = edit.insert_member(&ov, nr, -1, "a", {kind = .Int, i = 42})

		cres, cerr := sheet.commit(&ov, .Ods)
		testing.expect_value(t, cerr, nil)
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

		r0_2, _ := tape.element(tape.Reader{doc = &doc2}, tape.ROOT, 0)
		d0_2, _ := tape.member(tape.Reader{doc = &doc2}, r0_2, "d", .Last)
		ov2: edit.Overlay
		testing.expect_value(t, edit.init(&ov2, &doc2), nil)
		defer edit.destroy(&ov2)
		d0_h2, _ := edit.handle_for_base(&ov2, d0_2)
		testing.expect_value(t, edit.del_fact(&ov2, d0_h2, .Comment), nil)
		cres2, cerr2 := sheet.commit(&ov2, .Ods)
		testing.expect_value(t, cerr2, nil)
		defer edit.destroy_commit_result(&cres2)
		raw2 := parse_zip_entries_raw(cres2.bytes)
		defer delete(raw2)
		c_xml2 := inflate_raw_entry(raw2["content.xml"])
		defer delete(c_xml2)
		testing.expect(t, !strings.contains(string(c_xml2), `fresh comment`), string(c_xml2))
		testing.expect(t, strings.contains(string(c_xml2), `table:formula="of:=A2+1"`), string(c_xml2))
	}
}

@(test)
ods_review_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mimetype := "application/vnd.oasis.opendocument.spreadsheet"
	manifest := `<?xml version="1.0" encoding="UTF-8"?><manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2"><manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.spreadsheet"/><manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/></manifest:manifest>`

	make_ods :: proc(cxml, mt, mf: string) -> []u8 {
		entries := [?]Zip64_Input_Entry{
			{name = "mimetype", data = transmute([]u8)mt, compress = false},
			{name = "content.xml", data = transmute([]u8)cxml, compress = true},
			{name = "META-INF/manifest.xml", data = transmute([]u8)mf, compress = true},
		}
		return build_zip64(entries[:], false)
	}

	// 1. ODS row deletion preceding a surviving hidden row emits `<table:table-row/>` placeholder
	//    instead of shifting the hidden row upward; strictly trailing deletes remove the element.
	{
		cxml := `<?xml version="1.0" encoding="UTF-8"?>` +
			`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
			`<office:body><office:spreadsheet><table:table table:name="S1">` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="2"><text:p>2</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:visibility="collapse"><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="99"><text:p>99</text:p></table:table-cell></table:table-row>` +
			`</table:table></office:spreadsheet></office:body></office:document-content>`
		zb := make_ods(cxml, mimetype, manifest)
		defer delete(zb)

		doc, berr := sheet.build(zb, .Ods, {format = sheet.Sheet_Options{flags = {.Skip_Hidden_Rows}}})
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		// Delete visible row index 1 (physical row 3: "b"). Hidden row at physical row 4 ("h") must stay at row 4!
		testing.expect_value(t, edit.del_element(&ov, rh, 1), nil)
		cres, cerr := sheet.commit(&ov, .Ods)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		raw := parse_zip_entries_raw(cres.bytes)
		defer delete(raw)
		out_xml := inflate_raw_entry(raw["content.xml"])
		defer delete(out_xml)
		out_s := string(out_xml)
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

	// 2. ODS attribute escaping (`\n` -> `&#10;`, `\t` -> `&#9;`) in `office:string-value` and `table:formula`,
	//    AND appending inside `<table:table-rows>...</table:table-rows>`, AND `table:visibility="visible"` overriding hidden style.
	{
		cxml := `<?xml version="1.0" encoding="UTF-8"?>` +
			`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
			`<office:automatic-styles><style:style style:name="ro_hid" style:family="table-row"><style:table-row-properties style:display="false"/></style:style></office:automatic-styles>` +
			`<office:body><office:spreadsheet><table:table table:name="S1"><table:table-rows>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:visibility="visible" table:style-name="ro_hid"><table:table-cell office:value-type="string"><text:p>old</text:p></table:table-cell></table:table-row>` +
			`</table:table-rows></table:table></office:spreadsheet></office:body></office:document-content>`
		zb := make_ods(cxml, mimetype, manifest)
		defer delete(zb)

		doc, berr := sheet.build(zb, .Ods)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		r0_n, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
		k0_n, _ := tape.member(tape.Reader{doc = &doc}, r0_n, "k", .Last)
		k0_h, _ := edit.handle_for_base(&ov, k0_n)
		testing.expect_value(t, edit.set(&ov, k0_h, edit.val_string("line1\n\tline2")), nil)
		testing.expect_value(t, edit.set_fact(&ov, k0_h, .Formula, {"=A1&\n\"\t\""}), nil)

		rh, _ := edit.ensure_root(&ov)
		nr, _ := edit.insert_element(&ov, rh, -1, {kind = .Object})
		_, _ = edit.insert_member(&ov, nr, -1, "k", edit.val_string("appended"))

		cres, cerr := sheet.commit(&ov, .Ods)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		raw := parse_zip_entries_raw(cres.bytes)
		defer delete(raw)
		out_xml := inflate_raw_entry(raw["content.xml"])
		defer delete(out_xml)
		out_s := string(out_xml)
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

	// 3. ODS u64 wraparound & merge mem_limit guard in `ods_flush_row`.
	{
		// Huge `number-columns-repeated`, `number-rows-spanned`, `number-columns-spanned` (max u64).
		cxml := `<?xml version="1.0" encoding="UTF-8"?>` +
			`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
			`<office:body><office:spreadsheet><table:table table:name="S1">` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell>` +
			`<table:table-cell table:number-columns-repeated="18446744073709551615" table:number-rows-spanned="18446744073709551615" table:number-columns-spanned="18446744073709551615" table:formula="of:=1+1" office:value-type="float" office:value="2"><text:p>2</text:p></table:table-cell>` +
			`</table:table-row></table:table></office:spreadsheet></office:body></office:document-content>`
		zb := make_ods(cxml, mimetype, manifest)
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
		// 4a. Trailing hidden row at physical row 4, deleting & appending at physical row 3.
		cxml := `<?xml version="1.0" encoding="UTF-8"?>` +
			`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
			`<office:body><office:spreadsheet><table:table table:name="S1">` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="2"><text:p>2</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:visibility="collapse"><table:table-cell office:value-type="string"><text:p>h</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="99"><text:p>99</text:p></table:table-cell></table:table-row>` +
			`</table:table></office:spreadsheet></office:body></office:document-content>`

		patched, perr := sheet.test_ods_patch_delete_and_append_same_row(transmute([]u8)cxml, 3, "new_b", 22)
		testing.expect_value(t, perr, nil)
		defer delete(patched)

		zb_direct := make_ods(string(patched), mimetype, manifest)
		defer delete(zb_direct)
		doc_direct, berr_direct := sheet.build(zb_direct, .Ods, {format = sheet.Sheet_Options{no_header = true}})
		testing.expect_value(t, berr_direct, nil)
		defer tape.destroy(&doc_direct)
		// Must still have exactly 4 rows: row 1 (header), row 2 ("a"), row 3 ("new_b"), row 4 ("h" hidden).
		testing.expect_value(t, tape.child_count(&doc_direct, tape.ROOT, doc_direct.nodes[tape.ROOT]), 4)
		r2_n, _ := tape.element(tape.Reader{doc = &doc_direct}, tape.ROOT, 2)
		r2_c0, _ := tape.element(tape.Reader{doc = &doc_direct}, r2_n, 0)
		r3_n, _ := tape.element(tape.Reader{doc = &doc_direct}, tape.ROOT, 3)
		r3_c0, _ := tape.element(tape.Reader{doc = &doc_direct}, r3_n, 0)
		tbuf: [16]u8
		v2, _ := tape.node_text(&doc_direct, doc_direct.nodes[r2_c0], tbuf[:])
		testing.expect_value(t, v2, "new_b")
		v3, _ := tape.node_text(&doc_direct, doc_direct.nodes[r3_c0], tbuf[:])
		testing.expect_value(t, v3, "h")

		// 4b. Repeated-row span (physical rows 3..4) where row 3 is deleted & appended while row 4 survives.
		cxml_rep := `<?xml version="1.0" encoding="UTF-8"?>` +
			`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
			`<office:body><office:spreadsheet><table:table table:name="S1">` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>v</text:p></table:table-cell></table:table-row>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row>` +
			`<table:table-row table:number-rows-repeated="2"><table:table-cell office:value-type="string"><text:p>rep</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="5"><text:p>5</text:p></table:table-cell></table:table-row>` +
			`</table:table></office:spreadsheet></office:body></office:document-content>`

		patched_rep, perr_rep := sheet.test_ods_patch_delete_and_append_same_row(transmute([]u8)cxml_rep, 3, "reused", 77)
		testing.expect_value(t, perr_rep, nil)
		defer delete(patched_rep)

		zb_rep := make_ods(string(patched_rep), mimetype, manifest)
		defer delete(zb_rep)
		doc_rep, berr_rep := sheet.build(zb_rep, .Ods, {format = sheet.Sheet_Options{no_header = true}})
		testing.expect_value(t, berr_rep, nil)
		defer tape.destroy(&doc_rep)
		testing.expect_value(t, tape.child_count(&doc_rep, tape.ROOT, doc_rep.nodes[tape.ROOT]), 4)
		e2_n, _ := tape.element(tape.Reader{doc = &doc_rep}, tape.ROOT, 2)
		e2_c0, _ := tape.element(tape.Reader{doc = &doc_rep}, e2_n, 0)
		e3_n, _ := tape.element(tape.Reader{doc = &doc_rep}, tape.ROOT, 3)
		e3_c0, _ := tape.element(tape.Reader{doc = &doc_rep}, e3_n, 0)
		ev2, _ := tape.node_text(&doc_rep, doc_rep.nodes[e2_c0], tbuf[:])
		testing.expect_value(t, ev2, "reused")
		ev3, _ := tape.node_text(&doc_rep, doc_rep.nodes[e3_c0], tbuf[:])
		testing.expect_value(t, ev3, "rep")
	}

	// 5. Wide sheet (> 16 columns) exercises `col_map` O(1) header lookup in `plan_sheet_edits`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?>` +
			`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
			`<office:body><office:spreadsheet><table:table table:name="Wide"><table:table-row>`)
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
		strings.write_string(&sb, `</table:table-row></table:table></office:spreadsheet></office:body></office:document-content>`)
		zb := make_ods(strings.to_string(sb), mimetype, manifest)
		defer delete(zb)

		doc, berr := sheet.build(zb, .Ods)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		nr, _ := edit.insert_element(&ov, rh, -1, {kind = .Object})
		_, _ = edit.insert_member(&ov, nr, -1, "c0", edit.val_int(100))
		_, _ = edit.insert_member(&ov, nr, -1, "c19", edit.val_int(999))
		cres, cerr := sheet.commit(&ov, .Ods)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)

		doc2, berr2 := sheet.build(cres.bytes, .Ods)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		testing.expect_value(t, tape.child_count(&doc2, tape.ROOT, doc2.nodes[tape.ROOT]), 2)
		r1_n, _ := tape.element(tape.Reader{doc = &doc2}, tape.ROOT, 1)
		c19_n, p19 := tape.member(tape.Reader{doc = &doc2}, r1_n, "c19", .Last)
		testing.expect_value(t, p19, tape.Presence.Found)
		num19, _, _, exact19 := tape.number_exact(&doc2, c19_n)
		testing.expect(t, exact19 && num19 == 999)
	}
}
