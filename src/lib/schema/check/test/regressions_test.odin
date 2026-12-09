package check_test

import "core:slice"
import "core:strings"
import "core:testing"

import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

// B1: Replaying a factored `Choice_Span` error inside a nested sub-walk (`at_bias > 0`) must not double-add `h.at_bias`.
@(test)
test_reg_factored_choice_span_at_bias :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	str_n := mock.db_node(&b, mock.make_node({.String}))
	val_choice := mock.make_node(rules.EVERY_KIND)
	val_choice.one_of = slice.clone([]rules.Node_Index{int_n, str_n})
	val_choice_n := mock.db_node(&b, val_choice)

	p1_m := [1]rules.Member{{name = "v", node = val_choice_n, required = true}}
	p1 := mock.db_node(&b, mock.db_object(&b, {members = p1_m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
	p2_m := [1]rules.Member{{name = "tag", node = str_n}}
	p2 := mock.db_node(&b, mock.db_object(&b, {members = p2_m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
	inner_fac := mock.make_node({.Object})
	inner_fac.all_of = slice.clone([]rules.Node_Index{p1, p2})
	inner_fac_n := mock.db_node(&b, inner_fac)

	oa_m := [2]rules.Member{{name = "pad", node = str_n}, {name = "inner", node = inner_fac_n, required = true}}
	outer_a := mock.db_node(&b, mock.db_object(&b, {members = oa_m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
	ob_m := [1]rules.Member{{name = "other", node = int_n, required = true}}
	outer_b := mock.db_node(&b, mock.db_object(&b, {members = ob_m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
	root := mock.make_node({.Object})
	root.one_of = slice.clone([]rules.Node_Index{outer_a, outer_b})
	b.d.root = mock.db_node(&b, root)

	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	input := `{"pad":"0123456789abcdef","inner":{"v":true,"tag":"ok"}}`
	opts := check.Options{arm_errors = true}

	sink_stream: check.Sink
	check.sink_init(&sink_stream)
	defer check.sink_destroy(&sink_stream)
	rs := mock.check_text(input, &plan, nil, opts, &sink_stream)
	defer check.result_destroy(&rs)
	testing.expect(t, !rs.valid, "expected invalid")

	doc, berr := mock.build_text(input)
	testing.expect(t, berr == nil, "build failed")
	defer tape.destroy(&doc)
	sink_doc: check.Sink
	check.sink_init(&sink_doc)
	defer check.sink_destroy(&sink_doc)
	rd := check.check_document(&doc, &plan, opts, &sink_doc)
	defer check.result_destroy(&rd)
	testing.expect(t, !rd.valid, "expected invalid doc")

	expect_entries_equal(t, sink_stream.entries[:], sink_doc.entries[:], "choice_span at_bias", compare_at = true)
}

// B2: `check_value` disjoint-kind redirect must report `"oneOf"` (not hardcoded `"anyOf"`).
@(test)
test_reg_value_disjoint_oneof_keyword :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	oa_m := [1]rules.Member{{name = "a", node = mock.db_node(&b, mock.make_node({.Integer}))}}
	obj_arm := mock.db_node(&b, mock.db_object(&b, {members = oa_m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
	str_arm := mock.db_node(&b, mock.make_node({.String}))
	root := mock.make_node(rules.EVERY_KIND)
	root.one_of = slice.clone([]rules.Node_Index{obj_arm, str_arm})
	b.d.root = mock.db_node(&b, root)

	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	arr := []rules.Value{}
	rv := check.check_value(arr, &plan)
	defer check.result_destroy(&rv)
	testing.expect(t, !rv.valid, "expected array rejected by oneOf[object, string]")
	testing.expect_value(t, rv.err.kind, check.Error_Kind.No_Arm)
	testing.expect_value(t, rv.err.keyword, "oneOf")
}

// B3: `check_value` on numeric values with `!want_num && !want_int && l.has_enum` must check `enum_has` instead of
// unconditionally adding `.Not_A_Member`.
@(test)
test_reg_value_numeric_wrong_kind_with_enum :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	n := mock.make_node({.String})
	n.has_enum = true
	n.enum_of = slice.clone([]rules.Value{i64(1), "a"})
	b.d.root = mock.db_node(&b, n)

	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	in_enum := [?]rules.Value{i64(1), u64(1), f64(1.0), rules.Number_Text{text = "1"}}
	for val in in_enum {
		s: check.Sink
		check.sink_init(&s)
		defer check.sink_destroy(&s)
		r := check.check_value(val, &plan, {}, &s)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid, "expected Wrong_Kind")
		testing.expect_value(t, len(s.entries), 1)
		if len(s.entries) == 1 {
			testing.expect_value(t, s.entries[0].kind, check.Error_Kind.Wrong_Kind)
		}
	}

	out_enum := [?]rules.Value{i64(2), u64(2), f64(2.5), rules.Number_Text{text = "2"}}
	for val in out_enum {
		s: check.Sink
		check.sink_init(&s)
		defer check.sink_destroy(&s)
		r := check.check_value(val, &plan, {}, &s)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid, "expected Wrong_Kind + Not_A_Member")
		testing.expect_value(t, len(s.entries), 2)
	}
}

// B4: `check_value` without a `Sink` must preserve the outer owner's schema site in `Result.err.keyword_location`.
@(test)
test_reg_value_first_error_preserves_owner_site :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	min_n := mock.db_node(&b, mock.make_node(rules.EVERY_KIND, {minimum = "0"}))
	foo_all := mock.make_node(rules.EVERY_KIND)
	foo_all.all_of = slice.clone([]rules.Node_Index{int_n, min_n})
	foo_n := mock.db_node(&b, foo_all)
	m := [1]rules.Member{{name = "foo", node = foo_n}}
	b.d.root = mock.db_node(&b, mock.db_object(&b, {members = m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))

	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	val := []rules.Member_Value{{key = "foo", value = "bad"}}
	rv := check.check_value(val, &plan)
	defer check.result_destroy(&rv)
	testing.expect(t, !rv.valid, "expected invalid")
	testing.expectf(t, strings.contains(rv.err.keyword_location, "/properties/foo"), "expected /properties/foo in keyword_location, got %q", rv.err.keyword_location)
}

// B5: `uniqueItems` and `primaryKey` hash-table inserts must not drop entries on OOM (never falsely accept a duplicate).
@(test)
test_reg_unique_and_keys_oom_soundness :: proc(t: ^testing.T) {
	util.deadline(t)
	b1 := mock.db_init()
	b1.d.root = mock.db_node(&b1, mock.make_node({.Array}, {unique = true}))
	plan_u := mock.db_compile(t, &b1)
	defer check.plan_destroy(&plan_u)

	elems: [20]rules.Value
	for i in 0 ..< 19 { elems[i] = i64(i) }
	elems[19] = i64(0)

	for fail_at in 0 ..< 60 {
		f := util.Failing{backing = context.allocator, fail_at = fail_at, sticky = true}
		fa := util.failing_allocator(&f)
		r := check.check_value(elems[:], &plan_u, {scratch = fa})
		testing.expectf(t, !r.valid, "uniqueItems value OOM fail_at=%d falsely accepted duplicate", fail_at)
		testing.expectf(t, r.err.kind == .No_Memory || r.err.kind == .Not_Unique, "uniqueItems value OOM fail_at=%d unexpected %v", fail_at, r.err.kind)
		check.result_destroy(&r)
		if !f.failed { break }
	}

	b2 := mock.db_init()
	k_cons := slice.clone([]rules.Key_Constraint{{members = slice.clone([]string{"id"}), primary = true}})
	k_node := mock.make_node({.Array})
	k_node.array = mock.db_arr(&b2, rules.Array{items = rules.NONE, keys = k_cons})
	b2.d.root = mock.db_node(&b2, k_node)
	plan_k := mock.db_compile(t, &b2)
	defer check.plan_destroy(&plan_k)

	rows_mem: [20][1]rules.Member_Value
	rows: [20]rules.Value
	for i in 0 ..< 19 {
		rows_mem[i][0] = {key = "id", value = i64(i)}
		rows[i] = rows_mem[i][:]
	}
	rows_mem[19][0] = {key = "id", value = i64(0)}
	rows[19] = rows_mem[19][:]

	for fail_at in 0 ..< 80 {
		f := util.Failing{backing = context.allocator, fail_at = fail_at, sticky = true}
		fa := util.failing_allocator(&f)
		r := check.check_value(rows[:], &plan_k, {scratch = fa})
		testing.expectf(t, !r.valid, "primaryKey value OOM fail_at=%d falsely accepted duplicate", fail_at)
		testing.expectf(t, r.err.kind == .No_Memory || r.err.kind == .Not_Unique, "primaryKey value OOM fail_at=%d unexpected %v", fail_at, r.err.kind)
		check.result_destroy(&r)
		if !f.failed { break }
	}
}

// B6: `check_stream` `.Last` fallback preserves the budgeted scratch allocator when `opts.scratch` is nil.
@(test)
test_reg_stream_last_fallback_scratch :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	m := [1]rules.Member{{name = "a", node = mock.db_node(&b, mock.make_node({.Integer}))}}
	b.d.root = mock.db_node(&b, mock.db_object(&b, {members = m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	r := mock.check_text(`{"a":"bad","a":42}`, &plan, nil, {dups = .Last, budget = {memory = 1 << 20}})
	defer check.result_destroy(&r)
	testing.expect(t, r.valid, "expected .Last duplicate override to pass under memory budget")
}

// B7: Factored object compile with `patternProperties` handles OOM in `regex.scratch_make` / `regex.search` cleanly.
@(test)
test_reg_factor_compile_patterns_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","any_of":[1,4],"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"s","resource":0},
{"k":"o","object":1,"resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":2}],"patterns":[{"expression":"^x_","node":3}]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":3}]}],
"anchors":[],"names":[],"bases":[]}`
	l, loaded := mock.load_ir(IR)
	testing.expect(t, loaded)
	defer mock.loaded_destroy(&l)
	for fail_at in 0 ..< 120 {
		f := util.Failing{backing = context.allocator, fail_at = fail_at, sticky = true}
		p, err := check.compile(&l.d, util.failing_allocator(&f))
		if err.kind == .None {
			check.plan_destroy(&p)
		} else {
			testing.expect_value(t, err.kind, check.Error_Kind.No_Memory)
		}
		if !f.failed { break }
	}
}

// B8: `opts.budget.depth` must be enforced on the streaming `checker_hook` path even when `opts.budget.nodes == 0`.
@(test)
test_reg_hook_direct_depth_budget :: proc(t: ^testing.T) {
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

@(test)
test_reg_pattern_properties_with_required_and_dependent_required :: proc(t: ^testing.T) {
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
	// 2. With `additionalProperties: false`, valid `{"foo": 42}` matching `patternProperties` must NOT be falsely rejected.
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

// Regression: factored `uniqueItems` / `contains` arrays taking the `for_elem` path must evaluate `fm.table`
// (scalar `enum`/`const`, through `$ref`, `allOf`, `prefixItems`, etc.) on container elements, and non-`for_elem`
// factored array containers must still apply `fm.refuse`.
@(test)
test_reg_factored_array_unique_items_scalar_enum_const :: proc(t: ^testing.T) {
	util.deadline(t)

	Case :: struct {
		input:   string,
		valid:   bool,
		err_kw:  string,
		err_cnt: int, // >0 to assert exact sink entry count
	}

	verify_all_modes :: proc(t: ^testing.T, label: string, plan: ^check.Plan, cases: []Case) {
		testing.expectf(t, .Factored in plan.records[0].flags, "%s: expected factored root", label)
		for tc in cases {
			// 1. Streaming verdict (`sink == nil`)
			rs := mock.check_text(tc.input, plan)
			defer check.result_destroy(&rs)
			testing.expectf(t, rs.valid == tc.valid, "%s stream verdict on %s: got valid=%v, want %v", label, tc.input, rs.valid, tc.valid)
			if !tc.valid && tc.err_kw != "" {
				testing.expectf(t, rs.err.keyword == tc.err_kw, "%s stream verdict on %s: got kw=%q, want %q", label, tc.input, rs.err.keyword, tc.err_kw)
			}

			// 2. Streaming all-errors (`sink != nil`)
			sink_s: check.Sink
			check.sink_init(&sink_s)
			defer check.sink_destroy(&sink_s)
			rse := mock.check_text(tc.input, plan, nil, {}, &sink_s)
			defer check.result_destroy(&rse)
			testing.expectf(t, rse.valid == tc.valid, "%s stream sink on %s: got valid=%v, want %v", label, tc.input, rse.valid, tc.valid)
			if tc.valid {
				testing.expect_value(t, len(sink_s.entries), 0)
			} else {
				testing.expectf(t, len(sink_s.entries) > 0, "%s stream sink on %s: expected error entries", label, tc.input)
				if tc.err_cnt > 0 {
					testing.expectf(t, len(sink_s.entries) == tc.err_cnt, "%s stream sink on %s: got %d entries, want %d", label, tc.input, len(sink_s.entries), tc.err_cnt)
				}
			}

			// 3. Built document (both verdict and all-errors sink)
			doc, berr := mock.build_text(tc.input)
			testing.expectf(t, berr == nil, "%s build %s failed", label, tc.input)
			defer tape.destroy(&doc)

			rd := check.check_document(&doc, plan)
			defer check.result_destroy(&rd)
			testing.expectf(t, rd.valid == tc.valid, "%s doc verdict on %s: got valid=%v, want %v", label, tc.input, rd.valid, tc.valid)
			if !tc.valid && tc.err_kw != "" {
				testing.expectf(t, rd.err.keyword == tc.err_kw, "%s doc verdict on %s: got kw=%q, want %q", label, tc.input, rd.err.keyword, tc.err_kw)
			}

			sink_d: check.Sink
			check.sink_init(&sink_d)
			defer check.sink_destroy(&sink_d)
			rde := check.check_document(&doc, plan, {}, &sink_d)
			defer check.result_destroy(&rde)
			testing.expectf(t, rde.valid == tc.valid, "%s doc sink on %s: got valid=%v, want %v", label, tc.input, rde.valid, tc.valid)
			expect_entries_equal(t, sink_s.entries[:], sink_d.entries[:], label, compare_at = true)
		}
	}

	// 1. Direct `items: {"enum": [1]}` + `uniqueItems: true`.
	{
		b := mock.db_init()
		en := mock.make_node(rules.EVERY_KIND)
		en.has_enum = true
		en.enum_of = slice.clone([]rules.Value{i64(1)})
		item_n := mock.db_node(&b, en)
		root := mock.make_node({.Array}, {unique = true})
		root.array = mock.db_arr(&b, {items = item_n})
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		verify_all_modes(t, "enum+uniqueItems", &plan, {
			{`[{}]`, false, "enum", 1},
			{`[[]]`, false, "enum", 1},
			{`["1"]`, false, "enum", 1},
			{`[1,{}]`, false, "enum", 1},
			{`[1,[]]`, false, "enum", 1},
			{`[1,1]`, false, "uniqueItems", 1},
			{`[1,2]`, false, "enum", 1},
			{`[{},{}]`, false, "", 3}, // uniqueItems + /0 enum + /1 enum
			{`[1]`, true, "", 0},
			{`[]`, true, "", 0},
		})
	}

	// 2. Direct `items: {"const": 1}` + `uniqueItems: true`.
	{
		b := mock.db_init()
		cn := mock.make_node(rules.EVERY_KIND)
		cn.const_of = i64(1)
		item_n := mock.db_node(&b, cn)
		root := mock.make_node({.Array}, {unique = true})
		root.array = mock.db_arr(&b, {items = item_n})
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		verify_all_modes(t, "const+uniqueItems", &plan, {
			{`[{}]`, false, "const", 1},
			{`[[]]`, false, "const", 1},
			{`["1"]`, false, "const", 1},
			{`[1,{}]`, false, "const", 1},
			{`[1,1]`, false, "uniqueItems", 1},
			{`[1]`, true, "", 0},
		})
	}

	// 3. Through `$ref` to scalar `enum` + `uniqueItems: true`.
	{
		b := mock.db_init()
		en := mock.make_node(rules.EVERY_KIND)
		en.has_enum = true
		en.enum_of = slice.clone([]rules.Value{i64(1), "ok"})
		def_n := mock.db_node(&b, en)
		ref_n := mock.make_node(rules.EVERY_KIND)
		ref_n.ref = def_n
		item_n := mock.db_node(&b, ref_n)
		root := mock.make_node({.Array}, {unique = true})
		root.array = mock.db_arr(&b, {items = item_n})
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		verify_all_modes(t, "ref-enum+uniqueItems", &plan, {
			{`[{}]`, false, "enum", 1},
			{`[[]]`, false, "enum", 1},
			{`["ok",{}]`, false, "enum", 1},
			{`[1,"ok"]`, true, "", 0},
			{`["ok","ok"]`, false, "uniqueItems", 1},
		})
	}

	// 4. Across `allOf` branches (one branch sets `items: {enum: [1]}`, another sets `uniqueItems: true`).
	{
		b := mock.db_init()
		en := mock.make_node(rules.EVERY_KIND)
		en.has_enum = true
		en.enum_of = slice.clone([]rules.Value{i64(1)})
		item_n := mock.db_node(&b, en)
		a0 := mock.make_node({.Array})
		a0.array = mock.db_arr(&b, {items = item_n})
		a0_n := mock.db_node(&b, a0)
		a1_n := mock.db_node(&b, mock.make_node({.Array}, {unique = true}))
		root := mock.make_node({.Array})
		root.all_of = slice.clone([]rules.Node_Index{a0_n, a1_n})
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		verify_all_modes(t, "allOf-enum+uniqueItems", &plan, {
			{`[{}]`, false, "enum", 1},
			{`[[]]`, false, "enum", 1},
			{`[1,{}]`, false, "enum", 1},
			{`[1,1]`, false, "uniqueItems", 1},
			{`[1]`, true, "", 0},
		})
	}

	// 5. `prefixItems: [{"enum": [1]}, {"const": "a"}]` + `uniqueItems: true`.
	{
		b := mock.db_init()
		p0 := mock.make_node(rules.EVERY_KIND)
		p0.has_enum = true
		p0.enum_of = slice.clone([]rules.Value{i64(1)})
		p1 := mock.make_node(rules.EVERY_KIND)
		p1.const_of = "a"
		p0_n, p1_n := mock.db_node(&b, p0), mock.db_node(&b, p1)
		root := mock.make_node({.Array}, {unique = true})
		pref := [2]rules.Node_Index{p0_n, p1_n}
		root.array = mock.db_arr(&b, {prefix = pref[:], items = rules.NONE})
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		verify_all_modes(t, "prefixItems-enum-const+uniqueItems", &plan, {
			{`[{}]`, false, "enum", 1},
			{`[1,{}]`, false, "const", 1},
			{`[1,[]]`, false, "const", 1},
			{`[1,"a"]`, true, "", 0},
			{`[1,"a",{}]`, true, "", 0},
			{`[1,"a",1]`, false, "uniqueItems", 1},
		})
	}

	// 6. `items: {"enum": [1]}` + `contains: {"type": "object"}` (non-unique `for_elem` path).
	{
		b := mock.db_init()
		en := mock.make_node(rules.EVERY_KIND)
		en.has_enum = true
		en.enum_of = slice.clone([]rules.Value{i64(1)})
		item_n := mock.db_node(&b, en)
		obj_n := mock.db_node(&b, mock.make_node({.Object}))
		root := mock.make_node({.Array})
		root.array = mock.db_arr(&b, {items = item_n, contains = obj_n})
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		verify_all_modes(t, "enum+contains", &plan, {
			{`[{}]`, false, "enum", 1},
			{`[1,{}]`, false, "enum", 1},
			{`[1]`, false, "contains", 1},
		})
	}

	// 7. `anyOf` combining scalar `enum` items with object items under `uniqueItems: true`.
	{
		b := mock.db_init()
		en := mock.make_node(rules.EVERY_KIND)
		en.has_enum = true
		en.enum_of = slice.clone([]rules.Value{i64(1)})
		item_en := mock.db_node(&b, en)
		arm0 := mock.make_node({.Array})
		arm0.array = mock.db_arr(&b, {items = item_en})
		arm0_n := mock.db_node(&b, arm0)

		m := [1]rules.Member{{name = "a", node = mock.db_node(&b, mock.make_node({.Integer})), required = true}}
		item_obj := mock.db_node(&b, mock.db_object(&b, {members = m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
		arm1 := mock.make_node({.Array})
		arm1.array = mock.db_arr(&b, {items = item_obj})
		arm1_n := mock.db_node(&b, arm1)

		root := mock.make_node({.Array}, {unique = true})
		root.any_of = slice.clone([]rules.Node_Index{arm0_n, arm1_n})
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		verify_all_modes(t, "anyOf-enum-obj+uniqueItems", &plan, {
			{`[{}]`, false, "anyOf", 1},
			{`[{"a":1}]`, true, "", 0},
			{`[1]`, true, "", 0},
			{`[{"a":1},{"a":1}]`, false, "uniqueItems", 1},
		})
	}

	// 8. Non-`for_elem` factored array container with `fm.refuse` (`allOf: [{items: false}, {minItems: 1}]`,
	// and `prefixItems: [true, true, false]` + `uniqueItems: true` after duplicate already tripped `uniqueItems`).
	{
		b := mock.db_init()
		false_n := mock.db_node(&b, mock.make_node({}))
		a0 := mock.make_node({.Array})
		a0.array = mock.db_arr(&b, {items = false_n})
		a0_n := mock.db_node(&b, a0)
		a1_n := mock.db_node(&b, mock.make_node({.Array}, {min_items = 1}))
		root := mock.make_node({.Array})
		root.all_of = slice.clone([]rules.Node_Index{a0_n, a1_n})
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		verify_all_modes(t, "allOf-minItems+items-false", &plan, {
			{`[{}]`, false, "false", 1},
			{`[[]]`, false, "false", 1},
			{`[1]`, false, "false", 1},
		})
	}
	{
		b := mock.db_init()
		any_n := mock.db_node(&b, mock.make_node(rules.EVERY_KIND))
		false_n := mock.db_node(&b, mock.make_node({}))
		pref := [3]rules.Node_Index{any_n, any_n, false_n}
		root := mock.make_node({.Array}, {unique = true})
		root.array = mock.db_arr(&b, {prefix = pref[:], items = rules.NONE})
		b.d.root = mock.db_node(&b, root)
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)

		verify_all_modes(t, "prefixItems-false-after-dup", &plan, {
			{`[1,1,{}]`, false, "", 2}, // uniqueItems + /2 false
			{`[1,2,{}]`, false, "false", 1},
			{`[1,2]`, true, "", 0},
		})
	}
}
