package jq

import "base:runtime"
import "core:mem"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Lightweight static root-access path extractor for `check --filter`.
// Walks a compiled jq AST forward from the root input `.` (through local `as $x` bindings and
// non-recursive user `def`s), collecting unguarded static root-relative access paths without
// collapsing on whole-value operations (`select`, `+`, `{a: .x, b: .}`), while skipping optional
// (`?`) and `try`-guarded accesses so static checking has zero false positives.

@(private = "file") MAX_STATIC_PATHS :: 2048
@(private = "file") MAX_STATIC_DEPTH :: 32
@(private = "file") MAX_STATIC_VISITS :: 16384

@(private = "file") Path_State :: struct { known: bool, steps: []tape.Step }
@(private = "file") Static_Arg :: struct { node: ^Node, env: ^Static_Frame }
@(private = "file") Static_Frame :: struct { parent: ^Static_Frame, slots: []Path_State, args: []Static_Arg }

@(private = "file")
Static_Collector :: struct {
	scratch:    runtime.Allocator,
	paths:      [dynamic]query.Demand_Path,
	active_fns: [dynamic]^Func,
	call_depth: int,
	visits:     int,
	err:        runtime.Allocator_Error,
}

// Extracts deduplicated unguarded static root-access paths from `prog`, owned by `allocator`.
// Caller frees the returned slice with `query.destroy_demand_paths(paths, allocator)`.
@(require_results)
static_paths :: proc(prog: ^Program, allocator := context.allocator) -> (paths: []query.Demand_Path, err: runtime.Allocator_Error) {
	if prog == nil || prog.body == nil { return nil, nil }
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)

	c := Static_Collector {
		scratch    = scratch,
		paths      = make([dynamic]query.Demand_Path, 0, 16, scratch) or_return,
		active_fns = make([dynamic]^Func, 0, 16, scratch) or_return,
	}
	_ = walk_node(&c, prog.body, {known = true}, nil)
	if c.err != nil { return nil, c.err }
	if len(c.paths) == 0 { return nil, nil }

	out := make([]query.Demand_Path, len(c.paths), allocator) or_return
	for p, i in c.paths {
		cloned, cerr := slice.clone(p.steps, allocator)
		if cerr != nil {
			for j in 0 ..< i { delete(out[j].steps, allocator) }
			delete(out, allocator)
			return nil, cerr
		}
		out[i] = {steps = cloned, grain = p.grain, attr = p.attr}
	}
	return out, nil
}

@(private = "file")
record_path :: proc(c: ^Static_Collector, steps: []tape.Step, attr := "") {
	if c.err != nil || (len(steps) == 0 && len(attr) == 0) || len(c.paths) >= MAX_STATIC_PATHS { return }
	for p in c.paths {
		if p.attr == attr && tape.steps_equal(p.steps, steps) { return }
	}
	if _, err := append(&c.paths, query.Demand_Path{steps = steps, grain = .Whole, attr = attr}); err != nil { c.err = err }
}

@(private = "file")
extend_state :: proc(c: ^Static_Collector, base: Path_State, step: tape.Step) -> Path_State {
	if !base.known || c.err != nil || len(base.steps) >= MAX_STATIC_DEPTH { return {} }
	next, err := make([]tape.Step, len(base.steps) + 1, c.scratch)
	if err != nil { c.err = err; return {} }
	copy(next, base.steps)
	next[len(base.steps)] = step
	record_path(c, next)
	return {known = true, steps = next}
}

@(private = "file")
frame_up :: #force_inline proc "contextless" (env: ^Static_Frame, hops: u32) -> ^Static_Frame {
	e := env
	for _ in 0 ..< hops {
		if e == nil { return nil }
		e = e.parent
	}
	return e
}

@(private = "file")
walk_all :: proc(c: ^Static_Collector, nodes: []^Node, cur: Path_State, env: ^Static_Frame) {
	for arg in nodes { _ = walk_node(c, arg, cur, env) }
}

@(private = "file")
walk_node :: proc(c: ^Static_Collector, n: ^Node, cur: Path_State, env: ^Static_Frame) -> Path_State {
	if n == nil || c.err != nil || c.visits >= MAX_STATIC_VISITS || c.call_depth > MAX_CALL_DEPTH { return {} }
	c.visits += 1
	c.call_depth += 1
	defer c.call_depth -= 1

	// Inlined `from_entries` probes `.key // .Key // .name // .Name`; skip its body to avoid false positives.
	if n.kind == .Alt && n.name == "from_entries" { return {} }

	switch n.kind {
	case .Identity:       return cur
	case .Literal, .Break: return {}
	case .Var:
		if n.ref.kind == .Var {
			if f := frame_up(env, n.ref.hops); f != nil && int(n.ref.slot) < len(f.slots) { return f.slots[n.ref.slot] }
		}
		return {}
	case .Field:
		base := walk_node(c, n.a, cur, env)
		return {} if .Opt in n.flags else extend_state(c, base, tape.Name(n.name))
	case .Index:
		base := walk_node(c, n.a, cur, env)
		b := n.b
		if b == nil { return {} }
		if b.kind != .Literal { _ = walk_node(c, b, cur, env); return {} }
		if .Opt in n.flags { return {} }
		if _, is_attr, is_fact := query.fact_step_literal(b.value); is_fact {
			if is_attr && base.known {
				if aname, aok := query.fact_step_attr_literal(b.value); aok {
					record_path(c, base.steps, aname)
				}
			}
			return {}
		}
		if query.is_unknown_fact_step_literal(b.value) { return {} }
		if b.value.kind == .String { return extend_state(c, base, tape.Name(query.text_of(b.value))) }
		if idx, ok := query.as_i64(b.value); ok && idx >= -(1 << 30) && idx <= (1 << 30) { return extend_state(c, base, tape.Index(int(idx))) }
		return {}
	case .Slice:
		base := walk_node(c, n.a, cur, env)
		_ = walk_node(c, n.b, cur, env)
		_ = walk_node(c, n.c, cur, env)
		if .Opt in n.flags { return {} }
		lo := i32(n.b.value.i) if (n.b != nil && n.b.kind == .Literal && n.b.value.kind == .Int && n.b.value.i >= -(1 << 30) && n.b.value.i <= (1 << 30)) else i32(0)
		hi := Maybe(i32)(i32(n.c.value.i)) if (n.c != nil && n.c.kind == .Literal && n.c.value.kind == .Int && n.c.value.i >= -(1 << 30) && n.c.value.i <= (1 << 30)) else nil
		_ = extend_state(c, base, tape.Slice{lo = lo, hi = hi})
		return {}
	case .Iterate:
		base := walk_node(c, n.a, cur, env)
		return {} if .Opt in n.flags else extend_state(c, base, tape.All{})
	case .String:
		walk_all(c, n.args, cur, env)
		return {}
	case .Format, .Array, .Neg:
		_ = walk_node(c, n.a, cur, env)
		return {}
	case .Object:
		for i := 0; i < len(n.args); i += 2 {
			if k := n.args[i]; k != nil && k.kind != .Literal { _ = walk_node(c, k, cur, env) }
			_ = walk_node(c, n.args[i + 1], cur, env)
		}
		return {}
	case .Pipe:
		return walk_node(c, n.b, walk_node(c, n.a, cur, env), env)
	case .Comma, .Binary, .And, .Or, .Alt:
		_ = walk_node(c, n.a, cur, env)
		_ = walk_node(c, n.b, cur, env)
		return {}
	case .If:
		_ = walk_node(c, n.a, cur, env)
		_ = walk_node(c, n.b, cur, env)
		_ = walk_node(c, n.c, cur, env)
		return {}
	case .Try:
		// Guarded expression: skip `n.a`; catch handler receives error string, not input document.
		_ = walk_node(c, n.b, {}, env)
		return {}
	case .Bind:
		rhs := walk_node(c, n.a, cur, env)
		slots, err := make([]Path_State, int(n.slots), c.scratch)
		if err != nil { c.err = err; return {} }
		if len(n.patterns) == 1 && n.patterns[0] != nil { bind_pattern(c, n.patterns[0], rhs, slots, env) }
		frame := Static_Frame{parent = env, slots = slots}
		return walk_node(c, n.b, cur, &frame)
	case .Reduce, .Foreach:
		stream_state := walk_node(c, n.a, cur, env)
		_ = walk_node(c, n.b, cur, env)
		slots, err := make([]Path_State, int(n.slots), c.scratch)
		if err != nil { c.err = err; return {} }
		if len(n.patterns) == 1 && n.patterns[0] != nil { bind_pattern(c, n.patterns[0], stream_state, slots, env) }
		frame := Static_Frame{parent = env, slots = slots}
		_ = walk_node(c, n.c, {}, &frame)
		_ = walk_node(c, n.d, {}, &frame)
		return {}
	case .Def:
		return walk_node(c, n.a, cur, env)
	case .Label:
		frame := Static_Frame{parent = env}
		return walk_node(c, n.a, cur, &frame)
	case .Update:
		if n.op == .Assign {
			// Assigning a new leaf object key (e.g. `.total = .price * .qty`) is valid on a closed input schema;
			// still check the container prefix of `n.a` and all reads in `n.b`.
			if n.a != nil && (n.a.kind == .Field || (n.a.kind == .Index && n.a.b != nil && n.a.b.kind == .Literal && n.a.b.value.kind == .String)) {
				_ = walk_node(c, n.a.a, cur, env)
			} else {
				_ = walk_node(c, n.a, cur, env)
			}
			_ = walk_node(c, n.b, cur, env)
			return {}
		}
		lhs := walk_node(c, n.a, cur, env)
		_ = walk_node(c, n.b, lhs if n.op == .Modify else cur, env)
		return {}
	case .Call:
		return walk_call(c, n, cur, env)
	}
	return {}
}

@(private = "file")
bind_pattern :: proc(c: ^Static_Collector, pat: ^Pattern, val: Path_State, slots: []Path_State, env: ^Static_Frame) {
	if pat == nil || c.err != nil { return }
	switch pat.kind {
	case .Var:
		if int(pat.slot) < len(slots) { slots[pat.slot] = val }
	case .Array:
		for elem, i in pat.elems {
			bind_pattern(c, elem, extend_state(c, val, tape.Index(i)), slots, env)
		}
	case .Object:
		for m in pat.members {
			ms: Path_State
			if m.key != nil && m.key.kind == .Literal && m.key.value.kind == .String {
				ms = extend_state(c, val, tape.Name(query.text_of(m.key.value)))
			} else if m.key != nil {
				_ = walk_node(c, m.key, val, env)
			}
			if m.var != "" && int(m.slot) < len(slots) { slots[m.slot] = ms }
			bind_pattern(c, m.pattern, ms, slots, env)
		}
	}
}

@(private = "file")
walk_call :: proc(c: ^Static_Collector, n: ^Node, cur: Path_State, env: ^Static_Frame) -> Path_State {
	#partial switch n.ref.kind {
	case .Param:
		if f := frame_up(env, n.ref.hops); f != nil && int(n.ref.slot) < len(f.args) {
			arg := f.args[n.ref.slot]
			return walk_node(c, arg.node, cur, arg.env)
		}
		return {}
	case .Def:
		fn := n.callee
		if fn == nil { return {} }
		if fn.prelude { return walk_prelude_call(c, fn, n.args, cur, env) }
		if slice.contains(c.active_fns[:], fn) { walk_all(c, n.args, cur, env); return {} }
		if _, err := append(&c.active_fns, fn); err != nil { c.err = err; return {} }
		defer pop(&c.active_fns)
		base := frame_up(env, n.ref.hops)
		if len(fn.params) == 0 { return walk_node(c, fn.body, cur, base) }
		args, err := make([]Static_Arg, len(n.args), c.scratch)
		if err != nil { c.err = err; return {} }
		for arg, i in n.args { args[i] = {arg, env} }
		frame := Static_Frame{parent = base, args = args}
		return walk_node(c, fn.body, cur, &frame)
	}
	if n.builtin == nil { return {} }
	switch n.builtin.op {
	case .Select:
		if len(n.args) > 0 { _ = walk_node(c, n.args[0], cur, env) }
		return cur
	case .Kind_Filter, .Debug, .Stderr:
		return cur
	case .First, .Last:
		return walk_node(c, n.args[0], cur, env) if len(n.args) > 0 else {}
	case .Limit, .Skip:
		if len(n.args) >= 2 { _ = walk_node(c, n.args[0], cur, env); return walk_node(c, n.args[1], cur, env) }
		return {}
	case .Getpath:
		if len(n.args) == 1 {
			if arg := n.args[0]; arg.kind == .Literal && arg.value.kind == .Array {
				state := cur
				for item in query.items_of(arg.value) {
					if _, _, is_fact := query.fact_step_literal(item); is_fact { return {} }
					if item.kind == .String { state = extend_state(c, state, tape.Name(query.text_of(item))) } else if idx, ok := query.as_i64(item); ok && idx >= -(1 << 30) && idx <= (1 << 30) { state = extend_state(c, state, tape.Index(int(idx))) } else { return {} }
				}
				return state
			}
			_ = walk_node(c, n.args[0], cur, env)
		}
		return {}
	case .Empty, .Halt, .Input, .Inputs:
		return {}
	case .Path, .Isempty, .Range, .Error, .Halt_Error, .Css, .None:
		walk_all(c, n.args, cur, env)
		return {}
	}
	return {}
}

@(private = "file")
walk_prelude_call :: proc(c: ^Static_Collector, fn: ^Func, args: []^Node, cur: Path_State, env: ^Static_Frame) -> Path_State {
	switch fn.name {
	case "map", "sort_by", "group_by", "unique_by", "max_by", "min_by", "map_values",
	     "avg", "variance", "stddev", "median", "frequency":
		if len(args) == 1 { _ = walk_node(c, args[0], extend_state(c, cur, tape.All{}), env) }
		return {}
	case "any", "all", "INDEX":
		if len(args) == 1 { _ = walk_node(c, args[0], extend_state(c, cur, tape.All{}), env) } else if len(args) == 2 { _ = walk_node(c, args[1], walk_node(c, args[0], cur, env), env) }
		return {}
	case "quantile":
		if len(args) == 2 { _ = walk_node(c, args[0], cur, env); _ = walk_node(c, args[1], extend_state(c, cur, tape.All{}), env) }
		return {}
	case "JOIN":
		if len(args) == 2 { _ = walk_node(c, args[0], cur, env); _ = walk_node(c, args[1], extend_state(c, cur, tape.All{}), env) } else if len(args) >= 3 { _ = walk_node(c, args[0], cur, env); _ = walk_node(c, args[2], walk_node(c, args[1], cur, env), env) }
		return {}
	case "first":
		if len(args) == 0 { return extend_state(c, cur, tape.Index(0)) }
	case "last":
		if len(args) == 0 { return extend_state(c, cur, tape.Index(-1)) }
	case "nth":
		if len(args) == 1 {
			if args[0].kind == .Literal {
				if idx, ok := query.as_i64(args[0].value); ok && idx >= -(1 << 30) && idx <= (1 << 30) { return extend_state(c, cur, tape.Index(int(idx))) }
			}
			_ = walk_node(c, args[0], cur, env)
		} else if len(args) == 2 {
			_ = walk_node(c, args[0], cur, env)
			return walk_node(c, args[1], cur, env)
		}
		return {}
	case "debug":
		if len(args) == 1 { _ = walk_node(c, args[0], cur, env) }
		return cur
	case "finites", "normals":
		return cur
	case "recurse", "walk", "with_entries", "from_entries", "to_entries", "paths",
	     "tostream", "fromstream", "combinations", "transpose", "until", "while", "repeat":
		return {}
	}
	walk_all(c, args, cur, env)
	return {}
}
