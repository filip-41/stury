package jq

import "base:intrinsics"
import "stury:lib/query"

@(private)
try_tally_iterate :: #force_inline proc(m: ^Machine, r: ^Regs, n: ^Node, k: ^Frame, track: bool, v, vp: query.Value) -> bool {
	if !track && m.steps < 0 && ((k != nil && k.kind == .Tally) || (k == nil && m.count_mode)) {
		if cnt, ok := tally_container_length(m, n, v); ok {
			query.release(m.h, v)
			query.release(m.h, vp)
			add_tally_count(m, k, cnt)
			r.sig, r.mode = .Go, .Ret
			return true
		}
	}
	return false
}

// A frame's handling of output `r.v`.
@(private)
step_emit :: #force_inline proc(m: ^Machine, r: ^Regs, steps: ^int) {
	h := m.h
	f := r.k
	#partial switch f.kind {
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
				path_release(m, r.vpath)
				r.v, r.vpath = query.ABSENT, query.ABSENT
				r.sig, r.mode = .Fail, .Ret
				return
			}
		}
		r.n, r.input, r.path, r.env, r.k, r.track = pn, r.v, r.vpath, penv, pk, ptrack
		r.v, r.vpath, r.mode = query.ABSENT, query.ABSENT, .Eval
	case .Collect:
		c := (^Collect_Frame)(f)
		path_release(m, r.vpath)
		r.vpath = query.ABSENT
		s := query.append_owned(h, &c.arr, r.v)
		r.v = query.ABSENT
		r.sig, r.mode = fail_status(s), .Ret
	case .Tally:
		query.release(h, r.v)
		path_release(m, r.vpath)
		r.v, r.vpath = query.ABSENT, query.ABSENT
		(^Count_Frame)(f).left += 1
		r.sig, r.mode = .Go, .Ret
	case .If:
		p := (^Input_Frame)(f)
		tail := f == m.stack.top
		t := truthy(r.v)
		query.release(h, r.v)
		path_release(m, r.vpath)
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
		path_release(m, r.vpath)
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
		path_release(m, r.vpath)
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
		path_release(m, r.vpath)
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
		if p.n.kind == .Iterate && try_tally_iterate(m, r, p.n, p.k, p.track, r.v, r.vpath) {
			r.v, r.vpath = query.ABSENT, query.ABSENT
			return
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
			path_release(m, r.vpath)
			r.v, r.vpath = query.ABSENT, query.ABSENT
			r.sig, r.mode = .Go, .Ret
			return
		}
		p.got = true
		r.k = f.k
	case .Try:
		pass_through(m, r, f)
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
		path_release(m, run.path)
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
		path_release(m, run.path)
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
	case .Label, .Alternative, .Comma, .Iter, .Range, .Cut, .Gen, .Css, .Embed, .Args, .Origin, .Join_Emit, .Tostream:
		// These frames give their outputs straight to `k`: none is a `k` itself.
		r.k = f.k
	case .Limit:
		emit_limit(m, r, (^Count_Frame)(f))
	case .Skip:
		c := (^Count_Frame)(f)
		if c.left > 0 {
			c.left -= 1
			query.release(h, r.v)
			path_release(m, r.vpath)
			r.v, r.vpath = query.ABSENT, query.ABSENT
			r.sig, r.mode = .Go, .Ret
			return
		}
		r.k = f.k
	case .Isempty:
		query.release(h, r.v)
		path_release(m, r.vpath)
		r.v, r.vpath = query.ABSENT, query.ABSENT
		m.brk = f
		r.sig, r.mode = .Break, .Ret
	case .Last:
		p := (^Input_Frame)(f)
		query.release(h, p.v)
		path_release(m, p.vpath)
		p.v, p.vpath, p.got = r.v, r.vpath, true
		r.v, r.vpath = query.ABSENT, query.ABSENT
		r.sig, r.mode = .Go, .Ret
	case .Select:
		p := (^Input_Frame)(f)
		tail := f == m.stack.top
		t := truthy(r.v)
		query.release(h, r.v)
		path_release(m, r.vpath)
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
	case .Windows:
		emit_windows_stream(m, r, (^Window_Frame)(f))
	case .Moving_Avg:
		emit_moving_avg_stream(m, r, (^Moving_Avg_Frame)(f))
	case .Deltas:
		emit_deltas_stream(m, r, (^Delta_Frame)(f))
	}
}

// An output of a try's body, given on through an `Out` marker, so an error raised by what takes it is known to come from
// downstream.
@(private)
pass_through :: proc(m: ^Machine, r: ^Regs, owner: ^Frame) {
	o, s := push(m, Input_Frame, .Out, owner.k)
	if s != .Ok {
		query.release(m.h, r.v)
		path_release(m, r.vpath)
		r.v, r.vpath = query.ABSENT, query.ABSENT
		r.sig, r.mode = .Fail, .Ret
		return
	}
	o.owner = owner
	r.k = owner.k
}
