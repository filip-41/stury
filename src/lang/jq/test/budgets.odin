package jq_tests

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lang/jq"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
discard_out :: proc(_: rawptr, v: query.Value, hh: ^query.Heap) -> bool {
	query.release(hh, v)
	return true
}

@(private = "file")
Run_Budget_Case :: struct {
	src:            string,
	input:          query.Value,
	steps:          int,
	mem_limit:      u64,
	nil_alloc:      bool,
	cancel:         ^u32,
	want_end:       jq.Run_End,
	want_cancelled: bool,
	want_err_kind:  query.Error_Kind,
	want_err_msg:   string,
	want_out_i64:   Maybe(i64),
}

@(private = "file")
expect_run_budget :: proc(t: ^testing.T, tc: Run_Budget_Case, loc := #caller_location) {
	prog, errs := jq.compile(tc.src)
	testing.expectf(t, len(errs) == 0, "%s: %v", tc.src, errs, loc = loc)
	defer jq.destroy_program(prog)

	h: query.Heap
	alloc := mem.nil_allocator() if tc.nil_alloc else runtime.heap_allocator()
	query.heap_init(&h, alloc, tc.mem_limit)
	defer query.heap_destroy(&h)

	run: jq.Run
	jq.run_init(&run, prog, &h, nil, jq.Run_Options{steps = tc.steps, cancel = tc.cancel})
	outs := Outputs{h = &h}
	defer delete(outs.vals)

	end := jq.run_value(&run, tc.input, collect if !tc.nil_alloc else discard_out, &outs)
	testing.expect_value(t, end, tc.want_end, loc = loc)
	if tc.cancel != nil {
		testing.expect_value(t, jq.run_cancelled(&run), tc.want_cancelled, loc = loc)
	}
	if want_i, has_i := tc.want_out_i64.?; has_i {
		testing.expect_value(t, len(outs.vals), 1, loc = loc)
		if len(outs.vals) == 1 { testing.expect_value(t, outs.vals[0].i, want_i, loc = loc) }
	}
	if tc.want_end == .Failed {
		if tc.nil_alloc {
			testing.expect_value(t, h.err.kind, tc.want_err_kind, loc = loc)
		} else {
			e := query.take_error(&h)
			testing.expect_value(t, e.kind, tc.want_err_kind, loc = loc)
			if tc.want_err_msg != "" {
				msg := jq.error_message(&h, &e)
				defer delete(msg)
				testing.expect_value(t, msg, tc.want_err_msg, loc = loc)
			}
			query.destroy_error(&h, &e)
		}
	}
	for v in outs.vals { query.release(&h, v) }
	jq.run_destroy(&run)
	if !tc.nil_alloc {
		testing.expect_value(t, query.heap_live(&h), u64(0), loc = loc)
	}
}

@(test)
budget_and_memory_errors_are_uncatchable :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	big_arr := strings.concatenate({"[", strings.repeat("1,", 500), "1]"})
	deep_json := strings.concatenate({`"`, strings.repeat("[", 400), strings.repeat("]", 400), `"`})

	Case :: struct {
		expr, input: string,
		steps:       int,
		mem_limit:   u64,
		want_kind:   query.Error_Kind,
	}
	for c in ([?]Case{
		{`try ([range(100000)]) catch "caught"`, "null", 200, 0, .Budget},
		{`([range(100000)]?) // "fallback"`, "null", 200, 0, .Budget},
		{`try (map(. + 1)) catch "caught"`, big_arr, 100, 0, .Budget},
		{`try ("a" * .) catch "caught"`, "1000000", 0, 8192, .Memory},
		{`try fromjson catch "caught"`, deep_json, 0, 4096, .Memory},
	}) {
		_, end, k := eval_expr(t, c.expr, c.input, steps = c.steps, mem_limit = c.mem_limit)
		testing.expect_value(t, end, jq.Run_End.Failed)
		testing.expect_value(t, k, c.want_kind)
	}
}

@(test)
cancel_flag_aborts_uncatchably_and_preserves_steps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// 1. Pre-set cancel flag, unset cancel flag + explicit step budget, and `update_next` step budget.
	flag_on: u32 = 1
	flag_off: u32 = 0
	for tc in ([?]Run_Budget_Case{
		{src = `repeat(.)`, input = query.int_value(1), cancel = &flag_on, want_end = .Failed, want_cancelled = true, want_err_kind = .Budget, want_err_msg = "Cancelled"},
		{src = `try (repeat(.)) catch "caught"`, input = query.int_value(1), cancel = &flag_on, want_end = .Failed, want_cancelled = true, want_err_kind = .Budget, want_err_msg = "Cancelled"},
		{src = `(repeat(.)?) // "fallback"`, input = query.int_value(1), cancel = &flag_on, want_end = .Failed, want_cancelled = true, want_err_kind = .Budget, want_err_msg = "Cancelled"},
		{src = `[range(600)] | length`, input = query.NULL, cancel = &flag_off, want_end = .Done, want_cancelled = false, want_out_i64 = 600},
		{src = `[range(600)] | length`, input = query.NULL, steps = 300, cancel = &flag_off, want_end = .Failed, want_cancelled = false, want_err_kind = .Budget, want_err_msg = "Budget exceeded"},
		{src = `[range(500)] | .[] |= . + 1`, input = query.NULL, steps = 1200, want_end = .Failed, want_err_kind = .Budget},
	}) {
		expect_run_budget(t, tc)
	}

	// 2. Flipping cancel flag mid-run stops `try (repeat(.)) catch "caught"` uncatchably within a chunk.
	{
		prog, errs := jq.compile(`try (repeat(.)) catch "caught"`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, runtime.heap_allocator())
		defer query.heap_destroy(&h)

		Mid_Ctx :: struct { flag: ^u32, count: int }
		on_out :: proc(data: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
			c := (^Mid_Ctx)(data)
			query.release(hp, v)
			c.count += 1
			if c.count == 3 { intrinsics.atomic_store_explicit(c.flag, 1, .Relaxed) }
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
}

@(test)
regex_builtins_respect_step_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	bad_input := strings.concatenate({"\"", strings.repeat("a", 40, context.temp_allocator), "b\""}, context.temp_allocator)
	many_a := strings.concatenate({"\"", strings.repeat("a", 2000, context.temp_allocator), "\""}, context.temp_allocator)
	big_a := strings.concatenate({"\"", strings.repeat("a", 200_000, context.temp_allocator), "\""}, context.temp_allocator)

	for tc in ([?][2]string{
		{`test("^(a|a)*\\1$")`, bad_input},
		{`match("^(a|a)*\\1$")`, bad_input},
		{`sub("^(a|a)*\\1$"; "x")`, bad_input},
		{`gsub("^(a|a)*\\1$"; "x")`, bad_input},
		{`try test("^(a|a)*\\1$") catch "caught"`, bad_input},
		{`match("a"; "g")`, many_a},
		{`test("a{127}ba{128}")`, big_a},
	}) {
		_, end, ek := eval_expr(t, tc[0], tc[1], steps = 200)
		testing.expectf(t, end == .Failed && ek == .Budget, "%s: end=%v err_kind=%v", tc[0], end, ek)
	}
}

@(test)
unlimited_steps_never_decrements_and_bounded_tail_recursion_stops :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. With no step budget (`steps = 0` -> unlimited `-1`), loops must never decrement `m.steps` below `-1`.
	for lc in ([?]struct{ expr: string, want_last: i64 }{
		{`def loop: if . <= 0 then 0 else (. - 1) | loop end; 10000 | loop`, 0},
		{`range(1000)`, 999},
		{`0 | while(. < 1000; . + 1)`, 999},
		{`foreach range(1000) as $x (0; . + $x)`, 499500},
	}) {
		prog, errs := jq.compile(lc.expr)
		testing.expectf(t, len(errs) == 0, "%s: %v", lc.expr, errs)
		defer jq.destroy_program(prog)

		h: query.Heap; query.heap_init(&h, runtime.heap_allocator()); defer query.heap_destroy(&h)
		run: jq.Run; jq.run_init(&run, prog, &h, nil)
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
	expect_run_budget(t, {src = `def f: f; f`, input = query.NULL, steps = 100, want_end = .Failed, want_err_kind = .Budget, want_err_msg = "Budget exceeded"})
}

@(test)
oom_guards_in_run_regex_format_and_parse_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	testing.expect(t, suite_arena(&arena) == nil)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)

	// 1. `run_init` with failing heap allocator must not crash OOB when `run_value` reads `$ENV`.
	expect_run_budget(t, {src = `$ENV`, input = query.NULL, nil_alloc = true, want_end = .Failed, want_err_kind = .Memory})

	// 2. `match` with >15 capture groups under tight memory limit fails cleanly without OOB.
	{
		expr := fmt.tprintf(`match("%s")`, strings.repeat("(a)", 20, context.temp_allocator))
		input := fmt.tprintf(`"%s"`, strings.repeat("a", 20, context.temp_allocator))
		_, end, ek := eval_expr(t, expr, input, mem_limit = 512)
		testing.expect_value(t, end, jq.Run_End.Failed)
		testing.expect_value(t, ek, query.Error_Kind.Memory)
	}

	// 3. `@sh`, `@csv`, `@tsv`, `parse_query_string`, and `parse_logfmt` under tight memory limit fail cleanly with zero leaks.
	big := strings.repeat("a+b%20", 400, context.temp_allocator)
	for tc in ([?][2]string{
		{`@sh`, big},
		{`[.] | @csv`, big},
		{`[.] | @tsv`, big},
		{`parse_query_string`, fmt.tprintf("k=%s", big)},
		{`parse_logfmt`, fmt.tprintf(`k="%s"`, big)},
	}) {
		expect_run_budget(t, {src = tc[0], input = query.text_borrowed(tc[1]), mem_limit = 512, want_end = .Failed, want_err_kind = .Memory})
	}
}
