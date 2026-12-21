// Held-value applicator runtime (`eval_held_node`, `eval_apply`, `uniqueItems`, and `Key_Constraint`).
package check

import "core:mem"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
eval_held_node :: proc(h: ^Checker, doc: ^tape.Document, node: tape.Node_Index, owner: ^Record, at: u64) -> bool {
	if h.fatal != .None || !charge_step_one(h) { return false }
	u := &h.plan.uses[owner.meta]
	if (h.sink == nil || h.quiet) && u.verdict_rec > 0 {
		return subcheck_node(h, doc, node, u.verdict_rec - 1, nil, owner, quiet = h.quiet)
	}
	all_ok := true
	emit := h.sink != nil && !h.quiet

	for &ap in u.applies {
		if h.fatal != .None { return false }
		if !eval_apply(h, rules.Node_Ref{doc, node}, owner, &ap, at, emit) {
			all_ok = false
			if !emit { return false }
		}
	}
	return all_ok
}

@(private)
for_object_members :: #force_inline proc(
	h: ^Checker, doc: ^tape.Document, node: tape.Node_Index, owner: ^Record, ap: ^Apply, emit: bool, extra: $E,
	$visit: proc(h: ^Checker, doc: ^tape.Document, owner: ^Record, ap: ^Apply, emit: bool, extra: E, key_str: string, vn: tape.Node_Index) -> (ok, stop: bool),
) -> bool {
	r := tape.Reader{doc = doc}
	it, p, cerr := tape.children(r, node, h.scratch, h.dups)
	if cerr != nil {
		h.fatal = .No_Memory
		return false
	}
	defer tape.destroy_children(&it)
	if p != .Found { return true }
	ok := true
	for {
		kn, vn, cp := tape.next_child(r, &it, h.dups)
		if cp != .Found { break }
		if !charge_step_one(h) { return false }
		kt := tape.cell_key(r, it) if (kn == tape.NO_NODE && it.keys_n != 0) else doc.nodes[kn]
		key_str, key_owned, kok := doc_token_text(doc, kt, h.scratch)
		if !kok {
			h.fatal = .No_Memory
			return false
		}
		res, stop := visit(h, doc, owner, ap, emit, extra, key_str, vn)
		if key_owned { delete(key_str, h.scratch) }
		if !res { ok = false }
		if stop { return false }
	}
	return ok
}

@(private)
subcheck_apply_target :: #force_inline proc(h: ^Checker, src: $T, rec: i32, owner: ^Record, quiet: bool, step: []tape.Step = nil) -> bool {
	when T == rules.Node_Ref {
		return subcheck_node(h, src.doc, src.node, rec, step, owner, quiet = quiet)
	} else {
		return subcheck_value(h, src.v, rec, step, owner, quiet = quiet, depth = src.depth + 1)
	}
}

@(private = "file")
eval_pattern_member :: #force_inline proc(h: ^Checker, src: $T, owner: ^Record, ap: ^Apply, emit: bool, key_str: string, child: $V) -> (bool, bool) {
	ok, matched := true, key_str in ap.extra.pat.named
	step := [1]tape.Step{tape.Name(key_str)}
	when T == rules.Node_Ref {
		target := rules.Node_Ref{doc = src.doc, node = child}
	} else {
		target := Value_Target{v = child, depth = src.depth}
	}
	for pat in ap.extra.pat.patterns {
		found, rok := run_regex_search(h, pat.regex, key_str)
		if !rok { return false, true }
		if found {
			matched = true
			if !subcheck_apply_target(h, target, pat.record, owner, h.quiet, step[:]) {
				ok = false
				if !emit || h.fatal != .None { return false, true }
			}
		}
	}
	if !matched && ap.extra.pat.additional >= 0 {
		if !subcheck_apply_target(h, target, ap.extra.pat.additional, owner, h.quiet, step[:]) {
			return false, !emit || h.fatal != .None
		}
	}
	return ok, false
}

@(private = "file")
record_reports_value_dups :: proc "contextless" (plan: ^Plan, rec_idx: i32, depth := 0) -> bool {
	if depth > 8 || rec_idx < 0 || int(rec_idx) >= len(plan.records) { return false }
	r := &plan.records[rec_idx]
	if .Held not_in r.flags {
		return r.rule_set == 0 || .Object in plan.leaves[r.rule_set - 1].kinds
	}
	for &ap in plan.uses[r.meta].applies {
		#partial switch ap.kind {
		case .Own, .Ref:
			if record_reports_value_dups(plan, ap.record, depth + 1) { return true }
		case .All:
			for sub in ap.extra.arms {
				if record_reports_value_dups(plan, sub, depth + 1) { return true }
			}
		case .Patterns, .Names, .Unevaluated_Properties:
			return true
		}
	}
	return false
}

@(private = "file")
lookup_val_member :: proc(row: rules.Value, name: string, dups: tape.Duplicates) -> (val: rules.Value, found: bool) {
	#partial switch x in row {
	case []rules.Member_Value:
		if dups == .First || dups == .Group {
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

@(private)
eval_apply :: proc(h: ^Checker, src: $T, owner: ^Record, ap: ^Apply, at: u64, emit: bool, dups_reported: ^bool = nil) -> bool {
	IS_DOC :: T == rules.Node_Ref
	when IS_DOC {
		k := src.doc.nodes[src.node].kind
		is_obj, is_arr := k == .Object, k == .Array
	} else {
		assert(dups_reported != nil)
		vk := rules.value_kind(src.v)
		is_obj, is_arr := vk == .Object, vk == .Array
	}
	switch ap.kind {
	case .Own:
		when !IS_DOC {
			saved_skip := h.tracker_dups.skip_val_dups
			if is_obj && !h.quiet {
				if dups_reported^ { h.tracker_dups.skip_val_dups = true }
				own_rec := &h.plan.records[ap.record]
				if own_rec.rule_set == 0 || .Object in h.plan.leaves[own_rec.rule_set - 1].kinds {
					dups_reported^ = true
				}
			}
			res := subcheck_apply_target(h, src, ap.record, owner, h.quiet)
			h.tracker_dups.skip_val_dups = saved_skip
			return res
		} else {
			return subcheck_apply_target(h, src, ap.record, owner, h.quiet)
		}
	case .Ref:
		return subcheck_apply_target(h, src, ap.record, owner, h.quiet)
	case .All:
		ok := true
		for rec in ap.extra.arms {
			if !charge_step_one(h) { return false }
			when !IS_DOC {
				saved_skip := h.tracker_dups.skip_val_dups
				if is_obj && !h.quiet {
					if dups_reported^ {
						h.tracker_dups.skip_val_dups = true
					} else if record_reports_value_dups(h.plan, rec) {
						dups_reported^ = true
					}
				}
				rec_ok := subcheck_apply_target(h, src, rec, owner, h.quiet)
				h.tracker_dups.skip_val_dups = saved_skip
			} else {
				rec_ok := subcheck_apply_target(h, src, rec, owner, h.quiet)
			}
			if !rec_ok {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}
		return ok
	case .Any, .One:
		is_one := ap.kind == .One
		hits := 0
		for rec in ap.extra.arms {
			if !charge_step_one(h) { return false }
			if subcheck_apply_target(h, src, rec, owner, true) {
				hits += 1
				if !is_one { return true }
				if hits > 1 {
					emit_or_first(h, .Many_Arms, at, "oneOf", "", owner)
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
				emit_or_first(h, kind, at, kw, "", owner)
				if h.fatal != .None { return false }
				for rec in ap.extra.arms {
					if !charge_step_one(h) { return false }
					subcheck_apply_target(h, src, rec, owner, false)
					if h.fatal != .None { return false }
				}
				return false
			case .Best_Match:
				if h.sink != nil && len(ap.extra.arms) > 0 && len(ap.extra.arms) <= BEST_MATCH_MAX_ARMS {
					emit_best_match(h, ap.extra.arms, at, kw, owner, src, proc(ch: ^Checker, c: T, rec: i32, ow: ^Record) {
						_ = subcheck_apply_target(ch, c, rec, ow, false)
					})
					return false
				}
			}
		}
		emit_or_first(h, kind, at, kw, "", owner)
		return false
	case .Not:
		passed := subcheck_apply_target(h, src, ap.record, owner, true)
		if h.fatal != .None { return false }
		if passed {
			emit_or_first(h, .Not_Allowed, at, "not", "", owner)
			return false
		}
		return true
	case .If:
		cond_ok := subcheck_apply_target(h, src, ap.extra.cond.test, owner, true)
		if h.fatal != .None { return false }
		branch := ap.extra.cond.then_rec if cond_ok else ap.extra.cond.else_rec
		return true if branch < 0 else subcheck_apply_target(h, src, branch, owner, h.quiet)
	case .Dependent:
		if !is_obj { return true }
		when !IS_DOC { members := src.v.([]rules.Member_Value) }
		ok := true
		for dep in ap.extra.dependents {
			when IS_DOC {
				has_key := object_has_key(h, src.doc, src.node, dep.name)
			} else {
				has_key := val_object_has_key(members, dep.name)
			}
			if has_key && !subcheck_apply_target(h, src, dep.record, owner, h.quiet) {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}
		return ok
	case .Patterns:
		if !is_obj { return true }
		when IS_DOC {
			return for_object_members(h, src.doc, src.node, owner, ap, emit, rawptr(nil), proc(ch: ^Checker, d: ^tape.Document, ow: ^Record, a: ^Apply, em: bool, _: rawptr, key_str: string, vn: tape.Node_Index) -> (bool, bool) {
				return eval_pattern_member(ch, rules.Node_Ref{doc = d}, ow, a, em, key_str, vn)
			})
		} else {
			return for_val_members(h, src, owner, ap, emit, dups_reported, rawptr(nil), proc(ch: ^Checker, st: Value_Target, ow: ^Record, a: ^Apply, em: bool, _: rawptr, key_str: string, val: rules.Value) -> (bool, bool) {
				return eval_pattern_member(ch, st, ow, a, em, key_str, val)
			})
		}
	case .Names:
		if !is_obj { return true }
		when IS_DOC {
			return for_object_members(h, src.doc, src.node, owner, ap, emit, rawptr(nil), proc(ch: ^Checker, d: ^tape.Document, ow: ^Record, a: ^Apply, em: bool, _: rawptr, key_str: string, _: tape.Node_Index) -> (bool, bool) {
				res := subcheck_key_string(ch, key_str, d.format, a.record, ow, quiet = ch.quiet)
				return res, !res && (!em || ch.fatal != .None)
			})
		} else {
			return for_val_members(h, src, owner, ap, emit, dups_reported, rawptr(nil), proc(ch: ^Checker, st: Value_Target, ow: ^Record, a: ^Apply, em: bool, _: rawptr, key_str: string, _: rules.Value) -> (bool, bool) {
				res := subcheck_value(ch, rules.Value(key_str), a.record, nil, ow, quiet = ch.quiet, depth = st.depth + 1)
				return res, !res && (!em || ch.fatal != .None)
			})
		}
	case .Contains:
		if !is_arr { return true }
		min_c, max_c := ap.extra.contains.min, ap.extra.contains.max
		if min_c == 0 && max_c == max(u64) { return true }
		hits := u64(0)
		when IS_DOC {
			r := tape.Reader{doc = src.doc}
			it, p, cerr := tape.children(r, src.node, h.scratch)
			if cerr != nil {
				h.fatal = .No_Memory
				return false
			}
			defer tape.destroy_children(&it)
			if p == .Found {
				for {
					_, ch, cp := tape.next_child(r, &it)
					if cp != .Found { break }
					if !charge_step_one(h) { return false }
					if subcheck_node(h, src.doc, ch, ap.record, nil, owner, quiet = true) { hits += 1 }
					if h.fatal != .None { return false }
					// No further element changes which of the errors below are emitted.
					if hits >= min_c && (max_c == max(u64) || hits > max_c) { break }
				}
			}
		} else {
			for elem in src.v.([]rules.Value) {
				if !charge_step_one(h) { return false }
				if subcheck_value(h, elem, ap.record, nil, owner, quiet = true, depth = src.depth + 1) { hits += 1 }
				if h.fatal != .None { return false }
				if hits >= min_c && (max_c == max(u64) || hits > max_c) { break }
			}
		}
		ok := true
		if hits < min_c {
			emit_or_first(h, .Too_Few, at, "minContains" if min_c > 1 else "contains", "", owner)
			ok = false
			if !emit { return false }
		}
		if hits > max_c {
			emit_or_first(h, .Too_Many, at, "maxContains", "", owner)
			ok = false
		}
		return ok
	case .Unique:
		if !is_arr { return true }
		when IS_DOC {
			return check_unique_items(h, src, owner, at)
		} else {
			return check_unique_items(h, src.v.([]rules.Value), owner, at)
		}
	case .Keys:
		if !is_arr { return true }
		when IS_DOC {
			return check_key_constraints(h, src, ap.extra.keys, owner, at, emit)
		} else {
			return check_key_constraints(h, src.v.([]rules.Value), ap.extra.keys, owner, at, emit)
		}
	case .Const, .Enum:
		when IS_DOC { val := rules.Value(src) } else { val := src.v }
		for op_v in ap.extra.operands {
			if !charge_step_one(h) { return false }
			eq, eerr := rules.value_equal(val, op_v, h.dups, h.scratch)
			if eerr != nil {
				h.fatal = .No_Memory
				return false
			}
			if eq { return true }
		}
		emit_or_first(h, .Not_A_Member, at, "const" if ap.kind == .Const else "enum", "", owner)
		return false
	case .Unevaluated_Properties:
		return true if !is_obj else eval_unevaluated_properties(h, src, owner, ap, emit, dups_reported)
	case .Unevaluated_Items:
		return true if !is_arr else eval_unevaluated_items(h, src, owner, ap, emit)
	}
	return true
}

@(private = "file")
BEST_MATCH_MAX_ARMS :: 64

@(private = "file")
Branch_Score :: struct {
	root_kind_fail: bool,
	err_count:      int,
	const_fails:    int,
	max_rel_depth:  int,
	sum_rel_depth:  int,
}

@(private = "file")
score_branch_entries :: proc "contextless" (entries: []Check_Error, base_depth: int) -> Branch_Score {
	if len(entries) == 0 {
		return {root_kind_fail = true, err_count = max(int)}
	}
	sc := Branch_Score{err_count = len(entries)}
	for e in entries {
		rel := len(e.path) - base_depth
		if rel < 0 { rel = 0 }
		if rel == 0 && (e.kind == .Wrong_Kind || e.kind == .Not_Allowed) {
			sc.root_kind_fail = true
		}
		if e.kind == .Not_A_Member && e.keyword == "const" {
			sc.const_fails += 1
		}
		if rel > sc.max_rel_depth { sc.max_rel_depth = rel }
		sc.sum_rel_depth += rel
	}
	return sc
}

@(private = "file")
branch_score_better :: proc "contextless" (cand, best: Branch_Score) -> bool {
	if cand.root_kind_fail != best.root_kind_fail { return !cand.root_kind_fail }
	if cand.err_count != best.err_count { return cand.err_count < best.err_count }
	if cand.const_fails != best.const_fails { return cand.const_fails < best.const_fails }
	if cand.max_rel_depth != best.max_rel_depth { return cand.max_rel_depth > best.max_rel_depth }
	return cand.sum_rel_depth > best.sum_rel_depth
}

@(private = "file")
format_branch_label :: proc(buf: []u8, idx: int) -> string {
	if idx < 0 { return "" }
	n := copy(buf, "branch ")
	num := strconv.write_int(buf[n:], i64(idx), 10)
	return string(buf[:n + len(num)])
}

@(private = "file", cold)
emit_best_match :: proc(
	h: ^Checker,
	arms: []i32,
	at: u64,
	kw: string,
	owner: ^Record,
	ctx: $C,
	$run_arm: proc(h: ^Checker, ctx: C, rec: i32, owner: ^Record),
) {
	if h.sink == nil || h.fatal != .None { return }
	base_depth := current_instance_depth(h, owner)

	sink_a := Sink{allocator = h.scratch}
	sink_b := Sink{allocator = h.scratch}
	sink_a.entries.allocator = h.scratch
	sink_b.entries.allocator = h.scratch
	mem.dynamic_arena_init(&sink_a.arena, h.scratch, h.scratch, block_size = 512)
	mem.dynamic_arena_init(&sink_b.arena, h.scratch, h.scratch, block_size = 512)
	sink_a.arena_ready = true
	sink_b.arena_ready = true
	defer {
		sink_destroy(&sink_a)
		sink_destroy(&sink_b)
	}
	best, cand := &sink_a, &sink_b
	best_idx := -1
	best_score: Branch_Score

	saved_sink, saved_buf, saved_fo, saved_mode := h.sink, h.buffering_choice, h.choice_sink_fo, h.choice_mode
	for rec, arm_idx in arms {
		if !charge_step_one(h) { return }
		sink_clear(cand)
		// Score candidate arms in scratch without permanently draining `h.mem_budget`, and disable
		// recursive `best_match` so nested `anyOf`/`oneOf` layers cannot amplify exponentially.
		h.sink, h.buffering_choice, h.choice_sink_fo, h.choice_mode = cand, true, -1, .Default
		run_arm(h, ctx, rec, owner)
		h.sink, h.buffering_choice, h.choice_sink_fo, h.choice_mode = saved_sink, saved_buf, saved_fo, saved_mode
		if cand.oom && h.fatal == .None { h.fatal = .No_Memory }
		if h.fatal != .None { return }
		sc := score_branch_entries(cand.entries[:], base_depth)
		if best_idx < 0 || branch_score_better(sc, best_score) {
			best_idx = arm_idx
			best_score = sc
			best, cand = cand, best
		}
	}
	lbl_buf: [32]u8 = ---
	exp := format_branch_label(lbl_buf[:], best_idx)
	emit_or_first(h, .No_Arm, at, kw, exp, owner)
	if h.fatal != .None || best_idx < 0 { return }
	for e in best.entries {
		emit_check_error_steps(h, h.sink, e.kind, e.at - h.at_bias, e.keyword, e.expected, e.path, e.keyword_path, h.buffering_choice)
		if h.fatal != .None { return }
	}
}

@(private)
object_has_key :: proc(h: ^Checker, doc: ^tape.Document, node: tape.Node_Index, want: string) -> bool {
	_, p := tape.member(tape.Reader{doc = doc}, node, want, h.dups)
	return p == .Found
}

@(private = "file")
check_unique_items :: #force_no_inline proc(h: ^Checker, src: $S, owner: ^Record, at: u64) -> bool #no_bounds_check {
	IS_DOC :: S == rules.Node_Ref
	when IS_DOC {
		doc, node := src.doc, src.node
		r := tape.Reader{doc = doc}
		// Stack-backed fast path for <= 32 plain unescaped strings.
		if h.budget.steps == 0 && doc.format != nil && .Binary not_in doc.format.caps {
			it0, p0, cerr0 := tape.children(r, node, h.scratch)
			if cerr0 != nil {
				h.fatal = .No_Memory
				return false
			}
			if p0 != .Found {
				tape.destroy_children(&it0)
				return true
			}
			slots: [64]u8
			items: [32]string = ---
			n := 0
			fast_ok := true
			for {
				_, ch, cp := tape.next_child(r, &it0)
				if cp != .Found { break }
				tok := doc.nodes[ch]
				if tok.kind != .String || (tok.spelling & tape.SPELLING_DECODE != 0) || n >= 32 {
					fast_ok = false
					break
				}
				s := string(doc.src[tok.lo:][:tok.n])
				hv := member_hash(s) & 63
				for {
					slot := slots[hv]
					if slot == 0 {
						slots[hv] = u8(n + 1)
						items[n] = s
						n += 1
						break
					}
					if items[slot - 1] == s {
						tape.destroy_children(&it0)
						emit_or_first(h, .Not_Unique, at, "uniqueItems", "", owner)
						return false
					}
					hv = (hv + 1) & 63
				}
			}
			tape.destroy_children(&it0)
			if fast_ok { return true }
		}
		cnt, _, lerr := tape.length(r, node, h.scratch)
		if lerr != nil {
			h.fatal = .No_Memory
			return false
		}
	} else {
		cnt := len(src)
	}
	if cnt <= 1 { return true }
	// `heads` maps a value hash to the newest item with it, and each item links to the previous one with the same hash.
	Item :: struct { node: tape.Node_Index, prev: int } when IS_DOC else int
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
	when IS_DOC {
		it, p, cerr := tape.children(r, node, h.scratch)
		if cerr != nil {
			h.fatal = .No_Memory
			return false
		}
		defer tape.destroy_children(&it)
		if p != .Found { return true }
	}
	for n := 0; n < cnt; n += 1 {
		when IS_DOC { ch: tape.Node_Index }
		val: rules.Value
		when IS_DOC {
			cp: tape.Presence
			_, ch, cp = tape.next_child(r, &it)
			if cp != .Found { break }
			val = rules.Node_Ref{doc = doc, node = ch}
		} else {
			val = src[n]
		}
		if !charge_step_one(h) { return false }
		hv, verr := rules.value_hash(val, h.dups, h.scratch)
		if verr != nil {
			h.fatal = .No_Memory
			return false
		}
		head := heads[hv]
		when IS_DOC {
			for i := head; i > 0; i = items[i - 1].prev {
				if !charge_step_one(h) { return false }
				eq, eerr := rules.value_equal(val, rules.Value(rules.Node_Ref{doc = doc, node = items[i - 1].node}), h.dups, h.scratch)
				if eerr != nil {
					h.fatal = .No_Memory
					return false
				}
				if eq {
					emit_or_first(h, .Not_Unique, at, "uniqueItems", "", owner)
					return false
				}
			}
			items[n] = {ch, head}
		} else {
			for i := head; i > 0; i = items[i - 1] {
				if !charge_step_one(h) { return false }
				eq, eerr := rules.value_equal(val, src[i - 1], h.dups, h.scratch)
				if eerr != nil {
					h.fatal = .No_Memory
					return false
				}
				if eq {
					emit_or_first(h, .Not_Unique, at, "uniqueItems", "", owner)
					return false
				}
			}
			items[n] = head
		}
		if _, merr := map_insert(&heads, hv, n + 1); merr != nil {
			h.fatal = .No_Memory
			return false
		}
	}
	return true
}

@(private = "file", cold)
check_key_constraints :: #force_no_inline proc(h: ^Checker, src: $S, keys: []rules.Key_Constraint, owner: ^Record, at: u64, emit: bool) -> bool #no_bounds_check {
	IS_DOC :: S == rules.Node_Ref
	when IS_DOC {
		doc, node := src.doc, src.node
		r := tape.Reader{doc = doc}
		cnt, _, lerr := tape.length(r, node, h.scratch)
		if lerr != nil {
			h.fatal = .No_Memory
			return false
		}
		if cnt <= 1 || len(keys) == 0 { return true }

		elems, eerr := make([]tape.Node_Index, cnt, h.scratch)
		if eerr != nil {
			h.fatal = .No_Memory
			return false
		}
		defer delete(elems, h.scratch)
		it, p, cerr := tape.children(r, node, h.scratch)
		if cerr != nil {
			h.fatal = .No_Memory
			return false
		}
		n_elems := 0
		if p == .Found {
			for n_elems < cnt {
				_, ch, cp := tape.next_child(r, &it)
				if cp != .Found { break }
				elems[n_elems] = ch
				n_elems += 1
			}
		}
		tape.destroy_children(&it)
		if n_elems <= 1 { return true }
	} else {
		elems := src
		n_elems := len(elems)
		if n_elems <= 1 || len(keys) == 0 { return true }
	}

	Entry :: struct {
		row:  int,
		prev: int,
	}
	Val_Slot :: tape.Node_Index when IS_DOC else rules.Value
	slot_value :: #force_inline proc(src: S, slot: Val_Slot) -> rules.Value {
		when IS_DOC { return rules.Node_Ref{doc = src.doc, node = slot} } else { return slot }
	}

	all_ok := true
	for kc in keys {
		klen := len(kc.members)
		if klen == 0 { continue }
		if n_elems > max(int) / klen {
			h.fatal = .Exceeded
			return false
		}
		row_vals, rverr := make([]Val_Slot, n_elems * klen, h.scratch)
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
			when IS_DOC {
				if doc.nodes[row].kind != .Object { continue }
			} else {
				if rules.value_kind(row) != .Object { continue }
			}

			base := row_idx * klen
			found_all := true
			for mname, j in kc.members {
				when IS_DOC {
					val_slot, mp := tape.member(r, row, mname, h.dups)
					if mp != .Found || doc.nodes[val_slot].kind == .Null {
						found_all = false
						break
					}
				} else {
					val_slot, has := lookup_val_member(row, mname, h.dups)
					if !has || rules.value_kind(val_slot) == .Null {
						found_all = false
						break
					}
				}
				row_vals[base + j] = val_slot
			}
			if !found_all { continue }

			hv := u64(0x9E3779B97F4A7C15)
			for j in 0 ..< klen {
				vh, verr := rules.value_hash(slot_value(src, row_vals[base + j]), h.dups, h.scratch)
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
					eq, eq_err := rules.value_equal(slot_value(src, row_vals[base + j]), slot_value(src, row_vals[prev_base + j]), h.dups, h.scratch)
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
				dup_at := at
				when IS_DOC {
					if klen == 1 && doc.nodes[row_vals[base]].lo > 0 {
						dup_at = doc.nodes[row_vals[base]].lo
					} else if doc.nodes[row].lo > 0 {
						dup_at = doc.nodes[row].lo
					}
				}
				detail, detail_owned := format_dup_key_detail(h, src, kc, row_vals[base:base + klen])
				if h.fatal == .None {
					extra := [2]tape.Step{tape.Index(row_idx), tape.Name(kc.members[0] if klen == 1 else "")}
					extra_n := 2 if klen == 1 else 1
					emit_or_first(h, .Not_Unique, dup_at, kw, detail, owner, extra_inst = extra[:extra_n])
				}
				if detail_owned { delete(detail, h.scratch) }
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

@(private = "file", cold)
format_dup_key_detail :: #force_no_inline proc(h: ^Checker, src: $S, kc: rules.Key_Constraint, vals: $V) -> (string, bool) {
	sb := strings.builder_make(h.scratch)
	for mname, j in kc.members {
		if j > 0 {
			if _, err := strings.write_string(&sb, ", "); err != nil {
				strings.builder_destroy(&sb)
				h.fatal = .No_Memory
				return "", false
			}
		}
		if _, err := strings.write_string(&sb, mname); err != nil {
			strings.builder_destroy(&sb)
			h.fatal = .No_Memory
			return "", false
		}
		if _, err := strings.write_byte(&sb, '='); err != nil {
			strings.builder_destroy(&sb)
			h.fatal = .No_Memory
			return "", false
		}
		val_text := ""
		val_owned := false
		nbuf: [64]u8 = ---
		val := rules.Value(rules.Node_Ref{doc = src.doc, node = vals[j]}) when S == rules.Node_Ref else vals[j]
		switch x in val {
		case rules.Null:           val_text = "null"
		case bool:                 val_text = "true" if x else "false"
		case i64:                  val_text = strconv.write_int(nbuf[:], x, 10)
		case u64:                  val_text = strconv.write_uint(nbuf[:], x, 10)
		case f64:                  val_text = strconv.write_float(nbuf[:], x, 'g', -1, 64)
		case rules.Number_Text:    val_text = x.text
		case string:               val_text = x
		case rules.Bytes:          val_text = "<bytes>"
		case []rules.Value:        val_text = "[...]"
		case []rules.Member_Value: val_text = "{...}"
		case rules.Node_Ref:
			tok := x.doc.nodes[x.node]
			#partial switch tok.kind {
			case .True:   val_text = "true"
			case .False:  val_text = "false"
			case .Null:   val_text = "null"
			case .Object: val_text = "{...}"
			case .Array:  val_text = "[...]"
			case:
				t, owned, ok := doc_token_text(x.doc, tok, h.scratch)
				if !ok {
					strings.builder_destroy(&sb)
					h.fatal = .No_Memory
					return "", false
				}
				val_text, val_owned = t, owned
			}
		}
		_, werr := strings.write_string(&sb, val_text)
		if val_owned { delete(val_text, h.scratch) }
		if werr != nil {
			strings.builder_destroy(&sb)
			h.fatal = .No_Memory
			return "", false
		}
	}
	return strings.to_string(sb), true
}
