package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

// End-to-end tests for the ETL orthogonality fixes:
// - XLSX serial millisecond rounding, cell coordinates in schema diagnostics, inspect sheet/header/hidden flags,
//   and warnings on formulas with missing cached values
// - `stury.toml` `encoding` / `encoding_lossy` and XML `schema infer --with-attrs`
// - `--skip-bad` / `--quarantine` across `fmt`, `schema infer`, and binary query outputs (`-o` / `--to parquet`)
// - Uniform row-level schema framing (`-s` / `--slurp`, `--records`, and Parquet/Arrow SQL DDL)
// - Schema-typed Parquet/Arrow output (`--schema` in `fmt` and query mode) and SQL temporal `CAST` + `detach_borrowed`

@(private = "file")
etl_join_path :: proc(dir, name: string) -> string {
	p, _ := filepath.join({dir, name}, context.allocator)
	return p
}

@(private = "file")
etl_int_str :: proc(n: int) -> string {
	switch n {
	case 1: return "1"
	case 2: return "2"
	case 3: return "3"
	case 4: return "4"
	}
	return "1"
}

@(private = "file")
make_etl_xlsx :: proc(t: ^testing.T, dir, name: string, sheets: []struct{name: string, xml: string, state: string}, styles_xml := "") -> string {
	entries := make([dynamic]testkit.Stored_Zip_Entry, context.allocator)
	defer delete(entries)

	ct_sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&ct_sb)
	strings.write_string(&ct_sb, `<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>`)
	if styles_xml != "" {
		strings.write_string(&ct_sb, `<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>`)
	}

	wb_sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&wb_sb)
	strings.write_string(&wb_sb, `<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>`)

	rels_sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&rels_sb)
	strings.write_string(&rels_sb, `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">`)

	sheet_paths := make([dynamic]string, context.allocator)
	defer {
		for sp in sheet_paths { delete(sp) }
		delete(sheet_paths)
	}
	for sh, i in sheets {
		idx := i + 1
		sp := strings.concatenate({"xl/worksheets/sheet", etl_int_str(idx), ".xml"})
		append(&sheet_paths, sp)
		strings.write_string(&ct_sb, `<Override PartName="/`)
		strings.write_string(&ct_sb, sp)
		strings.write_string(&ct_sb, `" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`)

		strings.write_string(&wb_sb, `<sheet name="`)
		strings.write_string(&wb_sb, sh.name)
		strings.write_string(&wb_sb, `" sheetId="`)
		strings.write_string(&wb_sb, etl_int_str(idx))
		if sh.state != "" {
			strings.write_string(&wb_sb, `" state="`)
			strings.write_string(&wb_sb, sh.state)
		}
		strings.write_string(&wb_sb, `" r:id="rId`)
		strings.write_string(&wb_sb, etl_int_str(idx))
		strings.write_string(&wb_sb, `"/>`)

		strings.write_string(&rels_sb, `<Relationship Id="rId`)
		strings.write_string(&rels_sb, etl_int_str(idx))
		strings.write_string(&rels_sb, `" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet`)
		strings.write_string(&rels_sb, etl_int_str(idx))
		strings.write_string(&rels_sb, `.xml"/>`)
	}
	if styles_xml != "" {
		strings.write_string(&rels_sb, `<Relationship Id="rIdStyles" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>`)
	}
	strings.write_string(&ct_sb, `</Types>`)
	strings.write_string(&wb_sb, `</sheets></workbook>`)
	strings.write_string(&rels_sb, `</Relationships>`)

	root_rels := `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>`
	append(&entries, testkit.Stored_Zip_Entry{name = "[Content_Types].xml", data = strings.to_string(ct_sb)})
	append(&entries, testkit.Stored_Zip_Entry{name = "_rels/.rels", data = root_rels})
	append(&entries, testkit.Stored_Zip_Entry{name = "xl/workbook.xml", data = strings.to_string(wb_sb)})
	append(&entries, testkit.Stored_Zip_Entry{name = "xl/_rels/workbook.xml.rels", data = strings.to_string(rels_sb)})
	if styles_xml != "" {
		append(&entries, testkit.Stored_Zip_Entry{name = "xl/styles.xml", data = styles_xml})
	}
	for sh, i in sheets {
		append(&entries, testkit.Stored_Zip_Entry{name = sheet_paths[i], data = sh.xml})
	}
	zb := testkit.build_stored_zip(entries[:])
	defer delete(zb)
	return write_tmp_file(t, dir, name, zb)
}

@(test)
etl_xlsx_precision_inspect_coords_and_missing_formulas :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	// Styles: xf 0 General, xf 1 date (14), xf 2 datetime (22).
	styles := `<?xml version="1.0" encoding="UTF-8"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><cellXfs count="3"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/><xf numFmtId="14" fontId="0" fillId="0" borderId="0" applyNumberFormat="1"/><xf numFmtId="22" fontId="0" fillId="0" borderId="0" applyNumberFormat="1"/></cellXfs></styleSheet>`

	// Sheet "Orders": banner row 1, header row 3, hidden col B, hidden row 5, uncached formula in D4,
	// 16-sig-fig datetime serial 46127.48958333334 (2026-04-15T11:45:00) in C4.
	orders_ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<cols><col min="2" max="2" hidden="1"/></cols>` +
		`<sheetData>` +
		`<row r="1"><c r="A1" t="inlineStr"><is><t>Banner Title</t></is></c></row>` +
		`<row r="3"><c r="A3" t="inlineStr"><is><t>id</t></is></c><c r="B3" t="inlineStr"><is><t>secret</t></is></c><c r="C3" t="inlineStr"><is><t>when</t></is></c><c r="D3" t="inlineStr"><is><t>total</t></is></c></row>` +
		`<row r="4"><c r="A4"><v>1</v></c><c r="B4" t="inlineStr"><is><t>x</t></is></c><c r="C4" s="2"><v>46127.48958333334</v></c><c r="D4"><f>A4*10</f></c></row>` +
		`<row r="5" hidden="1"><c r="A5"><v>99</v></c><c r="B5" t="inlineStr"><is><t>h</t></is></c><c r="C5" s="2"><v>46127.4895833333</v></c><c r="D5"><v>990</v></c></row>` +
		`<row r="6"><c r="A6" t="inlineStr"><is><t>bad_int</t></is></c><c r="B6" t="inlineStr"><is><t>y</t></is></c><c r="C6" s="2"><v>46127.4895833333</v></c><c r="D6"><v>20</v></c></row>` +
		`</sheetData></worksheet>`
	hidden_ws := `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>k</t></is></c></row></sheetData></worksheet>`

	xlsx_p := make_etl_xlsx(t, dir, "orders.xlsx", {
		{name = "HiddenMeta", xml = hidden_ws, state = "hidden"},
		{name = "Orders", xml = orders_ws, state = ""},
	}, styles)
	defer delete(xlsx_p)

	// 1. `inspect` accepts `--sheet`, `--header-row`, `--skip-hidden-rows`, `--skip-hidden-cols` and `path#Sheet`.
	ri := invoke({"inspect", "--sheet", "Orders", "--header-row", "3", "--skip-hidden-rows", "--skip-hidden-cols", "-c", xlsx_p})
	defer run_out_destroy(&ri)
	testing.expectf(t, ri.code == 0, "inspect failed: %d %s", ri.code, ri.stderr)
	testing.expectf(t, strings.contains(ri.stdout, `"name":"Orders"`) && !strings.contains(ri.stdout, `"HiddenMeta"`), "expected only Orders sheet: %s", ri.stdout)
	testing.expectf(t, strings.contains(ri.stdout, `"headers":["id","when","total"]`), "expected visible row 3 headers: %s", ri.stdout)

	frag_p := strings.concatenate({xlsx_p, "#Orders"})
	defer delete(frag_p)
	rif := invoke({"inspect", "-c", frag_p})
	defer run_out_destroy(&rif)
	testing.expectf(t, rif.code == 0 && strings.contains(rif.stdout, `"name":"Orders"`) && !strings.contains(rif.stdout, `"HiddenMeta"`), "inspect #Sheet failed: %d %s %s", rif.code, rif.stdout, rif.stderr)

	// 2. Excel serial datetime rounding (no .000001 / .999997 jitter) + uncached formula warning on `fmt`.
	rf := invoke({"fmt", "--sheet", "Orders", "--header-row", "3", "--skip-hidden-rows", "--skip-hidden-cols", "--to", "json", "-c", xlsx_p})
	defer run_out_destroy(&rf)
	testing.expectf(t, rf.code == 0, "fmt xlsx failed: %d %s", rf.code, rf.stderr)
	testing.expectf(t, strings.contains(rf.stdout, `"when":"2026-04-15T11:45:00"`), "expected exact 11:45:00 without float jitter: %s", rf.stdout)
	testing.expectf(t, !strings.contains(rf.stdout, ".000001") && !strings.contains(rf.stdout, "11:44:59"), "unexpected jitter: %s", rf.stdout)
	testing.expectf(t, strings.contains(rf.stderr, "formula cells with no cached values"), "expected missing cached formula warning, got stderr=%q", rf.stderr)

	// 3. XLSX `check --schema` prints real spreadsheet cell coordinates (`Orders!A6`) instead of bogus `file:line:col`.
	sch_p := write_tmp_file(t, dir, "orders.schema.json", transmute([]u8)string(`{"type":"array","items":{"type":"object","properties":{"id":{"type":"integer"}}}}`))
	defer delete(sch_p)
	rc := invoke({"check", "--schema", sch_p, "--sheet", "Orders", "--header-row", "3", "--skip-hidden-rows", "--skip-hidden-cols", xlsx_p})
	defer run_out_destroy(&rc)
	testing.expectf(t, rc.code == 1, "expected exit 1, got %d (%s)", rc.code, rc.stderr)
	testing.expectf(t, strings.contains(rc.stderr, "(Orders!A6):"), "expected Orders!A6 cell coord in stderr: %s", rc.stderr)
	testing.expectf(t, strings.contains(rc.stderr, "formula cells with no cached values"), "expected missing cached formula warning in check: %s", rc.stderr)
}

@(test)
etl_config_encoding_and_xml_infer_with_attrs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	// Windows-1252 CSV containing `€` (0x80) and `ü` (0xFC).
	csv_bytes := []u8{'n', 'a', 'm', 'e', '\n', 'M', 0xFC, 'l', 'l', 'e', 'r', ' ', 0x80, '\n'}
	csv_p := write_tmp_file(t, dir, "customers.csv", csv_bytes)
	defer delete(csv_p)
	cfg_p := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("version = 1\n[[rules]]\nfiles = [\"*.csv\"]\nencoding = \"windows-1252\"\n"))
	defer delete(cfg_p)

	r := invoke({"--config", cfg_p, "-c", ".name", csv_p})
	defer run_out_destroy(&r)
	testing.expectf(t, r.code == 0 && r.stdout == "\"Müller €\"\n", "stury.toml encoding failed: code=%d out=%q err=%s", r.code, r.stdout, r.stderr)

	// `stury config --json` reports rule `encoding`.
	rcfg := invoke({"config", "--config", cfg_p, "--json"})
	defer run_out_destroy(&rcfg)
	testing.expectf(t, rcfg.code == 0 && strings.contains(rcfg.stdout, `"encoding": "windows-1252"`), "config json missing encoding: %s", rcfg.stdout)

	// Binary format + explicit rule encoding is rejected cleanly.
	bad_cfg_p := write_tmp_file(t, dir, "bad.toml", transmute([]u8)string("version = 1\n[[rules]]\nfiles = [\"*.xlsx\"]\nformat = \"xlsx\"\nencoding = \"windows-1252\"\n"))
	defer delete(bad_cfg_p)
	rbad := invoke({"config", "--config", bad_cfg_p, "--check"})
	defer run_out_destroy(&rbad)
	testing.expectf(t, rbad.code == 2 && strings.contains(rbad.stderr, "binary format"), "expected binary format encoding error: %d %s", rbad.code, rbad.stderr)

	// XML `schema infer --with-attrs` infers `@attr` and `#text`.
	xml_p := write_tmp_file(t, dir, "feed.xml", transmute([]u8)string(`<feed version="2"><order id="o1">hello</order></feed>`))
	defer delete(xml_p)
	rxml := invoke({"schema", "infer", "--with-attrs", "-c", xml_p})
	defer run_out_destroy(&rxml)
	testing.expectf(t, rxml.code == 0, "schema infer --with-attrs failed: %d %s", rxml.code, rxml.stderr)
	testing.expectf(t, strings.contains(rxml.stdout, `"@version"`) && strings.contains(rxml.stdout, `"@id"`) && strings.contains(rxml.stdout, `"#text"`), "missing materialized attr keys in inferred schema: %s", rxml.stdout)
}

@(test)
etl_skip_bad_and_quarantine_across_fmt_infer_and_parquet :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	nd_src := "{\"id\":1,\"name\":\"a\"}\n{\"id\":2,\"name\":\n{\"id\":3,\"name\":\"c\"}\n"
	nd_p := write_tmp_file(t, dir, "events.ndjson", transmute([]u8)nd_src)
	defer delete(nd_p)

	// 1. `fmt --skip-bad --quarantine --to parquet -o` writes valid rows and quarantines bad record.
	pq_fmt := etl_join_path(dir, "fmt.parquet")
	defer delete(pq_fmt)
	q_fmt := etl_join_path(dir, "q_fmt.jsonl")
	defer delete(q_fmt)
	rf := invoke({"fmt", "--skip-bad", "--quarantine", q_fmt, "--to", "parquet", nd_p, "-o", pq_fmt})
	defer run_out_destroy(&rf)
	testing.expectf(t, rf.code == 5, "fmt --skip-bad expected exit 5, got %d (%s)", rf.code, rf.stderr)
	testing.expect(t, os.exists(pq_fmt), "fmt -o parquet must be committed on --skip-bad")
	rf_read := invoke({"--from", "parquet", "-c", ".id", pq_fmt})
	defer run_out_destroy(&rf_read)
	testing.expectf(t, rf_read.code == 0 && rf_read.stdout == "1\n3\n", "unexpected parquet rows from fmt --skip-bad: code=%d out=%q err=%s", rf_read.code, rf_read.stdout, rf_read.stderr)
	qf_bytes, qf_err := os.read_entire_file_from_path(q_fmt, context.allocator)
	testing.expectf(t, qf_err == nil && strings.contains(string(qf_bytes), `"record":2`), "expected quarantined record 2")
	delete(qf_bytes)

	// 2. `schema infer --skip-bad --quarantine -o` emits schema from valid records and quarantines bad record.
	sch_out := etl_join_path(dir, "inf.schema.json")
	defer delete(sch_out)
	q_inf := etl_join_path(dir, "q_inf.jsonl")
	defer delete(q_inf)
	ri := invoke({"schema", "infer", "--skip-bad", "--quarantine", q_inf, "-c", nd_p, "-o", sch_out})
	defer run_out_destroy(&ri)
	testing.expectf(t, ri.code == 5, "schema infer --skip-bad expected exit 5, got %d (%s)", ri.code, ri.stderr)
	sch_bytes, sch_err := os.read_entire_file_from_path(sch_out, context.allocator)
	testing.expectf(t, sch_err == nil && strings.contains(string(sch_bytes), `"id"`) && strings.contains(string(sch_bytes), `"name"`), "inferred schema missing fields: %s", string(sch_bytes))
	delete(sch_bytes)

	// 3. Query `--skip-bad --quarantine --to parquet -o` commits valid Parquet rows instead of 0 bytes / aborted `-o`.
	pq_q := etl_join_path(dir, "query.parquet")
	defer delete(pq_q)
	q_q := etl_join_path(dir, "q_query.jsonl")
	defer delete(q_q)
	rq := invoke({"--skip-bad", "--quarantine", q_q, "{id, upper: (.name | ascii_upcase)}", "--to", "parquet", nd_p, "-o", pq_q})
	defer run_out_destroy(&rq)
	testing.expectf(t, rq.code == 5, "query --skip-bad --to parquet expected exit 5, got %d (%s)", rq.code, rq.stderr)
	rq_read := invoke({"--from", "parquet", "-c", ".", pq_q})
	defer run_out_destroy(&rq_read)
	testing.expectf(t, rq_read.code == 0 && rq_read.stdout == "{\"id\":1,\"upper\":\"A\"}\n{\"id\":3,\"upper\":\"C\"}\n", "unexpected parquet output from query --skip-bad: code=%d out=%q err=%s", rq_read.code, rq_read.stdout, rq_read.stderr)
}

@(test)
etl_uniform_row_framing_and_parquet_ddl :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	csv_p := write_tmp_file(t, dir, "rows.csv", transmute([]u8)string("id,name\n1,ada\n2,grace\n"))
	defer delete(csv_p)
	nd_p := write_tmp_file(t, dir, "rows.ndjson", transmute([]u8)string("{\"id\":1,\"name\":\"ada\"}\n{\"id\":2,\"name\":\"grace\"}\n"))
	defer delete(nd_p)

	// 1. `schema infer --records` on CSV produces a row-object schema usable for BOTH CSV (`--records`) and NDJSON.
	row_sch := etl_join_path(dir, "row.schema.json")
	defer delete(row_sch)
	rir := invoke({"schema", "infer", "--records", "--infer", "-c", csv_p, "-o", row_sch})
	defer run_out_destroy(&rir)
	testing.expectf(t, rir.code == 0, "infer --records failed: %d %s", rir.code, rir.stderr)
	rb, _ := os.read_entire_file_from_path(row_sch, context.allocator)
	testing.expectf(t, strings.contains(string(rb), `"type":"object"`), "expected row object schema: %s", string(rb))
	delete(rb)

	rc_nd := invoke({"check", "--schema", row_sch, nd_p})
	defer run_out_destroy(&rc_nd)
	testing.expectf(t, rc_nd.code == 0, "check ndjson vs row schema failed: %d %s", rc_nd.code, rc_nd.stderr)

	rc_csv := invoke({"check", "--records", "--infer", "--schema", row_sch, csv_p})
	defer run_out_destroy(&rc_csv)
	testing.expectf(t, rc_csv.code == 0, "check --records csv vs row schema failed: %d %s", rc_csv.code, rc_csv.stderr)

	// 2. `schema infer -s` on NDJSON produces an array schema and `check -s` validates NDJSON against it.
	arr_sch := etl_join_path(dir, "arr.schema.json")
	defer delete(arr_sch)
	ris := invoke({"schema", "infer", "-s", "-c", nd_p, "-o", arr_sch})
	defer run_out_destroy(&ris)
	testing.expectf(t, ris.code == 0, "infer -s failed: %d %s", ris.code, ris.stderr)
	ab, _ := os.read_entire_file_from_path(arr_sch, context.allocator)
	testing.expectf(t, strings.contains(string(ab), `"type":"array"`), "expected array schema: %s", string(ab))
	delete(ab)

	rcs := invoke({"check", "-s", "--schema", arr_sch, nd_p})
	defer run_out_destroy(&rcs)
	testing.expectf(t, rcs.code == 0, "check -s ndjson vs array schema failed: %d %s", rcs.code, rcs.stderr)

	// 3. SQL DDL checks Parquet directly as an array of rows.
	ddl_p := write_tmp_file(t, dir, "rows.sql", transmute([]u8)string("CREATE TABLE rows (id INT NOT NULL, name TEXT NOT NULL);\n"))
	defer delete(ddl_p)
	pq_p := etl_join_path(dir, "rows.parquet")
	defer delete(pq_p)
	rmk := invoke({"fmt", "--infer", "--to", "parquet", csv_p, "-o", pq_p})
	defer run_out_destroy(&rmk)
	testing.expectf(t, rmk.code == 0, "fmt to parquet failed: %d %s", rmk.code, rmk.stderr)
	rc_pq := invoke({"check", "--schema", ddl_p, pq_p})
	defer run_out_destroy(&rc_pq)
	testing.expectf(t, rc_pq.code == 0, "check parquet against SQL DDL failed: %d %s", rc_pq.code, rc_pq.stderr)
}

@(test)
etl_schema_typed_parquet_arrow_and_sql_temporal_cast :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	contract_p := write_tmp_file(t, dir, "contract.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["id", "day", "ts"],
		"properties": {
			"id":    {"type": "integer"},
			"day":   {"type": "string", "format": "date"},
			"ts":    {"type": "string", "format": "date-time"},
			"price": {"type": ["null", "number"]}
		}
	}`))
	defer delete(contract_p)

	in_p := write_tmp_file(t, dir, "in.ndjson", transmute([]u8)string(
		"{\"id\":2,\"day\":\"2026-11-05\",\"ts\":\"2026-11-05T11:45:00Z\",\"price\":null}\n" +
		"{\"id\":1,\"day\":\"2026-11-02\",\"ts\":\"2026-11-02T10:30:00Z\",\"price\":12.5}\n",
	))
	defer delete(in_p)

	// 1. Query with `--schema` + `--to parquet` emits native DATE, TIMESTAMP(MICROS, UTC), and DOUBLE columns.
	pq_out := etl_join_path(dir, "typed.parquet")
	defer delete(pq_out)
	rq_pq := invoke({"--schema", contract_p, ".", "--to", "parquet", in_p, "-o", pq_out})
	defer run_out_destroy(&rq_pq)
	testing.expectf(t, rq_pq.code == 0, "query --schema --to parquet failed: %d %s", rq_pq.code, rq_pq.stderr)
	ri_pq := invoke({"inspect", "-c", pq_out})
	defer run_out_destroy(&ri_pq)
	testing.expectf(t, ri_pq.code == 0, "inspect parquet failed: %d %s", ri_pq.code, ri_pq.stderr)
	testing.expectf(t, strings.contains(ri_pq.stdout, `"logical_type":"DATE"`), "expected Parquet DATE column: %s", ri_pq.stdout)
	testing.expectf(t, strings.contains(ri_pq.stdout, `"logical_type":"TIMESTAMP(MICROS, UTC)"`), "expected Parquet TIMESTAMP(MICROS, UTC): %s", ri_pq.stdout)
	testing.expectf(t, strings.contains(ri_pq.stdout, `"physical_type":"DOUBLE"`), "expected Parquet DOUBLE column: %s", ri_pq.stdout)

	// 2. Query with `--schema` + `--to arrow` emits native Arrow Date + Timestamp and round-trips `.Dates`.
	ar_out := etl_join_path(dir, "typed.arrow")
	defer delete(ar_out)
	rq_ar := invoke({"--schema", contract_p, ".", "--to", "arrow", in_p, "-o", ar_out})
	defer run_out_destroy(&rq_ar)
	testing.expectf(t, rq_ar.code == 0, "query --schema --to arrow failed: %d %s", rq_ar.code, rq_ar.stderr)
	ri_ar := invoke({"inspect", "-c", ar_out})
	defer run_out_destroy(&ri_ar)
	testing.expectf(t, ri_ar.code == 0, "inspect arrow failed: %d %s", ri_ar.code, ri_ar.stderr)
	testing.expectf(t, strings.contains(ri_ar.stdout, `"date32[day]"`), "expected Arrow date column: %s", ri_ar.stdout)
	testing.expectf(t, strings.contains(ri_ar.stdout, `"timestamp[us, UTC]"`), "expected Arrow timestamp column: %s", ri_ar.stdout)

	ar_bytes, ar_err := os.read_entire_file_from_path(ar_out, context.allocator)
	testing.expect(t, ar_err == nil)
	defer delete(ar_bytes)
	adoc, aderr := engine.build(ar_bytes, engine.spec_of_id(.Arrow), {}, context.allocator)
	testing.expectf(t, aderr == nil, "arrow build failed: %v", aderr)
	defer tape.destroy_document(&adoc)
	testing.expect(t, .Dates in adoc.flags, "arrow build must restore .Dates flag")

	// 3. Query `--schema` rejects invalid reshaped output before writing.
	bad_out := etl_join_path(dir, "bad.parquet")
	defer delete(bad_out)
	rbad := invoke({"--schema", contract_p, "{id: \"not-int\", day, ts, price}", "--to", "parquet", in_p, "-o", bad_out})
	defer run_out_destroy(&rbad)
	testing.expectf(t, rbad.code == 1, "expected exit 1 on schema mismatch, got %d (%s)", rbad.code, rbad.stderr)
	testing.expect(t, !os.exists(bad_out), "failed schema check must not commit -o parquet")

	// 4. SQL `CAST(... AS DATE/TIMESTAMPTZ)` preserves native Parquet DATE/TIMESTAMP even across `ORDER BY` (pipeline detach).
	sql_pq := etl_join_path(dir, "sql_dates.parquet")
	defer delete(sql_pq)
	rsql := invoke({
		"--sql",
		"SELECT id, CAST(day AS DATE) AS d, CAST(ts AS TIMESTAMPTZ) AS ts, TRY_CAST('not-a-date' AS DATE) AS bad_d FROM input ORDER BY id ASC",
		"--to", "parquet",
		in_p, "-o", sql_pq,
	})
	defer run_out_destroy(&rsql)
	testing.expectf(t, rsql.code == 0, "sql CAST AS DATE/TIMESTAMPTZ failed: %d %s", rsql.code, rsql.stderr)
	ri_sql := invoke({"inspect", "-c", sql_pq})
	defer run_out_destroy(&ri_sql)
	testing.expectf(t, ri_sql.code == 0, "inspect sql parquet failed: %d %s", ri_sql.code, ri_sql.stderr)
	testing.expectf(t, strings.contains(ri_sql.stdout, `"logical_type":"DATE"`), "expected SQL CAST DATE in Parquet: %s", ri_sql.stdout)
	testing.expectf(t, strings.contains(ri_sql.stdout, `"logical_type":"TIMESTAMP(MICROS, UTC)"`), "expected SQL CAST TIMESTAMPTZ in Parquet: %s", ri_sql.stdout)
	testing.expectf(t, strings.contains(ri_sql.stdout, `"num_rows":2`), "expected 2 rows: %s", ri_sql.stdout)
}
