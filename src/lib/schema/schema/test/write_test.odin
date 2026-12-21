// `write_schema` refusals and `write_basic_report` on text no token can spell.
package schema_test

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit/util"

// A description of one node that allows every kind, with `title` set.
@(private = "file")
titled_description :: proc(title: string) -> rules.Description {
	d: rules.Description
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, title = title})
	return d
}

@(test)
write_schema_names_the_first_refused_keyword :: proc(t: ^testing.T) {
	util.deadline(t)
	d := titled_description("\xff")
	defer delete(d.nodes)
	d.nodes[0].default_of = rules.Value(true)

	doc, err := schema.write_schema(&d)
	defer schema.error_destroy(&err)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err.kind, schema.Error_Kind.Unsupported)
	testing.expect_value(t, err.keyword, "title")
}

@(test)
write_schema_names_properties_for_a_refused_property_name :: proc(t: ^testing.T) {
	util.deadline(t)
	d := titled_description("t")
	defer delete(d.nodes)
	defer delete(d.objects)
	append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})
	members := []rules.Member{{name = "a", node = 1}, {name = "\xff", node = 1}}
	append(&d.objects, rules.Object{members = members, additional = rules.NONE, keys = rules.NONE})
	d.nodes[0].object = 0

	doc, err := schema.write_schema(&d)
	defer schema.error_destroy(&err)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err.kind, schema.Error_Kind.Unsupported)
	testing.expect_value(t, err.keyword, "properties")
}

@(test)
write_schema_refuses_output_deeper_than_the_depth_cap :: proc(t: ^testing.T) {
	util.deadline(t)
	d := titled_description("")
	defer delete(d.nodes)
	CHAIN :: 12000 // each `not` nests one object level
	for i in 1 ..= CHAIN {
		d.nodes[i - 1].not = rules.Node_Index(i)
		append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
	}

	doc, err := schema.write_schema(&d)
	defer schema.error_destroy(&err)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err.kind, schema.Error_Kind.Unsupported)
	testing.expect(t, strings.contains(err.message, "deeper"))
}

@(test)
write_basic_report_spells_an_invalid_utf8_file_name_lossily :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	entries := []check.Check_Error{{kind = .Missing_Field, instance_location = "/\xff", keyword_location = "/required", expected = "k"}}

	doc, err := schema.write_basic_report(entries, "", nil, {file = "\xff.json"})
	defer schema.error_destroy(&err)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	text := written(t, &doc)
	testing.expect(t, strings.contains(text, `"instanceLocation":"/` + "\uFFFD" + `"`))
	testing.expect(t, strings.contains(text, "\"file\":\"�.json\""))
}

@(test)
write_basic_report_spells_valid_reports_messages_and_escaped_locations :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	empty, eerr := schema.write_basic_report(nil, "")
	defer schema.error_destroy(&eerr)
	defer tape.destroy_document(&empty)
	testing.expect_value(t, written(t, &empty), `{"valid":true}`)

	type_path := []tape.Step{tape.Name("type")}
	spaced_path := []tape.Step{tape.Name("a b")}
	entries := []check.Check_Error{
		{kind = .Wrong_Kind, instance_location = "/a", keyword_location = "/type", keyword_path = type_path, expected = "string"},
		{kind = .Missing_Field, keyword_location = "/a b", keyword_path = spaced_path, expected = "k"},
		{kind = .Not_A_Member, keyword = "enum", keyword_location = "/enum"},
		{kind = .Too_Short, keyword_location = "/minLength"},
	}
	doc, err := schema.write_basic_report(entries, "https://e.com/s", nil, {file = "d.json", truncated = true})
	defer schema.error_destroy(&err)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	testing.expect_value(t, written(t, &doc), `{"file":"d.json","valid":false,"errors":[` +
		`{"valid":false,"keywordLocation":"/type","absoluteKeywordLocation":"https://e.com/s#/type","instanceLocation":"/a","error":"expected string"},` +
		`{"valid":false,"keywordLocation":"/a b","absoluteKeywordLocation":"https://e.com/s#/a%20b","instanceLocation":"","error":"missing required property \"k\""},` +
		`{"valid":false,"keywordLocation":"/enum","absoluteKeywordLocation":"https://e.com/s#","instanceLocation":"","error":"value does not match enum"},` +
		`{"valid":false,"keywordLocation":"/minLength","absoluteKeywordLocation":"https://e.com/s#","instanceLocation":"","error":"string must have at least minLength characters"}],"truncated":true}`)
}

@(test)
write_basic_report_spells_false_subschemas_at_keyword_path :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	cases := [?]struct {
		schema_text, input, want_kw_loc, want_inst_loc, want_err: string,
	}{
		{
			`{"type":"object","properties":{"a":{"type":"integer"}},"additionalProperties":false}`,
			`{"a":1,"b":2}`,
			"/additionalProperties",
			"/b",
			"additional property not allowed",
		},
		{
			`{"type":"array","prefixItems":[{"type":"integer"}],"items":false}`,
			`[1,2]`,
			"/items",
			"/1",
			"item not allowed",
		},
		{
			`{"type":"object","properties":{"a":{"type":"integer"}},"unevaluatedProperties":false}`,
			`{"a":1,"b":2}`,
			"/unevaluatedProperties",
			"/b",
			"unevaluated property not allowed",
		},
		{
			`{"type":"array","prefixItems":[{"type":"integer"}],"unevaluatedItems":false}`,
			`[1,2]`,
			"/unevaluatedItems",
			"/1",
			"unevaluated item not allowed",
		},
		{
			`{"properties":{"x":false}}`,
			`{"x":1}`,
			"/properties/x",
			"/x",
			"false schema",
		},
		{
			`false`,
			`1`,
			"",
			"",
			"false schema",
		},
	}
	for cs in cases {
		cr := compile_or_fail(t, cs.schema_text)
		doc_in := built(t, cs.input)
		sink: check.Sink
		check.sink_init(&sink)
		res := schema.check_document(cr, &doc_in, &sink)
		testing.expectf(t, !res.valid && len(sink.entries) == 1, "%s: valid=%v n=%d", cs.schema_text, res.valid, len(sink.entries))
		if len(sink.entries) == 1 {
			testing.expect_value(t, sink.entries[0].keyword_location, cs.want_kw_loc)
			testing.expect_value(t, sink.entries[0].instance_location, cs.want_inst_loc)
		}
		rep, err := schema.write_basic_report(sink.entries[:], cr.description.uri, cr.description.bases[:])
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		text := written(t, &rep)
		testing.expectf(t, strings.contains(text, cs.want_err), "%s: got %s, want %q", cs.schema_text, text, cs.want_err)
		testing.expectf(t, !strings.contains(text, "/type\""), "%s: bogus /type in %s", cs.schema_text, text)
		tape.destroy_document(&rep)
		schema.error_destroy(&err)
		check.result_destroy(&res)
		check.sink_destroy(&sink)
		tape.destroy_document(&doc_in)
		schema.destroy(cr)
	}
}

@(test)
write_basic_report_absolute_location_for_cross_document_refs_and_anchors :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	Vfs :: struct { files: map[string]string }
	load_bytes :: proc(data: rawptr, uri: string, _: runtime.Allocator) -> ([]u8, bool, bool) {
		v := (^Vfs)(data)
		if text, ok := v.files[uri]; ok { return transmute([]u8)text, false, true }
		return nil, false, false
	}
	vfs := Vfs{files = make(map[string]string)}
	defer delete(vfs.files)
	vfs.files["https://e.com/other.json"] = `{"type":"integer"}`
	vfs.files["https://e.com/defs.json"] = `{"$id":"https://e.com/canonical-defs.json","$defs":{"num":{"$anchor":"myNum","type":"integer"}}}`
	vfs.files["https://e.com/mid.json"] = `{"$ref":"defs.json#/$defs/num"}`
	vfs.files["file:///local/other.json"] = `{"type":"integer"}`

	cases := [?]struct {
		schema_text, input, base, report_uri, want_kw, want_abs: string,
	}{
		// Same-document `$ref` into `$defs`.
		{`{"$id":"https://e.com/r","$defs":{"x":{"type":"string"}},"properties":{"p":{"$ref":"#/$defs/x"}}}`, `{"p":1}`, "", "*", `"keywordLocation":"/properties/p/$ref/type"`, `"absoluteKeywordLocation":"https://e.com/r#/$defs/x/type"`},
		// Cross-document `$ref` to another document root.
		{`{"$id":"https://e.com/root.json","properties":{"p":{"$ref":"other.json"}}}`, `{"p":"bad"}`, "", "*", `"keywordLocation":"/properties/p/$ref/type"`, `"absoluteKeywordLocation":"https://e.com/other.json#/type"`},
		// Cross-document `$ref` to an `$anchor` inside a document with its own `$id`.
		{`{"$id":"https://e.com/root.json","properties":{"p":{"$ref":"defs.json#myNum"}}}`, `{"p":"bad"}`, "", "*", "", `"absoluteKeywordLocation":"https://e.com/canonical-defs.json#/$defs/num/type"`},
		// Chained cross-document `$ref` (`root.json` -> `mid.json` -> `defs.json#/$defs/num`).
		{`{"$id":"https://e.com/root.json","properties":{"p":{"$ref":"mid.json"}}}`, `{"p":"bad"}`, "", "*", "", `"absoluteKeywordLocation":"https://e.com/canonical-defs.json#/$defs/num/type"`},
		// Same-document `$anchor` `$ref`.
		{`{"$id":"https://e.com/r","$defs":{"x":{"$anchor":"myStr","type":"string"}},"properties":{"p":{"$ref":"#myStr"}}}`, `{"p":1}`, "", "*", "", `"absoluteKeywordLocation":"https://e.com/r#/$defs/x/type"`},
		// Local `file://` schema without `$id` does not leak `file://` when `report_uri` is `""`.
		{`{"properties":{"p":{"$ref":"other.json"}}}`, `{"p":"bad"}`, "file:///local/main.json", "", "", ""},
	}
	for cs, ci in cases {
		cr := compile_or_fail(t, cs.schema_text, {base = cs.base, loader = {load_bytes = load_bytes, data = &vfs}})
		bad := built(t, cs.input)
		sink: check.Sink
		check.sink_init(&sink)
		res := schema.check_document(cr, &bad, &sink)
		testing.expect_value(t, len(sink.entries), 1)
		ruri := cr.description.uri if cs.report_uri == "*" else cs.report_uri
		rep, err := schema.write_basic_report(sink.entries[:], ruri, cr.description.bases[:])
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		text := written(t, &rep)
		if cs.want_kw != "" { testing.expectf(t, strings.contains(text, cs.want_kw), "case %d got: %s", ci, text) }
		if cs.want_abs != "" {
			testing.expectf(t, strings.contains(text, cs.want_abs), "case %d got: %s", ci, text)
		} else {
			testing.expectf(t, !strings.contains(text, "absoluteKeywordLocation"), "case %d unexpected location: %s", ci, text)
		}
		if ci == 3 {
			// Sweep OOM inside `absolute_base` on the chained cross-doc case.
			for fail_at in 0 ..< 24 {
				f := util.Failing{backing = context.allocator, fail_at = fail_at}
				od, oerr := schema.write_basic_report(sink.entries[:], ruri, cr.description.bases[:], {}, util.failing_allocator(&f))
				if oerr.kind == .None {
					testing.expect(t, strings.contains(written(t, &od), cs.want_abs))
					tape.destroy_document(&od)
					break
				}
				testing.expect_value(t, oerr.kind, schema.Error_Kind.No_Memory)
				schema.error_destroy(&oerr)
			}
		}
		tape.destroy_document(&rep)
		schema.error_destroy(&err)
		check.result_destroy(&res)
		check.sink_destroy(&sink)
		tape.destroy_document(&bad)
		schema.destroy(cr)
	}

	// `$dynamicAnchor` `"$foo"` -> `"_foo"` must not collide with an existing `"_foo"` anchor.
	d: rules.Description
	defer rules.description_destroy(&d)
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = -1}, rules.Node{kinds = {.String}, array = -1, object = -1}, rules.Node{kinds = {.Integer}, array = -1, object = -1})
	append(&d.anchors, rules.Anchor{name = "$recursive", resource = 0, node = 1}, rules.Anchor{name = "_recursive", resource = 0, node = 2})
	all_nodes := [2]rules.Node_Index{1, 2}
	d.nodes[0].all_of = all_nodes[:]
	defer { d.nodes[0].all_of = nil }
	d.nodes[0].dynamic_ref = 1
	wd, werr := schema.write_schema(&d)
	defer schema.error_destroy(&werr)
	defer tape.destroy_document(&wd)
	testing.expect_value(t, werr.kind, schema.Error_Kind.None)
	wtxt := written(t, &wd)
	testing.expect_value(t, strings.count(wtxt, `"$dynamicAnchor":"_recursive"`), 1)
	testing.expect_value(t, strings.count(wtxt, `"$dynamicAnchor":"_recursive_"`), 1)
}
