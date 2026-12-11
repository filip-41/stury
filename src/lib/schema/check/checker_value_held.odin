// Held combinator, uniqueness, key-constraint, and `unevaluated*` evaluation for `check_value`.
package check

import "base:runtime"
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

@(private = "file")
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
			if h.arm_errors {
				for rec in ap.arms {
					subcheck_value(h, v, rec, nil, owner, quiet = false, depth = depth + 1)
					if h.fatal != .None { return false }
				}
				emit_or_first(h, kind, 0, kw, "", owner)
				return false
			}
			if h.best_match && len(ap.arms) > 0 && len(ap.arms) <= BEST_MATCH_MAX_ARMS {
				emit_best_match_value(h, v, ap.arms, kw, owner, depth)
				return false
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
		return check_value_unique(h, v.([]rules.Value), owner)
	case .Keys:
		if vk != .Array { return true }
		return check_value_keys(h, v.([]rules.Value), ap.extra.keys, owner, emit)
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
		return eval_value_unevaluated_items(h, v, v.([]rules.Value), owner, ap, emit, depth)
	}
	return true
}

@(private = "file")
emit_best_match_value :: proc(h: ^Checker, v: rules.Value, arms: []i32, kw: string, owner: ^Record, depth: int) {
	base_depth := current_instance_depth(h, owner)
	if h.fatal != .None { return }

	sink_a, sink_b: Sink
	sink_init(&sink_a, h.scratch)
	sink_init(&sink_b, h.scratch)
	defer {
		sink_destroy(&sink_a)
		sink_destroy(&sink_b)
	}
	best, cand := &sink_a, &sink_b
	best_idx := -1
	best_score: Branch_Score

	saved_sink, saved_buf, saved_fo := h.sink, h.buffering_choice, h.choice_sink_fo
	for rec, arm_idx in arms {
		if !charge_step_one(h) { return }
		sink_clear(cand)
		h.sink, h.buffering_choice, h.choice_sink_fo = cand, false, -1
		_ = subcheck_value(h, v, rec, nil, owner, quiet = false, depth = depth + 1)
		h.sink, h.buffering_choice, h.choice_sink_fo = saved_sink, saved_buf, saved_fo
		if cand.oom && h.fatal == .None { h.fatal = .No_Memory }
		if h.fatal != .None { return }
		sc := score_branch_entries(cand.entries[:], base_depth)
		if best_idx < 0 || branch_score_better(sc, best_score) {
			best_idx = arm_idx
			best_score = sc
			best, cand = cand, best
		}
	}
	emit_best_match_finish(h, best if best_idx >= 0 else nil, best_idx, 0, kw, owner)
}

@(private = "file")
check_value_unique :: proc(h: ^Checker, elems: []rules.Value, owner: ^Record) -> bool {
	cnt := len(elems)
	if cnt <= 1 { return true }
	Item :: struct {
		idx:  int,
		prev: int,
	}
	items, ierr := make([]Item, cnt, h.scratch)
	if ierr != nil {
		h.fatal = .No_Memory
		return false
	}
	defer delete(items, h.scratch)
	heads, herr := make(map[u64]int, cnt, h.scratch)
	if herr != nil {
		h.fatal = .No_Memory
		return false
	}
	defer delete(heads)
	for elem, n in elems {
		if !charge_step_one(h) { return false }
		hv, verr := rules.value_hash(elem, h.dups, h.scratch)
		if verr != nil {
			h.fatal = .No_Memory
			return false
		}
		head := heads[hv]
		for cur := head; cur > 0; cur = items[cur - 1].prev {
			if !charge_step_one(h) { return false }
			eq, eerr := rules.value_equal(elem, elems[items[cur - 1].idx], h.dups, h.scratch)
			if eerr != nil {
				h.fatal = .No_Memory
				return false
			}
			if eq {
				emit_or_first(h, .Not_Unique, 0, "uniqueItems", "", owner)
				return false
			}
		}
		items[n] = {idx = n, prev = head}
		if _, merr := map_insert(&heads, hv, n + 1); merr != nil {
			h.fatal = .No_Memory
			return false
		}
	}
	return true
}

@(private = "file")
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
check_value_keys :: proc(h: ^Checker, elems: []rules.Value, keys: []rules.Key_Constraint, owner: ^Record, emit: bool) -> bool {
	n_elems := len(elems)
	if n_elems <= 1 || len(keys) == 0 { return true }

	Entry :: struct {
		row:  int,
		prev: int,
	}

	all_ok := true
	for kc in keys {
		klen := len(kc.members)
		if klen == 0 { continue }
		row_vals, rverr := make([]rules.Value, n_elems * klen, h.scratch)
		if rverr != nil {
			h.fatal = .No_Memory
			return false
		}
		entries, enerr := make([]Entry, n_elems, h.scratch)
		if enerr != nil {
			delete(row_vals, h.scratch)
			h.fatal = .No_Memory
			return false
		}
		heads, herr := make(map[u64]int, n_elems, h.scratch)
		if herr != nil {
			delete(row_vals, h.scratch)
			delete(entries, h.scratch)
			h.fatal = .No_Memory
			return false
		}
		n_entries := 0
		kc_dup := false

		for row_idx in 0 ..< n_elems {
			if h.fatal != .None { break }
			if !charge_step_one(h) { break }
			row := elems[row_idx]
			if rules.value_kind(row) != .Object { continue }

			base := row_idx * klen
			found_all := true
			for mname, j in kc.members {
				val, has := lookup_val_member(row, mname, h.dups)
				if !has || rules.value_kind(val) == .Null {
					found_all = false
					break
				}
				row_vals[base + j] = val
			}
			if !found_all { continue }

			hv := u64(0x9E3779B97F4A7C15)
			for j in 0 ..< klen {
				vh, verr := rules.value_hash(row_vals[base + j], h.dups, h.scratch)
				if verr != nil {
					h.fatal = .No_Memory
					break
				}
				hv = (hv ~ vh) * 0xBF58476D1CE4E5B9
				hv ~= hv >> 31
			}
			if h.fatal != .None { break }

			head := heads[hv]
			for cur := head; cur > 0; cur = entries[cur - 1].prev {
				if !charge_step_one(h) { break }
				prev_base := entries[cur - 1].row * klen
				same := true
				for j in 0 ..< klen {
					eq, eq_err := rules.value_equal(row_vals[base + j], row_vals[prev_base + j], h.dups, h.scratch)
					if eq_err != nil {
						h.fatal = .No_Memory
						same = false
						break
					}
					if !eq {
						same = false
						break
					}
				}
				if h.fatal != .None { break }
				if same {
					kc_dup = true
					break
				}
			}
			if h.fatal != .None { break }
			if kc_dup {
				kw := "primaryKey" if kc.primary else "uniqueKeys"
				emit_or_first(h, .Not_Unique, 0, kw, "", owner)
				all_ok = false
				break
			}
			entries[n_entries] = {row = row_idx, prev = head}
			n_entries += 1
			if _, merr := map_insert(&heads, hv, n_entries); merr != nil {
				h.fatal = .No_Memory
				break
			}
		}

		delete(row_vals, h.scratch)
		delete(entries, h.scratch)
		delete(heads)
		if h.fatal != .None || (!all_ok && !emit) { return false }
	}
	return all_ok
}

@(private = "file")
gather_value_inner_parts :: proc(h: ^Checker, v: rules.Value, root_inner: []Inner, c: ^Eval_Collector, depth: int) {
	pending := make([dynamic][]Inner, h.scratch)
	defer delete(pending)

	cur_inner := root_inner
	for {
		for inn in cur_inner {
			if c.all_eval || h.fatal != .None { return }
			switch inn.kind {
			case .Any:
				for arm_rec, i in inn.arms {
					if c.all_eval || h.fatal != .None { return }
					if subcheck_value(h, v, arm_rec, nil, nil, quiet = true, depth = depth + 1) {
						eval_collector_queue(h, &pending, inn.evals[i], c)
					}
					if h.fatal != .None { return }
				}
			case .One:
				hits, hit_idx := 0, -1
				for arm_rec, i in inn.arms {
					if subcheck_value(h, v, arm_rec, nil, nil, quiet = true, depth = depth + 1) {
						hits, hit_idx = hits + 1, i
					}
					if h.fatal != .None { return }
				}
				if hits == 1 { eval_collector_queue(h, &pending, inn.evals[hit_idx], c) }
			case .If:
				cond_ok := subcheck_value(h, v, inn.test, nil, nil, quiet = true, depth = depth + 1)
				if h.fatal != .None { return }
				if cond_ok {
					eval_collector_queue(h, &pending, inn.test_eval, c)
					if !c.all_eval && h.fatal == .None && inn.then >= 0 && subcheck_value(h, v, inn.then, nil, nil, quiet = true, depth = depth + 1) {
						eval_collector_queue(h, &pending, inn.then_eval, c)
					}
				} else if inn.other >= 0 && subcheck_value(h, v, inn.other, nil, nil, quiet = true, depth = depth + 1) {
					eval_collector_queue(h, &pending, inn.other_eval, c)
				}
			case .Dependent:
				if !c.is_items {
					if members, is_obj := v.([]rules.Member_Value); is_obj && val_object_has_key(members, inn.name) {
						if subcheck_value(h, v, inn.body, nil, nil, quiet = true, depth = depth + 1) {
							eval_collector_queue(h, &pending, inn.body_eval, c)
						}
					}
				}
			case .Contains:
				if c.is_items {
					if elems, is_arr := v.([]rules.Value); is_arr {
						matched := make([dynamic]int, h.scratch)
						defer delete(matched)
						for elem, idx in elems {
							if subcheck_value(h, elem, inn.body, nil, nil, quiet = true, depth = depth + 1) {
								if _, err := append(&matched, idx); err != nil { h.fatal = .No_Memory }
							}
							if h.fatal != .None { return }
						}
						if hits := u64(len(matched)); hits >= inn.min_contains && hits <= inn.max_contains {
							for m_idx in matched {
								if m_idx < len(c.eval_bits) { c.eval_bits[m_idx] = true }
							}
						}
					}
				}
			}
			if h.fatal != .None { return }
		}
		if len(pending) == 0 || c.all_eval || h.fatal != .None { return }
		cur_inner = pop(&pending)
	}
}

@(private = "file")
eval_value_unevaluated_properties :: proc(h: ^Checker, v: rules.Value, raw: []rules.Member_Value, owner: ^Record, ap: ^Apply, emit: bool, depth: int, dups_reported: ^bool) -> bool {
	s := ap.evals
	if s.all_members { return true }
	c := Eval_Collector{statics = make([dynamic]^Static_Eval, h.scratch)}
	defer delete(c.statics)
	if len(s.inner) > 0 {
		gather_value_inner_parts(h, v, s.inner, &c, depth)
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

@(private = "file")
eval_value_unevaluated_items :: proc(h: ^Checker, v: rules.Value, elems: []rules.Value, owner: ^Record, ap: ^Apply, emit: bool, depth: int) -> bool {
	cnt := len(elems)
	if cnt <= 0 { return true }
	s := ap.evals
	if s.all_items { return true }
	c := Eval_Collector{is_items = true, prefix_max = s.items, statics = make([dynamic]^Static_Eval, h.scratch)}
	defer delete(c.statics)
	defer if len(s.inner) > 0 { delete(c.eval_bits, h.scratch) }
	if len(s.inner) > 0 {
		eerr: runtime.Allocator_Error
		if c.eval_bits, eerr = make([]bool, cnt, h.scratch); eerr != nil {
			h.fatal = .No_Memory
			return false
		}
		gather_value_inner_parts(h, v, s.inner, &c, depth)
		if h.fatal != .None { return false }
	}
	if c.all_eval || c.prefix_max >= cnt { return true }
	ok := true
	for elem, idx in elems {
		if !charge_step_one(h) { return false }
		if idx >= c.prefix_max && (idx >= len(c.eval_bits) || !c.eval_bits[idx]) {
			step := [1]tape.Step{tape.Index(idx)}
			if !subcheck_value(h, elem, ap.record, step[:], owner, quiet = h.quiet, depth = depth + 1) {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}
	}
	return ok
}
