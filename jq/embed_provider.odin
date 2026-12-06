package jq

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// `jq.embed_provider()` for invoking `~jq(...)` from `sql/` or nested `jq`.

embed_provider :: proc "contextless" () -> query.Embed_Provider {
	return {
		compile       = jq_embed_compile,
		destroy       = jq_embed_destroy,
		compose_plan  = jq_embed_compose_plan,
		static_paths  = jq_embed_static_paths,
		output_prefix = jq_embed_output_prefix,
		run           = jq_embed_run,
	}
}

@(private = "file")
jq_embed_compile :: proc(_: rawptr, req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Embed_Compile_Error) {
	prog, errs := compile(req.src, {
		max_depth       = req.max_depth,
		variables       = req.visible_vars,
		embed           = req.registry,
		embed_depth     = req.embed_depth,
		max_embed_depth = req.max_embed_depth,
	}, req.allocator)
	if len(errs) > 0 {
		msg, merr := strings.clone(errs[0].msg, req.allocator)
		off := errs[0].loc.start
		destroy_program(prog)
		if merr != nil {
			return {}, {kind = .Memory, offset = off, message = "out of memory"}
		}
		return {}, {
			kind          = .Syntax,
			offset        = off,
			message       = msg,
			message_owned = true,
			allocator     = req.allocator,
		}
	}
	// Report only globals actually referenced by this embedded jq filter.
	used := used_globals_of(prog, req.allocator)
	defer delete(used, req.allocator)
	rv_list := make([dynamic]string, 0, 4, req.allocator)
	ok_rv := false
	defer if !ok_rv {
		for s in rv_list { delete(s, req.allocator) }
		delete(rv_list)
	}
	for i := 2; i < len(prog.globals); i += 1 {
		if i < len(used) && used[i] {
			cl, clerr := strings.clone(prog.globals[i], req.allocator)
			if clerr != nil {
				destroy_program(prog)
				return {}, {kind = .Memory, message = "out of memory"}
			}
			if _, aerr := append(&rv_list, cl); aerr != nil {
				delete(cl, req.allocator)
				destroy_program(prog)
				return {}, {kind = .Memory, message = "out of memory"}
			}
		}
	}
	ok_rv = true
	return {
		handle          = prog,
		referenced_vars = rv_list[:],
		uses_where      = prog.uses_where,
		uses_facts      = prog.uses_facts,
	}, {}
}

@(private = "file")
jq_embed_destroy :: proc(_: rawptr, handle: rawptr, _: runtime.Allocator) {
	destroy_program((^Program)(handle))
}

@(private = "file")
jq_embed_compose_plan :: proc(_: rawptr, handle: rawptr, out_need: query.Source_Demand, ext_vars: []string, allocator: runtime.Allocator) -> (plan: query.Plan, ok: bool) {
	prog := (^Program)(handle)
	if prog == nil {
		return {}, false
	}
	a: Analyzer
	mem.dynamic_arena_init(&a.arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&a.arena)
	a.prog, a.scratch = prog, mem.dynamic_arena_allocator(&a.arena)
	a.active_fns = make([dynamic]^Func, 0, 16, a.scratch)
	a.memo = make([dynamic]Memo_Entry, 0, 32, a.scratch)

	init_ext_vars(&a, ext_vars)
	a.serial = collect_serial(prog, a.scratch)
	if len(a.ext_names) > 0 {
		collect_ext_reachable(&a)
	}

	init_out := need_from_source_demand(&a, out_need)
	root_need := demand_node(&a, prog.body, init_out, nil)

	plan = query.Plan{allocator = allocator}
	done := false
	defer if !done {
		query.destroy_plan(&plan)
	}
	plan.main = finalize_need(&a, root_need, allocator)
	finalize_ext_aux(&a, &plan, allocator)
	finalize_embed_summaries(&a, &plan, allocator)

	if card(a.serial) > 0 {
		why, werr := make([]string, card(a.serial), allocator)
		if werr != nil {
			return {}, false
		}
		wi := 0
		for flag in a.serial {
			why[wi] = SERIAL_NAMES[flag]
			wi += 1
		}
		plan.serial_why = why
	}

	// Inherit Hint 1 `Per_Element_Split` only for pure prefix iterations (`.items[]`) with no post-iteration
	// filter or transform (`each == nil`) so outer `Spine_Parallel` never bypasses inner jq transforms.
	root := prog.body
	for root != nil && root.kind == .Def {
		root = root.a
	}
	if root != nil {
		steps := make([dynamic]tape.Step, 0, 4, a.scratch)
		if each, _, sok := split_iterate_prefix(&a, root, &steps, nil, allocator); sok && each == nil {
			if prefix, perr := slice.clone(steps[:], allocator); perr == nil {
				plan.hints.split = {
					kind        = .Stream,
					prefix      = prefix,
					each_demand = finalize_need(&a, init_out, allocator),
					has_each    = true,
				}
			}
		}
	}

	done = true
	return plan, true
}

@(private = "file")
jq_embed_static_paths :: proc(_: rawptr, handle: rawptr, allocator: runtime.Allocator) -> ([]query.Demand_Path, runtime.Allocator_Error) {
	return static_paths((^Program)(handle), allocator)
}

// Extracts an exact deterministic output path prefix for chains like `.items[]`, `.a.b`, `.a | .b[0]`
// so `check --filter` validates downstream SQL/jq accesses against the schema. Iterative (zero native recursion).
@(private = "file")
jq_embed_output_prefix :: proc(_: rawptr, handle: rawptr, allocator: runtime.Allocator) -> (steps: []tape.Step, exact: bool, err: runtime.Allocator_Error) {
	prog := (^Program)(handle)
	if prog == nil || prog.body == nil {
		return nil, false, nil
	}
	root := prog.body
	for root != nil && root.kind == .Def {
		root = root.a
	}
	if root == nil {
		return nil, false, nil
	}
	out := make([dynamic]tape.Step, 0, 8, allocator) or_return
	ok := false
	defer if !ok {
		delete(out)
	}
	Work :: struct {
		n:    ^Node,
		emit: bool,
	}
	stack := make([dynamic]Work, 0, 16, allocator) or_return
	defer delete(stack)
	append(&stack, Work{n = root}) or_return
	for len(stack) > 0 {
		w := pop(&stack)
		n := w.n
		if n == nil {
			return nil, false, nil
		}
		if w.emit {
			#partial switch n.kind {
			case .Field:
				append(&out, tape.Name(n.name)) or_return
			case .Iterate:
				append(&out, tape.All{}) or_return
			case .Index:
				if n.b.kind == .Literal && n.b.value.kind == .String {
					append(&out, tape.Name(query.text_of(n.b.value))) or_return
				} else if idx, iok := literal_int(n.b); iok && idx >= -(1 << 30) && idx <= (1 << 30) {
					append(&out, tape.Index(int(idx))) or_return
				} else {
					return nil, false, nil
				}
			}
			continue
		}
		#partial switch n.kind {
		case .Identity:
		case .Pipe:
			append(&stack, Work{n = n.b}) or_return
			append(&stack, Work{n = n.a}) or_return
		case .Field, .Iterate:
			if .Opt in n.flags {
				return nil, false, nil
			}
			append(&stack, Work{n = n, emit = true}) or_return
			append(&stack, Work{n = n.a}) or_return
		case .Index:
			if .Opt in n.flags || n.b == nil {
				return nil, false, nil
			}
			append(&stack, Work{n = n, emit = true}) or_return
			append(&stack, Work{n = n.a}) or_return
		case .Call:
			// `select(...)` preserves the exact element path prefix.
			if n.builtin == nil || n.builtin.op != .Select {
				return nil, false, nil
			}
		case:
			return nil, false, nil
		}
	}
	ok = true
	return out[:], true, nil
}

@(private = "file")
jq_embed_run :: proc(_: rawptr, req: query.Embed_Run_Request, emit: query.Embed_Emit_Proc, emit_data: rawptr) -> query.Embed_End {
	prog := (^Program)(req.handle)
	if prog == nil || req.h == nil {
		return .Failed
	}
	h := req.h
	alloc := query.heap_allocator(h)

	// Map `req.vars` into `prog.globals` slots.
	globals, gerr := make([]query.Value, len(prog.globals), alloc)
	if gerr != nil {
		return .Exceeded
	}
	defer delete(globals, alloc)
	for g, i in prog.globals {
		globals[i] = query.NULL
		found_param := false
		for pv in req.vars {
			if !pv.is_aux && pv.name == g {
				globals[i] = pv.value
				found_param = true
				break
			}
		}
		if !found_param {
			for pv in req.vars {
				if pv.is_aux && pv.name == g {
					globals[i] = pv.value
					break
				}
			}
		}
	}

	// Bridge `Embed_Host` into `jq.Hooks`.
	hooks_val: Hooks
	hooks_ptr: ^Hooks
	if req.host != nil {
		hooks_val = {
			data       = req.host.data,
			debug      = req.host.debug,
			stderr     = req.host.stderr,
			now        = req.host.now,
			random     = req.host.random,
			parse_json = req.host.parse_json,
			embed_host = req.host,
		}
		hooks_ptr = &hooks_val
	}

	steps := 0
	if req.steps_remaining != nil {
		if req.steps_remaining^ == 0 {
			return .Exceeded
		}
		steps = int(min(req.steps_remaining^, u64(max(int))))
	}

	run: Run
	run_init(&run, prog, h, globals, Run_Options{
		hooks           = hooks_ptr,
		steps           = steps,
		cancel          = req.cancel,
		keep_origins    = req.keep_origins,
		embed_vars      = req.vars,
		embed_depth     = req.embed_depth,
		max_embed_depth = req.max_embed_depth,
	})
	run.m.allow_partial_output = req.allow_partial_output
	defer {
		if req.steps_remaining != nil {
			rem := u64(0)
			if run.m.steps > 0 {
				rem += u64(run.m.steps)
			}
			if run.m.steps_rem > 0 {
				rem += u64(run.m.steps_rem)
			}
			req.steps_remaining^ = rem
		}
		run_destroy(&run)
	}

	Wrap :: struct {
		emit:        query.Embed_Emit_Proc,
		emit_data:   rawptr,
		max_outputs: u64,
		emitted:     u64,
	}
	wrap := Wrap{emit = emit, emit_data = emit_data, max_outputs = req.max_outputs}
	out_cb :: proc(raw: rawptr, v: query.Value, _: ^query.Heap) -> bool {
		w := (^Wrap)(raw)
		if !w.emit(w.emit_data, v) {
			return false
		}
		w.emitted += 1
		if w.max_outputs > 0 && w.emitted >= w.max_outputs {
			return false
		}
		return true
	}

	end := run_value(&run, query.retain(req.input), out_cb, &wrap)
	switch end {
	case .Done:    return .Done
	case .Stopped: return .Stopped
	case .Tainted: return .Tainted
	case .Halted:
		if run.m.halt.code != 0 {
			if req.err_msg != nil {
				if run.m.halt.value.kind != .Absent && query.is_text(run.m.halt.value) && req.err_msg_owned != nil {
					if cl, cerr := strings.clone(query.text_of(run.m.halt.value), alloc); cerr == nil {
						req.err_msg^ = cl
						req.err_msg_owned^ = true
					}
				} else {
					req.err_msg^ = "embedded jq halted with non-zero error"
				}
			}
			return .Failed
		}
		return .Stopped
	case .Failed:
		if run.m.over || run.m.cancelled || h.err.kind == .Memory || h.err.kind == .Budget {
			query.clear_error(h)
			return .Exceeded
		}
		if req.err_msg != nil && req.err_msg_owned != nil {
			e := query.take_error(h)
			msg := error_message(h, &e, alloc)
			query.destroy_error(h, &e)
			if len(msg) > 0 {
				req.err_msg^ = msg
				req.err_msg_owned^ = true
			}
		} else {
			query.clear_error(h)
		}
		return .Failed
	}
	return .Done
}
