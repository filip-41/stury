package check_test

import "base:runtime"
import "core:testing"

import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/util"
import "stury:testkit/mock"

// A schema text read under the default depth limit nests `allOf` at most half as deep, as each level is an object
// and an array.
DEEP_SCHEMA :: #config(DEEP_SCHEMA, int(tape.DEFAULT_DEPTH) / 2)

// The verdict of a stream with no sink, which reads a conjoined `allOf` chain as one record.
expect_verdict :: proc(t: ^testing.T, plan: ^check.Plan, input: string, want_valid: bool, loc := #caller_location) {
	r := mock.check_text(input, plan)
	defer check.result_destroy(&r)
	testing.expectf(t, r.valid == want_valid, "verdict on %q: valid=%v, want %v", input, r.valid, want_valid, loc = loc)
}

@(test)
test_deep_all_of_chain_compiles :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	false_n := mock.db_node(&b, mock.make_node({}))
	next := mock.db_node(&b, mock.make_node(rules.EVERY_KIND))
	for _ in 0 ..< DEEP_SCHEMA {
		n := mock.make_node(rules.EVERY_KIND)
		n.all_of = mock.db_ids(&b, next)
		n.unevaluated_properties = false_n
		next = mock.db_node(&b, n)
	}
	b.d.root = next
	plan := mock.db_compile(t, &b)
	check.plan_destroy(&plan)
}

@(test)
test_deep_all_of_chain_without_annotations_compiles :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	next := mock.db_node(&b, mock.make_node({.Object}))
	for i in 0 ..< DEEP_SCHEMA {
		n := mock.make_node(rules.EVERY_KIND, {min_members = 1} if i == 0 else {})
		n.all_of = mock.db_ids(&b, next)
		next = mock.db_node(&b, n)
	}
	b.d.root = next
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)
	expect_verdict(t, &plan, `{"a":1}`, true)
	expect_verdict(t, &plan, `{}`, false)
	expect_verdict(t, &plan, `[]`, false)
}

@(test)
test_deep_property_names_chain_compiles :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	next := mock.db_node(&b, mock.make_node({.String}))
	for _ in 0 ..< DEEP_SCHEMA {
		next = mock.db_node(&b, mock.db_object(&b, {keys = next, additional = rules.NONE}))
	}
	b.d.root = next
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)
	expect_check(t, &plan, `{}`, true)
	expect_check(t, &plan, `{"a":1}`, false)
	expect_check(t, &plan, `[]`, false)
}

// Builds nested empty arrays (`[[...]]`) without recursion, as the mock walk recurses once per level.
@(private = "file")
walk_nested_arrays :: proc "contextless" (src: []u8, _: tape.Options, h: ^build.Builder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	for c, i in src {
		at := u64(i)
		if c == '[' {
			if int(regs.c) >= hook.levels_held(h) && !hook.levels_grow(h, int(regs.c) + 1, regs, at) { return at, nil, true }
			if uintptr(regs.a) >= hook.rooms_end(h) && !hook.rooms_grow(h, regs, at) { return at, nil, true }
		}
		act: hook.Action
		regs^, act = build.builder_hook(h, regs^, {lo = at, n = 1, kind = .Array if c == '[' else .End, role = .Value})
		if act == .Stop { return at, nil, true }
	}
	return u64(len(src)), nil, false
}

// `uniqueItems` at every level of a deep array holds each level's value in turn: the check refuses past the
// nesting it can judge rather than run out of stack.
@(test)
test_deep_held_arrays_end :: proc(t: ^testing.T) {
	util.deadline(t)
	plan := mock.ir_compile(t, `{"root":0,"uri":"",
"nodes":[{"k":"a","unique":true,"array":0,"resource":0}],
"arrays":[{"items":0}],
"objects":[],"anchors":[],"names":[],"bases":[]}`)
	defer check.plan_destroy(&plan)
	expect_check(t, &plan, `[[[]],[[],[[]]]]`, true)
	expect_check(t, &plan, `[[[]],[[],[]]]`, false)
	DEPTH :: 100_000
	deep := make([]u8, 2 * DEPTH)
	defer delete(deep)
	for i in 0 ..< DEPTH {
		deep[i], deep[2 * DEPTH - 1 - i] = '[', ']'
	}
	opts := tape.Options{budget = {depth = DEPTH + 1}}
	doc, derr := build.read_build(deep, &mock.FMT, &mock.RULES, opts, context.allocator, mock.bound, walk_nested_arrays, build.builder_finish_dups, reserve = false)
	testing.expect_value(t, derr, tape.Error{})
	defer tape.destroy(&doc)
	for sink in ([?]bool{false, true}) {
		s: check.Sink
		check.sink_init(&s)
		defer check.sink_destroy(&s)
		r := check.check_document(&doc, &plan, {budget = opts.budget}, &s if sink else nil)
		testing.expect_value(t, r.err.kind, check.Error_Kind.Exceeded)
		check.result_destroy(&r)
	}
}

// An `allOf` chain judged level by level, as a sink or a clash at the bottom keeps it unconjoined, nests a sub-check per
// level: past the sub-check limit every path refuses the check rather than answer wrongly or run out of stack.
@(test)
test_deep_unconjoined_all_of_chain_checks :: proc(t: ^testing.T) {
	util.deadline(t)
	for clash in ([?]bool{false, true}) {
		s := shape_all_of_chain(DEEP_SCHEMA, clash = clash)
		defer shape_destroy(&s)
		plan := mock.db_compile(t, &s.b)
		defer check.plan_destroy(&plan)
		doc, berr := mock.build_text(s.invalid)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		for with_sink in ([?]bool{false, true}) {
			sink: check.Sink
			check.sink_init(&sink)
			defer check.sink_destroy(&sink)
			r := mock.check_text(s.valid, &plan, sink = &sink if with_sink else nil)
			testing.expectf(t, r.valid || r.err.kind == .Exceeded, "clash=%v sink=%v: %v", clash, with_sink, r.err.kind)
			check.result_destroy(&r)
			r = mock.check_text(s.invalid, &plan, sink = &sink if with_sink else nil)
			testing.expect(t, !r.valid)
			check.result_destroy(&r)
			r = check.check_document(&doc, &plan, {}, &sink if with_sink else nil)
			testing.expect(t, !r.valid)
			check.result_destroy(&r)
		}
	}
}

// Deep `anyOf` chain beside `unevaluatedProperties: false` compiles and evaluates without native recursion.
@(test)
test_deep_any_of_with_unevaluated_properties :: proc(t: ^testing.T) {
	util.deadline(t)
	// 1) Very deep chain compiles cleanly (iterative `evaluates` and `judges_nothing`).
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		empty_n := mock.db_node(&b, mock.make_node(rules.EVERY_KIND))
		leaf := mock.db_node(&b, mock.db_object(&b, {
			additional = rules.NONE, keys = rules.NONE,
			members = []rules.Member{{name = "a", node = empty_n}},
		}))
		cur := leaf
		for _ in 0 ..< DEEP_SCHEMA {
			n := mock.make_node(rules.EVERY_KIND)
			n.any_of = mock.db_ids(&b, cur)
			cur = mock.db_node(&b, n)
		}
		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, cur)
		root.unevaluated_properties = false_n
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)
		r := mock.check_text(`{"a":1}`, &plan)
		testing.expect(t, r.valid || r.err.kind == .Exceeded)
		check.result_destroy(&r)
	}

	// 2) Moderate nested `anyOf` chain within `MAX_SUB_LEVEL` evaluates `a` and rejects unevaluated `b` iteratively.
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		empty_n := mock.db_node(&b, mock.make_node(rules.EVERY_KIND))
		cur := mock.db_node(&b, mock.db_object(&b, {
			additional = rules.NONE, keys = rules.NONE,
			members = []rules.Member{{name = "a", node = empty_n}},
		}))
		for _ in 0 ..< 16 {
			n := mock.make_node(rules.EVERY_KIND)
			n.any_of = mock.db_ids(&b, cur)
			cur = mock.db_node(&b, n)
		}
		root := mock.make_node({.Object})
		root.any_of = mock.db_ids(&b, cur)
		root.unevaluated_properties = false_n
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)
		expect_check(t, &plan, `{"a":1}`, true)
		expect_check(t, &plan, `{"a":1,"b":2}`, false)
	}
}

// A 2-node `$ref`/`allOf` cycle where both nodes carry `unevaluatedProperties: false` must NOT strip
// `unevaluated_properties` from both nodes and turn the schema into accept-everything.
@(test)
test_unevaluated_properties_two_node_cycle :: proc(t: ^testing.T) {
	util.deadline(t)
	for via_ref in ([?]bool{false, true}) {
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		n0 := mock.make_node({.Object})
		n0.unevaluated_properties = false_n
		a := mock.db_node(&b, n0)
		n1 := mock.make_node({.Object})
		n1.unevaluated_properties = false_n
		c := mock.db_node(&b, n1)
		if via_ref {
			b.d.nodes[a].ref = c
			b.d.nodes[c].ref = a
		} else {
			b.d.nodes[a].all_of = mock.db_ids(&b, c)
			b.d.nodes[c].all_of = mock.db_ids(&b, a)
		}
		b.d.root = a
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)
		r := mock.check_text(`{"x":1}`, &plan)
		testing.expectf(t, !r.valid, "via_ref=%v: 2-node unevaluatedProperties cycle accepted unevaluated key", via_ref)
		check.result_destroy(&r)
	}
}

// `judges_nothing` must cache by `(node, scope)` and enter scope on `$ref`/`$dynamicRef` so a `$dynamicRef`
// resolving to `{}` in one scope is not reused as "judges nothing" in another scope where it binds `{type: "string"}`.
@(test)
test_judges_nothing_scoped_dynamic_ref :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	// Resources:
	//   res 0: root
	//   res 1: outer1, binds $dynamicAnchor "t" -> empty `{}`
	//   res 2: outer2, binds $dynamicAnchor "t" -> `{type: "string"}`
	//   res 3: shared, default $dynamicAnchor "t" -> empty `{}`, node `use_t` has `$dynamicRef: "#t"`
	make_res_node :: proc(kinds: rules.Kinds, res: rules.Node_Index) -> rules.Node {
		n := mock.make_node(kinds)
		n.resource = res
		return n
	}

	empty_r1 := mock.db_node(&b, make_res_node(rules.EVERY_KIND, 1))
	str_r2 := mock.db_node(&b, make_res_node({.String}, 2))
	def_r3 := mock.db_node(&b, make_res_node(rules.EVERY_KIND, 3))

	use_t_node := make_res_node(rules.EVERY_KIND, 3)
	use_t_node.dynamic_ref = def_r3
	use_t := mock.db_node(&b, use_t_node)

	// outer1 and outer2 are factored `oneOf` wrappers around `{v: $ref use_t}` so `judges_nothing(use_t)`
	// runs in scope(res 1) first and then in scope(res 2).
	ref_use_r1 := make_res_node(rules.EVERY_KIND, 1)
	ref_use_r1.ref = use_t
	ref_use_r1_id := mock.db_node(&b, ref_use_r1)
	arm1_n := mock.db_object(&b, {
		additional = rules.NONE, keys = rules.NONE,
		members = []rules.Member{{name = "v", node = ref_use_r1_id}},
	})
	arm1_n.resource = 1
	arm1 := mock.db_node(&b, arm1_n)
	outer1 := make_res_node({.Object}, 1)
	outer1.one_of = mock.db_ids(&b, arm1)
	outer1_id := mock.db_node(&b, outer1)

	ref_use_r2 := make_res_node(rules.EVERY_KIND, 2)
	ref_use_r2.ref = use_t
	ref_use_r2_id := mock.db_node(&b, ref_use_r2)
	arm2_n := mock.db_object(&b, {
		additional = rules.NONE, keys = rules.NONE,
		members = []rules.Member{{name = "v", node = ref_use_r2_id}},
	})
	arm2_n.resource = 2
	arm2 := mock.db_node(&b, arm2_n)
	outer2 := make_res_node({.Object}, 2)
	outer2.one_of = mock.db_ids(&b, arm2)
	outer2_id := mock.db_node(&b, outer2)

	append(&b.d.anchors, rules.Anchor{name = "t", resource = 1, node = empty_r1})
	append(&b.d.anchors, rules.Anchor{name = "t", resource = 2, node = str_r2})
	append(&b.d.anchors, rules.Anchor{name = "t", resource = 3, node = def_r3})

	b.d.root = mock.db_node(&b, mock.db_object(&b, {
		additional = rules.NONE, keys = rules.NONE,
		members = []rules.Member{{name = "r1", node = outer1_id}, {name = "r2", node = outer2_id}},
	}))

	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	expect_check(t, &plan, `{"r1":{"v":123},"r2":{"v":"ok"}}`, true)
	expect_check(t, &plan, `{"r1":{"v":123},"r2":{"v":123}}`, false)
}

// `Verdict_Memo` must be disabled when `opts.budget.depth > 0` so a cached pass at shallow depth is not reused
// when the same `(node, rec)` is checked at a deeper nesting level that exceeds `budget.depth`.
@(test)
test_verdict_memo_disabled_with_depth_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	// Recursive array schema with `anyOf`: `anyOf: [{type: "array", items: root}, {type: "array", items: root}]`.
	root := mock.make_node({.Array})
	root_id := mock.db_node(&b, root)
	arr_n := mock.make_node({.Array})
	arr_n.array = mock.db_arr(&b, rules.Array{items = root_id})
	arm := mock.db_node(&b, arr_n)
	b.d.nodes[root_id].any_of = mock.db_ids(&b, arm, arm)
	b.d.root = root_id
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	doc, derr := mock.build_text(`[[[]]]`)
	testing.expect_value(t, derr, tape.Error{})
	defer tape.destroy(&doc)

	r_ok := check.check_document(&doc, &plan, {budget = {depth = 10}})
	testing.expect(t, r_ok.valid)
	check.result_destroy(&r_ok)

	r_deep := check.check_document(&doc, &plan, {budget = {depth = 2}})
	testing.expect_value(t, r_deep.err.kind, check.Error_Kind.Exceeded)
	check.result_destroy(&r_deep)
}

// Deep 1-arm `anyOf` and `oneOf` chains (> `MAX_SUB_LEVEL`) conjoin into a single verdict node and pass both with and without a sink.
@(test)
test_deep_single_arm_any_of_and_one_of_chains :: proc(t: ^testing.T) {
	util.deadline(t)
	for is_one in ([2]bool{false, true}) {
		b := mock.db_init()
		cur := mock.db_node(&b, mock.make_node({.Integer}))
		for _ in 0 ..< 260 {
			n := mock.make_node(rules.EVERY_KIND)
			if is_one {
				n.one_of = mock.db_ids(&b, cur)
			} else {
				n.any_of = mock.db_ids(&b, cur)
			}
			cur = mock.db_node(&b, n)
		}
		b.d.root = cur
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		for with_sink in ([2]bool{false, true}) {
			sink: check.Sink
			defer check.sink_destroy(&sink)
			r_ok := mock.check_text(`1`, &plan, sink = &sink if with_sink else nil)
			testing.expectf(t, r_ok.valid && r_ok.err.kind == .None, "is_one=%v sink=%v valid input failed: %v", is_one, with_sink, r_ok.err.kind)
			check.result_destroy(&r_ok)

			sink2: check.Sink
			defer check.sink_destroy(&sink2)
			r_bad := mock.check_text(`"x"`, &plan, sink = &sink2 if with_sink else nil)
			want_kind := check.Error_Kind.No_Arm if with_sink else check.Error_Kind.Wrong_Kind
			testing.expectf(t, !r_bad.valid && r_bad.err.kind == want_kind, "is_one=%v sink=%v invalid input: valid=%v kind=%v", is_one, with_sink, r_bad.valid, r_bad.err.kind)
			if with_sink {
				testing.expectf(t, len(sink2.entries) > 0, "is_one=%v expected sink entry", is_one)
			}
			check.result_destroy(&r_bad)
		}
	}
}

// `opts.budget.depth` is enforced on the streaming `checker_hook` path even when `opts.budget.nodes == 0`.
@(test)
test_hook_direct_depth_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	root_idx := rules.Node_Index(len(b.d.nodes))
	m := [1]rules.Member{{name = "next", node = root_idx}}
	b.d.root = mock.db_node(&b, mock.db_object(&b, {members = m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))

	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	ok_r := mock.check_text(`{"next":{}}`, &plan, nil, {budget = {depth = 2}})
	defer check.result_destroy(&ok_r)
	testing.expect(t, ok_r.valid, "depth 2 should pass within budget.depth = 2")

	fail_r := mock.check_text(`{"next":{"next":{}}}`, &plan, nil, {budget = {depth = 2}})
	defer check.result_destroy(&fail_r)
	testing.expect(t, !fail_r.valid, "depth 3 must fail within budget.depth = 2")
	testing.expect_value(t, fail_r.err.kind, check.Error_Kind.Exceeded)
}
