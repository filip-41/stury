package check_test

import "core:slice"
import "core:strings"
import "core:testing"

import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/util"
import "stury:testkit/mock"

// A byte string judges natively as `Kind.Bytes` (byte-length rules, distinct from UTF-8 `Kind.String`).
@(test)
test_bytes_judge_as_bytes :: proc(t: ^testing.T) {
	util.deadline(t)
	// Include invalid UTF-8 bytes to verify byte length (not rune count) is measured.
	src := [4]u8{0xFF, 0xFE, 0x00, 0x80}
	nodes := [1]tape.Node{{lo = 0, n = 4, kind = .Bytes, role = .Value}}
	doc := tape.Document{src = src[:], nodes = nodes[:], format = &mock.BINARY_FMT}
	cases := [?]struct {
		kinds: rules.Kinds,
		r:     rules.Rules,
		valid: bool,
	}{
		{{.Integer}, {}, false},
		{{.Null}, {}, false},
		{{.Bool}, {}, false},
		{{.String}, {}, false},
		{rules.EVERY_JSON_KIND, {}, false},
		{rules.EVERY_KIND, {}, true},
		{{.Bytes}, {}, true},
		{{.Bytes}, {min_length = 4, max_length = u64(4)}, true},
		{{.Bytes}, {max_length = u64(3)}, false},
		{{.Bytes}, {min_length = 5}, false},
		{{.Bytes, .String}, {}, true},
		{{.Bytes, .Integer}, {}, true},
	}
	for c in cases {
		b := mock.db_init()
		b.d.root = mock.db_node(&b, mock.make_node(c.kinds, c.r))
		plan := mock.db_compile(t, &b)
		defer check.plan_destroy(&plan)
		r := check.check_document(&doc, &plan)
		defer check.result_destroy(&r)
		testing.expectf(t, r.valid == c.valid, "doc bytes against %v %v: valid=%v, want %v", c.kinds, c.r.max_length, r.valid, c.valid)
		rv := check.check_value(rules.Bytes(src[:]), &plan)
		defer check.result_destroy(&rv)
		testing.expectf(t, rv.valid == c.valid, "value bytes against %v %v: valid=%v, want %v", c.kinds, c.r.max_length, rv.valid, c.valid)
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

// Primary and composite unique `Key_Constraint`s on `rules.Array` enforce key-tuple uniqueness across streaming,
// `check_document`, and `check_value`, while keeping SQL NULL/missing distinctness.
@(test)
test_array_key_constraints :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	id_n := mock.db_node(&b, mock.make_node({.Integer}))
	org_n := mock.db_node(&b, mock.make_node({.Integer, .Null}))
	email_n := mock.db_node(&b, mock.make_node({.String, .Null}))
	name_n := mock.db_node(&b, mock.make_node({.String}))
	row_obj := mock.db_object(&b, {
		members = {
			{name = "id", node = id_n},
			{name = "org", node = org_n},
			{name = "email", node = email_n},
			{name = "name", node = name_n},
		},
		additional = rules.NONE,
		keys       = rules.NONE,
	})
	row_n := mock.db_node(&b, row_obj)

	arr := mock.make_node({.Array})
	arr.array = mock.db_arr(&b, rules.Array{items = row_n, keys = {
		{members = {"id"}, primary = true},
		{members = {"org", "email"}, primary = false},
	}})
	b.d.root = mock.db_node(&b, arr)

	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	cases := [?]struct {
		text:  string,
		valid: bool,
		kw:    string,
	}{
		{`[{"id":1,"org":10,"email":"a@x","name":"Ada"},{"id":2,"org":10,"email":"b@x","name":"Bob"}]`, true, ""},
		// Duplicate PK with distinct non-key columns MUST fail with primaryKey.
		{`[{"id":1,"org":10,"email":"a@x","name":"Ada"},{"id":1,"org":20,"email":"b@x","name":"Bob"}]`, false, "primaryKey"},
		// Composite UNIQUE duplicate with distinct PK and non-key columns MUST fail with uniqueKeys.
		{`[{"id":1,"org":10,"email":"a@x","name":"Ada"},{"id":2,"org":10,"email":"a@x","name":"Bob"}]`, false, "uniqueKeys"},
		// SQL NULL distinctness: NULL in either composite key column does not collide.
		{`[{"id":1,"org":10,"email":null,"name":"Ada"},{"id":2,"org":10,"email":null,"name":"Bob"}]`, true, ""},
		// Omitted key columns do not collide.
		{`[{"name":"Ada"},{"name":"Bob"}]`, true, ""},
	}
	expect_key_result :: proc(t: ^testing.T, label, text: string, r: ^check.Result, valid: bool, kw: string) {
		testing.expectf(t, r.valid == valid, "%s %s: valid=%v want %v", label, text, r.valid, valid)
		if !valid {
			testing.expect_value(t, r.err.kind, check.Error_Kind.Not_Unique)
			testing.expect_value(t, r.err.keyword, kw)
		}
		check.result_destroy(r)
	}
	for c in cases {
		rs := mock.check_text(c.text, &plan)
		expect_key_result(t, "stream", c.text, &rs, c.valid, c.kw)
		doc, derr := mock.build_text(c.text)
		testing.expect_value(t, derr, tape.Error{})
		rd := check.check_document(&doc, &plan)
		expect_key_result(t, "doc", c.text, &rd, c.valid, c.kw)
		val, verr := rules.clone_value(rules.Node_Ref{doc = &doc, node = tape.ROOT})
		testing.expect_value(t, verr, nil)
		rv := check.check_value(val, &plan)
		expect_key_result(t, "value", c.text, &rv, c.valid, c.kw)
		rules.value_destroy(&val)
		tape.destroy(&doc)
	}
}

// Direct `check.check_value` matches `check_document` across combinators, `unevaluatedProperties`, `contains`,
// `patternProperties`, `dependentRequired`, `const`/`enum`, and `Sink` error collection without `Token_Tape`.
@(test)
test_check_value_parity :: proc(t: ^testing.T) {
	util.deadline(t)
	IR :: `{"root":0,"uri":"",
"nodes":[
  {"k":"o","all_of":[1],"unevaluated_properties":5,"resource":0},
  {"k":"o","object":0,"resource":0},
  {"k":"i","minimum":"1","resource":0},
  {"k":"a","array":0,"unique":true,"resource":0},
  {"k":"s","min_length":2,"resource":0},
  {"k":"","resource":0}
],
"arrays":[{"items":4,"contains":4,"min_contains":1}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"id","node":2,"required":true},{"name":"tags","node":3}]}],
"anchors":[],"names":[],"bases":[]}`
	plan := mock.ir_compile(t, IR)
	defer check.plan_destroy(&plan)

	inputs := [?]struct {
		text:  string,
		valid: bool,
	}{
		{`{"id": 1, "tags": ["ab", "cd"]}`, true},
		{`{"id": 0, "tags": ["ab"]}`, false},
		{`{"id": 1, "tags": ["ab", "ab"]}`, false},
		{`{"id": 1, "tags": []}`, false},
		{`{"id": 1, "extra": 99}`, false},
		{`{"tags": ["ab"]}`, false},
	}
	for inp in inputs {
		doc, derr := mock.build_text(inp.text)
		testing.expect_value(t, derr, tape.Error{})
		val, verr := rules.clone_value(rules.Node_Ref{doc = &doc, node = tape.ROOT})
		testing.expect_value(t, verr, nil)

		sd, sv: check.Sink
		check.sink_init(&sd)
		check.sink_init(&sv)
		rd := check.check_document(&doc, &plan, {}, &sd)
		rv := check.check_value(val, &plan, {}, &sv)
		testing.expectf(t, rd.valid == inp.valid && rv.valid == inp.valid, "%s: doc=%v val=%v want=%v", inp.text, rd.valid, rv.valid, inp.valid)
		testing.expectf(t, len(sd.entries) == len(sv.entries), "%s: doc entries=%d val entries=%d", inp.text, len(sd.entries), len(sv.entries))
		for i in 0 ..< min(len(sd.entries), len(sv.entries)) {
			testing.expectf(
				t,
				sd.entries[i].kind == sv.entries[i].kind && sd.entries[i].keyword == sv.entries[i].keyword &&
					sd.entries[i].keyword_location == sv.entries[i].keyword_location && sd.entries[i].instance_location == sv.entries[i].instance_location,
				"%s entry %d: doc=%v val=%v",
				inp.text,
				i,
				sd.entries[i],
				sv.entries[i],
			)
		}
		check.result_destroy(&rd)
		check.result_destroy(&rv)
		check.sink_destroy(&sd)
		check.sink_destroy(&sv)
		rules.value_destroy(&val)
		tape.destroy(&doc)
	}
}

@(test)
test_check_value_names_honors_dups_policy :: proc(t: ^testing.T) {
	util.deadline(t)
	// Build BOTH a `.Names`-only schema (`kinds = EVERY_KIND`, held `propertyNames: anyOf[{minLength: 2}, {pattern: "^z"}]`)
	// AND an `.Own + .Names` schema (`kinds = {.Object}` + same held `propertyNames`), verifying:
	// 1. `.Refuse` rejects duplicates in `.Names`-only (no false PASS!) and emits exactly 1 `.Duplicate_Key` in `.Own + .Names` (no double emit!).
	// 2. `.Last` and `.First` deduplicate keys so an invalid duplicate key `"x"` emits only 1 name error, not 2.
	make_names_plan :: proc(t: ^testing.T, with_own: bool) -> check.Plan {
		b := mock.db_init()
		arm1 := mock.db_node(&b, mock.make_node({.String}, {min_length = 2}))
		arm2 := mock.db_node(&b, mock.make_node({.String}, {pattern = "^z"}))
		held_keys := mock.make_node(rules.EVERY_KIND)
		held_keys.any_of = mock.db_ids(&b, arm1, arm2)
		keys_n := mock.db_node(&b, held_keys)
		root := mock.db_object(&b, {additional = rules.NONE, keys = keys_n}, kinds = {.Object} if with_own else rules.EVERY_KIND)
		b.d.root = mock.db_node(&b, root)
		return mock.db_compile(t, &b)
	}

	ok_members := [?]rules.Member_Value{
		{key = "aa", value = i64(1)},
		{key = "aa", value = i64(2)},
	}
	bad_members := [?]rules.Member_Value{
		{key = "x", value = i64(1)},
		{key = "x", value = i64(2)},
	}

	for with_own in ([?]bool{false, true}) {
		plan := make_names_plan(t, with_own)
		defer check.plan_destroy(&plan)

		// `.Refuse` without Sink: MUST fail with `.Duplicate_Key` even when `.Names`-only!
		r_ref := check.check_value(rules.Value(ok_members[:]), &plan, {dups = .Refuse})
		defer check.result_destroy(&r_ref)
		testing.expectf(t, !r_ref.valid && r_ref.err.kind == .Duplicate_Key, "with_own=%v refuse valid=%v err=%v", with_own, r_ref.valid, r_ref.err)

		// `.Refuse` with Sink: MUST emit exactly 1 `.Duplicate_Key` (no double emission under `.Own + .Names`).
		s_ref: check.Sink
		check.sink_init(&s_ref)
		defer check.sink_destroy(&s_ref)
		r_ref_s := check.check_value(rules.Value(ok_members[:]), &plan, {dups = .Refuse}, &s_ref)
		defer check.result_destroy(&r_ref_s)
		testing.expectf(t, !r_ref_s.valid, "with_own=%v refuse+sink expected invalid", with_own)
		dup_count := 0
		for e in s_ref.entries {
			if e.kind == .Duplicate_Key { dup_count += 1 }
		}
		testing.expectf(t, dup_count == 1, "with_own=%v expected 1 Duplicate_Key, got %d (%v)", with_own, dup_count, s_ref.entries)

		// `.Last` and `.First`: valid duplicate passes; invalid duplicate `"x"` emits only 1 error (not 2).
		for pol in ([?]tape.Duplicates{.Last, .First}) {
			r_ok := check.check_value(rules.Value(ok_members[:]), &plan, {dups = pol})
			defer check.result_destroy(&r_ok)
			testing.expectf(t, r_ok.valid, "with_own=%v pol=%v expected valid", with_own, pol)

			sv: check.Sink
			check.sink_init(&sv)
			defer check.sink_destroy(&sv)
			r_bad := check.check_value(rules.Value(bad_members[:]), &plan, {dups = pol}, &sv)
			defer check.result_destroy(&r_bad)
			testing.expectf(t, !r_bad.valid && len(sv.entries) == 1, "with_own=%v pol=%v valid=%v entries=%d", with_own, pol, r_bad.valid, len(sv.entries))
		}
	}
	// G165-F01: `.Group` duplicate primaryKey scans forward in `check_value`, matching `check_document`.
	{
		bp := mock.db_init()
		row_n := mock.db_node(&bp, mock.db_object(&bp, {additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
		arr := mock.make_node({.Array})
		arr.array = mock.db_arr(&bp, rules.Array{items = row_n, keys = {{members = {"id"}, primary = true}}})
		bp.d.root = mock.db_node(&bp, arr)
		pp := mock.db_compile(t, &bp); defer check.plan_destroy(&pp)
		r0 := [2]rules.Member_Value{{key = "id", value = i64(1)}, {key = "id", value = i64(2)}}
		r1 := [1]rules.Member_Value{{key = "id", value = i64(1)}}
		rows := [2]rules.Value{r0[:], r1[:]}
		rv := check.check_value(rows[:], &pp, {dups = .Group}); defer check.result_destroy(&rv)
		testing.expect(t, !rv.valid && rv.err.kind == .Not_Unique)
	}
	// R1-C9: `.All` containing `.Own` emits 1 `.Duplicate_Key` under `.Refuse` (no double emit).
	{
		ba := mock.db_init()
		own_n := mock.db_node(&ba, mock.db_object(&ba, {additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
		all_n := mock.make_node(rules.EVERY_KIND)
		all_n.all_of = mock.db_ids(&ba, own_n)
		arm1 := mock.db_node(&ba, mock.make_node({.String}, {min_length = 2}))
		arm2 := mock.db_node(&ba, mock.make_node({.String}, {pattern = "^z"}))
		hk := mock.make_node(rules.EVERY_KIND); hk.any_of = mock.db_ids(&ba, arm1, arm2)
		root := mock.db_object(&ba, {additional = rules.NONE, keys = mock.db_node(&ba, hk)}, kinds = rules.EVERY_KIND)
		root.all_of = mock.db_ids(&ba, mock.db_node(&ba, all_n))
		ba.d.root = mock.db_node(&ba, root)
		pa := mock.db_compile(t, &ba); defer check.plan_destroy(&pa)
		sa: check.Sink; check.sink_init(&sa); defer check.sink_destroy(&sa)
		ra := check.check_value(rules.Value(ok_members[:]), &pa, {dups = .Refuse}, &sa); defer check.result_destroy(&ra)
		dups := 0; for e in sa.entries { if e.kind == .Duplicate_Key { dups += 1 } }
		testing.expectf(t, !ra.valid && dups == 1, "R1-C9: expected 1 Duplicate_Key, got %d", dups)
	}
}

// `check_value` disjoint-kind redirect reports `"oneOf"` (not hardcoded `"anyOf"`).
@(test)
test_check_value_disjoint_oneof_keyword :: proc(t: ^testing.T) {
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

// `check_value` on numeric values with `!want_num && !want_int && l.has_enum` checks `enum_has` instead of
// unconditionally adding `.Not_A_Member`.
@(test)
test_check_value_numeric_wrong_kind_with_enum :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	n := mock.make_node({.String})
	n.has_enum = true
	n.enum_of = slice.clone([]rules.Value{i64(1), "a"})
	b.d.root = mock.db_node(&b, n)

	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	Case :: struct { val: rules.Value, want_len: int }
	cases := [?]Case{
		{i64(1), 1}, {u64(1), 1}, {f64(1.0), 1}, {rules.Number_Text{text = "1"}, 1},
		{rules.Number_Text{text = "01"}, 1}, // R1-C2: non-canonical text normalizes before enum_has
		{i64(2), 2}, {u64(2), 2}, {f64(2.5), 2}, {rules.Number_Text{text = "2"}, 2},
	}
	for c in cases {
		s: check.Sink
		check.sink_init(&s)
		defer check.sink_destroy(&s)
		r := check.check_value(c.val, &plan, {}, &s)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expect_value(t, len(s.entries), c.want_len)
		if c.want_len == 1 && len(s.entries) == 1 {
			testing.expect_value(t, s.entries[0].kind, check.Error_Kind.Wrong_Kind)
		}
	}
}

// `check_value` without a `Sink` preserves the outer owner's schema site in `Result.err.keyword_location`.
@(test)
test_check_value_first_error_preserves_owner_site :: proc(t: ^testing.T) {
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

@(test)
test_check_value_number_text_invalid_and_nonfinite :: proc(t: ^testing.T) {
	util.deadline(t)

	compile_num := proc(t: ^testing.T, kinds: rules.Kinds, opts := rules.Rules{}) -> check.Plan {
		b := mock.db_init()
		b.d.root = mock.db_node(&b, mock.make_node(kinds, opts))
		return mock.db_compile(t, &b)
	}

	p_num := compile_num(t, {.Number}); defer check.plan_destroy(&p_num)
	p_int := compile_num(t, {.Integer}); defer check.plan_destroy(&p_int)
	p_min := compile_num(t, {.Number}, {minimum = "0"}); defer check.plan_destroy(&p_min)
	p_max := compile_num(t, {.Number}, {maximum = "0"}); defer check.plan_destroy(&p_max)

	expect_valid := proc(t: ^testing.T, plan: ^check.Plan, txt: string, want: bool, msg: string) {
		r := check.check_value(rules.Number_Text{text = txt}, plan)
		defer check.result_destroy(&r)
		testing.expectf(t, r.valid == want, "%s: Number_Text{%q} got valid=%v", msg, txt, r.valid)
	}

	expect_valid(t, &p_num, "abc", false, "invalid text must fail bare number")
	expect_valid(t, &p_num, "12.3.4", false, "malformed decimal must fail bare number")
	expect_valid(t, &p_num, "NaN", true, "NaN passes bare number")
	expect_valid(t, &p_num, "Inf", true, "Inf passes bare number")
	expect_valid(t, &p_num, "-Inf", true, "-Inf passes bare number")
	expect_valid(t, &p_int, "NaN", false, "NaN fails integer")
	expect_valid(t, &p_int, "Inf", false, "Inf fails integer")
	expect_valid(t, &p_min, "Inf", true, "+Inf satisfies minimum: 0")
	expect_valid(t, &p_min, "-Inf", false, "-Inf fails minimum: 0")
	expect_valid(t, &p_min, "NaN", false, "NaN fails minimum: 0")
	expect_valid(t, &p_max, "-Inf", true, "-Inf satisfies maximum: 0")
	expect_valid(t, &p_max, "Inf", false, "+Inf fails maximum: 0")
	expect_valid(t, &p_max, "NaN", false, "NaN fails maximum: 0")
}
