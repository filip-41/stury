package check_test

import "core:testing"
import "core:time"

import "stury:lib/schema/check"
import "stury:testkit/util"

// The least of three compiles (or nine when using a time clock on virtualized hosts) of `s`, which must succeed, in the thread's
// retired instructions where the machine counts them, else in thread CPU nanoseconds (unaffected by preemption from
// sibling test threads), else in wall nanoseconds.
compile_cost :: proc(t: ^testing.T, s: ^Shape, loc := #caller_location) -> (best: u64, counted: bool) {
	_, counted = util.thread_instructions()
	_, has_cpu := util.thread_cpu_ns()
	runs := 3 if counted else 9
	for i in 0 ..< runs {
		start, _ := util.thread_instructions()
		cpu_start, _ := util.thread_cpu_ns()
		tick := time.tick_now()
		plan, err := check.compile(&s.b.d)
		end, _ := util.thread_instructions()
		cpu_end, _ := util.thread_cpu_ns()
		cost := end - start if counted else (cpu_end - cpu_start if has_cpu else u64(time.tick_since(tick)))
		check.plan_destroy(&plan)
		testing.expectf(t, err.kind == .None, "compile failed: %v %q", err.kind, err.keyword, loc = loc)
		if i == 0 || cost < best { best = cost }
	}
	return
}

// Expects a compile of `make(n)` to cost under `GROWTH_LIMIT` times one of `make(n / 4)` (or `WALL_GROWTH_LIMIT` when
// hardware instruction counters are unavailable on virtualized CI hosts), so a compile that grows with the square of
// its schema (`16x`) fails, and expects the larger plan to give its two verdicts.
expect_compile_scales :: proc(t: ^testing.T, make: proc(n: int) -> Shape, n: int, loc := #caller_location) {
	small := make(n / 4)
	defer shape_destroy(&small)
	large := make(n)
	defer shape_destroy(&large)
	c_small, counted := compile_cost(t, &small, loc)
	c_large, _ := compile_cost(t, &large, loc)
	limit := u64(GROWTH_LIMIT if counted else WALL_GROWTH_LIMIT)
	testing.expectf(t, c_large < limit * max(c_small, 1000), "compile cost %d at %d and %d at %d", c_small, n / 4, c_large, n, loc = loc)
	if large.valid == "" { return }
	plan, err := check.compile(&large.b.d)
	defer check.plan_destroy(&plan)
	if err.kind != .None { return }
	expect_verdict(t, &plan, large.valid, true, loc = loc)
	expect_verdict(t, &plan, large.invalid, false, loc = loc)
}

GROWTH_LIMIT      :: 8
WALL_GROWTH_LIMIT :: 12

@(test)
test_compile_scales :: proc(t: ^testing.T) {
	util.deadline(t)

	Scale_Case :: struct {
		make: proc(n: int) -> Shape,
		n:    int,
	}
	for sc in ([?]Scale_Case{
		{shape_dependent_required, 16000},
		{shape_anchors, 600},
		{proc(n: int) -> Shape { return shape_ref_chain(n, 700) }, 700},
		{proc(n: int) -> Shape { return shape_ref_chain(700, n) }, 700},
		{shape_one_of_refs, 40},
		{proc(n: int) -> Shape { return shape_all_of_chain(n, inputs = false) }, 800},
		{proc(n: int) -> Shape { return shape_all_of_chain(n, clash = true, inputs = false) }, 2000},
		{shape_unevaluated_chain, 3000},
	}) {
		expect_compile_scales(t, sc.make, sc.n)
	}

	// Verifies that the merged `shape_all_of_chain` plan gives the exact same verdicts as unmerged evaluation.
	s := shape_all_of_chain(150)
	defer shape_destroy(&s)
	plan, err := check.compile(&s.b.d)
	defer check.plan_destroy(&plan)
	testing.expectf(t, err.kind == .None, "compile failed: %v %q", err.kind, err.keyword)
	if err.kind == .None {
		expect_verdict(t, &plan, s.valid, true)
		expect_verdict(t, &plan, s.invalid, false)
	}
}
