package sheet_tests

import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:formats/sheet"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"
import "stury:testkit"

@(test)
group_a_ole2_magic_and_xlsx_sheet_name_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. OLE2/CFB header (encrypted .xlsx or legacy .xls) gives actionable encrypted_or_legacy fault.
	ole2: [32]u8
	copy(ole2[:8], []u8{0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1})
	for sp in ([2]sheet.Spec{.Xlsx, .Ods}) {
		err := sheet.validate(ole2[:], sp)
		f, is_f := err.(tape.Fault)
		testing.expectf(t, is_f, "expected Fault for OLE2 on %v, got %v", sp, err)
		if is_f {
			r := tape.fault_rule(f)
			testing.expect_value(t, r.code, "encrypted_or_legacy")
		}
	}

	// 2. XLSX writer refuses invalid Excel sheet names and case-insensitive duplicates.
	bad_cases := [?]string{
		`{"Bad/Name":[{"a":1}]}`,
		`{"Bad:Name":[{"a":1}]}`,
		`{"Bad[Name]":[{"a":1}]}`,
		`{"'LeadingQuote":[{"a":1}]}`,
		`{"TrailingQuote'":[{"a":1}]}`,
		`{"History":[{"a":1}]}`,
		`{"history":[{"a":1}]}`,
		`{"ThisSheetNameIsWayTooLongForExcel32":[{"a":1}]}`,
		`{"Sales":[{"a":1}],"sales":[{"a":2}]}`,
	}
	for src in bad_cases {
		doc, derr := json.build(transmute([]u8)src)
		testing.expectf(t, derr == nil, "json build failed for %s: %v", src, derr)
		defer tape.destroy(&doc)
		_, _, werr := sheet.write(&doc, .Xlsx)
		_, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref, "expected Refused for invalid sheet name %s, got %v", src, werr)
	}

	// 3. Interior newline & tab in string cells preserve exact whitespace via xml:space="preserve".
	ws_json := `[{"s":"line1\nline2\tcol"}]`
	wdoc, wderr := json.build(transmute([]u8)ws_json)
	testing.expect_value(t, wderr, nil)
	defer tape.destroy(&wdoc)
	xbin, _, xwerr := sheet.write(&wdoc, .Xlsx)
	testing.expect_value(t, xwerr, nil)
	defer delete(xbin)
	rt, rterr := sheet.build(xbin, .Xlsx)
	testing.expect_value(t, rterr, nil)
	defer tape.destroy(&rt)
	r := tape.Reader{doc = &rt}
	r0, _ := tape.element(r, tape.ROOT, 0)
	sn, _ := tape.member(r, r0, "s", .Last)
	buf: [64]u8
	got, ok := tape.node_text(&rt, rt.nodes[sn], buf[:])
	testing.expect(t, ok && got == "line1\nline2\tcol", got)
}

@(test)
group_a_facts_on_write_xlsx_ods_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build an ODS with formula + comment on a number cell, a comment on an empty cell,
	// an ODF bracketed formula (G076-F01/G046-F01), and an internal hyperlink (G076-F03),
	// then convert ODS -> XLSX -> ODS and verify all survive in native dialect.
	ods0 := make_ods_book(
		`<table:table table:name="Calc">` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string"><text:p>x</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>total</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>note</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="string"><text:p>sum</text:p></table:table-cell>` +
		`</table:table-row>` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="float" office:value="5"><text:p>5</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="float" office:value="10" table:formula="of:=A2*2"><office:annotation><text:p>doubled value</text:p></office:annotation><text:p>10</text:p></table:table-cell>` +
		`<table:table-cell><office:annotation><text:p>empty cell note</text:p></office:annotation></table:table-cell>` +
		`<table:table-cell office:value-type="float" office:value="5" table:formula="of:=SUM([.A2:.A2])"><text:p><text:a xlink:href="#My Sheet.A1">5</text:a></text:p></table:table-cell>` +
		`</table:table-row>` +
		`</table:table>`,
		extra_ns = `xmlns:of="urn:oasis:names:tc:opendocument:xmlns:of:1.2" xmlns:xlink="` + tape.XLINK_NAMESPACE + `" office:version="1.2"`,
		with_manifest = true,
	)
	defer delete(ods0)

	doc0, err0 := sheet.build(ods0, .Ods)
	testing.expect_value(t, err0, nil)
	defer tape.destroy(&doc0)
	testing.expect(t, .Formula in doc0.present && .Comment in doc0.present, "source ODS must have formula+comment")

	// ODS -> XLSX
	xlsx1, drop1, werr1 := sheet.write(&doc0, .Xlsx)
	testing.expect_value(t, werr1, nil)
	defer delete(xlsx1)
	testing.expect(t, .Formula not_in drop1 && .Comment not_in drop1 && .Link not_in drop1, "XLSX write must not drop formulas, comments, or links")
	ws1_xml := zip_entry_xml(t, xlsx1, "xl/worksheets/sheet1.xml")
	defer delete(ws1_xml)
	testing.expect(t, strings.contains(ws1_xml, `<f>SUM(A2:A2)</f>`), ws1_xml)
	testing.expect(t, strings.contains(ws1_xml, `location="&apos;My Sheet&apos;!A1"`), ws1_xml)

	doc1, err1 := sheet.build(xlsx1, .Xlsx)
	testing.expect_value(t, err1, nil)
	defer tape.destroy(&doc1)
	testing.expect(t, .Formula in doc1.present && .Comment in doc1.present, "XLSX round-trip must preserve formula+comment")

	// XLSX -> ODS
	ods2, drop2, werr2 := sheet.write(&doc1, .Ods)
	testing.expect_value(t, werr2, nil)
	defer delete(ods2)
	testing.expect(t, .Formula not_in drop2 && .Comment not_in drop2 && .Link not_in drop2, "ODS write must not drop formulas, comments, or links")

	doc2, err2 := sheet.build(ods2, .Ods)
	testing.expect_value(t, err2, nil)
	defer tape.destroy(&doc2)
	r := tape.Reader{doc = &doc2}
	row0, _ := tape.element(r, tape.ROOT, 0)
	tot_n, _ := tape.member(r, row0, "total", .Last)
	note_n, _ := tape.member(r, row0, "note", .Last)
	sum_n, _ := tape.member(r, row0, "sum", .Last)
	got_f, got_c, got_null_c, got_sum_f, got_link := "", "", "", "", ""
	for f in tape.facts_of(&doc2, tot_n) {
		txt := string(tape.span_bytes(&doc2, f.lo, f.n))
		if f.kind == .Formula { got_f = txt }
		if f.kind == .Comment { got_c = txt }
	}
	for f in tape.facts_of(&doc2, note_n) {
		if f.kind == .Comment { got_null_c = string(tape.span_bytes(&doc2, f.lo, f.n)) }
	}
	for f in tape.facts_of(&doc2, sum_n) {
		txt := string(tape.span_bytes(&doc2, f.lo, f.n))
		if f.kind == .Formula { got_sum_f = txt }
		if f.kind == .Link { got_link = txt }
	}
	testing.expect_value(t, got_f, "=[.A2]*2")
	testing.expect_value(t, got_c, "doubled value")
	testing.expect_value(t, got_null_c, "empty cell note")
	testing.expect_value(t, got_sum_f, "=SUM([.A2:.A2])")
	testing.expect_value(t, got_link, "#'My Sheet'.A1")

	// G078-F01 (escaped key + escaped value) & G078-F03 (duplicate keys preserved as separate cols).
	ex := write_json_sheet(t, `[{"k\u0020a":"v\u0020xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"}]`, .Xlsx)
	defer delete(ex)
	ert, erterr := sheet.build(ex, .Xlsx)
	testing.expect_value(t, erterr, nil)
	defer tape.destroy(&ert)
	er0, _ := tape.element(tape.Reader{doc = &ert}, tape.ROOT, 0)
	_, ep := tape.member(tape.Reader{doc = &ert}, er0, "k a")
	testing.expect_value(t, ep, tape.Presence.Found)

	ddoc, dderr := json.build(transmute([]u8)string(`[{"a":1,"a":2}]`), .Json, {dups = .All})
	testing.expect_value(t, dderr, nil)
	defer tape.destroy(&ddoc)
	dx, _, dxerr := sheet.write(&ddoc, .Xlsx)
	testing.expect_value(t, dxerr, nil)
	defer delete(dx)
	drt, drterr := sheet.build(dx, .Xlsx, {dups = .All})
	testing.expect_value(t, drterr, nil)
	defer tape.destroy(&drt)
	dr0, _ := tape.element(tape.Reader{doc = &drt}, tape.ROOT, 0)
	testing.expect_value(t, tape.child_count(&drt, dr0, drt.nodes[dr0]), 2)

	// 2-sheet XLSX comment round-trip (distinct sheets + 2 comments on the same cell).
	ws_c := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row><row r="2"><c r="A2"><v>1</v></c></row></sheetData></worksheet>`
	rel_tmpl :: `<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../comments`
	rel1, rel2 := rel_tmpl + `1.xml"/></Relationships>`, rel_tmpl + `2.xml"/></Relationships>`
	c1_x := `<?xml version="1.0"?><comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><authors><author/></authors><commentList><comment ref="A2" authorId="0"><text><t>s1a</t></text></comment><comment ref="A2" authorId="0"><text><t>s1b</t></text></comment></commentList></comments>`
	c2_x := `<?xml version="1.0"?><comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><authors><author/></authors><commentList><comment ref="A2" authorId="0"><text><t>s2</t></text></comment></commentList></comments>`
	zb2 := make_xlsx_book(
		{{name = "S1", xml = ws_c}, {name = "S2", xml = ws_c}},
		extra_ct = `<Override PartName="/xl/comments1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"/><Override PartName="/xl/comments2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"/>`,
		extra_entries = {
			{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)rel1, deflate_entry = true},
			{name = "xl/worksheets/_rels/sheet2.xml.rels", data = transmute([]u8)rel2, deflate_entry = true},
			{name = "xl/comments1.xml", data = transmute([]u8)c1_x, deflate_entry = true},
			{name = "xl/comments2.xml", data = transmute([]u8)c2_x, deflate_entry = true},
		},
	)
	defer delete(zb2)
	cd0, cderr0 := sheet.build(zb2, .Xlsx, {format = sheet.Sheet_Options{all_sheets = true}})
	testing.expect_value(t, cderr0, nil)
	defer tape.destroy(&cd0)
	cx, _, cxerr := sheet.write(&cd0, .Xlsx)
	testing.expect_value(t, cxerr, nil)
	defer delete(cx)
	cd1, cderr1 := sheet.build(cx, .Xlsx, {format = sheet.Sheet_Options{all_sheets = true}})
	testing.expect_value(t, cderr1, nil)
	defer tape.destroy(&cd1)
	testing.expect_value(t, len(cd1.facts), 2)
	s1_txt, s2_txt := string(tape.span_bytes(&cd1, cd1.facts[0].lo, cd1.facts[0].n)), string(tape.span_bytes(&cd1, cd1.facts[1].lo, cd1.facts[1].n))
	testing.expect(t, strings.contains(s1_txt, "s1a") && strings.contains(s1_txt, "s1b") && s2_txt == "s2", s1_txt)
}

@(test)
group_a_xlsx_table_no_header_and_style_xfs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Excel Table with headerRowCount="0" uses <tableColumn name="..."> and does not eat row 1.
	rels := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>` +
		`</Relationships>`
	ws_rels := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/>` +
		`</Relationships>`
	// Put <cellXfs> BEFORE <numFmts> and inherit numFmtId=164 via xfId="1" from <cellStyleXfs>!
	styles := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<cellStyleXfs count="2">` +
		`<xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>` +
		`<xf numFmtId="164" fontId="0" fillId="0" borderId="0"/>` +
		`</cellStyleXfs>` +
		`<cellXfs count="2">` +
		`<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>` +
		`<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="1"/>` +
		`</cellXfs>` +
		`<numFmts count="1"><numFmt numFmtId="164" formatCode="yyyy-mm-dd"/></numFmts>` +
		`</styleSheet>`
	tbl := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="NoHdrTbl" displayName="NoHdrTbl" ref="A1:B2" headerRowCount="0">` +
		`<tableColumns count="2"><tableColumn id="1" name="sku"/><tableColumn id="2" name="ship_date"/></tableColumns>` +
		`</table>`
	ws := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>SKU-1</t></is></c><c r="B1" s="1"><v>46024</v></c></row>` +
		`<row r="2"><c r="A2" t="inlineStr"><is><t>SKU-2</t></is></c><c r="B2" s="1"><v>46025</v></c></row>` +
		`</sheetData></worksheet>`

	zb := make_xlsx_book(
		{{name = "Data", xml = ws}},
		styles_xml = styles,
		extra_ct = `<Override PartName="/xl/tables/table1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"/>`,
		extra_entries = {
			{name = "_rels/.rels", data = transmute([]u8)rels, deflate_entry = true},
			{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)ws_rels, deflate_entry = true},
			{name = "xl/tables/table1.xml", data = transmute([]u8)tbl, deflate_entry = true},
		},
	)
	defer delete(zb)

	doc, err := sheet.build(zb, .Xlsx, {format = sheet.Sheet_Options{selector = .Table, sheet = "NoHdrTbl"}})
	testing.expectf(t, err == nil, "table build failed: %v", err)
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	cnt := tape.child_count(&doc, tape.ROOT, doc.nodes[tape.ROOT])
	testing.expect_value(t, cnt, 2) // neither row 1 nor row 2 eaten as header!
	r0, _ := tape.element(r, tape.ROOT, 0)
	sku0, p1 := tape.member(r, r0, "sku", .Last)
	dt0, p2 := tape.member(r, r0, "ship_date", .Last)
	testing.expect(t, p1 == .Found && p2 == .Found, "expected tableColumn headers sku and ship_date")
	buf: [64]u8
	s1, _ := tape.node_text(&doc, doc.nodes[sku0], buf[:])
	testing.expect_value(t, s1, "SKU-1")
	s2, _ := tape.node_text(&doc, doc.nodes[dt0], buf[:])
	testing.expect_value(t, s2, "2026-01-02")
	testing.expect_value(t, tape.date_kind(&doc, dt0), tape.Date_Kind.Local_Date)
}

@(test)
group_a_ods_styles_xml_inspect_parity_and_refusal_wording :: proc(t: ^testing.T) {
	testkit.deadline(t)

	styles_xml := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-styles xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" ` +
		`xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0" ` +
		`xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" office:version="1.2">` +
		`<office:styles>` +
		`<style:style style:name="HiddenSheet" style:family="table"><style:table-properties table:display="false"/></style:style>` +
		`</office:styles></office:document-styles>`
	manifest := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2">` +
		`<manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.spreadsheet"/>` +
		`<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>` +
		`<manifest:file-entry manifest:full-path="styles.xml" manifest:media-type="text/xml"/>` +
		`</manifest:manifest>`

	ods := make_ods_book(
		`<table:table table:name="Main">` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string" table:number-columns-spanned="2"><text:p>a</text:p></table:table-cell>` +
		`<table:covered-table-cell/>` +
		`</table:table-row>` +
		`<table:table-row>` +
		`<table:table-cell office:value-type="string" table:formula="of:=1/0"><office:annotation><text:p>err note</text:p></office:annotation><text:p>#DIV/0!</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="float" office:value="2"><text:p>2</text:p></table:table-cell>` +
		`</table:table-row>` +
		`</table:table>` +
		`<table:table table:name="Secret" table:style-name="HiddenSheet">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row>` +
		`</table:table>` +
		`<table:named-expressions><table:named-range table:name="MyRange" table:cell-range-address="$Main.$A$1:$B$2"/></table:named-expressions>` +
		`<table:database-ranges><table:database-range table:name="db1" table:display-filter-buttons="true" table:target-range-address="Main.A1:Main.B2"/></table:database-ranges>`,
		extra_ns = `xmlns:of="urn:oasis:names:tc:opendocument:xmlns:of:1.2" office:version="1.2"`,
		extra_entries = {
			{name = "META-INF/manifest.xml", data = transmute([]u8)manifest, deflate_entry = true},
			{name = "styles.xml", data = transmute([]u8)styles_xml, deflate_entry = true},
		},
	)
	defer delete(ods)

	// 1. Inspect sees styles.xml hidden sheet, merges, comments, errors, defined_names, auto_filter.
	info, ierr := sheet.inspect(ods, .Ods)
	testing.expect_value(t, ierr, nil)
	defer sheet.workbook_info_destroy(&info)
	testing.expect_value(t, len(info.sheets), 2)
	testing.expect_value(t, info.sheets[0].merge_count, 1)
	testing.expect_value(t, info.sheets[0].comment_count, 1)
	testing.expect_value(t, info.sheets[0].error_cell_count, 1)
	testing.expect(t, info.sheets[0].has_auto_filter && info.sheets[0].auto_filter_ref == "Main.A1:Main.B2", info.sheets[0].auto_filter_ref)
	testing.expect(t, info.sheets[1].hidden, "styles.xml hidden sheet must be detected")
	testing.expect_value(t, len(info.defined_names), 1)
	testing.expect_value(t, info.defined_names[0].name, "MyRange")

	// 2. Skip_Hidden_Sheets skips the sheet hidden via styles.xml.
	doc, berr := sheet.build(ods, .Ods, {format = sheet.Sheet_Options{all_sheets = true, flags = {.Skip_Hidden_Sheets}}})
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)
	testing.expect_value(t, tape.child_count(&doc, tape.ROOT, doc.nodes[tape.ROOT]), 1)

	// 3. ODS refusal message must not say "XLSX" or "Excel".
	ref, ok := testkit.expect_edit_refusal(t, ods_ops(), ods, proc(_: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.insert_member(ov, sheet_row_handle(ov, doc, 0), -1, "brand_new_col", {kind = .Int, i = 1})
	}, .Format_Impossible)
	if ok {
		testing.expect(t, !strings.contains(ref.detail, "XLSX") && !strings.contains(ref.detail, "Excel"), ref.detail)
	}
}

@(test)
group_b_open_ended_ranges_and_ods_range_defined_name :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a 3-col, 3-row ODS workbook with a `<table:named-range>` and test `.Range` & `.Defined_Name`.
	ods := make_ods_book(
		`<table:table table:name="Data">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>a</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>b</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>c</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="2"><text:p>2</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="3"><text:p>3</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="4"><text:p>4</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="5"><text:p>5</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="6"><text:p>6</text:p></table:table-cell></table:table-row>` +
		`</table:table>` +
		`<table:named-expressions>` +
		`<table:named-range table:name="TwoCols" table:cell-range-address="$Data.$B$1:$Data.$C$3"/>` +
		`</table:named-expressions>`,
		extra_ns = `office:version="1.2"`,
	)
	defer delete(ods)

	// 1. ODS whole-column open range `B:C`
	doc1, err1 := sheet.build(ods, .Ods, {format = sheet.Sheet_Options{selector = .Range, sheet = "B:C"}})
	testing.expect_value(t, err1, nil)
	defer tape.destroy(&doc1)
	testing.expect_value(t, tape.child_count(&doc1, tape.ROOT, doc1.nodes[tape.ROOT]), 2)
	r1 := tape.Reader{doc = &doc1}
	row0, _ := tape.element(r1, tape.ROOT, 0)
	_, pb := tape.member(r1, row0, "b", .Last)
	_, pc := tape.member(r1, row0, "c", .Last)
	_, pa := tape.member(r1, row0, "a", .Last)
	testing.expect(t, pb == .Found && pc == .Found && pa != .Found, "B:C must slice columns b and c only")

	// 2. ODS whole-row range `2:3` (no-header) and defined name `TwoCols`
	for sopts in ([?]sheet.Sheet_Options{
		{selector = .Range, sheet = "2:3", no_header = true},
		{selector = .Defined_Name, sheet = "TwoCols"},
	}) {
		doc, err := sheet.build(ods, .Ods, {format = sopts})
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		testing.expect_value(t, tape.child_count(&doc, tape.ROOT, doc.nodes[tape.ROOT]), 2)
	}
}

@(test)
wave3b_new_xlsx_comments_from_scratch_and_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a minimal XLSX workbook with NO comments part and NO sheet `.rels`.
	xlsx := write_json_sheet(t, `[{"a":1,"b":2},{"a":3,"b":4}]`, .Xlsx)
	defer delete(xlsx)

	// 1. Insert a brand-new comment on a sheet that had no comments part -> creates comments1.xml + rels + Override.
	if cres, ok := testkit.run_edit(t, xlsx_ops(), xlsx, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set_fact(ov, sheet_cell_handle(ov, doc, 0, "b"), .Comment, {"check margin"}), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Xlsx)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		r2 := tape.Reader{doc = &doc2}
		r0_2, _ := tape.element(r2, tape.ROOT, 0)
		b0_2, _ := tape.member(r2, r0_2, "b")
		got_c := ""
		for f in tape.facts_of(&doc2, b0_2) {
			if f.kind == .Comment {
				got_c = string(tape.span_bytes(&doc2, f.lo, f.n))
			}
		}
		testing.expect_value(t, got_c, "check margin")
	}

	// 2. Rename worksheet in `--all-sheets` XLSX and refuse duplicate/invalid sheet names.
	all_ctx := Sheet_Edit_Ctx{spec = .Xlsx, opts = {format = sheet.Sheet_Options{all_sheets = true}}}
	all_ops := sheet_ops(&all_ctx)
	if cres, ok := testkit.run_edit(t, all_ops, xlsx, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.rename_member(ov, rh, "Sheet1", "Sales"), nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Xlsx, all_ctx.opts)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		_, ps := tape.member(tape.Reader{doc = &doc2}, tape.ROOT, "Sales")
		testing.expect_value(t, ps, tape.Presence.Found)
	}

	// Invalid name (`Bad:Name`) refuses `.Bad_Name`.
	testkit.expect_edit_refusal(t, all_ops, xlsx, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, _ = edit.insert_member(ov, rh, -1, "Bad:Name", {kind = .Array})
	}, .Format_Impossible, .Bad_Name)

	// 3. Mid-sheet row delete on a sheet WITH formulas still refuses `.Bad_Order`.
	fbook := make_minimal_xlsx(
		`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>1</v></c></row>` +
		`<row r="3"><c r="A3"><f>A2*2</f><v>2</v></c></row>` +
		`</sheetData></worksheet>`,
		name = "S",
	)
	defer delete(fbook)
	testkit.expect_edit_refusal(t, xlsx_ops(), fbook, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_element(ov, rh, 0), nil)
	}, .Format_Impossible, .Bad_Order)
}

@(test)
wave3b_ods_mid_delete_new_col_and_workbook_sheets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	jdoc, jerr := json.build(transmute([]u8)string(`{"A":[{"k":"x","v":1},{"k":"y","v":2},{"k":"z","v":3}],"B":[{"n":10}]}`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)
	ods, _, werr := sheet.write(&jdoc, .Ods)
	testing.expect_value(t, werr, nil)
	defer delete(ods)

	// 1. Mid-sheet delete + new column on single-sheet ODS.
	sheet_a_ctx := Sheet_Edit_Ctx{spec = .Ods, opts = {format = sheet.Sheet_Options{sheet = "A"}}}
	if cres, ok := testkit.run_edit(t, sheet_ops(&sheet_a_ctx), ods, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_element(ov, rh, 0), nil)
		_, se := edit.set_path(ov, {tape.Index(0), tape.Name("extra")}, {kind = .String, text = "yes"})
		testing.expect_value(t, se, nil)
	}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Ods, sheet_a_ctx.opts)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		testing.expect_value(t, tape.child_count(&doc2, tape.ROOT, doc2.nodes[tape.ROOT]), 2)
		r2 := tape.Reader{doc = &doc2}
		row0, _ := tape.element(r2, tape.ROOT, 0)
		kn, _ := tape.member(r2, row0, "k")
		kbuf: [32]u8
		ks, _ := tape.node_text(&doc2, doc2.nodes[kn], kbuf[:])
		testing.expect_value(t, ks, "y")
		en, ep := tape.member(r2, row0, "extra")
		testing.expect_value(t, ep, tape.Presence.Found)
		ebuf: [32]u8
		es, _ := tape.node_text(&doc2, doc2.nodes[en], ebuf[:])
		testing.expect_value(t, es, "yes")
	}

	// 2. Rename, delete, and add worksheets in `--all-sheets` ODS.
	all_ctx := Sheet_Edit_Ctx{spec = .Ods, opts = {format = sheet.Sheet_Options{all_sheets = true}}}
	if cres, ok := testkit.run_edit(t, sheet_ops(&all_ctx), ods, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.rename_member(ov, rh, "A", "Alpha"), nil)
		testing.expect_value(t, edit.del_member(ov, rh, "B"), nil)
		arr_h, _ := edit.insert_member(ov, rh, -1, "Gamma", {kind = .Array})
		nr, _ := edit.insert_element(ov, arr_h, -1, {kind = .Object})
		_, _ = edit.insert_member(ov, nr, -1, "c", {kind = .Int, i = 42})
	}); ok {
		defer edit.destroy_commit_result(&cres)
		doc2, berr2 := sheet.build(cres.bytes, .Ods, all_ctx.opts)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		r2 := tape.Reader{doc = &doc2}
		_, pa := tape.member(r2, tape.ROOT, "Alpha")
		_, pb := tape.member(r2, tape.ROOT, "B")
		gn, pg := tape.member(r2, tape.ROOT, "Gamma")
		testing.expect(t, pa == .Found && pb == .Missing && pg == .Found)
		g0, _ := tape.element(r2, gn, 0)
		cn, _ := tape.member(r2, g0, "c")
		nv, nok := tape.node_number(&doc2, cn)
		testing.expect(t, nok && i64(nv.bits) == 42)
	}
}

@(test)
wave4_xlsx_streaming_records_parity_and_early_exit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a 1,500-row XLSX workbook and verify streaming `records_scan`:
	// 1) early exit after 5 rows succeeds cleanly without materializing all 1,500 rows,
	// 2) full streaming scan matches `build()` on row count and spot-checked values.
	jb := strings.builder_make()
	defer strings.builder_destroy(&jb)
	strings.write_byte(&jb, '[')
	for i in 0 ..< 1500 {
		if i > 0 { strings.write_byte(&jb, ',') }
		strings.write_string(&jb, `{"id":`)
		strings.write_int(&jb, i)
		strings.write_string(&jb, `,"name":"row_`)
		strings.write_int(&jb, i)
		strings.write_string(&jb, `"}`)
	}
	strings.write_byte(&jb, ']')

	xlsx := write_json_sheet(t, strings.to_string(jb), .Xlsx)
	defer delete(xlsx)

	// 1. Early exit after 5 rows (1 batch of 5).
	{
		rec := sheet.records_open(xlsx, .Elements, .Xlsx)
		defer tape.destroy(&rec)
		r_out: [5]tape.Record
		d_out: [5]tape.Document
		n := sheet.records_scan(&rec, nil, r_out[:], d_out[:], {keep_origins = true})
		testing.expect_value(t, n, 5)
		testing.expect_value(t, rec.err, nil)
		testing.expect(t, rec.at == .Open, "stream must stay Open after early exit")
		r := tape.Reader{doc = &d_out[4]}
		id_n, p := tape.member(r, tape.ROOT, "id")
		testing.expect_value(t, p, tape.Presence.Found)
		nv, nok := tape.node_number(&d_out[4], id_n)
		testing.expect(t, nok && i64(nv.bits) == 4)
	}

	// 2. Full streaming scan yields all 1,500 rows cleanly to EOF.
	{
		rec := sheet.records_open(xlsx, .Elements, .Xlsx)
		defer tape.destroy(&rec)
		r_out: [64]tape.Record
		d_out: [64]tape.Document
		total := 0
		last_id := i64(-1)
		for {
			n := sheet.records_scan(&rec, nil, r_out[:], d_out[:])
			if n == 0 { break }
			for i in 0 ..< n {
				r := tape.Reader{doc = &d_out[i]}
				id_n, _ := tape.member(r, tape.ROOT, "id")
				nv, _ := tape.node_number(&d_out[i], id_n)
				last_id = i64(nv.bits)
			}
			total += n
		}
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, total, 1500)
		testing.expect_value(t, last_id, i64(1499))
	}
}

@(test)
review_regression_stream_col_offset_dim_formulas_and_fill_merged_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Streaming `records_open` with `range = "Z1:AB3"` (`col_offset = 25`) and blank header cell in AA1
	//    must emit logical column letter `"AA"` without out-of-bounds panic or heap overflow.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="Z1:AB3"/><sheetData>` +
			`<row r="1"><c r="Z1" t="inlineStr"><is><t>k</t></is></c><c r="AB1" t="inlineStr"><is><t>v</t></is></c></row>` +
			`<row r="2"><c r="Z2"><v>1</v></c><c r="AA2"><v>2</v></c><c r="AB2"><v>3</v></c></row>` +
			`<row r="3"><c r="Z3"><v>4</v></c><c r="AA3"><v>5</v></c><c r="AB3"><v>6</v></c></row>` +
			`</sheetData></worksheet>`
		xlsx := make_minimal_xlsx(ws)
		defer delete(xlsx)

		ro := tape.Options{format = sheet.Sheet_Options{sheet = "Z1:AB3", selector = .Range}}
		rec := sheet.records_open(xlsx, .Elements, .Xlsx, ro)
		defer tape.destroy(&rec)
		r_out: [4]tape.Record
		d_out: [4]tape.Document
		n := sheet.records_scan(&rec, nil, r_out[:], d_out[:])
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, n, 2)
		if n == 2 {
			// Blank header cell at logical col 1 (`AA1`) receives logical letter `"B"`, matching `build()`.
			r := tape.Reader{doc = &d_out[0]}
			b_n, p := tape.member(r, tape.ROOT, "B")
			testing.expect_value(t, p, tape.Presence.Found)
			nv, nok := tape.node_number(&d_out[0], b_n)
			testing.expect(t, nok && i64(nv.bits) == 2)
		}
		bdoc, berr := sheet.build(xlsx, .Xlsx, ro)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&bdoc)
		br := tape.Reader{doc = &bdoc}
		brow0, _ := tape.element(br, tape.ROOT, 0)
		_, bp := tape.member(br, brow0, "B")
		testing.expect_value(t, bp, tape.Presence.Found)
	}

	// 2. Oversized `<dimension ref="A1:E2"/>` on a 2-column headed sheet matches `build()` width (2 cols, not 5).
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:E2"/><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>a</t></is></c><c r="B1" t="inlineStr"><is><t>b</t></is></c></row>` +
			`<row r="2"><c r="A2"><v>10</v></c><c r="B2"><v>20</v></c></row>` +
			`</sheetData></worksheet>`
		xlsx := make_minimal_xlsx(ws)
		defer delete(xlsx)

		rec := sheet.records_open(xlsx, .Elements, .Xlsx)
		defer tape.destroy(&rec)
		r_out: [4]tape.Record
		d_out: [4]tape.Document
		n := sheet.records_scan(&rec, nil, r_out[:], d_out[:])
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, n, 1)
		if n == 1 {
			_, pc := tape.member(tape.Reader{doc = &d_out[0]}, tape.ROOT, "C")
			testing.expect_value(t, pc, tape.Presence.Missing)
		}
	}

	// 3. Interior formula-only row keeps `.Formula` fact and `.Formulas` flag in streaming scan.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:A4"/><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>x</t></is></c></row>` +
			`<row r="2"><c r="A2"><v>1</v></c></row>` +
			`<row r="3"><c r="A3"><f>A2+1</f></c></row>` +
			`<row r="4"><c r="A4"><v>3</v></c></row>` +
			`</sheetData></worksheet>`
		xlsx := make_minimal_xlsx(ws)
		defer delete(xlsx)

		rec := sheet.records_open(xlsx, .Elements, .Xlsx)
		defer tape.destroy(&rec)
		r_out: [4]tape.Record
		d_out: [4]tape.Document
		n := sheet.records_scan(&rec, nil, r_out[:], d_out[:])
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, n, 3)
		if n == 3 {
			r := tape.Reader{doc = &d_out[1]}
			xn, px := tape.member(r, tape.ROOT, "x")
			testing.expect_value(t, px, tape.Presence.Found)
			found_f := false
			for f in tape.facts_of(&d_out[1], xn) {
				if f.kind == .Formula && string(tape.fact_body(&d_out[1], f)) == "=A2+1" {
					found_f = true
				}
			}
			testing.expect(t, found_f, "interior formula-only row must keep .Formula fact")
			testing.expect(t, .Formulas in d_out[1].flags, "streamed formula row must set .Formulas flag")
		}
	}

	// 4. `applyNumberFormat="1"` with `numFmtId="0"` overrides inherited `cellStyleXfs` date format back to General.
	{
		styles := `<?xml version="1.0" encoding="UTF-8"?>` +
			`<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
			`<cellStyleXfs count="2"><xf numFmtId="0"/><xf numFmtId="14"/></cellStyleXfs>` +
			`<cellXfs count="3">` +
			`<xf numFmtId="0" xfId="0"/>` +
			`<xf numFmtId="0" xfId="1" applyNumberFormat="0"/>` +
			`<xf numFmtId="0" xfId="1" applyNumberFormat="1"/>` +
			`</cellXfs></styleSheet>`
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>d</t></is></c><c r="B1" t="inlineStr"><is><t>n</t></is></c></row>` +
			`<row r="2"><c r="A2" s="1"><v>45000</v></c><c r="B2" s="2"><v>45000</v></c></row>` +
			`</sheetData></worksheet>`
		xlsx := make_minimal_xlsx(ws, styles = styles)
		defer delete(xlsx)

		doc, berr := sheet.build(xlsx, .Xlsx)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		r := tape.Reader{doc = &doc}
		row0, _ := tape.element(r, tape.ROOT, 0)
		dn, _ := tape.member(r, row0, "d")
		nn, _ := tape.member(r, row0, "n")
		testing.expect_value(t, doc.nodes[dn].kind, tape.Kind.String)
		testing.expect_value(t, doc.nodes[nn].kind, tape.Kind.Number)
		nv, nok := tape.node_number(&doc, nn)
		testing.expect(t, nok && i64(nv.bits) == 45000)
	}

	// 5. `apply_fill_merged` honors `budget.nodes` on huge merge expansion.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>h</t></is></c></row>` +
			`<row r="2"><c r="A2"><v>7</v></c></row>` +
			`</sheetData><mergeCells count="1"><mergeCell ref="A2:Z20"/></mergeCells></worksheet>`
		xlsx := make_minimal_xlsx(ws)
		defer delete(xlsx)

		doc, berr := sheet.build(xlsx, .Xlsx, {
			format = sheet.Sheet_Options{flags = {.Fill_Merged}},
			budget = {nodes = 20},
		})
		if berr == nil {
			tape.destroy(&doc)
		}
		_, is_ex := berr.(tape.Exceeded)
		testing.expectf(t, is_ex, "expected Exceeded from fill_merged budget check, got %v", berr)
	}

	// 6. `.Fill_Merged` sets `Sheet_Map_Flag.Fill_Merged` and disables lossless `.bstury` archive restore.
	{
		ws := `<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>h</t></is></c><c r="B1" t="inlineStr"><is><t>k</t></is></c></row>` +
			`<row r="2"><c r="A2" t="inlineStr"><is><t>x</t></is></c><c r="B2"><v>1</v></c></row>` +
			`<row r="3"><c r="B3"><v>2</v></c></row>` +
			`</sheetData><mergeCells count="1"><mergeCell ref="A2:A3"/></mergeCells></worksheet>`
		xlsx := make_minimal_xlsx(ws)
		defer delete(xlsx)
		doc, berr := sheet.build(xlsx, .Xlsx, {format = sheet.Sheet_Options{flags = {.Fill_Merged}}})
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		sm, mok := tape.sheet_map_view(&doc.ext.sheet)
		testing.expect(t, mok && .Fill_Merged in sm.flags)
		orig_fmt := doc.format
		fake_fmt := orig_fmt^
		fake_fmt.name = "bstury"
		doc.format = &fake_fmt
		out, _, werr := sheet.write(&doc, .Xlsx)
		doc.format = orig_fmt
		testing.expect_value(t, werr, nil)
		defer delete(out)
		testing.expect(t, string(out) != string(xlsx))
		re, rerr := sheet.build(out, .Xlsx)
		testing.expect_value(t, rerr, nil)
		defer tape.destroy(&re)
		row1, _ := tape.element(tape.Reader{doc = &re}, tape.ROOT, 1)
		h1, _ := tape.member(tape.Reader{doc = &re}, row1, "h")
		testing.expect_value(t, testkit.scalar_text(&re, h1), "x")
	}
}

@(test)
review_regression_surgical_edit_safety_and_workbook_metadata :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Mid-sheet row delete + comment insert in same commit is refused (`.Bad_Order`).
	{
		xlsx := write_json_sheet(t, `[{"a":1},{"a":2},{"a":3}]`, .Xlsx)
		defer delete(xlsx)

		testkit.expect_edit_refusal(t, xlsx_ops(), xlsx, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			testing.expect_value(t, edit.del_element(ov, rh, 0), nil)
			testing.expect_value(t, edit.set_fact(ov, sheet_cell_handle(ov, doc, 1, "a"), .Comment, {"note"}), nil)
		}, .Format_Impossible, .Bad_Order)
	}

	// 2. Deleting first XLSX sheet remaps `activeTab` and `localSheetId` and drops deleted sheet's comments part.
	{
		wb_xml := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
			`<bookViews><workbookView activeTab="1"/></bookViews>` +
			`<sheets><sheet name="DropMe" sheetId="1" r:id="rId1"/><sheet name="KeepMe" sheetId="2" r:id="rId2"/></sheets>` +
			`<definedNames><definedName name="OldName" localSheetId="0">DropMe!$A$1</definedName><definedName name="KeepName" localSheetId="1">KeepMe!$A$1</definedName></definedNames>` +
			`</workbook>`
		wb_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
			`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
			`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>` +
			`</Relationships>`
		ct_xml := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
			`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
			`<Default Extension="xml" ContentType="application/xml"/>` +
			`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
			`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
			`<Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
			`<Override PartName="/xl/comments1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"/>` +
			`</Types>`
		root_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
			`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>` +
			`</Relationships>`
		s1_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
			`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../comments1.xml"/>` +
			`</Relationships>`
		c1_xml := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><authors><author/></authors>` +
			`<commentList><comment ref="A2" authorId="0"><text><t>bye</t></text></comment></commentList></comments>`
		ws_xml := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row>` +
			`<row r="2"><c r="A2"><v>1</v></c></row></sheetData></worksheet>`
		xlsx := build_raw_zip({
			{name = "[Content_Types].xml", data = transmute([]u8)ct_xml},
			{name = "_rels/.rels", data = transmute([]u8)root_rels},
			{name = "xl/workbook.xml", data = transmute([]u8)wb_xml},
			{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)wb_rels},
			{name = "xl/worksheets/sheet1.xml", data = transmute([]u8)ws_xml},
			{name = "xl/worksheets/_rels/sheet1.xml.rels", data = transmute([]u8)s1_rels},
			{name = "xl/comments1.xml", data = transmute([]u8)c1_xml},
			{name = "xl/worksheets/sheet2.xml", data = transmute([]u8)ws_xml},
		})
		defer delete(xlsx)

		all_ctx := Sheet_Edit_Ctx{spec = .Xlsx, opts = {format = sheet.Sheet_Options{all_sheets = true}}}
		if cres, ok := testkit.run_edit(t, sheet_ops(&all_ctx), xlsx, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			testing.expect_value(t, edit.del_member(ov, rh, "DropMe"), nil)
		}); ok {
			defer edit.destroy_commit_result(&cres)
			entries := parse_zip_entries_raw(cres.bytes)
			defer delete(entries)
			testing.expect(t, !("xl/comments1.xml" in entries), "deleted sheet's comments1.xml must be dropped")
			wb_out := inflate_raw_entry(entries["xl/workbook.xml"])
			defer delete(wb_out)
			wb_s := string(wb_out)
			testing.expect(t, strings.contains(wb_s, `activeTab="0"`), wb_s)
			testing.expect(t, !strings.contains(wb_s, `OldName`), wb_s)
			testing.expect(t, strings.contains(wb_s, `name="KeepName" localSheetId="0"`), wb_s)
		}
	}

	// 3. Adding worksheet with `header_row = 3` places header at row 3 on both XLSX and ODS,
	//    and ODS inserts new `<table:table>` BEFORE `<table:named-expressions>`.
	{
		ods := make_ods_book(
			`<table:table table:name="S1">` +
			`<table:table-row table:number-rows-repeated="2"/>` +
			`<table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row>` +
			`<table:table-row><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell></table:table-row>` +
			`</table:table>` +
			`<table:named-expressions><table:named-range table:name="MyRange" table:cell-range-address="S1.A3:A4"/></table:named-expressions>`,
		)
		defer delete(ods)

		ro := tape.Options{format = sheet.Sheet_Options{all_sheets = true, header_row = 3}}
		ods_ctx := Sheet_Edit_Ctx{spec = .Ods, opts = ro}
		if cres, ok := testkit.run_edit(t, sheet_ops(&ods_ctx), ods, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			nh, _ := edit.insert_member(ov, rh, -1, "S2", {kind = .Array})
			nr, _ := edit.insert_element(ov, nh, -1, {kind = .Object})
			_, _ = edit.insert_member(ov, nr, -1, "val", {kind = .Int, i = 99})
		}); ok {
			defer edit.destroy_commit_result(&cres)
			cs := zip_entry_xml(t, cres.bytes, "content.xml")
			defer delete(cs)
			s2_idx := strings.index(cs, `table:name="S2"`)
			ne_idx := strings.index(cs, `<table:named-expressions>`)
			testing.expect(t, s2_idx > 0 && ne_idx > s2_idx, "new ODS table must be inserted before <table:named-expressions>")

			doc2, berr2 := sheet.build(cres.bytes, .Ods, ro)
			testing.expect_value(t, berr2, nil)
			defer tape.destroy(&doc2)
			r2 := tape.Reader{doc = &doc2}
			s2n, p2 := tape.member(r2, tape.ROOT, "S2")
			testing.expect_value(t, p2, tape.Presence.Found)
			row0, _ := tape.element(r2, s2n, 0)
			vn, _ := tape.member(r2, row0, "val")
			nv, nok := tape.node_number(&doc2, vn)
			testing.expect(t, nok && i64(nv.bits) == 99)
		}
	}
}
