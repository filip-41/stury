// Tests for schema comparison, breaking-change analysis, subset/equivalence proving,
// and counterexample witness verification against `check`.
package schema_test

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"
import "stury:testkit/mock"
import "stury:testkit/util"

// The text of a witness, which must hold a value.
@(private = "file")
witness_text :: proc(t: ^testing.T, w: ^tape.Document, loc: runtime.Source_Code_Location) -> string {
	testing.expect(t, len(w.nodes) > 0, "an inclusion refused with no witness", loc = loc)
	return mock.text_of(w, context.temp_allocator)
}

@(private = "file")
verify_compare :: proc(
	t: ^testing.T,
	old_s, new_s: string,
	want_old_in_new, want_new_in_old: schema.Verdict,
	opts := schema.Compare_Options{},
	loc := #caller_location,
) -> (c_old, c_new: ^schema.Compiled, cmp: schema.Comparison) {
	c_old = compile_or_fail(t, old_s, {format_assert = opts.format_assert}, loc)
	c_new = compile_or_fail(t, new_s, {format_assert = opts.format_assert}, loc)
	cmp, _ = schema.compare(c_old.description, c_new.description, opts)
	testing.expectf(t, cmp.old_in_new.verdict == want_old_in_new, "old_in_new: got %v (reason=%q), want %v", cmp.old_in_new.verdict, cmp.old_in_new.reason, want_old_in_new, loc = loc)
	testing.expectf(t, cmp.new_in_old.verdict == want_new_in_old, "new_in_old: got %v (reason=%q), want %v", cmp.new_in_old.verdict, cmp.new_in_old.reason, want_new_in_old, loc = loc)
	if cmp.old_in_new.verdict == .No {
		// The witness passes `old` and fails `new`.
		w := witness_text(t, &cmp.old_in_new.witness, loc)
		expect_valid(t, c_old, w, true, loc)
		expect_valid(t, c_new, w, false, loc)
	}
	if cmp.new_in_old.verdict == .No {
		// The witness passes `new` and fails `old`.
		w := witness_text(t, &cmp.new_in_old.witness, loc)
		expect_valid(t, c_new, w, true, loc)
		expect_valid(t, c_old, w, false, loc)
	}
	return
}

@(test)
compare_equivalent_narrowing_widening_and_both :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// 1. Equivalent schemas
	{
		c1, c2, cmp := verify_compare(t,
			`{"type": "object", "properties": {"a": {"type": "integer", "minimum": 0}}, "required": ["a"]}`,
			`{"type": "object", "properties": {"a": {"type": "integer", "minimum": 0}}, "required": ["a"]}`,
			.Yes, .Yes,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 0)
	}

	// 2. Narrowing (breaking change: adding required field / raising minimum)
	{
		c1, c2, cmp := verify_compare(t,
			`{"type": "object", "properties": {"age": {"type": "integer", "minimum": 0}}}`,
			`{"type": "object", "properties": {"age": {"type": "integer", "minimum": 18}}, "required": ["age"]}`,
			.No, .Yes,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect(t, len(cmp.changes) >= 2)
		saw_narrow := false
		for ch in cmp.changes {
			if ch.effect == .Narrows {
				saw_narrow = true
			}
		}
		testing.expect(t, saw_narrow)
	}

	// 3. Widening (non-breaking: integer -> number, relaxing maxLength)
	{
		c1, c2, cmp := verify_compare(t,
			`{"type": "object", "properties": {"x": {"type": "integer"}, "s": {"type": "string", "maxLength": 5}}, "required": ["x"]}`,
			`{"type": "object", "properties": {"x": {"type": "number"}, "s": {"type": "string", "maxLength": 10}}}`,
			.Yes, .No,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		saw_widen := false
		for ch in cmp.changes {
			if ch.effect == .Widens {
				saw_widen = true
			}
		}
		testing.expect(t, saw_widen)
	}

	// 4. Incompatible (Both directions No, both witnesses verified!)
	{
		c1, c2, cmp := verify_compare(t,
			`{"type": "integer", "minimum": 0, "maximum": 10}`,
			`{"type": "integer", "minimum": 5, "maximum": 20}`,
			.No, .No,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
	}
}

@(test)
compare_multipleof_enum_oneof_recursive_and_format :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// multipleOf divisibility: multipleOf 6 implies multipleOf 3
	{
		c1, c2, cmp := verify_compare(t,
			`{"type": "integer", "multipleOf": 6}`,
			`{"type": "integer", "multipleOf": 3}`,
			.Yes, .No,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
	}

	// enum subset
	{
		c1, c2, cmp := verify_compare(t,
			`{"enum": ["a", "b"]}`,
			`{"enum": ["a", "b", "c"]}`,
			.Yes, .No,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
	}

	// oneOf disjoint arms: `{"const": "a"}` <= `oneOf [{"const":"a"},{"const":"b"}]`
	{
		c1, c2, cmp := verify_compare(t,
			`{"type": "object", "properties": {"t": {"const": "a"}}, "required": ["t"]}`,
			`{"oneOf": [
				{"type": "object", "properties": {"t": {"const": "a"}}, "required": ["t"]},
				{"type": "object", "properties": {"t": {"const": "b"}}, "required": ["t"]}
			]}`,
			.Yes, .No,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
	}

	// Recursive schemas: stricter leaf implies looser leaf
	{
		c1, c2, cmp := verify_compare(t,
			`{"$defs":{"n":{"type":"object","properties":{"v":{"type":"integer","minimum":1},"next":{"$ref":"#/$defs/n"}},"required":["v"]}},"$ref":"#/$defs/n"}`,
			`{"$defs":{"n":{"type":"object","properties":{"v":{"type":"integer","minimum":0},"next":{"$ref":"#/$defs/n"}},"required":["v"]}},"$ref":"#/$defs/n"}`,
			.Yes, .No,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
	}

	// format assertion comparison
	{
		c1, c2, cmp := verify_compare(t,
			`{"type": "string", "format": "email"}`,
			`{"type": "string", "format": "uuid"}`,
			.No, .No,
			{format_assert = true},
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
	}
}

@(test)
compare_evaluates_contains_and_numeric_equality :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// 1. Draft 2020-12 vs Draft 2019-09 `contains` + `unevaluatedItems: false`:
	//    2020-12 accepts `[1]` (contains evaluates it); 2019-09 rejects `[1]` (contains does not).
	//    Prover MUST NOT falsely conclude `Verdict.Yes` via `same_array`!
	{
		c20, c19, cmp := verify_compare(t,
			`{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"array","contains":{"type":"integer"},"unevaluatedItems":false}`,
			`{"$schema":"https://json-schema.org/draft/2019-09/schema","type":"array","contains":{"type":"integer"},"unevaluatedItems":false}`,
			.No, .Unknown,
		)
		defer schema.destroy(c20)
		defer schema.destroy(c19)
		defer schema.comparison_destroy(&cmp)
	}

	// 2. Numerically equal bounds (`0` vs `0.0`, `multipleOf: 2` vs `2.0`) produce zero changes
	{
		c1, c2, cmp := verify_compare(t,
			`{"type": "number", "minimum": 0, "maximum": 10, "multipleOf": 2}`,
			`{"type": "number", "minimum": 0.0, "maximum": 10.0, "multipleOf": 2.0}`,
			.Yes, .Yes,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 0)
	}

	// 3. `dependentSchemas` change is reported under `"dependentSchemas"` (not `"dependentRequired"`)
	{
		c1, c2, cmp := verify_compare(t,
			`{"type": "object", "properties": {"a": {"type": "integer"}}}`,
			`{"type": "object", "properties": {"a": {"type": "integer"}}, "dependentSchemas": {"a": {"required": ["b"]}}}`,
			.No, .Yes,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		saw_dep_schema := false
		for ch in cmp.changes {
			if ch.keyword == "dependentSchemas" {
				saw_dep_schema = true
			}
		}
		testing.expect(t, saw_dep_schema)
	}
}

@(test)
compare_finds_witnesses_of_enums_and_pattern_properties :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	cases := [?]struct { old, new: string, old_in_new, new_in_old: schema.Verdict }{
		{`{"enum": [2, 1, 3]}`, `{"enum": [1, 2]}`, .No, .Yes},
		{`{"enum": [1, 2]}`, `{"enum": [2, 1, 3]}`, .Yes, .No},
		{`{"properties": {"ab": {"type": "integer"}}, "additionalProperties": {"type": "string"}}`, `{"patternProperties": {"^a": {"type": "integer"}}}`, .No, .No},
	}
	for c in cases {
		c1, c2, cmp := verify_compare(t, c.old, c.new, c.old_in_new, c.new_in_old)
		schema.destroy(c1)
		schema.destroy(c2)
		schema.comparison_destroy(&cmp)
	}
}

@(private = "file")
enum_text :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"enum": [`)
	for i in 0 ..< n {
		if i > 0 { strings.write_string(&b, ", ") }
		strings.write_int(&b, i)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(test)
compare_proves_unreachable_items_and_finds_late_enum_values :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	cases := [?]struct { old, new: string, old_in_new, new_in_old: schema.Verdict }{
		{`{"type": "array", "maxItems": 0}`, `{"prefixItems": [{"type": "string"}]}`, .Yes, .No},
		{enum_text(300), enum_text(299), .No, .Yes},
	}
	for c in cases {
		c1, c2, cmp := verify_compare(t, c.old, c.new, c.old_in_new, c.new_in_old)
		schema.destroy(c1)
		schema.destroy(c2)
		schema.comparison_destroy(&cmp)
	}
}

@(test)
compare_without_a_description_and_a_moved_witness :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	c := compile_or_fail(t, `{"type": "integer", "maximum": 10}`)
	defer schema.destroy(c)
	none, err := schema.compare(nil, c.description)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, none.old_in_new.verdict, schema.Verdict.Unknown)
	testing.expect_value(t, none.new_in_old.verdict, schema.Verdict.Unknown)

	wide := compile_or_fail(t, `{"type": "integer"}`)
	defer schema.destroy(wide)
	moved: schema.Comparison
	{
		cmp, cerr := schema.compare(wide.description, c.description)
		testing.expect_value(t, cerr, nil)
		moved = cmp
	}
	defer schema.comparison_destroy(&moved)
	w := &moved.old_in_new.witness
	testing.expect_value(t, moved.old_in_new.verdict, schema.Verdict.No)
	again, aerr := tape.clone_document(w, w.allocator)
	testing.expect_value(t, aerr, nil)
	testing.expect_value(t, mock.text_of(&again, context.temp_allocator), mock.text_of(w, context.temp_allocator))
}

@(test)
compare_never_proves_inclusion_under_a_failed_allocation :: proc(t: ^testing.T) {
	util.deadline(t)
	wide := compile_or_fail(t, `{"type": "object", "properties": {"a": {"type": "integer"}, "b": {"type": "string"}}, "anyOf": [{"required": ["a"]}, {"required": ["b"]}]}`)
	defer schema.destroy(wide)
	narrow := compile_or_fail(t, `{"type": "object", "properties": {"a": {"type": "integer", "minimum": 5}, "b": {"type": "string"}}, "anyOf": [{"required": ["a"]}, {"required": ["b"]}]}`)
	defer schema.destroy(narrow)
	runs := 0
	for n in 0 ..< 20_000 {
		f := util.Failing{backing = context.allocator, fail_at = n, sticky = true}
		cmp, err := schema.compare(wide.description, narrow.description, allocator = util.failing_allocator(&f))
		if err == nil {
			testing.expectf(t, cmp.old_in_new.verdict != .Yes, "inclusion proved with allocation %d refused", n)
			testing.expectf(t, cmp.new_in_old.verdict != .No, "a narrower schema refuted with allocation %d refused", n)
			schema.comparison_destroy(&cmp)
		}
		runs += 1
		if !f.failed { break }
	}
	testing.expectf(t, runs > 20, "the sweep refused only %d allocations", runs)
}

@(private = "file")
changes_between :: proc(t: ^testing.T, old_s, new_s: string, loc := #caller_location) -> (c_old, c_new: ^schema.Compiled, cmp: schema.Comparison) {
	c_old = compile_or_fail(t, old_s, loc = loc)
	c_new = compile_or_fail(t, new_s, loc = loc)
	cmp, _ = schema.compare(c_old.description, c_new.description)
	return
}

@(private = "file")
nested_text :: proc(depth: int, minimum: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< depth { strings.write_string(&b, `{"properties": {"a": `) }
	strings.write_string(&b, `{"minimum": `)
	strings.write_string(&b, minimum)
	strings.write_string(&b, "}")
	for _ in 0 ..< depth { strings.write_string(&b, "}}") }
	return strings.to_string(b)
}

@(test)
compare_changes_in_arms_deep_members_contains_and_enums :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	{ // A change below the walk's depth is not silently left out.
		c1, c2, cmp := changes_between(t, nested_text(30, "0"), nested_text(30, "5"))
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect(t, cmp.truncated || len(cmp.changes) > 0, "a deep change was dropped without truncation")
	}
	{ // `-3` passed only the second arm before and passes both after, so the change does not widen.
		c1, c2, cmp := changes_between(t, `{"oneOf": [{"minimum": 0}, {"maximum": 10}]}`, `{"oneOf": [{"minimum": -5}, {"maximum": 10}]}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect(t, len(cmp.changes) > 0)
		for ch in cmp.changes {
			testing.expectf(t, ch.effect == .Unknown, "%s in a oneOf arm: %v", ch.keyword, ch.effect)
		}
	}
	{ // An arm's change is told apart from its parent's.
		c1, c2, cmp := changes_between(t, `{"minimum": 1, "anyOf": [{"minimum": 0}, {"maximum": 10}]}`, `{"minimum": 2, "anyOf": [{"minimum": -5}, {"maximum": 10}]}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 2)
		if len(cmp.changes) == 2 {
			testing.expect(t, cmp.changes[0].keyword != cmp.changes[1].keyword, "parent and arm changes read the same")
		}
	}
	{ // `minContains` absent is 1.
		c1, c2, cmp := changes_between(t, `{"contains": {"type": "string"}}`, `{"contains": {"type": "string"}, "minContains": 1}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 0)
	}
	{
		c1, c2, cmp := changes_between(t, `{"contains": {"type": "string"}, "minContains": 1}`, `{"contains": {"type": "string"}, "minContains": 3}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 1)
		if len(cmp.changes) == 1 { testing.expect_value(t, cmp.changes[0].effect, schema.Effect.Narrows) }
	}
	{ // A value listed twice is one change.
		c1, c2, cmp := changes_between(t, `{"enum": [1, 2, 2]}`, `{"enum": [1]}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 1)
	}
	{ // Object member changes emit in depth-first order: member `id`'s `required` and `minimum` before added `tel`.
		c1, c2, cmp := verify_compare(t,
			`{"type":"object","properties":{"id":{"type":"integer","minimum":0}},"required":["id"]}`,
			`{"type":"object","properties":{"id":{"type":"integer","minimum":1},"tel":{"type":"string"}}}`,
			.No, .No,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 3)
		if len(cmp.changes) == 3 {
			testing.expect_value(t, cmp.changes[0].keyword, "required")
			testing.expect_value(t, cmp.changes[0].effect, schema.Effect.Widens)
			testing.expect_value(t, cmp.changes[1].keyword, "minimum")
			testing.expect_value(t, cmp.changes[1].effect, schema.Effect.Narrows)
			testing.expect_value(t, cmp.changes[2].keyword, "properties")
			testing.expect_value(t, cmp.changes[2].effect, schema.Effect.Narrows)
		}
	}
}

@(test)
compare_labels_dependent_required_contains_and_exclusive_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// Adding `dependentRequired` to an unshaped object reports `dependentRequired`, not `properties: none -> "shaped"`.
	{
		c1, c2, cmp := changes_between(t, `{"type": "object"}`, `{"type": "object", "dependentRequired": {"a": ["b"]}}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 1)
		if len(cmp.changes) == 1 {
			testing.expect_value(t, cmp.changes[0].keyword, "dependentRequired")
			testing.expect_value(t, cmp.changes[0].effect, schema.Effect.Narrows)
		}
	}

	// Adding `contains` to an unshaped array reports `contains`, not `items: none -> "shaped"`.
	{
		c1, c2, cmp := changes_between(t, `{"type": "array"}`, `{"type": "array", "contains": {"type": "integer"}}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 1)
		if len(cmp.changes) == 1 {
			testing.expect_value(t, cmp.changes[0].keyword, "contains")
			testing.expect_value(t, cmp.changes[0].effect, schema.Effect.Narrows)
		}
	}

	// Switching `minimum: 1` to `exclusiveMinimum: 0` labels each bound with its actual keyword.
	{
		c1, c2, cmp := changes_between(t, `{"type": "integer", "minimum": 1}`, `{"type": "integer", "exclusiveMinimum": 0}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 2)
		if len(cmp.changes) == 2 {
			testing.expect_value(t, cmp.changes[0].keyword, "minimum")
			testing.expect(t, cmp.changes[0].old != nil && cmp.changes[0].new == nil)
			testing.expect_value(t, cmp.changes[0].effect, schema.Effect.Widens)
			testing.expect_value(t, cmp.changes[1].keyword, "exclusiveMinimum")
			testing.expect(t, cmp.changes[1].old == nil && cmp.changes[1].new != nil)
			testing.expect_value(t, cmp.changes[1].effect, schema.Effect.Narrows)
		}
	}

	// Changing `exclusiveMinimum: 0` to `exclusiveMinimum: 5` reports `exclusiveMinimum`, not `minimum`.
	{
		c1, c2, cmp := changes_between(t, `{"type": "number", "exclusiveMinimum": 0}`, `{"type": "number", "exclusiveMinimum": 5}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 1)
		if len(cmp.changes) == 1 {
			testing.expect_value(t, cmp.changes[0].keyword, "exclusiveMinimum")
			testing.expect_value(t, cmp.changes[0].effect, schema.Effect.Narrows)
		}
	}

	// Adding `exclusiveMaximum: 10` reports `exclusiveMaximum`, not `maximum`.
	{
		c1, c2, cmp := changes_between(t, `{"type": "number"}`, `{"type": "number", "exclusiveMaximum": 10}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 1)
		if len(cmp.changes) == 1 {
			testing.expect_value(t, cmp.changes[0].keyword, "exclusiveMaximum")
			testing.expect_value(t, cmp.changes[0].effect, schema.Effect.Narrows)
		}
	}
}

@(test)
compare_property_names_changes_uses_structural_equality :: proc(t: ^testing.T) {
	util.deadline(t)
	// Same node index in both descriptions, different `propertyNames` schema: must report the narrowing change.
	{
		c1, c2, cmp := changes_between(t, `{"type": "object", "propertyNames": {"minLength": 1}}`, `{"type": "object", "propertyNames": {"minLength": 5}}`)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		found := false
		for ch in cmp.changes {
			if ch.keyword == "propertyNames" {
				found = true
				testing.expect_value(t, ch.effect, schema.Effect.Narrows)
			}
		}
		testing.expect(t, found, "expected propertyNames change when node index matches but schema differs")
	}

	// Different node indices in the two descriptions, identical `propertyNames` schema: must NOT report a spurious change.
	{
		c1, c2, cmp := changes_between(
			t,
			`{"type": "object", "properties": {"a": {"type": "string"}}, "propertyNames": {"minLength": 1}}`,
			`{"type": "object", "propertyNames": {"minLength": 1}}`,
		)
		defer schema.destroy(c1)
		defer schema.destroy(c2)
		defer schema.comparison_destroy(&cmp)
		for ch in cmp.changes {
			testing.expectf(t, ch.keyword != "propertyNames", "unexpected spurious propertyNames change: %v", ch)
		}
	}
}
