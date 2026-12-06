package jq

import "base:intrinsics"
import "stury:lib/query"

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
