package jq

import "base:intrinsics"
import "core:math"
import "stury:lib/query"

// Relational join helpers: native `query.Hash_Index` builders (pure-jq helpers live in `PRELUDE_DEFS`).

Join_Index_Mode :: enum u8 {
	First, // keep first row per key
	Last,  // keep last row per key
	Group, // keep all matching rows as an array per key
}

// Compiles jq source `src` with relational join helpers in scope (now always available via `PRELUDE_DEFS`).
compile_with_joins :: proc(src: string, opts: Compile_Options = {}, allocator := context.allocator) -> (prog: ^Program, errors: []Compile_Error) {
	return compile(src, opts, allocator)
}

@(private = "file")
First_Runner :: struct {
	run:   Run,
	val:   query.Value,
	found: bool,
}

// Evaluates `fr.run` on borrowed `input`, returning its first emitted value (`found = false` if empty).
// When the body is `.Native` with no step budget, cancel flag, or origin tracking, evaluates directly via `eval_native`.
@(private = "file")
eval_first_runner :: proc(fr: ^First_Runner, input: query.Value) -> (val: query.Value, found: bool, status: query.Status) {
	m := &fr.run.m
	h := m.h
	if h.tainted {
		return query.ABSENT, false, .Error
	}
	if .Native in m.prog.body.flags && m.budget == 0 && m.cancel == nil && !m.prog.uses_where && (m.hooks == nil || m.hooks.place == nil) {
		m.steps = -1
		v, ok, s := eval_native(m, m.prog.body, query.retain(input), nil)
		if h.tainted {
			if ok {
				query.release(h, v)
			}
			return query.ABSENT, false, .Error
		}
		if s != .Ok {
			return query.ABSENT, false, .Error
		}
		if ok && query.value_has_partial(v) {
			h.tainted = true
			query.release(h, v)
			return query.ABSENT, false, .Error
		}
		return v if ok else query.ABSENT, ok, .Ok
	}
	on_val :: proc(data: rawptr, v: query.Value, _: ^query.Heap) -> bool {
		r := (^First_Runner)(data)
		r.val, r.found = v, true
		return false
	}
	fr.val, fr.found = query.ABSENT, false
	end := run_value(&fr.run, query.retain(input), on_val, fr)
	out_val, out_found := fr.val, fr.found
	fr.val, fr.found = query.ABSENT, false
	if h.tainted || end == .Tainted || end == .Failed {
		if out_found {
			query.release(h, out_val)
		}
		if end == .Tainted {
			h.tainted = true
		}
		return query.ABSENT, false, .Error
	}
	return out_val if out_found else query.ABSENT, out_found, .Ok
}

// Evaluates `prog` on borrowed `input`, returning its first emitted value (`found = false` if empty).
eval_first :: proc(prog: ^Program, h: ^query.Heap, input: query.Value, hooks: ^Hooks = nil, globals: []query.Value = nil, steps := 0) -> (val: query.Value, found: bool, status: query.Status) {
	if prog == nil || h == nil {
		return query.ABSENT, false, .Error
	}
	fr: First_Runner
	run_init(&fr.run, prog, h, globals, hooks, steps)
	defer run_destroy(&fr.run)
	return eval_first_runner(&fr, input)
}

// Builds a native `query.Hash_Index` over `right_collection` using compiled jq key filter `key_prog`.
@(require_results)
join_index_build :: proc(h: ^query.Heap, right_collection: query.Value, key_prog: ^Program, hooks: ^Hooks = nil, globals: []query.Value = nil, steps := 0) -> (idx: query.Hash_Index, status: query.Status) {
	if h == nil || key_prog == nil {
		return {}, .Error
	}
	fr: First_Runner
	run_init(&fr.run, key_prog, h, globals, hooks, steps)
	defer run_destroy(&fr.run)

	extract :: proc(raw_ctx: rawptr, _: ^query.Heap, row: query.Value) -> (query.Value, bool, query.Status) {
		return eval_first_runner((^First_Runner)(raw_ctx), row)
	}
	return query.hash_index_build(h, right_collection, extract, &fr)
}

@(private = "file")
is_nan_value :: proc(h: ^query.Heap, v: query.Value) -> (nan: bool, status: query.Status) {
	if query.type_of(v) != .Number || v.kind == .Int || v.kind == .Big {
		return false, .Ok
	}
	if v.kind == .Double {
		return math.is_nan(v.f), .Ok
	}
	num := query.number_of(h, v) or_return
	defer query.release(h, num)
	return num.kind == .Double && math.is_nan(num.f), .Ok
}

// Builds a key-indexed `query.Value` lookup object `{key_text: row}` (or `{key_text: [rows]}` under `.Group`).
@(require_results)
join_lookup_object :: proc(h: ^query.Heap, right_collection: query.Value, key_prog: ^Program, mode := Join_Index_Mode.Last, hooks: ^Hooks = nil, globals: []query.Value = nil, steps := 0) -> (res: query.Value, status: query.Status) {
	if h == nil || key_prog == nil {
		return query.NULL, .Error
	}
	fr: First_Runner
	run_init(&fr.run, key_prog, h, globals, hooks, steps)
	defer run_destroy(&fr.run)

	if mode != .First {
		extract :: proc(raw_ctx: rawptr, hp: ^query.Heap, row: query.Value) -> (query.Value, bool, query.Status) {
			v, found, ks := eval_first_runner((^First_Runner)(raw_ctx), row)
			if ks != .Ok || !found || v.kind == .Absent {
				query.release(hp, v)
				return query.ABSENT, false, ks
			}
			nan, ns := is_nan_value(hp, v)
			if ns != .Ok || nan {
				query.release(hp, v)
				return query.ABSENT, false, ns
			}
			return v, true, .Ok
		}
		return query.index_by(h, right_collection, extract, &fr, mode == .Group)
	}

	if ct := query.type_of(right_collection); ct != .Array && ct != .Object {
		return query.NULL, query.fail(h, .Types, .Iterate, right_collection)
	}
	obj := query.make_object(h, query.length_of(h, right_collection)) or_return
	defer if status != .Ok {
		query.release(h, obj)
	}
	cur := query.cursor_open(h, right_collection) or_return
	defer query.cursor_close(&cur)

	for {
		mk, row, more := query.cursor_next(h, &cur) or_return
		query.release(h, mk)
		if !more {
			break
		}
		raw_key, found, ks := eval_first_runner(&fr, row)
		if ks != .Ok || !found || raw_key.kind == .Absent {
			query.release(h, row)
			query.release(h, raw_key)
			if ks != .Ok {
				return query.NULL, ks
			}
			continue
		}
		kstr, cs := query.canonical_index_key(h, raw_key)
		query.release(h, raw_key)
		if cs != .Ok || kstr.kind == .Absent {
			query.release(h, row)
			if cs != .Ok {
				return query.NULL, cs
			}
			continue
		}
		if query.has_member(h, obj, query.text_of(kstr)) {
			query.release(h, kstr)
			query.release(h, row)
			continue
		}
		query.object_put(h, &obj, kstr, row) or_return
	}
	return obj, .Ok
}

// Hash-join probe over `left_collection` using pre-built `right_idx`.
@(require_results)
join_hash_eval :: proc(h: ^query.Heap, left_collection: query.Value, right_idx: ^query.Hash_Index, left_key_prog: ^Program, kind := query.Join_Kind.Inner, combine := query.Join_Combine.Pair, hooks: ^Hooks = nil, globals: []query.Value = nil, steps := 0) -> (res: query.Value, status: query.Status) {
	if h == nil || right_idx == nil || left_key_prog == nil {
		return query.NULL, .Error
	}
	if lt := query.type_of(left_collection); lt != .Array && lt != .Object {
		return query.NULL, query.fail(h, .Types, .Iterate, left_collection)
	}
	out := query.make_array(h, query.length_of(h, left_collection)) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	fr: First_Runner
	run_init(&fr.run, left_key_prog, h, globals, hooks, steps)
	defer run_destroy(&fr.run)

	cur := query.cursor_open(h, left_collection) or_return
	defer query.cursor_close(&cur)

	emit_row :: proc(h: ^query.Heap, out: ^query.Value, lrow, rrow: query.Value, matched: bool, combine: query.Join_Combine) -> query.Status {
		joined := query.join_combine_rows(h, lrow, rrow, matched, combine) or_return
		return query.append_owned(h, out, joined)
	}

	for {
		mk, lrow, more := query.cursor_next(h, &cur) or_return
		query.release(h, mk)
		if !more {
			break
		}
		defer query.release(h, lrow)
		lkey, found, ks := eval_first_runner(&fr, lrow)
		defer query.release(h, lkey)
		if ks != .Ok {
			return query.NULL, ks
		}
		matches: []query.Value
		if found && lkey.kind != .Absent {
			matches = query.hash_index_lookup(right_idx, lkey) or_return
		}
		if kind >= .Semi {
			if (len(matches) > 0) == (kind == .Semi) {
				query.append_owned(h, &out, query.retain(lrow)) or_return
			}
			continue
		}
		if len(matches) == 0 {
			if kind == .Left {
				emit_row(h, &out, lrow, query.ABSENT, false, combine) or_return
			}
			continue
		}
		for rrow in matches {
			emit_row(h, &out, lrow, rrow, true, combine) or_return
		}
	}
	return out, .Ok
}

// ---- Native fast path for prelude `hash_join/3`, `left_join/3`, `semi_join/3`, `anti_join/3`

@(private)
Join_Emit_Frame :: struct {
	using frame: Frame,
	left:        query.Value,
	matches:     query.Value,
	idx:         int,
}

@(private)
drop_join_emit :: proc(m: ^Machine, f: ^Join_Emit_Frame) {
	query.release(m.h, f.left)
	query.release(m.h, f.matches)
	f.left = query.ABSENT
	f.matches = query.ABSENT
}

@(private)
resume_join_emit :: #force_no_inline proc(m: ^Machine, r: ^Regs, f: ^Join_Emit_Frame, steps: ^int) {
	if r.sig == .Go && intrinsics.expect(steps^ >= 0, false) {
		if steps^ == 0 && !step_refill(m, steps) {
			drop_join_emit(m, f)
			pop_frame(m)
			over_budget(m, r)
			return
		}
		steps^ -= 1
	}
	items := query.items_of(f.matches)
	if r.sig != .Go || f.idx >= len(items) {
		drop_join_emit(m, f)
		pop_frame(m)
		return
	}
	rrow := items[f.idx]
	f.idx += 1
	pair, pst := query.join_combine_rows(m.h, f.left, rrow, true, .Pair)
	if pst != .Ok {
		drop_join_emit(m, f)
		pop_frame(m)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	r.v, r.vpath, r.k, r.mode = pair, query.ABSENT, f.k, .Emit
}

@(private = "file")
eval_jq_join_key :: proc(m: ^Machine, key_node: ^Node, key_env: ^Env, row: query.Value) -> (key: query.Value, has_key: bool, sig: Signal) {
	h := m.h
	if .Native in key_node.flags {
		v, found, st := eval_native(m, key_node, query.retain(row), key_env)
		if h.tainted {
			if found {
				query.release(h, v)
			}
			return query.ABSENT, false, .Taint
		}
		if st != .Ok {
			return query.ABSENT, false, .Fail
		}
		if !found {
			return query.ABSENT, false, .Go
		}
		nan, ns := is_nan_value(h, v)
		if ns != .Ok {
			query.release(h, v)
			return query.ABSENT, false, .Taint if h.tainted else .Fail
		}
		if nan {
			query.release(h, v)
			return query.ABSENT, false, .Go
		}
		return v, true, .Go
	}

	Key_Ctx :: struct {
		h:       ^query.Heap,
		key:     query.Value,
		has_key: bool,
		err:     bool,
	}
	ctx := Key_Ctx{h = h, key = query.ABSENT}
	on_key_cb :: proc(data: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
		c := (^Key_Ctx)(data)
		nan, ns := is_nan_value(hp, v)
		if ns != .Ok {
			query.release(hp, v)
			c.err = true
			return false
		}
		if nan {
			query.release(hp, v)
			return true
		}
		c.key = v
		c.has_key = true
		return false
	}

	saved_out, saved_out_data := m.out, m.out_data
	saved_brk, saved_count := m.brk, m.count_mode
	defer {
		m.out, m.out_data = saved_out, saved_out_data
		m.brk, m.count_mode = saved_brk, saved_count
	}
	m.out, m.out_data = on_key_cb, &ctx
	m.brk, m.count_mode = nil, false

	dsig := drive(m, key_node, query.retain(row), key_env)
	if h.tainted || dsig == .Taint {
		query.release(h, ctx.key)
		return query.ABSENT, false, .Taint
	}
	if dsig == .Halt {
		query.release(h, ctx.key)
		return query.ABSENT, false, .Halt
	}
	if dsig == .Fail || ctx.err {
		query.release(h, ctx.key)
		return query.ABSENT, false, .Fail
	}
	return ctx.key, ctx.has_key, .Go
}

@(private = "file")
Jq_Join_Extract_Ctx :: struct {
	m:    ^Machine,
	node: ^Node,
	env:  ^Env,
	sig:  Signal,
}

@(private = "file")
jq_join_key_extract :: proc(raw_ctx: rawptr, _: ^query.Heap, row: query.Value) -> (query.Value, bool, query.Status) {
	c := (^Jq_Join_Extract_Ctx)(raw_ctx)
	if !step_tick(c.m) {
		c.sig = .Halt
		return query.ABSENT, false, .Error
	}
	key, has_key, sig := eval_jq_join_key(c.m, c.node, c.env, row)
	c.sig = sig
	if sig != .Go {
		return query.ABSENT, false, .Error
	}
	return key, has_key, .Ok
}

@(private = "file")
jq_join_lookup :: proc(m: ^Machine, idx: ^query.Hash_Index, lk_node: ^Node, lk_env: ^Env, lrow: query.Value) -> (matches: []query.Value, sig: Signal) {
	if !step_tick(m) {
		return nil, .Halt
	}
	lkey, has_lkey, lsig := eval_jq_join_key(m, lk_node, lk_env, lrow)
	if lsig != .Go {
		return nil, lsig
	}
	if !has_lkey {
		return nil, .Go
	}
	mst: query.Status
	matches, mst = query.hash_index_lookup(idx, lkey)
	query.release(m.h, lkey)
	if mst != .Ok {
		return nil, .Taint if m.h.tainted else .Fail
	}
	return matches, .Go
}

@(private = "file")
jq_join_append_matches :: proc(m: ^Machine, out: ^query.Value, kind: query.Join_Kind, lrow: query.Value, matches: []query.Value) -> Signal {
	h := m.h
	if kind == .Semi || kind == .Anti {
		if (len(matches) > 0) == (kind == .Semi) {
			if query.append_owned(h, out, query.retain(lrow)) != .Ok {
				return .Taint if h.tainted else .Fail
			}
		}
		return .Go
	}
	if len(matches) == 0 {
		if kind == .Left {
			pair, pst := query.join_combine_rows(h, lrow, query.ABSENT, false, .Pair)
			if pst != .Ok || query.append_owned(h, out, pair) != .Ok {
				return .Taint if h.tainted else .Fail
			}
		}
		return .Go
	}
	for rrow, mi in matches {
		if (mi & 63) == 63 && !step_tick(m) {
			return .Halt
		}
		pair, pst := query.join_combine_rows(h, lrow, rrow, true, .Pair)
		if pst != .Ok || query.append_owned(h, out, pair) != .Ok {
			return .Taint if h.tainted else .Fail
		}
	}
	return .Go
}

// Fast native `query.Hash_Index` path for prelude `hash_join/3`, `left_join/3`, `semi_join/3`, `anti_join/3`.
@(private)
eval_join_fast :: #force_no_inline proc(m: ^Machine, r: ^Regs, fn: ^Func, n: ^Node) -> bool {
	if r.track || m.track_origin || len(n.args) != 3 || .Native not_in n.args[0].flags {
		return false
	}
	kind: query.Join_Kind
	switch fn.name {
	case "hash_join": kind = .Inner
	case "left_join": kind = .Left
	case "semi_join": kind = .Semi
	case "anti_join": kind = .Anti
	case:
		return false
	}

	h := m.h
	if !step_tick(m) {
		finish(m, r, .Halt)
		return true
	}
	right_val, rfound, rst := eval_native(m, n.args[0], query.retain(r.input), r.env)
	if h.tainted {
		if rfound {
			query.release(h, right_val)
		}
		finish(m, r, .Taint)
		return true
	}
	if rst != .Ok {
		finish(m, r, .Fail)
		return true
	}
	if !rfound {
		finish(m, r, .Go)
		return true
	}
	defer query.release(h, right_val)

	lk_node, lk_env := closure_target(n.args[1], r.env)
	rk_node, rk_env := closure_target(n.args[2], r.env)
	rctx := Jq_Join_Extract_Ctx{m = m, node = rk_node, env = rk_env, sig = .Go}
	idx, bs := query.hash_index_build(h, right_val, jq_join_key_extract, &rctx)
	if bs != .Ok {
		finish(m, r, rctx.sig if rctx.sig != .Go else (.Taint if h.tainted else .Fail))
		return true
	}
	defer query.hash_index_destroy(&idx)

	if query.type_of(r.input) == .Array {
		ln := query.length_of(h, r.input)
		if h.tainted {
			finish(m, r, .Taint)
			return true
		}
		out, ost := query.make_array(h, ln)
		if ost != .Ok {
			finish(m, r, .Taint if h.tainted else .Fail)
			return true
		}
		out_owned := true
		defer if out_owned {
			query.release(h, out)
		}

		lcur, lcst := query.cursor_open(h, r.input)
		if h.tainted || lcst != .Ok {
			query.cursor_close(&lcur)
			finish(m, r, .Taint if h.tainted else .Fail)
			return true
		}
		defer query.cursor_close(&lcur)

		for {
			lk, lrow, more, lnst := query.cursor_next(h, &lcur)
			query.release(h, lk)
			if h.tainted || lnst != .Ok {
				query.release(h, lrow)
				finish(m, r, .Taint if h.tainted else .Fail)
				return true
			}
			if !more {
				break
			}
			matches, lsig := jq_join_lookup(m, &idx, lk_node, lk_env, lrow)
			if lsig == .Go {
				lsig = jq_join_append_matches(m, &out, kind, lrow, matches)
			}
			query.release(h, lrow)
			if lsig != .Go {
				finish(m, r, lsig)
				return true
			}
		}
		out_owned = false
		value_out(m, r, out)
		return true
	}

	// Single non-array left input (`_join_rows` emits `0..K` streaming outputs).
	matches, lsig := jq_join_lookup(m, &idx, lk_node, lk_env, r.input)
	if lsig != .Go {
		finish(m, r, lsig)
		return true
	}
	if kind == .Semi || kind == .Anti {
		if (len(matches) > 0) == (kind == .Semi) {
			value_out(m, r, query.retain(r.input))
		} else {
			finish(m, r, .Go)
		}
		return true
	}
	if len(matches) <= 1 {
		if len(matches) == 0 && kind != .Left {
			finish(m, r, .Go)
			return true
		}
		matched := len(matches) == 1
		pair, pst := query.join_combine_rows(h, r.input, matches[0] if matched else query.ABSENT, matched, .Pair)
		if pst != .Ok {
			finish(m, r, .Taint if h.tainted else .Fail)
		} else {
			value_out(m, r, pair)
		}
		return true
	}

	marr, mst := query.make_array(h, len(matches))
	if mst != .Ok {
		finish(m, r, .Taint if h.tainted else .Fail)
		return true
	}
	for rrow in matches {
		if query.append_owned(h, &marr, query.retain(rrow)) != .Ok {
			query.release(h, marr)
			finish(m, r, .Taint if h.tainted else .Fail)
			return true
		}
	}
	f := push_or_fail(m, r, Join_Emit_Frame, .Join_Emit)
	if f == nil {
		query.release(h, marr)
		return true
	}
	f.left = r.input
	f.matches = marr
	f.idx = 0
	r.input = query.ABSENT
	query.release(h, r.path)
	r.path = query.ABSENT
	env_release(m, r.env)
	r.env = nil
	r.sig = .Go
	steps := m.steps
	resume_join_emit(m, r, f, &steps)
	m.steps = steps
	return true
}
