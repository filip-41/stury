// Streaming `toml.check` vs `check.check_document(toml.build)` parity across TOML 1.0 and 1.1.
package toml_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit"
import "stury:formats/toml"

@(test)
test_toml_check_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plan := testkit.rules_compile_object_plan(t, {
		{name = "host", kinds = {.String}, rules = {min_length = 1}, required = true},
		{name = "port", kinds = {.Integer}, rules = {minimum = "1", maximum = "65535"}, required = true},
	}, wrappers = {"server"})
	defer check.plan_destroy(&plan)

	cases := [?]testkit.Check_Spec_Case(toml.Spec){
		{.Toml_1_0, "[server]\nhost = \"localhost\"\nport = 8080\n", true},
		{.Toml_1_1, "server = {\n  host = \"127.0.0.1\",\n  port = 443,\n}\n", true},
		{.Toml_1_0, "[server]\nhost = \"localhost\"\nport = 70000\n", false},
		{.Toml_1_0, "[server]\nhost = \"localhost\"\n", false},
	}
	testkit.check_parity_cases(
		t, &plan, cases[:],
		proc(s: toml.Spec) -> ^tape.Reads { return toml.reads(s) },
		proc(s: toml.Spec) -> ^tape.Format { return toml.as(s) },
		proc(src: []u8, p: ^check.Plan, spec: toml.Spec, sink: ^check.Sink) -> check.Result {
			return toml.check(src, p, spec, {}, sink)
		},
	)
}

@(test)
test_toml_check_held_applicators_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_parity :: proc(t: ^testing.T, plan: ^check.Plan, spec: toml.Spec, input: string, want_valid: bool, loc := #caller_location) {
		src := transmute([]u8)input
		r_s := toml.check(src, plan, spec)
		sink_s: check.Sink
		check.sink_init(&sink_s)
		r_ss := toml.check(src, plan, spec, {}, &sink_s)
		testkit.check_parity(t, plan, toml.reads(spec), toml.as(spec), src, want_valid, r_s, r_ss, &sink_s, check_err = true, loc = loc)
	}

	// 1. `contains` + `uniqueItems`
	add_node :: proc(d: ^rules.Description, nd: rules.Node) -> rules.Node_Index {
		n := nd
		if n.array == 0 && len(d.arrays) == 0 { n.array = -1 }
		if n.object == 0 && len(d.objects) == 0 { n.object = -1 }
		idx := rules.Node_Index(len(d.nodes))
		append(&d.nodes, n)
		return idx
	}
	add_obj :: proc(d: ^rules.Description, members: []rules.Member) -> i32 {
		owned := make([]rules.Member, len(members), d.allocator)
		copy(owned, members)
		idx := i32(len(d.objects))
		append(&d.objects, rules.Object{members = owned, additional = rules.NONE, keys = rules.NONE})
		return idx
	}
	clone_ids :: proc(d: ^rules.Description, ids: []rules.Node_Index) -> []rules.Node_Index {
		out := make([]rules.Node_Index, len(ids), d.allocator)
		copy(out, ids)
		return out
	}
	{
		d := rules.Description{allocator = context.allocator}
		defer rules.description_destroy(&d)

		int_n := add_node(&d, {kinds = {.Integer}, array = -1, object = -1})
		gt10_n := add_node(&d, {kinds = {.Integer}, rules = {minimum = "10"}, array = -1, object = -1})
		append(&d.arrays, rules.Array{items = int_n, contains = gt10_n})
		arr_n := add_node(&d, {kinds = {.Array}, rules = {unique = true}, array = 0, object = -1})
		d.root = add_node(&d, {kinds = {.Object}, array = -1, object = add_obj(&d, {{name = "nums", node = arr_n, required = true}})})

		plan, cerr := check.compile(&d)
		testing.expect_value(t, cerr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_parity(t, &plan, .Toml_1_0, "nums = [1, 12, 3]\n", true)
		expect_parity(t, &plan, .Toml_1_0, "nums = [1, 2, 3]\n", false)       // fails `contains`
		expect_parity(t, &plan, .Toml_1_0, "nums = [1, 12, 12]\n", false)     // fails `uniqueItems`
		expect_parity(t, &plan, .Toml_1_1, "nums = [10, 20, 30]\n", true)

		// G018-F02: out-of-range `opts.dups` returns Bad_Option{"dups"}.
		bad := toml.check(transmute([]u8)string("nums = [12]\n"), &plan, .Toml_1_1, {dups = tape.Duplicates(99)})
		testing.expect_value(t, bad.valid, false)
		testing.expect_value(t, bad.err.kind, check.Error_Kind.Bad_Option)
		testing.expect_value(t, bad.err.keyword, "dups")
	}

	// 2. `oneOf` + `anyOf` + `unevaluatedProperties: false`
	{
		d := rules.Description{allocator = context.allocator}
		defer rules.description_destroy(&d)

		str_n := add_node(&d, {kinds = {.String}, array = -1, object = -1})
		int_n := add_node(&d, {kinds = {.Integer}, array = -1, object = -1})
		bool_n := add_node(&d, {kinds = {.Bool}, array = -1, object = -1})
		false_n := add_node(&d, {kinds = {}, array = -1, object = -1})
		val_n := add_node(&d, {kinds = rules.EVERY_KIND, any_of = clone_ids(&d, {str_n, int_n}), array = -1, object = -1})
		ka_n := add_node(&d, {kinds = {.String}, const_of = "a", array = -1, object = -1})
		kb_n := add_node(&d, {kinds = {.String}, const_of = "b", array = -1, object = -1})
		arm_a := add_node(&d, {kinds = {.Object}, array = -1, object = add_obj(&d, {{name = "kind", node = ka_n, required = true}, {name = "val", node = val_n, required = true}})})
		arm_b := add_node(&d, {kinds = {.Object}, array = -1, object = add_obj(&d, {{name = "kind", node = kb_n, required = true}, {name = "flag", node = bool_n, required = true}})})
		d.root = add_node(&d, {kinds = {.Object}, one_of = clone_ids(&d, {arm_a, arm_b}), unevaluated_properties = false_n, array = -1, object = -1})

		plan, cerr := check.compile(&d)
		testing.expect_value(t, cerr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		expect_parity(t, &plan, .Toml_1_0, "kind = \"a\"\nval = 42\n", true)
		expect_parity(t, &plan, .Toml_1_0, "kind = \"a\"\nval = \"hi\"\n", true)
		expect_parity(t, &plan, .Toml_1_0, "kind = \"b\"\nflag = true\n", true)
		expect_parity(t, &plan, .Toml_1_0, "kind = \"a\"\nval = true\n", false)               // fails `anyOf`
		expect_parity(t, &plan, .Toml_1_0, "kind = \"a\"\nval = 42\nextra = 1\n", false)       // fails `unevaluatedProperties: false`
		expect_parity(t, &plan, .Toml_1_1, "kind = \"b\"\nflag = false\nextra = 1\n", false)   // fails `unevaluatedProperties: false`
	}
}
