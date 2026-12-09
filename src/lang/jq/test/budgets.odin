package jq_tests

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "stury:lang/jq"
import "stury:lib/query"
import "stury:testkit"

@(test)
budget_and_memory_errors_are_uncatchable :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: virtual.Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// Step budget in generator (range), try/catch, ?, and // must not catch budget failure.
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

	// 3. Unset cancel flag (`0`) allows multi-chunk completion and still honors explicit step budgets.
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

// jq regex builtins (`test`, `match`, `sub`, `gsub`) enforce `Run_Options.steps`, cannot be caught by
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

// OOM during `run_init` (globals slice), `match` with >15 capture groups, `@sh`/`@csv`/`@tsv` formatting,
// `parse_query_string`, and `parse_logfmt` fails cleanly with `.Memory` and zero leaks.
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

	// 3. `@sh`, `@csv`, `@tsv`, `parse_query_string`, and `parse_logfmt` under tight memory limit fail cleanly with zero leaks.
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
}
