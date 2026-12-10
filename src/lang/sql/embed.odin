package sql

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// `query.Embed_Provider` adapter for `~sql(...)`.

embed_provider :: proc "contextless" () -> query.Embed_Provider {
	return {
		compile       = sql_embed_compile,
		destroy       = sql_embed_destroy,
		compose_plan  = sql_embed_compose_plan,
		static_paths  = sql_embed_static_paths,
		output_prefix = sql_embed_output_prefix,
		run           = sql_embed_run,
	}
}

@(private = "file")
sql_embed_compile :: proc(_: rawptr, req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Embed_Compile_Error) {
	prog, cerr := compile(req.src, {
		max_depth       = req.max_depth,
		aux_names       = req.aux_names,
		visible_vars    = req.visible_vars,
		embed           = req.registry,
		embed_depth     = req.embed_depth,
		max_embed_depth = req.max_embed_depth,
		strict_from     = true,
		dynamic_aux     = req.has_dynamic_aux,
	}, req.allocator)
	if cerr.kind != .None {
		defer destroy_compile_error(&cerr)
		ek: query.Embed_Error_Kind = .Syntax
		switch cerr.kind {
		case .None:
		case .Syntax:   ek = .Syntax
		case .Semantic: ek = .Semantic
		case .Depth:    ek = .Depth
		case .Memory:   ek = .Memory
		}
		if cerr.message_owned && cerr.allocator == req.allocator {
			msg := cerr.message
			cerr.message_owned = false
			return {}, {
				kind          = ek,
				offset        = cerr.offset,
				message       = msg,
				message_owned = true,
				allocator     = req.allocator,
			}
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

	ref_vars: []string
	if len(prog.referenced_vars) > 0 {
		rv, rerr := make([]string, len(prog.referenced_vars), req.allocator)
		if rerr != nil {
			destroy_program(prog)
			return {}, {kind = .Memory, message = "out of memory"}
		}
		for v, i in prog.referenced_vars {
			cl, clerr := strings.clone(v, req.allocator)
			if clerr != nil {
				for j in 0 ..< i { delete(rv[j], req.allocator) }
				delete(rv, req.allocator)
				destroy_program(prog)
				return {}, {kind = .Memory, message = "out of memory"}
			}
			rv[i] = cl
		}
		ref_vars = rv
	}
	return {
		handle          = prog,
		referenced_vars = ref_vars,
		uses_where      = prog.uses_where,
		uses_facts      = prog.uses_facts,
	}, {}
}

@(private = "file")
sql_embed_destroy :: proc(_: rawptr, handle: rawptr, _: runtime.Allocator) {
	destroy_program((^Program)(handle))
}

@(private = "file")
sql_embed_compose_plan :: proc(_: rawptr, handle: rawptr, out_need: query.Source_Demand, _: []string, allocator: runtime.Allocator) -> (query.Plan, bool) {
	return compose_sql_plan((^Program)(handle), out_need, allocator)
}

@(private = "file")
sql_embed_static_paths :: proc(_: rawptr, handle: rawptr, allocator: runtime.Allocator) -> ([]query.Demand_Path, runtime.Allocator_Error) {
	return static_paths((^Program)(handle), allocator, include_single_aux = false)
}

@(private = "file")
sql_embed_output_prefix :: proc(_: rawptr, _: rawptr, _: runtime.Allocator) -> ([]tape.Step, bool, runtime.Allocator_Error) {
	// SQL projects new row objects rather than addressing unmodified sub-nodes of the input.
	return nil, false, nil
}

@(private = "file")
sql_embed_run :: proc(_: rawptr, req: query.Embed_Run_Request, emit: query.Embed_Emit_Proc, emit_data: rawptr) -> query.Embed_End {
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
	opts := Eval_Options{
		budget          = budget,
		cancel          = req.cancel,
		params          = req.vars,
		embed_host      = req.host,
		embed_depth     = req.embed_depth,
		max_embed_depth = req.max_embed_depth,
		keep_origins    = req.keep_origins,
		max_outputs     = req.max_outputs,
	}

	run: Run
	init_end := run_init(&run, prog, req.h, nil, opts)
	defer {
		if req.steps_remaining != nil {
			rem, limited := run_steps_remaining(&run)
			if limited {
				req.steps_remaining^ = rem
			}
		}
		run_destroy(&run)
	}
	if init_end != .Done {
		return map_run_end_to_embed(&run, init_end, req)
	}
	feed_end := run_doc(&run, req.input, is_framed_row = false, emit = emit, data = emit_data)
	if feed_end != .Done {
		if feed_end == .Stopped && run.limit_reached {
			return .Done
		}
		return map_run_end_to_embed(&run, feed_end, req)
	}
	fin_end := run_finish(&run, emit, emit_data)
	if fin_end == .Stopped && run.limit_reached {
		return .Done
	}
	return map_run_end_to_embed(&run, fin_end, req)
}

@(private = "file")
map_run_end_to_embed :: proc(run: ^Run, end: Run_End, req: query.Embed_Run_Request) -> query.Embed_End {
	switch end {
	case .Done:     return .Done
	case .Stopped:  return .Stopped
	case .Tainted:  return .Tainted
	case .Exceeded:
		if req.err_msg != nil && req.err_msg_owned != nil {
			msg := run_error_message(run)
			if msg != "" {
				if cl, err := strings.clone(msg, query.heap_allocator(req.h)); err == nil {
					req.err_msg^ = cl
					req.err_msg_owned^ = true
				}
			}
		}
		return .Exceeded
	case .Failed:
		if req.err_msg != nil && req.err_msg_owned != nil {
			msg := run_error_message(run)
			if msg != "" {
				if cl, err := strings.clone(msg, query.heap_allocator(req.h)); err == nil {
					req.err_msg^ = cl
					req.err_msg_owned^ = true
				}
			}
		}
		return .Failed
	}
	return .Done
}
