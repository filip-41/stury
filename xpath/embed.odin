package xpath

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// `query.Embed_Provider` adapter for `~xpath(...)` across jq and SQL.

embed_provider :: proc "contextless" () -> query.Embed_Provider {
	return {
		compile       = xp_embed_compile,
		destroy       = xp_embed_destroy,
		compose_plan  = xp_embed_compose_plan,
		static_paths  = xp_embed_static_paths,
		output_prefix = xp_embed_output_prefix,
		run           = xp_embed_run,
	}
}

@(private = "file")
collect_referenced_vars :: proc(prog: ^Program, alloc: runtime.Allocator) -> (out: []string, err: runtime.Allocator_Error) {
	names: [dynamic]string
	names.allocator = alloc
	defer delete(names)

	for e in prog.exprs {
		if e.kind != .Var_Ref || len(e.lit.prefix) > 0 || len(e.lit.str) == 0 {
			continue
		}
		dup := false
		for seen in names {
			if seen == e.lit.str {
				dup = true
				break
			}
		}
		if !dup {
			append(&names, e.lit.str) or_return
		}
	}
	if len(names) == 0 {
		return nil, nil
	}
	out = make([]string, len(names), alloc) or_return
	for name, i in names {
		cl, cerr := strings.clone(name, alloc)
		if cerr != nil {
			for j in 0 ..< i {
				delete(out[j], alloc)
			}
			delete(out, alloc)
			return nil, cerr
		}
		out[i] = cl
	}
	return out, nil
}

@(private = "file")
xp_embed_compile :: proc(_: rawptr, req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Embed_Compile_Error) {
	prog, cerr := compile(req.src, {max_depth = req.max_depth}, req.allocator)
	if cerr.kind != .None {
		ek: query.Embed_Error_Kind = .Syntax
		switch cerr.kind {
		case .None:
		case .Syntax:   ek = .Syntax
		case .Semantic: ek = .Semantic
		case .Depth:    ek = .Depth
		case .Memory:   ek = .Memory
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
	ref_vars, rerr := collect_referenced_vars(prog, req.allocator)
	if rerr != nil {
		destroy_program(prog)
		return {}, {kind = .Memory, message = "out of memory"}
	}
	return {
		handle          = prog,
		referenced_vars = ref_vars,
		uses_facts      = true,
	}, {}
}

@(private = "file")
xp_embed_destroy :: proc(_: rawptr, handle: rawptr, _: runtime.Allocator) {
	destroy_program((^Program)(handle))
}

@(private = "file")
xp_embed_compose_plan :: proc(_: rawptr, _: rawptr, _: query.Source_Demand, _: []string, allocator: runtime.Allocator) -> (query.Plan, bool) {
	return query.Plan{
		main      = query.whole_demand(facts = true, reason = .Whole_Op),
		allocator = allocator,
	}, true
}

@(private = "file")
xp_embed_static_paths :: proc(_: rawptr, _: rawptr, _: runtime.Allocator) -> ([]query.Demand_Path, runtime.Allocator_Error) {
	return nil, nil
}

@(private = "file")
xp_embed_output_prefix :: proc(_: rawptr, _: rawptr, _: runtime.Allocator) -> ([]tape.Step, bool, runtime.Allocator_Error) {
	return nil, false, nil
}

@(private = "file")
Xp_Emit_Wrap :: struct {
	emit:        query.Embed_Emit_Proc,
	emit_data:   rawptr,
	max_outputs: u64,
	emitted:     u64,
}

@(private = "file")
xp_embed_emit_cb :: proc(data: rawptr, v: query.Value) -> bool {
	w := (^Xp_Emit_Wrap)(data)
	if !w.emit(w.emit_data, v) {
		return false
	}
	w.emitted += 1
	if w.max_outputs > 0 && w.emitted >= w.max_outputs {
		return false
	}
	return true
}

@(private = "file")
xp_embed_run :: proc(_: rawptr, req: query.Embed_Run_Request, emit: query.Embed_Emit_Proc, emit_data: rawptr) -> query.Embed_End {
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
		mv, bd, bn, has_mat, oms := query.overlay_css_origin(h, req.input)
		if oms != .Ok {
			if h.err.kind == .Memory || h.err.kind == .Budget {
				return .Exceeded
			}
			if req.err_msg != nil {
				req.err_msg^ = "failed to materialize document overlay for ~xpath()"
				if req.err_msg_owned != nil {
					req.err_msg_owned^ = false
				}
			}
			return .Failed
		}
		if has_mat {
			mat_val = mv
		}
		if bd != nil && bn != tape.NO_NODE {
			d = bd
			start_node = bn
		}
	}

	if d == nil {
		if req.err_msg != nil {
			req.err_msg^ = "input cannot be queried with ~xpath(), as it is not a document node"
			if req.err_msg_owned != nil {
				req.err_msg_owned^ = false
			}
		}
		return .Failed
	}

	budget := tape.Budget{}
	if req.steps_remaining != nil {
		if req.steps_remaining^ == 0 {
			return .Exceeded
		}
		budget.steps = req.steps_remaining^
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

	wrap := Xp_Emit_Wrap {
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
	if end == .Failed && len(emsg) > 0 && req.err_msg != nil {
		req.err_msg^ = emsg
		if req.err_msg_owned != nil {
			req.err_msg_owned^ = false
		}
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
