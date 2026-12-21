package jq

import "base:intrinsics"
import "core:math"
import "core:strconv"
import "stury:lib/query"

// Native fast path for prelude `hash_join/3`, `left_join/3`, `semi_join/3`, `anti_join/3`.

@(private)
Join_Kind :: enum u8 {
	Inner,
	Left,
	Semi,
	Anti,
}

// Canonical numeric join key matching `query.Hash_Index` (`-0.0` -> `"n:0"`, integral f64 in `i64` range -> exact `i64`).
@(private)
v_join_num_key :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	if query.is_nan_value(x) {
		return query.NULL, .Ok
	}
	if iv, ok := query.as_i64(x); ok {
		buf: [24]u8
		buf[0], buf[1] = 'n', ':'
		s := strconv.write_int(buf[2:], iv, 10)
		return query.text_value(m.h, string(buf[:2 + len(s)]))
	}
	if x.kind != .Big && !((x.kind == .Node || x.kind == .Overlay) && query.is_integer(x)) {
		if f := query.as_f64(x); math.is_inf(f, 0) {
			return query.text_borrowed("n:inf" if f > 0 else "n:-inf"), .Ok
		}
	}
	out := make([dynamic]u8, 0, 32, m.h.allocator)
	defer delete(out)
	append(&out, "n:")
	if query.write_json(m.h, &out, x, {double = jq_double, too_deep = TOO_DEEP}) != .Ok {
		return query.NULL, .Error
	}
	return query.text_value(m.h, string(out[:]))
}

// Builds `[left, right]` (or `[left, null]` when `!has_right` under a left outer join).
@(private, require_results)
join_pair :: #force_inline proc(h: ^query.Heap, left, right: query.Value, has_right: bool) -> (res: query.Value, status: query.Status) {
	arr := query.make_array(h, 2) or_return
	defer if status != .Ok {
		query.release(h, arr)
	}
	query.append_owned(h, &arr, query.retain(left)) or_return
	query.append_owned(h, &arr, query.retain(right) if has_right else query.NULL) or_return
	return arr, .Ok
}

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
	pair, pst := join_pair(m.h, f.left, rrow, true)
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
		if query.is_nan_value(v) {
			query.release(h, v)
			return query.ABSENT, false, .Go
		}
		return v, true, .Go
	}

	Key_Ctx :: struct {
		h:       ^query.Heap,
		key:     query.Value,
		has_key: bool,
	}
	ctx := Key_Ctx{h = h, key = query.ABSENT}
	on_key_cb :: proc(data: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
		c := (^Key_Ctx)(data)
		if query.is_nan_value(v) {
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
	if dsig == .Fail {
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
jq_join_append_matches :: proc(m: ^Machine, out: ^query.Value, kind: Join_Kind, lrow: query.Value, matches: []query.Value) -> Signal {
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
			pair, pst := join_pair(h, lrow, query.ABSENT, false)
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
		pair, pst := join_pair(h, lrow, rrow, true)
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
	kind: Join_Kind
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
		pair, pst := join_pair(h, r.input, matches[0] if matched else query.ABSENT, matched)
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
	path_release(m, r.path)
	r.path = query.ABSENT
	env_release(m, r.env)
	r.env = nil
	r.sig = .Go
	steps := m.steps
	resume_join_emit(m, r, f, &steps)
	m.steps = steps
	return true
}
