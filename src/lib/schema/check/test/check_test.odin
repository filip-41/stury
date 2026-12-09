// Tests over hand-built descriptions: every JSON Schema 2020-12 keyword, factored held objects (verdict and sink),
// duplicate keys, deep nesting, budgets, and one plan shared by concurrent checks.
package check_test

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

// ---------------------------------------------------------------------------
// File-private schema builders & check assertions
// ---------------------------------------------------------------------------

@(private = "file")
const_str :: proc(b: ^mock.Desc_Builder, s: string) -> rules.Node_Index {
	n := mock.make_node({.String})
	n.const_of = s
	return mock.db_node(b, n)
}

@(private = "file")
obj_node :: proc(
	b: ^mock.Desc_Builder,
	members: []rules.Member = nil,
	additional := rules.NONE,
	keys := rules.NONE,
	patterns: []rules.Pattern = nil,
	dependents: []rules.Dependent = nil,
	r := rules.Rules{},
	kinds := rules.Kinds{.Object},
) -> rules.Node_Index {
	return mock.db_node(b, mock.db_object(b, {
		members    = members,
		additional = additional,
		keys       = keys,
		patterns   = patterns,
		dependents = dependents,
	}, r, kinds))
}

@(private = "file")
arr_node :: proc(
	b: ^mock.Desc_Builder,
	items := rules.NONE,
	prefix: []rules.Node_Index = nil,
	contains: Maybe(rules.Node_Index) = nil,
	evaluates_contains := false,
	min_contains: Maybe(u64) = nil,
	max_contains: Maybe(u64) = nil,
	r := rules.Rules{},
	kinds := rules.Kinds{.Array},
) -> rules.Node_Index {
	n := mock.make_node(kinds, r)
	n.array = mock.db_arr(b, rules.Array{
		prefix             = prefix,
		items              = items,
		contains           = contains,
		evaluates_contains = evaluates_contains,
		min_contains       = min_contains,
		max_contains       = max_contains,
	})
	return mock.db_node(b, n)
}

@(private = "file")
single_member_obj :: proc(b: ^mock.Desc_Builder, name: string, node: rules.Node_Index, required := false) -> rules.Node_Index {
	ms := make([]rules.Member, 1)
	defer delete(ms)
	ms[0] = {name = name, node = node, required = required}
	return obj_node(b, ms)
}

@(private = "file")
wrap_r :: proc(b: ^mock.Desc_Builder, inner: rules.Node_Index) -> rules.Node_Index {
	return single_member_obj(b, "r", inner, required = true)
}

@(private = "file")
compile_root :: proc(t: ^testing.T, b: ^mock.Desc_Builder, root: rules.Node_Index, loc := #caller_location) -> check.Plan {
	b.d.root = root
	return mock.db_compile(t, b, loc)
}

@(private = "file")
compile_single :: proc(t: ^testing.T, n: rules.Node, loc := #caller_location) -> check.Plan {
	b := mock.db_init()
	return compile_root(t, &b, mock.db_node(&b, n), loc)
}

@(private = "file")
expect_verdict :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	input: string,
	want_valid: bool,
	format: ^tape.Format = nil,
	opts := check.Options{},
	msg := "",
	loc := #caller_location,
) {
	r := mock.check_text(input, plan, format, opts)
	defer check.result_destroy(&r)
	if msg != "" {
		testing.expectf(t, r.valid == want_valid, "%s (got valid=%v, err=%v)", msg, r.valid, r.err.kind, loc = loc)
	} else {
		testing.expectf(t, r.valid == want_valid, "%q: got valid=%v (err=%v), want %v", input, r.valid, r.err.kind, want_valid, loc = loc)
	}
}

@(private = "file")
expect_err_kind :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	input: string,
	want_kind: check.Error_Kind,
	format: ^tape.Format = nil,
	opts := check.Options{},
	sink: ^check.Sink = nil,
	loc := #caller_location,
) {
	r := mock.check_text(input, plan, format, opts, sink)
	defer check.result_destroy(&r)
	testing.expect(t, !r.valid, loc = loc)
	testing.expect_value(t, r.err.kind, want_kind, loc = loc)
}

@(private = "file")
expect_err_loc :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	input: string,
	want_inst, want_kw_prefix: string,
	inst_prefix := false,
	loc := #caller_location,
) {
	r := mock.check_text(input, plan)
	defer check.result_destroy(&r)
	testing.expect(t, !r.valid, loc = loc)
	if inst_prefix {
		testing.expect(t, strings.has_prefix(r.err.instance_location, want_inst), loc = loc)
	} else {
		testing.expect_value(t, r.err.instance_location, want_inst, loc = loc)
	}
	testing.expect(t, strings.has_prefix(r.err.keyword_location, want_kw_prefix), loc = loc)
}

@(private = "file")
expect_verdict_error_parity :: proc(
	t: ^testing.T,
	plan: ^check.Plan,
	input: string,
	want_kind: check.Error_Kind,
	want_kw, want_inst: string,
	loc := #caller_location,
) {
	rv := mock.check_text(input, plan)
	defer check.result_destroy(&rv)
	testing.expect(t, !rv.valid, loc = loc)

	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	rs := mock.check_text(input, plan, &mock.FMT, {}, &sink)
	defer check.result_destroy(&rs)
	testing.expect(t, !rs.valid, loc = loc)
	testing.expect(t, len(sink.entries) > 0, loc = loc)

	testing.expect_value(t, rv.err.kind, want_kind, loc = loc)
	testing.expect_value(t, rv.err.keyword, want_kw, loc = loc)
	testing.expect_value(t, rv.err.instance_location, want_inst, loc = loc)
	testing.expect_value(t, rv.err.kind, rs.err.kind, loc = loc)
	testing.expect_value(t, rv.err.keyword, rs.err.keyword, loc = loc)
	testing.expect_value(t, rv.err.instance_location, rs.err.instance_location, loc = loc)
	testing.expect_value(t, rv.err.keyword_location, rs.err.keyword_location, loc = loc)
}

@(private = "file")
make_discriminated_plan :: proc(
	t: ^testing.T,
	tag_key: string,
	x_rules := rules.Rules{},
	y_rules := rules.Rules{},
	loc := #caller_location,
) -> check.Plan {
	b := mock.db_init()
	false_n := mock.db_node(&b, mock.make_node({}))
	arm_a := obj_node(&b, {
		{name = tag_key, node = const_str(&b, "a"), required = true},
		{name = "x", node = mock.db_node(&b, mock.make_node({.Integer}, x_rules)), required = true},
	}, additional = false_n)
	arm_b := obj_node(&b, {
		{name = tag_key, node = const_str(&b, "b"), required = true},
		{name = "y", node = mock.db_node(&b, mock.make_node({.String}, y_rules)), required = true},
	}, additional = false_n)
	root := mock.make_node({.Object})
	root.one_of = mock.db_ids(&b, arm_a, arm_b)
	return compile_root(t, &b, mock.db_node(&b, root), loc)
}

@(private = "file")
expect_doc_valid :: proc(t: ^testing.T, doc: ^tape.Document, plan: ^check.Plan, want_valid: bool, loc := #caller_location) {
	r := check.check_document(doc, plan)
	defer check.result_destroy(&r)
	testing.expect_value(t, r.valid, want_valid, loc = loc)
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

@(test)
test_scalar_and_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	// Number with exclusiveMinimum: 0, maximum: 10, multipleOf: 0.5
	plan := compile_single(t, mock.make_node({.Number}, {minimum = "0", exclusive_minimum = true, maximum = "10", multiple_of = "0.5"}))
	defer check.plan_destroy(&plan)

	expect_check(t, &plan, `0.5`, true)
	expect_check(t, &plan, `10`, true)
	expect_check(t, &plan, `2.50`, true)
	expect_check(t, &plan, `0`, false)
	expect_check(t, &plan, `-1`, false)
	expect_check(t, &plan, `10.5`, false)
	expect_check(t, &plan, `1.25`, false)
	expect_check(t, &plan, `"5"`, false)

	// Integer vs Draft 4 integer_spelled
	p2 := compile_single(t, mock.make_node({.Integer}))
	defer check.plan_destroy(&p2)
	expect_check(t, &p2, `42`, true)
	expect_check(t, &p2, `42.0`, true)
	expect_check(t, &p2, `4.2e1`, true)
	expect_check(t, &p2, `42.5`, false)

	ni4 := mock.make_node({.Integer})
	ni4.integer_spelled = true
	p3 := compile_single(t, ni4)
	defer check.plan_destroy(&p3)
	expect_check(t, &p3, `42`, true)
	expect_check(t, &p3, `42.0`, false)

	// String length (UTF-8 codepoints), pattern, format assertion
	p4 := compile_single(t, mock.make_node({.String}, {min_length = 2, max_length = u64(5), pattern = "^[a-z]+$"}))
	defer check.plan_destroy(&p4)
	expect_check(t, &p4, `"ab"`, true)
	expect_check(t, &p4, `"abcde"`, true)
	expect_check(t, &p4, `"a"`, false)
	expect_check(t, &p4, `"abcdef"`, false)
	expect_check(t, &p4, `"AB"`, false)

	// Format assertion vs annotation-only
	p5 := compile_single(t, mock.make_node({.String}, {format = "email", assert_format = true}))
	defer check.plan_destroy(&p5)
	expect_check(t, &p5, `"alice@example.com"`, true)
	expect_check(t, &p5, `"not-an-email"`, false)
}

@(test)
test_objects_arrays_and_keywords :: proc(t: ^testing.T) {
	util.deadline(t)
	// Object: properties {id: integer >= 1, name: string minLength 1}, required ["id"],
	// dependentRequired {"email": ["name"]}, additionalProperties: false, propertyNames: pattern "^[a-z]+$"
	b := mock.db_init()
	id_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "1"}))
	name_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 1}))
	email_n := mock.db_node(&b, mock.make_node({.String}, {format = "email", assert_format = true}))
	false_n := mock.db_node(&b, mock.make_node({}))
	key_n := mock.db_node(&b, mock.make_node({.String}, {pattern = "^[a-z]+$"}))
	plan := compile_root(t, &b, obj_node(&b,
		members = {
			{name = "id", node = id_n, required = true},
			{name = "name", node = name_n},
			{name = "email", node = email_n},
		},
		additional = false_n,
		keys = key_n,
		dependents = {{name = "email", required = {"name"}}},
	))
	defer check.plan_destroy(&plan)

	expect_check(t, &plan, `{"id": 1}`, true)
	expect_check(t, &plan, `{"id": 2, "name": "Ada", "email": "ada@example.com"}`, true)
	// Out-of-order keys
	expect_check(t, &plan, `{"email": "ada@example.com", "name": "Ada", "id": 3}`, true)
	// Missing required "id"
	expect_check(t, &plan, `{"name": "Ada"}`, false)
	// dependentRequired violation ("email" without "name")
	expect_check(t, &plan, `{"id": 1, "email": "ada@example.com"}`, false)
	// additionalProperties: false violation
	expect_check(t, &plan, `{"id": 1, "extra": 9}`, false)
	// propertyNames violation
	expect_check(t, &plan, `{"id": 1, "BAD": 9}`, false)

	// Array: prefixItems [string, integer], items boolean, contains integer >= 10 (minContains 1, maxContains 2), uniqueItems
	ba := mock.db_init()
	s_n := mock.db_node(&ba, mock.make_node({.String}))
	i_n := mock.db_node(&ba, mock.make_node({.Integer}))
	bool_n := mock.db_node(&ba, mock.make_node({.Bool}))
	big_n := mock.db_node(&ba, mock.make_node({.Integer}, {minimum = "10"}))
	pa := compile_root(t, &ba, arr_node(&ba,
		items = bool_n,
		prefix = {s_n, i_n},
		contains = big_n,
		evaluates_contains = true,
		min_contains = u64(1),
		max_contains = u64(2),
		r = {unique = true, min_items = 2, max_items = u64(4)},
	))
	defer check.plan_destroy(&pa)

	expect_check(t, &pa, `["ok", 10, true]`, true)
	expect_check(t, &pa, `["ok", 10, true, false]`, true)
	expect_check(t, &pa, `["ok", 10, true, true]`, false) // uniqueItems
	expect_check(t, &pa, `["ok", 5, true]`, false)        // contains >= 10 missing
	expect_check(t, &pa, `["ok", 10, "nope"]`, false)     // items must be boolean
	expect_check(t, &pa, `["ok"]`, false)                 // minItems 2
}

@(test)
test_applicators_refs_and_container_const_enum :: proc(t: ^testing.T) {
	util.deadline(t)
	// Container const & enum (numeric equivalence 1 == 1.0, key order independence)
	m1 := [2]rules.Member_Value{{key = "a", value = i64(1)}, {key = "b", value = "x"}}
	cn := mock.make_node()
	cn.const_of = rules.Value(m1[:])
	pc := compile_single(t, cn)
	defer check.plan_destroy(&pc)
	expect_check(t, &pc, `{"b": "x", "a": 1.0}`, true)
	expect_check(t, &pc, `{"a": 2, "b": "x"}`, false)

	// `if` / `then` / `else` + `not` on numbers
	b2 := mock.db_init()
	test_n := mock.db_node(&b2, mock.make_node({.Number}, {minimum = "10"}))
	then_n := mock.db_node(&b2, mock.make_node({.Number}, {multiple_of = "5"}))
	else_n := mock.db_node(&b2, mock.make_node({.Number}, {multiple_of = "2"}))
	not_n := mock.db_node(&b2, mock.make_node({.Number}, {minimum = "20", maximum = "20"}))
	r2 := mock.make_node({.Number})
	r2.cond = {test = test_n, then = then_n, other = else_n}
	r2.not = not_n
	p2 := compile_root(t, &b2, mock.db_node(&b2, r2))
	defer check.plan_destroy(&p2)
	expect_check(t, &p2, `15`, true)
	expect_check(t, &p2, `14`, false) // >= 10 but not multiple of 5
	expect_check(t, &p2, `20`, false) // forbidden by `not`
	expect_check(t, &p2, `4`, true)
	expect_check(t, &p2, `3`, false)  // < 10 and not multiple of 2

	// Recursive `$ref` linked list: {val: integer, next?: $ref #}
	b3 := mock.db_init()
	val_n := mock.db_node(&b3, mock.make_node({.Integer}))
	root_id := mock.db_node(&b3, mock.make_node({.Object}))
	ref_n := mock.db_node(&b3, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = root_id})
	b3.d.nodes[root_id].object = mock.db_obj(&b3, rules.Object{
		members = {
			{name = "val", node = val_n, required = true},
			{name = "next", node = ref_n},
		},
		additional = mock.db_node(&b3, mock.make_node({})),
		keys = rules.NONE,
	})
	p3 := compile_root(t, &b3, root_id)
	defer check.plan_destroy(&p3)
	expect_check(t, &p3, `{"val": 1, "next": {"val": 2, "next": {"val": 3}}}`, true)
	expect_check(t, &p3, `{"val": 1, "next": {"val": "bad"}}`, false)

	// `$dynamicRef` + `$dynamicAnchor` override across resources!
	b4 := mock.db_init()
	outer_root := mock.db_node(&b4, mock.make_node())
	outer_anchor := mock.db_node(&b4, mock.make_node({.String}))
	inner_root := mock.db_node(&b4, mock.make_node())
	inner_anchor := mock.db_node(&b4, mock.make_node({.Integer}))
	b4.d.nodes[outer_root].resource = outer_root
	b4.d.nodes[outer_anchor].resource = outer_root
	b4.d.nodes[inner_root].resource = inner_root
	b4.d.nodes[inner_anchor].resource = inner_root
	b4.d.nodes[outer_root].ref = inner_root
	b4.d.nodes[inner_root].dynamic_ref = inner_anchor
	append(&b4.d.anchors,
		rules.Anchor{name = "node", resource = outer_root, node = outer_anchor},
		rules.Anchor{name = "node", resource = inner_root, node = inner_anchor},
	)
	p4 := compile_root(t, &b4, outer_root)
	defer check.plan_destroy(&p4)
	expect_check(t, &p4, `"hello"`, true)
	expect_check(t, &p4, `123`, false)
}

@(test)
test_factored_stages_1_to_4 :: proc(t: ^testing.T) {
	util.deadline(t)
	// Stage 1 + 2 + 3 + 4 combined factored object:
	// `oneOf`:
	//   arm 0: kind="user", name: string (required), patternProperties "^x-": integer, nested meta: {role: "admin"|"guest"}
	//   arm 1: kind="bot", token: string minLength 4 (required), additionalProperties: false
	// Plus `dependentSchemas`: when "audit" present -> requires "actor": string
	// Plus outer `unevaluatedProperties: false` and spine `maxProperties: 6`!
	b := mock.db_init()
	false_n := mock.db_node(&b, mock.make_node({}))
	str_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 1}))
	tok_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 4}))
	int_n := mock.db_node(&b, mock.make_node({.Integer}))

	// Nested factored object on `meta`: `oneOf: [{role: "admin", level: int}, {role: "guest"}]`
	m_arm0 := obj_node(&b, {{name = "role", node = const_str(&b, "admin"), required = true}, {name = "level", node = int_n, required = true}}, additional = false_n)
	m_arm1 := obj_node(&b, {{name = "role", node = const_str(&b, "guest"), required = true}}, additional = false_n)
	meta_n := mock.make_node({.Object})
	meta_n.one_of = mock.db_ids(&b, m_arm0, m_arm1)
	meta_id := mock.db_node(&b, meta_n)

	arm0_id := obj_node(&b,
		members = {
			{name = "kind", node = const_str(&b, "user"), required = true},
			{name = "name", node = str_n, required = true},
			{name = "meta", node = meta_id},
		},
		patterns = {{expression = "^x-", node = int_n}},
	)
	arm1_id := obj_node(&b,
		members = {
			{name = "kind", node = const_str(&b, "bot"), required = true},
			{name = "token", node = tok_n, required = true},
		},
		additional = false_n,
	)
	dep_audit_id := obj_node(&b, {
		{name = "audit", node = mock.db_node(&b, mock.make_node({.Bool}))},
		{name = "actor", node = str_n, required = true},
	})

	root := mock.make_node({.Object}, {max_members = u64(6)})
	root.object = mock.db_obj(&b, rules.Object{
		additional = rules.NONE,
		keys       = rules.NONE,
		dependents = {{name = "audit", node = dep_audit_id}},
	})
	root.one_of = mock.db_ids(&b, arm0_id, arm1_id)
	root.unevaluated_properties = false_n
	plan := compile_root(t, &b, mock.db_node(&b, root))
	testing.expect(t, plan.uses[0].factor != nil, "expected root held object to compile into a Factor")
	defer check.plan_destroy(&plan)

	// Valid Stage 1/2/3/4 cases
	expect_check(t, &plan, `{"kind": "user", "name": "Filip", "x-age": 30, "meta": {"role": "admin", "level": 9}}`, true)
	expect_check(t, &plan, `{"kind": "user", "name": "Guest", "meta": {"role": "guest"}}`, true)
	expect_check(t, &plan, `{"kind": "bot", "token": "abcd1234"}`, true)
	expect_check(t, &plan, `{"kind": "user", "name": "Ada", "audit": true, "actor": "sys"}`, true)

	// Invalid cases (both verdict-only AND sink reread-by-runs!)
	expect_check(t, &plan, `{"kind": "user", "name": "Filip", "x-age": "bad"}`, false)
	expect_check(t, &plan, `{"kind": "user", "name": "Filip", "stray": 1}`, false)
	expect_check(t, &plan, `{"kind": "bot", "token": "abcd", "extra": 1}`, false)
	expect_check(t, &plan, `{"kind": "bot", "token": "ab"}`, false)
	expect_check(t, &plan, `{"kind": "user", "name": "Filip", "meta": {"role": "admin"}}`, false)
	expect_check(t, &plan, `{"kind": "user", "name": "Ada", "audit": true}`, false)
	expect_check(t, &plan, `{"kind": "user", "name": "A", "x-1": 1, "x-2": 2, "x-3": 3, "x-4": 4, "x-5": 5}`, false)
	expect_check(t, &plan, `{"kind": "unknown"}`, false)
}

@(test)
test_unevaluated_items_and_properties :: proc(t: ^testing.T) {
	util.deadline(t)
	// `unevaluatedItems: false` with `prefixItems: [string]` and `anyOf: [{contains: {type: integer}}]` (evaluates_contains = true)
	b := mock.db_init()
	str_n := mock.db_node(&b, mock.make_node({.String}))
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	false_n := mock.db_node(&b, mock.make_node({}))

	contains_arm := arr_node(&b, contains = int_n, evaluates_contains = true)
	root := mock.make_node({.Array})
	root.array = mock.db_arr(&b, rules.Array{prefix = {str_n}, items = rules.NONE})
	root.all_of = mock.db_ids(&b, contains_arm)
	root.unevaluated_items = false_n
	plan := compile_root(t, &b, mock.db_node(&b, root))
	defer check.plan_destroy(&plan)

	expect_check(t, &plan, `["head", 1, 2]`, true)
	expect_check(t, &plan, `["head", 1, "extra"]`, false)
}

@(test)
test_duplicate_keys_and_budgets :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	plan := compile_root(t, &b, obj_node(&b, {{name = "a", node = int_n, required = true}}))
	defer check.plan_destroy(&plan)

	// `.Last` (default): last "a" is 42 -> valid!
	expect_check(t, &plan, `{"a": "bad", "a": 42}`, true, {dups = .Last})
	// A failure followed by a repeat of its key, or of an outer key, is taken back under `.Last`.
	expect_check(t, &plan, `{"a": "bad", "b": {"c": 1}, "a": 42}`, true, {dups = .Last})
	expect_check(t, &plan, `{"a": "bad", "b": {"c": 1, "c": 2}}`, false, {dups = .Last})
	expect_check(t, &plan, `{"a": "bad", "b": 1}`, false, {dups = .Last})
	// A text that does not parse past the first failure is a walk error, as when the check read to the end.
	r_cut := mock.check_text(`{"a": "bad", "b": `, &plan, &mock.FMT, {dups = .Last})
	testing.expect(t, r_cut.err.walk_err != nil, "expected the walk error past the first failure")
	check.result_destroy(&r_cut)
	// `.First`
	expect_check(t, &plan, `{"a": "bad", "a": 42}`, false, {dups = .First})
	expect_check(t, &plan, `{"a": 42, "a": "bad"}`, true, {dups = .First})
	// `.Refuse`: duplicate key anywhere (even in skipped extra member!) -> Duplicate_Key!
	expect_err_kind(t, &plan, `{"a": 1, "skip": {"x": 1, "x": 2}}`, .Duplicate_Key, &mock.FMT, {dups = .Refuse})

	// Depth budget exhaustion
	deep_b := strings.builder_make()
	defer strings.builder_destroy(&deep_b)
	for _ in 0 ..< 150 { strings.write_byte(&deep_b, '[') }
	strings.write_byte(&deep_b, '1')
	for _ in 0 ..< 150 { strings.write_byte(&deep_b, ']') }
	deep_src := strings.to_string(deep_b)

	// Schema accepting nested arrays recursively
	bd := mock.db_init()
	any_arr := mock.db_node(&bd, mock.make_node({.Array, .Integer}))
	bd.d.nodes[any_arr].array = mock.db_arr(&bd, rules.Array{items = any_arr})
	pd := compile_root(t, &bd, any_arr)
	defer check.plan_destroy(&pd)

	expect_verdict(t, &pd, deep_src, true, msg = "expected 150-level nested array to pass")
	expect_err_kind(t, &pd, deep_src, .Exceeded, &mock.FMT, {budget = {depth = 32}})
	expect_err_kind(t, &pd, deep_src, .Exceeded, &mock.FMT, {budget = {nodes = 10}})
	expect_err_kind(t, &pd, deep_src, .Exceeded, &mock.FMT, {budget = {steps = 5}})
}

// A failure inside an array is taken back by a later repeat of the key that holds the array.
@(test)
test_last_repeat_of_an_outer_key :: proc(t: ^testing.T) {
	util.deadline(t)
	plan := mock.ir_compile(t, `{"root":0,"uri":"",
"nodes":[{"k":"o","object":0,"resource":0},{"k":"a","array":0,"resource":0},{"k":"i","resource":0}],
"arrays":[{"items":2}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"s","node":1}]}],
"anchors":[],"names":[],"bases":[]}`)
	defer check.plan_destroy(&plan)
	expect_check(t, &plan, `{"s": ["x"], "s": [1]}`, true)
	expect_check(t, &plan, `{"s": [["x"], 2], "t": {"s": 1, "s": 2}}`, false)
	expect_check(t, &plan, `{"s": ["x"], "t": 1}`, false)
}

// A factored `oneOf` that every arm fails at its first member is taken back by a later repeat of that member.
@(test)
test_last_repeat_after_doomed_one_of :: proc(t: ^testing.T) {
	util.deadline(t)
	plan := mock.ir_compile(t, `{"root":0,"uri":"",
"nodes":[{"k":"o","one_of":[1,2],"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"o","object":1,"resource":0},
{"k":"s","enum":["a"],"has_enum":true,"resource":0},
{"k":"s","enum":["b"],"has_enum":true,"resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"t","node":3,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"t","node":4,"required":true}]}],
"anchors":[],"names":[],"bases":[]}`)
	defer check.plan_destroy(&plan)
	expect_check(t, &plan, `{"t": [], "x": [1, 2], "t": "a"}`, true)
	expect_check(t, &plan, `{"t": [], "x": {"y": 1, "y": 2}}`, false)
	expect_check(t, &plan, `{"t": [], "x": [1, 2]}`, false)
	expect_check(t, &plan, `{"t": "b"}`, true)
}

@(test)
test_concurrent_shared_plan :: proc(t: ^testing.T) {
	util.deadline(t)
	// Build a factored discriminated union plan and share it read-only across 4 concurrent worker threads!
	plan := make_discriminated_plan(t, "t", x_rules = {minimum = "0"}, y_rules = {pattern = "^[a-z]+$"})
	defer check.plan_destroy(&plan)

	Worker_Data :: struct {
		plan: ^check.Plan,
		ok:   bool,
	}
	worker :: proc(th: ^thread.Thread) {
		d := (^Worker_Data)(th.data)
		ok := true
		for i in 0 ..< 200 {
			r1 := mock.check_text(fmt.tprintf(`{{"t":"a","x":%d}}`, i), d.plan)
			if !r1.valid { ok = false }
			check.result_destroy(&r1)

			r2 := mock.check_text(`{"t":"b","y":"hello"}`, d.plan)
			if !r2.valid { ok = false }
			check.result_destroy(&r2)

			sink: check.Sink
			check.sink_init(&sink)
			r3 := mock.check_text(`{"t":"b","y":"BAD123"}`, d.plan, &mock.FMT, {}, &sink)
			if r3.valid || len(sink.entries) == 0 { ok = false }
			check.result_destroy(&r3)
			check.sink_destroy(&sink)
			free_all(context.temp_allocator)
		}
		d.ok = ok
	}

	N :: 4
	data: [N]Worker_Data
	threads: [N]^thread.Thread
	for i in 0 ..< N {
		data[i] = {plan = &plan}
		threads[i] = thread.create(worker)
		threads[i].data = &data[i]
		thread.start(threads[i])
	}
	for i in 0 ..< N {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expect(t, data[i].ok, "concurrent shared Plan worker failed")
	}
}

@(test)
test_decimal_cycles_formats_group_and_budget_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// Heap-allocated Decimal bounds freed immediately after `compile` (caught under ASan if dangling).
	{
		b := mock.db_init()
		min_s := strings.clone("0.5")
		max_s := strings.clone("5.5")
		mul_s := strings.clone("0.25")
		b.d.root = mock.db_node(&b, mock.make_node({.Number}, {minimum = min_s, maximum = max_s, multiple_of = mul_s}))
		plan, err := check.compile(&b.d)
		delete(min_s)
		delete(max_s)
		delete(mul_s)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)
		expect_check(t, &plan, `0.75`, true)
		expect_check(t, &plan, `0.25`, false)
		expect_check(t, &plan, `1.1`, false)
	}

	// Cyclic `$ref` through held `contains` and mutually recursive `anyOf`/`allOf`.
	{
		b := mock.db_init()
		root := mock.db_node(&b, mock.make_node({.Array}))
		ref_n := mock.db_node(&b, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = root})
		b.d.nodes[root].array = mock.db_arr(&b, rules.Array{items = rules.NONE, contains = ref_n})
		plan := compile_root(t, &b, root)
		defer check.plan_destroy(&plan)
		expect_check(t, &plan, `[1]`, false)
		expect_check(t, &plan, `[[1]]`, false)
	}
	{
		// Recursive `anyOf`: `string` OR `{next: $ref #}`
		b := mock.db_init()
		root := mock.db_node(&b, mock.make_node())
		str_n := mock.db_node(&b, mock.make_node({.String}))
		ref_n := mock.db_node(&b, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = root})
		obj_arm := obj_node(&b, {{name = "next", node = ref_n, required = true}})
		b.d.nodes[root].any_of = mock.db_ids(&b, str_n, obj_arm)
		plan := compile_root(t, &b, root)
		defer check.plan_destroy(&plan)
		expect_check(t, &plan, `"leaf"`, true)
		expect_check(t, &plan, `{"next": {"next": "ok"}}`, true)
		expect_check(t, &plan, `{"next": 42}`, false)
	}

	// Cyclic `$ref` + `unevaluatedProperties: false` must not drop evaluated properties.
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		root := mock.db_node(&b, mock.make_node({.Object}))
		ref_n := mock.db_node(&b, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = root})
		base := obj_node(&b, {{name = "val", node = int_n, required = true}, {name = "child", node = ref_n}})
		b.d.nodes[root].all_of = mock.db_ids(&b, base)
		b.d.nodes[root].unevaluated_properties = false_n
		plan := compile_root(t, &b, root)
		defer check.plan_destroy(&plan)
		expect_check(t, &plan, `{"val": 1, "child": {"val": 2}}`, true)
		expect_check(t, &plan, `{"val": 1, "extra": 9}`, false)
	}

	// `allOf` with conflicting asserted formats must enforce both.
	{
		b := mock.db_init()
		f1 := mock.db_node(&b, mock.make_node({.String}, {format = "email", assert_format = true}))
		f2 := mock.db_node(&b, mock.make_node({.String}, {format = "ipv4", assert_format = true}))
		root := mock.make_node({.String})
		root.all_of = mock.db_ids(&b, f1, f2)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)
		expect_check(t, &plan, `"alice@example.com"`, false)
		expect_check(t, &plan, `"192.168.0.1"`, false)
	}

	// `.Group` repeated sibling elements in `uniqueItems` and `const`.
	{
		b := mock.db_init()
		item_arr := mock.db_node(&b, mock.make_node({.Array}, {unique = true}))
		plan := compile_root(t, &b, obj_node(&b, {{name = "list", node = item_arr}}))
		defer check.plan_destroy(&plan)

		xdoc, xerr := mock.build_text(`{"x":"1","x":"2"}`, &mock.GROUP_FMT)
		testing.expect(t, xerr == nil)
		defer tape.destroy(&xdoc)
		cn := mock.make_node()
		cn.const_of = rules.Node_Ref{&xdoc, tape.ROOT}
		pc := compile_single(t, cn)
		defer check.plan_destroy(&pc)

		expect_verdict(t, &pc, `{"x":"1","x":"2"}`, true, &mock.GROUP_FMT, msg = "expected matching repeated names to pass const")
		expect_verdict(t, &pc, `{"x":"1","x":"9"}`, false, &mock.GROUP_FMT, msg = "expected a differing second repeated name to fail const")
		expect_verdict(t, &pc, `{"x":["1","2"]}`, true, msg = "expected the array spelling to equal the grouped names")
	}

	// Non-finite numbers and lax spellings through `Format.number`.
	{
		plan := compile_single(t, mock.make_node({.Number}, {minimum = "0", maximum = "2000"}))
		defer check.plan_destroy(&plan)
		expect_verdict(t, &plan, `NaN`, false)
		expect_verdict(t, &plan, `Infinity`, false)
		expect_verdict(t, &plan, `.5`, true)
		expect_verdict(t, &plan, `+1.5`, true)
	}
	{
		// Underscored float precision and NaN in a member
		b := mock.db_init()
		num_n := mock.db_node(&b, mock.make_node({.Number}, {minimum = "1000.25", maximum = "1000.25"}))
		plan := compile_root(t, &b, obj_node(&b, {{name = "v", node = num_n, required = true}}))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"v": 1_000.25}`, true)
		expect_check(t, &plan, `{"v": 1_000.26}`, false)
		expect_check(t, &plan, `{"v": NaN}`, false)
		expect_check(t, &plan, `{"v": 1000.25}`, true, format = &mock.BINARY_FMT)
		expect_check(t, &plan, `{"v": 1000.5}`, false, format = &mock.BINARY_FMT)
	}

	// `.Refuse` with a tight `Budget.memory` maps to `.Exceeded` (not `.Duplicate_Key`).
	{
		plan := compile_single(t, mock.make_node({.Array}))
		defer check.plan_destroy(&plan)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "[{")
		for i in 0 ..< 80 {
			if i > 0 { strings.write_byte(&sb, ',') }
			fmt.sbprintf(&sb, `"col_%d":1`, i)
		}
		strings.write_string(&sb, "}]")
		expect_err_kind(t, &plan, strings.to_string(sb), .Exceeded, &mock.NAMES_FMT, {dups = .Refuse, budget = {memory = 64}})
	}
}

@(test)
test_factored_refuse_unevaluated_dynamic_ref_and_annotation_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// Factored object under `dups = .Refuse` with `sink != nil`, plus early-doomed `err.kind == .No_Arm`.
	{
		plan := make_discriminated_plan(t, "k")
		testing.expect(t, plan.uses[0].factor != nil)
		defer check.plan_destroy(&plan)

		// Early-doomed factored failure records `.No_Arm` (not `.None`).
		expect_err_kind(t, &plan, `{"k": "unknown", "x": 1}`, .No_Arm)

		// Refusing_Checker + sink != nil on factored failure rereads cleanly without UAF/crash.
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		r_ref := mock.check_text(`{"k": "a", "x": "bad"}`, &plan, &mock.FMT, {dups = .Refuse}, &sink)
		defer check.result_destroy(&r_ref)
		testing.expect(t, !r_ref.valid)
		testing.expect(t, len(sink.entries) > 0)

		// Refusing_Checker + sink != nil with duplicate key inside factored object reports `.Duplicate_Key`.
		check.sink_clear(&sink)
		expect_err_kind(t, &plan, `{"k": "a", "x": 1, "x": 2}`, .Duplicate_Key, &mock.FMT, {dups = .Refuse}, &sink)
	}

	// Inner `unevaluatedProperties: false` must not leak sibling arm's `additionalProperties` `eval_all`.
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		str_n := mock.db_node(&b, mock.make_node({.String}))

		arm0 := mock.db_object(&b, {members = {{name = "a", node = int_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
		arm0.unevaluated_properties = false_n
		arm1 := obj_node(&b, {{name = "b", node = int_n, required = true}}, additional = str_n)

		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, arm0), arm1)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"a": 1}`, true)
		expect_check(t, &plan, `{"b": 2, "extra": "ok"}`, true)
		expect_check(t, &plan, `{"a": 1, "extra": "ok"}`, false)
	}

	// Sequential `.Expects` nested `instance_location` must preserve ancestor keys (`/user/age`, not `/age`).
	{
		b := mock.db_init()
		age_n := mock.db_node(&b, mock.make_node({.Integer}))
		user_n := obj_node(&b, {{name = "age", node = age_n, required = true}})
		plan := compile_root(t, &b, obj_node(&b, {{name = "user", node = user_n, required = true}}))
		defer check.plan_destroy(&plan)

		r := mock.check_text(`{"user": {"age": "not-an-int"}}`, &plan)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expect_value(t, r.err.instance_location, "/user/age")
	}

	// Sibling `unevaluatedProperties: false` and `unevaluatedItems: false` do not alias in `Evaluates` cache.
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		root := mock.db_object(&b, {members = {{name = "a", node = int_n}}, additional = rules.NONE, keys = rules.NONE}, kinds = {.Object, .Array})
		root.array = mock.db_arr(&b, rules.Array{prefix = {int_n}, items = rules.NONE})
		root.unevaluated_properties = false_n
		root.unevaluated_items = false_n
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"a": 1}`, true)
		expect_check(t, &plan, `{"a": 1, "b": 2}`, false)
		expect_check(t, &plan, `[1]`, true)
		expect_check(t, &plan, `[1, 2]`, false)
	}

	// `$ref` + `$dynamicRef` inside a factored arm preserves dynamic scope.
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		outer_res := mock.db_node(&b, mock.make_node({.Object}))
		outer_anchor := mock.db_node(&b, mock.make_node({.String}))
		inner_res := mock.db_node(&b, mock.make_node({.Object}))
		inner_anchor := mock.db_node(&b, mock.make_node({.Integer}))
		dyn_ref_n := mock.db_node(&b, mock.make_node())
		b.d.nodes[dyn_ref_n].dynamic_ref = inner_anchor
		b.d.nodes[outer_res].resource = outer_res
		b.d.nodes[outer_anchor].resource = outer_res
		b.d.nodes[inner_res].resource = inner_res
		b.d.nodes[inner_anchor].resource = inner_res
		b.d.nodes[dyn_ref_n].resource = inner_res
		b.d.nodes[inner_res].object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "k", node = const_str(&b, "a"), required = true},
				{name = "v", node = dyn_ref_n, required = true},
			},
			additional = false_n,
			keys = rules.NONE,
		})
		arm_b := obj_node(&b, {
			{name = "k", node = const_str(&b, "b"), required = true},
			{name = "v", node = mock.db_node(&b, mock.make_node({.Bool})), required = true},
		}, additional = false_n)
		ref_to_inner := mock.db_node(&b, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = inner_res, resource = outer_res})
		b.d.nodes[outer_res].any_of = mock.db_ids(&b, ref_to_inner, arm_b)
		append(&b.d.anchors,
			rules.Anchor{name = "val", resource = outer_res, node = outer_anchor},
			rules.Anchor{name = "val", resource = inner_res, node = inner_anchor},
		)
		plan := compile_root(t, &b, outer_res)
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"k": "a", "v": "hello"}`, true)
		expect_check(t, &plan, `{"k": "a", "v": 123}`, false)
		expect_check(t, &plan, `{"k": "b", "v": true}`, true)
	}

	// Mixed-type `enum` inside factored object accepts all types in the enum.
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		en := mock.make_node()
		en.enum_of = mock.db_vals(&b, "a", i64(1), true)
		en.has_enum = true
		arm0 := obj_node(&b, {{name = "v", node = mock.db_node(&b, en), required = true}}, additional = false_n)
		arm1 := obj_node(&b, {{name = "w", node = mock.db_node(&b, mock.make_node({.String})), required = true}}, additional = false_n)
		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, arm0, arm1)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"v": "a"}`, true)
		expect_check(t, &plan, `{"v": 1}`, true)
		expect_check(t, &plan, `{"v": true}`, true)
		expect_check(t, &plan, `{"v": 2}`, false)
	}

	// `Budget.memory` enforced on `Sink` and `first_arena`.
	{
		plan := compile_single(t, mock.make_node({.Integer}))
		defer check.plan_destroy(&plan)
		expect_err_kind(t, &plan, `"bad"`, .Exceeded, &mock.FMT, {budget = {memory = 16}})
	}

	// `check_document` refuses partial documents cleanly.
	{
		plan := compile_single(t, mock.make_node({.Integer}))
		defer check.plan_destroy(&plan)

		doc, derr := mock.build_text(`1`)
		testing.expect(t, derr == nil)
		defer tape.destroy(&doc)
		part := tape.Partial{}
		doc.partial = &part
		defer { doc.partial = nil }
		r := check.check_document(&doc, &plan)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expect_value(t, r.err.kind, check.Error_Kind.Unsupported)
	}

	// `oneOf` matching 2 arms & `contains` failing `minContains` must not export annotations.
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		c_arm := arr_node(&b, contains = int_n, evaluates_contains = true, min_contains = u64(2))
		root := mock.make_node({.Array})
		root.any_of = mock.db_ids(&b, c_arm, mock.db_node(&b, mock.make_node({.Array})))
		root.unevaluated_items = false_n
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `[1, 2]`, true)
		expect_check(t, &plan, `[1]`, false)
	}
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		a1 := obj_node(&b, {{name = "x", node = int_n}})
		a2 := obj_node(&b, {{name = "x", node = int_n}})
		one_n := mock.make_node({.Object})
		one_n.one_of = mock.db_ids(&b, a1, a2)

		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, one_n), mock.db_node(&b, mock.make_node({.Object})))
		root.unevaluated_properties = false_n
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"x": 1}`, false)
	}
}

@(test)
test_skip_held_nested_factored_group_and_disjoint_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Container `.Skip` + `.End` lockstep (`twitter` / `citm`): trivial array & trivial object before required siblings!
	{
		b := mock.db_init()
		arr_n := mock.db_node(&b, mock.make_node({.Array}))
		obj_n := mock.db_node(&b, mock.make_node({.Object}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		plan := compile_root(t, &b, obj_node(&b, {
			{name = "areas", node = arr_n, required = true},
			{name = "meta", node = obj_n, required = true},
			{name = "urls", node = arr_n, required = true},
			{name = "title", node = str_n, required = true},
		}))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"areas": [1, 2], "meta": {"a": 1}, "urls": [], "title": "ok"}`, true)
		expect_check(t, &plan, `{"title": "ok", "urls": ["x"], "meta": {}, "areas": []}`, true)
		expect_check(t, &plan, `{"areas": [1], "meta": {}, "title": "missing urls"}`, false)
	}

	// 2. `Held_Capture` inside `.Expects` object whose inner keys match outer expected key (`ui5-manifest` crash)!
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		inner_arr := arr_node(&b, items = str_n)
		inner_obj := obj_node(&b, {{name = "b", node = int_n, required = true}})
		held_a := mock.make_node()
		held_a.any_of = mock.db_ids(&b, inner_arr, inner_obj)
		held_a.not = mock.db_node(&b, mock.make_node({.Null}))
		a_idx := mock.db_node(&b, held_a)

		plan := compile_root(t, &b, obj_node(&b, {
			{name = "a", node = a_idx, required = true},
			{name = "b", node = str_n, required = true},
		}))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"a": {"b": 42}, "b": "outer"}`, true)
		expect_check(t, &plan, `{"a": {"b": "bad"}, "b": "outer"}`, false)
	}

	// 3. Speculative `is_choice` container inside a factored object failing must NOT abort sibling arms!
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		sub_int := obj_node(&b, {{name = "v", node = int_n, required = true}})
		arm0 := obj_node(&b, {{name = "cfg", node = sub_int, required = true}})
		arm1 := obj_node(&b, {{name = "alt", node = str_n, required = true}})
		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, arm0, arm1)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"cfg": {"v": "not-an-int"}, "alt": "ok"}`, true)
		expect_check(t, &plan, `{"cfg": {"v": 7}}`, true)
		expect_check(t, &plan, `{"cfg": {"v": "bad"}}`, false)
	}

	// 4. Nested factored object inside `subcheck_node` must NOT clobber outer `factored[0]` (`cmake-presets` / `openapi`)!
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		ia0 := obj_node(&b, {{name = "x", node = int_n, required = true}})
		ia1 := obj_node(&b, {{name = "y", node = str_n, required = true}})
		inner_fac := mock.make_node({.Object})
		inner_fac.any_of = mock.db_ids(&b, ia0, ia1)
		inner_idx := mock.db_node(&b, inner_fac)

		oa0 := obj_node(&b, {{name = "nest", node = inner_idx, required = true}, {name = "tag", node = str_n, required = true}})
		oa1 := obj_node(&b, {{name = "nest", node = mock.db_node(&b, mock.make_node({.Object})), required = true}, {name = "num", node = int_n, required = true}})
		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, oa0, oa1)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"nest": {"x": 1}, "tag": "ok"}`, true)
		expect_check(t, &plan, `{"nest": {"y": "hi"}, "tag": "ok"}`, true)
		expect_check(t, &plan, `{"nest": {"z": true}, "num": 5}`, true)
		expect_check(t, &plan, `{"nest": {"z": true}, "tag": "fail"}`, false)
	}

	// 5. Inner `unevaluatedProperties: false` closing part must preserve `max_members = max(u64)` (`openapi` verdict)!
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		p1 := obj_node(&b, {{name = "a", node = str_n}})
		p2 := obj_node(&b, {{name = "b", node = str_n}})
		inner := mock.make_node({.Object})
		inner.all_of = mock.db_ids(&b, p1, p2)
		inner.unevaluated_properties = false_n

		alt := obj_node(&b, {{name = "c", node = str_n, required = true}})
		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, inner), alt)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"a": "x", "b": "y"}`, true)
		expect_check(t, &plan, `{"a": "x", "extra": "z"}`, false)
	}

	// 6. `.Group` sibling array grouping (both contiguous and non-contiguous repeated tags, stream + doc, verdict + errors)!
	{
		b := mock.db_init()
		digit_str := mock.db_node(&b, mock.make_node({.String}, {pattern = "^[0-9]+$"}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		item_arr := arr_node(&b, items = digit_str, r = {min_items = 2})
		inner_obj := obj_node(&b, {{name = "a", node = item_arr, required = true}, {name = "b", node = str_n}})
		plan := compile_root(t, &b, wrap_r(&b, inner_obj))
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"a":"1","a":"2","b":"hi"}}`, true)
		expect_group(t, &plan, `{"r":{"a":"1","b":"hi","a":"2"}}`, true)
		expect_group(t, &plan, `{"r":{"a":"1","b":"hi"}}`, false)
		expect_group(t, &plan, `{"r":{"a":"1","b":"hi","a":"bad"}}`, false)
	}

	// 7. Disjoint-kind `oneOf` container/scalar redirect parity (`pulumi` `runtime`/`config`)!
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 1}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		obj_arm := obj_node(&b, {{name = "name", node = str_n, required = true}}, additional = mock.db_node(&b, mock.make_node({})))
		arr_arm := arr_node(&b, items = int_n)
		one := mock.make_node()
		one.one_of = mock.db_ids(&b, str_n, obj_arm, arr_arm)
		plan := compile_root(t, &b, mock.db_node(&b, one))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `"go"`, true)
		expect_check(t, &plan, `""`, false)
		expect_check(t, &plan, `{"name": "nodejs"}`, true)
		expect_check(t, &plan, `{"name": "nodejs", "extra": 1}`, false)
		expect_check(t, &plan, `[1, 2, 3]`, true)
		expect_check(t, &plan, `[1, "bad"]`, false)
		expect_check(t, &plan, `true`, false)
	}
}

@(test)
test_group_deep_factored_verdict_loc_and_fatal_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Repeated unnamed names under `.Group` must never silently return `valid = true`.
	{
		b := mock.db_init()
		digit_str := mock.db_node(&b, mock.make_node({.String}, {pattern = "^[0-9]+$"}))
		inner := obj_node(&b, additional = digit_str)
		plan := compile_root(t, &b, wrap_r(&b, inner))
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"x":"123"}}`, true)
		expect_group(t, &plan, `{"r":{"x":"bad"}}`, false)
		expect_group(t, &plan, `{"r":{"x":"1","x":"bad"}}`, false)
		expect_group(t, &plan, `{"r":{"x":"1","x":"2"}}`, false)
	}
	{
		// Missing `required` field after repeated unnamed `<x>` must FAIL!
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		inner := obj_node(&b, {{name = "req", node = str_n, required = true}}, additional = str_n)
		plan := compile_root(t, &b, wrap_r(&b, inner))
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"x":"1","x":"2"}}`, false)
	}

	// 2. Deep nested factored objects (`h.nf > INLINE_FACTORED == 4`) growing `h.pool.factored` across `subcheck_node`.
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		str_n := mock.db_node(&b, mock.make_node({.String}))

		l0_a := obj_node(&b, {{name = "x", node = int_n, required = true}})
		l0_b := obj_node(&b, {{name = "y", node = str_n, required = true}})
		l0 := mock.make_node({.Object})
		l0.any_of = mock.db_ids(&b, l0_a, l0_b)
		cur := mock.db_node(&b, l0)

		for _ in 1 ..= 6 {
			alt_obj := obj_node(&b, {{name = "z", node = int_n, required = true}})
			a0 := obj_node(&b, {{name = "n", node = cur, required = true}, {name = "k", node = int_n, required = true}})
			a1 := obj_node(&b, {{name = "n", node = alt_obj, required = true}, {name = "m", node = int_n, required = true}})
			fac := mock.make_node({.Object})
			fac.any_of = mock.db_ids(&b, a0, a1)
			cur = mock.db_node(&b, fac)
		}
		plan := compile_root(t, &b, cur)
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"x":42}}}}}}}`, true)
		expect_check(t, &plan, `{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"x":"bad"}}}}}}}`, false)
	}

	// 3. `verdict_rec` and `obj_arm`/`arr_arm` preserve `Result.err` locations when `sink == nil`.
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		age_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "18"}))
		port_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "1"}))

		user_n := mock.make_node({.Object})
		user_n.all_of = mock.db_ids(&b,
			obj_node(&b, {{name = "name", node = str_n, required = true}}),
			obj_node(&b, {{name = "age", node = age_n}}),
		)

		cfg_n := mock.make_node()
		cfg_n.one_of = mock.db_ids(&b, str_n, obj_node(&b, {{name = "host", node = str_n, required = true}, {name = "port", node = port_n}}))

		tags_n := mock.make_node()
		tags_n.one_of = mock.db_ids(&b, str_n, arr_node(&b, items = port_n, r = {min_items = 1}))

		plan := compile_root(t, &b, obj_node(&b, {
			{name = "user", node = mock.db_node(&b, user_n)},
			{name = "cfg", node = mock.db_node(&b, cfg_n)},
			{name = "tags", node = mock.db_node(&b, tags_n)},
		}))
		defer check.plan_destroy(&plan)

		expect_err_loc(t, &plan, `{"user": {}}`, "/user", "/properties/user/")
		expect_err_loc(t, &plan, `{"user": {"name": "Ada", "age": 5}}`, "/user/age", "/properties/user/")
		expect_err_loc(t, &plan, `{"cfg": {}}`, "/cfg", "/properties/cfg/")
		expect_err_loc(t, &plan, `{"cfg": {"host": "localhost", "port": 0}}`, "/cfg/port", "/properties/cfg/")
		expect_err_loc(t, &plan, `{"tags": []}`, "/tags", "/properties/tags/")
		expect_err_loc(t, &plan, `{"tags": [0]}`, "/tags/0", "/properties/tags/")
	}
	{
		// 3b. `obj_arm` pointing to a still-`.Held` arm (`not: {required: ["b"]}`) and to a `.Factored` arm.
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))

		not_b := obj_node(&b, {{name = "b", node = mock.db_node(&b, mock.make_node()), required = true}})
		user_obj := mock.db_object(&b, {members = {{name = "a", node = int_n}}, additional = rules.NONE, keys = rules.NONE})
		user_obj.not = not_b
		user_n := mock.make_node()
		user_n.one_of = mock.db_ids(&b, str_n, mock.db_node(&b, user_obj))

		fac_obj := mock.make_node({.Object})
		fac_obj.any_of = mock.db_ids(&b,
			obj_node(&b, {{name = "x", node = int_n, required = true}}),
			obj_node(&b, {{name = "y", node = str_n, required = true}}),
		)
		fac_n := mock.make_node()
		fac_n.one_of = mock.db_ids(&b, str_n, mock.db_node(&b, fac_obj))

		plan := compile_root(t, &b, obj_node(&b, {
			{name = "user", node = mock.db_node(&b, user_n)},
			{name = "fac", node = mock.db_node(&b, fac_n)},
		}))
		defer check.plan_destroy(&plan)

		expect_err_loc(t, &plan, `{"user": {"a": 1, "b": 2}}`, "/user", "/properties/user", inst_prefix = true)
		expect_err_loc(t, &plan, `{"user": {"a": "bad"}}`, "/user", "/properties/user", inst_prefix = true)
		expect_err_loc(t, &plan, `{"fac": {}}`, "/fac", "/properties/fac")
		expect_err_loc(t, &plan, `{"fac": {"x": "bad", "y": 99}}`, "/fac", "/properties/fac")
	}

	// 4. `.Group` with `.Held` array schemas, multi-kind `{type: ["array", "string"]}`, `.Factored` objects, and `minProperties`/`maxProperties`.
	{
		// 4a. `.Held` array schema
		b := mock.db_init()
		digit_str := mock.db_node(&b, mock.make_node({.String}, {pattern = "^[0-9]+$"}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		p1 := mock.db_node(&b, mock.make_node({.Array}, {min_items = 2}))
		p2 := arr_node(&b, items = digit_str)
		held_arr := mock.make_node({.Array})
		held_arr.all_of = mock.db_ids(&b, p1, p2)
		inner := obj_node(&b, {{name = "a", node = mock.db_node(&b, held_arr), required = true}, {name = "b", node = str_n}})
		plan := compile_root(t, &b, wrap_r(&b, inner))
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"a":"1","a":"2"}}`, true)
		expect_group(t, &plan, `{"r":{"a":"1","b":"ok","a":"2"}}`, true)
		expect_group(t, &plan, `{"r":{"a":"1"}}`, false)
		expect_group(t, &plan, `{"r":{"a":"1","a":"bad"}}`, false)
	}
	{
		// 4b. Multi-kind `{type: ["array", "string"]}` + `items: {pattern: "^[0-9]+$"}`
		b := mock.db_init()
		digit_str := mock.db_node(&b, mock.make_node({.String}, {pattern = "^[0-9]+$"}))
		multi := arr_node(&b, items = digit_str, kinds = {.Array, .String})
		plan := compile_root(t, &b, wrap_r(&b, obj_node(&b, {{name = "a", node = multi, required = true}})))
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"a":"hello"}}`, true)
		expect_group(t, &plan, `{"r":{"a":"1","a":"2"}}`, true)
		expect_group(t, &plan, `{"r":{"a":"1","a":"bad"}}`, false)
	}
	{
		// 4c. `.Factored` object under `.Group` with repeated sibling array member!
		b := mock.db_init()
		digit_str := mock.db_node(&b, mock.make_node({.String}, {pattern = "^[0-9]+$"}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		arr_n := arr_node(&b, items = digit_str, r = {min_items = 2})
		fac := mock.make_node({.Object})
		fac.any_of = mock.db_ids(&b,
			obj_node(&b, {{name = "a", node = arr_n, required = true}}),
			obj_node(&b, {{name = "b", node = str_n, required = true}}),
		)
		plan := compile_root(t, &b, wrap_r(&b, mock.db_node(&b, fac)))
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"a":"1","a":"2"}}`, true)
		expect_group(t, &plan, `{"r":{"a":"1","a":"bad"}}`, false)
		expect_group(t, &plan, `{"r":{"b":"hi"}}`, true)
	}
	{
		// 4d. `minProperties`/`maxProperties` counts distinct names (NOT repeated sibling count)!
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		arr_n := arr_node(&b, items = str_n)
		inner := obj_node(&b, additional = arr_n, r = {min_members = 1, max_members = u64(1)})
		plan := compile_root(t, &b, wrap_r(&b, inner))
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"x":"1","x":"2"}}`, true)
		expect_group(t, &plan, `{"r":{"x":"1","y":"2"}}`, false)
	}
	{
		// 4e. Named unconstrained member (`collects_markup == false`) with `minProperties: 2`:
		// repeated `<x>` must NOT inflate `f.count` to 2!
		b := mock.db_init()
		any_n := mock.db_node(&b, mock.make_node())
		inner := obj_node(&b, {{name = "x", node = any_n}, {name = "y", node = any_n}}, r = {min_members = 2})
		plan := compile_root(t, &b, wrap_r(&b, inner))
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"x":"1","x":"2"}}`, false)
		expect_group(t, &plan, `{"r":{"x":"1","y":"2"}}`, true)
	}

	// 5. `scalar_passes_leaf` returns `false` when `h.fatal != .None` (no bogus `.Not_Allowed` in `sink.entries`).
	{
		b := mock.db_init()
		pat_n := mock.db_node(&b, mock.make_node({.String}, {pattern = "^(a+)\\1+b$"}))
		root := mock.make_node()
		root.not = pat_n
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		expect_err_kind(t, &plan, `"aaaaaaaaaaaaaaaaaaaaaaaa!"`, .Exceeded, &mock.FMT, {budget = {steps = 5}}, &sink)
		testing.expect_value(t, len(sink.entries), 0)
	}
}

@(test)
test_const_enum_group_held_parity_and_wide_factored_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Combined `const` + `enum` with container operands: `{const: {"a": 1}, enum: [{"a": 1}, {"b": 2}]}`.
	{
		b := mock.db_init()
		obj_a := [1]rules.Member_Value{{key = "a", value = i64(1)}}
		obj_b := [1]rules.Member_Value{{key = "b", value = i64(2)}}
		root := mock.make_node()
		root.const_of = rules.Value(obj_a[:])
		root.has_enum = true
		root.enum_of = mock.db_vals(&b, rules.Value(obj_a[:]), rules.Value(obj_b[:]))
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"a": 1}`, true)
		expect_check(t, &plan, `{"b": 2}`, false)
		expect_check(t, &plan, `{"a": 2}`, false)
	}

	// 2. `.Group` synthetic array builder preserves `facts` & `present` (attributes/namespaces on grouped elements).
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 1}))
		item_idx := obj_node(&b, {{name = "v", node = str_n, required = true}})
		arr_n := arr_node(&b, items = item_idx, contains = item_idx, r = {min_items = 2, unique = true})
		plan := compile_root(t, &b, wrap_r(&b, obj_node(&b, {{name = "item", node = arr_n, required = true}})))
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"item":{"v":"alpha"},"item":{"v":"beta"}}}`, true)
		expect_group(t, &plan, `{"r":{"item":{"v":"same"},"item":{"v":"same"}}}`, false)
		expect_group(t, &plan, `{"r":{"item":{"v":"ok"},"item":{"v":""}}}`, false)
	}

	// 3. Verdict (`sink == nil`) vs Error (`sink != nil`) parity on deterministic `.Held` `Apply` subchecks.
	{
		// 3a. `if`/`then`/`else` deterministic body subcheck (scalar -> non-factored `.Held`)
		{
			b := mock.db_init()
			test_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "0"}))
			then_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "10"}))
			else_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 4}))
			root := mock.make_node()
			root.cond = {test = test_n, then = then_n, other = else_n}
			plan := compile_root(t, &b, mock.db_node(&b, root))
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `15`, true)
			expect_check(t, &plan, `"abcd"`, true)
			expect_verdict_error_parity(t, &plan, `3`, .Below_Minimum, "minimum", "")
			expect_verdict_error_parity(t, &plan, `"ab"`, .Too_Short, "minLength", "")
		}

		// 3b. `dependentSchemas` deterministic subcheck (non-factored: combined with held `propertyNames`)
		{
			b := mock.db_init()
			str_min := mock.db_node(&b, mock.make_node({.String}, {min_length = 4}))
			dep_obj := obj_node(&b, {{name = "b", node = str_min, required = true}})
			pn := mock.make_node({.String})
			pn.not = mock.db_node(&b, mock.make_node({.String}, {pattern = "^_forbidden$"}))
			plan := compile_root(t, &b, obj_node(&b, dependents = {{name = "a", node = dep_obj}}, keys = mock.db_node(&b, pn)))
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `{"a": 1, "b": "abcd"}`, true)
			expect_verdict_error_parity(t, &plan, `{"a": 1, "b": "xy"}`, .Too_Short, "minLength", "/b")
		}

		// 3c. `patternProperties` (>4 patterns -> non-factored `.Patterns`) deterministic subcheck
		{
			b := mock.db_init()
			num_max := mock.db_node(&b, mock.make_node({.Integer}, {maximum = "5"}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			plan := compile_root(t, &b, obj_node(&b, patterns = {
				{expression = "^n_", node = num_max},
				{expression = "^a_", node = str_n},
				{expression = "^b_", node = str_n},
				{expression = "^c_", node = str_n},
				{expression = "^d_", node = str_n},
			}))
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `{"n_1": 3, "a_1": "ok"}`, true)
			expect_verdict_error_parity(t, &plan, `{"n_1": 9}`, .Above_Maximum, "maximum", "/n_1")
		}

		// 3d. `unevaluatedProperties` & `unevaluatedItems` deterministic subchecks
		{
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_min := mock.db_node(&b, mock.make_node({.String}, {min_length = 3}))
			root := mock.db_object(&b, {members = {{name = "ok", node = int_n}}, additional = rules.NONE, keys = rules.NONE})
			root.unevaluated_properties = str_min
			plan := compile_root(t, &b, mock.db_node(&b, root))
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `{"ok": 1, "extra": "abc"}`, true)
			expect_verdict_error_parity(t, &plan, `{"ok": 1, "extra": "x"}`, .Too_Short, "minLength", "/extra")
		}
		{
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_min := mock.db_node(&b, mock.make_node({.String}, {min_length = 3}))
			root := mock.make_node({.Array})
			root.array = mock.db_arr(&b, rules.Array{prefix = {int_n}, items = rules.NONE})
			root.unevaluated_items = str_min
			plan := compile_root(t, &b, mock.db_node(&b, root))
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `[1, "abc"]`, true)
			expect_verdict_error_parity(t, &plan, `[1, "a"]`, .Too_Short, "minLength", "/1")
		}

		// 3e. Held `propertyNames` (with `not`) deterministic subcheck
		{
			b := mock.db_init()
			pn := mock.make_node({.String})
			pn.not = mock.db_node(&b, mock.make_node({.String}, {pattern = "^bad"}))
			plan := compile_root(t, &b, obj_node(&b, keys = mock.db_node(&b, pn)))
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `{"good": 1}`, true)
			expect_verdict_error_parity(t, &plan, `{"bad_key": 1}`, .Not_Allowed, "not", "")
		}

		// 3f. Non-conjoined `allOf` + `$ref` deterministic subchecks (array with `uniqueItems` prevents conjoining)
		{
			b := mock.db_init()
			int_min := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "5"}))
			ref_idx := arr_node(&b, items = int_min)
			root := mock.make_node({.Array}, {unique = true})
			root.ref = ref_idx
			plan := compile_root(t, &b, mock.db_node(&b, root))
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `[5, 6]`, true)
			expect_verdict_error_parity(t, &plan, `[5, 2]`, .Below_Minimum, "minimum", "/1")
		}
	}

	// 4. Wide (>64 members) factored objects in a long array reuse pooled `seen_wide` without linear growth.
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		m1 := make([]rules.Member, 70)
		m2 := make([]rules.Member, 70)
		names := make([]string, 70)
		defer {
			for nm in names { delete(nm) }
			delete(names)
			delete(m1)
			delete(m2)
		}
		for i in 0 ..< 70 {
			nb := strings.builder_make()
			strings.write_string(&nb, "k")
			strings.write_int(&nb, i)
			names[i] = strings.to_string(nb)
			m1[i] = {name = names[i], node = int_n, required = i == 0}
			m2[i] = {name = names[i], node = str_n, required = i == 0}
		}
		elem := mock.make_node({.Object})
		elem.any_of = mock.db_ids(&b, obj_node(&b, m1), obj_node(&b, m2))
		plan := compile_root(t, &b, arr_node(&b, items = mock.db_node(&b, elem)))
		defer check.plan_destroy(&plan)

		jb := strings.builder_make()
		defer strings.builder_destroy(&jb)
		strings.write_byte(&jb, '[')
		for i in 0 ..< 200 {
			if i > 0 { strings.write_byte(&jb, ',') }
			strings.write_string(&jb, `{"k0":1,"k69":2}` if i % 2 == 0 else `{"k0":"a","k69":"b"}`)
		}
		strings.write_byte(&jb, ']')
		expect_verdict(t, &plan, strings.to_string(jb), true, &mock.FMT, {budget = {memory = 64 * 1024}}, "wide factored array failed")
	}
}

// `COLD_MEMBERS` string members, member `mI` with a pattern of its own, beside a `patternProperties` pattern, so the
// automata the checks build take more than the plan's arena holds after the compile.
@(private = "file")
COLD_MEMBERS :: 48

@(private = "file")
cold_patterns_ir :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"root":0,"uri":"","nodes":[{"k":"o","object":0,"resource":0},{"k":"i","resource":0}`)
	for i in 0 ..< COLD_MEMBERS { fmt.sbprintf(&b, `,{{"k":"s","pattern":"^(ab|cd|ef|gh){{%d}}[0-9]{{2,5}}$","resource":0}}`, 1 + i % 6) }
	strings.write_string(&b, `],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[`)
	for i in 0 ..< COLD_MEMBERS { fmt.sbprintf(&b, `%s{{"name":"m%d","node":%d}}`, "," if i > 0 else "", i, 2 + i) }
	strings.write_string(&b, `],"patterns":[["^x[0-9]+$",1]]}],"anchors":[],"names":[],"bases":[]}`)
	return strings.to_string(b)
}

@(private = "file")
Cold_Run :: struct {
	plan:    ^check.Plan,
	start:   ^sync.Barrier,
	inputs:  [3]string,
	correct: bool,
}

@(private = "file")
cold_checks :: proc(run: ^Cold_Run) {
	sync.barrier_wait(run.start)
	run.correct = true
	for _ in 0 ..< 20 {
		for text, i in run.inputs {
			r := mock.check_text(text, run.plan)
			run.correct &&= r.valid == (i == 0)
			check.result_destroy(&r)
		}
	}
}

// Threads that start checking together on a plan whose patterns no check has searched with get one plan's answers,
// and the plan builds each pattern's automaton once: its allocator gives the many threads what it gives one.
@(test)
test_cold_patterns_build_once_across_threads :: proc(t: ^testing.T) {
	util.deadline(t)
	ir := cold_patterns_ir()
	defer delete(ir)
	valid, wrong := strings.builder_make(), strings.builder_make()
	defer strings.builder_destroy(&valid)
	defer strings.builder_destroy(&wrong)
	strings.write_string(&valid, `{"x1":1`)
	strings.write_string(&wrong, `{"x1":1`)
	for i in 0 ..< COLD_MEMBERS {
		fmt.sbprintf(&valid, `,"m%d":"%s12"`, i, strings.repeat("ab", 1 + i % 6, context.temp_allocator))
		fmt.sbprintf(&wrong, `,"m%d":"%s"`, i, "ab1" if i == COLD_MEMBERS - 1 else strings.repeat("cd", 1 + i % 6, context.temp_allocator))
	}
	strings.write_byte(&valid, '}')
	strings.write_byte(&wrong, '}')
	N :: 8
	taken: [2]i64
	for threads, k in ([2]int{1, N}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		l, loaded := mock.load_ir(ir)
		testing.expect(t, loaded)
		defer mock.loaded_destroy(&l)
		plan, err := check.compile(&l.d, mem.tracking_allocator(&track))
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)
		compiled := track.total_memory_allocated
		start: sync.Barrier
		sync.barrier_init(&start, threads)
		runs: [N]Cold_Run
		workers: [N]^thread.Thread
		for i in 0 ..< threads {
			runs[i] = {plan = &plan, start = &start, inputs = {strings.to_string(valid), strings.to_string(wrong), `{"x1":"1"}`}}
			workers[i] = thread.create_and_start_with_data(&runs[i], proc(data: rawptr) { cold_checks((^Cold_Run)(data)) })
		}
		for i in 0 ..< threads {
			thread.join(workers[i])
			thread.destroy(workers[i])
			testing.expectf(t, runs[i].correct, "%d threads: thread %d got a wrong answer", threads, i)
		}
		taken[k] = track.total_memory_allocated - compiled
	}
	testing.expectf(t, taken[0] > 0 && taken[1] == taken[0], "the plan's allocator gave %d bytes to one thread and %d to %d", taken[0], taken[1], N)
}

// `probe_repeats` re-walking an open `.Last` object after an early failure must not double-count `nodes_seen`
// and falsely trip `opts.budget.nodes`.
@(test)
test_probe_repeats_does_not_double_count_nodes :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	plan := compile_root(t, &b, obj_node(&b, {{name = "a", node = int_n}, {name = "b", node = int_n}}))
	defer check.plan_destroy(&plan)

	// Input has 5 tokens excluding `.End`: `{`, `"a"`, `"bad"`, `"b"`, `1`.
	expect_err_kind(t, &plan, `{"a":"bad","b":1}`, .Wrong_Kind, opts = {dups = .Last, budget = {nodes = 5}})
}

// Factored discriminator tables must match unfactored `resolve_plain_token` on `.Plain` scalars:
// `oneOf` over `{k: const "1"}` and `{k: const 1}` rejects `.Plain` `"1"` (2 arms match).
@(test)
test_factored_plain_scalar_discriminator_parity :: proc(t: ^testing.T) {
	util.deadline(t)
	make_plain_doc :: proc(t: ^testing.T, json_text: string) -> tape.Document {
		doc, err := mock.build_text(json_text)
		testing.expect_value(t, err, tape.Error{})
		for &n in doc.nodes {
			if n.role == .Value && (n.kind == .Number || n.kind == .True || n.kind == .False || n.kind == .Null) {
				n.kind = .Plain
			}
		}
		return doc
	}
	build_k_one_of :: proc(t: ^testing.T, b: ^mock.Desc_Builder, n0, n1: rules.Node_Index) -> check.Plan {
		root := mock.make_node({.Object})
		root.one_of = mock.db_ids(b,
			single_member_obj(b, "k", n0, required = true),
			single_member_obj(b, "k", n1, required = true),
		)
		return compile_root(t, b, mock.db_node(b, root))
	}

	// `oneOf` over `{k: const "1"}` and `{k: const 1}` -> both arms accept `.Plain` `"1"`, so `oneOf` rejects.
	{
		b := mock.db_init()
		c_str := mock.make_node(rules.EVERY_KIND); c_str.const_of = rules.Value("1")
		c_num := mock.make_node(rules.EVERY_KIND); c_num.const_of = rules.Value(i64(1))
		plan := build_k_one_of(t, &b, mock.db_node(&b, c_str), mock.db_node(&b, c_num))
		defer check.plan_destroy(&plan)

		doc_one := make_plain_doc(t, `{"k":1}`)
		defer tape.destroy(&doc_one)
		expect_doc_valid(t, &doc_one, &plan, false)

		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		r_sink := check.check_document(&doc_one, &plan, {arm_errors = true}, &sink)
		defer check.result_destroy(&r_sink)
		testing.expect(t, !r_sink.valid)
		testing.expect(t, len(sink.entries) > 0)
	}

	// `oneOf` over `{k: enum ["1", 2]}` and `{k: const 3}` -> `resolve_plain_token` resolves `.Plain` `"1"` as `.Number`
	// (because arm 0 accepts numbers), which is not in `["1", 2]`, so neither arm matches.
	{
		b := mock.db_init()
		en := mock.make_node(rules.EVERY_KIND)
		en.has_enum = true
		en.enum_of = mock.db_vals(&b, rules.Value("1"), rules.Value(i64(2)))
		c3 := mock.make_node(rules.EVERY_KIND); c3.const_of = rules.Value(i64(3))
		plan := build_k_one_of(t, &b, mock.db_node(&b, en), mock.db_node(&b, c3))
		defer check.plan_destroy(&plan)

		doc_one := make_plain_doc(t, `{"k":1}`)
		defer tape.destroy(&doc_one)
		expect_doc_valid(t, &doc_one, &plan, false)

		doc_two := make_plain_doc(t, `{"k":2}`)
		defer tape.destroy(&doc_two)
		expect_doc_valid(t, &doc_two, &plan, true)
	}
}

@(test)
test_false_subschemas_report_not_allowed_at_keyword_path :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. additionalProperties: false (both scalar and container extra values)
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		false_n := mock.db_node(&b, mock.make_node({}))
		plan := compile_root(t, &b, obj_node(&b, members = {{name = "a", node = int_n}}, additional = false_n))
		defer check.plan_destroy(&plan)

		for input in ([?]string{`{"a": 1, "extra": 2}`, `{"a": 1, "extra": {"nested": 1}}`}) {
			expect_verdict_error_parity(t, &plan, input, .Not_Allowed, "false", "/extra")
			s: check.Sink
			check.sink_init(&s)
			defer check.sink_destroy(&s)
			r := mock.check_text(input, &plan, &mock.FMT, {}, &s)
			defer check.result_destroy(&r)
			testing.expect_value(t, len(s.entries), 1)
			if len(s.entries) == 1 {
				testing.expect_value(t, s.entries[0].kind, check.Error_Kind.Not_Allowed)
				testing.expect_value(t, s.entries[0].keyword, "false")
				testing.expect_value(t, s.entries[0].keyword_location, "/additionalProperties")
				testing.expect_value(t, s.entries[0].instance_location, "/extra")
			}
		}
	}

	// 2. items: false after prefixItems
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		false_n := mock.db_node(&b, mock.make_node({}))
		plan := compile_root(t, &b, arr_node(&b, items = false_n, prefix = {int_n}))
		defer check.plan_destroy(&plan)

		for input in ([?]string{`[1, 2]`, `[1, [2]]`}) {
			expect_verdict_error_parity(t, &plan, input, .Not_Allowed, "false", "/1")
			s: check.Sink
			check.sink_init(&s)
			defer check.sink_destroy(&s)
			r := mock.check_text(input, &plan, &mock.FMT, {}, &s)
			defer check.result_destroy(&r)
			testing.expect_value(t, len(s.entries), 1)
			if len(s.entries) == 1 {
				testing.expect_value(t, s.entries[0].kind, check.Error_Kind.Not_Allowed)
				testing.expect_value(t, s.entries[0].keyword, "false")
				testing.expect_value(t, s.entries[0].keyword_location, "/items")
				testing.expect_value(t, s.entries[0].instance_location, "/1")
			}
		}
	}

	// 3. unevaluatedProperties: false (both factored and unfactored paths)
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		false_n := mock.db_node(&b, mock.make_node({}))
		part := obj_node(&b, members = {{name = "a", node = int_n}})
		root := mock.make_node({.Object})
		root.all_of = mock.db_ids(&b, part)
		root.unevaluated_properties = false_n
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_verdict_error_parity(t, &plan, `{"a": 1, "extra": 2}`, .Not_Allowed, "false", "/extra")
		s: check.Sink
		check.sink_init(&s)
		defer check.sink_destroy(&s)
		r := mock.check_text(`{"a": 1, "extra": 2}`, &plan, &mock.FMT, {}, &s)
		defer check.result_destroy(&r)
		testing.expect_value(t, len(s.entries), 1)
		if len(s.entries) == 1 {
			testing.expect_value(t, s.entries[0].kind, check.Error_Kind.Not_Allowed)
			testing.expect_value(t, s.entries[0].keyword, "false")
			testing.expect_value(t, s.entries[0].keyword_location, "/unevaluatedProperties")
			testing.expect_value(t, s.entries[0].instance_location, "/extra")
		}
	}

	// 4. unevaluatedItems: false
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		false_n := mock.db_node(&b, mock.make_node({}))
		part := arr_node(&b, prefix = {int_n})
		root := mock.make_node({.Array})
		root.all_of = mock.db_ids(&b, part)
		root.unevaluated_items = false_n
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_verdict_error_parity(t, &plan, `[1, 2]`, .Not_Allowed, "false", "/1")
		s: check.Sink
		check.sink_init(&s)
		defer check.sink_destroy(&s)
		r := mock.check_text(`[1, 2]`, &plan, &mock.FMT, {}, &s)
		defer check.result_destroy(&r)
		testing.expect_value(t, len(s.entries), 1)
		if len(s.entries) == 1 {
			testing.expect_value(t, s.entries[0].kind, check.Error_Kind.Not_Allowed)
			testing.expect_value(t, s.entries[0].keyword, "false")
			testing.expect_value(t, s.entries[0].keyword_location, "/unevaluatedItems")
			testing.expect_value(t, s.entries[0].instance_location, "/1")
		}
	}

	// 5. Disjoint `allOf` types still report `.Wrong_Kind` at `/allOf/.../type` (not false schema).
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		root := mock.make_node()
		root.all_of = mock.db_ids(&b, str_n, int_n)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)

		expect_verdict_error_parity(t, &plan, `"hi"`, .Wrong_Kind, "type", "")
	}
}

@(test)
test_pattern_properties_with_required_and_dependent_required :: proc(t: ^testing.T) {
	util.deadline(t)
	// 1. `required: ["foo"]` + `patternProperties: {"^foo": {"type": "integer"}}` must reject non-integer `"foo"`.
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, {kinds = {.Integer}, object = -1, array = -1})
		req_m := [1]rules.Member{{name = "foo", node = rules.NONE, required = true, only_required = true}}
		pats := [1]rules.Pattern{{expression = "^foo", node = int_n}}
		b.d.root = mock.db_node(&b, mock.db_object(&b, {members = req_m[:], patterns = pats[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		bad := mock.check_text(`{"foo":"not-an-int"}`, &plan)
		defer check.result_destroy(&bad)
		testing.expect(t, !bad.valid, "patternProperties must still apply to required-only member")

		good := mock.check_text(`{"foo":42}`, &plan)
		defer check.result_destroy(&good)
		testing.expect(t, good.valid, "matching integer required member must pass")
	}
	// 2. With `additionalProperties: false`, valid `{"foo": 42}` matching `patternProperties` must not be falsely rejected.
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, {kinds = {.Integer}, object = -1, array = -1})
		false_n := mock.db_node(&b, {kinds = {}, object = -1, array = -1})
		req_m := [1]rules.Member{{name = "foo", node = rules.NONE, required = true, only_required = true}}
		pats := [1]rules.Pattern{{expression = "^foo", node = int_n}}
		b.d.root = mock.db_node(&b, mock.db_object(&b, {members = req_m[:], patterns = pats[:], additional = false_n, keys = rules.NONE}, kinds = {.Object}))
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		good := mock.check_text(`{"foo":42}`, &plan)
		defer check.result_destroy(&good)
		testing.expect(t, good.valid, "required member matched by patternProperties must pass under additionalProperties:false")
	}
	// 3. `dependentRequired: {"a": ["foo"]}` + `patternProperties: {"^foo": {"type": "integer"}}` must reject non-integer `"foo"`.
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, {kinds = {.Integer}, object = -1, array = -1})
		req_names := [1]string{"foo"}
		deps := [1]rules.Dependent{{name = "a", required = req_names[:]}}
		pats := [1]rules.Pattern{{expression = "^foo", node = int_n}}
		b.d.root = mock.db_node(&b, mock.db_object(&b, {patterns = pats[:], dependents = deps[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		bad := mock.check_text(`{"a":1,"foo":"not-an-int"}`, &plan)
		defer check.result_destroy(&bad)
		testing.expect(t, !bad.valid, "patternProperties must still apply to dependentRequired member")
	}
}
