// JSON Schema Draft 4 / 6 / 7 / 2019-09 / 2020-12 reading and compiling, schemas read from other mock texts, writing,
// draft conversion, Basic Output reports and pieces.
package schema_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private)
convert_to_2020_12 :: proc(doc: ^tape.Document, opts := schema.Options{}, allocator := context.allocator) -> (tape.Document, schema.Error) {
	c, cerr := schema.compile_document(doc, tape.ROOT, opts, allocator)
	if cerr.kind != .None { return {}, cerr }
	defer schema.destroy(c)
	return schema.write_schema(c.description, allocator)
}

@(test)
draft4_keywords_and_rules :: proc(t: ^testing.T) {
	util.deadline(t)
	s := `{
		"$schema": "http://json-schema.org/draft-04/schema#",
		"id": "https://example.com/d4.json",
		"type": "object",
		"definitions": {
			"posInt": {
				"type": "integer",
				"minimum": 0,
				"exclusiveMinimum": true,
				"maximum": 10,
				"exclusiveMaximum": true
			}
		},
		"properties": {
			"n": {"$ref": "#/definitions/posInt"},
			"pair": {
				"type": "array",
				"items": [{"type": "string"}, {"type": "integer"}],
				"additionalItems": false
			},
			"a": {"type": "number"},
			"b": {"type": "number"}
		},
		"required": ["n"],
		"dependencies": {
			"a": ["b"]
		},
		"additionalProperties": false
	}`
	c := compile_or_fail(t, s)
	defer schema.destroy(c)

	expect_valid(t, c, `{"n": 5, "pair": ["hi", 2]}`, true)
	// Draft 4 exclusiveMinimum/exclusiveMaximum
	expect_valid(t, c, `{"n": 0}`, false)
	expect_valid(t, c, `{"n": 10}`, false)
	// Draft 4 integer rejects `1.0` (integer_spelled)
	expect_valid(t, c, `{"n": 5.0}`, false)
	// Tuple items + additionalItems: false
	expect_valid(t, c, `{"n": 1, "pair": ["hi", 2, 3]}`, false)
	// dependencies array form
	expect_valid(t, c, `{"n": 1, "a": 1}`, false)
	expect_valid(t, c, `{"n": 1, "a": 1, "b": 2}`, true)
	// additionalProperties: false
	expect_valid(t, c, `{"n": 1, "extra": 1}`, false)

	// Draft 4 refuses boolean root schema
	err := compile_error(`true`, {draft = .D04})
	testing.expect_value(t, err.kind, schema.Error_Kind.Bad_Schema)
	schema.error_destroy(&err)

	// Draft 4 refuses empty required array and duplicate enum values
	err2 := compile_error(`{"$schema":"http://json-schema.org/draft-04/schema#","required":[]}`)
	testing.expect_value(t, err2.kind, schema.Error_Kind.Bad_Schema)
	schema.error_destroy(&err2)

	err3 := compile_error(`{"$schema":"http://json-schema.org/draft-04/schema#","enum":[1, 1.0]}`)
	testing.expect_value(t, err3.kind, schema.Error_Kind.Bad_Schema)
	schema.error_destroy(&err3)

	// Draft 4 `$ref` overrides sibling keywords
	c_ref := compile_or_fail(t, `{"$schema":"http://json-schema.org/draft-04/schema#","definitions":{"s":{"type":"string"}},"$ref":"#/definitions/s","type":"integer"}`)
	defer schema.destroy(c_ref)
	expect_valid(t, c_ref, `"hello"`, true)
	expect_valid(t, c_ref, `42`, false)
}

@(test)
draft6_and_draft7_keywords :: proc(t: ^testing.T) {
	util.deadline(t)
	// Draft 6: boolean root, numeric exclusiveMinimum, const, contains, propertyNames
	c6 := compile_or_fail(t, `{
		"$schema": "http://json-schema.org/draft-06/schema#",
		"type": "object",
		"propertyNames": {"minLength": 2},
		"properties": {
			"ver": {"const": 6},
			"gt0": {"type": "number", "exclusiveMinimum": 0},
			"arr": {"type": "array", "contains": {"type": "integer", "minimum": 10}}
		}
	}`)
	defer schema.destroy(c6)
	expect_valid(t, c6, `{"ver": 6, "gt0": 0.1, "arr": [1, 10]}`, true)
	expect_valid(t, c6, `{"ver": 7}`, false)
	expect_valid(t, c6, `{"gt0": 0}`, false)
	expect_valid(t, c6, `{"arr": [1, 2]}`, false)
	expect_valid(t, c6, `{"x": 1}`, false)

	// Draft 7: if / then / else + format assertion
	c7 := compile_or_fail(t, `{
		"$schema": "http://json-schema.org/draft-07/schema#",
		"type": "object",
		"properties": {
			"kind": {"type": "string"},
			"day": {"type": "string", "format": "date"}
		},
		"if": {"properties": {"kind": {"const": "dated"}}, "required": ["kind"]},
		"then": {"required": ["day"]},
		"else": {"not": {"required": ["day"]}}
	}`, {format_assert = true})
	defer schema.destroy(c7)
	expect_valid(t, c7, `{"kind": "dated", "day": "2026-11-25"}`, true)
	expect_valid(t, c7, `{"kind": "dated", "day": "not-a-date"}`, false)
	expect_valid(t, c7, `{"kind": "dated"}`, false)
	expect_valid(t, c7, `{"kind": "plain"}`, true)
	expect_valid(t, c7, `{"kind": "plain", "day": "2026-11-25"}`, false)
}

@(test)
draft2019_09_and_2020_12_keywords :: proc(t: ^testing.T) {
	util.deadline(t)
	// Draft 2019-09: $defs, $anchor, $recursiveAnchor/$recursiveRef, dependentRequired/dependentSchemas,
	// minContains/maxContains, unevaluatedProperties
	c19 := compile_or_fail(t, `{
		"$schema": "https://json-schema.org/draft/2019-09/schema",
		"$id": "https://example.com/tree19",
		"$recursiveAnchor": true,
		"type": "object",
		"properties": {
			"val": {"type": "integer"},
			"next": {"$recursiveRef": "#"}
		},
		"required": ["val"],
		"unevaluatedProperties": false
	}`)
	defer schema.destroy(c19)
	expect_valid(t, c19, `{"val": 1, "next": {"val": 2}}`, true)
	expect_valid(t, c19, `{"val": 1, "next": {"val": "bad"}}`, false)
	expect_valid(t, c19, `{"val": 1, "extra": true}`, false)

	// Draft 2020-12: prefixItems + items + contains + minContains/maxContains + uniqueItems + unevaluatedItems
	c20 := compile_or_fail(t, `{
		"$schema": "https://json-schema.org/draft/2020-12/schema",
		"type": "array",
		"prefixItems": [{"type": "string"}],
		"contains": {"type": "integer", "minimum": 10},
		"minContains": 1,
		"maxContains": 2,
		"uniqueItems": true,
		"unevaluatedItems": {"type": "boolean"}
	}`)
	defer schema.destroy(c20)
	// In 2020-12, `contains` evaluates matching elements for `unevaluatedItems`
	expect_valid(t, c20, `["head", 10, true]`, true)
	expect_valid(t, c20, `["head", 10, 20, false]`, true)
	expect_valid(t, c20, `["head", 10, 10]`, false) // not unique
	expect_valid(t, c20, `["head", 10, 20, 30]`, false) // maxContains = 2
	expect_valid(t, c20, `["head", 10, "stray"]`, false) // unevaluatedItems rejects string

	// Draft 2020-12: $dynamicAnchor + $dynamicRef across embedded $id resources
	c_dyn := compile_or_fail(t, `{
		"$schema": "https://json-schema.org/draft/2020-12/schema",
		"$id": "https://example.com/outer",
		"$defs": {
			"overrideItem": {
				"$dynamicAnchor": "item",
				"type": "integer"
			},
			"list": {
				"$id": "https://example.com/list",
				"$defs": {
					"defaultItem": {
						"$dynamicAnchor": "item",
						"type": "string"
					}
				},
				"type": "array",
				"items": {"$dynamicRef": "#item"}
			}
		},
		"$ref": "https://example.com/list"
	}`)
	defer schema.destroy(c_dyn)
	// `outer` defines `$dynamicAnchor: "item"` as integer, and list's `$dynamicRef: "#item"` resolves to outer's
	expect_valid(t, c_dyn, `[1, 2, 3]`, true)
	expect_valid(t, c_dyn, `["a", "b"]`, false)
}

@(test)
format_agnostic_schema_documents :: proc(t: ^testing.T) {
	util.deadline(t)
	// A schema document read as a markup-like text compiles directly through `compile_document`, with no reader.
	sdoc := built(t, `{
		"type": "object",
		"required": ["name", "port"],
		"additionalProperties": false,
		"properties": {
			"name": {"type": "string", "minLength": 1},
			"port": {"type": "integer", "minimum": 1, "maximum": 65535}
		}
	}`, &mock.GROUP_FMT)
	defer tape.destroy_document(&sdoc)

	c, cerr := schema.compile_document(&sdoc)
	defer schema.error_destroy(&cerr)
	testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
	defer schema.destroy(c)

	expect_valid(t, c, `{"name": "api", "port": 8080}`, true)
	expect_valid(t, c, `{"name": "", "port": 8080}`, false)
	expect_valid(t, c, `{"name": "api", "port": 70000}`, false)

	// Instances of other formats are judged by the same plan, streamed and as built documents.
	for format in ([?]^tape.Format{&mock.GROUP_FMT, &mock.BINARY_FMT, &mock.NAMES_FMT}) {
		inst := `{"name": "api", "port": 443}`
		res := mock.check_text(inst, &c.plan, format)
		testing.expectf(t, res.valid, "%s: stream refused %q", format.name, inst)
		check.result_destroy(&res)
		doc := built(t, inst, format)
		testing.expectf(t, valid_document(c, &doc), "%s: document refused %q", format.name, inst)
		tape.destroy_document(&doc)
		bad := `{"name": "api", "port": 0}`
		doc_bad := built(t, bad, format)
		testing.expectf(t, !valid_document(c, &doc_bad), "%s: document accepted %q", format.name, bad)
		tape.destroy_document(&doc_bad)
	}
}

@(test)
write_schema_convert_report_and_pieces :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// Convert a Draft 4 schema to normalized Draft 2020-12 and verify roundtrip behavior
	d4 := `{
		"$schema": "http://json-schema.org/draft-04/schema#",
		"definitions": {
			"item": {"type": "string", "minLength": 2}
		},
		"type": "array",
		"items": [{"$ref": "#/definitions/item"}],
		"additionalItems": {"type": "number", "minimum": 0, "exclusiveMinimum": true},
		"minItems": 1
	}`
	d4_doc := built(t, d4)
	defer tape.destroy_document(&d4_doc)

	d20_doc, werr := convert_to_2020_12(&d4_doc)
	defer schema.error_destroy(&werr)
	testing.expect_value(t, werr.kind, schema.Error_Kind.None)
	defer tape.destroy_document(&d20_doc)

	d20_str := written(t, &d20_doc)
	testing.expect(t, strings.contains(d20_str, `"https://json-schema.org/draft/2020-12/schema"`))
	testing.expect(t, strings.contains(d20_str, `"prefixItems"`))
	testing.expect(t, strings.contains(d20_str, `"exclusiveMinimum"`))
	testing.expect(t, strings.contains(d20_str, `"$defs"`))

	c20 := compile_or_fail(t, d20_str)
	defer schema.destroy(c20)
	expect_valid(t, c20, `["ab", 0.5]`, true)
	expect_valid(t, c20, `["a", 0.5]`, false)
	expect_valid(t, c20, `["ab", 0]`, false)

	// Structured Basic Output report with embedded `$id` base
	rep_schema := `{
		"$id": "https://example.com/root.json",
		"type": "object",
		"properties": {
			"sub": {
				"$id": "https://example.com/sub.json",
				"type": "object",
				"properties": {"age": {"type": "integer", "minimum": 18}}
			}
		}
	}`
	cr := compile_or_fail(t, rep_schema)
	defer schema.destroy(cr)

	bad_doc := built(t, `{"sub": {"age": 12}}`)
	defer tape.destroy_document(&bad_doc)
	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	res := schema.check_document(cr, &bad_doc, &sink)
	defer check.result_destroy(&res)
	testing.expect(t, !res.valid)
	testing.expect(t, len(sink.entries) == 1)

	rep_doc, rerr := schema.write_basic_report(sink.entries[:], cr.description.uri, cr.description.bases[:], {file = "data.json"})
	defer schema.error_destroy(&rerr)
	testing.expect_value(t, rerr.kind, schema.Error_Kind.None)
	defer tape.destroy_document(&rep_doc)
	rep_str := written(t, &rep_doc)
	testing.expect(t, strings.contains(rep_str, `"valid":false`))
	testing.expect(t, strings.contains(rep_str, `"file":"data.json"`))
	testing.expect(t, strings.contains(rep_str, `"instanceLocation":"/sub/age"`))
	testing.expect(t, strings.contains(rep_str, `"absoluteKeywordLocation":"https://example.com/sub.json#/properties/age/minimum"`))
}

@(test)
draft2019_09_contains_conversion_lax_numbers_and_wide_object_edge_cases :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// 1. Draft 2019-09 `contains` does NOT evaluate items for `unevaluatedItems: false`,
	//    and `read` + `write_schema` preserves that exact semantics in Draft 2020-12
	d19_src := `{
		"$schema": "https://json-schema.org/draft/2019-09/schema",
		"type": "array",
		"contains": {"type": "integer"},
		"unevaluatedItems": false
	}`
	c19 := compile_or_fail(t, d19_src)
	defer schema.destroy(c19)
	expect_valid(t, c19, `[1]`, false)

	d19_doc := built(t, d19_src)
	defer tape.destroy_document(&d19_doc)
	conv, cerr := convert_to_2020_12(&d19_doc)
	defer schema.error_destroy(&cerr)
	testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
	defer tape.destroy_document(&conv)
	c20 := compile_or_fail(t, written(t, &conv))
	defer schema.destroy(c20)
	expect_valid(t, c20, `[1]`, false)

	// 2. Scientific integer counts (`minLength: 1.5e1` == 15)
	c_sci := compile_or_fail(t, `{"type": "string", "minLength": 1.5e1}`)
	defer schema.destroy(c_sci)
	expect_valid(t, c_sci, `"123456789012345"`, true)
	expect_valid(t, c_sci, `"12345678901234"`, false)

	// 3. Draft 2020-12 forbids empty `#` fragment in `$id`
	id_err := compile_error(`{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://example.com/a#"}`)
	testing.expect_value(t, id_err.kind, schema.Error_Kind.Bad_Schema)
	schema.error_destroy(&id_err)

	// 4. Lax number spellings (`.5`, `+5`) normalize to strict RFC 8259 numbers in the converted schema
	lax_doc := built(t, `{"enum": [.5, +5]}`)
	defer tape.destroy_document(&lax_doc)
	lax_out, lax_err := convert_to_2020_12(&lax_doc)
	defer schema.error_destroy(&lax_err)
	testing.expect_value(t, lax_err.kind, schema.Error_Kind.None)
	defer tape.destroy_document(&lax_out)
	// The output must read as strict RFC 8259 text and validate `0.5` and `5`.
	lax_text := written(t, &lax_out)
	strict, strict_err := mock.build_text(lax_text, opts = {})
	testing.expect_value(t, strict_err, nil)
	tape.destroy_document(&strict)
	c_lax := compile_or_fail(t, lax_text)
	defer schema.destroy(c_lax)
	expect_valid(t, c_lax, `0.5`, true)
	expect_valid(t, c_lax, `5`, true)
	expect_valid(t, c_lax, `2`, false)

	// 5. An object with >= 8191 keys exercises `doc.counts` overflow during validation
	row_c := compile_or_fail(t, `{"type": "object", "required": ["k0"]}`)
	defer schema.destroy(row_c)
	wide_b := strings.builder_make(0, 8200 * 10 + 16)
	defer strings.builder_destroy(&wide_b)
	strings.write_byte(&wide_b, '{')
	for i in 0 ..< 8200 {
		if i > 0 {
			strings.write_byte(&wide_b, ',')
		}
		strings.write_string(&wide_b, `"k`)
		strings.write_int(&wide_b, i)
		strings.write_string(&wide_b, `":1`)
	}
	strings.write_byte(&wide_b, '}')
	wide_doc := built(t, strings.to_string(wide_b))
	defer tape.destroy_document(&wide_doc)
	wres := schema.check_document(row_c, &wide_doc)
	defer check.result_destroy(&wres)
	testing.expect(t, wres.valid)
}

@(test)
duplicate_key_policies_first_last_refuse :: proc(t: ^testing.T) {
	util.deadline(t)
	dup_json := `{"a": "bad", "a": 42}`
	doc := built(t, dup_json)
	defer tape.destroy_document(&doc)

	s := `{"type": "object", "properties": {"a": {"type": "integer"}}, "required": ["a"]}`
	c_last := compile_or_fail(t, s, {dups = .Last})
	defer schema.destroy(c_last)
	testing.expect(t, valid_document(c_last, &doc))

	c_first := compile_or_fail(t, s, {dups = .First})
	defer schema.destroy(c_first)
	testing.expect(t, !valid_document(c_first, &doc))

	c_refuse := compile_or_fail(t, s, {dups = .Refuse})
	defer schema.destroy(c_refuse)
	r_ref := mock.check_text(dup_json, &c_refuse.plan, nil, {dups = .Refuse})
	defer check.result_destroy(&r_ref)
	testing.expect(t, !r_ref.valid)
}

@(test)
compile_text_reads_through_its_reader_and_keeps_its_own_copy :: proc(t: ^testing.T) {
	util.deadline(t)
	buf := make([]u8, 64)
	defer delete(buf)
	copy(buf, `{"type":"integer","minimum":5}`)
	text := buf[:len(`{"type":"integer","minimum":5}`)]

	c, err := schema.compile_text(text, {reader = reader()})
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	defer schema.destroy(c)

	// The caller's buffer is free to change once the schema is compiled.
	for &b in buf { b = 'x' }
	expect_valid(t, c, `5`, true)
	expect_valid(t, c, `4`, false)
	expect_valid(t, c, `"5"`, false)
	again := written_description(t, c)
	defer free_all(context.temp_allocator)
	testing.expect_value(t, again, `{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"integer","minimum":5}`)

	// With no reader there is no way to read text.
	_, nerr := schema.compile_text(transmute([]u8)string(`{"type":"integer"}`))
	testing.expect_value(t, nerr.kind, schema.Error_Kind.Bad_Option)
	schema.error_destroy(&nerr)
}

@(private = "file")
written_description :: proc(t: ^testing.T, c: ^schema.Compiled) -> string {
	doc, err := schema.write_schema(c.description)
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	defer tape.destroy_document(&doc)
	return written(t, &doc)
}

@(test)
keywords_belong_to_the_drafts_that_define_them :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// A keyword outside its drafts is an annotation: `contains` is no keyword in draft 4, `prefixItems` none in 2019-09,
	// and `dependentSchemas` none in draft 7.
	draft_04 := compile_or_fail(t, `{"$schema": "http://json-schema.org/draft-04/schema#", "contains": {"type": "string"}}`)
	defer schema.destroy(draft_04)
	expect_valid(t, draft_04, `[1]`, true)
	c_2019 := compile_or_fail(t, `{"$schema": "https://json-schema.org/draft/2019-09/schema", "prefixItems": [{"type": "string"}]}`)
	defer schema.destroy(c_2019)
	expect_valid(t, c_2019, `[1]`, true)
	c_07 := compile_or_fail(t, `{"$schema": "http://json-schema.org/draft-07/schema#", "dependentSchemas": {"a": false}}`)
	defer schema.destroy(c_07)
	expect_valid(t, c_07, `{"a": 1}`, true)
	c_2020 := compile_or_fail(t, `{"contains": {"type": "string"}, "prefixItems": [{"type": "string"}]}`)
	defer schema.destroy(c_2020)
	expect_valid(t, c_2020, `["a", "b"]`, true)
	expect_valid(t, c_2020, `[1]`, false)

	// A keyword is read by its decoded spelling, and a name that merely resembles one is an annotation.
	escaped := compile_or_fail(t, `{"\u0074ype": "integer", "typo": 1, "types": "x", "minimumm": 3, "m": 1, "this-key-is-longer-than-any-keyword-and-is-ignored-whatever-it-says": 1}`)
	defer schema.destroy(escaped)
	expect_valid(t, escaped, `1`, true)
	expect_valid(t, escaped, `"s"`, false)
}

@(test)
partial_schema_document_is_refused_not_read_as_empty :: proc(t: ^testing.T) {
	util.deadline(t)
	doc := built(t, `{"type": "integer"}`)
	defer tape.destroy_document(&doc)
	partial: tape.Partial
	doc.partial = &partial
	defer doc.partial = nil
	c, err := schema.compile_document(&doc)
	defer schema.error_destroy(&err)
	testing.expect(t, c == nil)
	testing.expect_value(t, err.kind, schema.Error_Kind.Unsupported)
}

@(test)
compile_text_keeps_a_copy :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	src := make([]u8, len(`{"type": "integer"}`))
	defer delete(src)
	copy(src, `{"type": "integer"}`)
	c := compile_or_fail(t, string(src))
	defer schema.destroy(c)
	for &b in src { b = 'x' }
	expect_valid(t, c, `1`, true)
	expect_valid(t, c, `"s"`, false)
}

@(test)
convert_reports_a_missing_reader_for_a_vendored_meta_schema :: proc(t: ^testing.T) {
	util.deadline(t)
	doc := built(t, `{"$ref": "https://json-schema.org/draft/2020-12/schema"}`)
	defer tape.destroy_document(&doc)
	_, err := convert_to_2020_12(&doc)
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.Bad_Option)
}

@(private = "file")
SWEPT_SCHEMA :: `{"$schema": "https://json-schema.org/draft/2020-12/schema", "$defs": {"n": {"type": "integer", "minimum": 0}}, "type": "object", "properties": {"a": {"$ref": "#/$defs/n"}, "b": {"type": "string", "pattern": "^x+$"}, "c": {"enum": [1, "two", null]}}, "required": ["a"], "dependentRequired": {"a": ["b"]}, "anyOf": [{"required": ["b"]}, {"required": ["c"]}]}`

@(test)
compile_text_frees_everything_under_each_failed_allocation :: proc(t: ^testing.T) {
	util.deadline(t)
	s := util.sweep_failures(proc(_: rawptr, a: runtime.Allocator) {
		c, err := schema.compile_text(transmute([]u8)string(SWEPT_SCHEMA), {reader = reader()}, a)
		schema.error_destroy(&err)
		if c != nil { schema.destroy(c) }
	}, nil)
	testing.expectf(t, s.bad == 0, "%d of %d runs left a block live or freed one twice, first at %d", s.bad, s.runs, s.first_bad)
	testing.expectf(t, s.refused > 20, "the sweep refused only %d allocations", s.refused)
}

@(test)
schema_read_takes_the_duplicate_policy_of_its_options :: proc(t: ^testing.T) {
	util.deadline(t)
	text := `{"type": "string", "type": "integer"}`
	first := compile_or_fail(t, text, {dups = .First})
	if first != nil {
		defer schema.destroy(first)
		expect_valid(t, first, `"x"`, true)
	}
	last := compile_or_fail(t, text, {dups = .Last})
	if last != nil {
		defer schema.destroy(last)
		expect_valid(t, last, `"x"`, false)
	}

	doc := built(t, text)
	defer tape.destroy_document(&doc)
	held, err := schema.compile_document(&doc, opts = {dups = .First})
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	if held != nil {
		defer schema.destroy(held)
		expect_valid(t, held, `"x"`, true)
	}
}

@(test)
schema_read_refuses_repeated_keys_under_refuse :: proc(t: ^testing.T) {
	util.deadline(t)
	text := `{"properties": {"a": {"type": "string"}, "a": {}}}`
	terr := compile_error(text, {dups = .Refuse})
	defer schema.error_destroy(&terr)
	testing.expect(t, terr.kind != .None, "schema text with a repeated key was read under .Refuse")

	doc := built(t, text)
	defer tape.destroy_document(&doc)
	c, derr := schema.compile_document(&doc, opts = {dups = .Refuse})
	defer schema.error_destroy(&derr)
	if c != nil { schema.destroy(c) }
	testing.expect_value(t, derr.kind, schema.Error_Kind.Bad_Schema)

	all := compile_or_fail(t, `{"type": "string", "type": "integer"}`, {dups = .All})
	if all != nil {
		defer schema.destroy(all)
		expect_valid(t, all, `1`, true)
	}
}

@(test)
schema_read_keeps_to_the_budget_of_its_options :: proc(t: ^testing.T) {
	util.deadline(t)
	text := `{"items": {"items": {"items": {"items": {"type": "string"}}}}}`
	terr := compile_error(text, {budget = {depth = 3}})
	defer schema.error_destroy(&terr)
	_, exceeded := terr.tape_err.(tape.Exceeded)
	testing.expectf(t, exceeded, "schema text past the depth budget gave %v", terr.kind)

	doc := built(t, text)
	defer tape.destroy_document(&doc)
	c, derr := schema.compile_document(&doc, opts = {budget = {depth = 3}})
	defer schema.error_destroy(&derr)
	if c != nil { schema.destroy(c) }
	_, held_exceeded := derr.tape_err.(tape.Exceeded)
	testing.expectf(t, held_exceeded, "a schema document past the depth budget gave %v", derr.kind)

	nodes := compile_error(text, {budget = {nodes = 4}})
	defer schema.error_destroy(&nodes)
	_, nodes_exceeded := nodes.tape_err.(tape.Exceeded)
	testing.expectf(t, nodes_exceeded, "schema text past the node budget gave %v", nodes.kind)

	// `budget.memory` is enforced on both `compile_document` and `compile_text` with zero leaks.
	big := strings.builder_make(context.temp_allocator)
	strings.write_string(&big, `{"type":"object","properties":{`)
	for i in 0 ..< 128 {
		if i > 0 { strings.write_byte(&big, ',') }
		fmt.sbprintf(&big, `"p%d":{{"type":"string","minLength":1,"maxLength":32}}`, i)
	}
	strings.write_string(&big, `}}`)
	big_text := strings.to_string(big)
	big_doc := built(t, big_text)
	defer tape.destroy_document(&big_doc)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	for limit in ([?]u64{256, 2048}) {
		mc, merr := schema.compile_document(&big_doc, opts = {budget = {memory = limit}}, allocator = a)
		if mc != nil { schema.destroy(mc) }
		ex, is_ex := merr.tape_err.(tape.Exceeded)
		testing.expectf(t, merr.kind == .Parse && is_ex && ex.kind == .Memory, "compile_document memory=%d: got kind=%v tape_err=%v", limit, merr.kind, merr.tape_err)
		schema.error_destroy(&merr)
		testing.expectf(t, len(track.allocation_map) == 0, "compile_document memory=%d leaked %d allocations", limit, len(track.allocation_map))
	}

	{
		mc, merr := schema.compile_text(transmute([]u8)big_text, opts = {reader = reader(), budget = {memory = 2048}}, allocator = a)
		if mc != nil { schema.destroy(mc) }
		ex, is_ex := merr.tape_err.(tape.Exceeded)
		testing.expectf(t, merr.kind == .Parse && is_ex && ex.kind == .Memory, "compile_text memory: got kind=%v tape_err=%v", merr.kind, merr.tape_err)
		schema.error_destroy(&merr)
		testing.expectf(t, len(track.allocation_map) == 0, "compile_text memory leaked %d allocations", len(track.allocation_map))
	}

	{
		ok_c, ok_err := schema.compile_document(&big_doc, opts = {budget = {memory = 512 * 1024}}, allocator = a)
		testing.expectf(t, ok_err.kind == .None, "generous memory budget failed: %v %v", ok_err.kind, ok_err.tape_err)
		schema.error_destroy(&ok_err)
		if ok_c != nil { schema.destroy(ok_c) }
		testing.expectf(t, len(track.allocation_map) == 0, "generous memory budget leaked %d allocations", len(track.allocation_map))
	}
}

// A handle compiled on this frame from a document that the frame built and gave away.
@(private = "file")
compiled_from_this_frame :: proc(t: ^testing.T, text: string) -> ^schema.Compiled {
	doc := built(t, text)
	c, err := schema.compile_owned_document(doc)
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	return c
}

@(test)
compile_owned_document_keeps_the_document_its_values_view :: proc(t: ^testing.T) {
	util.deadline(t)
	c := compiled_from_this_frame(t, `{"properties": {"p": {"enum": ["alpha", "beta"]}}}`)
	if c == nil { return }
	defer schema.destroy(c)
	expect_valid(t, c, `{"p": "beta"}`, true)
	expect_valid(t, c, `{"p": "gamma"}`, false)

	bad, err := schema.compile_owned_document(built(t, `{"type": 1}`))
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.Bad_Schema)
	testing.expect(t, bad == nil, "a schema that fails to read gave a handle")
}

@(test)
draft4_standalone_exclusive_bounds_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	cases := [?]struct { text, want: string }{
		{`{"$schema":"http://json-schema.org/draft-04/schema#","exclusiveMaximum":true}`, "requires maximum in draft 4"},
		{`{"$schema":"http://json-schema.org/draft-04/schema#","exclusiveMaximum":false}`, "requires maximum in draft 4"},
		{`{"$schema":"http://json-schema.org/draft-04/schema#","exclusiveMinimum":true}`, "requires minimum in draft 4"},
		{`{"$schema":"http://json-schema.org/draft-04/schema#","exclusiveMinimum":false}`, "requires minimum in draft 4"},
	}
	for tc in cases {
		err := compile_error(tc.text)
		defer schema.error_destroy(&err)
		testing.expectf(t, err.kind == .Bad_Schema && strings.contains(err.message, tc.want), "%s -> %v %q", tc.text, err.kind, err.message)
	}
	ok_c := compile_or_fail(t, `{"$schema":"http://json-schema.org/draft-04/schema#","minimum":0,"exclusiveMinimum":true,"maximum":10,"exclusiveMaximum":false}`)
	defer schema.destroy(ok_c)
	expect_valid(t, ok_c, `0`, false)
	expect_valid(t, ok_c, `10`, true)
}

@(test)
read_oom_never_misclassified_as_bad_schema :: proc(t: ^testing.T) {
	util.deadline(t)
	src := `{
		"$id": "https://example.com/root.json",
		"$defs": {
			"a b": {"$anchor": "anch", "type": "string", "pattern": "^[a-z]+$"}
		},
		"type": "object",
		"properties": {
			"x": {"$ref": "#/$defs/a%20b"},
			"y": {"$ref": "#anch"},
			"n": {"type": "number", "minimum": 1.5, "multipleOf": 0.5}
		},
		"required": ["x", "y"]
	}`
	doc := built(t, src)
	defer tape.destroy_document(&doc)
	for fail_at in 0 ..< 400 {
		f := util.Failing{backing = context.allocator, fail_at = fail_at}
		c, err := schema.compile_document(&doc, opts = {reader = reader()}, allocator = util.failing_allocator(&f))
		if c != nil { schema.destroy(c) }
		testing.expectf(t, err.kind != .Bad_Schema, "fail_at=%d misclassified OOM as Bad_Schema: %q %q", fail_at, err.keyword, err.message)
		schema.error_destroy(&err)
		if !f.failed { break }
	}
}

@(test)
nil_and_zero_allocators_fail_cleanly_across_api :: proc(t: ^testing.T) {
	util.deadline(t)
	src := `{"$defs":{"s":{"type":"string","format":"email"}},"type":"object","properties":{"a":{"$ref":"#/$defs/s"},"b":{"$ref":"#/$defs/s"}}}`
	doc := built(t, src)
	defer tape.destroy_document(&doc)
	c := compile_or_fail(t, src)
	defer schema.destroy(c)

	// Also prepare an error entry for report/error_message.
	bad := built(t, `{"a": 1}`)
	defer tape.destroy_document(&bad)
	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	res := schema.check_document(c, &bad, &sink)
	defer check.result_destroy(&res)

	for bad_alloc in ([2]runtime.Allocator{mem.nil_allocator(), {}}) {
		// compile_document / compile_text / compile_description
		if cd, err := schema.compile_document(&doc, allocator = bad_alloc); cd != nil || err.kind != .No_Memory {
			if cd != nil { schema.destroy(cd) }
			testing.expectf(t, false, "compile_document should fail with No_Memory, got %v", err.kind)
		} else {
			schema.error_destroy(&err)
		}
		if ct, err := schema.compile_text(transmute([]u8)src, {reader = reader()}, bad_alloc); ct != nil || err.kind != .No_Memory {
			if ct != nil { schema.destroy(ct) }
			testing.expectf(t, false, "compile_text should fail with No_Memory, got %v", err.kind)
		} else {
			schema.error_destroy(&err)
		}
		if cp, err := schema.compile_description(c.description, {format_assert = true}, bad_alloc); cp != nil || err.kind != .No_Memory {
			if cp != nil { schema.destroy(cp) }
			testing.expectf(t, false, "compile_description should fail with No_Memory, got %v", err.kind)
		} else {
			schema.error_destroy(&err)
		}
		// write_schema
		if wd, err := schema.write_schema(c.description, bad_alloc); err.kind != .No_Memory {
			tape.destroy_document(&wd)
			testing.expectf(t, false, "write_schema should fail with No_Memory, got %v", err.kind)
		} else {
			schema.error_destroy(&err)
		}
		// write_basic_report & error_message
		if rd, err := schema.write_basic_report(sink.entries[:], "", c.description.bases[:], {}, bad_alloc); err.kind != .No_Memory {
			tape.destroy_document(&rd)
			testing.expectf(t, false, "write_basic_report should fail with No_Memory, got %v", err.kind)
		} else {
			schema.error_destroy(&err)
		}
		if len(sink.entries) > 0 {
			_, merr := schema.error_message(sink.entries[0], bad_alloc)
			testing.expect_value(t, merr, runtime.Allocator_Error.Out_Of_Memory)
		}
		// value_document
		if vd, vok := schema.value_document(rules.Value("hello"), bad_alloc); vok {
			tape.destroy_document(&vd)
			testing.expect(t, false, "value_document should fail under bad allocator")
		}
		// infer_document / inferred
		inf := schema.Inferred{}
		defer schema.inferred_destroy(&inf)
		testing.expect_value(t, schema.infer_document(&inf, &bad, allocator = bad_alloc), runtime.Allocator_Error.Out_Of_Memory)
		empty_inf := schema.Inferred{}
		defer schema.inferred_destroy(&empty_inf)
		if id, ierr := schema.inferred(&empty_inf, bad_alloc); ierr != .Out_Of_Memory {
			rules.description_destroy(&id)
			testing.expectf(t, false, "inferred should fail with Out_Of_Memory, got %v", ierr)
		}
		// sample_each / sample
		noop_sink :: proc(_: ^tape.Document, _: rawptr) {}
		if serr := schema.sample_each(c.description, {format_assert = true}, noop_sink, nil, bad_alloc); serr.kind == .None {
			testing.expect(t, false, "sample_each should fail under bad allocator")
		} else {
			schema.error_destroy(&serr)
		}
		// compare
		if cmp, cmperr := schema.compare(c.description, c.description, {format_assert = true}, bad_alloc); cmperr != .Out_Of_Memory {
			schema.comparison_destroy(&cmp)
			testing.expectf(t, false, "compare should fail with Out_Of_Memory, got %v", cmperr)
		}
	}

	// NO_NODE bounds guard (including wasm32 `int(NO_NODE) == -1` edge).
	_, nerr := schema.compile_document(&doc, tape.NO_NODE)
	defer schema.error_destroy(&nerr)
	testing.expect_value(t, nerr.kind, schema.Error_Kind.Bad_Option)

	inf_noop: schema.Inferred
	defer schema.inferred_destroy(&inf_noop)
	testing.expect_value(t, schema.infer_document(&inf_noop, &doc, tape.NO_NODE), runtime.Allocator_Error.None)

	_, vok := schema.value_document(rules.Node_Ref{&doc, tape.NO_NODE})
	testing.expect(t, !vok)
}

@(test)
test_2019_09_meta_schema_self_ref_and_draft_tracking :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Compile the vendored Draft 2019-09 meta-schema directly (self-referential `$schema` == `$id`).
	meta_2019 := string(#load("../meta/draft2019-09/schema.json", string))
	c, err := schema.compile_text(transmute([]u8)meta_2019, {reader = reader()})
	testing.expectf(t, err.kind == .None, "compile draft2019-09 meta-schema failed: %v %s: %s", err.kind, err.keyword, err.message)
	defer schema.destroy(c)
	testing.expect_value(t, c.draft, schema.Draft.D2019_09)
	testing.expect_value(t, c.declared_schema, true)

	good_doc := built(t, `{"properties":{"a":{"type":"string"}}}`)
	defer tape.destroy_document(&good_doc)
	good_res := schema.check_document(c, &good_doc)
	defer check.result_destroy(&good_res)
	testing.expect(t, good_res.valid)

	bad_doc := built(t, `{"properties":{"a":{"type":123}}}`)
	defer tape.destroy_document(&bad_doc)
	bad_res := schema.check_document(c, &bad_doc)
	defer check.result_destroy(&bad_res)
	testing.expect(t, !bad_res.valid)

	// 2. Custom self-referential 2019-09 meta-schema infers `.D2019_09` from `$vocabulary` URIs.
	custom_2019 := string(`{
		"$schema": "https://example.com/custom-2019-meta",
		"$id": "https://example.com/custom-2019-meta",
		"$vocabulary": {
			"https://json-schema.org/draft/2019-09/vocab/core": true,
			"https://json-schema.org/draft/2019-09/vocab/applicator": true,
			"https://json-schema.org/draft/2019-09/vocab/validation": true
		},
		"$recursiveAnchor": true,
		"type": "object",
		"properties": {
			"nested": { "$recursiveRef": "#" },
			"count": { "type": "integer" }
		}
	}`)
	cc, cerr := schema.compile_text(transmute([]u8)custom_2019, {reader = reader()})
	testing.expectf(t, cerr.kind == .None, "compile custom 2019-09 meta failed: %v %s: %s", cerr.kind, cerr.keyword, cerr.message)
	defer schema.destroy(cc)
	testing.expect_value(t, cc.draft, schema.Draft.D2019_09)
	testing.expect_value(t, cc.declared_schema, true)

	ok_inst := built(t, `{"nested":{"count":5}}`)
	defer tape.destroy_document(&ok_inst)
	ok_res := schema.check_document(cc, &ok_inst)
	defer check.result_destroy(&ok_res)
	testing.expect(t, ok_res.valid)

	bad_inst := built(t, `{"nested":{"count":"nope"}}`)
	defer tape.destroy_document(&bad_inst)
	bad_inst_res := schema.check_document(cc, &bad_inst)
	defer check.result_destroy(&bad_inst_res)
	testing.expect(t, !bad_inst_res.valid)

	// 3. Schema without `$schema` leaves `declared_schema == false` and tracks fallback draft.
	plain_doc := built(t, `{"type":"integer"}`)
	defer tape.destroy_document(&plain_doc)
	cp, perr := schema.compile_document(&plain_doc, opts = {draft = .D07})
	testing.expect_value(t, perr.kind, schema.Error_Kind.None)
	defer schema.destroy(cp)
	testing.expect_value(t, cp.draft, schema.Draft.D07)
	testing.expect_value(t, cp.declared_schema, false)
}
