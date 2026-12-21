package check

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

@(private)
walk_error_kind :: proc "contextless" (err: tape.Error) -> Error_Kind {
	_, is_ex := err.(tape.Exceeded)
	_, is_oom := err.(runtime.Allocator_Error)
	return .Exceeded if is_ex else .No_Memory if is_oom else .Walk
}

@(private = "file")
build_budget_error :: proc "contextless" (rb: ^hook.Read_Budget, mem_budget: u64, err: tape.Error) -> tape.Error {
	return hook.memory_budget_error(&rb.main, err) if mem_budget > 0 else err
}

@(private = "file")
build_budget_prepare :: proc "contextless" (rb: ^hook.Read_Budget, read_opts: ^tape.Options, allocator: runtime.Allocator) -> runtime.Allocator {
	if read_opts.budget.memory == 0 { return allocator }
	main_alloc, scratch_alloc := hook.read_budget(rb, read_opts^, allocator)
	read_opts.budget.memory = 0
	read_opts.scratch = scratch_alloc
	return main_alloc
}

@(private = "file")
build_budget_remaining :: proc "contextless" (rb: ^hook.Read_Budget, rem_opts: ^Options) -> bool {
	if rem_opts.budget.memory == 0 { return true }
	left := hook.memory_budget_left(&rb.main)
	if left == 0 { return false }
	rem_opts.budget.memory = left
	return true
}

// Schema validation helper for formats whose `check` materializes a `tape.Document` via `build_fn`
// (such as Arrow, Parquet, and spreadsheets).
@(require_results)
check_via_build :: proc(
	src: []u8,
	plan: ^Plan,
	spec: $S,
	opts: Options,
	sink: ^Sink,
	allocator: runtime.Allocator,
	$build_fn: proc(src: []u8, spec: S, read_opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error),
	format_opts: tape.Format_Options = nil,
) -> Result {
	if spec < min(S) || spec > max(S) {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	if plan == nil || len(plan.records) == 0 {
		return {valid = false, err = {kind = .Bad_Option, keyword = "plan"}}
	}
	rb: hook.Read_Budget
	read_opts := tape.Options{dups = opts.dups, seed = opts.seed, budget = opts.budget, scratch = opts.scratch, format = format_opts}
	rem_opts := opts
	main_alloc := build_budget_prepare(&rb, &read_opts, allocator)
	doc, berr := build_fn(src, spec, read_opts, main_alloc)
	if berr != nil {
		berr = build_budget_error(&rb, opts.budget.memory, berr)
		return {valid = false, err = {kind = walk_error_kind(berr), walk_err = berr}, allocator = allocator}
	}
	defer tape.destroy(&doc)
	if !build_budget_remaining(&rb, &rem_opts) {
		return {valid = false, err = {kind = .Exceeded, walk_err = tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}}, allocator = allocator}
	}
	return check_document(&doc, plan, rem_opts, sink, allocator)
}
