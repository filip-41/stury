package jq

import "base:intrinsics"
import "base:runtime"
import "stury:lib/query"

// ---- Bindings and folds

@(private)
Destruct_Work :: struct {
	p:    ^Pattern,
	v:    query.Value, // held
	next: int, // an object pattern's next member
}

@(private)
Destruct_Mode :: enum u8 {
	Bind,
	Reduce,
	Foreach,
}

@(private)
Destruct_Frame :: struct {
	using frame: Frame,
	n:           ^Node,
	env:         ^Env,
	input:       query.Value,
	path:        query.Value,
	owner:       ^Input_Frame,
	cur_p:       ^Pattern,
	cur_v:       query.Value,
	cur_i:       int,
	rest:        []Destruct_Work,
	mode:        Destruct_Mode,
}

@(private)
clone_env :: proc(m: ^Machine, src: ^Env) -> (e: ^Env, status: query.Status) {
	e = new_env(m, src.parent, int(src.count), src.closures) or_return
	dst_slots, src_slots := env_slots(e), env_slots(src)
	for i in 0 ..< int(src.count) {
		dst_slots[i].value = query.retain(src_slots[i].value)
	}
	return e, .Ok
}

@(private)
emit_bind :: proc(m: ^Machine, r: ^Regs, f: ^Input_Frame) {
	h := m.h
	tail := (^Frame)(f) == m.stack.top
	n, fenv, finp, fpath, fk, ftrack := f.n, f.env, f.input, f.path, f.k, f.track
	query.release(h, r.vpath)
	x := r.v
	r.v, r.vpath = query.ABSENT, query.ABSENT
	if len(n.patterns) > 1 {
		if tail {
			pop_frame(m)
		} else {
			fenv, finp, fpath = env_retain(fenv), query.retain(finp), query.retain(fpath)
		}
		alternatives(m, r, n, fenv, finp, fpath, fk, ftrack, x)
		return
	}
	if tail {
		pop_frame(m)
	} else {
		fenv, finp, fpath = env_retain(fenv), query.retain(finp), query.retain(fpath)
	}
	e, s := new_env(m, fenv, int(n.slots), false)
	env_release(m, fenv)
	if s != .Ok {
		query.release(h, x)
		query.release(h, finp)
		query.release(h, fpath)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	if n.patterns[0].kind == .Var {
		env_set(m, e, n.patterns[0].slot, x)
		r.n, r.input, r.path, r.env, r.k, r.track, r.mode = n.b, finp, fpath, e, fk, ftrack, .Eval
		return
	}
	init := [1]Destruct_Work{{p = n.patterns[0], v = x}}
	destructure_run(m, r, n, e, finp, fpath, fk, ftrack, nil, .Bind, init[:])
	query.release(h, finp)
	query.release(h, fpath)
}

@(private)
resume_bind :: proc(m: ^Machine, r: ^Regs, f: ^Input_Frame) {
	drop_frame(m, f)
	pop_frame(m)
}

@(private)
alternatives :: proc(m: ^Machine, r: ^Regs, n: ^Node, env: ^Env, input, path: query.Value, k: ^Frame, track: bool, x: query.Value) {
	g, s := push(m, Input_Frame, .Alternative, k)
	if s != .Ok {
		env_release(m, env)
		query.release(m.h, input)
		query.release(m.h, path)
		query.release(m.h, x)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	g.track, g.n, g.env, g.input, g.path, g.v, g.i = track, n, env, input, path, x, 0
	try_alternative(m, r, g)
}

@(private)
try_alternative :: proc(m: ^Machine, r: ^Regs, g: ^Input_Frame) {
	h := m.h
	n := g.n
	is_fold := g.owner != nil
	mode := Destruct_Mode.Bind if !is_fold else (.Reduce if n.kind == .Reduce else .Foreach)
	for {
		e, s := new_env(m, g.env, int(n.slots), false)
		if s != .Ok {
			drop_frame(m, g)
			pop_frame(m)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		for k in 0 ..< int(n.slots) {
			env_slots(e)[k].value = query.NULL
		}
		init := [1]Destruct_Work{{p = n.patterns[g.i], v = query.retain(g.v)}}
		destructure_run(m, r, n, e, g.input, g.path, g, g.track, g, mode, init[:])
		if r.mode != .Ret || r.sig != .Fail {
			return
		}
		if g.i + 1 >= len(n.patterns) || is_fatal_error(h) {
			drop_frame(m, g)
			pop_frame(m)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		query.clear_error(h)
		g.i += 1
	}
}

@(private)
resume_alternative :: proc(m: ^Machine, r: ^Regs, g: ^Input_Frame) {
	if r.sig == .Fail && g.i + 1 < len(g.n.patterns) && !is_fatal_error(m.h) {
		query.clear_error(m.h)
		m.through = nil
		g.i += 1
		try_alternative(m, r, g)
		return
	}
	drop_frame(m, g)
	pop_frame(m)
}

// Validates object-pattern key and target and looks up `obj[key]`.
@(private = "file")
destruct_lookup_member :: proc(h: ^query.Heap, obj, key: query.Value) -> (query.Value, query.Status) {
	t := query.type_of(obj)
	if query.type_of(key) != .String || (t != .Object && t != .Null && t != .Absent) {
		return query.NULL, query.fail(h, .Types, .Index, obj, key)
	}
	return query.get(h, obj, key)
}

@(private = "file")
destruct_array_check :: proc(h: ^query.Heap, v: query.Value, n_elems: int) -> query.Status {
	t := query.type_of(v)
	if t != .Array && t != .Null && t != .Absent {
		return query.fail(h, .Types, .Index, v, query.int_value(i64(n_elems - 1)))
	}
	return .Ok
}

// Binds `x` by pattern `p` into the slots of `e` synchronously (all key expressions must be `.Native`).
@(private)
destructure_sync :: proc(m: ^Machine, p: ^Pattern, x: query.Value, e: ^Env, input: query.Value) -> (matched: bool, status: query.Status) {
	h := m.h
	if p.kind == .Var {
		env_set(m, e, p.slot, query.retain(x))
		return true, .Ok
	}
	inline_buf: [8]Destruct_Work
	sp := 1
	inline_buf[0] = {p = p, v = query.retain(x)}
	dyn: [dynamic]Destruct_Work
	defer {
		for w in inline_buf[:sp] {
			query.release(h, w.v)
		}
		for w in dyn {
			query.release(h, w.v)
		}
		delete(dyn)
	}
	push_w :: proc(h: ^query.Heap, inline_buf: ^[8]Destruct_Work, sp: ^int, dyn: ^[dynamic]Destruct_Work, w: Destruct_Work) -> query.Status {
		if len(dyn^) == 0 && sp^ < len(inline_buf) {
			inline_buf[sp^] = w
			sp^ += 1
			return .Ok
		}
		if dyn.allocator.procedure == nil {
			dyn^ = make([dynamic]Destruct_Work, 0, 16, h.allocator)
		}
		if _, err := append(dyn, w); err != nil {
			query.release(h, w.v)
			return query.fail(h, .Memory, .None)
		}
		return .Ok
	}
	for sp > 0 || len(dyn) > 0 {
		w: Destruct_Work
		if len(dyn) > 0 {
			w = pop(&dyn)
		} else {
			sp -= 1
			w = inline_buf[sp]
		}
		defer query.release(h, w.v)
		switch w.p.kind {
		case .Var:
			env_set(m, e, w.p.slot, query.retain(w.v))
		case .Array:
			destruct_array_check(h, w.v, len(w.p.elems)) or_return
			#reverse for sub, i in w.p.elems {
				v := query.get(h, w.v, query.int_value(i64(i))) or_return
				push_w(h, &inline_buf, &sp, &dyn, {p = sub, v = v}) or_return
			}
		case .Object:
			for i in w.next ..< len(w.p.members) {
				mem := w.p.members[i]
				key, found := eval_native(m, mem.key, query.retain(input), e.parent) or_return
				if !found {
					return false, .Ok
				}
				v, vs := destruct_lookup_member(h, w.v, key)
				query.release(h, key)
				if vs != .Ok {
					return false, vs
				}
				if mem.var != "" {
					env_set(m, e, mem.slot, query.retain(v))
				}
				if mem.pattern == nil {
					query.release(h, v)
					continue
				}
				if i + 1 < len(w.p.members) {
					push_w(h, &inline_buf, &sp, &dyn, {p = w.p, v = query.retain(w.v), next = i + 1}) or_return
				}
				push_w(h, &inline_buf, &sp, &dyn, {p = mem.pattern, v = v}) or_return
				break
			}
		}
	}
	return true, .Ok
}

// Runs destructuring work `init` (takes ownership of `e` and all `.v` in `init`), pausing onto a `Destruct_Frame`
// whenever a pattern key expression is not `.Native`, then dispatching to `mode` once all work items complete.
@(private)
destructure_run :: proc(m: ^Machine, r: ^Regs, n: ^Node, e: ^Env, input, path: query.Value, k: ^Frame, track: bool, owner: ^Input_Frame, mode: Destruct_Mode, init: []Destruct_Work) {
	h := m.h
	stack := make([dynamic]Destruct_Work, 0, max(len(init), 4), h.allocator)
	finished := false
	defer if !finished {
		for w in stack {
			query.release(h, w.v)
		}
		delete(stack)
		env_release(m, e)
	}
	push_s :: proc(h: ^query.Heap, stack: ^[dynamic]Destruct_Work, w: Destruct_Work) -> bool {
		if _, err := append(stack, w); err != nil {
			query.release(h, w.v)
			_ = query.fail(h, .Memory, .None)
			return false
		}
		return true
	}
	for w in init {
		if !push_s(h, &stack, w) {
			r.sig, r.mode = .Fail, .Ret
			return
		}
	}
	key_env := e if len(n.patterns) > 1 else e.parent
	for len(stack) > 0 {
		w := pop(&stack)
		switch w.p.kind {
		case .Var:
			env_set(m, e, w.p.slot, w.v)
		case .Array:
			defer query.release(h, w.v)
			if destruct_array_check(h, w.v, len(w.p.elems)) != .Ok {
				r.sig, r.mode = .Fail, .Ret
				return
			}
			#reverse for sub, i in w.p.elems {
				v, vs := query.get(h, w.v, query.int_value(i64(i)))
				if vs != .Ok || !push_s(h, &stack, {p = sub, v = v}) {
					r.sig, r.mode = .Fail, .Ret
					return
				}
			}
		case .Object:
			for i in w.next ..< len(w.p.members) {
				mem := w.p.members[i]
				if .Native not_in mem.key.flags {
					df, ps := push(m, Destruct_Frame, .Destruct, k)
					if ps != .Ok {
						query.release(h, w.v)
						r.sig, r.mode = .Fail, .Ret
						return
					}
					rest: []Destruct_Work
					if len(stack) > 0 {
						aerr: runtime.Allocator_Error
						rest, aerr = make([]Destruct_Work, len(stack), h.allocator)
						if aerr != nil {
							pop_frame(m)
							query.release(h, w.v)
							_ = query.fail(h, .Memory, .None)
							r.sig, r.mode = .Fail, .Ret
							return
						}
						copy(rest, stack[:])
					}
					delete(stack)
					finished = true
					df.track = track
					df.n, df.env, df.input, df.path, df.owner, df.mode = n, e, query.retain(input), query.retain(path), owner, mode
					df.cur_p, df.cur_v, df.cur_i, df.rest = w.p, w.v, i, rest
					r.n, r.input, r.path, r.env, r.k, r.track, r.mode = mem.key, query.retain(input), query.ABSENT, env_retain(key_env), df, false, .Eval
					return
				}
				key, found, s := eval_native(m, mem.key, query.retain(input), key_env)
				if s != .Ok || !found {
					query.release(h, w.v)
					r.sig, r.mode = fail_status(s), .Ret
					return
				}
				v, vs := destruct_lookup_member(h, w.v, key)
				query.release(h, key)
				if vs != .Ok {
					query.release(h, w.v)
					r.sig, r.mode = .Fail, .Ret
					return
				}
				if mem.var != "" {
					env_set(m, e, mem.slot, query.retain(v))
				}
				if mem.pattern == nil {
					query.release(h, v)
					continue
				}
				if i + 1 < len(w.p.members) && !push_s(h, &stack, {p = w.p, v = query.retain(w.v), next = i + 1}) {
					query.release(h, v)
					query.release(h, w.v)
					r.sig, r.mode = .Fail, .Ret
					return
				}
				if !push_s(h, &stack, {p = mem.pattern, v = v}) {
					query.release(h, w.v)
					r.sig, r.mode = .Fail, .Ret
					return
				}
				break
			}
			query.release(h, w.v)
		}
	}
	delete(stack)
	finished = true
	if mode == .Bind {
		r.n, r.input, r.path, r.env, r.k, r.track, r.mode = n.b, query.retain(input), query.retain(path), e, k, track, .Eval
		return
	}
	run := owner
	if owner != nil && owner.kind == .Alternative {
		owner.got = true
		run = (^Input_Frame)(owner.owner)
	}
	run_fold_update(m, r, run, e)
}

@(private)
emit_destruct :: proc(m: ^Machine, r: ^Regs, df: ^Destruct_Frame) {
	h := m.h
	query.release(h, r.vpath)
	key := r.v
	r.v, r.vpath = query.ABSENT, query.ABSENT
	defer query.release(h, key)
	v, vs := destruct_lookup_member(h, df.cur_v, key)
	if vs != .Ok {
		r.sig, r.mode = .Fail, .Ret
		return
	}
	e, es := clone_env(m, df.env)
	if es != .Ok {
		query.release(h, v)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	mem := df.cur_p.members[df.cur_i]
	if mem.var != "" {
		env_set(m, e, mem.slot, query.retain(v))
	}
	has_next := df.cur_i + 1 < len(df.cur_p.members)
	work, err := make([]Destruct_Work, len(df.rest) + int(has_next) + int(mem.pattern != nil), h.allocator)
	if err != nil {
		query.release(h, v)
		env_release(m, e)
		_ = query.fail(h, .Memory, .None)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	defer delete(work, h.allocator)
	idx := 0
	for w in df.rest {
		work[idx] = {p = w.p, v = query.retain(w.v), next = w.next}
		idx += 1
	}
	if has_next {
		work[idx] = {p = df.cur_p, v = query.retain(df.cur_v), next = df.cur_i + 1}
		idx += 1
	}
	if mem.pattern != nil {
		work[idx] = {p = mem.pattern, v = v}
		idx += 1
	} else {
		query.release(h, v)
	}
	destructure_run(m, r, df.n, e, df.input, df.path, df.k, df.track, df.owner, df.mode, work[:idx])
}

@(private)
drop_destruct :: proc(m: ^Machine, df: ^Destruct_Frame) {
	h := m.h
	env_release(m, df.env)
	query.release(h, df.input)
	query.release(h, df.path)
	query.release(h, df.cur_v)
	for w in df.rest {
		query.release(h, w.v)
	}
	delete(df.rest, h.allocator)
}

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
