// Tests for schema comparison, breaking-change analysis, subset/equivalence proving,
// and counterexample witness verification against `check`.
package schema_test

import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit"
import "stury:testkit/mock"
import "stury:testkit/util"

// The text of a witness, which must hold a value.
@(private = "file")
witness_text :: proc(t: ^testing.T, w: ^tape.Document, loc := #caller_location) -> string {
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

@(private = "file")
Change_Expect :: struct {
	keyword: string,
	effect:  schema.Effect,
	old_nil: Maybe(bool),
	new_nil: Maybe(bool),
}

@(private = "file")
Compare_Case :: struct {
	old, new:    string,
	old_in_new:  Maybe(schema.Verdict),
	new_in_old:  Maybe(schema.Verdict),
	opts:        schema.Compare_Options,
	want_len:    Maybe(int),
	min_len:     int,
	has_effect:  Maybe(schema.Effect),
	has_keyword: string,
	exact:       []Change_Expect,
}

@(private = "file")
expect_compare_cases :: proc(t: ^testing.T, cases: []Compare_Case, loc := #caller_location) {
	for c in cases {
		c1, c2: ^schema.Compiled
		cmp: schema.Comparison
		if oin, has_o := c.old_in_new.?; has_o {
			nio := c.new_in_old.? or_else .Unknown
			c1, c2, cmp = verify_compare(t, c.old, c.new, oin, nio, c.opts, loc)
		} else {
			c1, c2, cmp = changes_between(t, c.old, c.new, loc)
		}
		if wl, ok := c.want_len.?; ok {
			testing.expect_value(t, len(cmp.changes), wl, loc = loc)
		}
		if c.min_len > 0 {
			testing.expect(t, len(cmp.changes) >= c.min_len, loc = loc)
		}
		if eff, ok := c.has_effect.?; ok {
			saw := false
			for ch in cmp.changes { if ch.effect == eff { saw = true } }
			testing.expect(t, saw, loc = loc)
		}
		if c.has_keyword != "" {
			saw := false
			for ch in cmp.changes { if ch.keyword == c.has_keyword { saw = true } }
			testing.expect(t, saw, loc = loc)
		}
		if len(c.exact) > 0 {
			testing.expect_value(t, len(cmp.changes), len(c.exact), loc = loc)
			if len(cmp.changes) == len(c.exact) {
				for exp, i in c.exact {
					if exp.keyword != "" {
						testing.expect_value(t, cmp.changes[i].keyword, exp.keyword, loc = loc)
					}
					testing.expect_value(t, cmp.changes[i].effect, exp.effect, loc = loc)
					if on, ok := exp.old_nil.?; ok {
						testing.expect_value(t, cmp.changes[i].old == nil, on, loc = loc)
					}
					if nn, ok := exp.new_nil.?; ok {
						testing.expect_value(t, cmp.changes[i].new == nil, nn, loc = loc)
					}
				}
			}
		}
		schema.destroy(c1)
		schema.destroy(c2)
		schema.comparison_destroy(&cmp)
	}
}

@(test)
compare_equivalent_narrowing_widening_and_both :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	expect_compare_cases(t, []Compare_Case{
		// 1. Equivalent schemas
		{
			old = `{"type": "object", "properties": {"a": {"type": "integer", "minimum": 0}}, "required": ["a"]}`,
			new = `{"type": "object", "properties": {"a": {"type": "integer", "minimum": 0}}, "required": ["a"]}`,
			old_in_new = .Yes, new_in_old = .Yes, want_len = 0,
		},
		// 2. Narrowing (breaking change: adding required field / raising minimum)
		{
			old = `{"type": "object", "properties": {"age": {"type": "integer", "minimum": 0}}}`,
			new = `{"type": "object", "properties": {"age": {"type": "integer", "minimum": 18}}, "required": ["age"]}`,
			old_in_new = .No, new_in_old = .Yes, min_len = 2, has_effect = .Narrows,
		},
		// 3. Widening (non-breaking: integer -> number, relaxing maxLength)
		{
			old = `{"type": "object", "properties": {"x": {"type": "integer"}, "s": {"type": "string", "maxLength": 5}}, "required": ["x"]}`,
			new = `{"type": "object", "properties": {"x": {"type": "number"}, "s": {"type": "string", "maxLength": 10}}}`,
			old_in_new = .Yes, new_in_old = .No, has_effect = .Widens,
		},
		// 4. Incompatible (Both directions No, both witnesses verified!)
		{
			old = `{"type": "integer", "minimum": 0, "maximum": 10}`,
			new = `{"type": "integer", "minimum": 5, "maximum": 20}`,
			old_in_new = .No, new_in_old = .No,
		},
	})
}

@(test)
compare_multipleof_enum_oneof_recursive_and_format :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	expect_compare_cases(t, []Compare_Case{
		// multipleOf divisibility: multipleOf 6 implies multipleOf 3
		{old = `{"type": "integer", "multipleOf": 6}`, new = `{"type": "integer", "multipleOf": 3}`, old_in_new = .Yes, new_in_old = .No},
		// enum subset
		{old = `{"enum": ["a", "b"]}`, new = `{"enum": ["a", "b", "c"]}`, old_in_new = .Yes, new_in_old = .No},
		// oneOf disjoint arms: `{"const": "a"}` <= `oneOf [{"const":"a"},{"const":"b"}]`
		{
			old = `{"type": "object", "properties": {"t": {"const": "a"}}, "required": ["t"]}`,
			new = `{"oneOf": [{"type": "object", "properties": {"t": {"const": "a"}}, "required": ["t"]}, {"type": "object", "properties": {"t": {"const": "b"}}, "required": ["t"]}]}`,
			old_in_new = .Yes, new_in_old = .No,
		},
		// Recursive schemas: stricter leaf implies looser leaf
		{
			old = `{"$defs":{"n":{"type":"object","properties":{"v":{"type":"integer","minimum":1},"next":{"$ref":"#/$defs/n"}},"required":["v"]}},"$ref":"#/$defs/n"}`,
			new = `{"$defs":{"n":{"type":"object","properties":{"v":{"type":"integer","minimum":0},"next":{"$ref":"#/$defs/n"}},"required":["v"]}},"$ref":"#/$defs/n"}`,
			old_in_new = .Yes, new_in_old = .No,
		},
		// format assertion comparison
		{old = `{"type": "string", "format": "email"}`, new = `{"type": "string", "format": "uuid"}`, old_in_new = .No, new_in_old = .No, opts = {format_assert = true}},
	})
}

@(test)
compare_evaluates_contains_and_numeric_equality :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	expect_compare_cases(t, []Compare_Case{
		// 1. Draft 2020-12 vs Draft 2019-09 `contains` + `unevaluatedItems: false`: prover MUST NOT falsely conclude `Verdict.Yes`.
		{
			old = `{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"array","contains":{"type":"integer"},"unevaluatedItems":false}`,
			new = `{"$schema":"https://json-schema.org/draft/2019-09/schema","type":"array","contains":{"type":"integer"},"unevaluatedItems":false}`,
			old_in_new = .No, new_in_old = .Unknown,
		},
		// 2. Numerically equal bounds (`0` vs `0.0`, `multipleOf: 2` vs `2.0`) produce zero changes
		{
			old = `{"type": "number", "minimum": 0, "maximum": 10, "multipleOf": 2}`,
			new = `{"type": "number", "minimum": 0.0, "maximum": 10.0, "multipleOf": 2.0}`,
			old_in_new = .Yes, new_in_old = .Yes, want_len = 0,
		},
		// 3. `dependentSchemas` change is reported under `"dependentSchemas"` (not `"dependentRequired"`)
		{
			old = `{"type": "object", "properties": {"a": {"type": "integer"}}}`,
			new = `{"type": "object", "properties": {"a": {"type": "integer"}}, "dependentSchemas": {"a": {"required": ["b"]}}}`,
			old_in_new = .No, new_in_old = .Yes, has_keyword = "dependentSchemas",
		},
	})
}

@(test)
compare_finds_witnesses_of_enums_and_pattern_properties :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	expect_compare_cases(t, []Compare_Case{
		{old = `{"enum": [2, 1, 3]}`, new = `{"enum": [1, 2]}`, old_in_new = .No, new_in_old = .Yes},
		{old = `{"enum": [1, 2]}`, new = `{"enum": [2, 1, 3]}`, old_in_new = .Yes, new_in_old = .No},
		{old = `{"properties": {"ab": {"type": "integer"}}, "additionalProperties": {"type": "string"}}`, new = `{"patternProperties": {"^a": {"type": "integer"}}}`, old_in_new = .No, new_in_old = .No},
	})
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
	expect_compare_cases(t, []Compare_Case{
		{old = `{"type": "array", "maxItems": 0}`, new = `{"prefixItems": [{"type": "string"}]}`, old_in_new = .Yes, new_in_old = .No},
		{old = enum_text(300), new = enum_text(299), old_in_new = .No, new_in_old = .Yes},
	})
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
		defer schema.destroy(c1); defer schema.destroy(c2); defer schema.comparison_destroy(&cmp)
		testing.expect(t, cmp.truncated || len(cmp.changes) > 0, "a deep change was dropped without truncation")
	}
	{ // `-3` passed only the second arm before and passes both after, so the change does not widen.
		c1, c2, cmp := changes_between(t, `{"oneOf": [{"minimum": 0}, {"maximum": 10}]}`, `{"oneOf": [{"minimum": -5}, {"maximum": 10}]}`)
		defer schema.destroy(c1); defer schema.destroy(c2); defer schema.comparison_destroy(&cmp)
		testing.expect(t, len(cmp.changes) > 0)
		for ch in cmp.changes {
			testing.expectf(t, ch.effect == .Unknown, "%s in a oneOf arm: %v", ch.keyword, ch.effect)
		}
	}
	{ // An arm's change is told apart from its parent's.
		c1, c2, cmp := changes_between(t, `{"minimum": 1, "anyOf": [{"minimum": 0}, {"maximum": 10}]}`, `{"minimum": 2, "anyOf": [{"minimum": -5}, {"maximum": 10}]}`)
		defer schema.destroy(c1); defer schema.destroy(c2); defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, len(cmp.changes), 2)
		if len(cmp.changes) == 2 {
			testing.expect(t, cmp.changes[0].keyword != cmp.changes[1].keyword, "parent and arm changes read the same")
		}
	}
	expect_compare_cases(t, []Compare_Case{
		// `minContains` absent is 1.
		{old = `{"contains": {"type": "string"}}`, new = `{"contains": {"type": "string"}, "minContains": 1}`, want_len = 0},
		{old = `{"contains": {"type": "string"}, "minContains": 1}`, new = `{"contains": {"type": "string"}, "minContains": 3}`, exact = {{effect = .Narrows}}},
		// A value listed twice is one change.
		{old = `{"enum": [1, 2, 2]}`, new = `{"enum": [1]}`, want_len = 1},
		// Object member changes emit in depth-first order: member `id`'s `required` and `minimum` before added `tel`.
		{
			old = `{"type":"object","properties":{"id":{"type":"integer","minimum":0}},"required":["id"]}`,
			new = `{"type":"object","properties":{"id":{"type":"integer","minimum":1},"tel":{"type":"string"}}}`,
			old_in_new = .No, new_in_old = .No,
			exact = {
				{keyword = "required", effect = .Widens},
				{keyword = "minimum", effect = .Narrows},
				{keyword = "properties", effect = .Narrows},
			},
		},
	})
}

@(test)
compare_labels_dependent_required_contains_and_exclusive_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	expect_compare_cases(t, []Compare_Case{
		// Adding `dependentRequired` to an unshaped object reports `dependentRequired`, not `properties: none -> "shaped"`.
		{old = `{"type": "object"}`, new = `{"type": "object", "dependentRequired": {"a": ["b"]}}`, exact = {{keyword = "dependentRequired", effect = .Narrows}}},
		// Adding `contains` to an unshaped array reports `contains`, not `items: none -> "shaped"`.
		{old = `{"type": "array"}`, new = `{"type": "array", "contains": {"type": "integer"}}`, exact = {{keyword = "contains", effect = .Narrows}}},
		// Switching `minimum: 1` to `exclusiveMinimum: 0` labels each bound with its actual keyword.
		{
			old = `{"type": "integer", "minimum": 1}`,
			new = `{"type": "integer", "exclusiveMinimum": 0}`,
			exact = {
				{keyword = "minimum", effect = .Widens, old_nil = false, new_nil = true},
				{keyword = "exclusiveMinimum", effect = .Narrows, old_nil = true, new_nil = false},
			},
		},
		// Changing `exclusiveMinimum: 0` to `exclusiveMinimum: 5` reports `exclusiveMinimum`, not `minimum`.
		{old = `{"type": "number", "exclusiveMinimum": 0}`, new = `{"type": "number", "exclusiveMinimum": 5}`, exact = {{keyword = "exclusiveMinimum", effect = .Narrows}}},
		// Adding `exclusiveMaximum: 10` reports `exclusiveMaximum`, not `maximum`.
		{old = `{"type": "number"}`, new = `{"type": "number", "exclusiveMaximum": 10}`, exact = {{keyword = "exclusiveMaximum", effect = .Narrows}}},
	})
}

@(test)
compare_property_names_changes_uses_structural_equality :: proc(t: ^testing.T) {
	util.deadline(t)
	// Same node index in both descriptions, different `propertyNames` schema: must report the narrowing change.
	{
		c1, c2, cmp := changes_between(t, `{"type": "object", "propertyNames": {"minLength": 1}}`, `{"type": "object", "propertyNames": {"minLength": 5}}`)
		defer schema.destroy(c1); defer schema.destroy(c2); defer schema.comparison_destroy(&cmp)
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
		c1, c2, cmp := changes_between(t, `{"type": "object", "properties": {"a": {"type": "string"}}, "propertyNames": {"minLength": 1}}`, `{"type": "object", "propertyNames": {"minLength": 1}}`)
		defer schema.destroy(c1); defer schema.destroy(c2); defer schema.comparison_destroy(&cmp)
		for ch in cmp.changes {
			testing.expectf(t, ch.keyword != "propertyNames", "unexpected spurious propertyNames change: %v", ch)
		}
	}
}

// The refutational shortcuts (complement absorption in `branch_contradicts`, facet-disjoint `not` in
// `applicators_hold`) must never prove a false inclusion. Each case below was once proved `.Yes` by one of
// those shortcuts through an unguarded facet layer or an inverted direction; the assertion is that
// `old_in_new` is not `.Yes` (`.No` with a validated witness when the search finds one, else `.Unknown`).
@(test)
compare_not_shortcuts_never_prove_false_inclusions :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	cases := [?]struct { name, old, new: string }{
		{"absorb_inverted", `{"type":"string","not":{"type":"integer"}}`, `{"type":"integer"}`},
		{"numeric_untyped", `{"minimum":10}`, `{"not":{"maximum":3}}`},
		{"pattern_untyped", `{"pattern":"^a.*$"}`, `{"not":{"pattern":"^b.*$"}}`},
		{"prefix_star", `{"type":"string","pattern":"^ab.*$"}`, `{"allOf":[{"type":"string"},{"not":{"type":"string","pattern":"^ac*.*$"}}]}`},
		{"prefix_question", `{"type":"string","pattern":"^ab.*$"}`, `{"allOf":[{"type":"string"},{"not":{"type":"string","pattern":"^ac?.*$"}}]}`},
		{"prefix_star_first", `{"type":"string","pattern":"^b.*$"}`, `{"allOf":[{"type":"string"},{"not":{"type":"string","pattern":"^a*b.*$"}}]}`},
		{"alt_after_stopper", `{"type":"string","pattern":"^c.*$"}`, `{"allOf":[{"type":"string"},{"not":{"type":"string","pattern":"^ab*$|^c.*$"}}]}`},
		{"alt_after_dollar", `{"type":"string","pattern":"^c.*$"}`, `{"allOf":[{"type":"string"},{"not":{"type":"string","pattern":"^a$|^c.*$"}}]}`},
		{"alt_have_side", `{"type":"string","pattern":"^ab*$|^x.*$"}`, `{"allOf":[{"type":"string"},{"not":{"type":"string","pattern":"^x.*$"}}]}`},
	}
	for c in cases {
		c1 := compile_or_fail(t, c.old)
		c2 := compile_or_fail(t, c.new)
		cmp, _ := schema.compare(c1.description, c2.description)
		testing.expectf(t, cmp.old_in_new.verdict != .Yes, "%s: old_in_new proved Yes (reason=%q)", c.name, cmp.old_in_new.reason)
		if cmp.old_in_new.verdict == .No {
			w := witness_text(t, &cmp.old_in_new.witness)
			expect_valid(t, c1, w, true)
			expect_valid(t, c2, w, false)
		}
		schema.destroy(c1)
		schema.destroy(c2)
		schema.comparison_destroy(&cmp)
	}

	// Typed controls the shortcuts must still prove, plus complement absorption both ways.
	empty1 := `{"$defs":{"s":{"type":"object","properties":{"a":{"type":"string"}},"required":["a"]}},"allOf":[{"$ref":"#/$defs/s"},{"not":{"$ref":"#/$defs/s"}}]}`
	empty2 := `{"$defs":{"s":{"type":"object","properties":{"a":{"type":"string"},"b":{"type":"integer"}},"required":["a","b"]}},"allOf":[{"$ref":"#/$defs/s"},{"not":{"$ref":"#/$defs/s"}}]}`
	s_obj := `{"type":"object","properties":{"a":{"type":"string"}},"required":["a"]}`
	expect_compare_cases(t, []Compare_Case{
		{old = `{"type":"string","minLength":10,"maxLength":12}`, new = `{"allOf":[{"type":"string","minLength":1},{"not":{"type":"string","maxLength":3}}]}`, old_in_new = .Yes, new_in_old = .No},
		// Reverse is `.Unknown`, not `.No`: the witness search draws no string outside `^a`/`^b` samples.
		{old = `{"type":"string","pattern":"^a.*$","minLength":2}`, new = `{"allOf":[{"type":"string","minLength":2},{"not":{"type":"string","pattern":"^b.*$"}}]}`, old_in_new = .Yes, new_in_old = .Unknown},
		{old = empty1, new = empty2, old_in_new = .Yes, new_in_old = .Yes},
		{old = s_obj, new = empty1, old_in_new = .No, new_in_old = .Yes},
		{old = empty1, new = `{"type":"object","maxProperties":1}`, old_in_new = .Yes, new_in_old = .No},
	})
}

@(test)
compare_deduplicates_identical_unique_constraints :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_eq :: proc(t: ^testing.T, d1, d2: ^rules.Description) {
		cmp, cerr := schema.compare(d1, d2)
		testing.expect(t, cerr == nil)
		defer schema.comparison_destroy(&cmp)
		testing.expect_value(t, cmp.old_in_new.verdict, schema.Verdict.Yes)
		testing.expect_value(t, cmp.new_in_old.verdict, schema.Verdict.Yes)
		testing.expect_value(t, len(cmp.changes), 0)
	}

	one_sql := "CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE);"
	d_one, e_one := ddl.compile_description(transmute([]u8)one_sql)
	testing.expect_value(t, e_one.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&d_one)

	// Duplicate UNIQUE constraints in DDL must not produce a spurious diff or Unknown downgrade.
	dup_sql := "CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE, UNIQUE (email), UNIQUE (EMAIL));"
	d_dup, e_dup := ddl.compile_description(transmute([]u8)dup_sql)
	testing.expect_value(t, e_dup.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&d_dup)
	expect_eq(t, &d_dup, &d_one)

	// Direct Sql_Table_Ext with duplicate case-variant unique_columns must also compare equal.
	d_ext, e_ext := ddl.compile_description(transmute([]u8)one_sql)
	testing.expect_value(t, e_ext.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&d_ext)
	ext1, _ := d_ext.ext.(rules.Sql_Table_Ext)
	orig_uq := ext1.unique_columns
	dup_cols := [2][]string{{"email"}, {"EMAIL"}}
	ext1.unique_columns = dup_cols[:]
	d_ext.ext = ext1
	defer {
		ext1.unique_columns = orig_uq
		d_ext.ext = ext1
	}
	expect_eq(t, &d_ext, &d_one)
}

@(test)
test_compare_integer_exclusive_canonical_bounds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?]Compare_Case{
		// exclusiveMaximum: 5 == maximum: 4 on integer
		{
			old        = `{"type":"integer","exclusiveMaximum":5}`,
			new        = `{"type":"integer","maximum":4}`,
			old_in_new = schema.Verdict.Yes,
			new_in_old = schema.Verdict.Yes,
		},
		// exclusiveMinimum: 0 == minimum: 1 on integer
		{
			old        = `{"type":"integer","exclusiveMinimum":0}`,
			new        = `{"type":"integer","minimum":1}`,
			old_in_new = schema.Verdict.Yes,
			new_in_old = schema.Verdict.Yes,
		},
		// Tightened upper bound: exclusiveMaximum: 5 -> maximum: 3
		{
			old        = `{"type":"integer","exclusiveMaximum":5}`,
			new        = `{"type":"integer","maximum":3}`,
			old_in_new = schema.Verdict.No,
			new_in_old = schema.Verdict.Yes,
		},
		// Non-integer exclusiveMaximum: 5.5 == maximum: 5 on integer
		{
			old        = `{"type":"integer","exclusiveMaximum":5.5}`,
			new        = `{"type":"integer","maximum":5}`,
			old_in_new = schema.Verdict.Yes,
			new_in_old = schema.Verdict.Yes,
		},
		// Non-integer exclusiveMinimum: 0.5 == minimum: 1 on integer
		{
			old        = `{"type":"integer","exclusiveMinimum":0.5}`,
			new        = `{"type":"integer","minimum":1}`,
			old_in_new = schema.Verdict.Yes,
			new_in_old = schema.Verdict.Yes,
		},
		// Integer subset of wider number exclusive bound: integer <= 4 ⊆ number < 5
		{
			old        = `{"type":"integer","maximum":4}`,
			new        = `{"type":"number","exclusiveMaximum":5}`,
			old_in_new = schema.Verdict.Yes,
			new_in_old = schema.Verdict.No,
		},
		// Number < 5 is NOT <= 4 for non-integers (e.g. 4.5)
		{
			old        = `{"type":"number","exclusiveMaximum":5}`,
			new        = `{"type":"integer","maximum":4}`,
			old_in_new = schema.Verdict.No,
			new_in_old = schema.Verdict.Yes,
		},
		// Disjoint integer canonical bounds via not: integer < 5 vs not (integer >= 5)
		{
			old        = `{"type":"integer","exclusiveMaximum":5}`,
			new        = `{"type":"integer","not":{"type":"integer","minimum":5}}`,
			old_in_new = schema.Verdict.Yes,
		},
		// Disjoint integer canonical bounds via not: integer <= 4 vs not (integer > 4)
		{
			old        = `{"type":"integer","maximum":4}`,
			new        = `{"type":"integer","not":{"type":"integer","exclusiveMinimum":4}}`,
			old_in_new = schema.Verdict.Yes,
		},
	}
	expect_compare_cases(t, cases[:])
}

@(test)
test_compare_regex_dfa_inclusion :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?]Compare_Case{
		// Narrowing pattern: ^a -> ^ab (^ab ⊆ ^a, ^a ⊈ ^ab with witness checked by verify_compare)
		{
			old        = `{"type":"string","pattern":"^a"}`,
			new        = `{"type":"string","pattern":"^ab"}`,
			old_in_new = schema.Verdict.No,
			new_in_old = schema.Verdict.Yes,
			min_len    = 1,
			has_effect = schema.Effect.Narrows,
		},
		// Widening pattern: ^ab -> ^a
		{
			old        = `{"type":"string","pattern":"^ab"}`,
			new        = `{"type":"string","pattern":"^a"}`,
			old_in_new = schema.Verdict.Yes,
			new_in_old = schema.Verdict.No,
			min_len    = 1,
			has_effect = schema.Effect.Widens,
		},
		// Disjoint patterns: ^a -> ^b
		{
			old        = `{"type":"string","pattern":"^a"}`,
			new        = `{"type":"string","pattern":"^b"}`,
			old_in_new = schema.Verdict.No,
			new_in_old = schema.Verdict.No,
		},
		// Equivalent regexes: ^(ab|ac)$ <-> ^a[bc]$
		{
			old        = `{"type":"string","pattern":"^(ab|ac)$"}`,
			new        = `{"type":"string","pattern":"^a[bc]$"}`,
			old_in_new = schema.Verdict.Yes,
			new_in_old = schema.Verdict.Yes,
			want_len   = 1,
			has_effect = schema.Effect.None,
		},
		// Multi-pattern allOf conjunction: (^a && b$) ⊆ ^a[\s\S]*b$
		{
			old        = `{"allOf":[{"type":"string","pattern":"^a"},{"type":"string","pattern":"b$"}]}`,
			new        = `{"type":"string","pattern":"^a[\\s\\S]*b$"}`,
			old_in_new = schema.Verdict.Yes,
			new_in_old = schema.Verdict.Yes,
		},
		// Dot excludes newlines in ECMA-262: (^a && b$) matches "a\nb", ^a.*b$ rejects it.
		{
			old        = `{"allOf":[{"type":"string","pattern":"^a"},{"type":"string","pattern":"b$"}]}`,
			new        = `{"type":"string","pattern":"^a.*b$"}`,
			old_in_new = schema.Verdict.No,
			new_in_old = schema.Verdict.Yes,
		},
		// Lookaround falls back cleanly to Unknown on unknown direction.
		{
			old        = `{"type":"string","pattern":"^(?=a)a$"}`,
			new        = `{"type":"string","pattern":"^a"}`,
			old_in_new = schema.Verdict.Unknown,
			new_in_old = schema.Verdict.No,
		},
		// Backreference falls back cleanly to Unknown on both directions (L(^(a)\1$) == {"aa"}).
		{
			old        = `{"type":"string","pattern":"^(a)\\1$"}`,
			new        = `{"type":"string","pattern":"^aa$"}`,
			old_in_new = schema.Verdict.Unknown,
			new_in_old = schema.Verdict.Unknown,
		},
		// Large repetition caps cleanly to Unknown without blowing up.
		{
			old        = `{"type":"string","pattern":"^a{600}b$"}`,
			new        = `{"type":"string","pattern":"^a{600,}b$"}`,
			old_in_new = schema.Verdict.Unknown,
			new_in_old = schema.Verdict.No,
		},
	}
	expect_compare_cases(t, cases[:])
}
