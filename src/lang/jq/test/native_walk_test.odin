package jq_tests

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
analyze_walk_src :: proc(t: ^testing.T, src: string) -> (^jq.Program, jq.Plan) {
	prog, errs := jq.compile(src)
	testing.expectf(t, len(errs) == 0, "compile %q failed: %v", src, errs)
	return prog, jq.analyze(prog)
}

@(test)
plan_compound_conditional_ops :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// Single comparisons (including flipped and negative literals) store a 1-element `.Compare` in `cw.pred_ops`.
	Single_Case :: struct {
		src: string,
		op:  query.Compare_Op,
	}
	for c in ([?]Single_Case{
		{`select(.status == "ok")`, .Eq},
		{`select(400 <= .status)`, .Ge},
		{`select(.temp < -10)`, .Lt},
	}) {
		prog, plan := analyze_walk_src(t, c.src)
		cw := &plan.hints.conditional
		testing.expect(t, cw.active)
		testing.expect(t, query.conditional_has_fast_pred(cw))
		cmp, cmp_ok := query.conditional_single_cmp(cw)
		testing.expect(t, cmp_ok)
		if cmp_ok {
			testing.expect_value(t, cmp.op, c.op)
		}
		testing.expect_value(t, len(cw.pred_ops), 1)
		jq.destroy_plan(&plan)
		jq.destroy_program(prog)
	}

	// Compound `and`, `or`, `contains`, and `not` extract into `pred_ops`.
	Extract_Case :: struct {
		src:       string,
		root_kind: query.Cond_Op_Kind,
		min_ops:   int,
	}
	cases := [?]Extract_Case{
		{`select(.service == "shipping" and .status >= 400)`, .And, 3},
		{`select(.service == "shipping" or .service == "payments")`, .Or, 3},
		{`select(.msg | contains("timeout"))`, .Contains, 1},
		{`select(contains("timeout"))`, .Contains, 1},
		{`select(.ok | not)`, .Not, 2},
		{`select(not)`, .Not, 2},
		{`select((.ok | not) and .status >= 500)`, .And, 4},
		{`select(.a == 1 and (.bad | contains("x")))`, .And, 3},
	}
	for c in cases {
		prog, plan := analyze_walk_src(t, c.src)
		cw := &plan.hints.conditional
		testing.expectf(t, cw.active, "%s: expected conditional active", c.src)
		testing.expectf(t, query.conditional_has_fast_pred(cw), "%s: expected fast pred", c.src)
		_, is_single := query.conditional_single_cmp(cw)
		testing.expectf(t, !is_single, "%s: expected non-single-compare pred", c.src)
		testing.expectf(t, len(cw.pred_ops) >= c.min_ops, "%s: got %d ops, want >= %d", c.src, len(cw.pred_ops), c.min_ops)
		if len(cw.pred_ops) > 0 {
			testing.expectf(t, cw.pred_ops[len(cw.pred_ops) - 1].kind == c.root_kind, "%s: got root %v, want %v", c.src, cw.pred_ops[len(cw.pred_ops) - 1].kind, c.root_kind)
		}
		jq.destroy_plan(&plan)
		jq.destroy_program(prog)
	}

	// Non-extractable predicates leave `pred_ops` empty and `conditional_has_fast_pred == false`.
	for src in ([?]string{
		`select(.a == .b)`,
		`select(.msg | contains(.pat))`,
		`select(.ok? and .x == 1)`,
		`select(.qty | tonumber >= 9000)`,
	}) {
		prog, plan := analyze_walk_src(t, src)
		testing.expectf(t, !query.conditional_has_fast_pred(&plan.hints.conditional), "%s: unexpected fast pred", src)
		jq.destroy_plan(&plan)
		jq.destroy_program(prog)
	}
}

@(test)
native_walk_semantics_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	Case_Pair :: struct {
		prog:  string,
		input: string,
		want:  string,
	}
	cases := [?]Case_Pair{
		// Type-guard skip + boolean flip on mixed nested JSON (both untouched subtrees and dirty paths).
		{
			`walk(if type == "boolean" then not else . end)`,
			`{"a":{"s":"hello","n":42,"arr":[1,2,3]},"b":[true,{"k":false,"keep":{"x":"y"}}],"c":null}`,
			`{"a":{"s":"hello","n":42,"arr":[1,2,3]},"b":[false,{"k":true,"keep":{"x":"y"}}],"c":null}`,
		},
		// Omitted `else` branch.
		{
			`walk(if type == "boolean" then not end)`,
			`[true,false,1,"x",{"ok":true}]`,
			`[false,true,1,"x",{"ok":false}]`,
		},
		// Chained elif + type guard.
		{
			`walk(if type == "number" then . + 1 elif type == "string" then ascii_upcase else . end)`,
			`{"a":[1,"hi",true],"b":{"c":"ok","d":9}}`,
			`{"a":[2,"HI",true],"b":{"c":"OK","d":10}}`,
		},
		// Compound `or` type guard.
		{
			`walk(if type == "boolean" or type == "number" then tostring else . end)`,
			`{"a":1,"b":false,"c":"keep","d":[2,true,null]}`,
			`{"a":"1","b":"false","c":"keep","d":["2","true",null]}`,
		},
		// `empty` omits array elements and deletes object keys.
		{
			`walk(if type == "number" then empty else . end)`,
			`{"a":[1,"x",2,{"k":3,"m":"y"}],"n":4}`,
			`{"a":["x",{"m":"y"}]}`,
		},
		// `empty` on root yields nothing.
		{`walk(empty)`, `{"a":1}`, ``},
		{`walk(if type == "number" then empty else . end)`, `42`, ``},
		// Modifying containers bottom-up (including empty containers).
		{`walk(if type == "array" then . + [1] else . end)`, `[[], [2]]`, `[[1],[2,1],1]`},
		{`walk(if type == "object" then . + {"seen": true} else . end)`, `{"a":{}}`, `{"a":{"seen":true},"seen":true}`},
		// Scalars and empty containers.
		{`walk(. + 1)`, `1`, `2`},
		{`walk(.)`, `{"a":[1,2],"b":{}}`, `{"a":[1,2],"b":{}}`},
		{`walk(.)`, `[]`, `[]`},
		{`walk(.)`, `{}`, `{}`},
		// Built container input (constructed in jq, not raw `.Node`).
		{
			`{a: [true, {b: false}], c: {d: "unchanged"}} | walk(if type == "boolean" then not else . end)`,
			`null`,
			`{"a":[false,{"b":true}],"c":{"d":"unchanged"}}`,
		},
		// Closure variable capture.
		{
			`10 as $x | walk(if type == "number" then . + $x else . end)`,
			`{"a":[1,2],"b":"ok"}`,
			`{"a":[11,12],"b":"ok"}`,
		},
		// Multi-output `f` falls back cleanly to jq `walk`.
		{
			`walk(if type == "number" then ., . + 1 else . end)`,
			`[1, [2]]`,
			`[1,2,[2,3]]`,
		},
		// Non-native `f` (`with_entries`) falls back cleanly.
		{
			`walk(if type == "object" then with_entries(.key |= ascii_upcase) else . end)`,
			`{"a":{"b":1}}`,
			`{"A":{"B":1}}`,
		},
		// User shadowing disables native `walk`.
		{`def walk(f): "shadowed"; walk(.)`, `{"a":1}`, `"shadowed"`},
		// Duplicate-key JSON objects respect `.Last` policy.
		{
			`walk(if type == "boolean" then not else . end)`,
			`{"a":true,"b":1,"a":false}`,
			`{"a":true,"b":1}`,
		},
		{
			`walk(if type == "boolean" then not else . end)`,
			`{"a":true,"b":1,"a":2}`,
			`{"a":2,"b":1}`,
		},
		// Error propagation inside `walk`.
		{
			`try walk(if type == "string" then error("boom") else . end) catch .`,
			`{"a":[1,"bad",true]}`,
			`"boom"`,
		},
		// Deeply nested walk without recursion overflow.
		{
			`reduce range(500) as $_ (true; [.]) | walk(if type == "boolean" then not else . end) | .. | booleans`,
			`null`,
			`false`,
		},
	}
	for c in cases {
		res := eval_jq(t, c.prog, {input_json = c.input})
		testing.expectf(t, res.end == .Done, "%s on %s: end=%v err=%q", c.prog, c.input, res.end, res.err_msg)
		testing.expectf(t, res.out == c.want, "%s on %s:\n  got:  %s\n  want: %s", c.prog, c.input, res.out, c.want)
	}

	// Step budget exhaustion inside native `walk` stops cleanly with `.Budget` and zero leaks.
	{
		res := eval_jq(t, `walk(if type == "boolean" then not else . end)`, {
			input_json = `[true,false,true,false,true,false,true,false,true,false]`,
			steps      = 4,
		})
		testing.expect_value(t, res.end, jq.Run_End.Failed)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
	}

	// Partial document taint inside native `walk(.)` triggers `.Tainted`.
	{
		src := transmute([]u8)string(`{"a":1,"b":{"c":2}}`)
		d, derr := tape.demand_of({{tape.Name("a")}}, {.Whole}, {0}, false, context.allocator)
		testing.expect(t, derr == nil)
		defer tape.destroy_demand(&d)
		doc, serr := json.scan(src, &d, .Json, {}, {}, context.allocator)
		testing.expect(t, serr == nil)
		defer tape.destroy(&doc)
		res := eval_jq(t, `walk(.)`, {doc = &doc})
		testing.expect_value(t, res.end, jq.Run_End.Tainted)
	}
}

@(test)
native_paths_semantics_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	sample := `{"a":[1,false,null,true,"",0],"b":{"c":"hi","d":[]},"e":{}}`

	Case_Pair :: struct {
		prog:  string,
		input: string,
		want:  string,
	}
	cases := [?]Case_Pair{
		// 0-arg `paths` (pre-order, root `[]` excluded) and `.Tally` count parity.
		{`[paths]`, `{"a":[1,2],"b":{"c":3}}`, `[["a"],["a",0],["a",1],["b"],["b","c"]]`},
		{`[paths] | length`, `{"a":[1,2],"b":{"c":3}}`, `5`},
		{`[paths]`, `1`, `[]`},
		{`[paths]`, `[]`, `[]`},
		{`[paths]`, `{}`, `[]`},
		{`[paths] | length`, `{}`, `0`},
		// `paths(scalars)`: jq drops `null` and `false`, keeps `true`, `0`, `""`, numbers, strings!
		{`[paths(scalars)]`, sample, `[["a",0],["a",3],["a",4],["a",5],["b","c"]]`},
		{`[paths(scalars)] | length`, sample, `5`},
		// `paths(nulls)` is always empty; `paths(type == "null")` includes nulls!
		{`[paths(nulls)]`, sample, `[]`},
		{`[paths(nulls)] | length`, sample, `0`},
		{`[paths(type == "null")]`, sample, `[["a",2]]`},
		{`[paths(type == "null")] | length`, sample, `1`},
		// `paths(booleans)` keeps only `true`; `paths(type == "boolean")` keeps `false` and `true`!
		{`[paths(booleans)]`, sample, `[["a",3]]`},
		{`[paths(booleans)] | length`, sample, `1`},
		{`[paths(type == "boolean")]`, sample, `[["a",1],["a",3]]`},
		{`[paths(type == "boolean")] | length`, sample, `2`},
		// Other kind filters and type predicates (both `.Collect` and `.Tally`).
		{`[paths(arrays)]`, sample, `[["a"],["b","d"]]`},
		{`[paths(arrays)] | length`, sample, `2`},
		{`[paths(objects)]`, sample, `[["b"],["e"]]`},
		{`[paths(objects)] | length`, sample, `2`},
		{`[paths(iterables)] | length`, sample, `4`},
		{`[paths(numbers)]`, sample, `[["a",0],["a",5]]`},
		{`[paths(numbers)] | length`, sample, `2`},
		{`[paths(strings)]`, sample, `[["a",4],["b","c"]]`},
		{`[paths(strings)] | length`, sample, `2`},
		{`[paths(values)] | length`, sample, `9`},
		// `normals` (drops 0) and `finites` (keeps 0 and nan, drops infinite).
		{`[paths(normals)]`, `[0, 1, -2.5, "x"]`, `[[1],[2]]`},
		{`[paths(normals)] | length`, `[0, 1, -2.5, "x"]`, `2`},
		{`[0, 1, infinite, nan, "x"] | [paths(finites)]`, `null`, `[[0],[1],[3]]`},
		{`[0, 1, infinite, nan, "x"] | [paths(finites)] | length`, `null`, `3`},
		// Compound type predicates and custom native predicates.
		{`[paths(type == "number" or type == "string")] | length`, sample, `4`},
		{`[paths(type != "object")] | length`, sample, `9`},
		{`[paths(numbers | select(. > 0))]`, sample, `[["a",0]]`},
		{`[paths(numbers | select(. > 0))] | length`, sample, `1`},
		// Built container input (constructed in jq, not raw `.Node`).
		{`{x: [1, false, null, "ok"], y: {z: true}} | [paths(scalars)]`, `null`, `[["x",0],["x",3],["y","z"]]`},
		{`{x: [1, false, null, "ok"], y: {z: true}} | [paths(scalars)] | length`, `null`, `3`},
		// Duplicate-key JSON objects deduplicate according to `.Last`.
		{`[paths]`, `{"a":1,"b":2,"a":3}`, `[["a"],["b"]]`},
		{`[paths] | length`, `{"a":1,"b":2,"a":3}`, `2`},
		{`[paths(numbers | select(. > 2))]`, `{"a":1,"b":2,"a":3}`, `[["a"]]`},
		{`[paths(numbers | select(. > 2))]`, `{"a":3,"b":2,"a":1}`, `[]`},
		// Early stop via `limit(n; paths...)` (both `.Collect`, top-level stream, and `.Tally`).
		{`[limit(3; paths)]`, `{"a":[1,2],"b":{"c":3}}`, `[["a"],["a",0],["a",1]]`},
		{`[limit(2; paths(scalars))]`, sample, `[["a",0],["a",3]]`},
		{`[limit(2; paths(scalars))] | length`, sample, `2`},
		{`[limit(100; paths(scalars))] | length`, sample, `5`},
		{`limit(2; paths)`, `{"a":[1,2],"b":3}`, "[\"a\"]\n[\"a\",0]"},
		// Errors in `f` (including on root!).
		{`try paths(error("boom")) catch .`, `1`, `"boom"`},
		{`try [paths(if type == "string" then error("bad") else true end)] catch .`, `[1,"x",2]`, `"bad"`},
		// Non-native `f` fallback and `.Pipe` sink fallback.
		{`[paths(def f: . == 1; f)]`, `[1,2,[1]]`, `[[0],[2,0]]`},
		{`[paths | length]`, `{"a":[1,2]}`, `[1,2,2]`},
		// User shadowing disables native `paths`.
		{`def paths: "shadowed"; [paths]`, `{"a":1}`, `["shadowed"]`},
		{`def paths(f): "shadowed"; [paths(scalars)]`, `{"a":1}`, `["shadowed"]`},
		// Deeply nested input without stack overflow.
		{`reduce range(500) as $_ (1; [.]) | [paths] | length`, `null`, `500`},
		{`reduce range(500) as $_ (1; [.]) | [paths(scalars)] | length`, `null`, `1`},
	}
	for c in cases {
		res := eval_jq(t, c.prog, {input_json = c.input})
		testing.expectf(t, res.end == .Done, "%s on %s: end=%v err=%q", c.prog, c.input, res.end, res.err_msg)
		testing.expectf(t, res.out == c.want, "%s on %s:\n  got:  %s\n  want: %s", c.prog, c.input, res.out, c.want)
	}

	// Step budget exhaustion inside native `paths` stops cleanly with `.Budget`.
	{
		res := eval_jq(t, `[paths(scalars)]`, {
			input_json = `[1,2,3,4,5,6,7,8,9,10]`,
			steps      = 4,
		})
		testing.expect_value(t, res.end, jq.Run_End.Failed)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
	}
}

@(test)
plan_identity_conditional_and_destroy_asan :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	Identity_Case :: struct {
		src:       string,
		input:     string,
		want:      string,
		root_kind: query.Cond_Op_Kind,
	}
	for c in ([?]Identity_Case{
		{`select(. == 3)`, `3`, `3`, .Compare},
		{`select(. == 3)`, `4`, ``, .Compare},
		{`select(3 == .)`, `3`, `3`, .Compare},
		{`select(. | contains("ok"))`, `"ok!"`, `"ok!"`, .Contains},
		{`select(. == 3 and . != 4)`, `3`, `3`, .And},
	}) {
		prog, plan := analyze_walk_src(t, c.src)
		cw := &plan.hints.conditional
		testing.expectf(t, cw.active, "%s: expected conditional active", c.src)
		testing.expectf(t, query.conditional_has_fast_pred(cw), "%s: expected fast pred", c.src)
		testing.expect(t, len(cw.pred_ops) > 0)
		if len(cw.pred_ops) > 0 {
			testing.expect_value(t, cw.pred_ops[len(cw.pred_ops) - 1].kind, c.root_kind)
		}
		res := eval_jq(t, c.src, {input_json = c.input})
		testing.expectf(t, res.end == .Done, "%s: end=%v err=%q", c.src, res.end, res.err_msg)
		testing.expect_value(t, res.out, c.want)
		jq.destroy_plan(&plan)
		jq.destroy_program(prog)
	}
}

@(test)
native_tostream_semantics_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	Case_Pair :: struct {
		prog:  string,
		input: string,
		want:  string,
	}
	cases := [?]Case_Pair{
		// Scalars & empty containers.
		{`tostream`, `null`, `[[],null]`},
		{`tostream`, `true`, `[[],true]`},
		{`tostream`, `false`, `[[],false]`},
		{`tostream`, `42`, `[[],42]`},
		{`tostream`, `"hi"`, `[[],"hi"]`},
		{`tostream`, `[]`, `[[],[]]`},
		{`tostream`, `{}`, `[[],{}]`},
		{`tostream | length`, `1`, `2`},
		// Top-level empty stream & multiple inputs.
		{`empty | tostream`, `null`, ``},
		{`(1, [2, 3], {}) | tostream`, `null`, "[[],1]\n[[0],2]\n[[1],3]\n[[1]]\n[[],{}]"},
		// Nested objects, arrays, empty containers, and mixed leaves (matching jq 1.8.2 verbatim).
		{
			`[tostream]`,
			`[1,[],{},{"a":2,"b":[]},[3,4]]`,
			`[[[0],1],[[1],[]],[[2],{}],[[3,"a"],2],[[3,"b"],[]],[[3,"b"]],[[4,0],3],[[4,1],4],[[4,1]],[[4]]]`,
		},
		{
			`[tostream]`,
			`{"a":1,"b":{"c":[]},"d":{}}`,
			`[[["a"],1],[["b","c"],[]],[["b","c"]],[["d"],{}],[["d"]]]`,
		},
		{`[tostream]`, `[[[]]]`, `[[[0,0],[]],[[0,0]],[[0]]]`},
		{`[tostream]`, `[[],[1]]`, `[[[0],[]],[[1,0],1],[[1,0]],[[1]]]`},
		{`[tostream]`, `[[1],[]]`, `[[[0,0],1],[[0,0]],[[1],[]],[[1]]]`},
		{
			`[tostream]`,
			`[[1],[2,3],[[4]]]`,
			`[[[0,0],1],[[0,0]],[[1,0],2],[[1,1],3],[[1,1]],[[2,0,0],4],[[2,0,0]],[[2,0]],[[2]]]`,
		},
		// Built container input + roundtrip.
		{`{a:[1,{b:2}],c:[]} | [tostream]`, `null`, `[[["a",0],1],[["a",1,"b"],2],[["a",1,"b"]],[["a",1]],[["c"],[]],[["c"]]]`},
		{`fromstream(tostream)`, `[1,[],{},{"a":2,"b":[]},[3,4]]`, `[1,[],{},{"a":2,"b":[]},[3,4]]`},
		// Duplicate object keys respect `.Last`.
		{`[tostream]`, `{"a":1,"a":2}`, `[[["a"],2],[["a"]]]`},
		// Early stop & combinators.
		{`[limit(2; tostream)]`, `{"a":1,"b":[2,3]}`, `[[["a"],1],[["b",0],2]]`},
		{`first({"a":1,"b":2} | tostream)`, `null`, `[["a"],1]`},
		{`last({"a":1,"b":2} | tostream)`, `null`, `[["b"]]`},
		{`isempty(empty | tostream), isempty(null | tostream)`, `null`, "true\nfalse"},
		// Path tracking & user shadowing.
		{`try path(tostream) catch .`, `1`, `"Invalid path expression with result [[],1]"`},
		{`def tostream: "shadowed"; tostream`, `{"a":1}`, `"shadowed"`},
	}
	for c in cases {
		res := eval_jq(t, c.prog, {input_json = c.input})
		testing.expectf(t, res.end == .Done, "%s on %s: end=%v err=%q", c.prog, c.input, res.end, res.err_msg)
		testing.expectf(t, res.out == c.want, "%s on %s:\n  got:  %s\n  want: %s", c.prog, c.input, res.out, c.want)
	}

	// Step budget exhaustion inside `tostream` stops cleanly with `.Budget`.
	{
		res := eval_jq(t, `tostream | length`, {
			input_json = `[1,2,3,4,5,6,7,8,9,10]`,
			steps      = 4,
		})
		testing.expect_value(t, res.end, jq.Run_End.Failed)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
	}

	// Partial document taint inside `tostream` triggers `.Tainted`.
	{
		src := transmute([]u8)string(`{"a":1,"b":{"c":2}}`)
		d, derr := tape.demand_of({{tape.Name("a")}}, {.Whole}, {0}, false, context.allocator)
		testing.expect(t, derr == nil)
		defer tape.destroy_demand(&d)
		doc, serr := json.scan(src, &d, .Json, {}, {}, context.allocator)
		testing.expect(t, serr == nil)
		defer tape.destroy(&doc)
		res := eval_jq(t, `tostream`, {doc = &doc})
		testing.expect_value(t, res.end, jq.Run_End.Tainted)
	}
}

@(test)
tostream_depth_9900_bounded_allocations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	DEPTH :: 9900
	deep_json := strings.concatenate({strings.repeat("[", DEPTH), "1", strings.repeat("]", DEPTH)})
	doc, jerr := json.build(transmute([]u8)deep_json, .Json)
	testing.expect(t, jerr == nil)
	defer tape.destroy(&doc)

	// 1. `tostream | length` on depth-9,900 JSON stays under 20 MB cumulative allocations in `Counting_Arena`.
	{
		prog, errs := jq.compile(`tostream | length`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		ca: testkit.Counting_Arena
		testkit.counting_arena_init(&ca, runtime.heap_allocator())
		defer testkit.counting_arena_destroy(&ca)

		h: query.Heap
		query.heap_init(&h, testkit.counting_arena_allocator(&ca), 20 << 20)
		defer query.heap_destroy(&h)

		dv, ds := query.document_value(&h, doc, false)
		testing.expect_value(t, ds, query.Status.Ok)

		State :: struct {
			count: int,
			first: i64,
			rest:  int,
		}
		st: State
		run: jq.Run
		jq.run_init(&run, prog, &h, nil)
		end := jq.run_value(&run, dv, proc(data: rawptr, v: query.Value, hh: ^query.Heap) -> bool {
			s := (^State)(data)
			if s.count == 0 {
				s.first = v.i
			} else if v.i == 1 {
				s.rest += 1
			}
			s.count += 1
			query.release(hh, v)
			return true
		}, &st)
		jq.run_destroy(&run)
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expect_value(t, st.count, DEPTH + 1)
		testing.expect_value(t, st.first, i64(2))
		testing.expect_value(t, st.rest, DEPTH)
		testing.expect_value(t, query.heap_live(&h), u64(0))
		testing.expectf(t, ca.used < 20 << 20, "depth-%d tostream|length allocated %d bytes (limit 20 MB)", DEPTH, ca.used)
	}

	// 2. Full `tostream` stream + `[tostream] | length` + `path(def r: (.[]?|r), .; r) | length` at depth 9,900 stay under 20 MB live heap.
	for expr in ([?]string{
		`tostream`,
		`[tostream] | length`,
		`path(def r: (.[]?|r), .; r) | length`,
	}) {
		prog, errs := jq.compile(expr)
		testing.expectf(t, len(errs) == 0, "%s: %v", expr, errs)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator(), 20 << 20)
		defer query.heap_destroy(&h)

		dv, ds := query.document_value(&h, doc, false)
		testing.expect_value(t, ds, query.Status.Ok)

		Count_State :: struct {
			count: int,
			val:   i64,
		}
		cs: Count_State
		run: jq.Run
		jq.run_init(&run, prog, &h, nil)
		end := jq.run_value(&run, dv, proc(data: rawptr, v: query.Value, hh: ^query.Heap) -> bool {
			s := (^Count_State)(data)
			s.count += 1
			if v.kind == .Int {
				s.val = v.i
			}
			query.release(hh, v)
			return true
		}, &cs)
		jq.run_destroy(&run)
		testing.expectf(t, end == .Done, "%s: end=%v", expr, end)
		if expr == `[tostream] | length` {
			testing.expect_value(t, cs.count, 1)
			testing.expect_value(t, cs.val, i64(DEPTH + 1))
		} else {
			testing.expect_value(t, cs.count, DEPTH + 1)
		}
		testing.expect_value(t, query.heap_live(&h), u64(0))
	}
}
