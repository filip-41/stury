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
import "stury:testkit/mock"
import "stury:testkit/util"

@(test)
test_factored_dynamic_ref_and_components :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Recursive `$dynamicRef` inside sequential `.Expects` chain (`bar` -> `baz` -> `$dynamicRef: extended#meta`).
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

		expect_check_batch(t, &c, {`{"foo":"pass","bar":{"baz":{"foo":"pass"}}}`}, {`{"foo":"pass","bar":{"baz":{"foo":"fail"}}}`})
		expect_factored_parity(t, &c, {`{"foo":"pass","bar":{"baz":{"foo":"fail"}}}`},
			want_len = 1,
			want_inst = "/bar/baz/foo",
			want_kw_loc = "/$ref/properties/bar/$ref/properties/baz/$dynamicRef/properties/foo/const",
		)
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

		expect_check_batch(t, &c,
			{`{"components":{"schemas":{"User":{"type":"object"}},"x-vendor":"ok"}}`},
			{
				`{"components":{"schemas":{"Bad-Name":{"type":"object"}}}}`,
				`{"components":{"schemas":{"User":{"type":"bogus"}}}}`,
				`{"components":{"x-vendor":123}}`,
				`{"components":{"unknown":true}}`,
			},
		)
		expect_factored_parity(t, &c, {`{"components":{"schemas":{"1bad":{"type":"nope"}},"x-v":9,"extra":1}}`}, label = "openapi components parity")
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
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)

		bad := `{"meta":{"BAD":1,"v":"nope"}}`
		expect_check_batch(t, &c, {`{"meta":{"v":1,"ok":2}}`}, {bad})
		expect_factored_parity(t, &c, {bad}, label = "multi-choice keys_site")
	}

	// 4. Dynamic scope safety: outer `$dynamicAnchor` overrides inner `$dynamicAnchor` when entered via outer resource.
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
		expect_check_batch(t, &c,
			{`{"tag":"outer","child":{"tag":"outer","child":{"tag":"outer"}}}`},
			{`{"tag":"outer","child":{"tag":"wrong"}}`},
		)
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
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)

		expect_check_batch(t, &c,
			{`{"card":"4111","billing":"1 St","cvv":123,"a\"b":1,"c\nd":2}`, `{"card":"4111","billing":"1 St","cvv":123,"a\"b":1,"token":"ok"}`},
			{`{"card":"4111","billing":"1 St"}`, `{"a\"b":1}`},
		)
		expect_factored_parity(t, &c, {`{"card":"4111"}`, `{"a\"b":1}`})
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
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)

		expect_check_batch(t, &c, {`{"foo":1,"bar":2}`, `{"foo":1}`}, {`{"bar":2}`})
		expect_factored_parity(t, &c, {`{"bar":2}`}, label = "draft07 dependencies", want_len = 1, want_kw = "dependencies", want_expected = "foo")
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
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)

		found_fac := false
		for &r in c.records {
			if c.meta[r.meta].name == "tags" && .Factored in r.flags { found_fac = true }
		}
		testing.expect(t, found_fac)

		bads := []string{`{"tags":["urgent","beta"]}`, `{"tags":["urgent","urgent"]}`, `{"tags":["urgent"]}`, `{"tags":["alpha","beta"]}`}
		expect_check_batch(t, &c, {`{"tags":["alpha","urgent"]}`}, bads)
		expect_factored_parity(t, &c, bads)
	}

	// 2. `uniqueItems` spill (>32 items), escapes, canonical numbers, containers, AND nested factored arrays.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"a","unique":true,"array":0,"resource":0},
{"k":"nbifsao","any_of":[2,3,4],"resource":0},
{"k":"s","resource":0},
{"k":"f","resource":0},
{"k":"a","unique":true,"resource":0}],
"arrays":[{"items":1}],
"objects":[],"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '[')
		for i in 0 ..< 39 {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, `"k`); strings.write_int(&sb, i); strings.write_byte(&sb, '"')
		}
		prefix_len := strings.builder_len(sb)
		strings.write_string(&sb, `,"k39"]`)
		expect_check(t, &c, strings.to_string(sb), true)
		resize(&sb.buf, prefix_len)
		strings.write_string(&sb, `,"\u006b0"]`)
		expect_check_batch(t, &c,
			{`[1, 2, "1"]`, `[[1, 2], [2, 1]]`},
			{strings.to_string(sb), `[1, 1.0]`, `[[1, 1.0]]`, `[[1, 2], [1.0, 2]]`},
		)
	}

	// 3. Array `anyOf`/`oneOf`/`not`/`if` + `minItems`/`maxItems` + `const`/`enum`.
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","one_of":[1,2,4],"resource":0},
{"k":"a","const":[1,2],"resource":0},
{"k":"a","min_items":3,"max_items":4,"array":0,"resource":0},
{"k":"s","resource":0},
{"k":"a","enum":[[true,false],["x"]],"resource":0,"has_enum":true}],
"arrays":[{"items":3}],
"objects":[],"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)

		bads := []string{`[1, 3]`, `["a", "b"]`, `["a", "b", 3]`}
		expect_check_batch(t, &c, {`[1, 2]`, `["a", "b", "c"]`, `[true, false]`}, bads)
		expect_factored_parity(t, &c, bads)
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
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		expect_check_batch(t, &c, {`{"v": ["ok", "extra"]}`}, {`{"v": ["ok", "ok"]}`}, format = &mock.BINARY_FMT)

		group_sch :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":1,"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"a","unique":true,"array":0,"resource":0},
{"k":"nbifsao","const":"ok","resource":0},
{"k":"s","resource":0}],
"arrays":[{"items":4,"contains":3,"evaluates_contains":true}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"v","node":2,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"r","node":1,"required":true}]}],
"anchors":[],"names":[],"bases":[]}`
		cx := mock.ir_compile(t, group_sch)
		defer check.plan_destroy(&cx)
		expect_check_batch(t, &cx, {`{"r":{"v":"ok"}}`, `{"r":{"v":"ok","v":"extra"}}`}, {`{"r":{"v":"ok","v":"ok"}}`}, format = &mock.GROUP_FMT)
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
"anchors":[],"names":[],"bases":[]}`
	c := mock.ir_compile(t, sch)
	defer check.plan_destroy(&c)
	testing.expect(t, .Factored in c.records[0].flags)

	bads := []string{`{"kind":"pair","v":7,"e1":1,"e2":2}`, `{"kind":"pair","v":7,"e1":1,"e2":2,"e3":3}`, `{}`}
	expect_check_batch(t, &c, {`{"kind":"empty"}`, `{"kind":"single"}`, `{"kind":"pair","v":7}`, `{"kind":"pair","v":7,"extra":1}`}, bads)
	expect_factored_parity(t, &c, bads)

	// Direct-error conjunctive `allOf` + per-part `minProperties` / `maxProperties`: verdict vs sink parity.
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
"anchors":[],"names":[],"bases":[]}`
		cd := mock.ir_compile(t, dir_sch)
		defer check.plan_destroy(&cd)
		testing.expect(t, .Factored in cd.records[0].flags)
		testing.expect_value(t, cd.uses[0].verdict_rec, i32(0))

		for bad in ([?]string{`{"a":1}`, `{"a":1,"b":"ok","c":2,"d":3}`, `{"a":"nope","b":"ok"}`, `{"a":1,"x_1":"bad"}`}) {
			expect_verdict_error_parity(t, &cd, bad)
		}
	}
}

@(test)
test_factored_single_pass_errors_and_repeated_keys :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Single-pass direct error emission + localized replay on an object with prefix & suffix siblings.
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
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)

		input := `{"ok_head":"bad_head","spec_obj":{"a":"nope"},"conj_obj":{"y":99,"z":true},"tail":"bad_tail"}`
		expect_check(t, &c, input, false)
		expect_factored_parity(t, &c, {input}, label = "prefix/suffix offset & continuation")
	}

	// 2. Repeated keys inside a shared subschema (`then/if/$ref` & `then/else/$ref`).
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
"anchors":[],"names":[[1,"shared"]],"bases":[]}`
		c := mock.ir_compile(t, sch2)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)

		dup_mode_1_then_2 := `{"go":true,"mode":1,"mo\u0064e":2,"val":"bad"}`
		dup_mode_2_then_1 := `{"go":true,"mo\u0064e":2,"mode":1,"val":"bad"}`
		dup_go := `{"go":false,"go":true,"mode":1,"val":"bad"}`

		expect_factored_parity(t, &c, {dup_mode_1_then_2}, opts = {dups = .First}, label = "dup First -> then/then", want_len = 1, want_kw_loc = "/then/then/$ref/properties/val/type")
		expect_factored_parity(t, &c, {dup_mode_2_then_1}, opts = {dups = .Last}, label = "dup Last -> then/then", want_len = 1, want_kw_loc = "/then/then/$ref/properties/val/type")
		expect_factored_parity(t, &c, {dup_go}, opts = {dups = .First}, label = "dup First -> else", want_len = 1, want_kw_loc = "/else/$ref/properties/val/type")
		expect_check_batch(t, &c, nil, {dup_mode_1_then_2, dup_go}, opts = {dups = .Refuse}, check_doc = false)
	}

	// 3. Lone-`if` annotation regression (`collect_evaluates` stack overflow fix).
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","cond":[1,-1,-1],"unevaluated_properties":3,"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","resource":0},
{"k":"","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"foo","node":2}]}],
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		expect_check_batch(t, &c, {`{"foo":1}`}, {`{"bar":1}`})
	}

	// 4. Binary and names-ahead formats on a factored array (`uniqueItems` + `items`).
	{
		sch :: `{"root":0,"uri":"",
"nodes":[{"k":"a","min_items":2,"unique":true,"array":0,"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"s","resource":0}],
"arrays":[{"items":1}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"k","node":2,"required":true}]}],
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		for f in ([?]^tape.Format{&mock.BINARY_FMT, &mock.NAMES_FMT}) {
			expect_check_batch(t, &c, {`[{"k":"a"},{"k":"b"}]`}, {`[{"k":"a"},{"k":"a"}]`}, format = f)
		}
	}

	// 5. Tight `Budget` (`memory`, `nodes`) cleanly returns `.Exceeded` in replay without leaks.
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
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)
		expect_err_kind(t, &c, `{"a":"bad"}`, .Exceeded, &mock.FMT, {budget = {nodes = 1}}, &sink)
		check.sink_clear(&sink)
		expect_err_kind(t, &c, `{"a":"bad"}`, .Exceeded, &mock.FMT, {budget = {memory = 64}}, &sink)
	}

	// 6. Zero whole-file reread proof under `budget.memory = 4096`.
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
"anchors":[],"names":[],"bases":[]}`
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
		testing.expect(t, !r.valid && r.err.kind != .Exceeded)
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
"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		testing.expect(t, .Factored in c.records[0].flags)

		bads := []string{`{"": 1}`, `{"a": 1, "": {"nested": true}}`}
		expect_check_batch(t, &c, nil, bads)
		expect_factored_parity(t, &c, bads, want_len = 1, want_inst = "/")

		sch_empty_prop :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":1,"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"nested","node":2}]},
{"additional":-1,"keys":-1,"members":[{"name":"","node":1}]}],
"anchors":[],"names":[],"bases":[]}`
		ce := mock.ir_compile(t, sch_empty_prop)
		defer check.plan_destroy(&ce)
		expect_check(t, &ce, `{"":{"nested":"bad"}}`, false)
		expect_err_loc(t, &ce, `{"":{"nested":"bad"}}`, "//nested", "")
	}

	// 2. Do NOT merge `propertyNames` onto non-object / constrained value schemas (`can_merge` guard).
	{
		schemas := [?]string{
			`{"root":0,"uri":"","nodes":[{"k":"o","object":1,"resource":0},{"k":"a","resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"nbifsao","pattern":"^[a-z]+$","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":3},{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}],"patterns":[["^a$",2]]}],"anchors":[],"names":[],"bases":[]}`,
			`{"root":0,"uri":"","nodes":[{"k":"o","object":1,"resource":0},{"k":"a","array":0,"resource":0},{"k":"i","resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"nbifsao","pattern":"^[a-z]+$","resource":0}],"arrays":[{"items":2}],"objects":[{"additional":-1,"keys":4},{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}],"patterns":[["^a$",3]]}],"anchors":[],"names":[],"bases":[]}`,
			`{"root":0,"uri":"","nodes":[{"k":"o","object":1,"resource":0},{"k":"nbifsao","const":{"BAD":1},"resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"nbifsao","pattern":"^[a-z]+$","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":3},{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}],"patterns":[["^a$",2]]}],"anchors":[],"names":[],"bases":[]}`,
		}
		bad := `{"a": {"BAD": 1}}`
		for sch, idx in schemas {
			c := mock.ir_compile(t, sch)
			defer check.plan_destroy(&c)
			expect_check(t, &c, bad, false)
			expect_factored_parity(t, &c, {bad}, label = sch)

			// Explicitly check both `type` at `/a` and `propertyNames` at `/a/BAD` are emitted when both fail!
			if idx == 1 {
				s_both: check.Sink
				check.sink_init(&s_both)
				defer check.sink_destroy(&s_both)
				r_both := mock.check_text(`{"a":{"BAD":1}}`, &c, &mock.FMT, {}, &s_both)
				defer check.result_destroy(&r_both)
				testing.expect(t, !r_both.valid)
				saw_type, saw_pn := false, false
				for &e in s_both.entries {
					if e.instance_location == "/a" && e.keyword == "type" { saw_type = true }
					if e.instance_location == "/a/BAD" && strings.contains(e.keyword_location, "propertyNames") { saw_pn = true }
				}
				testing.expect(t, saw_type && saw_pn)
			}
		}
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
"anchors":[],"names":[],"bases":[]}`
		c_min := mock.ir_compile(t, sch_min)
		defer check.plan_destroy(&c_min)
		testing.expect(t, .Factored in c_min.records[0].flags)

		expect_check_batch(t, &c_min, {`{"obj": {"a": 1, "b": 2}}`}, {`{"obj": {"a": 1}}`})
		expect_check(t, &c_min, `{"obj": {"a": 1, "a": 2}}`, false, opts = {dups = .Last})
		expect_factored_parity(t, &c_min, {`{"obj": {"a": 1}}`, `{"obj": {"a": 1, "a": 2}}`}, opts = {dups = .Last})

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
"anchors":[],"names":[],"bases":[]}`
		c_max := mock.ir_compile(t, sch_max)
		defer check.plan_destroy(&c_max)

		expect_check_batch(t, &c_max, {`{"obj": {"a": 1}}`}, {`{"obj": {"a": 1, "b": 2}}`})
		expect_err_kind(t, &c_max, `{"obj": {"a": 1, "b": 2}}`, .Too_Many)
		expect_err_loc(t, &c_max, `{"obj": {"a": 1, "b": 2}}`, "/obj", "")
		expect_factored_parity(t, &c_max, {`{"obj": {"a": 1, "b": 2}}`}, label = "maxProperties choice_rec")
	}

	// 4. Document-backed `on_end_cold` preserves redirected `inst_owner` (`replay_doc_factored`), matching streaming verdict!
	{
		Redir_Case :: struct {
			sch:        string,
			kw_prefix:  string,
			with_sink:  bool,
		}
		for rc in ([?]Redir_Case{
			{
				sch = `{"root":0,"uri":"","nodes":[{"k":"o","object":2,"resource":0},{"k":"i","resource":0},{"k":"nbifsao","one_of":[3,8],"resource":0},{"k":"o","all_of":[4],"resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"o","all_of":[6],"resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"nbifsao","resource":0},{"k":"s","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"b","node":7,"required":true,"only_required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"a","node":5}]},{"additional":-1,"keys":-1,"members":[{"name":"head","node":1},{"name":"x","node":2}]}],"anchors":[],"names":[],"bases":[]}`,
				kw_prefix = "/properties/x/",
			},
			{
				sch = `{"root":0,"uri":"","nodes":[{"k":"o","object":4,"resource":0},{"k":"i","resource":0},{"k":"nbifsao","one_of":[3,10],"resource":0},{"k":"o","all_of":[4],"object":3,"resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"o","all_of":[6],"resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"nbifsao","resource":0},{"k":"nbifsao","object":2,"resource":0},{"k":"nbifsao","resource":0},{"k":"s","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"b","node":7,"required":true,"only_required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"a","node":5}]},{"additional":-1,"keys":-1,"members":[{"name":"a","node":9}]},{"additional":-1,"keys":-1,"dependents":[{"name":"a","required":[],"node":8}]},{"additional":-1,"keys":-1,"members":[{"name":"head","node":1},{"name":"x","node":2}]}],"anchors":[],"names":[],"bases":[]}`,
				kw_prefix = "/properties/x/oneOf/0/",
				with_sink = true,
			},
			{
				sch = `{"root":0,"uri":"","nodes":[{"k":"o","object":3,"resource":0},{"k":"i","resource":0},{"k":"nbifsao","one_of":[3,9],"resource":0},{"k":"o","all_of":[5],"object":2,"resource":0},{"k":"o","resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"o","all_of":[7],"resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"nbifsao","resource":0},{"k":"s","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"b","node":8,"required":true,"only_required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"a","node":6}]},{"additional":-1,"keys":-1,"patterns":[["^a$",4]]},{"additional":-1,"keys":-1,"members":[{"name":"head","node":1},{"name":"x","node":2}]}],"anchors":[],"names":[],"bases":[]}`,
				kw_prefix = "/properties/x/oneOf/0/",
			},
		}) {
			c := mock.ir_compile(t, rc.sch)
			defer check.plan_destroy(&c)
			for input in ([?]string{`{"x": {"a": {}}}`, `{"head": 1, "x": {"a": {}}}`}) {
				doc, berr := mock.build_text(input)
				testing.expect_value(t, berr, nil)
				defer tape.destroy(&doc)
				if rc.with_sink {
					sd, ss: check.Sink
					check.sink_init(&sd); check.sink_init(&ss)
					defer { check.sink_destroy(&sd); check.sink_destroy(&ss) }
					r_doc := check.check_document(&doc, &c, {arm_errors = true}, &sd)
					r_stream := mock.check_text(input, &c, &mock.FMT, {arm_errors = true}, &ss)
					defer { check.result_destroy(&r_doc); check.result_destroy(&r_stream) }
					testing.expect(t, !r_doc.valid && !r_stream.valid)
					expect_entries_equal(t, sd.entries[:], ss.entries[:], input)
					saw_req := false
					for &e in sd.entries {
						if e.kind == .Missing_Field && e.keyword == "required" && e.expected == "b" && e.instance_location == "/x/a" && strings.has_prefix(e.keyword_location, rc.kw_prefix) {
							saw_req = true
						}
					}
					testing.expect(t, saw_req)
				} else {
					r_doc := check.check_document(&doc, &c)
					r_stream := mock.check_text(input, &c)
					defer { check.result_destroy(&r_doc); check.result_destroy(&r_stream) }
					testing.expect(t, !r_doc.valid && !r_stream.valid)
					testing.expect_value(t, r_doc.err.kind, check.Error_Kind.Missing_Field)
					testing.expect_value(t, r_doc.err.keyword, "required")
					testing.expect_value(t, r_doc.err.expected, "b")
					testing.expect_value(t, r_doc.err.instance_location, "/x/a")
					testing.expect(t, strings.has_prefix(r_doc.err.keyword_location, rc.kw_prefix))
					testing.expect_value(t, r_doc.err.instance_location, r_stream.err.instance_location)
					testing.expect_value(t, r_doc.err.keyword_location, r_stream.err.keyword_location)
				}
			}
		}
	}

	// 5. Nested replay (`replay_stream_factored`) preserves `budget.nodes` and subtracts `h.sp + h.nest_depth` from `depth`.
	{
		sch :: `{"root":0,"uri":"","nodes":[{"k":"o","object":2,"resource":0},{"k":"o","one_of":[2,5],"resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"o","resource":0},{"k":"i","resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"s","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":3},{"name":"ok","node":4,"required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"other","node":6,"required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"wrap","node":1}]}],"anchors":[],"names":[],"bases":[]}`
		c := mock.ir_compile(t, sch)
		defer check.plan_destroy(&c)
		sink: check.Sink
		check.sink_init(&sink)
		defer check.sink_destroy(&sink)

		expect_err_kind(t, &c, `{"wrap": {"a": {"x": 1}}}`, .No_Arm, &mock.FMT, {budget = {depth = 4}}, &sink)
		check.sink_clear(&sink)
		expect_err_kind(t, &c, `{"wrap": {"a": {"x": {"y": 1}}}}`, .Exceeded, &mock.FMT, {budget = {depth = 3}}, &sink)
		check.sink_clear(&sink)
		expect_err_kind(t, &c, `{"wrap": {"bad": 1}}`, .Exceeded, &mock.FMT, {arm_errors = true, budget = {nodes = 8}}, &sink)
	}

	// Step budget on factored objects and factored arrays (`charge_step_one` / `charge_steps`).
	{
		for tc in ([?]struct{ sch, input: string }{
			{`{"root":0,"uri":"","nodes":[{"k":"o","one_of":[1,6],"resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"nbifsao","const":"a","resource":0},{"k":"i","resource":0},{"k":"i","resource":0},{"k":"i","resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"nbifsao","const":"b","resource":0},{"k":"s","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"k","node":2,"required":true},{"name":"a","node":3},{"name":"b","node":4},{"name":"c","node":5}]},{"additional":-1,"keys":-1,"members":[{"name":"k","node":7,"required":true},{"name":"a","node":8}]}],"anchors":[],"names":[],"bases":[]}`, `{"k":"a","a":1,"b":2,"c":3}`},
			{`{"root":0,"uri":"","nodes":[{"k":"a","unique":true,"array":0,"resource":0},{"k":"i","resource":0},{"k":"i","resource":0}],"arrays":[{"items":2,"contains":1,"evaluates_contains":true}],"objects":[],"anchors":[],"names":[],"bases":[]}`, `[1,2,3,4,5,6]`},
		}) {
			c := mock.ir_compile(t, tc.sch)
			defer check.plan_destroy(&c)
			expect_err_kind(t, &c, tc.input, .Exceeded, &mock.FMT, {budget = {steps = 4}})
			expect_verdict(t, &c, tc.input, true, &mock.FMT, {budget = {steps = 500}})
		}
	}
}

// An object element of a factored array counts its members for `minProperties` and `maxProperties`.
@(test)
test_factored_array_elements_count_members :: proc(t: ^testing.T) {
	util.deadline(t)
	any_of := mock.ir_compile(t, `{"root":0,"uri":"","nodes":[{"k":"nbifsao","any_of":[1,3],"resource":0},{"k":"nbifsao","array":0,"resource":0},{"k":"nbifsao","min_members":1,"resource":0},{"k":"nbifsao","array":1,"resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"nbifsao","resource":0}],"arrays":[{"items":2},{"items":4}],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":5,"required":true,"only_required":true}]}],"anchors":[],"names":[],"bases":[]}`)
	defer check.plan_destroy(&any_of)
	expect_check_batch(t, &any_of, {`[{"x":1}]`}, {`[{}]`})

	all_of := mock.ir_compile(t, `{"root":0,"uri":"","nodes":[{"k":"nbifsao","all_of":[1,3],"resource":0},{"k":"nbifsao","array":0,"resource":0},{"k":"nbifsao","min_members":1,"resource":0},{"k":"nbifsao","array":1,"resource":0},{"k":"nbifsao","max_members":5,"resource":0}],"arrays":[{"items":2},{"items":4}],"objects":[],"anchors":[],"names":[],"bases":[]}`)
	defer check.plan_destroy(&all_of)
	expect_check_batch(t, &all_of, {`[{"x":1}]`}, {`[{}]`, `[{"a":1,"b":1,"c":1,"d":1,"e":1,"f":1}]`})
}

// A factored `oneOf` that fails names `oneOf`, as the unfactored plan does.
@(test)
test_factored_one_of_names_its_keyword :: proc(t: ^testing.T) {
	util.deadline(t)
	plan := mock.ir_compile(t, `{"root":0,"uri":"","nodes":[{"k":"nbifsao","one_of":[2,4],"object":2,"resource":0},{"k":"s","resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"s","resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"i","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"x","node":3}]},{"additional":-1,"keys":-1,"members":[{"name":"x","node":5}]},{"additional":-1,"keys":-1,"members":[{"name":"k","node":1}]}],"anchors":[],"names":[],"bases":[]}`)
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
	sch :: `{"root":0,"uri":"","nodes":[{"k":"o","one_of":[1,2],"resource":0},{"k":"o","object":0,"resource":0},{"k":"o","object":1,"resource":0},{"k":"nbifsao","any_of":[4,5,6],"resource":0},{"k":"s","resource":0},{"k":"i","resource":0},{"k":"a","array":0,"resource":0}],"arrays":[{"items":3}],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"p","node":3},{"name":"q","node":3},{"name":"a","node":4,"required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"p","node":3},{"name":"q","node":3},{"name":"b","node":5,"required":true}]}],"anchors":[],"names":[],"bases":[]}`
	c := mock.ir_compile(t, sch)
	defer check.plan_destroy(&c)
	expect_check_batch(t, &c, {`{"p": "x", "q": [1, ["y"]], "a": "z"}`, `{"p": [1, "x", [2]], "q": 3, "b": 4}`}, nil)
	for bad in ([?]string{`{"p": true}`, `{"p": [1, [true]], "q": [null], "a": 1}`, `{"p": [[1], "x"], "q": [[[false]]], "b": "c"}`}) {
		s_memo, s_again: check.Sink
		check.sink_init(&s_memo); check.sink_init(&s_again)
		rm := mock.check_text(bad, &c, &mock.FMT, {}, &s_memo)
		ra := mock.check_text(bad, &c, &mock.FMT, {budget = {steps = 1 << 40}}, &s_again)
		testing.expect(t, !rm.valid && !ra.valid && len(s_memo.entries) > 0)
		expect_entries_equal(t, s_memo.entries[:], s_again.entries[:], bad, compare_at = true)
		check.result_destroy(&rm); check.result_destroy(&ra)
		check.sink_destroy(&s_memo); check.sink_destroy(&s_again)
	}
}

// `{pad: string, v: oneOf [{x: string}, {x: integer}]}`.
@(private = "file")
WALKS_ALONE_IR :: `{"root":0,"uri":"","nodes":[{"k":"o","object":3,"resource":0},{"k":"s","resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"s","resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"i","resource":0},{"k":"nbifsao","one_of":[2,4],"object":2,"resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"x","node":3}]},{"additional":-1,"keys":-1,"members":[{"name":"x","node":5}]},{"additional":-1,"keys":-1,"members":[{"name":"k","node":1}]},{"additional":-1,"keys":-1,"members":[{"name":"pad","node":1},{"name":"v","node":6}]}],"anchors":[],"names":[],"bases":[]}`

@(private = "file", thread_local)
walked_bytes: int

@(private = "file")
counting_walk :: proc "contextless" (src: []u8, opts: tape.Options, h: ^check.Checker, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	walked_bytes += len(src)
	return mock.walk(src, opts, h, regs, check.checker_hook)
}

@(test)
test_walks_alone_is_a_cap_not_a_format_id :: proc(t: ^testing.T) {
	util.deadline(t)
	alone := mock.FMT; alone.id = tape.Format_Id(103)
	leaning := mock.FMT; leaning.caps -= {.Walks_Alone}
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

@(test)
test_refusing_hook_under_other_duplicates_answers_as_the_check :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	any_n := mock.db_node(&b, mock.make_node())
	int_n := mock.db_node(&b, mock.make_node({.Integer}))
	plans := [2]check.Plan{compile_root(t, &b, obj_node(&b, {{name = "a", node = any_n}, {name = "b", node = int_n}})), mock.ir_compile(t, WALKS_ALONE_IR)}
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
				check.result_destroy(&want); check.result_destroy(&got)
			}
		}
	}
	// B085 C1: definite-length `.Walks_Alone` format with `.End.n == 0` must not slice 1 trailing byte on replay.
	{
		def_fmt := mock.FMT
		def_fmt.caps += {.Walks_Alone}
		def_walk :: proc "contextless" (src: []u8, opts: tape.Options, h: ^check.Checker, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
			if len(src) == 0 { return 0, tape.Fault{}, false }
			r := regs^
			if src[0] == '{' {
				if len(src) != 2 { return 0, tape.Fault{}, false }
				r, _ = check.checker_hook(h, r, {lo = 0, kind = .Object, role = .Value})
				r, _ = check.checker_hook(h, r, {lo = 1, n = 1, kind = .String, role = .Key})
				r, _ = check.checker_hook(h, r, {lo = 1, n = 1, kind = .True, role = .Value})
				r, _ = check.checker_hook(h, r, {lo = 2, n = 0, kind = .End, role = .Value})
				return 2, nil, true
			}
			// Outer object `v{xz`: inner container spans [1, 3) (len 2, `.End.n == 0`); slicing [1, 4) breaks replay.
			r, _ = check.checker_hook(h, r, {lo = 0, kind = .Object, role = .Value})
			r, _ = check.checker_hook(h, r, {lo = 0, n = 1, kind = .String, role = .Key})
			r, _ = check.checker_hook(h, r, {lo = 1, kind = .Object, role = .Value})
			r, _ = check.checker_hook(h, r, {lo = 2, n = 1, kind = .String, role = .Key})
			r, _ = check.checker_hook(h, r, {lo = 2, n = 1, kind = .True, role = .Value})
			r, _ = check.checker_hook(h, r, {lo = 3, n = 0, kind = .End, role = .Value})
			r, _ = check.checker_hook(h, r, {lo = 3, n = 0, kind = .End, role = .Value})
			return 3, nil, true
		}
		p_c1 := mock.ir_compile(t, WALKS_ALONE_IR); defer check.plan_destroy(&p_c1)
		s_c1: check.Sink; check.sink_init(&s_c1); defer check.sink_destroy(&s_c1)
		r_c1 := check.check_stream(transmute([]u8)string("v{xz"), &p_c1, &def_fmt, {}, {}, &s_c1, context.allocator, check.Checker, def_walk)
		defer check.result_destroy(&r_c1)
		testing.expectf(t, !r_c1.valid && r_c1.err.kind != .Walk, "C1 got valid=%v err=%v", r_c1.valid, r_c1.err.kind)
	}
	// B085 C3: `can_stop_early` must check open ancestor unfactored objects under `.Last` (nil `build_last`) and `.Group`.
	{
		bc3 := mock.db_init()
		arr_c3 := arr_node(&bc3, items = mock.db_node(&bc3, mock.make_node({.Integer})), kinds = {.Array, .String})
		p_c3 := compile_root(t, &bc3, single_member_obj(&bc3, "a", arr_c3))
		defer check.plan_destroy(&p_c3)
		r_last := mock.check_text_nil_build(`{"a":["bad"],"a":[1]}`, &p_c3, &mock.FMT, {dups = .Last})
		defer check.result_destroy(&r_last)
		testing.expect_value(t, r_last.err.kind, check.Error_Kind.Unsupported)
		r_grp := mock.check_text_nil_build(`{"a":["bad"],"a":[1]}`, &p_c3, &mock.FMT, {dups = .Group})
		defer check.result_destroy(&r_grp)
		testing.expect_value(t, r_grp.err.kind, check.Error_Kind.Unsupported)
	}
}

@(test)
test_last_repeat_without_a_builder_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	plan := compile_root(t, &b, single_member_obj(&b, "b", mock.db_node(&b, mock.make_node({.Integer}))))
	defer check.plan_destroy(&plan)
	for input in ([?]string{`{"b":"s","b":1}`, `{"b":1,"b":"s"}`}) {
		r := check.check_stream(transmute([]u8)input, &plan, &mock.FMT, {dups = .Last}, {dups = .Last}, nil, context.allocator, check.Checker, counting_walk)
		testing.expectf(t, !r.valid && r.err.kind == .Unsupported, "%s: %v %v", input, r.valid, r.err.kind)
		check.result_destroy(&r)
	}
}

@(test)
test_refused_repeat_is_named_at_the_root :: proc(t: ^testing.T) {
	util.deadline(t)
	plan := mock.ir_compile(t, WALKS_ALONE_IR)
	defer check.plan_destroy(&plan)
	for input in ([?]string{
		`{"pad":"a","pad":"b","v":{"x":"s"}}`,
		`{"pad":1,"pad":"b","v":{"x":"s"}}`,
		`{"v":{"x":"s","x":1},"pad":"p"}`,
		`{"v":{"x":true},"pad":"p","pad":"q"}`,
	}) {
		for arm_errors in ([?]bool{false, true}) {
			sink: check.Sink
			check.sink_init(&sink); defer check.sink_destroy(&sink)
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

@(test)
test_repeated_key_dups_parity_across_stream_and_doc :: proc(t: ^testing.T) {
	util.deadline(t)
	sch_nested :: `{"root":0,"uri":"","nodes":[{"k":"o","cond":[4,6,11],"object":3,"resource":0},{"k":"o","object":0,"resource":0},{"k":"i","resource":0},{"k":"b","resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"nbifsao","const":true,"resource":0},{"k":"nbifsao","cond":[7,9,10],"resource":0},{"k":"nbifsao","object":2,"resource":0},{"k":"nbifsao","const":1,"resource":0},{"k":"nbifsao","ref":1,"resource":0},{"k":"nbifsao","ref":1,"resource":0},{"k":"nbifsao","ref":1,"resource":0},{"k":"o","cond":[13,15,17],"resource":0},{"k":"nbifsao","object":4,"resource":0},{"k":"nbifsao","const":1,"resource":0},{"k":"nbifsao","object":5,"resource":0},{"k":"i","resource":0},{"k":"nbifsao","object":6,"resource":0},{"k":"s","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"val","node":2,"required":true},{"name":"sub","node":12}]},{"additional":-1,"keys":-1,"members":[{"name":"go","node":5,"required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"mode","node":8,"required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"go","node":3}]},{"additional":-1,"keys":-1,"members":[{"name":"k","node":14,"required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"x","node":16,"required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"x","node":18,"required":true}]}],"anchors":[],"names":[[1,"shared"]],"bases":[]}`
	sch_if_else :: `{"root":0,"uri":"","nodes":[{"k":"o","cond":[3,5,9],"resource":0},{"k":"o","object":0,"resource":0},{"k":"i","resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"nbifsao","const":true,"resource":0},{"k":"nbifsao","cond":[6,7,8],"resource":0},{"k":"nbifsao","ref":1,"resource":0},{"k":"nbifsao","object":2,"resource":0},{"k":"nbifsao","ref":1,"resource":0},{"k":"nbifsao","ref":1,"resource":0},{"k":"nbifsao","const":1,"resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"val","node":2,"required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"go","node":4,"required":true}]},{"additional":-1,"keys":-1,"members":[{"name":"ok","node":10,"required":true}]}],"anchors":[],"names":[[1,"shared"]],"bases":[]}`
	sch_min :: `{"root":0,"uri":"","nodes":[{"k":"o","object":0,"min_members":2,"resource":0},{"k":"i","resource":0}],"arrays":[],"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}]}],"anchors":[],"names":[],"bases":[]}`

	p1 := mock.ir_compile(t, sch_nested); defer check.plan_destroy(&p1)
	p2 := mock.ir_compile(t, sch_if_else); defer check.plan_destroy(&p2)
	p3 := mock.ir_compile(t, sch_min); defer check.plan_destroy(&p3)

	no_alone := mock.FMT; no_alone.caps -= {.Walks_Alone}
	Case :: struct { plan: ^check.Plan, inputs: []string }
	for c in ([?]Case{
		{&p1, {`{"go":true,"mo\u0064e":2,"mode":1,"val":"bad"}`, `{"go":false,"go":true,"mode":1,"val":"bad"}`, `{"go":true,"mode":1,"val":1,"sub":{"k":2,"k":1,"x":"bad"}}`, `{"go":true,"mode":1,"val":"bad","val":1,"sub":{"k":1,"x":"bad","x":1}}`}},
		{&p2, {`{"go":true,"val":"bad","val":1,"ok":2}`, `{"go":true,"val":1,"val":"bad","ok":1}`, `{"go":false,"go":true,"val":"bad"}`}},
		{&p3, {`{"a":1,"a":2}`, `{"a":"bad","a":1,"b":2}`}},
	}) {
		for input in c.inputs {
			expect_dups_parity(t, c.plan, input, {tape.Duplicates.Last, .First, .All}, {&mock.FMT, &no_alone}, compare_at = true)
			s_ref: check.Sink; check.sink_init(&s_ref)
			r_ref := mock.check_text(input, c.plan, &mock.FMT, {dups = .Refuse}, &s_ref)
			has_dup := false
			for e in s_ref.entries {
				if e.kind == .Duplicate_Key && e.instance_location == "" && e.keyword_location == "/duplicateKey" { has_dup = true }
			}
			testing.expectf(t, !r_ref.valid && has_dup, "%s .Refuse: valid=%v entries=%v", input, r_ref.valid, s_ref.entries[:])
			check.result_destroy(&r_ref)
			check.sink_destroy(&s_ref)
		}
	}
}

@(test)
test_wide_anyof_oneof_no_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	N :: 10_000
	for is_one in ([?]bool{false, true}) {
		b := mock.db_init()
		defer rules.description_destroy(&b.d)
		arms := make([]rules.Node_Index, N)
		for i in 0 ..< N {
			n := mock.make_node({.Integer}); n.has_enum = true
			ev := make([]rules.Value, 1); ev[0] = i64(i); n.enum_of = ev
			arms[i] = mock.db_node(&b, n)
		}
		root := mock.make_node()
		if is_one { root.one_of = arms } else { root.any_of = arms }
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

			sink: check.Sink; check.sink_init(&sink)
			r_s := mock.check_text(inp, &plan, sink = &sink)
			testing.expectf(t, !r_s.valid && r_s.err.kind == .No_Arm && len(sink.entries) == 1 && sink.entries[0].keyword == want_kw, "%s %s sink: valid=%v kind=%v entries=%d", want_kw, inp, r_s.valid, r_s.err.kind, len(sink.entries))
			check.result_destroy(&r_s); check.sink_destroy(&sink)

			doc, derr := mock.build_text(inp); testing.expect(t, derr == nil)
			r_doc := check.check_document(&doc, &plan)
			testing.expectf(t, !r_doc.valid && r_doc.err.kind == .No_Arm && r_doc.err.keyword == want_kw, "%s %s doc: valid=%v kind=%v", want_kw, inp, r_doc.valid, r_doc.err.kind)
			check.result_destroy(&r_doc); tape.destroy(&doc)
		}

		expect_verdict(t, &plan, `9999`, true)
		expect_err_kind(t, &plan, `-1`, .Exceeded, opts = {budget = {steps = 500}})
		msink: check.Sink; check.sink_init(&msink); defer check.sink_destroy(&msink)
		expect_err_kind(t, &plan, `-1`, .Exceeded, opts = {arm_errors = true, budget = {memory = 32 * 1024}}, sink = &msink)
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
	val_choice.one_of = mock.db_ids(&b, int_n, str_n)
	p1 := single_member_obj(&b, "v", mock.db_node(&b, val_choice), required = true)
	p2 := single_member_obj(&b, "tag", str_n)
	inner_fac := mock.make_node({.Object}); inner_fac.all_of = mock.db_ids(&b, p1, p2)
	outer_a := obj_node(&b, {{name = "pad", node = str_n}, {name = "inner", node = mock.db_node(&b, inner_fac), required = true}})
	outer_b := single_member_obj(&b, "other", int_n, required = true)
	root := mock.make_node({.Object}); root.one_of = mock.db_ids(&b, outer_a, outer_b)
	plan := compile_root(t, &b, mock.db_node(&b, root))
	defer check.plan_destroy(&plan)

	input := `{"pad":"0123456789abcdef","inner":{"v":true,"tag":"ok"}}`
	opts := check.Options{arm_errors = true}
	sink_stream, sink_doc: check.Sink
	check.sink_init(&sink_stream); check.sink_init(&sink_doc)
	defer { check.sink_destroy(&sink_stream); check.sink_destroy(&sink_doc) }
	rs := mock.check_text(input, &plan, nil, opts, &sink_stream); defer check.result_destroy(&rs)
	testing.expect(t, !rs.valid)
	doc, berr := mock.build_text(input); testing.expect(t, berr == nil); defer tape.destroy(&doc)
	rd := check.check_document(&doc, &plan, opts, &sink_doc); defer check.result_destroy(&rd)
	testing.expect(t, !rd.valid)
	expect_entries_equal(t, sink_stream.entries[:], sink_doc.entries[:], "choice_span at_bias", compare_at = true)
}

@(test)
test_factored_array_unique_items_scalar_enum_const :: proc(t: ^testing.T) {
	util.deadline(t)

	Case :: struct {
		input:   string,
		valid:   bool,
		err_kw:  string,
		err_cnt: int,
	}
	enum_node :: proc(b: ^mock.Desc_Builder, vals: ..rules.Value) -> rules.Node_Index {
		n := mock.make_node(rules.EVERY_KIND)
		n.has_enum = true
		n.enum_of = slice.clone(vals)
		return mock.db_node(b, n)
	}
	const_val :: proc(b: ^mock.Desc_Builder, v: rules.Value) -> rules.Node_Index {
		n := mock.make_node(rules.EVERY_KIND)
		n.const_of = v
		return mock.db_node(b, n)
	}
	verify_all_modes :: proc(t: ^testing.T, label: string, plan: ^check.Plan, cases: []Case) {
		testing.expectf(t, .Factored in plan.records[0].flags, "%s: expected factored root", label)
		for tc in cases {
			expect_check(t, plan, tc.input, tc.valid)
			if !tc.valid && tc.err_kw != "" {
				rs := mock.check_text(tc.input, plan); defer check.result_destroy(&rs)
				testing.expectf(t, rs.err.keyword == tc.err_kw, "%s stream verdict %s: kw=%q want %q", label, tc.input, rs.err.keyword, tc.err_kw)
			}
			if !tc.valid && tc.err_cnt > 0 {
				sink_s: check.Sink; check.sink_init(&sink_s); defer check.sink_destroy(&sink_s)
				rse := mock.check_text(tc.input, plan, nil, {}, &sink_s); defer check.result_destroy(&rse)
				testing.expectf(t, len(sink_s.entries) == tc.err_cnt, "%s stream sink %s: got %d, want %d", label, tc.input, len(sink_s.entries), tc.err_cnt)
			}
		}
	}

	// 1. Direct `items: {"enum": [1]}` + `uniqueItems: true`.
	{
		b := mock.db_init()
		plan := compile_root(t, &b, arr_node(&b, items = enum_node(&b, i64(1)), r = {unique = true}))
		defer check.plan_destroy(&plan)
		verify_all_modes(t, "enum+uniqueItems", &plan, {
			{`[{}]`, false, "enum", 1}, {`[[]]`, false, "enum", 1}, {`["1"]`, false, "enum", 1},
			{`[1,{}]`, false, "enum", 1}, {`[1,[]]`, false, "enum", 1}, {`[1,1]`, false, "uniqueItems", 1},
			{`[1,2]`, false, "enum", 1}, {`[{},{}]`, false, "", 3}, {`[1]`, true, "", 0}, {`[]`, true, "", 0},
		})
	}
	// 2. Direct `items: {"const": 1}` + `uniqueItems: true`.
	{
		b := mock.db_init()
		plan := compile_root(t, &b, arr_node(&b, items = const_val(&b, i64(1)), r = {unique = true}))
		defer check.plan_destroy(&plan)
		verify_all_modes(t, "const+uniqueItems", &plan, {
			{`[{}]`, false, "const", 1}, {`[[]]`, false, "const", 1}, {`["1"]`, false, "const", 1},
			{`[1,{}]`, false, "const", 1}, {`[1,1]`, false, "uniqueItems", 1}, {`[1]`, true, "", 0},
		})
	}
	// 3. Through `$ref` to scalar `enum` + `uniqueItems: true`.
	{
		b := mock.db_init()
		ref_n := mock.make_node(rules.EVERY_KIND); ref_n.ref = enum_node(&b, i64(1), "ok")
		plan := compile_root(t, &b, arr_node(&b, items = mock.db_node(&b, ref_n), r = {unique = true}))
		defer check.plan_destroy(&plan)
		verify_all_modes(t, "ref-enum+uniqueItems", &plan, {
			{`[{}]`, false, "enum", 1}, {`[[]]`, false, "enum", 1}, {`["ok",{}]`, false, "enum", 1},
			{`[1,"ok"]`, true, "", 0}, {`["ok","ok"]`, false, "uniqueItems", 1},
		})
	}
	// 4. Across `allOf` branches (one branch sets `items: {enum: [1]}`, another sets `uniqueItems: true`).
	{
		b := mock.db_init()
		a0 := arr_node(&b, items = enum_node(&b, i64(1)))
		a1 := mock.db_node(&b, mock.make_node({.Array}, {unique = true}))
		root := mock.make_node({.Array}); root.all_of = mock.db_ids(&b, a0, a1)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)
		verify_all_modes(t, "allOf-enum+uniqueItems", &plan, {
			{`[{}]`, false, "enum", 1}, {`[[]]`, false, "enum", 1}, {`[1,{}]`, false, "enum", 1},
			{`[1,1]`, false, "uniqueItems", 1}, {`[1]`, true, "", 0},
		})
	}
	// 5. `prefixItems: [{"enum": [1]}, {"const": "a"}]` + `uniqueItems: true`.
	{
		b := mock.db_init()
		pref := [2]rules.Node_Index{enum_node(&b, i64(1)), const_val(&b, "a")}
		plan := compile_root(t, &b, arr_node(&b, prefix = pref[:], r = {unique = true}))
		defer check.plan_destroy(&plan)
		verify_all_modes(t, "prefixItems-enum-const+uniqueItems", &plan, {
			{`[{}]`, false, "enum", 1}, {`[1,{}]`, false, "const", 1}, {`[1,[]]`, false, "const", 1},
			{`[1,"a"]`, true, "", 0}, {`[1,"a",{}]`, true, "", 0}, {`[1,"a",1]`, false, "uniqueItems", 1},
		})
	}
	// 6. `items: {"enum": [1]}` + `contains: {"type": "object"}` (non-unique `for_elem` path).
	{
		b := mock.db_init()
		plan := compile_root(t, &b, arr_node(&b, items = enum_node(&b, i64(1)), contains = mock.db_node(&b, mock.make_node({.Object}))))
		defer check.plan_destroy(&plan)
		verify_all_modes(t, "enum+contains", &plan, {{`[{}]`, false, "enum", 1}, {`[1,{}]`, false, "enum", 1}, {`[1]`, false, "contains", 1}})
	}
	// 7. `anyOf` combining scalar `enum` items with object items under `uniqueItems: true`.
	{
		b := mock.db_init()
		arm0 := arr_node(&b, items = enum_node(&b, i64(1)))
		arm1 := arr_node(&b, items = single_member_obj(&b, "a", mock.db_node(&b, mock.make_node({.Integer})), required = true))
		root := mock.make_node({.Array}, {unique = true}); root.any_of = mock.db_ids(&b, arm0, arm1)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)
		verify_all_modes(t, "anyOf-enum-obj+uniqueItems", &plan, {
			{`[{}]`, false, "anyOf", 1}, {`[{"a":1}]`, true, "", 0}, {`[1]`, true, "", 0}, {`[{"a":1},{"a":1}]`, false, "uniqueItems", 1},
		})
	}
	// 8. Non-`for_elem` factored array container with `fm.refuse`.
	{
		b := mock.db_init()
		a0 := arr_node(&b, items = mock.db_node(&b, mock.make_node({})))
		a1 := mock.db_node(&b, mock.make_node({.Array}, {min_items = 1}))
		root := mock.make_node({.Array}); root.all_of = mock.db_ids(&b, a0, a1)
		plan := compile_root(t, &b, mock.db_node(&b, root))
		defer check.plan_destroy(&plan)
		verify_all_modes(t, "allOf-minItems+items-false", &plan, {{`[{}]`, false, "false", 1}, {`[[]]`, false, "false", 1}, {`[1]`, false, "false", 1}})
	}
	{
		b := mock.db_init()
		any_n := mock.db_node(&b, mock.make_node(rules.EVERY_KIND))
		false_n := mock.db_node(&b, mock.make_node({}))
		pref := [3]rules.Node_Index{any_n, any_n, false_n}
		plan := compile_root(t, &b, arr_node(&b, prefix = pref[:], r = {unique = true}))
		defer check.plan_destroy(&plan)
		verify_all_modes(t, "prefixItems-false-after-dup", &plan, {{`[1,1,{}]`, false, "", 2}, {`[1,2,{}]`, false, "false", 1}, {`[1,2]`, true, "", 0}})
	}
}
