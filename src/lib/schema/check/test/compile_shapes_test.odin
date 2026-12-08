package check_test

import "core:fmt"
import "core:testing"

import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

// A description with one input it accepts and one it refuses. Names live in the thread's temp allocator.
Shape :: struct {
	b:       mock.Desc_Builder,
	valid:   string,
	invalid: string,
}

shape_destroy :: proc(s: ^Shape) {
	rules.description_destroy(&s.b.d)
	free_all(context.temp_allocator)
}

@(private = "file")
no_object :: proc(members: []rules.Member = nil) -> rules.Object {
	return {members = members, additional = rules.NONE, keys = rules.NONE}
}

@(private = "file")
one_member :: proc(name: string, node: rules.Node_Index) -> []rules.Member {
	members := make([]rules.Member, 1, context.temp_allocator)
	members[0] = {name = name, node = node}
	return members
}

// An object of `n` integer members, each with a `dependentRequired` entry naming a member the object does not declare.
shape_dependent_required :: proc(n: int) -> (s: Shape) {
	s.b = mock.db_init()
	int_n := mock.db_node(&s.b, mock.make_node({.Integer}))
	members := make([]rules.Member, n, context.temp_allocator)
	deps := make([]rules.Dependent, n, context.temp_allocator)
	for i in 0 ..< n {
		name := fmt.tprintf("p%d", i)
		members[i] = {name = name, node = int_n}
		required := make([]string, 1, context.temp_allocator)
		required[0] = fmt.tprintf("r%d", i)
		deps[i] = {name = name, required = required}
	}
	o := no_object(members)
	o.dependents = deps
	s.b.d.root = mock.db_node(&s.b, mock.db_object(&s.b, o))
	s.valid, s.invalid = `{"p0":1,"r0":2}`, `{"p1":1}`
	return
}

// `levels` nested `allOf`, each level an object or array with one member of its own and an `additionalProperties` on every
// tenth level. With `clash` the bottom conjuncts carry two different patterns, which cannot be conjoined. Without
// `inputs` the shape has none, as checking a chain left unconjoined recurses once per level.
shape_all_of_chain :: proc(levels: int, clash := false, inputs := true) -> (s: Shape) {
	s.b = mock.db_init()
	int_n := mock.db_node(&s.b, mock.make_node({.Integer}))
	next := mock.db_node(&s.b, mock.make_node(rules.EVERY_KIND))
	if clash {
		a := mock.db_node(&s.b, mock.make_node(rules.EVERY_KIND, {pattern = "^a"}))
		c := mock.db_node(&s.b, mock.make_node(rules.EVERY_KIND, {pattern = "^b"}))
		n := mock.make_node(rules.EVERY_KIND)
		n.all_of = mock.db_ids(&s.b, a, c)
		next = mock.db_node(&s.b, n)
	}
	for i := levels - 1; i >= 0; i -= 1 {
		o := no_object(one_member(fmt.tprintf("m%d", i), int_n))
		if i % 10 == 0 { o.additional = int_n }
		n := mock.db_object(&s.b, o, kinds = {.Object, .Array})
		n.array = mock.db_arr(&s.b, {items = rules.NONE})
		n.all_of = mock.db_ids(&s.b, next)
		next = mock.db_node(&s.b, n)
	}
	s.b.d.root = next
	s.valid, s.invalid = `{"m0":1,"m1":2}`, `{"m3":"x"}`
	if !inputs { s.valid, s.invalid = "", "" }
	return
}

// `unevaluatedProperties: false` beside a `$ref` to an object with `n` members and a `patternProperties`.
shape_unevaluated_ref :: proc(n: int) -> (s: Shape) {
	s.b = mock.db_init()
	int_n := mock.db_node(&s.b, mock.make_node({.Integer}))
	false_n := mock.db_node(&s.b, mock.make_node({}))
	members := make([]rules.Member, n, context.temp_allocator)
	for i in 0 ..< n { members[i] = {name = fmt.tprintf("m%d", i), node = int_n} }
	target := no_object(members)
	patterns := make([]rules.Pattern, 1, context.temp_allocator)
	patterns[0] = {expression = "^x", node = int_n}
	target.patterns = patterns
	target_n := mock.db_node(&s.b, mock.db_object(&s.b, target))
	root := mock.db_object(&s.b, no_object(one_member("own", int_n)))
	root.ref = target_n
	root.unevaluated_properties = false_n
	s.b.d.root = mock.db_node(&s.b, root)
	s.valid, s.invalid = `{"own":1,"m1":2,"x9":3}`, `{"zz":1}`
	return
}

// `n` anchors in one schema resource, each on an object whose member is a node of that resource.
shape_anchors :: proc(s_n: int) -> (s: Shape) {
	s.b = mock.db_init()
	members := make([]rules.Member, s_n, context.temp_allocator)
	for i in 0 ..< s_n {
		inner := mock.make_node({.Integer})
		inner.resource = 1
		inner_n := mock.db_node(&s.b, inner)
		leaf := mock.db_object(&s.b, no_object(one_member("x", inner_n)))
		leaf.resource = 1
		leaf_n := mock.db_node(&s.b, leaf)
		append(&s.b.d.anchors, rules.Anchor{name = fmt.tprintf("a%d", i), resource = 1, node = leaf_n})
		members[i] = {name = fmt.tprintf("a%d", i), node = leaf_n}
	}
	s.b.d.root = mock.db_node(&s.b, mock.db_object(&s.b, no_object(members)))
	s.valid, s.invalid = `{"a0":{"x":1}}`, `{"a1":{"x":"y"}}`
	return
}

// `members` members, each a `$ref` to the head of one shared chain of `chain` further `$ref`s that ends in an
// integer. Each member's keyword location spells every `$ref` of the chain, so a compile grows with members times chain.
shape_ref_chain :: proc(members, chain: int) -> (s: Shape) {
	s.b = mock.db_init()
	next := mock.db_node(&s.b, mock.make_node({.Integer}))
	for _ in 0 ..< chain {
		ref := mock.make_node(rules.EVERY_KIND)
		ref.ref = next
		next = mock.db_node(&s.b, ref)
	}
	ms := make([]rules.Member, members, context.temp_allocator)
	for i in 0 ..< members {
		ref := mock.make_node(rules.EVERY_KIND)
		ref.ref = next
		ms[i] = {name = fmt.tprintf("q%d", i), node = mock.db_node(&s.b, ref)}
	}
	s.b.d.root = mock.db_node(&s.b, mock.db_object(&s.b, no_object(ms)))
	s.valid, s.invalid = `{"q0":1}`, `{"q0":"x"}`
	return
}

// `oneOf [A, B]` where `A` is an `allOf` of `k` `$ref`s back to the root, which no value can be checked against, as it
// recurses on the same value.
shape_one_of_refs :: proc(k: int) -> (s: Shape) {
	s.b = mock.db_init()
	root := mock.db_node(&s.b, mock.make_node(rules.EVERY_KIND))
	back := make([]rules.Node_Index, k, context.temp_allocator)
	for i in 0 ..< k {
		ref := mock.make_node(rules.EVERY_KIND)
		ref.ref = root
		back[i] = mock.db_node(&s.b, ref)
	}
	a := mock.make_node(rules.EVERY_KIND)
	a.all_of = mock.db_ids(&s.b, ..back)
	a_n := mock.db_node(&s.b, a)
	b_n := mock.db_node(&s.b, mock.make_node({.String}))
	s.b.d.nodes[root].one_of = mock.db_ids(&s.b, a_n, b_n)
	s.b.d.root = root
	return
}

// Two objects of `n` members under one `allOf`, the second with an `additionalProperties`.
shape_wide_merge :: proc(n: int) -> (s: Shape) {
	s.b = mock.db_init()
	int_n := mock.db_node(&s.b, mock.make_node({.Integer}))
	other_int := mock.db_node(&s.b, mock.make_node({.Integer}, {minimum = "0"}))
	left := make([]rules.Member, n, context.temp_allocator)
	right := make([]rules.Member, n, context.temp_allocator)
	for i in 0 ..< n {
		left[i] = {name = fmt.tprintf("l%d", i), node = int_n}
		right[i] = {name = fmt.tprintf("r%d", i), node = int_n}
	}
	l_n := mock.db_node(&s.b, mock.db_object(&s.b, no_object(left)))
	r := no_object(right)
	r.additional = other_int
	r_n := mock.db_node(&s.b, mock.db_object(&s.b, r))
	root := mock.make_node({.Object})
	root.all_of = mock.db_ids(&s.b, l_n, r_n)
	s.b.d.root = mock.db_node(&s.b, root)
	s.valid, s.invalid = `{"l0":1,"r0":2}`, `{"l0":"x"}`
	return
}

// `unevaluatedProperties: false` at every level of an `allOf` chain of `levels` objects, with no inputs as checking the
// chain recurses once per level.
shape_unevaluated_chain :: proc(levels: int) -> (s: Shape) {
	s.b = mock.db_init()
	false_n := mock.db_node(&s.b, mock.make_node({}))
	next := mock.db_node(&s.b, mock.make_node({.Object}))
	for _ in 0 ..< levels {
		n := mock.make_node(rules.EVERY_KIND)
		n.all_of = mock.db_ids(&s.b, next)
		n.unevaluated_properties = false_n
		next = mock.db_node(&s.b, n)
	}
	s.b.d.root = next
	return
}

// `propertyNames` that refers back to the schema holding it.
@(test)
test_compile_cyclic_property_names :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	root := mock.db_node(&b, mock.make_node({.Object}))
	ref := mock.make_node(rules.EVERY_KIND)
	ref.ref = root
	ref_n := mock.db_node(&b, ref)
	b.d.nodes[root].object = mock.db_obj(&b, {additional = rules.NONE, keys = ref_n})
	b.d.root = root
	plan := mock.db_compile(t, &b)
	check.plan_destroy(&plan)
}
