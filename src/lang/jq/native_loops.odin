package jq

import "base:intrinsics"
import "stury:lib/core/tape"
import "stury:lib/query"

// Emits one value `y` (taken) from `native_stream_map` into `r.k` (`nil`, `.Collect`, or `.Tally`).
@(private = "file")
stream_emit_item :: #force_inline proc(m: ^Machine, r: ^Regs, y: query.Value) -> (sig: Signal, stop: bool) {
	if r.k == nil {
		if m.count_mode {
			query.release(m.h, y)
			m.out_count += 1
			return .Go, false
		}
		if query.value_has_partial(y) && !m.allow_partial_output {
			m.h.tainted = true
			query.release(m.h, y)
			return .Taint, true
		}
		if !m.out(m.out_data, y, m.h) {
			m.brk = nil
			return .Break, true
		}
		return .Go, false
	}
	if r.k.kind == .Collect {
		c := (^Collect_Frame)(r.k)
		if query.append_owned(m.h, &c.arr, y) != .Ok {
			return .Fail, true
		}
		return .Go, false
	}
	query.release(m.h, y)
	(^Count_Frame)(r.k).left += 1
	return .Go, false
}

// Fused streaming loop for `t[] | f` with `t` and `f` `.Native`, `!r.track`, and `r.k` in {`nil`, `.Collect`, `.Tally`}.
@(private)
native_stream_map :: #force_no_inline proc(m: ^Machine, r: ^Regs, it, t, f: ^Node) {
	h := m.h
	inp, env := r.input, r.env
	r.input, r.env = query.ABSENT, nil
	query.release(h, r.path)
	r.path = query.ABSENT
	defer env_release(m, env)

	of, og := native(m, t, inp, env)
	if h.tainted {
		if og == .Value {
			query.release(h, of)
		}
		r.sig, r.mode = .Taint, .Ret
		return
	}
	if og != .Value {
		r.sig, r.mode = .Fail if og == .Failed else .Go, .Ret
		return
	}
	defer query.release(h, of)
	if tt := query.type_of(of); tt != .Array && tt != .Object {
		if .Opt in it.flags {
			r.sig, r.mode = .Go, .Ret
			return
		}
		_ = query.fail(h, .Types, .Iterate, of)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	if of.kind == .Array {
		for x in query.items_of(of) {
			if !step_tick(m) {
				r.sig, r.mode = .Halt, .Ret
				return
			}
			y, yg := native_maybe_origin(m, f, query.retain(x), env)
			if h.tainted {
				if yg == .Value {
					query.release(h, y)
				}
				r.sig, r.mode = .Taint, .Ret
				return
			}
			if yg == .None {
				continue
			}
			if yg == .Failed {
				r.sig, r.mode = .Fail, .Ret
				return
			}
			if sig, stop := stream_emit_item(m, r, y); stop {
				r.sig, r.mode = sig, .Ret
				return
			}
		}
		r.sig, r.mode = .Go, .Ret
		return
	}
	if d, start, end, ok := can_walk_node_array(of); ok {
		for child := start; child < end; child = tape.node_after(&d.doc, child) {
			if !step_tick(m) {
				r.sig, r.mode = .Halt, .Ret
				return
			}
			x, xs := fast_node_at(h, d, child)
			if xs != .Ok {
				r.sig, r.mode = .Fail, .Ret
				return
			}
			y, yg := native_maybe_origin(m, f, x, env)
			if h.tainted {
				if yg == .Value {
					query.release(h, y)
				}
				r.sig, r.mode = .Taint, .Ret
				return
			}
			if yg == .None {
				continue
			}
			if yg == .Failed {
				r.sig, r.mode = .Fail, .Ret
				return
			}
			if sig, stop := stream_emit_item(m, r, y); stop {
				r.sig, r.mode = sig, .Ret
				return
			}
		}
		r.sig, r.mode = .Go, .Ret
		return
	}
	c, cs := query.cursor_open(h, of)
	if cs != .Ok {
		r.sig, r.mode = .Fail, .Ret
		return
	}
	defer query.cursor_close(&c)
	for {
		if !step_tick(m) {
			r.sig, r.mode = .Halt, .Ret
			return
		}
		key, x, more, s := query.cursor_next(h, &c)
		query.release(h, key)
		if s != .Ok {
			r.sig, r.mode = .Fail, .Ret
			return
		}
		if h.tainted {
			query.release(h, x)
			r.sig, r.mode = .Taint, .Ret
			return
		}
		if !more {
			r.sig, r.mode = .Go, .Ret
			return
		}
		y, yg := native_maybe_origin(m, f, x, env)
		if h.tainted {
			if yg == .Value {
				query.release(h, y)
			}
			r.sig, r.mode = .Taint, .Ret
			return
		}
		if yg == .None {
			continue
		}
		if yg == .Failed {
			r.sig, r.mode = .Fail, .Ret
			return
		}
		if sig, stop := stream_emit_item(m, r, y); stop {
			r.sig, r.mode = sig, .Ret
			return
		}
	}
}

// Tight native loop for `reduce src as $x (init; upd)` where `src` is `t[]` or `range(...)`, reusing one `Env` slot.
@(private)
native_reduce :: proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	defer query.release(h, input)

	state, sg := native(m, n.b, query.retain(input), env)
	if sg != .Value || h.tainted {
		if sg == .Value {
			query.release(h, state)
		}
		return query.ABSENT if h.tainted else state, .None if h.tainted else sg
	}
	defer if got != .Value {
		query.release(h, state)
	}

	e, es := new_env(m, env, int(n.slots), false)
	if es != .Ok {
		return query.NULL, .Failed
	}
	defer env_release(m, e)
	slot := n.patterns[0].slot
	upd := n.c

	if n.a.kind == .Iterate {
		of, og := native(m, n.a.a, query.retain(input), env)
		if h.tainted {
			if og == .Value {
				query.release(h, of)
			}
			return query.ABSENT, .None
		}
		if og == .None {
			return state, .Value
		}
		if og == .Failed {
			return query.NULL, .Failed
		}
		defer query.release(h, of)
		if tt := query.type_of(of); tt != .Array && tt != .Object {
			if .Opt in n.a.flags {
				return state, .Value
			}
			return query.NULL, got_of(query.fail(h, .Types, .Iterate, of))
		}
		if of.kind == .Array {
			for x in query.items_of(of) {
				if !step_tick(m) {
					return query.NULL, .Failed
				}
				env_set(m, e, slot, query.retain(x))
				cur := state
				state = query.ABSENT
				out, ug := native_maybe_origin(m, upd, cur, e)
				if ug == .Failed || h.tainted {
					if ug == .Value {
						query.release(h, out)
					}
					return query.ABSENT if h.tainted else query.NULL, .None if h.tainted else .Failed
				}
				state = out if ug == .Value else query.NULL
			}
			return state, .Value
		}
		if d, start, end, ok := can_walk_node_array(of); ok {
			fast_field := ""
			if m.steps < 0 && !m.track_origin &&
			   (d.doc.format == nil || d.doc.format.dups != .Group) &&
			   upd.kind == .Binary && (upd.op == .Add || upd.op == .Sub || upd.op == .Mul) &&
			   upd.a.kind == .Identity && upd.b.kind == .Field &&
			   upd.b.a.kind == .Var && upd.b.a.ref == {hops = 0, slot = slot, kind = .Var} {
				fast_field = query.text_of(upd.b.value)
			}
			if fast_field != "" {
				r := tape.Reader{doc = &d.doc, index = &d.index}
				for child := start; child < end; child = tape.node_after(&d.doc, child) {
					if intrinsics.expect(d.doc.nodes[child].kind == .Object, true) {
						next, p := tape.member(r, child, fast_field)
						if p == .Found {
							if dv, dok := query.detach_scalar_node(h, d, next); dok {
								if state.kind == .Int && dv.kind == .Int {
									if nv, iok := int_binary(upd.op, state.i, dv.i); iok {
										state = nv
										continue
									}
								}
								cur := state
								state = query.ABSENT
								nv, bs := binary_owned(h, upd.op, cur, dv)
								query.release(h, dv)
								if bs != .Ok {
									return query.NULL, .Failed
								}
								state = nv
								continue
							}
						} else if p == .Not_Loaded {
							h.tainted = true
							return query.ABSENT, .None
						} else if upd.op == .Add {
							continue
						}
					}
					x, xs := fast_node_at(h, d, child)
					if xs != .Ok {
						return query.NULL, .Failed
					}
					env_set(m, e, slot, x)
					cur := state
					state = query.ABSENT
					out, ug := native(m, upd, cur, e)
					if ug == .Failed || h.tainted {
						if ug == .Value {
							query.release(h, out)
						}
						return query.ABSENT if h.tainted else query.NULL, .None if h.tainted else .Failed
					}
					state = out if ug == .Value else query.NULL
				}
				return state, .Value
			}
			for child := start; child < end; child = tape.node_after(&d.doc, child) {
				if !step_tick(m) {
					return query.NULL, .Failed
				}
				x, xs := fast_node_at(h, d, child)
				if xs != .Ok {
					return query.NULL, .Failed
				}
				env_set(m, e, slot, x)
				cur := state
				state = query.ABSENT
				out, ug := native_maybe_origin(m, upd, cur, e)
				if ug == .Failed || h.tainted {
					if ug == .Value {
						query.release(h, out)
					}
					return query.ABSENT if h.tainted else query.NULL, .None if h.tainted else .Failed
				}
				state = out if ug == .Value else query.NULL
			}
			return state, .Value
		}
		c, cs := query.cursor_open(h, of)
		if cs != .Ok {
			return query.NULL, .Failed
		}
		defer query.cursor_close(&c)
		for {
			if !step_tick(m) {
				return query.NULL, .Failed
			}
			key, x, more, s := query.cursor_next(h, &c)
			query.release(h, key)
			if s != .Ok {
				return query.NULL, .Failed
			}
			if h.tainted {
				query.release(h, x)
				return query.ABSENT, .None
			}
			if !more {
				return state, .Value
			}
			env_set(m, e, slot, x)
			cur := state
			state = query.ABSENT
			out, ug := native_maybe_origin(m, upd, cur, e)
			if ug == .Failed || h.tainted {
				if ug == .Value {
					query.release(h, out)
				}
				return query.ABSENT if h.tainted else query.NULL, .None if h.tainted else .Failed
			}
			state = out if ug == .Value else query.NULL
		}
	}

	// `range(...)` source with 1..3 native args.
	vals: [3]query.Value
	nargs := len(n.a.args)
	defer for v in vals[:nargs] {
		query.release(h, v)
	}
	for arg, i in n.a.args {
		v, vg := native(m, arg, query.retain(input), env)
		if h.tainted {
			if vg == .Value {
				query.release(h, v)
			}
			return query.ABSENT, .None
		}
		if vg == .None {
			return state, .Value
		}
		if vg == .Failed {
			return query.NULL, .Failed
		}
		vals[i] = v
	}
	from, to, by := query.int_value(0), vals[0], query.int_value(1)
	if nargs >= 2 {
		from, to = vals[0], vals[1]
	}
	if nargs == 3 {
		by = vals[2]
	} else {
		if query.type_of(from) != .Number || query.type_of(to) != .Number {
			_ = raise_text(m, "Range bounds must be numeric")
			return query.NULL, .Failed
		}
		if from.kind != .Int || to.kind != .Int {
			by = query.ABSENT
		}
	}
	if from.kind == .Int && to.kind == .Int && by.kind == .Int {
		if by.i == 0 {
			return state, .Value
		}
		cur_i, end_i, step_i := from.i, to.i, by.i
		if m.steps < 0 && !m.track_origin && state.kind == .Int && upd.kind == .Binary &&
		   (upd.op == .Add || upd.op == .Sub || upd.op == .Mul) {
			slot_ref := Ref{hops = 0, slot = slot, kind = .Var}
			direct := (upd.a.kind == .Identity && upd.b.kind == .Var && upd.b.ref == slot_ref) ||
				((upd.op == .Add || upd.op == .Mul) && upd.b.kind == .Identity && upd.a.kind == .Var && upd.a.ref == slot_ref)
			if direct {
				acc := state.i
				for (step_i > 0 && cur_i < end_i) || (step_i < 0 && cur_i > end_i) {
					next_acc: i64
					aov: bool
					#partial switch upd.op {
					case .Add: next_acc, aov = intrinsics.overflow_add(acc, cur_i)
					case .Sub: next_acc, aov = intrinsics.overflow_sub(acc, cur_i)
					case .Mul: next_acc, aov = intrinsics.overflow_mul(acc, cur_i)
					}
					if aov {
						break
					}
					acc = next_acc
					next_i, ov := intrinsics.overflow_add(cur_i, step_i)
					if ov {
						state = query.ABSENT
						return native_reduce_range_general(m, e, slot, upd, query.int_value(acc), query.int_value(cur_i), to, by, true)
					}
					cur_i = next_i
				}
				state = query.int_value(acc)
			}
		}
		slots := env_slots(e)
		for (step_i > 0 && cur_i < end_i) || (step_i < 0 && cur_i > end_i) {
			if !step_tick(m) {
				return query.NULL, .Failed
			}
			slots[slot].value = query.int_value(cur_i)
			cur := state
			state = query.ABSENT
			out, ug := native_maybe_origin(m, upd, cur, e)
			if ug == .Failed || h.tainted {
				if ug == .Value {
					query.release(h, out)
				}
				return query.ABSENT if h.tainted else query.NULL, .None if h.tainted else .Failed
			}
			state = out if ug == .Value else query.NULL
			next_i, ov := intrinsics.overflow_add(cur_i, step_i)
			if ov {
				st := state
				state = query.ABSENT
				return native_reduce_range_general(m, e, slot, upd, st, query.int_value(cur_i), to, by, true)
			}
			cur_i = next_i
		}
		return state, .Value
	}
	st := state
	state = query.ABSENT
	return native_reduce_range_general(m, e, slot, upd, st, query.retain(from), to, by, false)
}

@(private = "file", cold)
native_reduce_range_general :: #force_no_inline proc(
	m: ^Machine,
	e: ^Env,
	slot: u16,
	upd: ^Node,
	init_state, init_at, init_to, by: query.Value,
	step_first: bool,
) -> (res: query.Value, got: Got) {
	h := m.h
	state := init_state
	at := init_at
	to := query.retain(init_to)
	defer {
		if got != .Value {
			query.release(h, state)
		}
		query.release(h, at)
		query.release(h, to)
	}
	step := by if by.kind != .Absent else query.int_value(1)
	if step_first {
		next, s := add_values(h, at, step)
		query.release(h, at)
		at = next
		if s != .Ok {
			return query.NULL, .Failed
		}
	}
	go, gs := range_goes_on(m, at, to, by)
	if gs != .Ok {
		return query.NULL, .Failed
	}
	for go {
		if !step_tick(m) {
			return query.NULL, .Failed
		}
		x := at
		at = query.ABSENT
		if to.kind == .Absent {
			next, s := add_values(h, x, step)
			query.release(h, next)
			query.release(h, x)
			return state, .Value if s == .Ok else .Failed
		}
		next, s := add_values(h, x, step)
		if s != .Ok && h.err.kind != .Types {
			query.release(h, x)
			return query.NULL, .Failed
		}
		if s != .Ok {
			query.clear_error(h)
			query.release(h, to)
			to = query.ABSENT
			at = query.retain(x)
			go = true
		} else {
			at = next
			go, gs = range_goes_on(m, at, to, by)
			if gs != .Ok {
				query.release(h, x)
				return query.NULL, .Failed
			}
		}
		env_set(m, e, slot, x)
		cur := state
		state = query.ABSENT
		out, ug := native_maybe_origin(m, upd, cur, e)
		if ug == .Failed || h.tainted {
			if ug == .Value {
				query.release(h, out)
			}
			return query.ABSENT if h.tainted else query.NULL, .None if h.tainted else .Failed
		}
		state = out if ug == .Value else query.NULL
	}
	return state, .Value
}
