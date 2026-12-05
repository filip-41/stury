package engine_tests

import "core:testing"
import "stury:arrow"
import "stury:dsv"
import "stury:engine"
import "stury:json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/schema"
import "stury:parquet"
import "stury:testkit"

@(test)
arrow_parquet_registry_path_and_magic_detection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Name & alias lookup.
	Name_Case :: struct { name: string, id: engine.Format_Id }
	for c in ([]Name_Case{
		{"arrow",        .Arrow},
		{"feather",      .Arrow},
		{"ipc",          .Arrow},
		{"arrow:file",   .Arrow},
		{"arrow:stream", .Arrow_Stream},
		{"arrows",       .Arrow_Stream},
		{"parquet",      .Parquet},
		{"pq",           .Parquet},
		{"parq",         .Parquet},
	}) {
		e, fr, ok := engine.format_and_framing_by_name(c.name)
		testing.expectf(t, ok && e.id == c.id && fr == .Single, "name=%s got ok=%v id=%v fr=%v", c.name, ok, e.id, fr)
		testing.expect(t, e.binary && e.supports_scan && !e.tabular)
	}

	// Extension detection (including trailing .zst and .gz compression suffixes).
	Path_Case :: struct { path: string, id: engine.Format_Id }
	for c in ([]Path_Case{
		{"table.parquet",       .Parquet},
		{"table.pq.zst",        .Parquet},
		{"table.parq.gz",       .Parquet},
		{"data.arrow",          .Arrow},
		{"data.feather.zst",    .Arrow},
		{"batch.ipc",           .Arrow},
		{"stream.arrows.zst",   .Arrow_Stream},
	}) {
		e, fr, ok := engine.format_of_path(c.path)
		testing.expectf(t, ok && e.id == c.id && fr == .Single, "path=%s got ok=%v id=%v", c.path, ok, e.id)
	}

	// Content magic detection (`PAR1`, `ARROW1`, and Arrow IPC stream continuation `FF FF FF FF`).
	src_json := transmute([]u8)string(`[{"id":1,"name":"ada","ok":true},{"id":2,"name":"bob","ok":false}]`)

	pq_bytes, _, pq_err := engine.format(src_json, json.Spec.Json, parquet.Spec.Parquet)
	testing.expect_value(t, pq_err, nil)
	defer delete(pq_bytes)
	epq, fpq, ok_pq := engine.detect_format(pq_bytes)
	testing.expect(t, ok_pq && epq.id == .Parquet && fpq == .Single)

	af_bytes, _, af_err := engine.format(src_json, json.Spec.Json, arrow.Spec.File)
	testing.expect_value(t, af_err, nil)
	defer delete(af_bytes)
	eaf, faf, ok_af := engine.detect_format(af_bytes)
	testing.expect(t, ok_af && eaf.id == .Arrow && faf == .Single)

	as_bytes, _, as_err := engine.format(src_json, json.Spec.Json, arrow.Spec.Stream)
	testing.expect_value(t, as_err, nil)
	defer delete(as_bytes)
	eas, fas, ok_as := engine.detect_format(as_bytes)
	testing.expect(t, ok_as && eas.id == .Arrow_Stream && fas == .Single)
}

@(test)
arrow_parquet_universal_ops_roundtrip_diff_check_and_edit_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_json := transmute([]u8)string(`[{"id":10,"city":"Prague","temp":18.5},{"id":20,"city":"Oslo","temp":7.25}]`)

	// JSON -> Parquet -> Arrow File -> Arrow Stream -> CSV -> JSON roundtrip.
	pq_b, _, e1 := engine.format(src_json, json.Spec.Json, parquet.Spec.Parquet)
	testing.expect_value(t, e1, nil); defer delete(pq_b)

	af_b, _, e2 := engine.format(pq_b, parquet.Spec.Parquet, arrow.Spec.File)
	testing.expect_value(t, e2, nil); defer delete(af_b)

	as_b, _, e3 := engine.format(af_b, arrow.Spec.File, arrow.Spec.Stream)
	testing.expect_value(t, e3, nil); defer delete(as_b)

	j_back, _, e4 := engine.format(as_b, arrow.Spec.Stream, json.Spec.Json)
	testing.expect_value(t, e4, nil); defer delete(j_back)
	testing.expect_value(t, string(j_back), string(src_json))

	// CSV -> Parquet -> CSV roundtrip.
	csv_in := transmute([]u8)string("k,v\na,1\nb,2\n")
	pq_csv, _, ec1 := engine.format(csv_in, dsv.Spec.Csv, parquet.Spec.Parquet)
	testing.expect_value(t, ec1, nil); defer delete(pq_csv)
	csv_out, _, ec2 := engine.format(pq_csv, parquet.Spec.Parquet, dsv.Spec.Csv)
	testing.expect_value(t, ec2, nil); defer delete(csv_out)
	testing.expect_value(t, string(csv_out), string(csv_in))

	// Cross-format `diff_bytes` between Parquet and Arrow reports zero differences.
	dres, derr := engine.diff_bytes(pq_b, parquet.Spec.Parquet, af_b, arrow.Spec.File)
	testing.expect_value(t, derr, nil)
	defer engine.destroy_diff_result(&dres)
	testing.expect_value(t, len(dres.changes), 0)

	// `check_schema` against JSON Schema passes on both Arrow and Parquet.
	sc_src := transmute([]u8)string(`{
		"type": "array",
		"items": {
			"type": "object",
			"required": ["id", "city", "temp"],
			"properties": {
				"id":   {"type": "integer"},
				"city": {"type": "string"},
				"temp": {"type": "number"}
			}
		}
	}`)
	sc, scerr := schema.compile_text(sc_src, {reader = engine.schema_reader(.Json)})
	testing.expect_value(t, scerr.kind, schema.Error_Kind.None)
	defer schema.destroy(sc)

	cpq := engine.check_schema(pq_b, parquet.Spec.Parquet, &sc.plan)
	defer engine.check_result_destroy(&cpq)
	testing.expect(t, cpq.valid)

	caf := engine.check_schema(af_b, arrow.Spec.File, &sc.plan)
	defer engine.check_result_destroy(&caf)
	testing.expect(t, caf.valid)

	// `scan` works via universal engine dispatch on both Parquet and Arrow.
	dem, _ := tape.demand_of({{tape.All{}, tape.Name("city")}})
	defer tape.destroy(&dem)
	sdoc_pq, spq_err := engine.scan(pq_b, &dem, parquet.Spec.Parquet)
	testing.expect_value(t, spq_err, nil); defer tape.destroy(&sdoc_pq)
	a0, p0, ok0 := tape.answer({doc = &sdoc_pq}, 0, 0)
	testing.expect(t, ok0 && p0 == .Found)
	t0, _ := tape.node_text(&sdoc_pq, a0, nil)
	testing.expect_value(t, t0, "Prague")

	sdoc_af, saf_err := engine.scan(af_b, &dem, arrow.Spec.File)
	testing.expect_value(t, saf_err, nil); defer tape.destroy(&sdoc_af)
	a1, p1, ok1 := tape.answer({doc = &sdoc_af}, 0, 1)
	testing.expect(t, ok1 && p1 == .Found)
	t1, _ := tape.node_text(&sdoc_af, a1, nil)
	testing.expect_value(t, t1, "Oslo")

	// Lossless `edit_commit` refuses rewrite-only Arrow/Parquet with `.Unsupported`.
	pdoc, pberr := engine.build(pq_b, parquet.Spec.Parquet)
	testing.expect_value(t, pberr, nil); defer tape.destroy(&pdoc)
	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &pdoc), nil)
	defer edit.destroy(&ov)
	_, ec_pq := engine.edit_commit(&ov, parquet.Spec.Parquet)
	ref_pq, is_ref_pq := ec_pq.(engine.Edit_Refusal)
	testing.expect(t, is_ref_pq && ref_pq.kind == .Unsupported)

	adoc, aberr := engine.build(af_b, arrow.Spec.File)
	testing.expect_value(t, aberr, nil); defer tape.destroy(&adoc)
	ov2: edit.Overlay
	testing.expect_value(t, edit.init(&ov2, &adoc), nil)
	defer edit.destroy(&ov2)
	_, ec_af := engine.edit_commit(&ov2, arrow.Spec.File)
	ref_af, is_ref_af := ec_af.(engine.Edit_Refusal)
	testing.expect(t, is_ref_af && ref_af.kind == .Unsupported)
}
