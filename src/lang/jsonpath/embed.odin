package jsonpath

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/query"

// `query.Embed_Provider` adapter for `~jsonpath(...)`.

embed_provider :: proc "contextless" () -> query.Embed_Provider {
	return {
		compile       = jp_embed_compile,
		destroy       = jp_embed_destroy,
		compose_plan  = jp_embed_compose_plan,
		static_paths  = jp_embed_static_paths,
		output_prefix = jp_embed_output_prefix,
		run           = jp_embed_run,
	}
}

@(private = "file")
jp_embed_compile :: proc(req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Compile_Error) {
	prog, cerr := compile(req.src, {max_depth = req.max_depth}, req.allocator)
	if cerr.kind != .None {
		return {}, cerr
	}
	return {handle = prog}, {}
}

@(private = "file")
jp_embed_destroy :: proc(handle: rawptr, _: runtime.Allocator) {
	destroy_program((^Program)(handle))
}

@(private = "file")
jp_embed_compose_plan :: proc(handle: rawptr, out_need: query.Source_Demand, _: []string, allocator: runtime.Allocator) -> (query.Plan, bool) {
	return compose_plan((^Program)(handle), out_need, allocator)
}

@(private = "file")
jp_embed_static_paths :: proc(handle: rawptr, allocator: runtime.Allocator) -> ([]query.Demand_Path, runtime.Allocator_Error) {
	return static_paths((^Program)(handle), allocator)
}

@(private = "file")
jp_embed_output_prefix :: proc(handle: rawptr, allocator: runtime.Allocator) -> ([]tape.Step, bool, runtime.Allocator_Error) {
	return output_prefix((^Program)(handle), allocator)
}

@(private = "file")
jp_embed_run :: proc(req: query.Embed_Run_Request, emit: query.Embed_Emit_Proc, emit_data: rawptr) -> query.Run_End {
	prog := (^Program)(req.handle)
	if prog == nil || req.h == nil {
		return .Failed
	}
	budget, bok := query.embed_step_budget(req.steps_remaining)
	if !bok {
		return .Exceeded
	}
	wrap := query.Embed_Emit_Limit{emit = emit, emit_data = emit_data, max_outputs = req.max_outputs}
	cb :: proc(data: rawptr, v: query.Value, _: string) -> bool {
		return query.embed_emit_limited((^query.Embed_Emit_Limit)(data), v)
	}
	return eval_with_steps(prog, req.h, req.input, cb, &wrap, {
		budget = budget,
		cancel = req.cancel,
	}, req.steps_remaining, req.allow_partial_output)
}
