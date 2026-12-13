package cli_tests

import "base:intrinsics"
import "core:hash"
import "core:strings"
import "core:testing"
import "stury:testkit"

// Minimal stored-ZIP builder for hand-crafted spreadsheet fixtures (formula/merge ODS below).
@(private = "file")
cli_p1_put16 :: proc(buf: ^[dynamic]u8, v: u16) {
	b: [2]u8
	intrinsics.unaligned_store((^u16le)(&b[0]), u16le(v))
	append(buf, ..b[:])
}

@(private = "file")
cli_p1_put32 :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	intrinsics.unaligned_store((^u32le)(&b[0]), u32le(v))
	append(buf, ..b[:])
}

@(private = "file")
cli_p1_store_zip :: proc(entries: []struct{name: string, data: string}) -> []u8 {
	out := make([dynamic]u8)
	Rec :: struct{name: string, crc: u32, sz: u32, loc_off: u32}
	recs := make([dynamic]Rec)
	defer delete(recs)
	for e in entries {
		raw := transmute([]u8)e.data
		crc := hash.crc32(raw)
		sz := u32(len(raw))
		off := u32(len(out))
		cli_p1_put32(&out, 0x04034b50)
		cli_p1_put16(&out, 20)
		cli_p1_put16(&out, 0)
		cli_p1_put16(&out, 0)
		cli_p1_put16(&out, 0)
		cli_p1_put16(&out, 0)
		cli_p1_put32(&out, crc)
		cli_p1_put32(&out, sz)
		cli_p1_put32(&out, sz)
		cli_p1_put16(&out, u16(len(e.name)))
		cli_p1_put16(&out, 0)
		append(&out, ..transmute([]u8)e.name)
		append(&out, ..raw)
		append(&recs, Rec{name = e.name, crc = crc, sz = sz, loc_off = off})
	}
	cd_off := u32(len(out))
	for r in recs {
		cli_p1_put32(&out, 0x02014b50)
		cli_p1_put16(&out, 20)
		cli_p1_put16(&out, 20)
		cli_p1_put16(&out, 0)
		cli_p1_put16(&out, 0)
		cli_p1_put16(&out, 0)
		cli_p1_put16(&out, 0)
		cli_p1_put32(&out, r.crc)
		cli_p1_put32(&out, r.sz)
		cli_p1_put32(&out, r.sz)
		cli_p1_put16(&out, u16(len(r.name)))
		cli_p1_put16(&out, 0)
		cli_p1_put16(&out, 0)
		cli_p1_put16(&out, 0)
		cli_p1_put16(&out, 0)
		cli_p1_put32(&out, 0)
		cli_p1_put32(&out, r.loc_off)
		append(&out, ..transmute([]u8)r.name)
	}
	cd_sz := u32(len(out)) - cd_off
	cli_p1_put32(&out, 0x06054b50)
	cli_p1_put16(&out, 0)
	cli_p1_put16(&out, 0)
	cli_p1_put16(&out, u16(len(recs)))
	cli_p1_put16(&out, u16(len(recs)))
	cli_p1_put32(&out, cd_sz)
	cli_p1_put32(&out, cd_off)
	cli_p1_put16(&out, 0)
	return out[:]
}

@(test)
cli_xlsx_ods_convert_query_sheet_selection_and_streaming :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Streaming CSV -> XLSX via `stury --infer --to xlsx . data.csv` (Columnar_Writer!).
	csv_f := write_tmp_file(t, dir, "cities.csv", transmute([]u8)string("id,city,pop\n1,Prague,1300000\n2,Oslo,700000\n"))
	defer delete(csv_f)

	rx := invoke({"--infer", "--to", "xlsx", ".", csv_f}); defer run_out_destroy(&rx)
	testing.expectf(t, rx.code == 0, "csv -> xlsx query failed: %s", rx.stderr)
	testing.expect(t, len(rx.stdout) >= 22 && rx.stdout[:4] == "PK\x03\x04", "xlsx ZIP magic")
	xlsx_f := write_tmp_file(t, dir, "cities.xlsx", transmute([]u8)rx.stdout); defer delete(xlsx_f)

	// 2. Query XLSX by extension (row-per-record default framing) and `-s` slurp.
	rq := invoke({"-c", ".city", xlsx_f}); defer run_out_destroy(&rq)
	testing.expectf(t, rq.code == 0, "query xlsx failed: %s", rq.stderr)
	testing.expect_value(t, rq.stdout, "\"Prague\"\n\"Oslo\"\n")

	rqs := invoke({"-c", "-s", ".[1].pop", xlsx_f}); defer run_out_destroy(&rqs)
	testing.expectf(t, rqs.code == 0, "slurp query xlsx failed: %s", rqs.stderr)
	testing.expect_value(t, rqs.stdout, "700000\n")

	// 3. `--no-header` on XLSX emits row arrays including header row.
	rnh := invoke({"-c", "--no-header", ".", xlsx_f}); defer run_out_destroy(&rnh)
	testing.expectf(t, rnh.code == 0, "no-header xlsx failed: %s", rnh.stderr)
	testing.expect_value(t, rnh.stdout, "[\"id\",\"city\",\"pop\"]\n[1,\"Prague\",1300000]\n[2,\"Oslo\",700000]\n")

	// 4. `fmt --to ods` from XLSX + `check` on both + `--to parquet` round-trip.
	ro := invoke({"fmt", "--to", "ods", xlsx_f}); defer run_out_destroy(&ro)
	testing.expectf(t, ro.code == 0, "fmt xlsx -> ods failed: %s", ro.stderr)
	ods_f := write_tmp_file(t, dir, "cities.ods", transmute([]u8)ro.stdout); defer delete(ods_f)

	for p in ([2]string{xlsx_f, ods_f}) {
		rc := invoke({"check", p}); defer run_out_destroy(&rc)
		testing.expectf(t, rc.code == 0, "check %s failed: %s", p, rc.stderr)
	}

	// 5. Multi-sheet workbook round-trip via `fmt --to xlsx` / `--to ods`, `--sheet`, and `--all-sheets`.
	MULTI_SRC :: `{"Users":[{"id":1,"name":"Ada"}],"Orders":[{"oid":99,"total":42.5}]}`
	multi_f := write_tmp_file(t, dir, "multi.json", transmute([]u8)string(MULTI_SRC)); defer delete(multi_f)

	for pair in ([2]struct{ext, fname: string}{{"xlsx", "multi.xlsx"}, {"ods", "multi.ods"}}) {
		rm := invoke({"fmt", "--to", pair.ext, multi_f}); defer run_out_destroy(&rm)
		testing.expectf(t, rm.code == 0, "multi fmt --to %s failed: %s", pair.ext, rm.stderr)
		mf := write_tmp_file(t, dir, pair.fname, transmute([]u8)rm.stdout); defer delete(mf)

		// Select by sheet name.
		rsn := invoke({"-c", "--sheet", "Orders", ".", mf}); defer run_out_destroy(&rsn)
		testing.expectf(t, rsn.code == 0, "--sheet Orders %s failed: %s", pair.ext, rsn.stderr)
		testing.expect_value(t, rsn.stdout, "{\"oid\":99,\"total\":42.5}\n")

		// Select by 0-based index.
		rsi := invoke({"-c", "--sheet", "1", ".total", mf}); defer run_out_destroy(&rsi)
		testing.expectf(t, rsi.code == 0, "--sheet 1 %s failed: %s", pair.ext, rsi.stderr)
		testing.expect_value(t, rsi.stdout, "42.5\n")

		// `--all-sheets` returns single workbook object under `.Single` framing.
		rall := invoke({"-c", "--all-sheets", ".", mf}); defer run_out_destroy(&rall)
		testing.expectf(t, rall.code == 0, "--all-sheets %s failed: %s", pair.ext, rall.stderr)
		testing.expect_value(t, rall.stdout, MULTI_SRC + "\n")

		// Sheet-to-sheet `fmt --to xlsx` and `fmt --to ods` without `--all-sheets` preserve all sheets and names.
		for dst_ext in ([2]string{"xlsx", "ods"}) {
			rconv := invoke({"fmt", "--to", dst_ext, mf}); defer run_out_destroy(&rconv)
			testing.expectf(t, rconv.code == 0, "fmt %s -> %s failed: %s", pair.ext, dst_ext, rconv.stderr)
			cname := strings.concatenate({"conv_", pair.ext, "_to.", dst_ext}); defer delete(cname)
			cf := write_tmp_file(t, dir, cname, transmute([]u8)rconv.stdout); defer delete(cf)
			rchk := invoke({"-c", "--all-sheets", ".", cf}); defer run_out_destroy(&rchk)
			testing.expectf(t, rchk.code == 0, "check conv %s -> %s failed: %s", pair.ext, dst_ext, rchk.stderr)
			testing.expect_value(t, rchk.stdout, MULTI_SRC + "\n")
		}

		// `--all-sheets -s --to xlsx` round-trips workbook cleanly when unwrapped via `.[0]`.
		if pair.ext == "xlsx" {
			rsx := invoke({"--all-sheets", "-s", "--to", "xlsx", ".[0]", mf}); defer run_out_destroy(&rsx)
			testing.expectf(t, rsx.code == 0, "--all-sheets -s --to xlsx failed: %s", rsx.stderr)
			sxf := write_tmp_file(t, dir, "slurp_out.xlsx", transmute([]u8)rsx.stdout); defer delete(sxf)
			rchk2 := invoke({"-c", "--all-sheets", ".", sxf}); defer run_out_destroy(&rchk2)
			testing.expectf(t, rchk2.code == 0, "check --all-sheets -s output failed: %s", rchk2.stderr)
			testing.expect_value(t, rchk2.stdout, MULTI_SRC + "\n")
		}
	}

	// 6. Binary TTY refusal on `--to xlsx` and `--to ods` uses capitalized format labels.
	for pair in ([2]struct{fmt_name, label: string}{{"xlsx", "XLSX"}, {"ods", "ODS"}}) {
		rtty := invoke({"--to", pair.fmt_name, ".", csv_f}, stdout_tty = true); defer run_out_destroy(&rtty)
		testing.expect_value(t, rtty.code, 2)
		testing.expect(t, strings.contains(rtty.stderr, pair.label), rtty.stderr)
	}

	// 7. `--sheet` and `--all-sheets` are mutually exclusive; `--sheet` on JSON is rejected.
	rmut := invoke({"--sheet", "S1", "--all-sheets", ".", xlsx_f}); defer run_out_destroy(&rmut)
	testing.expect_value(t, rmut.code, 2)

	rbad := invoke({"--sheet", "S1", ".", multi_f}); defer run_out_destroy(&rbad)
	testing.expect_value(t, rbad.code, 2)

	// 8. `stury.toml` rule format match still applies `--all-sheets` `.Single` framing override.
	rm_dat := invoke({"fmt", "--to", "xlsx", multi_f}); defer run_out_destroy(&rm_dat)
	testing.expect_value(t, rm_dat.code, 0)
	dat_f := write_tmp_file(t, dir, "workbook.dat", transmute([]u8)rm_dat.stdout); defer delete(dat_f)
	cfg_f := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("version = 1\n[[rules]]\nfiles = [\"*.dat\"]\nformat = \"xlsx\"\n")); defer delete(cfg_f)
	rcfg := invoke({"-c", "--config", cfg_f, "--all-sheets", ".", dat_f}); defer run_out_destroy(&rcfg)
	testing.expectf(t, rcfg.code == 0, "config rule + --all-sheets failed: %s", rcfg.stderr)
	testing.expect_value(t, rcfg.stdout, MULTI_SRC + "\n")

	// 9. `--to xlsx` with a nested column reports nested-cell refusal with JSON pointer.
	{
		rn := invoke_str({"--to", "xlsx", "."}, `[{"id":1,"tags":[1,2]}]`)
		defer run_out_destroy(&rn)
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

	rj := invoke({"fmt", "--to", "json", xlsx_f}); defer run_out_destroy(&rj)
	testing.expectf(t, rj.code == 0, "xlsx -> json failed: %s", rj.stderr)
	testing.expect_value(t, rj.stdout, "[\n  {\n    \"d\": \"2026-01-02\",\n    \"t\": \"09:00:00\"\n  },\n  {\n    \"d\": \"2026-01-03\",\n    \"t\": \"10:00:00\"\n  }\n]\n")

	ro := invoke({"-s", "-c", "--to", "toml", ".[0]", xlsx_f}); defer run_out_destroy(&ro)
	testing.expectf(t, ro.code == 0, "xlsx -> toml failed: %s", ro.stderr)
	testing.expect(t, strings.contains(ro.stdout, "2026-01-02") && !strings.contains(ro.stdout, `"2026-01-02"`), ro.stdout)

	// 2. `--header-row 2` aligns the header to worksheet row 2 (the first data row becomes keys).
	rh := invoke({"-c", "--header-row", "2", ".", xlsx_f}); defer run_out_destroy(&rh)
	testing.expectf(t, rh.code == 0, "--header-row 2 failed: %s", rh.stderr)
	testing.expect_value(t, rh.stdout, "{\"2026-01-02\":\"2026-01-03\",\"09:00:00\":\"10:00:00\"}\n")

	// Invalid `--header-row` values and non-spreadsheet inputs are usage errors (exit 2).
	for bad in ([3][]string{
		{"--header-row", "0", ".", xlsx_f},
		{"--header-row", "abc", ".", xlsx_f},
		{"--header-row", "70000", ".", xlsx_f},
	}) {
		rb := invoke(bad); defer run_out_destroy(&rb)
		testing.expectf(t, rb.code == 2, "args %v must exit 2, got %d (%s)", bad, rb.code, rb.stderr)
	}
	json_f := write_tmp_file(t, dir, "plain.json", transmute([]u8)string(`[{"a":1}]`)); defer delete(json_f)
	rnj := invoke({"--header-row", "2", ".", json_f}); defer run_out_destroy(&rnj)
	testing.expect_value(t, rnj.code, 2)
	rns := invoke({"--skip-hidden-cols", ".", json_f}); defer run_out_destroy(&rns)
	testing.expect_value(t, rns.code, 2)

	// 3. Value-only warning: an ODS workbook with a formula cell and a spanned (merged) cell
	// warns loudly on `fmt --to xlsx`, and stays silent on reads that lose nothing.
	content := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">` +
		`<office:body><office:spreadsheet><table:table table:name="S">` +
		`<table:table-row><table:table-cell office:value-type="string"><text:p>n</text:p></table:table-cell><table:table-cell office:value-type="string"><text:p>m</text:p></table:table-cell></table:table-row>` +
		`<table:table-row><table:table-cell table:formula="of:=1+2" office:value-type="float" office:value="3"><text:p>3</text:p></table:table-cell>` +
		`<table:table-cell office:value-type="float" office:value="4" table:number-columns-spanned="2"><text:p>4</text:p></table:table-cell></table:table-row>` +
		`</table:table></office:spreadsheet></office:body></office:document-content>`
	ods_bytes := cli_p1_store_zip({
		{name = "mimetype", data = "application/vnd.oasis.opendocument.spreadsheet"},
		{name = "content.xml", data = content},
	})
	defer delete(ods_bytes)
	ods_f := write_tmp_file(t, dir, "extras.ods", ods_bytes); defer delete(ods_f)

	rw := invoke({"fmt", "--to", "xlsx", ods_f}); defer run_out_destroy(&rw)
	testing.expectf(t, rw.code == 0, "ods -> xlsx failed: %s", rw.stderr)
	testing.expectf(t, strings.contains(rw.stderr, "value-only") && strings.contains(rw.stderr, "formulas") && strings.contains(rw.stderr, "merges"), "expected value-only warning, got: %s", rw.stderr)

	rq := invoke({"fmt", "--to", "json", ods_f}); defer run_out_destroy(&rq)
	testing.expectf(t, rq.code == 0, "ods -> json failed: %s", rq.stderr)
	testing.expect_value(t, rq.stderr, "")

	// Same-format rewrite without `--to` (and without any TOML config) still rewrites the
	// workbook value-only, so the loud warning must fire there too.
	rsame := invoke({"fmt", ods_f}); defer run_out_destroy(&rsame)
	testing.expectf(t, rsame.code == 0, "same-format ods fmt failed: %s", rsame.stderr)
	testing.expect(t, len(rsame.stdout) >= 4 && rsame.stdout[:4] == "PK\x03\x04", "same-format ods fmt must emit a workbook")
	testing.expectf(t, strings.contains(rsame.stderr, "value-only") && strings.contains(rsame.stderr, "formulas") && strings.contains(rsame.stderr, "merges"), "expected value-only warning on same-format fmt, got: %s", rsame.stderr)

	// Query/render writes go through the token tape: the source-side dropped-facts watch must
	// still surface the warning for sheet targets.
	for dst in ([2]string{"xlsx", "ods"}) {
		rq2 := invoke({"--to", dst, ".", ods_f}); defer run_out_destroy(&rq2)
		testing.expectf(t, rq2.code == 0, "query --to %s failed: %s", dst, rq2.stderr)
		testing.expect(t, len(rq2.stdout) >= 4 && rq2.stdout[:4] == "PK\x03\x04", "query --to %s must emit a workbook", dst)
		testing.expectf(t, strings.contains(rq2.stderr, "value-only") && strings.contains(rq2.stderr, "formulas") && strings.contains(rq2.stderr, "merges"), "expected value-only warning on query --to %s, got: %s", dst, rq2.stderr)
	}

	// CI report mode: the warning becomes a warning-level report entry (stderr stays clean).
	rci := invoke({"fmt", "--check", "--report", "json", ods_f}); defer run_out_destroy(&rci)
	testing.expect_value(t, rci.code, 1)
	testing.expect_value(t, rci.stderr, "")
	testing.expectf(t, strings.contains(rci.stdout, `"fmt.value_only"`) && strings.contains(rci.stdout, `"warning"`), "expected fmt.value_only warning in report, got: %s", rci.stdout)

	// XLSX parity for the same-format rewrite: a formula+merge workbook warns with no `--to`.
	xct := `<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>`
	xwb := `<?xml version="1.0"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>`
	xrels := `<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>`
	xws := `<?xml version="1.0"?><worksheet><sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>n</t></is></c><c r="B1" t="inlineStr"><is><t>m</t></is></c></row>` +
		`<row r="2"><c r="A2"><f>1+2</f><v>3</v></c><c r="B2"><v>4</v></c></row>` +
		`</sheetData><mergeCells count="1"><mergeCell ref="A1:B1"/></mergeCells></worksheet>`
	xlsx_bytes := cli_p1_store_zip({
		{name = "[Content_Types].xml", data = xct},
		{name = "xl/workbook.xml", data = xwb},
		{name = "xl/_rels/workbook.xml.rels", data = xrels},
		{name = "xl/worksheets/sheet1.xml", data = xws},
	})
	defer delete(xlsx_bytes)
	xlsx_f2 := write_tmp_file(t, dir, "extras.xlsx", xlsx_bytes); defer delete(xlsx_f2)

	rxsame := invoke({"fmt", xlsx_f2}); defer run_out_destroy(&rxsame)
	testing.expectf(t, rxsame.code == 0, "same-format xlsx fmt failed: %s", rxsame.stderr)
	testing.expectf(t, strings.contains(rxsame.stderr, "value-only") && strings.contains(rxsame.stderr, "formulas") && strings.contains(rxsame.stderr, "merges"), "expected value-only warning on same-format xlsx fmt, got: %s", rxsame.stderr)
}

@(test)
cli_excel_fidelity_facts_selectors_edit_and_inspect :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	ct := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Default Extension="bin" ContentType="application/vnd.ms-office.vbaProject"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.ms-excel.sheet.macroEnabled.main+xml"/>` +
		`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
		`<Override PartName="/xl/tables/table1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"/>` +
		`<Override PartName="/xl/comments1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"/>` +
		`</Types>`
	wb := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<sheets><sheet name="Sales" sheetId="1" r:id="rId1"/></sheets>` +
		`<definedNames><definedName name="SalesArea">Sales!$B$2:$E$4</definedName></definedNames>` +
		`</workbook>`
	rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.microsoft.com/office/2006/relationships/vbaProject" Target="vbaProject.bin"/>` +
		`</Relationships>`
	ws_rels := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" Target="../tables/table1.xml"/>` +
		`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../comments1.xml"/>` +
		`</Relationships>`
	ws := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
		`<dimension ref="B2:E4"/>` +
		`<cols><col min="5" max="5" hidden="1"/></cols>` +
		`<sheetData>` +
		`<row r="2"><c r="B2" t="inlineStr"><is><t>item</t></is></c><c r="C2" t="inlineStr"><is><t>qty</t></is></c><c r="D2" t="inlineStr"><is><t>total</t></is></c><c r="E2" t="inlineStr"><is><t>err</t></is></c></row>` +
		`<row r="3"><c r="B3" t="inlineStr"><is><t>apple</t></is></c><c r="C3"><v>2</v></c><c r="D3"><f t="shared" ref="D3:D4" si="0">C3*10</f><v>20</v></c><c r="E3" t="e"><v>#DIV/0!</v></c></row>` +
		`<row r="4" hidden="1"><c r="B4" t="inlineStr"><is><t>pear</t></is></c><c r="C4"><v>3</v></c><c r="D4"><f t="shared" si="0"/><v>30</v></c><c r="E4"><f>1+2</f><v>3</v></c></row>` +
		`</sheetData>` +
		`<tableParts count="1"><tablePart r:id="rId1"/></tableParts></worksheet>`
	tbl := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" id="1" name="SalesTbl" displayName="SalesTbl" ref="B2:E4" headerRowCount="1" totalsRowCount="0">` +
		`<autoFilter ref="B2:E4"/>` +
		`<tableColumns count="4"><tableColumn id="1" name="item"/><tableColumn id="2" name="qty"/><tableColumn id="3" name="total"/><tableColumn id="4" name="err"/></tableColumns>` +
		`</table>`
	cmts := `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><authors><author>Alice</author></authors>` +
		`<commentList><comment ref="B3" authorId="0"><text><t>check price</t></text></comment></commentList></comments>`
	vba := "VBA-MACRO-PAYLOAD-0123456789"

	xlsm_bytes := cli_p1_store_zip({
		{name = "[Content_Types].xml", data = ct},
		{name = "xl/workbook.xml", data = wb},
		{name = "xl/_rels/workbook.xml.rels", data = rels},
		{name = "xl/worksheets/sheet1.xml", data = ws},
		{name = "xl/worksheets/_rels/sheet1.xml.rels", data = ws_rels},
		{name = "xl/tables/table1.xml", data = tbl},
		{name = "xl/comments1.xml", data = cmts},
		{name = "xl/vbaProject.bin", data = vba},
	})
	defer delete(xlsm_bytes)
	xlsm_f := write_tmp_file(t, dir, "sales.xlsm", xlsm_bytes); defer delete(xlsm_f)

	// 1. `stury inspect` emits extended workbook & sheet metadata (including hidden counts, macros, tables, defined_names, error_cell_count).
	rinsp := invoke({"inspect", xlsm_f}); defer run_out_destroy(&rinsp)
	testing.expectf(t, rinsp.code == 0, "inspect xlsm failed: %s", rinsp.stderr)
	testing.expect(t, strings.contains(rinsp.stdout, `"has_macros": true`), rinsp.stdout)
	testing.expect(t, strings.contains(rinsp.stdout, `"hidden_row_count": 1`), rinsp.stdout)
	testing.expect(t, strings.contains(rinsp.stdout, `"hidden_col_count": 1`), rinsp.stdout)
	testing.expect(t, strings.contains(rinsp.stdout, `"error_cell_count": 1`), rinsp.stdout)
	testing.expect(t, strings.contains(rinsp.stdout, `"SalesTbl"`), rinsp.stdout)
	testing.expect(t, strings.contains(rinsp.stdout, `"SalesArea"`), rinsp.stdout)

	// 2. Query `.@formula` and `.@comment` via `--table` and `--range` on `.xlsm`.
	rtbl := invoke({"-c", "--table", "SalesTbl", "[.item.@comment, .total.@formula]", xlsm_f}); defer run_out_destroy(&rtbl)
	testing.expectf(t, rtbl.code == 0, "--table query failed: %s", rtbl.stderr)
	testing.expect_value(t, rtbl.stdout, "[[\"check price\"],\"=C3*10\"]\n[null,\"=C4*10\"]\n")

	rrng := invoke({"-c", "--range", "Sales!B2:E4", ".item", xlsm_f}); defer run_out_destroy(&rrng)
	testing.expectf(t, rrng.code == 0, "--range query failed: %s", rrng.stderr)
	testing.expect_value(t, rrng.stdout, "\"apple\"\n\"pear\"\n")

	// 3. `stury fmt -i` on `.xlsm` is refused to protect VBA macros!
	rfmti := invoke({"fmt", "-i", xlsm_f}); defer run_out_destroy(&rfmti)
	testing.expect(t, rfmti.code != 0, "fmt -i on .xlsm must refuse")
	testing.expect(t, strings.contains(rfmti.stderr, "xlsm") || strings.contains(rfmti.stderr, "macro") || strings.contains(rfmti.stderr, "edit"), rfmti.stderr)

	// 4. `stury edit` on a formula cell refuses by default with `--overwrite-formulas` hint, and succeeds with `--overwrite-formulas`.
	rforb := invoke({"edit", "--table", "SalesTbl", "-s", ".[1].err = 42", xlsm_f}); defer run_out_destroy(&rforb)
	testing.expect(t, rforb.code != 0, "edit formula cell without flag must refuse")
	testing.expect(t, strings.contains(rforb.stderr, "--overwrite-formulas"), rforb.stderr)

	rover := invoke({"edit", "--table", "SalesTbl", "--overwrite-formulas", "-s", ".[1].err = 42", xlsm_f}); defer run_out_destroy(&rover)
	testing.expectf(t, rover.code == 0, "edit formula cell with --overwrite-formulas failed: %s", rover.stderr)
	edited_f := write_tmp_file(t, dir, "edited.xlsm", transmute([]u8)rover.stdout); defer delete(edited_f)
	// VBA payload must survive untouched!
	testing.expect(t, strings.contains(rover.stdout, vba), "vbaProject.bin must survive surgical edit")

	rchk := invoke({"-c", "--table", "SalesTbl", "[.err, .err.@formula]", edited_f}); defer run_out_destroy(&rchk)
	testing.expectf(t, rchk.code == 0, "query edited xlsm failed: %s", rchk.stderr)
	testing.expect_value(t, rchk.stdout, "[\"#DIV/0!\",null]\n[42,null]\n")

	// 5. Editing a shared-formula master refuses even with `--overwrite-formulas`.
	rmast := invoke({"edit", "--table", "SalesTbl", "--overwrite-formulas", "-s", ".[0].total = 999", xlsm_f}); defer run_out_destroy(&rmast)
	testing.expect(t, rmast.code != 0, "shared-formula master must refuse even with --overwrite-formulas")

	// 6. Row-by-row `stury edit` (without `-s`) edits matching rows cleanly while preserving VBA macros.
	rrow := invoke({"edit", "--table", "SalesTbl", `if .item == "apple" then .qty = 99 else . end`, xlsm_f}); defer run_out_destroy(&rrow)
	testing.expectf(t, rrow.code == 0, "row-by-row edit failed: %s", rrow.stderr)
	testing.expect(t, strings.contains(rrow.stdout, vba), "vbaProject.bin must survive row-by-row edit")
	edited_f2 := write_tmp_file(t, dir, "edited2.xlsm", transmute([]u8)rrow.stdout); defer delete(edited_f2)
	rchk2 := invoke({"-c", "--table", "SalesTbl", ".qty", edited_f2}); defer run_out_destroy(&rchk2)
	testing.expectf(t, rchk2.code == 0, "query row-edited xlsm failed: %s", rchk2.stderr)
	testing.expect_value(t, rchk2.stdout, "99\n3\n")

	// 7. `stury fmt -i --to xlsx` on `.xlsm` ALSO refuses (in-place always strips macros),
	//    repeated `--range` overwrites cleanly, `--table --all-sheets` names `--table`,
	//    `schema infer --table` works, and `edit --all-sheets -s` emitting != 1 workbook refuses.
	rfmti_to := invoke({"fmt", "-i", "--to", "xlsx", xlsm_f}); defer run_out_destroy(&rfmti_to)
	testing.expect(t, rfmti_to.code != 0, "fmt -i --to xlsx on .xlsm must still refuse")

	rrep := invoke({"-c", "--range", "Sales!B2:E3", "--range", "Sales!B2:E4", ".item", xlsm_f}); defer run_out_destroy(&rrep)
	testing.expectf(t, rrep.code == 0, "repeated --range failed: %s", rrep.stderr)
	testing.expect_value(t, rrep.stdout, "\"apple\"\n\"pear\"\n")

	rmut_t := invoke({"--table", "SalesTbl", "--all-sheets", ".", xlsm_f}); defer run_out_destroy(&rmut_t)
	testing.expect_value(t, rmut_t.code, 2)
	testing.expect(t, strings.contains(rmut_t.stderr, "--table and --all-sheets"), rmut_t.stderr)

	rinf := invoke({"schema", "infer", "--table", "SalesTbl", xlsm_f}); defer run_out_destroy(&rinf)
	testing.expectf(t, rinf.code == 0, "schema infer --table failed: %s", rinf.stderr)
	testing.expect(t, strings.contains(rinf.stdout, `"item"`), rinf.stdout)

	rmulti := invoke({"edit", "--all-sheets", "-s", "[.[0], .[0]]", xlsm_f}); defer run_out_destroy(&rmulti)
	testing.expect(t, rmulti.code != 0, "edit --all-sheets -s emitting 2 workbooks must refuse")
}
