package jq

import "base:intrinsics"
import "stury:lib/core/tape"
import "stury:lib/query"

// The native evaluator: a node marked `.Native` has at most one output and calls no jq function, so it runs to that
// output with the native stack, its depth bounded by `NATIVE_HEIGHT`. It takes its input.

// What a native evaluation gave: a value, none, or the failure in the heap.
@(private)
Got :: enum u8 {
	Value,
	None,
	Failed,
}

@(private)
got_of :: #force_inline proc "contextless" (s: query.Status) -> Got {
	return .Value if s == .Ok else .Failed
}

// `n` on `input`, which it takes: the output, none (`found` false), or the failure in the heap.
@(private)
eval_native :: proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, found: bool, status: query.Status) {
	v, g := native(m, n, input, env)
	if m.h.tainted {
		if g == .Value {
			query.release(m.h, v)
		}
		return query.ABSENT, false, .Ok
	}
	return v, g == .Value, .Error if g == .Failed else .Ok
}

@(private)
native :: proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	switch n.kind {
	case .Identity:
		return input, .Value
	case .Literal:
		query.release(h, input)
		return n.value, .Value
	case .Var:
		query.release(h, input)
		return var_value(m, n, env), .Value
	case .Field:
		if n.a.kind == .Field {
			return native_field_chain(m, n, input, env)
		}
		t, tg := input, Got.Value
		if n.a.kind != .Identity {
			t, tg = native(m, n.a, input, env)
			if tg != .Value {
				return t, tg
			}
		}
		if t.kind == .Node {
			d := (^query.Doc_Block)(t.p)
			if intrinsics.expect(d.doc.format == nil || d.doc.format.dups != .Group, true) {
				at := tape.Node_Index(t.n)
				kind := d.doc.nodes[at].kind
				if intrinsics.expect(kind == .Object, true) {
					next, p := tape.member(tape.Reader{doc = &d.doc, index = &d.index}, at, query.text_of(n.value))
					if p == .Found {
						if dv, dok := query.detach_scalar_node(h, d, next); dok {
							query.release(h, t)
							return dv, .Value
						}
						if token_is_direct_node(d.doc.nodes[next]) {
							// Transfer `t`'s existing `d.rc` directly to the child node.
							return {p = d, n = u32(next), kind = .Node, held = true}, .Value
						}
						v, vs := query.node_at(h, d, next)
						query.release(h, t)
						return v, got_of(vs)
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
			}
		}
		defer query.release(h, t)
		if t.kind == .Object || (t.kind == .Node && query.type_of(t) == .Object) {
			v, ms := query.member(h, t, query.text_of(n.value))
			if ms != .Ok {
				return query.NULL, .Failed
			}
			return v if v.kind != .Absent else query.NULL, .Value
		}
		return step_got(apply_step(m, n, t, query.ABSENT, query.ABSENT, query.ABSENT))
	case .Index:
		return native_index(m, n, input, env)
	case .Slice:
		return native_slice(m, n, input, env)
	case .Pipe:
		x, xg := native(m, n.a, input, env)
		if xg != .Value {
			return x, xg
		}
		return native_maybe_origin(m, n.b, x, env)
	case .Binary:
		r, leaf_r := leaf_value(m, n.b, input, env)
		if !leaf_r {
			rg: Got
			r, rg = native(m, n.b, query.retain(input), env)
			if rg != .Value {
				query.release(h, input)
				return r, rg
			}
		}
		l: query.Value
		if n.a.kind == .Identity {
			l = input
		} else if lv, leaf_l := leaf_value(m, n.a, input, env); leaf_l {
			query.release(h, input)
			l = lv
		} else {
			lg: Got
			handled := false
			if n.a.kind == .Field && n.a.a.kind == .Identity {
				l, lg, handled = try_node_field(h, input, query.text_of(n.a.value), true)
			}
			if !handled {
				l, lg = native(m, n.a, input, env)
			}
			if lg != .Value {
				query.release(h, r)
				return l, lg
			}
		}
		if l.kind == .Int && r.kind == .Int {
			if v, ok := int_binary(n.op, l.i, r.i); ok {
				return v, .Value
			}
		} else if (l.kind == .Int || l.kind == .Node) && (r.kind == .Int || r.kind == .Node) {
			li, ri: i64
			lok, rok: bool
			if n.op >= .Eq && n.op <= .Ge {
				li, lok = query.as_i64(l)
				if lok {
					ri, rok = query.as_i64(r)
				}
			} else {
				li, lok = query.as_exact_i64(l)
				if lok {
					ri, rok = query.as_exact_i64(r)
				}
			}
			if lok && rok {
				if v, ok := int_binary(n.op, li, ri); ok {
					query.release(h, l)
					query.release(h, r)
					return v, .Value
				}
			}
		} else if (n.op == .Eq || n.op == .Ne) && (l.kind == .String || r.kind == .String) {
			if ls, lok := query.plain_text_of(l); lok {
				if rs, rok := query.plain_text_of(r); rok {
					eq := ls == rs
					query.release(h, l)
					query.release(h, r)
					return query.bool_value(eq if n.op == .Eq else !eq), .Value
				}
			}
		}
		v, s := binary_owned(h, n.op, l, r)
		query.release(h, r)
		return v, got_of(s)
	case .And, .Or:
		l, lg := native(m, n.a, query.retain(input), env)
		if lg != .Value || h.tainted {
			if lg == .Value {
				query.release(h, l)
			}
			query.release(h, input)
			return query.ABSENT if h.tainted else l, .None if h.tainted else lg
		}
		t := truthy(l)
		query.release(h, l)
		if n.kind == .And && !t || n.kind == .Or && t {
			query.release(h, input)
			return query.bool_value(t), .Value
		}
		r, rg := native(m, n.b, input, env)
		if rg != .Value {
			return r, rg
		}
		t = truthy(r)
		query.release(h, r)
		return query.bool_value(t), .Value
	case .Alt:
		l, lg := native(m, n.a, query.retain(input), env)
		if h.tainted {
			if lg == .Value {
				query.release(h, l)
			}
			query.release(h, input)
			return query.ABSENT, .None
		}
		if lg == .Failed || lg == .Value && truthy(l) {
			query.release(h, input)
			return l, lg
		}
		query.release(h, l)
		return native(m, n.b, input, env)
	case .If:
		c, cg := native(m, n.a, query.retain(input), env)
		if cg != .Value || h.tainted {
			if cg == .Value {
				query.release(h, c)
			}
			query.release(h, input)
			return query.ABSENT if h.tainted else c, .None if h.tainted else cg
		}
		t := truthy(c)
		query.release(h, c)
		branch := n.b if t else n.c
		if branch != nil {
			return native(m, branch, input, env)
		}
		return input, .Value
	case .Try:
		v, vg := native(m, n.a, input, env)
		if vg != .Failed || is_fatal_error(h) {
			return v, vg
		}
		if n.b == nil {
			query.clear_error(h)
			return query.NULL, .None
		}
		e, s := error_value(m)
		if s != .Ok {
			return query.NULL, .Failed
		}
		return native(m, n.b, e, env)
	case .Neg:
		x, xg := native(m, n.a, input, env)
		if xg != .Value {
			return x, xg
		}
		defer query.release(h, x)
		v, s := negate(h, x)
		return v, got_of(s)
	case .Array:
		if n.a == nil {
			query.release(h, input)
			return m.empty, .Value
		}
		if t, f, is_map := map_parts(n.a); is_map {
			return native_map(m, n.a.a if n.a.kind == .Pipe else n.a, t, f, input, env)
		}
		x, xg := native(m, n.a, input, env)
		if xg == .Failed {
			return x, xg
		}
		if xg == .None {
			return m.empty, .Value
		}
		arr, s := query.make_array(h, 1)
		if s == .Ok {
			s = query.append_owned(h, &arr, x)
		} else {
			query.release(h, x)
		}
		return arr, got_of(s)
	case .Object:
		return native_object(m, n, input, env)
	case .String:
		return native_string(m, n, input, env)
	case .Format:
		return native_format(m, n, input, env)
	case .Bind:
		return native_bind(m, n, input, env)
	case .Call:
		if n.builtin.op == .Select {
			c, cg := native(m, n.args[0], query.retain(input), env)
			if cg != .Value || !truthy(c) {
				query.release(h, c)
				query.release(h, input)
				return query.NULL, .None if cg != .Failed else .Failed
			}
			query.release(h, c)
			return input, .Value
		}
		return native_call(m, n, input, env)
	case .Update:
		return native_update(m, n, input, env)
	case .Reduce:
		return native_reduce(m, n, input, env)
	case .Iterate, .Comma, .Foreach, .Def, .Label, .Break:
	}
	unreachable()
}

// The value of a node that reads no more than its input or scope, held, or false for any other node.
@(private)
leaf_value :: #force_inline proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (query.Value, bool) {
	#partial switch n.kind {
	case .Literal:
		return n.value, true
	case .Identity:
		return query.retain(input), true
	case .Var:
		return var_value(m, n, env), true
	}
	return {}, false
}

// `a op b` on two integers when it stays an `i64` and cannot fail, else false for the general operation.
@(private)
int_binary :: #force_inline proc "contextless" (op: Op, a, b: i64) -> (query.Value, bool) {
	#partial switch op {
	case .Add:
		r, ov := intrinsics.overflow_add(a, b)
		return query.int_value(r), !ov
	case .Sub:
		r, ov := intrinsics.overflow_sub(a, b)
		return query.int_value(r), !ov
	case .Mul:
		r, ov := intrinsics.overflow_mul(a, b)
		return query.int_value(r), !ov
	case .Mod:
		if b == 0 {
			return {}, false
		}
		return query.int_value(0 if b == -1 else a % b), true
	case .Eq:
		return query.bool_value(a == b), true
	case .Ne:
		return query.bool_value(a != b), true
	case .Lt:
		return query.bool_value(a < b), true
	case .Le:
		return query.bool_value(a <= b), true
	case .Gt:
		return query.bool_value(a > b), true
	case .Ge:
		return query.bool_value(a >= b), true
	}
	return {}, false
}

@(private)
step_got :: #force_inline proc(v: query.Value, found: bool, s: query.Status) -> (query.Value, Got) {
	if s != .Ok {
		return v, .Failed
	}
	return v, .Value if found else .None
}

// A call of a builtin the native evaluator runs.
@(private)
native_call :: proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) {
	h := m.h
	b := n.builtin
	#partial switch b.op {
	case .Empty:
		query.release(h, input)
		return query.NULL, .None
	case .Select:
		c, cg := native(m, n.args[0], query.retain(input), env)
		if cg != .Value || !truthy(c) {
			query.release(h, c)
			query.release(h, input)
			return query.NULL, .None if cg != .Failed else .Failed
		}
		query.release(h, c)
		return input, .Value
	case .Kind_Filter:
		if query.type_of(input) in b.types {
			return input, .Value
		}
		query.release(h, input)
		return query.NULL, .None
	case .Error:
		x := input
		if len(n.args) == 1 {
			xg: Got
			x, xg = native(m, n.args[0], input, env)
			if xg != .Value {
				return x, xg
			}
		}
		raise(h, x)
		query.release(h, x)
		return query.NULL, .Failed
	}
	args: [MAX_ARGS]query.Value
	defer for a in args[:len(n.args)] {
		query.release(h, a)
	}
	unwrapped_keys := false
	if b.fn == v_by && len(n.args) == 1 && query.type_of(input) == .Array {
		if key_expr, key_env, ok := unwrap_by_key_env(n.args[0], env); ok {
			keys, kg, fell_back := eval_by_keys(m, input, key_expr, key_env)
			if !fell_back {
				if kg != .Value {
					query.release(h, input)
					return keys, kg
				}
				args[0] = keys
				unwrapped_keys = true
			}
		}
	}
	if !unwrapped_keys {
		for k in 0 ..< len(n.args) {
			i := k if b.op != .None else len(n.args) - 1 - k
			x, xg := native(m, n.args[i], query.retain(input), env)
			if xg != .Value {
				query.release(h, input)
				return x, xg
			}
			args[i] = x
		}
	}
	v, s := b.fn(m, b, input, args[:len(n.args)])
	if !b.takes_input {
		query.release(h, input)
	}
	return v, got_of(s)
}

