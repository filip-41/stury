package capi_test

import "base:runtime"
import "core:c"
import "core:encoding/endian"
import "core:hash"
import "core:strings"
import "core:testing"
import "stury:capi"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import schema_pkg "stury:lib/schema/schema"
import "stury:stury"
import "stury:testkit"

@(test)
capi_ext_inspect_build_ex_and_page_json :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// 1. stury_inspect on CSV (tabular engine.inspect_to_json) and JSON (generic doc inspect)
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

	// 2. stury_build_ex with INFER_TYPES + stury_doc_page_json pagination
	bopts := capi.Build_Opts{
		struct_size = u32(size_of(capi.Build_Opts)),
		flags       = capi.STURY_BUILD_INFER_TYPES,
	}
	doc: ^tape.Document
	err = capi.stury_build_ex(a, cp, cn, capi.STURY_FORMAT_CSV, &bopts, &doc)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(doc)

	total: u64
	err = capi.stury_doc_page_json(a, doc, 1, 1, 0, &out_p, &out_n, &total)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect_value(t, total, u64(3))
	page := string(out_p[:out_n])
	testing.expect(t, strings.contains(page, `"total_rows":3`))
	testing.expect(t, strings.contains(page, `"offset":1`))
	testing.expect(t, strings.contains(page, `"age":25`))
	testing.expect(t, strings.contains(page, `"active":false`))
	testing.expect(t, !strings.contains(page, `"alice"`))

	// Single-object doc pagination returns total_rows=1
	jdoc: ^tape.Document
	err = capi.stury_build_ex(a, jp, jn, capi.STURY_FORMAT_JSON, nil, &jdoc)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(jdoc)
	err = capi.stury_doc_page_json(a, jdoc, 0, 10, 0, &out_p, &out_n, &total)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect_value(t, total, u64(1))
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"service":"app"`))
}

@(test)
capi_ext_schema_suite :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// 1. JSON Schema compile_ex + check_errors
	sc_src := `{"type":"object","required":["id","name"],"properties":{"id":{"type":"integer"},"name":{"type":"string"}}}`
	sp, sn := c_slice(sc_src)
	sc: ^schema_pkg.Compiled
	err := capi.stury_schema_compile_ex(a, sp, sn, capi.STURY_SCHEMA_JSON, &sc)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_schema_free(sc)

	bad_json := "{\n  \"id\": \"oops\"\n}"
	bp, bn := c_slice(bad_json)
	valid := true
	err_p: [^]u8
	err_n: c.size_t
	err = capi.stury_schema_check_errors(a, sc, bp, bn, capi.STURY_FORMAT_JSON, nil, 10, &valid, &err_p, &err_n)
	testing.expect_value(t, err.code, capi.Err_Code.Schema_Invalid)
	testing.expect(t, !valid)
	errs_json := string(err_p[:err_n])
	testing.expect(t, strings.contains(errs_json, `"keyword"`))
	testing.expect(t, strings.contains(errs_json, `"line"`))

	// 2. SQL DDL compile_ex + check_errors against CSV with INFER_TYPES
	ddl_src := `CREATE TABLE users (id INTEGER NOT NULL, name TEXT NOT NULL);`
	dp, dn := c_slice(ddl_src)
	ddl_sc: ^schema_pkg.Compiled
	err = capi.stury_schema_compile_ex(a, dp, dn, capi.STURY_SCHEMA_DDL, &ddl_sc)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_schema_free(ddl_sc)

	good_csv := "id,name\n1,alice\n2,bob\n"
	gp, gn := c_slice(good_csv)
	csv_opts := capi.Build_Opts{struct_size = u32(size_of(capi.Build_Opts)), flags = capi.STURY_BUILD_INFER_TYPES}
	err = capi.stury_schema_check_errors(a, ddl_sc, gp, gn, capi.STURY_FORMAT_CSV, &csv_opts, 10, &valid, &err_p, &err_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, valid)
	testing.expect_value(t, string(err_p[:err_n]), "[]")

	// 3. stury_schema_infer (JSON Schema + SQL DDL)
	doc: ^tape.Document
	err = capi.stury_build_ex(a, gp, gn, capi.STURY_FORMAT_CSV, &csv_opts, &doc)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(doc)

	out_p: [^]u8
	out_n: c.size_t
	err = capi.stury_schema_infer(a, doc, capi.STURY_SCHEMA_JSON, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"properties"`))

	err = capi.stury_schema_infer(a, doc, capi.STURY_SCHEMA_DDL, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	ddl_inf := string(out_p[:out_n])
	testing.expect(t, strings.contains(ddl_inf, "CREATE TABLE"))
	testing.expect(t, strings.contains(ddl_inf, `"id"`))

	err = capi.stury_schema_infer(a, doc, capi.STURY_SCHEMA_XSD, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Unsupported)

	// 4. stury_schema_diff
	sc2_src := `{"type":"object","required":["id","name","email"],"properties":{"id":{"type":"integer"},"name":{"type":"string"},"email":{"type":"string"}}}`
	s2p, s2n := c_slice(sc2_src)
	sc2: ^schema_pkg.Compiled
	err = capi.stury_schema_compile_ex(a, s2p, s2n, capi.STURY_SCHEMA_JSON, &sc2)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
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
	return false
}

@(test)
capi_ext_cross_file_sql_jq_overlay_and_diff :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	ws := Ext_Workspace_Mock{
		users_csv  = "id,name\n1,alice\n2,bob\n",
		orders_csv = "oid,uid,total\n10,1,42\n11,2,99\n",
	}

	// 1. Cross-file SQL join with src == NULL
	sql_src := `SELECT u.name, o.total FROM 'users.csv' AS u JOIN 'orders.csv' AS o ON u.id = o.uid ORDER BY o.total`
	qp, qn := c_slice(sql_src)
	sprog: ^stury.Sql_Program
	err := capi.stury_sql_compile(a, qp, qn, &sprog)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_sql_free(sprog)

	col := C_Emit_Collector{ctx = context}
	defer free_c_collector(&col)

	eopts := capi.Eval_Opts{
		struct_size = u32(size_of(capi.Eval_Opts)),
		resolve     = ext_mock_resolve,
		resolve_ctx = &ws,
	}
	err = capi.stury_sql_eval_ex(a, sprog, nil, 0, capi.FORMAT_UNKNOWN, &eopts, c_jq_cb, &col)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	sql_out := strings.join(col.values[:], "\n")
	defer delete(sql_out)
	testing.expect(t, strings.contains(sql_out, `"name":"alice"`))
	testing.expect(t, strings.contains(sql_out, `"total":99`))

	// 2. Cross-file jq with embedded ~sql
	jq_src := `~sql("SELECT u.name FROM 'users.csv' AS u WHERE u.id = 2")`
	jqp, jqn := c_slice(jq_src)
	jprog: ^stury.Jq_Program
	err = capi.stury_jq_compile(a, jqp, jqn, &jprog)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(jprog)

	clear_c_collector(&col)
	empty_obj := `{}`
	ep, en := c_slice(empty_obj)
	err = capi.stury_jq_eval_ex(a, jprog, ep, en, capi.STURY_FORMAT_JSON, &eopts, c_jq_cb, &col)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, len(col.values) > 0 && strings.contains(col.values[0], `"bob"`))

	// 3. stury_overlay_apply_jq + stury_overlay_commit_ex preserving comments
	yaml_src := "# header comment\nservice: app\nport: 7420\n"
	yp, yn := c_slice(yaml_src)
	ydoc: ^tape.Document
	err = capi.stury_build(a, yp, yn, capi.STURY_FORMAT_YAML, nil, &ydoc)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(ydoc)

	ov: ^edit.Overlay
	err = capi.stury_overlay_new(a, ydoc, &ov)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_overlay_free(ov)

	upd_src := `.port = 8080`
	up, un := c_slice(upd_src)
	uprog: ^stury.Jq_Program
	err = capi.stury_jq_compile(a, up, un, &uprog)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(uprog)

	err = capi.stury_overlay_apply_jq(a, ov, uprog, nil)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)

	out_p: [^]u8
	out_n: c.size_t
	dropped: u32
	err = capi.stury_overlay_commit_ex(a, ov, capi.FORMAT_UNKNOWN, capi.STURY_COMMIT_REFLOW | capi.STURY_COMMIT_OVERWRITE_FORMULAS, &out_p, &out_n, &dropped)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	committed := string(out_p[:out_n])
	testing.expect(t, strings.contains(committed, "# header comment"))
	testing.expect(t, strings.contains(committed, "port: 8080"))

	// 4. stury_diff (VALUE, SHAPE, JSON_PATCH)
	doc_a_src := `{"a":1,"b":"old"}`
	doc_b_src := `{"a":1,"b":"new","c":true}`
	ap, an := c_slice(doc_a_src)
	bp2, bn2 := c_slice(doc_b_src)
	da, db: ^tape.Document
	testing.expect_value(t, capi.stury_build(a, ap, an, capi.STURY_FORMAT_JSON, nil, &da).code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(da)
	testing.expect_value(t, capi.stury_build(a, bp2, bn2, capi.STURY_FORMAT_JSON, nil, &db).code, capi.Err_Code.Ok)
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

	// 5. .xlsm path recognition + sheet_selector validation + STURY_PAGE_INCLUDE_FACTS
	xlsm_path := "budget.xlsm"
	xp, xn := c_slice(xlsm_path)
	testing.expect_value(t, capi.stury_format_of_path(xp, xn), capi.STURY_FORMAT_XLSX)

	// Convert JSON rows -> XLSX, then build with STURY_SHEET_SELECTOR_RANGE and page with STURY_PAGE_INCLUDE_FACTS
	rows_json := `[{"item":"A","qty":2},{"item":"B","qty":5}]`
	rp, rn := c_slice(rows_json)
	xlsx_p: [^]u8
	xlsx_n: c.size_t
	testing.expect_value(t, capi.stury_convert(a, rp, rn, capi.STURY_FORMAT_JSON, capi.STURY_FORMAT_XLSX, nil, &xlsx_p, &xlsx_n, nil).code, capi.Err_Code.Ok)

	rng_str := "A1:B3"
	bopts_rng := capi.Build_Opts{
		struct_size    = u32(size_of(capi.Build_Opts)),
		sheet_selector = capi.STURY_SHEET_SELECTOR_RANGE,
		sheet_name     = raw_data(rng_str),
		sheet_name_len = c.size_t(len(rng_str)),
	}
	xdoc: ^tape.Document
	testing.expect_value(t, capi.stury_build_ex(a, xlsx_p, xlsx_n, capi.STURY_FORMAT_XLSX, &bopts_rng, &xdoc).code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(xdoc)

	xtotal: u64
	testing.expect_value(t, capi.stury_doc_page_json(a, xdoc, 0, 10, capi.STURY_PAGE_INCLUDE_FACTS, &out_p, &out_n, &xtotal).code, capi.Err_Code.Ok)
	testing.expect_value(t, xtotal, u64(2))
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"headers":["item","qty"]`))
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"cell_facts":{`))
}

@(private = "file")
Stored_Zip_Entry :: struct { name: string, data: string }

@(private = "file")
build_stored_zip_entries :: proc(entries: []Stored_Zip_Entry, alloc: runtime.Allocator) -> []u8 {
	put_u16 :: proc(buf: ^[dynamic]u8, v: u16) {
		tmp: [2]u8
		endian.put_u16(tmp[:], .Little, v)
		append(buf, ..tmp[:])
	}
	put_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
		tmp: [4]u8
		endian.put_u32(tmp[:], .Little, v)
		append(buf, ..tmp[:])
	}

	buf := make([dynamic]u8, 0, 4096, alloc)
	cd := make([dynamic]u8, 0, 1024, alloc)
	defer delete(cd)

	for e in entries {
		offset := u32(len(buf))
		data_b := transmute([]u8)e.data
		crc := hash.crc32(data_b)
		put_u32(&buf, 0x04034b50)
		put_u16(&buf, 20)
		put_u16(&buf, 0)
		put_u16(&buf, 0)
		put_u16(&buf, 0)
		put_u16(&buf, 0)
		put_u32(&buf, crc)
		put_u32(&buf, u32(len(data_b)))
		put_u32(&buf, u32(len(data_b)))
		put_u16(&buf, u16(len(e.name)))
		put_u16(&buf, 0)
		append(&buf, ..transmute([]u8)e.name)
		append(&buf, ..data_b)

		put_u32(&cd, 0x02014b50)
		put_u16(&cd, 20)
		put_u16(&cd, 20)
		put_u16(&cd, 0)
		put_u16(&cd, 0)
		put_u16(&cd, 0)
		put_u16(&cd, 0)
		put_u32(&cd, crc)
		put_u32(&cd, u32(len(data_b)))
		put_u32(&cd, u32(len(data_b)))
		put_u16(&cd, u16(len(e.name)))
		put_u16(&cd, 0)
		put_u16(&cd, 0)
		put_u16(&cd, 0)
		put_u16(&cd, 0)
		put_u32(&cd, 0)
		put_u32(&cd, offset)
		append(&cd, ..transmute([]u8)e.name)
	}

	cd_off := u32(len(buf))
	append(&buf, ..cd[:])
	put_u32(&buf, 0x06054b50)
	put_u16(&buf, 0)
	put_u16(&buf, 0)
	put_u16(&buf, u16(len(entries)))
	put_u16(&buf, u16(len(entries)))
	put_u32(&buf, u32(len(cd)))
	put_u32(&buf, cd_off)
	put_u16(&buf, 0)
	return buf[:]
}

@(private = "file")
build_stored_zip_xlsx :: proc(alloc: runtime.Allocator) -> []u8 {
	entries := [?]Stored_Zip_Entry{
		{"[Content_Types].xml", `<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>`},
		{"_rels/.rels", `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>`},
		{"xl/workbook.xml", `<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sales" sheetId="1" r:id="rId1"/></sheets></workbook>`},
		{"xl/_rels/workbook.xml.rels", `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>`},
		{"xl/worksheets/sheet1.xml", `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>item</t></is></c><c r="B1" t="inlineStr"><is><t>qty</t></is></c><c r="C1" t="inlineStr"><is><t>price</t></is></c><c r="D1" t="inlineStr"><is><t>total</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>Widget</t></is></c><c r="B2"><v>4</v></c><c r="C2"><v>10</v></c><c r="D2"><f>B2*C2</f><v>40</v></c></row></sheetData></worksheet>`},
	}
	return build_stored_zip_entries(entries[:], alloc)
}

@(test)
capi_ext_overlay_apply_jq_xlsx_formula_provenance :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	xlsx := build_stored_zip_xlsx(context.allocator)
	defer delete(xlsx)

	doc: ^tape.Document
	err := capi.stury_build_ex(a, raw_data(xlsx), c.size_t(len(xlsx)), capi.STURY_FORMAT_XLSX, nil, &doc)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(doc)

	// 1. Clean overlay + stury_overlay_apply_jq mutating only qty must NOT trip Formula_Protected on untouched D2!
	ov: ^edit.Overlay
	testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
	defer capi.stury_overlay_free(ov)

	upd_qty := `.[0].qty = 9`
	up, un := c_slice(upd_qty)
	uprog: ^stury.Jq_Program
	testing.expect_value(t, capi.stury_jq_compile(a, up, un, &uprog).code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(uprog)

	testing.expect_value(t, capi.stury_overlay_apply_jq(a, ov, uprog, nil).code, capi.Err_Code.Ok)

	out_p: [^]u8
	out_n: c.size_t
	// Commit with flags = 0 (NO STURY_COMMIT_OVERWRITE_FORMULAS): must succeed and preserve formula D2!
	err = capi.stury_overlay_commit_ex(a, ov, capi.FORMAT_UNKNOWN, 0, &out_p, &out_n, nil)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)

	doc2: ^tape.Document
	testing.expect_value(t, capi.stury_build_ex(a, out_p, out_n, capi.STURY_FORMAT_XLSX, nil, &doc2).code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(doc2)

	page_p: [^]u8
	page_n: c.size_t
	testing.expect_value(t, capi.stury_doc_page_json(a, doc2, 0, 10, capi.STURY_PAGE_INCLUDE_FACTS, &page_p, &page_n, nil).code, capi.Err_Code.Ok)
	page := string(page_p[:page_n])
	testing.expect(t, strings.contains(page, `"qty":9`))
	testing.expect(t, strings.contains(page, `"formula":"=B2*C2"`))

	// 2. Dirty overlay (prior set_string + apply_jq) also preserves formula cell provenance!
	ov2: ^edit.Overlay
	testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov2).code, capi.Err_Code.Ok)
	defer capi.stury_overlay_free(ov2)
	ptr_item := "/0/item"
	val_item := "Gadget"
	testing.expect_value(t, capi.stury_overlay_set_string(a, ov2, raw_data(ptr_item), c.size_t(len(ptr_item)), raw_data(val_item), c.size_t(len(val_item))).code, capi.Err_Code.Ok)
	testing.expect_value(t, capi.stury_overlay_apply_jq(a, ov2, uprog, nil).code, capi.Err_Code.Ok)
	err = capi.stury_overlay_commit_ex(a, ov2, capi.FORMAT_UNKNOWN, 0, &out_p, &out_n, nil)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)

	doc3: ^tape.Document
	testing.expect_value(t, capi.stury_build_ex(a, out_p, out_n, capi.STURY_FORMAT_XLSX, nil, &doc3).code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(doc3)
	testing.expect_value(t, capi.stury_doc_page_json(a, doc3, 0, 10, capi.STURY_PAGE_INCLUDE_FACTS, &page_p, &page_n, nil).code, capi.Err_Code.Ok)
	page3 := string(page_p[:page_n])
	testing.expect(t, strings.contains(page3, `"item":"Gadget"`))
	testing.expect(t, strings.contains(page3, `"qty":9`))
	testing.expect(t, strings.contains(page3, `"formula":"=B2*C2"`))

	// 3. Budget propagation to resolved aux sources in stury_sql_eval_ex
	ws := Ext_Workspace_Mock{
		users_csv  = "id,name\n1,alice\n2,bob\n",
		orders_csv = "oid,uid,total\n10,1,42\n11,2,99\n",
	}
	sql_src := `SELECT u.name FROM 'users.csv' AS u`
	qp, qn := c_slice(sql_src)
	sprog: ^stury.Sql_Program
	testing.expect_value(t, capi.stury_sql_compile(a, qp, qn, &sprog).code, capi.Err_Code.Ok)
	defer capi.stury_sql_free(sprog)

	eopts_tight := capi.Eval_Opts{
		struct_size = u32(size_of(capi.Eval_Opts)),
		budget      = {nodes = 1},
		resolve     = ext_mock_resolve,
		resolve_ctx = &ws,
	}
	err = capi.stury_sql_eval_ex(a, sprog, nil, 0, capi.FORMAT_UNKNOWN, &eopts_tight, nil, nil)
	testing.expect_value(t, err.code, capi.Err_Code.Budget)
}

@(test)
capi_ext_eval_where_json_yaml_xlsx_and_sql :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	defer capi.stury_arena_free(a)

	eopts_where := capi.Eval_Opts{
		struct_size = u32(size_of(capi.Eval_Opts)),
		flags       = capi.STURY_EVAL_WHERE,
	}

	// 1. jq over multiline JSON: placed values carry `path`, `line`, `col`, `at`.
	json_src := "{\n  \"items\": [\n    {\"name\": \"ada\", \"score\": 40},\n    {\"name\": \"bob\", \"score\": 90}\n  ]\n}\n"
	jp, jn := c_slice(json_src)
	{
		q := ".items[].name"
		qp, qn := c_slice(q)
		prog: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, qp, qn, &prog).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(prog)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		err := capi.stury_jq_eval_ex(a, prog, jp, jn, capi.STURY_FORMAT_JSON, &eopts_where, c_jq_cb, &col)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		lines := col.values[:]
		testing.expect_value(t, len(lines), 2)
		testing.expect(t, strings.contains(lines[0], `"value":"ada"`), lines[0])
		testing.expect(t, strings.contains(lines[0], `"path":"/items/0/name"`), lines[0])
		testing.expect(t, strings.contains(lines[0], `"line":3,`), lines[0])
		testing.expect(t, strings.contains(lines[0], `"col":14,`), lines[0])
		testing.expect(t, strings.contains(lines[0], `"at":`), lines[0])
		testing.expect(t, strings.contains(lines[1], `"value":"bob"`), lines[1])
		testing.expect(t, strings.contains(lines[1], `"path":"/items/1/name"`), lines[1])
		testing.expect(t, strings.contains(lines[1], `"line":4,`), lines[1])
	}

	// 2. jq constructed value omits `path`, `line`, `col`, `at`.
	{
		q := ".items | length"
		qp, qn := c_slice(q)
		prog: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, qp, qn, &prog).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(prog)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		err := capi.stury_jq_eval_ex(a, prog, jp, jn, capi.STURY_FORMAT_JSON, &eopts_where, c_jq_cb, &col)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		testing.expect(t, len(col.values) == 1 && col.values[0] == `{"value":2}`)
	}

	// 3. jq over YAML carries `path`, `line`, `col`, `at`.
	{
		yaml_src := "service:\n  port: 7420\n"
		yp, yn := c_slice(yaml_src)
		q := ".service.port"
		qp, qn := c_slice(q)
		prog: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, qp, qn, &prog).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(prog)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		err := capi.stury_jq_eval_ex(a, prog, yp, yn, capi.STURY_FORMAT_YAML, &eopts_where, c_jq_cb, &col)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		out_s := col.values[0] if len(col.values) > 0 else ""
		testing.expect(t, strings.contains(out_s, `"value":7420`), out_s)
		testing.expect(t, strings.contains(out_s, `"path":"/service/port"`), out_s)
		testing.expect(t, strings.contains(out_s, `"line":2,`), out_s)
	}

	// 4. jq over binary XLSX emits `path` and omits `line`/`col`/`at` (no bogus slab coords).
	{
		xlsx_bytes := build_stored_zip_xlsx(context.allocator)
		defer delete(xlsx_bytes)
		q := ".[0].item"
		qp, qn := c_slice(q)
		prog: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, qp, qn, &prog).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(prog)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		err := capi.stury_jq_eval_ex(a, prog, raw_data(xlsx_bytes), c.size_t(len(xlsx_bytes)), capi.STURY_FORMAT_XLSX, &eopts_where, c_jq_cb, &col)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		testing.expect(t, len(col.values) == 1 && col.values[0] == `{"value":"Widget","path":"/0/item"}`)
	}

	// 5. SQL `SELECT` (projected row fallback) vs `GROUP BY` (aggregated: no path/line/col/at).
	rows_json := "[\n  {\"name\":\"ada\",\"dept\":\"eng\",\"score\":40},\n  {\"name\":\"bob\",\"dept\":\"eng\",\"score\":90},\n  {\"name\":\"cy\",\"dept\":\"ops\",\"score\":75}\n]\n"
	rp, rn := c_slice(rows_json)
	{
		sq := "SELECT name FROM _ WHERE score > 50"
		sqp, sqn := c_slice(sq)
		sprog: ^stury.Sql_Program
		testing.expect_value(t, capi.stury_sql_compile(a, sqp, sqn, &sprog).code, capi.Err_Code.Ok)
		defer capi.stury_sql_free(sprog)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		err := capi.stury_sql_eval_ex(a, sprog, rp, rn, capi.STURY_FORMAT_JSON, &eopts_where, c_jq_cb, &col)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		lines := col.values[:]
		testing.expect_value(t, len(lines), 2)
		testing.expect(t, strings.contains(lines[0], `"value":{"name":"bob"}`), lines[0])
		testing.expect(t, strings.contains(lines[0], `"path":"/1"`), lines[0])
		testing.expect(t, strings.contains(lines[0], `"line":3,`), lines[0])
		testing.expect(t, strings.contains(lines[1], `"value":{"name":"cy"}`), lines[1])
		testing.expect(t, strings.contains(lines[1], `"path":"/2"`), lines[1])
		testing.expect(t, strings.contains(lines[1], `"line":4,`), lines[1])
	}
	{
		sq := "SELECT dept, COUNT(*) AS n FROM _ GROUP BY dept ORDER BY dept"
		sqp, sqn := c_slice(sq)
		sprog: ^stury.Sql_Program
		testing.expect_value(t, capi.stury_sql_compile(a, sqp, sqn, &sprog).code, capi.Err_Code.Ok)
		defer capi.stury_sql_free(sprog)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		err := capi.stury_sql_eval_ex(a, sprog, rp, rn, capi.STURY_FORMAT_JSON, &eopts_where, c_jq_cb, &col)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		lines := col.values[:]
		testing.expect_value(t, len(lines), 2)
		testing.expect_value(t, lines[0], `{"value":{"dept":"eng","n":2}}`)
		testing.expect_value(t, lines[1], `{"value":{"dept":"ops","n":1}}`)
	}

	// 6. Partial-demand jq projection routes with `where_mode = true` so origins survive on multi-key JSON.
	{
		multi_json := "{\n  \"a\": {\n    \"b\": 42,\n    \"c\": 1\n  },\n  \"z\": 9\n}\n"
		mp, mn := c_slice(multi_json)
		q := ".a.b"
		qp, qn := c_slice(q)
		prog: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, qp, qn, &prog).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(prog)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		err := capi.stury_jq_eval_ex(a, prog, mp, mn, capi.STURY_FORMAT_JSON, &eopts_where, c_jq_cb, &col)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		out_s := col.values[0] if len(col.values) > 0 else ""
		testing.expect(t, strings.contains(out_s, `"value":42`), out_s)
		testing.expect(t, strings.contains(out_s, `"path":"/a/b"`), out_s)
		testing.expect(t, strings.contains(out_s, `"line":3,`), out_s)
		testing.expect(t, strings.contains(out_s, `"col":10,`), out_s)
	}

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

		q := ".s"
		qp, qn := c_slice(q)
		prog: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, qp, qn, &prog).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(prog)

		// Both a budget smaller than the serialized value (512 B) and one that fits `w.buf` (1026 B)
		// but cannot fit `w.buf + ptr_buf + env_buf` (1500 B) must return `.Budget`.
		for lim in ([2]u64{512, 1500}) {
			tight_opts := capi.Eval_Opts{
				struct_size = u32(size_of(capi.Eval_Opts)),
				flags       = capi.STURY_EVAL_WHERE,
				budget      = {memory = lim},
			}
			col := C_Emit_Collector{ctx = context}
			defer free_c_collector(&col)
			err := capi.stury_jq_eval_ex(a, prog, bp, bn, capi.STURY_FORMAT_JSON, &tight_opts, c_jq_cb, &col)
			testing.expect_value(t, err.code, capi.Err_Code.Budget)
		}
	}

	// 8. Unknown eval flags bit still returns `.Invalid_Arg`.
	{
		q := "."
		qp, qn := c_slice(q)
		prog: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, qp, qn, &prog).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(prog)
		bad_opts := capi.Eval_Opts{struct_size = u32(size_of(capi.Eval_Opts)), flags = u32(1) << 4}
		err := capi.stury_jq_eval_ex(a, prog, jp, jn, capi.STURY_FORMAT_JSON, &bad_opts, nil, nil)
		testing.expect_value(t, err.code, capi.Err_Code.Invalid_Arg)
	}
}

@(test)
capi_write_ex_and_refusal_messages :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// 1. Pretty block YAML preserves comments without compact flow braces.
	{
		yaml_src := "# web servers\nreplicas: 3 # scaled by hand\nimage: web:1.4\n"
		yp, yn := c_slice(yaml_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, yp, yn, capi.STURY_FORMAT_YAML, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		wopts := capi.Write_Opts{
			struct_size = u32(size_of(capi.Write_Opts)),
			indent      = 2,
		}
		out_p: [^]u8
		out_n: c.size_t
		dropped: u32
		err := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_YAML, &wopts, &out_p, &out_n, &dropped)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect(t, !strings.contains(got, "{"), got)
		testing.expect(t, strings.contains(got, "# web servers"), got)
		testing.expect(t, strings.contains(got, "replicas: 3"), got)
		testing.expect(t, strings.contains(got, "image: web:1.4"), got)
	}

	// 2. Actionable write refusal messages (TOML root, XML root, HTML root, nested cell).
	{
		csv_src := "city,pop\nParis,2161000\nTokyo,13960000\n"
		cp, cn := c_slice(csv_src)
		bopts := capi.Build_Opts{struct_size = u32(size_of(capi.Build_Opts)), flags = capi.STURY_BUILD_INFER_TYPES}
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build_ex(a, cp, cn, capi.STURY_FORMAT_CSV, &bopts, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8
		out_n: c.size_t
		err_toml := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_TOML_1_1, nil, &out_p, &out_n, nil)
		testing.expect_value(t, err_toml.code, capi.Err_Code.Unspellable)
		testing.expect(t, err_toml.message != nil && strings.contains(string(err_toml.message), "TOML root must be an object"), string(err_toml.message))

		err_xml := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_XML, nil, &out_p, &out_n, nil)
		testing.expect_value(t, err_xml.code, capi.Err_Code.Unspellable)
		testing.expect(t, err_xml.message != nil && strings.contains(string(err_xml.message), "XML requires a single-key root object"), string(err_xml.message))

		err_html := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_HTML, nil, &out_p, &out_n, nil)
		testing.expect_value(t, err_html.code, capi.Err_Code.Unspellable)
		testing.expect(t, err_html.message != nil && strings.contains(string(err_html.message), "HTML requires a root object"), string(err_html.message))

		// 3. XML with xml_root = "rows" succeeds and wraps output in <rows>...</rows>.
		root_name := "rows"
		rp, rn := c_slice(root_name)
		xml_opts := capi.Write_Opts{
			struct_size  = u32(size_of(capi.Write_Opts)),
			indent       = 2,
			xml_root     = rp,
			xml_root_len = rn,
		}
		err_xml_ok := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_XML, &xml_opts, &out_p, &out_n, nil)
		testing.expect_value(t, err_xml_ok.code, capi.Err_Code.Ok)
		xml_got := string(out_p[:out_n])
		testing.expect(t, strings.contains(xml_got, "<rows>") && strings.contains(xml_got, "</rows>"), xml_got)
		testing.expect(t, strings.contains(xml_got, "Paris"), xml_got)

		// 4. Plain DSV with '|' delimiter and CRLF.
		dsv_opts := capi.Write_Opts{
			struct_size = u32(size_of(capi.Write_Opts)),
			flags       = capi.STURY_WRITE_CRLF,
			delim       = '|',
		}
		err_plain := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_PLAIN, &dsv_opts, &out_p, &out_n, nil)
		testing.expect_value(t, err_plain.code, capi.Err_Code.Ok)
		plain_got := string(out_p[:out_n])
		testing.expect(t, strings.contains(plain_got, "city|pop\r\nParis|2161000\r\n"), plain_got)

		// 5. NDJSON (STURY_FRAMING_LINES) & JSON-seq (STURY_FRAMING_SEQ).
		nd_opts := capi.Write_Opts{
			struct_size = u32(size_of(capi.Write_Opts)),
			framing     = capi.STURY_FRAMING_LINES,
		}
		err_nd := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_JSON, &nd_opts, &out_p, &out_n, nil)
		testing.expect_value(t, err_nd.code, capi.Err_Code.Ok)
		nd_got := string(out_p[:out_n])
		testing.expect(t, strings.contains(nd_got, "{\"city\":\"Paris\",\"pop\":2161000}\n"), nd_got)
		testing.expect(t, strings.contains(nd_got, "{\"city\":\"Tokyo\",\"pop\":13960000}\n"), nd_got)

		seq_opts := capi.Write_Opts{
			struct_size = u32(size_of(capi.Write_Opts)),
			framing     = capi.STURY_FRAMING_SEQ,
		}
		err_seq := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_JSON, &seq_opts, &out_p, &out_n, nil)
		testing.expect_value(t, err_seq.code, capi.Err_Code.Ok)
		seq_got := string(out_p[:out_n])
		testing.expect(t, len(seq_got) > 0 && seq_got[0] == 0x1e, seq_got)

		// 6. XLSX with custom sheet_name.
		sh_name := "Cities"
		sp, sn := c_slice(sh_name)
		sh_opts := capi.Write_Opts{
			struct_size    = u32(size_of(capi.Write_Opts)),
			sheet_name     = sp,
			sheet_name_len = sn,
		}
		err_sh := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_XLSX, &sh_opts, &out_p, &out_n, nil)
		testing.expect_value(t, err_sh.code, capi.Err_Code.Ok)
		testing.expect(t, out_n > 0)
		insp_p: [^]u8
		insp_n: c.size_t
		testing.expect_value(t, capi.stury_inspect(a, out_p, out_n, capi.STURY_FORMAT_XLSX, nil, &insp_p, &insp_n).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(string(insp_p[:insp_n]), `"Cities"`), string(insp_p[:insp_n]))
	}

	// 7. Nested object cell refusal + grow_header support.
	{
		nested_json := `[{"a":1,"b":{"x":2}}]`
		np, nn := c_slice(nested_json)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, np, nn, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8
		out_n: c.size_t
		err := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_CSV, nil, &out_p, &out_n, nil)
		testing.expect_value(t, err.code, capi.Err_Code.Unspellable)
		testing.expect(t, err.message != nil && strings.contains(string(err.message), "nested array or object cannot be spelled as a table cell"), string(err.message))
	}

	{
		ragged_json := `[{"a":1},{"a":2,"b":3}]`
		rp, rn := c_slice(ragged_json)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, rp, rn, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8
		out_n: c.size_t
		dropped: u32
		grow_opts := capi.Write_Opts{
			struct_size = u32(size_of(capi.Write_Opts)),
			flags       = capi.STURY_WRITE_GROW_HEADER,
		}
		err := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_CSV, &grow_opts, &out_p, &out_n, &dropped)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out_p[:out_n]), "a,b\n1,\n2,3\n")
		testing.expect(t, (dropped & capi.STURY_FACT_ABSENT) != 0, "sparse CSV write must report STURY_FACT_ABSENT")

		// Nested cell refusal with STURY_WRITE_GROW_HEADER must still report nested-cell message.
		nested_json := `[{"a":1},{"a":2,"b":{"x":3}}]`
		np, nn := c_slice(nested_json)
		ndoc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, np, nn, capi.STURY_FORMAT_JSON, nil, &ndoc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(ndoc)
		nerr := capi.stury_write_ex(a, ndoc, capi.STURY_FORMAT_CSV, &grow_opts, &out_p, &out_n, nil)
		testing.expect_value(t, nerr.code, capi.Err_Code.Unspellable)
		testing.expect(t, nerr.message != nil && strings.contains(string(nerr.message), "nested array or object cannot be spelled as a table cell"), string(nerr.message))
	}

	// 8. Strict validation of invalid stury_write_opts_t fields.
	{
		src := `{"a":1}`
		sp, sn := c_slice(src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, sp, sn, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8
		out_n: c.size_t

		bad_size := capi.Write_Opts{struct_size = 1}
		testing.expect_value(t, capi.stury_write_ex(a, doc, capi.STURY_FORMAT_JSON, &bad_size, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)

		bad_res := capi.Write_Opts{struct_size = u32(size_of(capi.Write_Opts)), _reserved = {1, 0, 0, 0}}
		testing.expect_value(t, capi.stury_write_ex(a, doc, capi.STURY_FORMAT_JSON, &bad_res, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)

		bad_flag := capi.Write_Opts{struct_size = u32(size_of(capi.Write_Opts)), flags = u32(1) << 10}
		testing.expect_value(t, capi.stury_write_ex(a, doc, capi.STURY_FORMAT_JSON, &bad_flag, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)

		bad_nd := capi.Write_Opts{struct_size = u32(size_of(capi.Write_Opts)), indent = 2, framing = capi.STURY_FRAMING_LINES}
		testing.expect_value(t, capi.stury_write_ex(a, doc, capi.STURY_FORMAT_JSON, &bad_nd, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)

		bad_csv_ind := capi.Write_Opts{struct_size = u32(size_of(capi.Write_Opts)), indent = 2}
		testing.expect_value(t, capi.stury_write_ex(a, doc, capi.STURY_FORMAT_CSV, &bad_csv_ind, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)

		bad_foreign := capi.Write_Opts{struct_size = u32(size_of(capi.Write_Opts)), delim = '|'}
		testing.expect_value(t, capi.stury_write_ex(a, doc, capi.STURY_FORMAT_JSON, &bad_foreign, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	}
}

@(test)
capi_ext_overlay_set_json :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// 1. CSV: set /3 with object row and set /- with array row -> commits cleanly preserving existing rows
	{
		csv_src := "city,country,population\nOslo,NO,709000\nBergen,NO,289000\nTromso,NO,78000\n"
		cp, cn := c_slice(csv_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, cp, cn, capi.STURY_FORMAT_CSV, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)

		p3, p3n := c_slice("/3")
		row_obj := `{"city":"Trondheim","country":"NO","population":212000}`
		r3p, r3n := c_slice(row_obj)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, p3, p3n, r3p, r3n).code, capi.Err_Code.Ok)

		pm, pmn := c_slice("/-")
		row_arr := `["Stavanger","NO",146000]`
		rmp, rmn := c_slice(row_arr)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, pm, pmn, rmp, rmn).code, capi.Err_Code.Ok)

		out_p: [^]u8
		out_n: c.size_t
		err := capi.stury_overlay_commit_ex(a, ov, capi.FORMAT_UNKNOWN, capi.STURY_COMMIT_REFLOW, &out_p, &out_n, nil)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		want := "city,country,population\nOslo,NO,709000\nBergen,NO,289000\nTromso,NO,78000\nTrondheim,NO,212000\nStavanger,NO,146000\n"
		testing.expect_value(t, got, want)
	}

	// 2. JSON, YAML, TOML: nested object/array/bool/float/null/escaped-string via stury_overlay_set_json
	{
		json_src := `{"meta":{"v":1}}`
		jp, jn := c_slice(json_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, jp, jn, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)

		ptr, ptr_n := c_slice("/payload")
		payload := `{"flag":true,"off":false,"pi":3.14159,"none":null,"msg":"line1\n\"quoted\"\t\\ok","arr":[1,2.5,"hi\nbye",{"k\n1":"v"}]}`
		vp, vn := c_slice(payload)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptr, ptr_n, vp, vn).code, capi.Err_Code.Ok)

		out_p: [^]u8
		out_n: c.size_t
		testing.expect_value(t, capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, false, &out_p, &out_n, nil).code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect_value(t, capi.stury_validate(a, out_p, out_n, capi.STURY_FORMAT_JSON, nil).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(got, `"flag":true`), got)
		testing.expect(t, strings.contains(got, `"pi":3.14159`), got)
		testing.expect(t, strings.contains(got, `"none":null`), got)
		testing.expect(t, strings.contains(got, `"line1\n\"quoted\"\t\\ok"`), got)
	}

	{
		yaml_src := "# header\nservice: app\n"
		yp, yn := c_slice(yaml_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, yp, yn, capi.STURY_FORMAT_YAML, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)

		ptr, ptr_n := c_slice("/limits")
		payload := `{"enabled":true,"ratio":0.75,"empty":null,"tags":["a","b"],"note":"hi\nthere"}`
		vp, vn := c_slice(payload)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptr, ptr_n, vp, vn).code, capi.Err_Code.Ok)

		out_p: [^]u8
		out_n: c.size_t
		testing.expect_value(t, capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, true, &out_p, &out_n, nil).code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect_value(t, capi.stury_validate(a, out_p, out_n, capi.STURY_FORMAT_YAML, nil).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(got, "# header"), got)
		testing.expect(t, strings.contains(got, "enabled: true"), got)
		testing.expect(t, strings.contains(got, "ratio: 0.75"), got)
	}

	{
		toml_src := "# cfg\nname = \"app\"\n"
		tp, tn := c_slice(toml_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, tp, tn, capi.STURY_FORMAT_TOML_1_1, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)

		ptr, ptr_n := c_slice("/server")
		payload := `{"tls":true,"rate":1.5,"hosts":["localhost","127.0.0.1"],"banner":"hi \"tom\""}`
		vp, vn := c_slice(payload)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptr, ptr_n, vp, vn).code, capi.Err_Code.Ok)

		out_p: [^]u8
		out_n: c.size_t
		testing.expect_value(t, capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, true, &out_p, &out_n, nil).code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect_value(t, capi.stury_validate(a, out_p, out_n, capi.STURY_FORMAT_TOML_1_1, nil).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(got, "# cfg"), got)
		testing.expect(t, strings.contains(got, "tls = true"), got)
		testing.expect(t, strings.contains(got, "rate = 1.5"), got)
	}

	// 3. Invalid JSON & NULL/invalid arg safety (zero leaks)
	{
		json_src := `{"a":1}`
		jp, jn := c_slice(json_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, jp, jn, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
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
		json_src := `{"deep":null,"big":0}`
		jp, jn := c_slice(json_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, jp, jn, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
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
		big_u64 := "18446744073709551615"
		bp, bn := c_slice(big_u64)
		testing.expect_value(t, capi.stury_overlay_set_json(a, ov, bptr, bptr_n, bp, bn).code, capi.Err_Code.Ok)

		out_p: [^]u8
		out_n: c.size_t
		testing.expect_value(t, capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, false, &out_p, &out_n, nil).code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect(t, strings.contains(got, `"big":18446744073709551615`), got)
		testing.expect(t, strings.contains(got, "[[[[1]]]]"), got)
		testing.expect_value(t, capi.stury_validate(a, out_p, out_n, capi.STURY_FORMAT_JSON, nil).code, capi.Err_Code.Ok)
	}
}

@(test)
capi_review_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// 1. deploy.yaml-shaped single-object root -> XLSX / ODS gives nested-cell refusal (not generic).
	{
		deploy_yaml := "service: api\nreplicas: 3\ndatabase:\n  host: db.internal\n  port: 5432\n"
		yp, yn := c_slice(deploy_yaml)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, yp, yn, capi.STURY_FORMAT_YAML, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8
		out_n: c.size_t
		err_xlsx := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_XLSX, nil, &out_p, &out_n, nil)
		testing.expect_value(t, err_xlsx.code, capi.Err_Code.Unspellable)
		testing.expect(t, err_xlsx.message != nil && strings.contains(string(err_xlsx.message), "nested array or object cannot be spelled as a table cell"), string(err_xlsx.message))

		err_ods := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_ODS, nil, &out_p, &out_n, nil)
		testing.expect_value(t, err_ods.code, capi.Err_Code.Unspellable)
		testing.expect(t, err_ods.message != nil && strings.contains(string(err_ods.message), "nested array or object cannot be spelled as a table cell"), string(err_ods.message))
	}

	// 2. Heterogeneous column array -> Parquet & Arrow give column-type-conflict refusal; empty -> empty-input refusal.
	{
		het_json := `[{"a":1},{"a":"two"}]`
		hp, hn := c_slice(het_json)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, hp, hn, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8
		out_n: c.size_t
		err_pq := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_PARQUET, nil, &out_p, &out_n, nil)
		testing.expect_value(t, err_pq.code, capi.Err_Code.Unspellable)
		testing.expect(t, err_pq.message != nil && strings.contains(string(err_pq.message), "incompatible types for Parquet"), string(err_pq.message))

		err_ar := capi.stury_write_ex(a, doc, capi.STURY_FORMAT_ARROW, nil, &out_p, &out_n, nil)
		testing.expect_value(t, err_ar.code, capi.Err_Code.Unspellable)
		testing.expect(t, err_ar.message != nil && strings.contains(string(err_ar.message), "incompatible types for Arrow"), string(err_ar.message))

		empty_json := `[{}]`
		ep, en := c_slice(empty_json)
		edoc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, ep, en, capi.STURY_FORMAT_JSON, nil, &edoc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(edoc)

		err_pq_e := capi.stury_write_ex(a, edoc, capi.STURY_FORMAT_PARQUET, nil, &out_p, &out_n, nil)
		testing.expect_value(t, err_pq_e.code, capi.Err_Code.Unspellable)
		testing.expect(t, err_pq_e.message != nil && strings.contains(string(err_pq_e.message), "cannot infer schema from empty input"), string(err_pq_e.message))
	}

	// 3. STURY_FORMAT_PLAIN build options with csv_delim='|' and STURY_BUILD_INFER_TYPES.
	{
		plain_src := "city|pop|active\nParis|2161000|true\nTokyo|13960000|false\n"
		pp, pn := c_slice(plain_src)
		bopts := capi.Build_Opts{
			struct_size = u32(size_of(capi.Build_Opts)),
			flags       = capi.STURY_BUILD_INFER_TYPES,
			csv_delim   = '|',
		}
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build_ex(a, pp, pn, capi.STURY_FORMAT_PLAIN, &bopts, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8
		out_n: c.size_t
		testing.expect_value(t, capi.stury_write(a, doc, capi.STURY_FORMAT_JSON, &out_p, &out_n, nil).code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect(t, strings.contains(got, `"city":"Paris","pop":2161000,"active":true`), got)
		testing.expect(t, strings.contains(got, `"city":"Tokyo","pop":13960000,"active":false`), got)
	}

	// 4. STURY_FRAMING_SEQ with indent=2 preserves indentation for array roots.
	{
		arr_json := `[{"a":1},{"a":2}]`
		ap, an := c_slice(arr_json)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, ap, an, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		wopts := capi.Write_Opts{
			struct_size = u32(size_of(capi.Write_Opts)),
			indent      = 2,
			framing     = capi.STURY_FRAMING_SEQ,
		}
		out_p: [^]u8
		out_n: c.size_t
		testing.expect_value(t, capi.stury_write_ex(a, doc, capi.STURY_FORMAT_JSON, &wopts, &out_p, &out_n, nil).code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect(t, strings.contains(got, "\x1e{\n  \"a\": 1\n}\n"), got)
		testing.expect(t, strings.contains(got, "\x1e{\n  \"a\": 2\n}\n"), got)
	}

	// 5. Non-array root `stury_doc_page_json` honors STURY_PAGE_INCLUDE_FACTS and handles non-finite floats without turning the object into null.
	{
		yaml_src := "host: db # primary\nratio: .nan\n"
		yp, yn := c_slice(yaml_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, yp, yn, capi.STURY_FORMAT_YAML, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8
		out_n: c.size_t
		total: u64
		testing.expect_value(t, capi.stury_doc_page_json(a, doc, 0, 10, capi.STURY_PAGE_INCLUDE_FACTS, &out_p, &out_n, &total).code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect_value(t, total, u64(1))
		testing.expect(t, strings.contains(got, `"rows":[{"host":"db","ratio":null}]`), got)
		testing.expect(t, strings.contains(got, `"/0/host":{"comment":" primary"}`), got)
	}

	// 6. Resolver callback receives pre-populated `out_build_opts->struct_size == sizeof(Build_Opts)`.
	{
		Check_Size_Ctx :: struct {
			csv:          string,
			saw_size:     u32,
		}
		resolve_check :: proc "c" (
			ctx: rawptr,
			name: [^]u8,
			name_len: c.size_t,
			out_bytes: ^[^]u8,
			out_len: ^c.size_t,
			out_fmt: ^u32,
			out_bopts: ^capi.Build_Opts,
		) -> bool {
			_ = name; _ = name_len
			c_ctx := (^Check_Size_Ctx)(ctx)
			if out_bopts != nil {
				c_ctx.saw_size = out_bopts.struct_size
			}
			out_bytes^ = raw_data(c_ctx.csv)
			out_len^ = c.size_t(len(c_ctx.csv))
			out_fmt^ = capi.STURY_FORMAT_CSV
			return true
		}
		sql_q := "SELECT a FROM 't.csv'"
		qp, qn := c_slice(sql_q)
		prog: ^stury.Sql_Program
		testing.expect_value(t, capi.stury_sql_compile(a, qp, qn, &prog).code, capi.Err_Code.Ok)
		defer capi.stury_sql_free(prog)

		rctx := Check_Size_Ctx{csv = "a\n1\n"}
		eopts := capi.Eval_Opts{
			struct_size = u32(size_of(capi.Eval_Opts)),
			resolve     = resolve_check,
			resolve_ctx = &rctx,
		}
		testing.expect_value(t, capi.stury_sql_eval_ex(a, prog, nil, 0, capi.FORMAT_UNKNOWN, &eopts, nil, nil).code, capi.Err_Code.Ok)
		testing.expect_value(t, rctx.saw_size, u32(size_of(capi.Build_Opts)))
	}

	// 7. `stury_doc_page_json` with `STURY_PAGE_INCLUDE_FACTS` emits `"link"` for cell hyperlinks.
	{
		entries := [?]Stored_Zip_Entry{
			{"[Content_Types].xml", `<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>`},
			{"_rels/.rels", `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>`},
			{"xl/workbook.xml", `<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>`},
			{"xl/_rels/workbook.xml.rels", `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>`},
			{"xl/worksheets/sheet1.xml", `<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>site</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>Home</t></is></c></row></sheetData><hyperlinks><hyperlink ref="A2" r:id="rIdH1"/></hyperlinks></worksheet>`},
			{"xl/worksheets/_rels/sheet1.xml.rels", `<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rIdH1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink" Target="https://example.com" TargetMode="External"/></Relationships>`},
		}
		xlsx_bytes := build_stored_zip_entries(entries[:], context.allocator)
		defer delete(xlsx_bytes)

		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, raw_data(xlsx_bytes), c.size_t(len(xlsx_bytes)), capi.STURY_FORMAT_XLSX, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		out_p: [^]u8
		out_n: c.size_t
		testing.expect_value(t, capi.stury_doc_page_json(a, doc, 0, 10, capi.STURY_PAGE_INCLUDE_FACTS, &out_p, &out_n, nil).code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect(t, strings.contains(got, `"/0/site":{"link":"https://example.com"}`), got)
	}
}
