package capi_test

import "base:runtime"
import "core:c"
import "core:strings"
import "core:testing"
import "stury:capi"
import "stury:engine"
import "stury:testkit"

@(test)
capi_ext_inspect_and_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. stury_inspect on CSV (tabular engine.inspect_to_json) and JSON (generic engine.inspect_to_json)
	csv_src := "name,age,active\nalice,30,true\nbob,25,false\ncarol,41,true\n"
	cp, cn := c_slice(csv_src)
	out_p: [^]u8
	out_n: c.size_t
	err := capi.stury_inspect(a, cp, cn, capi.STURY_FORMAT_CSV, nil, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	insp_csv := string(out_p[:out_n])
	testing.expect(t, strings.contains(insp_csv, `"format":"csv"`))
	testing.expect(t, strings.contains(insp_csv, `"num_rows":3`))
	testing.expect(t, strings.contains(insp_csv, `"name"`))

	json_src := `{"service":"app","port":7420,"tags":["a","b"]}`
	jp, jn := c_slice(json_src)
	err = capi.stury_inspect(a, jp, jn, capi.STURY_FORMAT_JSON, nil, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	insp_json := string(out_p[:out_n])
	testing.expect(t, strings.contains(insp_json, `"format":"json"`))
	testing.expect(t, strings.contains(insp_json, `"root_kind":"object"`))
	testing.expect(t, strings.contains(insp_json, `"service"`))

	// 2. stury_build with INFER_TYPES
	bopts := capi.Build_Opts{
		flags       = capi.STURY_BUILD_INFER_TYPES,
	}
	doc := test_build(t, a, csv_src, capi.STURY_FORMAT_CSV, &bopts)
	defer capi.stury_doc_free(doc)

	written := test_write(t, a, doc, capi.STURY_FORMAT_JSON)
	testing.expect(t, strings.contains(written, `"age":25`))
	testing.expect(t, strings.contains(written, `"active":false`))

	jdoc := test_build(t, a, json_src, capi.STURY_FORMAT_JSON)
	defer capi.stury_doc_free(jdoc)
	testing.expect(t, strings.contains(test_write(t, a, jdoc, capi.STURY_FORMAT_JSON), `"service":"app"`))
}

@(test)
capi_ext_schema_suite :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. JSON Schema compile + check with structured JSON diagnostics
	sc := test_schema_compile(t, a, `{"type":"object","required":["id","name"],"properties":{"id":{"type":"integer"},"name":{"type":"string"}}}`)
	defer capi.stury_schema_free(sc)

	bad_json := "{\n  \"id\": \"oops\"\n}"
	bp, bn := c_slice(bad_json)
	valid := true
	err_p: [^]u8
	err_n: c.size_t
	err := capi.stury_schema_check(a, sc, bp, bn, capi.STURY_FORMAT_JSON, nil, 10, &valid, &err_p, &err_n)
	testing.expect_value(t, err.code, capi.Err_Code.Schema_Invalid)
	testing.expect(t, !valid)
	errs_json := string(err_p[:err_n])
	testing.expect(t, strings.contains(errs_json, `"keyword"`))
	testing.expect(t, strings.contains(errs_json, `"line"`))

	// 2. SQL DDL compile + check against CSV with INFER_TYPES
	ddl_sc := test_schema_compile(t, a, `CREATE TABLE users (id INTEGER NOT NULL, name TEXT NOT NULL);`, capi.STURY_SCHEMA_DDL)
	defer capi.stury_schema_free(ddl_sc)

	good_csv := "id,name\n1,alice\n2,bob\n"
	gp, gn := c_slice(good_csv)
	csv_opts := capi.Build_Opts{flags = capi.STURY_BUILD_INFER_TYPES}
	err = capi.stury_schema_check(a, ddl_sc, gp, gn, capi.STURY_FORMAT_CSV, &csv_opts, 10, &valid, &err_p, &err_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, valid)
	testing.expect_value(t, string(err_p[:err_n]), "[]")

	// 3. stury_schema_infer (JSON Schema)
	doc := test_build(t, a, good_csv, capi.STURY_FORMAT_CSV, &csv_opts)
	defer capi.stury_doc_free(doc)

	out_p: [^]u8
	out_n: c.size_t
	err = capi.stury_schema_infer(a, doc, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"properties"`))

	// 4. stury_schema_diff
	sc2 := test_schema_compile(t, a, `{"type":"object","required":["id","name","email"],"properties":{"id":{"type":"integer"},"name":{"type":"string"},"email":{"type":"string"}}}`)
	defer capi.stury_schema_free(sc2)

	err = capi.stury_schema_diff(a, sc, sc2, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	sdiff := string(out_p[:out_n])
	testing.expect(t, strings.contains(sdiff, `"backward":"no"`))
	testing.expect(t, strings.contains(sdiff, `"forward":"yes"`))
	testing.expect(t, strings.contains(sdiff, `"witness_backward"`))
}

@(private = "file")
Ext_Workspace_Mock :: struct {
	users_csv:  string,
	orders_csv: string,
}

@(private = "file")
ext_mock_resolve :: proc "c" (
	ctx: rawptr,
	name: [^]u8,
	name_len: c.size_t,
	out_bytes: ^[^]u8,
	out_len: ^c.size_t,
	out_fmt: ^u32,
	out_build_opts: ^capi.Build_Opts,
) -> bool {
	ws := (^Ext_Workspace_Mock)(ctx)
	nm := string(name[:int(name_len)])
	if nm == "users.csv" {
		out_bytes^ = raw_data(ws.users_csv)
		out_len^ = c.size_t(len(ws.users_csv))
		out_fmt^ = capi.STURY_FORMAT_CSV
		out_build_opts.flags = capi.STURY_BUILD_INFER_TYPES
		return true
	}
	if nm == "orders.csv" {
		out_bytes^ = raw_data(ws.orders_csv)
		out_len^ = c.size_t(len(ws.orders_csv))
		out_fmt^ = capi.STURY_FORMAT_CSV
		out_build_opts.flags = capi.STURY_BUILD_INFER_TYPES
		return true
	}
	if nm == "empty.csv" {
		out_bytes^, out_len^, out_fmt^ = nil, 0, capi.STURY_FORMAT_CSV
		return true
	}
	return false
}

@(test)
capi_ext_cross_file_sql_jq_overlay_and_diff :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	ws := Ext_Workspace_Mock{
		users_csv  = "id,name\n1,alice\n2,bob\n",
		orders_csv = "oid,uid,total\n10,1,42\n11,2,99\n",
	}

	// 1. Cross-file SQL join with src == NULL
	sprog := test_query_compile(t, a, `SELECT u.name, o.total FROM 'users.csv' AS u JOIN 'orders.csv' AS o ON u.id = o.uid ORDER BY o.total`, capi.STURY_QUERY_SQL)
	defer capi.stury_query_free(sprog)

	col := C_Emit_Collector{ctx = context}
	defer free_c_collector(&col)

	eopts := capi.Eval_Opts{
		resolve     = ext_mock_resolve,
		resolve_ctx = &ws,
	}
	err := capi.stury_query_eval(a, sprog, nil, 0, capi.FORMAT_UNKNOWN, &eopts, c_jq_cb, &col)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	sql_out := strings.join(col.items[:], "\n")
	defer delete(sql_out)
	testing.expect(t, strings.contains(sql_out, `"name":"alice"`))
	testing.expect(t, strings.contains(sql_out, `"total":99`))

	// 2. Cross-file jq with embedded ~sql
	jprog := test_query_compile(t, a, `~sql("SELECT u.name FROM 'users.csv' AS u WHERE u.id = 2")`, capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(jprog)

	clear_c_collector(&col)
	ep, en := c_slice(`{}`)
	err = capi.stury_query_eval(a, jprog, ep, en, capi.STURY_FORMAT_JSON, &eopts, c_jq_cb, &col)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, len(col.items) > 0 && strings.contains(col.items[0], `"bob"`))

	// 3. stury_overlay_apply_jq + stury_overlay_commit preserving comments
	ydoc := test_build(t, a, "# header comment\nservice: app\nport: 7420\n", capi.STURY_FORMAT_YAML)
	defer capi.stury_doc_free(ydoc)

	ov := test_overlay_new(t, a, ydoc)
	defer capi.stury_overlay_free(ov)

	uprog := test_query_compile(t, a, `.port = 8080`, capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(uprog)

	// Passing a non-jq compiled query to stury_overlay_apply_jq returns Invalid_Arg.
	wrong_err := capi.stury_overlay_apply_jq(a, ov, sprog, nil)
	testing.expect_value(t, wrong_err.code, capi.Err_Code.Invalid_Arg)
	testing.expect(t, wrong_err.message != nil && strings.contains(string(wrong_err.message), "expected a compiled jq query"))

	testing.expect_value(t, capi.stury_overlay_apply_jq(a, ov, uprog, nil).code, capi.Err_Code.Ok)

	out_p: [^]u8
	out_n: c.size_t
	dropped: u32
	committed := test_overlay_commit(t, a, ov, capi.FORMAT_UNKNOWN, capi.STURY_COMMIT_REFLOW | capi.STURY_COMMIT_OVERWRITE_FORMULAS, &dropped)
	testing.expect(t, strings.contains(committed, "# header comment"))
	testing.expect(t, strings.contains(committed, "port: 8080"))

	// 4. stury_diff (VALUE, SHAPE, JSON_PATCH)
	da := test_build(t, a, `{"a":1,"b":"old"}`, capi.STURY_FORMAT_JSON)
	defer capi.stury_doc_free(da)
	db := test_build(t, a, `{"a":1,"b":"new","c":true}`, capi.STURY_FORMAT_JSON)
	defer capi.stury_doc_free(db)

	err = capi.stury_diff(a, da, db, capi.STURY_DIFF_VALUE, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"op":"changed"`))
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"op":"added"`))

	err = capi.stury_diff(a, da, db, capi.STURY_DIFF_SHAPE, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"backward"`))

	err = capi.stury_diff(a, da, db, capi.STURY_DIFF_JSON_PATCH, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"op":"replace"`))
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"path":"/b"`))

	// 5. .xlsm path recognition + sheet_selector validation
	xp, xn := c_slice("budget.xlsm")
	testing.expect_value(t, capi.stury_format_of_path(xp, xn), capi.STURY_FORMAT_XLSX)

	// Convert JSON rows -> XLSX, then build with STURY_SHEET_SELECTOR_RANGE
	rp, rn := c_slice(`[{"item":"A","qty":2},{"item":"B","qty":5}]`)
	xlsx_p: [^]u8
	xlsx_n: c.size_t
	testing.expect_value(t, test_convert(a, rp, rn, capi.STURY_FORMAT_JSON, capi.STURY_FORMAT_XLSX, nil, nil, &xlsx_p, &xlsx_n, nil).code, capi.Err_Code.Ok)

	rng_str := "A1:B3"
	bopts_rng := capi.Build_Opts{
		sheet_selector = capi.STURY_SHEET_SELECTOR_RANGE,
		sheet_name     = raw_data(rng_str),
		sheet_name_len = c.size_t(len(rng_str)),
	}
	xdoc := test_build(t, a, string(xlsx_p[:xlsx_n]), capi.STURY_FORMAT_XLSX, &bopts_rng)
	defer capi.stury_doc_free(xdoc)

	xjson := test_write(t, a, xdoc, capi.STURY_FORMAT_JSON)
	testing.expect(t, strings.contains(xjson, `"item":"A"`))
	testing.expect(t, strings.contains(xjson, `"qty":5`))
}

@(private = "file")
build_stored_zip_xlsx :: proc(alloc: runtime.Allocator) -> []u8 {
	entries := [?]testkit.Stored_Zip_Entry{
		{"[Content_Types].xml", `<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>`},
		{"_rels/.rels", `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>`},
		{"xl/workbook.xml", `<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sales" sheetId="1" r:id="rId1"/></sheets></workbook>`},
		{"xl/_rels/workbook.xml.rels", `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>`},
		{"xl/worksheets/sheet1.xml", `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item</t></is></c><c r="B1" t="inlineStr"><is><t>qty</t></is></c><c r="C1" t="inlineStr"><is><t>price</t></is></c><c r="D1" t="inlineStr"><is><t>total</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>Widget</t></is></c><c r="B2"><v>4</v></c><c r="C2"><v>10</v></c><c r="D2"><f>B2*C2</f><v>40</v></c></row></sheetData></worksheet>`},
	}
	return testkit.build_stored_zip(entries[:], alloc)
}

@(test)
capi_ext_overlay_apply_jq_xlsx_formula_provenance :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	xlsx := build_stored_zip_xlsx(context.allocator)
	defer delete(xlsx)

	doc := test_build(t, a, string(xlsx), capi.STURY_FORMAT_XLSX)
	defer capi.stury_doc_free(doc)

	// 1. Clean overlay + stury_overlay_apply_jq mutating only qty must NOT trip Formula_Protected on untouched D2!
	ov := test_overlay_new(t, a, doc)
	defer capi.stury_overlay_free(ov)

	uprog := test_query_compile(t, a, `.[0].qty = 9`, capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(uprog)

	testing.expect_value(t, capi.stury_overlay_apply_jq(a, ov, uprog, nil).code, capi.Err_Code.Ok)

	// Commit with flags = 0 (NO STURY_COMMIT_OVERWRITE_FORMULAS): must succeed and preserve formula D2!
	out1 := test_overlay_commit(t, a, ov)
	doc2 := test_build(t, a, out1, capi.STURY_FORMAT_XLSX)
	defer capi.stury_doc_free(doc2)

	testing.expect(t, strings.contains(test_write(t, a, doc2, capi.STURY_FORMAT_JSON), `"qty":9`))
	testing.expect(t, .Formula in doc2.present)

	// 2. Dirty overlay (prior set_string + apply_jq) also preserves formula cell provenance!
	ov2 := test_overlay_new(t, a, doc)
	defer capi.stury_overlay_free(ov2)
	pi, pin := c_slice("/0/item")
	vi, vin := c_slice("Gadget")
	testing.expect_value(t, test_set_string(a, ov2, pi, pin, vi, vin).code, capi.Err_Code.Ok)
	testing.expect_value(t, capi.stury_overlay_apply_jq(a, ov2, uprog, nil).code, capi.Err_Code.Ok)
	out2 := test_overlay_commit(t, a, ov2)

	doc3 := test_build(t, a, out2, capi.STURY_FORMAT_XLSX)
	defer capi.stury_doc_free(doc3)
	json3 := test_write(t, a, doc3, capi.STURY_FORMAT_JSON)
	testing.expect(t, strings.contains(json3, `"item":"Gadget"`))
	testing.expect(t, strings.contains(json3, `"qty":9`))
	testing.expect(t, .Formula in doc3.present)

	// 3. Budget propagation to resolved aux sources in stury_query_eval (SQL)
	ws := Ext_Workspace_Mock{
		users_csv  = "id,name\n1,alice\n2,bob\n",
		orders_csv = "oid,uid,total\n10,1,42\n11,2,99\n",
	}
	sprog := test_query_compile(t, a, `SELECT u.name FROM 'users.csv' AS u`, capi.STURY_QUERY_SQL)
	defer capi.stury_query_free(sprog)

	eopts_tight := capi.Eval_Opts{
		budget      = {nodes = 1},
		resolve     = ext_mock_resolve,
		resolve_ctx = &ws,
	}
	testing.expect_value(t, capi.stury_query_eval(a, sprog, nil, 0, capi.FORMAT_UNKNOWN, &eopts_tight, nil, nil).code, capi.Err_Code.Budget)
	// G198-F02: resolver returning {NULL, 0} succeeds.
	eprog := test_query_compile(t, a, `SELECT COUNT(*) AS n FROM 'empty.csv'`, capi.STURY_QUERY_SQL)
	defer capi.stury_query_free(eprog)
	eopts_empty := capi.Eval_Opts{resolve = ext_mock_resolve, resolve_ctx = &ws}
	testing.expect_value(t, capi.stury_query_eval(a, eprog, nil, 0, capi.FORMAT_UNKNOWN, &eopts_empty, nil, nil).code, capi.Err_Code.Ok)
}

@(test)
capi_ext_eval_where_json_yaml_xlsx_and_sql :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	eopts_where := capi.Eval_Opts{
		flags       = capi.STURY_EVAL_WHERE,
	}
	eval_jq_where :: proc(t: ^testing.T, a: ^capi.Arena, opts: ^capi.Eval_Opts, q: string, src: []u8, fmt_id: u32, col: ^C_Emit_Collector) {
		clear_c_collector(col)
		prog := test_query_compile(t, a, q, capi.STURY_QUERY_JQ)
		defer capi.stury_query_free(prog)
		testing.expect_value(t, capi.stury_query_eval(a, prog, raw_data(src), c.size_t(len(src)), fmt_id, opts, c_jq_cb, col).code, capi.Err_Code.Ok)
	}
	eval_sql_where :: proc(t: ^testing.T, a: ^capi.Arena, opts: ^capi.Eval_Opts, q: string, src: string, col: ^C_Emit_Collector) {
		clear_c_collector(col)
		sprog := test_query_compile(t, a, q, capi.STURY_QUERY_SQL)
		defer capi.stury_query_free(sprog)
		rp, rn := c_slice(src)
		testing.expect_value(t, capi.stury_query_eval(a, sprog, rp, rn, capi.STURY_FORMAT_JSON, opts, c_jq_cb, col).code, capi.Err_Code.Ok)
	}

	col := C_Emit_Collector{ctx = context}
	defer free_c_collector(&col)

	// 1. jq over multiline JSON: placed values carry `path`, `line`, `col`, `at`.
	json_src := "{\n  \"items\": [\n    {\"name\": \"ada\", \"score\": 40},\n    {\"name\": \"bob\", \"score\": 90}\n  ]\n}\n"
	eval_jq_where(t, a, &eopts_where, ".items[].name", transmute([]u8)json_src, capi.STURY_FORMAT_JSON, &col)
	testing.expect_value(t, len(col.items), 2)
	testing.expect(t, strings.contains(col.items[0], `"value":"ada"`), col.items[0])
	testing.expect(t, strings.contains(col.items[0], `"path":"/items/0/name"`), col.items[0])
	testing.expect(t, strings.contains(col.items[0], `"line":3,`), col.items[0])
	testing.expect(t, strings.contains(col.items[0], `"col":14,`), col.items[0])
	testing.expect(t, strings.contains(col.items[0], `"at":`), col.items[0])
	testing.expect(t, strings.contains(col.items[1], `"value":"bob"`), col.items[1])
	testing.expect(t, strings.contains(col.items[1], `"path":"/items/1/name"`), col.items[1])
	testing.expect(t, strings.contains(col.items[1], `"line":4,`), col.items[1])

	// 2. jq constructed value omits `path`, `line`, `col`, `at`.
	eval_jq_where(t, a, &eopts_where, ".items | length", transmute([]u8)json_src, capi.STURY_FORMAT_JSON, &col)
	testing.expect(t, len(col.items) == 1 && col.items[0] == `{"value":2}`)

	// 3. jq over YAML carries `path`, `line`, `col`, `at`.
	yaml_src := "service:\n  port: 7420\n"
	eval_jq_where(t, a, &eopts_where, ".service.port", transmute([]u8)yaml_src, capi.STURY_FORMAT_YAML, &col)
	out_s := col.items[0] if len(col.items) > 0 else ""
	testing.expect(t, strings.contains(out_s, `"value":7420`), out_s)
	testing.expect(t, strings.contains(out_s, `"path":"/service/port"`), out_s)
	testing.expect(t, strings.contains(out_s, `"line":2,`), out_s)

	// 4. jq over binary XLSX emits `path` and omits `line`/`col`/`at` (no bogus slab coords).
	xlsx_bytes := build_stored_zip_xlsx(context.allocator)
	defer delete(xlsx_bytes)
	eval_jq_where(t, a, &eopts_where, ".[0].item", xlsx_bytes, capi.STURY_FORMAT_XLSX, &col)
	testing.expect(t, len(col.items) == 1 && col.items[0] == `{"value":"Widget","path":"/0/item"}`)

	// 5. SQL `SELECT` (projected row fallback) vs `GROUP BY` (aggregated: no path/line/col/at).
	rows_json := "[\n  {\"name\":\"ada\",\"dept\":\"eng\",\"score\":40},\n  {\"name\":\"bob\",\"dept\":\"eng\",\"score\":90},\n  {\"name\":\"cy\",\"dept\":\"ops\",\"score\":75}\n]\n"
	eval_sql_where(t, a, &eopts_where, "SELECT name FROM _ WHERE score > 50", rows_json, &col)
	testing.expect_value(t, len(col.items), 2)
	testing.expect(t, strings.contains(col.items[0], `"value":{"name":"bob"}`), col.items[0])
	testing.expect(t, strings.contains(col.items[0], `"path":"/1"`), col.items[0])
	testing.expect(t, strings.contains(col.items[0], `"line":3,`), col.items[0])
	testing.expect(t, strings.contains(col.items[1], `"value":{"name":"cy"}`), col.items[1])
	testing.expect(t, strings.contains(col.items[1], `"path":"/2"`), col.items[1])
	testing.expect(t, strings.contains(col.items[1], `"line":4,`), col.items[1])

	eval_sql_where(t, a, &eopts_where, "SELECT dept, COUNT(*) AS n FROM _ GROUP BY dept ORDER BY dept", rows_json, &col)
	testing.expect_value(t, len(col.items), 2)
	testing.expect_value(t, col.items[0], `{"value":{"dept":"eng","n":2}}`)
	testing.expect_value(t, col.items[1], `{"value":{"dept":"ops","n":1}}`)

	// 6. Partial-demand jq projection routes with `where_mode = true` so origins survive on multi-key JSON.
	multi_json := "{\n  \"a\": {\n    \"b\": 42,\n    \"c\": 1\n  },\n  \"z\": 9\n}\n"
	eval_jq_where(t, a, &eopts_where, ".a.b", transmute([]u8)multi_json, capi.STURY_FORMAT_JSON, &col)
	out_m := col.items[0] if len(col.items) > 0 else ""
	testing.expect(t, strings.contains(out_m, `"value":42`), out_m)
	testing.expect(t, strings.contains(out_m, `"path":"/a/b"`), out_m)
	testing.expect(t, strings.contains(out_m, `"line":3,`), out_m)
	testing.expect(t, strings.contains(out_m, `"col":10,`), out_m)

	// 7. `STURY_EVAL_WHERE` enforces `budget.memory` on envelope/path serialization instead of bypassing it.
	{
		// Build a 1 KiB JSON string value; with a tight 512 B memory budget, envelope formatting must exceed cleanly.
		big_sb: strings.Builder
		strings.builder_init(&big_sb)
		defer strings.builder_destroy(&big_sb)
		strings.write_string(&big_sb, `{"s":"`)
		for _ in 0 ..< 1024 {
			strings.write_byte(&big_sb, 'x')
		}
		strings.write_string(&big_sb, `"}`)
		big_json := strings.to_string(big_sb)
		bp, bn := c_slice(big_json)

		prog := test_query_compile(t, a, ".s", capi.STURY_QUERY_JQ)
		defer capi.stury_query_free(prog)

		// Both a budget smaller than the serialized value (512 B) and one that fits `w.buf` (1026 B)
		// but cannot fit `w.buf + ptr_buf + env_buf` (1500 B) must return `.Budget`.
		for lim in ([2]u64{512, 1500}) {
			tight_opts := capi.Eval_Opts{
				flags       = capi.STURY_EVAL_WHERE,
				budget      = {memory = lim},
			}
			clear_c_collector(&col)
			err := capi.stury_query_eval(a, prog, bp, bn, capi.STURY_FORMAT_JSON, &tight_opts, c_jq_cb, &col)
			testing.expect_value(t, err.code, capi.Err_Code.Budget)
		}
	}

	// 8. Unknown eval flags bit still returns `.Invalid_Arg`.
	{
		prog := test_query_compile(t, a, ".", capi.STURY_QUERY_JQ)
		defer capi.stury_query_free(prog)
		jp, jn := c_slice(json_src)
		bad_opts := capi.Eval_Opts{flags = u32(1) << 4}
		err := capi.stury_query_eval(a, prog, jp, jn, capi.STURY_FORMAT_JSON, &bad_opts, nil, nil)
		testing.expect_value(t, err.code, capi.Err_Code.Invalid_Arg)
	}
}

@(test)
capi_write_and_refusal_messages :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. Pretty block YAML preserves comments without compact flow braces.
	{
		doc := test_build(t, a, "# web servers\nreplicas: 3 # scaled by hand\nimage: web:1.4\n", capi.STURY_FORMAT_YAML)
		defer capi.stury_doc_free(doc)

		wopts := capi.Write_Opts{indent = 2}
		dropped: u32
		got := test_write(t, a, doc, capi.STURY_FORMAT_YAML, &wopts, &dropped)
		testing.expect(t, !strings.contains(got, "{"), got)
		testing.expect(t, strings.contains(got, "# web servers"), got)
		testing.expect(t, strings.contains(got, "replicas: 3"), got)
		testing.expect(t, strings.contains(got, "image: web:1.4"), got)
	}

	// 2. Actionable write refusal messages (TOML root, XML root, HTML root, nested cell).
	{
		bopts := capi.Build_Opts{flags = capi.STURY_BUILD_INFER_TYPES}
		doc := test_build(t, a, "city,pop\nParis,2161000\nTokyo,13960000\n", capi.STURY_FORMAT_CSV, &bopts)
		defer capi.stury_doc_free(doc)

		expect_write_unspellable(t, a, doc, capi.STURY_FORMAT_TOML_1_1, nil, "TOML root must be an object")
		expect_write_unspellable(t, a, doc, capi.STURY_FORMAT_XML, nil, "XML requires a single-key root object")
		expect_write_unspellable(t, a, doc, capi.STURY_FORMAT_HTML, nil, "HTML requires a root object")

		// 3. XML with xml_root = "rows" succeeds and wraps output in <rows>...</rows>.
		rp, rn := c_slice("rows")
		xml_opts := capi.Write_Opts{indent = 2, xml_root = rp, xml_root_len = rn}
		xml_got := test_write(t, a, doc, capi.STURY_FORMAT_XML, &xml_opts)
		testing.expect(t, strings.contains(xml_got, "<rows>") && strings.contains(xml_got, "</rows>"), xml_got)
		testing.expect(t, strings.contains(xml_got, "Paris"), xml_got)

		// 4. Plain DSV with '|' delimiter and CRLF.
		dsv_opts := capi.Write_Opts{flags = capi.STURY_WRITE_CRLF, delim = '|'}
		plain_got := test_write(t, a, doc, capi.STURY_FORMAT_PLAIN, &dsv_opts)
		testing.expect(t, strings.contains(plain_got, "city|pop\r\nParis|2161000\r\n"), plain_got)

		// 5. NDJSON (STURY_FRAMING_LINES) & JSON-seq (STURY_FRAMING_SEQ).
		nd_opts := capi.Write_Opts{framing = capi.STURY_FRAMING_LINES}
		nd_got := test_write(t, a, doc, capi.STURY_FORMAT_JSON, &nd_opts)
		testing.expect(t, strings.contains(nd_got, "{\"city\":\"Paris\",\"pop\":2161000}\n"), nd_got)
		testing.expect(t, strings.contains(nd_got, "{\"city\":\"Tokyo\",\"pop\":13960000}\n"), nd_got)

		seq_opts := capi.Write_Opts{framing = capi.STURY_FRAMING_SEQ}
		seq_got := test_write(t, a, doc, capi.STURY_FORMAT_JSON, &seq_opts)
		testing.expect(t, len(seq_got) > 0 && seq_got[0] == 0x1e, seq_got)

		// 6. XLSX with custom sheet_name.
		sp, sn := c_slice("Cities")
		sh_opts := capi.Write_Opts{sheet_name = sp, sheet_name_len = sn}
		sh_got := test_write(t, a, doc, capi.STURY_FORMAT_XLSX, &sh_opts)
		testing.expect(t, len(sh_got) > 0)
		insp_p: [^]u8; insp_n: c.size_t
		shp, shn := c_slice(sh_got)
		testing.expect_value(t, capi.stury_inspect(a, shp, shn, capi.STURY_FORMAT_XLSX, nil, &insp_p, &insp_n).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(string(insp_p[:insp_n]), `"Cities"`), string(insp_p[:insp_n]))
	}

	// 7. Nested object cell refusal + grow_header support.
	{
		doc := test_build(t, a, `[{"a":1,"b":{"x":2}}]`, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(doc)
		expect_write_unspellable(t, a, doc, capi.STURY_FORMAT_CSV, nil, "nested array or object cannot be spelled as a table cell")
	}

	{
		doc := test_build(t, a, `[{"a":1},{"a":2,"b":3}]`, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(doc)

		dropped: u32
		testing.expect_value(t, test_write(t, a, doc, capi.STURY_FORMAT_CSV, nil, &dropped), "a,b\n1,\n2,3\n")
		testing.expect(t, (dropped & capi.STURY_FACT_ABSENT) != 0, "sparse CSV write must report STURY_FACT_ABSENT")

		// Nested cell refusal on sparse rows must still report nested-cell message.
		ndoc := test_build(t, a, `[{"a":1},{"a":2,"b":{"x":3}}]`, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(ndoc)
		expect_write_unspellable(t, a, ndoc, capi.STURY_FORMAT_CSV, nil, "nested array or object cannot be spelled as a table cell")
	}

	// 8. Strict validation of invalid stury_write_opts_t and stury_build_opts_t fields, plus stury_convert with read & write opts.
	{
		doc := test_build(t, a, `{"a":1}`, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8; out_n: c.size_t
		Bad_Write :: struct { fmt: u32, opts: capi.Write_Opts }
		for tc in ([?]Bad_Write{
			{capi.STURY_FORMAT_JSON, {flags = u32(1) << 10}},
			{capi.STURY_FORMAT_JSON, {indent = 2, framing = capi.STURY_FRAMING_LINES}},
			{capi.STURY_FORMAT_CSV,  {indent = 2}},
			{capi.STURY_FORMAT_JSON, {delim = '|'}},
		}) {
			o := tc.opts
			testing.expect_value(t, capi.stury_write(a, doc, tc.fmt, &o, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
		}

		// Strict format-mismatched Build_Opts rejection on stury_validate/build.
		jp, jn := c_slice(`{"a":1}`)
		for bad_bo in ([?]capi.Build_Opts{
			{csv_delim = ';'},
			{flags = capi.STURY_BUILD_NO_HEADER},
			{flags = capi.STURY_BUILD_INFER_TYPES},
			{flags = capi.STURY_BUILD_ALL_SHEETS},
			{header_row = 2},
		}) {
			bo := bad_bo
			testing.expect_value(t, capi.stury_validate(a, jp, jn, capi.STURY_FORMAT_JSON, &bo).code, capi.Err_Code.Invalid_Arg)
		}

		// build + write with both read_opts (semicolon CSV + infer) and write_opts (sort_keys).
		semi_csv := "b;a\n2;1\n"
		sp, sn := c_slice(semi_csv)
		ro := capi.Build_Opts{csv_delim = ';', flags = capi.STURY_BUILD_INFER_TYPES}
		wo := capi.Write_Opts{flags = capi.STURY_WRITE_SORT_KEYS}
		testing.expect_value(t, test_convert(a, sp, sn, capi.STURY_FORMAT_CSV, capi.STURY_FORMAT_JSON, &ro, &wo, &out_p, &out_n, nil).code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out_p[:out_n]), `[{"a":1,"b":2}]`)
	}
}

@(test)
capi_ext_overlay_set_json :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. CSV: set /3 with object row and set /- with array row -> commits cleanly preserving existing rows
	{
		doc := test_build(t, a, "city,country,population\nOslo,NO,709000\nBergen,NO,289000\nTromso,NO,78000\n", capi.STURY_FORMAT_CSV)
		defer capi.stury_doc_free(doc)

		ov := test_overlay_new(t, a, doc)
		defer capi.stury_overlay_free(ov)

		p3, p3n := c_slice("/3")
		r3p, r3n := c_slice(`{"city":"Trondheim","country":"NO","population":212000}`)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, p3, p3n, r3p, r3n).code, capi.Err_Code.Ok)

		pm, pmn := c_slice("/-")
		rmp, rmn := c_slice(`["Stavanger","NO",146000]`)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, pm, pmn, rmp, rmn).code, capi.Err_Code.Ok)

		got := test_overlay_commit(t, a, ov, capi.FORMAT_UNKNOWN, capi.STURY_COMMIT_REFLOW)
		want := "city,country,population\nOslo,NO,709000\nBergen,NO,289000\nTromso,NO,78000\nTrondheim,NO,212000\nStavanger,NO,146000\n"
		testing.expect_value(t, got, want)
	}

	// 2. JSON, YAML, TOML: nested object/array/bool/float/null/escaped-string via stury_overlay_set_json
	Set_Json_Case :: struct {
		src, ptr, payload: string,
		fmt, commit_flags: u32,
		wants:             []string,
	}
	for tc in ([?]Set_Json_Case{
		{
			src = `{"meta":{"v":1}}`, ptr = "/payload",
			payload = `{"flag":true,"off":false,"pi":3.14159,"none":null,"msg":"line1\n\"quoted\"\t\\ok","arr":[1,2.5,"hi\nbye",{"k\n1":"v"}]}`,
			fmt = capi.STURY_FORMAT_JSON,
			wants = {`"flag":true`, `"pi":3.14159`, `"none":null`, `"line1\n\"quoted\"\t\\ok"`},
		},
		{
			src = "# header\nservice: app\n", ptr = "/limits",
			payload = `{"enabled":true,"ratio":0.75,"empty":null,"tags":["a","b"],"note":"hi\nthere"}`,
			fmt = capi.STURY_FORMAT_YAML, commit_flags = capi.STURY_COMMIT_REFLOW,
			wants = {"# header", "enabled: true", "ratio: 0.75"},
		},
		{
			src = "# cfg\nname = \"app\"\n", ptr = "/server",
			payload = `{"tls":true,"rate":1.5,"hosts":["localhost","127.0.0.1"],"banner":"hi \"tom\""}`,
			fmt = capi.STURY_FORMAT_TOML_1_1, commit_flags = capi.STURY_COMMIT_REFLOW,
			wants = {"# cfg", "tls = true", "rate = 1.5"},
		},
	}) {
		doc := test_build(t, a, tc.src, tc.fmt)
		defer capi.stury_doc_free(doc)
		ov := test_overlay_new(t, a, doc)
		defer capi.stury_overlay_free(ov)
		ptr, ptr_n := c_slice(tc.ptr)
		vp, vn := c_slice(tc.payload)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptr, ptr_n, vp, vn).code, capi.Err_Code.Ok)
		got := test_overlay_commit(t, a, ov, capi.FORMAT_UNKNOWN, tc.commit_flags)
		gp, gn := c_slice(got)
		testing.expect_value(t, capi.stury_validate(a, gp, gn, tc.fmt, nil).code, capi.Err_Code.Ok)
		for w in tc.wants {
			testing.expect(t, strings.contains(got, w), got)
		}
	}

	// 3. Invalid JSON & NULL/invalid arg safety (zero leaks)
	{
		doc := test_build(t, a, `{"a":1}`, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(doc)

		ov := test_overlay_new(t, a, doc)
		defer capi.stury_overlay_free(ov)

		ptr, ptr_n := c_slice("/a")
		bad1, bad1_n := c_slice("{not json")
		e1 := capi.stury_overlay_set_json(a, ov, ptr, ptr_n, bad1, bad1_n)
		testing.expect_value(t, e1.code, capi.Err_Code.Syntax)
		testing.expect(t, e1.message != nil)

		bad2, bad2_n := c_slice("1 2")
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptr, ptr_n, bad2, bad2_n).code, capi.Err_Code.Syntax)

		non_nil_empty, _ := c_slice(" ")
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptr, ptr_n, non_nil_empty, 0).code, capi.Err_Code.Syntax)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptr, ptr_n, non_nil_empty, 1).code, capi.Err_Code.Syntax)

		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptr, ptr_n, nil, 0).code, capi.Err_Code.Invalid_Arg)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptr, ptr_n, nil, 4).code, capi.Err_Code.Invalid_Arg)
		testing.expect_value(t, capi.stury_overlay_set_json(a, nil, ptr, ptr_n, bad1, bad1_n).code, capi.Err_Code.Invalid_Arg)
	}

	// 4. Deep-nesting iterative conversion (2,000-deep JSON array) + exact u64 > max(i64)
	{
		doc := test_build(t, a, `{"deep":null,"big":0}`, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(doc)

		ov := test_overlay_new(t, a, doc)
		defer capi.stury_overlay_free(ov)

		DEPTH :: 2000
		deep_buf := make([dynamic]u8, 0, DEPTH * 2 + 1)
		defer delete(deep_buf)
		for _ in 0 ..< DEPTH { append(&deep_buf, '[') }
		append(&deep_buf, '1')
		for _ in 0 ..< DEPTH { append(&deep_buf, ']') }

		dptr, dptr_n := c_slice("/deep")
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, dptr, dptr_n, raw_data(deep_buf), c.size_t(len(deep_buf))).code, capi.Err_Code.Ok)

		bptr, bptr_n := c_slice("/big")
		bp, bn := c_slice("18446744073709551615")
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, bptr, bptr_n, bp, bn).code, capi.Err_Code.Ok)

		got := test_overlay_commit(t, a, ov)
		testing.expect(t, strings.contains(got, `"big":18446744073709551615`), got)
		testing.expect(t, strings.contains(got, "[[[[1]]]]"), got)
		gp, gn := c_slice(got)
		testing.expect_value(t, capi.stury_validate(a, gp, gn, capi.STURY_FORMAT_JSON, nil).code, capi.Err_Code.Ok)
	}
}

@(test)
capi_review_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. deploy.yaml-shaped single-object root -> XLSX / ODS gives nested-cell refusal (not generic).
	{
		doc := test_build(t, a, "service: api\nreplicas: 3\ndatabase:\n  host: db.internal\n  port: 5432\n", capi.STURY_FORMAT_YAML)
		defer capi.stury_doc_free(doc)

		expect_write_unspellable(t, a, doc, capi.STURY_FORMAT_XLSX, nil, "nested array or object cannot be spelled as a table cell")
		expect_write_unspellable(t, a, doc, capi.STURY_FORMAT_ODS, nil, "nested array or object cannot be spelled as a table cell")
	}

	// 2. Heterogeneous column array -> Parquet & Arrow give column-type-conflict refusal; empty -> empty-input refusal.
	{
		doc := test_build(t, a, `[{"a":1},{"a":"two"}]`, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(doc)

		expect_write_unspellable(t, a, doc, capi.STURY_FORMAT_PARQUET, nil, "incompatible types for Parquet")
		expect_write_unspellable(t, a, doc, capi.STURY_FORMAT_ARROW, nil, "incompatible types for Arrow")

		edoc := test_build(t, a, `[{}]`, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(edoc)
		expect_write_unspellable(t, a, edoc, capi.STURY_FORMAT_PARQUET, nil, "cannot infer schema from empty input")
	}

	// 3. STURY_FORMAT_PLAIN build options with csv_delim='|' and STURY_BUILD_INFER_TYPES.
	{
		bopts := capi.Build_Opts{
			flags       = capi.STURY_BUILD_INFER_TYPES,
			csv_delim   = '|',
		}
		doc := test_build(t, a, "city|pop|active\nParis|2161000|true\nTokyo|13960000|false\n", capi.STURY_FORMAT_PLAIN, &bopts)
		defer capi.stury_doc_free(doc)

		got := test_write(t, a, doc, capi.STURY_FORMAT_JSON)
		testing.expect(t, strings.contains(got, `"city":"Paris","pop":2161000,"active":true`), got)
		testing.expect(t, strings.contains(got, `"city":"Tokyo","pop":13960000,"active":false`), got)
	}

	// 4. STURY_FRAMING_SEQ with indent=2 preserves indentation for array roots.
	{
		doc := test_build(t, a, `[{"a":1},{"a":2}]`, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(doc)

		wopts := capi.Write_Opts{
			indent      = 2,
			framing     = capi.STURY_FRAMING_SEQ,
		}
		got := test_write(t, a, doc, capi.STURY_FORMAT_JSON, &wopts)
		testing.expect(t, strings.contains(got, "\x1e{\n  \"a\": 1\n}\n"), got)
		testing.expect(t, strings.contains(got, "\x1e{\n  \"a\": 2\n}\n"), got)
	}
}

@(test)
capi_xpath_and_zstd :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. XPath 1.0 compile, eval, options/budget/flags, syntax error, and nil safety.
	{
		xp_p, xp_n := c_slice("//book[price > 20]/title/text()")
		xml_p, xml_n := c_slice("<lib><book><title>A</title><price>10</price></book><book><title>B</title><price>30</price></book></lib>")
		xp: ^capi.Query_Handle
		testing.expect_value(t, capi.stury_query_compile(a, xp_p, xp_n, capi.STURY_QUERY_XPATH, &xp).code, capi.Err_Code.Ok)
		testing.expect(t, xp != nil)
		defer capi.stury_query_free(xp)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		testing.expect_value(t, capi.stury_query_eval(a, xp, xml_p, xml_n, capi.STURY_FORMAT_XML, nil, c_jq_cb, &col).code, capi.Err_Code.Ok)
		testing.expect_value(t, len(col.items), 1)
		if len(col.items) == 1 { testing.expect_value(t, col.items[0], `"B"`) }

		// XPath rejects unsupported eval flags and honors primary_opts / budget.
		bad_flags := capi.Eval_Opts{flags = capi.STURY_EVAL_WHERE}
		testing.expect_value(t, capi.stury_query_eval(a, xp, xml_p, xml_n, capi.STURY_FORMAT_XML, &bad_flags, nil, nil).code, capi.Err_Code.Invalid_Arg)
		tight_budget := capi.Eval_Opts{budget = {steps = 1}}
		testing.expect_value(t, capi.stury_query_eval(a, xp, xml_p, xml_n, capi.STURY_FORMAT_XML, &tight_budget, nil, nil).code, capi.Err_Code.Budget)

		bad_p, bad_n := c_slice("///[bad")
		bad_xp: ^capi.Query_Handle
		testing.expect_value(t, capi.stury_query_compile(a, bad_p, bad_n, capi.STURY_QUERY_XPATH, &bad_xp).code, capi.Err_Code.Syntax)
		testing.expect(t, bad_xp == nil)
		testing.expect_value(t, capi.stury_query_eval(a, nil, xml_p, xml_n, capi.STURY_FORMAT_XML, nil, c_jq_cb, &col).code, capi.Err_Code.Invalid_Arg)
		capi.stury_query_free(nil)
	}

	// 2. Zstd plain & raw-dictionary round-trip, decompression budget, invalid level, corrupt frame, and nil safety.
	{
		sample := `{"service":"checkout","region":"eu-central-1","status":"ok","items":[1,2,3,4,5]}`
		raw_dict := `{"service":"checkout","region":"eu-central-1","status":"ok","items":[`
		sp, sn := c_slice(sample)
		dp, dn := c_slice(raw_dict)

		comp: [^]u8; comp_n: c.size_t
		decomp: [^]u8; decomp_n: c.size_t
		testing.expect_value(t, capi.stury_zstd_compress(a, sp, sn, 3, nil, &comp, &comp_n).code, capi.Err_Code.Ok)
		testing.expect(t, comp != nil && comp_n >= 4 && comp[0] == 0x28 && comp[1] == 0xB5 && comp[2] == 0x2F && comp[3] == 0xFD)
		testing.expect_value(t, capi.stury_zstd_decompress(a, comp, comp_n, nil, nil, &decomp, &decomp_n).code, capi.Err_Code.Ok)
		testing.expect_value(t, string(decomp[:decomp_n]), sample)

		lim := capi.Budget{memory = 16}
		testing.expect_value(t, capi.stury_zstd_decompress(a, comp, comp_n, nil, &lim, &decomp, &decomp_n).code, capi.Err_Code.Budget)

		dict: ^engine.Zstd_Dict
		testing.expect_value(t, capi.stury_zstd_dict_new(dp, dn, &dict).code, capi.Err_Code.Ok)
		testing.expect(t, dict != nil)
		defer capi.stury_zstd_dict_free(dict)

		testing.expect_value(t, capi.stury_zstd_compress(a, sp, sn, 3, dict, &comp, &comp_n).code, capi.Err_Code.Ok)
		testing.expect_value(t, capi.stury_zstd_decompress(a, comp, comp_n, dict, nil, &decomp, &decomp_n).code, capi.Err_Code.Ok)
		testing.expect_value(t, string(decomp[:decomp_n]), sample)

		testing.expect_value(t, capi.stury_zstd_compress(a, sp, sn, 10, nil, &comp, &comp_n).code, capi.Err_Code.Invalid_Arg)
		bad_p, bad_n := c_slice("not-zstd")
		testing.expect_value(t, capi.stury_zstd_decompress(a, bad_p, bad_n, nil, nil, &decomp, &decomp_n).code, capi.Err_Code.Syntax)
		testing.expect_value(t, capi.stury_zstd_dict_new(dp, dn, nil).code, capi.Err_Code.Invalid_Arg)
		capi.stury_zstd_dict_free(nil)
	}
}
