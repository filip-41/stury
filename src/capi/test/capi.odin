package capi_test

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:thread"
import "stury:capi"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import schema_pkg "stury:lib/schema/schema"
import "stury:testkit"

@(private = "package")
c_slice :: #force_inline proc "contextless" (s: string) -> ([^]u8, c.size_t) {
	return raw_data(s), c.size_t(len(s))
}

@(private = "package")
test_arena :: proc(t: ^testing.T) -> ^capi.Arena {
	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	return a
}

@(private = "package")
test_build :: proc(t: ^testing.T, a: ^capi.Arena, src: string, fmt_id: u32, opts: ^capi.Build_Opts = nil) -> ^tape.Document {
	p, n := c_slice(src)
	doc: ^tape.Document
	testing.expect_value(t, capi.stury_build(a, p, n, fmt_id, opts, &doc).code, capi.Err_Code.Ok)
	testing.expect(t, doc != nil)
	return doc
}

@(private = "package")
test_overlay_new :: proc(t: ^testing.T, a: ^capi.Arena, doc: ^tape.Document) -> ^edit.Overlay {
	ov: ^edit.Overlay
	testing.expect_value(t, capi.stury_overlay_new(a, doc, &ov).code, capi.Err_Code.Ok)
	testing.expect(t, ov != nil)
	return ov
}

@(private = "package")
test_query_compile :: proc(t: ^testing.T, a: ^capi.Arena, q: string, lang: u32, loc := #caller_location) -> ^capi.Query_Handle {
	p, n := c_slice(q)
	prog: ^capi.Query_Handle
	testing.expect_value(t, capi.stury_query_compile(a, p, n, lang, &prog).code, capi.Err_Code.Ok, loc = loc)
	testing.expect(t, prog != nil, loc = loc)
	return prog
}

@(private = "package")
test_schema_compile :: proc(t: ^testing.T, a: ^capi.Arena, src: string, kind: u32 = capi.STURY_SCHEMA_JSON, loc := #caller_location) -> ^schema_pkg.Compiled {
	p, n := c_slice(src)
	sc: ^schema_pkg.Compiled
	testing.expect_value(t, capi.stury_schema_compile(a, p, n, kind, &sc).code, capi.Err_Code.Ok, loc = loc)
	testing.expect(t, sc != nil, loc = loc)
	return sc
}

@(private = "package")
test_write :: proc(t: ^testing.T, a: ^capi.Arena, doc: ^tape.Document, fmt_id: u32, opts: ^capi.Write_Opts = nil, dropped: ^u32 = nil, loc := #caller_location) -> string {
	out_p: [^]u8; out_n: c.size_t
	testing.expect_value(t, capi.stury_write(a, doc, fmt_id, opts, &out_p, &out_n, dropped).code, capi.Err_Code.Ok, loc = loc)
	return string(out_p[:out_n])
}

@(private = "package")
test_overlay_commit :: proc(t: ^testing.T, a: ^capi.Arena, ov: ^edit.Overlay, fmt_id: u32 = capi.FORMAT_UNKNOWN, flags: u32 = 0, dropped: ^u32 = nil, loc := #caller_location) -> string {
	out_p: [^]u8; out_n: c.size_t
	testing.expect_value(t, capi.stury_overlay_commit(a, ov, fmt_id, flags, &out_p, &out_n, dropped).code, capi.Err_Code.Ok, loc = loc)
	return string(out_p[:out_n])
}

@(private = "package")
expect_write_unspellable :: proc(t: ^testing.T, a: ^capi.Arena, doc: ^tape.Document, fmt_id: u32, opts: ^capi.Write_Opts, want_sub: string, loc := #caller_location) {
	out_p: [^]u8; out_n: c.size_t
	err := capi.stury_write(a, doc, fmt_id, opts, &out_p, &out_n, nil)
	testing.expect_value(t, err.code, capi.Err_Code.Unspellable, loc = loc)
	testing.expect(t, err.message != nil && strings.contains(string(err.message), want_sub), string(err.message), loc = loc)
}

test_convert :: proc(
	a: ^capi.Arena,
	src: [^]u8,
	n: c.size_t,
	from, to: u32,
	read_opts: ^capi.Build_Opts,
	write_opts: ^capi.Write_Opts,
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
) -> capi.Err {
	if a == nil { return {code = .Invalid_Arg} }
	doc: ^tape.Document
	if err := capi.stury_build(a, src, n, from, read_opts, &doc); err.code != .Ok {
		return err
	}
	defer capi.stury_doc_free(doc)
	return capi.stury_write(a, doc, to, write_opts, out, out_len, dropped)
}

test_set_string :: proc(a: ^capi.Arena, ov: ^edit.Overlay, ptr: [^]u8, plen: c.size_t, val: [^]u8, vlen: c.size_t) -> capi.Err {
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '"')
	if val != nil && vlen > 0 {
		for b in val[:vlen] {
			if b == '"' || b == '\\' { strings.write_byte(&sb, '\\') }
			strings.write_byte(&sb, b)
		}
	}
	strings.write_byte(&sb, '"')
	js := strings.to_string(sb)
	jp, jn := c_slice(js)
	return capi.stury_overlay_set_json(a, ov, ptr, plen, jp, jn)
}

test_set_int :: proc(a: ^capi.Arena, ov: ^edit.Overlay, ptr: [^]u8, plen: c.size_t, val: i64) -> capi.Err {
	buf: [32]u8
	s := fmt.bprintf(buf[:], "%d", val)
	jp, jn := c_slice(s)
	return capi.stury_overlay_set_json(a, ov, ptr, plen, jp, jn)
}

@(test)
capi_arena_format_lookup_detect_and_caps :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Library version.
	testing.expect_value(t, capi.STURY_VERSION, "0.5.1")
	testing.expect_value(t, string(capi.stury_version()), "0.5.1")

	a := test_arena(t)
	capi.stury_arena_reset(a)
	defer capi.stury_arena_free(a)

	// Format by name.
	Str_Fmt :: struct { s: string, want: u32 }
	for tc in ([?]Str_Fmt{
		{"json", u32(engine.Format_Id.Json)},
		{"TOML", u32(engine.Format_Id.Toml_1_1)},
		{"xml", u32(engine.Format_Id.Xml)},
		{"csv", u32(engine.Format_Id.Csv)},
		{"cbor", u32(engine.Format_Id.Cbor)},
		{"yaml", u32(engine.Format_Id.Yaml)},
		{"yaml:merge", u32(engine.Format_Id.Yaml_Merge)},
		{"html", u32(engine.Format_Id.Html)},
		{"html:fragment", u32(engine.Format_Id.Html_Fragment)},
		{"msgpack", u32(engine.Format_Id.Msgpack)},
		{"msgpack:compact", u32(engine.Format_Id.Msgpack_Compact)},
		{"dotenv", u32(engine.Format_Id.Dotenv)},
		{"env", u32(engine.Format_Id.Dotenv)},
		{"hcl", u32(engine.Format_Id.Hcl)},
		{"tf", u32(engine.Format_Id.Hcl)},
		{"tfvars", u32(engine.Format_Id.Hcl)},
		{"hcl2", u32(engine.Format_Id.Hcl)},
		{"properties", u32(engine.Format_Id.Properties)},
		{"props", u32(engine.Format_Id.Properties)},
		{"java-properties", u32(engine.Format_Id.Properties)},
		{"lua", u32(engine.Format_Id.Lua)},
		{"lua5.4", u32(engine.Format_Id.Lua)},
		{"lua-config", u32(engine.Format_Id.Lua)},
		{"ini", u32(engine.Format_Id.Ini)},
		{"cfg", u32(engine.Format_Id.Ini)},
		{"nope", capi.FORMAT_UNKNOWN},
	}) {
		p, n := c_slice(tc.s)
		testing.expect_value(t, capi.stury_format_by_name(p, n), tc.want)
	}

	// Format of path.
	for tc in ([?]Str_Fmt{
		{"dir/file.json.gz", u32(engine.Format_Id.Json)},
		{"data.cbor", u32(engine.Format_Id.Cbor)},
		{"config.yml", u32(engine.Format_Id.Yaml)},
		{"index.html", u32(engine.Format_Id.Html)},
		{"data.mpk", u32(engine.Format_Id.Msgpack)},
		{".env", u32(engine.Format_Id.Dotenv)},
		{".env.local", u32(engine.Format_Id.Dotenv)},
		{".env.production.gz", u32(engine.Format_Id.Dotenv)},
		{"main.tf", u32(engine.Format_Id.Hcl)},
		{"prod.tfvars", u32(engine.Format_Id.Hcl)},
		{"nomad.hcl", u32(engine.Format_Id.Hcl)},
		{"main.tf.zst", u32(engine.Format_Id.Hcl)},
		{"app.properties", u32(engine.Format_Id.Properties)},
		{"app.properties.gz", u32(engine.Format_Id.Properties)},
		{"config.lua", u32(engine.Format_Id.Lua)},
		{"config.lua.zst", u32(engine.Format_Id.Lua)},
		{"app.ini", u32(engine.Format_Id.Ini)},
		{"service.cfg.gz", u32(engine.Format_Id.Ini)},
		{"noext", capi.FORMAT_UNKNOWN},
	}) {
		p, n := c_slice(tc.s)
		testing.expect_value(t, capi.stury_format_of_path(p, n), tc.want)
	}

	// Format detection (text + binary samples).
	for tc in ([?]Str_Fmt{
		{`{"hello":1}`, u32(engine.Format_Id.Json)},
		{`<r><a/></r>`, u32(engine.Format_Id.Xml)},
		{"---\nname: ada\n", u32(engine.Format_Id.Yaml)},
		{"name: ada\nport: 8080\n", u32(engine.Format_Id.Yaml)},
		{"- one\n- two\n", u32(engine.Format_Id.Yaml)},
		{"<!DOCTYPE html><html><body><p>ok</p></body></html>", u32(engine.Format_Id.Html)},
	}) {
		p, n := c_slice(tc.s)
		testing.expect_value(t, capi.stury_format_detect(p, n), tc.want)
	}
	cbor_bytes := [?]u8{0xA1, 0x61, 'k', 0x05}
	testing.expect_value(t, capi.stury_format_detect(&cbor_bytes[0], len(cbor_bytes)), u32(engine.Format_Id.Cbor))
	mp_sample := [?]u8{0x81, 0xA1, 'k', 0x05}
	testing.expect_value(t, capi.stury_format_detect(&mp_sample[0], len(mp_sample)), u32(engine.Format_Id.Msgpack))

	// Dotenv, HCL, INI: ABI constant parity + detect + validate + build.
	Config_Fmt :: struct { c_id: u32, id: engine.Format_Id, src: string }
	for tc in ([?]Config_Fmt{
		{capi.STURY_FORMAT_DOTENV, .Dotenv, "export APP_ENV=prod\nPORT=8080\n"},
		{capi.STURY_FORMAT_HCL, .Hcl, "resource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n}\n"},
		{capi.STURY_FORMAT_PROPERTIES, .Properties, "! app config\nserver.host = localhost\nserver.port: 8080\n"},
		{capi.STURY_FORMAT_LUA, .Lua, "-- lua config\nreturn {\n  host = 'localhost',\n  port = 8080,\n}\n"},
		{capi.STURY_FORMAT_INI, .Ini, "; header\n[server]\nport = 8080\n"},
	}) {
		testing.expect_value(t, tc.c_id, u32(tc.id))
		p, n := c_slice(tc.src)
		testing.expect_value(t, capi.stury_format_detect(p, n), u32(tc.id))
		testing.expect_value(t, capi.stury_validate(a, p, n, u32(tc.id), nil).code, capi.Err_Code.Ok)
		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, p, n, u32(tc.id), nil, &doc).code, capi.Err_Code.Ok)
		testing.expect(t, doc != nil && capi.stury_doc_node_count(doc) >= 3)
		capi.stury_doc_free(doc)
	}

	// Bstury: ABI constant parity + name/path lookup + write + detect + validate + build + round-trip.
	{
		testing.expect_value(t, capi.STURY_FORMAT_BSTURY, u32(engine.Format_Id.Bstury))
		bn, bl := c_slice("bstury")
		testing.expect_value(t, capi.stury_format_by_name(bn, bl), capi.STURY_FORMAT_BSTURY)
		bp, bpl := c_slice("data.bstury")
		testing.expect_value(t, capi.stury_format_of_path(bp, bpl), capi.STURY_FORMAT_BSTURY)
		testing.expect_value(t, capi.stury_format_caps(capi.STURY_FORMAT_BSTURY) & capi.STURY_CAP_BINARY, capi.STURY_CAP_BINARY)

		js_p, js_n := c_slice(`{"k":"v","n":42}`)
		bst_p: [^]u8
		bst_n: c.size_t
		testing.expect_value(t, test_convert(a, js_p, js_n, capi.STURY_FORMAT_JSON, capi.STURY_FORMAT_BSTURY, nil, nil, &bst_p, &bst_n, nil).code, capi.Err_Code.Ok)
		testing.expect(t, bst_p != nil && bst_n > 8)
		testing.expect_value(t, capi.stury_format_detect(bst_p, bst_n), capi.STURY_FORMAT_BSTURY)
		testing.expect_value(t, capi.stury_validate(a, bst_p, bst_n, capi.STURY_FORMAT_BSTURY, nil).code, capi.Err_Code.Ok)

		bdoc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, bst_p, bst_n, capi.STURY_FORMAT_BSTURY, nil, &bdoc).code, capi.Err_Code.Ok)
		testing.expect(t, bdoc != nil && capi.stury_doc_node_count(bdoc) >= 3)
		capi.stury_doc_free(bdoc)

		back_p: [^]u8
		back_n: c.size_t
		testing.expect_value(t, test_convert(a, bst_p, bst_n, capi.STURY_FORMAT_BSTURY, capi.STURY_FORMAT_JSON, nil, nil, &back_p, &back_n, nil).code, capi.Err_Code.Ok)
		testing.expect_value(t, string(back_p[:back_n]), `{"k":"v","n":42}`)
	}

	// Capabilities & 32-bit facts bitmasks.
	Mask_Case :: struct { id: u32, caps_req: u32, facts_req: u32 }
	for tc in ([?]Mask_Case{
		{u32(engine.Format_Id.Cbor), capi.STURY_CAP_BINARY, capi.STURY_FACT_TAG_NUMBER},
		{u32(engine.Format_Id.Msgpack), capi.STURY_CAP_BINARY, capi.STURY_FACT_TAG_NUMBER},
		{u32(engine.Format_Id.Xml), 0, capi.STURY_FACT_ATTRIBUTE | capi.STURY_FACT_NAMESPACE},
		{u32(engine.Format_Id.Html), 0, capi.STURY_FACT_ATTRIBUTE | capi.STURY_FACT_NAMESPACE},
		{u32(engine.Format_Id.Yaml), 0, capi.STURY_FACT_COMMENT},
	}) {
		testing.expect_value(t, capi.stury_format_caps(tc.id) & tc.caps_req, tc.caps_req)
		testing.expect_value(t, capi.stury_format_facts(tc.id) & tc.facts_req, tc.facts_req)
	}
	testing.expect_value(t, capi.stury_format_facts(u32(engine.Format_Id.Json)), u32(0))
	testing.expect_value(t, capi.stury_format_caps(capi.FORMAT_UNKNOWN), u32(0))
	testing.expect_value(t, capi.stury_format_facts(capi.FORMAT_UNKNOWN), u32(0))
}

@(test)
capi_build_write_convert_and_dropped_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// Validate + build + inspect + write JSONC -> JSON (reports dropped comments).
	jc := "// header\n{\"a\":1}\n"
	jp, jn := c_slice(jc)
	verr := capi.stury_validate(a, jp, jn, u32(engine.Format_Id.Jsonc), nil)
	testing.expect_value(t, verr.code, capi.Err_Code.Ok)

	doc := test_build(t, a, jc, u32(engine.Format_Id.Jsonc))
	testing.expect(t, capi.stury_doc_node_count(doc) > 0)
	testing.expect(t, capi.stury_doc_facts(doc) & capi.STURY_FACT_COMMENT != 0)

	out_p: [^]u8
	out_n: c.size_t
	dropped: u32
	testing.expect_value(t, test_write(t, a, doc, u32(engine.Format_Id.Json), nil, &dropped), `{"a":1}`)
	testing.expect(t, dropped & capi.STURY_FACT_COMMENT != 0)
	capi.stury_doc_free(doc)

	// Convert + binary round-trips + dropped facts table.
	capi.stury_arena_reset(a)
	Conv_Case :: struct { src: string, from, to: u32, want_exact, want_sub: string, drop_req: u32, bin_fmt, bin_val_fmt: u32 }
	for tc in ([?]Conv_Case{
		{"# top\na = 10\nb = \"hi\"\n", u32(engine.Format_Id.Toml_1_0), u32(engine.Format_Id.Json), `{"a":10,"b":"hi"}`, "", capi.STURY_FACT_COMMENT, u32(engine.Format_Id.Cbor), 0},
		{`[{"a":1,"b":2},{"a":3}]`, u32(engine.Format_Id.Json), u32(engine.Format_Id.Csv), "", "", capi.STURY_FACT_ABSENT, 0, 0},
		{"# hdr\nname: ada\nage: 36\n", u32(engine.Format_Id.Yaml), u32(engine.Format_Id.Json), `{"name":"ada","age":36}`, "", capi.STURY_FACT_COMMENT, u32(engine.Format_Id.Msgpack_Compact), u32(engine.Format_Id.Msgpack)},
		{`<!DOCTYPE html><html><body><p>ada</p></body></html>`, u32(engine.Format_Id.Html), u32(engine.Format_Id.Json), "", `"ada"`, 0, 0, 0},
	}) {
		sp, sn := c_slice(tc.src)
		testing.expect_value(t, capi.stury_validate(a, sp, sn, tc.from, nil).code, capi.Err_Code.Ok)
		testing.expect_value(t, test_convert(a, sp, sn, tc.from, tc.to, nil, nil, &out_p, &out_n, &dropped).code, capi.Err_Code.Ok)
		if tc.want_exact != "" { testing.expect_value(t, string(out_p[:out_n]), tc.want_exact) }
		if tc.want_sub != "" { testing.expect(t, strings.contains(string(out_p[:out_n]), tc.want_sub)) }
		testing.expect_value(t, dropped & tc.drop_req, tc.drop_req)
		if tc.bin_fmt != 0 {
			bp: [^]u8; bn: c.size_t
			testing.expect_value(t, test_convert(a, out_p, out_n, tc.to, tc.bin_fmt, nil, nil, &bp, &bn, nil).code, capi.Err_Code.Ok)
			testing.expect(t, bn > 0)
			testing.expect_value(t, capi.stury_validate(a, bp, bn, tc.bin_fmt, nil).code, capi.Err_Code.Ok)
			read_fmt := tc.bin_val_fmt if tc.bin_val_fmt != 0 else tc.bin_fmt
			back_p: [^]u8; back_n: c.size_t
			testing.expect_value(t, test_convert(a, bp, bn, read_fmt, tc.to, nil, nil, &back_p, &back_n, nil).code, capi.Err_Code.Ok)
			testing.expect_value(t, string(back_p[:back_n]), tc.want_exact)
		}
	}

	// Syntax error produces `.Syntax` + exact offset + non-null arena message.
	bp, bn := c_slice(`{"a": }`)
	serr := capi.stury_validate(a, bp, bn, u32(engine.Format_Id.Json), nil)
	testing.expect_value(t, serr.code, capi.Err_Code.Syntax)
	testing.expect(t, serr.at != tape.NO_BYTE && serr.message != nil && len(serr.message) > 0)

	// Extended fact bits: `STURY_FACT_TEMPLATE_SYNTAX` (HCL template -> JSON) and
	// `STURY_FACT_FORMULA`, `STURY_FACT_MERGE`, `STURY_FACT_HIDDEN` (workbook extras -> XLSX).
	hcl_src := `msg = "hi ${name}"` + "\n"
	hcl_p, hcl_n := c_slice(hcl_src)
	hcl_doc := test_build(t, a, hcl_src, capi.STURY_FORMAT_HCL)
	testing.expect(t, capi.stury_doc_facts(hcl_doc) & capi.STURY_FACT_TEMPLATE_SYNTAX != 0)
	capi.stury_doc_free(hcl_doc)
	hcl_drop: u32
	testing.expect_value(t, test_convert(a, hcl_p, hcl_n, capi.STURY_FORMAT_HCL, capi.STURY_FORMAT_JSON, nil, nil, &out_p, &out_n, &hcl_drop).code, capi.Err_Code.Ok)
	testing.expect(t, hcl_drop & capi.STURY_FACT_TEMPLATE_SYNTAX != 0)

	xl_doc := test_build(t, a, `[{"a":1}]`, capi.STURY_FORMAT_JSON)
	xl_doc.flags += {.Formulas, .Merged_Cells, .Hidden_Content}
	xl_drop: u32
	_ = test_write(t, a, xl_doc, capi.STURY_FORMAT_XLSX, nil, &xl_drop)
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

	a := test_arena(t)
	defer capi.stury_arena_free(a)

	schema_src := `{"type":"object","required":["name","age"],"properties":{"name":{"type":"string","minLength":1},"age":{"type":"integer","minimum":0}}}`
	sc := test_schema_compile(t, a, schema_src)
	defer capi.stury_schema_free(sc)

	valid: bool
	cbor_ok := [?]u8{0xA2, 0x64, 'n', 'a', 'm', 'e', 0x63, 'a', 'd', 'a', 0x63, 'a', 'g', 'e', 0x18, 36}
	Schema_Case :: struct { data: []u8, fmt: u32, code: capi.Err_Code, valid: bool, sub1, sub2, sub3: string }
	for tc in ([?]Schema_Case{
		{transmute([]u8)string(`{"name":"ada","age":36}`), u32(engine.Format_Id.Json), .Ok, true, "", "", ""},
		{transmute([]u8)string("name = \"ada\"\nage = 36\n"), u32(engine.Format_Id.Toml_1_0), .Ok, true, "", "", ""},
		{cbor_ok[:], u32(engine.Format_Id.Cbor), .Ok, true, "", "", ""},
		{transmute([]u8)string(`{"name":"ada","age":-5}`), u32(engine.Format_Id.Json), .Schema_Invalid, false, "/age", "minimum", "at least 0"},
		{transmute([]u8)string(`{"name":"ada"}`), u32(engine.Format_Id.Json), .Schema_Invalid, false, "/", "required", "age"},
	}) {
		e := capi.stury_schema_check(a, sc, raw_data(tc.data), c.size_t(len(tc.data)), tc.fmt, nil, 0, &valid, nil, nil)
		testing.expect_value(t, e.code, tc.code)
		testing.expect_value(t, valid, tc.valid)
		if tc.sub1 != "" {
			testing.expect(t, e.message != nil)
			if e.message != nil {
				msg := string(e.message)
				testing.expectf(t, strings.contains(msg, tc.sub1) && strings.contains(msg, tc.sub2) && strings.contains(msg, tc.sub3), "got %q", msg)
			}
		}
	}

	// Malformed schema fails cleanly without leaks.
	bad_sc: ^schema_pkg.Compiled
	bsp, bsn := c_slice(`{not valid json`)
	e5 := capi.stury_schema_compile(a, bsp, bsn, capi.STURY_SCHEMA_JSON, &bad_sc)
	testing.expect_value(t, e5.code, capi.Err_Code.Syntax)
	testing.expect(t, bad_sc == nil)

	// Unsupported schema feature (>200-digit multipleOf divisor) maps to `.Unsupported` with `tape.NO_BYTE`.
	unsup_sc: ^schema_pkg.Compiled
	usp, usn := c_slice(`{"type":"number","multipleOf":111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111}`)
	e6 := capi.stury_schema_compile(a, usp, usn, capi.STURY_SCHEMA_JSON, &unsup_sc)
	testing.expect_value(t, e6.code, capi.Err_Code.Unsupported)
	testing.expect_value(t, e6.at, tape.NO_BYTE)
	testing.expect(t, unsup_sc == nil && e6.message != nil)
}

@(test)
capi_overlay_edit_and_commit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := test_arena(t)
	defer capi.stury_arena_free(a)

	src := "{\n  // keep comment\n  \"user\": {\"name\": \"old\", \"count\": 1},\n  \"items\": [10, 20, 30],\n  \"drop\": true,\n  \"a/b\": \"orig\"\n}\n"
	doc := test_build(t, a, src, u32(engine.Format_Id.Jsonc))
	defer capi.stury_doc_free(doc)

	ov := test_overlay_new(t, a, doc)
	defer capi.stury_overlay_free(ov)

	// set_string, set_int, set_json (on array element), RFC 6901 escaped key (~1 -> '/'), del_path.
	p1, n1 := c_slice("/user/name")
	v1, vn1 := c_slice("ada")
	testing.expect_value(t, test_set_string(a, ov, p1, n1, v1, vn1).code, capi.Err_Code.Ok)

	p2, n2 := c_slice("/user/count")
	testing.expect_value(t, test_set_int(a, ov, p2, n2, 99).code, capi.Err_Code.Ok)

	p3, n3 := c_slice("/items/1")
	v3, vn3 := c_slice("[1,2]")
	testing.expect_value(t, capi.stury_overlay_set_json(a, ov, p3, n3, v3, vn3).code, capi.Err_Code.Ok)

	p4, n4 := c_slice("/a~1b")
	v4, vn4 := c_slice("escaped")
	testing.expect_value(t, test_set_string(a, ov, p4, n4, v4, vn4).code, capi.Err_Code.Ok)

	p5, n5 := c_slice("/drop")
	testing.expect_value(t, capi.stury_overlay_del_path(a, ov, p5, n5).code, capi.Err_Code.Ok)

	// RFC 6901 `-` array append segment (repeated appends + nested object creation).
	p_app, n_app := c_slice("/items/-")
	testing.expect_value(t, test_set_int(a, ov, p_app, n_app, 40).code, capi.Err_Code.Ok)
	v_app, vn_app := c_slice("tail")
	testing.expect_value(t, test_set_string(a, ov, p_app, n_app, v_app, vn_app).code, capi.Err_Code.Ok)
	p_nested, n_nested := c_slice("/items/-/tag")
	v_nested, vn_nested := c_slice("ok")
	testing.expect_value(t, test_set_string(a, ov, p_nested, n_nested, v_nested, vn_nested).code, capi.Err_Code.Ok)

	// RFC 6901 `-` on an object is a literal member key `"-"`.
	p_dash_key, n_dash_key := c_slice("/user/-")
	testing.expect_value(t, test_set_int(a, ov, p_dash_key, n_dash_key, 7).code, capi.Err_Code.Ok)

	dropped: u32
	res_str := test_overlay_commit(t, a, ov, capi.FORMAT_UNKNOWN, 0, &dropped)
	testing.expect(t, strings.contains(res_str, "// keep comment"))
	testing.expect(t, strings.contains(res_str, `"ada"`))
	testing.expect(t, strings.contains(res_str, "99"))
	testing.expect(t, strings.contains(res_str, "[\n    1,\n    2\n  ]"), res_str)
	testing.expect(t, strings.contains(res_str, `"escaped"`))
	testing.expect(t, !strings.contains(res_str, `"drop"`))
	testing.expect(t, strings.contains(res_str, "40"))
	testing.expect(t, strings.contains(res_str, `"tail"`))
	testing.expect(t, strings.contains(res_str, `"tag"`))
	testing.expect(t, strings.contains(res_str, `"-"`))

	// Wrong container kind & invalid `-` targets return `.Edit_Refused` with accurate messages.
	p_arr_key, n_arr_key := c_slice("/items/foo")
	e_arr_key := test_set_int(a, ov, p_arr_key, n_arr_key, 1)
	testing.expect_value(t, e_arr_key.code, capi.Err_Code.Edit_Refused)
	testing.expect(t, e_arr_key.message != nil && strings.contains(string(e_arr_key.message), "array"))

	e_del_dash := capi.stury_overlay_del_path(a, ov, p_app, n_app)
	testing.expect_value(t, e_del_dash.code, capi.Err_Code.Edit_Refused)
	testing.expect(t, e_del_dash.message != nil && strings.contains(string(e_del_dash.message), "'-'"))

	p_scalar_dash, n_scalar_dash := c_slice("/user/count/-")
	e_scalar_dash := test_set_int(a, ov, p_scalar_dash, n_scalar_dash, 1)
	testing.expect_value(t, e_scalar_dash.code, capi.Err_Code.Edit_Refused)
	testing.expect(t, e_scalar_dash.message != nil && strings.contains(string(e_scalar_dash.message), "non-array"))

	p_scalar_child, n_scalar_child := c_slice("/user/count/x")
	e_scalar_child := test_set_int(a, ov, p_scalar_child, n_scalar_child, 1)
	testing.expect_value(t, e_scalar_child.code, capi.Err_Code.Edit_Refused)
	testing.expect(t, e_scalar_child.message != nil && strings.contains(string(e_scalar_child.message), "non-container"))

	// Invalid JSON Pointer (missing leading '/') returns `.Invalid_Arg`.
	bad_p, bad_n := c_slice("user/name")
	testing.expect_value(t, test_set_int(a, ov, bad_p, bad_n, 1).code, capi.Err_Code.Invalid_Arg)
}

@(private = "package")
C_Emit_Collector :: struct {
	ctx:           runtime.Context,
	using collect: testkit.Emit_Collect,
}

@(private = "package")
c_jq_cb :: proc "c" (ctx: rawptr, b: [^]u8, n: c.size_t) -> bool {
	if ctx == nil || n == 0 {
		return true
	}
	col := (^C_Emit_Collector)(ctx)
	context = col.ctx
	return testkit.emit_collect_push(&col.collect, b[:int(n)], "")
}

@(private = "package")
clear_c_collector :: proc(col: ^C_Emit_Collector) {
	testkit.emit_collect_clear(&col.collect)
}

@(private = "package")
free_c_collector :: proc(col: ^C_Emit_Collector) {
	testkit.emit_collect_destroy(&col.collect)
}

@(test)
capi_jq_and_jsonpath_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// jq compile + eval over JSON and TOML + early stop.
	jqp := test_query_compile(t, a, ".items[]", capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(jqp)

	in_json := `{"items":[10,20,30]}`
	ip, in_len := c_slice(in_json)
	col := C_Emit_Collector{ctx = context}
	defer free_c_collector(&col)
	e1 := capi.stury_query_eval(a, jqp, ip, in_len, u32(engine.Format_Id.Json), nil, c_jq_cb, &col)
	testing.expect_value(t, e1.code, capi.Err_Code.Ok)
	testing.expect_value(t, len(col.items), 3)
	testing.expect_value(t, col.items[0], "10")
	testing.expect_value(t, col.items[2], "30")

	// Early stop from callback yields `.Stopped`.
	stop_col := C_Emit_Collector{ctx = context, collect = {limit = 1}}
	defer free_c_collector(&stop_col)
	e2 := capi.stury_query_eval(a, jqp, ip, in_len, u32(engine.Format_Id.Json), nil, c_jq_cb, &stop_col)
	testing.expect_value(t, e2.code, capi.Err_Code.Stopped)
	testing.expect_value(t, len(stop_col.items), 1)

	// jq compile error yields `.Syntax` with arena message; unlocated compile error yields `tape.NO_BYTE`.
	bad_jqp: ^capi.Query_Handle
	bqp, bqn := c_slice(".a +")
	be := capi.stury_query_compile(a, bqp, bqn, capi.STURY_QUERY_JQ, &bad_jqp)
	testing.expect_value(t, be.code, capi.Err_Code.Syntax)
	testing.expect(t, bad_jqp == nil && be.message != nil && be.at != tape.NO_BYTE)

	unloc_jqp: ^capi.Query_Handle
	uqp, uqn := c_slice(`import "nonexistent_mod" as m; .`)
	ue := capi.stury_query_compile(a, uqp, uqn, capi.STURY_QUERY_JQ, &unloc_jqp)
	testing.expect_value(t, ue.code, capi.Err_Code.Syntax)
	testing.expect_value(t, ue.at, tape.NO_BYTE)
	testing.expect(t, unloc_jqp == nil && ue.message != nil)

	// Unknown query language returns `.Invalid_Arg`.
	bad_lang_p: ^capi.Query_Handle
	testing.expect_value(t, capi.stury_query_compile(a, ip, in_len, 99, &bad_lang_p).code, capi.Err_Code.Invalid_Arg)
	testing.expect(t, bad_lang_p == nil)

	// JSONPath compile + eval with STURY_EVAL_WHERE normalized paths over TOML.
	prog := test_query_compile(t, a, "$.items[*]", capi.STURY_QUERY_JSONPATH)
	defer capi.stury_query_free(prog)

	in_toml := "items = [10, 20, 30]\n"
	tp, tn := c_slice(in_toml)
	jp_col := C_Emit_Collector{ctx = context}
	defer free_c_collector(&jp_col)
	jp_where := capi.Eval_Opts{flags = capi.STURY_EVAL_WHERE}
	je1 := capi.stury_query_eval(a, prog, tp, tn, u32(engine.Format_Id.Toml_1_0), &jp_where, c_jq_cb, &jp_col)
	testing.expect_value(t, je1.code, capi.Err_Code.Ok)
	testing.expect_value(t, len(jp_col.items), 3)
	testing.expect_value(t, jp_col.items[1], `{"value":20,"path":"$['items'][1]"}`)

	// JSONPath without STURY_EVAL_WHERE emits raw compact values + early stop yields `.Stopped`.
	jp_stop := C_Emit_Collector{ctx = context, collect = {limit = 2}}
	defer free_c_collector(&jp_stop)
	je2 := capi.stury_query_eval(a, prog, tp, tn, u32(engine.Format_Id.Toml_1_0), nil, c_jq_cb, &jp_stop)
	testing.expect_value(t, je2.code, capi.Err_Code.Stopped)
	testing.expect_value(t, len(jp_stop.items), 2)
	testing.expect_value(t, jp_stop.items[0], "10")
	testing.expect_value(t, jp_stop.items[1], "20")

	// JSONPath rejects unknown eval flags and honors primary_opts.
	jp_bad_flags := capi.Eval_Opts{flags = u32(1) << 5}
	testing.expect_value(t, capi.stury_query_eval(a, prog, tp, tn, u32(engine.Format_Id.Toml_1_0), &jp_bad_flags, nil, nil).code, capi.Err_Code.Invalid_Arg)

	// JSONPath compile error yields `.Syntax`.
	bad_jp: ^capi.Query_Handle
	bjpp, bjpn := c_slice("not_starting_with_dollar")
	jbe := capi.stury_query_compile(a, bjpp, bjpn, capi.STURY_QUERY_JSONPATH, &bad_jp)
	testing.expect_value(t, jbe.code, capi.Err_Code.Syntax)
	testing.expect(t, bad_jp == nil && jbe.message != nil)

	// jq query over YAML and MessagePack.
	name_jqp := test_query_compile(t, a, ".name", capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(name_jqp)

	yp, yn := c_slice("# hdr\nname: ada\nage: 36\n")
	col_y := C_Emit_Collector{ctx = context}
	defer free_c_collector(&col_y)
	testing.expect_value(t, capi.stury_query_eval(a, name_jqp, yp, yn, u32(engine.Format_Id.Yaml), nil, c_jq_cb, &col_y).code, capi.Err_Code.Ok)
	testing.expect_value(t, len(col_y.items), 1)
	testing.expect_value(t, col_y.items[0], `"ada"`)

	mp_p: [^]u8
	mp_n: c.size_t
	testing.expect_value(t, test_convert(a, yp, yn, u32(engine.Format_Id.Yaml), u32(engine.Format_Id.Msgpack_Compact), nil, nil, &mp_p, &mp_n, nil).code, capi.Err_Code.Ok)
	col_m := C_Emit_Collector{ctx = context}
	defer free_c_collector(&col_m)
	testing.expect_value(t, capi.stury_query_eval(a, name_jqp, mp_p, mp_n, u32(engine.Format_Id.Msgpack), nil, c_jq_cb, &col_m).code, capi.Err_Code.Ok)
	testing.expect_value(t, len(col_m.items), 1)
	testing.expect_value(t, col_m.items[0], `"ada"`)
}

@(test)
capi_null_pointer_overflow_and_budget_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// All free/reset functions are safe on NULL.
	capi.stury_arena_reset(nil)
	capi.stury_arena_free(nil)
	capi.stury_doc_free(nil)
	capi.stury_schema_free(nil)
	capi.stury_overlay_free(nil)
	capi.stury_query_free(nil)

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
	testing.expect_value(t, capi.stury_write(nil, nil, u32(engine.Format_Id.Json), nil, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_write(a, nil, u32(engine.Format_Id.Json), nil, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, test_convert(nil, jp, jn, u32(engine.Format_Id.Json), u32(engine.Format_Id.Toml_1_0), nil, nil, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_schema_compile(a, jp, jn, capi.STURY_SCHEMA_JSON, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_schema_check(a, nil, jp, jn, u32(engine.Format_Id.Json), nil, 0, nil, nil, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_new(a, nil, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, test_set_int(a, nil, nil, 0, 1).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_del_path(a, nil, nil, 0).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_commit(nil, nil, capi.FORMAT_UNKNOWN, 0, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_commit(a, nil, capi.FORMAT_UNKNOWN, 0, &out_p, &out_n, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_query_compile(a, jp, jn, capi.STURY_QUERY_JQ, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_query_compile(a, jp, jn, capi.STURY_QUERY_JSONPATH, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_query_compile(a, jp, jn, capi.STURY_QUERY_SQL, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_query_compile(a, nil, 5, capi.STURY_QUERY_SQL, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_query_eval(a, nil, jp, jn, u32(engine.Format_Id.Json), nil, nil, nil).code, capi.Err_Code.Invalid_Arg)

	// Budget enforcement: depth, nodes, and steps return `.Budget`.
	nested := `[[[[1]]]]`
	np, nn := c_slice(nested)
	depth_b := capi.Build_Opts{budget = {depth = 2}}
	testing.expect_value(t, capi.stury_validate(a, np, nn, u32(engine.Format_Id.Json), &depth_b).code, capi.Err_Code.Budget)

	nodes_b := capi.Build_Opts{budget = {nodes = 2}}
	testing.expect_value(t, capi.stury_build(a, np, nn, u32(engine.Format_Id.Json), &nodes_b, &doc).code, capi.Err_Code.Budget)
	testing.expect(t, doc == nil)

	// Step budget in jq evaluator.
	jqp := test_query_compile(t, a, "range(10000)", capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(jqp)
	steps_b := capi.Eval_Opts{budget = {steps = 5}}
	nul_p, nul_n := c_slice("null")
	testing.expect_value(t, capi.stury_query_eval(a, jqp, nul_p, nul_n, u32(engine.Format_Id.Json), &steps_b, nil, nil).code, capi.Err_Code.Budget)

	// Evaluator memory budget returns `.Budget` (not `.No_Memory`) in both jq and JSONPath.
	grow_prog := test_query_compile(t, a, "[range(500)]", capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(grow_prog)
	mem_b := capi.Eval_Opts{budget = {memory = 512}}
	testing.expect_value(t, capi.stury_query_eval(a, grow_prog, nul_p, nul_n, u32(engine.Format_Id.Json), &mem_b, nil, nil).code, capi.Err_Code.Budget)

	jp_prog := test_query_compile(t, a, "$.a", capi.STURY_QUERY_JSONPATH)
	defer capi.stury_query_free(jp_prog)
	tiny_mem := capi.Eval_Opts{budget = {memory = 16}}
	jp_mem_err := capi.stury_query_eval(a, jp_prog, jp, jn, u32(engine.Format_Id.Json), &tiny_mem, nil, nil)
	testing.expect_value(t, jp_mem_err.code, capi.Err_Code.Budget)
	testing.expect(t, jp_mem_err.message != nil && strings.contains(string(jp_mem_err.message), "memory"))

	// JSONPath step budget exhaustion preserves specific step-budget detail.
	jp_desc_prog := test_query_compile(t, a, "$..*", capi.STURY_QUERY_JSONPATH)
	defer capi.stury_query_free(jp_desc_prog)
	jp_steps := capi.Eval_Opts{budget = {steps = 1}}
	jp_wide_p, jp_wide_n := c_slice(`{"a":[1,2,3,4,5],"b":[6,7,8,9,10]}`)
	jp_step_err := capi.stury_query_eval(a, jp_desc_prog, jp_wide_p, jp_wide_n, u32(engine.Format_Id.Json), &jp_steps, nil, nil)
	testing.expect_value(t, jp_step_err.code, capi.Err_Code.Budget)
	testing.expect(t, jp_step_err.message != nil && strings.contains(string(jp_step_err.message), "step"))

	// `stury_schema_check` budget exhaustion returns `.Budget`.
	sc := test_schema_compile(t, a, `{"type":"array"}`)
	defer capi.stury_schema_free(sc)
	arr_p, arr_n := c_slice(`[[[1]]]`)
	sc_opts := capi.Build_Opts{budget = capi.Budget{steps = 1}}
	sc_valid := true
	sc_err := capi.stury_schema_check(a, sc, arr_p, arr_n, u32(engine.Format_Id.Json), &sc_opts, 0, &sc_valid, nil, nil)
	testing.expect_value(t, sc_err.code, capi.Err_Code.Budget)
	testing.expect(t, !sc_valid)

	// jq `halt` maps to `.Halted` (distinct from callback `.Stopped`).
	halt_prog := test_query_compile(t, a, "halt", capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(halt_prog)
	testing.expect_value(t, capi.stury_query_eval(a, halt_prog, nul_p, nul_n, u32(engine.Format_Id.Json), nil, nil, nil).code, capi.Err_Code.Halted)
}

@(test)
capi_doc_survives_arena_reset_across_overlay_commits :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `stury_doc_t` is independently owned (freed by `stury_doc_free`), so resetting `a`
	// between build, overlay creation, and commits leaves `doc` and `ov` intact.
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	doc := test_build(t, a, "{\n  // header\n  \"k\": 1\n}\n", u32(engine.Format_Id.Jsonc))

	capi.stury_arena_reset(a)
	testing.expect(t, capi.stury_doc_node_count(doc) > 0)

	ov := test_overlay_new(t, a, doc)
	pk, pk_n := c_slice("/k")
	testing.expect_value(t, test_set_int(a, ov, pk, pk_n, 2).code, capi.Err_Code.Ok)

	capi.stury_arena_reset(a)
	out1 := test_overlay_commit(t, a, ov)
	testing.expect(t, strings.contains(out1, "// header"))
	testing.expect(t, strings.contains(out1, "2"))

	testing.expect_value(t, test_set_int(a, ov, pk, pk_n, 3).code, capi.Err_Code.Ok)
	capi.stury_arena_reset(a)
	out2 := test_overlay_commit(t, a, ov)
	testing.expect(t, strings.contains(out2, "3"))

	capi.stury_overlay_free(ov)
	capi.stury_arena_reset(a)
	capi.stury_doc_free(doc)
}

@(test)
capi_overlay_commit_cross_format_and_missing_del_path :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. TOML -> JSON cross-format overlay commit (preserves edits, converts bytes, reports dropped comments).
	{
		doc := test_build(t, a, "# header\na = 1\nb = \"hi\"\n", u32(engine.Format_Id.Toml_1_1))
		defer capi.stury_doc_free(doc)

		ov := test_overlay_new(t, a, doc)
		defer capi.stury_overlay_free(ov)

		pa, pan := c_slice("/a")
		testing.expect_value(t, test_set_int(a, ov, pa, pan, 42).code, capi.Err_Code.Ok)

		// Deleting a missing path is an idempotent no-op returning STURY_OK.
		pmiss, pmn := c_slice("/does/not/exist")
		testing.expect_value(t, capi.stury_overlay_del_path(a, ov, pmiss, pmn).code, capi.Err_Code.Ok)

		dropped: u32
		testing.expect_value(t, test_overlay_commit(t, a, ov, u32(engine.Format_Id.Json), 0, &dropped), `{"a":42,"b":"hi"}`)
		testing.expect(t, dropped & capi.STURY_FACT_COMMENT != 0)
	}

	// 2. JSON -> TOML cross-format overlay commit.
	{
		doc := test_build(t, a, `{"name":"ada","count":1}`, u32(engine.Format_Id.Json))
		defer capi.stury_doc_free(doc)

		ov := test_overlay_new(t, a, doc)
		defer capi.stury_overlay_free(ov)

		pc, pcn := c_slice("/count")
		testing.expect_value(t, test_set_int(a, ov, pc, pcn, 99).code, capi.Err_Code.Ok)

		got := test_overlay_commit(t, a, ov, u32(engine.Format_Id.Toml_1_1))
		testing.expect(t, strings.contains(got, `name = "ada"`) && strings.contains(got, `count = 99`))
		gp, gn := c_slice(got)
		testing.expect_value(t, capi.stury_validate(a, gp, gn, u32(engine.Format_Id.Toml_1_1), nil).code, capi.Err_Code.Ok)
	}

	// 3. JSON -> XML cross-format overlay commit (and unspellable multi-root JSON -> XML fails cleanly).
	{
		doc := test_build(t, a, `{"root":{"item":"old"}}`, u32(engine.Format_Id.Json))
		defer capi.stury_doc_free(doc)

		ov := test_overlay_new(t, a, doc)
		defer capi.stury_overlay_free(ov)

		pi, pin := c_slice("/root/item")
		vi, vin := c_slice("new")
		testing.expect_value(t, test_set_string(a, ov, pi, pin, vi, vin).code, capi.Err_Code.Ok)

		got := test_overlay_commit(t, a, ov, u32(engine.Format_Id.Xml))
		testing.expect_value(t, got, `<root><item>new</item></root>`)
		gp, gn := c_slice(got)
		testing.expect_value(t, capi.stury_validate(a, gp, gn, u32(engine.Format_Id.Xml), nil).code, capi.Err_Code.Ok)
	}
}

@(test)
capi_concurrent_shared_handles_across_four_threads :: proc(t: ^testing.T) {
	testkit.deadline(t)

	doc_src := "{\n  // shared doc\n  \"name\": \"ada\",\n  \"items\": [10, 20, 30]\n}\n"
	sql_src := `[{"svc":"api","status":500},{"svc":"web","status":200},{"svc":"api","status":503},{"svc":"db","status":404},{"svc":"auth","status":502}]`
	schema_src := `{"type":"object","required":["name","items"],"properties":{"name":{"type":"string"},"items":{"type":"array"}}}`
	jp_src := `$.items[*]`

	doc := test_build(t, nil, doc_src, capi.STURY_FORMAT_JSONC)
	defer capi.stury_doc_free(doc)

	schema := test_schema_compile(t, nil, schema_src)
	defer capi.stury_schema_free(schema)

	jqp := test_query_compile(t, nil, `.items[] | . + 1`, capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(jqp)

	jpp := test_query_compile(t, nil, jp_src, capi.STURY_QUERY_JSONPATH)
	defer capi.stury_query_free(jpp)

	sqlp := test_query_compile(t, nil, `SELECT svc, COUNT(*) AS n FROM input WHERE status >= 400 GROUP BY svc ORDER BY svc`, capi.STURY_QUERY_SQL)
	defer capi.stury_query_free(sqlp)

	Worker_Ctx :: struct {
		doc:      ^tape.Document,
		schema:   ^schema_pkg.Compiled,
		jqp:      ^capi.Query_Handle,
		jpp:      ^capi.Query_Handle,
		sqlp:     ^capi.Query_Handle,
		doc_src:  string,
		sql_src:  string,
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

	worker_fn :: proc(th: ^thread.Thread) {
		w := (^Worker_Ctx)(th.data)
		a := capi.stury_arena_new()
		if a == nil {
			w.failures += 1
			return
		}
		defer capi.stury_arena_free(a)

		in_p, in_n := c_slice(w.doc_src)
		sq_p, sq_n := c_slice(w.sql_src)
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
			if capi.stury_write(a, w.doc, capi.STURY_FORMAT_JSON, nil, &out, &out_len, &dropped).code != .Ok {
				w.failures += 1
			} else if string(out[:out_len]) != `{"name":"ada","items":[10,20,30]}` || (dropped & capi.STURY_FACT_COMMENT) == 0 {
				w.failures += 1
			}

			ov: ^edit.Overlay
			if capi.stury_overlay_new(a, w.doc, &ov).code != .Ok || ov == nil {
				w.failures += 1
			} else {
				if test_set_string(a, ov, ptr_name, ptr_n, new_name, new_n).code != .Ok {
					w.failures += 1
				}
				ov_out: [^]u8
				ov_len: c.size_t
				if capi.stury_overlay_commit(a, ov, capi.FORMAT_UNKNOWN, 0, &ov_out, &ov_len, nil).code != .Ok {
					w.failures += 1
				} else if !strings.contains(string(ov_out[:ov_len]), `"grace"`) || !strings.contains(string(ov_out[:ov_len]), "// shared doc") {
					w.failures += 1
				}
				capi.stury_overlay_free(ov)
			}

			// 2. Shared schema: valid JSONC + invalid JSON.
			valid := false
			if capi.stury_schema_check(a, w.schema, in_p, in_n, capi.STURY_FORMAT_JSONC, nil, 0, &valid, nil, nil).code != .Ok || !valid {
				w.failures += 1
			}
			valid = true
			if capi.stury_schema_check(a, w.schema, bp, bn, capi.STURY_FORMAT_JSON, nil, 0, &valid, nil, nil).code != .Schema_Invalid || valid {
				w.failures += 1
			}

			// 3. Shared jq program.
			jq_cnt := Counter{ok = true}
			if capi.stury_query_eval(a, w.jqp, in_p, in_n, capi.STURY_FORMAT_JSONC, nil, jq_cb, &jq_cnt).code != .Ok || jq_cnt.count != 3 || !jq_cnt.ok {
				w.failures += 1
			}

			// 4. Shared JSONPath program (with STURY_EVAL_WHERE).
			jp_cnt := Counter{ok = true}
			jp_w := capi.Eval_Opts{flags = capi.STURY_EVAL_WHERE}
			if capi.stury_query_eval(a, w.jpp, in_p, in_n, capi.STURY_FORMAT_JSONC, &jp_w, jq_cb, &jp_cnt).code != .Ok || jp_cnt.count != 3 || !jp_cnt.ok {
				w.failures += 1
			}

			// 5. Shared SQL program.
			sql_cnt := Counter{ok = true}
			if capi.stury_query_eval(a, w.sqlp, sq_p, sq_n, capi.STURY_FORMAT_JSON, nil, jq_cb, &sql_cnt).code != .Ok || sql_cnt.count != 3 || !sql_cnt.ok {
				w.failures += 1
			}
		}
	}

	THREADS :: 4
	ctxs: [THREADS]Worker_Ctx
	threads: [THREADS]^thread.Thread
	for i in 0 ..< THREADS {
		ctxs[i] = {doc = doc, schema = schema, jqp = jqp, jpp = jpp, sqlp = sqlp, doc_src = doc_src, sql_src = sql_src}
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

@(test)
capi_transparent_gzip_and_zstd_decompression :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := test_arena(t)
	defer capi.stury_arena_free(a)

	plain := `{"name":"bob","n":7}`
	gz, gz_err := engine.compress_bytes(.Gzip, transmute([]u8)plain)
	testing.expect_value(t, gz_err, engine.Compress_Error(nil))
	defer delete(gz)
	zs, zs_err := engine.compress_bytes(.Zstd, transmute([]u8)plain)
	testing.expect_value(t, zs_err, engine.Compress_Error(nil))
	defer delete(zs)

	schema := test_schema_compile(t, a, `{"type":"object","required":["name","n"],"properties":{"name":{"type":"string"},"n":{"type":"integer"}}}`)
	defer capi.stury_schema_free(schema)

	jqp := test_query_compile(t, a, `.name`, capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(jqp)

	jpp := test_query_compile(t, a, `$.n`, capi.STURY_QUERY_JSONPATH)
	defer capi.stury_query_free(jpp)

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
		testing.expect_value(t, test_convert(a, p, n, capi.STURY_FORMAT_JSON, capi.STURY_FORMAT_YAML, nil, nil, &out, &out_len, nil).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(string(out[:out_len]), "bob"))

		valid := false
		testing.expect_value(t, capi.stury_schema_check(a, schema, p, n, capi.STURY_FORMAT_JSON, nil, 0, &valid, nil, nil).code, capi.Err_Code.Ok)
		testing.expect(t, valid)

		c1 := C_Emit_Collector{ctx = context}
		defer free_c_collector(&c1)
		testing.expect_value(t, capi.stury_query_eval(a, jqp, p, n, capi.STURY_FORMAT_JSON, nil, c_jq_cb, &c1).code, capi.Err_Code.Ok)
		testing.expect(t, len(c1.items) == 1 && c1.items[0] == `"bob"`)

		c2 := C_Emit_Collector{ctx = context}
		defer free_c_collector(&c2)
		testing.expect_value(t, capi.stury_query_eval(a, jpp, p, n, capi.STURY_FORMAT_JSON, nil, c_jq_cb, &c2).code, capi.Err_Code.Ok)
		testing.expect(t, len(c2.items) == 1 && c2.items[0] == "7")

		// Budget limit enforced on decompression.
		tight := capi.Budget{memory = 8}
		tight_b := capi.Build_Opts{budget = tight}
		tight_e := capi.Eval_Opts{budget = tight}
		testing.expect_value(t, capi.stury_validate(a, p, n, capi.STURY_FORMAT_JSON, &tight_b).code, capi.Err_Code.Budget)
		testing.expect_value(t, capi.stury_query_eval(a, jqp, p, n, capi.STURY_FORMAT_JSON, &tight_e, c_jq_cb, &c1).code, capi.Err_Code.Budget)
	}

	// Corrupt compressed input and compressed invalid JSON report syntax errors cleanly without corrupt snippets.
	bad_gz, bgz_err := engine.compress_bytes(.Gzip, transmute([]u8)string(`{"bad":`))
	testing.expect_value(t, bgz_err, engine.Compress_Error(nil))
	defer delete(bad_gz)
	ebad := capi.stury_query_eval(a, jqp, raw_data(bad_gz), c.size_t(len(bad_gz)), capi.STURY_FORMAT_JSON, nil, c_jq_cb, nil)
	testing.expect_value(t, ebad.code, capi.Err_Code.Syntax)
	testing.expect(t, ebad.message != nil)

	trunc_gz := gz[:len(gz) - 3]
	etrunc := capi.stury_validate(a, raw_data(trunc_gz), c.size_t(len(trunc_gz)), capi.STURY_FORMAT_JSON, nil)
	testing.expect_value(t, etrunc.code, capi.Err_Code.Syntax)
}

@(test)
capi_sql_compile_eval_compression_errors_and_concurrency :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := test_arena(t)
	defer capi.stury_arena_free(a)

	rows_json := `[{"svc":"api","status":500,"bytes":300},{"svc":"web","status":200,"bytes":100},{"svc":"api","status":503,"bytes":700},{"svc":"db","status":404,"bytes":50},{"svc":"db","status":500,"bytes":150},{"svc":"auth","status":502,"bytes":400}]`
	rp, rn := c_slice(rows_json)

	// 1. Valid SELECT / WHERE / GROUP BY / ORDER BY / LIMIT.
	{
		prog := test_query_compile(t, a, `SELECT svc, COUNT(*) AS cnt, SUM(bytes) AS total FROM input WHERE status >= 400 GROUP BY svc ORDER BY total DESC LIMIT 2`, capi.STURY_QUERY_SQL)
		defer capi.stury_query_free(prog)

		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		ev := capi.stury_query_eval(a, prog, rp, rn, capi.STURY_FORMAT_JSON, nil, c_jq_cb, &col)
		testing.expect_value(t, ev.code, capi.Err_Code.Ok)
		testing.expect_value(t, len(col.items), 2)
		if len(col.items) == 2 {
			testing.expect_value(t, col.items[0], `{"svc":"api","cnt":2,"total":1000}`)
			testing.expect_value(t, col.items[1], `{"svc":"auth","cnt":1,"total":400}`)
		}

		// Early stop returning false from emit callback yields `.Stopped`.
		stop_col := C_Emit_Collector{ctx = context, collect = {limit = 1}}
		defer free_c_collector(&stop_col)
		ev_stop := capi.stury_query_eval(a, prog, rp, rn, capi.STURY_FORMAT_JSON, nil, c_jq_cb, &stop_col)
		testing.expect_value(t, ev_stop.code, capi.Err_Code.Stopped)
		testing.expect_value(t, len(stop_col.items), 1)

		// Transparent gzip and zstd decompression.
		gz, gz_err := engine.compress_bytes(.Gzip, transmute([]u8)rows_json)
		testing.expect_value(t, gz_err, engine.Compress_Error(nil))
		defer delete(gz)
		zs, zs_err := engine.compress_bytes(.Zstd, transmute([]u8)rows_json)
		testing.expect_value(t, zs_err, engine.Compress_Error(nil))
		defer delete(zs)
		for payload in ([2][]u8{gz, zs}) {
			zcol := C_Emit_Collector{ctx = context}
			defer free_c_collector(&zcol)
			zev := capi.stury_query_eval(a, prog, raw_data(payload), c.size_t(len(payload)), capi.STURY_FORMAT_JSON, nil, c_jq_cb, &zcol)
			testing.expect_value(t, zev.code, capi.Err_Code.Ok)
			testing.expect_value(t, len(zcol.items), 2)
			if len(zcol.items) == 2 {
				testing.expect_value(t, zcol.items[0], `{"svc":"api","cnt":2,"total":1000}`)
				testing.expect_value(t, zcol.items[1], `{"svc":"auth","cnt":1,"total":400}`)
			}
			// Tight memory budget enforced during decompression.
			tight := capi.Eval_Opts{budget = {memory = 8}}
			testing.expect_value(t, capi.stury_query_eval(a, prog, raw_data(payload), c.size_t(len(payload)), capi.STURY_FORMAT_JSON, &tight, nil, nil).code, capi.Err_Code.Budget)
		}

		// Compressed invalid JSON returns `.Syntax` cleanly.
		bad_gz, bgz_err := engine.compress_bytes(.Gzip, transmute([]u8)string(`[{"bad":`))
		testing.expect_value(t, bgz_err, engine.Compress_Error(nil))
		defer delete(bad_gz)
		ebad := capi.stury_query_eval(a, prog, raw_data(bad_gz), c.size_t(len(bad_gz)), capi.STURY_FORMAT_JSON, nil, nil, nil)
		testing.expect_value(t, ebad.code, capi.Err_Code.Syntax)
		testing.expect(t, ebad.message != nil)
	}

	// 2. Compile errors (syntax and semantic) yield `.Syntax` with non-null message and nil out pointer.
	{
		bad_prog: ^capi.Query_Handle
		sp, sn := c_slice(`SELECT FROM`)
		e_syn := capi.stury_query_compile(a, sp, sn, capi.STURY_QUERY_SQL, &bad_prog)
		testing.expect_value(t, e_syn.code, capi.Err_Code.Syntax)
		testing.expect(t, bad_prog == nil && e_syn.message != nil && len(e_syn.message) > 0)

		sem_p, sem_n := c_slice(`SELECT svc FROM input WHERE COUNT(*) > 1`)
		e_sem := capi.stury_query_compile(a, sem_p, sem_n, capi.STURY_QUERY_SQL, &bad_prog)
		testing.expect_value(t, e_sem.code, capi.Err_Code.Syntax)
		testing.expect(t, bad_prog == nil && e_sem.message != nil && len(e_sem.message) > 0)
	}

	// 3. Runtime error (`1 / 0`) yields `.Query_Runtime` with message and zero leaks.
	{
		div_prog := test_query_compile(t, a, `SELECT 1 / 0 AS bad FROM input`, capi.STURY_QUERY_SQL)
		defer capi.stury_query_free(div_prog)

		re := capi.stury_query_eval(a, div_prog, rp, rn, capi.STURY_FORMAT_JSON, nil, nil, nil)
		testing.expect_value(t, re.code, capi.Err_Code.Query_Runtime)
		testing.expect(t, re.message != nil && len(re.message) > 0)
	}

	// 4. Step budget exhaustion yields `.Budget`; overflow/invalid args yield `.Invalid_Arg`.
	{
		step_prog := test_query_compile(t, a, `SELECT svc, bytes + 1 AS b FROM input`, capi.STURY_QUERY_SQL)
		defer capi.stury_query_free(step_prog)

		sb := capi.Eval_Opts{budget = {steps = 2}}
		testing.expect_value(t, capi.stury_query_eval(a, step_prog, rp, rn, capi.STURY_FORMAT_JSON, &sb, nil, nil).code, capi.Err_Code.Budget)

		huge := ~c.size_t(0)
		testing.expect_value(t, capi.stury_query_eval(a, step_prog, rp, huge, capi.STURY_FORMAT_JSON, nil, nil, nil).code, capi.Err_Code.Invalid_Arg)
		testing.expect_value(t, capi.stury_query_eval(a, step_prog, rp, rn, capi.FORMAT_UNKNOWN, nil, nil, nil).code, capi.Err_Code.Invalid_Arg)

		// Early stop on streaming query returns `.Stopped` (while SQL LIMIT returns `.Ok`).
		stop_col := C_Emit_Collector{ctx = context, collect = {limit = 2}}
		defer free_c_collector(&stop_col)
		testing.expect_value(t, capi.stury_query_eval(a, step_prog, rp, rn, capi.STURY_FORMAT_JSON, nil, c_jq_cb, &stop_col).code, capi.Err_Code.Stopped)
		testing.expect_value(t, len(stop_col.items), 2)
	}
}

@(test)
capi_all_formats_sheet_and_edge_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	a := test_arena(t)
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
	Path_Fmt :: struct { path: string, want: u32 }
	for tc in ([?]Path_Fmt{
		{"table.arrow", capi.STURY_FORMAT_ARROW},
		{"stream.arrows", capi.STURY_FORMAT_ARROW_STREAM},
		{"data.parquet", capi.STURY_FORMAT_PARQUET},
		{"book.xlsx", capi.STURY_FORMAT_XLSX},
		{"sheet.ods", capi.STURY_FORMAT_ODS},
	}) {
		p, n := c_slice(tc.path)
		testing.expect_value(t, capi.stury_format_of_path(p, n), tc.want)
	}

	// 2. XLSX & ODS round-trip + build + write + SQL & jq eval.
	{
		rows := `[{"id":1,"city":"Prague"},{"id":2,"city":"Oslo"}]`
		rp, rn := c_slice(rows)
		xlsx_p: [^]u8
		xlsx_n: c.size_t
		testing.expect_value(t, test_convert(a, rp, rn, capi.STURY_FORMAT_JSON, capi.STURY_FORMAT_XLSX, nil, nil, &xlsx_p, &xlsx_n, nil).code, capi.Err_Code.Ok)
		testing.expect(t, xlsx_p != nil && xlsx_n > 22)
		testing.expect_value(t, capi.stury_format_detect(xlsx_p, xlsx_n), capi.STURY_FORMAT_XLSX)
		testing.expect_value(t, capi.stury_validate(a, xlsx_p, xlsx_n, capi.STURY_FORMAT_XLSX, nil).code, capi.Err_Code.Ok)

		ods_p: [^]u8
		ods_n: c.size_t
		testing.expect_value(t, test_convert(a, xlsx_p, xlsx_n, capi.STURY_FORMAT_XLSX, capi.STURY_FORMAT_ODS, nil, nil, &ods_p, &ods_n, nil).code, capi.Err_Code.Ok)
		testing.expect(t, ods_p != nil && ods_n > 22)
		testing.expect_value(t, capi.stury_format_detect(ods_p, ods_n), capi.STURY_FORMAT_ODS)

		doc: ^tape.Document
		testing.expect_value(t, capi.stury_build(a, ods_p, ods_n, capi.STURY_FORMAT_ODS, nil, &doc).code, capi.Err_Code.Ok)
		testing.expect(t, doc != nil && capi.stury_doc_node_count(doc) > 0)
		defer capi.stury_doc_free(doc)

		testing.expect_value(t, test_write(t, a, doc, capi.STURY_FORMAT_JSON), rows)

		sprog := test_query_compile(t, a, `SELECT city FROM input WHERE id = 2`, capi.STURY_QUERY_SQL)
		defer capi.stury_query_free(sprog)
		col := C_Emit_Collector{ctx = context}
		defer free_c_collector(&col)
		testing.expect_value(t, capi.stury_query_eval(a, sprog, xlsx_p, xlsx_n, capi.STURY_FORMAT_XLSX, nil, c_jq_cb, &col).code, capi.Err_Code.Ok)
		testing.expect_value(t, len(col.items), 1)
		if len(col.items) == 1 {
			testing.expect_value(t, col.items[0], `{"city":"Oslo"}`)
		}
	}

	// 3. Embedded NUL bytes in diagnostics are sanitized rather than silently truncating C strings.
	{
		np, nn := c_slice(`null`)
		Nul_Case :: struct { q, want: string }
		for tc in ([?]Nul_Case{
			{`error("\u0000boom")`, "?boom"},
			{`error("left\u0000right")`, "left?right"},
		}) {
			prog := test_query_compile(t, a, tc.q, capi.STURY_QUERY_JQ)
			defer capi.stury_query_free(prog)
			ev := capi.stury_query_eval(a, prog, np, nn, capi.STURY_FORMAT_JSON, nil, nil, nil)
			testing.expect_value(t, ev.code, capi.Err_Code.Query_Runtime)
			testing.expect(t, ev.message != nil && strings.contains(string(ev.message), tc.want))
		}

		sc := test_schema_compile(t, a, `{"type":"object","required":["a\u0000b"]}`)
		defer capi.stury_schema_free(sc)
		emp_p, emp_n := c_slice(`{}`)
		es := capi.stury_schema_check(a, sc, emp_p, emp_n, capi.STURY_FORMAT_JSON, nil, 0, nil, nil, nil)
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
		jpp: ^capi.Query_Handle
		ejp := capi.stury_query_compile(nil, jp_p, jp_n, capi.STURY_QUERY_JSONPATH, &jpp)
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
		sqp: ^capi.Query_Handle
		esql := capi.stury_query_compile(nil, sq_p, sq_n, capi.STURY_QUERY_SQL, &sqp)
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
		doc := test_build(t, a, big, capi.STURY_FORMAT_JSON)
		defer capi.stury_doc_free(doc)

		ov := test_overlay_new(t, a, doc)
		defer capi.stury_overlay_free(ov)

		pk, pkn := c_slice("/obj/k75")
		testing.expect_value(t, test_set_int(a, ov, pk, pkn, 750).code, capi.Err_Code.Ok)
		pa, pan := c_slice("/arr/75")
		testing.expect_value(t, test_set_int(a, ov, pa, pan, 751).code, capi.Err_Code.Ok)
		papp, pappn := c_slice("/arr/-")
		testing.expect_value(t, test_set_int(a, ov, papp, pappn, 800).code, capi.Err_Code.Ok)

		// Leading-zero and negative array indices refuse cleanly; OOB delete is a no-op; deleting root refuses cleanly.
		plz, plzn := c_slice("/arr/01")
		testing.expect_value(t, test_set_int(a, ov, plz, plzn, 1).code, capi.Err_Code.Edit_Refused)
		pneg, pnegn := c_slice("/arr/-1")
		testing.expect_value(t, test_set_int(a, ov, pneg, pnegn, 1).code, capi.Err_Code.Edit_Refused)
		poob, poobn := c_slice("/arr/999")
		testing.expect_value(t, capi.stury_overlay_del_path(a, ov, poob, poobn).code, capi.Err_Code.Ok)
		// G211-F01: delete through a scalar is a STURY_OK no-op and must not delete the parent scalar.
		pscalar, pscalarn := c_slice("/k75/sub")
		testing.expect_value(t, capi.stury_overlay_del_path(a, ov, pscalar, pscalarn).code, capi.Err_Code.Ok)
		pnonidx, pnonidxn := c_slice("/arr/foo")
		testing.expect_value(t, capi.stury_overlay_del_path(a, ov, pnonidx, pnonidxn).code, capi.Err_Code.Ok)
		root_buf := [1]u8{0}
		testing.expect_value(t, capi.stury_overlay_del_path(a, ov, &root_buf[0], 0).code, capi.Err_Code.Edit_Refused)
		testing.expect_value(t, capi.stury_overlay_del_path(a, ov, nil, 0).code, capi.Err_Code.Invalid_Arg)

		got := test_overlay_commit(t, a, ov)
		testing.expect(t, strings.contains(got, `"k75":750`) && strings.contains(got, `751`) && strings.contains(got, `800`))

		// Partially-NULL output parameters still zero the non-NULL out-param on error.
		stale_p := raw_data(big)
		stale_n := c.size_t(42)
		stale_d := u32(7)
		testing.expect_value(t, capi.stury_write(a, doc, capi.STURY_FORMAT_JSON, nil, &stale_p, nil, &stale_d).code, capi.Err_Code.Invalid_Arg)
		testing.expect(t, stale_p == nil && stale_d == 0)
		testing.expect_value(t, capi.stury_write(a, doc, capi.STURY_FORMAT_JSON, nil, nil, &stale_n, nil).code, capi.Err_Code.Invalid_Arg)
		testing.expect_value(t, stale_n, c.size_t(0))
	}
}

@(test)
capi_overlay_set_json_rejects_sibling_injection_and_dag_output_respects_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1-2. JSON and TOML sibling-key injection payloads are rejected at assignment by `stury_overlay_set_json`.
	Inj_Case :: struct { label, src, raw: string, fmt: u32 }
	for tc in ([?]Inj_Case{
		{"JSON", `{"a":0}`, `1,"admin":{}`, capi.STURY_FORMAT_JSON},
		{"TOML", "a = 0\n", "1\nadmin = true", u32(engine.Format_Id.Toml_1_1)},
	}) {
		doc := test_build(t, a, tc.src, tc.fmt)
		defer capi.stury_doc_free(doc)
		ov := test_overlay_new(t, a, doc)
		defer capi.stury_overlay_free(ov)
		pp, pn := c_slice("/a")
		rp, rn := c_slice(tc.raw)
		err := capi.stury_overlay_set_json(a, ov, pp, pn, rp, rn)
		testing.expectf(t, err.code == .Syntax, "%s sibling injection via set_json must fail with Syntax, got %v", tc.label, err.code)
	}

	// 3. Shared-DAG jq output expansion must trip `budget.memory` instead of OOMing.
	{
		jqp := test_query_compile(t, a, `[0] | reduce range(24) as $_ (.; [., .])`, capi.STURY_QUERY_JQ)
		defer capi.stury_query_free(jqp)
		ip, in_ := c_slice("0")
		b := capi.Eval_Opts{budget = {depth = 64, memory = 65536, steps = 1000}}
		err := capi.stury_query_eval(a, jqp, ip, in_, capi.STURY_FORMAT_JSON, &b, nil, nil)
		testing.expect_value(t, err.code, capi.Err_Code.Budget)
	}
}

@(test)
capi_html_rewriter_reclaims_unfired_end_tag_bridges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	sink_noop :: proc "c" (_: rawptr, _: [^]u8, _: c.size_t) -> bool { return true }
	on_end :: proc "c" (ctx: rawptr, _: ^engine.Html_Rewriter_End_Tag) -> bool {
		(^int)(ctx)^ += 1
		return true
	}
	on_void :: proc "c" (ctx: rawptr, el: ^engine.Html_Rewriter_Element) -> bool {
		return capi.stury_html_el_on_end_tag(el, on_end, ctx).code == .Ok
	}
	on_rm :: proc "c" (ctx: rawptr, el: ^engine.Html_Rewriter_Element) -> bool {
		if capi.stury_html_el_on_end_tag(el, on_end, ctx).code != .Ok { return false }
		capi.stury_html_el_remove(el)
		return true
	}
	on_keep :: proc "c" (ctx: rawptr, el: ^engine.Html_Rewriter_Element) -> bool {
		if capi.stury_html_el_on_end_tag(el, on_end, ctx).code != .Ok { return false }
		capi.stury_html_el_remove_and_keep_content(el)
		return true
	}
	on_rep :: proc "c" (ctx: rawptr, el: ^engine.Html_Rewriter_Element) -> bool {
		if capi.stury_html_el_on_end_tag(el, on_end, ctx).code != .Ok { return false }
		p, n := c_slice("X")
		return capi.stury_html_el_insert(el, capi.STURY_HTML_POS_REPLACE, p, n, false).code == .Ok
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
		testing.expect_value(t, len(rw.inner.stack), 0)
	}
	testing.expect_value(t, capi.stury_html_rewriter_end(a, rw).code, capi.Err_Code.Ok)
	testing.expect_value(t, len(rw.inner.stack), 0)
	testing.expect_value(t, hits, 50)
}

@(test)
capi_fmt_range :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1-3. JSON, YAML, and TOML range splices keep bytes and comments outside the selection untouched.
	Range_Case :: struct {
		src, want:            string,
		fmt:                  u32,
		sl, sc, el, ec:       u32,
		has_opts:             bool,
		opts:                 capi.Write_Opts,
	}
	for tc in ([?]Range_Case{
		{
			src = "{\n  \"keep\":   [1,   2,3],\n  \"fmt\": {\"z\":1,\"a\":2}\n}\n",
			want = "{\n  \"keep\":   [1,   2,3],\n  \"fmt\": {\n    \"a\": 2,\n    \"z\": 1\n  }\n}\n",
			fmt = u32(engine.Format_Id.Json), sl = 3, sc = 1, el = 3, ec = 24,
			has_opts = true, opts = {indent = 2, flags = capi.STURY_WRITE_SORT_KEYS},
		},
		{
			src = "# top comment\nkeep:   [1,  2]\nfmt: {b:   2,a:   1}\n",
			want = "# top comment\nkeep:   [1,  2]\nfmt: {b: 2, a: 1}\n",
			fmt = u32(engine.Format_Id.Yaml), sl = 3, sc = 1, el = 3, ec = 21,
		},
		{
			src = "# keep header\nkeep   =   1\n[srv]\nhost=\"localhost\"\nport=8080\n",
			want = "# keep header\nkeep   =   1\n[srv]\nhost = \"localhost\"\nport=8080\n",
			fmt = u32(engine.Format_Id.Toml_1_1), sl = 4, sc = 1, el = 4, ec = 17,
		},
	}) {
		p, n := c_slice(tc.src)
		out: [^]u8
		out_len: c.size_t
		o_local := tc.opts
		opts_p := &o_local if tc.has_opts else nil
		err := capi.stury_fmt_range(a, p, n, tc.fmt, tc.sl, tc.sc, tc.el, tc.ec, opts_p, nil, &out, &out_len)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out[:out_len]), tc.want)
	}

	// 4. Error handling: out-of-range, invalid range (start > end, 0 line/col), unsupported format, null args.
	{
		src := "{\"a\": 1}\n"
		p, n := c_slice(src)
		out: [^]u8; out_len: c.size_t
		jf := u32(engine.Format_Id.Json)
		Range_Err :: struct { a: ^capi.Arena, p: [^]u8, n: c.size_t, fmt: u32, sl, sc, el, ec: u32, out: ^[^]u8, want: capi.Err_Code }
		for tc in ([?]Range_Err{
			{a, p, n, jf, 10, 1, 12, 1, &out, .Invalid_Arg},
			{a, p, n, jf, 1, 5, 1, 2, &out, .Invalid_Arg},
			{a, p, n, jf, 0, 1, 1, 2, &out, .Invalid_Arg},
			{a, p, n, u32(engine.Format_Id.Cbor), 1, 1, 1, 2, &out, .Unsupported},
			{a, p, n, capi.FORMAT_UNKNOWN, 1, 1, 1, 2, &out, .Invalid_Arg},
			{nil, p, n, jf, 1, 1, 1, 2, &out, .Invalid_Arg},
			{a, p, n, jf, 1, 1, 1, 2, nil, .Invalid_Arg},
			{a, nil, 5, jf, 1, 1, 1, 2, &out, .Invalid_Arg},
		}) {
			testing.expect_value(t, capi.stury_fmt_range(tc.a, tc.p, tc.n, tc.fmt, tc.sl, tc.sc, tc.el, tc.ec, nil, nil, tc.out, &out_len).code, tc.want)
		}
	}

	// 5. YAML block value after `# comment` preserves nested indentation; zero-width whitespace & comment-only ranges stay untouched.
	{
		src := "a: # keep\n  x: 1\n  y: 2\ntail:   [1,  2]\n"
		p, n := c_slice(src)
		out: [^]u8
		out_len: c.size_t
		err := capi.stury_fmt_range(a, p, n, u32(engine.Format_Id.Yaml), 1, 1, 3, 7, nil, nil, &out, &out_len)
		testing.expect_value(t, err.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out[:out_len]), src)

		src2 := "keep:   [1,  2]\na: # keep\n  z: 2\n  x: 1\n"
		p2, n2 := c_slice(src2)
		opts := capi.Write_Opts{indent = 2, flags = capi.STURY_WRITE_SORT_KEYS}
		err2 := capi.stury_fmt_range(a, p2, n2, u32(engine.Format_Id.Yaml), 2, 1, 4, 7, &opts, nil, &out, &out_len)
		testing.expect_value(t, err2.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out[:out_len]), "keep:   [1,  2]\na: # keep\n  x: 1\n  z: 2\n")

		// Invalid `Write_Opts` flags and `Build_Opts` forwarding.
		bad_flags := capi.Write_Opts{flags = u32(1) << 15}
		testing.expect_value(t, capi.stury_fmt_range(a, p2, n2, u32(engine.Format_Id.Yaml), 2, 1, 4, 7, &bad_flags, nil, &out, &out_len).code, capi.Err_Code.Invalid_Arg)

		bad_bopts := capi.Build_Opts{flags = u32(1) << 20}
		testing.expect_value(t, capi.stury_fmt_range(a, p2, n2, u32(engine.Format_Id.Yaml), 2, 1, 4, 7, nil, &bad_bopts, &out, &out_len).code, capi.Err_Code.Invalid_Arg)
		tight_bopts := capi.Build_Opts{budget = {depth = 1}}
		testing.expect_value(t, capi.stury_fmt_range(a, p2, n2, u32(engine.Format_Id.Yaml), 2, 1, 4, 7, nil, &tight_bopts, &out, &out_len).code, capi.Err_Code.Budget)

		cmt_src := "# header comment\nkeep:   [1,  2]\n"
		pc, nc := c_slice(cmt_src)
		// Comment-only selection
		err_c := capi.stury_fmt_range(a, pc, nc, u32(engine.Format_Id.Yaml), 1, 1, 1, 17, nil, nil, &out, &out_len)
		testing.expect_value(t, err_c.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out[:out_len]), cmt_src)
		// Zero-width whitespace cursor (space after `keep:`)
		err_ws := capi.stury_fmt_range(a, pc, nc, u32(engine.Format_Id.Yaml), 2, 6, 2, 6, nil, nil, &out, &out_len)
		testing.expect_value(t, err_ws.code, capi.Err_Code.Ok)
		testing.expect_value(t, string(out[:out_len]), cmt_src)
	}
}

@(test)
capi_sq_query_and_overlay :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. Compile and evaluate an `sq` query expression across YAML (including comments) + STURY_EVAL_WHERE.
	yaml_src := "# header\nservices:\n  - name: api\n    replicas: 3\n  - name: web # edge\n    replicas: 2\n"
	q_src := `for s in input.services where s.replicas >= 2 { yield { s.name, note: first(s.name.@comment_inline) ?? null } }`
	qp, qn := c_slice(q_src)
	prog: ^capi.Query_Handle
	testing.expect_value(t, capi.stury_query_compile(a, qp, qn, capi.STURY_QUERY_SQ, &prog).code, capi.Err_Code.Ok)
	defer capi.stury_query_free(prog)

	Col :: struct {
		vals:  [dynamic]string,
		alloc: runtime.Allocator,
	}
	collect_cb :: proc "c" (ctx: rawptr, ptr: [^]u8, n: c.size_t) -> bool {
		context = runtime.default_context()
		col := (^Col)(ctx)
		append(&col.vals, strings.clone(string(ptr[:n]), col.alloc))
		return true
	}

	col := Col{vals = make([dynamic]string, context.allocator), alloc = context.allocator}
	defer {
		for s in col.vals { delete(s, col.alloc) }
		delete(col.vals)
	}
	yp, yn := c_slice(yaml_src)
	testing.expect_value(t, capi.stury_query_eval(a, prog, yp, yn, u32(engine.Format_Id.Yaml), nil, collect_cb, &col).code, capi.Err_Code.Ok)
	testing.expect_value(t, len(col.vals), 2)
	if len(col.vals) == 2 {
		testing.expect_value(t, col.vals[0], `{"name":"api","note":null}`)
		testing.expect_value(t, col.vals[1], `{"name":"web","note":"edge"}`)
	}

	// STURY_EVAL_WHERE provenance on an sq leaf projection.
	wp, wn := c_slice(`input.services[1].name`)
	wprog: ^capi.Query_Handle
	testing.expect_value(t, capi.stury_query_compile(a, wp, wn, capi.STURY_QUERY_SQ, &wprog).code, capi.Err_Code.Ok)
	defer capi.stury_query_free(wprog)
	wcol := Col{vals = make([dynamic]string, context.allocator), alloc = context.allocator}
	defer {
		for s in wcol.vals { delete(s, wcol.alloc) }
		delete(wcol.vals)
	}
	wopts := capi.Eval_Opts{flags = capi.STURY_EVAL_WHERE}
	testing.expect_value(t, capi.stury_query_eval(a, wprog, yp, yn, u32(engine.Format_Id.Yaml), &wopts, collect_cb, &wcol).code, capi.Err_Code.Ok)
	testing.expect_value(t, len(wcol.vals), 1)
	if len(wcol.vals) == 1 {
		testing.expect(t, strings.contains(wcol.vals[0], `"value":"web"`), wcol.vals[0])
		testing.expect(t, strings.contains(wcol.vals[0], `"path":"/services/1/name"`), wcol.vals[0])
		testing.expect(t, strings.contains(wcol.vals[0], `"line":5`), wcol.vals[0])
	}

	// 2. External source resolution via `opts.resolve` in `sq`.
	src_q := `for s in input.services { join o in sources.owners on s.name == o.svc; yield { s.name, o.owner } }`
	sqp, sqn := c_slice(src_q)
	sprog: ^capi.Query_Handle
	testing.expect_value(t, capi.stury_query_compile(a, sqp, sqn, capi.STURY_QUERY_SQ, &sprog).code, capi.Err_Code.Ok)
	defer capi.stury_query_free(sprog)

	Res_Ctx :: struct { csv: string }
	resolve_owners :: proc "c" (ctx: rawptr, name: [^]u8, nlen: c.size_t, out_b: ^[^]u8, out_n: ^c.size_t, out_fmt: ^u32, out_opts: ^capi.Build_Opts) -> bool {
		if string(name[:nlen]) != "owners" { return false }
		rc := (^Res_Ctx)(ctx)
		out_b^ = raw_data(rc.csv)
		out_n^ = c.size_t(len(rc.csv))
		out_fmt^ = u32(engine.Format_Id.Csv)
		return true
	}
	rctx := Res_Ctx{csv = "svc,owner\napi,ada\nweb,grace\n"}
	ropts := capi.Eval_Opts{resolve = resolve_owners, resolve_ctx = &rctx}
	scol := Col{vals = make([dynamic]string, context.allocator), alloc = context.allocator}
	defer {
		for s in scol.vals { delete(s, scol.alloc) }
		delete(scol.vals)
	}
	testing.expect_value(t, capi.stury_query_eval(a, sprog, yp, yn, u32(engine.Format_Id.Yaml), &ropts, collect_cb, &scol).code, capi.Err_Code.Ok)
	testing.expect_value(t, len(scol.vals), 2)
	if len(scol.vals) == 2 {
		testing.expect_value(t, scol.vals[0], `{"name":"api","owner":"ada"}`)
		testing.expect_value(t, scol.vals[1], `{"name":"web","owner":"grace"}`)
	}

	// 3. `stury_overlay_apply_sq` preserves comments/layout and chains with `stury_overlay_set_json`.
	toml_src := "[server]\nhost = \"a.example\" # primary\nport = 8080\n"
	doc := test_build(t, a, toml_src, u32(engine.Format_Id.Toml_1_1))
	defer capi.stury_doc_free(doc)
	ov := test_overlay_new(t, a, doc)
	defer capi.stury_overlay_free(ov)

	// Pre-seed an overlay edit, then apply an `sq` update block on top of it.
	hp, hn := c_slice(`"b.example"`)
	ptp, ptn := c_slice("/server/host")
	testing.expect_value(t, capi.stury_overlay_set_json(a, ov, ptp, ptn, hp, hn).code, capi.Err_Code.Ok)

	upd_src := `update { set input.server.port = 9090; insert tls = true after input.server.port }`
	up, un := c_slice(upd_src)
	uprog: ^capi.Query_Handle
	testing.expect_value(t, capi.stury_query_compile(a, up, un, capi.STURY_QUERY_SQ, &uprog).code, capi.Err_Code.Ok)
	defer capi.stury_query_free(uprog)

	testing.expect_value(t, capi.stury_overlay_apply_sq(a, ov, uprog, nil).code, capi.Err_Code.Ok)
	committed := test_overlay_commit(t, a, ov)
	testing.expect_value(t, committed, "[server]\nhost = \"b.example\" # primary\nport = 9090\ntls = true\n")

	// 4. Error paths: syntax error, non-update program to apply_sq, update program to query_eval, wrong lang, null overlay.
	bp, bn := c_slice("for x in {")
	bad_prog: ^capi.Query_Handle
	testing.expect_value(t, capi.stury_query_compile(a, bp, bn, capi.STURY_QUERY_SQ, &bad_prog).code, capi.Err_Code.Syntax)
	testing.expect(t, bad_prog == nil)

	testing.expect_value(t, capi.stury_overlay_apply_sq(a, nil, uprog, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_overlay_apply_sq(a, ov, prog, nil).code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, capi.stury_query_eval(a, uprog, yp, yn, u32(engine.Format_Id.Yaml), nil, nil, nil).code, capi.Err_Code.Invalid_Arg)

	jq_prog := test_query_compile(t, a, ".", capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(jq_prog)
	testing.expect_value(t, capi.stury_overlay_apply_sq(a, ov, jq_prog, nil).code, capi.Err_Code.Invalid_Arg)
}

@(test)
capi_null_zero_buffer_contract :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	sc := test_schema_compile(t, a, `{"type":"object"}`)
	defer capi.stury_schema_free(sc)

	jq_prog := test_query_compile(t, a, ".", capi.STURY_QUERY_JQ)
	defer capi.stury_query_free(jq_prog)
	jp_prog := test_query_compile(t, a, "$", capi.STURY_QUERY_JSONPATH)
	defer capi.stury_query_free(jp_prog)
	xp_prog := test_query_compile(t, a, "/", capi.STURY_QUERY_XPATH)
	defer capi.stury_query_free(xp_prog)
	sq_prog := test_query_compile(t, a, "input", capi.STURY_QUERY_SQ)
	defer capi.stury_query_free(sq_prog)
	sql_no_main := test_query_compile(t, a, "SELECT 1 AS x", capi.STURY_QUERY_SQL)
	defer capi.stury_query_free(sql_no_main)

	doc: ^tape.Document
	out_p: [^]u8
	out_n: c.size_t
	valid: bool
	sc_out: ^schema_pkg.Compiled
	q_out: ^capi.Query_Handle
	dict_out: ^engine.Zstd_Dict

	Case :: struct {
		name: string,
		code: capi.Err_Code,
	}

	noop_emit :: proc "c" (_: rawptr, _: [^]u8, _: c.size_t) -> bool { return true }
	noop_el :: proc "c" (_: rawptr, el: ^engine.Html_Rewriter_Element) -> bool {
		return capi.stury_html_el_insert(el, capi.STURY_HTML_POS_BEFORE, nil, 0, false).code == .Ok
	}
	noop_text :: proc "c" (_: rawptr, _: ^engine.Html_Rewriter_Text) -> bool { return true }

	rw: ^capi.C_Html_Rewriter
	testing.expect_value(t, capi.stury_html_rewriter_new(a, nil, noop_emit, nil, &rw).code, capi.Err_Code.Ok)
	defer capi.stury_html_rewriter_free(rw)

	cases := [?]Case{
		{"validate",             capi.stury_validate(a, nil, 0, capi.STURY_FORMAT_JSON, nil).code},
		{"build",                capi.stury_build(a, nil, 0, capi.STURY_FORMAT_JSON, nil, &doc).code},
		{"inspect",              capi.stury_inspect(a, nil, 0, capi.STURY_FORMAT_JSON, nil, &out_p, &out_n).code},
		{"fmt_range",            capi.stury_fmt_range(a, nil, 0, capi.STURY_FORMAT_JSON, 1, 1, 1, 1, nil, nil, &out_p, &out_n).code},
		{"schema_compile",       capi.stury_schema_compile(a, nil, 0, capi.STURY_SCHEMA_JSON, &sc_out).code},
		{"schema_check",         capi.stury_schema_check(a, sc, nil, 0, capi.STURY_FORMAT_JSON, nil, 0, &valid, nil, nil).code},
		{"query_compile_jq",     capi.stury_query_compile(a, nil, 0, capi.STURY_QUERY_JQ, &q_out).code},
		{"query_eval_jq",        capi.stury_query_eval(a, jq_prog, nil, 0, capi.STURY_FORMAT_JSON, nil, nil, nil).code},
		{"query_eval_jsonpath",  capi.stury_query_eval(a, jp_prog, nil, 0, capi.STURY_FORMAT_JSON, nil, nil, nil).code},
		{"query_eval_xpath",     capi.stury_query_eval(a, xp_prog, nil, 0, capi.STURY_FORMAT_XML, nil, nil, nil).code},
		{"query_eval_sq",        capi.stury_query_eval(a, sq_prog, nil, 0, capi.STURY_FORMAT_JSON, nil, nil, nil).code},
		{"query_eval_sql_json",  capi.stury_query_eval(a, sql_no_main, nil, 0, capi.STURY_FORMAT_JSON, nil, nil, nil).code},
		{"zstd_dict_new",        capi.stury_zstd_dict_new(nil, 0, &dict_out).code},
		{"zstd_compress",        capi.stury_zstd_compress(a, nil, 0, 0, nil, &out_p, &out_n).code},
		{"zstd_decompress",      capi.stury_zstd_decompress(a, nil, 0, nil, nil, &out_p, &out_n).code},
		{"html_on_element",      capi.stury_html_rewriter_on_element(a, rw, nil, 0, noop_el, nil).code},
		{"html_on_text",         capi.stury_html_rewriter_on_text(a, rw, nil, 0, noop_text, nil).code},
	}
	for tc in cases {
		testing.expectf(t, tc.code == .Invalid_Arg, "%s: expected Invalid_Arg, got %v", tc.name, tc.code)
	}

	// SQL exception: (NULL, 0, FORMAT_UNKNOWN) succeeds when main input is unused.
	testing.expect_value(t, capi.stury_query_eval(a, sql_no_main, nil, 0, capi.FORMAT_UNKNOWN, nil, noop_emit, nil).code, capi.Err_Code.Ok)

	// HTML rewriter optional (NULL, 0) chunk & insert content succeed.
	div_sel, div_n := c_slice("div")
	testing.expect_value(t, capi.stury_html_rewriter_on_element(a, rw, div_sel, div_n, noop_el, nil).code, capi.Err_Code.Ok)
	testing.expect_value(t, capi.stury_html_rewriter_write(a, rw, nil, 0).code, capi.Err_Code.Ok)
	html_in, html_n := c_slice("<div>ok</div>")
	testing.expect_value(t, capi.stury_html_rewriter_write(a, rw, html_in, html_n).code, capi.Err_Code.Ok)
	testing.expect_value(t, capi.stury_html_rewriter_end(a, rw).code, capi.Err_Code.Ok)
}
