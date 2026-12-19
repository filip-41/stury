package jq

import "base:intrinsics"
import "stury:lib/query"

// The evaluator: a push model on an explicit stack. A filter sends each output on, and the answer steers it: `.Go`
// asks for more, `.Break` unwinds to the frame `Machine.brk` names, `.Fail` to the nearest `try` with the error in
// the heap, `.Halt` to the run's end. The sinks and generator resume points that native frames would hold are frames
// of the stack instead, and one loop takes one of three steps at a time (`drive`): evaluate a node into a frame, give
// an output to a frame, or resume the top frame with the signal what ran above it ended with. A node marked
// `.Native` runs to its one output in `eval_native`, whose depth its height bounds.

@(private)
Signal :: enum u8 {
	Go,
	Break,
	Fail,
	Halt,
	Taint,
}

// Where a run's outputs go, each the sink's to release: false stops the run.
Output :: #type proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool

@(private)
Machine :: struct {
	h:                    ^query.Heap,
	prog:                 ^Program,
	globals:              []query.Value,
	hooks:                ^Hooks,
	stack:                Stack,
	brk:                  ^Frame, // the limit or isempty a `.Break` unwinds to, nil for the run's own end
	through:              ^Frame, // the try that an error raised downstream of its output passes
	next_label:           int, // sequential label id per run, matching jq's `{"__jq": id}` break values
	out:                  Output,
	out_data:             rawptr,
	halt:                 Halt_State,
	empty:                query.Value, // the program's empty array
	over:                 bool, // the run ended as the step budget or cancellation ran out
	cancelled:            bool, // the run ended because `cancel` became non-zero
	budget:               int, // the evaluations a run may take, 0 for any
	cumulative_steps:     bool, // deduct steps across repeated `run_value` calls on the same `Run`
	budget_exhausted:     bool, // cumulative step budget reached 0 on a prior call
	steps:                int, // the evaluations left before the step budget or cancel safepoint runs out, negative for no budget
	steps_rem:            int, // remaining evaluations past the current cancel-check chunk (-1 for unlimited)
	cancel:               ^u32, // optional external cancellation flag checked on chunk refill
	regexes:              query.Regex_Cache, // the patterns this run compiled
	css:                  Selector_Cache, // the CSS selectors this run compiled
	origin:               query.Value, // retained nearest document-origin value along active pipes (`track_origin` only)
	track_origin:         bool, // enabled only when the program calls `where` or `Hooks.place != nil`
	keep_origins:         bool, // preserve document-origin provenance on scalars (overlay edits)
	allow_partial_output: bool, // allow emitting partial containers when an outer engine owns final taint checks
	count_mode:           bool, // when true, counts top-level outputs without retaining or materializing them
	embed_depth:          u8,
	max_embed_depth:      u8,
	out_count:            u64,
	embed_vars:           []query.Embed_Var, // borrowed aux/URI bindings forwarded into nested `~<lang>(...)` embeds
}

// How `halt` or `halt_error` ended a run.
Halt_State :: struct {
	halted: bool,
	code:   int,
	value:  query.Value, // halt_error's, held; `.Absent` for `halt`
}

@(private)
Mode_Step :: enum u8 {
	Eval,
	Emit,
	Ret,
}

// The evaluator's registers, each owning what it holds: the node to run, its input and the input's path when
// tracking, the scope, the frame outputs go to, and the output being given.
@(private)
Regs :: struct {
	n:     ^Node,
	input: query.Value,
	path:  query.Value,
	v:     query.Value,
	vpath: query.Value,
	env:   ^Env,
	k:     ^Frame,
	track: bool,
	sig:   Signal,
	mode:  Mode_Step,
}

// A frame holding a node, its scope and an input, for the kinds that run more of the program on that input.
@(private)
Input_Frame :: struct {
	using frame: Frame,
	n:           ^Node,
	env:         ^Env,
	input:       query.Value,
	path:        query.Value,
	v:           query.Value, // a value it keeps: an operand, a state, the last output
	vpath:       query.Value,
	i:           int,
	got:         bool,
	owner:       ^Frame,
}

// A comma's right side, run on the input once the left side's outputs are given.
@(private)
Comma_Frame :: struct {
	using frame: Frame,
	n:           ^Node,
	env:         ^Env,
	input:       query.Value,
	path:        query.Value,
}

@(private)
Collect_Frame :: struct {
	using frame: Frame,
	arr:         query.Value,
}

@(private)
Iter_Frame :: struct {
	using frame: Frame,
	of:          query.Value, // held
	path:        query.Value, // held, the container's
	c:           query.Cursor,
	left:        int,
	i:           i64,
}

@(private)
Range_Frame :: struct {
	using frame: Frame,
	at, to, by:  query.Value,
}

@(private)
Count_Frame :: struct {
	using frame: Frame,
	left:        i64,
}

@(private)
Origin_Frame :: struct {
	using frame: Frame,
	prev:        query.Value, // retained previous `m.origin`, restored on `.Ret`
}

@(private)
MAX_ARGS :: 4

@(private)
CANCEL_CHECK_CHUNK :: 256

// Runs `root` on `input`, which it takes, in `env`, its outputs to `m.out`, with no recursion past `eval_native`'s.
@(private)
drive :: proc(m: ^Machine, root: ^Node, input: query.Value, env: ^Env) -> Signal {
	r := Regs{n = root, input = input, env = env_retain(env), mode = .Eval}
	base := m.stack.top
	steps := m.steps
	defer m.steps = steps
	for {
		switch r.mode {
		case .Eval:
			if m.h.tainted {
				taint_abort(m, &r)
				continue
			}
			if intrinsics.expect(steps >= 0, false) {
				if steps == 0 && !step_refill(m, &steps) {
					over_budget(m, &r)
					continue
				}
				steps -= 1
			}
			step_eval(m, &r, &steps)
		case .Emit:
			if m.h.tainted {
				taint_abort(m, &r)
				continue
			}
			if r.k == nil {
				path_release(m, r.vpath)
				r.vpath = query.ABSENT
				if m.count_mode {
					query.release(m.h, r.v)
					r.v = query.ABSENT
					m.out_count += 1
					r.sig, r.mode = .Go, .Ret
					continue
				}
				if query.value_has_partial(r.v) && !m.allow_partial_output {
					m.h.tainted = true
					taint_abort(m, &r)
					continue
				}
				if !m.out(m.out_data, r.v, m.h) {
					m.brk = nil
					r.sig, r.mode = .Break, .Ret
				} else {
					r.sig, r.mode = .Go, .Ret
				}
				r.v = query.ABSENT
				continue
			}
			step_emit(m, &r, &steps)
		case .Ret:
			if m.h.tainted {
				r.sig = .Taint
			}
			if m.stack.top == base {
				return r.sig
			}
			step_ret(m, &r, &steps)
		}
	}
}

// Whether the heap holds an error that `try`, `?` and `?//` must not catch.
@(private)
is_fatal_error :: #force_inline proc "contextless" (h: ^query.Heap) -> bool {
	return h.tainted || h.err.kind == .Memory || h.err.kind == .Budget
}

// Ends the run as a read reached an unloaded value of a partial document: nothing catches it.
@(private, cold)
taint_abort :: proc(m: ^Machine, r: ^Regs) {
	query.release(m.h, m.halt.value)
	m.halt = {}
	query.release(m.h, r.v)
	path_release(m, r.vpath)
	r.v, r.vpath = query.ABSENT, query.ABSENT
	finish(m, r, .Taint)
}

// Refills `steps` from `m.steps_rem` at a cancellation safepoint, returning false if cancelled or out of budget.
@(private, cold)
step_refill :: proc(m: ^Machine, steps: ^int) -> bool {
	if m.cancel != nil {
		if intrinsics.atomic_load_explicit(m.cancel, .Relaxed) != 0 {
			m.cancelled = true
			return false
		}
		if m.steps_rem < 0 {
			steps^ = CANCEL_CHECK_CHUNK
			m.steps = CANCEL_CHECK_CHUNK
			return true
		}
		if m.steps_rem > 0 {
			chunk := min(m.steps_rem, CANCEL_CHECK_CHUNK)
			m.steps_rem -= chunk
			steps^ = chunk
			m.steps = chunk
			return true
		}
	}
	return false
}

// Ends the run as the step budget ran out or cancellation was signalled: no `try` catches it.
@(private, cold)
over_budget :: proc(m: ^Machine, r: ^Regs) {
	query.fail(m.h, .Budget, .None, detail = "Cancelled" if m.cancelled else "")
	m.h.err.budget = .Steps
	query.release(m.h, m.halt.value)
	m.halt = {}
	m.over = true
	query.release(m.h, r.v)
	path_release(m, r.vpath)
	r.v, r.vpath = query.ABSENT, query.ABSENT
	finish(m, r, .Halt)
}

// Sets the step budget or cancellation error for a loop inside a native builtin.
@(private, cold)
fail_budget :: proc(m: ^Machine) -> query.Status {
	query.fail(m.h, .Budget, .None, detail = "Cancelled" if m.cancelled else "")
	m.h.err.budget = .Steps
	query.release(m.h, m.halt.value)
	m.halt = {}
	m.over = true
	return .Error
}

// Ends the evaluation in hand with output `v` and its path.
@(private)
give :: #force_inline proc(m: ^Machine, r: ^Regs, v: query.Value) {
	env_release(m, r.env)
	r.env = nil
	r.vpath = r.path
	r.path = query.ABSENT
	query.release(m.h, r.input)
	r.input = query.ABSENT
	r.v, r.mode = v, .Emit
}

// Ends the evaluation in hand with no output and signal `sig`.
@(private)
finish :: #force_inline proc(m: ^Machine, r: ^Regs, sig: Signal) {
	query.release(m.h, r.input)
	path_release(m, r.path)
	env_release(m, r.env)
	r.input, r.path, r.env = query.ABSENT, query.ABSENT, nil
	r.sig, r.mode = sig, .Ret
}

@(private)
fail_status :: #force_inline proc(s: query.Status) -> Signal {
	return .Fail if s != .Ok else .Go
}

// Pushes a frame of type `T` whose outputs go to `r.k`, or ends the evaluation with the failure.
@(private)
push_or_fail :: #force_inline proc(m: ^Machine, r: ^Regs, $T: typeid, kind: Frame_Kind) -> ^T {
	f, s := push(m, T, kind, r.k)
	if s != .Ok {
		finish(m, r, .Fail)
		return nil
	}
	f.track = r.track
	return f
}

// A value the node made, not read at a path: in a path expression it keeps the input's path only when it is the input
// itself, as jq's jv_identical tells.
@(private)
value_out :: #force_inline proc(m: ^Machine, r: ^Regs, v: query.Value) {
	if r.track {
		if !is_path(r.path) || !identical(v, r.input) {
			np := not_path_marker(m, v, r.path)
			path_release(m, r.path)
			r.path = np
		}
	}
	give(m, r, v)
}

// Whether `a` and `b` are the same value as jq's jv_identical has it: one block, one node, or equal null or booleans.
@(private)
identical :: proc(a, b: query.Value) -> bool {
	if a.kind != b.kind {
		ta, tb := query.type_of(a), query.type_of(b)
		return ta == tb && (ta == .Null || ta == .True || ta == .False)
	}
	#partial switch a.kind {
	case .Absent, .Null, .False, .True:
		return true
	case .Int, .Double:
		// A number the input and the program wrote is a literal of its own in jq, never the one a function made.
		return false
	case .String, .Bytes:
		return a.s == b.s && a.n == b.n
	case .Node, .Overlay:
		return a.p == b.p && a.n == b.n && query.type_of(a) != .Number
	}
	return a.p == b.p
}

// The node a call of a filter argument runs, through arguments passed on, and its scope: `n` in `env` for any other.
@(private)
closure_target :: #force_inline proc "contextless" (n: ^Node, env: ^Env) -> (^Node, ^Env) {
	n, env := n, env
	for n.kind == .Call && n.ref.kind == .Param {
		c := env_slots(env_up(env, n.ref.hops))[n.ref.slot].closure
		n, env = c.node, c.env
	}
	return n, env
}

// Whether `n` is jq's own `length` with no argument.
@(private)
counts_outputs :: proc(n: ^Node) -> bool {
	return n.kind == .Call && n.ref.kind == .None && n.builtin != nil && n.builtin.fn == v_length
}

// The value of variable node `n`, held.
@(private)
var_value :: #force_inline proc(m: ^Machine, n: ^Node, env: ^Env) -> query.Value {
	if n.ref.kind == .Global {
		return query.retain(m.globals[n.ref.slot])
	}
	e := env_up(env, n.ref.hops)
	return query.retain(env_slots(e)[n.ref.slot].value)
}

// Updates `m.origin` for a continuation targeting `k`, coalescing into an existing top `Origin_Frame`
// targeting the same `k` so tail recursion under `where` stays O(1) in stack space.
@(private, cold)
push_origin :: #force_no_inline proc(m: ^Machine, v: query.Value, k: ^Frame) -> query.Status {
	if m.stack.top != nil && m.stack.top.kind == .Origin && m.stack.top.k == k {
		query.release(m.h, m.origin)
		m.origin = query.retain(v)
		return .Ok
	}
	of, os := push(m, Origin_Frame, .Origin, k)
	if os != .Ok {
		return os
	}
	of.prev = m.origin
	m.origin = query.retain(v)
	return .Ok
}

// Evaluates native node `n` on `input` while setting `m.origin` to `input` for its duration.
@(private, cold)
eval_native_origin :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (query.Value, bool, query.Status) {
	prev := m.origin
	m.origin = query.retain(input)
	v, found, s := eval_native(m, n, input, env)
	query.release(m.h, m.origin)
	m.origin = prev
	return v, found, s
}

@(private)
eval_native_maybe_origin :: #force_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (query.Value, bool, query.Status) {
	if intrinsics.expect(m.track_origin, false) && query.has_doc_origin(input) {
		return eval_native_origin(m, n, input, env)
	}
	return eval_native(m, n, input, env)
}

@(private)
native_maybe_origin :: #force_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (query.Value, Got) {
	if intrinsics.expect(m.track_origin, false) && query.has_doc_origin(input) {
		return native_with_origin(m, n, input, env)
	}
	return native(m, n, input, env)
}

// jq's truth: anything but null and false.
@(private)
truthy :: #force_inline proc "contextless" (v: query.Value) -> bool {
	#partial switch v.kind {
	case .Absent, .Null, .False:
		return false
	case .Node, .Overlay:
		t := query.type_of(v)
		return t != .Null && t != .False
	}
	return true
}

@(private)
tally_container_length :: #force_inline proc(m: ^Machine, n: ^Node, t: query.Value) -> (count: int, ok: bool) #no_bounds_check {
	tt := query.type_of(t)
	if tt != .Array && tt != .Object {
		return 0, .Opt in n.flags
	}
	return query.fast_container_length(m.h, t)
}

@(private)
add_tally_count :: #force_inline proc(m: ^Machine, k: ^Frame, cnt: int) {
	if k != nil {
		(^Count_Frame)(k).left += i64(cnt)
	} else {
		m.out_count += u64(cnt)
	}
}
