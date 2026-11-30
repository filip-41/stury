package check_test

import "base:runtime"
import "core:testing"

import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:test/util"
import "stury:test/mock"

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
