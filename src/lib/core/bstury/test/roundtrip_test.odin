package bstury_test

import "core:bytes"
import "core:testing"
import "stury:engine"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:formats/sheet"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lib/core/bstury"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import "stury:lib/query"
import testkit "stury:testkit/util"

@(private = "file")
roundtrip_check_json :: proc(t: ^testing.T, doc: ^tape.Document, save_opts := bstury.Save_Options{}, loc := #caller_location) {
	want_json, _, werr1 := json.write(doc)
	testing.expect_value(t, werr1, write.Error(nil), loc = loc)
	defer delete(want_json)

	blob, serr := bstury.save_document(doc, save_opts)
	testing.expect_value(t, serr.kind, bstury.Error_Kind.None, loc = loc)
	defer delete(blob)

	// Verify BOTH owned (`borrow = false`) and zero-copy borrowed (`borrow = true`) loads!
	for borrow in ([2]bool{false, true}) {
		loaded, lerr := bstury.load_document(blob, {borrow = borrow})
		testing.expect_value(t, lerr.kind, bstury.Error_Kind.None, loc = loc)
		defer bstury.destroy(&loaded)

		got_json, _, werr2 := json.write(&loaded.document)
		testing.expect_value(t, werr2, write.Error(nil), loc = loc)
		defer delete(got_json)

		testing.expect_value(t, string(got_json), string(want_json), loc = loc)
	}
}

@(test)
roundtrip_json_jsonc_json5_and_exact_numbers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// JSON with wide integer, negative ints, u64 max, f32/f64, unicode escapes, nested containers.
	// Canonical UTF-8 strings decode `\u00e9 \u2603` to `é ☃` and binary numbers preserve exact i32/i64/u64/f32/f64 + wide ints.
	src := `{"i32":-42,"i64":-9007199254740993,"u64":18446744073709551615,"f32":1.5,"f64":3.141592653589793,"wide":123456789012345678901234567890,"s":"hello \"world\" é ☃","empty":"","b":[true,false,null],"nested":{"a":[1,2,3],"b":{}}}`
	doc, berr := json.build(transmute([]u8)src)
	testing.expect_value(t, berr, tape.Error(nil))
	defer tape.destroy(&doc)

	roundtrip_check_json(t, &doc, {})
	roundtrip_check_json(t, &doc, {compression = .Zstd})
	roundtrip_check_json(t, &doc, {exact_numbers = true})

	// Exact-number preservation + JCS canonical JSON output with BINARY_NUM_TEXT.
	exact_src := `{"price":10.50,"wide":999999999999999999999999999999}`
	edoc, eerr := json.build(transmute([]u8)exact_src)
	testing.expect_value(t, eerr, tape.Error(nil))
	defer tape.destroy(&edoc)
	want_jcs, _, _ := json.write(&edoc, .Json, {jcs = true})
	defer delete(want_jcs)
	eblob, eserr := bstury.save_document(&edoc, {exact_numbers = true, preserve_source = true})
	testing.expect_value(t, eserr.kind, bstury.Error_Kind.None)
	defer delete(eblob)
	eloaded, elerr := bstury.load_document(eblob)
	testing.expect_value(t, elerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&eloaded)
	testing.expect_value(t, string(eloaded.raw_source), exact_src)
	// Exact spelling `10.50` is preserved verbatim in non-JCS JSON!
	exact_out, _, _ := json.write(&eloaded.document)
	defer delete(exact_out)
	testing.expect_value(t, string(exact_out), exact_src)
	// JCS output matches original document's JCS output byte-for-byte!
	jcs_out, _, jcs_err := json.write(&eloaded.document, .Json, {jcs = true})
	testing.expect_value(t, jcs_err, write.Error(nil))
	defer delete(jcs_out)
	testing.expect_value(t, string(jcs_out), string(want_jcs))

	// JSONC with comments preserved across bstury -> jsonc write.
	jsonc_src := "// head comment\n{\"a\": 1 /* inline */}\n"
	cdoc, cerr := json.build(transmute([]u8)jsonc_src, .Jsonc)
	testing.expect_value(t, cerr, tape.Error(nil))
	defer tape.destroy(&cdoc)
	want_c, _, _ := json.write(&cdoc, .Jsonc)
	defer delete(want_c)
	cblob, cserr := bstury.save_document(&cdoc)
	testing.expect_value(t, cserr.kind, bstury.Error_Kind.None)
	defer delete(cblob)
	cloaded, clerr := bstury.load_document(cblob)
	testing.expect_value(t, clerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&cloaded)
	got_c, _, _ := json.write(&cloaded.document, .Jsonc)
	defer delete(got_c)
	testing.expect_value(t, string(got_c), string(want_c))

	// JSON5 with non-finite floats & hex ints: verify semantic round-trip via re-parse (and style preservation when requested).
	j5_src := `{inf: Infinity, ninf: -Infinity, nan: NaN, hex: 0x2a}`
	j5doc, j5err := json.build(transmute([]u8)j5_src, .Json5)
	testing.expect_value(t, j5err, tape.Error(nil))
	defer tape.destroy(&j5doc)
	j5blob, _ := bstury.save_document(&j5doc)
	defer delete(j5blob)
	j5loaded, j5lerr := bstury.load_document(j5blob)
	testing.expect_value(t, j5lerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&j5loaded)
	got_j5, _, _ := json.write(&j5loaded.document, .Json5)
	defer delete(got_j5)
	testing.expect_value(t, string(got_j5), `{"inf":Infinity,"ninf":-Infinity,"nan":NaN,"hex":42}`)
}

@(test)
roundtrip_yaml_typed_keys_tags_anchors_comments_styles :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// YAML 1.1 preserves unquoted typed timestamps (`dt: 2026-04-01`), tags, anchors, aliases, comments, styles, and typed keys!
	yaml_src := "# top comment\nbase: &b\n  k: 'quoted'\n  dt: 2026-04-01\ntagged: !custom hello\nref: *b\ntyped:\n  true: yes_val\n  null: null_val\n  42: num_val\n"
	y11_opts := tape.Yaml_Options{dialect = .Yaml_1_1}
	doc, berr := yaml.build(transmute([]u8)yaml_src, .Yaml_1_2, {format = y11_opts})
	testing.expect_value(t, berr, tape.Error(nil))
	defer tape.destroy(&doc)

	want_yaml, _, werr1 := yaml.write(&doc, .Yaml_1_2, {format = y11_opts})
	testing.expect_value(t, werr1, write.Error(nil))
	defer delete(want_yaml)

	blob, serr := bstury.save_document(&doc, {preserve_styles = true, compression = .Zstd})
	testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
	defer delete(blob)

	loaded, lerr := bstury.load_document(blob)
	testing.expect_value(t, lerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&loaded)
	testing.expect(t, .Dates in loaded.document.flags)

	got_yaml, _, werr2 := yaml.write(&loaded.document, .Yaml_1_2, {format = y11_opts})
	testing.expect_value(t, werr2, write.Error(nil))
	defer delete(got_yaml)

	testing.expect_value(t, string(got_yaml), string(want_yaml))
}

@(test)
roundtrip_toml_dates_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)

	toml_src := "# config\ntitle = \"stury\"\ncreated = 2026-04-01T12:30:00Z\nday = 2026-04-01\nclock = 09:15:00\n[server]\nport = 8080\n"
	doc, berr := toml.build(transmute([]u8)toml_src, .Toml_1_1)
	testing.expect_value(t, berr, tape.Error(nil))
	defer tape.destroy(&doc)

	want_toml, _, werr1 := toml.write(&doc, .Toml_1_1)
	testing.expect_value(t, werr1, write.Error(nil))
	defer delete(want_toml)

	blob, serr := bstury.save_document(&doc)
	testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
	defer delete(blob)

	loaded, lerr := bstury.load_document(blob)
	testing.expect_value(t, lerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&loaded)

	got_toml, _, werr2 := toml.write(&loaded.document, .Toml_1_1)
	testing.expect_value(t, werr2, write.Error(nil))
	defer delete(got_toml)
	testing.expect_value(t, string(got_toml), string(want_toml))
	testing.expect(t, .Dates in loaded.document.flags)
}

@(test)
roundtrip_xml_and_html_namespaces_attrs_mixed :: proc(t: ^testing.T) {
	testkit.deadline(t)

	xml_src := `<?xml version="1.0" encoding="UTF-8"?><!-- top --><root xmlns="urn:default" xmlns:a="urn:alpha" attr="x &quot;y&quot;"><a:item id="1">hello <b>world</b>!</a:item><?pi data?></root>`
	xdoc, xerr := xml.build(transmute([]u8)xml_src, .Xml)
	testing.expect_value(t, xerr, tape.Error(nil))
	defer tape.destroy(&xdoc)

	want_xml, _, xwerr1 := xml.write(&xdoc, .Xml)
	testing.expect_value(t, xwerr1, write.Error(nil))
	defer delete(want_xml)

	xblob, xserr := bstury.save_document(&xdoc, {compression = .Zstd})
	testing.expect_value(t, xserr.kind, bstury.Error_Kind.None)
	defer delete(xblob)

	xloaded, xlerr := bstury.load_document(xblob)
	testing.expect_value(t, xlerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&xloaded)

	got_xml, _, xwerr2 := xml.write(&xloaded.document, .Xml)
	testing.expect_value(t, xwerr2, write.Error(nil))
	defer delete(got_xml)
	testing.expect_value(t, string(got_xml), string(want_xml))

	// Verify live `tape.namespace` lookup works on the loaded document!
	root_val, rp := tape.member(tape.Reader{doc = &xloaded.document}, tape.ROOT, "root")
	testing.expect_value(t, rp, tape.Presence.Found)
	item_val, ip := tape.member(tape.Reader{doc = &xloaded.document}, root_val, "a:item")
	testing.expect_value(t, ip, tape.Presence.Found)
	ns_uri, ns_p := tape.namespace(&xloaded.document, item_val)
	testing.expect_value(t, ns_p, tape.Presence.Found)
	testing.expect_value(t, ns_uri, "urn:alpha")

	// HTML with boolean attribute & entities.
	html_src := `<!DOCTYPE html><html><body><input disabled type="text" value="a &amp; b"><p>hi <em>there</em></p></body></html>`
	hdoc, herr := html.build(transmute([]u8)html_src, .Html)
	testing.expect_value(t, herr, tape.Error(nil))
	defer tape.destroy(&hdoc)

	want_html, _, hwerr1 := html.write(&hdoc, .Html)
	testing.expect_value(t, hwerr1, write.Error(nil))
	defer delete(want_html)

	hblob, hserr := bstury.save_document(&hdoc)
	testing.expect_value(t, hserr.kind, bstury.Error_Kind.None)
	defer delete(hblob)

	hloaded, hlerr := bstury.load_document(hblob)
	testing.expect_value(t, hlerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&hloaded)

	got_html, _, hwerr2 := html.write(&hloaded.document, .Html)
	testing.expect_value(t, hwerr2, write.Error(nil))
	defer delete(got_html)
	testing.expect_value(t, string(got_html), string(want_html))
	testing.expect(t, .Fold_Css in hloaded.document.format.caps)
	testing.expect_value(t, hloaded.document.format.dups, tape.Duplicates.Group)
}

@(test)
roundtrip_dsv_tabular_columnar_and_ragged :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Uniform CSV exercising every columnar encoding: all-null, bool, i32, i64, f32, f64, dict-str, high-card str, mixed int+float.
	csv_src := "empty_col,flag,i32,i64,f32,f64,cat,uniq,mix\n,true,1,-9007199254740993,1.5,3.141592653589793,alpha,u_0001,1\n,false,-2,9007199254740993,2.25,2.718281828459045,beta,u_0002,2.5\n,,3,42,,1.4142135623730951,alpha,u_0003,3\n,true,4,0,0.5,,beta,u_0004,\"txt\"\n"
	doc, berr := dsv.build(transmute([]u8)csv_src, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, berr, tape.Error(nil))
	defer tape.destroy(&doc)

	roundtrip_check_json(t, &doc, {})
	roundtrip_check_json(t, &doc, {compression = .Zstd})

	// Verify loaded uniform table preserves `Tabular_Ext` (columnar wire path) and `dsv.write` matches!
	blob, serr := bstury.save_document(&doc)
	testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
	defer delete(blob)
	info, perr := bstury.peek(blob)
	testing.expect_value(t, perr.kind, bstury.Error_Kind.None)
	testing.expect_value(t, info.doc_count, u32(1))

	loaded, lerr := bstury.load_document(blob)
	testing.expect_value(t, lerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&loaded)
	testing.expect(t, loaded.meta.is_tabular)
	testing.expect(t, loaded.document.ext != nil)

	// Verify CSV output re-parses to identical JSON (canonical unquoted `txt` == `"txt"`).
	got_csv, _, cw2 := dsv.write(&loaded.document, .Csv)
	testing.expect_value(t, cw2, write.Error(nil))
	defer delete(got_csv)
	reparsed, rperr := dsv.build(got_csv, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, rperr, tape.Error(nil))
	defer tape.destroy(&reparsed)
	want_j, _, _ := json.write(&doc)
	defer delete(want_j)
	got_j, _, _ := json.write(&reparsed)
	defer delete(got_j)
	testing.expect_value(t, string(got_j), string(want_j))

	// Ragged CSV (triggers tree fallback with SPELLING_PLACED column keys + Tabular_Ext materialization).
	ragged_src := "a,b\n1,2,extra3\n4\n"
	rdoc, rerr := dsv.build(transmute([]u8)ragged_src, .Csv, {tolerate = {.Ragged}})
	testing.expect_value(t, rerr, tape.Error(nil))
	defer tape.destroy(&rdoc)
	roundtrip_check_json(t, &rdoc, {})
}

@(test)
roundtrip_cbor_msgpack_arrow_parquet_sheet_configs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. CBOR (tags, bytes, int map keys): map { 1: h'DEADBEEF', "tag": 1(1700000000) }
	cbor_raw := [?]u8{0xA2, 0x01, 0x44, 0xDE, 0xAD, 0xBE, 0xEF, 0x63, 't', 'a', 'g', 0xC1, 0x1A, 0x65, 0x53, 0xF1, 0x00}
	cdoc, cerr := cbor.build(cbor_raw[:], .Cbor)
	testing.expect_value(t, cerr, tape.Error(nil))
	defer tape.destroy(&cdoc)
	want_cbor, _, cwerr1 := cbor.write(&cdoc, .Cbor)
	testing.expect_value(t, cwerr1, write.Error(nil))
	defer delete(want_cbor)
	cblob, cserr := bstury.save_document(&cdoc)
	testing.expect_value(t, cserr.kind, bstury.Error_Kind.None)
	defer delete(cblob)
	cloaded, clerr := bstury.load_document(cblob)
	testing.expect_value(t, clerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&cloaded)
	got_cbor, _, cwerr2 := cbor.write(&cloaded.document, .Cbor)
	testing.expect_value(t, cwerr2, write.Error(nil))
	defer delete(got_cbor)
	testing.expectf(t, bytes.equal(got_cbor, want_cbor), "got_cbor=%x want_cbor=%x", got_cbor, want_cbor)

	// 2. MessagePack roundtrip with native bytes.
	mp_bytes, _, mpwerr := msgpack.write(&cloaded.document, .Msgpack)
	testing.expect_value(t, mpwerr, write.Error(nil))
	defer delete(mp_bytes)
	mpdoc, mperr := msgpack.build(mp_bytes, .Msgpack)
	testing.expect_value(t, mperr, tape.Error(nil))
	defer tape.destroy(&mpdoc)
	mp_blob, mpserr := bstury.save_document(&mpdoc)
	testing.expect_value(t, mpserr.kind, bstury.Error_Kind.None)
	defer delete(mp_blob)
	mploaded, mplerr := bstury.load_document(mp_blob)
	testing.expect_value(t, mplerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&mploaded)
	mp_out, _, mpwerr2 := msgpack.write(&mploaded.document, .Msgpack)
	testing.expect_value(t, mpwerr2, write.Error(nil))
	defer delete(mp_out)
	testing.expect(t, bytes.equal(mp_out, mp_bytes))

	// 3. Nested Arrow & Parquet (list + struct columns!).
	nested_json := `[{"id":1,"tags":["a","b"],"meta":{"ok":true,"score":9.5}},{"id":2,"tags":[],"meta":{"ok":false,"score":null}}]`
	ndoc, nerr := json.build(transmute([]u8)nested_json)
	testing.expect_value(t, nerr, tape.Error(nil))
	defer tape.destroy(&ndoc)

	arw_bytes, _, awerr := arrow.write(&ndoc)
	testing.expect_value(t, awerr, write.Error(nil))
	defer delete(arw_bytes)
	adoc, aerr := arrow.build(arw_bytes)
	testing.expect_value(t, aerr, tape.Error(nil))
	defer tape.destroy(&adoc)
	roundtrip_check_json(t, &adoc, {compression = .Zstd})

	// Parquet (nested!) roundtrip.
	pq_bytes, _, pwerr := parquet.write(&ndoc)
	testing.expect_value(t, pwerr, write.Error(nil))
	defer delete(pq_bytes)
	pqdoc, pqerr := parquet.build(pq_bytes)
	testing.expect_value(t, pqerr, tape.Error(nil))
	defer tape.destroy(&pqdoc)
	roundtrip_check_json(t, &pqdoc, {compression = .Zstd})

	// 4. XLSX sheet roundtrip (both compact default and `preserve_archive = true`).
	flat_json := `[{"name":"Alice","age":30},{"name":"Bob","age":25}]`
	fdoc, ferr := json.build(transmute([]u8)flat_json)
	testing.expect_value(t, ferr, tape.Error(nil))
	defer tape.destroy(&fdoc)
	xlsx_bytes, _, xwerr := sheet.write(&fdoc, .Xlsx)
	testing.expect_value(t, xwerr, write.Error(nil))
	defer delete(xlsx_bytes)
	sdoc, sherr := sheet.build(xlsx_bytes, .Xlsx)
	testing.expect_value(t, sherr, tape.Error(nil))
	defer tape.destroy(&sdoc)
	roundtrip_check_json(t, &sdoc, {})
	roundtrip_check_json(t, &sdoc, {preserve_archive = true})

	// 5. Config formats: HCL, INI, Dotenv.
	hcl_src := "# hcl\nresource \"aws_s3\" \"bucket\" {\n  name = \"demo-${var.env}\"\n}\n"
	hcldoc, hclerr := hcl.build(transmute([]u8)hcl_src, .Hcl)
	testing.expect_value(t, hclerr, tape.Error(nil))
	defer tape.destroy(&hcldoc)
	roundtrip_check_json(t, &hcldoc, {})

	ini_src := "; ini\n[db]\nhost = localhost\nport = 5432\n"
	inidoc, inierr := ini.build(transmute([]u8)ini_src, .Ini)
	testing.expect_value(t, inierr, tape.Error(nil))
	defer tape.destroy(&inidoc)
	roundtrip_check_json(t, &inidoc, {})

	env_src := "# env\nexport FOO=\"bar\"\nBAZ=42\n"
	envdoc, enverr := dotenv.build(transmute([]u8)env_src, .Dotenv)
	testing.expect_value(t, enverr, tape.Error(nil))
	defer tape.destroy(&envdoc)
	roundtrip_check_json(t, &envdoc, {})
}

@(test)
roundtrip_synthetic_format0_and_multidoc_stream :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `engine.value_to_document` (`format_id == 0` synthetic doc from query evaluation).
	cbor_raw := [?]u8{0xA2, 0x61, 'k', 0x07, 0x61, 'b', 0x43, 0x01, 0x02, 0x03}
	bdoc, berr0 := cbor.build(cbor_raw[:], .Cbor)
	testing.expect_value(t, berr0, tape.Error(nil))
	defer tape.destroy(&bdoc)

	heap: query.Heap
	query.heap_init(&heap, context.allocator)
	defer query.heap_destroy(&heap)
	qv, qst := query.document_value(&heap, bdoc, owned = false)
	testing.expect_value(t, qst, query.Status.Ok)
	defer query.release(&heap, qv)

	vdoc, verr := engine.value_to_document(&heap, qv, preserve_bytes = true)
	testing.expect_value(t, verr, write.Error(nil))
	defer tape.destroy(&vdoc)
	roundtrip_check_json(t, &vdoc, {})

	// 2. `edit.materialize_subtree` (`format_id == 0` edited document).
	base_doc, berr := json.build(transmute([]u8)string(`{"a":1,"b":[2,3]}`))
	testing.expect_value(t, berr, tape.Error(nil))
	defer tape.destroy(&base_doc)
	ov: edit.Overlay
	testing.expect(t, edit.init(&ov, &base_doc, context.allocator) == nil)
	defer edit.destroy(&ov)
	rh, _ := edit.ensure_root(&ov)
	edoc, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {}, context.allocator)
	testing.expect(t, merr == nil)
	defer tape.destroy(&edoc)
	roundtrip_check_json(t, &edoc, {})

	// 3. Multi-document stream: save 3 heterogeneous docs (JSON, CSV table, YAML), peek, O(1) random access, load_documents.
	d0, _ := json.build(transmute([]u8)string(`{"doc":0}`))
	defer tape.destroy(&d0)
	d1, _ := dsv.build(transmute([]u8)string("x,y\n1,2\n3,4\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy(&d1)
	d2, _ := yaml.build(transmute([]u8)string("flag: true\nname: third\n"))
	defer tape.destroy(&d2)

	docs := [?]tape.Document{d0, d1, d2}
	stream_blob, sserr := bstury.save_documents(docs[:], {compression = .Zstd, origin_framing = .Lines})
	testing.expect_value(t, sserr.kind, bstury.Error_Kind.None)
	defer delete(stream_blob)

	info, perr := bstury.peek(stream_blob)
	testing.expect_value(t, perr.kind, bstury.Error_Kind.None)
	testing.expect_value(t, info.doc_count, u32(3))
	testing.expect_value(t, info.origin_framing, bstury.Framing.Lines)

	// O(1) random access to doc index 1 (tabular) and doc index 2.
	one, o1err := bstury.load_document_at(stream_blob, 1)
	testing.expect_value(t, o1err.kind, bstury.Error_Kind.None)
	defer bstury.destroy_loaded(&one)
	testing.expect(t, one.meta.is_tabular)
	one_json, _, _ := json.write(&one.document)
	defer delete(one_json)
	testing.expect_value(t, string(one_json), `[{"x":1,"y":2},{"x":3,"y":4}]`)

	// Load all documents in one call.
	all, aerr := bstury.load_documents(stream_blob)
	testing.expect_value(t, aerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy(&all)
	testing.expect_value(t, len(all.docs), 3)
	j2, _, _ := json.write(&all.docs[2].document)
	defer delete(j2)
	testing.expect_value(t, string(j2), `{"flag":true,"name":"third"}`)
}

@(test)
roundtrip_edge_cases_zero_row_tiled_held_and_yaml_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. 0-row CSV table preserves column headers and `Tabular_Ext`.
	empty_csv := "alpha,beta,gamma\n"
	zdoc, zerr := dsv.build(transmute([]u8)empty_csv, .Csv)
	testing.expect_value(t, zerr, tape.Error(nil))
	defer tape.destroy(&zdoc)
	zblob, zserr := bstury.save_document(&zdoc)
	testing.expect_value(t, zserr.kind, bstury.Error_Kind.None)
	defer delete(zblob)
	zloaded, zlerr := bstury.load_document(zblob, {borrow = true})
	testing.expect_value(t, zlerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy(&zloaded)
	testing.expect(t, zloaded.meta.is_tabular)
	testing.expect(t, zloaded.document.ext != nil)
	got_empty_csv, _, ecw := dsv.write(&zloaded.document, .Csv)
	testing.expect_value(t, ecw, write.Error(nil))
	defer delete(got_empty_csv)
	testing.expect_value(t, string(got_empty_csv), empty_csv)

	// 2. Multi-tile table (2500 rows > TAB_CHUNK_ROWS=1024) with mixed numeric widening (i32 -> i64, f32 -> f64),
	// dict strings, unique strings, and nulls — verifies both raw + zstd + borrowed loads.
	big_buf := make([dynamic]u8, 0, 128 * 1024)
	defer delete(big_buf)
	append(&big_buf, "id,val,cat,uniq\n")
	for r in 0 ..< 2500 {
		// Row 2000 widens id from i32 to i64 and val from f32 (1.5) to f64 (3.141592653589793).
		if r == 2000 {
			append(&big_buf, "9007199254740993,3.141592653589793,cat_a,u_2000\n")
		} else if r % 100 == 0 {
			append(&big_buf, "1,,cat_b,u_null\n")
		} else {
			append(&big_buf, "42,1.5,cat_a,u_item_val\n")
		}
	}
	bdoc, berr := dsv.build(big_buf[:], .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, berr, tape.Error(nil))
	defer tape.destroy(&bdoc)
	roundtrip_check_json(t, &bdoc, {})
	roundtrip_check_json(t, &bdoc, {compression = .Zstd})

	// 3. YAML edge cases: empty single-quoted key `''` (must NOT become `#text`), >48-byte numeric key, non-finite float keys.
	yedge := "'': empty_k\n1234567890123456789012345678901234567890123456789012345: big_k\n.nan: nan_v\n.inf: inf_v\n"
	ydoc, yerr := yaml.build(transmute([]u8)yedge, .Yaml_1_2)
	testing.expect_value(t, yerr, tape.Error(nil))
	defer tape.destroy(&ydoc)
	yblob, yserr := bstury.save_document(&ydoc, {preserve_styles = true})
	testing.expect_value(t, yserr.kind, bstury.Error_Kind.None)
	defer delete(yblob)
	yloaded, ylerr := bstury.load_document(yblob, {borrow = true})
	testing.expect_value(t, ylerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy(&yloaded)
	v_empty, p_empty := tape.member(tape.Reader{doc = &yloaded.document}, tape.ROOT, "")
	testing.expect_value(t, p_empty, tape.Presence.Found)
	testing.expect_value(t, string(tape.span_bytes(&yloaded.document, yloaded.document.nodes[v_empty].lo, yloaded.document.nodes[v_empty].n)), "empty_k")
	v_big, p_big := tape.member(tape.Reader{doc = &yloaded.document}, tape.ROOT, "1234567890123456789012345678901234567890123456789012345")
	testing.expect_value(t, p_big, tape.Presence.Found)
	testing.expect_value(t, string(tape.span_bytes(&yloaded.document, yloaded.document.nodes[v_big].lo, yloaded.document.nodes[v_big].n)), "big_k")

	// 4. `.Held` document (with shifted source offsets in `ext.held`): unescaped strings/keys must survive intact!
	held_src := `{"hello":"world","nested":[1,"two",true]}`
	hdoc, herr := json.build(transmute([]u8)held_src)
	testing.expect_value(t, herr, tape.Error(nil))
	defer tape.destroy(&hdoc)
	held_spans := [1]tape.Held_Span{{lo = 1000, at = 0}}
	hext, heerr := tape.ext_make({held = held_spans[:]}, context.allocator)
	testing.expect(t, heerr == nil)
	hdoc.ext = hext
	hdoc.flags += {.Held}
	for &nd in hdoc.nodes {
		if nd.n > 0 && nd.kind < .Array {
			nd.lo += 1000
		}
	}
	roundtrip_check_json(t, &hdoc, {})
}

@(test)
roundtrip_all_formats_native_and_query_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. >= 8-column table `Tabular_Ext.seed` parity: `tape.member` MUST find every column on owned & borrowed loads.
	wide_csv := "c0,c1,c2,c3,c4,c5,c6,c7,c8,c9\n10,11,12,13,14,15,16,17,18,19\n"
	wdoc, werr := dsv.build(transmute([]u8)wide_csv, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, werr, tape.Error(nil))
	defer tape.destroy(&wdoc)
	wblob, wserr := bstury.save_document(&wdoc)
	testing.expect_value(t, wserr.kind, bstury.Error_Kind.None)
	defer delete(wblob)
	col_names := [10]string{"c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8", "c9"}
	for borrow in ([2]bool{false, true}) {
		wld, wlerr := bstury.load_document(wblob, {borrow = borrow})
		testing.expect_value(t, wlerr.kind, bstury.Error_Kind.None)
		defer bstury.destroy(&wld)
		row0, rp := tape.element(tape.Reader{doc = &wld.document}, tape.ROOT, 0)
		testing.expect_value(t, rp, tape.Presence.Found)
		for cn, ci in col_names {
			cell, cp := tape.member(tape.Reader{doc = &wld.document}, row0, cn)
			testing.expectf(t, cp == .Found, "borrow=%v col=%s missing", borrow, cn)
			num, nok := tape.node_number(&wld.document, cell)
			testing.expect(t, nok && num.kind == .Int && i64(num.bits) == i64(10 + ci))
		}
	}

	// 2. TSV -> bstury -> CSV resets delimiter to `,`; headerless/ragged DSV preserves Tabular_Meta options & dups.
	tsv_src := "a\tb\n1\t2\n"
	tdoc, terr := dsv.build(transmute([]u8)tsv_src, .Tsv)
	testing.expect_value(t, terr, tape.Error(nil))
	defer tape.destroy(&tdoc)
	tblob, _ := bstury.save_document(&tdoc)
	defer delete(tblob)
	tld, _ := bstury.load_document(tblob)
	defer bstury.destroy(&tld)
	tsv_as_csv, _, tcerr := dsv.write(&tld.document, .Csv)
	testing.expect_value(t, tcerr, write.Error(nil))
	defer delete(tsv_as_csv)
	testing.expect_value(t, string(tsv_as_csv), "a,b\n1,2\n")

	rag_src := "# hdr\na;b\n1;2;3\n"
	rag_opts := tape.Options{dups = .First, tolerate = {.Ragged}, format = tape.Dsv_Options{delimiter = ';', comment = '#'}}
	rdoc, rerr := dsv.build(transmute([]u8)rag_src, .Csv, rag_opts)
	testing.expect_value(t, rerr, tape.Error(nil))
	defer tape.destroy(&rdoc)
	rblob, _ := bstury.save_document(&rdoc)
	defer delete(rblob)
	rld, _ := bstury.load_document(rblob)
	defer bstury.destroy(&rld)
	testing.expect(t, rld.document.ext != nil)
	if rext, ok := rld.document.ext.format.(tape.Tabular_Ext); ok {
		testing.expect_value(t, rext.options.delimiter, u8(';'))
		testing.expect_value(t, rext.options.comment, u8('#'))
		testing.expect_value(t, rext.dups, tape.Duplicates.First)
	} else {
		testing.expect(t, false, "expected Tabular_Ext metadata on ragged fallback")
	}

	// 3. XML repeated sibling grouping (`.Group`) & attribute-less `.Namespace` presence.
	xml_grp := `<root><a>1</a><a>2</a></root>`
	xgdoc, xgerr := xml.build(transmute([]u8)xml_grp, .Xml)
	testing.expect_value(t, xgerr, tape.Error(nil))
	defer tape.destroy(&xgdoc)
	want_xg_json, _, _ := json.write(&xgdoc)
	defer delete(want_xg_json)
	xgblob, _ := bstury.save_document(&xgdoc)
	defer delete(xgblob)
	xgld, _ := bstury.load_document(xgblob)
	defer bstury.destroy(&xgld)
	testing.expect_value(t, xgld.document.format.dups, tape.Duplicates.Group)
	testing.expect(t, .Namespace in xgld.document.present)
	got_xg_json, _, _ := json.write(&xgld.document)
	defer delete(got_xg_json)
	testing.expect_value(t, string(got_xg_json), string(want_xg_json))

	// 4. YAML typed keys (`true`, `false`, `null`, `!!binary`) match BOTH `yaml.write` AND `json.write`!
	yk_src := "true: yes_v\nfalse: no_v\nnull: nil_v\n!!binary AQID: bin_v\n"
	ykdoc, ykerr := yaml.build(transmute([]u8)yk_src, .Yaml_1_2)
	testing.expect_value(t, ykerr, tape.Error(nil))
	defer tape.destroy(&ykdoc)
	want_yk_json, _, _ := json.write(&ykdoc)
	defer delete(want_yk_json)
	want_yk_yaml, _, _ := yaml.write(&ykdoc, .Yaml_1_2)
	defer delete(want_yk_yaml)
	ykblob, _ := bstury.save_document(&ykdoc, {preserve_styles = true})
	defer delete(ykblob)
	ykld, _ := bstury.load_document(ykblob)
	defer bstury.destroy(&ykld)
	got_yk_json, _, _ := json.write(&ykld.document)
	defer delete(got_yk_json)
	got_yk_yaml, _, _ := yaml.write(&ykld.document, .Yaml_1_2)
	defer delete(got_yk_yaml)
	testing.expect_value(t, string(got_yk_json), string(want_yk_json))
	testing.expect_value(t, string(got_yk_yaml), string(want_yk_yaml))

	// 5. CBOR `.Bytes` map keys + >64-bit bignum tags (2 & 3) with zero dropped facts.
	cbor_bytes_and_bn := [?]u8{
		0xA3,
		0x44, 0xDE, 0xAD, 0xBE, 0xEF, 0x01, // h'DEADBEEF': 1
		0x62, 'b', 'p', 0xC2, 0x49, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, // "bp": 2(2^64)
		0x62, 'b', 'n', 0xC3, 0x49, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, // "bn": 3(-2^64 - 1)
	}
	cbdoc, cberr := cbor.build(cbor_bytes_and_bn[:], .Cbor)
	testing.expect_value(t, cberr, tape.Error(nil))
	defer tape.destroy(&cbdoc)
	want_cb, _, _ := cbor.write(&cbdoc, .Cbor)
	defer delete(want_cb)
	want_cb_j, _, _ := json.write(&cbdoc)
	defer delete(want_cb_j)
	cbblob, _ := bstury.save_document(&cbdoc)
	defer delete(cbblob)
	cbld, _ := bstury.load_document(cbblob)
	defer bstury.destroy(&cbld)
	got_cb, cb_drop, cbwerr := cbor.write(&cbld.document, .Cbor)
	testing.expect_value(t, cbwerr, write.Error(nil))
	testing.expect_value(t, cb_drop, tape.Facts{})
	defer delete(got_cb)
	testing.expectf(t, bytes.equal(got_cb, want_cb), "cbor got=%x want=%x", got_cb, want_cb)
	got_cb_j, _, _ := json.write(&cbld.document)
	defer delete(got_cb_j)
	testing.expect_value(t, string(got_cb_j), string(want_cb_j))

	// 6. MessagePack `ext` (positive, negative, timestamp `ext -1`) + `.Bytes` map key with zero dropped facts.
	mp_raw := [?]u8{
		0x83,
		0xC4, 0x02, 0xCA, 0xFE, 0xD5, 0x07, 0xDE, 0xAD, // bin(CAFE): fixext2(type=7, DEAD)
		0xA1, 'n', 0xD4, 0xFB, 0x42, // "n": fixext1(type=-5, 0x42)
		0xA1, 't', 0xD6, 0xFF, 0x51, 0x4B, 0x67, 0xB0, // "t": timestamp32 (ext -1)
	}
	mpdoc, mperr := msgpack.build(mp_raw[:], .Msgpack)
	testing.expect_value(t, mperr, tape.Error(nil))
	defer tape.destroy(&mpdoc)
	want_mp, _, _ := msgpack.write(&mpdoc, .Msgpack)
	defer delete(want_mp)
	mpblob, _ := bstury.save_document(&mpdoc)
	defer delete(mpblob)
	mpld, _ := bstury.load_document(mpblob)
	defer bstury.destroy(&mpld)
	got_mp, mp_drop, mpwerr := msgpack.write(&mpld.document, .Msgpack)
	testing.expect_value(t, mpwerr, write.Error(nil))
	testing.expect_value(t, mp_drop, tape.Facts{})
	defer delete(got_mp)
	testing.expectf(t, bytes.equal(got_mp, want_mp), "msgpack got=%x want=%x", got_mp, want_mp)

	// 7. HCL blocks + `${...}` templates + `.Plain` exprs match `hcl.write` byte-for-byte!
	hcl_src := "# hcl\nresource \"aws_s3\" \"bucket\" {\n  name = \"demo-${var.env}\"\n  ref  = var.other\n}\n"
	hcldoc, hclerr := hcl.build(transmute([]u8)hcl_src, .Hcl)
	testing.expect_value(t, hclerr, tape.Error(nil))
	defer tape.destroy(&hcldoc)
	want_hcl, _, hw1 := hcl.write(&hcldoc, .Hcl)
	testing.expect_value(t, hw1, write.Error(nil))
	defer delete(want_hcl)
	hclblob, _ := bstury.save_document(&hcldoc, {preserve_styles = true})
	defer delete(hclblob)
	hclld, _ := bstury.load_document(hclblob)
	defer bstury.destroy(&hclld)
	got_hcl, _, hw2 := hcl.write(&hclld.document, .Hcl)
	testing.expect_value(t, hw2, write.Error(nil))
	defer delete(got_hcl)
	testing.expect_value(t, string(got_hcl), string(want_hcl))

	// 8. INI & Dotenv native writer parity with `preserve_styles = true`.
	ini_src := "; ini\n[db]\nhost = 'localhost'\nport = 5432\n"
	inidoc, inierr := ini.build(transmute([]u8)ini_src, .Ini)
	testing.expect_value(t, inierr, tape.Error(nil))
	defer tape.destroy(&inidoc)
	want_ini, _, _ := ini.write(&inidoc, .Ini)
	defer delete(want_ini)
	iniblob, _ := bstury.save_document(&inidoc, {preserve_styles = true})
	defer delete(iniblob)
	inild, _ := bstury.load_document(iniblob)
	defer bstury.destroy(&inild)
	got_ini, _, _ := ini.write(&inild.document, .Ini)
	defer delete(got_ini)
	testing.expect_value(t, string(got_ini), string(want_ini))

	env_src := "# env\nFOO=\"bar\"\nSINGLE='baz'\nBAZ=42\n"
	envdoc, enverr := dotenv.build(transmute([]u8)env_src, .Dotenv)
	testing.expect_value(t, enverr, tape.Error(nil))
	defer tape.destroy(&envdoc)
	want_env, _, _ := dotenv.write(&envdoc, .Dotenv)
	defer delete(want_env)
	envblob, _ := bstury.save_document(&envdoc, {preserve_styles = true})
	defer delete(envblob)
	envld, _ := bstury.load_document(envblob)
	defer bstury.destroy(&envld)
	got_env, _, _ := dotenv.write(&envld.document, .Dotenv)
	defer delete(got_env)
	testing.expect_value(t, string(got_env), string(want_env))

	// 9. High-precision fractional decimal auto-preserved even under default `exact_numbers = false`.
	dec_src := `{"amt":12345678901234567890.12345}`
	decdoc, decerr := json.build(transmute([]u8)dec_src)
	testing.expect_value(t, decerr, tape.Error(nil))
	defer tape.destroy(&decdoc)
	roundtrip_check_json(t, &decdoc, {})
}
