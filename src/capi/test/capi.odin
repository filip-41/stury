package capi_test

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:encoding/endian"
import "core:hash"
import "core:strings"
import "core:testing"
import "core:thread"
import "stury:capi"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import schema_pkg "stury:lib/schema/schema"
import "stury:stury"
import "stury:testkit"

@(private = "file")
c_slice :: #force_inline proc "contextless" (s: string) -> ([^]u8, c.size_t) {
	return raw_data(s), c.size_t(len(s))
}

@(test)
capi_arena_format_lookup_detect_and_caps :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Library and ABI version.
	testing.expect_value(t, capi.STURY_VERSION, "0.4.4")
	testing.expect_value(t, string(capi.stury_version()), "0.4.4")
	testing.expect_value(t, capi.STURY_ABI_VERSION, u32(1))
	testing.expect_value(t, capi.stury_abi_version(), capi.STURY_ABI_VERSION)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	capi.stury_arena_reset(a)
	capi.stury_arena_free(a)

	// Format by name.
	p, n := c_slice("json")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Json))
	p, n = c_slice("TOML")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Toml_1_1))
	p, n = c_slice("xml")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Xml))
	p, n = c_slice("csv")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Csv))
	p, n = c_slice("cbor")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Cbor))
	p, n = c_slice("yaml")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Yaml))
	p, n = c_slice("yaml:merge")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Yaml_Merge))
	p, n = c_slice("html")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Html))
	p, n = c_slice("html:fragment")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Html_Fragment))
	p, n = c_slice("msgpack")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Msgpack))
	p, n = c_slice("msgpack:compact")
	testing.expect_value(t, capi.stury_format_by_name(p, n), u32(engine.Format_Id.Msgpack_Compact))
	p, n = c_slice("nope")
	testing.expect_value(t, capi.stury_format_by_name(p, n), capi.FORMAT_UNKNOWN)

	// Format of path.
	p, n = c_slice("dir/file.json.gz")
	testing.expect_value(t, capi.stury_format_of_path(p, n), u32(engine.Format_Id.Json))
	p, n = c_slice("data.cbor")
	testing.expect_value(t, capi.stury_format_of_path(p, n), u32(engine.Format_Id.Cbor))
	p, n = c_slice("config.yml")
	testing.expect_value(t, capi.stury_format_of_path(p, n), u32(engine.Format_Id.Yaml))
	p, n = c_slice("index.html")
	testing.expect_value(t, capi.stury_format_of_path(p, n), u32(engine.Format_Id.Html))
	p, n = c_slice("data.mpk")
	testing.expect_value(t, capi.stury_format_of_path(p, n), u32(engine.Format_Id.Msgpack))
	p, n = c_slice("noext")
	testing.expect_value(t, capi.stury_format_of_path(p, n), capi.FORMAT_UNKNOWN)

	// Format detection.
	p, n = c_slice(`{"hello":1}`)
	testing.expect_value(t, capi.stury_format_detect(p, n), u32(engine.Format_Id.Json))
	p, n = c_slice(`<r><a/></r>`)
	testing.expect_value(t, capi.stury_format_detect(p, n), u32(engine.Format_Id.Xml))
	cbor_bytes := [?]u8{0xA1, 0x61, 'k', 0x05}
	testing.expect_value(t, capi.stury_format_detect(&cbor_bytes[0], len(cbor_bytes)), u32(engine.Format_Id.Cbor))
	p, n = c_slice("---\nname: ada\n")
	testing.expect_value(t, capi.stury_format_detect(p, n), u32(engine.Format_Id.Yaml))
	p, n = c_slice("<!DOCTYPE html><html><body><p>ok</p></body></html>")
	testing.expect_value(t, capi.stury_format_detect(p, n), u32(engine.Format_Id.Html))
	mp_sample := [?]u8{0x81, 0xA1, 'k', 0x05}
	testing.expect_value(t, capi.stury_format_detect(&mp_sample[0], len(mp_sample)), u32(engine.Format_Id.Msgpack))

	// Capabilities & 32-bit facts bitmasks.
	cbor_caps := capi.stury_format_caps(u32(engine.Format_Id.Cbor))
	testing.expect(t, cbor_caps & capi.STURY_CAP_BINARY != 0)
	testing.expect(t, capi.stury_format_caps(u32(engine.Format_Id.Msgpack)) & capi.STURY_CAP_BINARY != 0)
	testing.expect(t, capi.stury_format_facts(u32(engine.Format_Id.Cbor)) & capi.STURY_FACT_TAG_NUMBER != 0)
	testing.expect(t, capi.stury_format_facts(u32(engine.Format_Id.Msgpack)) & capi.STURY_FACT_TAG_NUMBER != 0)
	xml_facts := capi.stury_format_facts(u32(engine.Format_Id.Xml))
	testing.expect(t, xml_facts & capi.STURY_FACT_ATTRIBUTE != 0)
	testing.expect(t, xml_facts & capi.STURY_FACT_NAMESPACE != 0)
	html_facts := capi.stury_format_facts(u32(engine.Format_Id.Html))
	testing.expect(t, html_facts & capi.STURY_FACT_ATTRIBUTE != 0)
	testing.expect(t, html_facts & capi.STURY_FACT_NAMESPACE != 0)
	testing.expect(t, capi.stury_format_facts(u32(engine.Format_Id.Yaml)) & capi.STURY_FACT_COMMENT != 0)
	json_facts := capi.stury_format_facts(u32(engine.Format_Id.Json))
	testing.expect_value(t, json_facts, u32(0))
	testing.expect_value(t, capi.stury_format_caps(capi.FORMAT_UNKNOWN), u32(0))
	testing.expect_value(t, capi.stury_format_facts(capi.FORMAT_UNKNOWN), u32(0))
}

@(test)
capi_build_write_convert_and_dropped_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// Validate + build + inspect + write JSONC -> JSON (reports dropped comments).
	jc := "// header\n{\"a\":1}\n"
	jp, jn := c_slice(jc)
	verr := capi.stury_validate(a, jp, jn, u32(engine.Format_Id.Jsonc), nil)
	testing.expect_value(t, verr.code, capi.Err_Code.Ok)

	doc: ^tape.Document
	berr := capi.stury_build(a, jp, jn, u32(engine.Format_Id.Jsonc), nil, &doc)
	testing.expect_value(t, berr.code, capi.Err_Code.Ok)
	testing.expect(t, doc != nil)
	testing.expect(t, capi.stury_doc_node_count(doc) > 0)
	testing.expect(t, capi.stury_doc_facts(doc) & capi.STURY_FACT_COMMENT != 0)

	out_p: [^]u8
	out_n: c.size_t
	dropped: u32
	werr := capi.stury_write(a, doc, u32(engine.Format_Id.Json), &out_p, &out_n, &dropped)
	testing.expect_value(t, werr.code, capi.Err_Code.Ok)
	testing.expect_value(t, string(out_p[:out_n]), `{"a":1}`)
	testing.expect(t, dropped & capi.STURY_FACT_COMMENT != 0)
	capi.stury_doc_free(doc)

	// Reset arena and convert TOML (with comments) -> JSON (reports dropped comments) and JSON -> CBOR -> JSON.
	capi.stury_arena_reset(a)
	toml_txt := "# top\na = 10\nb = \"hi\"\n"
	tp, tn := c_slice(toml_txt)
	cerr := capi.stury_convert(a, tp, tn, u32(engine.Format_Id.Toml_1_0), u32(engine.Format_Id.Json), nil, &out_p, &out_n, &dropped)
	testing.expect_value(t, cerr.code, capi.Err_Code.Ok)
	testing.expect_value(t, string(out_p[:out_n]), `{"a":10,"b":"hi"}`)
	testing.expect(t, dropped & capi.STURY_FACT_COMMENT != 0)

	cbor_p: [^]u8
	cbor_n: c.size_t
	cerr2 := capi.stury_convert(a, out_p, out_n, u32(engine.Format_Id.Json), u32(engine.Format_Id.Cbor), nil, &cbor_p, &cbor_n, nil)
	testing.expect_value(t, cerr2.code, capi.Err_Code.Ok)
	testing.expect(t, cbor_n > 0)

	back_p: [^]u8
	back_n: c.size_t
	cerr3 := capi.stury_convert(a, cbor_p, cbor_n, u32(engine.Format_Id.Cbor), u32(engine.Format_Id.Json), nil, &back_p, &back_n, nil)
	testing.expect_value(t, cerr3.code, capi.Err_Code.Ok)
	testing.expect_value(t, string(back_p[:back_n]), `{"a":10,"b":"hi"}`)

	// Sparse JSON rows written to CSV report bit 16 (`STURY_FACT_ABSENT`) in 32-bit `dropped`.
	sparse := `[{"a":1,"b":2},{"a":3}]`
	spp, spn := c_slice(sparse)
	csv_p: [^]u8
	csv_n: c.size_t
	csv_drop: u32
	testing.expect_value(t, capi.stury_convert(a, spp, spn, u32(engine.Format_Id.Json), u32(engine.Format_Id.Csv), nil, &csv_p, &csv_n, &csv_drop).code, capi.Err_Code.Ok)
	testing.expect(t, csv_drop & capi.STURY_FACT_ABSENT != 0)

	// Syntax error produces `.Syntax` + exact offset + non-null arena message.
	bad := `{"a": }`
	bp, bn := c_slice(bad)
	serr := capi.stury_validate(a, bp, bn, u32(engine.Format_Id.Json), nil)
	testing.expect_value(t, serr.code, capi.Err_Code.Syntax)
	testing.expect(t, serr.at != tape.NO_BYTE)
	testing.expect(t, serr.message != nil && len(serr.message) > 0)

	// YAML validate + convert -> JSON (dropped `.Comment`) -> MessagePack_Compact -> JSON, and HTML validate + convert -> JSON.
	yml := "# hdr\nname: ada\nage: 36\n"
	yp, yn := c_slice(yml)
	testing.expect_value(t, capi.stury_validate(a, yp, yn, u32(engine.Format_Id.Yaml), nil).code, capi.Err_Code.Ok)
	testing.expect_value(t, capi.stury_convert(a, yp, yn, u32(engine.Format_Id.Yaml), u32(engine.Format_Id.Json), nil, &out_p, &out_n, &dropped).code, capi.Err_Code.Ok)
	testing.expect_value(t, string(out_p[:out_n]), `{"name":"ada","age":36}`)
	testing.expect(t, dropped & capi.STURY_FACT_COMMENT != 0)

	mp_p: [^]u8
	mp_n: c.size_t
	testing.expect_value(t, capi.stury_convert(a, out_p, out_n, u32(engine.Format_Id.Json), u32(engine.Format_Id.Msgpack_Compact), nil, &mp_p, &mp_n, nil).code, capi.Err_Code.Ok)
	testing.expect(t, mp_n > 0)
	testing.expect_value(t, capi.stury_validate(a, mp_p, mp_n, u32(engine.Format_Id.Msgpack_Compact), nil).code, capi.Err_Code.Ok)
	testing.expect_value(t, capi.stury_convert(a, mp_p, mp_n, u32(engine.Format_Id.Msgpack), u32(engine.Format_Id.Json), nil, &back_p, &back_n, nil).code, capi.Err_Code.Ok)
	testing.expect_value(t, string(back_p[:back_n]), `{"name":"ada","age":36}`)

	html_src := `<!DOCTYPE html><html><body><p>ada</p></body></html>`
	hp, hn := c_slice(html_src)
	testing.expect_value(t, capi.stury_validate(a, hp, hn, u32(engine.Format_Id.Html), nil).code, capi.Err_Code.Ok)
	h_out_p: [^]u8
	h_out_n: c.size_t
	testing.expect_value(t, capi.stury_convert(a, hp, hn, u32(engine.Format_Id.Html), u32(engine.Format_Id.Json), nil, &h_out_p, &h_out_n, nil).code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(h_out_p[:h_out_n]), `"ada"`))

	// Extended fact bits: `STURY_FACT_TEMPLATE_SYNTAX` (HCL template -> JSON) and
	// `STURY_FACT_FORMULA`, `STURY_FACT_MERGE`, `STURY_FACT_HIDDEN` (workbook extras -> XLSX).
	hcl_src := `msg = "hi ${name}"` + "\n"
	hcl_p, hcl_n := c_slice(hcl_src)
	hcl_doc: ^tape.Document
	testing.expect_value(t, capi.stury_build(a, hcl_p, hcl_n, capi.STURY_FORMAT_HCL, nil, &hcl_doc).code, capi.Err_Code.Ok)
	testing.expect(t, capi.stury_doc_facts(hcl_doc) & capi.STURY_FACT_TEMPLATE_SYNTAX != 0)
	capi.stury_doc_free(hcl_doc)
	hcl_drop: u32
	testing.expect_value(t, capi.stury_convert(a, hcl_p, hcl_n, capi.STURY_FORMAT_HCL, capi.STURY_FORMAT_JSON, nil, &out_p, &out_n, &hcl_drop).code, capi.Err_Code.Ok)
	testing.expect(t, hcl_drop & capi.STURY_FACT_TEMPLATE_SYNTAX != 0)

	rows_p, rows_n := c_slice(`[{"a":1}]`)
	xl_doc: ^tape.Document
	testing.expect_value(t, capi.stury_build(a, rows_p, rows_n, capi.STURY_FORMAT_JSON, nil, &xl_doc).code, capi.Err_Code.Ok)
	xl_doc.flags += {.Formulas, .Merged_Cells, .Hidden_Content}
	xl_out_p: [^]u8
	xl_out_n: c.size_t
	xl_drop: u32
	testing.expect_value(t, capi.stury_write(a, xl_doc, capi.STURY_FORMAT_XLSX, &xl_out_p, &xl_out_n, &xl_drop).code, capi.Err_Code.Ok)
	testing.expect(t, xl_drop & capi.STURY_FACT_FORMULA != 0)
	testing.expect(t, xl_drop & capi.STURY_FACT_MERGE != 0)
	testing.expect(t, xl_drop & capi.STURY_FACT_HIDDEN != 0)
	xl_doc.present += {.Formula, .Merge, .Hidden, .Template_Syntax}
	xl_mask := capi.stury_doc_facts(xl_doc)
	testing.expect(t, xl_mask & capi.STURY_FACT_FORMULA != 0)
	testing.expect(t, xl_mask & capi.STURY_FACT_MERGE != 0)
	testing.expect(t, xl_mask & capi.STURY_FACT_HIDDEN != 0)
	testing.expect(t, xl_mask & capi.STURY_FACT_TEMPLATE_SYNTAX != 0)
	capi.stury_doc_free(xl_doc)
}

@(test)
capi_schema_compile_and_streaming_check :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	schema_src := `{"type":"object","required":["name","age"],"properties":{"name":{"type":"string","minLength":1},"age":{"type":"integer","minimum":0}}}`
	sp, sn := c_slice(schema_src)
	sc: ^schema_pkg.Compiled
	cerr := capi.stury_schema_compile(a, sp, sn, &sc)
	testing.expect_value(t, cerr.code, capi.Err_Code.Ok)
	testing.expect(t, sc != nil)
	defer capi.stury_schema_free(sc)

	valid: bool
	jp, jn := c_slice(`{"name":"ada","age":36}`)
	e1 := capi.stury_schema_check(a, sc, jp, jn, u32(engine.Format_Id.Json), nil, &valid)
	testing.expect_value(t, e1.code, capi.Err_Code.Ok)
	testing.expect(t, valid)

	tp, tn := c_slice("name = \"ada\"\nage = 36\n")
	e2 := capi.stury_schema_check(a, sc, tp, tn, u32(engine.Format_Id.Toml_1_0), nil, &valid)
	testing.expect_value(t, e2.code, capi.Err_Code.Ok)
	testing.expect(t, valid)

	cbor_ok := [?]u8{0xA2, 0x64, 'n', 'a', 'm', 'e', 0x63, 'a', 'd', 'a', 0x63, 'a', 'g', 'e', 0x18, 36}
	e3 := capi.stury_schema_check(a, sc, &cbor_ok[0], len(cbor_ok), u32(engine.Format_Id.Cbor), nil, &valid)
	testing.expect_value(t, e3.code, capi.Err_Code.Ok)
	testing.expect(t, valid)

	// Invalid against schema -> `.Schema_Invalid` with instance path + keyword + detail.
	bad_p, bad_n := c_slice(`{"name":"ada","age":-5}`)
	e4 := capi.stury_schema_check(a, sc, bad_p, bad_n, u32(engine.Format_Id.Json), nil, &valid)
	testing.expect_value(t, e4.code, capi.Err_Code.Schema_Invalid)
	testing.expect(t, !valid)
	testing.expect(t, e4.message != nil)
	if e4.message != nil {
		msg4 := string(e4.message)
		testing.expectf(t, strings.contains(msg4, "/age") && strings.contains(msg4, "minimum") && strings.contains(msg4, "at least 0"), "got %q", msg4)
	}

	// Missing required property includes root path + `required` keyword + property name detail.
	miss_p, miss_n := c_slice(`{"name":"ada"}`)
	e4m := capi.stury_schema_check(a, sc, miss_p, miss_n, u32(engine.Format_Id.Json), nil, &valid)
	testing.expect_value(t, e4m.code, capi.Err_Code.Schema_Invalid)
	testing.expect(t, !valid && e4m.message != nil)
	if e4m.message != nil {
		msg4m := string(e4m.message)
		testing.expectf(t, strings.contains(msg4m, "/") && strings.contains(msg4m, "required") && strings.contains(msg4m, "age"), "got %q", msg4m)
	}

	// Malformed schema fails cleanly without leaks.
	bad_sc: ^schema_pkg.Compiled
	bsp, bsn := c_slice(`{not valid json`)
	e5 := capi.stury_schema_compile(a, bsp, bsn, &bad_sc)
	testing.expect_value(t, e5.code, capi.Err_Code.Syntax)
	testing.expect(t, bad_sc == nil)

	// Unsupported schema feature (>200-digit multipleOf divisor) maps to `.Unsupported` with `tape.NO_BYTE`.
	unsup_sc: ^schema_pkg.Compiled
	usp, usn := c_slice(`{"type":"number","multipleOf":111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111}`)
	e6 := capi.stury_schema_compile(a, usp, usn, &unsup_sc)
	testing.expect_value(t, e6.code, capi.Err_Code.Unsupported)
	testing.expect_value(t, e6.at, tape.NO_BYTE)
	testing.expect(t, unsup_sc == nil && e6.message != nil)
}

@(test)
capi_overlay_edit_and_commit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	src := "{\n  // keep comment\n  \"user\": {\"name\": \"old\", \"count\": 1},\n  \"items\": [10, 20, 30],\n  \"drop\": true,\n  \"a/b\": \"orig\"\n}\n"
	sp, sn := c_slice(src)
	doc: ^tape.Document
	berr := capi.stury_build(a, sp, sn, u32(engine.Format_Id.Jsonc), nil, &doc)
	testing.expect_value(t, berr.code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(doc)

	ov: ^edit.Overlay
	oerr := capi.stury_overlay_new(a, doc, &ov)
	testing.expect_value(t, oerr.code, capi.Err_Code.Ok)
	defer capi.stury_overlay_free(ov)

	// set_string, set_int, set_raw (on array element), RFC 6901 escaped key (~1 -> '/'), del_path.
	p1, n1 := c_slice("/user/name")
	v1, vn1 := c_slice("ada")
	testing.expect_value(t, capi.stury_overlay_set_string(a, ov, p1, n1, v1, vn1).code, capi.Err_Code.Ok)

	p2, n2 := c_slice("/user/count")
	testing.expect_value(t, capi.stury_overlay_set_int(a, ov, p2, n2, 99).code, capi.Err_Code.Ok)

	p3, n3 := c_slice("/items/1")
	v3, vn3 := c_slice("[1,2]")
	testing.expect_value(t, capi.stury_overlay_set_raw(a, ov, p3, n3, v3, vn3).code, capi.Err_Code.Ok)

	p4, n4 := c_slice("/a~1b")
	v4, vn4 := c_slice("escaped")
	testing.expect_value(t, capi.stury_overlay_set_string(a, ov, p4, n4, v4, vn4).code, capi.Err_Code.Ok)

	p5, n5 := c_slice("/drop")
	testing.expect_value(t, capi.stury_overlay_del_path(a, ov, p5, n5).code, capi.Err_Code.Ok)

	// RFC 6901 `-` array append segment (repeated appends + nested object creation).
	p_app, n_app := c_slice("/items/-")
	testing.expect_value(t, capi.stury_overlay_set_int(a, ov, p_app, n_app, 40).code, capi.Err_Code.Ok)
	v_app, vn_app := c_slice("tail")
	testing.expect_value(t, capi.stury_overlay_set_string(a, ov, p_app, n_app, v_app, vn_app).code, capi.Err_Code.Ok)
	p_nested, n_nested := c_slice("/items/-/tag")
	v_nested, vn_nested := c_slice("ok")
	testing.expect_value(t, capi.stury_overlay_set_string(a, ov, p_nested, n_nested, v_nested, vn_nested).code, capi.Err_Code.Ok)

	// RFC 6901 `-` on an object is a literal member key `"-"`.
	p_dash_key, n_dash_key := c_slice("/user/-")
	testing.expect_value(t, capi.stury_overlay_set_int(a, ov, p_dash_key, n_dash_key, 7).code, capi.Err_Code.Ok)

	out_p: [^]u8
	out_n: c.size_t
	dropped: u32
	cm_err := capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, false, &out_p, &out_n, &dropped)
	testing.expect_value(t, cm_err.code, capi.Err_Code.Ok)
	res_str := string(out_p[:out_n])
	testing.expect(t, strings.contains(res_str, "// keep comment"))
	testing.expect(t, strings.contains(res_str, `"ada"`))
	testing.expect(t, strings.contains(res_str, "99"))
	testing.expect(t, strings.contains(res_str, "[1,2]"))
	testing.expect(t, strings.contains(res_str, `"escaped"`))
	testing.expect(t, !strings.contains(res_str, `"drop"`))
	testing.expect(t, strings.contains(res_str, "40"))
	testing.expect(t, strings.contains(res_str, `"tail"`))
	testing.expect(t, strings.contains(res_str, `"tag"`))
	testing.expect(t, strings.contains(res_str, `"-"`))

	// Wrong container kind & invalid `-` targets return `.Edit_Refused` with accurate messages.
	p_arr_key, n_arr_key := c_slice("/items/foo")
	e_arr_key := capi.stury_overlay_set_int(a, ov, p_arr_key, n_arr_key, 1)
	testing.expect_value(t, e_arr_key.code, capi.Err_Code.Edit_Refused)
	testing.expect(t, e_arr_key.message != nil && strings.contains(string(e_arr_key.message), "array"))

	e_del_dash := capi.stury_overlay_del_path(a, ov, p_app, n_app)
	testing.expect_value(t, e_del_dash.code, capi.Err_Code.Edit_Refused)
	testing.expect(t, e_del_dash.message != nil && strings.contains(string(e_del_dash.message), "'-'"))

	p_scalar_dash, n_scalar_dash := c_slice("/user/count/-")
	e_scalar_dash := capi.stury_overlay_set_int(a, ov, p_scalar_dash, n_scalar_dash, 1)
	testing.expect_value(t, e_scalar_dash.code, capi.Err_Code.Edit_Refused)
	testing.expect(t, e_scalar_dash.message != nil && strings.contains(string(e_scalar_dash.message), "non-array"))

	p_scalar_child, n_scalar_child := c_slice("/user/count/x")
	e_scalar_child := capi.stury_overlay_set_int(a, ov, p_scalar_child, n_scalar_child, 1)
	testing.expect_value(t, e_scalar_child.code, capi.Err_Code.Edit_Refused)
	testing.expect(t, e_scalar_child.message != nil && strings.contains(string(e_scalar_child.message), "non-container"))

	// Invalid JSON Pointer (missing leading '/') returns `.Invalid_Arg`.
	bad_p, bad_n := c_slice("user/name")
	testing.expect_value(t, capi.stury_overlay_set_int(a, ov, bad_p, bad_n, 1).code, capi.Err_Code.Invalid_Arg)
}

@(private = "file")
C_Emit_Collector :: struct {
	ctx:    runtime.Context,
	values: [dynamic]string,
	paths:  [dynamic]string,
	limit:  int,
}

@(private = "file")
c_jq_cb :: proc "c" (ctx: rawptr, b: [^]u8, n: c.size_t) -> bool {
	col := (^C_Emit_Collector)(ctx)
	context = col.ctx
	append(&col.values, strings.clone(string(b[:int(n)])))
	return col.limit <= 0 || len(col.values) < col.limit
}

@(private = "file")
c_jp_cb :: proc "c" (ctx: rawptr, b: [^]u8, n: c.size_t, np: [^]u8, np_n: c.size_t) -> bool {
	col := (^C_Emit_Collector)(ctx)
	context = col.ctx
	append(&col.values, strings.clone(string(b[:int(n)])))
	if np != nil && np_n > 0 {
		append(&col.paths, strings.clone(string(np[:int(np_n)])))
	}
	return col.limit <= 0 || len(col.values) < col.limit
}

@(private = "file")
free_c_collector :: proc(col: ^C_Emit_Collector) {
	for v in col.values {
		delete(v)
	}
	delete(col.values)
	for p in col.paths {
		delete(p)
	}
	delete(col.paths)
}

@(test)
capi_jq_and_jsonpath_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// jq compile + eval over JSON and TOML + early stop.
	jq_src := ".items[]"
	qp, qn := c_slice(jq_src)
	jqp: ^stury.Jq_Program
	testing.expect_value(t, capi.stury_jq_compile(a, qp, qn, &jqp).code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(jqp)

	in_json := `{"items":[10,20,30]}`
	ip, in_len := c_slice(in_json)
	col := C_Emit_Collector{ctx = context}
	defer free_c_collector(&col)
	e1 := capi.stury_jq_eval(a, jqp, ip, in_len, u32(engine.Format_Id.Json), nil, c_jq_cb, &col)
	testing.expect_value(t, e1.code, capi.Err_Code.Ok)
	testing.expect_value(t, len(col.values), 3)
	testing.expect_value(t, col.values[0], "10")
	testing.expect_value(t, col.values[2], "30")

	// Early stop from callback yields `.Stopped`.
	stop_col := C_Emit_Collector{ctx = context, limit = 1}
	defer free_c_collector(&stop_col)
	e2 := capi.stury_jq_eval(a, jqp, ip, in_len, u32(engine.Format_Id.Json), nil, c_jq_cb, &stop_col)
	testing.expect_value(t, e2.code, capi.Err_Code.Stopped)
	testing.expect_value(t, len(stop_col.values), 1)

	// jq compile error yields `.Syntax` with arena message; unlocated compile error yields `tape.NO_BYTE`.
	bad_jqp: ^stury.Jq_Program
	bqp, bqn := c_slice(".a +")
	be := capi.stury_jq_compile(a, bqp, bqn, &bad_jqp)
	testing.expect_value(t, be.code, capi.Err_Code.Syntax)
	testing.expect(t, bad_jqp == nil && be.message != nil && be.at != tape.NO_BYTE)

	unloc_jqp: ^stury.Jq_Program
	uqp, uqn := c_slice(`import "nonexistent_mod" as m; .`)
	ue := capi.stury_jq_compile(a, uqp, uqn, &unloc_jqp)
	testing.expect_value(t, ue.code, capi.Err_Code.Syntax)
	testing.expect_value(t, ue.at, tape.NO_BYTE)
	testing.expect(t, unloc_jqp == nil && ue.message != nil)

	// JSONPath compile + eval with normalized paths over TOML.
	jp_src := "$.items[*]"
	jpp, jpn := c_slice(jp_src)
	prog: ^stury.Jsonpath_Program
	testing.expect_value(t, capi.stury_jsonpath_compile(a, jpp, jpn, &prog).code, capi.Err_Code.Ok)
	defer capi.stury_jsonpath_free(prog)

	in_toml := "items = [10, 20, 30]\n"
	tp, tn := c_slice(in_toml)
	jp_col := C_Emit_Collector{ctx = context}
	defer free_c_collector(&jp_col)
	je1 := capi.stury_jsonpath_eval(a, prog, tp, tn, u32(engine.Format_Id.Toml_1_0), nil, true, c_jp_cb, &jp_col)
	testing.expect_value(t, je1.code, capi.Err_Code.Ok)
	testing.expect_value(t, len(jp_col.values), 3)
	testing.expect_value(t, jp_col.values[1], "20")
	testing.expect_value(t, len(jp_col.paths), 3)
	testing.expect_value(t, jp_col.paths[1], "$['items'][1]")

	// JSONPath early stop yields `.Stopped`.
	jp_stop := C_Emit_Collector{ctx = context, limit = 2}
	defer free_c_collector(&jp_stop)
	je2 := capi.stury_jsonpath_eval(a, prog, tp, tn, u32(engine.Format_Id.Toml_1_0), nil, false, c_jp_cb, &jp_stop)
	testing.expect_value(t, je2.code, capi.Err_Code.Stopped)
	testing.expect_value(t, len(jp_stop.values), 2)
	testing.expect_value(t, len(jp_stop.paths), 0)

	// JSONPath compile error yields `.Syntax`.
	bad_jp: ^stury.Jsonpath_Program
	bjpp, bjpn := c_slice("not_starting_with_dollar")
	jbe := capi.stury_jsonpath_compile(a, bjpp, bjpn, &bad_jp)
	testing.expect_value(t, jbe.code, capi.Err_Code.Syntax)
	testing.expect(t, bad_jp == nil && jbe.message != nil)

	// jq query over YAML and MessagePack.
	np, nn := c_slice(".name")
	name_jqp: ^stury.Jq_Program
	testing.expect_value(t, capi.stury_jq_compile(a, np, nn, &name_jqp).code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(name_jqp)

	yp, yn := c_slice("# hdr\nname: ada\nage: 36\n")
	col_y := C_Emit_Collector{ctx = context}
	defer free_c_collector(&col_y)
	testing.expect_value(t, capi.stury_jq_eval(a, name_jqp, yp, yn, u32(engine.Format_Id.Yaml), nil, c_jq_cb, &col_y).code, capi.Err_Code.Ok)
	testing.expect_value(t, len(col_y.values), 1)
	testing.expect_value(t, col_y.values[0], `"ada"`)

	mp_p: [^]u8
	mp_n: c.size_t
	testing.expect_value(t, capi.stury_convert(a, yp, yn, u32(engine.Format_Id.Yaml), u32(engine.Format_Id.Msgpack_Compact), nil, &mp_p, &mp_n, nil).code, capi.Err_Code.Ok)
	col_m := C_Emit_Collector{ctx = context}
	defer free_c_collector(&col_m)
	testing.expect_value(t, capi.stury_jq_eval(a, name_jqp, mp_p, mp_n, u32(engine.Format_Id.Msgpack), nil, c_jq_cb, &col_m).code, capi.Err_Code.Ok)
	testing.expect_value(t, len(col_m.values), 1)
	testing.expect_value(t, col_m.values[0], `"ada"`)
}

@(test)
capi_null_pointer_overflow_and_budget_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// All free/reset functions are safe on NULL.
	capi.stury_arena_reset(nil)
	capi.stury_arena_free(nil)
	capi.stury_doc_free(nil)
	capi.stury_schema_free(nil)
	capi.stury_overlay_free(nil)
	capi.stury_jq_free(nil)
	capi.stury_jsonpath_free(nil)
	capi.stury_sql_free(nil)

	// Format & doc accessors on NULL / overflow length.
	huge := ~c.size_t(0)
	testing.expect_value(t, capi.stury_format_by_name(nil, 4), capi.FORMAT_UNKNOWN)
	testing.expect_value(t, capi.stury_format_by_name(nil, huge), capi.FORMAT_UNKNOWN)
	testing.expect_value(t, capi.stury_format_of_path(nil, 4), capi.FORMAT_UNKNOWN)
	testing.expect_value(t, capi.stury_format_detect(nil, 4), capi.FORMAT_UNKNOWN)
	testing.expect_value(t, capi.stury_doc_facts(nil), u32(0))
	testing.expect_value(t, capi.stury_doc_node_count(nil), c.size_t(0))

	// NULL pointers & overflow lengths return `.Invalid_Arg`; `stury_build(nil, ...)` allows NULL error arena.
	doc: ^tape.Document
	out_p: [^]u8
	out_n: c.size_t
	jp, jn := c_slice(`{"a":1}`)
	testing.expect_value(t, capi.stury_build(nil, jp, jn, u32(engine.Format_Id.Json), nil, &doc).code, capi.Err_Code.Ok)
	testing.expect(t, doc != nil)
	capi.stury_doc_free(doc)
	doc = nil
	testing.expect_value(t, capi.stury_build(a, jp, jn, u32(engine.Format_Id.Json), nil, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_build(a, nil, 5, u32(engine.Format_Id.Json), nil, &doc).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_build(a, jp, huge, u32(engine.Format_Id.Json), nil, &doc).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_build(a, jp, jn, capi.FORMAT_UNKNOWN, nil, &doc).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_write(nil, nil, u32(engine.Format_Id.Json), &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_write(a, nil, u32(engine.Format_Id.Json), &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_convert(nil, jp, jn, u32(engine.Format_Id.Json), u32(engine.Format_Id.Toml_1_0), nil, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_schema_compile(a, jp, jn, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_schema_check(a, nil, jp, jn, u32(engine.Format_Id.Json), nil, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_new(a, nil, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_set_int(a, nil, nil, 0, 1).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_del_path(a, nil, nil, 0).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_commit(nil, nil, capi.FORMAT_UNKNOWN, false, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_commit(a, nil, capi.FORMAT_UNKNOWN, false, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_jq_compile(a, jp, jn, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_jq_eval(a, nil, jp, jn, u32(engine.Format_Id.Json), nil, nil, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_jsonpath_compile(a, jp, jn, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_jsonpath_eval(a, nil, jp, jn, u32(engine.Format_Id.Json), nil, false, nil, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_sql_compile(a, jp, jn, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_sql_compile(a, nil, 5, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_sql_eval(a, nil, jp, jn, u32(engine.Format_Id.Json), nil, nil, nil).code, capi.Err_Code.Invalid_Arg)

	// Budget enforcement: depth, nodes, and steps return `.Budget`.
	nested := `[[[[1]]]]`
	np, nn := c_slice(nested)
	depth_b := capi.Budget{depth = 2}
	testing.expect_value(t, capi.stury_validate(a, np, nn, u32(engine.Format_Id.Json), &depth_b).code, capi.Err_Code.Budget)

	nodes_b := capi.Budget{nodes = 2}
	testing.expect_value(t, capi.stury_build(a, np, nn, u32(engine.Format_Id.Json), &nodes_b, &doc).code, capi.Err_Code.Budget)
	testing.expect(t, doc == nil)

	// Step budget in jq evaluator.
	loop_p, loop_n := c_slice("range(10000)")
	jqp: ^stury.Jq_Program
	testing.expect_value(t, capi.stury_jq_compile(a, loop_p, loop_n, &jqp).code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(jqp)
	steps_b := capi.Budget{steps = 5}
	nul_p, nul_n := c_slice("null")
	testing.expect_value(t, capi.stury_jq_eval(a, jqp, nul_p, nul_n, u32(engine.Format_Id.Json), &steps_b, nil, nil).code, capi.Err_Code.Budget)

	// Evaluator memory budget returns `.Budget` (not `.No_Memory`) in both jq and JSONPath.
	grow_p, grow_n := c_slice("[range(500)]")
	grow_prog: ^stury.Jq_Program
	testing.expect_value(t, capi.stury_jq_compile(a, grow_p, grow_n, &grow_prog).code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(grow_prog)
	mem_b := capi.Budget{memory = 512}
	testing.expect_value(t, capi.stury_jq_eval(a, grow_prog, nul_p, nul_n, u32(engine.Format_Id.Json), &mem_b, nil, nil).code, capi.Err_Code.Budget)

	jp_all_p, jp_all_n := c_slice("$.a")
	jp_prog: ^stury.Jsonpath_Program
	testing.expect_value(t, capi.stury_jsonpath_compile(a, jp_all_p, jp_all_n, &jp_prog).code, capi.Err_Code.Ok)
	defer capi.stury_jsonpath_free(jp_prog)
	tiny_mem := capi.Budget{memory = 16}
	jp_mem_err := capi.stury_jsonpath_eval(a, jp_prog, jp, jn, u32(engine.Format_Id.Json), &tiny_mem, false, nil, nil)
	testing.expect_value(t, jp_mem_err.code, capi.Err_Code.Budget)
	testing.expect(t, jp_mem_err.message != nil && strings.contains(string(jp_mem_err.message), "memory"))

	// JSONPath step budget exhaustion preserves specific step-budget detail.
	jp_desc_p, jp_desc_n := c_slice("$..*")
	jp_desc_prog: ^stury.Jsonpath_Program
	testing.expect_value(t, capi.stury_jsonpath_compile(a, jp_desc_p, jp_desc_n, &jp_desc_prog).code, capi.Err_Code.Ok)
	defer capi.stury_jsonpath_free(jp_desc_prog)
	jp_steps := capi.Budget{steps = 1}
	jp_wide_p, jp_wide_n := c_slice(`{"a":[1,2,3,4,5],"b":[6,7,8,9,10]}`)
	jp_step_err := capi.stury_jsonpath_eval(a, jp_desc_prog, jp_wide_p, jp_wide_n, u32(engine.Format_Id.Json), &jp_steps, false, nil, nil)
	testing.expect_value(t, jp_step_err.code, capi.Err_Code.Budget)
	testing.expect(t, jp_step_err.message != nil && strings.contains(string(jp_step_err.message), "step"))

	// `stury_schema_check` budget exhaustion returns `.Budget`.
	sc_p, sc_n := c_slice(`{"type":"array"}`)
	sc: ^schema_pkg.Compiled
	testing.expect_value(t, capi.stury_schema_compile(a, sc_p, sc_n, &sc).code, capi.Err_Code.Ok)
	defer capi.stury_schema_free(sc)
	arr_p, arr_n := c_slice(`[[[1]]]`)
	sc_steps := capi.Budget{steps = 1}
	sc_valid := true
	sc_err := capi.stury_schema_check(a, sc, arr_p, arr_n, u32(engine.Format_Id.Json), &sc_steps, &sc_valid)
	testing.expect_value(t, sc_err.code, capi.Err_Code.Budget)
	testing.expect(t, !sc_valid)

	// jq `halt` maps to `.Halted` (distinct from callback `.Stopped`).
	halt_p, halt_n := c_slice("halt")
	halt_prog: ^stury.Jq_Program
	testing.expect_value(t, capi.stury_jq_compile(a, halt_p, halt_n, &halt_prog).code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(halt_prog)
	testing.expect_value(t, capi.stury_jq_eval(a, halt_prog, nul_p, nul_n, u32(engine.Format_Id.Json), nil, nil, nil).code, capi.Err_Code.Halted)
}

@(test)
capi_doc_survives_arena_reset_across_overlay_commits :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `stury_doc_t` is independently owned (freed by `stury_doc_free`), so resetting `a`
	// between build, overlay creation, and commits leaves `doc` and `ov` intact.
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	src := "{\n  // header\n  \"k\": 1\n}\n"
	sp, sn := c_slice(src)
	doc: ^tape.Document
	testing.expect_value(t, capi.stury_build(a, sp, sn, u32(engine.Format_Id.Jsonc), nil, &doc).code, capi.Err_Code.Ok)
	testing.expect(t, doc != nil)

	capi.stury_arena_reset(a)
	testing.expect(t, capi.stury_doc_node_count(doc) > 0)

	ov: ^edit.Overlay
	testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
	pk, pk_n := c_slice("/k")
	testing.expect_value(t, capi.stury_overlay_set_int(a, ov, pk, pk_n, 2).code, capi.Err_Code.Ok)

	capi.stury_arena_reset(a)
	out1: [^]u8
	len1: c.size_t
	testing.expect_value(t, capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, false, &out1, &len1, nil).code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out1[:len1]), "// header"))
	testing.expect(t, strings.contains(string(out1[:len1]), "2"))

	testing.expect_value(t, capi.stury_overlay_set_int(a, ov, pk, pk_n, 3).code, capi.Err_Code.Ok)
	capi.stury_arena_reset(a)
	out2: [^]u8
	len2: c.size_t
	testing.expect_value(t, capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, false, &out2, &len2, nil).code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out2[:len2]), "3"))

	capi.stury_overlay_free(ov)
	capi.stury_arena_reset(a)
	capi.stury_doc_free(doc)
}

@(test)
capi_overlay_commit_cross_format_and_missing_del_path :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// 1. TOML -> JSON cross-format overlay commit (preserves edits, converts bytes, reports dropped comments).
	{
		toml_src := "# header\na = 1\nb = \"hi\"\n"
		tp, tn := c_slice(toml_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, tp, tn, u32(engine.Format_Id.Toml_1_1), nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)

		pa, pan := c_slice("/a")
		testing.expect_value(t, capi.stury_overlay_set_int(a, ov, pa, pan, 42).code, capi.Err_Code.Ok)

		// Deleting a missing path is an idempotent no-op returning STURY_OK.
		pmiss, pmn := c_slice("/does/not/exist")
		testing.expect_value(t, capi.stury_overlay_del_path(a, ov, pmiss, pmn).code, capi.Err_Code.Ok)

		out_p: [^]u8
		out_n: c.size_t
		dropped: u32
		err := capi.stury_overlay_commit(a, ov, u32(engine.Format_Id.Json), false, &out_p, &out_n, &dropped)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out_p[:out_n]), `{"a":42,"b":"hi"}`)
		testing.expect(t, dropped & capi.STURY_FACT_COMMENT != 0)
	}

	// 2. JSON -> TOML cross-format overlay commit.
	{
		json_src := `{"name":"ada","count":1}`
		jp, jn := c_slice(json_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, jp, jn, u32(engine.Format_Id.Json), nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)

		pc, pcn := c_slice("/count")
		testing.expect_value(t, capi.stury_overlay_set_int(a, ov, pc, pcn, 99).code, capi.Err_Code.Ok)

		out_p: [^]u8
		out_n: c.size_t
		err := capi.stury_overlay_commit(a, ov, u32(engine.Format_Id.Toml_1_1), false, &out_p, &out_n, nil)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect(t, strings.contains(got, `name = "ada"`) && strings.contains(got, `count = 99`))
		testing.expect_value(t, capi.stury_validate(a, out_p, out_n, u32(engine.Format_Id.Toml_1_1), nil).code, capi.Err_Code.Ok)
	}

	// 3. JSON -> XML cross-format overlay commit (and unspellable multi-root JSON -> XML fails cleanly).
	{
		json_src := `{"root":{"item":"old"}}`
		jp, jn := c_slice(json_src)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, jp, jn, u32(engine.Format_Id.Json), nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)

		pi, pin := c_slice("/root/item")
		vi, vin := c_slice("new")
		testing.expect_value(t, capi.stury_overlay_set_string(a, ov, pi, pin, vi, vin).code, capi.Err_Code.Ok)

		out_p: [^]u8
		out_n: c.size_t
		err := capi.stury_overlay_commit(a, ov, u32(engine.Format_Id.Xml), false, &out_p, &out_n, nil)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out_p[:out_n]), `<root><item>new</item></root>`)
		testing.expect_value(t, capi.stury_validate(a, out_p, out_n, u32(engine.Format_Id.Xml), nil).code, capi.Err_Code.Ok)
	}
}

@(test)
capi_concurrent_shared_handles_across_four_threads :: proc(t: ^testing.T) {
	testkit.deadline(t)

	doc_src := "{\n  // shared doc\n  \"name\": \"ada\",\n  \"items\": [10, 20, 30]\n}\n"
	schema_src := `{"type":"object","required":["name","items"],"properties":{"name":{"type":"string"},"items":{"type":"array"}}}`
	jq_src := `.items[] | . + 1`
	jp_src := `$.items[*]`

	doc: ^tape.Document
	schema: ^schema_pkg.Compiled
	jqp: ^stury.Jq_Program
	jpp: ^stury.Jsonpath_Program

	dp, dn := c_slice(doc_src)
	testing.expect_value(t, capi.stury_build(nil, dp, dn, capi.STURY_FORMAT_JSONC, nil, &doc).code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(doc)

	sp, sn := c_slice(schema_src)
	testing.expect_value(t, capi.stury_schema_compile(nil, sp, sn, &schema).code, capi.Err_Code.Ok)
	defer capi.stury_schema_free(schema)

	qp, qn := c_slice(jq_src)
	testing.expect_value(t, capi.stury_jq_compile(nil, qp, qn, &jqp).code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(jqp)

	pp, pn := c_slice(jp_src)
	testing.expect_value(t, capi.stury_jsonpath_compile(nil, pp, pn, &jpp).code, capi.Err_Code.Ok)
	defer capi.stury_jsonpath_free(jpp)

	Worker_Ctx :: struct {
		doc:      ^tape.Document,
		schema:   ^schema_pkg.Compiled,
		jqp:      ^stury.Jq_Program,
		jpp:      ^stury.Jsonpath_Program,
		doc_src:  string,
		failures: int,
	}

	Counter :: struct {
		count: int,
		ok:    bool,
	}

	jq_cb :: proc "c" (ctx: rawptr, bytes: [^]u8, n: c.size_t) -> bool {
		c_st := (^Counter)(ctx)
		if bytes == nil || n == 0 {
			c_st.ok = false
		}
		c_st.count += 1
		return true
	}

	jp_cb :: proc "c" (ctx: rawptr, bytes: [^]u8, n: c.size_t, norm_path: [^]u8, norm_path_len: c.size_t) -> bool {
		c_st := (^Counter)(ctx)
		if bytes == nil || n == 0 || norm_path == nil || norm_path_len == 0 {
			c_st.ok = false
		}
		c_st.count += 1
		return true
	}

	worker_fn :: proc(th: ^thread.Thread) {
		w := (^Worker_Ctx)(th.data)
		a := capi.stury_arena_new()
		if a == nil {
			w.failures += 1
			return
		}
		defer capi.stury_arena_free(a)

		in_p, in_n := c_slice(w.doc_src)
		bad_json := `{"name": 123}`
		bp, bn := c_slice(bad_json)
		ptr_name, ptr_n := c_slice("/name")
		new_name, new_n := c_slice("grace")

		for _ in 0 ..< 25 {
			capi.stury_arena_reset(a)

			// 1. Shared doc: inspect + write + per-thread overlay commit.
			if capi.stury_doc_node_count(w.doc) < 5 || (capi.stury_doc_facts(w.doc) & capi.STURY_FACT_COMMENT) == 0 {
				w.failures += 1
			}
			out: [^]u8
			out_len: c.size_t
			dropped: u32
			if capi.stury_write(a, w.doc, capi.STURY_FORMAT_JSON, &out, &out_len, &dropped).code != .Ok {
				w.failures += 1
			} else if string(out[:out_len]) != `{"name":"ada","items":[10,20,30]}` || (dropped & capi.STURY_FACT_COMMENT) == 0 {
				w.failures += 1
			}

			ov: ^edit.Overlay
			if capi.stury_overlay_new(a, w.doc, &ov).code != .Ok || ov == nil {
				w.failures += 1
			} else {
				if capi.stury_overlay_set_string(a, ov, ptr_name, ptr_n, new_name, new_n).code != .Ok {
					w.failures += 1
				}
				ov_out: [^]u8
				ov_len: c.size_t
				if capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, false, &ov_out, &ov_len, nil).code != .Ok {
					w.failures += 1
				} else if !strings.contains(string(ov_out[:ov_len]), `"grace"`) || !strings.contains(string(ov_out[:ov_len]), "// shared doc") {
					w.failures += 1
				}
				capi.stury_overlay_free(ov)
			}

			// 2. Shared schema: valid JSONC + invalid JSON.
			valid := false
			if capi.stury_schema_check(a, w.schema, in_p, in_n, capi.STURY_FORMAT_JSONC, nil, &valid).code != .Ok || !valid {
				w.failures += 1
			}
			valid = true
			if capi.stury_schema_check(a, w.schema, bp, bn, capi.STURY_FORMAT_JSON, nil, &valid).code != .Schema_Invalid || valid {
				w.failures += 1
			}

			// 3. Shared jq program.
			jq_cnt := Counter{ok = true}
			if capi.stury_jq_eval(a, w.jqp, in_p, in_n, capi.STURY_FORMAT_JSONC, nil, jq_cb, &jq_cnt).code != .Ok || jq_cnt.count != 3 || !jq_cnt.ok {
				w.failures += 1
			}

			// 4. Shared JSONPath program.
			jp_cnt := Counter{ok = true}
			if capi.stury_jsonpath_eval(a, w.jpp, in_p, in_n, capi.STURY_FORMAT_JSONC, nil, true, jp_cb, &jp_cnt).code != .Ok || jp_cnt.count != 3 || !jp_cnt.ok {
				w.failures += 1
			}
		}
	}

	THREADS :: 4
	ctxs: [THREADS]Worker_Ctx
	threads: [THREADS]^thread.Thread
	for i in 0 ..< THREADS {
		ctxs[i] = {doc = doc, schema = schema, jqp = jqp, jpp = jpp, doc_src = doc_src}
		threads[i] = thread.create(worker_fn)
		testing.expect(t, threads[i] != nil)
		threads[i].data = &ctxs[i]
		thread.start(threads[i])
	}
	total_failures := 0
	for i in 0 ..< THREADS {
		thread.join(threads[i])
		thread.destroy(threads[i])
		total_failures += ctxs[i].failures
	}
	testing.expect_value(t, total_failures, 0)
}

@(private = "file")
capi_make_gzip :: proc(raw: []u8, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, len(raw) + 32, alloc)
	append(&out, 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff)
	pos := 0
	for {
		rem := len(raw) - pos
		chunk := min(rem, 65535)
		is_last := pos + chunk == len(raw)
		append(&out, u8(1 if is_last else 0))
		len16 := u16(chunk)
		hdr: [4]u8
		endian.unchecked_put_u16le(hdr[0:2], len16)
		endian.unchecked_put_u16le(hdr[2:4], ~len16)
		append(&out, ..hdr[:])
		if chunk > 0 { append(&out, ..raw[pos:pos + chunk]) }
		pos += chunk
		if is_last { break }
	}
	trl: [8]u8
	endian.unchecked_put_u32le(trl[0:4], hash.crc32(raw))
	endian.unchecked_put_u32le(trl[4:8], u32(len(raw)))
	append(&out, ..trl[:])
	return out[:]
}

@(private = "file")
capi_make_zstd :: proc(raw: []u8, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	append(&out, 0x28, 0xB5, 0x2F, 0xFD, 0xA0)
	fcs: [4]u8
	intrinsics.unaligned_store((^u32le)(&fcs[0]), u32le(u32(len(raw))))
	append(&out, ..fcs[:])
	bh := u32(1) | (u32(len(raw)) << 3)
	append(&out, u8(bh & 0xFF), u8((bh >> 8) & 0xFF), u8((bh >> 16) & 0xFF))
	append(&out, ..raw)
	return out[:]
}

@(test)
capi_transparent_gzip_and_zstd_decompression :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	plain := `{"name":"bob","n":7}`
	gz := capi_make_gzip(transmute([]u8)plain)
	defer delete(gz)
	zs := capi_make_zstd(transmute([]u8)plain)
	defer delete(zs)

	sp, sn := c_slice(`{"type":"object","required":["name","n"],"properties":{"name":{"type":"string"},"n":{"type":"integer"}}}`)
	schema: ^schema_pkg.Compiled
	testing.expect_value(t, capi.stury_schema_compile(a, sp, sn, &schema).code, capi.Err_Code.Ok)
	defer capi.stury_schema_free(schema)

	jqp: ^stury.Jq_Program
	jp_src, jp_n := c_slice(`.name`)
	testing.expect_value(t, capi.stury_jq_compile(a, jp_src, jp_n, &jqp).code, capi.Err_Code.Ok)
	defer capi.stury_jq_free(jqp)

	jpp: ^stury.Jsonpath_Program
	path_src, path_n := c_slice(`$.n`)
	testing.expect_value(t, capi.stury_jsonpath_compile(a, path_src, path_n, &jpp).code, capi.Err_Code.Ok)
	defer capi.stury_jsonpath_free(jpp)

	Cap :: struct {
		sb: strings.Builder,
	}
	jq_cb :: proc "c" (ctx: rawptr, b: [^]u8, n: c.size_t) -> bool {
		context = runtime.default_context()
		strings.write_bytes(&(^Cap)(ctx).sb, b[:n])
		return true
	}
	jp_cb :: proc "c" (ctx: rawptr, b: [^]u8, n: c.size_t, _: [^]u8, _: c.size_t) -> bool {
		context = runtime.default_context()
		strings.write_bytes(&(^Cap)(ctx).sb, b[:n])
		return true
	}

	payloads := [2][]u8{gz, zs}
	for data in payloads {
		p := raw_data(data)
		n := c.size_t(len(data))

		testing.expect_value(t, capi.stury_validate(a, p, n, capi.STURY_FORMAT_JSON, nil).code, capi.Err_Code.Ok)

		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, p, n, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		testing.expect(t, doc != nil && capi.stury_doc_node_count(doc) > 0)
		capi.stury_doc_free(doc)

		out: [^]u8
		out_len: c.size_t
		testing.expect_value(t, capi.stury_convert(a, p, n, capi.STURY_FORMAT_JSON, capi.STURY_FORMAT_YAML, nil, &out, &out_len, nil).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(string(out[:out_len]), "bob"))

		valid := false
		testing.expect_value(t, capi.stury_schema_check(a, schema, p, n, capi.STURY_FORMAT_JSON, nil, &valid).code, capi.Err_Code.Ok)
		testing.expect(t, valid)

		c1 := Cap{sb = strings.builder_make()}
		defer strings.builder_destroy(&c1.sb)
		testing.expect_value(t, capi.stury_jq_eval(a, jqp, p, n, capi.STURY_FORMAT_JSON, nil, jq_cb, &c1).code, capi.Err_Code.Ok)
		testing.expect_value(t, strings.to_string(c1.sb), `"bob"`)

		c2 := Cap{sb = strings.builder_make()}
		defer strings.builder_destroy(&c2.sb)
		testing.expect_value(t, capi.stury_jsonpath_eval(a, jpp, p, n, capi.STURY_FORMAT_JSON, nil, false, jp_cb, &c2).code, capi.Err_Code.Ok)
		testing.expect_value(t, strings.to_string(c2.sb), "7")

		// Budget limit enforced on decompression.
		tight := capi.Budget{memory = 8}
		testing.expect_value(t, capi.stury_validate(a, p, n, capi.STURY_FORMAT_JSON, &tight).code, capi.Err_Code.Budget)
		testing.expect_value(t, capi.stury_jq_eval(a, jqp, p, n, capi.STURY_FORMAT_JSON, &tight, jq_cb, &c1).code, capi.Err_Code.Budget)
	}

	// Corrupt compressed input and compressed invalid JSON report syntax errors cleanly without corrupt snippets.
	bad_gz := capi_make_gzip(transmute([]u8)string(`{"bad":`))
	defer delete(bad_gz)
	ebad := capi.stury_jq_eval(a, jqp, raw_data(bad_gz), c.size_t(len(bad_gz)), capi.STURY_FORMAT_JSON, nil, jq_cb, nil)
	testing.expect_value(t, ebad.code, capi.Err_Code.Syntax)
	testing.expect(t, ebad.message != nil)

	trunc_gz := gz[:len(gz) - 3]
	etrunc := capi.stury_validate(a, raw_data(trunc_gz), c.size_t(len(trunc_gz)), capi.STURY_FORMAT_JSON, nil)
	testing.expect_value(t, etrunc.code, capi.Err_Code.Syntax)
}

@(test)
capi_sql_compile_eval_compression_errors_and_concurrency :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	rows_json := `[{"svc":"api","status":500,"bytes":300},{"svc":"web","status":200,"bytes":100},{"svc":"api","status":503,"bytes":700},{"svc":"db","status":404,"bytes":50},{"svc":"db","status":500,"bytes":150},{"svc":"auth","status":502,"bytes":400}]`
	rp, rn := c_slice(rows_json)

	// 1. Valid SELECT / WHERE / GROUP BY / ORDER BY / LIMIT.
	{
		q_src := `SELECT svc, COUNT(*) AS cnt, SUM(bytes) AS total FROM input WHERE status >= 400 GROUP BY svc ORDER BY total DESC LIMIT 2`
		qp, qn := c_slice(q_src)
		prog: ^stury.Sql_Program
		testing.expect_value(t, capi.stury_sql_compile(a, qp, qn, &prog).code, capi.Err_Code.Ok)
		testing.expect(t, prog != nil)
		defer capi.stury_sql_free(prog)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		ev := capi.stury_sql_eval(a, prog, rp, rn, capi.STURY_FORMAT_JSON, nil, c_jq_cb, &col)
		testing.expect_value(t, ev.code, capi.Err_Code.Ok)
		testing.expect_value(t, len(col.values), 2)
		if len(col.values) == 2 {
			testing.expect_value(t, col.values[0], `{"svc":"api","cnt":2,"total":1000}`)
			testing.expect_value(t, col.values[1], `{"svc":"auth","cnt":1,"total":400}`)
		}

		// Early stop returning false from emit callback yields `.Stopped`.
		stop_col := C_Emit_Collector{ctx = context, limit = 1}
		defer free_c_collector(&stop_col)
		ev_stop := capi.stury_sql_eval(a, prog, rp, rn, capi.STURY_FORMAT_JSON, nil, c_jq_cb, &stop_col)
		testing.expect_value(t, ev_stop.code, capi.Err_Code.Stopped)
		testing.expect_value(t, len(stop_col.values), 1)

		// Transparent gzip and zstd decompression.
		gz := capi_make_gzip(transmute([]u8)rows_json)
		defer delete(gz)
		zs := capi_make_zstd(transmute([]u8)rows_json)
		defer delete(zs)
		for payload in ([2][]u8{gz, zs}) {
			zcol := C_Emit_Collector{ctx = context}
			defer free_c_collector(&zcol)
			zev := capi.stury_sql_eval(a, prog, raw_data(payload), c.size_t(len(payload)), capi.STURY_FORMAT_JSON, nil, c_jq_cb, &zcol)
			testing.expect_value(t, zev.code, capi.Err_Code.Ok)
			testing.expect_value(t, len(zcol.values), 2)
			if len(zcol.values) == 2 {
				testing.expect_value(t, zcol.values[0], `{"svc":"api","cnt":2,"total":1000}`)
				testing.expect_value(t, zcol.values[1], `{"svc":"auth","cnt":1,"total":400}`)
			}
			// Tight memory budget enforced during decompression.
			tight := capi.Budget{memory = 8}
			testing.expect_value(t, capi.stury_sql_eval(a, prog, raw_data(payload), c.size_t(len(payload)), capi.STURY_FORMAT_JSON, &tight, nil, nil).code, capi.Err_Code.Budget)
		}

		// Compressed invalid JSON returns `.Syntax` cleanly.
		bad_gz := capi_make_gzip(transmute([]u8)string(`[{"bad":`))
		defer delete(bad_gz)
		ebad := capi.stury_sql_eval(a, prog, raw_data(bad_gz), c.size_t(len(bad_gz)), capi.STURY_FORMAT_JSON, nil, nil, nil)
		testing.expect_value(t, ebad.code, capi.Err_Code.Syntax)
		testing.expect(t, ebad.message != nil)
	}

	// 2. Compile errors (syntax and semantic) yield `.Syntax` with non-null message and nil out pointer.
	{
		bad_prog: ^stury.Sql_Program
		sp, sn := c_slice(`SELECT FROM`)
		e_syn := capi.stury_sql_compile(a, sp, sn, &bad_prog)
		testing.expect_value(t, e_syn.code, capi.Err_Code.Syntax)
		testing.expect(t, bad_prog == nil && e_syn.message != nil && len(e_syn.message) > 0)

		sem_p, sem_n := c_slice(`SELECT svc FROM input WHERE COUNT(*) > 1`)
		e_sem := capi.stury_sql_compile(a, sem_p, sem_n, &bad_prog)
		testing.expect_value(t, e_sem.code, capi.Err_Code.Syntax)
		testing.expect(t, bad_prog == nil && e_sem.message != nil && len(e_sem.message) > 0)
	}

	// 3. Runtime error (`1 / 0`) yields `.Query_Runtime` with message and zero leaks.
	{
		div_prog: ^stury.Sql_Program
		dp, dn := c_slice(`SELECT 1 / 0 AS bad FROM input`)
		testing.expect_value(t, capi.stury_sql_compile(a, dp, dn, &div_prog).code, capi.Err_Code.Ok)
		defer capi.stury_sql_free(div_prog)

		re := capi.stury_sql_eval(a, div_prog, rp, rn, capi.STURY_FORMAT_JSON, nil, nil, nil)
		testing.expect_value(t, re.code, capi.Err_Code.Query_Runtime)
		testing.expect(t, re.message != nil && len(re.message) > 0)
	}

	// 4. Step budget exhaustion yields `.Budget`; overflow/invalid args yield `.Invalid_Arg`.
	{
		step_prog: ^stury.Sql_Program
		sp, sn := c_slice(`SELECT svc, bytes + 1 AS b FROM input`)
		testing.expect_value(t, capi.stury_sql_compile(a, sp, sn, &step_prog).code, capi.Err_Code.Ok)
		defer capi.stury_sql_free(step_prog)

		sb := capi.Budget{steps = 2}
		testing.expect_value(t, capi.stury_sql_eval(a, step_prog, rp, rn, capi.STURY_FORMAT_JSON, &sb, nil, nil).code, capi.Err_Code.Budget)

		huge := ~c.size_t(0)
		testing.expect_value(t, capi.stury_sql_eval(a, step_prog, rp, huge, capi.STURY_FORMAT_JSON, nil, nil, nil).code, capi.Err_Code.Invalid_Arg)
		testing.expect_value(t, capi.stury_sql_eval(a, step_prog, rp, rn, capi.FORMAT_UNKNOWN, nil, nil, nil).code, capi.Err_Code.Invalid_Arg)

		// Early stop on streaming query returns `.Stopped` (while SQL LIMIT returns `.Ok`).
		stop_col := C_Emit_Collector{ctx = context, limit = 2}
		defer free_c_collector(&stop_col)
		testing.expect_value(t, capi.stury_sql_eval(a, step_prog, rp, rn, capi.STURY_FORMAT_JSON, nil, c_jq_cb, &stop_col).code, capi.Err_Code.Stopped)
		testing.expect_value(t, len(stop_col.values), 2)
	}

	// 5. Shared immutable `stury_sql_t` evaluated concurrently across 4 threads.
	{
		shared_prog: ^stury.Sql_Program
		qp, qn := c_slice(`SELECT svc, COUNT(*) AS n FROM input WHERE status >= 400 GROUP BY svc ORDER BY svc`)
		testing.expect_value(t, capi.stury_sql_compile(nil, qp, qn, &shared_prog).code, capi.Err_Code.Ok)
		defer capi.stury_sql_free(shared_prog)

		Sql_Worker :: struct {
			prog:     ^stury.Sql_Program,
			src:      string,
			failures: int,
		}
		Sql_Cnt :: struct {
			n: int,
		}
		cnt_cb :: proc "c" (ctx: rawptr, _: [^]u8, sz: c.size_t) -> bool {
			if sz > 0 {
				(^Sql_Cnt)(ctx).n += 1
			}
			return true
		}
		run_w :: proc(th: ^thread.Thread) {
			w := (^Sql_Worker)(th.data)
			la := capi.stury_arena_new()
			if la == nil { w.failures += 1; return }
			defer capi.stury_arena_free(la)
			p, n := c_slice(w.src)
			for _ in 0 ..< 20 {
				capi.stury_arena_reset(la)
				cnt := Sql_Cnt{}
				if capi.stury_sql_eval(la, w.prog, p, n, capi.STURY_FORMAT_JSON, nil, cnt_cb, &cnt).code != .Ok || cnt.n != 3 {
					w.failures += 1
				}
			}
		}

		THREADS :: 4
		ws: [THREADS]Sql_Worker
		ths: [THREADS]^thread.Thread
		for i in 0 ..< THREADS {
			ws[i] = {prog = shared_prog, src = rows_json}
			ths[i] = thread.create(run_w)
			testing.expect(t, ths[i] != nil)
			ths[i].data = &ws[i]
			thread.start(ths[i])
		}
		fails := 0
		for i in 0 ..< THREADS {
			thread.join(ths[i])
			thread.destroy(ths[i])
			fails += ws[i].failures
		}
		testing.expect_value(t, fails, 0)
	}
}

@(test)
capi_all_formats_sheet_and_edge_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// 1. All 24 format IDs (including Arrow, Parquet, XLSX, ODS) + out-of-range IDs + STURY_CAP_FOLD_CSS + STURY_FACTS_COMMENTS.
	for id in engine.Format_Id {
		e, ok := engine.entry_of_id(id)
		testing.expect(t, ok)
		np, nn := c_slice(e.name)
		testing.expect_value(t, capi.stury_format_by_name(np, nn), u32(id))
	}
	testing.expect_value(t, capi.stury_format_caps(u32(len(engine.Format_Id))), u32(0))
	testing.expect_value(t, capi.stury_format_facts(u32(len(engine.Format_Id))), u32(0))
	testing.expect_value(t, capi.stury_format_caps(max(u32)), u32(0))
	testing.expect_value(t, capi.stury_format_facts(max(u32)), u32(0))
	testing.expect(t, capi.stury_format_caps(capi.STURY_FORMAT_HTML) & capi.STURY_CAP_FOLD_CSS != 0)
	testing.expect(t, capi.stury_format_caps(capi.STURY_FORMAT_XLSX) & capi.STURY_CAP_BINARY != 0)
	testing.expect(t, capi.stury_format_caps(capi.STURY_FORMAT_ODS) & capi.STURY_CAP_BINARY != 0)
	testing.expect(t, capi.stury_format_facts(capi.STURY_FORMAT_JSONC) & capi.STURY_FACTS_COMMENTS == capi.STURY_FACTS_COMMENTS)

	// Path lookup for columnar & spreadsheet formats.
	{
		p, n := c_slice("table.arrow")
		testing.expect_value(t, capi.stury_format_of_path(p, n), capi.STURY_FORMAT_ARROW)
		p, n = c_slice("stream.arrows")
		testing.expect_value(t, capi.stury_format_of_path(p, n), capi.STURY_FORMAT_ARROW_STREAM)
		p, n = c_slice("data.parquet")
		testing.expect_value(t, capi.stury_format_of_path(p, n), capi.STURY_FORMAT_PARQUET)
		p, n = c_slice("book.xlsx")
		testing.expect_value(t, capi.stury_format_of_path(p, n), capi.STURY_FORMAT_XLSX)
		p, n = c_slice("sheet.ods")
		testing.expect_value(t, capi.stury_format_of_path(p, n), capi.STURY_FORMAT_ODS)
	}

	// 2. XLSX & ODS round-trip + build + write + SQL & jq eval.
	{
		rows := `[{"id":1,"city":"Prague"},{"id":2,"city":"Oslo"}]`
		rp, rn := c_slice(rows)
		xlsx_p: [^]u8
		xlsx_n: c.size_t
		testing.expect_value(t, capi.stury_convert(a, rp, rn, capi.STURY_FORMAT_JSON, capi.STURY_FORMAT_XLSX, nil, &xlsx_p, &xlsx_n, nil).code, capi.Err_Code.Ok)
		testing.expect(t, xlsx_p != nil && xlsx_n > 22)
		testing.expect_value(t, capi.stury_format_detect(xlsx_p, xlsx_n), capi.STURY_FORMAT_XLSX)
		testing.expect_value(t, capi.stury_validate(a, xlsx_p, xlsx_n, capi.STURY_FORMAT_XLSX, nil).code, capi.Err_Code.Ok)

		ods_p: [^]u8
		ods_n: c.size_t
		testing.expect_value(t, capi.stury_convert(a, xlsx_p, xlsx_n, capi.STURY_FORMAT_XLSX, capi.STURY_FORMAT_ODS, nil, &ods_p, &ods_n, nil).code, capi.Err_Code.Ok)
		testing.expect(t, ods_p != nil && ods_n > 22)
		testing.expect_value(t, capi.stury_format_detect(ods_p, ods_n), capi.STURY_FORMAT_ODS)

		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, ods_p, ods_n, capi.STURY_FORMAT_ODS, nil, &doc).code, capi.Err_Code.Ok)
		testing.expect(t, doc != nil && capi.stury_doc_node_count(doc) > 0)
		defer capi.stury_doc_free(doc)

		back_p: [^]u8
		back_n: c.size_t
		testing.expect_value(t, capi.stury_write(a, doc, capi.STURY_FORMAT_JSON, &back_p, &back_n, nil).code, capi.Err_Code.Ok)
		testing.expect_value(t, string(back_p[:back_n]), rows)

		sql_p, sql_n := c_slice(`SELECT city FROM input WHERE id = 2`)
		sprog: ^stury.Sql_Program
		testing.expect_value(t, capi.stury_sql_compile(a, sql_p, sql_n, &sprog).code, capi.Err_Code.Ok)
		defer capi.stury_sql_free(sprog)
		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		testing.expect_value(t, capi.stury_sql_eval(a, sprog, xlsx_p, xlsx_n, capi.STURY_FORMAT_XLSX, nil, c_jq_cb, &col).code, capi.Err_Code.Ok)
		testing.expect_value(t, len(col.values), 1)
		if len(col.values) == 1 {
			testing.expect_value(t, col.values[0], `{"city":"Oslo"}`)
		}
	}

	// 3. Embedded NUL bytes in diagnostics are sanitized rather than silently truncating C strings.
	{
		q1, q1n := c_slice(`error("\u0000boom")`)
		p1: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, q1, q1n, &p1).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(p1)
		np, nn := c_slice(`null`)
		e1 := capi.stury_jq_eval(a, p1, np, nn, capi.STURY_FORMAT_JSON, nil, nil, nil)
		testing.expect_value(t, e1.code, capi.Err_Code.Query_Runtime)
		testing.expect(t, e1.message != nil && strings.contains(string(e1.message), "?boom"))

		q2, q2n := c_slice(`error("left\u0000right")`)
		p2: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, q2, q2n, &p2).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(p2)
		e2 := capi.stury_jq_eval(a, p2, np, nn, capi.STURY_FORMAT_JSON, nil, nil, nil)
		testing.expect_value(t, e2.code, capi.Err_Code.Query_Runtime)
		testing.expect(t, e2.message != nil && strings.contains(string(e2.message), "left?right"))

		sc_src, sc_n := c_slice(`{"type":"object","required":["a\u0000b"]}`)
		sc: ^schema_pkg.Compiled
		testing.expect_value(t, capi.stury_schema_compile(a, sc_src, sc_n, &sc).code, capi.Err_Code.Ok)
		defer capi.stury_schema_free(sc)
		emp_p, emp_n := c_slice(`{}`)
		es := capi.stury_schema_check(a, sc, emp_p, emp_n, capi.STURY_FORMAT_JSON, nil, nil)
		testing.expect_value(t, es.code, capi.Err_Code.Schema_Invalid)
		testing.expect(t, es.message != nil && strings.contains(string(es.message), "a?b"))
	}

	// 4. Query compile depth-limit exhaustion maps to `.Budget` with accurate fallback when `a == nil`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "$[?(")
		for _ in 0 ..< 10_005 {
			strings.write_byte(&sb, '(')
		}
		strings.write_string(&sb, "@.a == 1")
		for _ in 0 ..< 10_005 {
			strings.write_byte(&sb, ')')
		}
		strings.write_string(&sb, ")]")
		deep_jp := strings.to_string(sb)
		jp_p, jp_n := c_slice(deep_jp)
		jpp: ^stury.Jsonpath_Program
		ejp := capi.stury_jsonpath_compile(nil, jp_p, jp_n, &jpp)
		testing.expect_value(t, ejp.code, capi.Err_Code.Budget)
		testing.expect(t, jpp == nil && ejp.message != nil && string(ejp.message) == "budget exceeded")

		strings.builder_reset(&sb)
		strings.write_string(&sb, "SELECT ")
		for _ in 0 ..< 500 {
			strings.write_byte(&sb, '(')
		}
		strings.write_byte(&sb, '1')
		for _ in 0 ..< 500 {
			strings.write_byte(&sb, ')')
		}
		strings.write_string(&sb, " FROM input")
		deep_sql := strings.to_string(sb)
		sq_p, sq_n := c_slice(deep_sql)
		sqp: ^stury.Sql_Program
		esql := capi.stury_sql_compile(nil, sq_p, sq_n, &sqp)
		testing.expect_value(t, esql.code, capi.Err_Code.Budget)
		testing.expect(t, sqp == nil && esql.message != nil && string(esql.message) == "budget exceeded")
	}

	// 5. Overlay pointer edge cases: indexed large object/array lookup, root replace/refuse-delete, leading-zero & OOB index.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"obj":{`)
		for i in 0 ..< 80 {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, `"k`)
			strings.write_int(&sb, i)
			strings.write_string(&sb, `":`)
			strings.write_int(&sb, i)
		}
		strings.write_string(&sb, `},"arr":[`)
		for i in 0 ..< 80 {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_int(&sb, i)
		}
		strings.write_string(&sb, `]}`)
		big := strings.to_string(sb)
		bp, bn := c_slice(big)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, bp, bn, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)

		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)

		pk, pkn := c_slice("/obj/k75")
		testing.expect_value(t, capi.stury_overlay_set_int(a, ov, pk, pkn, 750).code, capi.Err_Code.Ok)
		pa, pan := c_slice("/arr/75")
		testing.expect_value(t, capi.stury_overlay_set_int(a, ov, pa, pan, 751).code, capi.Err_Code.Ok)
		papp, pappn := c_slice("/arr/-")
		testing.expect_value(t, capi.stury_overlay_set_int(a, ov, papp, pappn, 800).code, capi.Err_Code.Ok)

		// Leading-zero and negative array indices refuse cleanly; OOB delete is a no-op; deleting root refuses cleanly.
		plz, plzn := c_slice("/arr/01")
		testing.expect_value(t, capi.stury_overlay_set_int(a, ov, plz, plzn, 1).code, capi.Err_Code.Edit_Refused)
		pneg, pnegn := c_slice("/arr/-1")
		testing.expect_value(t, capi.stury_overlay_set_int(a, ov, pneg, pnegn, 1).code, capi.Err_Code.Edit_Refused)
		poob, poobn := c_slice("/arr/999")
		testing.expect_value(t, capi.stury_overlay_del_path(a, ov, poob, poobn).code, capi.Err_Code.Ok)
		testing.expect_value(t, capi.stury_overlay_del_path(a, ov, nil, 0).code, capi.Err_Code.Edit_Refused)

		out_p: [^]u8
		out_n: c.size_t
		testing.expect_value(t, capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, false, &out_p, &out_n, nil).code, capi.Err_Code.Ok)
		got := string(out_p[:out_n])
		testing.expect(t, strings.contains(got, `"k75":750`) && strings.contains(got, `751`) && strings.contains(got, `800`))

		// Partially-NULL output parameters still zero the non-NULL out-param on error.
		stale_p := raw_data(big)
		stale_n := c.size_t(42)
		stale_d := u32(7)
		testing.expect_value(t, capi.stury_write(a, doc, capi.STURY_FORMAT_JSON, &stale_p, nil, &stale_d).code, capi.Err_Code.Invalid_Arg)
		testing.expect(t, stale_p == nil && stale_d == 0)
		testing.expect_value(t, capi.stury_write(a, doc, capi.STURY_FORMAT_JSON, nil, &stale_n, nil).code, capi.Err_Code.Invalid_Arg)
		testing.expect_value(t, stale_n, c.size_t(0))
	}
}

@(test)
capi_overlay_set_raw_rejects_sibling_injection_and_dag_output_respects_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// 1. JSON sibling-key and array-element injection via `stury_overlay_set_raw` must be refused.
	{
		sp, sn := c_slice(`{"a":0}`)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, sp, sn, capi.STURY_FORMAT_JSON, nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)
		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)
		pp, pn := c_slice("/a")
		rp, rn := c_slice(`1,"admin":{}`)
		testing.expect_value(t, capi.stury_overlay_set_raw(a, ov, pp, pn, rp, rn).code, capi.Err_Code.Ok)
		out_p: [^]u8
		out_n: c.size_t
		err := capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, false, &out_p, &out_n, nil)
		testing.expectf(t, err.code != .Ok, "JSON sibling injection via set_raw must fail, got %v", err.code)
	}

	// 2. TOML sibling-key injection via `stury_overlay_set_raw` must be refused.
	{
		sp, sn := c_slice("a = 0\n")
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, sp, sn, u32(engine.Format_Id.Toml_1_1), nil, &doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(doc)
		ov: ^edit.Overlay
		testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
		defer capi.stury_overlay_free(ov)
		pp, pn := c_slice("/a")
		rp, rn := c_slice("1\nadmin = true")
		testing.expect_value(t, capi.stury_overlay_set_raw(a, ov, pp, pn, rp, rn).code, capi.Err_Code.Ok)
		out_p: [^]u8
		out_n: c.size_t
		err := capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, false, &out_p, &out_n, nil)
		testing.expectf(t, err.code != .Ok, "TOML sibling injection via set_raw must fail, got %v", err.code)
	}

	// 3. Shared-DAG jq output expansion must trip `budget.memory` instead of OOMing.
	{
		fp, fn := c_slice(`[0] | reduce range(24) as $_ (.; [., .])`)
		jqp: ^stury.Jq_Program
		testing.expect_value(t, capi.stury_jq_compile(a, fp, fn, &jqp).code, capi.Err_Code.Ok)
		defer capi.stury_jq_free(jqp)
		ip, in_ := c_slice("0")
		b := capi.Budget{depth = 64, memory = 65536, steps = 1000}
		err := capi.stury_jq_eval(a, jqp, ip, in_, capi.STURY_FORMAT_JSON, &b, nil, nil)
		testing.expect_value(t, err.code, capi.Err_Code.Budget)
	}
}

@(test)
capi_html_rewriter_reclaims_unfired_end_tag_bridges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	sink_noop :: proc "c" (_: rawptr, _: [^]u8, _: c.size_t) -> bool { return true }
	on_end :: proc "c" (ctx: rawptr, _: ^engine.Html_Rewriter_End_Tag) -> bool {
		(^int)(ctx)^ += 1
		return true
	}
	on_void :: proc "c" (ctx: rawptr, el: ^capi.C_Html_El) -> bool {
		return capi.stury_html_el_on_end_tag(el, on_end, ctx).code == .Ok
	}
	on_rm :: proc "c" (ctx: rawptr, el: ^capi.C_Html_El) -> bool {
		if capi.stury_html_el_on_end_tag(el, on_end, ctx).code != .Ok { return false }
		capi.stury_html_el_remove(el)
		return true
	}
	on_keep :: proc "c" (ctx: rawptr, el: ^capi.C_Html_El) -> bool {
		if capi.stury_html_el_on_end_tag(el, on_end, ctx).code != .Ok { return false }
		capi.stury_html_el_remove_and_keep_content(el)
		return true
	}
	on_rep :: proc "c" (ctx: rawptr, el: ^capi.C_Html_El) -> bool {
		if capi.stury_html_el_on_end_tag(el, on_end, ctx).code != .Ok { return false }
		p, n := c_slice("X")
		return capi.stury_html_el_replace(el, p, n, false).code == .Ok
	}

	rw: ^capi.C_Html_Rewriter
	testing.expect_value(t, capi.stury_html_rewriter_new(a, nil, sink_noop, nil, &rw).code, capi.Err_Code.Ok)
	defer capi.stury_html_rewriter_free(rw)

	hits := 0
	for pair in ([]struct { sel: string, fn: capi.C_Html_El_Fn }{
		{"img", on_void},
		{"br", on_void},
		{"span.rm", on_rm},
		{"div.keep", on_keep},
		{"p.rep", on_rep},
		{"a.ok", on_void},
	}) {
		sp, sn := c_slice(pair.sel)
		testing.expect_value(t, capi.stury_html_rewriter_on_element(a, rw, sp, sn, pair.fn, &hits).code, capi.Err_Code.Ok)
	}

	chunk := `<img src="x"><br><span class="rm">x</span><div class="keep">y</div><p class="rep">z</p><a class="ok">w</a>`
	cp, cn := c_slice(chunk)
	for _ in 0 ..< 50 {
		testing.expect_value(t, capi.stury_html_rewriter_write(a, rw, cp, cn).code, capi.Err_Code.Ok)
		testing.expect(t, rw.end_head == nil)
	}
	testing.expect_value(t, capi.stury_html_rewriter_end(a, rw).code, capi.Err_Code.Ok)
	testing.expect(t, rw.end_head == nil)
	testing.expect_value(t, hits, 50)
}

@(test)
capi_fmt_range :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	// 1. JSON range splice formats only the selected member, keeping bytes outside untouched.
	{
		src := "{\n  \"keep\":   [1,   2,3],\n  \"fmt\": {\"z\":1,\"a\":2}\n}\n"
		p, n := c_slice(src)
		out: [^]u8
		out_len: c.size_t
		opts := capi.Fmt_Opts{indent = 2, sort_keys = true}
		err := capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Json), 3, 1, 3, 24, &opts, &out, &out_len)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		got := string(out[:out_len])
		want := "{\n  \"keep\":   [1,   2,3],\n  \"fmt\": {\n    \"a\": 2,\n    \"z\": 1\n  }\n}\n"
		testing.expect_value(t, got, want)
	}

	// 2. YAML range splice with default nil opts keeps surrounding comments & formatting untouched.
	{
		src := "# top comment\nkeep:   [1,  2]\nfmt: {b:   2,a:   1}\n"
		p, n := c_slice(src)
		out: [^]u8
		out_len: c.size_t
		err := capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Yaml), 3, 1, 3, 21, nil, &out, &out_len)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		got := string(out[:out_len])
		want := "# top comment\nkeep:   [1,  2]\nfmt: {b: 2, a: 1}\n"
		testing.expect_value(t, got, want)
	}

	// 3. TOML range splice keeps untouched lines and comments verbatim.
	{
		src := "# keep header\nkeep   =   1\n[srv]\nhost=\"localhost\"\nport=8080\n"
		p, n := c_slice(src)
		out: [^]u8
		out_len: c.size_t
		err := capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Toml_1_1), 4, 1, 4, 17, nil, &out, &out_len)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		got := string(out[:out_len])
		want := "# keep header\nkeep   =   1\n[srv]\nhost = \"localhost\"\nport=8080\n"
		testing.expect_value(t, got, want)
	}

	// 4. Error handling: out-of-range, invalid range (start > end, 0 line/col), unsupported format, null args.
	{
		src := "{\"a\": 1}\n"
		p, n := c_slice(src)
		out: [^]u8
		out_len: c.size_t

		// Out of bounds line
		err_oob := capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Json), 10, 1, 12, 1, nil, &out, &out_len)
		testing.expect_value(t, err_oob.code, capi.Err_Code.Invalid_Arg)

		// Inverted range (start > end)
		err_inv := capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Json), 1, 5, 1, 2, nil, &out, &out_len)
		testing.expect_value(t, err_inv.code, capi.Err_Code.Invalid_Arg)

		// Zero line/col
		err_zero := capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Json), 0, 1, 1, 2, nil, &out, &out_len)
		testing.expect_value(t, err_zero.code, capi.Err_Code.Invalid_Arg)

		// Unsupported binary format (CBOR)
		err_bin := capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Cbor), 1, 1, 1, 2, nil, &out, &out_len)
		testing.expect_value(t, err_bin.code, capi.Err_Code.Unsupported)

		// Unknown format
		err_unk := capi.stury_fmt_range(a, p, n, capi.FORMAT_UNKNOWN, 1, 1, 1, 2, nil, &out, &out_len)
		testing.expect_value(t, err_unk.code, capi.Err_Code.Invalid_Arg)

		// Null arena / null out / null src with non-zero len
		testing.expect_value(t, capi.stury_fmt_range(nil, p, n, u32(engine.Format_Id.Json), 1, 1, 1, 2, nil, &out, &out_len).code, capi.Err_Code.Invalid_Arg)
		testing.expect_value(t, capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Json), 1, 1, 1, 2, nil, nil, &out_len).code, capi.Err_Code.Invalid_Arg)
		testing.expect_value(t, capi.stury_fmt_range(a, nil, 5, u32(engine.Format_Id.Json), 1, 1, 1, 2, nil, &out, &out_len).code, capi.Err_Code.Invalid_Arg)
	}

	// 5. YAML block value after `# comment` preserves nested indentation; zero-width whitespace & comment-only ranges stay untouched.
	{
		src := "a: # keep\n  x: 1\n  y: 2\ntail:   [1,  2]\n"
		p, n := c_slice(src)
		out: [^]u8
		out_len: c.size_t
		err := capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Yaml), 1, 1, 3, 7, nil, &out, &out_len)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out[:out_len]), src)

		src2 := "keep:   [1,  2]\na: # keep\n  z: 2\n  x: 1\n"
		p2, n2 := c_slice(src2)
		opts := capi.Fmt_Opts{sort_keys = true}
		err2 := capi.stury_fmt_range(a, p2, n2, u32(engine.Format_Id.Yaml), 2, 1, 4, 7, &opts, &out, &out_len)
		testing.expect_value(t, err2.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out[:out_len]), "keep:   [1,  2]\na: # keep\n  x: 1\n  z: 2\n")

		cmt_src := "# header comment\nkeep:   [1,  2]\n"
		pc, nc := c_slice(cmt_src)
		// Comment-only selection
		err_c := capi.stury_fmt_range(a, pc, nc, u32(engine.Format_Id.Yaml), 1, 1, 1, 17, nil, &out, &out_len)
		testing.expect_value(t, err_c.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out[:out_len]), cmt_src)
		// Zero-width whitespace cursor (space after `keep:`)
		err_ws := capi.stury_fmt_range(a, pc, nc, u32(engine.Format_Id.Yaml), 2, 6, 2, 6, nil, &out, &out_len)
		testing.expect_value(t, err_ws.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out[:out_len]), cmt_src)
	}
}
