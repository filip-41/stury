// Regression & oracle parity tests for factored non-`false` `unevaluatedProperties`/`unevaluatedItems`,
// 5-8 `patternProperties` masks, holding `propertyNames`, and repeated-key reread error sites.
package check_test

import "core:fmt"
import "core:strings"
import "core:testing"

import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
obj_node :: proc(
	b: ^mock.Desc_Builder,
	members: []rules.Member = nil,
	patterns: []rules.Pattern = nil,
	additional := rules.Node_Index(rules.NONE),
	keys := rules.Node_Index(rules.NONE),
	dependents: []rules.Dependent = nil,
	r := rules.Rules{},
	kinds := rules.Kinds{.Object},
) -> rules.Node_Index {
	return mock.db_node(b, mock.db_object(b, {members = members, patterns = patterns, additional = additional, keys = keys, dependents = dependents}, r = r, kinds = kinds))
}

@(private = "file")
arr_node :: proc(
	b: ^mock.Desc_Builder,
	prefix: []rules.Node_Index = nil,
	items := rules.Node_Index(rules.NONE),
	r := rules.Rules{},
	kinds := rules.Kinds{.Array},
) -> rules.Node_Index {
	n := mock.make_node(kinds, r)
	n.array = mock.db_arr(b, {prefix = prefix, items = items})
	return mock.db_node(b, n)
}

@(private = "file")
compile_root :: proc(t: ^testing.T, b: ^mock.Desc_Builder, root: rules.Node_Index, loc := #caller_location) -> check.Plan {
	b.d.root = root
	return mock.db_compile(t, b, loc = loc)
}

// Compares a factored plan against an unfactored oracle plan across stream/doc, verdict/sink, and `arm_errors`.
@(private = "file")
expect_factored_oracle_parity :: proc(
	t: ^testing.T,
	factored, oracle: ^check.Plan,
	inputs: []string,
	opts := check.Options{},
	strict_verdict_err := true,
	loc := #caller_location,
) {
	for input in inputs {
		r_o := mock.check_text(input, oracle, opts = opts)
		want_valid := r_o.valid
		check.result_destroy(&r_o)
		expect_check(t, factored, input, want_valid, opts, loc = loc)

		for arm_errors in ([?]bool{false, true}) {
			o := opts
			o.arm_errors = arm_errors
			sf, so: check.Sink
			check.sink_init(&sf)
			check.sink_init(&so)
			defer check.sink_destroy(&sf)
			defer check.sink_destroy(&so)
			rf := mock.check_text(input, factored, opts = o, sink = &sf)
			ro := mock.check_text(input, oracle, opts = o, sink = &so)
			defer check.result_destroy(&rf)
			defer check.result_destroy(&ro)
			testing.expectf(t, rf.valid == ro.valid, "%q arm_errors=%v: factored=%v oracle=%v", input, arm_errors, rf.valid, ro.valid, loc = loc)
			expect_entries_equal(t, sf.entries[:], so.entries[:], fmt.tprintf("%q arm_errors=%v", input, arm_errors), loc = loc)
			free_all(context.temp_allocator)
		}

		// Verdict-only first-error parity on invalid inputs.
		if !want_valid && strict_verdict_err {
			rf := mock.check_text(input, factored, opts = opts)
			ro := mock.check_text(input, oracle, opts = opts)
			defer check.result_destroy(&rf)
			defer check.result_destroy(&ro)
			testing.expectf(
				t,
				rf.err.kind == ro.err.kind && rf.err.keyword == ro.err.keyword && rf.err.instance_location == ro.err.instance_location && rf.err.keyword_location == ro.err.keyword_location,
				"%q verdict err mismatch:\n  factored=%v kw=%q inst=%q kwloc=%q\n  oracle  =%v kw=%q inst=%q kwloc=%q",
				input,
				rf.err.kind, rf.err.keyword, rf.err.instance_location, rf.err.keyword_location,
				ro.err.kind, ro.err.keyword, ro.err.instance_location, ro.err.keyword_location,
				loc = loc,
			)
		}
	}
}

@(test)
test_factored_non_false_unevaluated_properties :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Root non-false leaf `unevaluatedProperties` over `anyOf` + `if/then/else` + `$ref`.
	{
		build_plan :: proc(t: ^testing.T, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			str_min := mock.db_node(&b, mock.make_node({.String}, {min_length = 3}))
			const_a := mock.make_node(rules.EVERY_KIND)
			const_a.const_of = rules.Value(string("a"))
			const_a_n := mock.db_node(&b, const_a)

			ref_target := obj_node(&b, {{name = "shared", node = int_n}})
			ref_n := mock.make_node(rules.EVERY_KIND)
			ref_n.ref = ref_target
			ref_idx := mock.db_node(&b, ref_n)

			arm0 := obj_node(&b, {{name = "x", node = int_n, required = true}})
			arm1 := obj_node(&b, {{name = "y", node = str_n, required = true}})

			if_n := obj_node(&b, {{name = "kind", node = const_a_n, required = true}})
			then_n := obj_node(&b, {{name = "t_val", node = int_n}})
			else_n := obj_node(&b, {{name = "e_val", node = str_n}})

			root := mock.make_node({.Object}, {unique = unfactored})
			root.ref = ref_idx
			root.any_of = mock.db_ids(&b, arm0, arm1)
			root.cond = {test = if_n, then = then_n, other = else_n}
			root.unevaluated_properties = str_min
			b.d.root = mock.db_node(&b, root)
			return mock.db_compile(t, &b)
		}

		factored := build_plan(t, false)
		oracle := build_plan(t, true)
		defer check.plan_destroy(&factored)
		defer check.plan_destroy(&oracle)
		testing.expect(t, .Factored in factored.records[0].flags, "root non-false unevaluatedProperties should be factored")
		testing.expect(t, .Factored not_in oracle.records[0].flags, "oracle should stay unfactored")

		expect_factored_oracle_parity(t, &factored, &oracle, {
			`{"shared":1,"x":2,"kind":"a","t_val":3,"extra":"abcd"}`,
			`{"shared":1,"x":2,"kind":"a","t_val":3,"extra":"ab"}`,
			`{"shared":1,"x":2,"kind":"a","e_val":"ok"}`,
			`{"shared":1,"y":"hi","kind":"b","e_val":"ok","extra":"abcd"}`,
			`{"shared":1,"y":"hi","kind":"b","extra":99}`,
			`{"shared":1,"y":"hi","kind":"abc","e_val":"ok","extra":"abcd"}`,
			`{"shared":1,"x":"bad","y":"hi","extra":"xyz"}`,
			`{"shared":1,"x":"bad","extra":"ab"}`,
			`{"shared":1,"x":2,"extra":true}`,
			`{"shared":1,"x":2,"extra":{"nested":1}}`,
		})
	}

	// 2. Root container + held `unevaluatedProperties` schema (`{type: "object", properties: {z: {type: "integer"}}, required: ["z"]}`
	//    and `{anyOf: [{type: "string"}, {type: "integer"}]}`), including recursive `$ref: "#"`.
	{
		build_container_plan :: proc(t: ^testing.T, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			u_obj := obj_node(&b, {{name = "z", node = int_n, required = true}})
			arm0 := obj_node(&b, {{name = "a", node = obj_node(&b, {{name = "inner", node = str_n}})}})
			arm1 := obj_node(&b, {{name = "b", node = int_n, required = true}})
			root := mock.make_node({.Object}, {unique = unfactored})
			root.one_of = mock.db_ids(&b, arm0, arm1)
			root.unevaluated_properties = u_obj
			b.d.root = mock.db_node(&b, root)
			return mock.db_compile(t, &b)
		}

		factored := build_container_plan(t, false)
		oracle := build_container_plan(t, true)
		defer check.plan_destroy(&factored)
		defer check.plan_destroy(&oracle)
		testing.expect(t, .Factored in factored.records[0].flags, "container unevaluatedProperties should be factored")

		expect_factored_oracle_parity(t, &factored, &oracle, {
			`{"a":{"inner":"ok"},"extra":{"z":1}}`,
			`{"a":{"inner":"ok"},"extra":{"z":"bad"}}`,
			`{"a":{"inner":"ok"},"extra":{}}`,
			`{"a":{"inner":"ok"},"extra":123}`,
			`{"b":1,"a":{"inner":"ok"}}`,
			`{"b":1,"a":{"z":5}}`,
			`{"b":1,"a":{"inner":123,"z":5}}`,
		})
	}

	// 3. Nested non-false `unevaluatedProperties` & `unevaluatedProperties: true` propagating annotations to outer `unevaluatedProperties: false`.
	{
		build_nested_plan :: proc(t: ^testing.T, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			bool_n := mock.db_node(&b, mock.make_node({.Bool}))
			false_n := mock.db_node(&b, mock.make_node({}))
			true_n := mock.db_node(&b, mock.make_node(rules.EVERY_KIND))

			arm0 := mock.db_object(&b, {members = {{name = "a", node = int_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
			arm0.unevaluated_properties = str_n
			arm0_n := mock.db_node(&b, arm0)

			arm1 := mock.db_object(&b, {members = {{name = "b", node = bool_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
			arm1_n := mock.db_node(&b, arm1)

			arm2 := mock.db_object(&b, {members = {{name = "c", node = int_n, required = true}}, additional = rules.NONE, keys = rules.NONE})
			arm2.unevaluated_properties = true_n
			arm2_n := mock.db_node(&b, arm2)

			root := mock.make_node({.Object}, {unique = unfactored})
			root.any_of = mock.db_ids(&b, arm0_n, arm1_n, arm2_n)
			root.unevaluated_properties = false_n
			b.d.root = mock.db_node(&b, root)
			return mock.db_compile(t, &b)
		}

		factored := build_nested_plan(t, false)
		oracle := build_nested_plan(t, true)
		defer check.plan_destroy(&factored)
		defer check.plan_destroy(&oracle)
		testing.expect(t, .Factored in factored.records[0].flags, "nested non-false unevaluatedProperties should be factored")

		expect_factored_oracle_parity(t, &factored, &oracle, {
			`{"a":1,"extra":"ok"}`,
			`{"a":1,"extra":99}`,
			`{"b":true}`,
			`{"b":true,"extra":"not_eval"}`,
			`{"c":1,"anything":[1,2,3]}`,
			`{"a":1,"b":true,"extra":"ok"}`,
			`{"a":1,"b":true,"extra":99}`,
		})
	}

	// 4. Nested non-false `unevaluatedProperties` inside `allOf` + `not` + recursive `$ref: "#"`.
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		root_idx := mock.db_node(&b, mock.make_node({.Object}))
		ref_root := mock.make_node(rules.EVERY_KIND)
		ref_root.ref = root_idx
		ref_root_n := mock.db_node(&b, ref_root)

		c0 := obj_node(&b, {{name = "id", node = int_n, required = true}})
		c1 := obj_node(&b, {{name = "tag", node = str_n}})
		b.d.nodes[root_idx].all_of = mock.db_ids(&b, c0, c1)
		b.d.nodes[root_idx].unevaluated_properties = ref_root_n
		b.d.root = root_idx
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)
		testing.expect(t, .Factored in plan.records[0].flags, "recursive unevaluatedProperties should be factored")

		expect_check(t, &plan, `{"id":1,"tag":"root","child":{"id":2,"leaf":{"id":3}}}`, true)
		expect_check(t, &plan, `{"id":1,"child":{"id":"bad"}}`, false)
		expect_check(t, &plan, `{"id":1,"child":{"tag":"missing_id"}}`, false)
	}
}

@(test)
test_factored_non_false_unevaluated_items :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Root non-false leaf `unevaluatedItems` with `prefixItems`, `anyOf`, and `contains` (`evaluates_contains = true`).
	{
		build_arr_plan :: proc(t: ^testing.T, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			bool_n := mock.db_node(&b, mock.make_node({.Bool}))

			arm0 := arr_node(&b, prefix = {int_n, int_n})
			arm1 := arr_node(&b, prefix = {str_n})

			root := mock.make_node({.Array})
			arr := rules.Array{items = rules.NONE, contains = str_n, min_contains = u64(1), max_contains = u64(2), evaluates_contains = true}
			if unfactored {
				ms := make([]string, 1)
				ms[0] = "__force_unfactored__"
				ks := make([]rules.Key_Constraint, 1)
				ks[0] = {members = ms}
				arr.keys = ks
			}
			root.array = mock.db_arr(&b, arr)
			root.any_of = mock.db_ids(&b, arm0, arm1)
			root.unevaluated_items = bool_n
			b.d.root = mock.db_node(&b, root)
			return mock.db_compile(t, &b)
		}

		factored := build_arr_plan(t, false)
		oracle := build_arr_plan(t, true)
		defer check.plan_destroy(&factored)
		defer check.plan_destroy(&oracle)
		testing.expect(t, .Factored in factored.records[0].flags, "non-false unevaluatedItems should be factored")
		testing.expect(t, .Factored not_in oracle.records[0].flags, "array oracle should stay unfactored")

		expect_factored_oracle_parity(t, &factored, &oracle, {
			`[1, 2, "hit", true]`,
			`["first", true, false]`,
			`["first", "second", true]`,
			`[1, 2, "hit", 99]`,
			`["first", 42]`,
			`["first", {"k":1}]`,
		})
		expect_factored_oracle_parity(t, &factored, &oracle, {
			`["first", "second", "third", true]`,
			`[1, 2, true]`,
		}, strict_verdict_err = false)
	}

	// 2. Container schema in `unevaluatedItems` + nested `unevaluatedItems` propagating annotations to outer `unevaluatedItems: false`.
	{
		build_nested_arr :: proc(t: ^testing.T, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			false_n := mock.db_node(&b, mock.make_node({}))
			elem_obj := obj_node(&b, {{name = "v", node = int_n, required = true}})

			arm0 := mock.make_node({.Array})
			arm0.array = mock.db_arr(&b, {prefix = {int_n}, items = rules.NONE})
			arm0.unevaluated_items = elem_obj
			arm0_n := mock.db_node(&b, arm0)

			arm1 := arr_node(&b, prefix = {str_n})

			root := mock.make_node({.Array})
			if unfactored {
				ms := make([]string, 1)
				ms[0] = "__force_unfactored__"
				ks := make([]rules.Key_Constraint, 1)
				ks[0] = {members = ms}
				root.array = mock.db_arr(&b, {items = rules.NONE, keys = ks})
			}
			root.any_of = mock.db_ids(&b, arm0_n, arm1)
			root.unevaluated_items = false_n
			b.d.root = mock.db_node(&b, root)
			return mock.db_compile(t, &b)
		}

		factored := build_nested_arr(t, false)
		oracle := build_nested_arr(t, true)
		defer check.plan_destroy(&factored)
		defer check.plan_destroy(&oracle)
		testing.expect(t, .Factored in factored.records[0].flags, "nested container unevaluatedItems should be factored")

		expect_factored_oracle_parity(t, &factored, &oracle, {
			`[1, {"v": 2}, {"v": 3}]`,
			`[1, {"v": "bad"}]`,
			`["only"]`,
			`["only", {"v": 2}]`,
			`[1, {}]`,
		})
	}
}

@(test)
test_factored_five_to_eight_pattern_properties :: proc(t: ^testing.T) {
	util.deadline(t)

	// Test 5, 6, 7, and 8 distinct overlapping patterns across `allOf` + `anyOf` + `unevaluatedProperties: false`
	// (including `cls >= 64` for 7-8 patterns hitting `unknown_hi`), and verify 9 patterns cleanly bails.
	for n_pats in 5 ..= 9 {
		build_pat_plan :: proc(t: ^testing.T, n_pats: int, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			int_pos := mock.db_node(&b, mock.make_node({.Integer}, {minimum = "1"}))
			int_even := mock.db_node(&b, mock.make_node({.Integer}, {multiple_of = "2"}))
			false_n := mock.db_node(&b, mock.make_node({}))

			// Patterns that can overlap: `^p0`, `^p1`, ..., plus shared substring patterns `.*_e$` and `.*_hi$`.
			exprs := [9]string{
				"^p0", "^p1", "^p2", "^p3", "^p4", "^p5", ".*_e$", ".*_hi$", "^p8",
			}
			first_n := n_pats / 2
			pats0 := make([]rules.Pattern, first_n, context.temp_allocator)
			pats1 := make([]rules.Pattern, n_pats - first_n, context.temp_allocator)
			for i in 0 ..< first_n {
				pats0[i] = {expression = exprs[i], node = int_pos}
			}
			for i in first_n ..< n_pats {
				pats1[i - first_n] = {expression = exprs[i], node = int_even if i == 6 else int_pos}
			}
			c0 := obj_node(&b, patterns = pats0)
			c1 := obj_node(&b, patterns = pats1)
			root := mock.make_node({.Object}, {unique = unfactored})
			root.all_of = mock.db_ids(&b, c0, c1)
			root.unevaluated_properties = false_n
			b.d.root = mock.db_node(&b, root)
			return mock.db_compile(t, &b)
		}

		factored := build_pat_plan(t, n_pats, false)
		oracle := build_pat_plan(t, n_pats, true)
		defer check.plan_destroy(&factored)
		defer check.plan_destroy(&oracle)

		if n_pats <= 8 {
			testing.expectf(t, .Factored in factored.records[0].flags, "%d patterns should be factored", n_pats)
		} else {
			testing.expectf(t, .Factored not_in factored.records[0].flags, "%d patterns should bail to unfactored", n_pats)
		}

		expect_factored_oracle_parity(t, &factored, &oracle, {
			`{"p0_a":2,"p4_b":4}`,
			`{"p0_a":0}`,
			`{"p0_e":4}`,
			`{"p0_e":3}`,
			`{"p0_e_hi":6}`,
			`{"p0_e_hi":5}`,
			`{"p5_hi":2}`,
			`{"unknown_key":2}`,
			`{"p8_x":2}`,
		})
	}
}

@(test)
test_factored_holding_property_names :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Holding `propertyNames` with `anyOf`, `oneOf`, and `not` (combined with `allOf` and `$ref`).
	{
		build_pn_plan :: proc(t: ^testing.T, kind: int, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			pn := mock.make_node({.String})
			switch kind {
			case 0: // anyOf
				a0 := mock.db_node(&b, mock.make_node({.String}, {pattern = "^id_"}))
				a1 := mock.db_node(&b, mock.make_node({.String}, {min_length = 5}))
				pn.any_of = mock.db_ids(&b, a0, a1)
			case 1: // oneOf
				a0 := mock.db_node(&b, mock.make_node({.String}, {pattern = "^a"}))
				a1 := mock.db_node(&b, mock.make_node({.String}, {pattern = "z$"}))
				pn.one_of = mock.db_ids(&b, a0, a1)
			case 2: // not
				pn.not = mock.db_node(&b, mock.make_node({.String}, {pattern = "^_"}))
			}
			pn_target := mock.db_node(&b, pn)
			pn_ref := mock.make_node(rules.EVERY_KIND)
			pn_ref.ref = pn_target
			pn_ref_n := mock.db_node(&b, pn_ref)

			root := mock.db_object(&b, {members = {{name = "id_1", node = int_n}}, keys = pn_ref_n}, r = {unique = unfactored})
			b.d.root = mock.db_node(&b, root)
			return mock.db_compile(t, &b)
		}

		// kind 0: anyOf (^id_ OR minLength 5)
		{
			f0, o0 := build_pn_plan(t, 0, false), build_pn_plan(t, 0, true)
			defer check.plan_destroy(&f0); defer check.plan_destroy(&o0)
			testing.expect(t, .Factored in f0.records[0].flags, "anyOf propertyNames should be factored")
			expect_factored_oracle_parity(t, &f0, &o0, {
				`{"id_1":1,"hello":2}`,
				`{"id_1":"bad","hello":2}`,
				`{"bad":1}`,
				`{"id_1":1,"x":2}`,
			})
		}

		// kind 1: oneOf (^a XOR z$)
		{
			f1, o1 := build_pn_plan(t, 1, false), build_pn_plan(t, 1, true)
			defer check.plan_destroy(&f1); defer check.plan_destroy(&o1)
			testing.expect(t, .Factored in f1.records[0].flags, "oneOf propertyNames should be factored")
			expect_factored_oracle_parity(t, &f1, &o1, {
				`{"abc":1,"xyz":2}`,
				`{"abz":1}`,
				`{"mid":1}`,
			})
		}

		// kind 2: not (^_)
		{
			f2, o2 := build_pn_plan(t, 2, false), build_pn_plan(t, 2, true)
			defer check.plan_destroy(&f2); defer check.plan_destroy(&o2)
			testing.expect(t, .Factored in f2.records[0].flags, "not propertyNames should be factored")
			expect_factored_oracle_parity(t, &f2, &o2, {
				`{"id_1":1,"ok":2}`,
				`{"_secret":1}`,
				`{"id_1":"bad","_secret":1}`,
			})
		}
	}
}

@(test)
test_repeated_key_shared_held_branch_site :: proc(t: ^testing.T) {
	util.deadline(t)

	// Two sibling branches (`first` and `second`) share the same `$ref` (hitting `b.held` cache) to:
	// (a) a factored `oneOf` with an inner object whose repeated key is skipped during the factored pass and hit in `replay_factored`,
	// (b) a `oneOf` with `obj_arm` redirecting to a factored object with `unevaluatedProperties: false`.
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		inner_obj := obj_node(&b, {{name = "k", node = int_n, required = true}})
		arm0 := obj_node(&b, {{name = "x", node = int_n, required = true}, {name = "inner", node = inner_obj}})
		arm1 := obj_node(&b, {{name = "y", node = str_n, required = true}})
		shared := mock.make_node({.Object})
		shared.one_of = mock.db_ids(&b, arm0, arm1)
		shared_n := mock.db_node(&b, shared)

		ref_a := mock.make_node(rules.EVERY_KIND); ref_a.ref = shared_n
		ref_b := mock.make_node(rules.EVERY_KIND); ref_b.ref = shared_n

		plan := compile_root(t, &b, obj_node(&b, {
			{name = "first", node = mock.db_node(&b, ref_a)},
			{name = "second", node = mock.db_node(&b, ref_b)},
		}))
		defer check.plan_destroy(&plan)

		// Verify repeated key inside skipped `inner` on `second` reports `/properties/second/$ref/...` (never `first`).
		inputs := [?]string{
			`{"first":{"x":1},"second":{"x":"bad","inner":{"k":"bad","k":1}}}`,
			`{"second":{"x":"bad","inner":{"k":"bad","k":1}}}`,
			`{"first":{"x":1},"second":{"x":1,"x":"bad"}}`,
			`{"first":{"x":1},"second":{"x":"bad","x":1}}`,
			`{"first":{"x":1},"second":{}}`,
		}
		for input in inputs {
			for dups in ([?]tape.Duplicates{.Last, .First}) {
				doc, derr := mock.build_text(input, &mock.FMT, {dups = dups})
				testing.expectf(t, derr == nil, "build %s: %v", input, derr)
				defer tape.destroy(&doc)

				for arm_errors in ([?]bool{false, true}) {
					opts := check.Options{dups = dups, arm_errors = arm_errors}
					s_doc, s_str: check.Sink
					check.sink_init(&s_doc); check.sink_init(&s_str)
					defer check.sink_destroy(&s_doc); defer check.sink_destroy(&s_str)

					rd := check.check_document(&doc, &plan, opts, &s_doc)
					rs := mock.check_text(input, &plan, &mock.FMT, opts, &s_str)
					rns := mock.check_text(input, &plan, &mock.FMT, opts)
					defer check.result_destroy(&rd)
					defer check.result_destroy(&rs)
					defer check.result_destroy(&rns)

					testing.expectf(t, rs.valid == rd.valid && rns.valid == rd.valid, "%s dups=%v arm=%v: str=%v ns=%v doc=%v", input, dups, arm_errors, rs.valid, rns.valid, rd.valid)
					expect_entries_equal(t, s_str.entries[:], s_doc.entries[:], fmt.tprintf("%s dups=%v arm=%v", input, dups, arm_errors))
					if !rd.valid {
						for e in s_str.entries {
							testing.expectf(t, strings.has_prefix(e.keyword_location, "/properties/second/$ref/"), "%s dups=%v arm=%v: wrong branch site %q", input, dups, arm_errors, e.keyword_location)
						}
						testing.expectf(t, strings.has_prefix(rns.err.keyword_location, "/properties/second/$ref/"), "%s dups=%v verdict: wrong branch site %q", input, dups, rns.err.keyword_location)
					}
					free_all(context.temp_allocator)
				}
			}
		}

		// Verify `oneOf` failing on `required` at close reports `.No_Arm` (not `.Many_Arms`) in verdict-only mode!
		r_empty := mock.check_text(`{"first":{"x":1},"second":{}}`, &plan)
		defer check.result_destroy(&r_empty)
		testing.expectf(t, !r_empty.valid && r_empty.err.kind == .No_Arm && r_empty.err.keyword == "oneOf" && r_empty.err.keyword_location == "/properties/second/$ref/oneOf",
			"empty oneOf verdict err: %v kw=%q loc=%q", r_empty.err.kind, r_empty.err.keyword, r_empty.err.keyword_location)
	}

	// Shared `obj_arm` redirect to factored object with `unevaluatedProperties: false`.
	{
		b := mock.db_init()
		int_n := mock.db_node(&b, mock.make_node({.Integer}))
		str_n := mock.db_node(&b, mock.make_node({.String}))
		false_n := mock.db_node(&b, mock.make_node({}))
		obj_arm := mock.make_node({.Object})
		obj_arm.all_of = mock.db_ids(&b,
			obj_node(&b, {{name = "x", node = int_n, required = true}}),
			obj_node(&b, {{name = "y", node = str_n}}),
		)
		obj_arm.unevaluated_properties = false_n
		shared := mock.make_node(rules.EVERY_KIND)
		shared.one_of = mock.db_ids(&b, str_n, mock.db_node(&b, obj_arm))
		shared_n := mock.db_node(&b, shared)

		ref_a := mock.make_node(rules.EVERY_KIND); ref_a.ref = shared_n
		ref_b := mock.make_node(rules.EVERY_KIND); ref_b.ref = shared_n

		plan := compile_root(t, &b, obj_node(&b, {
			{name = "first", node = mock.db_node(&b, ref_a)},
			{name = "second", node = mock.db_node(&b, ref_b)},
		}))
		defer check.plan_destroy(&plan)

		for input in ([?]string{
			`{"first":"ok","second":{"x":1,"extra":2}}`,
			`{"first":"ok","second":{"x":1,"x":2,"extra":3}}`,
			`{"second":{"x":1,"extra":2,"extra":3}}`,
		}) {
			for dups in ([?]tape.Duplicates{.Last, .First}) {
				r := mock.check_text(input, &plan, opts = {dups = dups})
				defer check.result_destroy(&r)
				testing.expectf(t, !r.valid && strings.has_prefix(r.err.keyword_location, "/properties/second/$ref/"),
					"%s dups=%v: valid=%v kwloc=%q", input, dups, r.valid, r.err.keyword_location)
			}
		}
	}
}

@(test)
test_factored_unevaluated_nested_and_closing_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Nested `unevaluatedItems` marks array prefix indices `0 ..< len(fa.prefix)` as evaluated.
	{
		build_nested_prefix_arr :: proc(t: ^testing.T, inner_true: bool, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			num_n := mock.db_node(&b, mock.make_node({.Number, .Integer}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			bool_n := mock.db_node(&b, mock.make_node({.Bool}))
			true_n := mock.db_node(&b, mock.make_node(rules.EVERY_KIND))
			false_n := mock.db_node(&b, mock.make_node({}))

			c0 := mock.make_node({.Array})
			c0.unevaluated_items = true_n if inner_true else str_n
			c0_n := mock.db_node(&b, c0)

			arm0 := arr_node(&b, prefix = {num_n})
			arm1 := mock.db_node(&b, mock.make_node({.Array}, {min_items = 0}))
			c1 := mock.make_node({.Array})
			c1.any_of = mock.db_ids(&b, arm0, arm1)
			c1_n := mock.db_node(&b, c1)

			root := mock.make_node({.Array})
			if unfactored {
				ms := make([]string, 1)
				ms[0] = "__force_unfactored__"
				ks := make([]rules.Key_Constraint, 1)
				ks[0] = {members = ms}
				root.array = mock.db_arr(&b, {items = rules.NONE, keys = ks})
			}
			root.all_of = mock.db_ids(&b, c0_n, c1_n)
			root.unevaluated_items = false_n if inner_true else bool_n
			return compile_root(t, &b, mock.db_node(&b, root))
		}

		// 1a: inner `unevaluatedItems: true`, outer `unevaluatedItems: false`.
		{
			f, o := build_nested_prefix_arr(t, true, false), build_nested_prefix_arr(t, true, true)
			defer check.plan_destroy(&f); defer check.plan_destroy(&o)
			testing.expect(t, .Factored in f.records[0].flags, "nested unevaluatedItems: true should be factored")
			testing.expect(t, .Factored not_in o.records[0].flags, "oracle should stay unfactored")
			expect_factored_oracle_parity(t, &f, &o, {`["hello"]`, `[42]`, `["hello", 99]`, `[]`})
		}

		// 1b: inner `unevaluatedItems: {type: string}`, outer `unevaluatedItems: {type: boolean}`.
		{
			f, o := build_nested_prefix_arr(t, false, false), build_nested_prefix_arr(t, false, true)
			defer check.plan_destroy(&f); defer check.plan_destroy(&o)
			testing.expect(t, .Factored in f.records[0].flags, "nested unevaluatedItems schema should be factored")
			testing.expect(t, .Factored not_in o.records[0].flags, "oracle should stay unfactored")
			expect_factored_oracle_parity(t, &f, &o, {`["hello"]`, `[42]`, `["hello", "world"]`, `[]`})
			expect_factored_oracle_parity(t, &f, &o, {`[true]`, `[42, true]`}, strict_verdict_err = false)
		}
	}

	// 2. `open_container_type_err` on a live closing schema must still enforce count leaves (`minProperties` / `minItems`).
	{
		// 2a: object `minProperties: 2` under `if/then` + array `unevaluatedProperties`.
		build_obj_count :: proc(t: ^testing.T, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			num_n := mock.db_node(&b, mock.make_node({.Number, .Integer}))
			min2_obj := mock.db_node(&b, mock.make_node(rules.EVERY_KIND, {min_members = 2}))
			cond := obj_node(&b, {{name = "flag", node = mock.db_node(&b, mock.make_node(rules.EVERY_KIND)), required = true}})
			th := obj_node(&b, {{name = "a", node = min2_obj}})
			u_arr := arr_node(&b, items = num_n)

			root := mock.make_node({.Object}, {unique = unfactored})
			root.cond = {test = cond, then = th}
			root.unevaluated_properties = u_arr
			return compile_root(t, &b, mock.db_node(&b, root))
		}

		fo, oo := build_obj_count(t, false), build_obj_count(t, true)
		defer check.plan_destroy(&fo); defer check.plan_destroy(&oo)
		testing.expect(t, .Factored in fo.records[0].flags, "object count + closing should be factored")
		testing.expect(t, .Factored not_in oo.records[0].flags, "oracle should stay unfactored")
		expect_factored_oracle_parity(t, &fo, &oo, {
			`{"flag":1,"a":{"x":1,"y":2}}`,
			`{"a":[1,2]}`,
			`{"a":{"x":1}}`,
			`{"a":[1,"bad"]}`,
		})
		expect_factored_oracle_parity(t, &fo, &oo, {`{"flag":1,"a":{"x":1}}`}, strict_verdict_err = false)

		// 2b: array `minItems: 2` under `if/then` + object `unevaluatedItems`.
		build_arr_count :: proc(t: ^testing.T, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			min2_arr := mock.db_node(&b, mock.make_node(rules.EVERY_KIND, {min_items = 2}))
			cond := mock.db_node(&b, mock.make_node({.Array}, {min_items = 1}))
			th := arr_node(&b, prefix = {min2_arr})
			u_obj := obj_node(&b, {{name = "k", node = mock.db_node(&b, mock.make_node(rules.EVERY_KIND)), required = true}})

			root := mock.make_node({.Array})
			if unfactored {
				ms := make([]string, 1)
				ms[0] = "__force_unfactored__"
				ks := make([]rules.Key_Constraint, 1)
				ks[0] = {members = ms}
				root.array = mock.db_arr(&b, {items = rules.NONE, keys = ks})
			}
			root.cond = {test = cond, then = th}
			root.unevaluated_items = u_obj
			return compile_root(t, &b, mock.db_node(&b, root))
		}

		fa, oa := build_arr_count(t, false), build_arr_count(t, true)
		defer check.plan_destroy(&fa); defer check.plan_destroy(&oa)
		testing.expect(t, .Factored in fa.records[0].flags, "array count + closing should be factored")
		testing.expect(t, .Factored not_in oa.records[0].flags, "oracle should stay unfactored")
		expect_factored_oracle_parity(t, &fa, &oa, {
			`[[1,2]]`,
			`[[1,2],{"k":1}]`,
			`[[1,2],[9]]`,
			`[]`,
		})
		expect_factored_oracle_parity(t, &fa, &oa, {`[[1]]`}, strict_verdict_err = false)
	}

	// 3. No duplicate `.Direct` errors when `fm.leaves` fails container kind + live unfactored `.Held` closing runs `eval_factored_fork_node`.
	{
		build_held_closing :: proc(t: ^testing.T, use_if: bool, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			str_n := mock.db_node(&b, mock.make_node({.String}))
			int_n := mock.db_node(&b, mock.make_node({.Integer}))

			// 9 patterns forces the closing `anyOf` arm to stay unfactored (`.Held`), triggering `open_choice_held_cold_impl` -> `eval_factored_fork_node`.
			exprs := [9]string{"^q0_", "^q1_", "^q2_", "^q3_", "^q4_", "^q5_", "^q6_", "^q7_", "^q8_"}
			pats9 := make([]rules.Pattern, 9, context.temp_allocator)
			for i in 0 ..< 9 {
				pats9[i] = {expression = exprs[i], node = int_n}
			}
			arm_9p := obj_node(&b, patterns = pats9)
			arm_req_y := obj_node(&b, {{name = "y", node = int_n, required = true}})
			u_held := mock.make_node(rules.EVERY_KIND)
			u_held.any_of = mock.db_ids(&b, arm_9p, arm_req_y)
			u_held_n := mock.db_node(&b, u_held)

			root := mock.make_node({.Object}, {unique = unfactored})
			if use_if {
				root.cond = {
					test = obj_node(&b, {{name = "flag", node = mock.db_node(&b, mock.make_node(rules.EVERY_KIND)), required = true}}),
					then = obj_node(&b, {{name = "a", node = str_n}}),
				}
			} else {
				root.all_of = mock.db_ids(&b, obj_node(&b, {{name = "a", node = str_n}}), mock.db_node(&b, mock.make_node({.Object})))
			}
			root.unevaluated_properties = u_held_n
			return compile_root(t, &b, mock.db_node(&b, root))
		}

		for use_if in ([?]bool{false, true}) {
			f, o := build_held_closing(t, use_if, false), build_held_closing(t, use_if, true)
			defer check.plan_destroy(&f); defer check.plan_destroy(&o)
			testing.expect(t, .Factored in f.records[0].flags, "held closing should stay factored")
			testing.expect(t, .Factored not_in o.records[0].flags, "oracle should stay unfactored")
			expect_factored_oracle_parity(t, &f, &o, {`{"flag":1,"a":{}}`, `{"flag":1,"a":"ok","extra":{"y":1}}`}, strict_verdict_err = !use_if)
		}
	}

	// 4. Non-`is_dep` `if`/`then` failing a nested `unevaluatedProperties`/`unevaluatedItems` closing with `sink == nil`
	// must NOT misreport `.No_Arm, "anyOf"`.
	{
		// 4a: object `if`/`then` with nested `unevaluatedProperties: {type: string}` (both promoted and real nested `Factor_Closing`).
		build_if_nested_obj :: proc(t: ^testing.T, with_any_of: bool, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			cond := obj_node(&b, {{name = "flag", node = mock.db_node(&b, mock.make_node(rules.EVERY_KIND)), required = true}})
			th := mock.db_object(&b, {members = {{name = "a", node = int_n}}, additional = rules.NONE, keys = rules.NONE})
			if with_any_of {
				th.any_of = mock.db_ids(&b,
					obj_node(&b, {{name = "flag", node = str_n}}),
					obj_node(&b, {{name = "b", node = int_n, required = true}}),
				)
			}
			th.unevaluated_properties = str_n
			root := mock.make_node({.Object}, {unique = unfactored})
			root.cond = {test = cond, then = mock.db_node(&b, th)}
			return compile_root(t, &b, mock.db_node(&b, root))
		}

		for with_any_of in ([?]bool{false, true}) {
			fo, oo := build_if_nested_obj(t, with_any_of, false), build_if_nested_obj(t, with_any_of, true)
			defer check.plan_destroy(&fo); defer check.plan_destroy(&oo)
			testing.expect(t, .Factored in fo.records[0].flags, "if/then nested unevaluatedProperties should be factored")
			expect_factored_oracle_parity(t, &fo, &oo, {
				`{"flag":"yes","a":1,"extra":"ok"}`,
				`{"flag":"yes","a":1,"extra":42}`,
			})
			for input in ([?]string{`{"flag":"yes","a":1,"extra":42}`}) {
				rs := mock.check_text(input, &fo)
				defer check.result_destroy(&rs)
				testing.expectf(t, !rs.valid && rs.err.keyword != "anyOf" && rs.err.keyword == "type",
					"stream if/then nested closing err (anyOf=%v): %v kw=%q loc=%q", with_any_of, rs.err.kind, rs.err.keyword, rs.err.keyword_location)
				doc, derr := mock.build_text(input)
				testing.expect_value(t, derr, nil)
				defer tape.destroy_document(&doc)
				rd := check.check_document(&doc, &fo)
				defer check.result_destroy(&rd)
				testing.expectf(t, !rd.valid && rd.err.keyword != "anyOf" && rd.err.keyword == "type",
					"doc if/then nested closing err (anyOf=%v): %v kw=%q loc=%q", with_any_of, rd.err.kind, rd.err.keyword, rd.err.keyword_location)
			}
		}

		// 4b: array `if`/`then` with nested `unevaluatedItems: {type: string}`.
		build_if_nested_arr :: proc(t: ^testing.T, unfactored: bool) -> check.Plan {
			b := mock.db_init()
			int_n := mock.db_node(&b, mock.make_node({.Integer}))
			str_n := mock.db_node(&b, mock.make_node({.String}))
			cond := mock.db_node(&b, mock.make_node({.Array}, {min_items = 1}))
			th := mock.make_node({.Array})
			th.array = mock.db_arr(&b, {prefix = {int_n}, items = rules.NONE})
			th.unevaluated_items = str_n
			root := mock.make_node({.Array})
			if unfactored {
				ms := make([]string, 1)
				ms[0] = "__force_unfactored__"
				ks := make([]rules.Key_Constraint, 1)
				ks[0] = {members = ms}
				root.array = mock.db_arr(&b, {items = rules.NONE, keys = ks})
			}
			root.cond = {test = cond, then = mock.db_node(&b, th)}
			return compile_root(t, &b, mock.db_node(&b, root))
		}

		fa, oa := build_if_nested_arr(t, false), build_if_nested_arr(t, true)
		defer check.plan_destroy(&fa); defer check.plan_destroy(&oa)
		testing.expect(t, .Factored in fa.records[0].flags, "if/then nested unevaluatedItems should be factored")
		expect_factored_oracle_parity(t, &fa, &oa, {`[1,"ok"]`, `[1,42]`})
	}
}
