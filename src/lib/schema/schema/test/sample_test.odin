// Seeded deterministic sample generation (`sample`, `sample_each`) checked against its schema, including complex schemas,
// formats, patterns, bounded integers, invalid single-rule samples, and `.No_Sample`.
package schema_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
samples_destroy :: proc(docs: []tape.Document) {
	for &d in docs { tape.destroy_document(&d) }
	delete(docs)
}

// Expects every sample of `c`'s schema to be valid, as text and as the document drawn.
@(private = "file")
expect_samples_valid :: proc(t: ^testing.T, c: ^schema.Compiled, docs: []tape.Document, loc := #caller_location) {
	for &d in docs {
		expect_valid(t, c, written(t, &d, loc), true, loc)
		testing.expect(t, valid_document(c, &d), loc = loc)
	}
}

@(test)
sample_deterministic_and_complex_roundtrip :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	s := `{
		"$schema": "https://json-schema.org/draft/2020-12/schema",
		"$defs": {
			"tag": {"type": "string", "pattern": "^[a-z]{2,5}-[0-9]{2}$"}
		},
		"type": "object",
		"properties": {
			"id": {"type": "string", "format": "uuid"},
			"email": {"type": "string", "format": "email"},
			"created": {"type": "string", "format": "date-time"},
			"count": {"type": "integer", "minimum": 10, "maximum": 50, "multipleOf": 5},
			"ratio": {"type": "number", "exclusiveMinimum": 0, "maximum": 1, "multipleOf": 0.25},
			"tuple": {
				"type": "array",
				"prefixItems": [{"type": "string", "minLength": 2, "maxLength": 4}, {"type": "boolean"}],
				"items": {"type": "integer", "minimum": 0, "maximum": 10},
				"minItems": 2,
				"maxItems": 4
			},
			"tags": {
				"type": "array",
				"items": {"$ref": "#/$defs/tag"},
				"minItems": 1,
				"maxItems": 3,
				"uniqueItems": true
			},
			"choice": {
				"oneOf": [
					{"type": "object", "properties": {"kind": {"const": "a"}, "val": {"type": "integer"}}, "required": ["kind", "val"], "additionalProperties": false},
					{"type": "object", "properties": {"kind": {"const": "b"}, "msg": {"type": "string", "minLength": 1}}, "required": ["kind", "msg"], "additionalProperties": false}
				]
			}
		},
		"required": ["id", "email", "created", "count", "ratio", "tuple", "tags", "choice"],
		"additionalProperties": false
	}`
	c := compile_or_fail(t, s, {format_assert = true})
	defer schema.destroy(c)

	// Deterministic seeded output: two calls with the same seed produce identical text.
	out1, err1 := schema.sample(c.description, {seed = 42, count = 4, format_assert = true})
	defer schema.error_destroy(&err1)
	testing.expect_value(t, err1.kind, schema.Error_Kind.None)
	defer samples_destroy(out1)

	out2, err2 := schema.sample(c.description, {seed = 42, count = 4, format_assert = true})
	defer schema.error_destroy(&err2)
	testing.expect_value(t, err2.kind, schema.Error_Kind.None)
	defer samples_destroy(out2)

	testing.expect_value(t, len(out1), 4)
	testing.expect_value(t, len(out2), 4)
	for i in 0 ..< min(len(out1), len(out2)) {
		testing.expect_value(t, written(t, &out1[i]), written(t, &out2[i]))
	}
	expect_samples_valid(t, c, out1)

	// `sample_each`: nil sink refused (C9), early stop on `false` (A3), borrowing works.
	nil_err := schema.sample_each(c.description, {}, nil, nil)
	testing.expect_value(t, nil_err.kind, schema.Error_Kind.Bad_Option)
	schema.error_destroy(&nil_err)
	seen_n := 0
	serr := schema.sample_each(c.description, {seed = 5, count = 4}, proc(doc: ^tape.Document, user: rawptr) -> bool {
		(^int)(user)^ += 1
		return (^int)(user)^ < 2
	}, &seen_n)
	defer schema.error_destroy(&serr)
	testing.expect(t, serr.kind == .None && seen_n == 2)
}

@(test)
sample_allof_anyof_contains_and_invalid :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	s := `{
		"allOf": [
			{"type": "object", "properties": {"a": {"type": "integer", "minimum": 5}}, "required": ["a"]},
			{"properties": {"a": {"maximum": 10}, "b": {"anyOf": [{"type": "string", "minLength": 2}, {"type": "boolean"}]}}}
		]
	}`
	c := compile_or_fail(t, s)
	defer schema.destroy(c)

	valid_samples, err := schema.sample(c.description, {seed = 7, count = 5})
	defer schema.error_destroy(&err)
	testing.expect_value(t, err.kind, schema.Error_Kind.None)
	defer samples_destroy(valid_samples)
	expect_samples_valid(t, c, valid_samples)

	// Invalid sample generation: every drawn sample fails with exactly 1 error
	c_obj := compile_or_fail(t, `{"type": "object", "properties": {"x": {"type": "integer", "minimum": 1, "maximum": 10}}, "required": ["x"], "additionalProperties": false}`)
	defer schema.destroy(c_obj)
	bad_samples, berr := schema.sample(c_obj.description, {seed = 11, count = 3, invalid = true})
	defer schema.error_destroy(&berr)
	testing.expect_value(t, berr.kind, schema.Error_Kind.None)
	defer samples_destroy(bad_samples)
	for &b in bad_samples {
		text := written(t, &b)
		sink: check.Sink
		check.sink_init(&sink)
		res := mock.check_text(text, &c_obj.plan, nil, {}, &sink)
		testing.expectf(t, !res.valid && len(sink.entries) == 1, "expected 1 error on invalid sample %q, got valid=%v count=%d", text, res.valid, len(sink.entries))
		check.result_destroy(&res)
		check.sink_destroy(&sink)
	}

	// Rows schema invalid samples preserve array-of-objects shape instead of falling back to `[null]` / `null`.
	c_rows := compile_or_fail(t, `{"type":"array","items":{"type":"object","properties":{"id":{"type":"integer","minimum":1},"name":{"type":"string","minLength":1}},"required":["id","name"],"additionalProperties":false}}`)
	defer schema.destroy(c_rows)
	row_bad, rberr := schema.sample(c_rows.description, {seed = 3, count = 6, invalid = true})
	defer schema.error_destroy(&rberr)
	testing.expect_value(t, rberr.kind, schema.Error_Kind.None)
	defer samples_destroy(row_bad)
	for &b in row_bad {
		text := written(t, &b)
		res := mock.check_text(text, &c_rows.plan)
		testing.expectf(t, !res.valid && text != "[null]" && text != "null" && text[0] == '[', "expected near-miss invalid rows sample, got valid=%v text=%q", res.valid, text)
		check.result_destroy(&res)
	}

	// Unsatisfiable schema returns `.No_Sample`
	c_bad := compile_or_fail(t, `{"type": "integer", "minimum": 10, "maximum": 5}`)
	defer schema.destroy(c_bad)
	none, nerr := schema.sample(c_bad.description, {seed = 0, tries = 8})
	testing.expect(t, none == nil)
	testing.expect_value(t, nerr.kind, schema.Error_Kind.No_Sample)
	schema.error_destroy(&nerr)
}

@(test)
sample_uri_template_prefix_contains_multipleof_minprops :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// 1. `uri-template` format with format assertion enabled (single braces `{var}`)
	{
		c := compile_or_fail(t, `{"type": "string", "format": "uri-template"}`, {format_assert = true})
		defer schema.destroy(c)
		out, err := schema.sample(c.description, {seed = 1, count = 3, format_assert = true})
		defer schema.error_destroy(&err)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		defer samples_destroy(out)
		expect_samples_valid(t, c, out)
	}

	// 2. Incompatible `prefixItems` + `contains` schedules `contains` after prefix
	{
		c := compile_or_fail(t, `{"type": "array", "prefixItems": [{"type": "string"}], "contains": {"type": "integer"}}`)
		defer schema.destroy(c)
		out, err := schema.sample(c.description, {seed = 2, count = 4})
		defer schema.error_destroy(&err)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		defer samples_destroy(out)
		expect_samples_valid(t, c, out)
	}

	// 3. Multiple `multipleOf` divisors combined via exact LCM (2 and 3 -> 6) with exclusive bounds
	{
		c := compile_or_fail(t, `{"allOf": [{"type": "integer", "multipleOf": 2, "exclusiveMinimum": 0}, {"multipleOf": 3, "exclusiveMaximum": 30}]}`)
		defer schema.destroy(c)
		out, err := schema.sample(c.description, {seed = 3, count = 5})
		defer schema.error_destroy(&err)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		defer samples_destroy(out)
		expect_samples_valid(t, c, out)
	}

	// 4. `minProperties` + `additionalProperties: false` includes listed properties instead of inventing disallowed ones
	{
		c := compile_or_fail(t, `{
			"type": "object",
			"properties": {"a": {"type": "integer"}, "b": {"type": "integer"}, "c": {"type": "integer"}},
			"minProperties": 3,
			"additionalProperties": false
		}`)
		defer schema.destroy(c)
		out, err := schema.sample(c.description, {seed = 99, count = 5})
		defer schema.error_destroy(&err)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		defer samples_destroy(out)
		expect_samples_valid(t, c, out)
	}

	// 6. Inline bug regressions: C2, C7/G160-F03..F05, G160-F02, G309-F02, G309-F03, C11.
	cases := [?]string{
		`{"type":"object","minProperties":0,"maxProperties":4294967296}`,
		`{"type":"number","minimum":-1e308,"maximum":1e308}`,
		`{"type":"number","minimum":1e308,"maximum":1.1e308}`,
		`{"type":"number","exclusiveMinimum":1e308}`,
		`{"type":"integer","minimum":2000000000000000000,"maximum":2000000000000000000}`,
		`{"type":"integer","minimum":1e20,"maximum":1e21}`,
		`{"type":"number","multipleOf":1e-320}`,
		`{"type":"string","format":"email","maxLength":3}`,
		`{"type":"object","propertyNames":{"pattern":"^a"},"additionalProperties":true,"minProperties":1}`,
		`{"type":"object","propertyNames":{"enum":["aa","bb","cc"]},"additionalProperties":true,"minProperties":2}`,
		`{"type":"object","patternProperties":{"^a":{"type":"integer"}},"additionalProperties":false,"minProperties":2}`,
		`{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"],"dependentSchemas":{"a":{"properties":{"a":{},"b":{"type":"integer"}},"required":["b"],"additionalProperties":false}}}`,
	}
	for s in cases {
		c := compile_or_fail(t, s)
		defer schema.destroy(c)
		out, err := schema.sample(c.description, {seed = 7, count = 2})
		defer schema.error_destroy(&err)
		testing.expectf(t, err.kind == .None, "sample failed for %s: %v (%s)", s, err.kind, err.message)
		defer samples_destroy(out)
		expect_samples_valid(t, c, out)
	}
	c_huge := compile_or_fail(t, `{"type":"object","minProperties":9223372036854775808}`)
	defer schema.destroy(c_huge)
	_, herr := schema.sample(c_huge.description, {seed = 1, tries = 2})
	defer schema.error_destroy(&herr)
	testing.expect_value(t, herr.kind, schema.Error_Kind.No_Sample)
}

@(test)
sample_allof_ref_diamond_dag_runs_in_linear_time :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// 32-level allOf/$ref diamond DAG has 2^32 paths without visited-node memoization.
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"$schema":"https://json-schema.org/draft/2020-12/schema","$defs":{`)
	for i in 0 ..< 32 {
		fmt.sbprintf(&b, `"d%d":{{"allOf":[{{"$ref":"#/$defs/d%d"}},{{"$ref":"#/$defs/d%d"}}]}},`, i, i + 1, i + 1)
	}
	strings.write_string(&b, `"d32":{"type":"integer","minimum":7,"maximum":7,"description":"seven"}},"$ref":"#/$defs/d0"}`)

	c := compile_or_fail(t, strings.to_string(b))
	defer schema.destroy(c)

	out, err := schema.sample(c.description, {seed = 1, count = 3, comments = true})
	defer schema.error_destroy(&err)
	testing.expectf(t, err.kind == .None, "diamond sample failed: %v (%s)", err.kind, err.message)
	defer samples_destroy(out)
	testing.expect_value(t, len(out), 3)
	for &d in out {
		testing.expect_value(t, written(t, &d), "7")
	}
	expect_samples_valid(t, c, out)

	// C6: non-canonical Number_Text in XML `const` is canonicalized without failing xml.write.
	d_xml := rules.Description{allocator = context.allocator, ext = rules.Xml_Schema_Ext{target_namespace = "urn:t"}}
	defer rules.description_destroy(&d_xml)
	append(&d_xml.nodes, rules.Node{kinds = {.Number}, array = -1, object = -1, const_of = rules.Number_Text{text = ".5"}})
	xout, xerr := schema.sample(&d_xml, {seed = 1, count = 1})
	defer schema.error_destroy(&xerr)
	testing.expect_value(t, xerr.kind, schema.Error_Kind.None)
	defer samples_destroy(xout)
	testing.expect_value(t, written(t, &xout[0]), "0.5")
}

@(test)
sample_and_report_sql_cross_column_checks :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `schema.error_message` names the violated CHECK constraint instead of generic "value is not allowed".
	{
		msg, err := schema.error_message({kind = .Not_Allowed, keyword = "check", expected = "a < b"})
		testing.expect(t, err == nil)
		defer delete(msg)
		testing.expect_value(t, msg, "check constraint failed: a < b")
	}

	// 2. Constructive repair lets `schema.sample` satisfy equality (`a = b`) and chained inequalities (`a < b < c < d < e < f`).
	{
		desc := rules.Description{allocator = context.allocator}
		defer rules.description_destroy(&desc)

		col_names := [?]string{"a", "b", "c", "d", "e", "f"}
		members := make([]rules.Member, len(col_names))
		for name, i in col_names {
			nid := rules.Node_Index(len(desc.nodes))
			append(&desc.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1})
			members[i] = {name = name, node = nid, required = true}
		}
		obj_idx := i32(len(desc.objects))
		append(&desc.objects, rules.Object{members = members, additional = rules.NONE, keys = rules.NONE})
		desc.root = rules.Node_Index(len(desc.nodes))
		append(&desc.nodes, rules.Node{kinds = {.Object}, array = -1, object = obj_idx})

		checks := make([]rules.Sql_Check, 5)
		checks[0] = {lhs = "a", rhs = "b", op = .Lt}
		checks[1] = {lhs = "b", rhs = "c", op = .Lt}
		checks[2] = {lhs = "c", rhs = "d", op = .Lt}
		checks[3] = {lhs = "d", rhs = "e", op = .Lt}
		checks[4] = {lhs = "e", rhs = "f", op = .Eq}
		desc.ext = rules.Sql_Table_Ext{table_name = "chain", checks = checks}

		c, cerr := schema.compile_description(&desc)
		defer schema.error_destroy(&cerr)
		testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
		defer schema.destroy(c)

		out, serr := schema.sample(&desc, {seed = 1, count = 5})
		defer schema.error_destroy(&serr)
		testing.expectf(t, serr.kind == .None, "sql check sample failed: %v (%s)", serr.kind, serr.message)
		defer samples_destroy(out)
		testing.expect_value(t, len(out), 5)
		expect_samples_valid(t, c, out)
	}
}

@(test)
sample_default_depth_8_and_explicit_depth :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	s := `{"type":"object","required":["a"],"properties":{"a":{"type":"object","required":["b"],"properties":{"b":{"type":"object","required":["c"],"properties":{"c":{"type":"object","required":["d"],"properties":{"d":{"type":"object","required":["e"],"properties":{"e":{"type":"object","required":["f"],"properties":{"f":{"type":"integer","const":7}}}}}}}}}}}}}`
	c := compile_or_fail(t, s)
	defer schema.destroy(c)

	out, serr := schema.sample(c.description, {seed = 1, count = 1})
	defer schema.error_destroy(&serr)
	testing.expectf(t, serr.kind == .None, "default depth 8 failed: %v (%s)", serr.kind, serr.message)
	defer samples_destroy(out)
	testing.expect_value(t, len(out), 1)
	expect_samples_valid(t, c, out)

	out_hi, serr_hi := schema.sample(c.description, {seed = 1, count = 1, depth = 16})
	defer schema.error_destroy(&serr_hi)
	testing.expectf(t, serr_hi.kind == .None, "depth 16 failed: %v (%s)", serr_hi.kind, serr_hi.message)
	defer samples_destroy(out_hi)
	expect_samples_valid(t, c, out_hi)
}

@(test)
sample_invalid_tiers_and_optional_only_object :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// Tier 1: numeric/string constraint violations prefer same-type values instead of null or wrong-type.
	{
		c := compile_or_fail(t, `{"type":"object","properties":{"age":{"type":"integer","minimum":18,"maximum":120},"name":{"type":"string","minLength":3}},"required":["age","name"],"additionalProperties":false}`)
		defer schema.destroy(c)
		bad, err := schema.sample(c.description, {seed = 5, count = 8, invalid = true})
		defer schema.error_destroy(&err)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		defer samples_destroy(bad)
		for &doc in bad {
			txt := written(t, &doc)
			testing.expectf(t, !strings.contains(txt, "null"), "unexpected null in invalid sample: %s", txt)
			res := mock.check_text(txt, &c.plan)
			testing.expect(t, !res.valid)
			check.result_destroy(&res)
		}
	}

	// Empty optional-only object synthesizes a populated object and mutates a property (no null / bare {}).
	{
		c := compile_or_fail(t, `{"type":"object","properties":{"a":{"type":"string"},"b":{"type":"integer","minimum":10}},"additionalProperties":false}`)
		defer schema.destroy(c)
		bad, err := schema.sample(c.description, {seed = 9, count = 6, invalid = true})
		defer schema.error_destroy(&err)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		defer samples_destroy(bad)
		for &doc in bad {
			txt := written(t, &doc)
			testing.expectf(t, !strings.contains(txt, "null") && txt != "{}", "expected populated non-null invalid sample, got %s", txt)
			res := mock.check_text(txt, &c.plan)
			testing.expect(t, !res.valid)
			check.result_destroy(&res)
		}
	}

	// Tier 3: `null` is still used when it is the only failing value (`{"not":{"type":"null"}}`).
	{
		c := compile_or_fail(t, `{"not":{"type":"null"}}`)
		defer schema.destroy(c)
		bad, err := schema.sample(c.description, {seed = 1, count = 1, invalid = true})
		defer schema.error_destroy(&err)
		testing.expect_value(t, err.kind, schema.Error_Kind.None)
		defer samples_destroy(bad)
		testing.expect_value(t, written(t, &bad[0]), "null")
	}
}
