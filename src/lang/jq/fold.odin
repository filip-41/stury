package jq

import "base:intrinsics"
import "stury:lib/query"

// Fold execution (`reduce`, `foreach`).

// A start of a reduce or foreach: a fold over its source from state `r.v`.
@(private)
emit_fold_start :: proc(m: ^Machine, r: ^Regs, f: ^Input_Frame) {
	h := m.h
	init_path := r.vpath
	r.vpath = query.ABSENT
	run, s := push(m, Input_Frame, .Foreach, f.k)
	if s != .Ok {
		query.release(h, r.v)
		query.release(h, init_path)
		r.v = query.ABSENT
		r.sig, r.mode = .Fail, .Ret
		return
	}
	n := f.n
	fold_input: query.Value
	if n.kind == .Reduce {
		// Match jq 1.8.2's `DUPN` in `gen_reduce`: the first `INIT` value consumes the saved input, leaving `null` for any further `INIT` outputs.
		fold_input = f.input
		f.input = query.NULL
	} else {
		fold_input = query.retain(f.input)
	}
	run.n, run.v, run.path, run.input, run.track = n, r.v, init_path if f.track else query.ABSENT, fold_input, f.track
	if !f.track {
		query.release(h, init_path)
	}
	r.v = query.ABSENT
	e, es := new_env(m, f.env, int(n.slots), false)
	if es != .Ok {
		drop_frame(m, run)
		pop_frame(m)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	run.env = e
	r.n, r.input, r.path, r.env, r.k, r.track, r.mode = n.a, query.retain(fold_input), query.ABSENT, env_retain(f.env), run, false, .Eval
}

// Runs one fold update step for `run` with bound scope `e` (takes ownership of `e`).
@(private)
run_fold_update :: proc(m: ^Machine, r: ^Regs, run: ^Input_Frame, e: ^Env) {
	h := m.h
	n := run.n
	upd := n.c
	is_reduce := n.kind == .Reduce
	if is_reduce && !run.track && .Native in upd.flags {
		state := run.v
		run.v = query.NULL
		out, found, us := eval_native_maybe_origin(m, upd, state, e)
		env_release(m, e)
		if us != .Ok {
			r.sig, r.mode = .Fail, .Ret
			return
		}
		run.v = out if found else query.NULL
		r.sig, r.mode = .Go, .Ret
		return
	}
	u, ps := push(m, Input_Frame, .Reduce_Update if is_reduce else .Foreach_Update, nil)
	if ps != .Ok {
		env_release(m, e)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	state := run.v
	state_path := run.path if run.track else query.ABSENT
	run.v = query.NULL
	run.path = query.ABSENT
	u.owner = run
	if !is_reduce {
		u.env = env_retain(e)
	}
	if intrinsics.expect(m.track_origin, false) && query.has_doc_origin(state) {
		if push_origin(m, state, u) != .Ok {
			env_release(m, e)
			query.release(h, state)
			query.release(h, state_path)
			r.sig, r.mode = .Fail, .Ret
			return
		}
	}
	r.n, r.input, r.path, r.env, r.k, r.track, r.mode = upd, state, state_path, e, u, run.track, .Eval
}

@(private = "file")
ensure_unique_fold_env :: proc(m: ^Machine, run: ^Input_Frame) -> query.Status {
	if run.env.rc <= 1 {
		return .Ok
	}
	e := new_env(m, run.env.parent, int(run.n.slots), false) or_return
	env_release(m, run.env)
	run.env = e
	return .Ok
}

// An item of a fold's source: bound, then the update run on the state.
@(private)
emit_foreach_item :: proc(m: ^Machine, r: ^Regs, run: ^Input_Frame) {
	h := m.h
	query.release(h, r.vpath)
	n := run.n
	x := r.v
	r.v, r.vpath = query.ABSENT, query.ABSENT
	if len(n.patterns) == 1 && n.patterns[0].kind == .Var {
		if ensure_unique_fold_env(m, run) != .Ok {
			query.release(h, x)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		env_set(m, run.env, n.patterns[0].slot, x)
		if n.kind == .Reduce && !run.track && .Native in n.c.flags {
			state := run.v
			run.v = query.NULL
			out, found, us := eval_native_maybe_origin(m, n.c, state, run.env)
			if us != .Ok {
				r.sig, r.mode = .Fail, .Ret
				return
			}
			run.v = out if found else query.NULL
			r.sig, r.mode = .Go, .Ret
			return
		}
		run_fold_update(m, r, run, env_retain(run.env))
		return
	}
	if len(n.patterns) > 1 {
		g, ps := push(m, Input_Frame, .Alternative, run.k)
		if ps != .Ok {
			query.release(h, x)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		g.track, g.n, g.env, g.input, g.v, g.owner, g.i = run.track, n, env_retain(run.env.parent), query.retain(run.input), x, run, 0
		try_alternative(m, r, g)
		return
	}
	all_native := true
	for key in n.keys {
		if .Native not_in key.flags {
			all_native = false
			break
		}
	}
	if !all_native {
		e, s := new_env(m, run.env.parent, int(n.slots), false)
		if s != .Ok {
			query.release(h, x)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		init := [1]Destruct_Work{{p = n.patterns[0], v = x}}
		destructure_run(m, r, n, e, run.input, query.ABSENT, run.k, run.track, run, .Reduce if n.kind == .Reduce else .Foreach, init[:])
		return
	}
	if ensure_unique_fold_env(m, run) != .Ok {
		query.release(h, x)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	matched, s := destructure_sync(m, n.patterns[0], x, run.env, run.input)
	query.release(h, x)
	if s != .Ok || !matched {
		r.sig, r.mode = fail_status(s), .Ret
		return
	}
	run_fold_update(m, r, run, env_retain(run.env))
}

@(private)
resume_fold :: proc(m: ^Machine, r: ^Regs, run: ^Input_Frame) {
	if r.sig == .Go && run.n.kind == .Reduce {
		v, vp, k, track := run.v, run.path, run.k, run.track
		run.v, run.path = query.ABSENT, query.ABSENT
		drop_frame(m, run)
		pop_frame(m)
		r.v, r.vpath, r.k, r.mode = v, vp if track else query.ABSENT, k, .Emit
		return
	}
	drop_frame(m, run)
	pop_frame(m)
}
