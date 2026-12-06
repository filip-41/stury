package jq

import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Backward demand and static path composition for embedded `~<lang>(...)` queries inside `jq`.

@(private)
need_from_source_demand :: proc(a: ^Analyzer, sd: query.Source_Demand) -> Need {
	switch sd.mode {
	case .None:
		return {facts = sd.facts}
	case .Whole:
		return whole_need(sd.reason if sd.reason != .None else .Whole_Op, sd.facts)
	case .Partial:
		if len(sd.paths) == 0 {
			return {facts = sd.facts}
		}
		ps := make([]query.Demand_Path, len(sd.paths), a.scratch)
		for p, i in sd.paths {
			st, _ := slice.clone(p.steps, a.scratch)
			ps[i] = {steps = st, grain = p.grain, limit = p.limit}
		}
		return {facts = sd.facts, paths = ps}
	}
	return whole_need(.Whole_Op, sd.facts)
}

@(private)
demand_embed :: proc(a: ^Analyzer, n: ^Node, out: Need, env: ^Var_Frame) -> Need {
	if int(n.slots) >= len(a.prog.embeds) {
		return whole_need(.Whole_Op, out.facts)
	}
	slot := &a.prog.embeds[n.slots]
	ep := &slot.prog
	if ep.provider.compose_plan == nil {
		arg2_need := demand_node(a, n.args[1], whole_need(.Whole_Op), env) if slot.has_arg2 else Need{}
		return need_join(a, arg2_need, whole_need(.Whole_Op, out.facts || ep.uses_facts))
	}

	out_sd := finalize_need(a, out, a.scratch)
	child_plan, ok := ep.provider.compose_plan(ep.provider.ctx, ep.handle, out_sd, a.ext_names, a.scratch)
	if !ok {
		arg2_need := demand_node(a, n.args[1], whole_need(.Whole_Op), env) if slot.has_arg2 else Need{}
		return need_join(a, arg2_need, whole_need(.Whole_Op, out.facts || ep.uses_facts))
	}

	// Propagate cross-record serial flags from child plan (e.g., `inputs`, `messages`, `halts`, `position`, `recurses`).
	for why in child_plan.serial_why {
		switch why {
		case "inputs":   a.serial += {.Inputs}
		case "position": a.serial += {.Position}
		case "messages": a.serial += {.Messages}
		case "halts":    a.serial += {.Halts}
		case "recurses": a.serial += {.Recurses}
		}
	}

	// Propagate child `aux` demands to arg-2 bindings object, lexical `$var`s, `--with` globals, or URI aux list.
	arg2_need: Need
	arg2_static_obj := slot.has_arg2 && n.args[1] != nil && n.args[1].kind == .Object
	if slot.has_arg2 && !arg2_static_obj {
		arg2_need = demand_node(a, n.args[1], whole_need(.Whole_Op), env)
	}

	for &au in child_plan.aux {
		if au.is_uri {
			if a.extra_aux.allocator.procedure == nil {
				a.extra_aux.allocator = a.scratch
			}
			append(&a.extra_aux, au)
			continue
		}
		au_need := need_from_source_demand(a, au.demand)
		matched_arg2 := false
		if arg2_static_obj {
			obj := n.args[1]
			for i := 0; i < len(obj.args); i += 2 {
				k, v := obj.args[i], obj.args[i + 1]
				if k != nil && k.kind == .Literal && k.value.kind == .String && query.text_of(k.value) == au.name {
					if v != nil {
						arg2_need = need_join(a, arg2_need, demand_node(a, v, au_need, env))
					}
					matched_arg2 = true
				}
			}
		}
		if matched_arg2 {
			continue
		}
		// Prefer `--with` external aux source matching `au.name` even when a lexical `$var` shares the name.
		matched_ext := false
		for ext_name, ext_i in a.ext_names {
			if ext_name == au.name {
				a.ext_needs[ext_i] = need_join(a, a.ext_needs[ext_i], au_need)
				matched_ext = true
				break
			}
		}
		if matched_ext {
			continue
		}
		// Fall back to matching captured lexical `$var` or global slot (e.g. `[{...}] as $t | ~sql("FROM t")`).
		for b in slot.bindings {
			if b.name != au.name {
				continue
			}
			#partial switch b.ref.kind {
			case .Var:
				if f := var_frame_up(env, b.ref.hops); f != nil && int(b.ref.slot) < len(f.slots) {
					f.slots[b.ref.slot] = need_join(a, f.slots[b.ref.slot], au_need)
				}
			case .Global:
				if int(b.ref.slot) < len(a.global_to_ext) {
					if ext_i := a.global_to_ext[b.ref.slot]; ext_i >= 0 {
						a.ext_needs[ext_i] = need_join(a, a.ext_needs[ext_i], au_need)
					}
				}
			}
		}
	}

	// Any scalar `$var` binding not satisfied exclusively as a lexical aux table needs its whole scalar value.
	for b in slot.bindings {
		in_lex_aux := false
		for au in child_plan.aux {
			if au.name == b.name && !au.is_uri {
				is_ext := false
				for ext_name in a.ext_names {
					if ext_name == au.name {
						is_ext = true
						break
					}
				}
				if !is_ext {
					in_lex_aux = true
					break
				}
			}
		}
		if in_lex_aux {
			continue
		}
		#partial switch b.ref.kind {
		case .Var:
			if f := var_frame_up(env, b.ref.hops); f != nil && int(b.ref.slot) < len(f.slots) {
				f.slots[b.ref.slot] = need_join(a, f.slots[b.ref.slot], whole_need(.Whole_Op))
			}
		case .Global:
			if int(b.ref.slot) < len(a.global_to_ext) {
				if ext_i := a.global_to_ext[b.ref.slot]; ext_i >= 0 {
					a.ext_needs[ext_i] = need_join(a, a.ext_needs[ext_i], whole_need(.Whole_Op))
				}
			}
		}
	}
	if arg2_static_obj {
		obj := n.args[1]
		for i := 0; i < len(obj.args); i += 2 {
			k, v := obj.args[i], obj.args[i + 1]
			if k == nil || k.kind != .Literal || k.value.kind != .String {
				arg2_need = need_join(a, arg2_need, demand_node(a, k, whole_need(.Dynamic_Step), env))
				if v != nil {
					arg2_need = need_join(a, arg2_need, demand_node(a, v, whole_need(.Whole_Op), env))
				}
				continue
			}
			ks := query.text_of(k.value)
			in_aux := false
			for au in child_plan.aux {
				if au.name == ks {
					in_aux = true
					break
				}
			}
			if !in_aux && v != nil {
				arg2_need = need_join(a, arg2_need, demand_node(a, v, whole_need(.Whole_Op), env))
			}
		}
	}

	// Record deduplicated summary for `--explain`.
	if a.embeds.allocator.procedure == nil {
		a.embeds.allocator = a.scratch
	}
	dup_embed := false
	for &ex in a.embeds {
		if ex.lang == ep.lang && ex.role == .Transform && ex.target == "" && ex.src_brief == ep.src_brief {
			dup_embed = true
			break
		}
	}
	if !dup_embed {
		append(&a.embeds, query.Embed_Plan_Summary{
			lang      = ep.lang,
			role      = .Transform,
			target    = "",
			src_brief = ep.src_brief,
			demand    = child_plan.main,
			children  = child_plan.embeds,
		})
	}

	main_need := need_from_source_demand(a, child_plan.main)
	if ep.uses_facts {
		main_need.facts = true
	}
	return need_join(a, arg2_need, main_need)
}

@(private)
walk_embed_static :: proc(c: ^Static_Collector, n: ^Node, cur: Path_State, env: ^Static_Frame) -> Path_State {
	if c.prog == nil || int(n.slots) >= len(c.prog.embeds) {
		return {}
	}
	slot := &c.prog.embeds[n.slots]
	ep := &slot.prog
	if slot.has_arg2 && len(n.args) >= 2 {
		_ = walk_node(c, n.args[1], cur, env)
	}
	if !cur.known {
		return {}
	}
	if ep.provider.static_paths != nil {
		if cpaths, err := ep.provider.static_paths(ep.provider.ctx, ep.handle, c.scratch); err == nil {
			for cp in cpaths {
				if len(cur.steps) + len(cp.steps) > MAX_STATIC_DEPTH {
					c.truncated = true
					continue
				}
				comb, aerr := make([]tape.Step, len(cur.steps) + len(cp.steps), c.scratch)
				if aerr != nil {
					c.err = aerr
					return {}
				}
				copy(comb, cur.steps)
				copy(comb[len(cur.steps):], cp.steps)
				record_path(c, comb, cp.attr)
			}
		}
	}
	if ep.provider.output_prefix != nil {
		if pref, exact, err := ep.provider.output_prefix(ep.provider.ctx, ep.handle, c.scratch); err == nil && exact {
			if len(cur.steps) + len(pref) <= MAX_STATIC_DEPTH {
				comb, aerr := make([]tape.Step, len(cur.steps) + len(pref), c.scratch)
				if aerr != nil {
					c.err = aerr
					return {}
				}
				copy(comb, cur.steps)
				copy(comb[len(cur.steps):], pref)
				return {known = true, steps = comb}
			}
		}
	}
	return {}
}
