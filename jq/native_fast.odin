package jq

import "base:intrinsics"
import "stury:lib/core/tape"
import "stury:lib/query"

// Fast native path for simple non-optional updates (`. op= rhs`, `.k op= rhs`, `.[expr] op= rhs`, `.a.b = rhs`).
@(private)
native_update :: proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	if n.op == .Assign && n.a.a != nil && n.a.a.kind == .Identity && (n.a.kind == .Field || (n.a.kind == .Index && n.a.b != nil)) {
		step := n.a
		rhs, rg := native(m, n.b, query.retain(input), env)
		if rg != .Value {
			query.release(h, input)
			return rhs, rg
		}
		if step.kind == .Field {
			v, s := query.set_one(h, input, step.value, rhs)
			return v, got_of(s)
		}
		k, kg := native(m, step.b, query.retain(input), env)
		if kg != .Value {
			query.release(h, rhs)
			if kg == .None {
				return input, .Value
			}
			query.release(h, input)
			return k, kg
		}
		v, s := jq_set_one_key_owned(h, input, k, rhs)
		return v, got_of(s)
	}
	return native_update_general(m, n, input, env)
}

@(private = "file")
native_update_general :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	rhs := query.ABSENT
	if n.op != .Modify {
		rg: Got
		rhs, rg = native(m, n.b, query.retain(input), env)
		if rg != .Value {
			query.release(h, input)
			return rhs, rg
		}
	}
	defer query.release(h, rhs)
	steps: [8]^Node
	depth := 0
	for cur := n.a; cur.kind != .Identity; cur = cur.a {
		steps[depth] = cur
		depth += 1
	}
	if depth == 0 {
		#partial switch n.op {
		case .Assign:
			query.release(h, input)
			r := rhs
			rhs = query.ABSENT
			return r, .Value
		case .Modify:
			v, vg := native(m, n.b, input, env)
			if vg == .None {
				return query.NULL, .Value
			}
			return v, vg
		case .Alt:
			if truthy(input) {
				return input, .Value
			}
			query.release(h, input)
			r := rhs
			rhs = query.ABSENT
			return r, .Value
		case:
			v, s := binary_owned(h, n.op, input, rhs)
			return v, got_of(s)
		}
	}
	keys: [8]query.Value
	defer for k in keys[:depth] {
		query.release(h, k)
	}
	has_slice := false
	for i in 0 ..< depth {
		step := steps[depth - 1 - i]
		if step.kind == .Field {
			keys[i] = step.value
		} else {
			k, kg := native(m, step.b, query.retain(input), env)
			if kg != .Value {
				if kg == .None {
					return input, .Value
				}
				query.release(h, input)
				return k, kg
			}
			keys[i] = k
		}
		if query.type_of(keys[i]) == .Object {
			has_slice = true
		}
	}
	path_arr := query.ABSENT
	defer query.release(h, path_arr)
	if depth > 1 {
		ps: query.Status
		path_arr, ps = query.make_array(h, depth)
		if ps != .Ok {
			query.release(h, input)
			return query.NULL, .Failed
		}
		for k in keys[:depth] {
			if query.append_owned(h, &path_arr, query.retain(k)) != .Ok {
				query.release(h, input)
				return query.NULL, .Failed
			}
		}
	}
	set_at :: proc(h: ^query.Heap, depth: int, k, path_arr, state, val: query.Value) -> (query.Value, query.Status) {
		if depth == 1 {
			return jq_set_one(h, state, k, val)
		}
		return jq_set_path(h, state, path_arr, val)
	}
	if n.op == .Assign {
		r := rhs
		rhs = query.ABSENT
		v, s := set_at(h, depth, keys[0], path_arr, input, r)
		return v, got_of(s)
	}
	cur: query.Value
	s: query.Status
	if depth == 1 {
		cur, s = jq_get_one(h, input, keys[0])
	} else {
		cur, s = jq_get_path(h, input, path_arr)
	}
	if s != .Ok || h.tainted {
		query.release(h, cur)
		query.release(h, input)
		return query.ABSENT if h.tainted else query.NULL, .None if h.tainted else .Failed
	}
	state := input
	if (n.op == .Modify || n.op == .Add) && !has_slice && (cur.kind == .Array || cur.kind == .Object || cur.kind == .String || cur.kind == .Bytes) {
		state, s = set_at(h, depth, keys[0], path_arr, state, query.NULL)
		if s != .Ok || h.tainted {
			query.release(h, cur)
			if h.tainted {
				query.release(h, state)
				return query.ABSENT, .None
			}
			return query.NULL, .Failed
		}
	}
	v: query.Value
	if n.op == .Modify {
		vg: Got
		v, vg = native_maybe_origin(m, n.b, cur, env)
		if vg == .Failed || h.tainted {
			if vg == .Value {
				query.release(h, v)
			}
			query.release(h, state)
			return query.ABSENT if h.tainted else query.NULL, .None if h.tainted else .Failed
		}
		if vg == .None {
			if depth == 1 {
				out, ds := jq_del_one(h, state, keys[0])
				return out, got_of(ds)
			}
			dels, ds := query.make_array(h, 1)
			if ds != .Ok || query.append_owned(h, &dels, query.retain(path_arr)) != .Ok {
				query.release(h, dels)
				query.release(h, state)
				return query.NULL, .Failed
			}
			defer query.release(h, dels)
			out, dss := jq_del_paths(h, state, dels)
			return out, got_of(dss)
		}
	} else if n.op == .Alt {
		if truthy(cur) {
			v = cur
		} else {
			query.release(h, cur)
			v = query.retain(rhs)
		}
	} else {
		v, s = binary_owned(h, n.op, cur, rhs)
		if s != .Ok {
			query.release(h, state)
			return query.NULL, .Failed
		}
	}
	out, ss := set_at(h, depth, keys[0], path_arr, state, v)
	return out, got_of(ss)
}

@(private)
token_is_direct_node :: #force_inline proc "contextless" (t: tape.Node) -> bool {
	return t.kind <= .Number || t.kind >= .Array || (t.role != .Key && t.spelling & tape.SPELLING_DECODE == 0)
}

@(private)
fast_node_at :: #force_inline proc(h: ^query.Heap, d: ^query.Doc_Block, at: tape.Node_Index) -> (query.Value, query.Status) #no_bounds_check {
	if dv, dok := query.detach_scalar_node(h, d, at); dok {
		return dv, .Ok
	}
	if intrinsics.expect(token_is_direct_node(d.doc.nodes[at]), true) {
		d.rc += 1
		return {p = d, n = u32(at), kind = .Node, held = true}, .Ok
	}
	return query.node_at(h, d, at)
}

@(private)
can_walk_node_array :: #force_inline proc "contextless" (v: query.Value) -> (d: ^query.Doc_Block, start, end: tape.Node_Index, ok: bool) #no_bounds_check {
	if v.kind != .Node {
		return nil, 0, 0, false
	}
	d = (^query.Doc_Block)(v.p)
	if d.doc.partial != nil || d.doc.ext != nil {
		return nil, 0, 0, false
	}
	at := tape.Node_Index(v.n)
	node := d.doc.nodes[at]
	if node.kind != .Array {
		return nil, 0, 0, false
	}
	return d, at + 1, at + tape.Node_Index(node.n), true
}

@(private)
step_tick :: #force_inline proc(m: ^Machine) -> bool {
	if m.steps < 0 {
		return true
	}
	if m.steps == 0 && !step_refill(m, &m.steps) {
		_ = fail_budget(m)
		return false
	}
	m.steps -= 1
	return true
}

// `[t[] | f]`, `it` the iteration, `f` nil for `[t[]]`.
@(private)
native_map :: proc(m: ^Machine, it, t, f: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	of, og := native(m, t, input, env)
	if og == .Failed {
		return of, og
	}
	if og == .None {
		return m.empty, .Value
	}
	defer query.release(h, of)
	if tt := query.type_of(of); tt != .Array && tt != .Object {
		if .Opt in it.flags {
			return m.empty, .Value
		}
		return query.NULL, got_of(query.fail(h, .Types, .Iterate, of))
	}
	count := query.length_of(h, of)
	if count == 0 {
		return m.empty, .Value
	}
	arr, as := query.make_array(h, count)
	if as != .Ok {
		return query.NULL, .Failed
	}
	defer if got != .Value {
		query.release(h, arr)
	}
	if of.kind == .Array {
		for x in query.items_of(of) {
			if !step_tick(m) {
				return query.NULL, .Failed
			}
			y, yg := query.retain(x), Got.Value
			if f != nil {
				y, yg = native_maybe_origin(m, f, y, env)
			}
			if yg == .None {
				if h.tainted {
					return query.ABSENT, .None
				}
				continue
			}
			if yg == .Failed || query.append_owned(h, &arr, y) != .Ok {
				return query.NULL, .Failed
			}
		}
		return arr, .Value
	}
	if d, start, end, ok := can_walk_node_array(of); ok {
		for child := start; child < end; child = tape.node_after(&d.doc, child) {
			if !step_tick(m) {
				return query.NULL, .Failed
			}
			x, xs := fast_node_at(h, d, child)
			if xs != .Ok {
				return query.NULL, .Failed
			}
			y, yg := x, Got.Value
			if f != nil {
				y, yg = native_maybe_origin(m, f, x, env)
			}
			if yg == .None {
				if h.tainted {
					return query.ABSENT, .None
				}
				continue
			}
			if yg == .Failed || query.append_owned(h, &arr, y) != .Ok {
				return query.NULL, .Failed
			}
		}
		return arr, .Value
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
		if !more {
			return arr, .Value
		}
		y, yg := x, Got.Value
		if f != nil {
			y, yg = native_maybe_origin(m, f, x, env)
		}
		if yg == .None {
			if h.tainted {
				return query.ABSENT, .None
			}
			continue
		}
		if yg == .Failed || query.append_owned(h, &arr, y) != .Ok {
			return query.NULL, .Failed
		}
	}
}

// Checks whether `arg` has the shape `[.[] | [f]]` (from `map([f])` in `group_by`/`sort_by`/...) with native resolved `f`.
@(private)
unwrap_by_key_env :: proc(arg: ^Node, env: ^Env) -> (key_expr: ^Node, key_env: ^Env, ok: bool) {
	if arg == nil || arg.kind != .Array || arg.a == nil {
		return nil, nil, false
	}
	t, f, is_map := map_parts(arg.a)
	if !is_map || t.kind != .Identity || f == nil || f.kind != .Array || f.a == nil {
		return nil, nil, false
	}
	resolved, renv := closure_target(f.a, env)
	if .Native not_in resolved.flags {
		return nil, nil, false
	}
	if _, _, inner_map := map_parts(resolved); inner_map {
		return nil, nil, false
	}
	return resolved, renv, true
}

// Evaluates `key_expr` once per element of array `input` directly into a flat keys array.
// Falls back (`fell_back = true`) if any element yields `empty`.
@(private)
eval_by_keys :: proc(m: ^Machine, input: query.Value, key_expr: ^Node, env: ^Env) -> (res: query.Value, got: Got, fell_back: bool) {
	h := m.h
	n := query.length_of(h, input)
	if n == 0 {
		return m.empty, .Value, false
	}
	keys, s := query.make_array(h, n)
	if s != .Ok {
		return query.NULL, .Failed, false
	}
	defer if got != .Value {
		query.release(h, keys)
	}
	if input.kind == .Array {
		for x in query.items_of(input) {
			if !step_tick(m) {
				return query.NULL, .Failed, false
			}
			y, yg := native_maybe_origin(m, key_expr, query.retain(x), env)
			if yg == .None {
				return query.ABSENT if h.tainted else query.NULL, .None, !h.tainted
			}
			if yg == .Failed || query.append_owned(h, &keys, y) != .Ok {
				return query.NULL, .Failed, false
			}
		}
		return keys, .Value, false
	}
	if d, start, end, ok := can_walk_node_array(input); ok {
		for child := start; child < end; child = tape.node_after(&d.doc, child) {
			if !step_tick(m) {
				return query.NULL, .Failed, false
			}
			x, xs := fast_node_at(h, d, child)
			if xs != .Ok {
				return query.NULL, .Failed, false
			}
			y, yg := native_maybe_origin(m, key_expr, x, env)
			if yg == .None {
				return query.ABSENT if h.tainted else query.NULL, .None, !h.tainted
			}
			if yg == .Failed || query.append_owned(h, &keys, y) != .Ok {
				return query.NULL, .Failed, false
			}
		}
		return keys, .Value, false
	}
	c, cs := query.cursor_open(h, input)
	if cs != .Ok {
		return query.NULL, .Failed, false
	}
	defer query.cursor_close(&c)
	for {
		if !step_tick(m) {
			return query.NULL, .Failed, false
		}
		_, x, more, ns := query.cursor_next(h, &c)
		if ns != .Ok {
			return query.NULL, .Failed, false
		}
		if !more {
			return keys, .Value, false
		}
		y, yg := native_maybe_origin(m, key_expr, x, env)
		if yg == .None {
			return query.ABSENT if h.tainted else query.NULL, .None, !h.tainted
		}
		if yg == .Failed || query.append_owned(h, &keys, y) != .Ok {
			return query.NULL, .Failed, false
		}
	}
}

// Walks chained `.a.b.c.d` iteratively on a `.Node` with zero intermediate `Doc_Block.rc` traffic,
// retaining once (or transferring `t`'s existing ref) on the final node.
@(private)
native_field_chain :: proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) #no_bounds_check {
	h := m.h
	chain: [16]^Node = ---
	depth := 0
	cur := n
	for cur.kind == .Field && depth < len(chain) {
		chain[depth] = cur
		depth += 1
		cur = cur.a
	}
	t, tg := input, Got.Value
	if cur.kind != .Identity {
		t, tg = native(m, cur, input, env)
		if tg != .Value {
			return t, tg
		}
	}
	if t.kind == .Node {
		d := (^query.Doc_Block)(t.p)
		if intrinsics.expect(d.doc.format == nil || d.doc.format.dups != .Group, true) {
			at := tape.Node_Index(t.n)
			r := tape.Reader{doc = &d.doc, index = &d.index}
			for i := depth - 1; i >= 0; i -= 1 {
				step := chain[i]
				kind := d.doc.nodes[at].kind
				if intrinsics.expect(kind == .Object, true) {
					next, p := tape.member(r, at, query.text_of(step.value))
					if p == .Found {
						at = next
						continue
					}
					query.release(h, t)
					if p == .Not_Loaded {
						h.tainted = true
						return query.ABSENT, .None
					}
					return query.NULL, .Value
				}
				if kind == .Null {
					query.release(h, t)
					return query.NULL, .Value
				}
				if .Opt in step.flags {
					query.release(h, t)
					return query.NULL, .None
				}
				nv, ns := fast_node_at(h, d, at)
				query.release(h, t)
				if ns != .Ok {
					return query.NULL, .Failed
				}
				defer query.release(h, nv)
				return step_got(apply_step(m, step, nv, query.ABSENT, query.ABSENT, query.ABSENT))
			}
			if dv, dok := query.detach_scalar_node(h, d, at); dok {
				query.release(h, t)
				return dv, .Value
			}
			if token_is_direct_node(d.doc.nodes[at]) {
				return {p = d, n = u32(at), kind = .Node, held = true}, .Value
			}
			v, vs := query.node_at(h, d, at)
			query.release(h, t)
			return v, got_of(vs)
		}
	}
	for i := depth - 1; i >= 0; i -= 1 {
		step := chain[i]
		v: query.Value
		if t.kind == .Object || (t.kind == .Node && query.type_of(t) == .Object) {
			ms: query.Status
			v, ms = query.member(h, t, query.text_of(step.value))
			query.release(h, t)
			if ms != .Ok {
				return query.NULL, .Failed
			}
			t = v if v.kind != .Absent else query.NULL
		} else {
			found: bool
			s: query.Status
			v, found, s = apply_step(m, step, t, query.ABSENT, query.ABSENT, query.ABSENT)
			query.release(h, t)
			if s != .Ok || !found {
				return v, .Failed if s != .Ok else .None
			}
			t = v
		}
	}
	return t, .Value
}

