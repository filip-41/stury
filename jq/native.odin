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
		key, kg := native(m, n.b, query.retain(input), env)
		if kg != .Value {
			query.release(h, input)
			return key, kg
		}
		defer query.release(h, key)
		t, tg := native(m, n.a, input, env)
		if tg != .Value {
			return t, tg
		}
		defer query.release(h, t)
		return step_got(apply_step(m, n, t, key, query.ABSENT, query.ABSENT))
	case .Slice:
		bounds := [2]query.Value{query.NULL, query.NULL}
		defer {
			query.release(h, bounds[0])
			query.release(h, bounds[1])
		}
		for b, i in ([2]^Node{n.b, n.c}) {
			if b == nil {
				continue
			}
			x, xg := native(m, b, query.retain(input), env)
			if xg != .Value {
				query.release(h, input)
				return x, xg
			}
			bounds[i] = x
		}
		t, tg := native(m, n.a, input, env)
		if tg != .Value {
			return t, tg
		}
		defer query.release(h, t)
		return step_got(apply_step(m, n, t, query.ABSENT, bounds[0], bounds[1]))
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
			l, lg = native(m, n.a, input, env)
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
				v, vg := native(m, n.args[i + 1], query.retain(input), env)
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
	case .String:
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
	case .Format:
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
	case .Bind:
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
	case .Call:
		return native_call(m, n, input, env)
	case .Update:
		return native_update(m, n, input, env)
	case .Reduce:
		return native_reduce(m, n, input, env)
	case .Iterate, .Comma, .Foreach, .Def, .Label, .Break:
	}
	unreachable()
}

// Walks chained `.a.b.c.d` iteratively on a `.Node` with zero intermediate `Doc_Block.rc` traffic,
// retaining once (or transferring `t`'s existing ref) on the final node.
@(private = "file")
native_field_chain :: proc(m: ^Machine, n: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, got: Got) #no_bounds_check {
	h := m.h
	chain: [16]^Node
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


@(private)
raise :: proc(h: ^query.Heap, x: query.Value) -> query.Status {
	return query.fail(h, .Raised, .None, x)
}

@(private)
raise_taken :: proc(h: ^query.Heap, x: query.Value) -> query.Status {
	s := raise(h, x)
	query.release(h, x)
	return s
}

@(private)
negate :: proc(h: ^query.Heap, x: query.Value) -> (res: query.Value, status: query.Status) {
	if query.type_of(x) != .Number {
		return query.NULL, query.fail(h, .Types, .Negate, x)
	}
	return query.num_neg(h, x)
}

// Puts key `k` and value `v`, both taken, into object `o`: jq refuses a key that is no string.
@(private)
put_entry :: proc(h: ^query.Heap, o: ^query.Value, k, v: query.Value) -> query.Status {
	if query.type_of(k) != .String {
		s := query.fail(h, .Types, .Index, o^, k, "object key")
		query.release(h, k)
		query.release(h, v)
		return s
	}
	return query.object_put(h, o, k, v)
}

// `a op b`, `a` taken, and changed in place for `+` when nothing else holds it.
@(private)
binary_owned :: proc(h: ^query.Heap, op: Op, a, b: query.Value) -> (res: query.Value, status: query.Status) {
	if op == .Add && query.unique(a) {
		#partial switch a.kind {
		case .String:
			if query.is_text(b) {
				acc := a
				if s := query.text_append(h, &acc, query.text_of(b)); s != .Ok {
					query.release(h, acc)
					return query.NULL, s
				}
				return acc, .Ok
			}
		case .Array:
			if query.type_of(b) == .Array {
				return append_all(h, a, b)
			}
		case .Object:
			if query.type_of(b) == .Object {
				acc := a
				if s := query.object_merge_into(h, &acc, b); s != .Ok {
					query.release(h, acc)
					return query.NULL, s
				}
				return acc, .Ok
			}
		}
	}
	defer query.release(h, a)
	return binary_value(h, op, a, b)
}

// Array `a`, taken and held once, with the elements of array `b` after its own.
@(private)
append_all :: proc(h: ^query.Heap, a, b: query.Value) -> (res: query.Value, status: query.Status) {
	acc := a
	defer if status != .Ok {
		query.release(h, acc)
	}
	query.own_array(h, &acc, query.length_of(h, b)) or_return
	if b.kind == .Array {
		for x in query.items_of(b) {
			query.append_owned(h, &acc, query.retain(x)) or_return
		}
		return acc, .Ok
	}
	c := query.cursor_open(h, b) or_return
	defer query.cursor_close(&c)
	for {
		_, x, more := query.cursor_next(h, &c) or_return
		if !more {
			return acc, .Ok
		}
		query.append_owned(h, &acc, x) or_return
	}
}
