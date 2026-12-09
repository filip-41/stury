#+feature dynamic-literals
package jq_tests

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
eval_expr :: proc(t: ^testing.T, src, input_json: string, hooks: ^jq.Hooks = nil, steps := 0, mem_limit := u64(0), loc := #caller_location) -> (out: string, end: jq.Run_End, err_kind: query.Error_Kind) {
	r := eval_jq(t, src, {
		input_json = input_json,
		hooks      = hooks,
		steps      = steps,
		mem_limit  = mem_limit,
		append_err = true,
	}, loc = loc)
	return r.out, r.end, r.err_kind
}

@(test)
run_reuse_after_halt_error_does_not_leak :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	prog, errors := jq.compile(`if . == 1 then "boom" | halt_error(7) else . + 10 end`)
	defer jq.destroy_program(prog)
	testing.expect_value(t, len(errors), 0)

	h: query.Heap
	query.heap_init(&h, runtime.heap_allocator())
	defer query.heap_destroy(&h)
	run: jq.Run
	jq.run_init(&run, prog, &h, nil)

	outs := Outputs{h = &h}
	testing.expect_value(t, jq.run_value(&run, query.int_value(1), collect, &outs), jq.Run_End.Halted)
	hs := jq.run_halt(&run)
	testing.expect(t, hs.halted)
	testing.expect_value(t, hs.code, 7)
	testing.expect_value(t, query.text_of(hs.value), "boom")

	// Second run on the same Run must release prior halt.value and reset halt state.
	testing.expect_value(t, jq.run_value(&run, query.int_value(2), collect, &outs), jq.Run_End.Done)
	testing.expect(t, !jq.run_halt(&run).halted)
	testing.expect_value(t, len(outs.vals), 1)
	testing.expect_value(t, outs.vals[0].i, i64(12))
	query.release(&h, outs.vals[0])
	jq.run_destroy(&run)
	testing.expect_value(t, query.heap_live(&h), u64(0))
}

@(test)
budget_and_memory_errors_are_uncatchable :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// Step budget in generator (range), try/catch, ?, and // must NOT catch budget failure.
	_, end1, k1 := eval_expr(t, `try ([range(100000)]) catch "caught"`, "null", steps = 200)
	testing.expect_value(t, end1, jq.Run_End.Failed)
	testing.expect_value(t, k1, query.Error_Kind.Budget)

	_, end2, k2 := eval_expr(t, `([range(100000)]?) // "fallback"`, "null", steps = 200)
	testing.expect_value(t, end2, jq.Run_End.Failed)
	testing.expect_value(t, k2, query.Error_Kind.Budget)

	// Step budget in native_map and v_add loops.
	big_arr := strings.concatenate({"[", strings.repeat("1,", 500), "1]"})
	_, end3, k3 := eval_expr(t, `try (map(. + 1)) catch "caught"`, big_arr, steps = 100)
	testing.expect_value(t, end3, jq.Run_End.Failed)
	testing.expect_value(t, k3, query.Error_Kind.Budget)

	// Memory budget is uncatchable by try/catch and enforced in fromjson.
	_, end4, k4 := eval_expr(t, `try ("a" * .) catch "caught"`, "1000000", mem_limit = 8192)
	testing.expect_value(t, end4, jq.Run_End.Failed)
	testing.expect_value(t, k4, query.Error_Kind.Memory)

	deep_json := strings.concatenate({`"`, strings.repeat("[", 400), strings.repeat("]", 400), `"`})
	_, end5, k5 := eval_expr(t, `try fromjson catch "caught"`, deep_json, mem_limit = 4096)
	testing.expect_value(t, end5, jq.Run_End.Failed)
	testing.expect_value(t, k5, query.Error_Kind.Memory)
}

@(test)
destructuring_folds_shorthand_getpath_and_updates :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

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
}

@(test)
hooks_modules_data_seq_toarray_removed_and_partial_css :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// input_line_number hook.
	line_fn :: proc(data: rawptr) -> i64 { return 42 }
	hooks := jq.Hooks{input_line_number = line_fn, parse_json = parse_json_hook}
	out, end, _ := eval_expr(t, `input_line_number`, "null", &hooks)
	testing.expect_value(t, end, jq.Run_End.Done)
	testing.expect_value(t, out, "42")

	// toarray/0 is removed.
	_, errs := jq.compile(`toarray`)
	testing.expect(t, len(errs) > 0)

	// import "data" as $d with multi-value JSON sequence.
	files := Memory_Files {
		"/m/seq.json" = "1\n2 {\"a\":3}\n",
	}
	mods := jq.Modules {
		loader = {data = &files, read = read_memory, parse_json = parse_json_hook},
		search = {"/m"},
	}
	testing.expect_value(t, eval(t, `import "seq" as $s; $s`, mods), `[1,2,{"a":3}]`)

	// css on partial XML document taints heap and aborts uncatchably (not caught by try) with 0 outputs.
	prog, perrs := jq.compile(`[try css("li") catch "err"]`)
	defer jq.destroy_program(prog)
	testing.expect_value(t, len(perrs), 0)
	h: query.Heap
	query.heap_init(&h, runtime.heap_allocator())
	defer query.heap_destroy(&h)
	src := transmute([]u8)strings.clone(`<ul><li>a</li><li>b</li></ul>`, runtime.heap_allocator())
	doc, derr := mock_xml_build(src, runtime.heap_allocator())
	testing.expect(t, derr == nil)
	doc.flags += {.Owns_Src}
	part := new(tape.Partial, runtime.heap_allocator())
	doc.partial = part
	inp, is := query.document_value(&h, doc, true)
	testing.expect_value(t, is, query.Status.Ok)
	run: jq.Run
	css_hooks := jq.Hooks{markup = xml_markup}
	jq.run_init(&run, prog, &h, nil, &css_hooks)
	outs := Outputs{h = &h}
	rend := jq.run_value(&run, inp, collect, &outs)
	testing.expect_value(t, rend, jq.Run_End.Tainted)
	testing.expect(t, h.tainted)
	testing.expect_value(t, len(outs.vals), 0)
	jq.run_destroy(&run)
	testing.expect_value(t, query.heap_live(&h), u64(0))
}

@(test)
perf_paths_negative_zero_c1_and_partial_doc_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// `int_to_text` + `object_put` + `native_update` fast paths across zero, negatives, int64 bounds, COW aliasing, and errors.
	out_ts, end_ts, _ := eval_expr(t, `[0, -1, 42, -9223372036854775808, 9223372036854775807] | map(tostring)`, "null")
	testing.expect_value(t, end_ts, jq.Run_End.Done)
	testing.expect_value(t, out_ts, `["0","-1","42","-9223372036854775808","9223372036854775807"]`)

	out_c1, end_c1, _ := eval_expr(t, `(reduce range(40) as $i ({}; .[$i|tostring] = $i) | length), ({a:1} as $o | [$o, ($o | .a = 2 | .b = 3)])`, "null")
	testing.expect_value(t, end_c1, jq.Run_End.Done)
	testing.expect_value(t, out_c1, "40\n[{\"a\":1},{\"a\":2,\"b\":3}]")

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
cancel_flag_aborts_uncatchably_and_preserves_steps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// 1. Pre-set cancel flag immediately aborts infinite `repeat(.)` and cannot be caught by `try`, `?`, or `//`.
	for src in ([3]string{`repeat(.)`, `try (repeat(.)) catch "caught"`, `(repeat(.)?) // "fallback"`}) {
		prog, errs := jq.compile(src)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator())
		defer query.heap_destroy(&h)

		flag: u32 = 1
		run: jq.Run
		jq.run_init(&run, prog, &h, nil, jq.Run_Options{cancel = &flag})

		outs := Outputs{h = &h}
		defer delete(outs.vals)
		end := jq.run_value(&run, query.int_value(1), collect, &outs)
		testing.expect_value(t, end, jq.Run_End.Failed)
		testing.expect(t, jq.run_cancelled(&run))
		testing.expect_value(t, len(outs.vals), 0)
		e := query.take_error(&h)
		testing.expect_value(t, e.kind, query.Error_Kind.Budget)
		testing.expect_value(t, jq.error_message(&h, &e), "Cancelled")
		query.destroy_error(&h, &e)
		jq.run_destroy(&run)
		testing.expect_value(t, query.heap_live(&h), u64(0))
	}

	// 2. Flipping cancel flag mid-run stops `try (repeat(.)) catch "caught"` uncatchably within a chunk.
	{
		prog, errs := jq.compile(`try (repeat(.)) catch "caught"`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator())
		defer query.heap_destroy(&h)

		Mid_Ctx :: struct {
			flag:  ^u32,
			count: int,
		}
		on_out :: proc(data: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
			c := (^Mid_Ctx)(data)
			query.release(hp, v)
			c.count += 1
			if c.count == 3 {
				intrinsics.atomic_store_explicit(c.flag, 1, .Relaxed)
			}
			return true
		}

		flag: u32 = 0
		ctx := Mid_Ctx{flag = &flag}
		run: jq.Run
		jq.run_init(&run, prog, &h, nil, jq.Run_Options{cancel = &flag})

		end := jq.run_value(&run, query.int_value(7), on_out, &ctx)
		testing.expect_value(t, end, jq.Run_End.Failed)
		testing.expect(t, jq.run_cancelled(&run))
		testing.expect(t, ctx.count >= 3 && ctx.count <= 300)
		e := query.take_error(&h)
		testing.expect_value(t, e.kind, query.Error_Kind.Budget)
		query.destroy_error(&h, &e)
		jq.run_destroy(&run)
		testing.expect_value(t, query.heap_live(&h), u64(0))
	}

	// 3. Unset cancel flag (`0`) allows multi-chunk completion AND still honors explicit step budgets.
	{
		prog, errs := jq.compile(`[range(600)] | length`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator())
		defer query.heap_destroy(&h)

		flag: u32 = 0
		run: jq.Run
		jq.run_init(&run, prog, &h, nil, jq.Run_Options{cancel = &flag})
		outs := Outputs{h = &h}
		end := jq.run_value(&run, query.NULL, collect, &outs)
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expect(t, !jq.run_cancelled(&run))
		testing.expect_value(t, len(outs.vals), 1)
		testing.expect_value(t, outs.vals[0].i, i64(600))
		query.release(&h, outs.vals[0])
		delete(outs.vals)
		jq.run_destroy(&run)

		// With explicit step budget of 300 (crossing a 256-step chunk) and unset cancel flag -> fails as budget, not cancelled.
		run2: jq.Run
		jq.run_init(&run2, prog, &h, nil, jq.Run_Options{steps = 300, cancel = &flag})
		outs2 := Outputs{h = &h}
		end2 := jq.run_value(&run2, query.NULL, collect, &outs2)
		testing.expect_value(t, end2, jq.Run_End.Failed)
		testing.expect(t, !jq.run_cancelled(&run2))
		e2 := query.take_error(&h)
		testing.expect_value(t, e2.kind, query.Error_Kind.Budget)
		testing.expect_value(t, jq.error_message(&h, &e2), "Budget exceeded")
		query.destroy_error(&h, &e2)
		for v in outs2.vals {
			query.release(&h, v)
		}
		delete(outs2.vals)
		jq.run_destroy(&run2)
		testing.expect_value(t, query.heap_live(&h), u64(0))
	}

	// 4. `update_next` honors step budgets on `.[] |= . + 1` over large arrays.
	{
		prog, errs := jq.compile(`[range(500)] | .[] |= . + 1`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator())
		defer query.heap_destroy(&h)

		run: jq.Run
		jq.run_init(&run, prog, &h, nil, jq.Run_Options{steps = 1200})
		outs := Outputs{h = &h}
		end := jq.run_value(&run, query.NULL, collect, &outs)
		testing.expect_value(t, end, jq.Run_End.Failed)
		e := query.take_error(&h)
		testing.expect_value(t, e.kind, query.Error_Kind.Budget)
		query.destroy_error(&h, &e)
		for v in outs.vals {
			query.release(&h, v)
		}
		delete(outs.vals)
		jq.run_destroy(&run)
		testing.expect_value(t, query.heap_live(&h), u64(0))
	}
}

@(test)
audit_bucket_a_parity_tail_and_facts_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// A1: `jq.locate` always returns a caller-owned allocation, even for non-`.Located` module errors.
	{
		empty_files: Memory_Files
		mods := jq.Modules{
			loader = {data = &empty_files, read = read_memory, parse_json = parse_json_hook},
			search = {"/m"},
		}
		prog, errs := jq.compile(`import "nope" as n; 1`, {modules = mods})
		testing.expect(t, len(errs) > 0)
		testing.expect(t, errs[0].kind != .Located)
		msg := jq.locate(errs[0], runtime.heap_allocator())
		testing.expect(t, strings.contains(msg, "module not found: nope"))
		jq.destroy_program(prog)
		// Freeing `msg` after `destroy_program` must succeed cleanly under ASan/tracking allocator.
		delete(msg, runtime.heap_allocator())
	}

	// A23: `try input catch .` raises `"break"` on EOF and propagates parse errors cleanly.
	{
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

	// A26: Deep equality depth limit in `index($x)`, `indices($x)`, and `==`.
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

	// A27: NaN grouping & uniqueness (`NaN != NaN`).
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

	// A28: `?//` alternative destructuring & `label/break`.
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

	// A29: `path(...)`, `del(...)`, `getpath(...)` edge cases.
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
	}

	// A30: `reduce paths(...) as $x (recurse; limit(0; .))` matching jq 1.8.2.
	{
		out, end, _ := eval_expr(t, `reduce paths("aXbXc") as $x (recurse; limit(0; .))`, `{"a":false}`)
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expect_value(t, out, "null\nfalse")

		out2, end2, _ := eval_expr(t, `reduce (1, 2) as $x (5; empty)`, `null`)
		testing.expect_value(t, end2, jq.Run_End.Done)
		testing.expect_value(t, out2, "null")
	}

	// A31: Builtin and compiler parity fixes.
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
			{`have_decnum`, `null`, `false`},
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

		// `leaf_paths` is removed as in jq 1.8.2.
		p_lp, errs_lp := jq.compile(`leaf_paths`)
		jq.destroy_program(p_lp)
		testing.expect(t, len(errs_lp) > 0)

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

		// Huge static index chain (`cli.tsv:1562`) compiles and plans linearly (no quadratic `inject_at`).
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

	// A33: Tail-recursion (`bind_tail` and `def_tail`) runs in constant bounded memory (< 256 KiB).
	{
		out_b, end_b, _ := eval_expr(t, `def f: . as $x | if $x < 200000 then $x+1|f else $x end; 0|f`, "null", mem_limit = 256 << 10)
		testing.expect_value(t, end_b, jq.Run_End.Done)
		testing.expect_value(t, out_b, "200000")

		out_d, end_d, _ := eval_expr(t, `def f: def g: .+1; if . < 200000 then g|f else . end; 0|f`, "null", mem_limit = 256 << 10)
		testing.expect_value(t, end_d, jq.Run_End.Done)
		testing.expect_value(t, out_d, "200000")
	}

	// A37: Fact writes on newly constructed values succeed and preserve facts.
	{
		cases := [?][3]string{
			{`5 | .@comment = "five" | [., .@comment]`, `null`, `[5,["five"]]`},
			{`"2020-01-01" | .@tag = "date-local" | [., .@tag]`, `null`, `["2020-01-01","date-local"]`},
			{`{a: 1} | .a.@comment = "one" | .a.@style = "hex" | .a.&id = "x" | [.a, .a.@comment, .a.@style, .a.&id]`, `null`, `[1,["one"],"hex","x"]`},
			{`5 | .@comment = "a" | del(.@comment) | [., .@comment]`, `null`, `[5,null]`},
			{`5 | setpath([{"fact": "comment"}]; "five") | [., .@comment]`, `null`, `[5,["five"]]`},
			{`5 | [., (.@comment = "five")] | map(.@comment)`, `null`, `[null,["five"]]`},
		}
		for c in cases {
			out, end, _ := eval_expr(t, c[0], c[1])
			testing.expect_value(t, end, jq.Run_End.Done)
			testing.expectf(t, out == c[2], "%s: got %s, want %s", c[0], out, c[2])
		}
	}

	// M11: Collecting scalar fields from many owned documents detaches scalars and drops Doc_Blocks promptly.
	{
		Stream_State :: struct {
			i, n: int,
		}
		next_doc_input :: proc(data: rawptr, h: ^query.Heap) -> (v: query.Value, ok: bool, status: query.Status) {
			st := (^Stream_State)(data)
			if st.i >= st.n {
				return query.ABSENT, false, .Ok
			}
			ha := query.heap_allocator(h)
			line := fmt.aprintf(
				`{{"id":%d,"score":1.5,"ok":true,"name":"u%d","pad":"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"}}`,
				st.i,
				st.i,
				allocator = ha,
			)
			doc, err := json.build(transmute([]u8)line, .Json, {}, ha)
			if err != nil {
				delete(line, ha)
				return query.ABSENT, false, .Error
			}
			doc.flags += {.Owns_Src}
			st.i += 1
			dv, ds := query.document_value(h, doc, owned = true)
			if ds != .Ok {
				tape.destroy_document(&doc)
				return query.ABSENT, false, ds
			}
			return dv, true, .Ok
		}

		st1 := Stream_State{n = 10000}
		hooks1 := jq.Hooks{data = &st1, input = next_doc_input}
		// 10k records * 16 B array elem = 160 KiB; without detaching, 10k Doc_Blocks + nodes would exceed 4 MiB.
		r1 := eval_jq(t, `[inputs | .id] | add`, {hooks = &hooks1, mem_limit = 2 << 20})
		testing.expect_value(t, r1.end, jq.Run_End.Done)
		testing.expect_value(t, r1.out, "49995000")

		st2 := Stream_State{n = 10000}
		hooks2 := jq.Hooks{data = &st2, input = next_doc_input}
		r2 := eval_jq(t, `[inputs | .name] | length`, {hooks = &hooks2, mem_limit = 2 << 20})
		testing.expect_value(t, r2.end, jq.Run_End.Done)
		testing.expect_value(t, r2.out, "10000")

		st3 := Stream_State{n = 10000}
		hooks3 := jq.Hooks{data = &st3, input = next_doc_input}
		r3 := eval_jq(t, `[inputs | .name] | .[-1]`, {hooks = &hooks3, mem_limit = 2 << 20})
		testing.expect_value(t, r3.end, jq.Run_End.Done)
		testing.expect_value(t, r3.out, `"u9999"`)

		st4 := Stream_State{n = 10000}
		hooks4 := jq.Hooks{data = &st4, input = next_doc_input}
		r4 := eval_jq(t, `[inputs | .score] | add`, {hooks = &hooks4, mem_limit = 2 << 20})
		testing.expect_value(t, r4.end, jq.Run_End.Done)
		testing.expect_value(t, r4.out, "15000")
	}

	// M12: Recursion through a closure parameter uses linear O(depth) stack memory, not quadratic O(depth^2).
	{
		out_c1, end_c1, _ := eval_expr(t, `def f(n): if n == 0 then 0 else 1 + f(n-1) end; f(4000)`, "null", mem_limit = 4 << 20)
		testing.expect_value(t, end_c1, jq.Run_End.Done)
		testing.expect_value(t, out_c1, "4000")

		out_c2, end_c2, _ := eval_expr(t, `def f(n): if 0 == n then 0 else 1 + f(n-1) end; f(4000)`, "null", mem_limit = 4 << 20)
		testing.expect_value(t, end_c2, jq.Run_End.Done)
		testing.expect_value(t, out_c2, "4000")

		out_c3, end_c3, _ := eval_expr(t, `def f(n): if n == 0 then 0 else f(n-1) end; f(4000)`, "null", mem_limit = 2 << 20)
		testing.expect_value(t, end_c3, jq.Run_End.Done)
		testing.expect_value(t, out_c3, "0")
	}
}

// Regression: jq regex builtins (`test`, `match`, `sub`, `gsub`) enforce `Run_Options.steps`, cannot be caught by
// `try`, and propagate step budgets into `regex_search` (including exact-prefix skipping).
@(test)
regex_builtins_respect_step_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	bad_input := strings.concatenate({"\"", strings.repeat("a", 40, context.temp_allocator), "b\""}, context.temp_allocator)
	for expr in ([?]string{
		`test("^(a|a)*\\1$")`,
		`match("^(a|a)*\\1$")`,
		`sub("^(a|a)*\\1$"; "x")`,
		`gsub("^(a|a)*\\1$"; "x")`,
		`try test("^(a|a)*\\1$") catch "caught"`,
	}) {
		_, end, ek := eval_expr(t, expr, bad_input, steps = 200)
		testing.expectf(t, end == .Failed && ek == .Budget, "%s: end=%v err_kind=%v", expr, end, ek)
	}
	// Global match loop ticks steps per match as well.
	many_a := strings.concatenate({"\"", strings.repeat("a", 2000, context.temp_allocator), "\""}, context.temp_allocator)
	_, end_g, ek_g := eval_expr(t, `match("a"; "g")`, many_a, steps = 200)
	testing.expectf(t, end_g == .Failed && ek_g == .Budget, "global match: end=%v err_kind=%v", end_g, ek_g)

	// Adversarial exact-prefix skip also obeys jq `Run_Options.steps`.
	big_a := strings.concatenate({"\"", strings.repeat("a", 200_000, context.temp_allocator), "\""}, context.temp_allocator)
	_, end_s, ek_s := eval_expr(t, `test("a{127}ba{128}")`, big_a, steps = 200)
	testing.expectf(t, end_s == .Failed && ek_s == .Budget, "skip_exact: end=%v err_kind=%v", end_s, ek_s)
}

// Regression: `analyze_with_vars` does not leak `jq_plan.sources` when returning a standalone `query.Plan`.
@(test)
analyze_with_vars_does_not_leak_sources :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	Case :: struct {
		expr: string,
		opts: jq.Analyze_Options,
	}
	cases := [?]Case{
		{`[inputs | .a] + [$users.x]`, {}},
		{`[.[].a] + [$users.x]`, {slurp = true}},
		{`. + $users.x`, {raw_input = true}},
	}
	for c in cases {
		prog, errs := jq.compile(c.expr, {variables = {"users"}})
		testing.expectf(t, len(errs) == 0, "%s: %v", c.expr, errs)
		defer jq.destroy_program(prog)
		plan, ok := jq.analyze_with_vars(prog, {"users"}, alloc, c.opts)
		testing.expect(t, ok)
		testing.expect_value(t, len(plan.extra), 0)
		query.destroy_plan(&plan)
	}
	testing.expectf(
		t,
		len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
		"leaks=%d bad_frees=%d",
		len(track.allocation_map),
		len(track.bad_free_array),
	)
}

// Regression: negative fractional array indices truncate toward zero consistently across `|=`, `+=`, `del`, `delpaths`,
// native fast update, multi-path update, and `take_container` (matching jq 1.8.2), and `$x == $x` on NaN containers is false.
@(test)
neg_frac_update_delete_and_nan_self_equality :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	cases := [?][3]string{
		{`.[-0.5] |= . + 1`, `[10,20,30]`, `[11,20,30]`},
		{`.[-1.5] |= . + 1`, `[10,20,30]`, `[10,20,31]`},
		{`.[0][-0.5] |= . + 1`, `[[10,20],[30,40]]`, `[[11,20],[30,40]]`},
		{`.[-0.5][-1.5] |= . + 1`, `[[10,20],[30,40]]`, `[[10,21],[30,40]]`},
		{`.[-0.5] |= . + [9]`, `[[1],[2]]`, `[[1,9],[2]]`},
		{`(.[-0.5] | .) |= . + [9]`, `[[1],[2]]`, `[[1,9],[2]]`},
		{`(.[-0.5], .[-1.5]) |= . + 1`, `[10,20,30]`, `[11,20,31]`},
		{`.[-0.5] += 5`, `[10,20,30]`, `[15,20,30]`},
		{`del(.[-0.5])`, `[10,20,30]`, `[20,30]`},
		{`del(.[-1.5])`, `[10,20,30]`, `[10,20]`},
		{`.[-0.5] |= empty`, `[10,20,30]`, `[20,30]`},
		{`.[-0.5][-0.5] |= empty`, `[[10,20],[30,40]]`, `[[20],[30,40]]`},
		{`delpaths([[-0.5]])`, `[10,20,30]`, `[20,30]`},
		{`delpaths([[-0.5, -1.5]])`, `[[10,20],[30,40]]`, `[[10],[30,40]]`},
		{`[nan] | . as $x | $x == $x`, `null`, `false`},
		{`{a: nan} | . as $x | $x == $x`, `null`, `false`},
		{`[[nan]] | . as $x | $x == $x`, `null`, `false`},
	}
	for c in cases {
		out, end, _ := eval_expr(t, c[0], c[1])
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expectf(t, out == c[2], "%s on %s: got %s, want %s", c[0], c[1], out, c[2])
	}
}

// Regression: `~ident` is rejected in object keys and `def` parameters; `jq.embed_provider().compose_plan`
// only emits Hint 1 `Per_Element_Split` for pure prefix iterations (`.items[]`), never bypassing post-filters.
@(test)
embed_tilde_guardrails_and_split_purity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for bad in ([?]string{
		`{~sql: 1}`,
		`{~sql}`,
		`def f(~sql): .; f(1)`,
		`def ~sql: .; 1`,
		`{~sql: $x} | $x`,
	}) {
		p, errs := jq.compile(bad)
		defer jq.destroy_program(p)
		testing.expectf(t, len(errs) > 0, "expected compile error for %s", bad)
	}

	// Verify `compose_plan` emits `.Stream` split for `.items[]`, NOT for `.items[] | select(.ok)`.
	reg: query.Embed_Registry
	reg.providers[.Jq] = jq.embed_provider()

	ep_pure, err_pure := query.compile_embed(&reg, .Jq, {mode = .Stream, src = ".items[]", allocator = context.allocator})
	defer query.destroy_embed_compile_error(&err_pure)
	testing.expect_value(t, err_pure.kind, query.Embed_Error_Kind.None)
	defer query.destroy_embed_program(&ep_pure)
	plan_pure, ok_pure := ep_pure.provider.compose_plan(ep_pure.provider.ctx, ep_pure.handle, query.whole_demand(false, .Identity), nil, context.allocator)
	defer query.destroy_plan(&plan_pure)
	testing.expect(t, ok_pure)
	testing.expect_value(t, plan_pure.hints.split.kind, query.Split_Kind.Stream)
	testing.expect(t, plan_pure.hints.split.has_each)

	ep_filt, err_filt := query.compile_embed(&reg, .Jq, {mode = .Stream, src = ".items[] | select(.ok)", allocator = context.allocator})
	defer query.destroy_embed_compile_error(&err_filt)
	testing.expect_value(t, err_filt.kind, query.Embed_Error_Kind.None)
	defer query.destroy_embed_program(&ep_filt)
	plan_filt, ok_filt := ep_filt.provider.compose_plan(ep_filt.provider.ctx, ep_filt.handle, query.whole_demand(false, .Identity), nil, context.allocator)
	defer query.destroy_plan(&plan_filt)
	testing.expect(t, ok_filt)
	testing.expect_value(t, plan_filt.hints.split.kind, query.Split_Kind.None)

	// Runtime embed depth cap in `start_embed` aborts cleanly with `.Failed` + `.Budget`.
	p_emb, errs_emb := jq.compile(`~jq(". + 1")`, {embed = &reg})
	testing.expect_value(t, len(errs_emb), 0)
	defer jq.destroy_program(p_emb)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	r: jq.Run
	jq.run_init(&r, p_emb, &h, nil, jq.Run_Options{embed_depth = 8, max_embed_depth = 8})
	defer jq.run_destroy(&r)
	end := jq.run_value(&r, query.int_value(1), proc(_: rawptr, v: query.Value, hh: ^query.Heap) -> bool {
		query.release(hh, v)
		return true
	}, nil)
	testing.expect_value(t, end, jq.Run_End.Failed)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)

	// Embedded `halt_error(3)` surfaces `.Failed` while `halt` (`code == 0`) stops cleanly.
	{
		ep_err, e1 := query.compile_embed(&reg, .Jq, {mode = .Stream, src = `halt_error(3)`, allocator = context.allocator})
		defer query.destroy_embed_compile_error(&e1)
		testing.expect_value(t, e1.kind, query.Embed_Error_Kind.None)
		defer query.destroy_embed_program(&ep_err)
		err_s := ""
		err_owned := false
		end_err := ep_err.provider.run(ep_err.provider.ctx, {
			handle        = ep_err.handle,
			h             = &h,
			input         = query.NULL,
			err_msg       = &err_s,
			err_msg_owned = &err_owned,
		}, proc(_: rawptr, v: query.Value) -> bool { return true }, nil)
		if err_owned && len(err_s) > 0 { delete(err_s, query.heap_allocator(&h)) }
		testing.expect_value(t, end_err, query.Embed_End.Failed)

		ep_ok, e2 := query.compile_embed(&reg, .Jq, {mode = .Stream, src = `halt`, allocator = context.allocator})
		defer query.destroy_embed_compile_error(&e2)
		testing.expect_value(t, e2.kind, query.Embed_Error_Kind.None)
		defer query.destroy_embed_program(&ep_ok)
		end_ok := ep_ok.provider.run(ep_ok.provider.ctx, {
			handle = ep_ok.handle,
			h      = &h,
			input  = query.NULL,
		}, proc(_: rawptr, v: query.Value) -> bool { return true }, nil)
		testing.expect_value(t, end_ok, query.Embed_End.Stopped)
	}
}

@(test)
unlimited_steps_never_decrements_and_bounded_tail_recursion_stops :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. With no step budget (`steps = 0` -> unlimited `-1`), loops across tail recursion,
	// `range`, `while`, and `foreach` must never decrement `m.steps` below `-1` (preventing
	// 32-bit signed underflow on WASI).
	Loop_Case :: struct {
		expr:      string,
		want_last: i64,
	}
	for lc in ([?]Loop_Case{
		{`def loop: if . <= 0 then 0 else (. - 1) | loop end; 10000 | loop`, 0},
		{`range(1000)`, 999},
		{`0 | while(. < 1000; . + 1)`, 999},
		{`foreach range(1000) as $x (0; . + $x)`, 499500},
	}) {
		prog, errs := jq.compile(lc.expr)
		testing.expectf(t, len(errs) == 0, "%s: %v", lc.expr, errs)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator())
		defer query.heap_destroy(&h)

		run: jq.Run
		jq.run_init(&run, prog, &h, nil)

		got: i64 = -1
		end := jq.run_value(&run, query.NULL, proc(data: rawptr, v: query.Value, hh: ^query.Heap) -> bool {
			(^i64)(data)^ = v.i
			query.release(hh, v)
			return true
		}, &got)
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expect_value(t, got, lc.want_last)
		testing.expect_value(t, run.m.steps, -1)
		jq.run_destroy(&run)
		testing.expect_value(t, query.heap_live(&h), u64(0))
	}

	// 2. Infinite tail recursion with explicit `--max-steps 100` immediately halts with "Budget exceeded".
	{
		prog, errs := jq.compile(`def f: f; f`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator())
		defer query.heap_destroy(&h)

		run: jq.Run
		jq.run_init(&run, prog, &h, nil, jq.Run_Options{steps = 100})

		end := jq.run_value(&run, query.NULL, proc(_: rawptr, v: query.Value, hh: ^query.Heap) -> bool {
			query.release(hh, v)
			return true
		}, nil)
		testing.expect_value(t, end, jq.Run_End.Failed)
		e := query.take_error(&h)
		testing.expect_value(t, e.kind, query.Error_Kind.Budget)
		msg := jq.error_message(&h, &e)
		defer delete(msg)
		testing.expect_value(t, msg, "Budget exceeded")
		query.destroy_error(&h, &e)
		jq.run_destroy(&run)
		testing.expect_value(t, query.heap_live(&h), u64(0))
	}
}

// Regression: OOM during `run_init` (globals slice), `match` with >15 capture groups, `@sh` formatting,
// `parse_query_string`, and `parse_logfmt` fails cleanly with `.Memory` and zero leaks instead of crashing.
@(test)
oom_guards_in_run_regex_format_and_parse_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// 1. `run_init` with failing heap allocator must not crash OOB when `run_value` reads `$ENV`.
	{
		prog, errs := jq.compile(`$ENV`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, mem.nil_allocator())
		defer query.heap_destroy(&h)
		run: jq.Run
		jq.run_init(&run, prog, &h, nil)
		defer jq.run_destroy(&run)

		end := jq.run_value(&run, query.NULL, proc(_: rawptr, v: query.Value, hh: ^query.Heap) -> bool {
			query.release(hh, v)
			return true
		}, nil)
		testing.expect_value(t, end, jq.Run_End.Failed)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	}

	// 2. `match` with >15 capture groups under tight memory limit fails cleanly without OOB.
	{
		many_groups := strings.repeat("(a)", 20, context.temp_allocator)
		expr := fmt.tprintf(`match("%s")`, many_groups)
		input := fmt.tprintf(`"%s"`, strings.repeat("a", 20, context.temp_allocator))
		_, end, ek := eval_expr(t, expr, input, mem_limit = 512)
		testing.expect_value(t, end, jq.Run_End.Failed)
		testing.expect_value(t, ek, query.Error_Kind.Memory)
	}

	// 3. `@sh`, `parse_query_string`, and `parse_logfmt` under tight memory limit fail cleanly with zero leaks.
	{
		big := strings.repeat("a+b%20", 400, context.temp_allocator)
		for tc in ([?][2]string{
			{`@sh`, big},
			{`[.] | @csv`, big},
			{`[.] | @tsv`, big},
			{`parse_query_string`, fmt.tprintf("k=%s", big)},
			{`parse_logfmt`, fmt.tprintf(`k="%s"`, big)},
		}) {
			prog, errs := jq.compile(tc[0])
			testing.expect_value(t, len(errs), 0)
			defer jq.destroy_program(prog)

			h: query.Heap
			query.heap_init(&h, runtime.heap_allocator(), 512)
			defer query.heap_destroy(&h)
			run: jq.Run
			jq.run_init(&run, prog, &h, nil)
			defer jq.run_destroy(&run)

			end := jq.run_value(&run, query.text_borrowed(tc[1]), proc(_: rawptr, v: query.Value, hh: ^query.Heap) -> bool {
				query.release(hh, v)
				return true
			}, nil)
			testing.expectf(t, end == .Failed && h.err.kind == .Memory, "%s: end=%v kind=%v", tc[0], end, h.err.kind)
			query.clear_error(&h)
			testing.expect_value(t, query.heap_live(&h), u64(0))
		}
	}

	// 4. Fast `native_reduce` range & node-array-field edge cases (overflow, negative step, missing/float/string fields).
	{
		cases := [?][3]string{
			{`reduce range(10; 0; -2) as $i (0; . + $i)`, `null`, `30`},
			{`reduce range(5) as $i (10; . - $i)`, `null`, `0`},
			{`reduce range(1; 6) as $i (1; . * $i)`, `null`, `120`},
			{`reduce range(1; 5) as $i (0; $i + .)`, `null`, `10`},
			{`reduce range(1; 4) as $i (9223372036854775806; . + $i)`, `null`, `9223372036854775812`},
			{`reduce .[] as $x (0; . + $x.a)`, `[{"a":1},{},{"a":2.5},{"a":null},{"a":3}]`, `6.5`},
			{`reduce .[] as $x (""; . + $x.s)`, `[{"s":"a"},{},{"s":"bc"}]`, `"abc"`},
			{`reduce .[] as $x (0; . + $x.a?)`, `[{"a":4},5,{"a":6}]`, `6`}, // 5.a? emits empty -> state resets to null, then null + 6 = 6
		}
		for c in cases {
			out, end, _ := eval_expr(t, c[0], c[1])
			testing.expect_value(t, end, jq.Run_End.Done)
			testing.expectf(t, out == c[2], "%s on %s: got %s, want %s", c[0], c[1], out, c[2])
		}
	}

	// 5. `_pointer_index` on non-string `.Node` values (containers and numbers) returns null without OOB read.
	{
		for inp in ([3]string{`[[],[],[],[]]`, `{"a":1}`, `123`}) {
			out, end, _ := eval_expr(t, `_pointer_index`, inp)
			testing.expect_value(t, end, jq.Run_End.Done)
			testing.expect_value(t, out, `null`)
		}
		out_ok, end_ok, _ := eval_expr(t, `_pointer_index`, `"42"`)
		testing.expect_value(t, end_ok, jq.Run_End.Done)
		testing.expect_value(t, out_ok, `42`)
	}

	// 6. Sub-1000 and negative years are zero-padded to width 4 in `%Y`, `%F`, `%G`, `todate`, and `todateiso8601`.
	{
		cases := [?][3]string{
			{`[-62135596800, -62135596800 + 86400, -62167219200] | map(todate)`, `null`, `["0001-01-01T00:00:00Z","0001-01-02T00:00:00Z","0000-01-01T00:00:00Z"]`},
			{`[-62135596800, -62167219200, -62167219200 - 86400, -62167219200 - 365*86400*1000] | map([todateiso8601, strftime("%Y"), strftime("%F"), strftime("%G")])`, `null`, `[["0001-01-01T00:00:00Z","0001","0001-01-01","0001"],["0000-01-01T00:00:00Z","0000","0000-01-01","-001"],["-001-12-31T00:00:00Z","-001","-001-12-31","-001"],["-1000-08-31T00:00:00Z","-1000","-1000-08-31","-1000"]]`},
		}
		for c in cases {
			out, end, _ := eval_expr(t, c[0], c[1])
			testing.expect_value(t, end, jq.Run_End.Done)
			testing.expectf(t, out == c[2], "%s: got %s, want %s", c[0], out, c[2])
		}
	}
}
