package jq

import "base:intrinsics"
import "stury:lib/core/tape"
import "stury:lib/query"

// Cold/composite arms of the native evaluator outlined as `#force_no_inline` helpers so `native()` stays small
// and keeps its hot `.Field` / `.Binary` / `.Select` paths free of register spills.

// Reads field `name` directly from a `.Node` object `t` (consuming `t` when `$consume && handled`).
@(private)
try_node_field :: #force_inline proc(h: ^query.Heap, t: query.Value, name: string, $consume: bool) -> (v: query.Value, got: Got, handled: bool) #no_bounds_check {
	if t.kind != .Node {
		return {}, .Value, false
	}
	d := (^query.Doc_Block)(t.p)
	if !intrinsics.expect(d.doc.format == nil || d.doc.format.dups != .Group, true) {
		return {}, .Value, false
	}
	at := tape.Node_Index(t.n)
	kind := d.doc.nodes[at].kind
	if intrinsics.expect(kind == .Object, true) {
		next, p := tape.member(tape.Reader{doc = &d.doc, index = &d.index}, at, name)
		if p == .Found {
			if dv, dok := query.detach_scalar_node(h, d, next); dok {
				when consume { query.release(h, t) }
				return dv, .Value, true
			}
			if query.token_is_direct_node(d.doc.nodes[next]) {
				when !consume { d.rc += 1 }
				return {p = d, n = u32(next), kind = .Node, held = true}, .Value, true
			}
			nv, vs := query.node_at(h, d, next)
			when consume { query.release(h, t) }
			return nv, got_of(vs), true
		}
		when consume { query.release(h, t) }
		if p == .Not_Loaded {
			h.tainted = true
			return query.ABSENT, .None, true
		}
		return query.NULL, .Value, true
	}
	if kind == .Null {
		when consume { query.release(h, t) }
		return query.NULL, .Value, true
	}
	return {}, .Value, false
}

@(private)
native_object :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	defer query.release(h, input)
	o, s := query.make_object(h, len(n.args) / 2)
	if s != .Ok {
		return query.NULL, .Failed
	}
	defer if got != .Value {
		query.release(h, o)
	}
	if .Distinct_Keys in n.flags {
		for i := 0; i < len(n.args); i += 2 {
			val_node := n.args[i + 1]
			v: query.Value
			vg: Got
			handled := false
			if val_node.kind == .Field && val_node.a.kind == .Identity {
				v, vg, handled = try_node_field(h, input, query.text_of(val_node.value), false)
			}
			if !handled {
				v, vg = native(m, val_node, query.retain(input), env)
			}
			if vg != .Value {
				return v, vg
			}
			if query.object_put_fresh(h, &o, n.args[i].value, v) != .Ok {
				return query.NULL, .Failed
			}
		}
		return o, .Value
	}
	for i := 0; i < len(n.args); i += 2 {
		k, kg := native(m, n.args[i], query.retain(input), env)
		if kg != .Value {
			return k, kg
		}
		v: query.Value
		vg: Got
		if n.args[i + 1] == nil {
			vs: query.Status
			v, vs = query.get(h, input, k)
			vg = got_of(vs)
		} else {
			v, vg = native(m, n.args[i + 1], query.retain(input), env)
		}
		if vg != .Value {
			query.release(h, k)
			return v, vg
		}
		if put_entry(h, &o, k, v) != .Ok {
			return query.NULL, .Failed
		}
	}
	return o, .Value
}

@(private)
native_string :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	defer query.release(h, input)
	acc := query.text_borrowed("")
	defer if got != .Value {
		query.release(h, acc)
	}
	for part in n.args {
		if part.kind == .Literal {
			if query.text_append(h, &acc, query.text_of(part.value)) != .Ok {
				return query.NULL, .Failed
			}
			continue
		}
		t, tg := native(m, part, query.retain(input), env)
		if tg == .Value && query.text_append(h, &acc, query.text_of(t)) != .Ok {
			tg = .Failed
		}
		query.release(h, t)
		if tg != .Value {
			return query.NULL, tg
		}
	}
	return acc, .Value
}

@(private = "file")
native_step_eval :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env, is_slice: bool) -> (res: query.Value, got: Got) {
	h := m.h
	def := query.NULL if is_slice else query.ABSENT
	args := [3]query.Value{query.ABSENT, def, def}
	defer for a in args {
		query.release(h, a)
	}
	nodes := [3]^Node{nil if is_slice else n.b, n.b if is_slice else nil, n.c if is_slice else nil}
	for b, i in nodes {
		if b == nil {
			continue
		}
		x, xg := native(m, b, query.retain(input), env)
		if xg != .Value {
			query.release(h, input)
			return x, xg
		}
		args[i] = x
	}
	t, tg := native(m, n.a, input, env)
	if tg != .Value {
		return t, tg
	}
	defer query.release(h, t)
	return step_got(apply_step(m, n, t, args[0], args[1], args[2]))
}

@(private)
native_slice :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (query.Value, Got) {
	return native_step_eval(m, n, input, env, true)
}

@(private)
native_index :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (query.Value, Got) {
	return native_step_eval(m, n, input, env, false)
}

@(private)
native_format :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	x := input
	if n.a != nil {
		xg: Got
		x, xg = native(m, n.a, input, env)
		if xg != .Value {
			return x, xg
		}
	}
	defer query.release(h, x)
	v, s := format_value(m, n.name, x)
	return v, got_of(s)
}

@(private)
native_bind :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	x, xg := native(m, n.a, query.retain(input), env)
	if xg != .Value {
		query.release(h, input)
		return x, xg
	}
	e, s := new_env(m, env, int(n.slots), false)
	matched := true
	if s == .Ok {
		matched, s = destructure_sync(m, n.patterns[0], x, e, input)
	}
	query.release(h, x)
	if s != .Ok || !matched {
		env_release(m, e)
		query.release(h, input)
		return query.NULL, .Failed if s != .Ok else .None
	}
	defer env_release(m, e)
	return native(m, n.b, input, e)
}

// Evaluates `n` on `input` (which has a document origin) while setting `m.origin` to `input` and restoring on return.
@(private, cold)
native_with_origin :: #force_no_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	prev := m.origin
	m.origin = query.retain(input)
	defer {
		query.release(m.h, m.origin)
		m.origin = prev
	}
	return native(m, n, input, env)
}
