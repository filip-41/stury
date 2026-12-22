package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

// OOXML/ODS helpers for hand-crafted spreadsheet fixtures (using `testkit.build_stored_zip`).

@(private = "file")
Test_Xlsx_Sheet :: struct {
	name: string,
	body: string, // XML inside <worksheet ...>...</worksheet>
	rels: string, // optional inner <Relationship .../> elements for sheetN.xml.rels
}

@(private = "file")
Test_Xlsx_Spec :: struct {
	sheets:        []Test_Xlsx_Sheet,
	defined_names: string,
	table_xml:     string,
	comments_xml:  string,
	vba_payload:   string,
	macro_enabled: bool,
}

@(private = "file")
make_test_xlsx :: proc(spec: Test_Xlsx_Spec) -> []u8 {
	ct := strings.builder_make(); defer strings.builder_destroy(&ct)
	wb := strings.builder_make(); defer strings.builder_destroy(&wb)
	rels := strings.builder_make(); defer strings.builder_destroy(&rels)

	strings.write_string(&ct, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>`)
	if spec.vba_payload != "" || spec.macro_enabled {
		strings.write_string(&ct, `<Default Extension="bin" ContentType="application/vnd.ms-office.vbaProject"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.ms-excel.sheet.macroEnabled.main+xml"/>`)
	} else {
		strings.write_string(&ct, `<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>`)
	}

	strings.write_string(&wb, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>`)
	strings.write_string(&rels, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">`)

	entries := make([dynamic]testkit.Stored_Zip_Entry); defer delete(entries)
	owned := make([dynamic]string); defer { for s in owned { delete(s) }; delete(owned) }

	for s, idx in spec.sheets {
		n := idx + 1
		fmt.sbprintf(&ct, `<Override PartName="/xl/worksheets/sheet%d.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`, n)
		fmt.sbprintf(&wb, `<sheet name="%s" sheetId="%d" r:id="rId%d"/>`, s.name, n, n)
		fmt.sbprintf(&rels, `<Relationship Id="rId%d" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet%d.xml"/>`, n, n)

		ws_name := fmt.aprintf("xl/worksheets/sheet%d.xml", n); append(&owned, ws_name)
		ws_xml := fmt.aprintf(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">%s</worksheet>`, s.body); append(&owned, ws_xml)
		append(&entries, testkit.Stored_Zip_Entry{ws_name, ws_xml})

		if s.rels != "" {
			r_name := fmt.aprintf("xl/worksheets/_rels/sheet%d.xml.rels", n); append(&owned, r_name)
			r_xml := fmt.aprintf(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">%s</Relationships>`, s.rels); append(&owned, r_xml)
			append(&entries, testkit.Stored_Zip_Entry{r_name, r_xml})
		}
	}
	strings.write_string(&wb, `</sheets>`)
	if spec.defined_names != "" {
		fmt.sbprintf(&wb, `<definedNames>%s</definedNames>`, spec.defined_names)
	}
	strings.write_string(&wb, `</workbook>`)

	if spec.table_xml != "" {
		strings.write_string(&ct, `<Override PartName="/xl/tables/table1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"/>`)
		append(&entries, testkit.Stored_Zip_Entry{"xl/tables/table1.xml", spec.table_xml})
	}
	if spec.comments_xml != "" {
		strings.write_string(&ct, `<Override PartName="/xl/comments1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"/>`)
		append(&entries, testkit.Stored_Zip_Entry{"xl/comments1.xml", spec.comments_xml})
	}
	if spec.vba_payload != "" {
		fmt.sbprintf(&rels, `<Relationship Id="rId%d" Type="http://schemas.microsoft.com/office/2006/relationships/vbaProject" Target="vbaProject.bin"/>`, len(spec.sheets) + 1)
		append(&entries, testkit.Stored_Zip_Entry{"xl/vbaProject.bin", spec.vba_payload})
	}
	strings.write_string(&ct, `</Types>`)
	strings.write_string(&rels, `</Relationships>`)

	all := make([dynamic]testkit.Stored_Zip_Entry, 0, len(entries) + 3); defer delete(all)
	append(&all,
		testkit.Stored_Zip_Entry{"[Content_Types].xml", strings.to_string(ct)},
		testkit.Stored_Zip_Entry{"xl/workbook.xml", strings.to_string(wb)},
		testkit.Stored_Zip_Entry{"xl/_rels/workbook.xml.rels", strings.to_string(rels)},
	)
	append(&all, ..entries[:])
	return testkit.build_stored_zip(all[:])
}

@(private = "file")
make_test_ods :: proc(spreadsheet_body: string) -> []u8 {
	content := strings.concatenate({
		`<?xml version="1.0" encoding="UTF-8"?>`,
		`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">`,
		`<office:body><office:spreadsheet>`,
		spreadsheet_body,
		`</office:spreadsheet></office:body></office:document-content>`,
	})
	defer delete(content)
	return testkit.build_stored_zip({
		{name = "mimetype", data = "application/vnd.oasis.opendocument.spreadsheet"},
		{name = "content.xml", data = content},
	})
}

@(test)
cli_xlsx_ods_convert_query_sheet_selection_and_streaming :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Streaming CSV -> XLSX via `stury --infer --to xlsx . data.csv` (Columnar_Writer!).
	csv_f := write_tmp_str(t, dir, "cities.csv", "id,city,pop\n1,Prague,1300000\n2,Oslo,700000\n"); defer delete(csv_f)

	rx := invoke({"--infer", "--to", "xlsx", ".", csv_f}); defer run_out_destroy(&rx)
	testing.expectf(t, rx.code == 0, "csv -> xlsx query failed: %s", rx.stderr)
	testing.expect(t, len(rx.stdout) >= 22 && rx.stdout[:4] == "PK\x03\x04", "xlsx ZIP magic")
	xlsx_f := write_tmp_file(t, dir, "cities.xlsx", transmute([]u8)rx.stdout); defer delete(xlsx_f)

	// 2-3. Query XLSX by extension (row-per-record default framing), `-s` slurp, and `--no-header`.
	expect_cli(t, {"-c", ".city", xlsx_f}, want_stdout = "\"Prague\"\n\"Oslo\"\n")
	expect_cli(t, {"-c", "-s", ".[1].pop", xlsx_f}, want_stdout = "700000\n")
	expect_cli(t, {"-c", "--no-header", ".", xlsx_f}, want_stdout = "[\"id\",\"city\",\"pop\"]\n[1,\"Prague\",1300000]\n[2,\"Oslo\",700000]\n")

	// 4. `fmt --to ods` from XLSX + `check` on both.
	ro := invoke({"fmt", "--to", "ods", xlsx_f}); defer run_out_destroy(&ro)
	testing.expectf(t, ro.code == 0, "fmt xlsx -> ods failed: %s", ro.stderr)
	ods_f := write_tmp_file(t, dir, "cities.ods", transmute([]u8)ro.stdout); defer delete(ods_f)
	for p in ([2]string{xlsx_f, ods_f}) {
		expect_cli(t, {"check", p})
	}

	// 5. Multi-sheet workbook round-trip via `fmt --to xlsx` / `--to ods`, `path#Sheet`, and `--all-sheets`.
	MULTI_SRC :: `{"Users":[{"id":1,"name":"Ada"}],"Orders":[{"oid":99,"total":42.5}]}`
	multi_f := write_tmp_str(t, dir, "multi.json", MULTI_SRC); defer delete(multi_f)

	for pair in ([2]struct{ext, fname: string}{{"xlsx", "multi.xlsx"}, {"ods", "multi.ods"}}) {
		rm := invoke({"fmt", "--to", pair.ext, multi_f}); defer run_out_destroy(&rm)
		testing.expectf(t, rm.code == 0, "multi fmt --to %s failed: %s", pair.ext, rm.stderr)
		mf := write_tmp_file(t, dir, pair.fname, transmute([]u8)rm.stdout); defer delete(mf)

		mf_orders := strings.concatenate({mf, "#Orders"}, context.temp_allocator)
		mf_idx1 := strings.concatenate({mf, "#1"}, context.temp_allocator)
		expect_cli(t, {"-c", ".", mf_orders}, want_stdout = "{\"oid\":99,\"total\":42.5}\n")
		expect_cli(t, {"-c", ".total", mf_idx1}, want_stdout = "42.5\n")
		expect_cli(t, {"-c", "--all-sheets", ".", mf}, want_stdout = MULTI_SRC + "\n")

		// Sheet-to-sheet `fmt --to xlsx` and `fmt --to ods` without `--all-sheets` preserve all sheets and names.
		for dst_ext in ([2]string{"xlsx", "ods"}) {
			rconv := invoke({"fmt", "--to", dst_ext, mf}); defer run_out_destroy(&rconv)
			testing.expectf(t, rconv.code == 0, "fmt %s -> %s failed: %s", pair.ext, dst_ext, rconv.stderr)
			cname := strings.concatenate({"conv_", pair.ext, "_to.", dst_ext}); defer delete(cname)
			cf := write_tmp_file(t, dir, cname, transmute([]u8)rconv.stdout); defer delete(cf)
			expect_cli(t, {"-c", "--all-sheets", ".", cf}, want_stdout = MULTI_SRC + "\n")
		}

		// `--all-sheets -s --to xlsx` round-trips workbook cleanly when unwrapped via `.[0]`.
		if pair.ext == "xlsx" {
			rsx := invoke({"--all-sheets", "-s", "--to", "xlsx", ".[0]", mf}); defer run_out_destroy(&rsx)
			testing.expectf(t, rsx.code == 0, "--all-sheets -s --to xlsx failed: %s", rsx.stderr)
			sxf := write_tmp_file(t, dir, "slurp_out.xlsx", transmute([]u8)rsx.stdout); defer delete(sxf)
			expect_cli(t, {"-c", "--all-sheets", ".", sxf}, want_stdout = MULTI_SRC + "\n")
		}
	}

	// 6. `path#Sheet` and `--all-sheets` are mutually exclusive; removed `--sheet` flag exits 2.
	xlsx_s1 := strings.concatenate({xlsx_f, "#S1"}, context.temp_allocator)
	expect_cli(t, {"--all-sheets", ".", xlsx_s1}, want_code = 2)
	expect_cli(t, {"--sheet", "S1", ".", multi_f}, want_code = 2)

	// 8. `stury.toml` rule format match still applies `--all-sheets` `.Single` framing override.
	rm_dat := invoke({"fmt", "--to", "xlsx", multi_f}); defer run_out_destroy(&rm_dat)
	testing.expect_value(t, rm_dat.code, 0)
	dat_f := write_tmp_file(t, dir, "workbook.dat", transmute([]u8)rm_dat.stdout); defer delete(dat_f)
	cfg_f := write_tmp_str(t, dir, "stury.toml", "version = 1\n[[rules]]\nfiles = [\"*.dat\"]\nformat = \"xlsx\"\n"); defer delete(cfg_f)
	expect_cli(t, {"-c", "--config", cfg_f, "--all-sheets", ".", dat_f}, want_stdout = MULTI_SRC + "\n")

	// 9. `--to xlsx` with a nested column reports nested-cell refusal with JSON pointer.
	{
		rn := invoke_str({"--to", "xlsx", "."}, `[{"id":1,"tags":[1,2]}]`); defer run_out_destroy(&rn)
		testing.expect(t, rn.code != 0, "nested xlsx write must fail")
		testing.expect(t, strings.contains(rn.stderr, "nested array or object cannot be spelled as a table cell"), rn.stderr)
		testing.expect(t, strings.contains(rn.stderr, "/0/tags"), rn.stderr)
	}
}

@(test)
cli_sheet_dates_header_row_and_value_only_warning :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. TOML native dates -> XLSX serials -> JSON strings, and back to bare TOML dates.
	toml_src := "[[items]]\nd = 2026-01-02\nt = 09:00:00\n\n[[items]]\nd = 2026-01-03\nt = 10:00:00\n"
	rt := invoke_str({"fmt", "--to", "xlsx"}, toml_src); defer run_out_destroy(&rt)
	testing.expectf(t, rt.code == 0, "toml -> xlsx failed: %s", rt.stderr)
	testing.expect_value(t, rt.stderr, "")
	xlsx_f := write_tmp_file(t, dir, "dates.xlsx", transmute([]u8)rt.stdout); defer delete(xlsx_f)

	expect_cli(t, {"fmt", "--to", "json", xlsx_f}, want_stdout = "[\n  {\n    \"d\": \"2026-01-02\",\n    \"t\": \"09:00:00\"\n  },\n  {\n    \"d\": \"2026-01-03\",\n    \"t\": \"10:00:00\"\n  }\n]\n")

	ro := invoke({"-s", "-c", "--to", "toml", ".[0]", xlsx_f}); defer run_out_destroy(&ro)
	testing.expectf(t, ro.code == 0, "xlsx -> toml failed: %s", ro.stderr)
	testing.expect(t, strings.contains(ro.stdout, "2026-01-02") && !strings.contains(ro.stdout, `"2026-01-02"`), ro.stdout)

	// 2. `--header-row 2` aligns the header to worksheet row 2; invalid values and non-sheet inputs exit 2.
	expect_cli(t, {"-c", "--header-row", "2", ".", xlsx_f}, want_stdout = "{\"2026-01-02\":\"2026-01-03\",\"09:00:00\":\"10:00:00\"}\n")
	json_f := write_tmp_str(t, dir, "plain.json", `[{"a":1}]`); defer delete(json_f)
	for bad in ([5][]string{
		{"--header-row", "0", ".", xlsx_f},
		{"--header-row", "abc", ".", xlsx_f},
		{"--header-row", "70000", ".", xlsx_f},
		{"--header-row", "2", ".", json_f},
		{"--skip-hidden-cols", ".", json_f},
	}) {
		expect_cli(t, bad, want_code = 2)
	}

	// 3. Value-only warning: an ODS workbook with a formula cell and a spanned (merged) cell
	// warns loudly on `fmt --to xlsx`, and stays silent on reads that lose nothing.
	ods_bytes := make_test_ods(
		`<table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>n</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>m</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell table:formula="of:=1+2" office:value-type="float" office:value="3"><text:p>3</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="float" office:value="4" table:number-columns-spanned="2"><text:p>4</text:p></table:table-cell></table:table-row>` +
		`</table:table>`,
	)
	defer delete(ods_bytes)
	ods_f := write_tmp_file(t, dir, "extras.ods", ods_bytes); defer delete(ods_f)

	rw := invoke({"fmt", "--to", "xlsx", ods_f}); defer run_out_destroy(&rw)
	testing.expectf(t, rw.code == 0, "ods -> xlsx failed: %s", rw.stderr)
	testing.expectf(t, strings.contains(rw.stderr, "value-only") && strings.contains(rw.stderr, "merges"), "expected value-only merge warning, got: %s", rw.stderr)
	ods_to_xlsx_f := write_tmp_file(t, dir, "from_ods.xlsx", transmute([]u8)rw.stdout); defer delete(ods_to_xlsx_f)
	expect_cli(t, {"-c", ".n.@formula", ods_to_xlsx_f}, want_stdout = "\"=1+2\"\n")

	rq := invoke({"fmt", "--to", "json", ods_f}); defer run_out_destroy(&rq)
	testing.expectf(t, rq.code == 0, "ods -> json failed: %s", rq.stderr)
	testing.expect_value(t, rq.stderr, "")

	// Same-format rewrite without `--to` preserves formulas while warning on dropped merges.
	rsame := invoke({"fmt", ods_f}); defer run_out_destroy(&rsame)
	testing.expectf(t, rsame.code == 0, "same-format ods fmt failed: %s", rsame.stderr)
	testing.expect(t, len(rsame.stdout) >= 4 && rsame.stdout[:4] == "PK\x03\x04", "same-format ods fmt must emit a workbook")
	testing.expectf(t, strings.contains(rsame.stderr, "value-only") && strings.contains(rsame.stderr, "merges"), "expected value-only merge warning on same-format fmt, got: %s", rsame.stderr)

	// Query/render writes go through the token tape: source-side dropped-facts watch still surfaces the warning.
	for dst in ([2]string{"xlsx", "ods"}) {
		rq2 := invoke({"--to", dst, ".", ods_f}); defer run_out_destroy(&rq2)
		testing.expectf(t, rq2.code == 0, "query --to %s failed: %s", dst, rq2.stderr)
		testing.expect(t, len(rq2.stdout) >= 4 && rq2.stdout[:4] == "PK\x03\x04", "query --to %s must emit a workbook", dst)
		testing.expectf(t, strings.contains(rq2.stderr, "value-only") && strings.contains(rq2.stderr, "formulas") && strings.contains(rq2.stderr, "merges"), "expected value-only warning on query --to %s, got: %s", dst, rq2.stderr)
	}

	// CI report mode: warning becomes a warning-level report entry (stderr stays clean).
	rci := invoke({"fmt", "--check", "--report", "json", ods_f}); defer run_out_destroy(&rci)
	testing.expect_value(t, rci.code, 1)
	testing.expect_value(t, rci.stderr, "")
	testing.expectf(t, strings.contains(rci.stdout, `"fmt.value_only"`) && strings.contains(rci.stdout, `"warning"`), "expected fmt.value_only warning in report, got: %s", rci.stdout)

	// XLSX parity for the same-format rewrite: a formula+merge workbook warns with no `--to`.
	xlsx_bytes := make_test_xlsx({
		sheets = {{
			name = "S",
			body = `<sheetData>` +
				`<row r="1"><c r="A1" t="inlineStr"><is><t>n</t></is></c><c r="B1" t="inlineStr"><is><t>m</t></is></c></row>` +
				`<row r="2"><c r="A2"><f>1+2</f><v>3</v></c><c r="B2"><v>4</v></c></row>` +
				`</sheetData><mergeCells count="1"><mergeCell ref="A1:B1"/></mergeCells>`,
		}},
	})
	defer delete(xlsx_bytes)
	xlsx_f2 := write_tmp_file(t, dir, "extras.xlsx", xlsx_bytes); defer delete(xlsx_f2)

	rxsame := invoke({"fmt", xlsx_f2}); defer run_out_destroy(&rxsame)
	testing.expectf(t, rxsame.code == 0, "same-format xlsx fmt failed: %s", rxsame.stderr)
	testing.expectf(t, strings.contains(rxsame.stderr, "value-only") && strings.contains(rxsame.stderr, "merges"), "expected value-only merge warning on same-format xlsx fmt, got: %s", rxsame.stderr)

	// Dropped cell comments warn loudly (even without `--facts`) on token-mediated query writes to XLSX.
	xlsx_cmt := make_test_xlsx({
		sheets = {{
			name = "S",
			body = `<sheetData>` +
				`<row r="1"><c r="A1" t="inlineStr"><is><t>v</t></is></c></row>` +
				`<row r="2"><c r="A2"><v>7</v></c></row>` +
				`</sheetData>`,
			rels = `<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../comments1.xml"/>`,
		}},
		comments_xml = `<?xml version="1.0"?><comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><authors><author>a</author></authors><commentList><comment ref="A2" authorId="0"><text><t>note</t></text></comment></commentList></comments>`,
	})
	defer delete(xlsx_cmt)
	xlsx_cf := write_tmp_file(t, dir, "commented.xlsx", xlsx_cmt); defer delete(xlsx_cf)
	rcmt := invoke({"--to", "xlsx", ".", xlsx_cf}); defer run_out_destroy(&rcmt)
	testing.expectf(t, rcmt.code == 0 && strings.contains(rcmt.stderr, "value-only") && strings.contains(rcmt.stderr, "comments"), "expected value-only comments warning on query --to xlsx, got code=%d stderr=%s", rcmt.code, rcmt.stderr)
}

@(test)
cli_excel_fidelity_facts_selectors_edit_and_inspect :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	vba := "VBA-MACRO-PAYLOAD-0123456789"
	xlsm_bytes := make_test_xlsx({
		sheets = {{
			name = "Sales",
			body = `<dimension ref="B2:E4"/><cols><col min="5" max="5" hidden="1"/></cols><sheetData>` +
				`<row r="2"><c r="B2" t="inlineStr"><is><t>item</t></is></c><c r="C2" t="inlineStr"><is><t>qty</t></is></c><c r="D2" t="inlineStr"><is><t>total</t></is></c><c r="E2" t="inlineStr"><is><t>err</t></is></c></row>` +
				`<row r="3"><c r="B3" t="inlineStr"><is><t>apple</t></is></c><c r="C3"><v>2</v></c><c r="D3"><f t="shared" ref="D3:D4" si="0">C3*10</f><v>20</v></c><c r="E3" t="e"><v>#DIV/0!</v></c></row>` +
				`<row r="4" hidden="1"><c r="B4" t="inlineStr"><is><t>pear</t></is></c><c r="C4"><v>3</v></c><c r="D4"><f t="shared" si="0"/><v>30</v></c><c r="E4"><f>1+2</f><v>3</v></c></row>` +
				`</sheetData><tableParts count="1"><tablePart r:id="rId1"/></tableParts>`,
			rels = `<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/>` +
				`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../comments1.xml"/>`,
		}},
		defined_names = `<definedName name="SalesArea">Sales!$B$2:$E$4</definedName>`,
		table_xml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="SalesTbl" displayName="SalesTbl" ref="B2:E4" headerRowCount="1" totalsRowCount="0"><autoFilter ref="B2:E4"/><tableColumns count="4"><tableColumn id="1" name="item"/><tableColumn id="2" name="qty"/><tableColumn id="3" name="total"/><tableColumn id="4" name="err"/></tableColumns></table>`,
		comments_xml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><authors><author>Alice</author></authors><commentList><comment ref="B3" authorId="0"><text><t>check price</t></text></comment></commentList></comments>`,
		vba_payload = vba,
	})
	defer delete(xlsm_bytes)
	xlsm_f := write_tmp_file(t, dir, "sales.xlsm", xlsm_bytes); defer delete(xlsm_f)

	// 1. `stury inspect` emits extended workbook & sheet metadata.
	rinsp := invoke({"inspect", xlsm_f}); defer run_out_destroy(&rinsp)
	testing.expectf(t, rinsp.code == 0, "inspect xlsm failed: %s", rinsp.stderr)
	for tok in ([?]string{`"has_macros": true`, `"hidden_row_count": 1`, `"hidden_col_count": 1`, `"error_cell_count": 1`, `"SalesTbl"`, `"SalesArea"`}) {
		testing.expectf(t, strings.contains(rinsp.stdout, tok), "inspect missing %s in %s", tok, rinsp.stdout)
	}

	// 2. Query `.@formula` and `.@comment` via `#table:` and `#Sheet!A1:D10` fragments on `.xlsm`.
	xlsm_tbl := strings.concatenate({xlsm_f, "#table:SalesTbl"}, context.temp_allocator)
	xlsm_rng := strings.concatenate({xlsm_f, "#Sales!B2:E4"}, context.temp_allocator)
	expect_cli(t, {"-c", "[.item.@comment, .total.@formula]", xlsm_tbl}, want_stdout = "[[\"check price\"],\"=C3*10\"]\n[null,\"=C4*10\"]\n")
	expect_cli(t, {"-c", ".item", xlsm_rng}, want_stdout = "\"apple\"\n\"pear\"\n")

	// 3. `stury fmt -i` on `.xlsm` is refused to protect VBA macros!
	rfmti := invoke({"fmt", "-i", xlsm_f}); defer run_out_destroy(&rfmti)
	testing.expect(t, rfmti.code != 0, "fmt -i on .xlsm must refuse")
	testing.expect(t, strings.contains(rfmti.stderr, "xlsm") || strings.contains(rfmti.stderr, "macro") || strings.contains(rfmti.stderr, "edit"), rfmti.stderr)

	// 4. `stury edit` on a formula cell refuses by default with `--overwrite-formulas` hint, and succeeds with `--overwrite-formulas`.
	rforb := invoke({"edit", "-s", ".[1].err = 42", xlsm_tbl}); defer run_out_destroy(&rforb)
	testing.expect(t, rforb.code != 0 && strings.contains(rforb.stderr, "--overwrite-formulas"), rforb.stderr)

	rover := invoke({"edit", "--overwrite-formulas", "-s", ".[1].err = 42", xlsm_tbl}); defer run_out_destroy(&rover)
	testing.expectf(t, rover.code == 0, "edit formula cell with --overwrite-formulas failed: %s", rover.stderr)
	testing.expect(t, strings.contains(rover.stdout, vba), "vbaProject.bin must survive surgical edit")
	edited_f := write_tmp_file(t, dir, "edited.xlsm", transmute([]u8)rover.stdout); defer delete(edited_f)
	edited_tbl := strings.concatenate({edited_f, "#table:SalesTbl"}, context.temp_allocator)
	expect_cli(t, {"-c", "[.err, .err.@formula]", edited_tbl}, want_stdout = "[\"#DIV/0!\",null]\n[42,null]\n")

	// 5. Editing a shared-formula master refuses even with `--overwrite-formulas`.
	rmast := invoke({"edit", "--overwrite-formulas", "-s", ".[0].total = 999", xlsm_tbl}); defer run_out_destroy(&rmast)
	testing.expect(t, rmast.code != 0, "shared-formula master must refuse even with --overwrite-formulas")

	// 6. Row-by-row `stury edit` (without `-s`) edits matching rows cleanly while preserving VBA macros.
	rrow := invoke({"edit", `if .item == "apple" then .qty = 99 else . end`, xlsm_tbl}); defer run_out_destroy(&rrow)
	testing.expectf(t, rrow.code == 0 && strings.contains(rrow.stdout, vba), "row-by-row edit failed: %s", rrow.stderr)
	edited_f2 := write_tmp_file(t, dir, "edited2.xlsm", transmute([]u8)rrow.stdout); defer delete(edited_f2)
	edited_tbl2 := strings.concatenate({edited_f2, "#table:SalesTbl"}, context.temp_allocator)
	expect_cli(t, {"-c", ".qty", edited_tbl2}, want_stdout = "99\n3\n")

	// 7. `fmt -i --to xlsx` refuses on `.xlsm`, `#table:` + `--all-sheets` errors, `--table` without `--schema` errors,
	//    `schema infer path#table:NAME` works, and `edit --all-sheets -s` emitting != 1 workbook refuses.
	rfmti_to := invoke({"fmt", "-i", "--to", "xlsx", xlsm_f}); defer run_out_destroy(&rfmti_to)
	testing.expect(t, rfmti_to.code != 0, "fmt -i --to xlsx on .xlsm must still refuse")
	expect_cli(t, {"--table", "SalesTbl", ".", xlsm_f}, want_code = 2)
	expect_cli(t, {"--all-sheets", ".", xlsm_tbl}, want_code = 2, stderr_contains = "--all-sheets")
	expect_cli(t, {"schema", "infer", xlsm_tbl}, stdout_contains = `"item"`)
	rmulti := invoke({"edit", "--all-sheets", "-s", "[.[0], .[0]]", xlsm_f}); defer run_out_destroy(&rmulti)
	testing.expect(t, rmulti.code != 0, "edit --all-sheets -s emitting 2 workbooks must refuse")
}

@(test)
cli_sheet_wave2_selectors_ranges_fragments_diff_and_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	ORDERS_BODY :: `<sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>id</t></is></c><c r="B1" t="inlineStr"><is><t>uid</t></is></c><c r="C1" t="inlineStr"><is><t>amt</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>10</v></c><c r="B2"><v>1</v></c><c r="C2"><v>50</v></c></row>` +
		`<row r="3"><c r="A3"><v>11</v></c><c r="B3"><v>2</v></c><c r="C3"><v>75</v></c></row>` +
		`</sheetData>`
	USERS_BODY :: `<sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>uid</t></is></c><c r="B1" t="inlineStr"><is><t>name</t></is></c></row>` +
		`<row r="2"><c r="A2"><v>1</v></c><c r="B2" t="inlineStr"><is><t>Alice</t></is></c></row>` +
		`<row r="3"><c r="A3"><v>2</v></c><c r="B3" t="inlineStr"><is><t>Bob</t></is></c></row>` +
		`</sheetData>`

	xlsx_bytes := make_test_xlsx({
		sheets = {
			{
				name = "Orders",
				body = ORDERS_BODY + `<tableParts count="1"><tablePart r:id="rIdT1"/></tableParts>`,
				rels = `<Relationship Id="rIdT1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/>`,
			},
			{name = "Users", body = USERS_BODY},
		},
		defined_names = `<definedName name="OrderRange">=Orders!$A$1:$C$3</definedName><definedName name="OpenCols">Orders!$A:$B</definedName>`,
		table_xml = `<?xml version="1.0" encoding="UTF-8"?><table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="OrdersTbl" displayName="OrdersTbl" ref="A1:C3"><tableColumns count="3"><tableColumn id="1" name="id"/><tableColumn id="2" name="uid"/><tableColumn id="3" name="amt"/></tableColumns></table>`,
	})
	defer delete(xlsx_bytes)
	xlsx_f := write_tmp_file(t, dir, "book.xlsx", xlsx_bytes); defer delete(xlsx_f)

	ods_bytes := make_test_ods(
		`<table:table table:name="Orders">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>id</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>amt</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>note</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="10"><text:p>10</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="50"><text:p>50</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>ok</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="11"><text:p>11</text:p></table:table-cell><table:table-cell office:value-type="float" office:value="75"><text:p>75</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>hi</text:p></table:table-cell></table:table-row>` +
		`</table:table>` +
		`<table:table table:name="Users">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>uid</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>name</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell office:value-type="float" office:value="1"><text:p>1</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>Alice</text:p></table:table-cell></table:table-row>` +
		`</table:table>` +
		`<table:named-expressions><table:named-range table:name="OrderAmt" table:base-cell-address="$Orders.$A$1" table:cell-range-address="$Orders.$A$1:$Orders.$B$3"/></table:named-expressions>`,
	)
	defer delete(ods_bytes)
	ods_f := write_tmp_file(t, dir, "book.ods", ods_bytes); defer delete(ods_f)

	// 1. Open-ended A1 ranges (`#A:B`, `#2:3`, `#B1:C`) and `#name:NAME` on XLSX & ODS.
	Sel_Case :: struct { args: []string, want: string }
	for c in ([?]Sel_Case{
		{{"-c", ".", strings.concatenate({xlsx_f, "#A:B"}, context.temp_allocator)}, "{\"id\":10,\"uid\":1}\n{\"id\":11,\"uid\":2}\n"},
		{{"-c", "--no-header", ".", strings.concatenate({xlsx_f, "#2:3"}, context.temp_allocator)}, "[10,1,50]\n[11,2,75]\n"},
		{{"-c", ".", strings.concatenate({xlsx_f, "#B1:C"}, context.temp_allocator)}, "{\"uid\":1,\"amt\":50}\n{\"uid\":2,\"amt\":75}\n"},
		{{"-c", ".amt", strings.concatenate({xlsx_f, "#name:OrderRange"}, context.temp_allocator)}, "50\n75\n"},
		{{"-c", ".", strings.concatenate({xlsx_f, "#name:OpenCols"}, context.temp_allocator)}, "{\"id\":10,\"uid\":1}\n{\"id\":11,\"uid\":2}\n"},
		{{"-c", ".", strings.concatenate({ods_f, "#Orders!A:B"}, context.temp_allocator)}, "{\"id\":10,\"amt\":50}\n{\"id\":11,\"amt\":75}\n"},
		{{"-c", ".amt", strings.concatenate({ods_f, "#name:OrderAmt"}, context.temp_allocator)}, "50\n75\n"},
	}) {
		expect_cli(t, c.args, want_stdout = c.want)
	}

	// 2. `--out-sheet NAME` and `path#0 --to xlsx` (must not name sheet "0").
	{
		ros := invoke({"--out-sheet", "Summary", "--to", "xlsx", ".", xlsx_f}); defer run_out_destroy(&ros)
		testing.expectf(t, ros.code == 0, "--out-sheet failed: %s", ros.stderr)
		sum_f := write_tmp_file(t, dir, "sum.xlsx", transmute([]u8)ros.stdout); defer delete(sum_f)
		expect_cli(t, {"-c", "inspect", sum_f}, stdout_contains = `"Summary"`)

		xlsx_s0 := strings.concatenate({xlsx_f, "#0"}, context.temp_allocator)
		r0 := invoke({"--to", "xlsx", ".", xlsx_s0}); defer run_out_destroy(&r0)
		testing.expectf(t, r0.code == 0, "path#0 --to xlsx failed: %s", r0.stderr)
		s0_f := write_tmp_file(t, dir, "s0.xlsx", transmute([]u8)r0.stdout); defer delete(s0_f)
		ri0 := invoke({"-c", "inspect", s0_f}); defer run_out_destroy(&ri0)
		testing.expectf(t, ri0.code == 0 && strings.contains(ri0.stdout, `"Sheet1"`) && !strings.contains(ri0.stdout, `"name":"0"`), "expected Sheet1 not \"0\", got: %s", ri0.stdout)
	}

	// 3. Per-source `path#Sheet` addressing: single-file, `--with`, and SQL JOIN.
	{
		users_frag := strings.concatenate({xlsx_f, "#Users"}, context.temp_allocator)
		tbl_frag := strings.concatenate({xlsx_f, "#table:OrdersTbl"}, context.temp_allocator)
		with_arg := strings.concatenate({"u=", users_frag}, context.temp_allocator)
		orders_frag := strings.concatenate({xlsx_f, "#Orders"}, context.temp_allocator)
		sql_q := strings.concatenate({"SELECT o.id, u.name, o.amt FROM '", orders_frag, "' AS o JOIN '", users_frag, "' AS u ON o.uid = u.uid ORDER BY o.id"}, context.temp_allocator)

		expect_cli(t, {"-c", ".name", users_frag}, want_stdout = "\"Alice\"\n\"Bob\"\n")
		expect_cli(t, {"-c", ".amt", tbl_frag}, want_stdout = "50\n75\n")
		expect_cli(t, {"-c", "--with", with_arg, `{id: .id, user: ($u[] | select(.uid == .uid) | .name)} | .id`, orders_frag})
		expect_cli(t, {"-c", "--sql", sql_q}, want_stdout = "{\"id\":10,\"name\":\"Alice\",\"amt\":50}\n{\"id\":11,\"name\":\"Bob\",\"amt\":75}\n")
	}

	// 4. `stury diff old.xlsx new.xlsx` auto-enables `--all-sheets` AND `diff book.xlsx#Orders book.xlsx#Users` works.
	{
		users_b := `<sheetData>` +
			`<row r="1"><c r="A1" t="inlineStr"><is><t>uid</t></is></c><c r="B1" t="inlineStr"><is><t>name</t></is></c></row>` +
			`<row r="2"><c r="A2"><v>1</v></c><c r="B2" t="inlineStr"><is><t>Alice</t></is></c></row>` +
			`<row r="3"><c r="A3"><v>2</v></c><c r="B3" t="inlineStr"><is><t>Carol</t></is></c></row>` +
			`</sheetData>`
		xlsx_b_bytes := make_test_xlsx({sheets = {{name = "Orders", body = ORDERS_BODY}, {name = "Users", body = users_b}}})
		defer delete(xlsx_b_bytes)
		xlsx_b := write_tmp_file(t, dir, "book_b.xlsx", xlsx_b_bytes); defer delete(xlsx_b)

		rd := invoke({"diff", xlsx_f, xlsx_b}); defer run_out_destroy(&rd)
		testing.expectf(t, rd.code == 1 && strings.contains(rd.stdout, "Users") && strings.contains(rd.stdout, "Carol"), "diff code=%d out=%q err=%s", rd.code, rd.stdout, rd.stderr)

		fa := strings.concatenate({xlsx_f, "#Orders"}, context.temp_allocator)
		fb := strings.concatenate({xlsx_f, "#Users"}, context.temp_allocator)
		expect_cli(t, {"diff", fa, fb}, want_code = 1)
	}

	// 5. `#table:OrdersTbl` on extensionless `.xlsx` with `--from xlsx` works for `fmt`, `check`, and `schema infer`.
	{
		noext := write_tmp_file(t, dir, "book_noext", xlsx_bytes); defer delete(noext)
		noext_tbl := strings.concatenate({noext, "#table:OrdersTbl"}, context.temp_allocator)
		expect_cli(t, {"fmt", "--from", "xlsx", "--to", "json", noext_tbl}, stdout_contains = `"amt": 50`)
		expect_cli(t, {"check", "--from", "xlsx", noext_tbl})
		expect_cli(t, {"schema", "infer", "--from", "xlsx", noext_tbl}, stdout_contains = `"amt"`)
	}

	// 6. `fmt -i` on workbook with Excel tables refuses without modifying file!
	{
		before, _ := os.read_entire_file(xlsx_f, context.temp_allocator)
		rfmti := invoke({"fmt", "-i", xlsx_f}); defer run_out_destroy(&rfmti)
		testing.expect(t, rfmti.code != 0, "fmt -i on workbook with tables must refuse")
		after, _ := os.read_entire_file(xlsx_f, context.temp_allocator)
		testing.expect(t, string(before) == string(after), "refused fmt -i must not modify file")
	}
}

@(test)
cli_sheet_wave3a_where_links_fill_merged_xlsx_polish_config_and_serve :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	xlsx_bytes := make_test_xlsx({
		sheets = {
			{
				name = "Orders",
				body = `<sheetData>` +
					`<row r="1"><c r="A1" t="inlineStr"><is><t>region</t></is></c><c r="B1" t="inlineStr"><is><t>item</t></is></c><c r="C1" t="inlineStr"><is><t>amt</t></is></c></row>` +
					`<row r="2"><c r="A2" t="inlineStr"><is><t>EU</t></is></c><c r="B2" t="inlineStr"><is><t>Widget</t></is></c><c r="C2"><v>50</v></c></row>` +
					`<row r="3"><c r="B3" t="inlineStr"><is><t>Gadget</t></is></c><c r="C3"><v>75</v></c></row>` +
					`</sheetData><mergeCells count="1"><mergeCell ref="A2:A3"/></mergeCells>` +
					`<hyperlinks><hyperlink ref="B2" r:id="rIdH1"/><hyperlink ref="B3" location="Users!A2"/></hyperlinks>`,
				rels = `<Relationship Id="rIdH1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink" Target="https://example.com/order/10" TargetMode="External"/>`,
			},
			{
				name = "Users",
				body = `<sheetData>` +
					`<row r="1"><c r="A1" t="inlineStr"><is><t>uid</t></is></c><c r="B1" t="inlineStr"><is><t>name</t></is></c></row>` +
					`<row r="2"><c r="A2"><v>1</v></c><c r="B2" t="inlineStr"><is><t>Alice</t></is></c></row>` +
					`</sheetData>`,
			},
		},
	})
	defer delete(xlsx_bytes)
	xlsx_f := write_tmp_file(t, dir, "book.xlsx", xlsx_bytes); defer delete(xlsx_f)

	// 1. Spreadsheet-native `--where` coordinates (streamed cell, computed fallback, slurp, and `--all-sheets`).
	expect_cli(t, {"-c", "--where", ".amt", xlsx_f}, want_stdout = strings.concatenate({xlsx_f, ":Orders!C2: 50\n", xlsx_f, ":Orders!C3: 75\n"}, context.temp_allocator))
	expect_cli(t, {"-c", "--where", ".amt * 2", xlsx_f}, want_stdout = strings.concatenate({xlsx_f, ":Orders!2: 100\n", xlsx_f, ":Orders!3: 150\n"}, context.temp_allocator))
	expect_cli(t, {"-c", "--where", "-s", ".[1].amt", xlsx_f}, want_stdout = strings.concatenate({xlsx_f, ":Orders!C3: 75\n"}, context.temp_allocator))
	expect_cli(t, {"-c", "--where", "--all-sheets", ".Users[0].name", xlsx_f}, want_stdout = strings.concatenate({xlsx_f, ":Users!B2: \"Alice\"\n"}, context.temp_allocator))

	// 2. `--fill-merged` fills covered cells in A2:A3 with "EU" (while default leaves row 3 null).
	expect_cli(t, {"-c", ".region", xlsx_f}, want_stdout = "\"EU\"\nnull\n")
	expect_cli(t, {"-c", "--fill-merged", ".region", xlsx_f}, want_stdout = "\"EU\"\n\"EU\"\n")

	// 3. `.@link` reads XLSX external & internal hyperlinks and translates cleanly through `fmt --to ods` -> `fmt --to xlsx`.
	LINK_WANT_XLSX :: "\"https://example.com/order/10\"\n\"#Users!A2\"\n"
	LINK_WANT_ODS  :: "\"https://example.com/order/10\"\n\"#Users.A2\"\n"
	expect_cli(t, {"-c", ".item.@link", xlsx_f}, want_stdout = LINK_WANT_XLSX)
	r_ods := invoke({"fmt", "--to", "ods", xlsx_f}); defer run_out_destroy(&r_ods)
	testing.expectf(t, r_ods.code == 0, "xlsx->ods fmt failed: %s", r_ods.stderr)
	ods_f := write_tmp_file(t, dir, "rt.ods", transmute([]u8)r_ods.stdout); defer delete(ods_f)
	expect_cli(t, {"-c", ".item.@link", ods_f}, want_stdout = LINK_WANT_ODS)
	r_back := invoke({"fmt", "--to", "xlsx", ods_f}); defer run_out_destroy(&r_back)
	testing.expectf(t, r_back.code == 0, "ods->xlsx fmt failed: %s", r_back.stderr)
	back_f := write_tmp_file(t, dir, "rt.xlsx", transmute([]u8)r_back.stdout); defer delete(back_f)
	expect_cli(t, {"-c", ".item.@link", back_f}, want_stdout = LINK_WANT_XLSX)

	// 4. `--to xlsx` polish: freeze-header, autofilter, auto-width, and shared-strings.
	{
		src := `[{"dept":"eng","name":"Alice","n":1},{"dept":"eng","name":"Bob","n":2}]`
		rp := invoke_str({"--to", "xlsx", "--xlsx-freeze-header", "--xlsx-autofilter", "--xlsx-auto-width", "--xlsx-shared-strings", "."}, src)
		defer run_out_destroy(&rp)
		testing.expectf(t, rp.code == 0, "xlsx polish write failed: %s", rp.stderr)
		testing.expect(t, strings.contains(rp.stdout, "xl/sharedStrings.xml"), "expected xl/sharedStrings.xml entry in ZIP")
		pol_f := write_tmp_file(t, dir, "polished.xlsx", transmute([]u8)rp.stdout); defer delete(pol_f)

		ri := invoke({"-c", "inspect", pol_f}); defer run_out_destroy(&ri)
		testing.expectf(t, ri.code == 0 && strings.contains(ri.stdout, `"has_auto_filter":true`) && strings.contains(ri.stdout, `"auto_filter_ref":"A1:C3"`), "inspect polished.xlsx: %s", ri.stdout)
		expect_cli(t, {"-c", ".", pol_f}, want_stdout = "{\"dept\":\"eng\",\"name\":\"Alice\",\"n\":1}\n{\"dept\":\"eng\",\"name\":\"Bob\",\"n\":2}\n")
	}

	// 5. `stury.toml` `[[rules]]` sheet options (`sheet`, `fill_merged`).
	{
		cfg_f := write_tmp_str(t, dir, "stury.toml", "version = 1\n[[rules]]\nfiles = [\"*.xlsx\"]\nsheet = \"Orders\"\nfill_merged = true\n"); defer delete(cfg_f)
		expect_cli(t, {"-c", "--config", cfg_f, ".region", xlsx_f}, want_stdout = "\"EU\"\n\"EU\"\n")
		expect_cli(t, {"config", "--config", cfg_f, "--to", "json"}, stdout_contains = `"fill_merged": true`)
	}

	// 6. `stury serve --stdio` with sheet options (`sheet`, `fill_merged`).
	{
		esc_path, _ := strings.replace_all(xlsx_f, `\`, `\\`, context.temp_allocator)
		req := strings.concatenate({
			`{"id":1,"op":"query","lang":"jq","file":"`, esc_path, `","filter":".region","fill_merged":true}` + "\n",
			`{"id":2,"op":"query","lang":"jq","file":"`, esc_path, `","filter":".name","sheet":"Users"}` + "\n",
		}, context.temp_allocator)
		rs := invoke_str({"serve", "--stdio", "--allow-files", "--schema-ref", dir}, req); defer run_out_destroy(&rs)
		testing.expectf(t, rs.code == 0, "serve --stdio sheet query failed: %s", rs.stderr)
		testing.expect(t, strings.contains(rs.stdout, `"EU","EU"`) && strings.contains(rs.stdout, `"Alice"`), rs.stdout)
	}
}

@(test)
cli_wave3b_surgical_sheet_edits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	book_json := `{"Users":[{"name":"Ada","age":36},{"name":"Bob","age":40},{"name":"Cy","age":29}],"Logs":[{"msg":"boot"}]}`
	xlsx_path := join_path(t, dir, "book.xlsx"); defer delete(xlsx_path)
	ods_path := join_path(t, dir, "book.ods"); defer delete(ods_path)
	expect_cli(t, {"--to", "xlsx", "-o", xlsx_path}, stdin_text = book_json)
	expect_cli(t, {"--to", "ods", "-o", ods_path}, stdin_text = book_json)

	// 1. Brand-new XLSX comment insert + new column via row-wise `stury edit -i`.
	expect_cli(t, {"edit", "-i", `if .name == "Ada" then .age.@comment = "verified" | .role = "eng" else . end`, xlsx_path})
	expect_cli(t, {"-c", "-s", `{role: .[0].role, note: .[0].age.@comment}`, xlsx_path}, want_stdout = "{\"role\":\"eng\",\"note\":[\"verified\"]}\n")

	// 2. Mid-sheet delete on a fresh commentless XLSX and ODS shifts rows cleanly (`-s` array mode).
	xlsx2 := join_path(t, dir, "plain.xlsx"); defer delete(xlsx2)
	expect_cli(t, {"--to", "xlsx", "-o", xlsx2}, stdin_text = `[{"id":1,"v":"a"},{"id":2,"v":"b"},{"id":3,"v":"c"}]`)
	expect_cli(t, {"edit", "-i", "-s", `del(.[0])`, xlsx2})
	expect_cli(t, {"-c", "-s", `[.[] | .id]`, xlsx2}, want_stdout = "[2,3]\n")

	ods_users := strings.concatenate({ods_path, "#Users"}, context.temp_allocator)
	expect_cli(t, {"edit", "-i", "-s", `del(.[0]) | .[0].role = "lead"`, ods_users})
	expect_cli(t, {"-c", "-s", `[.[] | {name, role}]`, ods_users}, want_stdout = "[{\"name\":\"Bob\",\"role\":\"lead\"},{\"name\":\"Cy\",\"role\":null}]\n")

	// 3. Add and delete worksheets in `--all-sheets` on both XLSX and ODS.
	for pair in ([2]struct{path, total: string}{{xlsx_path, "3"}, {ods_path, "2"}}) {
		expr := strings.concatenate({`del(.Logs) | .Summary = [{"total":`, pair.total, `}]`}, context.temp_allocator)
		want := strings.concatenate({`{"keys":["Summary","Users"],"sum":`, pair.total, "}\n"}, context.temp_allocator)
		expect_cli(t, {"edit", "-i", "--all-sheets", expr, pair.path})
		expect_cli(t, {"-c", "--all-sheets", `{keys: keys, sum: .Summary[0].total}`, pair.path}, want_stdout = want)
	}
}

@(test)
cli_review_regressions_fragments_serve_where_and_out_sheet :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	book_json := `{"Q1":[{"v":10}],"Item #1":[{"v":20}],"Orders":[{"v":30},{"v":15}]}`
	xlsx_path := join_path(t, dir, "budget.xlsx"); defer delete(xlsx_path)
	expect_cli(t, {"--to", "xlsx", "-o", xlsx_path}, stdin_text = book_json)

	// 1-2. `#Q1`, `#Item #1`, and multi-file distinct fragments.
	arg_q1 := strings.concatenate({xlsx_path, "#Q1"}, context.temp_allocator)
	arg_hash := strings.concatenate({xlsx_path, "#Item #1"}, context.temp_allocator)
	arg_ord := strings.concatenate({xlsx_path, "#Orders"}, context.temp_allocator)
	expect_cli(t, {"-c", ".v", arg_q1}, want_stdout = "10\n")
	expect_cli(t, {"-c", ".v", arg_hash}, want_stdout = "20\n")
	expect_cli(t, {"-c", ".v", arg_q1, arg_ord}, want_stdout = "10\n30\n15\n")

	// 3. Explicit CLI `path#Q1` overrides `stury.toml` rule `sheet = "Orders"`.
	cfg_path := write_tmp_str(t, dir, "stury.toml", "[[rules]]\nfiles = [\"*.xlsx\"]\nsheet = \"Orders\"\n"); defer delete(cfg_path)
	expect_cli(t, {"--config", cfg_path, "-c", ".v", arg_q1}, want_stdout = "10\n")

	// 4. `fmt --out-sheet Summary -o out.xlsx` produces single sheet named Summary, and `--out-sheet --all-sheets` refuses.
	out_xlsx := join_path(t, dir, "out_summary.xlsx"); defer delete(out_xlsx)
	expect_cli(t, {"fmt", "--out-sheet", "Summary", "-o", out_xlsx, xlsx_path})
	expect_cli(t, {"-c", "--all-sheets", "keys", out_xlsx}, want_stdout = "[\"Summary\"]\n")
	expect_cli(t, {"fmt", "--out-sheet", "Summary", "--all-sheets", "-o", out_xlsx, xlsx_path}, want_code = 2)

	// 5. Long ODS sheet name (> 100 bytes) in `--where` does not truncate, and SQL ORDER BY attributes each row accurately.
	{
		long_name := "VeryLongWorksheetNameThatDefinitelyExceedsNinetySixBytesInLengthToVerifyDynamicBuilderFormattingWithoutTruncation"
		ods_long := join_path(t, dir, "long.ods"); defer delete(ods_long)
		long_json := strings.concatenate({`{"`, long_name, `":[{"v":30},{"v":10}]}`}); defer delete(long_json)
		expect_cli(t, {"--to", "ods", "-o", ods_long}, stdin_text = long_json)

		qw := invoke({"-c", "--where", ".v", ods_long}); defer run_out_destroy(&qw)
		testing.expectf(t, qw.code == 0 && strings.contains(qw.stdout, long_name) && strings.contains(qw.stdout, "!A2: 30") && strings.contains(qw.stdout, "!A3: 10"), "where long.ods: %s %s", qw.stdout, qw.stderr)

		qsql := invoke({"--sql", "--where", "-c", "SELECT v FROM _ WHERE v = 10", ods_long}); defer run_out_destroy(&qsql)
		testing.expectf(t, qsql.code == 0 && strings.contains(qsql.stdout, "!3:") && strings.contains(qsql.stdout, `{"v":10}`), "SQL where: %s %s", qsql.stdout, qsql.stderr)

		expect_cli(t, {"--sql", "--where", "-c", "SELECT SUM(v) AS total FROM _", ods_long}, stdout_contains = "!2:")
	}

	// 6. `stury serve`: rejects sheet-only opts on JSON, honors `no_header` on CSV, and supports `diff` sheet opts.
	{
		esc_xlsx, esc_alloc := strings.replace_all(xlsx_path, `\`, `\\`); defer if esc_alloc { delete(esc_xlsx) }
		reqs := strings.concatenate({
			`{"id":1,"op":"query","lang":"jq","data":"{\"a\":1}","from":"json","filter":".a","sheet":"S1"}`, "\n",
			`{"id":2,"op":"query","lang":"jq","data":"1,2\n3,4\n","from":"csv","filter":".[0]","no_header":true}`, "\n",
			`{"id":3,"op":"diff","old_file":"`, esc_xlsx, `","new_file":"`, esc_xlsx, `","sheet":"Orders"}`, "\n",
		})
		defer delete(reqs)
		rs := invoke_str({"serve", "--stdio", "--allow-files", "--schema-ref", dir}, reqs); defer run_out_destroy(&rs)
		testing.expectf(t, rs.code == 0, "serve failed: %s", rs.stderr)
		lines := strings.split_lines(strings.trim_space(rs.stdout)); defer delete(lines)
		testing.expect_value(t, len(lines), 3)
		if len(lines) == 3 {
			testing.expect(t, strings.contains(lines[0], `"code":"INVALID_REQUEST"`), lines[0])
			testing.expect(t, strings.contains(lines[1], `"ok":true`) && strings.contains(lines[1], `"1"`), lines[1])
			testing.expect(t, strings.contains(lines[2], `"ok":true`) && strings.contains(lines[2], `"equal":true`), lines[2])
		}
	}
}

@(test)
cli_sheet_tables_defined_names_autofilter_drop_warnings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	xlsx_bytes := make_test_xlsx({
		sheets = {{
			name = "Sales",
			body = `<dimension ref="A1:B3"/><sheetData>` +
				`<row r="1"><c r="A1" t="inlineStr"><is><t>item</t></is></c><c r="B1" t="inlineStr"><is><t>qty</t></is></c></row>` +
				`<row r="2"><c r="A2" t="inlineStr"><is><t>apple</t></is></c><c r="B2"><v>5</v></c></row>` +
				`<row r="3"><c r="A3" t="inlineStr"><is><t>pear</t></is></c><c r="B3"><v>7</v></c></row>` +
				`</sheetData><autoFilter ref="A1:B3"/><tableParts count="1"><tablePart r:id="rId1"/></tableParts>`,
			rels = `<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/>`,
		}},
		defined_names = `<definedName name="SalesArea">Sales!$A$1:$B$3</definedName>`,
		table_xml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="SalesTbl" displayName="SalesTbl" ref="A1:B3" headerRowCount="1" totalsRowCount="0"><autoFilter ref="A1:B3"/><tableColumns count="2"><tableColumn id="1" name="item"/><tableColumn id="2" name="qty"/></tableColumns></table>`,
	})
	defer delete(xlsx_bytes)
	xlsx_f := write_tmp_file(t, dir, "sales.xlsx", xlsx_bytes); defer delete(xlsx_f)

	for args in ([5][]string{
		{"fmt", "--to", "xlsx", xlsx_f},
		{"fmt", xlsx_f},
		{"fmt", "--to", "ods", xlsx_f},
		{"--to", "xlsx", ".", xlsx_f},
		{"--sql", "--to", "xlsx", "SELECT item, qty FROM _", xlsx_f},
	}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0 && strings.contains(r.stderr, "value-only") && strings.contains(r.stderr, "tables") && strings.contains(r.stderr, "defined names") && strings.contains(r.stderr, "auto-filters"), "expected all 3 drops for %v, got code=%d stderr=%s", args, r.code, r.stderr)
	}
	r_in := invoke({"fmt", "-i", xlsx_f}); defer run_out_destroy(&r_in)
	testing.expect(t, r_in.code != 0, "fmt -i must refuse when workbook extras would be dropped")

	dnaf_bytes := make_test_xlsx({
		sheets = {{name = "Sales", body = `<sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>apple</t></is></c></row></sheetData><autoFilter ref="A1:A2"/>`}},
		defined_names = `<definedName name="SalesArea">Sales!$A$1:$A$2</definedName>`,
	})
	defer delete(dnaf_bytes)
	dnaf_f := write_tmp_file(t, dir, "dnaf.xlsx", dnaf_bytes); defer delete(dnaf_f)
	r_lossy := invoke({"fmt", "-i", dnaf_f}); defer run_out_destroy(&r_lossy)
	testing.expect(t, r_lossy.code != 0 && strings.contains(r_lossy.stderr, "defined names"), r_lossy.stderr)

	edited_f := join_path(t, dir, "edited.xlsx"); defer delete(edited_f)
	re := invoke({"edit", `if .item == "apple" then .qty = 99 else . end`, "-o", edited_f, xlsx_f}); defer run_out_destroy(&re)
	testing.expectf(t, re.code == 0 && re.stderr == "", "surgical edit must succeed silently: %s", re.stderr)
	rinsp := invoke({"inspect", edited_f}); defer run_out_destroy(&rinsp)
	testing.expectf(t, rinsp.code == 0 && strings.contains(rinsp.stdout, `"SalesTbl"`) && strings.contains(rinsp.stdout, `"SalesArea"`) && strings.contains(rinsp.stdout, `"has_auto_filter": true`), "surgical edit must preserve extras: %s", rinsp.stdout)
	edited_tbl := strings.concatenate({edited_f, "#table:SalesTbl"}, context.temp_allocator)
	expect_cli(t, {"-c", ".qty", edited_tbl}, want_stdout = "99\n7\n")

	ods_bytes := make_test_ods(
		`<table:table table:name="Main"><table:table-row><table:table-cell office:value-type="string"><text:p>k</text:p></table:table-cell></table:table-row><table:table-row><table:table-cell office:value-type="float" office:value="1"/></table:table-row></table:table>` +
		`<table:named-expressions><table:named-range table:name="MyRange" table:cell-range-address="$Main.$A$1:$A$2"/></table:named-expressions>` +
		`<table:database-ranges><table:database-range table:name="db1" table:display-filter-buttons="true" table:target-range-address="Main.A1:Main.A2"/></table:database-ranges>`,
	)
	defer delete(ods_bytes)
	ods_f := write_tmp_file(t, dir, "drops.ods", ods_bytes); defer delete(ods_f)
	ro := invoke({"fmt", "--to", "xlsx", ods_f}); defer run_out_destroy(&ro)
	testing.expectf(t, ro.code == 0 && strings.contains(ro.stderr, "value-only") && strings.contains(ro.stderr, "defined names") && strings.contains(ro.stderr, "auto-filters"), "expected defined names + auto-filters drops on ods -> xlsx, got: %s", ro.stderr)
}

@(test)
cli_inspect_xlsm_single_file_macro_free :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Macro-free workbook with `.xlsm` extension reports `"format": "xlsm"` without `"file"`.
	plain_bytes := make_test_xlsx({
		sheets = {{name = "Sheet1", body = `<sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row></sheetData>`}},
	})
	defer delete(plain_bytes)
	xlsm_f := write_tmp_file(t, dir, "plain.xlsm", plain_bytes); defer delete(xlsm_f)
	r1 := invoke({"inspect", xlsm_f}); defer run_out_destroy(&r1)
	testing.expectf(t, r1.code == 0, "inspect plain.xlsm failed: %s", r1.stderr)
	testing.expectf(t, strings.contains(r1.stdout, `"format": "xlsm"`) && !strings.contains(r1.stdout, `"file"`), "stdout=%q", r1.stdout)

	// 2. Macro-free workbook with `macroEnabled` ContentType (even named `.xlsx`) reports `"format": "xlsm"` without `"file"`.
	me_bytes := make_test_xlsx({
		sheets = {{name = "Sheet1", body = `<sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row></sheetData>`}},
		macro_enabled = true,
	})
	defer delete(me_bytes)
	me_f := write_tmp_file(t, dir, "macrofree.xlsx", me_bytes); defer delete(me_f)
	r2 := invoke({"inspect", me_f}); defer run_out_destroy(&r2)
	testing.expectf(t, r2.code == 0, "inspect macrofree.xlsx failed: %s", r2.stderr)
	testing.expectf(t, strings.contains(r2.stdout, `"format": "xlsm"`) && !strings.contains(r2.stdout, `"file"`), "stdout=%q", r2.stdout)
}
