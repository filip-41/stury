package jq

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// Query planning for compiled jq programs:
// 1. Backward demand analysis per input source (`.`, `inputs`, slurped records, raw lines).
// 2. Non-data serial flags (`Inputs`, `Position`, `Messages`, `Halts`, `Recurses`).
// 3. Execution hints (`Per_Element_Split`, `Projection_Template`, `Conditional_Whole`).

Analyze_Options :: struct {
	null_input:       bool,
	slurp:            bool,
	raw_input:        bool,
	stream:           bool,
	materialize_each: bool,
}

// The input sources besides the main one that a program can read.
Source_Kind :: enum u8 {
	Inputs, // `input` / `inputs`, e.g. under `-n`
	Slurp,  // each record of a slurped input array, under `-s`
	Raw,    // raw lines, under `-R`
}

// Why a program must run on one thread with inputs in order.
Serial :: enum u8 {
	Inputs,   // calls `input` or `inputs`
	Position, // reads `input_filename` or `input_line_number`
	Messages, // writes `debug` or `stderr`
	Halts,    // calls `halt` or `halt_error`
	Recurses, // runs a recursive function, whose evaluation depth is unbounded
}

Serial_Flags :: bit_set[Serial; u8]

@(private = "file", rodata)
SOURCE_NAMES := [Source_Kind]string {
	.Inputs = "inputs",
	.Slurp  = "slurp",
	.Raw    = "raw",
}

@(private, rodata)
SERIAL_NAMES := [Serial]string {
	.Inputs   = query.SERIAL_WHY_INPUTS,
	.Position = query.SERIAL_WHY_POSITION,
	.Messages = query.SERIAL_WHY_MESSAGES,
	.Halts    = query.SERIAL_WHY_HALTS,
	.Recurses = query.SERIAL_WHY_RECURSES,
}

// The query contract plus what only jq programs have: the sources of `-n`, `-s` and `-R`, and the typed serial flags.
// `contract.main` is the main input. `contract.extra` and `contract.serial_why` list `sources` and `serial` for the
// engine and are filled once the analysis is done.
Plan :: struct {
	using contract: query.Plan,
	sources:        [Source_Kind]query.Source_Demand,
	serial:         Serial_Flags,
	each_body:      ^Node,
	tail_body:      ^Node,
	pred_body:      ^Node,
	owned_nodes:    [dynamic]^Node,
}

@(private) MAX_ANALYSIS_DEPTH :: 32
@(private) MAX_MEMO_ENTRIES   :: 256
@(private) MAX_CALL_DEPTH     :: 64

@(private)
Need :: struct {
	whole, facts: bool,
	reason:       query.Whole_Reason,
	paths:        []query.Demand_Path,
}

@(private)
Var_Frame :: struct {
	parent: ^Var_Frame,
	slots:  []Need,
	args:   []Arg_Binding,
}

@(private)
Arg_Binding :: struct {
	node: ^Node,
	env:  ^Var_Frame,
}

@(private)
Memo_Key :: struct {
	fn:  ^Func,
	sig: u64,
}

@(private)
Memo_Entry :: struct {
	key:    Memo_Key,
	out:    Need,
	result: Need,
}

@(private)
Analyzer :: struct {
	prog:              ^Program,
	arena:             mem.Dynamic_Arena,
	scratch:           runtime.Allocator,
	serial:            Serial_Flags,
	inputs_need:       Need,
	ext_names:         []string,
	global_to_ext:     []int,
	ext_needs:         []Need,
	ext_reachable:     []bool,
	has_reachable_ext: bool,
	active_fns:        [dynamic]^Func,
	memo:              [dynamic]Memo_Entry,
	call_depth:        int,
	embeds:            [dynamic]query.Embed_Plan_Summary,
	extra_aux:         [dynamic]query.Named_Demand,
}

analyze :: proc(prog: ^Program, opts := Analyze_Options{}, allocator := context.allocator) -> Plan {
	plan, _ := analyze_plan_with_vars(prog, nil, opts, allocator)
	return plan
}

is_identity :: proc "contextless" (prog: ^Program) -> bool {
	return prog != nil && prog.body != nil && prog.body.kind == .Identity
}

// Analyzes `prog` with external named variables `ext_vars` and returns a standalone `query.Plan` (destroying jq-only
// `owned_nodes` and `sources` and clearing the borrowed `contract.extra` slice so `query.destroy_plan` is leak-free).
analyze_with_vars :: proc(prog: ^Program, ext_vars: []string, allocator := context.allocator, opts := Analyze_Options{}) -> (plan: query.Plan, ok: bool) {
	jq_plan := analyze_plan_with_vars(prog, ext_vars, opts, allocator) or_return
	destroy_jq_extras(&jq_plan)
	for &s in jq_plan.sources {
		query.destroy_source_demand(&s)
	}
	delete(jq_plan.contract.extra, jq_plan.contract.allocator)
	jq_plan.contract.extra = nil
	return jq_plan.contract, true
}

analyze_plan_with_vars :: proc(prog: ^Program, ext_vars: []string, opts := Analyze_Options{}, allocator := context.allocator) -> (plan: Plan, ok: bool) {
	if prog == nil {
		return {}, false
	}
	a: Analyzer
	mem.dynamic_arena_init(&a.arena, allocator, allocator, block_size = 4096)
	defer mem.dynamic_arena_destroy(&a.arena)
	a.prog, a.scratch = prog, mem.dynamic_arena_allocator(&a.arena)
	a.active_fns = make([dynamic]^Func, 0, 16, a.scratch)
	a.memo = make([dynamic]Memo_Entry, 0, 32, a.scratch)

	init_ext_vars(&a, ext_vars)
	a.serial = collect_serial(prog, a.scratch)
	if len(a.ext_names) > 0 {
		collect_ext_reachable(&a)
	}

	plan = Plan{contract = {allocator = allocator}, serial = a.serial}
	if opts.stream {
		stream_facts := needs_facts(prog, a.scratch)
		plan.main = query.whole_demand(stream_facts, .Stream_Mode)
		for ext_i in 0 ..< len(a.ext_names) {
			if a.ext_reachable[ext_i] {
				a.ext_needs[ext_i] = whole_need(.Stream_Mode, stream_facts)
			}
		}
		finalize_ext_aux(&a, &plan.contract, allocator)
		ok = seal_listing(&plan)
		return plan, ok
	}

	root_need := demand_node(&a, prog.body, whole_need(.Identity), nil)
	plan.serial |= a.serial
	switch {
	case opts.null_input:
		plan.main = {mode = .None, allocator = allocator}
	case opts.raw_input:
		plan.sources[.Raw] = finalize_need(&a, root_need, allocator)
	case opts.slurp:
		plan.sources[.Slurp] = finalize_need(&a, unwrap_container_need(&a, root_need, false, ""), allocator)
		plan.main = finalize_need(&a, root_need, allocator)
	case:
		plan.main = finalize_need(&a, root_need, allocator)
	}
	if !need_is_empty(a.inputs_need) {
		plan.sources[.Inputs] = finalize_need(&a, a.inputs_need, allocator)
	}
	finalize_ext_aux(&a, &plan.contract, allocator)
	finalize_embed_summaries(&a, &plan.contract, allocator)
	if !opts.null_input && !opts.raw_input {
		if opts.slurp {
			extract_slurp_fold_hint(&a, prog.body, &plan, allocator)
		} else {
			extract_hints(&a, prog.body, &plan, opts.materialize_each, allocator)
		}
	}
	ok = seal_listing(&plan)
	return plan, ok
}

// Fills `contract.extra` and `contract.serial_why` from `sources` and `serial`. On an allocation failure the plan is
// destroyed and `false` returned, as a plan without its serial reasons would let a serial program run in parallel.
@(private = "file")
seal_listing :: proc(plan: ^Plan) -> bool {
	alloc := plan.allocator
	count := 0
	for s in plan.sources {
		count += int(s.mode != .None)
	}
	extra, eerr := make([]query.Named_Demand, count, alloc)
	why, werr := make([]string, card(plan.serial), alloc)
	if eerr != nil || werr != nil {
		delete(extra, alloc)
		delete(why, alloc)
		destroy_plan(plan)
		return false
	}
	i := 0
	for s, kind in plan.sources {
		if s.mode != .None {
			extra[i] = {name = SOURCE_NAMES[kind], demand = s}
			i += 1
		}
	}
	i = 0
	for flag in plan.serial {
		why[i] = SERIAL_NAMES[flag]
		i += 1
	}
	plan.extra, plan.serial_why = extra, why
	return true
}

@(private)
init_ext_vars :: proc(a: ^Analyzer, ext_vars: []string) {
	if len(ext_vars) == 0 {
		return
	}
	names := make([dynamic]string, 0, len(ext_vars), a.scratch)
	for name in ext_vars {
		if name != "" && !slice.contains(names[:], name) {
			append(&names, name)
		}
	}
	if len(names) == 0 {
		return
	}
	a.ext_names = names[:]
	a.ext_needs = make([]Need, len(names), a.scratch)
	a.ext_reachable = make([]bool, len(names), a.scratch)
	a.global_to_ext = make([]int, len(a.prog.globals), a.scratch)
	for &m, gi in a.global_to_ext {
		ei, found := slice.linear_search(names[:], a.prog.globals[gi])
		m = ei if found else -1
	}
}

@(private)
finalize_ext_aux :: proc(a: ^Analyzer, contract: ^query.Plan, allocator: runtime.Allocator) {
	if len(a.ext_names) == 0 && len(a.extra_aux) == 0 {
		return
	}
	entries := make([dynamic]query.Named_Demand, 0, len(a.ext_names) + len(a.extra_aux), a.scratch)
	for name, i in a.ext_names {
		append(&entries, query.Named_Demand{name = name, demand = finalize_need(a, a.ext_needs[i], allocator)})
	}
	for &ea in a.extra_aux {
		dup := false
		for &ex in entries {
			if ex.name == ea.name {
				ex.is_uri ||= ea.is_uri
				dup = true
				break
			}
		}
		if !dup {
			cloned_name, nerr := strings.clone(ea.name, allocator)
			if nerr == nil {
				dem := query.clone_source_demand(ea.demand, allocator)
				append(&entries, query.Named_Demand{name = cloned_name, is_uri = ea.is_uri, demand = dem})
			}
		}
	}
	if query.set_aux_demands(contract, entries[:]) != nil {
		for &e in entries {
			query.destroy_source_demand(&e.demand)
		}
	}
	// `set_aux_demands` clones `name` itself, so free temporary cloned names from `extra_aux`.
	for i := len(a.ext_names); i < len(entries); i += 1 {
		delete(entries[i].name, allocator)
	}
}

@(private)
finalize_embed_summaries :: proc(a: ^Analyzer, contract: ^query.Plan, allocator: runtime.Allocator) {
	if len(a.embeds) == 0 {
		return
	}
	if out, err := query.clone_embed_summaries(a.embeds[:], allocator); err == nil {
		contract.embeds = out
	}
}

@(private = "file")
destroy_jq_extras :: proc(p: ^Plan) {
	if p == nil {
		return
	}
	for n in p.owned_nodes {
		free(n, p.allocator)
	}
	delete(p.owned_nodes)
	p.owned_nodes = nil
}

destroy_plan :: proc(p: ^Plan) {
	destroy_jq_extras(p)
	for &s in p.sources {
		query.destroy_source_demand(&s)
	}
	query.destroy_plan(&p.contract)
	p^ = {}
}

// ---- Need algebra

@(private)
whole_need :: #force_inline proc "contextless" (reason: query.Whole_Reason, facts := false) -> Need {
	return {whole = true, facts = facts, reason = reason}
}

@(private)
grain_need :: proc(a: ^Analyzer, grain: tape.Grain, facts := false) -> Need {
	if grain == .Whole {
		return whole_need(.Identity, facts)
	}
	ps := make([]query.Demand_Path, 1, a.scratch)
	ps[0] = {grain = grain}
	return {facts = facts, paths = ps}
}

@(private)
need_is_empty :: #force_inline proc "contextless" (n: Need) -> bool {
	return !n.whole && len(n.paths) == 0 && !n.facts
}

@(private)
need_join :: proc(a: ^Analyzer, x, y: Need) -> Need {
	facts := x.facts || y.facts
	if x.whole || y.whole {
		r := x.reason if (x.whole && x.reason != .None) else (y.reason if y.whole && y.reason != .None else (x.reason if x.reason != .None else y.reason))
		return {whole = true, facts = facts, reason = r}
	}
	if len(x.paths) == 0 || len(y.paths) == 0 {
		out := y if len(x.paths) == 0 else x
		out.facts = facts
		return out
	}
	out := make([dynamic]query.Demand_Path, 0, len(x.paths) + len(y.paths), a.scratch)
	append(&out, ..x.paths)
	for p in y.paths {
		merged := false
		for &k in out {
			if tape.steps_equal(k.steps, p.steps) {
				k.grain, k.limit, merged = query.broader_grain(k.grain, p.grain), query.merge_limit(k.limit, p.limit), true
				break
			}
		}
		if !merged {
			if len(out) >= query.MAX_DEMAND_PATHS {
				return whole_need(.Analysis_Cap, facts)
			}
			append(&out, p)
		}
	}
	return {facts = facts, paths = out[:]}
}

@(private)
need_equal :: proc "contextless" (x, y: Need) -> bool {
	if x.whole != y.whole || x.facts != y.facts || len(x.paths) != len(y.paths) {
		return false
	}
	if x.whole {
		return true
	}
	for p, i in x.paths {
		q := y.paths[i]
		if p.grain != q.grain || p.limit != q.limit || !tape.steps_equal(p.steps, q.steps) {
			return false
		}
	}
	return true
}

@(private)
need_hash :: proc "contextless" (n: Need) -> u64 {
	mix :: #force_inline proc "contextless" (h, v: u64) -> u64 { return (h ~ v) * 0x100000001B3 }
	h := mix(0xCBF29CE484222325, u64(n.whole) | u64(n.facts) << 1)
	if n.whole {
		return h
	}
	h = mix(h, u64(len(n.paths)))
	for p in n.paths {
		h = mix(h, u64(p.grain) | u64(p.limit) << 8)
		for s in p.steps {
			switch step in s {
			case tape.Name:
				h = mix(h, 1)
				for c in transmute([]u8)string(step) {
					h = mix(h, u64(c))
				}
			case tape.Index:   h = mix(mix(h, 2), u64(i64(step)))
			case tape.All:     h = mix(mix(h, 3), u64(step.limit))
			case tape.Slice:
				h = mix(mix(h, 4), u64(i64(step.lo)))
				if hi, ok := step.hi.?; ok {
					h = mix(h, u64(i64(hi)))
				}
			case tape.Descend: h = mix(h, 5)
			}
		}
	}
	return h
}

@(private)
need_prepend :: proc(a: ^Analyzer, step: tape.Step, child: Need, min_grain := tape.Grain.Exists) -> Need {
	if child.whole || len(child.paths) == 0 {
		steps, e1 := make([]tape.Step, 1, a.scratch)
		ps, e2 := make([]query.Demand_Path, 1, a.scratch)
		if e1 != nil || len(steps) == 0 || e2 != nil || len(ps) == 0 {
			return whole_need(.Analysis_Cap, child.facts)
		}
		steps[0] = step
		ps[0] = {steps = steps, grain = .Whole if child.whole else min_grain}
		return {facts = child.facts, paths = ps}
	}
	ps, ep := make([]query.Demand_Path, len(child.paths), a.scratch)
	if ep != nil || len(ps) < len(child.paths) {
		return whole_need(.Analysis_Cap, child.facts)
	}
	for p, i in child.paths {
		if len(p.steps) + 1 > MAX_ANALYSIS_DEPTH {
			return whole_need(.Analysis_Cap, child.facts)
		}
		steps, es := make([]tape.Step, len(p.steps) + 1, a.scratch)
		if es != nil || len(steps) < len(p.steps) + 1 {
			return whole_need(.Analysis_Cap, child.facts)
		}
		steps[0] = step
		copy(steps[1:], p.steps)
		ps[i] = {steps = steps, grain = p.grain, limit = p.limit}
	}
	return {facts = child.facts, paths = ps}
}

@(private)
out_safe_for_limit :: proc "contextless" (out: Need) -> bool {
	if out.whole {
		return true
	}
	for p in out.paths {
		if p.grain == .Keys {
			return false
		}
		for s in p.steps {
			#partial switch step in s {
			case tape.All, tape.Slice, tape.Descend: return false
			case tape.Index:
				if step < 0 {
					return false
				}
			}
		}
	}
	return true
}

@(private)
taint_outer_env :: proc(a: ^Analyzer, env: ^Var_Frame, reason: query.Whole_Reason, facts := false) {
	for f := env; f != nil; f = f.parent {
		for &slot in f.slots {
			slot = whole_need(reason, slot.facts || facts)
		}
	}
	if .Inputs in a.serial {
		a.inputs_need = whole_need(reason, a.inputs_need.facts || facts)
	}
	for &en, i in a.ext_needs {
		if a.ext_reachable[i] {
			en = whole_need(reason, en.facts || facts)
		}
	}
}

@(private)
need_limit :: proc(a: ^Analyzer, n: Need, limit: int) -> Need {
	if n.whole || len(n.paths) == 0 || limit <= 0 {
		return n
	}
	ps := make([]query.Demand_Path, len(n.paths), a.scratch)
	for p, i in n.paths {
		ps[i] = p
		lim := limit if p.limit == 0 else min(p.limit, limit)
		ps[i].limit = lim
		last_all := -1
		for s, j in p.steps {
			if _, ok := s.(tape.All); ok {
				last_all = j
			}
		}
		if last_all >= 0 && lim <= int(max(i32)) {
			cur := p.steps[last_all].(tape.All)
			step_lim := i32(lim) if cur.limit <= 0 else min(cur.limit, i32(lim))
			if step_lim != cur.limit {
				cloned := slice.clone(p.steps, a.scratch)
				cloned[last_all] = tape.All{limit = step_lim}
				ps[i].steps = cloned
			}
		}
	}
	return {facts = n.facts, paths = ps}
}

@(private)
unwrap_container_need :: proc(a: ^Analyzer, out: Need, is_object: bool, key_name: string) -> Need {
	if out.whole {
		return whole_need(out.reason, out.facts)
	}
	acc: Need
	for p in out.paths {
		if len(p.steps) == 0 {
			if p.grain == .Whole {
				return whole_need(.Identity, out.facts)
			}
			continue
		}
		matched := false
		switch step in p.steps[0] {
		case tape.Descend:            return whole_need(.Whole_Op, out.facts)
		case tape.All:                matched = true
		case tape.Index, tape.Slice:  matched = !is_object
		case tape.Name:               matched = is_object && string(step) == key_name
		}
		if !matched {
			continue
		}
		rest := p.steps[1:]
		if len(rest) == 0 && p.grain == .Whole {
			return whole_need(.Identity, out.facts)
		}
		sub := make([]query.Demand_Path, 1, a.scratch)
		sub[0] = {steps = rest, grain = p.grain}
		acc = need_join(a, acc, {facts = out.facts, paths = sub})
	}
	return acc
}

@(private)
finalize_need :: proc(a: ^Analyzer, n: Need, allocator: runtime.Allocator) -> query.Source_Demand {
	if n.whole {
		return query.whole_demand(n.facts, n.reason if n.reason != .None else .Identity)
	}
	if len(n.paths) == 0 {
		return query.whole_demand(true, .Whole_Op) if n.facts else {mode = .None, allocator = allocator}
	}
	return query.finalize_source_demand(n.paths, n.facts, allocator)
}

