package jq

import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// ---- Backward demand transfer

@(private = "file")
demand_all_whole :: proc(a: ^Analyzer, nodes: []^Node, env: ^Var_Frame, reason := query.Whole_Reason.Whole_Op) -> (acc: Need) {
	for x in nodes {
		acc = need_join(a, acc, demand_node(a, x, whole_need(reason), env))
	}
	return
}

@(private)
demand_node :: proc(a: ^Analyzer, n: ^Node, out: Need, env: ^Var_Frame) -> Need {
	if n == nil {
		return {}
	}
	if a.call_depth > MAX_CALL_DEPTH {
		taint_outer_env(a, env, .Analysis_Cap, out.facts)
		return whole_need(.Analysis_Cap, out.facts)
	}
	a.call_depth += 1
	defer a.call_depth -= 1

	switch n.kind {
	case .Identity:       return out
	case .Literal, .Break: return {}
	case .Var:
		if n.ref.kind == .Var {
			if f := var_frame_up(env, n.ref.hops); f != nil && int(n.ref.slot) < len(f.slots) {
				f.slots[n.ref.slot] = need_join(a, f.slots[n.ref.slot], out)
			}
		} else if n.ref.kind == .Global && int(n.ref.slot) < len(a.global_to_ext) {
			if ext_i := a.global_to_ext[n.ref.slot]; ext_i >= 0 {
				a.ext_needs[ext_i] = need_join(a, a.ext_needs[ext_i], out)
			}
		}
		return {}
	case .Field:   return demand_node(a, n.a, need_prepend(a, tape.Name(n.name), out), env)
	case .Index:   return demand_index(a, n, out, env)
	case .Slice:   return demand_slice(a, n, out, env)
	case .Iterate: return demand_node(a, n.a, need_prepend(a, tape.All{}, out), env)
	case .String:  return demand_all_whole(a, n.args, env)
	case .Format:  return whole_need(.Whole_Op) if n.a == nil else demand_node(a, n.a, whole_need(.Whole_Op), env)
	case .Array:   return {} if n.a == nil else demand_node(a, n.a, unwrap_container_need(a, out, false, ""), env)
	case .Object:
		acc: Need
		for i := 0; i < len(n.args); i += 2 {
			k, v := n.args[i], n.args[i + 1]
			if k.kind == .Literal && k.value.kind == .String {
				if v != nil {
					acc = need_join(a, acc, demand_node(a, v, unwrap_container_need(a, out, true, query.text_of(k.value)), env))
				}
			} else {
				acc = need_join(a, acc, demand_node(a, k, whole_need(.Dynamic_Step), env))
				if v == nil {
					acc = need_join(a, acc, whole_need(.Dynamic_Step, out.facts))
				} else {
					val_out := whole_need(.Dynamic_Step, out.facts) if out.whole || has_non_shallow_path(out) else Need{}
					acc = need_join(a, acc, demand_node(a, v, val_out, env))
				}
			}
		}
		return acc
	case .Neg:    return demand_node(a, n.a, whole_need(.Whole_Op), env)
	case .Pipe:   return demand_node(a, n.a, demand_node(a, n.b, out, env), env)
	case .Comma:  return need_join(a, demand_node(a, n.a, out, env), demand_node(a, n.b, out, env))
	case .Binary: return need_join(a, demand_node(a, n.a, whole_need(.Whole_Op), env), demand_node(a, n.b, whole_need(.Whole_Op), env))
	case .And, .Or:
		g := grain_need(a, .Exists)
		return need_join(a, demand_node(a, n.a, g, env), demand_node(a, n.b, g, env))
	case .Alt:
		return need_join(a, demand_node(a, n.a, need_join(a, out, grain_need(a, .Exists)), env), demand_node(a, n.b, out, env))
	case .If:
		dc := demand_node(a, n.a, grain_need(a, .Exists), env)
		dt := demand_node(a, n.b, out, env)
		de := demand_node(a, n.c, out, env) if n.c != nil else out
		return need_join(a, need_join(a, dc, dt), de)
	case .Try:
		da := demand_node(a, n.a, out, env)
		if n.b != nil {
			da.facts = demand_node(a, n.b, out, env).facts || da.facts
		}
		return da
	case .Bind:             return demand_bind(a, n, out, env)
	case .Reduce, .Foreach: return demand_fold(a, n, out, env)
	case .Def:              return demand_node(a, n.a, out, env)
	case .Label:
		frame := Var_Frame{parent = env}
		return demand_node(a, n.a, out, &frame)
	case .Update:
		da := demand_node(a, n.a, whole_need(.Whole_Op), env)
		db := demand_node(a, n.b, whole_need(.Whole_Op), env)
		return whole_need(.Whole_Op, out.facts || da.facts || db.facts)
	case .Call: return demand_call(a, n, out, env)
	}
	return whole_need(.Whole_Op, out.facts)
}

@(private = "file")
has_non_shallow_path :: proc "contextless" (n: Need) -> bool {
	for p in n.paths {
		if len(p.steps) > 0 || p.grain == .Whole {
			return true
		}
	}
	return false
}

@(private = "file")
demand_index :: proc(a: ^Analyzer, n: ^Node, out: Need, env: ^Var_Frame) -> Need {
	b := n.b
	if b.kind == .Literal {
		if kind, _, is_fact := query.fact_step_literal(b.value); is_fact {
			return demand_node(a, n.a, whole_need(.Whole_Op, true) if kind == .Content else grain_need(a, .Exists, true), env)
		}
		if query.is_unknown_fact_step_literal(b.value) {
			return demand_node(a, n.a, grain_need(a, .Exists, true), env)
		}
		if b.value.kind == .String {
			return demand_node(a, n.a, need_prepend(a, tape.Name(query.text_of(b.value)), out), env)
		}
		if i, ok := query.as_i64(b.value); ok && i >= -(1 << 30) && i <= (1 << 30) {
			return demand_node(a, n.a, need_prepend(a, tape.Index(int(i)), out), env)
		}
		return demand_node(a, n.a, whole_need(.Dynamic_Step, out.facts), env)
	}
	if b.kind == .Call && b.builtin != nil && (b.builtin.fn == v_fact_step || b.builtin.fn == v_attribute_step) {
		return need_join(a, demand_node(a, b.args[0], whole_need(.Whole_Op), env), demand_node(a, n.a, whole_need(.Dynamic_Step, true), env))
	}
	dk := demand_node(a, b, whole_need(.Whole_Op), env)
	elem_need := need_prepend(a, tape.All{}, out) if !out.whole && len(out.paths) > 0 && all_paths_start_with_name(out) && b.kind != .Array && b.kind != .Object else whole_need(.Dynamic_Step, out.facts)
	return need_join(a, dk, demand_node(a, n.a, elem_need, env))
}

@(private = "file")
all_paths_start_with_name :: proc "contextless" (n: Need) -> bool {
	if n.whole || len(n.paths) == 0 {
		return false
	}
	for p in n.paths {
		if len(p.steps) == 0 {
			return false
		}
		if _, ok := p.steps[0].(tape.Name); !ok {
			return false
		}
	}
	return true
}

@(private = "file")
demand_slice :: proc(a: ^Analyzer, n: ^Node, out: Need, env: ^Var_Frame) -> Need {
	bounds_need := need_join(a, demand_node(a, n.b, whole_need(.Whole_Op), env), demand_node(a, n.c, whole_need(.Whole_Op), env))
	lo, hi, static := i32(0), Maybe(i32)(nil), true
	if n.b != nil {
		lo, static = literal_exact_i32(n.b)
	}
	if static && n.c != nil {
		v, ok := literal_exact_i32(n.c)
		hi, static = v, ok
	}
	if !static {
		return need_join(a, bounds_need, demand_node(a, n.a, whole_need(.Dynamic_Step, out.facts), env))
	}
	elem_out := unwrap_container_need(a, out, false, "")
	if need_is_empty(elem_out) {
		elem_out = grain_need(a, .Exists, out.facts)
	}
	slice_need := need_join(a, grain_need(a, .Keys, out.facts), need_prepend(a, tape.Slice{lo = lo, hi = hi}, elem_out))
	return need_join(a, bounds_need, demand_node(a, n.a, slice_need, env))
}

@(private = "file")
literal_exact_i32 :: proc(n: ^Node) -> (i32, bool) {
	if n.kind != .Literal || n.value.kind != .Int || n.value.i < -(1 << 30) || n.value.i > (1 << 30) {
		return 0, false
	}
	return i32(n.value.i), true
}

@(private = "file")
demand_bind :: proc(a: ^Analyzer, n: ^Node, out: Need, env: ^Var_Frame) -> Need {
	frame := Var_Frame{parent = env, slots = make([]Need, int(n.slots), a.scratch)}
	dot_need := demand_node(a, n.b, out, &frame)
	key_need, pat_need := lift_patterns(a, n.patterns, frame.slots, &frame if len(n.patterns) > 1 else env)
	return need_join(a, need_join(a, dot_need, key_need), demand_node(a, n.a, pat_need, env))
}

@(private = "file")
demand_fold :: proc(a: ^Analyzer, n: ^Node, out: Need, env: ^Var_Frame) -> Need {
	frame := Var_Frame{parent = env, slots = make([]Need, int(n.slots), a.scratch)}
	acc_need := demand_node(a, n.d, out, &frame) if n.kind == .Foreach && n.d != nil else out
	upd_dot := demand_node(a, n.c, acc_need, &frame)
	acc_need.facts ||= upd_dot.facts
	if !acc_need.whole && !need_equal(need_join(a, acc_need, upd_dot), acc_need) {
		acc_need = whole_need(.Whole_Op, acc_need.facts)
		frame.slots = make([]Need, int(n.slots), a.scratch)
		if n.kind == .Foreach && n.d != nil {
			_ = demand_node(a, n.d, out, &frame)
		}
		acc_need.facts = demand_node(a, n.c, acc_need, &frame).facts || acc_need.facts
	}
	key_need, pat_need := lift_patterns(a, n.patterns, frame.slots, &frame if len(n.patterns) > 1 else env)
	return need_join(a, need_join(a, demand_node(a, n.b, acc_need, env), key_need), demand_node(a, n.a, pat_need, env))
}

// Lifts variable demands in `slots` back through `patterns` iteratively (no unbounded recursion).
@(private)
lift_patterns :: proc(a: ^Analyzer, patterns: []^Pattern, slots: []Need, env: ^Var_Frame) -> (key_need, val_need: Need) {
	for pat in patterns {
		kn, vn := lift_pattern(a, pat, slots, env)
		key_need, val_need = need_join(a, key_need, kn), need_join(a, val_need, vn)
	}
	if len(patterns) > 1 && need_is_empty(val_need) {
		val_need = grain_need(a, .Exists)
	}
	return
}

@(private = "file")
lift_pattern :: proc(a: ^Analyzer, root: ^Pattern, slots: []Need, env: ^Var_Frame) -> (key_need, val_need: Need) {
	if root == nil {
		return
	}
	Lift_Frame :: struct {
		pat:                ^Pattern,
		idx:                int,
		val_need, child_vn: Need,
		waiting:            bool,
	}
	stack := make([dynamic]Lift_Frame, 0, 8, a.scratch)
	push_pat :: proc(a: ^Analyzer, stack: ^[dynamic]Lift_Frame, pat: ^Pattern) {
		append(stack, Lift_Frame{pat = pat, idx = len(pat.members) - 1 if pat.kind == .Object else 0, val_need = grain_need(a, .Exists) if pat.kind != .Var else Need{}})
	}
	push_pat(a, &stack, root)
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		pat := f.pat
		done, res_vn := false, Need{}
		switch pat.kind {
		case .Var:
			if int(pat.slot) < len(slots) {
				res_vn = slots[pat.slot]
			}
			done = true
		case .Array:
			if f.waiting {
				f.val_need = need_join(a, f.val_need, need_prepend(a, tape.Index(f.idx), f.child_vn))
				f.waiting, f.idx = false, f.idx + 1
			}
			waiting := false
			for f.idx < len(pat.elems) {
				if elem := pat.elems[f.idx]; elem != nil {
					f.waiting = true
					waiting = true
					push_pat(a, &stack, elem)
					break
				}
				f.val_need = need_join(a, f.val_need, need_prepend(a, tape.Index(f.idx), Need{}))
				f.idx += 1
			}
			if !waiting {
				res_vn, done = f.val_need, true
			}
		case .Object:
			waiting := false
			for f.idx >= 0 {
				m := pat.members[f.idx]
				if m.pattern != nil && !f.waiting {
					f.waiting = true
					waiting = true
					push_pat(a, &stack, m.pattern)
					break
				}
				member_need := f.child_vn if f.waiting else Need{}
				f.waiting, f.child_vn = false, {}
				if m.var != "" && int(m.slot) < len(slots) {
					member_need = need_join(a, member_need, slots[m.slot])
				}
				if m.key != nil && m.key.kind == .Literal && m.key.value.kind == .String {
					f.val_need = need_join(a, f.val_need, need_prepend(a, tape.Name(query.text_of(m.key.value)), member_need))
				} else {
					if m.key != nil {
						key_need = need_join(a, key_need, demand_node(a, m.key, whole_need(.Dynamic_Step), env))
					}
					f.val_need = need_join(a, f.val_need, whole_need(.Dynamic_Step, member_need.facts))
				}
				f.idx -= 1
			}
			if !waiting {
				res_vn, done = f.val_need, true
			}
		}
		if done {
			pop(&stack)
			if len(stack) == 0 {
				val_need = res_vn
			} else {
				stack[len(stack) - 1].child_vn = res_vn
			}
		}
	}
	return
}

@(private)
var_frame_up :: #force_inline proc "contextless" (env: ^Var_Frame, hops: u32) -> ^Var_Frame {
	e := env
	for _ in 0 ..< hops {
		if e == nil {
			return nil
		}
		e = e.parent
	}
	return e
}

@(private = "file")
demand_call :: proc(a: ^Analyzer, n: ^Node, out: Need, env: ^Var_Frame) -> Need {
	#partial switch n.ref.kind {
	case .Param:
		if f := var_frame_up(env, n.ref.hops); f != nil && int(n.ref.slot) < len(f.args) {
			arg := f.args[n.ref.slot]
			return demand_node(a, arg.node, out, arg.env)
		}
		return whole_need(.Dynamic_Call, out.facts)
	case .Def:
		fn := n.callee
		if fn == nil {
			return whole_need(.Dynamic_Call, out.facts)
		}
		if fn.prelude && fn.name == "tostream" && len(fn.params) == 0 {
			return whole_need(.Stream_Mode, out.facts)
		}
		if slice.contains(a.active_fns[:], fn) {
			a.serial += {.Recurses}
			facts := out.facts || demand_all_whole(a, n.args, env, .Dynamic_Call).facts
			taint_outer_env(a, env, .Dynamic_Call, facts)
			return whole_need(.Dynamic_Call, facts)
		}
		memo_key: Memo_Key
		can_memo := len(fn.params) == 0 && len(n.args) == 0 && env == nil && !a.has_reachable_ext
		if can_memo {
			memo_key = {fn, need_hash(out)}
			for e in a.memo {
				if e.key == memo_key && need_equal(e.out, out) {
					return e.result
				}
			}
			if len(a.memo) >= MAX_MEMO_ENTRIES {
				taint_outer_env(a, env, .Analysis_Cap, out.facts)
				return whole_need(.Analysis_Cap, out.facts)
			}
		}
		append(&a.active_fns, fn)
		base := var_frame_up(env, n.ref.hops)
		res: Need
		if len(fn.params) == 0 {
			res = demand_node(a, fn.body, out, base)
		} else {
			frame := Var_Frame{parent = base, args = make([]Arg_Binding, len(n.args), a.scratch)}
			for arg, i in n.args {
				frame.args[i] = {arg, env}
			}
			res = demand_node(a, fn.body, out, &frame)
		}
		pop(&a.active_fns)
		if can_memo {
			append(&a.memo, Memo_Entry{key = memo_key, out = out, result = res})
		}
		return res
	}
	return whole_need(.Dynamic_Call, out.facts) if n.builtin == nil else demand_builtin(a, n, n.builtin, out, env)
}

@(private = "file")
demand_builtin :: proc(a: ^Analyzer, n: ^Node, b: ^Builtin, out: Need, env: ^Var_Frame) -> Need {
	switch b.op {
	case .Empty:       return {}
	case .Select:      return need_join(a, out, demand_node(a, n.args[0], grain_need(a, .Exists), env))
	case .Kind_Filter: return need_join(a, out, grain_need(a, .Exists))
	case .Error:       return demand_node(a, n.args[0], whole_need(.Whole_Op), env) if len(n.args) > 0 else whole_need(.Whole_Op)
	case .Path:
		if is_pure_path_expr(a, n.args[0]) {
			return demand_node(a, n.args[0], {}, env)
		}
		return need_join(a, whole_need(.Whole_Op), demand_node(a, n.args[0], whole_need(.Whole_Op), env))
	case .Getpath:     return demand_getpath(a, n.args[0], out, env)
	case .First, .Limit:
		lim, body := 1, n.args[0]
		if b.op == .Limit {
			k, ok := literal_nonneg_int(n.args[0])
			if !ok {
				return need_join(a, demand_node(a, n.args[0], whole_need(.Whole_Op), env), demand_node(a, n.args[1], out, env))
			}
			if k == 0 {
				return {}
			}
			lim, body = k, n.args[1]
		}
		df := demand_node(a, body, out, env)
		return need_limit(a, df, lim) if is_non_filtering(a, body) && out_safe_for_limit(out) else df
	case .Skip:    return need_join(a, demand_node(a, n.args[0], whole_need(.Whole_Op), env), demand_node(a, n.args[1], out, env))
	case .Last:    return demand_node(a, n.args[0], out, env)
	case .Isempty: return demand_node(a, n.args[0], {}, env)
	case .Range:   return demand_all_whole(a, n.args, env)
	case .Input, .Inputs:
		a.serial += {.Inputs}
		a.inputs_need = need_join(a, a.inputs_need, out)
		return {}
	case .Debug, .Stderr:
		a.serial += {.Messages}
		return whole_need(.Whole_Op, out.facts)
	case .Halt:
		a.serial += {.Halts}
		return {}
	case .Halt_Error:
		a.serial += {.Halts}
		return need_join(a, demand_node(a, n.args[0], whole_need(.Whole_Op), env), whole_need(.Whole_Op))
	case .Css:
		return need_join(a, demand_node(a, n.args[0], whole_need(.Whole_Op), env), whole_need(.Whole_Op, true))
	case .Embed:
		return demand_embed(a, n, out, env)
	case .Windows:
		return need_join(a, demand_node(a, n.args[0], whole_need(.Whole_Op), env), demand_node(a, n.args[1], whole_need(.Whole_Op, out.facts), env))
	case .Moving_Avg:
		return need_join(a, demand_node(a, n.args[0], whole_need(.Whole_Op), env), demand_node(a, n.args[1], whole_need(.Whole_Op), env))
	case .Deltas, .Cumsum, .Cummin, .Cummax, .Pct_Change:
		return demand_node(a, n.args[0], whole_need(.Whole_Op), env)
	case .None:
		args_need := demand_all_whole(a, n.args, env)
		switch b.name {
		case "not", "type", "where":
			return need_join(a, args_need, grain_need(a, .Exists))
		case "length", "keys", "keys_unsorted":
			return need_join(a, args_need, grain_need(a, .Keys))
		case "has":
			if len(n.args) == 1 && n.args[0].kind == .Literal && n.args[0].value.kind == .String {
				return need_join(a, args_need, need_prepend(a, tape.Name(query.text_of(n.args[0].value)), {}, .Exists))
			}
			return need_join(a, args_need, grain_need(a, .Keys))
		case "input_filename", "input_line_number", "$DOCINDEX", "$FILEINDEX", "$FILENAME":
			a.serial += {.Position}
			return args_need
		case "encode":
			return need_join(a, args_need, whole_need(.Whole_Op, true))
		case "now", "builtins", "have_literal_numbers", "have_decnum", "infinite", "nan",
		     "uuid_v4", "uuid_v7", "get_search_list", "get_jq_origin", "get_prog_origin",
		     "_fact_step", "_attribute_step":
			return args_need
		}
		return need_join(a, args_need, whole_need(.Whole_Op, out.facts))
	}
	return whole_need(.Whole_Op, out.facts)
}

@(private = "file")
prepend_all_steps :: proc(a: ^Analyzer, steps: []tape.Step, base: Need) -> Need {
	res := base
	#reverse for s in steps {
		res = need_prepend(a, s, res)
	}
	return res
}

@(private = "file")
demand_getpath :: proc(a: ^Analyzer, arg: ^Node, out: Need, env: ^Var_Frame) -> Need {
	if arg.kind == .Literal && arg.value.kind == .Array {
		items := query.items_of(arg.value)
		steps := make([dynamic]tape.Step, 0, len(items), a.scratch)
		static := true
		for item, i in items {
			if kind, _, is_fact := query.fact_step_literal(item); is_fact {
				if i + 1 == len(items) && kind != .Content {
					return prepend_all_steps(a, steps[:], grain_need(a, .Exists, true))
				}
				return whole_need(.Whole_Op, true)
			}
			if item.kind == .String {
				append(&steps, tape.Name(query.text_of(item)))
			} else if idx, ok := query.as_i64(item); ok && idx >= -(1 << 30) && idx <= (1 << 30) {
				append(&steps, tape.Index(int(idx)))
			} else {
				static = false
				break
			}
		}
		if static {
			return prepend_all_steps(a, steps[:], out)
		}
	}
	return need_join(a, demand_node(a, arg, whole_need(.Whole_Op), env), whole_need(.Dynamic_Step, out.facts))
}

@(private)
literal_nonneg_int :: proc(n: ^Node) -> (int, bool) {
	if n.kind != .Literal || n.value.kind != .Int || n.value.i < 0 || n.value.i > (1 << 30) {
		return 0, false
	}
	return int(n.value.i), true
}

@(private = "file")
is_pure_path_expr :: proc(a: ^Analyzer, root: ^Node) -> bool {
	stack := make([dynamic]^Node, 0, 8, a.scratch)
	append(&stack, root)
	for len(stack) > 0 {
		n := pop(&stack)
		if n == nil {
			return false
		}
		#partial switch n.kind {
		case .Identity:
		case .Field, .Iterate, .Index, .Slice: append(&stack, n.a)
		case .Pipe, .Comma:                    append(&stack, n.b, n.a)
		case .Call:
			if n.builtin == nil || n.builtin.op != .Select {
				return false
			}
		case: return false
		}
	}
	return true
}

@(private = "file")
is_non_filtering :: proc(a: ^Analyzer, root: ^Node) -> bool {
	stack := make([dynamic]^Node, 0, 8, a.scratch)
	append(&stack, root)
	for len(stack) > 0 {
		n := pop(&stack)
		if n == nil {
			return false
		}
		#partial switch n.kind {
		case .Identity:
		case .Field, .Iterate, .Index:
			if .Opt in n.flags || (n.kind == .Index && n.b.kind != .Literal) {
				return false
			}
			append(&stack, n.a)
		case .Pipe: append(&stack, n.b, n.a)
		case:       return false
		}
	}
	return true
}

