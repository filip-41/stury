package gates_tests

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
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
import "stury:formats/lua"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:formats/properties"
import "stury:formats/sheet"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lang/jq"
import "stury:formats/bstury"
import "stury:lib/core/tape"
import "stury:lib/ops/diff"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import "stury:lib/query"
import "stury:lib/schema/check"
import "stury:lib/schema/gen"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:stury"
import "stury:testkit"

// ---- Shared doc <-> rules.Value helpers ----

@(private = "file")
c1_doc_to_rules_value :: proc(doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> (rules.Value, bool) {
	if at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return nil, false
	}
	tok := doc.nodes[at]
	#partial switch tok.kind {
	case .Null:
		return rules.Null{}, true
	case .False:
		return false, true
	case .True:
		return true, true
	case .Number:
		num, ok := tape.node_number(doc, at)
		if !ok {
			return nil, false
		}
		switch num.kind {
		case .Int:   return i64(num.bits), true
		case .Uint:  return num.bits, true
		case .Float: return transmute(f64)num.bits, true
		case .Wide:
			s, buf, st := tape.decode_text(doc, tok, nil, alloc)
			if st != .Ok { return nil, false }
			if buf != nil { defer delete(buf, alloc) }
			c, err := strings.clone(s, alloc)
			if err != nil { return nil, false }
			return rules.Number_Text{text = c}, true
		}
	case .String, .Plain:
		s, buf, st := tape.decode_text(doc, tok, nil, alloc)
		if st != .Ok { return nil, false }
		if buf != nil { defer delete(buf, alloc) }
		c, err := strings.clone(s, alloc)
		if err != nil { return nil, false }
		return c, true
	case .Bytes:
		s, buf, st := tape.decode_text(doc, tok, nil, alloc)
		if st != .Ok { return nil, false }
		if buf != nil { defer delete(buf, alloc) }
		raw, err := make([]u8, len(s), alloc)
		if err != nil { return nil, false }
		copy(raw, s)
		return rules.Bytes(raw), true
	case .Array:
		r := tape.Reader{doc = doc}
		ch, cpres, cerr := tape.children(r, at, alloc)
		if cerr != nil || cpres != .Found { return nil, false }
		defer tape.destroy_children(&ch)
		elems := make([dynamic]rules.Value, 0, 8, alloc)
		for {
			_, vn, np := tape.next_child(r, &ch)
			if np != .Found { break }
			v, vok := c1_doc_to_rules_value(doc, vn, alloc)
			if !vok {
				for e in elems { c1_destroy_rules_value(e, alloc) }
				delete(elems)
				return nil, false
			}
			append(&elems, v)
		}
		return elems[:], true
	case .Object:
		r := tape.Reader{doc = doc}
		ch, cpres, cerr := tape.children(r, at, alloc)
		if cerr != nil || cpres != .Found { return nil, false }
		defer tape.destroy_children(&ch)
		members := make([dynamic]rules.Member_Value, 0, 8, alloc)
		for {
			kn, vn, np := tape.next_child(r, &ch)
			if np != .Found { break }
			ktok := tape.cell_key(r, ch) if kn == tape.NO_NODE else doc.nodes[kn]
			ks, kbuf, kst := tape.decode_text(doc, ktok, nil, alloc)
			if kst != .Ok {
				for m in members { delete(m.key, alloc); c1_destroy_rules_value(m.value, alloc) }
				delete(members)
				return nil, false
			}
			kc, kerr := strings.clone(ks, alloc)
			if kbuf != nil { delete(kbuf, alloc) }
			if kerr != nil {
				for m in members { delete(m.key, alloc); c1_destroy_rules_value(m.value, alloc) }
				delete(members)
				return nil, false
			}
			v, vok := c1_doc_to_rules_value(doc, vn, alloc)
			if !vok {
				delete(kc, alloc)
				for m in members { delete(m.key, alloc); c1_destroy_rules_value(m.value, alloc) }
				delete(members)
				return nil, false
			}
			append(&members, rules.Member_Value{key = kc, value = v})
		}
		return members[:], true
	}
	return nil, false
}

@(private = "file")
c1_destroy_rules_value :: proc(v: rules.Value, alloc: runtime.Allocator) {
	switch x in v {
	case rules.Null, bool, i64, u64, f64, rules.Node_Ref:
	case rules.Number_Text:
		delete(x.text, alloc)
	case string:
		delete(x, alloc)
	case rules.Bytes:
		delete(([]u8)(x), alloc)
	case []rules.Value:
		for e in x { c1_destroy_rules_value(e, alloc) }
		delete(x, alloc)
	case []rules.Member_Value:
		for m in x { delete(m.key, alloc); c1_destroy_rules_value(m.value, alloc) }
		delete(x, alloc)
	}
}

@(private = "file")
c1_compile_json_schema :: proc(t: ^testing.T, src: string, loc := #caller_location) -> ^schema.Compiled {
	sc, err := stury.schema_compile(transmute([]u8)src)
	testing.expectf(t, err.kind == .None, "schema_compile failed: %v %s", err.kind, err.message, loc = loc)
	return sc
}

@(private = "file")
c1_stream_check :: proc(src: []u8, spec: stury.Spec, plan: ^check.Plan, opts: check.Options, sink: ^check.Sink, alloc: runtime.Allocator) -> check.Result {
	switch s in spec {
	case json.Spec:    return json.check(src, plan, s, opts, sink, alloc)
	case yaml.Spec:    return yaml.check(src, plan, s, opts, sink, alloc)
	case toml.Spec:    return toml.check(src, plan, s, opts, sink, alloc)
	case hcl.Spec:     return hcl.check(src, plan, s, opts, sink, alloc)
	case ini.Spec:     return ini.check(src, plan, s, opts, sink, alloc)
	case dotenv.Spec:     return dotenv.check(src, plan, s, opts, sink, alloc)
	case properties.Spec: return properties.check(src, plan, s, opts, sink, alloc)
	case lua.Spec:        return lua.check(src, plan, s, opts, sink, alloc)
	case dsv.Spec:     return dsv.check(src, plan, s, opts, sink, alloc)
	case cbor.Spec:    return cbor.check(src, plan, s, opts, sink, alloc)
	case msgpack.Spec: return msgpack.check(src, plan, s, opts, sink, alloc)
	case parquet.Spec: return parquet.check(src, plan, s, opts, sink, alloc)
	case arrow.Spec:   return arrow.check(src, plan, s, opts, sink, alloc)
	case sheet.Spec:   return sheet.check(src, plan, s, opts, sink, alloc)
	case xml.Spec:     return xml.check(src, plan, s, opts, sink, alloc)
	case html.Spec:    return html.check(src, plan, s, opts, sink, alloc)
	case bstury.Spec:  return {}
	}
	return {}
}

@(private = "file")
c1_assert_4way_schema :: proc(
	t: ^testing.T,
	sc: ^schema.Compiled,
	spec: stury.Spec,
	src: []u8,
	want_valid: bool,
	check_val: bool,
	read_opts := tape.Options{},
	label := "",
	loc := #caller_location,
) {
	alloc := context.allocator
	copts := sc.opts
	copts.budget = read_opts.budget
	copts.format = read_opts.format

	// 1. Streaming verdict
	rv := c1_stream_check(src, spec, &sc.plan, copts, nil, alloc)
	defer check.result_destroy(&rv)
	fatal := rv.err.kind == .Exceeded || rv.err.kind == .No_Memory || rv.err.kind == .Walk || rv.err.kind == .Bad_Option || rv.err.kind == .Unsupported
	testing.expectf(t, !fatal, "%s: stream verdict fatal err=%v %s", label, rv.err.kind, rv.err.keyword, loc = loc)
	if rv.valid {
		testing.expectf(t, rv.err.kind == .None, "%s: valid stream verdict had err=%v", label, rv.err.kind, loc = loc)
	}
	testing.expectf(t, rv.valid == want_valid, "%s: stream verdict=%v want=%v (err=%v %s)", label, rv.valid, want_valid, rv.err.kind, rv.err.keyword, loc = loc)

	// 2. Streaming sink
	sink: check.Sink
	check.sink_init(&sink, alloc)
	defer check.sink_destroy(&sink)
	rs := c1_stream_check(src, spec, &sc.plan, copts, &sink, alloc)
	defer check.result_destroy(&rs)
	testing.expectf(t, rs.valid == rv.valid, "%s: stream sink=%v != verdict=%v", label, rs.valid, rv.valid, loc = loc)
	if rs.valid {
		testing.expectf(t, len(sink.entries) == 0, "%s: valid stream sink has %d entries", label, len(sink.entries), loc = loc)
	} else {
		testing.expectf(t, len(sink.entries) > 0, "%s: invalid stream sink has 0 entries", label, loc = loc)
	}

	// 3. Built document
	doc, berr := stury.build(src, spec, read_opts, alloc)
	testing.expectf(t, berr == nil, "%s: build err=%v", label, berr, loc = loc)
	if berr != nil { return }
	defer stury.destroy(&doc)

	rd := schema.check_document(sc, &doc, nil, alloc)
	defer check.result_destroy(&rd)
	testing.expectf(t, rd.valid == rv.valid, "%s: check_document=%v != verdict=%v", label, rd.valid, rv.valid, loc = loc)

	// 4. Direct `rules.Value` check
	if check_val && len(doc.nodes) > 0 {
		val, vok := c1_doc_to_rules_value(&doc, tape.ROOT, alloc)
		testing.expectf(t, vok, "%s: doc_to_rules_value failed", label, loc = loc)
		if !vok { return }
		defer c1_destroy_rules_value(val, alloc)
		rval := check.check_value(val, &sc.plan, copts, nil, alloc)
		defer check.result_destroy(&rval)
		testing.expectf(t, rval.valid == rv.valid, "%s: check_value=%v != verdict=%v", label, rval.valid, rv.valid, loc = loc)
	}
}

// ---- 1A: 4-way schema parity across all 14 formats ----

@(test)
gate_schema_3way_parity_all_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// Rich object schema (bounds, multipleOf, pattern, required, conditional, dependentRequired).
	obj_schema := `{
		"type": "object",
		"required": ["id", "name", "active"],
		"additionalProperties": false,
		"properties": {
			"id":     {"type": "integer", "minimum": 1, "multipleOf": 1},
			"name":   {"type": "string", "minLength": 2, "pattern": "^[a-z]+$"},
			"active": {"type": "boolean"},
			"role":   {"enum": ["admin", "user"]},
			"code":   {"type": "string"}
		},
		"dependentRequired": {"role": ["code"]},
		"if": {"properties": {"role": {"const": "admin"}}, "required": ["role"]},
		"then": {"properties": {"code": {"minLength": 4}}}
	}`
	sc_obj := c1_compile_json_schema(t, obj_schema)
	defer stury.schema_destroy(sc_obj)

	// Array-of-records schema (uniqueItems, contains, nested objects).
	tab_schema := `{
		"type": "array",
		"minItems": 2,
		"uniqueItems": true,
		"contains": {"properties": {"id": {"const": 1}}, "required": ["id"]},
		"items": {
			"type": "object",
			"required": ["id", "name", "score"],
			"properties": {
				"id":    {"type": "integer", "minimum": 1},
				"name":  {"type": "string", "minLength": 1},
				"score": {"type": "number", "minimum": 0, "maximum": 100}
			}
		}
	}`
	sc_tab := c1_compile_json_schema(t, tab_schema)
	defer stury.schema_destroy(sc_tab)

	// String-map schema for flat config formats (`ini`, `dotenv`) and markup (`xml`, `html`).
	str_obj_schema := `{
		"type": "object",
		"required": ["host", "mode"],
		"properties": {
			"host": {"type": "string", "minLength": 1},
			"mode": {"enum": ["dev", "prod"]}
		}
	}`
	sc_str := c1_compile_json_schema(t, str_obj_schema)
	defer stury.schema_destroy(sc_str)

	// JSON, YAML, TOML, HCL, CBOR, MsgPack on `sc_obj`.
	ok_json := `{"id":2,"name":"ada","active":true,"role":"admin","code":"abcd"}`
	bad_json := `{"id":2,"name":"ada","active":true,"role":"admin","code":"ab"}`
	c1_assert_4way_schema(t, sc_obj, json.Spec.Json, transmute([]u8)ok_json, true, true, {}, "json-ok")
	c1_assert_4way_schema(t, sc_obj, json.Spec.Json, transmute([]u8)bad_json, false, true, {}, "json-bad")

	c1_assert_4way_schema(t, sc_obj, yaml.Spec.Yaml_1_2, transmute([]u8)string("id: 2\nname: ada\nactive: true\nrole: admin\ncode: abcd\n"), true, true, {}, "yaml-ok")
	c1_assert_4way_schema(t, sc_obj, yaml.Spec.Yaml_1_2, transmute([]u8)string("id: 0\nname: ada\nactive: true\n"), false, true, {}, "yaml-bad")

	c1_assert_4way_schema(t, sc_obj, toml.Spec.Toml_1_1, transmute([]u8)string("id = 2\nname = \"ada\"\nactive = true\nrole = \"admin\"\ncode = \"abcd\"\n"), true, true, {}, "toml-ok")
	c1_assert_4way_schema(t, sc_obj, toml.Spec.Toml_1_1, transmute([]u8)string("id = 2\nname = \"A\"\nactive = true\n"), false, true, {}, "toml-bad")

	c1_assert_4way_schema(t, sc_obj, hcl.Spec.Hcl, transmute([]u8)string("id = 2\nname = \"ada\"\nactive = true\nrole = \"admin\"\ncode = \"abcd\"\n"), true, true, {}, "hcl-ok")
	c1_assert_4way_schema(t, sc_obj, hcl.Spec.Hcl, transmute([]u8)string("id = 2\nname = \"ada\"\nactive = true\nrole = \"admin\"\n"), false, true, {}, "hcl-bad")

	ok_doc, _ := json.build(transmute([]u8)ok_json, .Json, {}, alloc); defer tape.destroy(&ok_doc)
	bad_doc, _ := json.build(transmute([]u8)bad_json, .Json, {}, alloc); defer tape.destroy(&bad_doc)

	cb_ok, _, _ := cbor.write(&ok_doc, .Cbor, {}, alloc); defer delete(cb_ok)
	cb_bad, _, _ := cbor.write(&bad_doc, .Cbor, {}, alloc); defer delete(cb_bad)
	c1_assert_4way_schema(t, sc_obj, cbor.Spec.Cbor, cb_ok, true, true, {}, "cbor-ok")
	c1_assert_4way_schema(t, sc_obj, cbor.Spec.Cbor, cb_bad, false, true, {}, "cbor-bad")

	mp_ok, _, _ := msgpack.write(&ok_doc, .Msgpack, {}, alloc); defer delete(mp_ok)
	mp_bad, _, _ := msgpack.write(&bad_doc, .Msgpack, {}, alloc); defer delete(mp_bad)
	c1_assert_4way_schema(t, sc_obj, msgpack.Spec.Msgpack, mp_ok, true, true, {}, "msgpack-ok")
	c1_assert_4way_schema(t, sc_obj, msgpack.Spec.Msgpack, mp_bad, false, true, {}, "msgpack-bad")

	// INI & Dotenv on `sc_str`.
	c1_assert_4way_schema(t, sc_str, ini.Spec.Ini, transmute([]u8)string("host = localhost\nmode = prod\n"), true, true, {}, "ini-ok")
	c1_assert_4way_schema(t, sc_str, ini.Spec.Ini, transmute([]u8)string("host = localhost\nmode = staging\n"), false, true, {}, "ini-bad")
	c1_assert_4way_schema(t, sc_str, dotenv.Spec.Dotenv, transmute([]u8)string("host=localhost\nmode=dev\n"), true, true, {}, "dotenv-ok")
	c1_assert_4way_schema(t, sc_str, dotenv.Spec.Dotenv, transmute([]u8)string("host=\nmode=dev\n"), false, true, {}, "dotenv-bad")
	c1_assert_4way_schema(t, sc_str, properties.Spec.Properties, transmute([]u8)string("host=localhost\nmode=dev\n"), true, true, {}, "properties-ok")
	c1_assert_4way_schema(t, sc_str, properties.Spec.Properties, transmute([]u8)string("host=\nmode=dev\n"), false, true, {}, "properties-bad")
	c1_assert_4way_schema(t, sc_str, lua.Spec.Lua, transmute([]u8)string("return { host = 'localhost', mode = 'dev' }\n"), true, true, {}, "lua-ok")
	c1_assert_4way_schema(t, sc_str, lua.Spec.Lua, transmute([]u8)string("return { host = '', mode = 'dev' }\n"), false, true, {}, "lua-bad")

	// CSV (inferred), Parquet, Arrow, Sheet (XLSX) on `sc_tab`.
	tab_ok_csv := "id,name,score\n1,ada,95.5\n2,bob,50\n"
	tab_bad_csv := "id,name,score\n2,bob,150\n3,eve,10\n"
	dsv_opts := tape.Options{format = tape.Dsv_Options{infer = true}}
	c1_assert_4way_schema(t, sc_tab, dsv.Spec.Csv, transmute([]u8)tab_ok_csv, true, true, dsv_opts, "csv-ok")
	c1_assert_4way_schema(t, sc_tab, dsv.Spec.Csv, transmute([]u8)tab_bad_csv, false, true, dsv_opts, "csv-bad")

	tok_doc, _ := dsv.build(transmute([]u8)tab_ok_csv, .Csv, dsv_opts, alloc); defer tape.destroy(&tok_doc)
	tbad_doc, _ := dsv.build(transmute([]u8)tab_bad_csv, .Csv, dsv_opts, alloc); defer tape.destroy(&tbad_doc)

	pq_ok, _, pqe1 := parquet.write(&tok_doc, .Parquet, {}, {}, alloc); defer delete(pq_ok)
	pq_bad, _, pqe2 := parquet.write(&tbad_doc, .Parquet, {}, {}, alloc); defer delete(pq_bad)
	testing.expect(t, pqe1 == nil && pqe2 == nil)
	c1_assert_4way_schema(t, sc_tab, parquet.Spec.Parquet, pq_ok, true, true, {}, "parquet-ok")
	c1_assert_4way_schema(t, sc_tab, parquet.Spec.Parquet, pq_bad, false, true, {}, "parquet-bad")

	ar_ok, _, are1 := arrow.write(&tok_doc, .File, {}, {}, alloc); defer delete(ar_ok)
	ar_bad, _, are2 := arrow.write(&tbad_doc, .File, {}, {}, alloc); defer delete(ar_bad)
	testing.expect(t, are1 == nil && are2 == nil)
	c1_assert_4way_schema(t, sc_tab, arrow.Spec.File, ar_ok, true, true, {}, "arrow-ok")
	c1_assert_4way_schema(t, sc_tab, arrow.Spec.File, ar_bad, false, true, {}, "arrow-bad")

	sh_ok, _, she1 := sheet.write(&tok_doc, .Xlsx, {}, alloc); defer delete(sh_ok)
	sh_bad, _, she2 := sheet.write(&tbad_doc, .Xlsx, {}, alloc); defer delete(sh_bad)
	testing.expect(t, she1 == nil && she2 == nil)
	c1_assert_4way_schema(t, sc_tab, sheet.Spec.Xlsx, sh_ok, true, true, {}, "xlsx-ok")
	c1_assert_4way_schema(t, sc_tab, sheet.Spec.Xlsx, sh_bad, false, true, {}, "xlsx-bad")

	// XML & HTML on string/object schema (all 4 legs).
	xml_schema := `{"type":"object","required":["root"],"properties":{"root":{"type":"object","required":["host"],"properties":{"host":{"type":"string","minLength":2}}}}}`
	sc_xml := c1_compile_json_schema(t, xml_schema)
	defer stury.schema_destroy(sc_xml)
	c1_assert_4way_schema(t, sc_xml, xml.Spec.Xml, transmute([]u8)string(`<root><host>ab</host></root>`), true, true, {}, "xml-ok")
	c1_assert_4way_schema(t, sc_xml, xml.Spec.Xml, transmute([]u8)string(`<root><host>a</host></root>`), false, true, {}, "xml-bad")
	c1_assert_4way_schema(t, sc_xml, html.Spec.Html, transmute([]u8)string(`<html><body><p>ok</p></body></html>`), false, true, {}, "html-mismatch")
}

// ---- 1B: schema.sample(invalid=true) & gen.write_odin compilation ----

@(private = "file")
c1_find_odin :: proc(alloc: runtime.Allocator) -> (path: string, owned: bool, ok: bool) {
	if env, found := os.lookup_env("ODIN", alloc); found {
		if len(env) > 0 && os.exists(env) {
			return env, true, true
		}
		delete(env, alloc)
	}
	if os.exists("build/odin-bf8d7f893/odin") {
		return "build/odin-bf8d7f893/odin", false, true
	}
	if os.exists("/Users/filip/Projects/stury/build/odin-bf8d7f893/odin") {
		return "/Users/filip/Projects/stury/build/odin-bf8d7f893/odin", false, true
	}
	return "", false, false
}

@(test)
gate_schema_sample_invalid_and_gen_odin :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	sample_schemas := [?]string{
		`{"type":"object","required":["id","name"],"additionalProperties":false,"properties":{"id":{"type":"integer","minimum":1,"maximum":10},"name":{"type":"string","minLength":2}}}`,
		`{"type":"array","minItems":2,"maxItems":4,"uniqueItems":true,"items":{"type":"integer","minimum":0}}`,
		`{"enum":["red","green","blue"]}`,
		`{"oneOf":[{"type":"object","required":["a"],"properties":{"a":{"type":"integer"}}},{"type":"object","required":["b"],"properties":{"b":{"type":"string","minLength":3}}}]}`,
		`{"type":["string","null"],"minLength":2}`,
		`{"type":"object","required":["code"],"properties":{"code":{"type":"string","pattern":"^[A-Z]{3}$"}}}`,
	}

	for raw, si in sample_schemas {
		sc := c1_compile_json_schema(t, raw)
		defer stury.schema_destroy(sc)
		docs, serr := schema.sample(sc.description, {seed = u64(si + 1), count = 4, invalid = true}, alloc)
		testing.expectf(t, serr.kind == .None, "sample[%d] failed: %v", si, serr.kind)
		if serr.kind != .None { continue }
		defer {
			for &d in docs { tape.destroy(&d) }
			delete(docs, alloc)
		}

		for &d, di in docs {
			// JSON, YAML, CBOR round-trip syntax + invalidity
			specs := [?]stury.Spec{json.Spec.Json, yaml.Spec.Yaml_1_2, cbor.Spec.Cbor}
			for sp in specs {
				encoded, _, werr := stury.write(&d, sp, {}, alloc)
				if werr != nil { continue }
				defer delete(encoded, alloc)
				testing.expectf(t, stury.validate(encoded, sp, {}, alloc) == nil, "sample[%d][%d] %v invalid syntax", si, di, sp)
				rebuilt, rberr := stury.build(encoded, sp, {}, alloc)
				testing.expectf(t, rberr == nil, "sample[%d][%d] %v build failed: %v", si, di, sp, rberr)
				if rberr != nil { continue }
				defer stury.destroy(&rebuilt)
				cres := schema.check_document(sc, &rebuilt, nil, alloc)
				defer check.result_destroy(&cres)
				testing.expectf(t, !cres.valid, "sample[%d][%d] %v unexpectedly valid!", si, di, sp)
			}
			// TOML & XML when root is object (formats may legitimately refuse null/empty list).
			if len(d.nodes) > 0 && d.nodes[tape.ROOT].kind == .Object {
				for sp in ([?]stury.Spec{toml.Spec.Toml_1_1, xml.Spec.Xml}) {
					encoded, _, werr := stury.write(&d, sp, {}, alloc)
					if werr != nil { continue }
					defer delete(encoded, alloc)
					testing.expectf(t, stury.validate(encoded, sp, {}, alloc) == nil, "sample[%d][%d] %v invalid syntax", si, di, sp)
				}
			}
		}
	}

	// `gen.write_odin` compilation check on diverse schemas (incl. reserved Odin field names).
	gen_schemas := [?]string{
		`{"type":"object","required":["id","type","map"],"properties":{"id":{"type":"integer"},"type":{"type":"string"},"map":{"type":"boolean"},"in":{"type":"number"}}}`,
		`{"type":"object","properties":{"items":{"type":"array","items":{"type":"object","required":["k"],"properties":{"k":{"type":"string"},"v":{"type":["integer","null"]}}}}}}`,
		`{"type":"object","required":["status"],"properties":{"status":{"enum":["ok","err","pending"]},"context":{"type":"string"}}}`,
		`{"type":"object","properties":{"payload":{"type":"string","contentEncoding":"base64"},"meta":{"type":"object","additionalProperties":{"type":"string"}}}}`,
	}

	odin_bin, odin_owned, has_odin := c1_find_odin(alloc)
	defer if odin_owned { delete(odin_bin, alloc) }

	for raw, gi in gen_schemas {
		sc := c1_compile_json_schema(t, raw)
		defer stury.schema_destroy(sc)
		pkg := fmt.tprintf("gen_c1_%d", gi)
		code, gerr := gen.write_odin(sc.description, pkg, false, alloc)
		testing.expectf(t, gerr == nil && len(code) > 0, "gen.write_odin[%d] failed: %v", gi, gerr)
		if gerr != nil { continue }
		defer delete(code, alloc)

		if has_odin {
			tmp_dir, td_err := os.make_directory_temp("", "stury-gen-c1-*", alloc)
			testing.expect_value(t, td_err, nil)
			if td_err != nil { continue }
			defer {
				_ = os.remove_all(tmp_dir)
				delete(tmp_dir, alloc)
			}
			out_file := fmt.tprintf("%s/%s.odin", tmp_dir, pkg)
			w_err := os.write_entire_file(out_file, transmute([]u8)code)
			testing.expect_value(t, w_err, nil)
			if w_err != nil { continue }

			src_col := "src"
			if !os.exists("src/lib/schema/model") && os.exists("/Users/filip/Projects/stury/src/lib/schema/model") {
				src_col = "/Users/filip/Projects/stury/src"
			}
			col_flag := fmt.aprintf("-collection:stury=%s", src_col, allocator = alloc)
			defer delete(col_flag, alloc)
			cmd := []string{odin_bin, "check", tmp_dir, col_flag, "-no-entry-point", "-strict-style", "-warnings-as-errors"}
			st, stdout, stderr, p_err := os.process_exec({command = cmd}, alloc)
			defer delete(stdout, alloc)
			defer delete(stderr, alloc)
			testing.expectf(t, p_err == nil && st.exited && st.exit_code == 0, "gen.write_odin[%d] odin check failed (err=%v code=%d): %s%s", gi, p_err, st.exit_code, string(stdout), string(stderr))
		}
	}
}

// ---- 1C: Edit lens laws (GetPut, PutGet, PutPut), comment preservation, materialize & overlay parity ----

@(test)
gate_edit_lens_laws_and_overlay_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	Case :: struct {
		label:   string,
		spec:    stury.Spec,
		src:     string,
		path:    []tape.Step,
		get_old: edit.Edit_Value,
		v1:      edit.Edit_Value,
		v2:      edit.Edit_Value,
		comment: string,
		keep:    string,
	}

	p_a := [?]tape.Step{tape.Name("a")}
	p_root_a := [?]tape.Step{tape.Name("root"), tape.Name("a")}
	p_html_a := [?]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("root"), tape.Name("a")}
	p_row_a := [?]tape.Step{tape.Index(0), tape.Name("a")}

	cases := [?]Case{
		{"json", json.Spec.Json, `{"a":1,"keep":2}`, p_a[:], edit.val_int(1), edit.val_int(10), edit.val_int(20), "", `"keep":2`},
		{"jsonc", json.Spec.Jsonc, "{\n  // keep-jsonc\n  \"a\": 1,\n  \"keep\": 2\n}\n", p_a[:], edit.val_int(1), edit.val_int(10), edit.val_int(20), "// keep-jsonc", `"keep": 2`},
		{"json5", json.Spec.Json5, "{\n  // keep-json5\n  a: 1,\n  keep: 2,\n}\n", p_a[:], edit.val_int(1), edit.val_int(10), edit.val_int(20), "// keep-json5", "keep: 2"},
		{"yaml", yaml.Spec.Yaml_1_2, "# keep-yaml\na: 1\nkeep: 2\n", p_a[:], edit.val_int(1), edit.val_int(10), edit.val_int(20), "# keep-yaml", "keep: 2"},
		{"toml", toml.Spec.Toml_1_1, "# keep-toml\na = 1\nkeep = 2\n", p_a[:], edit.val_int(1), edit.val_int(10), edit.val_int(20), "# keep-toml", "keep = 2"},
		{"xml", xml.Spec.Xml, "<!-- keep-xml --><root><a>1</a><keep>2</keep></root>", p_root_a[:], edit.val_string("1"), edit.val_string("10"), edit.val_string("20"), "<!-- keep-xml -->", "<keep>2</keep>"},
		{"html", html.Spec.Html, "<!-- keep-html --><root><a>1</a><keep>2</keep></root>", p_html_a[:], edit.val_string("1"), edit.val_string("10"), edit.val_string("20"), "<!-- keep-html -->", "<keep>2</keep>"},
		{"csv", dsv.Spec.Csv, "a,keep\n1,2\n3,4\n", p_row_a[:], edit.val_string("1"), edit.val_string("10"), edit.val_string("20"), "", "3,4"},
		{"hcl", hcl.Spec.Hcl, "# keep-hcl\na = 1\nkeep = 2\n", p_a[:], edit.val_int(1), edit.val_int(10), edit.val_int(20), "# keep-hcl", "keep = 2"},
		{"ini", ini.Spec.Ini, "; keep-ini\na = 1\nkeep = 2\n", p_a[:], edit.val_int(1), edit.val_int(10), edit.val_int(20), "; keep-ini", "keep = 2"},
		{"dotenv", dotenv.Spec.Dotenv, "# keep-env\na=1\nkeep=2\n", p_a[:], edit.val_string("1"), edit.val_string("10"), edit.val_string("20"), "# keep-env", "keep=2"},
		{"properties", properties.Spec.Properties, "! keep-prop\na=1\nkeep=2\n", p_a[:], edit.val_string("1"), edit.val_string("10"), edit.val_string("20"), "! keep-prop", "keep=2"},
		{"lua", lua.Spec.Lua, "-- keep-lua\nreturn {\n  a = 1,\n  keep = 2,\n}\n", p_a[:], edit.val_int(1), edit.val_int(10), edit.val_int(20), "-- keep-lua", "keep = 2"},
	}

	assert_zero_diff :: proc(t: ^testing.T, a, b: ^tape.Document, msg: string, loc := #caller_location) {
		res, derr := diff.diff_documents(a, b, {}, context.allocator)
		testing.expectf(t, derr == nil, "%s: diff err=%v", msg, derr, loc = loc)
		if derr == nil {
			defer diff.destroy_result(&res)
			testing.expectf(t, len(res.changes) == 0, "%s: expected 0 diffs, got %d", msg, len(res.changes), loc = loc)
		}
	}

	for c in cases {
		base_doc, berr := stury.build(transmute([]u8)c.src, c.spec, {}, alloc)
		testing.expectf(t, berr == nil, "%s: base build failed: %v", c.label, berr)
		if berr != nil { continue }
		defer stury.destroy(&base_doc)

		// GetPut: set path to current value -> zero semantic diff.
		{
			ov: edit.Overlay
			testing.expect_value(t, edit.init(&ov, &base_doc, alloc), edit.Error(nil))
			defer edit.destroy(&ov)
			_, serr := edit.set_path(&ov, c.path, c.get_old)
			testing.expect_value(t, serr, edit.Error(nil))
			cres, cerr := stury.commit(&ov, c.spec, {}, alloc)
			testing.expectf(t, cerr == nil, "%s GetPut commit failed: %v", c.label, cerr)
			if cerr == nil {
				defer edit.destroy_commit_result(&cres)
				rebuilt, rerr := stury.build(cres.bytes, c.spec, {}, alloc)
				testing.expectf(t, rerr == nil, "%s GetPut rebuild failed: %v", c.label, rerr)
				if rerr == nil {
					defer stury.destroy(&rebuilt)
					assert_zero_diff(t, &base_doc, &rebuilt, c.label)
				}
			}
		}

		// PutGet + comment/sibling preservation + materialize_subtree + live jq overlay parity.
		d_v2: tape.Document
		has_v2 := false
		defer if has_v2 { stury.destroy(&d_v2) }
		{
			ov: edit.Overlay
			testing.expect_value(t, edit.init(&ov, &base_doc, alloc), edit.Error(nil))
			defer edit.destroy(&ov)
			_, serr := edit.set_path(&ov, c.path, c.v2)
			testing.expect_value(t, serr, edit.Error(nil))
			cres, cerr := stury.commit(&ov, c.spec, {}, alloc)
			testing.expectf(t, cerr == nil, "%s PutGet commit failed: %v", c.label, cerr)
			if cerr != nil { continue }
			defer edit.destroy_commit_result(&cres)
			out_s := string(cres.bytes)
			if len(c.comment) > 0 {
				testing.expectf(t, strings.contains(out_s, c.comment), "%s: lost comment %q in %q", c.label, c.comment, out_s)
			}
			if len(c.keep) > 0 {
				testing.expectf(t, strings.contains(out_s, c.keep), "%s: lost untouched sibling %q in %q", c.label, c.keep, out_s)
			}
			rebuilt, rerr := stury.build(cres.bytes, c.spec, {}, alloc)
			testing.expectf(t, rerr == nil, "%s PutGet rebuild failed: %v", c.label, rerr)
			if rerr != nil { continue }
			d_v2 = rebuilt
			has_v2 = true

			// Materialize subtree parity vs committed+rebuilt document.
			rh, herr := edit.ensure_root(&ov)
			testing.expect_value(t, herr, edit.Error(nil))
			mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {}, alloc)
			testing.expectf(t, merr == nil, "%s materialize_subtree failed: %v", c.label, merr)
			if merr == nil {
				defer tape.destroy(&mat)
				assert_zero_diff(t, &mat, &d_v2, c.label)
			}

			// Live query overlay value parity vs committed+rebuilt JSON output.
			h: query.Heap
			query.heap_init(&h, alloc)
			defer query.heap_destroy(&h)
			ov_val, qov, ovs := query.overlay_from_doc(&h, base_doc, doc_owned = false)
			testing.expectf(t, ovs == .Ok, "%s overlay_from_doc failed: %v", c.label, ovs)
			if ovs == .Ok {
				defer query.release(&h, ov_val)
				_, qserr := edit.set_path(qov, c.path, c.v2)
				testing.expect_value(t, qserr, edit.Error(nil))
				rb_val, rbs := query.document_value(&h, d_v2, owned = false)
				testing.expect_value(t, rbs, query.Status.Ok)
				defer query.release(&h, rb_val)
				ov_j := make([dynamic]u8, alloc); defer delete(ov_j)
				rb_j := make([dynamic]u8, alloc); defer delete(rb_j)
				testing.expect_value(t, query.write_json(&h, &ov_j, ov_val), query.Status.Ok)
				testing.expect_value(t, query.write_json(&h, &rb_j, rb_val), query.Status.Ok)
				testing.expectf(t, string(ov_j[:]) == string(rb_j[:]), "%s overlay JSON %q != rebuilt JSON %q", c.label, string(ov_j[:]), string(rb_j[:]))
			}
		}

		// PutPut: set v1 then v2 == setting v2 directly.
		if has_v2 {
			ov: edit.Overlay
			testing.expect_value(t, edit.init(&ov, &base_doc, alloc), edit.Error(nil))
			defer edit.destroy(&ov)
			_, s1 := edit.set_path(&ov, c.path, c.v1)
			_, s2 := edit.set_path(&ov, c.path, c.v2)
			testing.expect(t, s1 == nil && s2 == nil)
			cres, cerr := stury.commit(&ov, c.spec, {}, alloc)
			testing.expectf(t, cerr == nil, "%s PutPut commit failed: %v", c.label, cerr)
			if cerr == nil {
				defer edit.destroy_commit_result(&cres)
				rebuilt, rerr := stury.build(cres.bytes, c.spec, {}, alloc)
				testing.expectf(t, rerr == nil, "%s PutPut rebuild failed: %v", c.label, rerr)
				if rerr == nil {
					defer stury.destroy(&rebuilt)
					assert_zero_diff(t, &rebuilt, &d_v2, c.label)
				}
			}
		}
	}

	// Binary & spreadsheet edit lens laws (CBOR, MsgPack, XLSX, ODS).
	for bspec in ([?]stury.Spec{cbor.Spec.Cbor, msgpack.Spec.Msgpack}) {
		jdoc, _ := json.build(transmute([]u8)string(`{"a":1,"keep":2}`), .Json, {}, alloc)
		defer tape.destroy(&jdoc)
		raw, _, _ := stury.write(&jdoc, bspec, {}, alloc)
		defer delete(raw, alloc)
		bdoc, _ := stury.build(raw, bspec, {}, alloc)
		defer stury.destroy(&bdoc)
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &bdoc, alloc), edit.Error(nil))
		defer edit.destroy(&ov)
		_, _ = edit.set_path(&ov, p_a[:], edit.val_int(10))
		_, _ = edit.set_path(&ov, p_a[:], edit.val_int(20))
		cres, cerr := stury.commit(&ov, bspec, {}, alloc)
		testing.expect_value(t, cerr, edit.Error(nil))
		if cerr == nil {
			defer edit.destroy_commit_result(&cres)
			rebuilt, rerr := stury.build(cres.bytes, bspec, {}, alloc)
			testing.expect_value(t, rerr, tape.Error(nil))
			if rerr == nil {
				defer stury.destroy(&rebuilt)
				av, _ := tape.member(tape.Reader{doc = &rebuilt}, tape.ROOT, "a")
				num, ok := tape.node_number(&rebuilt, av)
				testing.expect(t, ok && num.kind == .Int && i64(num.bits) == 20)
			}
		}
	}
	for sspec in ([?]sheet.Spec{.Xlsx, .Ods}) {
		cdoc, _ := dsv.build(transmute([]u8)string("a,keep\n1,2\n"), .Csv, {}, alloc)
		defer tape.destroy(&cdoc)
		raw, _, werr := sheet.write(&cdoc, sspec, {}, alloc)
		testing.expect_value(t, werr, write.Error(nil))
		if werr != nil { continue }
		defer delete(raw, alloc)
		sdoc, berr := sheet.build(raw, sspec, {}, alloc)
		testing.expect_value(t, berr, tape.Error(nil))
		if berr != nil { continue }
		defer tape.destroy(&sdoc)
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &sdoc, alloc), edit.Error(nil))
		defer edit.destroy(&ov)
		_, _ = edit.set_path(&ov, p_row_a[:], edit.val_string("20"))
		cres, cerr := sheet.commit(&ov, sspec, {}, alloc)
		testing.expect_value(t, cerr, edit.Error(nil))
		if cerr == nil {
			defer edit.destroy_commit_result(&cres)
			testing.expect_value(t, sheet.validate(cres.bytes, sspec, {}, alloc), nil)
		}
	}
}

// ---- 1D: Fact survival round-trips & cross-encoding query equivalence ----

@(test)
gate_fact_survival_and_cross_encoding_queries :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// 1. XML attributes & namespaces survive `xml -> bstury -> xml`.
	{
		xml_src := `<root xmlns="urn:default" xmlns:ns="urn:ns"><ns:item id="42">hello</ns:item></root>`
		xdoc, xerr := xml.build(transmute([]u8)xml_src, .Xml, {}, alloc)
		testing.expect_value(t, xerr, tape.Error(nil))
		defer tape.destroy(&xdoc)
		blob, serr := bstury.save_document(&xdoc, {preserve_styles = true}, alloc)
		testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
		defer delete(blob, alloc)
		ld, lerr := bstury.load_document(blob, {}, alloc)
		testing.expect_value(t, lerr.kind, bstury.Error_Kind.None)
		defer bstury.destroy(&ld)
		testing.expect(t, .Attribute in ld.document.present && .Namespace in ld.document.present)
		xout, _, werr := xml.write(&ld.document, .Xml, {}, alloc)
		testing.expect_value(t, werr, write.Error(nil))
		defer delete(xout, alloc)
		testing.expect(t, strings.contains(string(xout), `id="42"`))
		testing.expect(t, strings.contains(string(xout), `urn:ns`))
	}

	// 2. Comments survive `jsonc -> bstury -> jsonc` and `jsonc -> yaml -> toml -> hcl -> bstury`.
	{
		jc_src := "{\n  // header-note\n  \"a\": 1\n}\n"
		jdoc, jerr := json.build(transmute([]u8)jc_src, .Jsonc, {}, alloc)
		testing.expect_value(t, jerr, tape.Error(nil))
		defer tape.destroy(&jdoc)
		b1, serr := bstury.save_document(&jdoc, {preserve_styles = true}, alloc)
		testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
		defer delete(b1, alloc)
		ld, lerr := bstury.load_document(b1, {}, alloc)
		testing.expect_value(t, lerr.kind, bstury.Error_Kind.None)
		defer bstury.destroy(&ld)
		testing.expect(t, .Comment in ld.document.present)
		jout, _, werr := json.write(&ld.document, .Jsonc, {}, alloc)
		testing.expect_value(t, werr, write.Error(nil))
		defer delete(jout, alloc)
		testing.expect(t, strings.contains(string(jout), "header-note"))
	}

	// 3. Binary bytes survive `cbor -> msgpack -> bstury -> cbor`.
	{
		cb_in := []u8{0xA1, 0x61, 'b', 0x44, 0xDE, 0xAD, 0xBE, 0xEF}
		cdoc, cerr := cbor.build(cb_in, .Cbor, {}, alloc)
		testing.expect_value(t, cerr, tape.Error(nil))
		defer tape.destroy(&cdoc)
		mp_b, _, mwe := msgpack.write(&cdoc, .Msgpack, {}, alloc)
		testing.expect_value(t, mwe, write.Error(nil))
		defer delete(mp_b, alloc)
		mdoc, merr := msgpack.build(mp_b, .Msgpack, {}, alloc)
		testing.expect_value(t, merr, tape.Error(nil))
		defer tape.destroy(&mdoc)
		bblob, bse := bstury.save_document(&mdoc, {}, alloc)
		testing.expect_value(t, bse.kind, bstury.Error_Kind.None)
		defer delete(bblob, alloc)
		ld, ble := bstury.load_document(bblob, {}, alloc)
		testing.expect_value(t, ble.kind, bstury.Error_Kind.None)
		defer bstury.destroy(&ld)
		bn, pres := tape.member(tape.Reader{doc = &ld.document}, tape.ROOT, "b")
		testing.expect_value(t, pres, tape.Presence.Found)
		testing.expect_value(t, ld.document.nodes[bn].kind, tape.Kind.Bytes)
	}

	// 4. Cross-encoding query equivalence across NDJSON, CSV (inferred), CBOR, Parquet, Arrow, and .bstury.
	nd_sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&nd_sb)
	csv_sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&csv_sb)
	arr_sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&arr_sb)
	strings.write_string(&csv_sb, "id,grp,score,active\n")
	strings.write_byte(&arr_sb, '[')
	groups := [3]string{"alpha", "beta", "gamma"}
	row_sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&row_sb)
	for i in 0 ..< 20 {
		g := groups[i % 3]
		score := f64(30 + (i * 5) % 80)
		act := i % 2 == 0
		strings.builder_reset(&row_sb)
		fmt.sbprintf(&row_sb, "{{\"id\":%d,\"grp\":\"%s\",\"score\":%.1f,\"active\":%v}}", i + 1, g, score, act)
		row := strings.to_string(row_sb)
		strings.write_string(&nd_sb, row)
		strings.write_byte(&nd_sb, '\n')
		fmt.sbprintf(&csv_sb, "%d,%s,%.1f,%v\n", i + 1, g, score, act)
		if i > 0 { strings.write_byte(&arr_sb, ',') }
		strings.write_string(&arr_sb, row)
	}
	strings.write_byte(&arr_sb, ']')

	nd_bytes := transmute([]u8)strings.to_string(nd_sb)
	csv_bytes := transmute([]u8)strings.to_string(csv_sb)
	arr_doc, aerr := json.build(transmute([]u8)strings.to_string(arr_sb), .Json, {}, alloc)
	testing.expect_value(t, aerr, tape.Error(nil))
	defer tape.destroy(&arr_doc)

	cbor_bytes, _, cwerr := cbor.write(&arr_doc, .Cbor, {}, alloc); defer delete(cbor_bytes, alloc)
	pq_bytes, _, pqwerr := parquet.write(&arr_doc, .Parquet, {}, {}, alloc); defer delete(pq_bytes, alloc)
	ar_bytes, _, arwerr := arrow.write(&arr_doc, .File, {}, {}, alloc); defer delete(ar_bytes, alloc)
	bst_bytes, bserr := bstury.save_document(&arr_doc, {}, alloc)
	testing.expect(t, cwerr == nil && pqwerr == nil && arwerr == nil && bserr.kind == .None)
	defer delete(bst_bytes, alloc)

	Encoding :: struct {
		label:   string,
		bytes:   []u8,
		spec:    stury.Spec,
		framing: engine.Framing,
		read:    tape.Options,
		is_arr:  bool,
	}
	encs := [?]Encoding{
		{"ndjson", nd_bytes, json.Spec.Json, .Lines, {}, false},
		{"csv", csv_bytes, dsv.Spec.Csv, .Single, {format = tape.Dsv_Options{infer = true}}, true},
		{"cbor", cbor_bytes, cbor.Spec.Cbor, .Single, {}, true},
		{"parquet", pq_bytes, parquet.Spec.Parquet, .Single, {}, true},
		{"arrow", ar_bytes, arrow.Spec.File, .Single, {}, true},
		{"bstury", bst_bytes, bstury.Spec.Bstury, .Single, {}, true},
	}

	// SQL equivalence
	sp, serr := stury.sql_compile(`SELECT grp, COUNT(*) AS n, SUM(id) AS s FROM input WHERE active = true GROUP BY grp ORDER BY grp`)
	testing.expect_value(t, serr.kind, query.Compile_Error_Kind.None)
	defer stury.sql_destroy(sp)
	want_sql := ""
	defer delete(want_sql, alloc)
	for e, ei in encs {
		col: testkit.Emit_Collect
		defer testkit.emit_collect_destroy(&col)
		r := stury.sql_eval(sp, e.bytes, e.spec, testkit.emit_collect, &col, {framing = e.framing, read = e.read})
		defer stury.query_result_destroy(&r)
		testing.expectf(t, r.err == .None, "sql[%s] err=%v %s", e.label, r.err, r.message)
		joined := strings.join(col.items[:], "\n", alloc)
		defer delete(joined, alloc)
		if ei == 0 {
			want_sql = strings.clone(joined, alloc)
		} else {
			testing.expectf(t, joined == want_sql, "sql[%s] mismatch:\ngot:  %q\nwant: %q", e.label, joined, want_sql)
		}
	}

	// jq equivalence
	jp_arr, jpe1 := stury.jq_compile(`.[] | select(.active == true and .score >= 50) | {id, grp}`)
	jp_row, jpe2 := stury.jq_compile(`select(.active == true and .score >= 50) | {id, grp}`)
	testing.expect(t, len(jpe1) == 0 && len(jpe2) == 0)
	defer stury.jq_destroy(jp_arr)
	defer stury.jq_destroy(jp_row)
	want_jq := ""
	defer delete(want_jq, alloc)
	for e, ei in encs {
		col: testkit.Emit_Collect
		defer testkit.emit_collect_destroy(&col)
		prog := jp_arr if e.is_arr else jp_row
		r := stury.jq_run(prog, e.bytes, e.spec, testkit.emit_collect, &col, {framing = e.framing, read = e.read})
		defer stury.query_result_destroy(&r)
		testing.expectf(t, r.err == .None, "jq[%s] err=%v %s", e.label, r.err, r.message)
		joined := strings.join(col.items[:], "\n", alloc)
		defer delete(joined, alloc)
		if ei == 0 {
			want_jq = strings.clone(joined, alloc)
		} else {
			testing.expectf(t, joined == want_jq, "jq[%s] mismatch:\ngot:  %q\nwant: %q", e.label, joined, want_jq)
		}
	}

	// sq equivalence
	sq_arr, sqe1, sq_msg := stury.sq_compile(`for r in input { where r.active == true and r.score >= 50; yield {id: r.id, grp: r.grp} }`)
	if len(sq_msg) > 0 { delete(sq_msg, alloc) }
	testing.expect_value(t, sqe1, stury.Query_Error.None)
	defer stury.sq_destroy(sq_arr)
	// Keep compiler import happy if jq isn't directly referenced elsewhere.
	_ = jq.Compile_Error{}
	want_sq := ""
	defer delete(want_sq, alloc)
	for e in encs {
		if !e.is_arr { continue }
		col: testkit.Emit_Collect
		defer testkit.emit_collect_destroy(&col)
		r := stury.sq_eval(sq_arr, e.bytes, e.spec, testkit.emit_collect, &col, {framing = e.framing, read = e.read})
		defer stury.query_result_destroy(&r)
		testing.expectf(t, r.err == .None, "sq[%s] err=%v %s", e.label, r.err, r.message)
		joined := strings.join(col.items[:], "\n", alloc)
		defer delete(joined, alloc)
		if len(want_sq) == 0 {
			want_sq = strings.clone(joined, alloc)
		} else {
			testing.expectf(t, joined == want_sq, "sq[%s] mismatch:\ngot:  %q\nwant: %q", e.label, joined, want_sq)
		}
	}
	testing.expect_value(t, want_sq, want_jq)
}
