package jq

import "base:intrinsics"
import "stury:lib/query"

// A frame's handling of output `r.v`.
@(private)
step_emit :: #force_inline proc(m: ^Machine, r: ^Regs, steps: ^int) {
	h := m.h
	f := r.k
	switch f.kind {
	case .Pipe:
		p := (^Input_Frame)(f)
		tail := f == m.stack.top
		pn, penv, pk, ptrack := p.n, p.env, p.k, p.track
		if .Native in pn.flags && !ptrack {
			if tail {
				pop_frame(m)
			}
			if steps^ >= 0 {
				if steps^ == 0 && !step_refill(m, steps) {
					if tail {
						env_release(m, penv)
					}
					over_budget(m, r)
					return
				}
				steps^ -= 1
				m.steps = steps^
			}
			query.release(h, r.vpath)
			r.vpath = query.ABSENT
			inp := r.v
			r.v = query.ABSENT
			out, found, s := eval_native_maybe_origin(m, pn, inp, penv)
			if tail {
				env_release(m, penv)
			}
			if steps^ >= 0 {
				steps^ = m.steps
			}
			if m.h.tainted {
				if found {
					query.release(h, out)
				}
				taint_abort(m, r)
				return
			}
			if s != .Ok || !found {
				r.sig, r.mode = fail_status(s), .Ret
				return
			}
			r.v, r.k = out, pk
			return
		}
		if tail {
			pop_frame(m)
		} else {
			penv = env_retain(penv)
		}
		if intrinsics.expect(m.track_origin, false) && query.has_doc_origin(r.v) {
			if os := push_origin(m, r.v, pk); os != .Ok {
				env_release(m, penv)
				query.release(h, r.v)
				query.release(h, r.vpath)
				r.v, r.vpath = query.ABSENT, query.ABSENT
				r.sig, r.mode = .Fail, .Ret
				return
			}
		}
		r.n, r.input, r.path, r.env, r.k, r.track = pn, r.v, r.vpath, penv, pk, ptrack
		r.v, r.vpath, r.mode = query.ABSENT, query.ABSENT, .Eval
	case .Collect:
		c := (^Collect_Frame)(f)
		query.release(h, r.vpath)
		r.vpath = query.ABSENT
		s := query.append_owned(h, &c.arr, r.v)
		r.v = query.ABSENT
		r.sig, r.mode = fail_status(s), .Ret
	case .Tally:
		query.release(h, r.v)
		query.release(h, r.vpath)
		r.v, r.vpath = query.ABSENT, query.ABSENT
		(^Count_Frame)(f).left += 1
		r.sig, r.mode = .Go, .Ret
	case .If:
		p := (^Input_Frame)(f)
		tail := f == m.stack.top
		t := truthy(r.v)
		query.release(h, r.v)
		query.release(h, r.vpath)
		r.v, r.vpath = query.ABSENT, query.ABSENT
		n := p.n.b if t else p.n.c
		pin, ppath, penv, pk, ptrack := p.input, p.path, p.env, p.k, p.track
		if tail {
			pop_frame(m)
		} else {
			pin, ppath, penv = query.retain(pin), query.retain(ppath), env_retain(penv)
		}
		if n == nil {
			env_release(m, penv)
			r.v, r.vpath, r.k = pin, ppath, pk
			return
		}
		r.n, r.input, r.path, r.env, r.k, r.track = n, pin, ppath, penv, pk, ptrack
		r.mode = .Eval
	case .Neg:
		tail := f == m.stack.top
		fk, ftrack := f.k, f.track
		query.release(h, r.vpath)
		r.vpath = query.ABSENT
		y, s := negate(h, r.v)
		query.release(h, r.v)
		r.v = query.ABSENT
		if s != .Ok {
			r.sig, r.mode = .Fail, .Ret
			return
		}
		if tail {
			drop_frame(m, f)
			pop_frame(m)
		}
		r.vpath = not_path_marker(m, y) if ftrack else query.ABSENT
		r.v, r.k, r.mode = y, fk, .Emit
	case .Format:
		emit_format(m, r, (^Input_Frame)(f))
	case .Bin_R:
		p := (^Input_Frame)(f)
		query.release(h, r.vpath)
		r.vpath = query.ABSENT
		if f == m.stack.top {
			p.kind = .Bin_L
			p.v = r.v
			r.v = query.ABSENT
			penv := p.env
			p.env = nil
			pin := query.retain(p.input) if p.track else p.input
			if !p.track {
				p.input = query.ABSENT
			}
			r.n, r.input, r.path, r.env, r.k, r.track, r.mode = p.n.a, pin, query.ABSENT, penv, p, false, .Eval
			return
		}
		g, s := push(m, Input_Frame, .Bin_L, p.k)
		if s != .Ok {
			query.release(h, r.v)
			r.v = query.ABSENT
			r.sig, r.mode = .Fail, .Ret
			return
		}
		g.n, g.v, g.track = p.n, r.v, p.track
		g.input, g.path = query.retain(p.input), query.retain(p.path)
		r.v = query.ABSENT
		r.n, r.input, r.path, r.env, r.k, r.track, r.mode = p.n.a, query.retain(p.input), query.ABSENT, env_retain(p.env), g, false, .Eval
	case .Bin_L:
		emit_binary(m, r, (^Input_Frame)(f))
	case .Truth:
		p := (^Input_Frame)(f)
		tail := f == m.stack.top
		query.release(h, r.vpath)
		r.vpath = query.ABSENT
		t := truthy(r.v)
		query.release(h, r.v)
		r.v = query.ABSENT
		give_or_keep_path(m, r, p, query.bool_value(t))
		if tail {
			drop_frame(m, f)
			pop_frame(m)
		}
	case .Step:
		p := (^Step_Frame)(f)
		if p.n.kind == .Iterate && !p.track && m.steps < 0 &&
		   ((p.k != nil && p.k.kind == .Tally) || (p.k == nil && m.count_mode)) {
			if cnt, ok := tally_container_length(m, p.n, r.v); ok {
				query.release(h, r.v)
				query.release(h, r.vpath)
				r.v, r.vpath = query.ABSENT, query.ABSENT
				add_tally_count(m, p.k, cnt)
				r.sig, r.mode = .Go, .Ret
				return
			}
		}
		tail := f == m.stack.top
		pn, pk, ptrack, pkey, pfrom, pto := p.n, p.k, p.track, p.key, p.from, p.to
		if tail {
			pop_frame(m)
		}
		t, tp := r.v, r.vpath
		r.v, r.vpath = query.ABSENT, query.ABSENT
		r.k, r.track = pk, ptrack
		step_apply(m, r, pn, t, tp, pkey, pfrom, pto)
		if tail {
			query.release(h, pkey)
			query.release(h, pfrom)
			query.release(h, pto)
		}
	case .Key:
		emit_key(m, r, (^Input_Frame)(f))
	case .Alt:
		p := (^Input_Frame)(f)
		if !truthy(r.v) {
			query.release(h, r.v)
			query.release(h, r.vpath)
			r.v, r.vpath = query.ABSENT, query.ABSENT
			r.sig, r.mode = .Go, .Ret
			return
		}
		p.got = true
		r.k = f.k
	case .Try:
		pass_through(m, r, f)
	case .Alternative:
		r.k = f.k
	case .Bind:
		emit_bind(m, r, (^Input_Frame)(f))
	case .Destruct:
		emit_destruct(m, r, (^Destruct_Frame)(f))
	case .Reduce:
		emit_fold_start(m, r, (^Input_Frame)(f))
	case .Reduce_Update:
		p := (^Input_Frame)(f)
		run := (^Input_Frame)(p.owner)
		query.release(h, run.v)
		query.release(h, run.path)
		run.v, run.path, r.v, r.vpath = r.v, r.vpath, query.ABSENT, query.ABSENT
		r.sig, r.mode = .Go, .Ret
	case .Foreach:
		if intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
			m.steps = steps^
		}
		emit_foreach_item(m, r, (^Input_Frame)(f))
		if steps^ >= 0 {
			steps^ = m.steps
		}
	case .Foreach_Update:
		p := (^Input_Frame)(f)
		run := (^Input_Frame)(p.owner)
		vp := r.vpath
		r.vpath = query.ABSENT
		query.release(h, run.v)
		query.release(h, run.path)
		run.v = query.retain(r.v)
		run.path = query.retain(vp) if run.track else query.ABSENT
		if run.n.d == nil {
			r.vpath = vp if run.track else query.ABSENT
			if !run.track {
				query.release(h, vp)
			}
			r.k = run.k
			return
		}
		r.n, r.input, r.path, r.env, r.k, r.track, r.mode = run.n.d, r.v, vp if run.track else query.ABSENT, env_retain(p.env), run.k, run.track, .Eval
		if !run.track {
			query.release(h, vp)
		}
		r.v = query.ABSENT
	case .Label, .Out, .Comma, .Iter, .Range, .Cut, .Gen, .Css, .Embed, .Args, .Origin:
		// These frames give their outputs straight to `k`: none is a `k` itself.
		r.k = f.k
	case .Limit:
		emit_limit(m, r, (^Count_Frame)(f))
	case .Skip:
		c := (^Count_Frame)(f)
		if c.left > 0 {
			c.left -= 1
			query.release(h, r.v)
			query.release(h, r.vpath)
			r.v, r.vpath = query.ABSENT, query.ABSENT
			r.sig, r.mode = .Go, .Ret
			return
		}
		r.k = f.k
	case .Isempty:
		query.release(h, r.v)
		query.release(h, r.vpath)
		r.v, r.vpath = query.ABSENT, query.ABSENT
		m.brk = f
		r.sig, r.mode = .Break, .Ret
	case .Last:
		p := (^Input_Frame)(f)
		query.release(h, p.v)
		query.release(h, p.vpath)
		p.v, p.vpath, p.got = r.v, r.vpath, true
		r.v, r.vpath = query.ABSENT, query.ABSENT
		r.sig, r.mode = .Go, .Ret
	case .Select:
		p := (^Input_Frame)(f)
		tail := f == m.stack.top
		t := truthy(r.v)
		query.release(h, r.v)
		query.release(h, r.vpath)
		r.v, r.vpath = query.ABSENT, query.ABSENT
		if !t {
			r.sig, r.mode = .Go, .Ret
			return
		}
		if tail {
			pin, ppath, pk := p.input, p.path, p.k
			p.input, p.path = query.ABSENT, query.ABSENT
			drop_frame(m, f)
			pop_frame(m)
			r.v, r.vpath, r.k = pin, ppath, pk
			return
		}
		r.v, r.vpath, r.k = query.retain(p.input), query.retain(p.path), p.k
	case .Path:
		emit_path(m, r, f)
	case .Arg:
		emit_arg(m, r, (^Input_Frame)(f))
	case .Update:
		emit_update(m, r, (^Input_Frame)(f))
	case .Update_Each:
		emit_update_each(m, r, (^Update_Frame)(f))
	}
}

// An output of a try's body, given on through an `Out` marker, so an error raised by what takes it is known to come from
// downstream.
@(private)
pass_through :: proc(m: ^Machine, r: ^Regs, owner: ^Frame) {
	o, s := push(m, Input_Frame, .Out, owner.k)
	if s != .Ok {
		query.release(m.h, r.v)
		query.release(m.h, r.vpath)
		r.v, r.vpath = query.ABSENT, query.ABSENT
		r.sig, r.mode = .Fail, .Ret
		return
	}
	o.owner = owner
	r.k = owner.k
}

// What the top frame does with signal `r.sig` from what ran above it.
@(private)
step_ret :: #force_inline proc(m: ^Machine, r: ^Regs, steps: ^int) {
	h := m.h
	f := m.stack.top
	sig := r.sig
	switch f.kind {
	case .Pipe, .If, .Bin_R, .Bin_L, .Neg, .Truth, .Select, .Path, .Update, .Key, .Format, .Reduce, .Foreach_Update:
		drop_frame(m, f)
		pop_frame(m)
	case .Comma:
		p := (^Comma_Frame)(f)
		if sig != .Go {
			env_release(m, p.env)
			query.release(h, p.input)
			query.release(h, p.path)
			pop_frame(m)
			return
		}
		r.n, r.input, r.path, r.env, r.k, r.track = p.n, p.input, p.path, p.env, p.k, p.track
		pop_frame(m)
		r.mode = .Eval
	case .Collect:
		c := (^Collect_Frame)(f)
		arr, k, track := c.arr, c.k, c.track
		pop_frame(m)
		if sig != .Go {
			query.release(h, arr)
			return
		}
		r.v, r.vpath, r.k, r.mode = arr, not_path_marker(m, arr) if track else query.ABSENT, k, .Emit
	case .Tally:
		count, k := (^Count_Frame)(f).left, f.k
		pop_frame(m)
		if sig == .Go {
			r.v, r.k, r.mode = query.int_value(count), k, .Emit
		}
	case .Iter:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_iter(m, r, (^Iter_Frame)(f))
	case .Range:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_range(m, r, (^Range_Frame)(f))
	case .Step:
		p := (^Step_Frame)(f)
		query.release(h, p.key)
		query.release(h, p.from)
		query.release(h, p.to)
		pop_frame(m)
	case .Alt:
		p := (^Input_Frame)(f)
		if sig != .Go || p.got {
			drop_frame(m, f)
			pop_frame(m)
			return
		}
		r.n, r.input, r.path, r.env, r.k, r.track = p.n.b, p.input, p.path, p.env, p.k, p.track
		pop_frame(m)
		r.mode = .Eval
	case .Try:
		resume_try(m, r, (^Input_Frame)(f))
	case .Out:
		o := (^Input_Frame)(f)
		if sig == .Fail && m.through == nil {
			m.through = o.owner
		}
		pop_frame(m)
	case .Label:
		label_id := (^Input_Frame)(f).i
		pop_frame(m)
		if sig == .Fail && is_label_break(h, label_id) {
			query.clear_error(h)
			r.sig = .Go
		}
	case .Limit:
		pop_frame(m)
		if sig == .Break && m.brk == f {
			r.sig = .Go
		}
	case .Skip, .Arg:
		pop_frame(m)
	case .Origin:
		of := (^Origin_Frame)(f)
		query.release(h, m.origin)
		m.origin = of.prev
		pop_frame(m)
	case .Gen:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_gen(m, r, f)
	case .Css:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_css(m, r, (^Css_Frame)(f))
	case .Embed:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_embed(m, r, (^Embed_Frame)(f))
	case .Cut:
		c := (^Input_Frame)(f)
		target := c.owner
		pop_frame(m)
		if sig == .Go {
			m.brk = target
			r.sig = .Break
		}
	case .Isempty:
		k, track := f.k, f.track
		pop_frame(m)
		if sig == .Go || sig == .Break && m.brk == f {
			v := query.bool_value(sig == .Go)
			r.v, r.vpath, r.k, r.mode = v, not_path_marker(m, v) if track else query.ABSENT, k, .Emit
		}
	case .Bind:
		resume_bind(m, r, (^Input_Frame)(f))
	case .Alternative:
		resume_alternative(m, r, (^Input_Frame)(f))
	case .Destruct:
		drop_destruct(m, (^Destruct_Frame)(f))
		pop_frame(m)
	case .Reduce_Update:
		pop_frame(m)
	case .Foreach:
		resume_fold(m, r, (^Input_Frame)(f))
	case .Args:
		drop_args(m, (^Args_Frame)(f))
		pop_frame(m)
	case .Update_Each:
		if steps^ >= 0 {
			m.steps = steps^
		}
		resume_update_each(m, r, (^Update_Frame)(f))
		if steps^ >= 0 {
			steps^ = m.steps
		}
	case .Last:
		p := (^Input_Frame)(f)
		v, vp, got, k := p.v, p.vpath, p.got, p.k
		pop_frame(m)
		if sig == .Go && got {
			r.v, r.vpath, r.k, r.mode = v, vp, k, .Emit
		} else {
			query.release(h, v)
			query.release(h, vp)
		}
	}
}

// Gives up what frame `f` owns, as it is popped with nothing taken out of it.
@(private)
drop_frame :: proc(m: ^Machine, f: ^Frame) {
	h := m.h
	#partial switch f.kind {
	case .Comma:
		p := (^Comma_Frame)(f)
		env_release(m, p.env)
		query.release(h, p.input)
		query.release(h, p.path)
	case .Pipe, .If, .Bin_R, .Bin_L, .Truth, .Neg, .Format, .Key, .Alt, .Try, .Bind, .Alternative, .Reduce, .Foreach,
	     .Foreach_Update, .Reduce_Update, .Path, .Last, .Select, .Update:
		p := (^Input_Frame)(f)
		env_release(m, p.env)
		query.release(h, p.input)
		query.release(h, p.path)
		query.release(h, p.v)
		query.release(h, p.vpath)
	case .Collect:
		query.release(h, (^Collect_Frame)(f).arr)
	case .Destruct:
		drop_destruct(m, (^Destruct_Frame)(f))
	case .Css:
		drop_css(m, (^Css_Frame)(f))
	case .Embed:
		drop_embed(m, (^Embed_Frame)(f))
	case .Origin:
		of := (^Origin_Frame)(f)
		query.release(h, of.prev)
	}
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

@(private)
is_label_break :: proc(h: ^query.Heap, id: int) -> bool {
	if h.err.kind != .Raised {
		return false
	}
	v := h.err.a
	if v.kind == .Object {
		es := query.entries_of(v)
		if len(es) != 1 || query.text_of(es[0].key) != "__jq" {
			return false
		}
		n, ok := query.as_i64(es[0].value)
		return ok && n == i64(id)
	}
	if query.type_of(v) != .Object || query.length_of(h, v) != 1 {
		return false
	}
	saved := query.take_error(h)
	mv, s := query.member(h, saved.a, "__jq")
	if s != .Ok || mv.kind == .Absent {
		query.clear_error(h)
		h.err = saved
		return false
	}
	n, ok := query.as_i64(mv)
	query.release(h, mv)
	h.err = saved
	return ok && n == i64(id)
}
