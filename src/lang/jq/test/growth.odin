package jq_tests

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:testing"
import "stury:formats/json"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

// Programs whose cost grew with the square of their size: each runs in the time and memory a linear one takes.
@(rodata)
GROWTH_RUNS := [?][2]string {
	{"[range(60000) | {key: tostring, value: .}] | from_entries | length", "60000"},
	{"[range(60000) | {(tostring): .}] | add | length", "60000"},
	{"reduce range(100000) as $i ({}; .[$i % 10 | tostring] += [$i]) | map(length) | add", "100000"},
	{"reduce range(100000) as $i ({}; .a[$i % 10 | tostring] |= . + [$i]) | .a | map(length) | add", "100000"},
}

GROWTH_MEMORY :: 64 << 20

@(test)
objects_and_updates_grow_linearly :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for c in GROWTH_RUNS {
		prog, errors := jq.compile(c[0])
		defer jq.destroy_program(prog)
		testing.expect_value(t, len(errors), 0)
		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator(), GROWTH_MEMORY)
		defer query.heap_destroy(&h)
		run: jq.Run
		jq.run_init(&run, prog, &h, nil)
		outs := Outputs{h = &h}
		end := jq.run_value(&run, query.NULL, collect, &outs)
		jq.run_destroy(&run)
		testing.expect_value(t, end, jq.Run_End.Done)
		if len(outs.vals) == 1 {
			got := show(&h, outs.vals[0])
			testing.expect_value(t, got, c[1])
			delete(got)
		}
		for v in outs.vals {
			query.release(&h, v)
		}
		delete(outs.vals)
		testing.expect_value(t, query.heap_live(&h), 0)
	}
}

// Every path to a level of a value 10,000 deep is an array of its own, so `[paths]` is as large as its answer: the
// budget refuses it with the memory error and every block is given back.
@(test)
paths_of_a_deep_value_stay_in_the_memory_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	prog, errors := jq.compile("reduce range(10000) as $i (null; [.]) | [paths] | .[0] | length")
	defer jq.destroy_program(prog)
	testing.expect_value(t, len(errors), 0)
	h: query.Heap
	query.heap_init(&h, runtime.heap_allocator(), GROWTH_MEMORY, depth = 1 << 20)
	defer query.heap_destroy(&h)
	run: jq.Run
	jq.run_init(&run, prog, &h, nil)
	outs := Outputs{h = &h}
	end := jq.run_value(&run, query.NULL, collect, &outs)
	testing.expect_value(t, end, jq.Run_End.Failed)
	testing.expect_value(t, len(outs.vals), 0)
	query.clear_error(&h)
	jq.run_destroy(&run)
	delete(outs.vals)
	testing.expect_value(t, query.heap_live(&h), 0)
}

REGEX_INPUTS :: 20_000

// Each input is its own pattern, so the cache holds the compiled patterns of every input before it unless the run
// starts it over between inputs: the budget is far under what 20,000 compiled patterns take.
@(test)
distinct_patterns_across_inputs_stay_in_the_memory_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	prog, errors := jq.compile("test(.)")
	defer jq.destroy_program(prog)
	testing.expect_value(t, len(errors), 0)
	h: query.Heap
	query.heap_init(&h, runtime.heap_allocator(), GROWTH_MEMORY / 4)
	defer query.heap_destroy(&h)
	run: jq.Run
	jq.run_init(&run, prog, &h, nil)
	defer jq.run_destroy(&run)
	buf: [32]u8
	for i in 0 ..< REGEX_INPUTS {
		pattern := fmt.bprintf(buf[:], "pattern-%d[a-z]*", i)
		outs := Outputs{h = &h}
		end := jq.run_value(&run, query.text_borrowed(pattern), collect, &outs)
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expect_value(t, len(outs.vals), 1)
		for v in outs.vals {
			query.release(&h, v)
		}
		delete(outs.vals)
		if end != .Done {
			break
		}
	}
}

@(test)
tail_recursion_stays_bounded :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// Tail recursion (`bind_tail` and `def_tail`) runs in constant bounded memory (< 256 KiB).
	out_b, end_b, _ := eval_expr(t, `def f: . as $x | if $x < 40000 then $x+1|f else $x end; 0|f`, "null", mem_limit = 256 << 10)
	testing.expect_value(t, end_b, jq.Run_End.Done)
	testing.expect_value(t, out_b, "40000")

	out_d, end_d, _ := eval_expr(t, `def f: def g: .+1; if . < 40000 then g|f else . end; 0|f`, "null", mem_limit = 256 << 10)
	testing.expect_value(t, end_d, jq.Run_End.Done)
	testing.expect_value(t, out_d, "40000")
}

@(test)
detached_inputs_stay_bounded :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// Collecting scalar fields from many owned documents detaches scalars and drops Doc_Blocks promptly.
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

	st1 := Stream_State{n = 3000}
	hooks1 := jq.Hooks{data = &st1, input = next_doc_input}
	r1 := eval_jq(t, `[inputs | .id] | add`, {hooks = &hooks1, mem_limit = 1 << 20})
	testing.expect_value(t, r1.end, jq.Run_End.Done)
	testing.expect_value(t, r1.out, "4498500")

	st2 := Stream_State{n = 3000}
	hooks2 := jq.Hooks{data = &st2, input = next_doc_input}
	r2 := eval_jq(t, `[inputs | .name] | length`, {hooks = &hooks2, mem_limit = 1 << 20})
	testing.expect_value(t, r2.end, jq.Run_End.Done)
	testing.expect_value(t, r2.out, "3000")

	st3 := Stream_State{n = 3000}
	hooks3 := jq.Hooks{data = &st3, input = next_doc_input}
	r3 := eval_jq(t, `[inputs | .name] | .[-1]`, {hooks = &hooks3, mem_limit = 1 << 20})
	testing.expect_value(t, r3.end, jq.Run_End.Done)
	testing.expect_value(t, r3.out, `"u2999"`)

	st4 := Stream_State{n = 3000}
	hooks4 := jq.Hooks{data = &st4, input = next_doc_input}
	r4 := eval_jq(t, `[inputs | .score] | add`, {hooks = &hooks4, mem_limit = 1 << 20})
	testing.expect_value(t, r4.end, jq.Run_End.Done)
	testing.expect_value(t, r4.out, "4500")
}

@(test)
closure_param_recursion_stays_linear :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// Recursion through a closure parameter uses linear O(depth) stack memory, not quadratic O(depth^2).
	out_c1, end_c1, _ := eval_expr(t, `def f(n): if n == 0 then 0 else 1 + f(n-1) end; f(1000)`, "null", mem_limit = 1 << 20)
	testing.expect_value(t, end_c1, jq.Run_End.Done)
	testing.expect_value(t, out_c1, "1000")

	out_c2, end_c2, _ := eval_expr(t, `def f(n): if 0 == n then 0 else 1 + f(n-1) end; f(1000)`, "null", mem_limit = 1 << 20)
	testing.expect_value(t, end_c2, jq.Run_End.Done)
	testing.expect_value(t, out_c2, "1000")

	out_c3, end_c3, _ := eval_expr(t, `def f(n): if n == 0 then 0 else f(n-1) end; f(1000)`, "null", mem_limit = 512 << 10)
	testing.expect_value(t, end_c3, jq.Run_End.Done)
	testing.expect_value(t, out_c3, "0")
}
