package jsonpath

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// `query.Embed_Provider` adapter for `~jsonpath(...)` cross-language invocation.
// Pure RFC 9535: zero syntax extensions to JSONPath and zero cross-imports of `jq/`, `sql/`, or `engine/`.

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
jp_embed_compile :: proc(_: rawptr, req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Embed_Compile_Error) {
	prog, cerr := compile(req.src, {max_depth = req.max_depth}, req.allocator)
	if cerr.kind != .None {
		ek: query.Embed_Error_Kind = .Syntax
		switch cerr.kind {
		case .None:
		case .Syntax: ek = .Syntax
		case .Type:   ek = .Semantic
		case .Depth:  ek = .Depth
		case .Memory: ek = .Memory
		}
		msg, merr := strings.clone(cerr.message, req.allocator)
		if merr != nil {
			return {}, {kind = .Memory, offset = cerr.offset, message = "out of memory"}
		}
		return {}, {
			kind          = ek,
			offset        = cerr.offset,
			message       = msg,
			message_owned = true,
			allocator     = req.allocator,
		}
	}
	return {handle = prog}, {}
}

@(private = "file")
jp_embed_destroy :: proc(_: rawptr, handle: rawptr, _: runtime.Allocator) {
	destroy_program((^Program)(handle))
}

@(private = "file")
jp_embed_compose_plan :: proc(_: rawptr, handle: rawptr, out_need: query.Source_Demand, _: []string, allocator: runtime.Allocator) -> (query.Plan, bool) {
	return compose_plan((^Program)(handle), out_need, allocator)
}

@(private = "file")
jp_embed_static_paths :: proc(_: rawptr, handle: rawptr, allocator: runtime.Allocator) -> ([]query.Demand_Path, runtime.Allocator_Error) {
	return static_paths((^Program)(handle), allocator)
}

@(private = "file")
jp_embed_output_prefix :: proc(_: rawptr, handle: rawptr, allocator: runtime.Allocator) -> ([]tape.Step, bool, runtime.Allocator_Error) {
	return output_prefix((^Program)(handle), allocator)
}

@(private = "file")
jp_embed_run :: proc(_: rawptr, req: query.Embed_Run_Request, emit: query.Embed_Emit_Proc, emit_data: rawptr) -> query.Embed_End {
	prog := (^Program)(req.handle)
	if prog == nil || req.h == nil {
		return .Failed
	}
	budget := tape.Budget{}
	if req.steps_remaining != nil {
		if req.steps_remaining^ == 0 {
			return .Exceeded
		}
		budget.steps = req.steps_remaining^
	}

	Wrap :: struct {
		h:               ^query.Heap,
		emit:            query.Embed_Emit_Proc,
		emit_data:       rawptr,
		max_outputs:     u64,
		emitted:         u64,
		steps_remaining: ^u64,
		exceeded:        bool,
	}
	wrap := Wrap{
		h               = req.h,
		emit            = emit,
		emit_data       = emit_data,
		max_outputs     = req.max_outputs,
		steps_remaining = req.steps_remaining,
	}
	cb :: proc(data: rawptr, v: query.Value, _: string) -> bool {
		w := (^Wrap)(data)
		if w.steps_remaining != nil {
			if w.steps_remaining^ == 0 {
				query.release(w.h, v)
				w.exceeded = true
				return false
			}
			w.steps_remaining^ -= 1
		}
		if !w.emit(w.emit_data, v) {
			return false
		}
		w.emitted += 1
		if w.max_outputs > 0 && w.emitted >= w.max_outputs {
			return false
		}
		return true
	}

	end := eval(prog, req.h, req.input, cb, &wrap, {budget = budget, cancel = req.cancel})
	if wrap.exceeded {
		return .Exceeded
	}
	switch end {
	case .Done:     return .Done
	case .Stopped:  return .Stopped
	case .Tainted:  return .Tainted
	case .Exceeded: return .Exceeded
	case .Failed:   return .Failed
	}
	return .Done
}
