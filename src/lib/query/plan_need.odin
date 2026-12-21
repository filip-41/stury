package query

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"

// Shared scratch-arena backward-demand lattice (`Need`) used by query planners (`jq`, `sq`).
// All slices inside a `Need` live in the planner's scratch arena until materialized via `finalize_need`.

Need :: struct {
	whole:  bool,
	facts:  bool,
	reason: Whole_Reason,
	paths:  []Demand_Path,
}

whole_need :: #force_inline proc "contextless" (reason: Whole_Reason, facts := false) -> Need {
	return {whole = true, facts = facts, reason = reason}
}

grain_need :: proc(scratch: runtime.Allocator, grain: tape.Grain, facts := false) -> Need {
	if grain == .Whole {
		return whole_need(.Identity, facts)
	}
	ps, err := make([]Demand_Path, 1, scratch)
	if err != nil || len(ps) == 0 {
		return whole_need(.Analysis_Cap, facts)
	}
	ps[0] = {grain = grain}
	return {facts = facts, paths = ps}
}

need_is_empty :: #force_inline proc "contextless" (n: Need, check_facts := true) -> bool {
	return !n.whole && len(n.paths) == 0 && (!check_facts || !n.facts)
}

need_join :: proc(scratch: runtime.Allocator, x, y: Need, max_paths := MAX_DEMAND_PATHS) -> Need {
	facts := x.facts || y.facts
	if x.whole || y.whole {
		r: Whole_Reason
		switch {
		case x.whole && x.reason != .None: r = x.reason
		case y.whole && y.reason != .None: r = y.reason
		case x.reason != .None:            r = x.reason
		case:                              r = y.reason
		}
		return {whole = true, facts = facts, reason = r}
	}
	if len(x.paths) == 0 || len(y.paths) == 0 {
		out := y if len(x.paths) == 0 else x
		out.facts = facts
		return out
	}
	out, oerr := make([dynamic]Demand_Path, 0, len(x.paths) + len(y.paths), scratch)
	if oerr != nil {
		return whole_need(.Analysis_Cap, facts)
	}
	for p in x.paths {
		if _, aerr := append(&out, p); aerr != nil {
			return whole_need(.Analysis_Cap, facts)
		}
	}
	for p in y.paths {
		merged := false
		for &k in out {
			if tape.steps_equal(k.steps, p.steps) {
				k.grain = broader_grain(k.grain, p.grain)
				k.limit = merge_limit(k.limit, p.limit)
				merged = true
				break
			}
		}
		if !merged {
			if max_paths > 0 && len(out) >= max_paths {
				return whole_need(.Analysis_Cap, facts)
			}
			if _, aerr := append(&out, p); aerr != nil {
				return whole_need(.Analysis_Cap, facts)
			}
		}
	}
	return {facts = facts, paths = out[:]}
}

@(private = "file")
step_repeats :: #force_inline proc "contextless" (s: tape.Step) -> bool {
	#partial switch _ in s {
	case tape.All, tape.Slice, tape.Descend:
		return true
	}
	return false
}

need_prepend :: proc(
	scratch: runtime.Allocator,
	step: tape.Step,
	child: Need,
	min_grain := tape.Grain.Exists,
	max_depth := 32,
) -> Need {
	if child.whole || len(child.paths) == 0 {
		steps, e1 := make([]tape.Step, 1, scratch)
		ps, e2 := make([]Demand_Path, 1, scratch)
		if e1 != nil || len(steps) == 0 || e2 != nil || len(ps) == 0 {
			return whole_need(.Analysis_Cap, child.facts)
		}
		steps[0] = step
		ps[0] = {steps = steps, grain = .Whole if child.whole else min_grain}
		return {facts = child.facts, paths = ps}
	}
	ps, ep := make([]Demand_Path, len(child.paths), scratch)
	if ep != nil || len(ps) < len(child.paths) {
		return whole_need(.Analysis_Cap, child.facts)
	}
	for p, i in child.paths {
		if max_depth > 0 && len(p.steps) + 1 > max_depth {
			return whole_need(.Analysis_Cap, child.facts)
		}
		steps, es := make([]tape.Step, len(p.steps) + 1, scratch)
		if es != nil || len(steps) < len(p.steps) + 1 {
			return whole_need(.Analysis_Cap, child.facts)
		}
		steps[0] = step
		copy(steps[1:], p.steps)
		ps[i] = {steps = steps, grain = p.grain, limit = 0 if step_repeats(step) else p.limit, attr = p.attr}
	}
	return {facts = child.facts, paths = ps}
}

need_prefix :: proc(scratch: runtime.Allocator, prefix: []tape.Step, n: Need, max_depth := 32) -> Need {
	if !n.whole && len(n.paths) == 0 {
		return n
	}
	if len(prefix) == 0 {
		return n
	}
	if n.whole {
		if max_depth > 0 && len(prefix) > max_depth {
			return whole_need(.Analysis_Cap, n.facts)
		}
		steps, e1 := make([]tape.Step, len(prefix), scratch)
		ps, e2 := make([]Demand_Path, 1, scratch)
		if e1 != nil || len(steps) < len(prefix) || e2 != nil || len(ps) == 0 {
			return whole_need(.Analysis_Cap, n.facts)
		}
		copy(steps, prefix)
		ps[0] = {steps = steps, grain = .Whole}
		return {facts = n.facts, paths = ps}
	}
	pd, ep := make([]Demand_Path, len(n.paths), scratch)
	if ep != nil || len(pd) < len(n.paths) {
		return whole_need(.Analysis_Cap, n.facts)
	}
	clears_limit := false
	for s in prefix {
		clears_limit ||= step_repeats(s)
	}
	for p, i in n.paths {
		if max_depth > 0 && len(prefix) + len(p.steps) > max_depth {
			return whole_need(.Analysis_Cap, n.facts)
		}
		steps, es := make([]tape.Step, len(prefix) + len(p.steps), scratch)
		if es != nil || len(steps) < len(prefix) + len(p.steps) {
			return whole_need(.Analysis_Cap, n.facts)
		}
		copy(steps[:len(prefix)], prefix)
		copy(steps[len(prefix):], p.steps)
		pd[i] = {steps = steps, grain = p.grain, limit = 0 if clears_limit else p.limit, attr = p.attr}
	}
	return {facts = n.facts, paths = pd}
}

need_unwrap_container :: proc(
	scratch: runtime.Allocator,
	out: Need,
	is_object: bool,
	key_name: string,
	max_paths := MAX_DEMAND_PATHS,
) -> Need {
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
		case tape.Descend:           return whole_need(.Whole_Op, out.facts)
		case tape.All:               matched = true
		case tape.Index, tape.Slice: matched = !is_object
		case tape.Name:              matched = is_object && string(step) == key_name
		}
		if !matched {
			continue
		}
		rest := p.steps[1:]
		if len(rest) == 0 && p.grain == .Whole {
			return whole_need(.Identity, out.facts)
		}
		sub, serr := make([]Demand_Path, 1, scratch)
		if serr != nil || len(sub) == 0 {
			return whole_need(.Analysis_Cap, out.facts)
		}
		sub[0] = {steps = rest, grain = p.grain}
		acc = need_join(scratch, acc, {facts = out.facts, paths = sub}, max_paths)
	}
	return acc
}

need_from_source_demand :: proc(scratch: runtime.Allocator, sd: Source_Demand) -> Need {
	switch sd.mode {
	case .None:
		return {facts = sd.facts}
	case .Whole:
		return whole_need(sd.reason if sd.reason != .None else .Whole_Op, sd.facts)
	case .Partial:
		if len(sd.paths) == 0 {
			return {facts = sd.facts}
		}
		ps, perr := make([]Demand_Path, len(sd.paths), scratch)
		if perr != nil || len(ps) < len(sd.paths) {
			return whole_need(.Analysis_Cap, sd.facts)
		}
		for p, i in sd.paths {
			st: []tape.Step
			if len(p.steps) > 0 {
				cerr: runtime.Allocator_Error
				st, cerr = slice.clone(p.steps, scratch)
				if cerr != nil {
					return whole_need(.Analysis_Cap, sd.facts)
				}
			}
			ps[i] = {steps = st, grain = p.grain, limit = p.limit, attr = p.attr}
		}
		return {facts = sd.facts, paths = ps}
	}
	return whole_need(.Whole_Op, sd.facts)
}

finalize_need :: proc(n: Need, allocator: runtime.Allocator, facts_only_whole := true) -> Source_Demand {
	if n.whole {
		return whole_demand(n.facts, n.reason if n.reason != .None else .Identity)
	}
	if len(n.paths) == 0 {
		if n.facts && facts_only_whole {
			return whole_demand(true, .Whole_Op)
		}
		return {mode = .None, facts = n.facts, allocator = allocator}
	}
	return finalize_source_demand(n.paths, n.facts, allocator)
}
