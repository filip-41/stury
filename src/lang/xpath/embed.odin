package xpath

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/query"

// `query.Embed_Provider` adapter for `~xpath(...)` across jq and SQL.

embed_provider :: proc "contextless" () -> query.Embed_Provider {
	return {
		compile      = xp_embed_compile,
		destroy      = xp_embed_destroy,
		compose_plan = xp_embed_compose_plan,
		run          = xp_embed_run,
	}
}

@(private = "file")
set_static_err :: proc "contextless" (req: query.Embed_Run_Request, msg: string) {
	if req.err_msg != nil {
		req.err_msg^ = msg
		if req.err_msg_owned != nil {
			req.err_msg_owned^ = false
		}
	}
}

@(private = "file")
collect_referenced_vars :: proc(prog: ^Program, alloc: runtime.Allocator) -> (out: []string, err: query.Compile_Error) {
	names: [dynamic]string
	names.allocator = alloc
	defer delete(names)

	seen := make(map[string]struct{}, alloc)
	defer delete(seen)

	for e in prog.exprs {
		if e.kind != .Var_Ref {
			continue
		}
		if len(e.lit.prefix) > 0 {
			return nil, {kind = .Semantic, message = "namespaced XPath variables are not supported in embedded queries"}
		}
		if len(e.lit.str) == 0 {
			continue
		}
		if _, dup := seen[e.lit.str]; dup {
			continue
		}
		if rerr := reserve(&seen, len(seen) + 1); rerr != nil {
			return nil, {kind = .Memory, message = "out of memory"}
		}
		seen[e.lit.str] = {}
		if _, aerr := append(&names, e.lit.str); aerr != nil {
			return nil, {kind = .Memory, message = "out of memory"}
		}
	}
	cloned, cerr := query.clone_strings(names[:], alloc)
	if cerr != nil {
		return nil, {kind = .Memory, message = "out of memory"}
	}
	return cloned, {}
}

@(private = "file")
xp_embed_compile :: proc(req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Compile_Error) {
	prog, cerr := compile(req.src, {max_depth = req.max_depth}, req.allocator)
	if cerr.kind != .None {
		return {}, cerr
	}
	for step in prog.steps {
		if len(step.prefix) == 0 || step.prefix == "xml" {
			continue
		}
		bound := false
		for b in prog.namespaces {
			if b.prefix == step.prefix { bound = true; break }
		}
		if !bound {
			destroy_program(prog)
			return {}, {kind = .Semantic, message = "unbound XPath namespace prefix"}
		}
	}
	ref_vars, rerr := collect_referenced_vars(prog, req.allocator)
	if rerr.kind != .None {
		destroy_program(prog)
		return {}, rerr
	}
	return {
		handle          = prog,
		referenced_vars = ref_vars,
		uses_facts      = true,
	}, {}
}

@(private = "file")
xp_embed_destroy :: proc(handle: rawptr, _: runtime.Allocator) {
	destroy_program((^Program)(handle))
}

@(private = "file")
xp_embed_compose_plan :: proc(_: rawptr, _: query.Source_Demand, _: []string, allocator: runtime.Allocator) -> (query.Plan, bool) {
	return query.Plan{
		main      = query.whole_demand(facts = true, reason = .Whole_Op),
		allocator = allocator,
	}, true
}

@(private = "file")
xp_embed_emit_cb :: proc(data: rawptr, v: query.Value) -> bool {
	return query.embed_emit_limited((^query.Embed_Emit_Limit)(data), v)
}

@(private = "file")
xp_embed_run :: proc(req: query.Embed_Run_Request, emit: query.Emit_Proc, emit_data: rawptr) -> query.Run_End {
	prog := (^Program)(req.handle)
	if prog == nil || req.h == nil {
		return .Failed
	}
	h := req.h
	d: ^query.Doc_Block
	start_node: tape.Node_Index
	mat_val := query.ABSENT
	defer query.release(h, mat_val)

	if req.input.kind == .Node {
		d = (^query.Doc_Block)(req.input.p)
		start_node = tape.Node_Index(req.input.n)
	} else if req.input.kind == .Overlay {
		mv, bd, bn, oms := query.overlay_doc_origin(h, req.input)
		if oms != .Ok {
			if h.err.kind == .Memory || h.err.kind == .Budget {
				return .Exceeded
			}
			set_static_err(req, "failed to materialize document overlay for ~xpath()")
			return .Failed
		}
		mat_val = mv
		if bd != nil && bn != tape.NO_NODE {
			d = bd
			start_node = bn
		}
	}

	if d == nil {
		set_static_err(req, "input cannot be queried with ~xpath(), as it is not a document node")
		return .Failed
	}

	budget, bok := query.embed_step_budget(req.steps_remaining)
	if !bok {
		return .Exceeded
	}

	vbinds: [dynamic]Var_Binding
	vbinds.allocator = query.heap_allocator(h)
	defer delete(vbinds)
	for v in req.vars {
		if v.is_aux { continue }
		if _, aerr := append(&vbinds, Var_Binding{name = v.name, value = v.value}); aerr != nil {
			_ = query.fail(h, .Memory, .None)
			return .Exceeded
		}
	}

	wrap := query.Embed_Emit_Limit {
		emit        = emit,
		emit_data   = emit_data,
		max_outputs = req.max_outputs,
	}

	end, emsg, steps_used := eval_with_steps(prog, h, &d.doc, d, start_node, xp_embed_emit_cb, &wrap, {
		vars   = vbinds[:],
		budget = budget,
		cancel = req.cancel,
	})
	if req.steps_remaining != nil {
		if steps_used >= req.steps_remaining^ {
			req.steps_remaining^ = 0
		} else {
			req.steps_remaining^ -= steps_used
		}
	}
	if end == .Failed && len(emsg) > 0 {
		set_static_err(req, emsg)
	}
	return end
}
