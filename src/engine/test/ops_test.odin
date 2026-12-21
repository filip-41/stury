package engine_tests

import "core:bytes"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:engine"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import "stury:lib/query"
import "stury:lib/schema/check"
import "stury:lib/schema/schema"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:formats/sheet"
import "stury:testkit"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

@(test)
ops_validate_build_scan_records_all_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	json_src := transmute([]u8)string(`{"user":{"name":"ada","id":7},"extra":[1,2,3]}`)
	toml_src := transmute([]u8)string("[user]\nname = \"ada\"\nid = 7\n")
	xml_src := transmute([]u8)string(`<root><user><name>ada</name></user></root>`)
	csv_src := transmute([]u8)string("name,id\nada,7\n")
	cbor_src := []u8{0xA1, 0x64, 'u', 's', 'e', 'r', 0xA2, 0x64, 'n', 'a', 'm', 'e', 0x63, 'a', 'd', 'a', 0x62, 'i', 'd', 0x07}
	yaml_src := transmute([]u8)string("user:\n  name: ada\n  id: 7\n")
	html_src := transmute([]u8)string(`<!DOCTYPE html><html><body><p id="p1">ada</p></body></html>`)
	mp_src := []u8{0x81, 0xA4, 'u', 's', 'e', 'r', 0x82, 0xA4, 'n', 'a', 'm', 'e', 0xA3, 'a', 'd', 'a', 0xA2, 'i', 'd', 0x07}

	Format_Case :: struct {
		name: string,
		spec: engine.Spec,
		src:  []u8,
		path: []tape.Step,
	}
	user_name := [?]tape.Step{tape.Name("user"), tape.Name("name")}
	xml_path := [?]tape.Step{tape.Name("root"), tape.Name("user"), tape.Name("name")}
	csv_path := [?]tape.Step{tape.Index(0), tape.Name("name")}
	html_path := [?]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("p")}

	cases := [?]Format_Case {
		{"json", json.Spec.Json, json_src, user_name[:]},
		{"toml", toml.Spec.Toml_1_0, toml_src, user_name[:]},
		{"xml", xml.Spec.Xml, xml_src, xml_path[:]},
		{"csv", dsv.Spec.Csv, csv_src, csv_path[:]},
		{"cbor", cbor.Spec.Cbor, cbor_src, user_name[:]},
		{"yaml", yaml.Spec.Yaml_1_2, yaml_src, user_name[:]},
		{"html", html.Spec.Html, html_src, html_path[:]},
		{"msgpack", msgpack.Spec.Msgpack, mp_src, user_name[:]},
	}

	for c in cases {
		testing.expectf(t, engine.validate(c.src, c.spec) == nil, "%s validate failed", c.name)
		doc, berr := engine.build(c.src, c.spec)
		testing.expectf(t, berr == nil && len(doc.nodes) > 0, "%s build failed: %v", c.name, berr)
		defer tape.destroy(&doc)

		own_bytes, _, werr := engine.write(&doc, c.spec)
		testing.expectf(t, werr == nil && len(own_bytes) > 0, "%s write failed: %v", c.name, werr)
		delete(own_bytes)

		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 64)
		_, wterr := engine.write_to(bytes.buffer_to_stream(&buf), &doc, json.Spec.Json)
		testing.expectf(t, wterr == nil && bytes.buffer_length(&buf) > 0, "%s write_to json failed: %v", c.name, wterr)
		bytes.buffer_destroy(&buf)

		cpaths := [?][]tape.Step{c.path}
		cdem, cderr := tape.demand_of(cpaths[:])
		testing.expect_value(t, cderr, nil)
		defer tape.destroy_demand(&cdem)
		csdoc, cserr := engine.scan(c.src, &cdem, c.spec)
		testing.expectf(t, cserr == nil, "%s scan failed: %v", c.name, cserr)
		tape.destroy(&csdoc)
	}

	// Verify exact scan kind and answer contents.
	path := user_name
	paths := [?][]tape.Step{path[:]}
	tdem, tderr := tape.demand_of(paths[:])
	testing.expect_value(t, tderr, nil)
	defer tape.destroy_demand(&tdem)

	cdoc, cserr := engine.scan(cbor_src, &tdem, cbor.Spec.Cbor)
	testing.expect_value(t, cserr, tape.Error(nil))
	defer tape.destroy(&cdoc)
	cnode, cpres, chas := tape.answer(tape.Reader{doc = &cdoc}, 0, 0)
	testing.expect(t, chas && cpres == .Found && cdoc.nodes[cnode].kind == .String)

	sdoc, serr := engine.scan(json_src, &tdem, json.Spec.Json)
	testing.expect_value(t, serr, tape.Error(nil))
	defer tape.destroy(&sdoc)
	r := tape.Reader{doc = &sdoc}
	node, pres, has := tape.answer(r, 0, 0)
	testing.expect(t, has && pres == .Found)
	testing.expect_value(t, string(tape.span_bytes(&sdoc, sdoc.nodes[node].lo, sdoc.nodes[node].n)), "ada")

	// CSV records_open via engine.
	recs, rerr := engine.records_open(csv_src, dsv.Spec.Csv, .Lines)
	testing.expect_value(t, rerr, tape.Error(nil))
	testing.expect(t, recs != nil)
	defer tape.destroy_records(recs)
	rec_arr: [4]tape.Record
	doc_arr: [4]tape.Document
	n := tape.records_scan(recs, &tdem, rec_arr[:], doc_arr[:])
	testing.expect_value(t, n, 1)
	testing.expect_value(t, rec_arr[0].err, tape.Error(nil))

	// Nil spec error reporting across universal ops including `records_open`.
	testing.expect(t, engine.validate(json_src, nil) != nil)
	_, nil_doc_err := engine.build(json_src, nil)
	testing.expect(t, nil_doc_err != nil)
	nil_recs, nil_rec_err := engine.records_open(csv_src, nil)
	testing.expect(t, nil_recs == nil)
	bad_spec_opt, is_bo := nil_rec_err.(tape.Bad_Option)
	testing.expect(t, is_bo && bad_spec_opt.option == "spec")
}

@(test)
ops_write_and_format_dropped_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// TOML with comment -> JSON drops .Comment, whereas -> JSONC retains .Comment!
	toml_src := transmute([]u8)string("# keep comment\na = 1\n")
	j_text, j_drop, j_err := engine.format(toml_src, toml.Spec.Toml_1_0, json.Spec.Json)
	testing.expect_value(t, j_err, nil)
	defer delete(j_text)
	testing.expect(t, .Comment in j_drop)
	testing.expect_value(t, string(j_text), `{"a":1}`)

	jc_text, jc_drop, jc_err := engine.format(toml_src, toml.Spec.Toml_1_0, json.Spec.Jsonc, opts = {indent = 2})
	testing.expect_value(t, jc_err, nil)
	defer delete(jc_text)
	testing.expect(t, .Comment not_in jc_drop)
	testing.expect(t, strings.contains(string(jc_text), "keep comment"))

	// XML attribute -> TOML reports dropped `.Attribute`.
	xml_src := transmute([]u8)string(`<cfg env="prod"><port>8080</port></cfg>`)
	tx, tdrop, terr := engine.format(xml_src, xml.Spec.Xml, toml.Spec.Toml_1_0)
	testing.expect_value(t, terr, nil)
	defer delete(tx)
	testing.expect(t, .Attribute in tdrop)
	testing.expect_value(t, engine.validate(tx, toml.Spec.Toml_1_0), tape.Error(nil))

	// Tagged CBOR (RFC 8949 Tag 0 date-time) -> JSON reports dropped `.Tag_Number`.
	cbor_tagged := []u8{0xC0, 0x74, '2', '0', '2', '6', '-', '0', '1', '-', '0', '1', 'T', '0', '0', ':', '0', '0', ':', '0', '0', 'Z'}
	cj, cj_drop, cj_err := engine.format(cbor_tagged, cbor.Spec.Cbor, json.Spec.Json)
	testing.expect_value(t, cj_err, nil)
	defer delete(cj)
	testing.expect(t, .Tag_Number in cj_drop)
	testing.expect_value(t, string(cj), `"2026-01-01T00:00:00Z"`)

	// Streaming `format_to` into io.Writer matches `format`.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	stream_drop, stream_err := engine.format_to(strings.to_writer(&sb), toml_src, toml.Spec.Toml_1_0, json.Spec.Json)
	testing.expect_value(t, stream_err, nil)
	testing.expect_value(t, stream_drop, j_drop)
	testing.expect_value(t, strings.to_string(sb), string(j_text))

	// Write document directly to CSV & CBOR.
	rows_json := transmute([]u8)string(`[{"id":1,"name":"ada"},{"id":2,"name":"lin"}]`)
	row_doc, rberr := engine.build(rows_json, json.Spec.Json)
	testing.expect_value(t, rberr, tape.Error(nil))
	defer tape.destroy(&row_doc)

	csv_bytes, _, csv_werr := engine.write(&row_doc, dsv.Spec.Csv)
	testing.expect_value(t, csv_werr, write.Error(nil))
	defer delete(csv_bytes)
	testing.expect_value(t, string(csv_bytes), "id,name\n1,ada\n2,lin\n")

	cbor_bytes, _, cbor_werr := engine.write(&row_doc, cbor.Spec.Cbor)
	testing.expect_value(t, cbor_werr, write.Error(nil))
	defer delete(cbor_bytes)
	testing.expect_value(t, engine.validate(cbor_bytes, cbor.Spec.Cbor), tape.Error(nil))

	// Table and Markdown writers.
	tb := strings.builder_make(); defer strings.builder_destroy(&tb)
	tbl_err := engine.render_to(strings.to_writer(&tb), &row_doc, .Table)
	testing.expect_value(t, tbl_err, write.Error(nil))
	testing.expect(t, strings.contains(strings.to_string(tb), "name") && strings.contains(strings.to_string(tb), "ada"))

	mb := strings.builder_make(); defer strings.builder_destroy(&mb)
	mderr := engine.render_to(strings.to_writer(&mb), &row_doc, .Markdown)
	testing.expect_value(t, mderr, write.Error(nil))
	testing.expect(t, strings.contains(strings.to_string(mb), "| name") && strings.contains(strings.to_string(mb), "---:"))

	// Cross-format conversions: YAML_MERGE -> JSON, JSON <-> YAML, JSON <-> MessagePack <-> CBOR, HTML <-> JSON.
	yaml_merge_src := transmute([]u8)string("base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\n")
	ym_json, _, ym_err := engine.format(yaml_merge_src, yaml.Spec.Yaml_Merge, json.Spec.Json)
	testing.expect_value(t, ym_err, engine.Format_Error(nil))
	defer delete(ym_json)
	testing.expect(t, strings.contains(string(ym_json), `"x":1`) && strings.contains(string(ym_json), `"y":9`))

	j_src := transmute([]u8)string(`{"a":1,"b":"hi"}`)
	j_yaml, _, jy_err := engine.format(j_src, json.Spec.Json, yaml.Spec.Yaml_1_2, opts = {indent = 2})
	testing.expect_value(t, jy_err, engine.Format_Error(nil))
	defer delete(j_yaml)
	y_back, _, yb_err := engine.format(j_yaml, yaml.Spec.Yaml_1_2, json.Spec.Json)
	testing.expect_value(t, yb_err, engine.Format_Error(nil))
	defer delete(y_back)
	testing.expect_value(t, string(y_back), string(j_src))

	j_mp, _, jmp_err := engine.format(j_src, json.Spec.Json, msgpack.Spec.Compact)
	testing.expect_value(t, jmp_err, engine.Format_Error(nil))
	defer delete(j_mp)
	mp_cbor, _, mc_err := engine.format(j_mp, msgpack.Spec.Compact, cbor.Spec.Deterministic)
	testing.expect_value(t, mc_err, engine.Format_Error(nil))
	defer delete(mp_cbor)
	cbor_mp, _, cm_err := engine.format(mp_cbor, cbor.Spec.Deterministic, msgpack.Spec.Msgpack)
	testing.expect_value(t, cm_err, engine.Format_Error(nil))
	defer delete(cbor_mp)
	mp_json, _, mj_err := engine.format(cbor_mp, msgpack.Spec.Msgpack, json.Spec.Json)
	testing.expect_value(t, mj_err, engine.Format_Error(nil))
	defer delete(mp_json)
	testing.expect_value(t, string(mp_json), string(j_src))

	html_src := transmute([]u8)string(`<!DOCTYPE html><html><body><p>hello</p></body></html>`)
	h_json, _, hj_err := engine.format(html_src, html.Spec.Html, json.Spec.Json)
	testing.expect_value(t, hj_err, engine.Format_Error(nil))
	defer delete(h_json)
	testing.expect(t, strings.contains(string(h_json), `"hello"`))
	j_html, _, jh_err := engine.format(h_json, json.Spec.Json, html.Spec.Html)
	testing.expect_value(t, jh_err, engine.Format_Error(nil))
	defer delete(j_html)
	testing.expect(t, strings.contains(string(j_html), "<p>hello</p>"))
}

@(test)
ops_check_schema_and_document :: proc(t: ^testing.T) {
	testkit.deadline(t)

	obj_schema := `{
		"type": "object",
		"properties": {
			"name": {"type": "string", "minLength": 1},
			"count": {"type": "integer", "minimum": 1}
		},
		"required": ["name", "count"]
	}`
	sc, sc_err := schema.compile_text(transmute([]u8)obj_schema, {reader = engine.schema_reader(.Json)})
	testing.expect_value(t, sc_err.kind, schema.Error_Kind.None)
	defer schema.destroy(sc)

	valid_json := transmute([]u8)string(`{"name":"ada","count":3}`)
	bad_json := transmute([]u8)string(`{"name":"","count":0}`)
	valid_toml := transmute([]u8)string("name = \"ada\"\ncount = 3\n")
	valid_cbor := []u8{0xA2, 0x64, 'n', 'a', 'm', 'e', 0x63, 'a', 'd', 'a', 0x65, 'c', 'o', 'u', 'n', 't', 0x03}
	valid_yaml := transmute([]u8)string("name: ada\ncount: 3\n")
	valid_mp, _, mp_ferr := engine.format(valid_json, json.Spec.Json, msgpack.Spec.Compact)
	testing.expect_value(t, mp_ferr, engine.Format_Error(nil))
	defer delete(valid_mp)

	Check_Case :: struct { data: []u8, spec: engine.Spec, format_opts: tape.Format_Options, want: bool }
	for tc in ([?]Check_Case{
		{valid_json, json.Spec.Json, nil, true},
		{valid_toml, toml.Spec.Toml_1_0, nil, true},
		{valid_cbor, cbor.Spec.Cbor, nil, true},
		{valid_yaml, yaml.Spec.Yaml_1_2, nil, true},
		{valid_yaml, yaml.Spec.Yaml_1_2, tape.Yaml_Options{dialect = .Failsafe}, false},
		{valid_mp, msgpack.Spec.Msgpack, nil, true},
	}) {
		r := engine.check_schema(tc.data, tc.spec, &sc.plan, {format = tc.format_opts})
		defer check.result_destroy(&r)
		testing.expect_value(t, r.valid, tc.want)
	}

	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	rbad := engine.check_schema(bad_json, json.Spec.Json, &sc.plan, {}, &sink)
	defer check.result_destroy(&rbad)
	testing.expect(t, !rbad.valid && len(sink.entries) > 0)

	// Per-format schema checks (CSV infer, XML, HTML) + `check_document`.
	Per_Schema_Case :: struct { schema_src, data: string, spec: engine.Spec, format_opts: tape.Format_Options, want: bool }
	for tc in ([?]Per_Schema_Case{
		{`{"type":"array","items":{"type":"object","properties":{"id":{"type":"integer"}},"required":["id"]}}`, "id\n10\n20\n", dsv.Spec.Csv, tape.Dsv_Options{infer = true}, true},
		{`{"type":"array","items":{"type":"object","properties":{"id":{"type":"integer"}},"required":["id"]}}`, "id\nnope\n", dsv.Spec.Csv, tape.Dsv_Options{infer = true}, false},
		{`{"type":"object","required":["root"]}`, `<root><item>x</item></root>`, xml.Spec.Xml, nil, true},
		{`{"type":"object","required":["html"]}`, `<!DOCTYPE html><html><body><p>hello</p></body></html>`, html.Spec.Html, nil, true},
	}) {
		psc, psc_err := schema.compile_text(transmute([]u8)tc.schema_src, {reader = engine.schema_reader(.Json)})
		testing.expect_value(t, psc_err.kind, schema.Error_Kind.None)
		defer schema.destroy(psc)
		r := engine.check_schema(transmute([]u8)tc.data, tc.spec, &psc.plan, {format = tc.format_opts})
		defer check.result_destroy(&r)
		testing.expect_value(t, r.valid, tc.want)
	}

	doc, berr := engine.build(valid_json, json.Spec.Json)
	testing.expect_value(t, berr, tape.Error(nil))
	defer tape.destroy(&doc)
	rdoc := engine.check_document(&doc, &sc.plan)
	defer check.result_destroy(&rdoc)
	testing.expect(t, rdoc.valid)
}

@(test)
ops_diff_cross_format_and_documents :: proc(t: ^testing.T) {
	testkit.deadline(t)

	json_a := transmute([]u8)string(`{"service":"api","ports":[80,443],"tags":["v1"]}`)
	toml_b := transmute([]u8)string("service = \"api\"\nports = [80, 8443]\ntags = [\"v1\", \"v2\"]\n")

	dres, derr := engine.diff_bytes(json_a, json.Spec.Json, toml_b, toml.Spec.Toml_1_0)
	testing.expect_value(t, derr, nil)
	defer diff.destroy_result(&dres)
	testing.expect_value(t, len(dres.changes), 2)

	// Fact diff across JSONC comments (`diff.Options{facts = true}`).
	jc1 := transmute([]u8)string("// old note\n{\"a\": 1}")
	jc2 := transmute([]u8)string("// new note\n{\"a\": 1}")
	doc1, e1 := engine.build(jc1, json.Spec.Jsonc)
	doc2, e2 := engine.build(jc2, json.Spec.Jsonc)
	testing.expect_value(t, e1, tape.Error(nil))
	testing.expect_value(t, e2, tape.Error(nil))
	defer tape.destroy(&doc1)
	defer tape.destroy(&doc2)

	fdres, fderr := engine.diff_documents(&doc1, &doc2, {facts = true})
	testing.expect_value(t, fderr, nil)
	defer diff.destroy_result(&fdres)
	testing.expect(t, len(fdres.changes) >= 1)
	testing.expect_value(t, fdres.changes[0].op, diff.Op.Fact)

	// Cross-format diff: YAML vs MessagePack yields zero changes for identical content.
	y_src := transmute([]u8)string("a: 1\nb: hi\n")
	mp_src, _, mp_err := engine.format(transmute([]u8)string(`{"a":1,"b":"hi"}`), json.Spec.Json, msgpack.Spec.Compact)
	testing.expect_value(t, mp_err, engine.Format_Error(nil))
	defer delete(mp_src)
	ym_dres, ym_derr := engine.diff_bytes(y_src, yaml.Spec.Yaml_1_2, mp_src, msgpack.Spec.Msgpack)
	testing.expect_value(t, ym_derr, engine.Diff_Error(nil))
	defer diff.destroy_result(&ym_dres)
	testing.expect_value(t, len(ym_dres.changes), 0)
}

@(test)
ops_edit_commit_jsonc_and_xml_doc :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. JSONC byte-preserving `edit_commit` + clean `edit_commit_document` no-op clone path.
	src := transmute([]u8)string("{\n  // keep header\n  \"a\": 1,\n  \"b\": 2\n}\n")
	doc, err := engine.build(src, json.Spec.Jsonc)
	testing.expect_value(t, err, tape.Error(nil))
	defer tape.destroy(&doc)

	noop_ov: edit.Overlay
	testing.expect(t, edit.init(&noop_ov, &doc) == nil)
	defer edit.destroy(&noop_ov)
	noop_doc, noop_res, noop_err := json.commit_document(&noop_ov, json.Spec.Jsonc)
	testing.expect(t, noop_err == nil)
	defer tape.destroy(&noop_doc)
	defer edit.destroy_commit_result(&noop_res)
	testing.expect_value(t, string(noop_res.bytes), string(src))
	testing.expect_value(t, len(noop_doc.nodes), len(doc.nodes))

	ov: edit.Overlay
	testing.expect(t, edit.init(&ov, &doc) == nil)
	defer edit.destroy(&ov)
	root, rh_err := edit.ensure_root(&ov)
	testing.expect(t, rh_err == nil)
	_, sm_err := edit.set_member(&ov, root, "b", edit.val_int(99))
	testing.expect(t, sm_err == nil)

	cres, cerr := engine.edit_commit(&ov, json.Spec.Jsonc)
	testing.expect(t, cerr == nil)
	defer edit.destroy_commit_result(&cres)
	testing.expect_value(t, string(cres.bytes), "{\n  // keep header\n  \"a\": 1,\n  \"b\": 99\n}\n")

	// 2. XML `edit_commit_document` + `reconcile_edit_document` incremental tape splicing!
	// (Note: xml.walk_fragment returns `(ft, nil)` cleanly; other formats returning `shift_fragment_tape` directly are noted upstream.)
	x_doc, xberr := engine.build(transmute([]u8)string(`<r><a>1</a><b>2</b></r>`), xml.Spec.Xml)
	testing.expect_value(t, xberr, tape.Error(nil))
	defer tape.destroy(&x_doc)

	x_ov: edit.Overlay
	testing.expect(t, edit.init(&x_ov, &x_doc) == nil)
	defer edit.destroy(&x_ov)
	x_rn, x_pres := tape.member(tape.Reader{doc = &x_doc}, tape.ROOT, "r")
	testing.expect_value(t, x_pres, tape.Presence.Found)
	x_rh, _ := edit.handle_for_base(&x_ov, x_rn)
	_, _ = edit.set_member(&x_ov, x_rh, "b", edit.val_string("9"))

	x_spliced, x_cres, x_cerr := xml.commit_document(&x_ov, xml.Spec.Xml)
	testing.expect(t, x_cerr == nil)
	defer tape.destroy(&x_spliced)
	defer edit.destroy_commit_result(&x_cres)
	testing.expect_value(t, string(x_cres.bytes), `<r><a>1</a><b>9</b></r>`)

	xr := tape.Reader{doc = &x_spliced}
	sr, srp := tape.member(xr, tape.ROOT, "r")
	testing.expect_value(t, srp, tape.Presence.Found)
	bn, bpres := tape.member(xr, sr, "b")
	testing.expect_value(t, bpres, tape.Presence.Found)
	testing.expect_value(t, string(tape.span_bytes(&x_spliced, x_spliced.nodes[bn].lo, x_spliced.nodes[bn].n)), "9")
}

@(test)
ops_edit_commit_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 2. Group 2 reflow refusal + `reflow = true` through `engine.edit_commit`.
	dup_src := transmute([]u8)string(`{"a":1,"a":2}`)
	dup_doc, derr := engine.build(dup_src, json.Spec.Json)
	testing.expect_value(t, derr, tape.Error(nil))
	defer tape.destroy(&dup_doc)

	dup_ov: edit.Overlay
	testing.expect(t, edit.init(&dup_ov, &dup_doc) == nil)
	defer edit.destroy(&dup_ov)
	droot, _ := edit.ensure_root(&dup_ov)
	_, _ = edit.set_member(&dup_ov, droot, "a", edit.val_int(5))
	_, no_reflow_err := engine.edit_commit(&dup_ov, json.Spec.Json, {reflow = false})
	ref, is_ref := no_reflow_err.(edit.Refusal)
	testing.expect(t, is_ref && ref.kind == .Layout_Reflow_Needed)

	with_reflow, reflow_err := engine.edit_commit(&dup_ov, json.Spec.Json, {reflow = true})
	testing.expect(t, reflow_err == nil)
	defer edit.destroy_commit_result(&with_reflow)
	testing.expect_value(t, string(with_reflow.bytes), `{"a":5}`)
}

@(private = "file")
Cap_Out :: struct {
	val: query.Value,
	has: bool,
}

@(private = "file")
cap_first_out :: proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
	c := (^Cap_Out)(data)
	if !c.has {
		c.val = v
		c.has = true
	} else {
		query.release(h, v)
	}
	return false
}

@(private = "file")
eval_first_overlay :: proc(t: ^testing.T, h: ^query.Heap, doc: tape.Document, expr: string, loc := #caller_location) -> (query.Value, ^edit.Overlay) {
	prog, perrs := jq.compile(expr)
	testing.expect_value(t, len(perrs), 0, loc = loc)
	defer jq.destroy_program(prog)
	inp, ov, ist := query.overlay_from_doc(h, doc, doc_owned = false)
	testing.expect_value(t, ist, query.Status.Ok, loc = loc)
	cap_out: Cap_Out
	run: jq.Run
	jq.run_init(&run, prog, h, nil)
	defer jq.run_destroy(&run)
	end := jq.run_value(&run, inp, cap_first_out, &cap_out)
	testing.expect_value(t, end, jq.Run_End.Stopped, loc = loc)
	testing.expect(t, cap_out.has, loc = loc)
	return cap_out.val, ov
}

@(test)
ops_edit_reconcile_jq :: proc(t: ^testing.T) {
	testkit.deadline(t)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. Real jq provenance mutation -> `engine.reconcile_edit` preserves formatting/comments outside mutated field.
	{
		jq_src := transmute([]u8)string("{\n  // keep spacing\n  \"a\": { \"x\" :  1 },\n  \"b\": 2\n}\n")
		jq_doc, jq_berr := engine.build(jq_src, json.Spec.Jsonc)
		testing.expect_value(t, jq_berr, tape.Error(nil))
		defer tape.destroy(&jq_doc)

		val, jq_ov := eval_first_overlay(t, &h, jq_doc, `{a: .a, b: (.b + 10)}`)
		defer query.release(&h, val)

		rres, rerr := engine.reconcile_edit(&h, jq_ov, val)
		testing.expect(t, rerr == nil)
		defer edit.destroy_commit_result(&rres)
		testing.expect_value(t, string(rres.bytes), "{\n  // keep spacing\n  \"a\": { \"x\" :  1 },\n  \"b\": 12\n}\n")
	}

	// 2. XML `reconcile_edit_document`: jq update reconciled onto overlay -> spliced document + bytes.
	{
		xdoc, xberr := engine.build(transmute([]u8)string(`<r><a>1</a><b>2</b></r>`), xml.Spec.Xml)
		testing.expect_value(t, xberr, tape.Error(nil))
		defer tape.destroy(&xdoc)
		xval, xov := eval_first_overlay(t, &h, xdoc, `.r.b = "9"`)
		defer query.release(&h, xval)

		xres, xcerr := engine.reconcile_edit(&h, xov, xval)
		testing.expect(t, xcerr == nil)
		defer edit.destroy_commit_result(&xres)
		testing.expect_value(t, string(xres.bytes), `<r><a>1</a><b>9</b></r>`)
	}

	// 3. `reconcile_edit` forwards `Yaml_Options` (`.Failsafe`).
	{
		yaml_src := transmute([]u8)string("a: 1\n")
		fs_opts := tape.Yaml_Options{dialect = .Failsafe}
		ydoc, yerr := engine.build(yaml_src, yaml.Spec.Yaml_1_2, {format = fs_opts})
		testing.expect_value(t, yerr, tape.Error(nil))
		defer tape.destroy(&ydoc)

		yval, yov := eval_first_overlay(t, &h, ydoc, `.b = "01"`)
		defer query.release(&h, yval)

		cres, cerr := engine.reconcile_edit(&h, yov, yval, yaml.Spec.Yaml_1_2, {format = fs_opts})
		testing.expect_value(t, cerr, edit.Error(nil))
		defer edit.destroy_commit_result(&cres)
		sdoc, sberr := engine.build(cres.bytes, yaml.Spec.Yaml_1_2, {format = fs_opts})
		testing.expect_value(t, sberr, tape.Error(nil))
		defer tape.destroy(&sdoc)

		out_json, _, werr := engine.write(&sdoc, json.Spec.Json)
		testing.expect_value(t, werr, write.Error(nil))
		defer delete(out_json)
		testing.expect_value(t, string(out_json), `{"a":"1","b":"01"}`)
	}
}

@(test)
ops_edit_commit_all_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Lossless `edit_commit` dispatch across TOML, XML, CBOR, Dotenv, HCL, and INI.
	Edit_Case :: struct {
		src:      []u8,
		spec:     engine.Spec,
		path:     []tape.Step,
		val:      edit.Edit_Value,
		want:     []u8,
		use_sdoc: bool,
		target:   engine.Spec,
		want_sub: []string,
		want_j:   string,
	}
	j_mp, _, jmp_err := engine.format(transmute([]u8)string(`{"a":1,"b":"hi"}`), json.Spec.Json, msgpack.Spec.Compact)
	testing.expect_value(t, jmp_err, engine.Format_Error(nil))
	defer delete(j_mp)

	p_b := [1]tape.Step{tape.Name("b")}
	p_ra := [2]tape.Step{tape.Name("r"), tape.Name("a")}
	p_a := [1]tape.Step{tape.Name("a")}
	p_api := [1]tape.Step{tape.Name("API_KEY")}
	p_hcl := [4]tape.Step{tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("count")}
	p_ini := [2]tape.Step{tape.Name("server"), tape.Name("port")}
	p_html := [3]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("p")}

	for tc in ([?]Edit_Case{
		{transmute([]u8)string("a = 1\nb = 2\n"), toml.Spec.Toml_1_0, p_b[:], edit.val_int(42), transmute([]u8)string("a = 1\nb = 42\n"), false, nil, nil, ""},
		{transmute([]u8)string(`<r><a>1</a></r>`), xml.Spec.Xml, p_ra[:], edit.val_string("2"), transmute([]u8)string(`<r><a>2</a></r>`), false, nil, nil, ""},
		{[]u8{0xA1, 0x61, 'a', 0x01}, cbor.Spec.Cbor, p_a[:], edit.val_int(9), []u8{0xA1, 0x61, 'a', 0x09}, false, nil, nil, ""},
		{transmute([]u8)string("# secrets\nexport API_KEY=\"old\"\nPORT=8080 # keep\n"), dotenv.Spec.Dotenv, p_api[:], edit.val_string("new-secret"), transmute([]u8)string("# secrets\nexport API_KEY=\"new-secret\"\nPORT=8080 # keep\n"), false, dotenv.Spec.Dotenv, nil, ""},
		{transmute([]u8)string("# web tier\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-111\"\n  count = 2\n}\n"), hcl.Spec.Hcl, p_hcl[:], edit.val_int(5), transmute([]u8)string("# web tier\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-111\"\n  count = 5\n}\n"), false, hcl.Spec.Hcl, nil, ""},
		{transmute([]u8)string("; header\n[server]\nhost = localhost\nport = 8080 # default\n\n[db]\nurl = pg://local\n"), ini.Spec.Ini, p_ini[:], edit.val_int(9090), transmute([]u8)string("; header\n[server]\nhost = localhost\nport = 9090 # default\n\n[db]\nurl = pg://local\n"), false, ini.Spec.Ini, nil, ""},
		{transmute([]u8)string("# keep\na: 1\nb: old\n"), yaml.Spec.Yaml_1_2, p_b[:], edit.val_string("new"), nil, true, nil, {"# keep", "new"}, ""},
		{transmute([]u8)string(`<html><body><p>old</p></body></html>`), html.Spec.Html, p_html[:], edit.val_string("updated"), nil, true, html.Spec.Html, {"<p>updated</p>"}, ""},
		{j_mp, msgpack.Spec.Msgpack, p_a[:], edit.val_int(99), nil, true, msgpack.Spec.Compact, nil, `{"a":99,"b":"hi"}`},
	}) {
		doc, berr := engine.build(tc.src, tc.spec)
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy(&doc)
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), edit.Error(nil))
		defer edit.destroy(&ov)
		_, serr := edit.set_path(&ov, tc.path, tc.val)
		testing.expect_value(t, serr, edit.Error(nil))
		if tc.use_sdoc {
			cres, cerr := engine.edit_commit(&ov, tc.target)
			testing.expect_value(t, cerr, edit.Error(nil))
			defer edit.destroy_commit_result(&cres)
			for sub in tc.want_sub {
				testing.expect(t, strings.contains(string(cres.bytes), sub), string(cres.bytes))
			}
			if tc.want_j != "" {
				sdoc, sberr := engine.build(cres.bytes, tc.target if tc.target != nil else tc.spec)
				testing.expect_value(t, sberr, tape.Error(nil))
				defer tape.destroy(&sdoc)
				as_json, _, ferr := engine.write(&sdoc, json.Spec.Json)
				testing.expect_value(t, ferr, write.Error(nil))
				defer delete(as_json)
				testing.expect_value(t, string(as_json), tc.want_j)
			}
		} else {
			cres, cerr := engine.edit_commit(&ov, tc.target)
			testing.expect_value(t, cerr, edit.Error(nil))
			defer edit.destroy_commit_result(&cres)
			testing.expect(t, bytes.equal(cres.bytes, tc.want))
		}
	}

	// 2. Config cross-format comment preservation (dotenv/ini/hcl <-> toml/yaml/json) + INI tabular CSV row write.
	{
		env_in := transmute([]u8)string("# database settings\nexport DB_HOST=localhost # local\nDB_PORT=5432\n")
		j_out, _, j_err := engine.format(env_in, dotenv.Spec.Dotenv, json.Spec.Json)
		defer delete(j_out)
		testing.expect_value(t, j_err, nil)
		testing.expect_value(t, string(j_out), `{"DB_HOST":"localhost","DB_PORT":"5432"}`)
		for dst in ([2]engine.Spec{toml.Spec.Toml_1_1, yaml.Spec.Yaml_1_2}) {
			out, _, err := engine.format(env_in, dotenv.Spec.Dotenv, dst)
			defer delete(out)
			testing.expect_value(t, err, nil)
			testing.expect(t, strings.contains(string(out), "# database settings"), string(out))
			if dst == toml.Spec.Toml_1_1 {
				back, _, berr := engine.format(out, toml.Spec.Toml_1_1, dotenv.Spec.Dotenv)
				defer delete(back)
				testing.expect_value(t, berr, nil)
				testing.expect(t, strings.contains(string(back), "# database settings") && engine.validate(back, dotenv.Spec.Dotenv) == nil)
			}
		}

		ini_in := transmute([]u8)string("# app config\n[server]\n# listen port\nport = 8080\nhost = localhost\n")
		for dst in ([3]engine.Spec{toml.Spec.Toml_1_1, yaml.Spec.Yaml_1_2, hcl.Spec.Hcl}) {
			out, _, err := engine.format(ini_in, ini.Spec.Ini, dst)
			defer delete(out)
			testing.expect_value(t, err, nil)
			testing.expect(t, strings.contains(string(out), "# app config"), string(out))
			if dst == toml.Spec.Toml_1_1 {
				back, _, berr := engine.format(out, toml.Spec.Toml_1_1, ini.Spec.Ini)
				defer delete(back)
				testing.expect_value(t, berr, nil)
				testing.expect(t, strings.contains(string(back), "# app config") && engine.validate(back, ini.Spec.Ini) == nil)
			} else if dst == hcl.Spec.Hcl {
				testing.expect(t, strings.contains(string(out), "# listen port") && engine.validate(out, hcl.Spec.Hcl) == nil)
				hj, _, hjerr := engine.format(out, hcl.Spec.Hcl, json.Spec.Json)
				defer delete(hj)
				testing.expect_value(t, hjerr, nil)
				testing.expect_value(t, string(hj), `{"server":{"port":8080,"host":"localhost"}}`)
			}
		}
		ij, _, ijerr := engine.format(ini_in, ini.Spec.Ini, json.Spec.Json)
		defer delete(ij)
		testing.expect_value(t, ijerr, nil)
		testing.expect_value(t, string(ij), `{"server":{"port":8080,"host":"localhost"}}`)

		// INI write from tabular CSV row.
		cdoc, cerr := engine.build(transmute([]u8)string("host,port\nlocalhost,8080\n"), dsv.Spec.Csv)
		defer tape.destroy(&cdoc)
		testing.expect_value(t, cerr, nil)
		row0, rp := tape.element({doc = &cdoc}, tape.ROOT, 0)
		testing.expect_value(t, rp, tape.Presence.Found)
		ini_row, _, iwerr := ini.write(&cdoc, .Ini, {node = row0})
		defer delete(ini_row)
		testing.expect_value(t, iwerr, nil)
		testing.expect_value(t, string(ini_row), "host = localhost\nport = \"8080\"\n")

		// DSV conversion edge shapes: `no_header`, semicolon delimiter inherit vs TSV reset, `.Ragged`, `dups = .All`.
		csv_no_hdr := transmute([]u8)string("1,x\n2,y\n")
		nh_j, _, nh_jerr := engine.format(csv_no_hdr, dsv.Spec.Csv, json.Spec.Json, {format = tape.Dsv_Options{no_header = true}})
		defer delete(nh_j)
		testing.expectf(t, nh_jerr == nil && string(nh_j) == `[["1","x"],["2","y"]]`, "no_header to json: %v %q", nh_jerr, nh_j)
		nh_c, _, nh_cerr := engine.format(nh_j, json.Spec.Json, dsv.Spec.Csv, {}, {format = tape.Dsv_Options{no_header = true}})
		defer delete(nh_c)
		testing.expectf(t, nh_cerr == nil && string(nh_c) == "1,x\n2,y\n", "no_header back: %v %q", nh_cerr, nh_c)

		semi := transmute([]u8)string("a;b\n1;\"x;y\"\n")
		semi_csv, _, scerr := engine.format(semi, dsv.Spec.Csv, dsv.Spec.Csv, {format = tape.Dsv_Options{delimiter = ';'}})
		defer delete(semi_csv)
		testing.expectf(t, scerr == nil && string(semi_csv) == "a;b\n1;\"x;y\"\n", "delimiter inherit: %v %q", scerr, semi_csv)
		semi_tsv, _, sterr := engine.format(semi, dsv.Spec.Csv, dsv.Spec.Tsv, {format = tape.Dsv_Options{delimiter = ';'}})
		defer delete(semi_tsv)
		testing.expectf(t, sterr == nil && string(semi_tsv) == "a\tb\n1\tx;y\n", "delimiter reset for tsv: %v %q", sterr, semi_tsv)

		ragged := transmute([]u8)string("id,name\n1,x\n2\n")
		_, _, rstrict := engine.format(ragged, dsv.Spec.Csv, json.Spec.Json)
		testing.expect(t, rstrict != nil)
		rag_json, _, rerr := engine.format(ragged, dsv.Spec.Csv, json.Spec.Json, {tolerate = {.Ragged}})
		defer delete(rag_json)
		testing.expectf(t, rerr == nil && string(rag_json) == `[{"id":"1","name":"x"},{"id":"2"}]`, "ragged: %v %q", rerr, rag_json)

		dups := transmute([]u8)string("id,id\n1,2\n")
		dup_j, _, djerr := engine.format(dups, dsv.Spec.Csv, json.Spec.Json, {dups = .All})
		defer delete(dup_j)
		testing.expectf(t, djerr == nil && string(dup_j) == `[{"id":"1","id":"2"}]`, "dups .All: %v %q", djerr, dup_j)
		dup_c, _, dcerr := engine.format(dups, dsv.Spec.Csv, dsv.Spec.Csv, {dups = .All})
		defer delete(dup_c)
		testing.expectf(t, dcerr == nil && string(dup_c) == "id,id\n1,2\n", "dups .All csv: %v %q", dcerr, dup_c)
	}

	// 3. Sheet (XLSX/ODS) + Arrow/Parquet universal ops: roundtrip, cross-format diff, schema check, scan, edit, and refusals.
	{
		rows_json := transmute([]u8)string(`[{"id":10,"city":"Prague","temp":18.5},{"id":20,"city":"Oslo","temp":7.25}]`)
		pq_b, _, e1 := engine.format(rows_json, json.Spec.Json, parquet.Spec.Parquet)
		testing.expect_value(t, e1, nil); defer delete(pq_b)
		af_b, _, e2 := engine.format(pq_b, parquet.Spec.Parquet, arrow.Spec.File)
		testing.expect_value(t, e2, nil); defer delete(af_b)
		as_b, _, e3 := engine.format(af_b, arrow.Spec.File, arrow.Spec.Stream)
		testing.expect_value(t, e3, nil); defer delete(as_b)
		j_back, _, e4 := engine.format(as_b, arrow.Spec.Stream, json.Spec.Json)
		testing.expect_value(t, e4, nil); defer delete(j_back)
		testing.expect_value(t, string(j_back), string(rows_json))

		csv_kv := transmute([]u8)string("k,v\na,1\nb,2\n")
		pq_csv, _, ec1 := engine.format(csv_kv, dsv.Spec.Csv, parquet.Spec.Parquet)
		testing.expect_value(t, ec1, nil); defer delete(pq_csv)
		csv_out, _, ec2 := engine.format(pq_csv, parquet.Spec.Parquet, dsv.Spec.Csv)
		testing.expect_value(t, ec2, nil); defer delete(csv_out)
		testing.expect_value(t, string(csv_out), string(csv_kv))

		csv_sh := transmute([]u8)string("id,city\n1,Prague\n2,Oslo\n")
		xlsx_b, _, sx1 := engine.format(csv_sh, dsv.Spec.Csv, sheet.Spec.Xlsx, {format = tape.Dsv_Options{infer = true}})
		testing.expect_value(t, sx1, nil); defer delete(xlsx_b)
		ods_b, _, sx2 := engine.format(xlsx_b, sheet.Spec.Xlsx, sheet.Spec.Ods)
		testing.expect_value(t, sx2, nil); defer delete(ods_b)
		pq_sh, _, sx3 := engine.format(ods_b, sheet.Spec.Ods, parquet.Spec.Parquet)
		testing.expect_value(t, sx3, nil); defer delete(pq_sh)

		// Cross-format diffs -> zero changes.
		for dp in ([2]struct{ a: []u8, sa: engine.Spec, b: []u8, sb: engine.Spec }{
			{pq_b, parquet.Spec.Parquet, af_b, arrow.Spec.File},
			{xlsx_b, sheet.Spec.Xlsx, pq_sh, parquet.Spec.Parquet},
		}) {
			dres, derr := engine.diff_bytes(dp.a, dp.sa, dp.b, dp.sb)
			testing.expectf(t, derr == nil && len(dres.changes) == 0, "diff err=%v changes=%d", derr, len(dres.changes))
			engine.destroy_diff_result(&dres)
		}

		// Schema checks on Parquet, Arrow, XLSX, ODS.
		sc_col, scerr := schema.compile_text(transmute([]u8)string(`{"type":"array","items":{"type":"object","required":["id","city"],"properties":{"id":{"type":"integer"},"city":{"type":"string"}}}}`), {reader = engine.schema_reader(.Json)})
		testing.expect_value(t, scerr.kind, schema.Error_Kind.None)
		defer schema.destroy(sc_col)
		for cp in ([4]struct{ data: []u8, spec: engine.Spec }{
			{pq_b, parquet.Spec.Parquet}, {af_b, arrow.Spec.File}, {xlsx_b, sheet.Spec.Xlsx}, {ods_b, sheet.Spec.Ods},
		}) {
			cr := engine.check_schema(cp.data, cp.spec, &sc_col.plan)
			defer engine.check_result_destroy(&cr)
			testing.expect(t, cr.valid)
		}

		// Demand scan on Parquet, Arrow, XLSX.
		dem, _ := tape.demand_of({{tape.All{}, tape.Name("city")}})
		defer tape.destroy(&dem)
		for sp in ([3]struct{ data: []u8, spec: engine.Spec, idx: int, want: string }{
			{pq_b, parquet.Spec.Parquet, 0, "Prague"},
			{af_b, arrow.Spec.File, 1, "Oslo"},
			{xlsx_b, sheet.Spec.Xlsx, 0, "Prague"},
		}) {
			sdoc, serr := engine.scan(sp.data, &dem, sp.spec)
			testing.expect_value(t, serr, nil); defer tape.destroy(&sdoc)
			an, ap, aok := tape.answer({doc = &sdoc}, 0, sp.idx)
			testing.expect(t, aok && ap == .Found)
			tbuf: [32]u8
			st, _ := tape.node_text(&sdoc, an, tbuf[:])
			testing.expect_value(t, st, sp.want)
		}

		// Same-family surgical edit_commit succeeds on XLSX/ODS; Arrow/Parquet refuse with `.Unsupported`.
		for ep in ([4]struct{ data: []u8, spec: engine.Spec, refuse: bool }{
			{xlsx_b, sheet.Spec.Xlsx, false},
			{ods_b, sheet.Spec.Ods, false},
			{pq_b, parquet.Spec.Parquet, true},
			{af_b, arrow.Spec.File, true},
		}) {
			edoc, eberr := engine.build(ep.data, ep.spec)
			testing.expect_value(t, eberr, nil); defer tape.destroy(&edoc)
			ov: edit.Overlay
			testing.expect_value(t, edit.init(&ov, &edoc), nil); defer edit.destroy(&ov)
			cres, ec := engine.edit_commit(&ov, ep.spec)
			if ep.refuse {
				ref, is_ref := ec.(engine.Edit_Refusal)
				testing.expect(t, is_ref && ref.kind == .Unsupported)
			} else {
				testing.expect_value(t, ec, nil)
				defer edit.destroy_commit_result(&cres)
				testing.expect_value(t, len(cres.bytes), len(ep.data))
			}
		}

		// Non-sheet `.Formula` fact: same-family refuses `.Fact_No_Place`, cross-format drops `.Formula`.
		fdoc, fberr := engine.build(transmute([]u8)string(`{"a":1}`), json.Spec.Json)
		testing.expect_value(t, fberr, nil); defer tape.destroy(&fdoc)
		fov: edit.Overlay
		testing.expect_value(t, edit.init(&fov, &fdoc), nil); defer edit.destroy(&fov)
		an, _ := tape.member(tape.Reader{doc = &fdoc}, tape.ROOT, "a", .Last)
		ah, _ := edit.handle_for_base(&fov, an)
		testing.expect_value(t, edit.set_fact(&fov, ah, .Formula, {"=1+1"}), nil)
		_, fcerr := engine.edit_commit(&fov, json.Spec.Json)
		fref, is_fref := fcerr.(edit.Refusal)
		testing.expectf(t, is_fref && fref.kind == .Fact_No_Place, "expected .Fact_No_Place, got %v", fcerr)
		yres, yerr := engine.edit_commit(&fov, engine.spec_of_id(.Yaml))
		testing.expect_value(t, yerr, nil); defer edit.destroy_commit_result(&yres)
		testing.expect(t, .Formula in yres.dropped)
	}
}

@(test)
ops_edit_commit_target_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	doc, berr := engine.build(transmute([]u8)string(`{"a":1}`), json.Spec.Json)
	testing.expect_value(t, berr, tape.Error(nil))
	defer tape.destroy(&doc)

	ov: edit.Overlay
	testing.expect(t, edit.init(&ov, &doc) == nil)
	defer edit.destroy(&ov)
	root, _ := edit.ensure_root(&ov)
	_, _ = edit.set_member(&ov, root, "a", edit.val_int(2))

	// Conflicting `target` vs `opts.target` rejects with `Bad_Option{"target"}`.
	_, conflict_err := engine.edit_commit(&ov, json.Spec.Json, {target = xml.as(.Xml)})
	c_bo, c_is_bo := conflict_err.(tape.Bad_Option)
	testing.expect(t, c_is_bo && c_bo.option == "target")

	// Unknown `opts.target` when `target == nil` rejects with `Bad_Option{"target"}` instead of silent fallback.
	unknown_fmt: tape.Format
	unknown_fmt.id = tape.Format_Id(9999)
	_, unk_err := engine.edit_commit(&ov, nil, {target = &unknown_fmt})
	u_bo, u_is_bo := unk_err.(tape.Bad_Option)
	testing.expect(t, u_is_bo && u_bo.option == "target")
}

@(test)
ops_bytes_roundtrip_cbor_msgpack_and_text :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// CBOR map {"payload": h'deadbeef', "label": "ok"} -> MessagePack -> CBOR preserves native `.Bytes`.
	cbor_src := [?]u8{0xA2, 0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x44, 0xDE, 0xAD, 0xBE, 0xEF, 0x65, 'l', 'a', 'b', 'e', 'l', 0x62, 'o', 'k'}
	raw_want := [?]u8{0xDE, 0xAD, 0xBE, 0xEF}

	mp_bytes, _, f1 := engine.format(cbor_src[:], cbor.Spec.Cbor, msgpack.Spec.Compact)
	testing.expect_value(t, f1, engine.Format_Error(nil))
	defer delete(mp_bytes)

	mp_doc, mberr := engine.build(mp_bytes, msgpack.Spec.Msgpack)
	testing.expect_value(t, mberr, tape.Error(nil))
	defer tape.destroy(&mp_doc)
	mp_p, mp_pres := tape.member(tape.Reader{doc = &mp_doc}, tape.ROOT, "payload")
	testing.expect_value(t, mp_pres, tape.Presence.Found)
	testing.expect_value(t, mp_doc.nodes[mp_p].kind, tape.Kind.Bytes)
	testing.expect(t, bytes.equal(tape.span_bytes(&mp_doc, mp_doc.nodes[mp_p].lo, mp_doc.nodes[mp_p].n), raw_want[:]))

	// Through `query.Value` -> `engine.value_to_document` + `engine.write`: binary targets emit native `.Bytes`, text targets emit RFC 4648 base64!
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	qv, qst := query.document_value(&h, mp_doc, owned = false)
	testing.expect_value(t, qst, query.Status.Ok)
	defer query.release(&h, qv)

	// Write `query.Value` back to CBOR and MessagePack and verify native `.Bytes`.
	for bp in ([2]struct{ w, r: engine.Spec }{{cbor.Spec.Cbor, cbor.Spec.Cbor}, {msgpack.Spec.Compact, msgpack.Spec.Msgpack}}) {
		vdoc, verr := engine.value_to_document(&h, qv, preserve_bytes = engine.is_binary_spec(bp.w))
		testing.expect_value(t, verr, write.Error(nil))
		defer tape.destroy(&vdoc)
		out, _, werr := engine.write(&vdoc, bp.w)
		testing.expect_value(t, werr, write.Error(nil))
		defer delete(out)
		bdoc, berr := engine.build(out, bp.r)
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy(&bdoc)
		p, pres := tape.member(tape.Reader{doc = &bdoc}, tape.ROOT, "payload")
		testing.expect_value(t, pres, tape.Presence.Found)
		testing.expect_value(t, bdoc.nodes[p].kind, tape.Kind.Bytes)
		testing.expect(t, bytes.equal(tape.span_bytes(&bdoc, bdoc.nodes[p].lo, bdoc.nodes[p].n), raw_want[:]))
	}

	// Text targets emit RFC 4648 base64 (`"3q2+7w=="`).
	for text_spec in ([?]engine.Spec{json.Spec.Json, yaml.Spec.Yaml_1_2, toml.Spec.Toml_1_0}) {
		tvdoc, tverr := engine.value_to_document(&h, qv, preserve_bytes = engine.is_binary_spec(text_spec))
		testing.expectf(t, tverr == nil, "value_to_document %v err: %v", text_spec, tverr)
		defer tape.destroy(&tvdoc)
		tout, _, twerr := engine.write(&tvdoc, text_spec)
		testing.expectf(t, twerr == nil, "write %v err: %v", text_spec, twerr)
		defer delete(tout)
		testing.expectf(t, strings.contains(string(tout), "3q2+7w=="), "%v got %q", text_spec, string(tout))
	}

	// XML unmarshal via `engine.unmarshal`.
	Item :: struct {
		name:  string `xml:"name"`,
		count: int    `xml:"count"`,
	}
	Doc :: struct {
		item: Item `xml:"item"`,
	}
	got: Doc
	uerr := engine.unmarshal(transmute([]u8)string(`<item><name>widget</name><count>5</count></item>`), &got, xml.Spec.Xml)
	testing.expect_value(t, uerr, tape.Error(nil))
	defer delete(got.item.name)
	testing.expect_value(t, got.item.name, "widget")
	testing.expect_value(t, got.item.count, 5)
}

@(test)
value_to_document_preserves_non_finite_dates_and_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	alloc := tracking_init(&ta)
	defer tracking_done(t, &ta)

	h: query.Heap
	query.heap_init(&h, alloc)
	defer query.heap_destroy(&h)

	// 1. Synthesized non-finite floats must NOT be destroyed by `jq.jq_double` (`NaN -> null`, `±Inf -> ±max(f64)`).
	{
		obj, os := query.make_object(&h, 4)
		testing.expect_value(t, os, query.Status.Ok)
		defer query.release(&h, obj)

		testing.expect_value(t, query.object_put(&h, &obj, query.text_borrowed("nan"), query.double_value(math.nan_f64())), query.Status.Ok)
		testing.expect_value(t, query.object_put(&h, &obj, query.text_borrowed("pinf"), query.double_value(math.inf_f64(1))), query.Status.Ok)
		testing.expect_value(t, query.object_put(&h, &obj, query.text_borrowed("ninf"), query.double_value(math.inf_f64(-1))), query.Status.Ok)
		testing.expect_value(t, query.object_put(&h, &obj, query.text_borrowed("fin"), query.double_value(1.5)), query.Status.Ok)

		doc, derr := engine.value_to_document(&h, obj, preserve_bytes = true, double_fmt = jq.jq_double, allocator = alloc)
		testing.expect_value(t, derr, write.Error(nil))
		defer tape.destroy(&doc)

		check_roundtrip :: proc(t: ^testing.T, doc: ^tape.Document, spec: engine.Spec, alloc: mem.Allocator) {
			out, _, werr := engine.write(doc, spec, {}, alloc)
			testing.expectf(t, werr == nil, "write %v err: %v", spec, werr)
			defer delete(out, alloc)

			back, berr := engine.build(out, spec, {}, alloc)
			testing.expectf(t, berr == nil, "build %v err: %v (%q)", spec, berr, string(out))
			defer tape.destroy(&back)

			r := tape.Reader{doc = &back}
			ni, np := tape.member(r, tape.ROOT, "nan")
			pi, pp := tape.member(r, tape.ROOT, "pinf")
			mi, mp := tape.member(r, tape.ROOT, "ninf")
			fi, fp := tape.member(r, tape.ROOT, "fin")
			testing.expect(t, np == .Found && pp == .Found && mp == .Found && fp == .Found)
			nn, nok := tape.node_number(&back, ni)
			pn, pok := tape.node_number(&back, pi)
			mn, mok := tape.node_number(&back, mi)
			fn, fok := tape.node_number(&back, fi)
			testing.expectf(t, nok && nn.kind == .Float && math.is_nan(transmute(f64)nn.bits), "%v nan: %v", spec, nn)
			testing.expectf(t, pok && pn.kind == .Float && math.is_inf(transmute(f64)pn.bits, 1), "%v +inf: %v", spec, pn)
			testing.expectf(t, mok && mn.kind == .Float && math.is_inf(transmute(f64)mn.bits, -1), "%v -inf: %v", spec, mn)
			testing.expectf(t, fok && fn.kind == .Float && transmute(f64)fn.bits == 1.5, "%v fin: %v", spec, fn)
		}

		for sp in ([?]engine.Spec{yaml.Spec.Yaml_1_2, toml.Spec.Toml_1_1, cbor.Spec.Cbor, msgpack.Spec.Compact}) {
			check_roundtrip(t, &doc, sp, alloc)
		}

		// Strict JSON cannot spell NaN/Inf and must refuse with `.No_Spelling`.
		_, _, jwerr := engine.write(&doc, json.Spec.Json, {}, alloc)
		ref, is_ref := jwerr.(write.Refused)
		testing.expectf(t, is_ref && ref.why == .No_Spelling, "strict json expected No_Spelling, got %v", jwerr)
	}

	// 2. `.Node` and `.Overlay` non-finite numbers and `tape.Date_Kind` + comments preserve across non-JSON writes.
	{
		toml_src := transmute([]u8)string("# header note\nwhen = 2024-01-02T03:04:05Z # ts inline\nday = 2024-01-02\ntod = 03:04:05\nscore = nan\npeak = inf\n")
		tdoc, terr := engine.build(toml_src, toml.Spec.Toml_1_1, {}, alloc)
		testing.expect_value(t, terr, tape.Error(nil))

		tv, tvs := query.document_value(&h, tdoc, owned = true)
		testing.expect_value(t, tvs, query.Status.Ok)
		defer query.release(&h, tv)

		vdoc, vderr := engine.value_to_document(&h, tv, preserve_bytes = false, double_fmt = jq.jq_double, allocator = alloc)
		testing.expect_value(t, vderr, write.Error(nil))
		defer tape.destroy(&vdoc)

		r := tape.Reader{doc = &vdoc}
		when_i, wp := tape.member(r, tape.ROOT, "when")
		day_i, dp := tape.member(r, tape.ROOT, "day")
		tod_i, tp := tape.member(r, tape.ROOT, "tod")
		testing.expect(t, wp == .Found && dp == .Found && tp == .Found)
		testing.expect_value(t, tape.date_kind(&vdoc, when_i), tape.Date_Kind.Datetime)
		testing.expect_value(t, tape.date_kind(&vdoc, day_i), tape.Date_Kind.Local_Date)
		testing.expect_value(t, tape.date_kind(&vdoc, tod_i), tape.Date_Kind.Local_Time)

		tout, _, twerr := engine.write(&vdoc, toml.Spec.Toml_1_1, {}, alloc)
		testing.expect_value(t, twerr, write.Error(nil))
		defer delete(tout, alloc)
		ts := string(tout)
		testing.expectf(t, strings.contains(ts, "# header note"), "toml comment lost: %q", ts)
		testing.expectf(t, strings.contains(ts, "# ts inline"), "toml inline comment lost: %q", ts)
		testing.expectf(t, strings.contains(ts, "when = 2024-01-02T03:04:05Z"), "toml datetime quoted: %q", ts)
		testing.expectf(t, strings.contains(ts, "day = 2024-01-02"), "toml local date quoted: %q", ts)
		testing.expectf(t, strings.contains(ts, "tod = 03:04:05"), "toml local time quoted: %q", ts)
		testing.expectf(t, strings.contains(ts, "score = nan"), "toml nan lost: %q", ts)
		testing.expectf(t, strings.contains(ts, "peak = inf"), "toml inf lost: %q", ts)

		// CBOR timestamp round-trip via `value_to_document` emits CBOR tag 0 (`Tag_Number == 0`).
		cout, _, cwerr := engine.write(&vdoc, cbor.Spec.Cbor, {}, alloc)
		testing.expect_value(t, cwerr, write.Error(nil))
		defer delete(cout, alloc)
		cdoc, cberr := engine.build(cout, cbor.Spec.Cbor, {}, alloc)
		testing.expect_value(t, cberr, tape.Error(nil))
		defer tape.destroy(&cdoc)
		cwhen, cwp := tape.member(tape.Reader{doc = &cdoc}, tape.ROOT, "when")
		testing.expect_value(t, cwp, tape.Presence.Found)
		cbor_tag0 := false
		for f in tape.facts_of(&cdoc, cwhen) {
			if f.kind == .Tag_Number {
				if num, nok := tape.fact_number(&cdoc, f); nok && num.kind == .Int && num.bits == 0 {
					cbor_tag0 = true
				}
			}
		}
		testing.expect(t, cbor_tag0)

		// MessagePack timestamp round-trip via `value_to_document` emits native Timestamp `ext -1`.
		mout, _, mwerr := engine.write(&vdoc, msgpack.Spec.Compact, {}, alloc)
		testing.expect_value(t, mwerr, write.Error(nil))
		defer delete(mout, alloc)
		mdoc, mberr := engine.build(mout, msgpack.Spec.Msgpack, {}, alloc)
		testing.expect_value(t, mberr, tape.Error(nil))
		defer tape.destroy(&mdoc)
		mwhen, mwp := tape.member(tape.Reader{doc = &mdoc}, tape.ROOT, "when")
		testing.expect_value(t, mwp, tape.Presence.Found)
		testing.expect_value(t, tape.date_kind(&mdoc, mwhen), tape.Date_Kind.Datetime)

		// Deleting `@tag` on an overlay datetime clears `tape.date_kind`.
		tdoc2, terr2 := engine.build(toml_src, toml.Spec.Toml_1_1, {}, alloc)
		testing.expect_value(t, terr2, tape.Error(nil))
		ov_dt, _, ovdts := query.overlay_from_doc(&h, tdoc2, doc_owned = true)
		testing.expect_value(t, ovdts, query.Status.Ok)
		p_tag, pts := query.make_array(&h, 2)
		testing.expect_value(t, pts, query.Status.Ok)
		defer query.release(&h, p_tag)
		tfk, tfks := query.fact_key(&h, .Tag)
		testing.expect_value(t, tfks, query.Status.Ok)
		testing.expect_value(t, query.append_owned(&h, &p_tag, query.text_borrowed("when")), query.Status.Ok)
		testing.expect_value(t, query.append_owned(&h, &p_tag, tfk), query.Status.Ok)
		ov_dt2, dt2s := query.set_path(&h, ov_dt, p_tag, query.NULL)
		testing.expect_value(t, dt2s, query.Status.Ok)
		defer query.release(&h, ov_dt2)
		vdoc2, vderr2 := engine.value_to_document(&h, ov_dt2, preserve_bytes = false, double_fmt = jq.jq_double, allocator = alloc)
		testing.expect_value(t, vderr2, write.Error(nil))
		defer tape.destroy(&vdoc2)
		when2, wp2 := tape.member(tape.Reader{doc = &vdoc2}, tape.ROOT, "when")
		testing.expect_value(t, wp2, tape.Presence.Found)
		testing.expect_value(t, tape.date_kind(&vdoc2, when2), tape.Date_Kind.None)
	}

	// 3. `.Overlay` preserves comments, tags, and XML attributes (and edited facts) through `value_to_document`.
	{
		yaml_src := transmute([]u8)string("# lead note\na: !custom hello # inline note\nb: 1\n")
		ydoc, yerr := engine.build(yaml_src, yaml.Spec.Yaml_1_2, {}, alloc)
		testing.expect_value(t, yerr, tape.Error(nil))

		ov_val, _, ovs := query.overlay_from_doc(&h, ydoc, doc_owned = true)
		testing.expect_value(t, ovs, query.Status.Ok)

		// Add an edited comment on `.b` via overlay fact write.
		p_cmt, ps := query.make_array(&h, 2)
		testing.expect_value(t, ps, query.Status.Ok)
		defer query.release(&h, p_cmt)
		kf, kfs := query.fact_key(&h, .Comment)
		testing.expect_value(t, kfs, query.Status.Ok)
		testing.expect_value(t, query.append_owned(&h, &p_cmt, query.text_borrowed("b")), query.Status.Ok)
		testing.expect_value(t, query.append_owned(&h, &p_cmt, kf), query.Status.Ok)
		nv, nvs := query.text_value(&h, "added via overlay")
		testing.expect_value(t, nvs, query.Status.Ok)
		edited, es := query.set_path(&h, ov_val, p_cmt, nv)
		testing.expect_value(t, es, query.Status.Ok)
		defer query.release(&h, edited)

		vdoc, vderr := engine.value_to_document(&h, edited, preserve_bytes = false, double_fmt = jq.jq_double, allocator = alloc)
		testing.expect_value(t, vderr, write.Error(nil))
		defer tape.destroy(&vdoc)

		yout, _, ywerr := engine.write(&vdoc, yaml.Spec.Yaml_1_2, {}, alloc)
		testing.expect_value(t, ywerr, write.Error(nil))
		defer delete(yout, alloc)
		ys := string(yout)
		testing.expectf(t, strings.contains(ys, "!custom"), "yaml tag lost: %q", ys)
		testing.expectf(t, strings.contains(ys, "lead note"), "yaml lead comment lost: %q", ys)
		testing.expectf(t, strings.contains(ys, "inline note"), "yaml inline comment lost: %q", ys)
		testing.expectf(t, strings.contains(ys, "added via overlay"), "yaml overlay comment lost: %q", ys)
	}

	// 4. XML attributes and comments survive `.Node` / `.Overlay` -> `value_to_document` -> `xml.write`.
	{
		xml_src := transmute([]u8)string(`<root><!-- top --><item id="42">hello</item></root>`)
		xdoc, xerr := engine.build(xml_src, xml.Spec.Xml, {}, alloc)
		testing.expect_value(t, xerr, tape.Error(nil))

		ov_val, _, ovs := query.overlay_from_doc(&h, xdoc, doc_owned = true)
		testing.expect_value(t, ovs, query.Status.Ok)
		defer query.release(&h, ov_val)

		vdoc, vderr := engine.value_to_document(&h, ov_val, preserve_bytes = false, double_fmt = jq.jq_double, allocator = alloc)
		testing.expect_value(t, vderr, write.Error(nil))
		defer tape.destroy(&vdoc)

		xout, _, xwerr := engine.write(&vdoc, xml.Spec.Xml, {}, alloc)
		testing.expect_value(t, xwerr, write.Error(nil))
		defer delete(xout, alloc)
		xs := string(xout)
		testing.expectf(t, strings.contains(xs, `id="42"`), "xml attribute lost: %q", xs)
		testing.expectf(t, strings.contains(xs, `<!-- top -->`), "xml comment lost: %q", xs)
		testing.expectf(t, strings.contains(xs, `hello`), "xml text lost: %q", xs)
	}
}

@(test)
ops_jq_update_preserves_spelling_style_on_document_value :: proc(t: ^testing.T) {
	testkit.deadline(t)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	run_doc_jq :: proc(t: ^testing.T, h: ^query.Heap, doc: tape.Document, expr: string, out_spec: engine.Spec, wopts := write.Options{}, loc := #caller_location) -> string {
		prog, perrs := jq.compile(expr)
		testing.expect_value(t, len(perrs), 0, loc = loc)
		defer jq.destroy_program(prog)

		inp, ist := query.document_value(h, doc, owned = false)
		testing.expect_value(t, ist, query.Status.Ok, loc = loc)

		cap_out: Cap_Out
		run: jq.Run
		jq.run_init(&run, prog, h, nil)
		defer jq.run_destroy(&run)
		end := jq.run_value(&run, inp, cap_first_out, &cap_out)
		testing.expect_value(t, end, jq.Run_End.Stopped, loc = loc)
		testing.expect(t, cap_out.has, loc = loc)
		defer query.release(h, cap_out.val)

		vdoc, vderr := engine.value_to_document(h, cap_out.val, preserve_bytes = false, double_fmt = jq.jq_double)
		testing.expect_value(t, vderr, write.Error(nil), loc = loc)
		defer tape.destroy(&vdoc)
		out, _, werr := engine.write(&vdoc, out_spec, wopts)
		testing.expect_value(t, werr, write.Error(nil), loc = loc)
		return string(out)
	}

	// YAML `.Node` updated via jq preserves single/double/block/hex/octal/flow styles.
	{
		ydoc, yerr := engine.build(transmute([]u8)string("sq: 'hello'\ndq: \"world\"\nlit: |-\n  solo\nh: 0x10\narr: [1, 2]\n"), yaml.Spec.Yaml_1_2)
		testing.expect_value(t, yerr, tape.Error(nil))
		defer tape.destroy(&ydoc)

		got := run_doc_jq(t, &h, ydoc, `.sq |= . + "!" | .dq |= . + "!" | .lit |= . + "!" | .h |= . + 1 | .arr[0] |= . + 1`, yaml.Spec.Yaml_1_2, {indent = 2})
		defer delete(got)
		testing.expect_value(t, got, "sq: 'hello!'\ndq: \"world!\"\nlit: |-\n  solo!\nh: 0x11\narr: [2, 2]\n")
	}

	// TOML `.Node` updated via jq preserves literal/multiline/radix styles.
	{
		tdoc, terr := engine.build(transmute([]u8)string("lit = 'hello'\nh = 0x10\no = 0o10\nb = 0b10\n"), toml.Spec.Toml_1_0)
		testing.expect_value(t, terr, tape.Error(nil))
		defer tape.destroy(&tdoc)

		got := run_doc_jq(t, &h, tdoc, `.lit |= . + "!" | .h |= . + 1 | .o |= . + 1 | .b |= . + 1`, toml.Spec.Toml_1_0)
		defer delete(got)
		testing.expect_value(t, got, "lit = 'hello!'\nh = 0x11\no = 0o11\nb = 0b11\n")
	}

	// Nested styled `.Node` (`{sub: .} | .sub.a.sq |= . + "!"`), `del(.drop) | .sq |= . + "!"`, `del(.arr[0])`,
	// whole `.Flow` array replacement (`.arr = [3, 4]`), and materialized document (`.Style in doc.present`, no `.Styles` flag).
	{
		ydoc, yerr := engine.build(transmute([]u8)string("drop: 1\nsq: 'hello'\na:\n  sq: 'nested'\narr: [1, 2]\n"), yaml.Spec.Yaml_1_2)
		testing.expect_value(t, yerr, tape.Error(nil))
		defer tape.destroy(&ydoc)

		got_nest := run_doc_jq(t, &h, ydoc, `{sub: .} | .sub.a.sq |= . + "!"`, yaml.Spec.Yaml_1_2, {indent = 2})
		defer delete(got_nest)
		testing.expect(t, strings.contains(got_nest, "sq: 'nested!'\n"), got_nest)

		got_del := run_doc_jq(t, &h, ydoc, `del(.drop) | .sq |= . + "!" | del(.arr[0])`, yaml.Spec.Yaml_1_2, {indent = 2})
		defer delete(got_del)
		testing.expect_value(t, got_del, "sq: 'hello!'\na:\n  sq: 'nested'\narr: [2]\n")

		got_flow := run_doc_jq(t, &h, ydoc, `.arr = [3, 4]`, yaml.Spec.Yaml_1_2, {indent = 2})
		defer delete(got_flow)
		testing.expect(t, strings.contains(got_flow, "arr: [3, 4]\n"), got_flow)

		// Materialized document has `.Style in doc.present` without `.Styles in doc.flags`.
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &ydoc), nil)
		defer edit.destroy(&ov)
		mat, merr := edit.materialize_subtree(&ov, ov.root, tape.ROOT, {flags = {.Dedup_Keys}})
		testing.expect_value(t, merr, nil)
		defer tape.destroy(&mat)
		testing.expect(t, .Styles not_in mat.flags && .Style in mat.present)

		got_mat := run_doc_jq(t, &h, mat, `.sq |= . + "!"`, yaml.Spec.Yaml_1_2, {indent = 2})
		defer delete(got_mat)
		testing.expect(t, strings.contains(got_mat, "sq: 'hello!'\n"), got_mat)
	}
}

@(test)
ops_yaml11_cross_format_and_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	opts11 := tape.Options{format = tape.Yaml_Options{dialect = .Yaml_1_1}}

	// >308-digit YAML 1.1 integers refuse in TOML (never corrupt to `inf`/`-inf`),
	// while genuine `.inf`/`-.inf` still write `inf`/`-inf`.
	{
		big_src := strings.concatenate({"x: 0x1", strings.repeat("0", 300, context.temp_allocator), "\n"}, context.temp_allocator)
		bdoc, berr := engine.build(transmute([]u8)big_src, yaml.Spec.Yaml_1_2, opts11)
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy(&bdoc)
		tout, _, twerr := engine.write(&bdoc, toml.Spec.Toml_1_1)
		if tout != nil { delete(tout) }
		_, is_ref := twerr.(write.Refused)
		testing.expectf(t, is_ref, "expected Refused for >308-digit hex -> TOML, got err=%v out=%q", twerr, string(tout))

		inf_doc, ierr := engine.build(transmute([]u8)string("a: .inf\nb: -.inf\n"), yaml.Spec.Yaml_1_2, opts11)
		testing.expect_value(t, ierr, tape.Error(nil))
		defer tape.destroy(&inf_doc)
		iout, idrop, iwerr := engine.write(&inf_doc, toml.Spec.Toml_1_1)
		testing.expectf(t, iwerr == nil && idrop == {}, "inf->toml: err=%v drop=%v", iwerr, idrop)
		defer delete(iout)
		testing.expect(t, strings.contains(string(iout), "a = inf\n") && strings.contains(string(iout), "b = -inf\n"), string(iout))
	}

	// Relaxed YAML 1.1 timestamps (implicit and explicit `!!timestamp` / `!<tag:yaml.org,2002:timestamp>`)
	// convert cleanly to TOML, CBOR, and MsgPack with zero dropped facts.
	{
		ts_src := transmute([]u8)string(
			"relaxed: 2001-12-15 2:59:43.10 -5\n" +
			"short_z: 2001-12-15T2:59:43.1Z\n" +
			"space_z: 2024-01-15 10:20:30Z\n" +
			"local_dt: 2024-1-5 2:03:04\n" +
			"date_only: 2024-01-15\n" +
			"exp_date: !!timestamp 2024-01-15\n" +
			"exp_dt: !!timestamp 2001-12-15 2:59:43.10 -5\n" +
			"verb_dt: !<tag:yaml.org,2002:timestamp> 2001-12-15 2:59:43.10 -5\n",
		)
		ydoc, yerr := engine.build(ts_src, yaml.Spec.Yaml_1_2, opts11)
		testing.expect_value(t, yerr, tape.Error(nil))
		defer tape.destroy(&ydoc)

		// -> TOML: all 8 normalize to canonical RFC 3339 bare datetimes with 0 dropped facts!
		toml_bytes, toml_drop, toml_err := engine.write(&ydoc, toml.Spec.Toml_1_1)
		testing.expectf(t, toml_err == nil && toml_drop == {}, "yaml11->toml: err=%v drop=%v out=%q", toml_err, toml_drop, string(toml_bytes))
		defer delete(toml_bytes)
		ts_toml := string(toml_bytes)
		testing.expect(t, strings.contains(ts_toml, "relaxed = 2001-12-15T02:59:43.10-05:00\n"), ts_toml)
		testing.expect(t, strings.contains(ts_toml, "short_z = 2001-12-15T02:59:43.1Z\n"), ts_toml)
		testing.expect(t, strings.contains(ts_toml, "space_z = 2024-01-15 10:20:30Z\n"), ts_toml)
		testing.expect(t, strings.contains(ts_toml, "local_dt = 2024-01-05T02:03:04\n"), ts_toml)
		testing.expect(t, strings.contains(ts_toml, "date_only = 2024-01-15\n"), ts_toml)
		testing.expect(t, strings.contains(ts_toml, "exp_date = 2024-01-15\n"), ts_toml)
		testing.expect(t, strings.contains(ts_toml, "exp_dt = 2001-12-15T02:59:43.10-05:00\n"), ts_toml)
		testing.expect(t, strings.contains(ts_toml, "verb_dt = 2001-12-15T02:59:43.10-05:00\n"), ts_toml)

		// -> CBOR (offset datetimes + full dates -> Tag 0 / Tag 1004, 0 dropped facts).
		cbor_src := transmute([]u8)string(
			"relaxed: 2001-12-15 2:59:43.10 -5\n" +
			"short_z: 2001-12-15T2:59:43.1Z\n" +
			"space_z: 2024-01-15 10:20:30Z\n" +
			"date_only: 2024-01-15\n" +
			"exp_date: !!timestamp 2024-01-15\n" +
			"exp_dt: !!timestamp 2001-12-15 2:59:43.10 -5\n",
		)
		cdoc_in, cierr := engine.build(cbor_src, yaml.Spec.Yaml_1_2, opts11)
		testing.expect_value(t, cierr, tape.Error(nil))
		defer tape.destroy(&cdoc_in)
		cbor_bytes, cbor_drop, cbor_err := engine.write(&cdoc_in, cbor.Spec.Cbor)
		testing.expectf(t, cbor_err == nil && (cbor_drop - {.Style}) == {}, "yaml11->cbor: err=%v drop=%v", cbor_err, cbor_drop)
		defer delete(cbor_bytes)
		cbor_doc, cberr := engine.build(cbor_bytes, cbor.Spec.Cbor)
		testing.expect_value(t, cberr, tape.Error(nil))
		defer tape.destroy(&cbor_doc)
		c_rel, _ := tape.member({&cbor_doc, nil}, tape.ROOT, "relaxed")
		cbuf: [64]u8
		c_rel_txt, _ := tape.node_text(&cbor_doc, c_rel, cbuf[:])
		testing.expect_value(t, c_rel_txt, "2001-12-15T02:59:43.10-05:00")

		// Foreign CBOR (Tag 0, Tag 1004) & TOML dates -> YAML 1.1 write bare without `!!timestamp`.
		c2y, c2y_drop, c2y_err := engine.write(&cbor_doc, yaml.Spec.Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		testing.expectf(t, c2y_err == nil && c2y_drop == {}, "cbor->yaml11: err=%v drop=%v out=%q", c2y_err, c2y_drop, string(c2y))
		defer delete(c2y)
		testing.expectf(t, !strings.contains(string(c2y), "!!timestamp"), "cbor->yaml11 emitted redundant tag: %q", string(c2y))
		c2y_doc, c2y_berr := engine.build(c2y, yaml.Spec.Yaml_1_2, opts11)
		testing.expect_value(t, c2y_berr, tape.Error(nil))
		defer tape.destroy(&c2y_doc)
		c2y_rel, _ := tape.member({&c2y_doc, nil}, tape.ROOT, "relaxed")
		c2y_date, _ := tape.member({&c2y_doc, nil}, tape.ROOT, "date_only")
		testing.expect_value(t, tape.date_kind(&c2y_doc, c2y_rel), tape.Date_Kind.Datetime)
		testing.expect_value(t, tape.date_kind(&c2y_doc, c2y_date), tape.Date_Kind.Local_Date)

		// -> MsgPack (offset datetimes including relaxed and verbatim `!<tag:yaml.org,2002:timestamp>` -> ext -1, 0 dropped).
		mp_in_src := transmute([]u8)string(
			"relaxed: 2001-12-15 2:59:43.10 -5\n" +
			"space_z: 2024-01-15 10:20:30Z\n" +
			"verb: !<tag:yaml.org,2002:timestamp> 2001-12-15 2:59:43.10 -5\n",
		)
		mp_in_doc, mierr := engine.build(mp_in_src, yaml.Spec.Yaml_1_2, opts11)
		testing.expect_value(t, mierr, tape.Error(nil))
		defer tape.destroy(&mp_in_doc)
		mp_bytes, mp_drop, mp_err := engine.write(&mp_in_doc, msgpack.Spec.Msgpack)
		testing.expectf(t, mp_err == nil && (mp_drop - {.Style}) == {}, "yaml11->msgpack: err=%v drop=%v", mp_err, mp_drop)
		defer delete(mp_bytes)
		mp_doc, mberr := engine.build(mp_bytes, msgpack.Spec.Msgpack)
		testing.expect_value(t, mberr, tape.Error(nil))
		defer tape.destroy(&mp_doc)
		for k in ([]string{"relaxed", "space_z", "verb"}) {
			idx, p := tape.member({&mp_doc, nil}, tape.ROOT, k)
			testing.expectf(t, p == .Found && tape.date_kind(&mp_doc, idx) == .Datetime, "msgpack.%s not datetime", k)
		}

		// MsgPack -> YAML 1.1 writes bare timestamp without `!!timestamp`, 0 dropped facts.
		m2y, m2y_drop, m2y_err := engine.write(&mp_doc, yaml.Spec.Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		testing.expectf(t, m2y_err == nil && m2y_drop == {}, "msgpack->yaml11: err=%v drop=%v out=%q", m2y_err, m2y_drop, string(m2y))
		defer delete(m2y)
		testing.expectf(t, !strings.contains(string(m2y), "!!timestamp"), "msgpack->yaml11 emitted redundant tag: %q", string(m2y))

		// MsgPack edit accepts `!<tag:yaml.org,2002:timestamp>` tag override.
		mp_base_doc, mpb_err := engine.build(transmute([]u8)string(`{"ts":"2024-01-15T10:20:30Z"}`), json.Spec.Json)
		testing.expect_value(t, mpb_err, tape.Error(nil))
		defer tape.destroy(&mp_base_doc)
		mp_b, _, _ := engine.write(&mp_base_doc, msgpack.Spec.Msgpack)
		defer delete(mp_b)
		mp_ed_doc, _ := engine.build(mp_b, msgpack.Spec.Msgpack)
		defer tape.destroy(&mp_ed_doc)
		mp_ov: edit.Overlay
		testing.expect_value(t, edit.init(&mp_ov, &mp_ed_doc), nil)
		defer edit.destroy(&mp_ov)
		root_h, _ := edit.ensure_root(&mp_ov)
		_, ts_base, ts_ok := edit.lookup_member(&mp_ov, root_h, "ts")
		testing.expect(t, ts_ok)
		ts_h, _ := edit.handle_for_base(&mp_ov, ts_base)
		testing.expect_value(t, edit.set_fact(&mp_ov, ts_h, .Tag, {"!<tag:yaml.org,2002:timestamp>"}), nil)
		ts2_h, ts2_err := edit.insert_member(&mp_ov, root_h, 1, "ts2", edit.val_string("2024-01-15T10:20:30Z"))
		testing.expect_value(t, ts2_err, nil)
		testing.expect_value(t, edit.set_fact(&mp_ov, ts2_h, .Tag, {"tag:yaml.org,2002:timestamp"}), nil)
		mp_new_doc, mp_cres, mp_cerr := msgpack.commit_document(&mp_ov, msgpack.Spec.Msgpack)
		testing.expect_value(t, mp_cerr, nil)
		defer tape.destroy(&mp_new_doc)
		defer edit.destroy_commit_result(&mp_cres)
		mp_ts, _ := tape.member({&mp_new_doc, nil}, tape.ROOT, "ts")
		mp_ts2, _ := tape.member({&mp_new_doc, nil}, tape.ROOT, "ts2")
		testing.expect_value(t, tape.date_kind(&mp_new_doc, mp_ts), tape.Date_Kind.Datetime)
		testing.expect_value(t, tape.date_kind(&mp_new_doc, mp_ts2), tape.Date_Kind.Datetime)
	}

	// `engine.edit_commit` cross-format forwards `yaml_opts` to YAML writer.
	{
		jdoc, jerr := engine.build(transmute([]u8)string(`{"flag":"yes","mode":"0755","ok":true}`), json.Spec.Json)
		testing.expect_value(t, jerr, tape.Error(nil))
		defer tape.destroy(&jdoc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &jdoc), nil)
		defer edit.destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("extra")}, edit.val_string("on"))
		testing.expect_value(t, serr, nil)

		cres, cerr := engine.edit_commit(&ov, yaml.Spec.Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)
		ydoc, yberr := engine.build(cres.bytes, yaml.Spec.Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		testing.expect_value(t, yberr, tape.Error(nil))
		defer tape.destroy(&ydoc)

		for k in ([]string{"flag", "mode", "extra"}) {
			idx, p := tape.member({&ydoc, nil}, tape.ROOT, k)
			testing.expectf(t, p == .Found && ydoc.nodes[idx].kind == .String, "cross-commit YAML 1.1 %s: kind=%v bytes=%q", k, ydoc.nodes[idx].kind, string(cres.bytes))
		}
		ok_n, _ := tape.member({&ydoc, nil}, tape.ROOT, "ok")
		testing.expect_value(t, ydoc.nodes[ok_n].kind, tape.Kind.True)

		// Mismatched `opts.format` is rejected on same-family non-YAML and cross-format YAML targets.
		_, bad_same := engine.edit_commit(&ov, json.Spec.Json, {format = tape.Yaml_Options{dialect = .Failsafe}})
		testing.expect_value(t, bad_same, edit.Error(tape.Bad_Option{"format"}))
		_, bad_cross := engine.edit_commit(&ov, yaml.Spec.Yaml_1_2, {format = tape.Dsv_Options{infer = true}})
		testing.expect_value(t, bad_cross, edit.Error(tape.Bad_Option{"format"}))
	}
}

@(test)
ops_check_schema_html_infer_mismatch_expansion_and_cross_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `engine.check_schema` forwards `xml_opts.infer` to HTML and refuses mismatched format options.
	{
		sc, serr := schema.compile_text(transmute([]u8)string(`{"type":"object","properties":{"html":{"type":"object","properties":{"body":{"type":"object","properties":{"p":{"type":"string"}},"required":["p"]}},"required":["body"]}},"required":["html"]}`), {reader = engine.schema_reader(.Json)})
		testing.expect_value(t, serr.kind, schema.Error_Kind.None)
		defer schema.destroy(sc)

		html_src := transmute([]u8)string(`<!DOCTYPE html><html><body><p>42</p></body></html>`)
		r_no_inf := engine.check_schema(html_src, html.Spec.Html, &sc.plan)
		defer check.result_destroy(&r_no_inf)
		testing.expect_value(t, r_no_inf.valid, true)

		r_inf := engine.check_schema(html_src, html.Spec.Html, &sc.plan, {format = tape.Xml_Options{infer = true}})
		defer check.result_destroy(&r_inf)
		testing.expect_value(t, r_inf.valid, false)

		json_src := transmute([]u8)string(`{}`)
		r_bad_dsv := engine.check_schema(json_src, json.Spec.Json, &sc.plan, {format = tape.Dsv_Options{infer = true}})
		defer check.result_destroy(&r_bad_dsv)
		testing.expect(t, !r_bad_dsv.valid && r_bad_dsv.err.kind == .Bad_Option && r_bad_dsv.err.keyword == "format")

		r_bad_yaml := engine.check_schema(json_src, json.Spec.Json, &sc.plan, {format = tape.Yaml_Options{dialect = .Failsafe}})
		defer check.result_destroy(&r_bad_yaml)
		testing.expect(t, !r_bad_yaml.valid && r_bad_yaml.err.kind == .Bad_Option && r_bad_yaml.err.keyword == "format")

		r_bad_xml := engine.check_schema(json_src, json.Spec.Json, &sc.plan, {format = tape.Xml_Options{infer = true}})
		defer check.result_destroy(&r_bad_xml)
		testing.expect(t, !r_bad_xml.valid && r_bad_xml.err.kind == .Bad_Option && r_bad_xml.err.keyword == "format")

		r_bad_sheet := engine.check_schema(json_src, json.Spec.Json, &sc.plan, {format = tape.Sheet_Options{sheet = "S1"}})
		defer check.result_destroy(&r_bad_sheet)
		testing.expect(t, !r_bad_sheet.valid && r_bad_sheet.err.kind == .Bad_Option && r_bad_sheet.err.keyword == "format")
	}

	// 2. `check_stream` forwards `opts.budget.expansion` into `t_opts.budget.expansion` (tested via YAML alias expansion).
	{
		sc, serr := schema.compile_text(transmute([]u8)string(`{"type":"object"}`), {reader = engine.schema_reader(.Json)})
		testing.expect_value(t, serr.kind, schema.Error_Kind.None)
		defer schema.destroy(sc)

		yaml_alias := transmute([]u8)string("a: &a [1, 2, 3, 4]\nb: [*a, *a, *a, *a]\nc: [*a, *a, *a, *a]\n")
		r_ok := engine.check_schema(yaml_alias, yaml.Spec.Yaml_1_2, &sc.plan, {budget = {expansion = 1024}})
		defer check.result_destroy(&r_ok)
		testing.expect_value(t, r_ok.valid, true)

		r_exc := engine.check_schema(yaml_alias, yaml.Spec.Yaml_1_2, &sc.plan, {budget = {expansion = 16}})
		defer check.result_destroy(&r_exc)
		testing.expect(t, !r_exc.valid && r_exc.err.kind == .Exceeded)
	}

	// 3. Cross-format `edit_commit` honors `budget`.
	{
		jdoc, jerr := engine.build(transmute([]u8)string(`{"a":1,"b":2}`), json.Spec.Json)
		testing.expect_value(t, jerr, tape.Error(nil))
		defer tape.destroy(&jdoc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &jdoc), nil)
		defer edit.destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("c")}, edit.val_int(3))
		testing.expect_value(t, serr, nil)

		tres, terr := engine.edit_commit(&ov, toml.Spec.Toml_1_0)
		testing.expect_value(t, terr, nil)
		defer edit.destroy_commit_result(&tres)
		tdoc, tberr := engine.build(tres.bytes, toml.Spec.Toml_1_0)
		testing.expect_value(t, tberr, tape.Error(nil))
		defer tape.destroy(&tdoc)
		cn, cp := tape.member({&tdoc, nil}, tape.ROOT, "c")
		testing.expect(t, cp == .Found && tdoc.nodes[cn].kind == .Number)

		_, berr := engine.edit_commit(&ov, toml.Spec.Toml_1_0, {budget = {nodes = 1}})
		_, is_exc := berr.(tape.Exceeded)
		testing.expectf(t, is_exc, "expected tape.Exceeded on tight budget, got %v", berr)
	}

	// 4. Cross-format `edit_commit` (YAML -> JSON) forwards `edit_anchors = true`.
	{
		ydoc, yerr := engine.build(transmute([]u8)string("base: &b\n  x: 1\nuse: *b\n"), yaml.Spec.Yaml_1_2)
		testing.expect_value(t, yerr, tape.Error(nil))
		defer tape.destroy(&ydoc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &ydoc), nil)
		defer edit.destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("base"), tape.Name("x")}, edit.val_int(9))
		testing.expect_value(t, serr, nil)

		cres, cerr := engine.edit_commit(&ov, json.Spec.Json, {edit_anchors = true})
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&cres)
		testing.expect_value(t, string(cres.bytes), `{"base":{"x":9},"use":{"x":9}}`)
	}
}

@(test)
ndjson_write_normalizes_indent :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, derr := engine.build(transmute([]u8)string(`[{"a":1},{"b":2}]`), json.Spec.Json)
	defer tape.destroy(&doc)
	testing.expect_value(t, derr, nil)

	wopts := write.Options{framing = .Lines, indent = 2, tab = true}

	text, _, werr := engine.write(&doc, json.Spec.Json, wopts)
	defer delete(text)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, string(text), "[{\"a\":1},{\"b\":2}]\n")

	var_buf: bytes.Buffer
	bytes.buffer_init_allocator(&var_buf, 0, 64)
	defer bytes.buffer_destroy(&var_buf)
	_, wterr := engine.write_to(bytes.buffer_to_stream(&var_buf), &doc, json.Spec.Json, wopts)
	testing.expect_value(t, wterr, nil)
	testing.expect_value(t, bytes.buffer_to_string(&var_buf), "[{\"a\":1},{\"b\":2}]\n")

	Row :: struct {
		a: int,
	}
	rows := []Row{{a = 1}, {a = 2}}
	m_out, merr := engine.marshal(&rows, json.Spec.Json, wopts)
	defer delete(m_out)
	testing.expect_value(t, merr, nil)
	testing.expect_value(t, string(m_out), "[{\"a\":1},{\"a\":2}]\n")

	bytes.buffer_reset(&var_buf)
	mterr := engine.marshal_to(bytes.buffer_to_stream(&var_buf), &rows, json.Spec.Json, wopts)
	testing.expect_value(t, mterr, nil)
	testing.expect_value(t, bytes.buffer_to_string(&var_buf), "[{\"a\":1},{\"a\":2}]\n")
}

@(test)
overlay_xml_repeated_attr_and_value_to_document_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Repeated XML element attribute edit preserves both the new attribute and existing base attributes.
	{
		xsrc := transmute([]u8)string(`<r><e keep="a"><c>1</c></e><e keep="b"><c>2</c></e></r>`)
		xdoc, xerr := xml.build(xsrc, .Xml, {}, context.allocator)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		prog, errs := jq.compile(`(.r.e[1].&id = "3") | [.r.e[1].&id, .r.e[1].&keep, .r.e[1].c]`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		ov_val, _, ost := query.overlay_from_doc(&h, xdoc, doc_owned = false)
		testing.expect_value(t, ost, query.Status.Ok)

		run: jq.Run
		jq.run_init(&run, prog, &h, nil)
		defer jq.run_destroy(&run)

		out_buf := make([dynamic]u8, context.allocator)
		defer delete(out_buf)
		end := jq.run_value(&run, ov_val, proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
			buf := (^[dynamic]u8)(data)
			_ = query.write_json(h, buf, v)
			query.release(h, v)
			return true
		}, &out_buf)
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expect_value(t, string(out_buf[:]), `["3","b","2"]`)
	}

	// 2. `value_to_document` preserves overlay facts (attributes -> XML, comments -> JSON5).
	{
		jsrc := transmute([]u8)string(`{"r":{"a":1}}`)
		jdoc, jerr := json.build(jsrc, .Json, {}, context.allocator)
		testing.expect(t, jerr == nil)
		defer tape.destroy_document(&jdoc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		// Add attribute `.r.&x = "1"` and materialize to XML.
		v_xml, _ := eval_first_overlay(t, &h, jdoc, `.r.&x = "1"`)
		defer query.release(&h, v_xml)

		mat_xml, merr1 := engine.value_to_document(&h, v_xml, false, 0, nil, context.allocator)
		testing.expect(t, merr1 == nil)
		defer tape.destroy_document(&mat_xml)
		xml_bytes, _, xwerr := xml.write(&mat_xml, .Xml, {}, context.allocator)
		testing.expect(t, xwerr == nil)
		defer delete(xml_bytes)
		testing.expect_value(t, string(xml_bytes), `<r x="1"><a>1</a></r>`)

		// Add comment `.r.a.@comment = "hi"` and materialize to JSON5.
		v_j5, _ := eval_first_overlay(t, &h, jdoc, `.r.a.@comment = "hi"`)
		defer query.release(&h, v_j5)

		mat_j5, merr2 := engine.value_to_document(&h, v_j5, false, 0, nil, context.allocator)
		testing.expect(t, merr2 == nil)
		defer tape.destroy_document(&mat_j5)
		j5_bytes, _, jwerr := json.write(&mat_j5, .Json5, {indent = 2}, context.allocator)
		testing.expect(t, jwerr == nil)
		defer delete(j5_bytes)
		testing.expectf(t, strings.contains(string(j5_bytes), "// hi"), "expected JSON5 comment, got %q", string(j5_bytes))
	}
}

@(test)
cbor_integer_key_map_overlay_to_entries_yaml_and_deterministic_cbor :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Right-aligned CBOR key decode for {"": 1, 65535: 2} through overlay (`to_entries` -> YAML and `.` -> CBOR deterministic).
	src := []u8{0xa2, 0x60, 0x01, 0x19, 0xff, 0xff, 0x02}
	cdoc, cerr := cbor.build(src, .Cbor)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. `to_entries` over CBOR overlay -> YAML emits key "65535" and value 2 (never NUL bytes).
	{
		v_ent, _ := eval_first_overlay(t, &h, cdoc, `to_entries`)
		defer query.release(&h, v_ent)

		mat, merr := engine.value_to_document(&h, v_ent, false, 0, nil, context.allocator)
		testing.expect_value(t, merr, nil)
		defer tape.destroy_document(&mat)
		ybytes, _, ywerr := yaml.write(&mat, .Yaml_1_2, {indent = 2}, context.allocator)
		testing.expect_value(t, ywerr, nil)
		defer delete(ybytes)
		ys := string(ybytes)
		testing.expectf(t, !strings.contains_any(ys, "\x00"), "NUL corruption in YAML output: %q", ys)
		testing.expectf(t, strings.contains(ys, "'65535'") && strings.contains(ys, "value: 2"), "unexpected YAML output: %q", ys)
	}

	// 2. Identity `.` over CBOR overlay -> `value_to_document` -> `cbor:deterministic` emits text key "65535" (`65 36 35 35 33 35`), never NULs.
	{
		v_id, _ := eval_first_overlay(t, &h, cdoc, `.`)
		defer query.release(&h, v_id)

		mat, merr := engine.value_to_document(&h, v_id, false, 0, nil, context.allocator)
		testing.expect_value(t, merr, nil)
		defer tape.destroy_document(&mat)
		cbytes, _, cwerr := cbor.write(&mat, .Deterministic, {}, context.allocator)
		testing.expect_value(t, cwerr, nil)
		defer delete(cbytes)
		want := []u8{0xa2, 0x60, 0x01, 0x65, '6', '5', '5', '3', '5', 0x02}
		testing.expectf(t, bytes.equal(cbytes, want), "got % x, want % x", cbytes, want)
		testing.expect_value(t, cbor.validate(cbytes, .Deterministic), nil)
	}
}

@(test)
engine_jcs_format_write_and_validate :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Cross-format `engine.format` with `{jcs = true}`: JSON5 / YAML / TOML / CBOR -> RFC 8785 JCS.
	j5 := transmute([]u8)string(`{b: 1.0, a: "\u007f\/", "\uF000": -0, "\uD800\uDC00": 1e21}`)
	out, _, ferr := engine.format(j5, json.Spec.Json5, json.Spec.Json, {}, {jcs = true}, context.allocator)
	testing.expect_value(t, ferr, nil)
	defer delete(out)
	want := `{"a":"` + "\x7f" + `/","b":1,"` + "\U00010000" + `":1e+21,"` + "\uF000" + `":0}`
	testing.expect_value(t, string(out), want)
	testing.expect_value(t, engine.validate_jcs(out), nil)

	// YAML -> JCS sorts UTF-16 keys and converts floats/ints.
	ym := transmute([]u8)string("z: -0.0\na: 1.0e-7\n")
	yout, _, yerr := engine.format(ym, yaml.Spec.Yaml_1_2, json.Spec.Json, {}, {jcs = true}, context.allocator)
	testing.expect_value(t, yerr, nil)
	defer delete(yout)
	testing.expect_value(t, string(yout), `{"a":1e-7,"z":0}`)
	testing.expect_value(t, engine.validate_jcs(yout), nil)

	// CBOR {"b": 1.0, "a": "ok"} -> JCS.
	cbor_src := []u8{0xa2, 0x61, 'b', 0xf9, 0x3c, 0x00, 0x61, 'a', 0x62, 'o', 'k'}
	cout, _, cerr := engine.format(cbor_src, cbor.Spec.Cbor, json.Spec.Json, {}, {jcs = true}, context.allocator)
	testing.expect_value(t, cerr, nil)
	defer delete(cout)
	testing.expect_value(t, string(cout), `{"a":"ok","b":1}`)
	testing.expect_value(t, engine.validate_jcs(cout), nil)

	// 2. Non-JSON formats reject `{jcs = true}`.
	jdoc, jerr := engine.build(transmute([]u8)string(`{"a":1}`), json.Spec.Json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy_document(&jdoc)
	_, _, bad_yaml := engine.write(&jdoc, yaml.Spec.Yaml_1_2, {jcs = true})
	_, is_bad := bad_yaml.(tape.Bad_Option)
	testing.expect(t, is_bad)

	// 3. Large finite integers canonicalize via ES6 `Number::toString` and pass `validate_jcs`; overflow refuses cleanly.
	pdoc, perr := engine.build(transmute([]u8)string(`[9007199254740993,1000000000000000128,-9223372036854775808,18446744073709551615]`), json.Spec.Json)
	testing.expect_value(t, perr, nil)
	defer tape.destroy_document(&pdoc)
	pout, _, pwerr := engine.write(&pdoc, json.Spec.Json, {jcs = true})
	testing.expect_value(t, pwerr, nil)
	defer delete(pout)
	testing.expect_value(t, string(pout), `[9007199254740992,1000000000000000100,-9223372036854776000,18446744073709552000]`)
	testing.expect_value(t, engine.validate_jcs(pout), nil)

	odoc, oerr := engine.build(transmute([]u8)string(`[1e309]`), json.Spec.Json)
	testing.expect_value(t, oerr, nil)
	defer tape.destroy_document(&odoc)
	_, _, owerr := engine.write(&odoc, json.Spec.Json, {jcs = true})
	oref, is_oref := owerr.(write.Refused)
	testing.expect(t, is_oref)
	testing.expect(t, strings.contains(engine.write_refusal_message(oref, &odoc, json.Spec.Json), "non-finite"))

	// 4. `engine.validate_jcs` rejects uncanonical JSON.
	testing.expect(t, engine.validate_jcs(transmute([]u8)string(`{"b":1,"a":2}`)) != nil)
	testing.expect(t, engine.validate_jcs(transmute([]u8)string(`[-0]`)) != nil)

	// 5. Numeric keys with `NUMBER_KIND` bit 2 (`0b101` binary int in YAML 1.1, `!!float 1.0` Forced_Float) must NOT false-refuse as `SPELLING_LAX`.
	ym_numkeys := transmute([]u8)string("0b101: \"a\"\n!!float 1.0: \"b\"\n")
	ynout, _, ynerr := engine.format(ym_numkeys, yaml.Spec.Yaml_1_2, json.Spec.Json, {format = tape.Yaml_Options{dialect = .Yaml_1_1}}, {jcs = true}, context.allocator)
	testing.expect_value(t, ynerr, nil)
	defer delete(ynout)
	testing.expect_value(t, string(ynout), `{"1.0":"b","5":"a"}`)

	// 6. Duplicate YAML numeric key reports key refusal, not precision loss.
	ym_dup := transmute([]u8)string("1: a\n1: b\n")
	dup_doc, dup_berr := engine.build(ym_dup, yaml.Spec.Yaml_1_2)
	testing.expect_value(t, dup_berr, nil)
	defer tape.destroy_document(&dup_doc)
	_, _, dwerr := engine.write(&dup_doc, json.Spec.Json, {jcs = true})
	dref, is_dref := dwerr.(write.Refused)
	testing.expect(t, is_dref)
	dmsg := engine.write_refusal_message(dref, &dup_doc, json.Spec.Json)
	testing.expect(t, strings.contains(dmsg, "object key"), dmsg)

	// 7. Non-JSON `.Wide` numbers: underscored YAML 1.1 wide number decodes cleanly; unspellable `!!float "1e500"` refuses (never emits 0).
	ym_wide := transmute([]u8)string("w: 1_000_000_000_000_000_000_000\n")
	ywout, _, ywerr := engine.format(ym_wide, yaml.Spec.Yaml_1_2, json.Spec.Json, {format = tape.Yaml_Options{dialect = .Yaml_1_1}}, {jcs = true}, context.allocator)
	testing.expect_value(t, ywerr, nil)
	defer delete(ywout)
	testing.expect_value(t, string(ywout), `{"w":1e+21}`)

	ym_bigfloat := transmute([]u8)string("x: !!float 1e500\n")
	_, _, bf_err := engine.format(ym_bigfloat, yaml.Spec.Yaml_1_2, json.Spec.Json, {}, {jcs = true}, context.allocator)
	bf_we, is_bf_we := bf_err.(write.Error)
	_, bf_ref := bf_we.(write.Refused)
	testing.expect(t, is_bf_we && bf_ref)

	// 8. Lax invalid UTF-8 DSV column header (`SPELLING_LAX`) is refused by JCS.
	bad_csv := []u8{'a', ',', 0xff, '\n', '1', ',', '2', '\n'}
	_, _, csv_err := engine.format(bad_csv, dsv.Spec.Csv, json.Spec.Json, {tolerate = {.Invalid_Utf8}}, {jcs = true}, context.allocator)
	csv_we, is_csv_we := csv_err.(write.Error)
	_, csv_ref := csv_we.(write.Refused)
	testing.expect(t, is_csv_we && csv_ref)
}

@(test)
codec_hooks_ndjson_malformed_record_returns_error :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	v, st := engine.decode_hook(nil, &h, "ndjson", query.text_borrowed("{\"a\":1}\n{bad\n"), {})
	defer query.release(&h, v)
	testing.expect(t, st != .Ok)
}

@(test)
value_doc_facts_and_materialized_bool_markup :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. `value_to_document` preserves `.Formula`, `.Link`, `.Template_Syntax` facts from a base document.
	src_text := "\"hello\"=SUM(A1:A2)https://example.com"
	src_nodes := [1]tape.Node{{lo = 0, n = 7, kind = .String, role = .Value}}
	src_facts := [3]tape.Fact{
		{node = tape.ROOT, kind = .Formula, lo = 7, n = 11},
		{node = tape.ROOT, kind = .Link, lo = 18, n = 19},
		{node = tape.ROOT, kind = .Template_Syntax, value_at = 1},
	}
	src_doc := tape.Document{
		src     = transmute([]u8)src_text,
		nodes   = src_nodes[:],
		format  = json.as(.Json),
		facts   = src_facts[:],
		present = {.Formula, .Link, .Template_Syntax},
	}
	qv, qst := query.document_value(&h, src_doc, owned = false)
	testing.expect_value(t, qst, query.Status.Ok)
	defer query.release(&h, qv)

	doc, derr := engine.value_to_document(&h, qv, allocator = context.allocator)
	testing.expect_value(t, derr, nil)
	defer tape.destroy_document(&doc)
	testing.expect(t, .Formula in doc.present && .Link in doc.present && .Template_Syntax in doc.present)
	f_ok, l_ok := false, false
	for fc in tape.facts_of(&doc, tape.ROOT) {
		body := string(tape.fact_body(&doc, fc))
		#partial switch fc.kind {
		case .Formula: f_ok = body == "=SUM(A1:A2)"
		case .Link:    l_ok = body == "https://example.com"
		}
	}
	testing.expect(t, f_ok && l_ok && tape.template_syntax(&doc, tape.ROOT))

	// 2. Materialized `.True` / `.False` nodes (`t.n == 0`) render as `"true"` / `"false"` in `tape.markup_content`.
	ov_doc, oberr := engine.build(transmute([]u8)string(`<r><a/><b/></r>`), xml.Spec.Xml)
	testing.expect_value(t, oberr, nil)
	defer tape.destroy_document(&ov_doc)
	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &ov_doc), nil)
	defer edit.destroy(&ov)
	xr := tape.Reader{doc = &ov_doc}
	rn, _ := tape.member(xr, tape.ROOT, "r")
	rh, _ := edit.handle_for_base(&ov, rn)
	_, _ = edit.set_member(&ov, rh, "a", edit.val_bool(true))
	_, _ = edit.set_member(&ov, rh, "b", edit.val_bool(false))
	mdoc, merr := edit.materialize_subtree(&ov, rh, rn, {}, context.allocator)
	testing.expect_value(t, merr, nil)
	defer tape.destroy_document(&mdoc)
	mr := tape.Reader{doc = &mdoc}
	an, _ := tape.member(mr, tape.ROOT, "a")
	bn, _ := tape.member(mr, tape.ROOT, "b")
	atxt, amst := tape.markup_content(&mdoc, an, context.allocator)
	btxt, bmst := tape.markup_content(&mdoc, bn, context.allocator)
	defer delete(atxt)
	defer delete(btxt)
	testing.expect(t, amst == .Ok && atxt == "true", atxt)
	testing.expect(t, bmst == .Ok && btxt == "false", btxt)

	// 3. `encode_hook("yaml:stream")` does not duplicate `---` when a YAML chunk already begins with `---` or `%YAML`.
	arr, ast := query.make_array(&h, 2)
	testing.expect_value(t, ast, query.Status.Ok)
	defer query.release(&h, arr)
	o1, _ := query.make_object(&h, 1)
	k1, _ := query.text_value(&h, "a")
	_ = query.object_put(&h, &o1, k1, query.int_value(1))
	_ = query.append_owned(&h, &arr, o1)
	o2, _ := query.make_object(&h, 1)
	k2, _ := query.text_value(&h, "b")
	_ = query.object_put(&h, &o2, k2, query.int_value(2))
	_ = query.append_owned(&h, &arr, o2)
	enc, est := engine.encode_hook(nil, &h, "yaml:stream", arr, {})
	testing.expect_value(t, est, query.Status.Ok)
	defer query.release(&h, enc)
	ys := query.text_of(enc)
	testing.expect(t, !strings.contains(ys, "---\n---"), ys)
	testing.expect(t, strings.contains(ys, "a: 1") && strings.contains(ys, "b: 2"), ys)

	// G226-F01: HCL root refusal message; G250-F01: XML repeated-name RFC 6902 patch value groups duplicates.
	arr_doc, _ := json.build(transmute([]u8)string(`[1]`))
	defer tape.destroy(&arr_doc)
	_, _, hcl_err := hcl.write(&arr_doc, .Hcl)
	testing.expect_value(t, engine.write_refusal_message(hcl_err.(write.Refused), &arr_doc, hcl.Spec.Hcl), "HCL root must be an object")
	xd1, _ := xml.build(transmute([]u8)string(`<r><x>1</x></r>`))
	xd2, _ := xml.build(transmute([]u8)string(`<r><x>1</x><y>a</y><y>b</y></r>`))
	defer tape.destroy(&xd1)
	defer tape.destroy(&xd2)
	patch, _ := diff.diff_to_patch(&xd1, &xd2, {})
	defer diff.destroy_patch(&patch)
	pjson, _, _, pok := engine.write_rfc6902_patch_json(&patch, {}, context.allocator)
	defer delete(pjson)
	testing.expect(t, pok && strings.contains(string(pjson), `["a","b"]`), string(pjson))
}
