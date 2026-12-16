package check

import "base:runtime"
import "stury:lib/core/tape"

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
	if spec > max(S) {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	read_opts := tape.Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, format = format_opts}
	doc, berr := build_fn(src, spec, read_opts, allocator)
	if berr != nil {
		_, is_ex := berr.(tape.Exceeded)
		_, is_oom := berr.(runtime.Allocator_Error)
		k := Error_Kind.Exceeded if is_ex else .No_Memory if is_oom else .Walk
		return {valid = false, err = {kind = k, walk_err = berr}, allocator = allocator}
	}
	defer tape.destroy(&doc)
	return check_document(&doc, plan, opts, sink, allocator)
}
