package jq

import "base:runtime"
import "stury:lib/query"

// Pattern bindings (`as`, `?//`) and iterative destructuring.

@(private)
Destruct_Work :: struct {
	p:      ^Pattern,
	v:      query.Value, // held
	next:   int, // an object pattern's next member
	locked: u64, // single-pattern object slots already bound (first binding wins)
}

@(private)
Destruct_Mode :: enum u8 {
	Sync,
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
	cur_locked:  u64,
	rest:        []Destruct_Work,
	mode:        Destruct_Mode,
}

@(private = "file")
pat_slot_mask :: proc(p: ^Pattern) -> u64 {
	if p == nil {
		return 0
	}
	switch p.kind {
	case .Var:
		return (u64(1) << p.slot) if p.slot < 64 else 0
	case .Array:
		mask: u64
		for sub in p.elems {
			mask |= pat_slot_mask(sub)
		}
		return mask
	case .Object:
		mask: u64
		for m in p.members {
			if m.var != "" && m.slot < 64 {
				mask |= u64(1) << m.slot
			}
			mask |= pat_slot_mask(m.pattern)
		}
		return mask
	}
	return 0
}

@(private = "file")
slot_is_locked :: #force_inline proc "contextless" (locked: u64, slot: u16) -> bool {
	return slot < 64 && (locked & (u64(1) << slot)) != 0
}

@(private = "file")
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
	path_release(m, r.vpath)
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
		path_release(m, fpath)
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
	path_release(m, fpath)
}

@(private)
resume_bind :: proc(m: ^Machine, r: ^Regs, f: ^Input_Frame) {
	drop_frame(m, f)
	pop_frame(m)
}

@(private = "file")
alternatives :: proc(m: ^Machine, r: ^Regs, n: ^Node, env: ^Env, input, path: query.Value, k: ^Frame, track: bool, x: query.Value) {
	g, s := push(m, Input_Frame, .Alternative, k)
	if s != .Ok {
		env_release(m, env)
		query.release(m.h, input)
		path_release(m, path)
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

@(private = "file")
push_work :: proc(h: ^query.Heap, inline_buf: ^[8]Destruct_Work, sp: ^int, dyn: ^[dynamic]Destruct_Work, w: Destruct_Work) -> query.Status {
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

// Binds `x` by pattern `p` into the slots of `e` synchronously (all key expressions must be `.Native`).
@(private)
destructure_sync :: proc(m: ^Machine, p: ^Pattern, x: query.Value, e: ^Env, input: query.Value) -> (matched: bool, status: query.Status) {
	if p.kind == .Var {
		env_set(m, e, p.slot, query.retain(x))
		return true, .Ok
	}
	init := [1]Destruct_Work{{p = p, v = query.retain(x)}}
	return destructure_exec(m, nil, nil, e, input, query.ABSENT, nil, false, nil, .Sync, init[:])
}

// Runs destructuring work `init` (takes ownership of `e` and all `.v` in `init`), pausing onto a `Destruct_Frame`
// whenever a pattern key expression is not `.Native`, then dispatching to `mode` once all work items complete.
@(private)
destructure_run :: proc(m: ^Machine, r: ^Regs, n: ^Node, e: ^Env, input, path: query.Value, k: ^Frame, track: bool, owner: ^Input_Frame, mode: Destruct_Mode, init: []Destruct_Work) {
	_, _ = destructure_exec(m, r, n, e, input, path, k, track, owner, mode, init)
}

@(private = "file")
destructure_exec :: proc(m: ^Machine, r: ^Regs, n: ^Node, e: ^Env, input, path: query.Value, k: ^Frame, track: bool, owner: ^Input_Frame, mode: Destruct_Mode, init: []Destruct_Work) -> (matched: bool, status: query.Status) {
	h := m.h
	sync := mode == .Sync
	inline_buf: [8]Destruct_Work
	sp := 0
	dyn: [dynamic]Destruct_Work
	finished := false
	defer if !finished {
		for w in inline_buf[:sp] {
			query.release(h, w.v)
		}
		for w in dyn {
			query.release(h, w.v)
		}
		delete(dyn)
		if !sync {
			env_release(m, e)
		}
	}
	fail_out :: #force_inline proc(r: ^Regs, sync: bool, sig: Signal, s: query.Status) -> (bool, query.Status) {
		if !sync {
			r.sig, r.mode = sig, .Ret
		}
		return false, s
	}
	for w in init {
		if s := push_work(h, &inline_buf, &sp, &dyn, w); s != .Ok {
			return fail_out(r, sync, .Fail, s)
		}
	}
	key_env := e if (!sync && len(n.patterns) > 1) else e.parent
	first_obj := sync || len(n.patterns) == 1
	for sp > 0 || len(dyn) > 0 {
		w: Destruct_Work
		if len(dyn) > 0 {
			w = pop(&dyn)
		} else {
			sp -= 1
			w = inline_buf[sp]
		}
		switch w.p.kind {
		case .Var:
			if first_obj && slot_is_locked(w.locked, w.p.slot) {
				query.release(h, w.v)
			} else {
				env_set(m, e, w.p.slot, w.v)
			}
		case .Array:
			defer query.release(h, w.v)
			if as := destruct_array_check(h, w.v, len(w.p.elems)); as != .Ok {
				return fail_out(r, sync, .Fail, as)
			}
			#reverse for sub, i in w.p.elems {
				v, vs := query.get(h, w.v, query.int_value(i64(i)))
				if vs != .Ok {
					return fail_out(r, sync, .Fail, vs)
				}
				if ps := push_work(h, &inline_buf, &sp, &dyn, {p = sub, v = v, locked = w.locked}); ps != .Ok {
					return fail_out(r, sync, .Fail, ps)
				}
			}
		case .Object:
			locked := w.locked
			for i in w.next ..< len(w.p.members) {
				mem := w.p.members[i]
				if !sync && .Native not_in mem.key.flags {
					df, ps := push(m, Destruct_Frame, .Destruct, k)
					if ps != .Ok {
						query.release(h, w.v)
						return fail_out(r, sync, .Fail, ps)
					}
					rest: []Destruct_Work
					total := sp + len(dyn)
					if total > 0 {
						aerr: runtime.Allocator_Error
						rest, aerr = make([]Destruct_Work, total, h.allocator)
						if aerr != nil {
							pop_frame(m)
							query.release(h, w.v)
							ms := query.fail(h, .Memory, .None)
							return fail_out(r, sync, .Fail, ms)
						}
						copy(rest[:sp], inline_buf[:sp])
						copy(rest[sp:], dyn[:])
					}
					delete(dyn)
					finished = true
					df.track = track
					df.n, df.env, df.input, df.path, df.owner, df.mode = n, e, query.retain(input), query.retain(path), owner, mode
					df.cur_p, df.cur_v, df.cur_i, df.cur_locked, df.rest = w.p, w.v, i, locked, rest
					r.n, r.input, r.path, r.env, r.k, r.track, r.mode = mem.key, query.retain(w.v), query.ABSENT, env_retain(key_env), df, false, .Eval
					return true, .Ok
				}
				key, found, s := eval_native(m, mem.key, query.retain(w.v), key_env)
				if s != .Ok || !found {
					query.release(h, w.v)
					return fail_out(r, sync, fail_status(s), s)
				}
				v, vs := destruct_lookup_member(h, w.v, key)
				query.release(h, key)
				if vs != .Ok {
					query.release(h, w.v)
					return fail_out(r, sync, .Fail, vs)
				}
				child_locked := locked
				if mem.var != "" {
					if !(first_obj && slot_is_locked(locked, mem.slot)) {
						env_set(m, e, mem.slot, query.retain(v))
					}
					if first_obj && mem.slot < 64 {
						child_locked |= u64(1) << mem.slot
					}
				}
				if mem.pattern == nil {
					locked = child_locked
					query.release(h, v)
					continue
				}
				if i + 1 < len(w.p.members) {
					next_locked := (child_locked | pat_slot_mask(mem.pattern)) if first_obj else 0
					if ps := push_work(h, &inline_buf, &sp, &dyn, {p = w.p, v = query.retain(w.v), next = i + 1, locked = next_locked}); ps != .Ok {
						query.release(h, v)
						query.release(h, w.v)
						return fail_out(r, sync, .Fail, ps)
					}
				}
				if ps := push_work(h, &inline_buf, &sp, &dyn, {p = mem.pattern, v = v, locked = child_locked}); ps != .Ok {
					query.release(h, w.v)
					return fail_out(r, sync, .Fail, ps)
				}
				break
			}
			query.release(h, w.v)
		}
	}
	delete(dyn)
	finished = true
	if sync {
		return true, .Ok
	}
	if mode == .Bind {
		r.n, r.input, r.path, r.env, r.k, r.track, r.mode = n.b, query.retain(input), query.retain(path), e, k, track, .Eval
		return true, .Ok
	}
	run := owner
	if owner != nil && owner.kind == .Alternative {
		owner.got = true
		run = (^Input_Frame)(owner.owner)
	}
	run_fold_update(m, r, run, e)
	return true, .Ok
}

@(private)
emit_destruct :: proc(m: ^Machine, r: ^Regs, df: ^Destruct_Frame) {
	h := m.h
	path_release(m, r.vpath)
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
	first_obj := len(df.n.patterns) == 1
	child_locked := df.cur_locked
	if mem.var != "" {
		if !(first_obj && slot_is_locked(df.cur_locked, mem.slot)) {
			env_set(m, e, mem.slot, query.retain(v))
		}
		if first_obj && mem.slot < 64 {
			child_locked |= u64(1) << mem.slot
		}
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
		work[idx] = {p = w.p, v = query.retain(w.v), next = w.next, locked = w.locked}
		idx += 1
	}
	if has_next {
		next_locked := (child_locked | pat_slot_mask(mem.pattern)) if first_obj else 0
		work[idx] = {p = df.cur_p, v = query.retain(df.cur_v), next = df.cur_i + 1, locked = next_locked}
		idx += 1
	}
	if mem.pattern != nil {
		work[idx] = {p = mem.pattern, v = v, locked = child_locked}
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
	path_release(m, df.path)
	query.release(h, df.cur_v)
	for w in df.rest {
		query.release(h, w.v)
	}
	delete(df.rest, h.allocator)
}
