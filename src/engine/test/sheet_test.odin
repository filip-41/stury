package engine_tests

import "core:testing"
import "stury:formats/dsv"
import "stury:engine"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/schema"
import "stury:formats/parquet"
import "stury:formats/sheet"
import "stury:testkit"

@(test)
sheet_registry_path_and_magic_detection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for pair in ([?]struct{name: string, id: engine.Format_Id}{
		{"xlsx",         .Xlsx},
		{"xlsm",         .Xlsx},
		{"excel",        .Xlsx},
		{"ods",          .Ods},
		{"opendocument", .Ods},
		{"odf",          .Ods},
	}) {
		e, ok := engine.format_by_name(pair.name)
		testing.expectf(t, ok && e.id == pair.id, "format_by_name(%q) -> (%v, %v)", pair.name, e.id, ok)
	}

	for pair in ([?]struct{path: string, id: engine.Format_Id}{
		{"report.xlsx",    .Xlsx},
		{"report.xlsx.gz", .Xlsx},
		{"macro.xlsm",     .Xlsx},
		{"macro.xlsm.gz",  .Xlsx},
		{"calc.ods",       .Ods},
		{"calc.ods.zst",   .Ods},
	}) {
		e, fr, ok := engine.format_of_path(pair.path)
		testing.expectf(t, ok && e.id == pair.id && fr == .Elements, "format_of_path(%q) -> (%v, %v, %v)", pair.path, e.id, fr, ok)
	}

	src_json := transmute([]u8)string(`[{"id":1,"city":"Prague"},{"id":2,"city":"Oslo"}]`)
	xlsx_b, _, e1 := engine.format(src_json, json.Spec.Json, sheet.Spec.Xlsx)
	testing.expectf(t, e1 == nil, "json->xlsx failed: %v", e1)
	defer delete(xlsx_b)

	ods_b, _, e2 := engine.format(src_json, json.Spec.Json, sheet.Spec.Ods)
	testing.expectf(t, e2 == nil, "json->ods failed: %v", e2)
	defer delete(ods_b)

	// Content detection distinguishes XLSX vs ODS cleanly before binary CBOR sniffing.
	dx, frx, okx := engine.detect_format(xlsx_b)
	testing.expectf(t, okx && dx.id == .Xlsx && frx == .Elements, "detect xlsx got (%v, %v, %v)", dx.id, frx, okx)

	d_ods, fro, oko := engine.detect_format(ods_b)
	testing.expectf(t, oko && d_ods.id == .Ods && fro == .Elements, "detect ods got (%v, %v, %v)", d_ods.id, fro, oko)
}

@(test)
sheet_universal_ops_convert_diff_check_scan_and_edit_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)

	csv_in := transmute([]u8)string("id,city\n1,Prague\n2,Oslo\n")
	xlsx_b, _, e1 := engine.format(csv_in, dsv.Spec.Csv, sheet.Spec.Xlsx, {format = tape.Dsv_Options{infer = true}})
	testing.expectf(t, e1 == nil, "csv->xlsx failed: %v", e1)
	defer delete(xlsx_b)

	ods_b, _, e2 := engine.format(xlsx_b, sheet.Spec.Xlsx, sheet.Spec.Ods)
	testing.expectf(t, e2 == nil, "xlsx->ods failed: %v", e2)
	defer delete(ods_b)

	pq_b, _, e3 := engine.format(ods_b, sheet.Spec.Ods, parquet.Spec.Parquet)
	testing.expectf(t, e3 == nil, "ods->parquet failed: %v", e3)
	defer delete(pq_b)

	// Diff across XLSX and Parquet -> zero differences.
	dres, derr := engine.diff_bytes(xlsx_b, sheet.Spec.Xlsx, pq_b, parquet.Spec.Parquet)
	testing.expectf(t, derr == nil && len(dres.changes) == 0, "diff xlsx vs parquet: err=%v changes=%d", derr, len(dres.changes))
	engine.destroy_diff_result(&dres)

	// Schema check.
	sc_src := transmute([]u8)string(`{"type":"array","items":{"type":"object","required":["id","city"],"properties":{"id":{"type":"integer"},"city":{"type":"string"}}}}`)
	sc, scerr := schema.compile_text(sc_src, {reader = engine.schema_reader(.Json)})
	testing.expect(t, scerr.kind == .None, "schema compile")
	defer schema.destroy(sc)

	cx := engine.check_schema(xlsx_b, sheet.Spec.Xlsx, &sc.plan)
	defer engine.check_result_destroy(&cx)
	testing.expect(t, cx.valid, "xlsx schema check")

	co := engine.check_schema(ods_b, sheet.Spec.Ods, &sc.plan)
	defer engine.check_result_destroy(&co)
	testing.expect(t, co.valid, "ods schema check")

	// Demand scan.
	p_city := [2]tape.Step{tape.All{}, tape.Name("city")}
	dem, dmerr := tape.demand_of([][]tape.Step{p_city[:]})
	testing.expect(t, dmerr == nil, "demand_of")
	defer tape.destroy(&dem)

	sdoc, serr := engine.scan(xlsx_b, &dem, sheet.Spec.Xlsx)
	testing.expectf(t, serr == nil, "engine.scan xlsx failed: %v", serr)
	defer tape.destroy(&sdoc)
	n0, p0, _ := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
	testing.expect(t, p0 == .Found, "answer 0 found")
	tbuf: [32]u8
	s0, _ := tape.node_text(&sdoc, sdoc.nodes[n0], tbuf[:])
	testing.expect_value(t, s0, "Prague")

	// Same-family edit_commit succeeds surgically on both XLSX and ODS.
	doc, berr := engine.build(xlsx_b, sheet.Spec.Xlsx)
	testing.expect(t, berr == nil, "build xlsx")
	defer tape.destroy(&doc)
	ov: edit.Overlay
	testing.expect(t, edit.init(&ov, &doc) == nil, "edit.init")
	defer edit.destroy(&ov)
	cres, ec := engine.edit_commit(&ov, sheet.Spec.Xlsx)
	testing.expectf(t, ec == nil, "edit_commit xlsx failed: %v", ec)
	defer edit.destroy_commit_result(&cres)
	testing.expect_value(t, len(cres.bytes), len(xlsx_b))

	odoc, oberr := engine.build(ods_b, sheet.Spec.Ods)
	testing.expect(t, oberr == nil, "build ods")
	defer tape.destroy(&odoc)
	oov: edit.Overlay
	testing.expect(t, edit.init(&oov, &odoc) == nil, "edit.init ods")
	defer edit.destroy(&oov)
	ocres, oec := engine.edit_commit(&oov, sheet.Spec.Ods)
	testing.expectf(t, oec == nil, "edit_commit ods failed: %v", oec)
	defer edit.destroy_commit_result(&ocres)
	testing.expect_value(t, len(ocres.bytes), len(ods_b))
}

@(test)
non_sheet_formula_same_family_refuses_and_cross_format_drops :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string(`{"a":1}`)
	doc, berr := engine.build(src, json.Spec.Json)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), nil)
	defer edit.destroy(&ov)

	an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a", .Last)
	ah, _ := edit.handle_for_base(&ov, an)
	testing.expect_value(t, edit.set_fact(&ov, ah, .Formula, {"=1+1"}), nil)

	// Same-family non-sheet commit cleanly refuses `.Fact_No_Place`.
	_, cerr := engine.edit_commit(&ov, json.Spec.Json)
	ref, ok := cerr.(edit.Refusal)
	testing.expectf(t, ok && ref.kind == .Fact_No_Place, "expected .Fact_No_Place on json same-family formula commit, got %v", cerr)

	// Cross-format commit succeeds and reports `.Formula` in `dropped`.
	yres, yerr := engine.edit_commit(&ov, engine.spec_of_id(.Yaml))
	testing.expectf(t, yerr == nil, "cross-format json->yaml with formula fact failed: %v", yerr)
	defer edit.destroy_commit_result(&yres)
	testing.expect(t, .Formula in yres.dropped, "cross-format commit must report .Formula in dropped")
}
