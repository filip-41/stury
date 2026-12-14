// Held combinator, uniqueness, key-constraint, and `unevaluated*` evaluation for `check_value`.
package check

import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
eval_value_held :: proc(h: ^Checker, owner: ^Record, v: rules.Value, depth: int) -> bool {
	u := &h.plan.uses[owner.meta]
	all_ok := true
	emit := h.sink != nil && !h.quiet
	dups_reported := false
	for &ap in u.applies {
		if h.fatal != .None { return false }
		if !eval_value_apply(h, v, owner, &ap, emit, depth, &dups_reported) {
			all_ok = false
			if !emit { return false }
		}
	}
	return all_ok
}

@(private)
Value_Target :: struct {
	v:     rules.Value,
	depth: int,
}

@(private)
val_object_has_key :: proc "contextless" (members: []rules.Member_Value, want: string) -> bool {
	for m in members {
		if m.key == want { return true }
	}
	return false
}

@(private = "file")
eval_value_apply :: proc(h: ^Checker, v: rules.Value, owner: ^Record, ap: ^Apply, emit: bool, depth: int, dups_reported: ^bool) -> bool {
	vk := rules.value_kind(v)
	switch ap.kind {
	case .Own:
		if vk == .Object {
			own_rec := &h.plan.records[ap.record]
			if own_rec.rule_set == 0 || .Object in h.plan.leaves[own_rec.rule_set - 1].kinds {
				dups_reported^ = true
			}
		}
		return subcheck_value(h, v, ap.record, nil, owner, quiet = h.quiet, depth = depth + 1)
	case .Ref:
		return subcheck_value(h, v, ap.record, nil, owner, quiet = h.quiet, depth = depth + 1)
	case .All:
		ok := true
		for rec in ap.arms {
			if !charge_step_one(h) { return false }
			if !subcheck_value(h, v, rec, nil, owner, quiet = h.quiet, depth = depth + 1) {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}
		return ok
	case .Any, .One:
		is_one := ap.kind == .One
		hits := 0
		for rec in ap.arms {
			if !charge_step_one(h) { return false }
			if subcheck_value(h, v, rec, nil, owner, quiet = true, depth = depth + 1) {
				hits += 1
				if !is_one { return true }
				if hits > 1 && !emit {
					record_first_failure(h, .Many_Arms, 0, "oneOf", "", owner)
					return false
				}
			}
			if h.fatal != .None { return false }
		}
		if is_one && hits == 1 { return true }
		kind := Error_Kind.No_Arm if hits == 0 else Error_Kind.Many_Arms
		kw := "oneOf" if is_one else "anyOf"
		if emit && hits == 0 {
			switch h.choice_mode {
			case .Default:
			case .All_Arms:
				for rec in ap.arms {
					subcheck_value(h, v, rec, nil, owner, quiet = false, depth = depth + 1)
					if h.fatal != .None { return false }
				}
				emit_or_first(h, kind, 0, kw, "", owner)
				return false
			case .Best_Match:
				if h.sink != nil && len(ap.arms) > 0 && len(ap.arms) <= BEST_MATCH_MAX_ARMS {
					emit_best_match(h, ap.arms, 0, kw, owner, Value_Target{v, depth}, proc(ch: ^Checker, c: Value_Target, rec: i32, ow: ^Record) {
						_ = subcheck_value(ch, c.v, rec, nil, ow, quiet = false, depth = c.depth + 1)
					})
					return false
				}
			}
		}
		emit_or_first(h, kind, 0, kw, "", owner)
		return false
	case .Not:
		passed := subcheck_value(h, v, ap.record, nil, owner, quiet = true, depth = depth + 1)
		if h.fatal != .None { return false }
		if passed {
			emit_or_first(h, .Not_Allowed, 0, "not", "", owner)
			return false
		}
		return true
	case .If:
		cond_ok := subcheck_value(h, v, ap.test, nil, owner, quiet = true, depth = depth + 1)
		if h.fatal != .None { return false }
		branch := ap.then_rec if cond_ok else ap.else_rec
		if branch < 0 { return true }
		return subcheck_value(h, v, branch, nil, owner, quiet = h.quiet, depth = depth + 1)
	case .Dependent:
		if vk != .Object { return true }
		members := v.([]rules.Member_Value)
		ok := true
		for dep in ap.dependents {
			if !val_object_has_key(members, dep.name) { continue }
			if !subcheck_value(h, v, dep.record, nil, owner, quiet = h.quiet, depth = depth + 1) {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}
		return ok
	case .Patterns:
		if vk != .Object { return true }
		raw := v.([]rules.Member_Value)
		resolved, use_raw, dup_failed, rok := resolve_val_members(h, raw, owner, emit, report_dups = !dups_reported^)
		dups_reported^ = true
		if !rok { return false }
		defer if !use_raw { free_val_members(resolved, h.scratch) }
		if dup_failed && !emit { return false }
		count := len(raw) if use_raw else len(resolved)
		ok := !dup_failed
		for i in 0 ..< count {
			if !charge_step_one(h) { return false }
			key_str := raw[i].key if use_raw else resolved[i].key
			val := raw[i].value if use_raw else resolved[i].val
			matched := key_str in ap.named
			step := [1]tape.Step{tape.Name(key_str)}
			for pat in ap.patterns {
				found, s_ok := run_regex_search(h, pat.regex, key_str)
				if !s_ok { return false }
				if found {
					matched = true
					if !subcheck_value(h, val, pat.record, step[:], owner, quiet = h.quiet, depth = depth + 1) {
						ok = false
						if !emit || h.fatal != .None { return false }
					}
				}
			}
			if !matched && ap.additional >= 0 {
				if !subcheck_value(h, val, ap.additional, step[:], owner, quiet = h.quiet, depth = depth + 1) {
					ok = false
					if !emit || h.fatal != .None { return false }
				}
			}
		}
		return ok
	case .Names:
		if vk != .Object { return true }
		raw := v.([]rules.Member_Value)
		resolved, use_raw, dup_failed, rok := resolve_val_members(h, raw, owner, emit, report_dups = !dups_reported^)
		dups_reported^ = true
		if !rok { return false }
		defer if !use_raw { free_val_members(resolved, h.scratch) }
		if dup_failed && !emit { return false }
		count := len(raw) if use_raw else len(resolved)
		ok := !dup_failed
		for i in 0 ..< count {
			if !charge_step_one(h) { return false }
			key_str := raw[i].key if use_raw else resolved[i].key
			if !subcheck_value(h, rules.Value(key_str), ap.record, nil, owner, quiet = h.quiet, depth = depth + 1) {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}
		return ok
	case .Contains:
		if vk != .Array { return true }
		elems := v.([]rules.Value)
		hits := u64(0)
		for elem in elems {
			if !charge_step_one(h) { return false }
			if subcheck_value(h, elem, ap.record, nil, owner, quiet = true, depth = depth + 1) { hits += 1 }
			if h.fatal != .None { return false }
			if hits >= ap.min_contains && (ap.max_contains == max(u64) || hits > ap.max_contains) { break }
		}
		ok := true
		if hits < ap.min_contains {
			emit_or_first(h, .Too_Few, 0, "minContains" if ap.min_contains > 1 else "contains", "", owner)
			ok = false
			if !emit { return false }
		}
		if hits > ap.max_contains {
			emit_or_first(h, .Too_Many, 0, "maxContains", "", owner)
			ok = false
		}
		return ok
	case .Unique:
		if vk != .Array { return true }
		return check_unique_items(h, v.([]rules.Value), owner, 0)
	case .Keys:
		if vk != .Array { return true }
		return check_key_constraints(h, v.([]rules.Value), ap.extra.keys, owner, 0, emit)
	case .Const, .Enum:
		for op_v in ap.extra.operands {
			if !charge_step_one(h) { return false }
			eq, eerr := rules.value_equal(v, op_v, h.dups, h.scratch)
			if eerr != nil {
				h.fatal = .No_Memory
				return false
			}
			if eq { return true }
		}
		emit_or_first(h, .Not_A_Member, 0, "const" if ap.kind == .Const else "enum", "", owner)
		return false
	case .Unevaluated_Properties:
		if vk != .Object { return true }
		return eval_value_unevaluated_properties(h, v, v.([]rules.Member_Value), owner, ap, emit, depth, dups_reported)
	case .Unevaluated_Items:
		if vk != .Array { return true }
		return eval_unevaluated_items(h, Value_Target{v, depth}, owner, ap, emit)
	}
	return true
}

@(private)
lookup_val_member :: proc(row: rules.Value, name: string, dups: tape.Duplicates) -> (val: rules.Value, found: bool) {
	#partial switch x in row {
	case []rules.Member_Value:
		if dups == .First {
			for m in x {
				if m.key == name { return m.value, true }
			}
			return nil, false
		}
		for i := len(x) - 1; i >= 0; i -= 1 {
			if x[i].key == name { return x[i].value, true }
		}
	case rules.Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) || x.doc.nodes[x.node].kind != .Object {
			return nil, false
		}
		vn, p := tape.member(tape.Reader{doc = x.doc}, x.node, name, dups)
		if p == .Found {
			return rules.Node_Ref{doc = x.doc, node = vn}, true
		}
	}
	return nil, false
}

@(private = "file")
eval_value_unevaluated_properties :: proc(h: ^Checker, v: rules.Value, raw: []rules.Member_Value, owner: ^Record, ap: ^Apply, emit: bool, depth: int, dups_reported: ^bool) -> bool {
	s := ap.evals
	if s.all_members { return true }
	c := Eval_Collector{statics = make([dynamic]^Static_Eval, h.scratch)}
	defer delete(c.statics)
	if len(s.inner) > 0 {
		gather_inner_parts(h, Value_Target{v, depth}, s.inner, &c)
		if h.fatal != .None { return false }
		if c.all_eval { return true }
	}
	resolved, use_raw, dup_failed, rok := resolve_val_members(h, raw, owner, emit, report_dups = !dups_reported^)
	dups_reported^ = true
	if !rok { return false }
	defer if !use_raw { free_val_members(resolved, h.scratch) }
	if dup_failed && !emit { return false }
	count := len(raw) if use_raw else len(resolved)
	ok := !dup_failed
	for i in 0 ..< count {
		if !charge_step_one(h) { return false }
		key_str := raw[i].key if use_raw else resolved[i].key
		val := raw[i].value if use_raw else resolved[i].val
		evaluated, cok := eval_member_covered(h, s, c.statics[:], key_str)
		if !cok { return false }
		if evaluated { continue }
		step := [1]tape.Step{tape.Name(key_str)}
		if !subcheck_value(h, val, ap.record, step[:], owner, quiet = h.quiet, depth = depth + 1) {
			ok = false
			if !emit || h.fatal != .None { return false }
		}
	}
	return ok
}
