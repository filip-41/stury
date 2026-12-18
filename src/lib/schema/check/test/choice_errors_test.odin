// The entries a failed `oneOf` or `anyOf` gives with a sink, over factored and held arms.
package check_test

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

// Roots: 0 is a `oneOf` beside a member `k`, 5 is that `oneOf` under `wrap` beside `n`, 7 is an `anyOf` over the `oneOf`
// and an object needing `c`, 9 is an `anyOf` beside `k`. The first arm holds an object `o` needing `d`. `@` takes the text that holds the choice nodes unfactored.
@(private = "file")
CHOICES_IR :: `{"root":ROOT,"uri":"",
"nodes":[{"k":"o","one_of":[2,4],"object":2,"resource":0@},
{"k":"s","resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"o","object":3,"resource":0},
{"k":"o","one_of":[2,4],"resource":0@},
{"k":"o","any_of":[6,8],"resource":0@},
{"k":"nbifsao","object":4,"resource":0},
{"k":"o","any_of":[2,4],"object":2,"resource":0@},
{"k":"o","object":5,"resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":3,"required":true},{"name":"o","node":10}]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":1,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"k","node":1}]},
{"additional":-1,"keys":-1,"members":[{"name":"wrap","node":6},{"name":"n","node":3}]},
{"additional":-1,"keys":-1,"members":[{"name":"c","node":3,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"d","node":3,"required":true}]}],
"anchors":[],"names":[],"bases":[]}`

@(private = "file")
Want_Entry :: struct {
	kind:     check.Error_Kind,
	instance: string,
	keyword:  string,
}

@(private = "file")
choices_plan :: proc(t: ^testing.T, root: string, held: bool, loc := #caller_location) -> check.Plan {
	text, _ := strings.replace_all(CHOICES_IR, "ROOT", root, context.temp_allocator)
	text, _ = strings.replace_all(text, "@", `,"unique":true` if held else "", context.temp_allocator)
	return mock.ir_compile(t, text, loc = loc)
}

// The entries of `input` checked streamed or built with a sink.
@(private = "file")
entries_of :: proc(t: ^testing.T, plan: ^check.Plan, input: string, opts: check.Options, on_doc: bool, loc := #caller_location) -> []Want_Entry {
	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	r: check.Result
	if on_doc {
		doc, berr := mock.build_text(input)
		testing.expectf(t, berr == nil, "build of %q: %v", input, berr, loc = loc)
		defer tape.destroy(&doc)
		r = check.check_document(&doc, plan, opts, &sink)
	} else {
		r = mock.check_text(input, plan, opts = opts, sink = &sink)
	}
	defer check.result_destroy(&r)
	testing.expectf(t, !r.valid, "%q (doc %v) passed", input, on_doc, loc = loc)
	got := make([]Want_Entry, len(sink.entries), context.temp_allocator)
	for e, i in sink.entries {
		inst, _ := strings.clone(e.instance_location, context.temp_allocator)
		kw, _ := strings.clone(e.keyword_location, context.temp_allocator)
		got[i] = {e.kind, inst, kw}
	}
	return got
}

// Checks `input` streamed and built with a sink and expects exactly `want`, in order.
@(private = "file")
expect_entries :: proc(t: ^testing.T, plan: ^check.Plan, input: string, opts: check.Options, want: []Want_Entry, loc := #caller_location) {
	for on_doc in ([?]bool{false, true}) {
		got := entries_of(t, plan, input, opts, on_doc, loc)
		testing.expectf(t, slice.equal(got, want), "%q (doc %v):\n  got  %v\n  want %v", input, on_doc, got, want, loc = loc)
	}
}

// Without `arm_errors` a failed choice is one entry at its keyword, beside every failure outside it, whether its arms
// are factored or held.
@(test)
test_failed_choice_is_named_once :: proc(t: ^testing.T) {
	util.deadline(t)
	for held in ([?]bool{false, true}) {
		one_of := choices_plan(t, "0", held)
		defer check.plan_destroy(&one_of)
		expect_entries(t, &one_of, `{"k":1}`, {}, {{.No_Arm, "", "/oneOf"}, {.Wrong_Kind, "/k", "/properties/k/type"}})
		expect_entries(t, &one_of, `{"a":"x"}`, {}, {{.No_Arm, "", "/oneOf"}})
		expect_entries(t, &one_of, `{"a":1,"b":"x"}`, {}, {{.Many_Arms, "", "/oneOf"}})
		expect_entries(t, &one_of, `{"o":{},"k":1}`, {}, {{.No_Arm, "", "/oneOf"}, {.Wrong_Kind, "/k", "/properties/k/type"}})

		any_of := choices_plan(t, "9", held)
		defer check.plan_destroy(&any_of)
		expect_entries(t, &any_of, `{"k":1}`, {}, {{.No_Arm, "", "/anyOf"}, {.Wrong_Kind, "/k", "/properties/k/type"}})
		expect_entries(t, &any_of, `{"b":2}`, {}, {{.No_Arm, "", "/anyOf"}})

		wrapped := choices_plan(t, "5", held)
		defer check.plan_destroy(&wrapped)
		expect_entries(t, &wrapped, `{"wrap":{"a":"x"},"n":"s"}`, {}, {{.No_Arm, "/wrap", "/properties/wrap/oneOf"}, {.Wrong_Kind, "/n", "/properties/n/type"}})

		nested := choices_plan(t, "7", held)
		defer check.plan_destroy(&nested)
		expect_check(t, &nested, `{"c":1}`, true)
		expect_entries(t, &nested, `{"c":"x"}`, {}, {{.No_Arm, "", "/anyOf"}})
		expect_entries(t, &nested, `{"a":1,"b":"x","c":"x"}`, {}, {{.No_Arm, "", "/anyOf"}})
	}
}

// With `arm_errors` a failed choice adds the errors of each failed arm, and factored and held arms give the same
// entries in both modes.
@(test)
test_arm_errors_name_each_failed_arm :: proc(t: ^testing.T) {
	util.deadline(t)
	one_of := choices_plan(t, "0", false)
	defer check.plan_destroy(&one_of)
	expect_entries(t, &one_of, `{"a":"x"}`, {arm_errors = true}, {{.No_Arm, "", "/oneOf"}, {.Missing_Field, "", "/oneOf/1/required"}, {.Wrong_Kind, "/a", "/oneOf/0/properties/a/type"}})
	expect_entries(t, &one_of, `{"a":1,"b":"x"}`, {arm_errors = true}, {{.Many_Arms, "", "/oneOf"}})
	expect_entries(t, &one_of, `{"o":{}}`, {arm_errors = true}, {
		{.No_Arm, "", "/oneOf"}, {.Missing_Field, "", "/oneOf/0/required"}, {.Missing_Field, "", "/oneOf/1/required"},
		{.Missing_Field, "/o", "/oneOf/0/properties/o/required"},
	})
	nested := choices_plan(t, "7", false)
	defer check.plan_destroy(&nested)
	expect_entries(t, &nested, `{"c":"x"}`, {arm_errors = true}, {
		{.No_Arm, "", "/anyOf"}, {.No_Arm, "", "/anyOf/0/oneOf"}, {.Missing_Field, "", "/anyOf/0/oneOf/0/required"},
		{.Missing_Field, "", "/anyOf/0/oneOf/1/required"}, {.Wrong_Kind, "/c", "/anyOf/1/properties/c/type"},
	})

	cases := [?][2]string{
		{"0", `{"k":1}`}, {"0", `{"a":"x"}`}, {"0", `{"a":1,"b":"x","k":[]}`}, {"0", `{"o":{},"k":1}`}, {"0", `{"a":1,"o":{"d":"x"},"b":3}`},
		{"9", `{"k":1}`}, {"9", `{"b":2}`},
		{"5", `{"wrap":{"a":"x"},"n":"s"}`}, {"5", `{"wrap":{"a":1,"b":"x"}}`},
		{"7", `{"c":"x"}`}, {"7", `{"a":1,"b":"x","c":"x"}`}, {"7", `{"a":"x","c":null}`},
	}
	for c in cases {
		factored, held := choices_plan(t, c[0], false), choices_plan(t, c[0], true)
		defer check.plan_destroy(&factored)
		defer check.plan_destroy(&held)
		expect_check(t, &factored, c[1], false)
		expect_check(t, &held, c[1], false)
		for arm_errors in ([?]bool{false, true}) {
			for on_doc in ([?]bool{false, true}) {
				a := entries_of(t, &factored, c[1], {arm_errors = arm_errors}, on_doc)
				b := entries_of(t, &held, c[1], {arm_errors = arm_errors}, on_doc)
				testing.expectf(t, slice.equal(a, b), "root %s %q (arm_errors %v, doc %v):\n  factored %v\n  held     %v", c[0], c[1], arm_errors, on_doc, a, b)
			}
		}
	}
}

// A root object with `a` an integer, `if` it holds `k` `then` (or `else`, by COND) `b` is a string and `c.d` a string,
// and `not` a string `z`.
@(private = "file")
IF_NOT_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":0,"cond":COND,"not":3,"resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"nbifsao","object":3,"resource":0},
{"k":"i","resource":0},
{"k":"s","resource":0},
{"k":"nbifsao","resource":0},
{"k":"nbifsao","object":4,"resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":4}]},
{"additional":-1,"keys":-1,"members":[{"name":"k","node":6,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":5},{"name":"c","node":7}]},
{"additional":-1,"keys":-1,"members":[{"name":"z","node":5,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"d","node":5}]}],
"anchors":[],"names":[],"bases":[]}`

// Without `arm_errors`, a factored value under `not` and `if` names a failed `not` once and keeps the errors of the
// branch its condition picks.
@(test)
test_basic_errors_under_not_and_if :: proc(t: ^testing.T) {
	util.deadline(t)
	for cond in ([?]string{"[1,2,-1]", "[1,-1,2]"}) {
		text, _ := strings.replace_all(IF_NOT_IR, "COND", cond, context.temp_allocator)
		plan := mock.ir_compile(t, text)
		defer check.plan_destroy(&plan)
		testing.expectf(t, .Factored in plan.records[0].flags, "cond %s: root not factored", cond)
		then := cond == "[1,2,-1]"
		expect_check(t, &plan, `{"k":1,"a":"x","b":2,"c":{"d":3}}`, false)
		expect_check(t, &plan, `{"k":1,"b":2,"c":{"d":3}}`, !then)
		expect_check(t, &plan, `{"a":"x","b":2,"c":{"d":3}}`, false)
		expect_check(t, &plan, `{"z":"q","b":2}`, false)
		expect_check(t, &plan, `{"k":1,"z":"q","b":2}`, false)
		expect_check(t, &plan, `{"z":1,"b":"s","c":{"d":"x"}}`, true)
		expect_check(t, &plan, `{"k":1,"a":2}`, true)
	}
	text, _ := strings.replace_all(IF_NOT_IR, "COND", "[1,2,-1]", context.temp_allocator)
	plan := mock.ir_compile(t, text)
	defer check.plan_destroy(&plan)
	expect_entries(t, &plan, `{"k":1,"a":"x","b":2,"c":{"d":3},"z":"q"}`, {}, {
		{.Not_Allowed, "", "/not"},
		{.Wrong_Kind, "/a", "/properties/a/type"},
		{.Wrong_Kind, "/b", "/then/properties/b/type"},
		{.Wrong_Kind, "/c/d", "/then/properties/c/properties/d/type"},
	})
}

// Discriminated union: branch 0 (`kind: "http"`, requires `kind` + `url`, `timeout` integer >= 1) vs
// branch 1 (`kind: "file"`, requires `kind` + `path`, `path` string).
@(private = "file")
DISCRIMINATED_IR :: `{"root":0,"uri":"",
"nodes":[
  {"k":"o","CHOICE":[1,2],"resource":0@},
  {"k":"o","object":0,"resource":0},
  {"k":"o","object":1,"resource":0},
  {"k":"s","const":"http","resource":0},
  {"k":"s","resource":0},
  {"k":"i","minimum":"1","resource":0},
  {"k":"s","const":"file","resource":0},
  {"k":"s","min_length":1,"resource":0}
],
"arrays":[],
"objects":[
  {"additional":-1,"keys":-1,"members":[
    {"name":"kind","node":3,"required":true},
    {"name":"url","node":4,"required":true},
    {"name":"timeout","node":5}
  ]},
  {"additional":-1,"keys":-1,"members":[
    {"name":"kind","node":6,"required":true},
    {"name":"path","node":7,"required":true}
  ]}
],
"anchors":[],"names":[],"bases":[]}`

// With `best_match = true`, a failed `oneOf` or `anyOf` scores candidate branches and reports only the
// closest branch's near-miss leaf failure(s) alongside `.No_Arm` (whose `expected` names the branch).
@(test)
test_best_match_picks_closest_discriminated_branch :: proc(t: ^testing.T) {
	util.deadline(t)
	for choice_kw in ([2]string{"one_of", "any_of"}) {
		kw_ptr := "/oneOf" if choice_kw == "one_of" else "/anyOf"
		for held in ([?]bool{false, true}) {
			text1, _ := strings.replace_all(DISCRIMINATED_IR, "CHOICE", choice_kw)
			defer delete(text1)
			text, _ := strings.replace_all(text1, "@", `,"unique":true` if held else "")
			defer delete(text)
			plan := mock.ir_compile(t, text)
			defer check.plan_destroy(&plan)

			// Valid input still passes with zero issues under `best_match`.
			for on_doc in ([?]bool{false, true}) {
				sink: check.Sink
				check.sink_init(&sink); defer check.sink_destroy(&sink)
				r: check.Result
				if on_doc {
					doc, _ := mock.build_text(`{"kind":"http","url":"https://example.com","timeout":5}`); defer tape.destroy(&doc)
					r = check.check_document(&doc, &plan, {best_match = true}, &sink)
				} else {
					r = mock.check_text(`{"kind":"http","url":"https://example.com","timeout":5}`, &plan, opts = {best_match = true}, sink = &sink)
				}
				defer check.result_destroy(&r)
				testing.expectf(t, r.valid && len(sink.entries) == 0, "valid input failed: %v", sink.entries)
			}

			// Near-miss on branch 0 (`timeout: -5`): branch 0 has 1 error, branch 1 has 2 (`kind` const + missing `path`).
			want_b0 := [?]Want_Entry{
				{.No_Arm, "", kw_ptr},
				{.Below_Minimum, "/timeout", strings.concatenate({kw_ptr, "/0/properties/timeout/minimum"}, context.temp_allocator)},
			}
			expect_entries(t, &plan, `{"kind":"http","url":"https://example.com","timeout":-5}`, {best_match = true}, want_b0[:])

			// Verify `.No_Arm` carries `expected == "branch 0"` in both stream and doc modes.
			for on_doc in ([?]bool{false, true}) {
				sink: check.Sink
				check.sink_init(&sink); defer check.sink_destroy(&sink)
				r: check.Result
				if on_doc {
					doc, _ := mock.build_text(`{"kind":"http","url":"https://example.com","timeout":-5}`); defer tape.destroy(&doc)
					r = check.check_document(&doc, &plan, {best_match = true}, &sink)
				} else {
					r = mock.check_text(`{"kind":"http","url":"https://example.com","timeout":-5}`, &plan, opts = {best_match = true}, sink = &sink)
				}
				defer check.result_destroy(&r)
				testing.expect_value(t, len(sink.entries), 2)
				if len(sink.entries) >= 1 {
					testing.expect_value(t, sink.entries[0].kind, check.Error_Kind.No_Arm)
					testing.expect_value(t, sink.entries[0].expected, "branch 0")
				}
			}

			// Near-miss on branch 1 (`path: ""` too short): branch 1 wins!
			want_b1 := [?]Want_Entry{
				{.No_Arm, "", kw_ptr},
				{.Too_Short, "/path", strings.concatenate({kw_ptr, "/1/properties/path/minLength"}, context.temp_allocator)},
			}
			expect_entries(t, &plan, `{"kind":"file","path":""}`, {best_match = true}, want_b1[:])

			// Also verify `check_value` path produces the exact same `best_match` result!
			{
				members := [?]rules.Member_Value{
					{key = "kind", value = rules.Value(string("file"))},
					{key = "path", value = rules.Value(string(""))},
				}
				sink: check.Sink
				check.sink_init(&sink); defer check.sink_destroy(&sink)
				rv := check.check_value(rules.Value(members[:]), &plan, {best_match = true}, &sink)
				defer check.result_destroy(&rv)
				testing.expect(t, !rv.valid)
				testing.expect_value(t, len(sink.entries), 2)
				if len(sink.entries) == 2 {
					testing.expect_value(t, sink.entries[0].kind, check.Error_Kind.No_Arm)
					testing.expect_value(t, sink.entries[0].expected, "branch 1")
					testing.expect_value(t, sink.entries[1].kind, check.Error_Kind.Too_Short)
					testing.expect_value(t, sink.entries[1].instance_location, "/path")
				}
			}
		}
	}

	// Root-kind preference: `oneOf: [{type: "string"}, {type: "object", required: ["a","b"], properties: {a: int, b: int}}]`
	// Given `{"a":"x","b":"y"}`, branch 0 has 1 root Wrong_Kind error while branch 1 has 2 leaf errors;
	// branch 1 matches the outer object type and must win!
	root_kind_ir := `{"root":0,"uri":"",
	"nodes":[
	  {"k":"nbifsao","one_of":[1,2],"resource":0},
	  {"k":"s","resource":0},
	  {"k":"o","object":0,"resource":0},
	  {"k":"i","resource":0}
	],
	"arrays":[],
	"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":3,"required":true},{"name":"b","node":3,"required":true}]}],
	"anchors":[],"names":[],"bases":[]}`
	rk_plan := mock.ir_compile(t, root_kind_ir)
	defer check.plan_destroy(&rk_plan)
	expect_entries(t, &rk_plan, `{"a":"x","b":"y"}`, {best_match = true}, {
		{.No_Arm, "", "/oneOf"},
		{.Wrong_Kind, "/a", "/oneOf/1/properties/a/type"},
		{.Wrong_Kind, "/b", "/oneOf/1/properties/b/type"},
	})

	// `Many_Arms` on `oneOf` is unaffected by `best_match = true`.
	one_of := choices_plan(t, "0", false)
	defer check.plan_destroy(&one_of)
	expect_entries(t, &one_of, `{"a":1,"b":"x"}`, {best_match = true}, {{.Many_Arms, "", "/oneOf"}})
}

@(test)
test_skip_formats_exempts_only_listed_formats :: proc(t: ^testing.T) {
	util.deadline(t)
	d := rules.Description{root = 0}
	append(&d.nodes,
		rules.Node{kinds = {.Object}, array = -1, object = 0},
		rules.Node{kinds = {.String}, array = -1, object = -1, rules = {format = "email", assert_format = true}},
		rules.Node{kinds = {.String}, array = -1, object = -1, rules = {format = "uuid", assert_format = true}},
		rules.Node{kinds = {.String}, array = -1, object = -1, rules = {format = "date-time", assert_format = true}},
	)
	members := [?]rules.Member{
		{name = "email", node = 1},
		{name = "id", node = 2},
		{name = "ts", node = 3},
	}
	append(&d.objects, rules.Object{members = members[:], additional = rules.NONE, keys = rules.NONE})
	defer {
		delete(d.nodes)
		delete(d.objects)
	}
	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	bad_email := `{"email":"not-an-email","id":"550e8400-e29b-41d4-a716-446655440000","ts":"2026-01-02T03:04:05Z"}`
	bad_both := `{"email":"not-an-email","id":"not-a-uuid","ts":"2026-01-02T03:04:05Z"}`

	// Without `skip_formats`, bad email fails.
	for on_doc in ([?]bool{false, true}) {
		got := entries_of(t, &plan, bad_email, {}, on_doc)
		testing.expect_value(t, len(got), 1)
		if len(got) == 1 {
			testing.expect_value(t, got[0].kind, check.Error_Kind.Bad_Format)
			testing.expect_value(t, got[0].instance, "/email")
		}
	}

	// With `skip_formats = {.Email}`, bad email passes while bad uuid still fails (stream, doc, and value).
	for on_doc in ([?]bool{false, true}) {
		sink: check.Sink
		check.sink_init(&sink); defer check.sink_destroy(&sink)
		r: check.Result
		if on_doc {
			doc, _ := mock.build_text(bad_email); defer tape.destroy(&doc)
			r = check.check_document(&doc, &plan, {skip_formats = {.Email}}, &sink)
		} else {
			r = mock.check_text(bad_email, &plan, opts = {skip_formats = {.Email}}, sink = &sink)
		}
		defer check.result_destroy(&r)
		testing.expectf(t, r.valid && len(sink.entries) == 0, "expected valid with skip_formats={.Email}, got %v", sink.entries)
	}
	expect_entries(t, &plan, bad_both, {skip_formats = {.Email}}, {{.Bad_Format, "/id", "/properties/id/format"}})

	// `check_value` also respects `skip_formats`.
	val_members := [?]rules.Member_Value{
		{key = "email", value = rules.Value(string("not-an-email"))},
		{key = "id", value = rules.Value(string("550e8400-e29b-41d4-a716-446655440000"))},
		{key = "ts", value = rules.Value(string("2026-01-02T03:04:05Z"))},
	}
	rv := check.check_value(rules.Value(val_members[:]), &plan, {skip_formats = {.Email}})
	defer check.result_destroy(&rv)
	testing.expect(t, rv.valid)
}

// Nested `anyOf`/`oneOf` under `best_match = true` must disable recursive `best_match` inside candidate
// arm scoring so a 20-layer binary choice DAG stays linear instead of exploding `2^20` times.
@(test)
test_best_match_nested_choices_no_exponential_blowup :: proc(t: ^testing.T) {
	util.deadline(t)
	DEPTH :: 20

	// 1. 20-layer binary DAG (`any_of = [i+1, i+1]`): quiet pass memoizes via `Verdict_Memo`, and
	// disabling recursive `best_match` keeps error emission linear instead of `2^20` re-evaluations.
	{
		d := rules.Description{root = 0}
		defer {
			for n in d.nodes { delete(n.any_of) }
			delete(d.nodes)
		}
		for i in 0 ..< DEPTH {
			arms := make([]rules.Node_Index, 2)
			arms[0] = rules.Node_Index(i + 1)
			arms[1] = rules.Node_Index(i + 1)
			append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, any_of = arms, rules = {unique = true}})
		}
		append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})

		plan, cerr := check.compile(&d)
		testing.expect_value(t, cerr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		for on_doc in ([?]bool{false, true}) {
			sink: check.Sink
			check.sink_init(&sink); defer check.sink_destroy(&sink)
			r: check.Result
			if on_doc {
				doc, _ := mock.build_text(`42`); defer tape.destroy(&doc)
				r = check.check_document(&doc, &plan, {best_match = true}, &sink)
			} else {
				r = mock.check_text(`42`, &plan, opts = {best_match = true}, sink = &sink)
			}
			defer check.result_destroy(&r)
			testing.expect(t, !r.valid)
			testing.expect_value(t, r.err.kind, check.Error_Kind.No_Arm)
			// Only the outer `/anyOf` runs `best_match`; inner `/anyOf/0/anyOf` emits a single `.No_Arm`.
			testing.expect_value(t, len(sink.entries), 2)
			if len(sink.entries) == 2 {
				testing.expect_value(t, sink.entries[0].kind, check.Error_Kind.No_Arm)
				testing.expect_value(t, sink.entries[0].keyword_location, "/anyOf")
				testing.expect_value(t, sink.entries[1].kind, check.Error_Kind.No_Arm)
				testing.expect_value(t, sink.entries[1].keyword_location, "/anyOf/0/anyOf")
			}
		}

		// `best_match = true` with `sink == nil` must skip best-match scoring cleanly.
		r_nosink := mock.check_text(`42`, &plan, opts = {best_match = true})
		defer check.result_destroy(&r_nosink)
		testing.expect(t, !r_nosink.valid)
		testing.expect_value(t, r_nosink.err.kind, check.Error_Kind.No_Arm)
	}

	// 2. 20-layer chain (`any_of = [i+1, leaf_fail]`) with a tight step budget stays strictly linear.
	{
		d := rules.Description{root = 0}
		defer {
			for n in d.nodes { delete(n.any_of) }
			delete(d.nodes)
		}
		leaf_idx := rules.Node_Index(DEPTH)
		for i in 0 ..< DEPTH {
			arms := make([]rules.Node_Index, 2)
			arms[0] = rules.Node_Index(i + 1)
			arms[1] = leaf_idx
			append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, any_of = arms, rules = {unique = true}})
		}
		append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})

		plan, cerr := check.compile(&d)
		testing.expect_value(t, cerr.kind, check.Error_Kind.None)
		defer check.plan_destroy(&plan)

		opts := check.Options{best_match = true, budget = {steps = 300}}
		sink: check.Sink
		check.sink_init(&sink); defer check.sink_destroy(&sink)
		r := mock.check_text(`42`, &plan, opts = opts, sink = &sink)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expect_value(t, r.err.kind, check.Error_Kind.No_Arm)
	}
}

// Wide `oneOf` under `best_match = true` with a tight `budget.memory`: discarded candidate arm errors
// must not permanently drain `mem_budget`; only the winning branch's errors are charged.
@(test)
test_best_match_wide_oneof_does_not_overcharge_memory_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	ARMS :: 32
	d := rules.Description{root = 0}
	defer {
		for n in d.nodes {
			delete(n.one_of)
		}
		for obj in d.objects {
			delete(obj.members)
		}
		delete(d.nodes)
		delete(d.objects)
	}

	// Node 0: root `oneOf` over 32 object branches (held via `unique = true`).
	one_of_arms := make([]rules.Node_Index, ARMS)
	for i in 0 ..< ARMS {
		one_of_arms[i] = rules.Node_Index(1 + i)
	}
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = -1, one_of = one_of_arms, rules = {unique = true}})

	// Nodes 1..ARMS: branch objects. Nodes ARMS+1..ARMS+2: integer >= 1 leaf and string leaf.
	int_leaf := rules.Node_Index(1 + ARMS)
	str_leaf := rules.Node_Index(2 + ARMS)
	for i in 0 ..< ARMS {
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = i32(i)})
	}
	append(&d.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1, rules = {minimum = "1"}})
	append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})

	// Branch 0..30 each require 6 missing fields (so 31 * 6 = 186 discarded errors);
	// Branch 31 requires only `ok_key` (present) and checks `val >= 1` (1 near-miss error).
	missing_names := [6]string{"m_alpha", "m_beta", "m_gamma", "m_delta", "m_epsilon", "m_zeta"}
	for i in 0 ..< ARMS {
		if i < ARMS - 1 {
			mems := make([]rules.Member, len(missing_names))
			for nm, j in missing_names {
				mems[j] = {name = nm, node = str_leaf, required = true}
			}
			append(&d.objects, rules.Object{members = mems, additional = rules.NONE, keys = rules.NONE})
		} else {
			mems := make([]rules.Member, 2)
			mems[0] = {name = "ok_key", node = str_leaf, required = true}
			mems[1] = {name = "val", node = int_leaf, required = true}
			append(&d.objects, rules.Object{members = mems, additional = rules.NONE, keys = rules.NONE})
		}
	}

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	// 186 discarded errors would charge > 50 KiB if permanently billed to `mem_budget`.
	// With a 16 KiB memory budget, only the winning branch (2 entries) is charged and must succeed.
	opts := check.Options{best_match = true, budget = {memory = 16 * 1024}}
	input := `{"ok_key":"yes","val":-7}`
	for on_doc in ([?]bool{false, true}) {
		sink: check.Sink
		check.sink_init(&sink); defer check.sink_destroy(&sink)
		r: check.Result
		if on_doc {
			doc, _ := mock.build_text(input); defer tape.destroy(&doc)
			r = check.check_document(&doc, &plan, opts, &sink)
		} else {
			r = mock.check_text(input, &plan, opts = opts, sink = &sink)
		}
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expectf(t, r.err.kind == .No_Arm, "doc=%v expected .No_Arm (not .Exceeded), got %v", on_doc, r.err.kind)
		testing.expect_value(t, len(sink.entries), 2)
		if len(sink.entries) == 2 {
			testing.expect_value(t, sink.entries[0].expected, "branch 31")
			testing.expect_value(t, sink.entries[1].kind, check.Error_Kind.Below_Minimum)
			testing.expect_value(t, sink.entries[1].instance_location, "/val")
		}
	}
}

@(test)
test_check_error_message_and_buf :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	expect_msg :: proc(t: ^testing.T, e: check.Check_Error, actual_type, want: string, alloc: runtime.Allocator) {
		got, err := check.error_message(e, alloc, actual_type)
		testing.expect_value(t, err, nil)
		defer delete(got, alloc)
		testing.expect_value(t, got, want)

		buf: [128]u8 = ---
		bgot, owned, berr := check.error_message_buf(e, buf[:], alloc, actual_type)
		testing.expect(t, berr == nil && !owned)
		testing.expect_value(t, bgot, want)
	}

	expect_msg(t, {kind = .Wrong_Kind, expected = "integer"}, "", "expected integer", alloc)
	expect_msg(t, {kind = .Wrong_Kind, expected = "integer"}, "string", "expected integer, got string", alloc)
	expect_msg(t, {kind = .Wrong_Kind}, "null", "expected a different type, got null", alloc)
	expect_msg(t, {kind = .Missing_Field, expected = "name"}, "", `missing required property "name"`, alloc)
	expect_msg(t, {kind = .Not_Allowed, keyword = "check", expected = "a < b"}, "", "check constraint failed: a < b", alloc)
	expect_msg(t, {kind = .No_Arm, keyword = "oneOf", expected = "branch 1"}, "", "value did not match any branch of oneOf; closest: branch 1", alloc)
	expect_msg(t, {kind = .Not_Allowed, keyword = "false", keyword_path = {tape.Name("additionalProperties")}}, "", "additional property not allowed", alloc)
	expect_msg(t, {kind = .Bad_Format}, "", "string does not match format", alloc)

	// Stack buffer overflow falls back to allocator with `owned = true`.
	tiny: [4]u8 = ---
	msg, owned, err := check.error_message_buf({kind = .Wrong_Kind, expected = "integer"}, tiny[:], alloc, "string")
	testing.expect(t, err == nil && owned && msg == "expected integer, got string")
	delete(msg, alloc)
}
