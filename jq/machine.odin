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
	h:        ^query.Heap,
	prog:     ^Program,
	globals:  []query.Value,
	hooks:    ^Hooks,
	stack:    Stack,
	brk:        ^Frame, // the limit or isempty a `.Break` unwinds to, nil for the run's own end
	through:    ^Frame, // the try that an error raised downstream of its output passes
	next_label: int, // sequential label id per run, matching jq's `{"__jq": id}` break values
	out:      Output,
	out_data: rawptr,
	halt:     Halt_State,
	empty:    query.Value, // the program's empty array
	over:         bool, // the run ended as the step budget or cancellation ran out
	cancelled:    bool, // the run ended because `cancel` became non-zero
	budget:       int, // the evaluations a run may take, 0 for any
	steps:        int, // the evaluations left before the step budget or cancel safepoint runs out, negative for no budget
	steps_rem:    int, // remaining evaluations past the current cancel-check chunk (-1 for unlimited)
	cancel:       ^u32, // optional external cancellation flag checked on chunk refill
	regexes:      query.Regex_Cache, // the patterns this run compiled
	css:          Selector_Cache, // the CSS selectors this run compiled
	origin:       query.Value, // retained nearest document-origin value along active pipes (`track_origin` only)
	track_origin:         bool, // enabled only when the program calls `where` or `Hooks.place != nil`
	keep_origins:         bool, // preserve document-origin provenance on scalars (overlay edits)
	allow_partial_output: bool, // allow emitting partial containers when an outer engine owns final taint checks
	count_mode:           bool, // when true, counts top-level outputs without retaining or materializing them
	embed_depth:     u8,
	max_embed_depth: u8,
	out_count:       u64,
	embed_vars:      []query.Embed_Var, // borrowed aux/URI bindings forwarded into nested `~<lang>(...)` embeds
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
				query.release(m.h, r.vpath)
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
	query.release(m.h, r.vpath)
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
	query.release(m.h, r.vpath)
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
	query.release(m.h, r.path)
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

@(private)
LEAVES :: bit_set[Node_Kind]{.Identity, .Literal, .Var}

// Evaluates nodes while each hands on to the next, a tail turn, with no return to `drive` between them.
@(private)
step_eval :: #force_inline proc(m: ^Machine, r: ^Regs, steps: ^int) {
	for {
		if steps^ >= 0 {
			m.steps = steps^
		}
		eval_once(m, r)
		if steps^ >= 0 {
			steps^ = m.steps
		}
		if r.mode != .Eval {
			return
		}
		if m.h.tainted {
			taint_abort(m, r)
			return
		}
		if intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
	}
}

@(private)
eval_once :: #force_inline proc(m: ^Machine, r: ^Regs) {
	h := m.h
	n := r.n
	// A leaf gives its value below, with no call of the native evaluator.
	if .Native in n.flags && !r.track && n.kind not_in LEAVES {
		out, found, s := eval_native(m, n, r.input, r.env)
		r.input = query.ABSENT
		if s != .Ok || !found {
			finish(m, r, fail_status(s))
			return
		}
		give(m, r, out)
		return
	}
	switch n.kind {
	case .Identity:
		v := r.input
		r.input = query.ABSENT
		give(m, r, v)
	case .Literal:
		value_out(m, r, n.value)
	case .Var:
		value_out(m, r, var_value(m, n, r.env))
	case .Field, .Index, .Slice, .Iterate:
		if n.kind == .Iterate && !r.track && m.steps < 0 && n.a.kind == .Identity &&
		   ((r.k != nil && r.k.kind == .Tally) || (r.k == nil && m.count_mode)) {
			if cnt, ok := tally_container_length(m, n, r.input); ok {
				env_release(m, r.env)
				r.env = nil
				query.release(h, r.input)
				query.release(h, r.path)
				r.input, r.path = query.ABSENT, query.ABSENT
				add_tally_count(m, r.k, cnt)
				r.sig, r.mode = .Go, .Ret
				return
			}
		}
		eval_step(m, r)
	case .Pipe:
		if n.a.kind == .Array && n.a.a != nil && !r.track && counts_outputs(n.b) {
			// `[f] | length` counts the outputs of `f` with no array of them.
			f := push_or_fail(m, r, Count_Frame, .Tally)
			if f == nil {
				return
			}
			r.n, r.k = n.a.a, f
			return
		}
		if n.a.kind == .Iterate && .Native in n.a.a.flags && .Native in n.b.flags && !r.track &&
		   (r.k == nil || r.k.kind == .Collect || r.k.kind == .Tally) {
			native_stream_map(m, r, n.a, n.a.a, n.b)
			return
		}
		if .Native in n.a.flags && !r.track {
			out, found, s := eval_native(m, n.a, r.input, r.env)
			r.input = query.ABSENT
			if s != .Ok || !found {
				finish(m, r, fail_status(s))
				return
			}
			if intrinsics.expect(m.track_origin, false) && query.has_doc_origin(out) {
				if os := push_origin(m, out, r.k); os != .Ok {
					query.release(h, out)
					finish(m, r, .Fail)
					return
				}
			}
			r.input, r.n = out, n.b
			return
		}
		f := push_or_fail(m, r, Input_Frame, .Pipe)
		if f == nil {
			return
		}
		f.n, f.env = n.b, env_retain(r.env)
		r.n, r.k = n.a, f
	case .Comma:
		a, aenv := closure_target(n.a, r.env)
		if .Native in a.flags && !r.track {
			// The left side's one output goes on from here, the right side held in the frame it resumes.
			v, found, s := eval_native(m, a, query.retain(r.input), aenv)
			if s != .Ok {
				finish(m, r, .Fail)
				return
			}
			if !found {
				r.n = n.b
				return
			}
			f := push_or_fail(m, r, Comma_Frame, .Comma)
			if f == nil {
				query.release(h, v)
				return
			}
			f.n, f.env, f.input, f.path = n.b, r.env, r.input, r.path
			r.env, r.input, r.path = nil, query.ABSENT, query.ABSENT
			r.v, r.mode = v, .Emit
			return
		}
		f := push_or_fail(m, r, Comma_Frame, .Comma)
		if f == nil {
			return
		}
		f.n, f.env, f.input, f.path = n.b, env_retain(r.env), query.retain(r.input), query.retain(r.path)
		r.n = n.a
	case .If:
		if .Native in n.a.flags {
			cond, found, s := eval_native(m, n.a, query.retain(r.input), r.env)
			if s != .Ok || !found {
				finish(m, r, fail_status(s))
				return
			}
			t := truthy(cond)
			query.release(h, cond)
			if t {
				r.n = n.b
			} else if n.c != nil {
				r.n = n.c
			} else {
				v := r.input
				r.input = query.ABSENT
				give(m, r, v)
			}
			return
		}
		f := push_or_fail(m, r, Input_Frame, .If)
		if f == nil {
			return
		}
		f.n, f.env, f.input, f.path = n, env_retain(r.env), query.retain(r.input), r.path
		r.path = query.ABSENT
		r.n, r.k, r.track = n.a, f, false
	case .Def:
		r.n = n.a
	case .Call:
		eval_call(m, r)
	case .Array:
		if n.a == nil {
			value_out(m, r, m.empty)
			return
		}
		f := push_or_fail(m, r, Collect_Frame, .Collect)
		if f == nil {
			return
		}
		arr, s := query.make_array(h, 1 if .Single in n.a.flags else 8)
		if s != .Ok {
			pop_frame(m)
			finish(m, r, .Fail)
			return
		}
		f.arr = arr
		query.release(h, r.path)
		r.path = query.ABSENT
		r.n, r.k, r.track = n.a, f, false
	case .Neg:
		f := push_or_fail(m, r, Input_Frame, .Neg)
		if f == nil {
			return
		}
		r.n, r.k = n.a, f
	case .Binary, .And, .Or:
		// The right side's outputs first, each with every output of the left: jq's order.
		f := push_or_fail(m, r, Input_Frame, .Bin_R)
		if f == nil {
			return
		}
		f.n, f.env, f.input = n, env_retain(r.env), query.retain(r.input)
		if r.track {
			f.track = true
			f.path = query.retain(r.path)
		}
		if n.kind != .Binary {
			// `a and b`, `a or b`: the left first, and the right only when it decides.
			f.kind = .Bin_L
			r.n, r.k, r.track = n.a, f, false
			return
		}
		r.n, r.k, r.track = n.b, f, false
	case .Alt:
		f := push_or_fail(m, r, Input_Frame, .Alt)
		if f == nil {
			return
		}
		f.n, f.env, f.input, f.path = n, env_retain(r.env), query.retain(r.input), query.retain(r.path)
		r.n, r.k = n.a, f
	case .Try:
		f := push_or_fail(m, r, Input_Frame, .Try)
		if f == nil {
			return
		}
		f.n, f.env = n, env_retain(r.env)
		r.n, r.k = n.a, f
	case .Label:
		f := push_or_fail(m, r, Input_Frame, .Label)
		if f == nil {
			return
		}
		e, s := new_env(m, r.env, 1, false)
		if s != .Ok {
			pop_frame(m)
			finish(m, r, .Fail)
			return
		}
		id := m.next_label
		m.next_label += 1
		f.i = id
		env_slots(e)[0].value = query.int_value(i64(id))
		env_release(m, r.env)
		r.env = e
		r.n = n.a
	case .Break:
		e := env_up(r.env, n.ref.hops)
		id := env_slots(e)[n.ref.slot].value.i
		obj, s := query.make_object(h, 1)
		if s == .Ok {
			s = query.object_put_fresh(h, &obj, query.text_borrowed("__jq"), query.int_value(id))
		}
		if s != .Ok {
			query.release(h, obj)
			finish(m, r, .Fail)
			return
		}
		_ = query.fail(h, .Raised, .None, obj)
		query.release(h, obj)
		finish(m, r, .Fail)
	case .Bind:
		if .Native in n.a.flags && len(n.patterns) == 1 && n.patterns[0].kind == .Var {
			x, found, s := eval_native(m, n.a, query.retain(r.input), r.env)
			if s != .Ok || !found {
				finish(m, r, fail_status(s))
				return
			}
			e, es := new_env(m, r.env, int(n.slots), false)
			if es != .Ok {
				query.release(h, x)
				finish(m, r, .Fail)
				return
			}
			env_set(m, e, n.patterns[0].slot, x)
			env_release(m, r.env)
			r.env, r.n = e, n.b
			return
		}
		f := push_or_fail(m, r, Input_Frame, .Bind)
		if f == nil {
			return
		}
		f.n, f.env, f.input, f.path = n, env_retain(r.env), query.retain(r.input), query.retain(r.path)
		query.release(h, r.path)
		r.path = query.ABSENT
		r.n, r.k, r.track = n.a, f, false
	case .Reduce, .Foreach:
		f := push_or_fail(m, r, Input_Frame, .Reduce)
		if f == nil {
			return
		}
		f.n, f.env, f.input, f.path = n, env_retain(r.env), query.retain(r.input), query.retain(r.path)
		r.n, r.k = n.b, f
	case .String, .Object:
		eval_parts(m, r)
	case .Format:
		eval_format(m, r)
	case .Update:
		eval_update(m, r)
	}
}

// A value the node made, not read at a path: in a path expression it keeps the input's path only when it is the input
// itself, as jq's jv_identical tells.
@(private)
value_out :: #force_inline proc(m: ^Machine, r: ^Regs, v: query.Value) {
	if r.track {
		if !is_path(r.path) || !identical(v, r.input) {
			np := not_path_marker(m, v, r.path)
			query.release(m.h, r.path)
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

