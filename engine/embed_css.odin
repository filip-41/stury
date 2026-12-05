package engine

import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import "stury:lib/query"

// `query.Embed_Provider` adapter for `~css(...)` cross-language invocation over XML/HTML documents.
// Lives in `engine/` (Layer 5) so `jq/`, `sql/`, and `jsonpath/` stay decoupled from markup hooks.

css_embed_provider :: proc "contextless" () -> query.Embed_Provider {
	return {
		compile       = css_embed_compile,
		destroy       = css_embed_destroy,
		compose_plan  = css_embed_compose_plan,
		static_paths  = css_embed_static_paths,
		output_prefix = css_embed_output_prefix,
		run           = css_embed_run,
	}
}

@(private = "file")
css_embed_compile :: proc(_: rawptr, req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Embed_Compile_Error) {
	sel, cerr := css.compile(req.src, req.allocator)
	if cerr != nil {
		if f, is_fault := cerr.(tape.Fault); is_fault {
			off_buf: [24]u8
			off_str := strconv.write_int(off_buf[:], i64(f.at), 10)
			msg, merr := strings.concatenate({"invalid CSS selector at offset ", off_str, ": ", tape.fault_rule(f).message}, req.allocator)
			if merr != nil {
				return {}, {kind = .Memory, offset = int(f.at), message = "out of memory compiling CSS selector"}
			}
			return {}, {
				kind          = .Syntax,
				offset        = int(f.at),
				message       = msg,
				message_owned = true,
				allocator     = req.allocator,
			}
		}
		return {}, {kind = .Memory, message = "out of memory compiling CSS selector"}
	}
	box, aerr := new(css.Selector, req.allocator)
	if aerr != nil {
		css.destroy(&sel)
		return {}, {kind = .Memory, message = "out of memory"}
	}
	box^ = sel
	return {
		handle     = box,
		uses_facts = true,
	}, {}
}

@(private = "file")
css_embed_destroy :: proc(_: rawptr, handle: rawptr, allocator: runtime.Allocator) {
	if handle == nil {
		return
	}
	sel := (^css.Selector)(handle)
	css.destroy(sel)
	free(sel, allocator)
}

@(private = "file")
css_embed_compose_plan :: proc(_: rawptr, _: rawptr, _: query.Source_Demand, _: []string, allocator: runtime.Allocator) -> (query.Plan, bool) {
	return query.Plan{
		main      = query.whole_demand(facts = true, reason = .Whole_Op),
		allocator = allocator,
	}, true
}

@(private = "file")
css_embed_static_paths :: proc(_: rawptr, _: rawptr, _: runtime.Allocator) -> ([]query.Demand_Path, runtime.Allocator_Error) {
	return nil, nil
}

@(private = "file")
css_embed_output_prefix :: proc(_: rawptr, _: rawptr, _: runtime.Allocator) -> ([]tape.Step, bool, runtime.Allocator_Error) {
	return nil, false, nil
}

@(private = "file")
css_embed_run :: proc(_: rawptr, req: query.Embed_Run_Request, emit: query.Embed_Emit_Proc, emit_data: rawptr) -> query.Embed_End {
	sel := (^css.Selector)(req.handle)
	if sel == nil || req.h == nil {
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

	opts: css.Options
	is_markup := false
	if d != nil {
		opts, is_markup = markup_hook(nil, &d.doc)
	}
	if !is_markup {
		if req.err_msg != nil {
			req.err_msg^ = "input cannot be selected with ~css(), as it is not an xml or html markup element"
			if req.err_msg_owned != nil {
				req.err_msg_owned^ = false
			}
		}
		return .Failed
	}
	if req.cancel != nil {
		opts.cancel = req.cancel
	}
	opts.no_paths = true

	found, serr := css.select(&d.doc, start_node, sel, opts, query.heap_allocator(h))
	if serr != nil {
		#partial switch _ in serr {
		case tape.Exceeded:
			return .Exceeded
		case runtime.Allocator_Error:
			_ = query.fail(h, .Memory, .None)
			return .Exceeded
		}
		return .Failed
	}
	defer css.destroy_found(&found)

	if found.partial {
		h.tainted = true
		return .Tainted
	}
	emitted: u64
	for match in found.matches {
		if req.steps_remaining != nil {
			if req.steps_remaining^ == 0 {
				return .Exceeded
			}
			req.steps_remaining^ -= 1
		}
		v, st := query.node_at(h, d, match.value)
		if st != .Ok {
			return .Exceeded if h.err.kind == .Memory || h.err.kind == .Budget else .Failed
		}
		if !emit(emit_data, v) {
			return .Stopped
		}
		emitted += 1
		if req.max_outputs > 0 && emitted >= req.max_outputs {
			return .Stopped
		}
	}
	return .Done
}
