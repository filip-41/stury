package stury_tests

import "core:bytes"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/json"
import "stury:formats/sheet"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:stury"
import "stury:testkit"

@(test)
stury_transparent_gzip_and_zstd_decompression :: proc(t: ^testing.T) {
	testkit.deadline(t)

	plain := `{"name":"alice","score":42}`
	plain_b := `{"name":"alice","score":99}`
	gz, _ := engine.compress_bytes(.Gzip, transmute([]u8)plain)
	defer delete(gz)
	gz_b, _ := engine.compress_bytes(.Gzip, transmute([]u8)plain_b)
	defer delete(gz_b)
	zs, _ := engine.compress_bytes(.Zstd, transmute([]u8)plain)
	defer delete(zs)
	zs_b, _ := engine.compress_bytes(.Zstd, transmute([]u8)plain_b)
	defer delete(zs_b)

	sc, serr := stury.schema_compile(transmute([]u8)string(`{"type":"object","required":["name","score"],"properties":{"name":{"type":"string"},"score":{"type":"integer"}}}`))
	testing.expect(t, serr.kind == .None)
	defer stury.destroy(sc)

	jqp, jqerrs := stury.jq_compile(`.name`)
	testing.expect(t, jqp != nil && len(jqerrs) == 0)
	defer stury.destroy(jqp)

	jpp, jperr := stury.jsonpath_compile(`$.score`)
	testing.expect(t, jpp != nil && jperr.kind == .None)
	defer stury.destroy(jpp)

	sqlp, sqlerr := stury.sql_compile(`SELECT name, score FROM _`)
	testing.expect(t, sqlp != nil && sqlerr.kind == .None)
	defer stury.sql_destroy(sqlp)

	Row :: struct {
		name:  string,
		score: int,
	}

	for p in ([2]struct { label: string, data, data_b: []u8 }{
		{"gzip", gz, gz_b},
		{"zstd", zs, zs_b},
	}) {
		testing.expectf(t, stury.validate(p.data, json.Spec.Json) == nil, "%s validate", p.label)

		doc, berr := stury.build(p.data, json.Spec.Json)
		testing.expectf(t, berr == nil && .Owns_Src in doc.flags, "%s build: %v", p.label, berr)
		stury.destroy(&doc)

		path := [1]tape.Step{tape.Name("name")}
		paths := [1][]tape.Step{path[:]}
		dem, derr := tape.demand_of(paths[:], {.Whole})
		testing.expect(t, derr == nil)
		defer stury.destroy(&dem)
		sdoc, ser := stury.scan(p.data, &dem, json.Spec.Json)
		testing.expectf(t, ser == nil, "%s scan: %v", p.label, ser)
		stury.destroy(&sdoc)

		row: Row
		uerr := stury.unmarshal(p.data, &row, json.Spec.Json)
		testing.expectf(t, uerr == nil && row.name == "alice" && row.score == 42, "%s unmarshal: %v %v", p.label, uerr, row)
		delete(row.name)

		yml, _, ferr := stury.format(p.data, json.Spec.Json, yaml.Spec.Yaml_1_2)
		testing.expectf(t, ferr == nil && strings.contains(string(yml), "alice"), "%s format: %v", p.label, ferr)
		defer delete(yml)

		wb: bytes.Buffer
		bytes.buffer_init_allocator(&wb, 0, 64)
		defer bytes.buffer_destroy(&wb)
		_, fwerr := stury.format(bytes.buffer_to_stream(&wb), p.data, json.Spec.Json, yaml.Spec.Yaml_1_2)
		testing.expectf(t, fwerr == nil && bytes.buffer_to_string(&wb) == string(yml), "%s format writer: %v", p.label, fwerr)

		dres, differr := stury.diff(p.data, json.Spec.Json, p.data_b, json.Spec.Json)
		testing.expectf(t, differr == nil && len(dres.changes) == 1, "%s diff: %v len=%d", p.label, differr, len(dres.changes))
		stury.destroy(&dres)

		cres := stury.check_schema(p.data, json.Spec.Json, sc)
		testing.expectf(t, cres.valid, "%s check_schema: %v", p.label, cres.err)
		stury.destroy(&cres)

		o1: Test_Collect; defer test_collect_destroy(&o1)
		jqres := stury.jq_run(jqp, p.data, json.Spec.Json, test_emit, &o1)
		testing.expectf(t, jqres.err == .None && len(o1.items) == 1 && o1.items[0] == `"alice"`, "%s jq_run: %v", p.label, jqres.err)
		stury.destroy(&jqres)

		o2: Test_Collect; defer test_collect_destroy(&o2)
		jpres := stury.jsonpath_eval(jpp, p.data, json.Spec.Json, test_jp_emit, &o2)
		testing.expectf(t, jpres.err == .None && len(o2.items) == 1 && o2.items[0] == "42", "%s jsonpath_eval: %v", p.label, jpres.err)

		o3: Test_Collect; defer test_collect_destroy(&o3)
		sqlres := stury.sql_eval(sqlp, p.data, json.Spec.Json, test_emit, &o3)
		testing.expectf(t, sqlres.err == .None && len(o3.items) == 1 && strings.contains(o3.items[0], `"alice"`), "%s sql_eval: %v", p.label, sqlres.err)
		stury.sql_eval_result_destroy(&sqlres)

		big_verr := stury.validate(p.data, json.Spec.Json, {budget = {memory = 8}})
		_, is_exc := big_verr.(tape.Exceeded)
		testing.expectf(t, is_exc, "%s budget.memory expected Exceeded, got %v", p.label, big_verr)

		jq_lim := stury.jq_run(jqp, p.data, json.Spec.Json, nil, nil, {budget = {memory = 8}})
		testing.expectf(t, jq_lim.err == .Exceeded, "%s jq_run budget expected Exceeded, got %v", p.label, jq_lim.err)
		stury.destroy(&jq_lim)
	}
}

@(test)
stury_decompress_negative_and_unmarshal_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `stury.validate` error mapping on empty, corrupt/truncated gzip/zstd/bzip2/xz, and unsupported lzip.
	empty_gz, _ := engine.compress_bytes(.Gzip, nil); defer delete(empty_gz)
	empty_zs, _ := engine.compress_bytes(.Zstd, nil); defer delete(empty_zs)
	testing.expect(t, stury.validate(empty_gz, json.Spec.Json) != nil)
	testing.expect(t, stury.validate(empty_zs, json.Spec.Json) != nil)

	gz, _ := engine.compress_bytes(.Gzip, transmute([]u8)string(`{"a":1}`)); defer delete(gz)
	zs, _ := engine.compress_bytes(.Zstd, transmute([]u8)string(`{"a":1}`)); defer delete(zs)
	for bad in ([?][]u8{
		gz[:len(gz) - 3],
		zs[:len(zs) - 2],
		{0x1f, 0x8b, 0x08, 0x00, 0xff, 0xff},
		{0x28, 0xb5, 0x2f, 0xfd, 0xff, 0xff, 0xff},
		{'B', 'Z', 'h', '9', 0x31, 0x41, 0x59, 0x26, 0x53, 0x59},
		{0xfd, '7', 'z', 'X', 'Z', 0x00, 0x00, 0x01},
	}) {
		verr := stury.validate(bad, json.Spec.Json)
		_, is_fault := verr.(tape.Fault)
		testing.expectf(t, is_fault, "expected Fault on corrupt stream, got %v", verr)
	}

	lzip := [?]u8{'L', 'Z', 'I', 'P', 0x01, 0x0c}
	verr_u := stury.validate(lzip[:], json.Spec.Json)
	bo_u, is_bo_u := verr_u.(tape.Bad_Option)
	testing.expectf(t, is_bo_u && bo_u.option == "compression", "expected Bad_Option{compression}, got %v", verr_u)

	// 2. `stury.unmarshal` refuses `borrow_strings = true` on compressed input instead of returning dangling slices.
	Rec :: struct { name: string }
	rec_gz, _ := engine.compress_bytes(.Gzip, transmute([]u8)string(`{"name":"alice"}`))
	defer delete(rec_gz)
	var_rec: Rec
	berr := stury.unmarshal(rec_gz, &var_rec, json.Spec.Json, {borrow_strings = true})
	bo, is_bo := berr.(tape.Bad_Option)
	testing.expectf(t, is_bo && bo.option == "borrow_strings", "expected Bad_Option{borrow_strings}, got %v", berr)

	// 3. `stury.unmarshal` map-key refusal on compressed input scrubs slices pointing into the freed buffer.
	bad_map_gz, _ := engine.compress_bytes(.Gzip, transmute([]u8)string(`{"badkey":"not_an_int"}`))
	defer delete(bad_map_gz)
	dst_map: map[string]int
	defer {
		for k in dst_map { delete(k) }
		delete(dst_map)
	}
	path := make([dynamic]tape.Step)
	defer delete(path)
	merr := stury.unmarshal(bad_map_gz, &dst_map, json.Spec.Json, {path = &path})
	testing.expect(t, merr != nil)
	for step in path {
		if nm, ok := step.(tape.Name); ok {
			testing.expect_value(t, string(nm), "")
		}
	}

	// 4. `budget.expansion` enforces transparent decompression size limits even when `budget.memory == 0`.
	big_json := strings.concatenate({`{"pad":"`, strings.repeat("a", 4096, context.temp_allocator), `"}`}, context.temp_allocator)
	big_gz, _ := engine.compress_bytes(.Gzip, transmute([]u8)big_json)
	defer delete(big_gz)
	exp_err := stury.validate(big_gz, json.Spec.Json, {budget = {expansion = 512}})
	exp_ex, is_exp_ex := exp_err.(tape.Exceeded)
	testing.expectf(t, is_exp_ex && exp_ex.kind == .Memory, "expected Exceeded on budget.expansion, got %v", exp_err)
}

@(test)
stury_xlsx_gz_surgical_edit_no_leak :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src_json := `[{"name":"alice","score":42},{"name":"bob","score":10}]`
	jdoc, jerr := stury.build(transmute([]u8)src_json, json.Spec.Json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	xlsx_bytes, _, werr := sheet.write(&jdoc, .Xlsx)
	testing.expect_value(t, werr, nil)
	defer delete(xlsx_bytes)

	gz, _ := engine.compress_bytes(.Gzip, xlsx_bytes)
	defer delete(gz)

	xdoc, xerr := stury.build(gz, sheet.Spec.Xlsx)
	testing.expect_value(t, xerr, nil)
	defer tape.destroy(&xdoc)
	testing.expect(t, xdoc.ext != nil && xdoc.ext.sheet.archive_mode == .Heap, "xlsx.gz must retain heap archive")

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &xdoc), nil)
	defer edit.destroy(&ov)
	_, se := edit.set_path(&ov, {tape.Index(0), tape.Name("score")}, {kind = .Int, i = 99})
	testing.expect_value(t, se, nil)

	cres, cerr := stury.commit(&ov, sheet.Spec.Xlsx)
	testing.expect_value(t, cerr, nil)
	defer edit.destroy_commit_result(&cres)

	xdoc2, xerr2 := stury.build(cres.bytes, sheet.Spec.Xlsx)
	testing.expect_value(t, xerr2, nil)
	defer tape.destroy(&xdoc2)
	r := tape.Reader{doc = &xdoc2}
	row0, _ := tape.element(r, tape.ROOT, 0)
	sc_n, _ := tape.member(r, row0, "score")
	nv, nok := tape.node_number(&xdoc2, sc_n)
	testing.expect(t, nok && i64(nv.bits) == 99)
}
