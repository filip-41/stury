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

@(test)
destructuring_folds_shorthand_getpath_and_updates :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// Single-pattern key resolves in outer scope.
	out, end, _ := eval_expr(t, `1 as $x | {"1": 2} as {($x|tostring): $x} | $x`, "null")
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, "2")

	// Generating keys inside ?// and reduce and foreach.
	out, end, _ = eval_expr(t, `[({"a":1,"b":2}) as {("a","b"): $x} ?// $y | [$x, $y]]`, "null")
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, `[[1,null],[2,null]]`)

	out, end, _ = eval_expr(t, `reduce ({"a":1,"b":2}) as {("a","b"): $x} (0; . + $x)`, "null")
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, "3")

	// ?// alternatives in reduce and foreach.
	out, end, _ = eval_expr(t, `reduce ([7], 8) as [$a] ?// $a ([]; . + [$a])`, "null")
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, "[7,8]")

	out, end, _ = eval_expr(t, `[foreach ([7], 8) as [$a] ?// $a (0; . + $a)]`, "null")
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, "[7,15]")

	// path(foreach ... (init; upd; extract)) raises invalid path error.
	out, end, _ = eval_expr(t, `try path(foreach 1 as $x (0; . + 1; .)) catch .`, "null")
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, `"Invalid path expression with result 1"`)

	out, end, _ = eval_expr(t, `try path(foreach [1] as $x ({"a":1}; .; .a)) catch .`, "null")
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, `"Invalid path expression near attempt to access element \"a\" of {\"a\":1}"`)

	// Object shorthand with generating interpolation evaluates once per key (2 objects, not 4).
	out, end, _ = eval_expr(t, `[{"a\(1,2)"}]`, `{"a1":10,"a2":20}`)
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, `[{"a1":10},{"a2":20}]`)

	// Overlapping |= paths with empty RHS do not see NULL.
	out, end, _ = eval_expr(t, `(.a, .a[0]) |= if type == "array" then empty else . + 1 end`, `{"a":[1,2]}`)
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, `{}`)

	// getpath($p) with .Node path array from input document.
	out, end, _ = eval_expr(t, `.p as $p | path(.d | getpath($p)), (.d | getpath($p) |= . + 1)`, `{"p":["a",1],"d":{"a":[10,20]}}`)
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, "[\"d\",\"a\",1]\n{\"a\":[10,21]}")

	// Number classification on big integers (.Big and .Node).
	huge := strings.concatenate({"1", strings.repeat("0", 400)})
	out, end, _ = eval_expr(t, `[isinfinite, isnan, isnormal], ((. + 1) | [isinfinite, isnan, isnormal])`, huge)
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, "[false,false,true]\n[false,false,true]")

	// Native simple updates (depth 0, 1, 2; =, +=, |=, //=, empty).
	out, end, _ = eval_expr(t, `reduce range(5) as $i ({}; .["k" + ($i|tostring)] += $i) | .k3 |= empty | .k2 //= 99 | .sub.v = 7`, "null")
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, `{"k0":0,"k1":1,"k2":2,"k4":4,"sub":{"v":7}}`)

	// Fast `native_reduce` range & node-array-field edge cases (overflow, negative step, missing/float/string fields).
	reduce_cases := [?][3]string{
		{`reduce range(10; 0; -2) as $i (0; . + $i)`, `null`, `30`},
		{`reduce range(5) as $i (10; . - $i)`, `null`, `0`},
		{`reduce range(1; 6) as $i (1; . * $i)`, `null`, `120`},
		{`reduce range(1; 5) as $i (0; $i + .)`, `null`, `10`},
		{`reduce range(1; 4) as $i (9223372036854775806; . + $i)`, `null`, `9223372036854775812`},
		{`reduce .[] as $x (0; . + $x.a)`, `[{"a":1},{},{"a":2.5},{"a":null},{"a":3}]`, `6.5`},
		{`reduce .[] as $x (""; . + $x.s)`, `[{"s":"a"},{},{"s":"bc"}]`, `"abc"`},
		{`reduce .[] as $x (0; . + $x.a?)`, `[{"a":4},5,{"a":6}]`, `6`},
	}
	for c in reduce_cases {
		rout, rend, _ := eval_expr(t, c[0], c[1])
		testing.expect_value(t, rend, jq.Run_End.Done)
		testing.expectf(t, rout == c[2], "%s on %s: got %s, want %s", c[0], c[1], rout, c[2])
	}
}

@(test)
fast_paths_negative_zero_updates_and_partial_scan_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// `int_to_text` + `object_put` + `native_update` fast paths across zero, negatives, int64 bounds, COW aliasing, and errors.
	out_ts, end_ts, _ := eval_expr(t, `[0, -1, 42, -9223372036854775808, 9223372036854775807] | map(tostring)`, "null")
	testing.expect_value(t, end_ts, jq.Run_End.Done)
	testing.expect_value(t, out_ts, `["0","-1","42","-9223372036854775808","9223372036854775807"]`)

	out_upd, end_upd, _ := eval_expr(t, `(reduce range(40) as $i ({}; .[$i|tostring] = $i) | length), ({a:1} as $o | [$o, ($o | .a = 2 | .b = 3)])`, "null")
	testing.expect_value(t, end_upd, jq.Run_End.Done)
	testing.expect_value(t, out_upd, "40\n[{\"a\":1},{\"a\":2,\"b\":3}]")

	out_kerr, end_kerr, _ := eval_expr(t, `try ({} | .[123] = 1) catch "badkey"`, "null")
	testing.expect_value(t, end_kerr, jq.Run_End.Done)
	testing.expect_value(t, out_kerr, `"badkey"`)

	// `.Node` negative-zero and float arithmetic must not collapse `.Float` nodes into `.Int`, while integer comparisons work fast.
	out_nz, end_nz, _ := eval_expr(t, `[(atan2(0; .z * 1) > 3), (atan2(0; .z + .z) > 3), (.z == 0), (.f + 0), (.f == 1), (.n == 500), (.n + 1)]`, `{"z": -0.0, "f": 1.0, "n": 500}`)
	testing.expect_value(t, end_nz, jq.Run_End.Done)
	testing.expect_value(t, out_nz, `[true,true,true,1,true,true,501]`)

	// Partial `json.scan` matches `json.build` exactly on filtered log records (zero taints, zero leaks).
	logs_src := `{"meta":"skip","logs":[{"ts":"t1","status":200,"id":"a","extra":[1,2]},{"ts":"t2","status":500,"id":"b","extra":{"x":9}},{"ts":"t3","status":404,"id":"c"}]}`
	for pair in ([3][2]string{
		{`.logs[] | select(.status == 500) | .id`, `"b"`},
		{`.logs[] | select(.status >= 400) | .id`, "\"b\"\n\"c\""},
		{`.logs[] | select(.status >= 400) | {ts, id}`, "{\"ts\":\"t2\",\"id\":\"b\"}\n{\"ts\":\"t3\",\"id\":\"c\"}"},
	}) {
		qsrc, want := pair[0], pair[1]
		prog, errs := jq.compile(qsrc)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)

		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator())
		defer query.heap_destroy(&h)

		src := transmute([]u8)logs_src
		bdoc, berr := json.build(src, .Json, {}, runtime.heap_allocator())
		testing.expect_value(t, berr, nil)
		sdoc, serr := json.scan(src, &plan.main.demand, .Json, {}, {}, runtime.heap_allocator())
		testing.expect_value(t, serr, nil)

		run_doc :: proc(t: ^testing.T, prog: ^jq.Program, h: ^query.Heap, doc: tape.Document) -> string {
			v, st := query.document_value(h, doc, true)
			testing.expect_value(t, st, query.Status.Ok)
			r: jq.Run
			jq.run_init(&r, prog, h, nil)
			defer jq.run_destroy(&r)
			outs := Outputs{h = h}
			end := jq.run_value(&r, v, collect, &outs)
			testing.expect_value(t, end, jq.Run_End.Done)
			testing.expect(t, !h.tainted)
			lines := make([dynamic]string, context.temp_allocator)
			for item in outs.vals {
				append(&lines, show(h, item))
				query.release(h, item)
			}
			return strings.join(lines[:], "\n", context.temp_allocator)
		}
		whole_out := run_doc(t, prog, &h, bdoc)
		scan_out := run_doc(t, prog, &h, sdoc)
		testing.expect_value(t, whole_out, want)
		testing.expect_value(t, scan_out, want)
		testing.expect_value(t, query.heap_live(&h), u64(0))
	}
}

@(test)
input_hook_depth_nan_break_paths_and_builtin_semantics :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// 1. `input_line_number` hook, and `try input catch .` EOF / parse errors.
	{
		line_fn :: proc(data: rawptr) -> i64 { return 42 }
		line_hooks := jq.Hooks{input_line_number = line_fn, parse_json = parse_json_hook}
		lout, lend, _ := eval_expr(t, `input_line_number`, "null", &line_hooks)
		testing.expect_value(t, lend, jq.Run_End.Done)
		testing.expect_value(t, lout, "42")

		Feed :: struct {
			step: int,
		}
		feed_eof :: proc(data: rawptr, h: ^query.Heap) -> (query.Value, bool, query.Status) {
			f := (^Feed)(data)
			f.step += 1
			if f.step <= 2 {
				return query.int_value(i64(f.step)), true, .Ok
			}
			return query.ABSENT, false, .Ok
		}
		feed_err :: proc(data: rawptr, h: ^query.Heap) -> (query.Value, bool, query.Status) {
			f := (^Feed)(data)
			f.step += 1
			switch f.step {
			case 1:
				return query.int_value(1), true, .Ok
			case 2:
				return query.NULL, false, query.fail(h, .Parse, .None, detail = "Unmatched ']' at line 1, column 3")
			case 3:
				return query.int_value(2), true, .Ok
			}
			return query.ABSENT, false, .Ok
		}

		f1 := Feed{}
		h1 := jq.Hooks{data = &f1, input = feed_eof, parse_json = parse_json_hook}
		out1, end1, _ := eval_expr(t, `[range(4) as $i | try input catch .]`, "null", &h1)
		testing.expect_value(t, end1, jq.Run_End.Done)
		testing.expect_value(t, out1, `[1,2,"break","break"]`)

		f2 := Feed{}
		h2 := jq.Hooks{data = &f2, input = feed_err, parse_json = parse_json_hook}
		out2, end2, _ := eval_expr(t, `[range(4) as $i | try input catch .]`, "null", &h2)
		testing.expect_value(t, end2, jq.Run_End.Done)
		testing.expect_value(t, out2, `[1,"Unmatched ']' at line 1, column 3",2,"break"]`)
	}

	// 2. Deep equality depth limit in `index($x)`, `indices($x)`, and `==`.
	{
		for expr in ([?]string{
			`reduce range(10002) as $_ ([]; [.]) as $x | [$x, [$x]] | index($x)`,
			`reduce range(10002) as $_ ([]; [.]) as $x | [$x, [$x]] | indices($x)`,
			`(reduce range(10001) as $_ (1; [.])) == (reduce range(10001) as $_ (2; [.]))`,
		}) {
			out, end, kind := eval_expr(t, expr, "null")
			testing.expect_value(t, end, jq.Run_End.Failed)
			testing.expect_value(t, kind, query.Error_Kind.Depth)
			testing.expect_value(t, out, "error: Equality check too deep")
		}
		out_ok, end_ok, _ := eval_expr(t, `reduce range(10001) as $_ ([]; [.]) as $x | [$x, [$x]] | index($x)`, "null")
		testing.expect_value(t, end_ok, jq.Run_End.Done)
		testing.expect_value(t, out_ok, "null")

		out_ok2, end_ok2, _ := eval_expr(t, `(reduce range(10000) as $_ (1; [.])) == (reduce range(10000) as $_ (2; [.]))`, "null")
		testing.expect_value(t, end_ok2, jq.Run_End.Done)
		testing.expect_value(t, out_ok2, "false")
	}

	// 3. NaN grouping & uniqueness (`NaN != NaN`).
	{
		out, end, _ := eval_expr(t, `group_by(nan), unique_by(nan)`, `[1,2,3]`)
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expect_value(t, out, "[[1],[2],[3]]\n[1,2,3]")

		out2, end2, _ := eval_expr(t, `[nan, nan, 1, nan] | unique, group_by(.), unique_by(.)`, "null")
		testing.expect_value(t, end2, jq.Run_End.Done)
		testing.expect_value(t, out2, "[null,null,null,1]\n[[null],[null],[null],[1]]\n[null,null,null,1]")

		out3, end3, _ := eval_expr(t, `[[nan], [nan]] | group_by(.), unique`, "null")
		testing.expect_value(t, end3, jq.Run_End.Done)
		testing.expect_value(t, out3, "[[[null]],[[null]]]\n[[null],[null]]")
	}

	// 4. `?//` alternative destructuring & `label/break`.
	{
		cases := [?][3]string{
			{`reduce ([1] as [$a] ?// $a | $a) as $x ("s"; .["a"])`, `null`, `null`},
			{`reduce ([1] as [$a] ?// $a | $a) as $x (5; if $x == 1 then error("e") else . + 10 end)`, `null`, `10`},
			{`[label $f | label $g | try (break $g, break $f) catch .]`, `null`, `[{"__jq":1}]`},
			{`[label $f | 1, error({__jq: 0}), 2]`, `null`, `[1]`},
			{`[flatten(label $out | (. as [$a] ?// {a: $a} ?// $a | $a) | ., break $out)]`, `{"c":1}`, `[[1]]`},
			{`[label $f | reduce ([1] as [$a] ?// $a | $a) as $x (5; if $x == 1 then break $f else . end)]`, `null`, `[null]`},
		}
		for c in cases {
			out, end, _ := eval_expr(t, c[0], c[1])
			testing.expect_value(t, end, jq.Run_End.Done)
			testing.expectf(t, out == c[2], "%s: got %s, want %s", c[0], out, c[2])
		}
	}

	// 5. `path(...)`, `del(...)`, `getpath(...)`, and `reduce paths(...)` edge cases.
	{
		out1, end1, _ := eval_expr(t, `getpath([["a"]])`, `null`)
		testing.expect_value(t, end1, jq.Run_End.Failed)
		testing.expect_value(t, out1, `error: Cannot index null with array (["a"])`)

		out2, end2, _ := eval_expr(t, `[path(. as $d | 1 | $d)]`, `[[1,2]]`)
		testing.expect_value(t, end2, jq.Run_End.Done)
		testing.expect_value(t, out2, `[[]]`)

		out3, end3, _ := eval_expr(t, `[false] | path(.[0] | (. and true))`, `null`)
		testing.expect_value(t, end3, jq.Run_End.Done)
		testing.expect_value(t, out3, `[0]`)

		out4, end4, _ := eval_expr(t, `path(add(.a))`, `null`)
		testing.expect_value(t, end4, jq.Run_End.Done)
		testing.expect_value(t, out4, `[]`)

		out5, end5, _ := eval_expr(t, `path(tonumber)`, `1`)
		testing.expect_value(t, end5, jq.Run_End.Done)
		testing.expect_value(t, out5, `[]`)

		out6, end6, _ := eval_expr(t, `del(try .[0].a catch "a")`, `"abc"`)
		testing.expect_value(t, end6, jq.Run_End.Failed)
		testing.expect_value(t, out6, `error: Invalid path expression with result "a"`)

		out7, end7, _ := eval_expr(t, `.a.b or del(foreach 2 as $y (0.5; .c?; .))`, `{}`)
		testing.expect_value(t, end7, jq.Run_End.Failed)
		testing.expect_value(t, out7, `error: Invalid path expression near attempt to access element "c" of 0.5`)

		out8, end8, _ := eval_expr(t, `reduce paths("aXbXc") as $x (recurse; limit(0; .))`, `{"a":false}`)
		testing.expect_value(t, end8, jq.Run_End.Done)
		testing.expect_value(t, out8, "null\nfalse")

		out9, end9, _ := eval_expr(t, `reduce (1, 2) as $x (5; empty)`, `null`)
		testing.expect_value(t, end9, jq.Run_End.Done)
		testing.expect_value(t, out9, "null")
	}

	// 6. Builtin and compiler parity, removed builtins (`toarray`, `leaf_paths`), `_pointer_index`, and linear scaling.
	{
		cases := [?][3]string{
			{`[scalb(1; 0.5), scalb(1; 1.9), scalb(1; -1.9)]`, `null`, `[1,2,0.5]`},
			{`"12:30:00" | strptime("%T")`, `null`, `[1900,0,0,12,30,0,6,-1]`},
			{`[0,0,0,0,0,0,0,0] | try mktime catch .`, `null`, `"invalid gmtime representation"`},
			{`0 | strftime("%Z")`, `null`, `"UTC"`},
			{`[length, round, frexp[0], modf[0], modf[1]] | map(copysign(1; .))`, `-0.0`, `[1,-1,-1,-1,-1]`},
			{`[(length | tostring), (round | tostring), (frexp | tojson), (modf | tojson)]`, `-0.0`, `["0","-0","[-0,0]","[-0,-0]"]`},
			{`nan | try reverse catch .`, `null`, `"Cannot index number with number (null)"`},
			{`true | [try contains(false) catch ., try inside(false) catch ., contains(true)]`, `null`, `["boolean (true) and boolean (false) cannot have their containment checked","boolean (false) and boolean (true) cannot have their containment checked",true]`},
			{`"%ff" | try @urid catch .`, `null`, `"string (\"%ff\") is not a valid uri encoding"`},
			{`"=a" | @base64d`, `null`, `""`},
			{`[nan, 1, null] | [@csv, @tsv]`, `null`, `[",1,","\t1\t"]`},
			{`[@csv, @tsv]`, `[-0, 3.0, -0.0]`, `["-0,3.0,-0.0","-0\t3.0\t-0.0"]`},
			{`[have_decnum, have_literal_numbers]`, `null`, `[false,false]`},
			{`[nan < nan, nan <= nan, nan > nan, nan >= nan, nan == nan, [nan, 2] < [nan, 1], [nan] >= [nan]]`, `null`, `[true,true,false,false,false,true,false]`},
			{`[nan] | try implode catch .`, `null`, `"number (null) can't be imploded, unicode codepoint needs to be numeric"`},
			{`["a\u0000b"] | [@csv, @tsv, @sh]`, `null`, `["\"a\\0b\"","a\\0b","'a\\0b'"]`},
			{`"a\u0000b" | @html`, `null`, `"a\\0b"`},
			{`[range(20000)] | contains([range(20000)])`, `null`, `true`},
			{`[range(20000)] | contains([range(19999), 99999])`, `null`, `false`},
			{`[10, 20, 30] | [.[-0.5], .[-1.5], .[0.5], .[1.5], getpath([-0.5]), path(.[-0.5])]`, `null`, `[10,30,10,20,10,[-0.5]]`},
			{`[10, 20, 30] | [(.[-0.5] = 99), (.[-1.5] = 99), setpath([-0.5]; 99), (.[-0.5] |= 99)]`, `null`, `[[99,20,30],[10,20,99],[99,20,30],[99,20,30]]`},
			{`null | [(.[-0.5] = 99), setpath([-0.5]; 99)]`, `null`, `[[99],[99]]`},
		}
		for c in cases {
			out, end, _ := eval_expr(t, c[0], c[1])
			testing.expect_value(t, end, jq.Run_End.Done)
			testing.expectf(t, out == c[2], "%s: got %s, want %s", c[0], out, c[2])
		}

		// `toarray` and `leaf_paths` are removed; empty / def-only programs fail compilation like jq 1.8.2.
		for removed in ([?]string{`toarray`, `leaf_paths`, ``, `   # comment only`, `def f: 1;`}) {
			p_rem, errs_rem := jq.compile(removed)
			jq.destroy_program(p_rem)
			testing.expect(t, len(errs_rem) > 0)
		}

		// `_pointer_index` on non-string `.Node` values returns null without OOB read.
		for inp in ([3]string{`[[],[],[],[]]`, `{"a":1}`, `123`}) {
			out, end, _ := eval_expr(t, `_pointer_index`, inp)
			testing.expect_value(t, end, jq.Run_End.Done)
			testing.expect_value(t, out, `null`)
		}
		out_pi, end_pi, _ := eval_expr(t, `_pointer_index`, `"42"`)
		testing.expect_value(t, end_pi, jq.Run_End.Done)
		testing.expect_value(t, out_pi, `42`)

		// Huge chain of literal string `+` compiles linearly without quadratic constant-folding blowup.
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `"a"`)
		for _ in 0 ..< 5000 {
			strings.write_string(&sb, ` + "a"`)
		}
		p_huge, errs_huge := jq.compile(strings.to_string(sb))
		jq.destroy_program(p_huge)
		testing.expect_value(t, len(errs_huge), 0)

		// Huge static index chain compiles and plans linearly.
		sb_idx := strings.builder_make()
		defer strings.builder_destroy(&sb_idx)
		strings.write_byte(&sb_idx, '.')
		for _ in 0 ..< 20000 {
			strings.write_string(&sb_idx, "\n[0]")
		}
		p_idx, errs_idx := jq.compile(strings.to_string(sb_idx))
		defer jq.destroy_program(p_idx)
		testing.expect_value(t, len(errs_idx), 0)
		plan_idx := jq.analyze(p_idx)
		jq.destroy_plan(&plan_idx)
	}
}

// Negative fractional array indices truncate toward zero consistently across `|=`, `+=`, `del`, `delpaths`,
// native fast update, multi-path update, and `take_container`, and `$x == $x` on NaN containers is false.
@(test)
neg_frac_update_delete_and_nan_self_equality :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	cases := [?][3]string{
		{`.[-0.5] |= . + 1`, `[10,20,30]`, `[11,20,30]`},
		{`.[-1.5] |= . + 1`, `[10,20,30]`, `[10,20,31]`},
		{`.[0][-0.5] |= . + 1`, `[[10,20],[30,40]]`, `[[11,20],[30,40]]`},
		{`.[-0.5][-1.5] |= . + 1`, `[[10,20],[30,40]]`, `[[10,21],[30,40]]`},
		{`.[-0.5] |= . + [9]`, `[[1],[2]]`, `[[1,9],[2]]`},
		{`(.[-0.5] | .) |= . + [9]`, `[[1],[2]]`, `[[1,9],[2]]`},
		{`(.[-0.5], .[-1.5]) |= . + 1`, `[10,20,30]`, `[11,20,31]`},
		{`.[-0.5] += 5`, `[10,20,30]`, `[15,20,30]`},
		{`del(.[-0.5])`, `[10,20,30]`, `[10,20,30]`},
		{`del(.[-1.5])`, `[10,20,30]`, `[10,20]`},
		{`.[-0.5] |= empty`, `[10,20,30]`, `[10,20,30]`},
		{`.[-0.5][-0.5] |= empty`, `[[10,20],[30,40]]`, `[[10,20],[30,40]]`},
		{`delpaths([[-0.5]])`, `[10,20,30]`, `[10,20,30]`},
		{`delpaths([[-0.5, -1.5]])`, `[[10,20],[30,40]]`, `[[10],[30,40]]`},
		{`[nan] | . as $x | $x == $x`, `null`, `false`},
		{`{a: nan} | . as $x | $x == $x`, `null`, `false`},
		{`[[nan]] | . as $x | $x == $x`, `null`, `false`},
		{`.[] as {(.k): $v} | $v`, `[{"k":"a","a":10}]`, `10`},
		{`. as {a:$x, b:$x} | $x`, `{"a":1,"b":2}`, `1`},
		{`. as {a:$x, b:$x} ?// {c:$x} | $x`, `{"a":1,"b":2}`, `2`},
		{`path(. as $x | $x)`, `1`, `[]`},
		{`path(true)`, `true`, `[]`},
		{`has(-0.5)`, `[1,2,3]`, `true`},
		{`try (1 | halt_error("x")) catch .`, `null`, `"number (1) halt_error/1: number required"`},
		{`try error([1,2]) catch .`, `null`, `[1,2]`},
		{`try ([1,2,3] | path(null)) catch (type == "string")`, `null`, `true`},
		{`try _bivariate_impl("bad"; [1]; [1]) catch (type == "string")`, `null`, `true`},
		{`"\t5" | strptime("%d") | .[2]`, `null`, `5`},
		{`-0.3 | rint | tojson`, `null`, `"-0"`},
	}
	for c in cases {
		out, end, _ := eval_expr(t, c[0], c[1])
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expectf(t, out == c[2], "%s on %s: got %s, want %s", c[0], c[1], out, c[2])
	}
}

@(test)
builtin_docindex_fileindex_filename_variables :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// 1. Without hooks, defaults are 0, 0, null.
	{
		r := eval_jq(t, `[$DOCINDEX, $FILEINDEX, $FILENAME]`, {input_json = `null`})
		testing.expect_value(t, r.end, jq.Run_End.Done)
		testing.expect_value(t, r.out, `[0,0,null]`)
	}

	// 2. With hooks populated, returns exact values from hooks.
	{
		Hook_State :: struct {
			doc_idx:  i64,
			file_idx: i64,
			name:     string,
		}
		st := Hook_State{doc_idx = 3, file_idx = 2, name = "config.yaml"}
		hooks := jq.Hooks{
			data = &st,
			doc_index = proc(d: rawptr) -> i64 { return (^Hook_State)(d).doc_idx },
			file_index = proc(d: rawptr) -> i64 { return (^Hook_State)(d).file_idx },
			input_filename = proc(d: rawptr, h: ^query.Heap) -> (query.Value, query.Status) {
				return query.text_value(h, (^Hook_State)(d).name)
			},
		}
		r := eval_jq(t, `[$DOCINDEX, $FILEINDEX, $FILENAME]`, {input_json = `null`, hooks = &hooks})
		testing.expect_value(t, r.end, jq.Run_End.Done)
		testing.expect_value(t, r.out, `[3,2,"config.yaml"]`)

		// Lexical `as $DOCINDEX` / `as $FILEINDEX` / `as $FILENAME` shadows builtins.
		r_lex := eval_jq(t, `99 as $DOCINDEX | 88 as $FILEINDEX | "x" as $FILENAME | [$DOCINDEX, $FILEINDEX, $FILENAME]`, {input_json = `null`, hooks = &hooks})
		testing.expect_value(t, r_lex.end, jq.Run_End.Done)
		testing.expect_value(t, r_lex.out, `[99,88,"x"]`)

		// Explicit global variables (`--arg`/`--argjson`) shadow builtins cleanly.
		r_glob := eval_jq(t, `[$DOCINDEX, $FILEINDEX, $FILENAME]`, {
			input_json = `null`,
			variables = {"DOCINDEX", "FILENAME"},
			globals = {`42`, `"override.json"`},
			prepend_env = true,
			hooks = &hooks,
		})
		testing.expect_value(t, r_glob.end, jq.Run_End.Done)
		testing.expect_value(t, r_glob.out, `[42,2,"override.json"]`)
	}

	// 3. Planner marks `.Position` serial flag for `$DOCINDEX`, `$FILEINDEX`, and `$FILENAME`.
	for expr in ([3]string{`$DOCINDEX`, `$FILEINDEX`, `$FILENAME`}) {
		prog, errs := jq.compile(expr)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		testing.expectf(t, .Position in plan.serial, "expected .Position serial flag for %s, got %v", expr, plan.serial)
	}
}
