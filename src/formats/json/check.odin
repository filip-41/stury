// Streaming JSON, JSONC, and JSON5 schema validation over the format walk.
package json

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"

// Validates `src`, a JSON, JSONC, or JSON5 text of `spec`, against compiled schema `plan`
// by streaming tokens into `schema_check.Checker` without building a `tape.Document`.
// Constant `spec` links only that spec's walk.
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Json, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(hook.READ_STACK)
	switch spec {
	case .Json:
		return check_spec(src, plan, .Json, opts, sink, allocator)
	case .Jsonc:
		return check_spec(src, plan, .Jsonc, opts, sink, allocator)
	case .Json5:
		return check_spec(src, plan, .Json5, opts, sink, allocator)
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

@(private = "file")
check_spec :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	lax := opts.budget.steps != 0 || opts.budget.nodes != 0
	if opts.dups == .Refuse {
		return check_as(src, plan, S, true, true, opts, sink, allocator) if lax else check_as(src, plan, S, false, true, opts, sink, allocator)
	}
	when S == .Json {
		return check_as(src, plan, S, true, false, opts, sink, allocator) if lax else check_as(src, plan, S, false, false, opts, sink, allocator)
	} else {
		return check_as(src, plan, S, true, false, opts, sink, allocator)
	}
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, $LAX, $REFUSE: bool, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, seed = opts.seed}
	when REFUSE {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Refusing_Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.refusing_hook)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Refusing_Checker, walk)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.checker_hook)
		}
		build_last :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return build(src, S, opts, a)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_last)
	}
}
