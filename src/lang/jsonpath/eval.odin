package jsonpath

import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// Explicit-stack RFC 9535 evaluator, `Run`, and frame lifecycle.

Eval_Options :: struct {
	want_paths: bool,        // compute RFC 9535 §2.7 normalized paths lazily when true
	budget:     tape.Budget, // steps (0 = unlimited), depth (0 = tape.DEFAULT_DEPTH)
	cancel:     ^u32,        // optional external cancellation flag; non-zero aborts with .Exceeded
}

// Output callback. Receives an owned `value` and a borrowed `norm_path`. Return false to stop early.
Emit_Proc :: #type proc(data: rawptr, value: query.Value, norm_path: string) -> bool

// Reusable execution state for running a compiled `^Program` across one or more inputs.
Run :: struct {
	prog:                 ^Program,
	h:                    ^query.Heap,
	opts:                 Eval_Options,
	allow_partial_output: bool, // caller enforces `!value_has_partial` on its own final outputs
	frames:               [dynamic]Eval_Frame,
	path_segs:            [dynamic]Path_Seg,
	path_buf:             strings.Builder,
	re_cache:             query.Regex_Cache,
}

run_init :: proc(run: ^Run, prog: ^Program, h: ^query.Heap, opts := Eval_Options{}) {
	alloc := query.heap_allocator(h)
	run^ = {prog = prog, h = h, opts = opts}
	run.frames.allocator = alloc
	needs_vm := prog.fast_shape == .General || opts.budget.steps > 0 || opts.cancel != nil
	if needs_vm {
		_ = reserve(&run.frames, 16)
	}
	if opts.want_paths {
		run.path_segs.allocator = alloc
		if needs_vm {
			_ = reserve(&run.path_segs, 16)
		}
		run.path_buf.buf.allocator = alloc
		_ = reserve(&run.path_buf.buf, 64)
	}
}

run_destroy :: proc(run: ^Run) {
	if run.h != nil {
		cleanup_eval_state(run)
		delete(run.frames)
		delete(run.path_segs)
		strings.builder_destroy(&run.path_buf)
		query.regex_cache_destroy(&run.re_cache)
	}
	run^ = {}
}

eval :: proc(prog: ^Program, h: ^query.Heap, root: query.Value, emit: Emit_Proc, data: rawptr, opts := Eval_Options{}) -> query.Run_End {
	return eval_with_steps(prog, h, root, emit, data, opts, nil)
}

@(private)
eval_with_steps :: proc(prog: ^Program, h: ^query.Heap, root: query.Value, emit: Emit_Proc, data: rawptr, opts: Eval_Options, steps_rem: ^u64, allow_partial_output := false) -> query.Run_End {
	run: Run
	run_init(&run, prog, h, opts)
	run.allow_partial_output = allow_partial_output
	defer run_destroy(&run)
	return run_value_inner(&run, root, emit, data, steps_rem)
}

run_value :: proc(run: ^Run, root: query.Value, emit: Emit_Proc, data: rawptr) -> query.Run_End {
	return run_value_inner(run, root, emit, data, nil)
}

// Evaluates the per-element suffix (and optional filter predicate) of a split-eligible JSONPath program
// (`prog.plan.hints.split.kind == .Stream`) directly against one array element `elem`, with zero program cloning.
run_each :: proc(run: ^Run, elem: query.Value, emit: Emit_Proc, data: rawptr) -> query.Run_End {
	if run.opts.want_paths {
		return .Failed
	}
	h := run.h
	if h.tainted {
		return .Tainted
	}
	if run.prog.plan.hints.split.kind != .Stream {
		return .Failed
	}
	segs := run.prog.root.segments
	split_idx := len(run.prog.plan.hints.split.prefix)
	if split_idx >= len(segs) || len(segs[split_idx].selectors) != 1 {
		return .Failed
	}
	sel := segs[split_idx].selectors[0]
	pred := sel.filter if sel.kind == .Filter else nil
	rest := segs[split_idx + 1:]

	steps := query.step_budget_init(run.opts.budget.steps, run.opts.cancel)
	if !steps.active {
		if pred != nil {
			if !is_simple_bool_expr(pred) {
				return run_vm_frames(run, elem, pred, rest, emit, data, steps, nil)
			}
			m := Machine{run = run, h = h, root = elem}
			hit, ok := eval_simple_bool(&m, pred, elem)
			if !ok {
				return m.end
			}
			if !hit {
				return .Done
			}
		}
		if len(rest) == 0 {
			return fast_emit(h, query.retain(elem), "", emit, data, run.allow_partial_output)
		}
		if run.prog.fast_shape == .Wildcard_Chain || run.prog.fast_shape == .Filter_Chain {
			val, found, end := eval_static_chain(h, elem, rest, false, nil, false)
			if end != .Done || !found {
				return end
			}
			return fast_emit(h, val, "", emit, data, run.allow_partial_output)
		}
		return run_vm_frames(run, elem, nil, rest, emit, data, steps, nil)
	}
	return run_vm_frames(run, elem, pred, rest, emit, data, steps, nil)
}

@(private = "file")
run_value_inner :: proc(run: ^Run, root: query.Value, emit: Emit_Proc, data: rawptr, steps_rem: ^u64) -> query.Run_End {
	h := run.h
	if h.tainted {
		return .Tainted
	}
	steps := query.step_budget_init(run.opts.budget.steps, run.opts.cancel)
	if !steps.active && run.prog.fast_shape != .General {
		if end, handled := run_fast_path(run, root, emit, data); handled {
			return end
		}
	}
	return run_vm_frames(run, root, nil, run.prog.root.segments, emit, data, steps, steps_rem)
}

@(private = "file")
run_vm_frames :: proc(
	run: ^Run,
	root: query.Value,
	pred: ^Expr,
	segs: []Segment,
	emit: Emit_Proc,
	data: rawptr,
	steps: query.Step_Budget,
	steps_rem: ^u64,
) -> query.Run_End {
	h := run.h
	defer cleanup_eval_state(run)

	m := Machine {
		run        = run,
		h          = h,
		root       = root,
		emit       = emit,
		emit_data  = data,
		want_paths = run.opts.want_paths,
		max_frames = max_eval_frames(run),
		steps      = steps,
	}
	defer {
		if steps_rem != nil {
			if rem, limited := query.step_budget_remaining(&m.steps); limited {
				steps_rem^ = rem
			}
		}
		query.release(h, m.res_val)
	}

	step_loop :: proc(m: ^Machine) -> (end: query.Run_End, ok: bool) {
		run := m.run
		h := m.h
		for len(run.frames) > 0 {
			if h.tainted {
				return .Tainted, false
			}
			if query.step_budget_take(&m.steps) != .Ok {
				return .Exceeded, false
			}
			f := &run.frames[len(run.frames) - 1]
			switch f.kind {
			case .Seg_Step: step_seg(m, f)
			case .Descend:  step_descend(m, f)
			case .Expr:     step_expr(m, f)
			}
			if m.abort {
				return m.end, false
			}
		}
		if h.tainted {
			return .Tainted, false
		}
		return .Done, true
	}

	if pred != nil {
		if !push_eval_frame(&m, {kind = .Expr, expr = pred, current = query.retain(root), dest = .Exists}) {
			return m.end
		}
		if end, ok := step_loop(&m); !ok {
			return end
		}
		if !m.res_bool {
			return .Done
		}
	}

	if len(segs) == 0 && !m.want_paths && !m.steps.active {
		return fast_emit(h, query.retain(root), "", emit, data, run.allow_partial_output)
	}

	if !push_eval_frame(&m, {kind = .Seg_Step, segs = segs, val = query.retain(root), dest = .Emit}) {
		return m.end
	}
	if end, ok := step_loop(&m); !ok {
		return end
	}
	return .Done
}

@(private)
max_eval_frames :: #force_inline proc "contextless" (run: ^Run) -> int {
	raw_depth := u64(run.opts.budget.depth) if run.opts.budget.depth > 0 else u64(query.depth_limit(run.h))
	return max(int(min(raw_depth, u64(1_000_000))) * 4, 4)
}

// ---- Explicit-stack VM

@(private)
Eval_Frame_Kind :: enum u8 {
	Seg_Step,
	Descend,
	Expr,
}

@(private)
Query_Dest :: enum u8 {
	Emit,
	Exists,
	Count,
	Value,
}

@(private)
Eval_Frame :: struct {
	kind:           Eval_Frame_Kind,
	stage:          u8,
	dest:           Query_Dest,
	cursor_open:    bool,
	pending_is_obj: bool,
	is_desc_inner:  bool,
	sub_bool:       bool,
	owner_idx:      int,
	path_mark:      int,
	segs:           []Segment,
	seg_idx:        int,
	sel_idx:        int,
	val:            query.Value,
	cursor:         query.Cursor,
	cursor_idx:     i64,
	slice_i:        i64,
	slice_bound:    i64,
	slice_step:     i64,
	pending_child:  query.Value,
	pending_key:    query.Value,
	pending_idx:    i64,
	expr:           ^Expr,
	current:        query.Value,
	saved_val:      query.Value,
	sub_count:      i64,
	sub_val:        query.Value,
}

@(private)
Machine :: struct {
	run:        ^Run,
	h:          ^query.Heap,
	root:       query.Value,
	emit:       Emit_Proc,
	emit_data:  rawptr,
	max_frames: int,
	steps:      query.Step_Budget,
	res_val:    query.Value,
	want_paths: bool,
	res_bool:   bool,
	abort:      bool,
	end:        query.Run_End,
}

@(private)
abort_run :: proc(m: ^Machine, end: query.Run_End) {
	m.abort, m.end = true, end
}

@(private = "file")
drop_frame :: proc(h: ^query.Heap, f: ^Eval_Frame) {
	if f.cursor_open {
		query.cursor_close(&f.cursor)
	}
	switch f.kind {
	case .Seg_Step:
		query.release(h, f.val)
		query.release(h, f.pending_child)
		query.release(h, f.pending_key)
	case .Descend:
		query.release(h, f.val)
	case .Expr:
		query.release(h, f.current)
		query.release(h, f.saved_val)
		query.release(h, f.sub_val)
	}
}

@(private = "file")
trim_paths :: proc(run: ^Run, mark: int) {
	for len(run.path_segs) > mark {
		if seg := pop(&run.path_segs); seg.kind == .Name {
			query.release(run.h, seg.key_val)
		}
	}
}

@(private = "file")
cleanup_eval_state :: proc(run: ^Run) {
	for len(run.frames) > 0 {
		drop_frame(run.h, &run.frames[len(run.frames) - 1])
		pop(&run.frames)
	}
	trim_paths(run, 0)
}

@(private)
push_eval_frame :: proc(m: ^Machine, f: Eval_Frame) -> bool {
	if len(m.run.frames) < m.max_frames {
		if _, err := append(&m.run.frames, f); err == nil {
			return true
		}
	}
	tmp := f
	drop_frame(m.h, &tmp)
	abort_run(m, .Exceeded)
	return false
}

@(private)
pop_eval_frame :: proc(m: ^Machine) {
	f := &m.run.frames[len(m.run.frames) - 1]
	mark, track_path := f.path_mark, m.want_paths && f.dest == .Emit
	drop_frame(m.h, f)
	pop(&m.run.frames)
	if track_path {
		trim_paths(m.run, mark)
	}
}

@(private)
status_to_end :: proc "contextless" (h: ^query.Heap) -> query.Run_End {
	if h.tainted {
		return .Tainted
	}
	return .Exceeded if h.err.kind == .Memory || h.err.kind == .Budget || h.err.kind == .Depth else .Failed
}
