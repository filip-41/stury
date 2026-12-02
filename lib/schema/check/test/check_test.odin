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
import "stury:test/util"
import "stury:test/mock"

@(test)
test_scalar_and_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	// Number with exclusiveMinimum: 0, maximum: 10, multipleOf: 0.5
	b := mock.db_init()
	n := mock.make_node({.Number}, {minimum = "0", exclusive_minimum = true, maximum = "10", multiple_of = "0.5"})
	b.d.root = mock.db_node(&b, n)
	plan, cerr := check.compile(&b.d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	// Destroy Description right after compile to prove Plan is 100% self-contained!
	rules.description_destroy(&b.d)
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
	b2 := mock.db_init()
	ni := mock.make_node({.Integer})
	b2.d.root = mock.db_node(&b2, ni)
	p2, e2 := check.compile(&b2.d)
	testing.expect_value(t, e2.kind, check.Error_Kind.None)
	rules.description_destroy(&b2.d)
	defer check.plan_destroy(&p2)
	expect_check(t, &p2, `42`, true)
	expect_check(t, &p2, `42.0`, true)
	expect_check(t, &p2, `4.2e1`, true)
	expect_check(t, &p2, `42.5`, false)

	b3 := mock.db_init()
	ni4 := mock.make_node({.Integer})
	ni4.integer_spelled = true
	b3.d.root = mock.db_node(&b3, ni4)
	p3, e3 := check.compile(&b3.d)
	testing.expect_value(t, e3.kind, check.Error_Kind.None)
	rules.description_destroy(&b3.d)
	defer check.plan_destroy(&p3)
	expect_check(t, &p3, `42`, true)
	expect_check(t, &p3, `42.0`, false)

	// String length (UTF-8 codepoints), pattern, format assertion
	b4 := mock.db_init()
	ns := mock.make_node({.String}, {min_length = 2, max_length = u64(5), pattern = "^[a-z]+$"})
	b4.d.root = mock.db_node(&b4, ns)
	p4, e4 := check.compile(&b4.d)
	testing.expect_value(t, e4.kind, check.Error_Kind.None)
	rules.description_destroy(&b4.d)
	defer check.plan_destroy(&p4)
	expect_check(t, &p4, `"ab"`, true)
	expect_check(t, &p4, `"abcde"`, true)
	expect_check(t, &p4, `"a"`, false)
	expect_check(t, &p4, `"abcdef"`, false)
	expect_check(t, &p4, `"AB"`, false)

	// Format assertion vs annotation-only
	b5 := mock.db_init()
	nf := mock.make_node({.String}, {format = "email", assert_format = true})
	b5.d.root = mock.db_node(&b5, nf)
	p5, e5 := check.compile(&b5.d)
	testing.expect_value(t, e5.kind, check.Error_Kind.None)
	rules.description_destroy(&b5.d)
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
	obj := mock.db_obj(&b, rules.Object{
		members = {
			{name = "id", node = id_n, required = true},
			{name = "name", node = name_n},
			{name = "email", node = email_n},
		},
		additional = false_n,
		keys = key_n,
		dependents = {{name = "email", required = {"name"}}},
	})
	root := mock.make_node({.Object})
	root.object = obj
	b.d.root = mock.db_node(&b, root)

	plan, err := check.compile(&b.d)
	testing.expect_value(t, err.kind, check.Error_Kind.None)
	rules.description_destroy(&b.d)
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
	arr := mock.db_arr(&ba, rules.Array{
		prefix = {s_n, i_n},
		items = bool_n,
		contains = big_n,
		evaluates_contains = true,
		min_contains = u64(1),
		max_contains = u64(2),
	})
	aroot := mock.make_node({.Array}, {unique = true, min_items = 2, max_items = u64(4)})
	aroot.array = arr
	ba.d.root = mock.db_node(&ba, aroot)
	pa, ea := check.compile(&ba.d)
	testing.expect_value(t, ea.kind, check.Error_Kind.None)
	rules.description_destroy(&ba.d)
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
	b := mock.db_init()
	m1 := make([]rules.Member_Value, 2)
	m1[0] = {key = "a", value = i64(1)}
	m1[1] = {key = "b", value = "x"}
	defer delete(m1)
	cn := mock.make_node()
	cn.const_of = rules.Value(m1)
	b.d.root = mock.db_node(&b, cn)
	pc, ec := check.compile(&b.d)
	testing.expect_value(t, ec.kind, check.Error_Kind.None)
	rules.description_destroy(&b.d)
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
	b2.d.root = mock.db_node(&b2, r2)
	p2, e2 := check.compile(&b2.d)
	testing.expect_value(t, e2.kind, check.Error_Kind.None)
	rules.description_destroy(&b2.d)
	defer check.plan_destroy(&p2)
	expect_check(t, &p2, `15`, true)
	expect_check(t, &p2, `14`, false) // >= 10 but not multiple of 5
	expect_check(t, &p2, `20`, false) // forbidden by `not`
	expect_check(t, &p2, `4`, true)
	expect_check(t, &p2, `3`, false)  // < 10 and not multiple of 2

	// Recursive `$ref` linked list: {val: integer, next?: $ref #}
	b3 := mock.db_init()
	val_n := mock.db_node(&b3, mock.make_node({.Integer}))
	// Reserve root index 0 first, fill after.
	root_id := mock.db_node(&b3, mock.make_node({.Object}))
	ref_n := mock.db_node(&b3, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = root_id})
	o3 := mock.db_obj(&b3, rules.Object{
		members = {
			{name = "val", node = val_n, required = true},
			{name = "next", node = ref_n},
		},
		additional = mock.db_node(&b3, mock.make_node({})),
		keys = rules.NONE,
	})
	b3.d.nodes[root_id].object = o3
	b3.d.root = root_id
	p3, e3 := check.compile(&b3.d)
	testing.expect_value(t, e3.kind, check.Error_Kind.None)
	rules.description_destroy(&b3.d)
	defer check.plan_destroy(&p3)
	expect_check(t, &p3, `{"val": 1, "next": {"val": 2, "next": {"val": 3}}}`, true)
	expect_check(t, &p3, `{"val": 1, "next": {"val": "bad"}}`, false)

	// `$dynamicRef` + `$dynamicAnchor` override across resources!
	b4 := mock.db_init()
	// Outer resource (0) defines dynamic anchor "node" = string; inner resource (1) defines default "node" = integer,
	// and uses `$dynamicRef` pointing to inner's "node". Because outer resource is in scope, `$dynamicRef` resolves to string!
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
	b4.d.root = outer_root
	p4, e4 := check.compile(&b4.d)
	testing.expect_value(t, e4.kind, check.Error_Kind.None)
	rules.description_destroy(&b4.d)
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

	k_user := mock.make_node({.String})
	k_user.const_of = "user"
	k_user_id := mock.db_node(&b, k_user)

	k_bot := mock.make_node({.String})
	k_bot.const_of = "bot"
	k_bot_id := mock.db_node(&b, k_bot)

	str_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 1}))
	tok_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 4}))
	int_n := mock.db_node(&b, mock.make_node({.Integer}))

	// Nested factored object on `meta`: `oneOf: [{role: "admin", level: int}, {role: "guest"}]`
	r_admin := mock.make_node({.String}); r_admin.const_of = "admin"
	r_guest := mock.make_node({.String}); r_guest.const_of = "guest"
	m_arm0 := mock.make_node({.Object})
	m_arm0.object = mock.db_obj(&b, rules.Object{
		members = {
			{name = "role", node = mock.db_node(&b, r_admin), required = true},
			{name = "level", node = int_n, required = true},
		},
		additional = false_n,
		keys = rules.NONE,
	})
	m_arm1 := mock.make_node({.Object})
	m_arm1.object = mock.db_obj(&b, rules.Object{
		members = {{name = "role", node = mock.db_node(&b, r_guest), required = true}},
		additional = false_n,
		keys = rules.NONE,
	})
	meta_n := mock.make_node({.Object})
	meta_n.one_of = mock.db_ids(&b, mock.db_node(&b, m_arm0), mock.db_node(&b, m_arm1))
	meta_id := mock.db_node(&b, meta_n)

	arm0 := mock.make_node({.Object})
	arm0.object = mock.db_obj(&b, rules.Object{
		members = {
			{name = "kind", node = k_user_id, required = true},
			{name = "name", node = str_n, required = true},
			{name = "meta", node = meta_id},
		},
		patterns = {{expression = "^x-", node = int_n}},
		additional = rules.NONE,
		keys = rules.NONE,
	})
	arm0_id := mock.db_node(&b, arm0)

	arm1 := mock.make_node({.Object})
	arm1.object = mock.db_obj(&b, rules.Object{
		members = {
			{name = "kind", node = k_bot_id, required = true},
			{name = "token", node = tok_n, required = true},
		},
		additional = false_n,
		keys = rules.NONE,
	})
	arm1_id := mock.db_node(&b, arm1)

	dep_audit := mock.make_node({.Object})
	dep_audit.object = mock.db_obj(&b, rules.Object{
		members = {
			{name = "audit", node = mock.db_node(&b, mock.make_node({.Bool}))},
			{name = "actor", node = str_n, required = true},
		},
		additional = rules.NONE,
		keys = rules.NONE,
	})
	dep_audit_id := mock.db_node(&b, dep_audit)

	root := mock.make_node({.Object}, {max_members = u64(6)})
	root.object = mock.db_obj(&b, rules.Object{
		additional = rules.NONE,
		keys = rules.NONE,
		dependents = {{name = "audit", node = dep_audit_id}},
	})
	root.one_of = mock.db_ids(&b, arm0_id, arm1_id)
	root.unevaluated_properties = false_n
	b.d.root = mock.db_node(&b, root)

	plan, err := check.compile(&b.d)
	testing.expect_value(t, err.kind, check.Error_Kind.None)
	// Assert that BOTH root AND nested `meta` compiled into a 4-stage `Factor`!
	testing.expect(t, plan.uses[0].factor != nil, "expected root held object to compile into a Factor")
	rules.description_destroy(&b.d)
	defer check.plan_destroy(&plan)

	// Valid Stage 1/2/3/4 cases
	expect_check(t, &plan, `{"kind": "user", "name": "Filip", "x-age": 30, "meta": {"role": "admin", "level": 9}}`, true)
	expect_check(t, &plan, `{"kind": "user", "name": "Guest", "meta": {"role": "guest"}}`, true)
	expect_check(t, &plan, `{"kind": "bot", "token": "abcd1234"}`, true)
	expect_check(t, &plan, `{"kind": "user", "name": "Ada", "audit": true, "actor": "sys"}`, true)

	// Invalid cases (both verdict-only AND sink reread-by-runs!)
	expect_check(t, &plan, `{"kind": "user", "name": "Filip", "x-age": "bad"}`, false)                     // patternProperties value fail
	expect_check(t, &plan, `{"kind": "user", "name": "Filip", "stray": 1}`, false)                         // unevaluatedProperties: false fail
	expect_check(t, &plan, `{"kind": "bot", "token": "abcd", "extra": 1}`, false)                          // arm1 additionalProperties: false fail
	expect_check(t, &plan, `{"kind": "bot", "token": "ab"}`, false)                                        // token minLength 4 fail
	expect_check(t, &plan, `{"kind": "user", "name": "Filip", "meta": {"role": "admin"}}`, false)          // nested factored missing level
	expect_check(t, &plan, `{"kind": "user", "name": "Ada", "audit": true}`, false)                        // dependentSchemas missing actor
	expect_check(t, &plan, `{"kind": "user", "name": "A", "x-1": 1, "x-2": 2, "x-3": 3, "x-4": 4, "x-5": 5}`, false) // spine maxProperties: 6
	expect_check(t, &plan, `{"kind": "unknown"}`, false)                                                   // discriminator fail (factor_doomed)
}

@(test)
test_unevaluated_items_and_properties :: proc(t: ^testing.T) {
	util.deadline(t)
	// `unevaluatedItems: false` with `prefixItems: [string]` and `anyOf: [{contains: {type: integer}}]` (evaluates_contains = true)
	b := mock.db_init()
	str_n := mock.db_node(&b, mock.make_node({.String}))
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	false_n := mock.db_node(&b, mock.make_node({}))

	contains_arm := mock.make_node({.Array})
	contains_arm.array = mock.db_arr(&b, rules.Array{items = rules.NONE, contains = int_n, evaluates_contains = true})
	root := mock.make_node({.Array})
	root.array = mock.db_arr(&b, rules.Array{prefix = {str_n}, items = rules.NONE})
	root.all_of = mock.db_ids(&b, mock.db_node(&b, contains_arm))
	root.unevaluated_items = false_n
	b.d.root = mock.db_node(&b, root)

	plan, err := check.compile(&b.d)
	testing.expect_value(t, err.kind, check.Error_Kind.None)
	rules.description_destroy(&b.d)
	defer check.plan_destroy(&plan)

	expect_check(t, &plan, `["head", 1, 2]`, true)
	expect_check(t, &plan, `["head", 1, "extra"]`, false) // index 2 not evaluated by prefixItems or contains
}

@(test)
test_duplicate_keys_and_budgets :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	root := mock.make_node({.Object})
	root.object = mock.db_obj(&b, rules.Object{
		members = {{name = "a", node = int_n, required = true}},
		additional = rules.NONE,
		keys = rules.NONE,
	})
	b.d.root = mock.db_node(&b, root)
	plan, err := check.compile(&b.d)
	testing.expect_value(t, err.kind, check.Error_Kind.None)
	rules.description_destroy(&b.d)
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
	// `.First`: first "a" is "bad" -> invalid!
	expect_check(t, &plan, `{"a": "bad", "a": 42}`, false, {dups = .First})
	// `.First`: first "a" is 42 -> valid!
	expect_check(t, &plan, `{"a": 42, "a": "bad"}`, true, {dups = .First})
	// `.Refuse`: duplicate key anywhere (even in skipped extra member!) -> Duplicate_Key!
	ref_src := `{"a": 1, "skip": {"x": 1, "x": 2}}`
	r_ref := mock.check_text(ref_src, &plan, &mock.FMT, {dups = .Refuse})
	defer check.result_destroy(&r_ref)
	testing.expect(t, !r_ref.valid, "expected .Refuse to reject duplicate key inside skipped subtree")
	testing.expect_value(t, r_ref.err.kind, check.Error_Kind.Duplicate_Key)

	// Depth budget exhaustion
	deep_b := strings.builder_make()
	defer strings.builder_destroy(&deep_b)
	for _ in 0 ..< 150 {
		strings.write_byte(&deep_b, '[')
	}
	strings.write_byte(&deep_b, '1')
	for _ in 0 ..< 150 {
		strings.write_byte(&deep_b, ']')
	}
	deep_src := strings.to_string(deep_b)

	// Schema accepting nested arrays recursively
	bd := mock.db_init()
	any_arr := mock.db_node(&bd, mock.make_node({.Array, .Integer}))
	arr_d := mock.db_arr(&bd, rules.Array{items = any_arr})
	bd.d.nodes[any_arr].array = arr_d
	bd.d.root = any_arr
	pd, ed := check.compile(&bd.d)
	testing.expect_value(t, ed.kind, check.Error_Kind.None)
	rules.description_destroy(&bd.d)
	defer check.plan_destroy(&pd)

	// 150 levels passes with default depth!
	r_deep_ok := mock.check_text(deep_src, &pd)
	defer check.result_destroy(&r_deep_ok)
	testing.expect(t, r_deep_ok.valid, "expected 150-level nested array to pass")

	// 150 levels fails with `budget.depth = 32`!
	r_deep_lim := mock.check_text(deep_src, &pd, &mock.FMT, {budget = {depth = 32}})
	defer check.result_destroy(&r_deep_lim)
	testing.expect(t, !r_deep_lim.valid && r_deep_lim.err.kind == .Exceeded, "expected depth budget exceeded")

	// Node budget exhaustion
	r_nodes := mock.check_text(deep_src, &pd, &mock.FMT, {budget = {nodes = 10}})
	defer check.result_destroy(&r_nodes)
	testing.expect(t, !r_nodes.valid && r_nodes.err.kind == .Exceeded, "expected node budget exceeded")

	// Steps budget exhaustion
	r_steps := mock.check_text(deep_src, &pd, &mock.FMT, {budget = {steps = 5}})
	defer check.result_destroy(&r_steps)
	testing.expect(t, !r_steps.valid && r_steps.err.kind == .Exceeded, "expected steps budget exceeded")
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
	b := mock.db_init()
	false_n := mock.db_node(&b, mock.make_node({}))
	ka := mock.make_node({.String}); ka.const_of = "a"
	kb := mock.make_node({.String}); kb.const_of = "b"
	arm_a := mock.make_node({.Object})
	arm_a.object = mock.db_obj(&b, rules.Object{
		members = {
			{name = "t", node = mock.db_node(&b, ka), required = true},
			{name = "x", node = mock.db_node(&b, mock.make_node({.Integer}, {minimum = "0"})), required = true},
		},
		additional = false_n,
		keys = rules.NONE,
	})
	arm_b := mock.make_node({.Object})
	arm_b.object = mock.db_obj(&b, rules.Object{
		members = {
			{name = "t", node = mock.db_node(&b, kb), required = true},
			{name = "y", node = mock.db_node(&b, mock.make_node({.String}, {pattern = "^[a-z]+$"})), required = true},
		},
		additional = false_n,
		keys = rules.NONE,
	})
	root := mock.make_node({.Object})
	root.one_of = mock.db_ids(&b, mock.db_node(&b, arm_a), mock.db_node(&b, arm_b))
	b.d.root = mock.db_node(&b, root)

	plan, err := check.compile(&b.d)
	testing.expect_value(t, err.kind, check.Error_Kind.None)
	rules.description_destroy(&b.d)
	defer check.plan_destroy(&plan)

	Worker_Data :: struct {
		plan: ^check.Plan,
		ok:   bool,
	}
	worker :: proc(th: ^thread.Thread) {
		d := (^Worker_Data)(th.data)
		ok := true
		for i in 0 ..< 200 {
			s1 := fmt.tprintf(`{{"t":"a","x":%d}}`, i)
			r1 := mock.check_text(s1, d.plan)
			if !r1.valid {
				ok = false
			}
			check.result_destroy(&r1)

			s2 := `{"t":"b","y":"hello"}`
			r2 := mock.check_text(s2, d.plan)
			if !r2.valid {
				ok = false
			}
			check.result_destroy(&r2)

			sink: check.Sink
			check.sink_init(&sink)
			s3 := `{"t":"b","y":"BAD123"}`
			r3 := mock.check_text(s3, d.plan, &mock.FMT, {}, &sink)
			if r3.valid || len(sink.entries) == 0 {
				ok = false
			}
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
test_review_regressions_part_a :: proc(t: ^testing.T) {
	util.deadline(t)

	// A-C1: Heap-allocated Decimal bounds freed immediately after `compile` (caught under ASan if dangling!)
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

	// A-C2: Cyclic `$ref` through held `contains` and mutually recursive `anyOf`/`allOf`
	{
		b := mock.db_init()
		root := mock.db_node(&b, mock.make_node({.Array}))
		ref_n := mock.db_node(&b, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = root})
		b.d.nodes[root].array = mock.db_arr(&b, rules.Array{items = rules.NONE, contains = ref_n})
		b.d.root = root
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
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
		obj_arm := mock.make_node({.Object})
		obj_arm.object = mock.db_obj(&b, rules.Object{
			members = {{name = "next", node = ref_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.nodes[root].any_of = mock.db_ids(&b, str_n, mock.db_node(&b, obj_arm))
		b.d.root = root
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)
		expect_check(t, &plan, `"leaf"`, true)
		expect_check(t, &plan, `{"next": {"next": "ok"}}`, true)
		expect_check(t, &plan, `{"next": 42}`, false)
	}

	// A-C3: Cyclic `$ref` + `unevaluatedProperties: false` must NOT drop evaluated properties
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		root := mock.db_node(&b, mock.make_node({.Object}))
		ref_n := mock.db_node(&b, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = root})
		base := mock.make_node({.Object})
		base.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "val", node = int_n, required = true},
				{name = "child", node = ref_n},
			},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.nodes[root].all_of = mock.db_ids(&b, mock.db_node(&b, base))
		b.d.nodes[root].unevaluated_properties = false_n
		b.d.root = root
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)
		expect_check(t, &plan, `{"val": 1, "child": {"val": 2}}`, true)
		expect_check(t, &plan, `{"val": 1, "extra": 9}`, false)
	}

	// A-C4: `allOf` with conflicting asserted formats must enforce BOTH (never silently drop one!)
	{
		b := mock.db_init()
		f1 := mock.db_node(&b, mock.make_node({.String}, {format = "email", assert_format = true}))
		f2 := mock.db_node(&b, mock.make_node({.String}, {format = "ipv4", assert_format = true}))
		root := mock.make_node({.String})
		root.all_of = mock.db_ids(&b, f1, f2)
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)
		expect_check(t, &plan, `"alice@example.com"`, false)
		expect_check(t, &plan, `"192.168.0.1"`, false)
	}

	// A-C5: `.Group` repeated sibling elements in `uniqueItems`
	{
		b := mock.db_init()
		root := mock.make_node({.Object})
		item_arr := mock.make_node({.Array}, {unique = true})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "list", node = mock.db_node(&b, item_arr)}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// A `const` over a grouped document compares repeated names as one array.
		xdoc, xerr := mock.build_text(`{"x":"1","x":"2"}`, &mock.GROUP_FMT)
		testing.expect(t, xerr == nil)
		defer tape.destroy(&xdoc)
		bc := mock.db_init()
		cn := mock.make_node()
		cn.const_of = rules.Node_Ref{&xdoc, tape.ROOT}
		bc.d.root = mock.db_node(&bc, cn)
		pc, ec := check.compile(&bc.d)
		rules.description_destroy(&bc.d)
		testing.expect_value(t, ec.kind, check.Error_Kind.None)
		defer check.plan_destroy(&pc)

		r_same := mock.check_text(`{"x":"1","x":"2"}`, &pc, &mock.GROUP_FMT)
		defer check.result_destroy(&r_same)
		testing.expect(t, r_same.valid, "expected matching repeated names to pass const")

		r_diff := mock.check_text(`{"x":"1","x":"9"}`, &pc, &mock.GROUP_FMT)
		defer check.result_destroy(&r_diff)
		testing.expect(t, !r_diff.valid, "expected a differing second repeated name to fail const")

		r_array := mock.check_text(`{"x":["1","2"]}`, &pc)
		defer check.result_destroy(&r_array)
		testing.expect(t, r_array.valid, "expected the array spelling to equal the grouped names")
	}

	// A-H1: Non-finite numbers and lax spellings through `Format.number`
	{
		b := mock.db_init()
		b.d.root = mock.db_node(&b, mock.make_node({.Number}, {minimum = "0", maximum = "2000"}))
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		r_nan := mock.check_text(`NaN`, &plan)
		defer check.result_destroy(&r_nan)
		testing.expect(t, !r_nan.valid)

		r_inf := mock.check_text(`Infinity`, &plan)
		defer check.result_destroy(&r_inf)
		testing.expect(t, !r_inf.valid)

		r_dot := mock.check_text(`.5`, &plan)
		defer check.result_destroy(&r_dot)
		testing.expect(t, r_dot.valid)

		r_plus := mock.check_text(`+1.5`, &plan)
		defer check.result_destroy(&r_plus)
		testing.expect(t, r_plus.valid)
	}
	{
		// Underscored float precision and NaN in a member
		b := mock.db_init()
		num_n := mock.db_node(&b, mock.make_node({.Number}, {minimum = "1000.25", maximum = "1000.25"}))
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "v", node = num_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"v": 1_000.25}`, true)
		expect_check(t, &plan, `{"v": 1_000.26}`, false)
		expect_check(t, &plan, `{"v": NaN}`, false)
		expect_check(t, &plan, `{"v": 1000.25}`, true, format = &mock.BINARY_FMT)
		expect_check(t, &plan, `{"v": 1000.5}`, false, format = &mock.BINARY_FMT)
	}

	// A-H4: `.Refuse` with a tight `Budget.memory` maps to `.Exceeded` (NOT `.Duplicate_Key`)
	{
		b := mock.db_init()
		b.d.root = mock.db_node(&b, mock.make_node({.Array}))
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "[{")
		for i in 0 ..< 80 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			fmt.sbprintf(&sb, `"col_%d":1`, i)
		}
		strings.write_string(&sb, "}]")
		r_mem := mock.check_text(strings.to_string(sb), &plan, &mock.NAMES_FMT, {dups = .Refuse, budget = {memory = 64}})
		defer check.result_destroy(&r_mem)
		testing.expect(t, !r_mem.valid)
		testing.expect_value(t, r_mem.err.kind, check.Error_Kind.Exceeded)
	}
}

@(test)
test_review_regressions_part_b :: proc(t: ^testing.T) {
	util.deadline(t)

	// B-C1 & B-C2: Factored object under `dups = .Refuse` with `sink != nil`, plus early-doomed `err.kind == .No_Arm`!
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		ka := mock.make_node({.String}); ka.const_of = "a"
		kb := mock.make_node({.String}); kb.const_of = "b"
		arm_a := mock.make_node({.Object})
		arm_a.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "k", node = mock.db_node(&b, ka), required = true},
				{name = "x", node = mock.db_node(&b, mock.make_node({.Integer})), required = true},
			},
			additional = false_n,
			keys = rules.NONE,
		})
		arm_b := mock.make_node({.Object})
		arm_b.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "k", node = mock.db_node(&b, kb), required = true},
				{name = "y", node = mock.db_node(&b, mock.make_node({.String})), required = true},
			},
			additional = false_n,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.one_of = mock.db_ids(&b, mock.db_node(&b, arm_a), mock.db_node(&b, arm_b))
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		testing.expect(t, plan.uses[0].factor != nil)
		defer check.plan_destroy(&plan)

		// B-C2: early-doomed factored failure records `.No_Arm` (NOT `.None`!)
		r_doom := mock.check_text(`{"k": "unknown", "x": 1}`, &plan)
		defer check.result_destroy(&r_doom)
		testing.expect(t, !r_doom.valid)
		testing.expect_value(t, r_doom.err.kind, check.Error_Kind.No_Arm)

		// B-C1: Refusing_Checker + sink != nil on factored failure rereads cleanly without UAF/crash
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		r_ref := mock.check_text(`{"k": "a", "x": "bad"}`, &plan, &mock.FMT, {dups = .Refuse}, &sink)
		defer check.result_destroy(&r_ref)
		testing.expect(t, !r_ref.valid)
		testing.expect(t, len(sink.entries) > 0)

		// B-C1: Refusing_Checker + sink != nil with duplicate key inside factored object reports `.Duplicate_Key`
		check.sink_clear(&sink)
		r_dup := mock.check_text(`{"k": "a", "x": 1, "x": 2}`, &plan, &mock.FMT, {dups = .Refuse}, &sink)
		defer check.result_destroy(&r_dup)
		testing.expect(t, !r_dup.valid)
		testing.expect_value(t, r_dup.err.kind, check.Error_Kind.Duplicate_Key)
	}

	// B-C3: Inner `unevaluatedProperties: false` must NOT leak sibling arm's `additionalProperties` `eval_all`!
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		str_n := mock.db_node(&b, mock.make_node({.String}))

		// arm0: {properties: {a: int}, unevaluatedProperties: false}
		arm0 := mock.make_node({.Object})
		arm0.object = mock.db_obj(&b, rules.Object{
			members = {{name = "a", node = int_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		arm0.unevaluated_properties = false_n

		// arm1: {properties: {b: int}, additionalProperties: {type: string}}
		arm1 := mock.make_node({.Object})
		arm1.object = mock.db_obj(&b, rules.Object{
			members = {{name = "b", node = int_n, required = true}},
			additional = str_n,
			keys = rules.NONE,
		})

		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, arm0), mock.db_node(&b, arm1))
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"a": 1}`, true)
		expect_check(t, &plan, `{"b": 2, "extra": "ok"}`, true)
		// MUST FAIL: arm1 fails (missing b), arm0 fails (extra is unevaluated by arm0)!
		expect_check(t, &plan, `{"a": 1, "extra": "ok"}`, false)
	}

	// B-C5: Sequential `.Expects` nested `instance_location` must preserve ancestor keys (`/user/age`, NOT `/age`)!
	{
		b := mock.db_init()
		age_n := mock.db_node(&b, mock.make_node({.Integer}))
		user_n := mock.make_node({.Object})
		user_n.object = mock.db_obj(&b, rules.Object{
			members = {{name = "age", node = age_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "user", node = mock.db_node(&b, user_n), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		r := mock.check_text(`{"user": {"age": "not-an-int"}}`, &plan)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expect_value(t, r.err.instance_location, "/user/age")
	}

	// B-C7: Sibling `unevaluatedProperties: false` and `unevaluatedItems: false` do not alias in `Evaluates` cache
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		root := mock.make_node({.Object, .Array})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "a", node = int_n}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		root.array = mock.db_arr(&b, rules.Array{prefix = {int_n}, items = rules.NONE})
		root.unevaluated_properties = false_n
		root.unevaluated_items = false_n
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"a": 1}`, true)
		expect_check(t, &plan, `{"a": 1, "b": 2}`, false)
		expect_check(t, &plan, `[1]`, true)
		expect_check(t, &plan, `[1, 2]`, false)
	}

	// B-C6: `$ref` + `$dynamicRef` inside a factored arm preserves dynamic scope!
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
		ka := mock.make_node({.String}); ka.const_of = "a"
		kb := mock.make_node({.String}); kb.const_of = "b"
		b.d.nodes[inner_res].object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "k", node = mock.db_node(&b, ka), required = true},
				{name = "v", node = dyn_ref_n, required = true},
			},
			additional = false_n,
			keys = rules.NONE,
		})
		arm_b := mock.make_node({.Object})
		arm_b.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "k", node = mock.db_node(&b, kb), required = true},
				{name = "v", node = mock.db_node(&b, mock.make_node({.Bool})), required = true},
			},
			additional = false_n,
			keys = rules.NONE,
		})
		ref_to_inner := mock.db_node(&b, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = inner_res, resource = outer_res})
		b.d.nodes[outer_res].any_of = mock.db_ids(&b, ref_to_inner, mock.db_node(&b, arm_b))
		append(&b.d.anchors,
			rules.Anchor{name = "val", resource = outer_res, node = outer_anchor},
			rules.Anchor{name = "val", resource = inner_res, node = inner_anchor},
		)
		b.d.root = outer_res
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Outer resource overrides dynamic anchor "val" to string -> `"hello"` passes, `123` fails!
		expect_check(t, &plan, `{"k": "a", "v": "hello"}`, true)
		expect_check(t, &plan, `{"k": "a", "v": 123}`, false)
		expect_check(t, &plan, `{"k": "b", "v": true}`, true)
	}

	// B-C8: Mixed-type `enum` inside factored object must accept all types in the enum!
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		en := mock.make_node()
		en.enum_of = mock.db_vals(&b, "a", i64(1), true)
		en.has_enum = true
		arm0 := mock.make_node({.Object})
		arm0.object = mock.db_obj(&b, rules.Object{
			members = {{name = "v", node = mock.db_node(&b, en), required = true}},
			additional = false_n,
			keys = rules.NONE,
		})
		arm1 := mock.make_node({.Object})
		arm1.object = mock.db_obj(&b, rules.Object{
			members = {{name = "w", node = mock.db_node(&b, mock.make_node({.String})), required = true}},
			additional = false_n,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, arm0), mock.db_node(&b, arm1))
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"v": "a"}`, true)
		expect_check(t, &plan, `{"v": 1}`, true)
		expect_check(t, &plan, `{"v": true}`, true)
		expect_check(t, &plan, `{"v": 2}`, false)
	}

	// B-C9: `Budget.memory` enforced on `Sink` and `first_arena`
	{
		b := mock.db_init()
		b.d.root = mock.db_node(&b, mock.make_node({.Integer}))
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		r := mock.check_text(`"bad"`, &plan, &mock.FMT, {budget = {memory = 16}})
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expect_value(t, r.err.kind, check.Error_Kind.Exceeded)
	}

	// B-C10: `check_document` refuses partial documents cleanly
	{
		b := mock.db_init()
		b.d.root = mock.db_node(&b, mock.make_node({.Integer}))
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		doc, derr := mock.build_text(`1`)
		testing.expect(t, derr == nil)
		defer tape.destroy(&doc)
		part := tape.Partial{}
		doc.partial = &part
		defer {
			doc.partial = nil
		}
		r := check.check_document(&doc, &plan)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expect_value(t, r.err.kind, check.Error_Kind.Unsupported)
	}

	// B-H6: `oneOf` matching 2 arms & `contains` failing `minContains` must NOT export annotations!
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		// `contains` with `minContains: 2` + `unevaluatedItems: false`
		c_arm := mock.make_node({.Array})
		c_arm.array = mock.db_arr(&b, rules.Array{items = rules.NONE, contains = int_n, evaluates_contains = true, min_contains = u64(2)})
		root := mock.make_node({.Array})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, c_arm), mock.db_node(&b, mock.make_node({.Array})))
		root.unevaluated_items = false_n
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// `[1, 2]`: c_arm passes (>=2 ints), both items evaluated -> valid!
		expect_check(t, &plan, `[1, 2]`, true)
		// `[1]`: c_arm FAILS (only 1 int < minContains 2), second arm of anyOf passes without evaluating item 0 -> MUST FAIL unevaluatedItems!
		expect_check(t, &plan, `[1]`, false)
	}
	{
		// `oneOf` where 2 arms both pass: `oneOf` fails, so in `anyOf: [oneOf, {}]` + `unevaluatedProperties: false`,
		// `oneOf` must NOT export annotations!
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		a1 := mock.make_node({.Object})
		a1.object = mock.db_obj(&b, rules.Object{members = {{name = "x", node = int_n}}, additional = rules.NONE, keys = rules.NONE})
		a2 := mock.make_node({.Object})
		a2.object = mock.db_obj(&b, rules.Object{members = {{name = "x", node = int_n}}, additional = rules.NONE, keys = rules.NONE})
		one_n := mock.make_node({.Object})
		one_n.one_of = mock.db_ids(&b, mock.db_node(&b, a1), mock.db_node(&b, a2))

		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, one_n), mock.db_node(&b, mock.make_node({.Object})))
		root.unevaluated_properties = false_n
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// `{"x": 1}` matches BOTH arms of `oneOf` -> `oneOf` FAILS -> `anyOf` passes via `{}` -> `"x"` is unevaluated -> MUST FAIL!
		expect_check(t, &plan, `{"x": 1}`, false)
	}
}

@(test)
test_phase2_regressions :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Container `.Skip` + `.End` lockstep (`twitter` / `citm`): trivial array & trivial object before required siblings!
	{
		b := mock.db_init()
		arr_n := mock.db_node(&b, mock.make_node({.Array}))
		obj_n := mock.db_node(&b, mock.make_node({.Object}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "areas", node = arr_n, required = true},
				{name = "meta", node = obj_n, required = true},
				{name = "urls", node = arr_n, required = true},
				{name = "title", node = str_n, required = true},
			},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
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
		// Held member `"a"` has `anyOf` over two array/object branches (non-factored capture) while outer expects `"b"` next!
		inner_arr := mock.make_node({.Array})
		inner_arr.array = mock.db_arr(&b, rules.Array{items = str_n})
		inner_obj := mock.make_node({.Object})
		inner_obj.object = mock.db_obj(&b, rules.Object{
			members = {{name = "b", node = int_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		held_a := mock.make_node()
		held_a.any_of = mock.db_ids(&b, mock.db_node(&b, inner_arr), mock.db_node(&b, inner_obj))
		held_a.not = mock.db_node(&b, mock.make_node({.Null}))
		a_idx := mock.db_node(&b, held_a)

		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "a", node = a_idx, required = true},
				{name = "b", node = str_n, required = true},
			},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Inner object contains `"b": 42` while outer expects `"b"` next — must NOT swallow `"b"` during capture!
		expect_check(t, &plan, `{"a": {"b": 42}, "b": "outer"}`, true)
		expect_check(t, &plan, `{"a": {"b": "bad"}, "b": "outer"}`, false)
	}

	// 3. Speculative `is_choice` container inside a factored object failing must NOT abort sibling arms!
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		sub_int := mock.make_node({.Object})
		sub_int.object = mock.db_obj(&b, rules.Object{
			members = {{name = "v", node = int_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		arm0 := mock.make_node({.Object})
		arm0.object = mock.db_obj(&b, rules.Object{
			members = {{name = "cfg", node = mock.db_node(&b, sub_int), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		arm1 := mock.make_node({.Object})
		arm1.object = mock.db_obj(&b, rules.Object{
			members = {{name = "alt", node = str_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, arm0), mock.db_node(&b, arm1))
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// `"cfg": {"v": "not-an-int"}` fails arm0's choice container, but `"alt": "ok"` satisfies arm1!
		expect_check(t, &plan, `{"cfg": {"v": "not-an-int"}, "alt": "ok"}`, true)
		expect_check(t, &plan, `{"cfg": {"v": 7}}`, true)
		expect_check(t, &plan, `{"cfg": {"v": "bad"}}`, false)
	}

	// 4. Nested factored object inside `subcheck_node` must NOT clobber outer `factored[0]` (`cmake-presets` / `openapi`)!
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		// Inner factored object
		ia0 := mock.make_node({.Object})
		ia0.object = mock.db_obj(&b, rules.Object{members = {{name = "x", node = int_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
		ia1 := mock.make_node({.Object})
		ia1.object = mock.db_obj(&b, rules.Object{members = {{name = "y", node = str_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
		inner_fac := mock.make_node({.Object})
		inner_fac.any_of = mock.db_ids(&b, mock.db_node(&b, ia0), mock.db_node(&b, ia1))
		inner_idx := mock.db_node(&b, inner_fac)

		// Outer factored object with two multi-choice arms referencing `inner_fac` (forces `capture` + `subcheck_node`)
		oa0 := mock.make_node({.Object})
		oa0.object = mock.db_obj(&b, rules.Object{members = {{name = "nest", node = inner_idx, required = true}, {name = "tag", node = str_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
		oa1 := mock.make_node({.Object})
		oa1.object = mock.db_obj(&b, rules.Object{members = {{name = "nest", node = mock.db_node(&b, mock.make_node({.Object})), required = true}, {name = "num", node = int_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, oa0), mock.db_node(&b, oa1))
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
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
		p1 := mock.make_node({.Object})
		p1.object = mock.db_obj(&b, rules.Object{members = {{name = "a", node = str_n}}, additional = rules.NONE, keys = rules.NONE})
		p2 := mock.make_node({.Object})
		p2.object = mock.db_obj(&b, rules.Object{members = {{name = "b", node = str_n}}, additional = rules.NONE, keys = rules.NONE})
		inner := mock.make_node({.Object})
		inner.all_of = mock.db_ids(&b, mock.db_node(&b, p1), mock.db_node(&b, p2))
		inner.unevaluated_properties = false_n

		alt := mock.make_node({.Object})
		alt.object = mock.db_obj(&b, rules.Object{members = {{name = "c", node = str_n, required = true}}, additional = rules.NONE, keys = rules.NONE})

		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, mock.db_node(&b, inner), mock.db_node(&b, alt))
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Non-empty object matching `inner` (both `"a"` and `"b"` evaluated) MUST pass!
		expect_check(t, &plan, `{"a": "x", "b": "y"}`, true)
		// Extra unevaluated property `"extra"` must fail `inner` and fail `alt`!
		expect_check(t, &plan, `{"a": "x", "extra": "z"}`, false)
	}

	// 6. `.Group` sibling array grouping (both contiguous and non-contiguous repeated tags, stream + doc, verdict + errors)!
	{
		b := mock.db_init()
		digit_str := mock.db_node(&b, mock.make_node({.String}, {pattern = "^[0-9]+$"}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		item_arr := mock.make_node({.Array}, {min_items = 2})
		item_arr.array = mock.db_arr(&b, rules.Array{items = digit_str})
		inner_obj := mock.make_node({.Object})
		inner_obj.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "a", node = mock.db_node(&b, item_arr), required = true},
				{name = "b", node = str_n},
			},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "r", node = mock.db_node(&b, inner_obj), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Contiguous repeated `<a>` elements
		expect_group(t, &plan, `{"r":{"a":"1","a":"2","b":"hi"}}`, true)
		// Non-contiguous repeated `<a>` elements interleaved with `<b>`
		expect_group(t, &plan, `{"r":{"a":"1","b":"hi","a":"2"}}`, true)
		// Only 1 `<a>` fails `minItems: 2`
		expect_group(t, &plan, `{"r":{"a":"1","b":"hi"}}`, false)
		// Invalid element type in second `<a>`
		expect_group(t, &plan, `{"r":{"a":"1","b":"hi","a":"bad"}}`, false)
	}

	// 7. Disjoint-kind `oneOf` container/scalar redirect parity (`pulumi` `runtime`/`config`)!
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 1}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		obj_arm := mock.make_node({.Object})
		obj_arm.object = mock.db_obj(&b, rules.Object{
			members = {{name = "name", node = str_n, required = true}},
			additional = mock.db_node(&b, mock.make_node({})),
			keys = rules.NONE,
		})
		arr_arm := mock.make_node({.Array})
		arr_arm.array = mock.db_arr(&b, rules.Array{items = int_n})
		one := mock.make_node()
		one.one_of = mock.db_ids(&b, str_n, mock.db_node(&b, obj_arm), mock.db_node(&b, arr_arm))
		b.d.root = mock.db_node(&b, one)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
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
test_audit_regressions :: proc(t: ^testing.T) {
	util.deadline(t)

	// Audit #1: Repeated unnamed names under `.Group` must NEVER silently return `valid = true`!
	{
		b := mock.db_init()
		digit_str := mock.db_node(&b, mock.make_node({.String}, {pattern = "^[0-9]+$"}))
		inner := mock.make_node({.Object})
		inner.object = mock.db_obj(&b, rules.Object{
			additional = digit_str,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "r", node = mock.db_node(&b, inner), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"x":"123"}}`, true)
		expect_group(t, &plan, `{"r":{"x":"bad"}}`, false)
		// Repeated `<x>` forms an array -> must FAIL `{type: "string", pattern: "^[0-9]+$"}`!
		expect_group(t, &plan, `{"r":{"x":"1","x":"bad"}}`, false)
		expect_group(t, &plan, `{"r":{"x":"1","x":"2"}}`, false)
	}
	{
		// Missing `required` field after repeated unnamed `<x>` must FAIL!
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		inner := mock.make_node({.Object})
		inner.object = mock.db_obj(&b, rules.Object{
			members = {{name = "req", node = str_n, required = true}},
			additional = str_n,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "r", node = mock.db_node(&b, inner), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"x":"1","x":"2"}}`, false)
	}

	// Audit #2: Deep nested factored objects (`h.nf > INLINE_FACTORED == 4`) growing `h.pool.factored` across `subcheck_node` (ASan UAF test)!
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		str_n := mock.db_node(&b, mock.make_node({.String}))

		// Build 7 nested factored levels (0 = innermost .. 6 = outermost).
		// At level 2 (depth 5 from root -> `h.nf == 5 > INLINE_FACTORED`), use a multi-choice container member
		// so `capture_finish` / `walk_document_node` invokes `subcheck_node` while holding `fo` in heap `pool.factored`,
		// and the choice arm opens levels 1 & 0 which grow `pool.factored` via `resize`!
		l0_ma := [1]rules.Member{{name = "x", node = int_n, required = true}}
		l0_mb := [1]rules.Member{{name = "y", node = str_n, required = true}}
		l0_a := mock.make_node({.Object})
		l0_a.object = mock.db_obj(&b, rules.Object{members = l0_ma[:], additional = rules.NONE, keys = rules.NONE})
		l0_b := mock.make_node({.Object})
		l0_b.object = mock.db_obj(&b, rules.Object{members = l0_mb[:], additional = rules.NONE, keys = rules.NONE})
		l0 := mock.make_node({.Object})
		l0.any_of = mock.db_ids(&b, mock.db_node(&b, l0_a), mock.db_node(&b, l0_b))
		cur := mock.db_node(&b, l0)

		// Wrap 6 more factored levels around `cur` (total depth = 7 > INLINE_FACTORED == 4).
		for _ in 1 ..= 6 {
			alt_m := [1]rules.Member{{name = "z", node = int_n, required = true}}
			alt_obj := mock.make_node({.Object})
			alt_obj.object = mock.db_obj(&b, rules.Object{members = alt_m[:], additional = rules.NONE, keys = rules.NONE})
			m0 := [2]rules.Member{{name = "n", node = cur, required = true}, {name = "k", node = int_n, required = true}}
			m1 := [2]rules.Member{{name = "n", node = mock.db_node(&b, alt_obj), required = true}, {name = "m", node = int_n, required = true}}
			a0 := mock.make_node({.Object})
			a0.object = mock.db_obj(&b, rules.Object{members = m0[:], additional = rules.NONE, keys = rules.NONE})
			a1 := mock.make_node({.Object})
			a1.object = mock.db_obj(&b, rules.Object{members = m1[:], additional = rules.NONE, keys = rules.NONE})
			fac := mock.make_node({.Object})
			fac.any_of = mock.db_ids(&b, mock.db_node(&b, a0), mock.db_node(&b, a1))
			cur = mock.db_node(&b, fac)
		}
		b.d.root = cur
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		valid_in := `{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"x":42}}}}}}}`
		invalid_in := `{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"k":1,"n":{"x":"bad"}}}}}}}`
		expect_check(t, &plan, valid_in, true)
		expect_check(t, &plan, invalid_in, false)
	}

	// Audit #3: `verdict_rec` and `obj_arm`/`arr_arm` must preserve `Result.err` locations when `sink == nil`!
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		age_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "18"}))
		port_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "1"}))

		// `user`: conjoined `allOf` (`verdict_rec`)
		u_p1 := mock.make_node({.Object})
		u_p1.object = mock.db_obj(&b, rules.Object{
			members = {{name = "name", node = str_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		u_p2 := mock.make_node({.Object})
		u_p2.object = mock.db_obj(&b, rules.Object{
			members = {{name = "age", node = age_n}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		user_n := mock.make_node({.Object})
		user_n.all_of = mock.db_ids(&b, mock.db_node(&b, u_p1), mock.db_node(&b, u_p2))

		// `cfg`: disjoint `oneOf` (`obj_arm`)
		cfg_obj := mock.make_node({.Object})
		cfg_obj.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "host", node = str_n, required = true},
				{name = "port", node = port_n},
			},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		cfg_n := mock.make_node()
		cfg_n.one_of = mock.db_ids(&b, str_n, mock.db_node(&b, cfg_obj))

		// `tags`: disjoint `oneOf` (`arr_arm`)
		tags_arr := mock.make_node({.Array}, {min_items = 1})
		tags_arr.array = mock.db_arr(&b, rules.Array{items = port_n})
		tags_n := mock.make_node()
		tags_n.one_of = mock.db_ids(&b, str_n, mock.db_node(&b, tags_arr))

		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "user", node = mock.db_node(&b, user_n)},
				{name = "cfg", node = mock.db_node(&b, cfg_n)},
				{name = "tags", node = mock.db_node(&b, tags_n)},
			},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Direct required failure on conjoined `user`
		r1 := mock.check_text(`{"user": {}}`, &plan)
		defer check.result_destroy(&r1)
		testing.expect(t, !r1.valid)
		testing.expect_value(t, r1.err.instance_location, "/user")
		testing.expect(t, strings.has_prefix(r1.err.keyword_location, "/properties/user/"))

		// Nested scalar failure inside conjoined `user`
		r2 := mock.check_text(`{"user": {"name": "Ada", "age": 5}}`, &plan)
		defer check.result_destroy(&r2)
		testing.expect(t, !r2.valid)
		testing.expect_value(t, r2.err.instance_location, "/user/age")
		testing.expect(t, strings.has_prefix(r2.err.keyword_location, "/properties/user/"))

		// Direct required failure on disjoint `oneOf` `cfg` (`obj_arm`)
		r3 := mock.check_text(`{"cfg": {}}`, &plan)
		defer check.result_destroy(&r3)
		testing.expect(t, !r3.valid)
		testing.expect_value(t, r3.err.instance_location, "/cfg")
		testing.expect(t, strings.has_prefix(r3.err.keyword_location, "/properties/cfg/"))

		// Nested scalar failure inside disjoint `oneOf` `cfg` (`obj_arm`)
		r4 := mock.check_text(`{"cfg": {"host": "localhost", "port": 0}}`, &plan)
		defer check.result_destroy(&r4)
		testing.expect(t, !r4.valid)
		testing.expect_value(t, r4.err.instance_location, "/cfg/port")
		testing.expect(t, strings.has_prefix(r4.err.keyword_location, "/properties/cfg/"))

		// Direct minItems failure on disjoint `oneOf` `tags` (`arr_arm`)
		r5 := mock.check_text(`{"tags": []}`, &plan)
		defer check.result_destroy(&r5)
		testing.expect(t, !r5.valid)
		testing.expect_value(t, r5.err.instance_location, "/tags")
		testing.expect(t, strings.has_prefix(r5.err.keyword_location, "/properties/tags/"))

		// Nested item failure inside disjoint `oneOf` `tags` (`arr_arm`)
		r6 := mock.check_text(`{"tags": [0]}`, &plan)
		defer check.result_destroy(&r6)
		testing.expect(t, !r6.valid)
		testing.expect_value(t, r6.err.instance_location, "/tags/0")
		testing.expect(t, strings.has_prefix(r6.err.keyword_location, "/properties/tags/"))
	}
	{
		// Audit #3b: `obj_arm` pointing to a STILL-`.Held` arm (`not: {required: ["b"]}`) and to a `.Factored` arm!
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		int_n := mock.db_node(&b, mock.make_node({.Integer}))

		// `user`: `oneOf: [{type: "string"}, {type: "object", properties: {a: {type: "integer"}}, not: {required: ["b"]}}]`
		not_b := mock.make_node({.Object})
		not_b.object = mock.db_obj(&b, rules.Object{
			members = {{name = "b", node = mock.db_node(&b, mock.make_node()), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		user_obj := mock.make_node({.Object})
		user_obj.object = mock.db_obj(&b, rules.Object{
			members = {{name = "a", node = int_n}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		user_obj.not = mock.db_node(&b, not_b)
		user_n := mock.make_node()
		user_n.one_of = mock.db_ids(&b, str_n, mock.db_node(&b, user_obj))

		// `fac`: `oneOf: [{type: "string"}, {type: "object", anyOf: [{required: ["x"], properties: {x: {type: "integer"}}}, {required: ["y"], properties: {y: {type: "string"}}}]}]`
		fx := mock.make_node({.Object})
		fx.object = mock.db_obj(&b, rules.Object{members = {{name = "x", node = int_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
		fy := mock.make_node({.Object})
		fy.object = mock.db_obj(&b, rules.Object{members = {{name = "y", node = str_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
		fac_obj := mock.make_node({.Object})
		fac_obj.any_of = mock.db_ids(&b, mock.db_node(&b, fx), mock.db_node(&b, fy))
		fac_n := mock.make_node()
		fac_n.one_of = mock.db_ids(&b, str_n, mock.db_node(&b, fac_obj))

		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "user", node = mock.db_node(&b, user_n)},
				{name = "fac", node = mock.db_node(&b, fac_n)},
			},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Failing `not` on still-`.Held` redirected `obj_arm`:
		r1 := mock.check_text(`{"user": {"a": 1, "b": 2}}`, &plan)
		defer check.result_destroy(&r1)
		testing.expect(t, !r1.valid)
		testing.expect(t, strings.has_prefix(r1.err.instance_location, "/user"))
		testing.expect(t, strings.has_prefix(r1.err.keyword_location, "/properties/user"))

		// Failing nested property on still-`.Held` redirected `obj_arm`:
		r2 := mock.check_text(`{"user": {"a": "bad"}}`, &plan)
		defer check.result_destroy(&r2)
		testing.expect(t, !r2.valid)
		testing.expect(t, strings.has_prefix(r2.err.instance_location, "/user"))
		testing.expect(t, strings.has_prefix(r2.err.keyword_location, "/properties/user"))

		// Failing redirected `.Factored` arm (`on_end` missing required):
		r3 := mock.check_text(`{"fac": {}}`, &plan)
		defer check.result_destroy(&r3)
		testing.expect(t, !r3.valid)
		testing.expect_value(t, r3.err.instance_location, "/fac")
		testing.expect(t, strings.has_prefix(r3.err.keyword_location, "/properties/fac"))

		// Failing redirected `.Factored` arm (early doomed via wrong scalar):
		r4 := mock.check_text(`{"fac": {"x": "bad", "y": 99}}`, &plan)
		defer check.result_destroy(&r4)
		testing.expect(t, !r4.valid)
		testing.expect_value(t, r4.err.instance_location, "/fac")
		testing.expect(t, strings.has_prefix(r4.err.keyword_location, "/properties/fac"))
	}

	// Audit #4: `.Group` with `.Held` array schemas, multi-kind `{type: ["array", "string"]}`, `.Factored` objects, and `minProperties`/`maxProperties`!
	{
		// 4a. `.Held` array schema (`allOf: [{type: "array", minItems: 2}, {items: {type: "string", pattern: "^[0-9]+$"}}]`)
		b := mock.db_init()
		digit_str := mock.db_node(&b, mock.make_node({.String}, {pattern = "^[0-9]+$"}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		p1 := mock.db_node(&b, mock.make_node({.Array}, {min_items = 2}))
		p2 := mock.make_node({.Array})
		p2.array = mock.db_arr(&b, rules.Array{items = digit_str})
		held_arr := mock.make_node({.Array})
		held_arr.all_of = mock.db_ids(&b, p1, mock.db_node(&b, p2))

		inner := mock.make_node({.Object})
		inner.object = mock.db_obj(&b, rules.Object{
			members = {
				{name = "a", node = mock.db_node(&b, held_arr), required = true},
				{name = "b", node = str_n},
			},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "r", node = mock.db_node(&b, inner), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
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
		multi := mock.make_node({.Array, .String})
		multi.array = mock.db_arr(&b, rules.Array{items = digit_str})
		inner := mock.make_node({.Object})
		inner.object = mock.db_obj(&b, rules.Object{
			members = {{name = "a", node = mock.db_node(&b, multi), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "r", node = mock.db_node(&b, inner), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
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
		arr_n := mock.make_node({.Array}, {min_items = 2})
		arr_n.array = mock.db_arr(&b, rules.Array{items = digit_str})
		arm0 := mock.make_node({.Object})
		arm0.object = mock.db_obj(&b, rules.Object{
			members = {{name = "a", node = mock.db_node(&b, arr_n), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		arm1 := mock.make_node({.Object})
		arm1.object = mock.db_obj(&b, rules.Object{
			members = {{name = "b", node = str_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		fac := mock.make_node({.Object})
		fac.any_of = mock.db_ids(&b, mock.db_node(&b, arm0), mock.db_node(&b, arm1))
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "r", node = mock.db_node(&b, fac), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"a":"1","a":"2"}}`, true)
		expect_group(t, &plan, `{"r":{"a":"1","a":"bad"}}`, false)
		expect_group(t, &plan, `{"r":{"b":"hi"}}`, true)
	}
	{
		// 4d. `minProperties`/`maxProperties` counts distinct names (NOT repeated sibling count)!
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}))
		arr_n := mock.make_node({.Array})
		arr_n.array = mock.db_arr(&b, rules.Array{items = str_n})
		inner := mock.make_node({.Object}, {min_members = 1, max_members = u64(1)})
		inner.object = mock.db_obj(&b, rules.Object{
			additional = mock.db_node(&b, arr_n),
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "r", node = mock.db_node(&b, inner), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Two `<x>` siblings group into 1 member `"x"` -> passes `maxProperties: 1`!
		expect_group(t, &plan, `{"r":{"x":"1","x":"2"}}`, true)
		// Two distinct tags `<x>` and `<y>` -> 2 members -> fails `maxProperties: 1`!
		expect_group(t, &plan, `{"r":{"x":"1","y":"2"}}`, false)
	}
	{
		// 4e. Named unconstrained member (`collects_markup == false`) with `minProperties: 2`:
		// repeated `<x>` must NOT inflate `f.count` to 2!
		b := mock.db_init()
		any_n := mock.db_node(&b, mock.make_node())
		inner := mock.make_node({.Object}, {min_members = 2})
		inner.object = mock.db_obj(&b, rules.Object{
			members = {{name = "x", node = any_n}, {name = "y", node = any_n}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "r", node = mock.db_node(&b, inner), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_group(t, &plan, `{"r":{"x":"1","x":"2"}}`, false)
		expect_group(t, &plan, `{"r":{"x":"1","y":"2"}}`, true)
	}

	// Audit #5: `scalar_passes_leaf` must return `false` when `h.fatal != .None` (no bogus `.Not_Allowed` in `sink.entries`)!
	{
		b := mock.db_init()
		// Backreference pattern forces backtracker (bypasses DFA), tripping step budget inside `not`!
		pat_n := mock.db_node(&b, mock.make_node({.String}, {pattern = "^(a+)\\1+b$"}))
		root := mock.make_node()
		root.not = pat_n
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		opts := check.Options{budget = {steps = 5}}
		res := mock.check_text(`"aaaaaaaaaaaaaaaaaaaaaaaa!"`, &plan, &mock.FMT, opts, &sink)
		defer check.result_destroy(&res)
		testing.expect(t, !res.valid)
		testing.expect_value(t, res.err.kind, check.Error_Kind.Exceeded)
		testing.expect_value(t, len(sink.entries), 0)
	}
}

@(test)
polish_b_regression_tests :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. [HIGH] Combined `const` + `enum` with container operands: `{const: {"a": 1}, enum: [{"a": 1}, {"b": 2}]}`.
	{
		b := mock.db_init()
		obj_a := [1]rules.Member_Value{{key = "a", value = i64(1)}}
		obj_b := [1]rules.Member_Value{{key = "b", value = i64(2)}}
		root := mock.make_node()
		root.const_of = rules.Value(obj_a[:])
		root.has_enum = true
		root.enum_of = mock.db_vals(&b, rules.Value(obj_a[:]), rules.Value(obj_b[:]))
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_check(t, &plan, `{"a": 1}`, true)
		expect_check(t, &plan, `{"b": 2}`, false)
		expect_check(t, &plan, `{"a": 2}`, false)
	}

	// 2. [HIGH] `.Group` synthetic array builder preserves `facts` & `present` (attributes/namespaces on grouped elements).
	{
		b := mock.db_init()
		str_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 1}))
		item_n := mock.make_node({.Object})
		item_n.object = mock.db_obj(&b, rules.Object{
			members = {{name = "v", node = str_n, required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		item_idx := mock.db_node(&b, item_n)
		arr_n := mock.make_node({.Array}, {min_items = 2, unique = true})
		arr_n.array = mock.db_arr(&b, rules.Array{items = item_idx, contains = item_idx})
		inner := mock.make_node({.Object})
		inner.object = mock.db_obj(&b, rules.Object{
			members = {{name = "item", node = mock.db_node(&b, arr_n), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		root := mock.make_node({.Object})
		root.object = mock.db_obj(&b, rules.Object{
			members = {{name = "r", node = mock.db_node(&b, inner), required = true}},
			additional = rules.NONE,
			keys = rules.NONE,
		})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Repeated `item` members pass through `build_synthetic_array_doc`.
		expect_group(t, &plan, `{"r":{"item":{"v":"alpha"},"item":{"v":"beta"}}}`, true)
		expect_group(t, &plan, `{"r":{"item":{"v":"same"},"item":{"v":"same"}}}`, false)
		expect_group(t, &plan, `{"r":{"item":{"v":"ok"},"item":{"v":""}}}`, false)
	}

	// 3. [HIGH] Verdict (`sink == nil`) vs Error (`sink != nil`) parity on deterministic `.Held` `Apply` subchecks.
	{
		expect_verdict_error_parity :: proc(t: ^testing.T, plan: ^check.Plan, input: string, want_kind: check.Error_Kind, want_kw, want_inst: string) {
			rv := mock.check_text(input, plan)
			defer check.result_destroy(&rv)
			testing.expect(t, !rv.valid)

			sink: check.Sink
			check.sink_init(&sink)
			defer check.sink_destroy(&sink)
			rs := mock.check_text(input, plan, &mock.FMT, {}, &sink)
			defer check.result_destroy(&rs)
			testing.expect(t, !rs.valid)
			testing.expect(t, len(sink.entries) > 0)

			testing.expect_value(t, rv.err.kind, want_kind)
			testing.expect_value(t, rv.err.keyword, want_kw)
			testing.expect_value(t, rv.err.instance_location, want_inst)
			testing.expect_value(t, rv.err.kind, rs.err.kind)
			testing.expect_value(t, rv.err.keyword, rs.err.keyword)
			testing.expect_value(t, rv.err.instance_location, rs.err.instance_location)
			testing.expect_value(t, rv.err.keyword_location, rs.err.keyword_location)
		}

		// 3a. `if`/`then`/`else` deterministic body subcheck (scalar -> non-factored `.Held`)
		{
			b := mock.db_init()
			test_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "0"}))
			then_n := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "10"}))
			else_n := mock.db_node(&b, mock.make_node({.String}, {min_length = 4}))
			root := mock.make_node()
			root.cond = {test = test_n, then = then_n, other = else_n}
			b.d.root = mock.db_node(&b, root)
			plan, err := check.compile(&b.d)
			rules.description_destroy(&b.d)
			testing.expect_value(t, err.kind, check.Error_Kind.None)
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
			dep_obj := mock.make_node({.Object})
			dep_obj.object = mock.db_obj(&b, rules.Object{
				members = {{name = "b", node = str_min, required = true}},
				additional = rules.NONE,
				keys = rules.NONE,
			})
			pn_not := mock.db_node(&b, mock.make_node({.String}, {pattern = "^_forbidden$"}))
			pn := mock.make_node({.String})
			pn.not = pn_not
			root := mock.make_node({.Object})
			root.object = mock.db_obj(&b, rules.Object{
				dependents = {{name = "a", node = mock.db_node(&b, dep_obj)}},
				additional = rules.NONE,
				keys = mock.db_node(&b, pn),
			})
			b.d.root = mock.db_node(&b, root)
			plan, err := check.compile(&b.d)
			rules.description_destroy(&b.d)
			testing.expect_value(t, err.kind, check.Error_Kind.None)
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `{"a": 1, "b": "abcd"}`, true)
			expect_verdict_error_parity(t, &plan, `{"a": 1, "b": "xy"}`, .Too_Short, "minLength", "/b")
		}

		// 3c. `patternProperties` (>4 patterns -> non-factored `.Patterns`) deterministic subcheck
		{
			b := mock.db_init()
			num_max := mock.db_node(&b, mock.make_node({.Integer}, {maximum = "5"}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			root := mock.make_node({.Object})
			root.object = mock.db_obj(&b, rules.Object{
				patterns = {
					{expression = "^n_", node = num_max},
					{expression = "^a_", node = str_n},
					{expression = "^b_", node = str_n},
					{expression = "^c_", node = str_n},
					{expression = "^d_", node = str_n},
				},
				additional = rules.NONE,
				keys = rules.NONE,
			})
			b.d.root = mock.db_node(&b, root)
			plan, err := check.compile(&b.d)
			rules.description_destroy(&b.d)
			testing.expect_value(t, err.kind, check.Error_Kind.None)
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `{"n_1": 3, "a_1": "ok"}`, true)
			expect_verdict_error_parity(t, &plan, `{"n_1": 9}`, .Above_Maximum, "maximum", "/n_1")
		}

		// 3d. `unevaluatedProperties` & `unevaluatedItems` deterministic subchecks
		{
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_min := mock.db_node(&b, mock.make_node({.String}, {min_length = 3}))
			root := mock.make_node({.Object})
			root.object = mock.db_obj(&b, rules.Object{
				members = {{name = "ok", node = int_n}},
				additional = rules.NONE,
				keys = rules.NONE,
			})
			root.unevaluated_properties = str_min
			b.d.root = mock.db_node(&b, root)
			plan, err := check.compile(&b.d)
			rules.description_destroy(&b.d)
			testing.expect_value(t, err.kind, check.Error_Kind.None)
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
			b.d.root = mock.db_node(&b, root)
			plan, err := check.compile(&b.d)
			rules.description_destroy(&b.d)
			testing.expect_value(t, err.kind, check.Error_Kind.None)
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `[1, "abc"]`, true)
			expect_verdict_error_parity(t, &plan, `[1, "a"]`, .Too_Short, "minLength", "/1")
		}

		// 3e. Held `propertyNames` (with `not`) deterministic subcheck
		{
			b := mock.db_init()
			bad_key := mock.db_node(&b, mock.make_node({.String}, {pattern = "^bad"}))
			pn := mock.make_node({.String})
			pn.not = bad_key
			root := mock.make_node({.Object})
			root.object = mock.db_obj(&b, rules.Object{additional = rules.NONE, keys = mock.db_node(&b, pn)})
			b.d.root = mock.db_node(&b, root)
			plan, err := check.compile(&b.d)
			rules.description_destroy(&b.d)
			testing.expect_value(t, err.kind, check.Error_Kind.None)
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `{"good": 1}`, true)
			expect_verdict_error_parity(t, &plan, `{"bad_key": 1}`, .Not_Allowed, "not", "")
		}

		// 3f. Non-conjoined `allOf` + `$ref` deterministic subchecks (array with `uniqueItems` prevents conjoining)
		{
			b := mock.db_init()
			int_min := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "5"}))
			arr_ref := mock.make_node({.Array})
			arr_ref.array = mock.db_arr(&b, rules.Array{items = int_min})
			ref_idx := mock.db_node(&b, arr_ref)
			root := mock.make_node({.Array}, {unique = true})
			root.ref = ref_idx
			b.d.root = mock.db_node(&b, root)
			plan, err := check.compile(&b.d)
			rules.description_destroy(&b.d)
			testing.expect_value(t, err.kind, check.Error_Kind.None)
			defer check.plan_destroy(&plan)

			expect_check(t, &plan, `[5, 6]`, true)
			expect_verdict_error_parity(t, &plan, `[5, 2]`, .Below_Minimum, "minimum", "/1")
		}
	}

	// 7. [MEDIUM] Wide (>64 members) factored objects in a long array reuse pooled `seen_wide` without linear growth!
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		// Build two wide (>64 members) object arms for `anyOf` so factoring activates with `f.members > 64`.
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
		arm1 := mock.make_node({.Object})
		arm1.object = mock.db_obj(&b, rules.Object{members = m1, additional = rules.NONE, keys = rules.NONE})
		arm2 := mock.make_node({.Object})
		arm2.object = mock.db_obj(&b, rules.Object{members = m2, additional = rules.NONE, keys = rules.NONE})
		elem := mock.make_node({.Object})
		elem.any_of = mock.db_ids(&b, mock.db_node(&b, arm1), mock.db_node(&b, arm2))
		root := mock.make_node({.Array})
		root.array = mock.db_arr(&b, rules.Array{items = mock.db_node(&b, elem)})
		b.d.root = mock.db_node(&b, root)
		plan, err := check.compile(&b.d)
		rules.description_destroy(&b.d)
		testing.expect_value(t, err.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		// Build an array of 200 wide objects; with pooled `seen_wide`, memory stays tiny (~few KiB) instead of growing linearly!
		jb := strings.builder_make()
		defer strings.builder_destroy(&jb)
		strings.write_byte(&jb, '[')
		for i in 0 ..< 200 {
			if i > 0 {
				strings.write_byte(&jb, ',')
			}
			if i % 2 == 0 {
				strings.write_string(&jb, `{"k0":1,"k69":2}`)
			} else {
				strings.write_string(&jb, `{"k0":"a","k69":"b"}`)
			}
		}
		strings.write_byte(&jb, ']')
		js := strings.to_string(jb)
		res := mock.check_text(js, &plan, &mock.FMT, {budget = {memory = 64 * 1024}})
		defer check.result_destroy(&res)
		testing.expectf(t, res.valid, "wide factored array failed: %v", res.err.kind)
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
	b.d.root = mock.db_node(&b, mock.db_object(&b, {
		additional = rules.NONE,
		keys = rules.NONE,
		members = []rules.Member{{name = "a", node = int_n}, {name = "b", node = int_n}},
	}))
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	// Input has 5 tokens excluding `.End`: `{`, `"a"`, `"bad"`, `"b"`, `1`.
	r := mock.check_text(`{"a":"bad","b":1}`, &plan, opts = {dups = .Last, budget = {nodes = 5}})
	defer check.result_destroy(&r)
	testing.expect(t, !r.valid)
	testing.expect_value(t, r.err.kind, check.Error_Kind.Wrong_Kind)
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

	// `oneOf` over `{k: const "1"}` and `{k: const 1}` -> both arms accept `.Plain` `"1"`, so `oneOf` rejects.
	{
		b := mock.db_init()
		c_str := mock.make_node(rules.EVERY_KIND)
		c_str.const_of = rules.Value("1")
		c_num := mock.make_node(rules.EVERY_KIND)
		c_num.const_of = rules.Value(i64(1))
		arm0 := mock.db_node(&b, mock.db_object(&b, {
			additional = rules.NONE, keys = rules.NONE,
			members = []rules.Member{{name = "k", node = mock.db_node(&b, c_str), required = true}},
		}))
		arm1 := mock.db_node(&b, mock.db_object(&b, {
			additional = rules.NONE, keys = rules.NONE,
			members = []rules.Member{{name = "k", node = mock.db_node(&b, c_num), required = true}},
		}))
		root := mock.make_node({.Object})
		root.one_of = mock.db_ids(&b, arm0, arm1)
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		doc_one := make_plain_doc(t, `{"k":1}`)
		defer tape.destroy(&doc_one)
		r_verdict := check.check_document(&doc_one, &plan)
		defer check.result_destroy(&r_verdict)
		testing.expect(t, !r_verdict.valid)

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
		c3 := mock.make_node(rules.EVERY_KIND)
		c3.const_of = rules.Value(i64(3))
		arm0 := mock.db_node(&b, mock.db_object(&b, {
			additional = rules.NONE, keys = rules.NONE,
			members = []rules.Member{{name = "k", node = mock.db_node(&b, en), required = true}},
		}))
		arm1 := mock.db_node(&b, mock.db_object(&b, {
			additional = rules.NONE, keys = rules.NONE,
			members = []rules.Member{{name = "k", node = mock.db_node(&b, c3), required = true}},
		}))
		root := mock.make_node({.Object})
		root.one_of = mock.db_ids(&b, arm0, arm1)
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		doc_one := make_plain_doc(t, `{"k":1}`)
		defer tape.destroy(&doc_one)
		r1 := check.check_document(&doc_one, &plan)
		defer check.result_destroy(&r1)
		testing.expect(t, !r1.valid)

		doc_two := make_plain_doc(t, `{"k":2}`)
		defer tape.destroy(&doc_two)
		r2 := check.check_document(&doc_two, &plan)
		defer check.result_destroy(&r2)
		testing.expect(t, r2.valid)
	}
}
