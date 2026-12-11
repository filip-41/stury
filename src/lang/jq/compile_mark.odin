package jq

import "base:intrinsics"
import "stury:lib/query"

// Compile-time marking pass: computes `.Single`, `.Native`, `.Distinct_Keys`, `height`, and reachable feature flags.

@(private)
mark :: proc(prog: ^Program) {
	order := prog.unit.order[:]
	alt := false
	for n in order {
		alt ||= len(n.patterns) > 1
	}
	for fn in prog.funcs {
		fn.single = true
		fn.params_single = make([]bool, len(fn.params))
		for &p in fn.params_single {
			p = true
		}
	}
	for changed := true; changed; {
		changed = false
		for n in order {
			if single_of(n, alt, &changed) {
				n.flags += {.Single}
			} else {
				n.flags -= {.Single}
			}
		}
		#reverse for fn in prog.funcs {
			if fn.single && .Single not_in fn.body.flags {
				fn.single, changed = false, true
			}
		}
	}
	for n in order {
		h := 0
		native := .Single in n.flags && native_kind(n)
		for i in 0 ..< child_count(n) {
			if c := child(n, i); c != nil {
				h = max(h, int(c.height))
				native &&= .Native in c.flags
			}
		}
		if n.kind == .Array && !native {
			_, _, native = map_parts(n.a)
		}
		if n.kind == .Reduce && !native && .Single in n.flags {
			native = is_native_reduce(n)
		}
		if n.kind == .Object && has_distinct_literal_keys(n) {
			n.flags += {.Distinct_Keys}
		}
		n.height = u8(min(h + 1, 255))
		if native && int(n.height) <= NATIVE_HEIGHT {
			n.flags += {.Native}
		}
	}
	mark_reachable_usage(prog)
}

@(private = "file")
could_be_fact_key :: proc(n: ^Node) -> bool {
	if n == nil {
		return false
	}
	#partial switch n.kind {
	case .Literal:
		return query.type_of(n.value) == .Object
	case .Neg, .String, .Format, .Array:
		return false
	}
	return true
}

@(private = "file")
mark_reachable_usage :: proc(prog: ^Program) {
	stack := make([dynamic]^Node, 0, 32)
	defer delete(stack)
	if prog.body != nil {
		append(&stack, prog.body)
	}
	for fn in prog.funcs {
		if fn.body != nil {
			append(&stack, fn.body)
		}
	}
	for len(stack) > 0 {
		n := pop(&stack)
		if n.kind == .Call && n.builtin != nil {
			if n.builtin.fn == v_where {
				prog.uses_where = true
			}
			if intrinsics.expect(len(prog.embeds) > 0, false) && n.builtin.op == .Embed {
				if int(n.slots) < len(prog.embeds) {
					ep := &prog.embeds[n.slots].prog
					if ep.uses_where {
						prog.uses_where = true
					}
					if ep.uses_facts {
						prog.uses_facts = true
					}
				}
			}
			if n.builtin.fn == v_fact_step || n.builtin.fn == v_attribute_step ||
			   n.builtin.op == .Getpath || n.builtin.op == .Css ||
			   n.builtin.fn == v_setpath || n.builtin.fn == v_delpaths ||
			   n.builtin.name == "date" {
				prog.uses_facts = true
			}
		} else if n.kind == .Index && could_be_fact_key(n.b) {
			prog.uses_facts = true
		}
		for i in 0 ..< child_count(n) {
			if c := child(n, i); c != nil {
				append(&stack, c)
			}
		}
	}
}

@(private)
is_single :: #force_inline proc(n: ^Node) -> bool {
	return n == nil || .Single in n.flags
}

@(private = "file")
single_of :: proc(n: ^Node, alt: bool, changed: ^bool) -> bool {
	a, b, c := is_single(n.a), is_single(n.b), is_single(n.c)
	args, keys := true, true
	for x in n.args {
		args &&= is_single(x)
	}
	for x in n.keys {
		keys &&= is_single(x)
	}
	switch n.kind {
	case .Identity, .Literal, .Array, .Var, .Break:
		return true
	case .Field, .Format, .Neg, .Label, .Def:
		return a
	case .Index, .Slice, .Pipe, .Binary, .And, .Or, .Alt, .Try, .If:
		return a && b && c
	case .Bind:
		return a && b && keys && len(n.patterns) == 1
	case .String, .Object:
		return args
	case .Reduce:
		return b
	case .Iterate, .Comma, .Foreach:
		return false
	case .Update:
		return n.op == .Modify || b
	case .Call:
		return single_call(n, args, alt, changed)
	}
	return false
}

@(private = "file")
single_call :: proc(n: ^Node, args, alt: bool, changed: ^bool) -> bool {
	if fn := n.callee; fn != nil {
		if n.ref.kind == .Param {
			return fn.params_single[n.ref.slot]
		}
		for a, i in n.args {
			if !is_single(a) && fn.params_single[i] {
				fn.params_single[i], changed^ = false, true
			}
		}
		return fn.single
	}
	if b := n.builtin; b != nil {
		#partial switch b.kind {
		case .Value, .Single_Args:
			return args
		case .Single:
			return true
		case .Breaks:
			return !alt
		}
	}
	return false
}

// `[t[] | f]` or `[t[]]` with `t` and `f` native, collected in one loop.
@(private)
map_parts :: proc(a: ^Node) -> (t: ^Node, f: ^Node, ok: bool) {
	if a == nil {
		return
	}
	it := a
	if a.kind == .Pipe {
		it, f = a.a, a.b
		if .Native not_in f.flags {
			return nil, nil, false
		}
	}
	if it.kind != .Iterate || .Native not_in it.a.flags {
		return nil, nil, false
	}
	return it.a, f, true
}

// `reduce src as $x (init; upd)` eligible for a tight native loop: single variable pattern,
// native init and update, and source either `t[]` (native `t`) or `range(...)` (native args).
@(private = "file")
is_native_reduce :: proc(n: ^Node) -> bool {
	if len(n.patterns) != 1 || n.patterns[0].kind != .Var {
		return false
	}
	if n.a == nil || n.b == nil || n.c == nil || .Native not_in n.b.flags || .Native not_in n.c.flags {
		return false
	}
	if n.a.kind == .Iterate {
		return n.a.a != nil && .Native in n.a.a.flags
	}
	if n.a.kind == .Call && n.a.builtin != nil && n.a.builtin.op == .Range && len(n.a.args) >= 1 && len(n.a.args) <= 3 {
		for arg in n.a.args {
			if arg == nil || .Native not_in arg.flags {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file")
has_distinct_literal_keys :: proc(n: ^Node) -> bool {
	if len(n.args) == 0 || len(n.args) > 32 {
		return false
	}
	for i := 0; i < len(n.args); i += 2 {
		k := n.args[i]
		if k == nil || k.kind != .Literal || k.value.kind != .String || n.args[i + 1] == nil {
			return false
		}
		ks := query.text_of(k.value)
		for j := 0; j < i; j += 2 {
			if query.text_of(n.args[j].value) == ks {
				return false
			}
		}
	}
	return true
}

// Whether `a` is a simple non-optional path chain `.`, `.k`, `.[expr]`, `.a.b[i]` (up to 8 steps).
@(private = "file")
simple_update_lhs :: proc(a: ^Node) -> bool {
	for cur, depth := a, 0; cur != nil; depth += 1 {
		if cur.kind == .Identity {
			return true
		}
		if depth >= 8 || .Opt in cur.flags {
			return false
		}
		if cur.kind == .Field || (cur.kind == .Index && cur.b != nil && .Native in cur.b.flags) {
			cur = cur.a
		} else {
			return false
		}
	}
	return false
}

@(private = "file")
native_kind :: proc(n: ^Node) -> bool {
	#partial switch n.kind {
	case .Identity, .Field, .Index, .Slice, .Literal, .String, .Format, .Array, .Object, .Neg, .Pipe, .Binary, .And, .Or,
	     .Alt, .If, .Try, .Var:
		return true
	case .Bind:
		return len(n.patterns) == 1
	case .Update:
		return simple_update_lhs(n.a)
	case .Call:
		return n.builtin != nil && n.builtin.native
	}
	return false
}
