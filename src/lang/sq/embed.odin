package sq

import "base:runtime"
import "core:strings"
import "stury:lib/query"

// `query.Embed_Provider` adapter for `~sq(...)` across jq and SQL.

embed_provider :: proc "contextless" (shadow_policy: Shadow_Policy = .Warn) -> query.Embed_Provider {
	return {
		compile      = sq_embed_compile,
		destroy      = sq_embed_destroy,
		compose_plan = sq_embed_compose_plan,
		static_paths = sq_embed_static_paths,
		run          = sq_embed_run,
		config       = u32(shadow_policy),
	}
}

@(private = "file")
sq_compile_error_kind :: proc(k: Compile_Error_Kind) -> query.Compile_Error_Kind {
	switch k {
	case .Syntax, .Lexical:                return .Syntax
	case .Depth:                           return .Depth
	case .Memory:                          return .Memory
	case .Scope, .Type, .Pattern, .Shape:  return .Semantic
	}
	return .Semantic
}

@(private = "file")
sq_embed_compile :: proc(req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Compile_Error) {
	shadow_policy := Shadow_Policy(req.provider_config) if req.provider_config <= u32(Shadow_Policy.Strict_Enforce) else .Warn
	prog, errs := compile(req.src, {max_depth = req.max_depth, shadow_policy = shadow_policy}, req.allocator)
	if len(errs) > 0 {
		first := errs[0]
		qerr := query.compile_error(sq_compile_error_kind(first.kind), first.offset, first.message, req.allocator)
		destroy_errors(errs, req.allocator)
		return {}, qerr
	}
	if prog == nil {
		return {}, query.compile_error(.Memory, 0, "out of memory", req.allocator)
	}
	if req.registry != nil && req.registry.warning_cb != nil {
		for w in prog.warnings {
			req.registry.warning_cb(req.registry.warning_data, .Sq, w.line, w.col, w.message)
		}
	}
	ref_list: [dynamic]string
	ref_list.allocator = req.allocator
	add_ref_var :: proc(list: ^[dynamic]string, name: string, alloc: runtime.Allocator) -> runtime.Allocator_Error {
		for prev in list^ {
			if prev == name { return nil }
		}
		cl, cerr := strings.clone(name, alloc)
		if cerr != nil { return cerr }
		if _, aerr := append(list, cl); aerr != nil {
			delete(cl, alloc)
			return aerr
		}
		return nil
	}
	ref_err: runtime.Allocator_Error
	for name in prog.referenced_args {
		ref_err = add_ref_var(&ref_list, name, req.allocator)
		if ref_err != nil { break }
	}
	if ref_err == nil {
		for name in prog.referenced_sources {
			ref_err = add_ref_var(&ref_list, name, req.allocator)
			if ref_err != nil { break }
		}
	}
	if ref_err == nil && (prog.args_whole_used || prog.sources_whole_used || (prog.uses_args && len(prog.referenced_args) == 0) || (prog.uses_sources && len(prog.referenced_sources) == 0)) {
		for name in req.visible_vars {
			ref_err = add_ref_var(&ref_list, name, req.allocator)
			if ref_err != nil { break }
		}
	}
	if ref_err != nil {
		for s in ref_list { delete(s, req.allocator) }
		delete(ref_list)
		destroy_program(prog)
		return {}, query.compile_error(.Memory, 0, "out of memory", req.allocator)
	}
	return {
		handle          = prog,
		referenced_vars = ref_list[:],
		uses_where      = false,
		uses_facts      = prog.uses_facts,
	}, {}
}

@(private = "file")
sq_embed_destroy :: proc(handle: rawptr, _: runtime.Allocator) {
	if handle != nil {
		destroy_program((^Program)(handle))
	}
}

@(private = "file")
sq_embed_compose_plan :: proc(handle: rawptr, out_need: query.Source_Demand, _: []string, allocator: runtime.Allocator) -> (plan: query.Plan, ok: bool) {
	prog := (^Program)(handle)
	if prog == nil {
		return {allocator = allocator}, false
	}
	return analyze_plan(prog, allocator, out_need), true
}

@(private = "file")
sq_embed_static_paths :: proc(handle: rawptr, allocator: runtime.Allocator) -> ([]query.Demand_Path, runtime.Allocator_Error) {
	prog := (^Program)(handle)
	if prog == nil {
		return nil, nil
	}
	plan := analyze_plan(prog, allocator)
	defer query.destroy_plan(&plan)
	if plan.main.mode != .Partial || len(plan.main.paths) == 0 {
		return nil, nil
	}
	return query.clone_demand_paths(plan.main.paths, allocator)
}

@(private = "file")
Sq_Embed_Emit :: struct {
	h:                    ^query.Heap,
	wrap:                 query.Embed_Emit_Limit,
	allow_partial_output: bool,
}

@(private = "file")
sq_embed_emit_cb :: proc(user: rawptr, v: query.Value) -> (keep_going: bool, status: query.Status) {
	se := (^Sq_Embed_Emit)(user)
	if !se.allow_partial_output && query.value_has_partial(v) {
		se.h.tainted = true
		query.release(se.h, v)
		return false, .Ok
	}
	if se.wrap.emit == nil {
		query.release(se.h, v)
		return true, .Ok
	}
	return query.embed_emit_limited(&se.wrap, v), .Ok
}

@(private = "file")
sq_embed_run :: proc(req: query.Embed_Run_Request, emit: query.Emit_Proc, emit_data: rawptr) -> query.Run_End {
	prog := (^Program)(req.handle)
	if prog == nil || req.h == nil {
		return .Failed
	}
	h := req.h
	budget, bok := query.embed_step_budget(req.steps_remaining)
	if !bok {
		return .Exceeded
	}
	sb := query.step_budget_init(budget.steps, req.cancel)
	defer query.embed_step_budget_finish(req.steps_remaining, &sb)

	non_aux_count := 0
	for v in req.vars {
		if !v.is_aux { non_aux_count += 1 }
	}
	sources: map[string]query.Value
	if prog.uses_sources && len(req.vars) > 0 {
		mm, merr := make(map[string]query.Value, len(req.vars), query.heap_allocator(h))
		if merr != nil { return .Exceeded }
		sources = mm
		// Expose non-aux bindings in `sources` too (e.g. `~sq("sources.owners"; {owners: .})` and captured `$vars`),
		// letting explicit aux sources take priority on name collisions.
		for v in req.vars {
			if !v.is_aux { sources[v.name] = v.value }
		}
		for v in req.vars {
			if v.is_aux { sources[v.name] = v.value }
		}
	}
	defer delete(sources)

	args_val: query.Value = query.ABSENT
	if prog.uses_args && non_aux_count > 0 {
		obj, ost := query.make_object(h, non_aux_count)
		if ost != .Ok {
			query.clear_error(h)
			return .Exceeded
		}
		put_ok := true
		for v in req.vars {
			if v.is_aux { continue }
			kv, kst := query.text_value(h, v.name)
			if kst != .Ok || query.object_put(h, &obj, kv, query.retain(v.value)) != .Ok {
				put_ok = false
				break
			}
		}
		if !put_ok {
			query.release(h, obj)
			query.clear_error(h)
			return .Exceeded
		}
		args_val = obj
	}
	defer if args_val.kind != .Absent { query.release(h, args_val) }

	se := Sq_Embed_Emit{
		h                    = h,
		wrap                 = query.Embed_Emit_Limit{emit = emit, emit_data = emit_data, max_outputs = req.max_outputs},
		allow_partial_output = req.allow_partial_output,
	}
	inputs_val := req.input if query.type_of(req.input) == .Array else query.ABSENT
	status := eval(prog, h, Eval_Options{
		input   = req.input,
		inputs  = inputs_val,
		args    = args_val,
		sources = sources,
		host    = req.host,
		steps   = &sb,
	}, sq_embed_emit_cb, &se)
	if h.tainted {
		query.clear_error(h)
		return .Tainted
	}
	if status == .Error {
		if req.cancel != nil && req.cancel^ != 0 {
			query.clear_error(h)
			return .Stopped
		}
		if h.err.kind == .Budget || h.err.kind == .Memory {
			query.clear_error(h)
			return .Exceeded
		}
		e := query.take_error(h)
		defer query.destroy_error(h, &e)
		if req.err_msg != nil {
			msg := query.error_summary(&e, "embedded sq query failed")
			prefixed: string
			cerr: runtime.Allocator_Error
			if strings.has_prefix(msg, "~sq: ") {
				prefixed, cerr = strings.clone(msg, query.heap_allocator(h))
			} else {
				prefixed, cerr = strings.concatenate({"~sq: ", msg}, query.heap_allocator(h))
			}
			if cerr == nil {
				req.err_msg^ = prefixed
				if req.err_msg_owned != nil { req.err_msg_owned^ = true }
			} else {
				req.err_msg^ = "~sq: embedded sq query failed"
				if req.err_msg_owned != nil { req.err_msg_owned^ = false }
			}
		}
		return .Failed
	}
	return .Done
}
