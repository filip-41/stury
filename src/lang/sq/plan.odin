package sq

import "base:runtime"
import "core:mem"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Static demand analysis for compiled sq programs: derives per-source path demand,
// fact/attribute requirements, auxiliary source demand, and serial requirements.

@(private) MAX_SQ_ANALYSIS_DEPTH :: 32
@(private) MAX_SQ_CALL_DEPTH     :: 64
@(private) MAX_SQ_EXPANSIONS     :: 2048

@(private)
Slot_Kind :: enum u8 {
	Flow,
	Alias,
}

@(private)
Sq_Slot_Bind :: struct {
	key:       int,
	is_param:  bool,
	kind:      Slot_Kind,
	need:      query.Need,
	alias:     ^Expr,
	alias_env: ^Sq_Env,
	used:      bool,
}

@(private)
Sq_Env :: struct {
	parent: ^Sq_Env,
	slots:  [dynamic]Sq_Slot_Bind,
}

@(private)
Aux_State :: struct {
	name:        string,
	path:        string,
	source_file: string,
	format_hint: string,
	is_uri:      bool,
	slot:        int,
	need:        query.Need,
}

@(private)
Sq_Analyzer :: struct {
	prog:           ^Program,
	scratch:        runtime.Allocator,
	main_need:      query.Need,
	top_env:        ^Sq_Env,
	aux:            [dynamic]Aux_State,
	serial:         [dynamic]string,
	active_defs:    [dynamic]int,
	call_depth:     int,
	depth:          int,
	expansions:     int,
	raw_input_used: bool,
	sources_whole:  bool,
	sources_facts:  bool,
	dry_run:        bool,
}

@(private)
sq_new_env :: proc(a: ^Sq_Analyzer, parent: ^Sq_Env) -> ^Sq_Env {
	env, _ := new(Sq_Env, a.scratch)
	if env == nil {
		return nil
	}
	env.parent = parent
	env.slots.allocator = a.scratch
	return env
}

@(private)
sq_env_add_flow :: proc(env: ^Sq_Env, slot: int) {
	if env == nil || slot < 0 {
		return
	}
	for b in env.slots {
		if !b.is_param && b.key == slot {
			return
		}
	}
	append(&env.slots, Sq_Slot_Bind{key = slot, kind = .Flow})
}

@(private)
sq_env_add_alias :: proc(env: ^Sq_Env, key: int, is_param: bool, expr: ^Expr, alias_env: ^Sq_Env) {
	if env == nil || key < 0 {
		return
	}
	for &b in env.slots {
		if b.is_param == is_param && b.key == key {
			b.kind = .Alias
			b.alias = expr
			b.alias_env = alias_env
			return
		}
	}
	append(&env.slots, Sq_Slot_Bind{key = key, is_param = is_param, kind = .Alias, alias = expr, alias_env = alias_env})
}

@(private)
sq_env_find :: proc(env: ^Sq_Env, key: int, is_param: bool) -> ^Sq_Slot_Bind {
	for e := env; e != nil; e = e.parent {
		for &b in e.slots {
			if b.is_param == is_param && b.key == key {
				return &b
			}
		}
	}
	return nil
}

@(private)
sq_add_pattern_flow :: proc(env: ^Sq_Env, pat: ^Pattern, depth := 0) {
	if env == nil || pat == nil || depth > MAX_SQ_ANALYSIS_DEPTH {
		return
	}
	switch pat.kind {
	case .Bind:
		sq_env_add_flow(env, pat.slot)
	case .Array:
		for item in pat.items {
			sq_add_pattern_flow(env, item, depth + 1)
		}
		if pat.has_rest {
			sq_env_add_flow(env, pat.rest_slot)
		}
	case .Record:
		for f in pat.fields {
			sq_add_pattern_flow(env, f.pattern, depth + 1)
		}
		if pat.has_rest {
			sq_env_add_flow(env, pat.rest_slot)
		}
	case .Regex, .Peg:
		for cap in pat.captures {
			sq_env_add_flow(env, cap.slot)
		}
	case .Structural:
		sq_add_pattern_flow(env, pat.inner, depth + 1)
	case .Or:
		for alt in pat.alts {
			sq_add_pattern_flow(env, alt, depth + 1)
		}
	case .Wildcard, .Absent, .Null, .Bool, .Int, .Float, .String, .Glob:
	}
}

@(private)
sq_flow_slot_need :: proc(env: ^Sq_Env, slot: int) -> query.Need {
	if slot < 0 {
		return {}
	}
	if b := sq_env_find(env, slot, false); b != nil && b.kind == .Flow {
		return b.need
	}
	return {}
}

// Lifts the demands collected for pattern-binding slots back to the pattern's root value.
@(private)
sq_lift_pattern_need :: proc(a: ^Sq_Analyzer, pat: ^Pattern, env: ^Sq_Env, prefix: []tape.Step, depth := 0) -> query.Need {
	if pat == nil || env == nil || depth > MAX_SQ_ANALYSIS_DEPTH {
		return {}
	}
	switch pat.kind {
	case .Bind:
		return query.need_prefix(a.scratch, prefix, sq_flow_slot_need(env, pat.slot), MAX_SQ_ANALYSIS_DEPTH)
	case .Array:
		acc := query.need_prefix(a.scratch, prefix, query.grain_need(a.scratch, .Keys), MAX_SQ_ANALYSIS_DEPTH)
		for item, i in pat.items {
			nxt := make([]tape.Step, len(prefix) + 1, a.scratch)
			if nxt == nil {
				return query.whole_need(.Analysis_Cap, acc.facts)
			}
			copy(nxt[:len(prefix)], prefix)
			nxt[len(prefix)] = tape.Index(i)
			acc = query.need_join(a.scratch, acc, sq_lift_pattern_need(a, item, env, nxt, depth + 1))
		}
		if pat.has_rest && pat.rest_slot >= 0 {
			rest_need := sq_flow_slot_need(env, pat.rest_slot)
			if !query.need_is_empty(rest_need, false) {
				acc = query.need_join(a.scratch, acc, query.need_prefix(a.scratch, prefix, query.whole_need(.Whole_Op, rest_need.facts), MAX_SQ_ANALYSIS_DEPTH))
			}
		}
		return acc
	case .Record:
		acc: query.Need
		if len(pat.fields) == 0 {
			acc = query.need_prefix(a.scratch, prefix, query.grain_need(a.scratch, .Exists), MAX_SQ_ANALYSIS_DEPTH)
		}
		for f in pat.fields {
			nxt := make([]tape.Step, len(prefix) + 1, a.scratch)
			if nxt == nil {
				return query.whole_need(.Analysis_Cap, acc.facts)
			}
			copy(nxt[:len(prefix)], prefix)
			nxt[len(prefix)] = tape.Name(f.key)
			sub := sq_lift_pattern_need(a, f.pattern, env, nxt, depth + 1)
			if query.need_is_empty(sub, false) {
				sub = query.need_prefix(a.scratch, nxt, query.grain_need(a.scratch, .Exists), MAX_SQ_ANALYSIS_DEPTH)
			}
			acc = query.need_join(a.scratch, acc, sub)
		}
		if pat.has_rest && pat.rest_slot >= 0 {
			rest_need := sq_flow_slot_need(env, pat.rest_slot)
			if !query.need_is_empty(rest_need, false) {
				acc = query.need_join(a.scratch, acc, query.need_prefix(a.scratch, prefix, query.whole_need(.Whole_Op, rest_need.facts), MAX_SQ_ANALYSIS_DEPTH))
			}
		}
		return acc
	case .Regex, .Peg:
		facts := false
		for cap in pat.captures {
			n := sq_flow_slot_need(env, cap.slot)
			facts = facts || n.facts
		}
		return query.need_prefix(a.scratch, prefix, query.whole_need(.Whole_Op, facts), MAX_SQ_ANALYSIS_DEPTH)
	case .Structural:
		return sq_lift_pattern_need(a, pat.inner, env, prefix, depth + 1)
	case .Or:
		acc: query.Need
		for alt in pat.alts {
			acc = query.need_join(a.scratch, acc, sq_lift_pattern_need(a, alt, env, prefix, depth + 1))
		}
		return acc
	case .Null, .Bool, .Int, .Float, .String, .Glob:
		return query.need_prefix(a.scratch, prefix, query.whole_need(.Whole_Op), MAX_SQ_ANALYSIS_DEPTH)
	case .Wildcard, .Absent:
		return {}
	}
	return {}
}

@(private)
sq_find_def_decl :: proc(prog: ^Program, def_index: int) -> ^Decl {
	if prog == nil || def_index < 0 || def_index >= len(prog.defs) {
		return nil
	}
	return prog.defs[def_index]
}

@(private)
sq_aux_add :: proc(a: ^Sq_Analyzer, name: string, is_uri: bool, slot := -1, path := "", format_hint := "", source_file := "") -> int {
	if name == "" {
		return -1
	}
	for &au, i in a.aux {
		if au.name == name {
			if is_uri { au.is_uri = true }
			if slot >= 0 && au.slot < 0 { au.slot = slot }
			if path != "" && au.path == "" { au.path = path }
			if source_file != "" && au.source_file == "" { au.source_file = source_file }
			if format_hint != "" && au.format_hint == "" { au.format_hint = format_hint }
			return i
		}
	}
	append(&a.aux, Aux_State{name = name, path = path, source_file = source_file, format_hint = format_hint, is_uri = is_uri, slot = slot})
	return len(a.aux) - 1
}

@(private)
sq_aux_add_need :: proc(a: ^Sq_Analyzer, idx: int, n: query.Need) {
	if idx < 0 || idx >= len(a.aux) {
		return
	}
	a.aux[idx].need = query.need_join(a.scratch, a.aux[idx].need, n)
}

@(private)
sq_aux_index_for_slot :: proc(a: ^Sq_Analyzer, slot: int) -> int {
	if slot < 0 {
		return -1
	}
	for au, i in a.aux {
		if au.slot == slot {
			return i
		}
	}
	return -1
}

@(private)
sq_add_serial :: proc(a: ^Sq_Analyzer, why: string) {
	if a == nil || a.dry_run || why == "" {
		return
	}
	for s in a.serial {
		if s == why {
			return
		}
	}
	append(&a.serial, why)
}

@(private)
sq_is_host_ident :: proc "contextless" (e: ^Expr, host: Host_Binding_Kind) -> bool {
	return e != nil && e.kind == .Ident && e.is_builtin && e.host == host
}

@(private)
sq_is_input_ident :: proc "contextless" (e: ^Expr) -> bool {
	return sq_is_host_ident(e, .Input)
}

@(private)
sq_init_analyzer :: proc(a: ^Sq_Analyzer, prog: ^Program, scratch: runtime.Allocator) {
	a.prog = prog
	a.scratch = scratch
	a.top_env = sq_new_env(a, nil)
	a.aux.allocator = scratch
	a.serial.allocator = scratch
	a.active_defs.allocator = scratch
	for i in 0 ..< len(prog.decls) {
		d := &prog.decls[i]
		switch d.kind {
		case .Source:
			sf, has_sf := program_source_for(prog, d.span)
			decl_file := sf.name if has_sf else ""
			if d.source_spec.kind == .Text {
				sq_aux_add(a, d.name, true, d.slot, path = d.source_spec.text, source_file = decl_file)
			} else if d.source_spec.kind == .Call {
				src_path := ""
				if len(d.source_spec.args) >= 1 {
					if v, ok := sq_static_literal_value(d.source_spec.args[0]); ok && v.kind == .String {
						src_path = query.text_of(v)
					}
				}
				sq_aux_add(a, d.name, false, d.slot, path = src_path, format_hint = d.source_spec.name, source_file = decl_file)
			} else {
				sq_aux_add(a, d.name, false, d.slot, source_file = decl_file)
			}
		case .Let:
			if d.pattern != nil && d.pattern.kind != .Bind {
				sq_add_pattern_flow(a.top_env, d.pattern)
			} else if d.slot >= 0 && d.expr != nil {
				sq_env_add_alias(a.top_env, d.slot, false, d.expr, a.top_env)
			}
		case .Input, .Shape, .Def, .Include:
		}
	}
}

// ---- Backward demand transfer

@(private)
sq_static_int_expr :: #force_inline proc "contextless" (e: ^Expr) -> (i64, bool) {
	v, ok := sq_static_literal_value(e)
	return v.i, ok && v.kind == .Int
}

@(private)
sq_static_literal_value :: proc "contextless" (e: ^Expr) -> (query.Value, bool) {
	if e == nil {
		return {}, false
	}
	#partial switch e.kind {
	case .Null:   return query.NULL, true
	case .Bool:   return query.bool_value(e.bool_val), true
	case .Int:    return query.int_value(e.int_val), true
	case .Float:  return query.double_value(e.float_val), true
	case .String: return query.text_borrowed(e.text), true
	case .Unary:
		if e.unop == .Neg && e.a != nil {
			if e.a.kind == .Int && e.a.int_val != min(i64) {
				return query.int_value(-e.a.int_val), true
			}
			if e.a.kind == .Float {
				return query.double_value(-e.a.float_val), true
			}
		}
	}
	return {}, false
}

@(private)
sq_is_slot_ident :: #force_inline proc "contextless" (e: ^Expr, slot: int) -> bool {
	return e != nil && slot >= 0 && e.kind == .Ident && !e.is_builtin && !e.is_param && e.slot == slot
}

// Peels static postfix steps (`.field`, `?.field`, `[lit]`, `?[lit]`, and optionally slices)
// from `e`, returning the root expression and reversing appended steps to root-first order.
@(private)
MAX_STATIC_INDEX :: i64(1 << 30)

@(private = "file")
sq_static_slice_bounds :: proc(e: ^Expr) -> (lo: i32, hi: Maybe(i32), ok: bool) {
	if e.lo != nil {
		iv, iok := sq_static_int_expr(e.lo)
		if !iok || iv < -MAX_STATIC_INDEX || iv > MAX_STATIC_INDEX { return 0, nil, false }
		lo = i32(iv)
	}
	if e.hi != nil {
		iv, iok := sq_static_int_expr(e.hi)
		if !iok || iv < -MAX_STATIC_INDEX || iv > MAX_STATIC_INDEX { return 0, nil, false }
		hi = i32(iv)
	}
	return lo, hi, true
}

@(private)
sq_peel_postfix_steps :: proc(
	e: ^Expr,
	steps: ^[dynamic]tape.Step,
	allow_slice := false,
) -> (root: ^Expr, ok: bool) {
	at := len(steps^) if steps != nil else 0
	cur := e
	for cur != nil {
		#partial switch cur.kind {
		case .Member, .Opt_Member:
			if steps != nil { append(steps, tape.Name(cur.name)) }
			cur = cur.base
		case .Index, .Opt_Index:
			v, vok := sq_static_literal_value(cur.lo)
			if !vok || (v.kind != .String && v.kind != .Int) || (v.kind == .Int && (v.i < -MAX_STATIC_INDEX || v.i > MAX_STATIC_INDEX)) {
				if steps != nil { resize(steps, at) }
				return nil, false
			}
			if steps != nil {
				step: tape.Step = tape.Name(query.text_of(v)) if v.kind == .String else tape.Index(int(v.i))
				append(steps, step)
			}
			cur = cur.base
		case .Slice, .Opt_Slice:
			if !allow_slice {
				if steps != nil { resize(steps, at) }
				return nil, false
			}
			lo, hi, bok := sq_static_slice_bounds(cur)
			if !bok {
				if steps != nil { resize(steps, at) }
				return nil, false
			}
			if steps != nil { append(steps, tape.Slice{lo = lo, hi = hi}) }
			cur = cur.base
		case:
			if steps != nil { slice.reverse(steps^[at:]) }
			return cur, true
		}
	}
	if steps != nil { resize(steps, at) }
	return nil, false
}

@(private)
sq_collect_input_path :: proc(e: ^Expr, steps: ^[dynamic]tape.Step, allow_slice := false) -> bool {
	at := len(steps^)
	root, ok := sq_peel_postfix_steps(e, steps, allow_slice = allow_slice)
	if ok && sq_is_input_ident(root) { return true }
	resize(steps, at)
	return false
}

@(private)
sq_demand_cond :: proc(a: ^Sq_Analyzer, e: ^Expr, env: ^Sq_Env) -> query.Need {
	if e == nil {
		return {}
	}
	if a.depth >= MAX_SQ_ANALYSIS_DEPTH {
		return query.whole_need(.Analysis_Cap)
	}
	a.depth += 1
	defer a.depth -= 1
	if e.kind == .Binary {
		#partial switch e.op {
		case .And, .Or:
			return query.need_join(a.scratch,
				sq_demand_cond(a, e.a, env),
				sq_demand_cond(a, e.b, env))
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .In, .Not_In:
			o := query.whole_need(.Whole_Op)
			return query.need_join(a.scratch,
				sq_demand_expr(a, e.a, o, env),
				sq_demand_expr(a, e.b, o, env))
		case .Same, .Is:
			o := query.whole_need(.Whole_Op, true)
			res := query.need_join(a.scratch,
				sq_demand_expr(a, e.a, o, env),
				sq_demand_expr(a, e.b, o, env))
			res.facts = true
			return res
		}
	}
	if e.kind == .Unary && e.unop == .Not {
		return sq_demand_cond(a, e.a, env)
	}
	return sq_demand_expr(a, e, query.grain_need(a.scratch, .Exists), env)
}

@(private)
sq_propagate_iter_source :: proc(a: ^Sq_Analyzer, source: ^Expr, elem_need: query.Need, facts := false) -> query.Need {
	elem_facts := elem_need.facts || facts
	if query.need_is_empty(elem_need, false) {
		return query.grain_need(a.scratch, .Keys, elem_facts)
	}
	if source != nil && source.cat == .Sequence {
		out := elem_need
		out.facts = elem_facts
		return out
	}
	if elem_need.whole {
		return query.need_prepend(a.scratch, tape.All{}, query.whole_need(.Whole_Op, elem_facts), .Exists, MAX_SQ_ANALYSIS_DEPTH)
	}
	has_nonempty := false
	for p in elem_need.paths {
		if len(p.steps) > 0 {
			has_nonempty = true
			break
		}
	}
	if !has_nonempty {
		for p in elem_need.paths {
			if p.grain == .Whole {
				return query.need_prepend(a.scratch, tape.All{}, query.whole_need(.Whole_Op, elem_facts), .Exists, MAX_SQ_ANALYSIS_DEPTH)
			}
		}
		return query.grain_need(a.scratch, .Keys, elem_facts)
	}
	ps := make([]query.Demand_Path, len(elem_need.paths), a.scratch)
	if ps == nil {
		return query.whole_need(.Analysis_Cap, elem_facts)
	}
	n := 0
	for p in elem_need.paths {
		if len(p.steps) == 0 && p.grain != .Whole {
			continue
		}
		if len(p.steps) + 1 > MAX_SQ_ANALYSIS_DEPTH {
			return query.whole_need(.Analysis_Cap, elem_facts)
		}
		steps := make([]tape.Step, len(p.steps) + 1, a.scratch)
		if steps == nil {
			return query.whole_need(.Analysis_Cap, elem_facts)
		}
		steps[0] = tape.All{}
		copy(steps[1:], p.steps)
		ps[n] = {steps = steps, grain = p.grain, limit = p.limit}
		n += 1
	}
	if n == 0 {
		return query.grain_need(a.scratch, .Keys, elem_facts)
	}
	return {facts = elem_facts, paths = ps[:n]}
}

@(private)
sq_demand_let_rhs :: proc(
	a: ^Sq_Analyzer,
	pat: ^Pattern,
	slot: int,
	expr: ^Expr,
	has_type: bool,
	env: ^Sq_Env,
) -> (need: query.Need, demanded: bool) {
	if expr == nil {
		return {}, false
	}
	if pat != nil && pat.kind != .Bind {
		pat_need := sq_lift_pattern_need(a, pat, env, nil)
		if has_type {
			pat_need = query.whole_need(.Whole_Op, pat_need.facts)
		} else if query.need_is_empty(pat_need, false) {
			pat_need = query.grain_need(a.scratch, .Exists)
		}
		return sq_demand_expr(a, expr, pat_need, env), true
	}
	b := sq_env_find(env, slot, false)
	used := b != nil && b.used
	if has_type || (!used && expr.cat != .Sequence) {
		return sq_demand_expr(a, expr, query.whole_need(.Whole_Op), env), true
	}
	return {}, false
}

@(private)
sq_demand_clauses :: proc(
	a: ^Sq_Analyzer,
	clauses: []Clause,
	terminal: Terminal_Kind,
	terminal_expr: ^Expr,
	out: query.Need,
	frame: ^Sq_Env,
	outer_env: ^Sq_Env,
	allow_join: bool,
) -> query.Need {
	for cl in clauses {
		if allow_join && cl.kind == .Join {
			sq_add_pattern_flow(frame, cl.pattern)
		} else if cl.kind == .Let {
			if cl.pattern != nil && cl.pattern.kind != .Bind {
				sq_add_pattern_flow(frame, cl.pattern)
			} else if cl.slot >= 0 {
				sq_env_add_alias(frame, cl.slot, false, cl.expr, frame)
			}
		}
	}
	acc: query.Need
	switch terminal {
	case .Yield:
		acc = query.need_join(a.scratch, acc, sq_demand_expr(a, terminal_expr, out, frame))
	case .Nested:
		if terminal_expr != nil {
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, terminal_expr, out, frame))
		}
	case .None:
	}
	for cl in clauses {
		switch cl.kind {
		case .Where:
			acc = query.need_join(a.scratch, acc, sq_demand_cond(a, cl.expr, frame))
		case .Join:
			if allow_join {
				acc = query.need_join(a.scratch, acc, sq_demand_cond(a, cl.on, frame))
			}
		case .Let:
		case .Order:
			sq_add_serial(a, "order by")
			for item in cl.order_items {
				acc = query.need_join(a.scratch, acc, sq_demand_expr(a, item.expr, query.whole_need(.Whole_Op), frame))
			}
		case .Limit:
			sq_add_serial(a, "limit")
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, cl.expr, query.whole_need(.Whole_Op), outer_env))
		case .Offset:
			sq_add_serial(a, "offset")
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, cl.expr, query.whole_need(.Whole_Op), outer_env))
		}
	}
	#reverse for cl in clauses {
		if cl.kind == .Let {
			if n, ok := sq_demand_let_rhs(a, cl.pattern, cl.slot, cl.expr, cl.has_type, frame); ok {
				acc = query.need_join(a.scratch, acc, n)
			}
		}
	}
	if allow_join {
		#reverse for cl in clauses {
			if cl.kind != .Join { continue }
			elem_need := sq_lift_pattern_need(a, cl.pattern, frame, nil)
			src_out := sq_propagate_iter_source(a, cl.expr, elem_need, acc.facts)
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, cl.expr, src_out, frame))
		}
	}
	return acc
}

@(private)
sq_demand_for :: proc(a: ^Sq_Analyzer, fb: ^For_Block, out: query.Need, env: ^Sq_Env) -> query.Need {
	if fb == nil {
		return {}
	}
	frame := sq_new_env(a, env)
	if frame == nil {
		return query.whole_need(.Analysis_Cap, out.facts)
	}
	sq_add_pattern_flow(frame, fb.pattern)
	term_expr := fb.nested if fb.terminal == .Nested else fb.terminal_expr
	acc := sq_demand_clauses(a, fb.clauses, fb.terminal, term_expr, out, frame, env, allow_join = true)
	elem_need := sq_lift_pattern_need(a, fb.pattern, frame, nil)
	src_out := sq_propagate_iter_source(a, fb.source, elem_need, acc.facts)
	return query.need_join(a.scratch, acc, sq_demand_expr(a, fb.source, src_out, env))
}

@(private)
sq_demand_group :: proc(a: ^Sq_Analyzer, gb: ^Group_Block, out: query.Need, env: ^Sq_Env) -> query.Need {
	if gb == nil {
		return {}
	}
	sq_add_serial(a, "group")
	body_frame := sq_new_env(a, env)
	if body_frame == nil {
		return query.whole_need(.Analysis_Cap, out.facts)
	}
	if gb.into_has_name && gb.into_slot >= 0 {
		sq_env_add_flow(body_frame, gb.into_slot)
	}
	for key in gb.keys {
		if key.has_name && key.slot >= 0 {
			sq_env_add_flow(body_frame, key.slot)
		}
	}
	acc := sq_demand_clauses(a, gb.clauses, gb.terminal, gb.terminal_expr, out, body_frame, env, allow_join = false)
	rows_need := sq_flow_slot_need(body_frame, gb.into_slot)
	elem_need := query.need_unwrap_container(a.scratch, rows_need, false, "")
	if !gb.is_nested {
		key_frame := sq_new_env(a, env)
		if key_frame == nil {
			return query.whole_need(.Analysis_Cap, acc.facts || elem_need.facts)
		}
		sq_add_pattern_flow(key_frame, gb.pattern)
		key_acc: query.Need
		for key in gb.keys {
			key_acc = query.need_join(a.scratch, key_acc, sq_demand_expr(a, key.expr, query.whole_need(.Whole_Op), key_frame))
		}
		key_elem := sq_lift_pattern_need(a, gb.pattern, key_frame, nil)
		key_elem.facts = key_elem.facts || key_acc.facts
		elem_need = query.need_join(a.scratch, elem_need, key_elem)
		src_facts := acc.facts || key_acc.facts
		src_out := sq_propagate_iter_source(a, gb.source, elem_need, src_facts)
		acc = query.need_join(a.scratch, acc, key_acc)
		return query.need_join(a.scratch, acc, sq_demand_expr(a, gb.source, src_out, env))
	}
	acc = query.need_join(a.scratch, acc, sq_demand_expr(a, gb.element, elem_need, env))
	for key in gb.keys {
		acc = query.need_join(a.scratch, acc, sq_demand_expr(a, key.expr, query.whole_need(.Whole_Op), env))
	}
	return acc
}

@(private)
sq_demand_call :: proc(a: ^Sq_Analyzer, e: ^Expr, out: query.Need, env: ^Sq_Env) -> query.Need {
	if a.call_depth > MAX_SQ_CALL_DEPTH || a.expansions > MAX_SQ_EXPANSIONS || a.depth > MAX_SQ_ANALYSIS_DEPTH {
		return query.whole_need(.Analysis_Cap, out.facts)
	}
	def := sq_find_def_decl(a.prog, e.call_def)
	if def == nil {
		return query.whole_need(.Dynamic_Call, out.facts)
	}
	for active in a.active_defs {
		if active == e.call_def {
			return query.whole_need(.Dynamic_Call, out.facts)
		}
	}
	append(&a.active_defs, e.call_def)
	a.call_depth += 1
	a.expansions += 1
	defer {
		a.call_depth -= 1
		pop(&a.active_defs)
	}
	frame := sq_new_env(a, a.top_env)
	if frame == nil {
		return query.whole_need(.Analysis_Cap, out.facts)
	}
	mapped := e.map_arg_idx >= 0 && e.map_arg_idx < len(e.args) && e.map_arg_idx < len(def.param_ids)
	m := e.map_arg_idx if mapped else -1
	if mapped {
		append(&frame.slots, Sq_Slot_Bind{key = def.param_ids[m], is_param = true, kind = .Flow})
	}
	for arg, i in e.args {
		if i == m || i >= len(def.param_ids) { continue }
		sq_env_add_alias(frame, def.param_ids[i], true, arg, env)
	}
	acc := sq_demand_expr(a, def.expr, out, frame)
	if mapped {
		elem_need: query.Need
		if b := sq_env_find(frame, def.param_ids[m], true); b != nil {
			elem_need = b.need
		}
		if m < len(def.params) && def.params[m].type_expr != nil {
			elem_need = query.whole_need(.Whole_Op, elem_need.facts)
		}
		src_out := sq_propagate_iter_source(a, e.args[m], elem_need, acc.facts || elem_need.facts)
		acc = query.need_join(a.scratch, acc, sq_demand_expr(a, e.args[m], src_out, env))
	}
	for arg, i in e.args {
		if i == m || i >= len(def.params) || i >= len(def.param_ids) { continue }
		b := sq_env_find(frame, def.param_ids[i], true)
		if def.params[i].type_expr != nil || ((b == nil || !b.used) && arg.cat != .Sequence) {
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, arg, query.whole_need(.Whole_Op), env))
		}
	}
	return acc
}

@(private)
sq_demand_builtin :: proc(a: ^Sq_Analyzer, e: ^Expr, out: query.Need, env: ^Sq_Env) -> query.Need {
	id := e.call_builtin
	if id == .Invalid {
		return query.whole_need(.Dynamic_Call, out.facts)
	}
	meta := BUILTINS[id]
	flags := meta.flags
	args := e.args
	arg0 := args[0] if len(args) > 0 else nil
	acc: query.Need
	if e.map_arg_idx >= 0 && e.map_arg_idx < len(args) {
		m := e.map_arg_idx
		facts := false if .Plain_Strip_Facts in flags else (true if .Needs_Facts in flags else out.facts)
		elem_need: query.Need
		if m == 0 && .Grain_Keys in flags {
			elem_need = query.grain_need(a.scratch, .Keys, facts)
		} else if m == 0 && .Grain_Exists in flags {
			elem_need = query.grain_need(a.scratch, .Exists, facts)
		} else {
			elem_need = query.whole_need(.Whole_Op, facts)
		}
		src_out := sq_propagate_iter_source(a, args[m], elem_need, elem_need.facts)
		acc = sq_demand_expr(a, args[m], src_out, env)
		for arg, i in args {
			if i == m { continue }
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, arg, query.whole_need(.Whole_Op, facts), env))
		}
		if elem_need.facts { acc.facts = true }
		if .Serial in flags {
			sq_add_serial(a, meta.name)
		}
		return acc
	}
	if .Serial in flags {
		sq_add_serial(a, meta.name)
	}
	#partial switch id {
	case .Raw:
		if len(args) == 1 && sq_is_input_ident(arg0) {
			a.raw_input_used = true
			return query.Need{facts = true}
		}
	case .Loc, .Source_Format:
		if len(args) == 0 {
			a.main_need = query.need_join(a.scratch, a.main_need, query.whole_need(.Whole_Op, true))
		}
	case .Fact, .Attr:
		if arg0 != nil {
			acc = sq_demand_expr(a, arg0, query.whole_need(.Whole_Op, true), env)
		}
		if len(args) > 1 {
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, args[1], query.whole_need(.Whole_Op), env))
		}
		acc.facts = true
		return acc
	}
	if .Plain_Strip_Facts in flags {
		if arg0 != nil {
			return sq_demand_expr(a, arg0, query.whole_need(.Whole_Op), env)
		}
		return {}
	}
	facts := true if .Needs_Facts in flags else out.facts
	if .Grain_Keys in flags || .Grain_Exists in flags {
		grain := tape.Grain.Keys if .Grain_Keys in flags else tape.Grain.Exists
		if arg0 != nil {
			acc = sq_demand_expr(a, arg0, query.grain_need(a.scratch, grain, facts), env)
		}
		for i in 1 ..< len(args) {
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, args[i], query.whole_need(.Whole_Op, out.facts), env))
		}
		if .Needs_Facts in flags { acc.facts = true }
		return acc
	}
	for arg in args {
		acc = query.need_join(a.scratch, acc, sq_demand_expr(a, arg, query.whole_need(.Whole_Op, facts), env))
	}
	if .Needs_Facts in flags { acc.facts = true }
	return acc
}

// Peels leading array-preserving `Slice` steps and one element step (`All` or `Index`)
// off a partial demand for non-spread array literals.
@(private)
sq_array_elem_need :: proc(a: ^Sq_Analyzer, out: query.Need) -> query.Need {
	if query.need_is_empty(out, false) {
		return {}
	}
	facts := out.facts
	if out.whole {
		return query.whole_need(out.reason, facts)
	}
	paths := make([dynamic]query.Demand_Path, 0, len(out.paths), a.scratch)
	if paths == nil {
		return query.whole_need(.Analysis_Cap, facts)
	}
	for p in out.paths {
		rem := p.steps
		for len(rem) > 0 {
			if _, is_slice := rem[0].(tape.Slice); !is_slice {
				break
			}
			rem = rem[1:]
		}
		if len(rem) == 0 {
			if p.grain == .Whole {
				return query.whole_need(.Whole_Op, facts)
			}
			// Absent items are rejected by array literals, so length/existence still checks presence.
			append(&paths, query.Demand_Path{grain = .Exists})
			continue
		}
		switch _ in rem[0] {
		case tape.All, tape.Index:
			rest := rem[1:]
			if len(rest) == 0 && p.grain == .Whole {
				return query.whole_need(.Whole_Op, facts)
			}
			append(&paths, query.Demand_Path{steps = rest, grain = p.grain, limit = p.limit})
		case tape.Slice:
			unreachable()
		case tape.Name:
			append(&paths, query.Demand_Path{grain = .Exists})
		case tape.Descend:
			return query.whole_need(.Whole_Op, facts)
		}
	}
	return {facts = facts, paths = paths[:]}
}

@(private)
sq_demand_expr :: proc(a: ^Sq_Analyzer, e: ^Expr, out: query.Need, env: ^Sq_Env) -> query.Need {
	if e == nil {
		return {}
	}
	if a.depth > MAX_SQ_ANALYSIS_DEPTH || a.expansions > MAX_SQ_EXPANSIONS {
		return query.whole_need(.Analysis_Cap, out.facts)
	}
	a.depth += 1
	a.expansions += 1
	defer a.depth -= 1

	switch e.kind {
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Pattern_Literal:
		return {}

	case .Interp:
		acc: query.Need
		for part in e.parts {
			if part.expr != nil {
				acc = query.need_join(a.scratch, acc, sq_demand_expr(a, part.expr, query.whole_need(.Whole_Op, out.facts), env))
			}
		}
		return acc

	case .Array:
		acc: query.Need
		has_spread := false
		for item in e.items {
			if item.spread {
				has_spread = true
				break
			}
		}
		if has_spread || out.whole {
			item_need := query.whole_need(out.reason if out.whole else .Whole_Op, out.facts)
			for item in e.items {
				acc = query.need_join(a.scratch, acc, sq_demand_expr(a, item.expr, item_need, env))
			}
			return acc
		}
		if query.need_is_empty(out, false) {
			return {}
		}
		item_need := sq_array_elem_need(a, out)
		for item in e.items {
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, item.expr, item_need, env))
		}
		return acc

	case .Object:
		acc: query.Need
		for f in e.fields {
			if f.key_expr != nil {
				acc = query.need_join(a.scratch, acc, sq_demand_expr(a, f.key_expr, query.whole_need(.Whole_Op, out.facts), env))
			}
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, f.value, query.whole_need(.Whole_Op, out.facts), env))
		}
		return acc

	case .Ident:
		if e.is_builtin {
			#partial switch e.host {
			case .Input:
				a.main_need = query.need_join(a.scratch, a.main_need, out)
			case .Inputs:
				sq_add_serial(a, query.SERIAL_WHY_INPUTS)
				a.main_need = query.need_join(a.scratch, a.main_need, out)
			case .Args:
			case .Sources:
				a.sources_whole = true
				if out.facts { a.sources_facts = true }
			}
			return {}
		}
		if e.is_param {
			if b := sq_env_find(env, e.param_id, true); b != nil {
				b.used = true
				if b.kind == .Alias && b.alias != nil {
					return sq_demand_expr(a, b.alias, out, b.alias_env)
				}
				b.need = query.need_join(a.scratch, b.need, out)
				return {}
			}
			return query.whole_need(.Dynamic_Call, out.facts)
		}
		if idx := sq_aux_index_for_slot(a, e.slot); idx >= 0 {
			sq_aux_add_need(a, idx, out)
			return {}
		}
		if b := sq_env_find(env, e.slot, false); b != nil {
			b.used = true
			if b.kind == .Alias && b.alias != nil {
				return sq_demand_expr(a, b.alias, out, b.alias_env)
			}
			b.need = query.need_join(a.scratch, b.need, out)
			return {}
		}
		return {}

	case .Call:
		if e.call_is_builtin || e.call_builtin != .Invalid {
			return sq_demand_builtin(a, e, out, env)
		}
		if e.call_def >= 0 {
			return sq_demand_call(a, e, out, env)
		}
		for arg in e.args {
			sq_demand_expr(a, arg, query.whole_need(.Whole_Op, out.facts), env)
		}
		return query.whole_need(.Dynamic_Call, out.facts)

	case .Member, .Opt_Member:
		if sq_is_host_ident(e.base, .Sources) {
			idx := sq_aux_add(a, e.name, false)
			sq_aux_add_need(a, idx, out)
			return {}
		}
		child := query.need_prepend(a.scratch, tape.Name(e.name), out, .Exists, MAX_SQ_ANALYSIS_DEPTH)
		return sq_demand_expr(a, e.base, child, env)

	case .Fact, .Attr:
		res := sq_demand_expr(a, e.base, query.whole_need(.Whole_Op, true), env)
		res.facts = true
		return res

	case .Index, .Opt_Index:
		if sq_is_host_ident(e.base, .Sources) {
			if v, ok := sq_static_literal_value(e.lo); ok && v.kind == .String {
				idx := sq_aux_add(a, query.text_of(v), false)
				sq_aux_add_need(a, idx, out)
				return {}
			}
		}
		if v, ok := sq_static_literal_value(e.lo); ok {
			#partial switch v.kind {
			case .String:
				child := query.need_prepend(a.scratch, tape.Name(query.text_of(v)), out, .Exists, MAX_SQ_ANALYSIS_DEPTH)
				return sq_demand_expr(a, e.base, child, env)
			case .Int:
				if v.i >= -MAX_STATIC_INDEX && v.i <= MAX_STATIC_INDEX {
					child := query.need_prepend(a.scratch, tape.Index(int(v.i)), out, .Exists, MAX_SQ_ANALYSIS_DEPTH)
					return sq_demand_expr(a, e.base, child, env)
				}
			}
		}
		key_need := sq_demand_expr(a, e.lo, query.whole_need(.Whole_Op), env)
		base_need := sq_demand_expr(a, e.base, query.whole_need(.Dynamic_Step, out.facts), env)
		return query.need_join(a.scratch, key_need, base_need)

	case .Slice, .Opt_Slice:
		bounds: query.Need
		if e.lo != nil {
			bounds = query.need_join(a.scratch, bounds, sq_demand_expr(a, e.lo, query.whole_need(.Whole_Op), env))
		}
		if e.hi != nil {
			bounds = query.need_join(a.scratch, bounds, sq_demand_expr(a, e.hi, query.whole_need(.Whole_Op), env))
		}
		lo, hi, static := sq_static_slice_bounds(e)
		if !static {
			base_need := sq_demand_expr(a, e.base, query.whole_need(.Dynamic_Step, out.facts), env)
			return query.need_join(a.scratch, bounds, base_need)
		}
		child := query.need_prepend(a.scratch, tape.Slice{lo = lo, hi = hi}, out, .Exists, MAX_SQ_ANALYSIS_DEPTH)
		return query.need_join(a.scratch, bounds, sq_demand_expr(a, e.base, child, env))

	case .Projection:
		child := query.need_prepend(a.scratch, tape.All{}, out, .Exists, MAX_SQ_ANALYSIS_DEPTH)
		return sq_demand_expr(a, e.base, child, env)

	case .Unary:
		if e.unop == .Not {
			return sq_demand_cond(a, e.a, env)
		}
		return sq_demand_expr(a, e.a, query.whole_need(.Whole_Op, out.facts), env)

	case .Binary:
		switch e.op {
		case .And, .Or:
			return query.need_join(a.scratch, sq_demand_cond(a, e.a, env), sq_demand_cond(a, e.b, env))
		case .Same, .Is:
			o := query.whole_need(.Whole_Op, true)
			res := query.need_join(a.scratch, sq_demand_expr(a, e.a, o, env), sq_demand_expr(a, e.b, o, env))
			res.facts = true
			return res
		case .Coalesce:
			return query.need_join(a.scratch, sq_demand_expr(a, e.a, out, env), sq_demand_expr(a, e.b, out, env))
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .In, .Not_In, .Add, .Sub, .Mul, .Div, .Rem:
			o := query.whole_need(.Whole_Op, out.facts)
			return query.need_join(a.scratch, sq_demand_expr(a, e.a, o, env), sq_demand_expr(a, e.b, o, env))
		}

	case .With:
		child := out
		child.facts = true
		acc := sq_demand_expr(a, e.base, child, env)
		for entry in e.with_entries {
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, entry.value, query.whole_need(.Whole_Op, out.facts), env))
		}
		acc.facts = true
		return acc

	case .If:
		cond := sq_demand_cond(a, e.cond, env)
		then_n := sq_demand_expr(a, e.then_expr, out, env)
		else_n: query.Need
		if e.has_else && e.else_expr != nil {
			else_n = sq_demand_expr(a, e.else_expr, out, env)
		}
		return query.need_join(a.scratch, cond, query.need_join(a.scratch, then_n, else_n))

	case .Match:
		acc := sq_demand_expr(a, e.subject, query.whole_need(.Whole_Op, out.facts), env)
		for arm in e.arms {
			frame := sq_new_env(a, env)
			if frame == nil {
				return query.whole_need(.Analysis_Cap, out.facts)
			}
			sq_add_pattern_flow(frame, arm.pattern)
			if arm.has_guard && arm.guard != nil {
				acc = query.need_join(a.scratch, acc, sq_demand_cond(a, arm.guard, frame))
			}
			acc = query.need_join(a.scratch, acc, sq_demand_expr(a, arm.body, out, frame))
		}
		return acc

	case .For:
		return sq_demand_for(a, e.for_block, out, env)

	case .Group:
		return sq_demand_group(a, e.group_block, out, env)
	}
	return {}
}

@(private = "file")
sq_block_demand_visit :: proc(e: ^Expr, user: rawptr) -> Walk_Action {
	a := (^Sq_Analyzer)(user)
	_ = sq_demand_expr(a, e, query.whole_need(.Whole_Op, true), a.top_env)
	return .Skip_Children
}

// ---- Raw-source-only detection

@(private)
Raw_Scan :: struct {
	found:   bool,
	non_raw: bool,
}

@(private)
sq_raw_scan_visit :: proc(e: ^Expr, user: rawptr) -> Walk_Action {
	s := (^Raw_Scan)(user)
	if e.kind == .Ident && (sq_is_input_ident(e) || sq_is_host_ident(e, .Inputs)) {
		s.non_raw = true
		return .Stop
	}
	if e.kind == .Call && e.call_is_builtin {
		if e.call_builtin == .Raw && len(e.args) == 1 && sq_is_input_ident(e.args[0]) {
			s.found = true
			return .Skip_Children
		}
		if (e.call_builtin == .Loc || e.call_builtin == .Source_Format) && len(e.args) == 0 {
			s.non_raw = true
			return .Stop
		}
	}
	return .Continue
}

// Reports whether `prog` only reads `input` as the direct argument of `raw(input)`,
// allowing the driver to run raw-source queries or checks without building a full document.
program_raw_only :: proc(prog: ^Program) -> bool {
	if prog == nil || prog.input_type != nil {
		return false
	}
	switch prog.body_kind {
	case .Expr:
		if prog.body == nil { return false }
	case .Check:
		if prog.check == nil { return false }
	case .Update:
		return false
	}
	s: Raw_Scan
	if program_walk(prog, sq_raw_scan_visit, &s, DEFAULT_MAX_DEPTH) == .Depth_Exceeded {
		return false
	}
	return s.found && !s.non_raw
}

// Compiles a query plan for `prog`: per-source demand, auxiliary source demand,
// serial requirements, and execution hints in `plan.hints`. Free with `query.destroy_plan`.
@(require_results)
analyze_plan :: proc(
	prog: ^Program,
	allocator := context.allocator,
	out_need := query.Source_Demand{mode = .Whole, reason = .Identity},
) -> query.Plan {
	if prog == nil {
		return {}
	}
	a: Sq_Analyzer
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator, block_size = 4096)
	defer mem.dynamic_arena_destroy(&arena)
	sq_init_analyzer(&a, prog, mem.dynamic_arena_allocator(&arena))

	switch prog.body_kind {
	case .Expr:
		if prog.body != nil {
			root_out := query.need_from_source_demand(a.scratch, out_need)
			residual := sq_demand_expr(&a, prog.body, root_out, a.top_env)
			a.main_need = query.need_join(a.scratch, a.main_need, residual)
		}
		if out_need.facts {
			a.main_need.facts = true
		}
	case .Update:
		a.main_need = query.whole_need(.Whole_Op, true)
		sq_add_serial(&a, "update")
		_ = update_walk(prog.update, sq_block_demand_visit, &a, MAX_SQ_ANALYSIS_DEPTH)
	case .Check:
		a.main_need = query.whole_need(.Whole_Op, true)
		sq_add_serial(&a, "check")
		_ = check_walk(prog.check, sq_block_demand_visit, &a, MAX_SQ_ANALYSIS_DEPTH)
	}

	suppress_hints := prog.input_type != nil || out_need.mode != .Whole
	if prog.input_type != nil {
		a.main_need = query.need_join(a.scratch, a.main_need, query.whole_need(.Whole_Op))
	}
	#reverse for &d in prog.decls {
		#partial switch d.kind {
		case .Source:
			suppress_hints = true
			if d.has_type {
				if idx := sq_aux_index_for_slot(&a, d.slot); idx >= 0 {
					sq_aux_add_need(&a, idx, query.whole_need(.Whole_Op))
				}
			}
			if d.source_spec.kind == .Call {
				for arg in d.source_spec.args {
					arg_need := sq_demand_expr(&a, arg, query.whole_need(.Whole_Op), a.top_env)
					a.main_need = query.need_join(a.scratch, a.main_need, arg_need)
				}
			}
		case .Let:
			if let_need, ok := sq_demand_let_rhs(&a, d.pattern, d.slot, d.expr, d.has_type, a.top_env); ok {
				suppress_hints = true
				a.main_need = query.need_join(a.scratch, a.main_need, let_need)
			}
		}
	}

	raw_only := a.raw_input_used && program_raw_only(prog)
	if raw_only {
		a.main_need = query.grain_need(a.scratch, .Exists, facts = true)
	} else if a.raw_input_used {
		a.main_need = query.need_join(a.scratch, a.main_need, query.whole_need(.Whole_Op, true))
	}

	if a.sources_whole {
		for &au in a.aux {
			au.need = query.need_join(a.scratch, au.need, query.whole_need(.Whole_Op, a.sources_facts))
		}
	}

	plan := query.Plan{allocator = allocator}
	plan.main = query.finalize_need(a.main_need, allocator, facts_only_whole = false)

	entries := make([dynamic]query.Named_Demand, 0, len(a.aux), a.scratch)
	if entries != nil {
		for &au in a.aux {
			append(&entries, query.Named_Demand{
				name        = au.name,
				path        = au.path,
				source_file = au.source_file,
				format_hint = au.format_hint,
				demand      = query.finalize_need(au.need, allocator, facts_only_whole = false),
				is_uri      = au.is_uri,
			})
		}
		if len(entries) > 0 {
			if query.set_aux_demands(&plan, entries[:]) != nil {
				for &e in entries {
					query.destroy_source_demand(&e.demand)
				}
			}
		}
	}

	if !suppress_hints {
		sq_extract_hints(&a, prog, &plan)
	}

	skip_first := plan.hints.fold.kind == .First_If || (plan.hints.fold.kind == .First && plan.hints.fold.source == .Array_Prefix)
	skip_last := plan.hints.fold.kind == .Last && plan.hints.fold.source == .Array_Prefix
	skip_inputs := plan.hints.fold.kind != .None && plan.hints.fold.slurp_only
	if len(a.serial) > 0 {
		kept := 0
		for s in a.serial {
			if (skip_first && s == "first") || (skip_last && s == "last") || (skip_inputs && s == query.SERIAL_WHY_INPUTS) { continue }
			kept += 1
		}
		if kept > 0 {
			if sw, err := make([]string, kept, allocator); err == nil {
				n := 0
				for s in a.serial {
					if (skip_first && s == "first") || (skip_last && s == "last") || (skip_inputs && s == query.SERIAL_WHY_INPUTS) { continue }
					sw[n] = s
					n += 1
				}
				plan.serial_why = sw
			}
		}
	}
	return plan
}
