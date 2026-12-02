package check_test

import "core:testing"

import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:test/util"
import "stury:test/mock"

// A byte string holds the JSON Schema type `string`, so it fails every other type.
@(test)
test_bytes_judge_as_string :: proc(t: ^testing.T) {
	util.deadline(t)
	src := transmute([]u8)string("dead")
	nodes := [1]tape.Node{{lo = 0, n = 4, kind = .Bytes, role = .Value}}
	doc := tape.Document{src = src, nodes = nodes[:], format = &mock.BINARY_FMT}
	cases := [?]struct {
		kinds: rules.Kinds,
		r:     rules.Rules,
		valid: bool,
	}{
		{{.Integer}, {}, false},
		{{.Null}, {}, false},
		{{.Bool}, {}, false},
		{{.String}, {}, true},
		{{.String}, {max_length = u64(3)}, false},
		{{.String, .Integer}, {}, true},
	}
	for c in cases {
		b := mock.db_init()
		b.d.root = mock.db_node(&b, mock.make_node(c.kinds, c.r))
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)
		r := check.check_document(&doc, &plan)
		defer check.result_destroy(&r)
		testing.expectf(t, r.valid == c.valid, "bytes against %v %v: valid=%v, want %v", c.kinds, c.r.max_length, r.valid, c.valid)
	}
}

// `Budget.nodes` counts the nodes a document holds, so a container's close is not one.
@(test)
test_node_budget_counts_document_nodes :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	ints := mock.make_node({.Array})
	ints.array = mock.db_arr(&b, rules.Array{items = mock.db_node(&b, mock.make_node({.Integer}))})
	ints_n := mock.db_node(&b, ints)
	root := mock.db_object(&b, {additional = ints_n, keys = rules.NONE}, kinds = {.Object, .Array})
	root.array = ints.array
	b.d.root = mock.db_node(&b, root)
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)
	cases := [?]struct {
		text:     string,
		nodes:    u32,
		exceeded: bool,
	}{
		{`[1]`, 2, false},
		{`[1,2]`, 2, true},
		{`{"a":[]}`, 3, false},
		{`{"a":[1]}`, 3, true},
	}
	for c in cases {
		opts := check.Options{budget = {nodes = c.nodes}}
		r := mock.check_text(c.text, &plan, opts = opts)
		testing.expectf(t, r.err.kind == (.Exceeded if c.exceeded else .None), "stream %s with %d nodes: %v", c.text, c.nodes, r.err.kind)
		check.result_destroy(&r)
		doc, derr := mock.build_text(c.text)
		testing.expect_value(t, derr, tape.Error{})
		dr := check.check_document(&doc, &plan, opts)
		testing.expectf(t, dr.err.kind == (.Exceeded if c.exceeded else .None), "document %s with %d nodes: %v", c.text, c.nodes, dr.err.kind)
		check.result_destroy(&dr)
		tape.destroy(&doc)
	}
}

// A value failing both `type` and `enum` gets an entry for each keyword, in both errors modes, factored or not.
@(test)
test_type_and_enum_fail_together :: proc(t: ^testing.T) {
	util.deadline(t)
	LEAF :: `{"k":"s","enum":["x"],"has_enum":true,"resource":0}`
	TAIL :: `"arrays":[],"anchors":[],"names":[],"bases":[]}`
	MEMBER_A :: `"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":`
	cases := [?]struct {
		schema: string,
		inputs: []string,
	}{
		{`{"root":0,"uri":"","nodes":[` + LEAF + `],"objects":[],` + TAIL, {`[]`, `{}`, `1`}},
		{`{"root":0,"uri":"","nodes":[{"k":"o","object":0,"resource":0},` + LEAF + `],` + MEMBER_A + `1}]}],` + TAIL,
		 {`{"a":[]}`, `{"a":{}}`, `{"a":1}`}},
		{`{"root":0,"uri":"","nodes":[{"k":"o","all_of":[1],"resource":0},{"k":"o","object":0,"resource":0},` + LEAF + `],` +
		 MEMBER_A + `2}]}],` + TAIL, {`{"a":[]}`, `{"a":{}}`, `{"a":1}`}},
	}
	for c, i in cases {
		plan := mock.ir_compile(t, c.schema)
		defer check.plan_destroy(&plan)
		for input in c.inputs {
			for arm_errors in ([?]bool{false, true}) {
				s: check.Sink
				check.sink_init(&s)
				defer check.sink_destroy(&s)
				r := mock.check_text(input, &plan, &mock.FMT, {arm_errors = arm_errors}, &s)
				defer check.result_destroy(&r)
				type_n, enum_n := 0, 0
				for e in s.entries {
					if e.keyword == "type" { type_n += 1 }
					if e.keyword == "enum" { enum_n += 1 }
				}
				testing.expectf(t, !r.valid && len(s.entries) == 2 && type_n == 1 && enum_n == 1,
					"case %d, %s, arm_errors=%v: %d entries, %d type, %d enum", i, input, arm_errors, len(s.entries), type_n, enum_n)
			}
		}
	}
}
