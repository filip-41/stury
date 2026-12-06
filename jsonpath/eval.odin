package jsonpath

import "base:intrinsics"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// Zero-recursion explicit-stack RFC 9535 evaluator API, `Run`, `Machine`, and frame lifecycle.

Run_End :: enum u8 {
	Done,     // all matching nodes emitted
	Stopped,  // emit callback returned false
	Tainted,  // partial-document read miss (uncatchable)
	Exceeded, // budget (steps, depth, or memory) ran out
	Failed,   // unexpected runtime error in heap
}

Eval_Options :: struct {
	want_paths: bool,        // compute RFC 9535 §2.7 normalized paths lazily when true
	budget:     tape.Budget, // steps (0 = unlimited), depth (0 = tape.DEFAULT_DEPTH)
	cancel:     ^u32,        // optional external cancellation flag; non-zero aborts with .Exceeded
}

// Output callback. Receives an owned `value` and a borrowed `norm_path`. Return false to stop early.
Emit_Proc :: #type proc(data: rawptr, value: query.Value, norm_path: string) -> bool

// Reusable execution state for running a compiled `^Program` across one or more inputs.
Run :: struct {
	prog:       ^Program,
	h:          ^query.Heap,
	opts:       Eval_Options,
	fast_shape: Fast_Shape,
	split_idx:  int,
	frames:     [dynamic]Eval_Frame,
	path_segs:  [dynamic]Path_Seg,
	path_buf:   strings.Builder,
	re_cache:   query.Regex_Cache,
}

run_init :: proc(run: ^Run, prog: ^Program, h: ^query.Heap, opts := Eval_Options{}) {
	alloc := query.heap_allocator(h)
	shape, split := classify_fast_shape(prog.root.segments)
	run^ = {prog = prog, h = h, opts = opts, fast_shape = shape, split_idx = split}
	run.frames.allocator = alloc
	if shape == .General || opts.budget.steps > 0 || opts.cancel != nil {
		_ = reserve(&run.frames, 16)
	}
	if opts.want_paths {
		run.path_segs.allocator = alloc
		if shape == .General || opts.budget.steps > 0 || opts.cancel != nil {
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

eval :: proc(prog: ^Program, h: ^query.Heap, root: query.Value, emit: Emit_Proc, data: rawptr, opts := Eval_Options{}) -> Run_End {
	run: Run
	run_init(&run, prog, h, opts)
	defer run_destroy(&run)
	return run_value(&run, root, emit, data)
}

@(private = "file")
CANCEL_CHECK_CHUNK :: u64(256)

run_value :: proc(run: ^Run, root: query.Value, emit: Emit_Proc, data: rawptr) -> Run_End {
	h := run.h
	if h.tainted {
		return .Tainted
	}
	if run.opts.cancel != nil && intrinsics.atomic_load_explicit(run.opts.cancel, .Relaxed) != 0 {
		return .Exceeded
	}
	has_steps := run.opts.budget.steps > 0 || run.opts.cancel != nil
	if !has_steps && run.fast_shape != .General {
		if end, handled := run_fast_path(run, root, emit, data); handled {
			return end
		}
	}
	defer cleanup_eval_state(run)

	raw_depth := u64(run.opts.budget.depth) if run.opts.budget.depth > 0 else u64(query.depth_limit(h))
	steps_left := run.opts.budget.steps
	steps_rem := u64(0)
	steps_unlimited := false
	if run.opts.cancel != nil {
		if run.opts.budget.steps > 0 {
			steps_left = min(run.opts.budget.steps, CANCEL_CHECK_CHUNK)
			steps_rem = run.opts.budget.steps - steps_left
		} else {
			steps_left = CANCEL_CHECK_CHUNK
			steps_unlimited = true
		}
	}
	m := Machine {
		run             = run,
		h               = h,
		root            = root,
		emit            = emit,
		emit_data       = data,
		want_paths      = run.opts.want_paths,
		max_frames      = max(int(min(raw_depth, u64(1_000_000))) * 4, 4),
		has_steps       = has_steps,
		steps_left      = steps_left,
		steps_rem       = steps_rem,
		steps_unlimited = steps_unlimited,
		cancel          = run.opts.cancel,
	}
	defer query.release(h, m.res_val)

	if !push_eval_frame(&m, {kind = .Seg_Step, segs = run.prog.root.segments, val = query.retain(root), dest = .Emit}) {
		return m.end
	}
	for len(run.frames) > 0 {
		if h.tainted {
			return .Tainted
		}
		if m.has_steps {
			if m.steps_left == 0 && !refill_steps(&m) {
				return .Exceeded
			}
			m.steps_left -= 1
		}
		f := &run.frames[len(run.frames) - 1]
		switch f.kind {
		case .Seg_Step: step_seg(&m, f)
		case .Descend:  step_descend(&m, f)
		case .Expr:     step_expr(&m, f)
		}
		if m.abort {
			return m.end
		}
	}
	return .Tainted if h.tainted else .Done
}

// ---- Internal Explicit-Stack VM ----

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
	run:             ^Run,
	h:               ^query.Heap,
	root:            query.Value,
	emit:            Emit_Proc,
	emit_data:       rawptr,
	max_frames:      int,
	steps_left:      u64,
	steps_rem:       u64,
	cancel:          ^u32,
	res_val:         query.Value,
	want_paths:      bool,
	has_steps:       bool,
	steps_unlimited: bool,
	res_bool:        bool,
	abort:           bool,
	end:             Run_End,
}

@(private, cold)
refill_steps :: proc(m: ^Machine) -> bool {
	if m.cancel != nil {
		if intrinsics.atomic_load_explicit(m.cancel, .Relaxed) != 0 {
			return false
		}
		if m.steps_unlimited {
			m.steps_left = CANCEL_CHECK_CHUNK
			return true
		}
		if m.steps_rem > 0 {
			chunk := min(m.steps_rem, CANCEL_CHECK_CHUNK)
			m.steps_rem -= chunk
			m.steps_left = chunk
			return true
		}
	}
	return false
}

@(private)
abort_run :: proc(m: ^Machine, end: Run_End) {
	m.abort, m.end = true, end
}

@(private = "file")
drop_frame :: proc(h: ^query.Heap, f: ^Eval_Frame) {
	switch f.kind {
	case .Seg_Step:
		if f.cursor_open {
			query.cursor_close(&f.cursor)
			f.cursor_open = false
		}
		if f.val.kind != .Absent {
			query.release(h, f.val)
			f.val = query.ABSENT
		}
		if f.pending_child.kind != .Absent {
			query.release(h, f.pending_child)
			f.pending_child = query.ABSENT
		}
		if f.pending_key.kind != .Absent {
			query.release(h, f.pending_key)
			f.pending_key = query.ABSENT
		}
	case .Descend:
		if f.cursor_open {
			query.cursor_close(&f.cursor)
			f.cursor_open = false
		}
		if f.val.kind != .Absent {
			query.release(h, f.val)
			f.val = query.ABSENT
		}
	case .Expr:
		if f.current.kind != .Absent {
			query.release(h, f.current)
			f.current = query.ABSENT
		}
		if f.saved_val.kind != .Absent {
			query.release(h, f.saved_val)
			f.saved_val = query.ABSENT
		}
		if f.sub_val.kind != .Absent {
			query.release(h, f.sub_val)
			f.sub_val = query.ABSENT
		}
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
	if len(m.run.frames) >= m.max_frames {
		tmp := f
		drop_frame(m.h, &tmp)
		abort_run(m, .Exceeded)
		return false
	}
	if _, err := append(&m.run.frames, f); err != nil {
		tmp := f
		drop_frame(m.h, &tmp)
		abort_run(m, .Exceeded)
		return false
	}
	return true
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
status_to_end :: proc "contextless" (h: ^query.Heap) -> Run_End {
	if h.tainted {
		return .Tainted
	}
	return .Exceeded if h.err.kind == .Memory || h.err.kind == .Budget || h.err.kind == .Depth else .Failed
}
