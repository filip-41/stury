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
	entries := []check.Check_Error{{kind = .Missing_Field, instance_location = "/a", keyword_location = "/required", expected = "k"}}

	doc, err := schema.write_basic_report(entries, "", nil, {file = "\xff.json"})
	defer schema.error_destroy(&err)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	text := written(t, &doc)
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
write_basic_report_locates_an_error_below_a_ref_in_the_target :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	cr := compile_or_fail(t, `{"$id":"https://e.com/r","$defs":{"x":{"type":"string"}},"properties":{"p":{"$ref":"#/$defs/x"}}}`)
	defer schema.destroy(cr)
	bad := built(t, `{"p":1}`)
	defer tape.destroy_document(&bad)
	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	res := schema.check_document(cr, &bad, &sink)
	defer check.result_destroy(&res)
	testing.expect_value(t, len(sink.entries), 1)

	doc, err := schema.write_basic_report(sink.entries[:], cr.description.uri, cr.description.bases[:], {schema = &cr.doc})
	defer schema.error_destroy(&err)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	text := written(t, &doc)
	testing.expect(t, strings.contains(text, `"keywordLocation":"/properties/p/$ref/type"`))
	testing.expect(t, strings.contains(text, `"absoluteKeywordLocation":"https://e.com/r#/$defs/x/type"`))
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
		rep, err := schema.write_basic_report(sink.entries[:], cr.description.uri, cr.description.bases[:], {schema = &cr.doc})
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

	// 1. Cross-document `$ref` to another document root (no `$id` in target -> resolved retrieval URI).
	{
		cr := compile_or_fail(t, `{"$id":"https://e.com/root.json","properties":{"p":{"$ref":"other.json"}}}`, {
			loader = {load_bytes = load_bytes, data = &vfs},
		})
		defer schema.destroy(cr)
		bad := built(t, `{"p":"bad"}`)
		defer tape.destroy_document(&bad)
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		res := schema.check_document(cr, &bad, &sink)
		defer check.result_destroy(&res)
		testing.expect_value(t, len(sink.entries), 1)
		rep, err := schema.write_basic_report(sink.entries[:], cr.description.uri, cr.description.bases[:], {schema = &cr.doc})
		defer schema.error_destroy(&err)
		defer tape.destroy_document(&rep)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		text := written(t, &rep)
		testing.expect(t, strings.contains(text, `"keywordLocation":"/properties/p/$ref/type"`))
		testing.expectf(t, strings.contains(text, `"absoluteKeywordLocation":"https://e.com/other.json#/type"`), "got: %s", text)
	}

	// 2. Cross-document `$ref` to an `$anchor` inside a document that declares its own canonical `$id`.
	{
		cr := compile_or_fail(t, `{"$id":"https://e.com/root.json","properties":{"p":{"$ref":"defs.json#myNum"}}}`, {
			loader = {load_bytes = load_bytes, data = &vfs},
		})
		defer schema.destroy(cr)
		bad := built(t, `{"p":"bad"}`)
		defer tape.destroy_document(&bad)
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		res := schema.check_document(cr, &bad, &sink)
		defer check.result_destroy(&res)
		testing.expect_value(t, len(sink.entries), 1)
		rep, err := schema.write_basic_report(sink.entries[:], cr.description.uri, cr.description.bases[:], {schema = &cr.doc})
		defer schema.error_destroy(&err)
		defer tape.destroy_document(&rep)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		text := written(t, &rep)
		testing.expectf(t, strings.contains(text, `"absoluteKeywordLocation":"https://e.com/canonical-defs.json#/$defs/num/type"`), "got: %s", text)
	}

	// 3. Chained cross-document `$ref` (`root.json` -> `mid.json` -> `defs.json#/$defs/num`).
	{
		cr := compile_or_fail(t, `{"$id":"https://e.com/root.json","properties":{"p":{"$ref":"mid.json"}}}`, {
			loader = {load_bytes = load_bytes, data = &vfs},
		})
		defer schema.destroy(cr)
		bad := built(t, `{"p":"bad"}`)
		defer tape.destroy_document(&bad)
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		res := schema.check_document(cr, &bad, &sink)
		defer check.result_destroy(&res)
		testing.expect_value(t, len(sink.entries), 1)
		rep, err := schema.write_basic_report(sink.entries[:], cr.description.uri, cr.description.bases[:], {schema = &cr.doc})
		defer schema.error_destroy(&err)
		defer tape.destroy_document(&rep)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		text := written(t, &rep)
		testing.expectf(t, strings.contains(text, `"absoluteKeywordLocation":"https://e.com/canonical-defs.json#/$defs/num/type"`), "got: %s", text)
	}

	// 4. Same-document `$anchor` `$ref`.
	{
		cr := compile_or_fail(t, `{"$id":"https://e.com/r","$defs":{"x":{"$anchor":"myStr","type":"string"}},"properties":{"p":{"$ref":"#myStr"}}}`)
		defer schema.destroy(cr)
		bad := built(t, `{"p":1}`)
		defer tape.destroy_document(&bad)
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		res := schema.check_document(cr, &bad, &sink)
		defer check.result_destroy(&res)
		testing.expect_value(t, len(sink.entries), 1)
		rep, err := schema.write_basic_report(sink.entries[:], cr.description.uri, cr.description.bases[:], {schema = &cr.doc})
		defer schema.error_destroy(&err)
		defer tape.destroy_document(&rep)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		text := written(t, &rep)
		testing.expectf(t, strings.contains(text, `"absoluteKeywordLocation":"https://e.com/r#/$defs/x/type"`), "got: %s", text)
	}

	// 5. Local `file://` schema without `$id` (when caller strips `file://` by passing `uri = ""`) does not leak `file://`.
	{
		cr := compile_or_fail(t, `{"properties":{"p":{"$ref":"other.json"}}}`, {
			base   = "file:///local/main.json",
			loader = {load_bytes = load_bytes, data = &vfs},
		})
		defer schema.destroy(cr)
		bad := built(t, `{"p":"bad"}`)
		defer tape.destroy_document(&bad)
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		res := schema.check_document(cr, &bad, &sink)
		defer check.result_destroy(&res)
		testing.expect_value(t, len(sink.entries), 1)
		rep, err := schema.write_basic_report(sink.entries[:], "", cr.description.bases[:], {schema = &cr.doc})
		defer schema.error_destroy(&err)
		defer tape.destroy_document(&rep)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		text := written(t, &rep)
		testing.expectf(t, !strings.contains(text, "absoluteKeywordLocation"), "unexpected file:// location: %s", text)
	}
}
