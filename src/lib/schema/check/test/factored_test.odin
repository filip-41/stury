// Tests over factored check plans built from IR descriptions:
// 1. `$dynamicRef` members & OpenAPI `components`-style factored objects (`keys_site` + scope safety)
// 2. `dependentRequired` & Draft 4/7 array `dependencies` in factored objects
// 3. Factored held arrays (`Factor_Array`: `uniqueItems`, `contains`, `unevaluatedItems`, combinators, per-part counts)
// 4. Per-part `minProperties`/`maxProperties`/`minItems`/`maxItems` and `const`/`enum` on containers
// 5. Single-pass factored error parity, localized replay, repeated-key branch accuracy, and budgets.
package check_test

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/util"
import "stury:testkit/mock"

// Clones a `check.Plan` with `.Factored` cleared from all records (rebasing `.first` pointers),
// so factored and unfactored runs can be compared entry by entry.
@(private = "file")
clone_unfactored_plan :: proc(src: ^check.Plan, allocator := context.allocator) -> check.Plan {
	out := src^
	out.records = slice.clone(src.records, allocator)
	out.solo = slice.clone(src.solo, allocator)
	base := uintptr(raw_data(src.records))
	for &r in out.records {
		r.flags -= {.Factored}
		if r.first != nil {
			idx := int(uintptr(r.first) - base) / size_of(src.records[0])
			r.first = &out.records[idx]
		}
	}
	for &s in out.solo {
		s.flags -= {.Factored}
		if s.first != nil {
			idx := int(uintptr(s.first) - base) / size_of(src.records[0])
			s.first = &out.records[idx]
		}
	}
	if len(out.records) > 1 {
		out.root = &out.records[1]
	}
	return out
}

@(private = "file")
destroy_cloned_plan :: proc(p: ^check.Plan, allocator := context.allocator) {
	delete(p.records, allocator)
	delete(p.solo, allocator)
}

@(test)
test_factored_dynamic_ref_and_components :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Recursive `$dynamicRef` inside sequential `.Expects` chain (`bar` -> `baz` -> `$dynamicRef: extended#meta`).
	// Verifies both verdict AND streaming vs doc entry parity (`instance_location = "/bar/baz/foo"`, NOT "/bar/foo").
	{
		sch :: `{"root":0,"uri":"https://example.test/dyn/root",
"nodes":[{"k":"o","ref":2,"object":2,"resource":0},
{"k":"nbifsao","const":"pass","resource":0},
{"k":"o","object":0,"resource":2},
{"k":"nbifsao","ref":4,"resource":2},
{"k":"o","object":1,"resource":4},
{"k":"nbifsao","dynamic_ref":2,"resource":4}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"bar","node":3}]},
{"additional":-1,"keys":-1,"members":[{"name":"baz","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"foo","node":1}]}],
"anchors":[["meta",0,0],["meta",2,2]],
"names":[[0,"meta"],[2,"extended"],[4,"bar"]],
"bases":[{"steps":["$defs","extended"],"uri":"https://example.test/dyn/extended"},{"steps":["$defs","bar"],"uri":"https://example.test/dyn/bar"}]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)

		expect_check(t, &c, `{"foo":"pass","bar":{"baz":{"foo":"pass"}}}`, true)
		expect_check(t, &c, `{"foo":"pass","bar":{"baz":{"foo":"fail"}}}`, false)

		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		r := mock.check_text(`{"foo":"pass","bar":{"baz":{"foo":"fail"}}}`, &c, &mock.FMT, {}, &sink)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expect_value(t, len(sink.entries), 1)
		if len(sink.entries) == 1 {
			testing.expect_value(t, sink.entries[0].instance_location, "/bar/baz/foo")
			testing.expect_value(t, sink.entries[0].keyword_location, "/$ref/properties/bar/$ref/properties/baz/$dynamicRef/properties/foo/const")
		}
	}

	// 2. OpenAPI `components`-style patternProperties + `$dynamicRef` + merged `keys_site` (`patternProperties["^x-"]` + `propertyNames`).
	{
		sch :: `{"root":0,"uri":"https://example.test/openapi/root",
"nodes":[{"k":"o","object":5,"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"s","resource":0},
{"k":"o","object":1,"resource":0},
{"k":"nbifsao","dynamic_ref":5,"resource":0},
{"k":"o","object":2,"resource":0},
{"k":"nbifsao","enum":["string","integer","object"],"resource":0,"has_enum":true},
{"k":"o","ref":1,"unevaluated_properties":12,"object":4,"resource":0},
{"k":"nbifsao","all_of":[9,10],"resource":0},
{"k":"nbifsao","ref":3,"resource":0},
{"k":"o","object":3,"resource":0},
{"k":"nbifsao","pattern":"^[A-Za-z_][A-Za-z0-9_]*$","resource":0},
{"k":"","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"patterns":[["^x-",2]]},
{"additional":4,"keys":-1},
{"additional":-1,"keys":-1,"members":[{"name":"type","node":6}]},
{"additional":-1,"keys":11},
{"additional":-1,"keys":-1,"members":[{"name":"schemas","node":8}]},
{"additional":-1,"keys":-1,"members":[{"name":"components","node":7}]}],
"anchors":[["ext",0,0],["schema",0,5]],
"names":[[0,"ext"],[1,"specExt"],[3,"schemasContainer"],[5,"defaultSchema"]],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)

		// Compare factored plan against unfactored clone entry-for-entry.
		unfac := clone_unfactored_plan(&c)
		defer destroy_cloned_plan(&unfac)

		expect_check(t, &c, `{"components":{"schemas":{"User":{"type":"object"}},"x-vendor":"ok"}}`, true)
		expect_check(t, &c, `{"components":{"schemas":{"Bad-Name":{"type":"object"}}}}`, false)
		expect_check(t, &c, `{"components":{"schemas":{"User":{"type":"bogus"}}}}`, false)
		expect_check(t, &c, `{"components":{"x-vendor":123}}`, false)
		expect_check(t, &c, `{"components":{"unknown":true}}`, false)

		bad := `{"components":{"schemas":{"1bad":{"type":"nope"}},"x-v":9,"extra":1}}`
		s_fac, s_unfac: check.Sink
		check.sink_init(&s_fac)
		check.sink_init(&s_unfac)
		defer check.sink_destroy(&s_fac)
		defer check.sink_destroy(&s_unfac)
		rf := mock.check_text(bad, &c, &mock.FMT, {}, &s_fac)
		ru := mock.check_text(bad, &unfac, &mock.FMT, {}, &s_unfac)
		defer check.result_destroy(&rf)
		defer check.result_destroy(&ru)
		testing.expect(t, !rf.valid && !ru.valid)
		expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], "openapi components parity", compare_at = true)
	}

	// 3. Multi-choice `components`-style merged `keys_site` (`oneOf` arm with `propertyNames` inside factored member).
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","all_of":[1,4],"resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":3,"resource":0},
{"k":"o","object":2,"resource":0},
{"k":"nbifsao","pattern":"^[a-z]+$","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"v","node":3}]},
{"additional":-1,"keys":-1,"members":[{"name":"meta","node":2}]},
{"additional":-1,"keys":6},
{"additional":-1,"keys":-1,"members":[{"name":"meta","node":5}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		unfac := clone_unfactored_plan(&c)
		defer destroy_cloned_plan(&unfac)

		expect_check(t, &c, `{"meta":{"v":1,"ok":2}}`, true)
		bad := `{"meta":{"BAD":1,"v":"nope"}}`
		expect_check(t, &c, bad, false)

		s_fac, s_unfac: check.Sink
		check.sink_init(&s_fac)
		check.sink_init(&s_unfac)
		defer check.sink_destroy(&s_fac)
		defer check.sink_destroy(&s_unfac)
		rf := mock.check_text(bad, &c, &mock.FMT, {}, &s_fac)
		ru := mock.check_text(bad, &unfac, &mock.FMT, {}, &s_unfac)
		defer check.result_destroy(&rf)
		defer check.result_destroy(&ru)
		expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], "multi-choice keys_site", compare_at = true)
	}

	// 4. Dynamic scope safety: outer `$dynamicAnchor` overrides inner `$dynamicAnchor` when entered via outer resource,
	// while referencing inner resource standalone preserves inner binding (`#/$defs/inner`).
	{
		sch :: `{"root":0,"uri":"https://example.test/dynscope/outer",
"nodes":[{"k":"o","all_of":[2],"object":1,"resource":0},
{"k":"nbifsao","const":"outer","resource":0},
{"k":"nbifsao","ref":3,"resource":0},
{"k":"o","object":0,"resource":3},
{"k":"nbifsao","dynamic_ref":3,"resource":3}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"child","node":4}]},
{"additional":-1,"keys":-1,"members":[{"name":"tag","node":1}]}],
"anchors":[["node",0,0],["node",3,3]],
"names":[[0,"node"],[3,"inner"]],
"bases":[{"steps":["$defs","inner"],"uri":"https://example.test/dynscope/inner"}]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)
		expect_check(t, &c, `{"tag":"outer","child":{"tag":"outer","child":{"tag":"outer"}}}`, true)
		expect_check(t, &c, `{"tag":"outer","child":{"tag":"wrong"}}`, false)
	}
}

@(test)
test_factored_dependent_required :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. `dependentRequired` across `allOf` + `anyOf` + `oneOf` + quoted/special keys.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","all_of":[1,5],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"s","resource":0},
{"k":"s","resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","any_of":[6,8],"resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"s","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"card","node":2},{"name":"billing","node":3},{"name":"cvv","node":4}],"dependents":[{"name":"card","required":["billing","cvv"]}]},
{"additional":-1,"keys":-1,"members":[{"name":"a\"b","node":7}],"dependents":[{"name":"a\"b","required":["c\nd"]}]},
{"additional":-1,"keys":-1,"members":[{"name":"token","node":9,"required":true}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)
		unfac := clone_unfactored_plan(&c)
		defer destroy_cloned_plan(&unfac)

		expect_check(t, &c, `{"card":"4111","billing":"1 St","cvv":123,"a\"b":1,"c\nd":2}`, true)
		expect_check(t, &c, `{"card":"4111","billing":"1 St","cvv":123,"a\"b":1,"token":"ok"}`, true)
		expect_check(t, &c, `{"card":"4111","billing":"1 St"}`, false)
		expect_check(t, &c, `{"a\"b":1}`, false)

		for bad in ([?]string{`{"card":"4111"}`, `{"a\"b":1}`}) {
			s_fac, s_unfac: check.Sink
			check.sink_init(&s_fac)
			check.sink_init(&s_unfac)
			rf := mock.check_text(bad, &c, &mock.FMT, {}, &s_fac)
			ru := mock.check_text(bad, &unfac, &mock.FMT, {}, &s_unfac)
			expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], bad, compare_at = true)
			check.result_destroy(&rf)
			check.result_destroy(&ru)
			check.sink_destroy(&s_fac)
			check.sink_destroy(&s_unfac)
		}
	}

	// 2. Draft-07 array `dependencies` inside factored object preserves `"dependencies"` keyword name.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","all_of":[1,3],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"bar","node":2}],"dependents":[{"name":"bar","required":["foo"]}],"dependencies":true},
{"additional":-1,"keys":-1,"members":[{"name":"foo","node":4}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)
		unfac := clone_unfactored_plan(&c)
		defer destroy_cloned_plan(&unfac)

		expect_check(t, &c, `{"foo":1,"bar":2}`, true)
		expect_check(t, &c, `{"foo":1}`, true)
		expect_check(t, &c, `{"bar":2}`, false)

		s_fac, s_unfac: check.Sink
		check.sink_init(&s_fac)
		check.sink_init(&s_unfac)
		defer check.sink_destroy(&s_fac)
		defer check.sink_destroy(&s_unfac)
		rf := mock.check_text(`{"bar":2}`, &c, &mock.FMT, {}, &s_fac)
		ru := mock.check_text(`{"bar":2}`, &unfac, &mock.FMT, {}, &s_unfac)
		defer check.result_destroy(&rf)
		defer check.result_destroy(&ru)
		expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], "draft07 dependencies", compare_at = true)
		if len(s_fac.entries) == 1 {
			testing.expect_value(t, s_fac.entries[0].keyword, "dependencies")
			testing.expect_value(t, s_fac.entries[0].expected, "foo")
		}
	}
}

@(test)
test_factored_arrays :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. `applicator`'s `tags`-style held array: `uniqueItems`, `contains`, `minContains`, `maxContains`, `items`, `unevaluatedItems: false`.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":0,"resource":0},
{"k":"a","min_items":2,"max_items":4,"unique":true,"unevaluated_items":4,"array":0,"resource":0},
{"k":"s","resource":0},
{"k":"nbifsao","const":"urgent","resource":0},
{"k":"","resource":0}],
"arrays":[{"items":-1,"prefix":[2],"contains":3,"min_contains":1,"max_contains":1,"evaluates_contains":true}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"tags","node":1}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		unfac := clone_unfactored_plan(&c)
		defer destroy_cloned_plan(&unfac)

		// Verify `tags` member record has `.Factored` set!
		found_fac := false
		for &r in c.records {
			if c.meta[r.meta].name == "tags" && .Factored in r.flags {
				found_fac = true
			}
		}
		testing.expect(t, found_fac)

		expect_check(t, &c, `{"tags":["alpha","urgent"]}`, true)
		expect_check(t, &c, `{"tags":["urgent","beta"]}`, false) // index 1 `"beta"` unevaluated -> invalid
		expect_check(t, &c, `{"tags":["urgent","urgent"]}`, false) // duplicate + 2 urgent
		expect_check(t, &c, `{"tags":["urgent"]}`, false) // minItems 2
		expect_check(t, &c, `{"tags":["alpha","beta"]}`, false) // contains missing + idx 1 unevaluated

		for bad in ([?]string{`{"tags":["urgent","beta"]}`, `{"tags":["urgent","urgent"]}`, `{"tags":["urgent"]}`, `{"tags":["alpha","beta"]}`}) {
			s_fac, s_unfac: check.Sink
			check.sink_init(&s_fac)
			check.sink_init(&s_unfac)
			rf := mock.check_text(bad, &c, &mock.FMT, {}, &s_fac)
			ru := mock.check_text(bad, &unfac, &mock.FMT, {}, &s_unfac)
			expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], bad, compare_at = true)
			check.result_destroy(&rf)
			check.result_destroy(&ru)
			check.sink_destroy(&s_fac)
			check.sink_destroy(&s_unfac)
		}
	}

	// 2. `uniqueItems` spill (>32 items), escapes, canonical numbers (`1` == `1.0` == `1e0`), containers, AND nested factored arrays.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"a","unique":true,"array":0,"resource":0},
{"k":"nbifsao","any_of":[2,3,4],"resource":0},
{"k":"s","resource":0},
{"k":"f","resource":0},
{"k":"a","unique":true,"resource":0}],
"arrays":[{"items":1}],
"objects":[],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)

		// Build a 40-element array (>32 inline string spill!) ending with an escaped duplicate `"\u006b0"`.
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '[')
		for i in 0 ..< 40 {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, `"k`)
			strings.write_int(&sb, i)
			strings.write_byte(&sb, '"')
		}
		strings.write_byte(&sb, ']')
		expect_check(t, &c, strings.to_string(sb), true)

		strings.builder_reset(&sb)
		strings.write_byte(&sb, '[')
		for i in 0 ..< 39 {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, `"k`)
			strings.write_int(&sb, i)
			strings.write_byte(&sb, '"')
		}
		strings.write_string(&sb, `,"\u006b0"]`)
		expect_check(t, &c, strings.to_string(sb), false)

		// Canonical number equality + nested unique array conflict (`[1, 2]` vs `[1.0, 2]`).
		expect_check(t, &c, `[1, 2, "1"]`, true)
		expect_check(t, &c, `[1, 1.0]`, false)
		expect_check(t, &c, `[[1, 2], [2, 1]]`, true)
		expect_check(t, &c, `[[1, 1.0]]`, false) // inner array fails uniqueItems
		expect_check(t, &c, `[[1, 2], [1.0, 2]]`, false) // outer array fails uniqueItems on containers
	}

	// 3. Array `anyOf`/`oneOf`/`not`/`if` + `minItems`/`maxItems` + `const`/`enum` + contradictory `minContains`/`maxContains`.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","one_of":[1,2,4],"resource":0},
{"k":"a","const":[1,2],"resource":0},
{"k":"a","min_items":3,"max_items":4,"array":0,"resource":0},
{"k":"s","resource":0},
{"k":"a","enum":[[true,false],["x"]],"resource":0,"has_enum":true}],
"arrays":[{"items":3}],
"objects":[],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		unfac := clone_unfactored_plan(&c)
		defer destroy_cloned_plan(&unfac)

		expect_check(t, &c, `[1, 2]`, true)
		expect_check(t, &c, `["a", "b", "c"]`, true)
		expect_check(t, &c, `[true, false]`, true)
		expect_check(t, &c, `[1, 3]`, false)
		expect_check(t, &c, `["a", "b"]`, false)
		expect_check(t, &c, `["a", "b", 3]`, false)

		for bad in ([?]string{`[1, 3]`, `["a", "b"]`, `["a", "b", 3]`}) {
			s_fac, s_unfac: check.Sink
			check.sink_init(&s_fac)
			check.sink_init(&s_unfac)
			rf := mock.check_text(bad, &c, &mock.FMT, {}, &s_fac)
			ru := mock.check_text(bad, &unfac, &mock.FMT, {}, &s_unfac)
			expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], bad, compare_at = true)
			check.result_destroy(&rf)
			check.result_destroy(&ru)
			check.sink_destroy(&s_fac)
			check.sink_destroy(&s_unfac)
		}
	}

	// 4. Binary and grouped-name array parity.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":0,"resource":0},
{"k":"a","unique":true,"array":0,"resource":0},
{"k":"nbifsao","const":"ok","resource":0},
{"k":"s","resource":0}],
"arrays":[{"items":3,"contains":2,"evaluates_contains":true}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"v","node":1,"required":true}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)

		expect_check(t, &c, `{"v": ["ok", "extra"]}`, true, format = &mock.BINARY_FMT)
		expect_check(t, &c, `{"v": ["ok", "ok"]}`, false, format = &mock.BINARY_FMT)

		group_sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":1,"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"a","unique":true,"array":0,"resource":0},
{"k":"nbifsao","const":"ok","resource":0},
{"k":"s","resource":0}],
"arrays":[{"items":4,"contains":3,"evaluates_contains":true}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"v","node":2,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"r","node":1,"required":true}]}],
"anchors":[],
"names":[],
"bases":[]}`
		cx := mock.ir_compile(t, group_sch)
		defer check.plan_destroy(&cx)

		expect_group(t, &cx, `{"r":{"v":"ok"}}`, true)
		expect_group(t, &cx, `{"r":{"v":"ok","v":"extra"}}`, true)
		expect_group(t, &cx, `{"r":{"v":"ok","v":"ok"}}`, false)
	}
}

@(test)
test_factored_part_counts_and_const_enum :: proc(t: ^testing.T) {
	util.deadline(t)

	// Per-part `minProperties` / `maxProperties`, container `const` / `enum`, and single-candidate `enum` keyword fidelity.
	sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","max_members":4,"all_of":[1],"resource":0},
{"k":"nbifsao","any_of":[2,3,4],"resource":0},
{"k":"o","const":{"kind":"empty"},"resource":0},
{"k":"o","enum":[{"kind":"single"}],"resource":0,"has_enum":true},
{"k":"o","min_members":2,"max_members":3,"object":0,"resource":0},
{"k":"nbifsao","const":"pair","resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"kind","node":5,"required":true},{"name":"v","node":6,"required":true}]}],
"anchors":[],
"names":[],
"bases":[]}`
	c := mock.ir_compile(t, sch)
	defer check.plan_destroy(&c)
	testing.expect(t, .Factored in c.records[0].flags)
	unfac := clone_unfactored_plan(&c)
	defer destroy_cloned_plan(&unfac)

	expect_check(t, &c, `{"kind":"empty"}`, true)
	expect_check(t, &c, `{"kind":"single"}`, true)
	expect_check(t, &c, `{"kind":"pair","v":7}`, true)
	expect_check(t, &c, `{"kind":"pair","v":7,"extra":1}`, true)
	expect_check(t, &c, `{"kind":"pair","v":7,"e1":1,"e2":2}`, false) // inner maxProperties 3 fails (outer maxProperties 4 passes!)
	expect_check(t, &c, `{"kind":"pair","v":7,"e1":1,"e2":2,"e3":3}`, false) // outer maxProperties 4 + inner maxProperties 3 fail
	expect_check(t, &c, `{}`, false) // all 3 branches fail

	for bad in ([?]string{`{"kind":"pair","v":7,"e1":1,"e2":2}`, `{"kind":"pair","v":7,"e1":1,"e2":2,"e3":3}`, `{}`}) {
		s_fac, s_unfac: check.Sink
		check.sink_init(&s_fac)
		check.sink_init(&s_unfac)
		rf := mock.check_text(bad, &c, &mock.FMT, {}, &s_fac)
		ru := mock.check_text(bad, &unfac, &mock.FMT, {}, &s_unfac)
		expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], bad, compare_at = true)
		check.result_destroy(&rf)
		check.result_destroy(&ru)
		check.sink_destroy(&s_fac)
		check.sink_destroy(&s_unfac)
	}

	// Direct-error conjunctive `allOf` (non-conjoined via `patternProperties`) + per-part `minProperties` / `maxProperties`:
	// verifies verdict vs sink `rv.err == rs.err` parity including exact `keyword_location`!
	{
		dir_sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","all_of":[1,4],"resource":0},
{"k":"nbifsao","min_members":2,"object":0,"resource":0},
{"k":"i","resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","max_members":3,"object":1,"resource":0},
{"k":"s","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":2}],"patterns":[["^x_",3]]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":5}]}],
"anchors":[],
"names":[],
"bases":[]}`
		cd := mock.ir_compile(t, dir_sch)
		defer check.plan_destroy(&cd)
		testing.expect(t, .Factored in cd.records[0].flags)
		testing.expect_value(t, cd.uses[0].verdict_rec, i32(0))

		for bad in ([?]string{`{"a":1}`, `{"a":1,"b":"ok","c":2,"d":3}`, `{"a":"nope","b":"ok"}`, `{"a":1,"x_1":"bad"}`}) {
			rv := mock.check_text(bad, &cd)
			defer check.result_destroy(&rv)
			s: check.Sink
			check.sink_init(&s)
			defer check.sink_destroy(&s)
			rs := mock.check_text(bad, &cd, &mock.FMT, {}, &s)
			defer check.result_destroy(&rs)
			testing.expect(t, !rv.valid && !rs.valid && len(s.entries) > 0)
			if len(s.entries) > 0 {
				testing.expect_value(t, rv.err.kind, rs.err.kind)
				testing.expect_value(t, rv.err.keyword, rs.err.keyword)
				testing.expect_value(t, rv.err.instance_location, rs.err.instance_location)
				testing.expect_value(t, rv.err.keyword_location, rs.err.keyword_location)
			}
		}
	}
}

@(test)
test_factored_single_pass_errors_and_repeated_keys :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Single-pass direct error emission + localized replay on an object with prefix & suffix siblings:
	// preserves exact file byte offsets (`at`), instance locations, keyword locations, and continues validating siblings!
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":4,"resource":0},
{"k":"i","resource":0},
{"k":"o","one_of":[3,5],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"i","resource":0},
{"k":"o","all_of":[8,10],"unevaluated_properties":12,"resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":3,"resource":0},
{"k":"s","resource":0},
{"k":"","resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":4,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":6,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"x","node":9,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"y","node":11}]},
{"additional":-1,"keys":-1,"members":[{"name":"ok_head","node":1},{"name":"spec_obj","node":2},{"name":"conj_obj","node":7},{"name":"tail","node":13}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		unfac := clone_unfactored_plan(&c)
		defer destroy_cloned_plan(&unfac)

		input := `{"ok_head":"bad_head","spec_obj":{"a":"nope"},"conj_obj":{"y":99,"z":true},"tail":"bad_tail"}`
		expect_check(t, &c, input, false)

		s_fac, s_unfac: check.Sink
		check.sink_init(&s_fac)
		check.sink_init(&s_unfac)
		defer check.sink_destroy(&s_fac)
		defer check.sink_destroy(&s_unfac)
		rf := mock.check_text(input, &c, &mock.FMT, {}, &s_fac)
		ru := mock.check_text(input, &unfac, &mock.FMT, {}, &s_unfac)
		defer check.result_destroy(&rf)
		defer check.result_destroy(&ru)
		expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], "prefix/suffix offset & continuation", compare_at = true)
	}

	// 2. Repeated keys inside a shared subschema (`then/if/$ref` & `then/else/$ref`).
	// Verifies `.First`, `.Last`, `.Refuse`, escaped keys, and factored vs unfactored exact branch path match!
	{
		sch2 :: `{"root":0,"uri":"",
"nodes":[{"k":"o","cond":[4,6,11],"object":3,"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"b","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"nbifsao","const":true,"resource":0},
{"k":"nbifsao","cond":[7,9,10],"resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"nbifsao","const":1,"resource":0},
{"k":"nbifsao","ref":1,"resource":0},
{"k":"nbifsao","ref":1,"resource":0},
{"k":"nbifsao","ref":1,"resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"val","node":2,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"go","node":5,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"mode","node":8,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"go","node":3}]}],
"anchors":[],
"names":[[1,"shared"]],
"bases":[]}`
		c := mock.ir_compile(t, sch2)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)
		unfac := clone_unfactored_plan(&c)
		defer destroy_cloned_plan(&unfac)

		dup_mode_1_then_2 := `{"go":true,"mode":1,"mo\u0064e":2,"val":"bad"}`
		dup_mode_2_then_1 := `{"go":true,"mo\u0064e":2,"mode":1,"val":"bad"}`
		dup_go := `{"go":false,"go":true,"mode":1,"val":"bad"}`

		// Under `.First`: `"mode": 1` wins -> `/then/then/$ref/properties/val/type`.
		{
			s1, s2: check.Sink
			check.sink_init(&s1)
			check.sink_init(&s2)
			defer check.sink_destroy(&s1)
			defer check.sink_destroy(&s2)
			r1 := mock.check_text(dup_mode_1_then_2, &c, &mock.FMT, {dups = .First}, &s1)
			r2 := mock.check_text(dup_mode_1_then_2, &unfac, &mock.FMT, {dups = .First}, &s2)
			defer check.result_destroy(&r1)
			defer check.result_destroy(&r2)
			testing.expect(t, !r1.valid && len(s1.entries) == 1)
			if len(s1.entries) == 1 {
				testing.expect_value(t, s1.entries[0].keyword_location, "/then/then/$ref/properties/val/type")
			}
			expect_entries_equal(t, s1.entries[:], s2.entries[:], "dup First -> then/then", compare_at = true)
		}

		// Under `.Last`: `"mode": 1` wins on `dup_mode_2_then_1` -> `/then/then/$ref/properties/val/type`;
		// `"go": true` wins on `dup_go` -> `/then/then/$ref/properties/val/type`.
		{
			s1, s2: check.Sink
			check.sink_init(&s1)
			check.sink_init(&s2)
			defer check.sink_destroy(&s1)
			defer check.sink_destroy(&s2)
			r1 := mock.check_text(dup_mode_2_then_1, &c, &mock.FMT, {dups = .Last}, &s1)
			r2 := mock.check_text(dup_mode_2_then_1, &unfac, &mock.FMT, {dups = .Last}, &s2)
			defer check.result_destroy(&r1)
			defer check.result_destroy(&r2)
			testing.expect(t, !r1.valid && len(s1.entries) == 1)
			if len(s1.entries) == 1 {
				testing.expect_value(t, s1.entries[0].keyword_location, "/then/then/$ref/properties/val/type")
			}
			expect_entries_equal(t, s1.entries[:], s2.entries[:], "dup Last -> then/then", compare_at = true)

			check.sink_clear(&s1)
			check.sink_clear(&s2)
			r3 := mock.check_text(dup_go, &c, &mock.FMT, {dups = .First}, &s1)
			r4 := mock.check_text(dup_go, &unfac, &mock.FMT, {dups = .First}, &s2)
			defer check.result_destroy(&r3)
			defer check.result_destroy(&r4)
			testing.expect(t, !r3.valid && len(s1.entries) == 1)
			if len(s1.entries) == 1 {
				testing.expect_value(t, s1.entries[0].keyword_location, "/else/$ref/properties/val/type")
			}
			expect_entries_equal(t, s1.entries[:], s2.entries[:], "dup First -> else", compare_at = true)
		}

		// Under `.Refuse`: duplicate key refuses with `.Duplicate_Key`.
		expect_check(t, &c, dup_mode_1_then_2, false, opts = {dups = .Refuse}, check_doc = false)
		expect_check(t, &c, dup_go, false, opts = {dups = .Refuse}, check_doc = false)
	}

	// 3. Lone-`if` annotation regression (`collect_evaluates` stack overflow fix) + `Budget` guards.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","cond":[1,-1,-1],"unevaluated_properties":3,"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","resource":0},
{"k":"","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"foo","node":2}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		expect_check(t, &c, `{"foo":1}`, true)
		expect_check(t, &c, `{"bar":1}`, false)
	}

	// 4. Binary and names-ahead formats on a factored array (`uniqueItems` + `items`).
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"a","min_items":2,"unique":true,"array":0,"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"s","resource":0}],
"arrays":[{"items":1}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"k","node":2,"required":true}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		for f in ([?]^tape.Format{&mock.BINARY_FMT, &mock.NAMES_FMT}) {
			expect_check(t, &c, `[{"k":"a"},{"k":"b"}]`, true, format = f)
			expect_check(t, &c, `[{"k":"a"},{"k":"a"}]`, false, format = f)
		}
	}

	// 5. Tight `Budget` (`memory`, `steps`, `nodes`, `depth`) cleanly returns `.Exceeded` in replay & factored arrays without leaks.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","one_of":[1,3],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":2,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":4,"required":true}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)

		r_nodes := mock.check_text(`{"a":"bad"}`, &c, &mock.FMT, {budget = {nodes = 1}}, &sink)
		defer check.result_destroy(&r_nodes)
		testing.expect(t, !r_nodes.valid)
		testing.expect_value(t, r_nodes.err.kind, check.Error_Kind.Exceeded)

		// Tiny memory budget on invalid replay returns `.Exceeded`, never hangs or panics!
		check.sink_clear(&sink)
		r_mem := mock.check_text(`{"a":"bad"}`, &c, &mock.FMT, {budget = {memory = 64}}, &sink)
		defer check.result_destroy(&r_mem)
		testing.expect(t, !r_mem.valid)
		testing.expect_value(t, r_mem.err.kind, check.Error_Kind.Exceeded)
	}

	// 6. Zero whole-file reread proof: a 24 KiB skipped prefix sibling + invalid factored sub-object passes under `budget.memory = 4096`
	// in BOTH Tier 1 (`direct_errors` single-pass) AND Tier 2 (`oneOf` localized byte-slice replay) without building a 24 KiB Document!
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":4,"resource":0},
{"k":"o","all_of":[2,4],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"s","resource":0},
{"k":"o","one_of":[7,9],"resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":3,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"n","node":3,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"s","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":8,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":10,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"conj","node":1},{"name":"disj","node":6}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)

		big_prefix := strings.builder_make()
		defer strings.builder_destroy(&big_prefix)
		strings.write_string(&big_prefix, `{"unused_huge":[`)
		for i in 0 ..< 2500 {
			if i > 0 { strings.write_byte(&big_prefix, ',') }
			strings.write_int(&big_prefix, i)
		}
		strings.write_string(&big_prefix, `],"conj":{"n":"bad","s":123},"disj":{"a":"bad"}}`)

		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		r := mock.check_text(strings.to_string(big_prefix), &c, &mock.FMT, {arm_errors = true, budget = {memory = 4096}}, &sink)
		defer check.result_destroy(&r)
		testing.expect(t, !r.valid)
		testing.expect(t, r.err.kind != .Exceeded)
		testing.expect_value(t, len(sink.entries), 5)
	}
}

@(test)
test_factored_empty_key_property_names_counts_and_replay_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Empty-string key `""` in Tier 1 `unevaluatedProperties: false`, nested `""` property paths, and `in_seq`.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","all_of":[1],"unevaluated_properties":3,"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":2}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)
		unfac := clone_unfactored_plan(&c)
		defer destroy_cloned_plan(&unfac)

		expect_check(t, &c, `{"": 1}`, false)
		expect_check(t, &c, `{"a": 1, "": {"nested": true}}`, false)

		for bad in ([?]string{`{"": 1}`, `{"a": 1, "": {"nested": true}}`}) {
			s_fac, s_unfac: check.Sink
			check.sink_init(&s_fac)
			check.sink_init(&s_unfac)
			rf := mock.check_text(bad, &c, &mock.FMT, {}, &s_fac)
			ru := mock.check_text(bad, &unfac, &mock.FMT, {}, &s_unfac)
			expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], bad, compare_at = true)
			testing.expect_value(t, len(s_fac.entries), 1)
			if len(s_fac.entries) == 1 {
				testing.expect_value(t, s_fac.entries[0].instance_location, "/")
			}
			check.result_destroy(&rf)
			check.result_destroy(&ru)
			check.sink_destroy(&s_fac)
			check.sink_destroy(&s_unfac)
		}

		// Nested empty-string property key `{"": {"nested": "bad"}}` keeps `"//nested"` as its JSON Pointer!
		sch_empty_prop :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":1,"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"nested","node":2}]},
{"additional":-1,"keys":-1,"members":[{"name":"","node":1}]}],
"anchors":[],
"names":[],
"bases":[]}`
		ce := mock.ir_compile(t, sch_empty_prop)
		defer check.plan_destroy(&ce)
		expect_check(t, &ce, `{"":{"nested":"bad"}}`, false)
		r_emp := mock.check_text(`{"":{"nested":"bad"}}`, &ce)
		defer check.result_destroy(&r_emp)
		testing.expect_value(t, r_emp.err.instance_location, "//nested")
	}

	// 2. Do NOT merge `propertyNames` onto non-object / constrained value schemas (`can_merge` guard).
	{
		// `properties.a` is `{type: array}`, then `{type: array, items: integer}`, then `{const: {BAD: 1}}`, each beside
		// `patternProperties: {"^a$": {propertyNames: {pattern: "^[a-z]+$"}}}`.
		for sch in ([?]string{
			`{"root":0,"uri":"",
"nodes":[{"k":"o","object":1,"resource":0},
{"k":"a","resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","pattern":"^[a-z]+$","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":3},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}],"patterns":[["^a$",2]]}],
"anchors":[],
"names":[],
"bases":[]}`,
			`{"root":0,"uri":"",
"nodes":[{"k":"o","object":1,"resource":0},
{"k":"a","array":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","pattern":"^[a-z]+$","resource":0}],
"arrays":[{"items":2}],
"objects":[{"additional":-1,"keys":4},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}],"patterns":[["^a$",3]]}],
"anchors":[],
"names":[],
"bases":[]}`,
			`{"root":0,"uri":"",
"nodes":[{"k":"o","object":1,"resource":0},
{"k":"nbifsao","const":{"BAD":1},"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","pattern":"^[a-z]+$","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":3},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}],"patterns":[["^a$",2]]}],
"anchors":[],
"names":[],
"bases":[]}`,
		}) {
			c := mock.ir_compile(t, sch)
			defer check.plan_destroy(&c)
			unfac := clone_unfactored_plan(&c)
			defer destroy_cloned_plan(&unfac)

			bad := `{"a": {"BAD": 1}}`
			expect_check(t, &c, bad, false)

			s_fac, s_unfac: check.Sink
			check.sink_init(&s_fac)
			check.sink_init(&s_unfac)
			rf := mock.check_text(bad, &c, &mock.FMT, {}, &s_fac)
			ru := mock.check_text(bad, &unfac, &mock.FMT, {}, &s_unfac)
			expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], sch, compare_at = true)
			check.result_destroy(&rf)
			check.result_destroy(&ru)
			check.sink_destroy(&s_fac)
			check.sink_destroy(&s_unfac)
		}

		// Explicitly check both `type` at `/a` and `propertyNames` at `/a/BAD` are emitted when both fail!
		both_sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":1,"resource":0},
{"k":"a","array":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","pattern":"^[a-z]+$","resource":0}],
"arrays":[{"items":2}],
"objects":[{"additional":-1,"keys":4},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}],"patterns":[["^a$",3]]}],
"anchors":[],
"names":[],
"bases":[]}`
		c_both := mock.ir_compile(t, both_sch)
		defer check.plan_destroy(&c_both)
		s_both: check.Sink
		check.sink_init(&s_both)
		defer check.sink_destroy(&s_both)
		r_both := mock.check_text(`{"a":{"BAD":1}}`, &c_both, &mock.FMT, {}, &s_both)
		defer check.result_destroy(&r_both)
		testing.expect(t, !r_both.valid)
		saw_type, saw_pn := false, false
		for &e in s_both.entries {
			if e.instance_location == "/a" && e.keyword == "type" {
				saw_type = true
			}
			if e.instance_location == "/a/BAD" && strings.contains(e.keyword_location, "propertyNames") {
				saw_pn = true
			}
		}
		testing.expect(t, saw_type && saw_pn)
	}

	// 3. `finish_choice_leaf_counts` counts unnamed keys (stream + doc, with & without Sink, plus repeated unnamed keys under `.Last`).
	{
		sch_min :: `{"root":0,"uri":"",
"nodes":[{"k":"o","all_of":[1,3],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","min_members":2,"resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"o","object":1,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"obj","node":2}]},
{"additional":-1,"keys":-1,"members":[{"name":"x","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"obj","node":4}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c_min := mock.ir_compile(t, sch_min)
		defer check.plan_destroy(&c_min)
		testing.expect(t, .Factored in c_min.records[0].flags)
		unfac_min := clone_unfactored_plan(&c_min)
		defer destroy_cloned_plan(&unfac_min)

		expect_check(t, &c_min, `{"obj": {"a": 1, "b": 2}}`, true)
		expect_check(t, &c_min, `{"obj": {"a": 1}}`, false)
		// Repeated unnamed key `"a"` collapses to 1 member under `.Last`, failing `minProperties: 2`!
		expect_check(t, &c_min, `{"obj": {"a": 1, "a": 2}}`, false, opts = {dups = .Last})

		for bad in ([?]string{`{"obj": {"a": 1}}`, `{"obj": {"a": 1, "a": 2}}`}) {
			s_fac, s_unfac: check.Sink
			check.sink_init(&s_fac)
			check.sink_init(&s_unfac)
			rf := mock.check_text(bad, &c_min, &mock.FMT, {dups = .Last}, &s_fac)
			ru := mock.check_text(bad, &unfac_min, &mock.FMT, {dups = .Last}, &s_unfac)
			expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], bad, compare_at = true)
			check.result_destroy(&rf)
			check.result_destroy(&ru)
			check.sink_destroy(&s_fac)
			check.sink_destroy(&s_unfac)
		}

		sch_max :: `{"root":0,"uri":"",
"nodes":[{"k":"o","all_of":[1,3],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","max_members":1,"resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"o","object":1,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"obj","node":2}]},
{"additional":-1,"keys":-1,"members":[{"name":"x","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"obj","node":4}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c_max := mock.ir_compile(t, sch_max)
		defer check.plan_destroy(&c_max)
		unfac_max := clone_unfactored_plan(&c_max)
		defer destroy_cloned_plan(&unfac_max)

		expect_check(t, &c_max, `{"obj": {"a": 1}}`, true)
		expect_check(t, &c_max, `{"obj": {"a": 1, "b": 2}}`, false)

		rv_max := mock.check_text(`{"obj": {"a": 1, "b": 2}}`, &c_max)
		defer check.result_destroy(&rv_max)
		testing.expect(t, !rv_max.valid)
		testing.expect_value(t, rv_max.err.kind, check.Error_Kind.Too_Many)
		testing.expect_value(t, rv_max.err.instance_location, "/obj")

		s_fac, s_unfac: check.Sink
		check.sink_init(&s_fac)
		check.sink_init(&s_unfac)
		defer check.sink_destroy(&s_fac)
		defer check.sink_destroy(&s_unfac)
		rf := mock.check_text(`{"obj": {"a": 1, "b": 2}}`, &c_max, &mock.FMT, {}, &s_fac)
		ru := mock.check_text(`{"obj": {"a": 1, "b": 2}}`, &unfac_max, &mock.FMT, {}, &s_unfac)
		defer check.result_destroy(&rf)
		defer check.result_destroy(&ru)
		expect_entries_equal(t, s_fac.entries[:], s_unfac.entries[:], "maxProperties choice_rec", compare_at = true)
	}

	// 4. Document-backed `on_end_cold` preserves redirected `inst_owner` (`replay_doc_factored`), matching streaming verdict!
	{
		// Case 1: Redirected conjoinable `obj_arm` schema (`sink = nil` in both doc and streaming modes).
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":2,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","one_of":[3,8],"resource":0},
{"k":"o","all_of":[4],"resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"o","all_of":[6],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","resource":0},
{"k":"s","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"b","node":7,"required":true,"only_required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"head","node":1},{"name":"x","node":2}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)

		for input in ([?]string{`{"x": {"a": {}}}`, `{"head": 1, "x": {"a": {}}}`}) {

			doc, berr := mock.build_text(input)
			testing.expect_value(t, berr, nil)
			defer tape.destroy(&doc)

			r_doc := check.check_document(&doc, &c)
			defer check.result_destroy(&r_doc)
			r_stream := mock.check_text(input, &c)
			defer check.result_destroy(&r_stream)

			testing.expect(t, !r_doc.valid && !r_stream.valid)
			testing.expect_value(t, r_doc.err.kind, check.Error_Kind.Missing_Field)
			testing.expect_value(t, r_doc.err.keyword, "required")
			testing.expect_value(t, r_doc.err.expected, "b")
			testing.expect_value(t, r_doc.err.instance_location, "/x/a")
			testing.expect(t, strings.has_prefix(r_doc.err.keyword_location, "/properties/x/"))
			testing.expect_value(t, r_doc.err.instance_location, r_stream.err.instance_location)
			testing.expect_value(t, r_doc.err.keyword_location, r_stream.err.keyword_location)
		}

		// Case 2: Redirected `obj_arm` landing directly on a non-conjoinable non-direct `.Factored` arm (`dependentSchemas`),
		// forcing `on_end_cold` with `fo_doc != nil && inst_owner != owner` (`replay_doc_factored`) under `sink != nil`.
		sch2 :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":4,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","one_of":[3,10],"resource":0},
{"k":"o","all_of":[4],"object":3,"resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"o","all_of":[6],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"nbifsao","resource":0},
{"k":"s","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"b","node":7,"required":true,"only_required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":9}]},
{"additional":-1,"keys":-1,"dependents":[{"name":"a","required":[],"node":8}]},
{"additional":-1,"keys":-1,"members":[{"name":"head","node":1},{"name":"x","node":2}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c2 := mock.ir_compile(t, sch2)
		defer check.plan_destroy(&c2)

		for input in ([?]string{`{"x": {"a": {}}}`, `{"head": 1, "x": {"a": {}}}`}) {

			doc, berr := mock.build_text(input)
			testing.expect_value(t, berr, nil)
			defer tape.destroy(&doc)

			sd, ss: check.Sink
			check.sink_init(&sd)
			check.sink_init(&ss)
			defer check.sink_destroy(&sd)
			defer check.sink_destroy(&ss)

			r_doc := check.check_document(&doc, &c2, {arm_errors = true}, &sd)
			defer check.result_destroy(&r_doc)
			r_stream := mock.check_text(input, &c2, &mock.FMT, {arm_errors = true}, &ss)
			defer check.result_destroy(&r_stream)

			testing.expect(t, !r_doc.valid && !r_stream.valid)
			expect_entries_equal(t, sd.entries[:], ss.entries[:], input)
			saw_req := false
			for &e in sd.entries {
				if e.kind == .Missing_Field && e.keyword == "required" && e.expected == "b" && e.instance_location == "/x/a" && strings.has_prefix(e.keyword_location, "/properties/x/oneOf/0/") {
					saw_req = true
				}
			}
			testing.expect(t, saw_req)
		}

		// Case 3: Redirected `obj_arm` landing directly on a `closing_direct == true` `.Factored` arm
		// (`patternProperties` colliding with `"a"` disables conjoining while keeping `direct_errors == true`),
		// forcing `on_end_cold` with `fo_doc != nil && inst_owner != owner` (`replay_doc_factored`) even with `sink == nil`!
		sch3 :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":3,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","one_of":[3,9],"resource":0},
{"k":"o","all_of":[5],"object":2,"resource":0},
{"k":"o","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"o","all_of":[7],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","resource":0},
{"k":"s","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"b","node":8,"required":true,"only_required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":6}]},
{"additional":-1,"keys":-1,"patterns":[["^a$",4]]},
{"additional":-1,"keys":-1,"members":[{"name":"head","node":1},{"name":"x","node":2}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c3 := mock.ir_compile(t, sch3)
		defer check.plan_destroy(&c3)

		for input in ([?]string{`{"x": {"a": {}}}`, `{"head": 1, "x": {"a": {}}}`}) {

			doc, berr := mock.build_text(input)
			testing.expect_value(t, berr, nil)
			defer tape.destroy(&doc)

			r_doc := check.check_document(&doc, &c3)
			defer check.result_destroy(&r_doc)
			r_stream := mock.check_text(input, &c3)
			defer check.result_destroy(&r_stream)

			testing.expect(t, !r_doc.valid && !r_stream.valid)
			testing.expect_value(t, r_doc.err.kind, check.Error_Kind.Missing_Field)
			testing.expect_value(t, r_doc.err.keyword, "required")
			testing.expect_value(t, r_doc.err.expected, "b")
			testing.expect_value(t, r_doc.err.instance_location, "/x/a")
			testing.expect(t, strings.has_prefix(r_doc.err.keyword_location, "/properties/x/oneOf/0/"))
			testing.expect_value(t, r_doc.err.instance_location, r_stream.err.instance_location)
			testing.expect_value(t, r_doc.err.keyword_location, r_stream.err.keyword_location)
		}
	}

	// 5. Nested replay (`replay_stream_factored`) preserves `budget.nodes` and subtracts `h.sp + h.nest_depth` from `depth`.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":2,"resource":0},
{"k":"o","one_of":[2,5],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"o","resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"s","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":3},{"name":"ok","node":4,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"other","node":6,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"wrap","node":1}]}],
"anchors":[],
"names":[],
"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)

		// Depth 3 (`{` 1 -> `wrap: {` 2 -> `a: {` 3) plus `oneOf` arm subcheck (`nest_depth = 2`):
		// `depth = 4` allows `replay_stream_factored` (`used_depth = 1`, `t_opts.budget.depth = 3`) to report `.No_Arm` cleanly!
		r_ok_depth := mock.check_text(`{"wrap": {"a": {"x": 1}}}`, &c, &mock.FMT, {budget = {depth = 4}}, &sink)
		defer check.result_destroy(&r_ok_depth)
		testing.expect(t, !r_ok_depth.valid)
		testing.expect_value(t, r_ok_depth.err.kind, check.Error_Kind.No_Arm)

		// Depth 4 (`{` 1 -> `wrap: {` 2 -> `a: {` 3 -> `x: {` 4) with `depth = 3` exceeds cleanly.
		check.sink_clear(&sink)
		r_over_depth := mock.check_text(`{"wrap": {"a": {"x": {"y": 1}}}}`, &c, &mock.FMT, {budget = {depth = 3}}, &sink)
		defer check.result_destroy(&r_over_depth)
		testing.expect(t, !r_over_depth.valid)
		testing.expect_value(t, r_over_depth.err.kind, check.Error_Kind.Exceeded)

		// Node budget: `{"wrap": {"bad": 1}}` takes 6 tokens before `replay_stream_factored`; `nodes = 8` allows Pass 1 through `}` of `wrap`
		// and then exceeds `nodes = 8` inside `replay_stream_factored` (would silently pass budget if `sub.budget.nodes = 0`)!
		check.sink_clear(&sink)
		r_over_nodes := mock.check_text(`{"wrap": {"bad": 1}}`, &c, &mock.FMT, {arm_errors = true, budget = {nodes = 8}}, &sink)
		defer check.result_destroy(&r_over_nodes)
		testing.expect(t, !r_over_nodes.valid)
		testing.expect_value(t, r_over_nodes.err.kind, check.Error_Kind.Exceeded)
	}

	// Step budget on factored objects and factored arrays (`charge_step_one` / `charge_steps`).
	{
		obj_sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","one_of":[1,6],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","const":"a","resource":0},
{"k":"i","resource":0},
{"k":"i","resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"nbifsao","const":"b","resource":0},
{"k":"s","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"k","node":2,"required":true},{"name":"a","node":3},{"name":"b","node":4},{"name":"c","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"k","node":7,"required":true},{"name":"a","node":8}]}],
"anchors":[],
"names":[],
"bases":[]}`
		co := mock.ir_compile(t, obj_sch)
		defer check.plan_destroy(&co)
		in_obj := `{"k":"a","a":1,"b":2,"c":3}`
		r_tight := mock.check_text(in_obj, &co, &mock.FMT, {budget = {steps = 4}})
		defer check.result_destroy(&r_tight)
		testing.expect(t, !r_tight.valid)
		testing.expect_value(t, r_tight.err.kind, check.Error_Kind.Exceeded)
		r_generous := mock.check_text(in_obj, &co, &mock.FMT, {budget = {steps = 500}})
		defer check.result_destroy(&r_generous)
		testing.expect(t, r_generous.valid)

		arr_sch :: `{"root":0,"uri":"",
"nodes":[{"k":"a","unique":true,"array":0,"resource":0},
{"k":"i","resource":0},
{"k":"i","resource":0}],
"arrays":[{"items":2,"contains":1,"evaluates_contains":true}],
"objects":[],
"anchors":[],
"names":[],
"bases":[]}`
		ca := mock.ir_compile(t, arr_sch)
		defer check.plan_destroy(&ca)
		in_arr := `[1,2,3,4,5,6]`
		r_arr_tight := mock.check_text(in_arr, &ca, &mock.FMT, {budget = {steps = 4}})
		defer check.result_destroy(&r_arr_tight)
		testing.expect(t, !r_arr_tight.valid)
		testing.expect_value(t, r_arr_tight.err.kind, check.Error_Kind.Exceeded)
		r_arr_ok := mock.check_text(in_arr, &ca, &mock.FMT, {budget = {steps = 500}})
		defer check.result_destroy(&r_arr_ok)
		testing.expect(t, r_arr_ok.valid)
	}
}

// An object element of a factored array counts its members for `minProperties` and `maxProperties`.
@(test)
test_factored_array_elements_count_members :: proc(t: ^testing.T) {
	util.deadline(t)
	any_of := mock.ir_compile(t, `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","any_of":[1,3],"resource":0},
{"k":"nbifsao","array":0,"resource":0},
{"k":"nbifsao","min_members":1,"resource":0},
{"k":"nbifsao","array":1,"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","resource":0}],
"arrays":[{"items":2},{"items":4}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":5,"required":true,"only_required":true}]}],
"anchors":[],"names":[],"bases":[]}`)
	defer check.plan_destroy(&any_of)
	expect_check(t, &any_of, `[{"x":1}]`, true)
	expect_check(t, &any_of, `[{}]`, false)

	all_of := mock.ir_compile(t, `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","all_of":[1,3],"resource":0},
{"k":"nbifsao","array":0,"resource":0},
{"k":"nbifsao","min_members":1,"resource":0},
{"k":"nbifsao","array":1,"resource":0},
{"k":"nbifsao","max_members":5,"resource":0}],
"arrays":[{"items":2},{"items":4}],
"objects":[],"anchors":[],"names":[],"bases":[]}`)
	defer check.plan_destroy(&all_of)
	expect_check(t, &all_of, `[{"x":1}]`, true)
	expect_check(t, &all_of, `[{}]`, false)
	expect_check(t, &all_of, `[{"a":1,"b":1,"c":1,"d":1,"e":1,"f":1}]`, false)
}

// A factored `oneOf` that fails names `oneOf`, as the unfactored plan does.
@(test)
test_factored_one_of_names_its_keyword :: proc(t: ^testing.T) {
	util.deadline(t)
	plan := mock.ir_compile(t, `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","one_of":[2,4],"object":2,"resource":0},
{"k":"s","resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"s","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"x","node":3}]},
{"additional":-1,"keys":-1,"members":[{"name":"x","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"k","node":1}]}],
"anchors":[],"names":[],"bases":[]}`)
	defer check.plan_destroy(&plan)
	r := mock.check_text(`{"x":true}`, &plan)
	defer check.result_destroy(&r)
	testing.expect(t, !r.valid)
	testing.expect_value(t, r.err.keyword, "oneOf")
	testing.expect_value(t, r.err.keyword_location, "/oneOf")
}

// A held value inside every arm of a oneOf is judged once per arm. The verdicts remembered from one arm give the same
// entries as judging it again, which a step budget forces.
@(test)
test_remembered_verdicts_keep_entries :: proc(t: ^testing.T) {
	util.deadline(t)
	sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","one_of":[1,2],"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"o","object":1,"resource":0},
{"k":"nbifsao","any_of":[4,5,6],"resource":0},
{"k":"s","resource":0},
{"k":"i","resource":0},
{"k":"a","array":0,"resource":0}],
"arrays":[{"items":3}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"p","node":3},{"name":"q","node":3},{"name":"a","node":4,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"p","node":3},{"name":"q","node":3},{"name":"b","node":5,"required":true}]}],
"anchors":[],
"names":[],
"bases":[]}`
	c := mock.ir_compile(t, sch)
	defer check.plan_destroy(&c)
	expect_check(t, &c, `{"p": "x", "q": [1, ["y"]], "a": "z"}`, true)
	expect_check(t, &c, `{"p": [1, "x", [2]], "q": 3, "b": 4}`, true)
	for bad in ([?]string{`{"p": true}`, `{"p": [1, [true]], "q": [null], "a": 1}`, `{"p": [[1], "x"], "q": [[[false]]], "b": "c"}`}) {
		s_memo, s_again: check.Sink
		check.sink_init(&s_memo)
		check.sink_init(&s_again)
		rm := mock.check_text(bad, &c, &mock.FMT, {}, &s_memo)
		ra := mock.check_text(bad, &c, &mock.FMT, {budget = {steps = 1 << 40}}, &s_again)
		testing.expect(t, !rm.valid && !ra.valid)
		testing.expect(t, len(s_memo.entries) > 0)
		expect_entries_equal(t, s_memo.entries[:], s_again.entries[:], bad, compare_at = true)
		check.result_destroy(&rm)
		check.result_destroy(&ra)
		check.sink_destroy(&s_memo)
		check.sink_destroy(&s_again)
	}
}

// `{pad: string, v: oneOf [{x: string}, {x: integer}]}`.
@(private = "file")
WALKS_ALONE_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":3,"resource":0},
{"k":"s","resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"s","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","one_of":[2,4],"object":2,"resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"x","node":3}]},
{"additional":-1,"keys":-1,"members":[{"name":"x","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"k","node":1}]},
{"additional":-1,"keys":-1,"members":[{"name":"pad","node":1},{"name":"v","node":6}]}],
"anchors":[],"names":[],"bases":[]}`

@(private = "file", thread_local)
walked_bytes: int

@(private = "file")
counting_walk :: proc "contextless" (src: []u8, opts: tape.Options, h: ^check.Checker, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	walked_bytes += len(src)
	return mock.walk(src, opts, h, regs, check.checker_hook)
}

// With `arm_errors`, a failed factored value is judged again from its own bytes when the format's values walk
// alone, whatever the format's id, and from the whole input again when they do not, with the same entries.
@(test)
test_walks_alone_is_a_cap_not_a_format_id :: proc(t: ^testing.T) {
	util.deadline(t)
	alone := mock.FMT
	alone.id = tape.Format_Id(103)
	leaning := mock.FMT
	leaning.caps -= {.Walks_Alone}
	plan := mock.ir_compile(t, WALKS_ALONE_IR)
	defer check.plan_destroy(&plan)
	input := fmt.tprintf(`{{"pad":"%s","v":{{"x":true}}}}`, strings.repeat("p", 4096, context.temp_allocator))
	walked: [3]int
	entries: [3][dynamic]check.Check_Error
	sinks: [3]check.Sink
	for f, i in ([?]^tape.Format{&mock.FMT, &alone, &leaning}) {
		check.sink_init(&sinks[i])
		walked_bytes = 0
		r := check.check_stream(transmute([]u8)input, &plan, f, {arm_errors = true}, {}, &sinks[i], context.allocator, check.Checker, counting_walk)
		walked[i] = walked_bytes
		testing.expectf(t, !r.valid && r.err.kind != .None, "format %d: %v %v", i, r.valid, r.err.kind)
		check.result_destroy(&r)
		entries[i] = sinks[i].entries
	}
	defer for &s in sinks { check.sink_destroy(&s) }
	testing.expectf(t, walked[0] < 2 * len(input) && walked[1] < 2 * len(input), "walked %v of %d", walked, len(input))
	testing.expectf(t, walked[2] >= 2 * len(input), "walked %v of %d", walked, len(input))
	expect_entries_equal(t, entries[0][:], entries[1][:], "other id")
	expect_entries_equal(t, entries[0][:], entries[2][:], "no cap")
}

@(private = "file")
mock_build :: proc(src: []u8, opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	return mock.build_text(string(src), &mock.FMT, opts, allocator)
}

@(private = "file")
refusing_walk :: proc "contextless" (src: []u8, opts: tape.Options, h: ^check.Refusing_Checker, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return mock.walk(src, opts, h, regs, check.refusing_hook)
}

// A check through the key-refusing hook under a duplicates policy that does not refuse answers as the plain check
// does, skipped containers and repeated keys included.
@(test)
test_refusing_hook_under_other_duplicates_answers_as_the_check :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	any_n := mock.db_node(&b, mock.make_node())
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	members := [?]rules.Member{{name = "a", node = any_n}, {name = "b", node = int_n}}
	b.d.root = mock.db_node(&b, mock.db_object(&b, {members = members[:], additional = rules.NONE, keys = rules.NONE}))
	plans := [2]check.Plan{mock.db_compile(t, &b), mock.ir_compile(t, WALKS_ALONE_IR)}
	defer for &p in plans { check.plan_destroy(&p) }
	inputs := [?]string{
		`{"a":{"x":[1,{"y":2}],"z":"s"},"b":1}`, `{"a":[1,[2,[3]]],"b":"s"}`, `{"b":"s","b":1}`, `{"b":1,"b":"s"}`,
		`{"a":{"x":1,"x":2},"b":1}`, `{"pad":"p","v":{"x":"s"}}`, `{"pad":"p","v":{"x":true}}`, `{"v":{"x":1},"v":{"x":"s"}}`,
	}
	for &plan in plans {
		for input in inputs {
			for dups in ([?]tape.Duplicates{.Last, .First}) {
				opts := check.Options{dups = dups}
				want := mock.check_text(input, &plan, opts = opts)
				got := check.check_stream(transmute([]u8)input, &plan, &mock.FMT, opts, {dups = dups}, nil, context.allocator, check.Refusing_Checker, refusing_walk, mock_build)
				testing.expectf(t, got.valid == want.valid && got.err.kind == want.err.kind, "%s under %v: refusing hook %v %v, check %v %v", input, dups, got.valid, got.err.kind, want.valid, want.err.kind)
				check.result_destroy(&want)
				check.result_destroy(&got)
			}
		}
	}
}

// A check that a later repeat of a key could answer, with no builder for the document that would, refuses rather than
// giving the verdict of the value the repeat replaces.
@(test)
test_last_repeat_without_a_builder_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	members := [?]rules.Member{{name = "b", node = int_n}}
	b.d.root = mock.db_node(&b, mock.db_object(&b, {members = members[:], additional = rules.NONE, keys = rules.NONE}))
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)
	for input in ([?]string{`{"b":"s","b":1}`, `{"b":1,"b":"s"}`}) {
		r := check.check_stream(transmute([]u8)input, &plan, &mock.FMT, {dups = .Last}, {dups = .Last}, nil, context.allocator, check.Checker, counting_walk)
		testing.expectf(t, !r.valid && r.err.kind == .Unsupported, "%s: %v %v", input, r.valid, r.err.kind)
		check.result_destroy(&r)
	}
}

// A refused repeat of a key is named at the root, wherever the walk stood when the check ended.
@(test)
test_refused_repeat_is_named_at_the_root :: proc(t: ^testing.T) {
	util.deadline(t)
	plan := mock.ir_compile(t, WALKS_ALONE_IR)
	defer check.plan_destroy(&plan)
	inputs := [?]string{
		`{"pad":"a","pad":"b","v":{"x":"s"}}`,
		`{"pad":1,"pad":"b","v":{"x":"s"}}`,
		`{"v":{"x":"s","x":1},"pad":"p"}`,
		`{"v":{"x":true},"pad":"p","pad":"q"}`,
	}
	for input in inputs {
		for arm_errors in ([?]bool{false, true}) {
			sink: check.Sink
			check.sink_init(&sink)
			defer check.sink_destroy(&sink)
			r := mock.check_text(input, &plan, &mock.FMT, {dups = .Refuse, arm_errors = arm_errors}, &sink)
			defer check.result_destroy(&r)
			named := 0
			for e in sink.entries {
				if e.kind != .Duplicate_Key { continue }
				named += 1
				testing.expectf(t, e.instance_location == "" && e.keyword_location == "/duplicateKey", "%q arm_errors=%v: at %q %q", input, arm_errors, e.instance_location, e.keyword_location)
			}
			testing.expectf(t, !r.valid && named == 1, "%q arm_errors=%v: valid=%v, %d repeats named", input, arm_errors, r.valid, named)
		}
	}
}

// Streaming `check` (with and without sink, `arm_errors`, and `.Walks_Alone`) and `check_document` agree on
// repeated-key inputs across `.Last`, `.First`, `.All`, and `.Refuse`, including shared-`$ref` `if`/`then`/`else`
// branches, nested factored objects, and `minProperties`.
@(test)
test_repeated_key_dups_parity_across_stream_and_doc :: proc(t: ^testing.T) {
	util.deadline(t)
	// Shared `$ref` under `then/if/$ref`, `then/else/$ref`, and `else/$ref`, plus a nested factored object.
	sch_nested :: `{"root":0,"uri":"",
"nodes":[
{"k":"o","cond":[4,6,11],"object":3,"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"b","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"nbifsao","const":true,"resource":0},
{"k":"nbifsao","cond":[7,9,10],"resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"nbifsao","const":1,"resource":0},
{"k":"nbifsao","ref":1,"resource":0},
{"k":"nbifsao","ref":1,"resource":0},
{"k":"nbifsao","ref":1,"resource":0},
{"k":"o","cond":[13,15,17],"resource":0},
{"k":"nbifsao","object":4,"resource":0},
{"k":"nbifsao","const":1,"resource":0},
{"k":"nbifsao","object":5,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":6,"resource":0},
{"k":"s","resource":0}],
"arrays":[],
"objects":[
{"additional":-1,"keys":-1,"members":[{"name":"val","node":2,"required":true},{"name":"sub","node":12}]},
{"additional":-1,"keys":-1,"members":[{"name":"go","node":5,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"mode","node":8,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"go","node":3}]},
{"additional":-1,"keys":-1,"members":[{"name":"k","node":14,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"x","node":16,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"x","node":18,"required":true}]}],
"anchors":[],"names":[[1,"shared"]],"bases":[]}`

	// Shared `$ref` directly on `then/if/$ref`, `then/else/$ref`, and `else/$ref`.
	sch_if_else :: `{"root":0,"uri":"",
"nodes":[
{"k":"o","cond":[3,5,9],"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"nbifsao","const":true,"resource":0},
{"k":"nbifsao","cond":[6,7,8],"resource":0},
{"k":"nbifsao","ref":1,"resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"nbifsao","ref":1,"resource":0},
{"k":"nbifsao","ref":1,"resource":0},
{"k":"nbifsao","const":1,"resource":0}],
"arrays":[],
"objects":[
{"additional":-1,"keys":-1,"members":[{"name":"val","node":2,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"go","node":4,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"ok","node":10,"required":true}]}],
"anchors":[],"names":[[1,"shared"]],"bases":[]}`

	// Plain `minProperties: 2` object.
	sch_min :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":0,"min_members":2,"resource":0},{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}]}],
"anchors":[],"names":[],"bases":[]}`

	Case :: struct {
		plan:   ^check.Plan,
		inputs: []string,
	}
	p1 := mock.ir_compile(t, sch_nested); defer check.plan_destroy(&p1)
	p2 := mock.ir_compile(t, sch_if_else); defer check.plan_destroy(&p2)
	p3 := mock.ir_compile(t, sch_min); defer check.plan_destroy(&p3)

	no_alone := mock.FMT
	no_alone.caps -= {.Walks_Alone}

	cases := [?]Case{
		{&p1, {
			`{"go":true,"mo\u0064e":2,"mode":1,"val":"bad"}`,
			`{"go":false,"go":true,"mode":1,"val":"bad"}`,
			`{"go":true,"mode":1,"val":1,"sub":{"k":2,"k":1,"x":"bad"}}`,
			`{"go":true,"mode":1,"val":"bad","val":1,"sub":{"k":1,"x":"bad","x":1}}`,
		}},
		{&p2, {
			`{"go":true,"val":"bad","val":1,"ok":2}`,
			`{"go":true,"val":1,"val":"bad","ok":1}`,
			`{"go":false,"go":true,"val":"bad"}`,
		}},
		{&p3, {
			`{"a":1,"a":2}`,
			`{"a":"bad","a":1,"b":2}`,
		}},
	}
	for c in cases {
		for input in c.inputs {
			for dups in ([?]tape.Duplicates{.Last, .First, .All}) {
				doc, derr := mock.build_text(input, &mock.FMT, {dups = dups})
				testing.expectf(t, derr == nil, "build %s (%v): %v", input, dups, derr)
				defer tape.destroy(&doc)
				for arm_errors in ([?]bool{false, true}) {
					opts := check.Options{dups = dups, arm_errors = arm_errors}
					s_doc: check.Sink
					check.sink_init(&s_doc)
					defer check.sink_destroy(&s_doc)
					r_doc := check.check_document(&doc, c.plan, opts, &s_doc)
					defer check.result_destroy(&r_doc)

					for f in ([?]^tape.Format{&mock.FMT, &no_alone}) {
						s_str: check.Sink
						check.sink_init(&s_str)
						defer check.sink_destroy(&s_str)
						r_str := mock.check_text(input, c.plan, f, opts, &s_str)
						defer check.result_destroy(&r_str)
						r_ns := mock.check_text(input, c.plan, f, opts)
						defer check.result_destroy(&r_ns)

						testing.expectf(t, r_str.valid == r_doc.valid && r_ns.valid == r_doc.valid, "%s dups=%v arm=%v: stream=%v nosink=%v doc=%v", input, dups, arm_errors, r_str.valid, r_ns.valid, r_doc.valid)
						defer free_all(context.temp_allocator)
						expect_entries_equal(t, s_str.entries[:], s_doc.entries[:], fmt.tprintf("%s dups=%v arm=%v", input, dups, arm_errors), compare_at = true)
					}
				}
			}
			// `.Refuse` refuses every repeated-key input and records `.Duplicate_Key` at root.
			s_ref: check.Sink
			check.sink_init(&s_ref)
			defer check.sink_destroy(&s_ref)
			r_ref := mock.check_text(input, c.plan, &mock.FMT, {dups = .Refuse}, &s_ref)
			defer check.result_destroy(&r_ref)
			has_dup := false
			for e in s_ref.entries {
				if e.kind == .Duplicate_Key && e.instance_location == "" && e.keyword_location == "/duplicateKey" {
					has_dup = true
				}
			}
			testing.expectf(t, !r_ref.valid && has_dup, "%s .Refuse: valid=%v entries=%v", input, r_ref.valid, s_ref.entries[:])
		}
	}
}

// Wide `anyOf` and `oneOf` (thousands of failing arms) report `.No_Arm` cleanly (never `.No_Memory`),
// pass matching arms, and enforce `budget.memory` / `budget.steps` cleanly.
@(test)
test_wide_anyof_oneof_no_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	N :: 10_000
	for is_one in ([?]bool{false, true}) {
		b := mock.db_init()
		defer rules.description_destroy(&b.d)
		arms := make([]rules.Node_Index, N)
		for i in 0 ..< N {
			n := mock.make_node({.Integer})
			n.has_enum = true
			ev := make([]rules.Value, 1)
			ev[0] = i64(i)
			n.enum_of = ev
			arms[i] = mock.db_node(&b, n)
		}
		root := mock.make_node()
		if is_one {
			root.one_of = arms
		} else {
			root.any_of = arms
		}
		b.d.root = mock.db_node(&b, root)
		plan, cerr := check.compile(&b.d)
		testing.expectf(t, cerr.kind == .None, "wide %s compile: %v", "oneOf" if is_one else "anyOf", cerr)
		if cerr.kind != .None { continue }
		defer check.plan_destroy(&plan)

		want_kw := "oneOf" if is_one else "anyOf"
		for inp in ([?]string{`-1`, `"nope"`, `{"a":1}`}) {
			r_ns := mock.check_text(inp, &plan)
			testing.expectf(t, !r_ns.valid && r_ns.err.kind == .No_Arm && r_ns.err.keyword == want_kw, "%s %s no-sink: valid=%v kind=%v kw=%q", want_kw, inp, r_ns.valid, r_ns.err.kind, r_ns.err.keyword)
			check.result_destroy(&r_ns)

			sink: check.Sink
			check.sink_init(&sink)
			r_s := mock.check_text(inp, &plan, sink = &sink)
			testing.expectf(t, !r_s.valid && r_s.err.kind == .No_Arm && len(sink.entries) == 1 && sink.entries[0].keyword == want_kw, "%s %s sink: valid=%v kind=%v entries=%d", want_kw, inp, r_s.valid, r_s.err.kind, len(sink.entries))
			check.result_destroy(&r_s)
			check.sink_destroy(&sink)

			doc, derr := mock.build_text(inp)
			testing.expect(t, derr == nil)
			r_doc := check.check_document(&doc, &plan)
			testing.expectf(t, !r_doc.valid && r_doc.err.kind == .No_Arm && r_doc.err.keyword == want_kw, "%s %s doc: valid=%v kind=%v", want_kw, inp, r_doc.valid, r_doc.err.kind)
			check.result_destroy(&r_doc)
			tape.destroy(&doc)
		}

		// Last arm passes.
		r_pass := mock.check_text(`9999`, &plan)
		testing.expectf(t, r_pass.valid, "%s last arm should pass: %v", want_kw, r_pass.err)
		check.result_destroy(&r_pass)

		// Tight step budget refuses cleanly with `.Exceeded` (not `.No_Memory`).
		r_steps := mock.check_text(`-1`, &plan, opts = {budget = {steps = 500}})
		testing.expectf(t, !r_steps.valid && r_steps.err.kind == .Exceeded, "%s step budget: %v", want_kw, r_steps.err.kind)
		check.result_destroy(&r_steps)

		// Tight memory budget with `arm_errors = true` refuses cleanly with `.Exceeded` (not `.No_Memory`).
		msink: check.Sink
		check.sink_init(&msink)
		r_mem := mock.check_text(`-1`, &plan, opts = {arm_errors = true, budget = {memory = 32 * 1024}}, sink = &msink)
		testing.expectf(t, !r_mem.valid && r_mem.err.kind == .Exceeded, "%s mem budget: %v", want_kw, r_mem.err.kind)
		check.result_destroy(&r_mem)
		check.sink_destroy(&msink)
	}
}

// Replaying a factored `Choice_Span` error inside a nested sub-walk (`at_bias > 0`) must not double-add `h.at_bias`.
@(test)
test_factored_choice_span_at_bias :: proc(t: ^testing.T) {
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

// Factored `uniqueItems` / `contains` arrays taking the `for_elem` path must evaluate `fm.table`
// (scalar `enum`/`const`, through `$ref`, `allOf`, `prefixItems`, etc.) on container elements, and non-`for_elem`
// factored array containers must still apply `fm.refuse`.
@(test)
test_factored_array_unique_items_scalar_enum_const :: proc(t: ^testing.T) {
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
