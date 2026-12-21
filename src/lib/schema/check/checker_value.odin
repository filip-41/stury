// Direct validation of programmatic `rules.Value`s against a compiled `Plan` without serializing through `Token_Tape`.
// Supports every compiled `Plan` feature (scalars, `Bytes`, arrays, objects, `Node_Ref`, `Apply` combinators,
// `Key_Constraint`, `unevaluated*`, budgets, and `Sink` error reporting) with parity against `check_document`.
// Root `Node_Ref` values delegate directly to `check_document_node`.
package check

import "base:runtime"
import "core:math"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// Validates `v` directly against `plan` without serializing `v` to a `tape.Document`.
@(require_results)
check_value :: proc(
	v: rules.Value,
	plan: ^Plan,
	opts := Options{},
	sink: ^Sink = nil,
	allocator := context.allocator,
) -> Result {
	if plan == nil || len(plan.records) == 0 {
		return {valid = false, err = {kind = .Bad_Option, keyword = "plan"}}
	}

	if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil && uint(ref.node) < uint(len(ref.doc.nodes)) {
		return check_document_node(ref.doc, ref.node, plan, opts, sink, allocator)
	}

	t_opts := tape.Options{budget = opts.budget, scratch = opts.scratch}
	rb: hook.Read_Budget = ---
	scratch, mem_b := init_check_scratch(&rb, t_opts, allocator)

	h: Checker = ---
	memo: hook.Expected_Memo = ---
	ctx := context
	_ = checker_start(&h, plan, nil, nil, opts, sink, &memo, allocator, scratch, mem_b, &ctx)
	from := len(sink.entries) if sink != nil else 0
	defer checker_cleanup(&h)

	ok := eval_value_record(&h, 0, v, 0)
	if !ok && !h.failed { h.failed = true }
	if len(plan.sql_checks) > 0 && h.fatal == .None && (sink != nil || !h.failed) {
		sql_check_value(&h, v)
	}
	if sink != nil { order_entries(sink, from) }
	return finish_result(&h, nil, is_mem_refused(opts.budget.memory, &rb), allocator)
}

@(private = "file")
value_charge_node :: #force_inline proc "contextless" (h: ^Checker) -> bool {
	if h.budget.nodes == 0 { return true }
	h.nodes_seen += 1
	if h.nodes_seen > u64(h.budget.nodes) {
		h.fatal = .Exceeded
		return false
	}
	return true
}

@(private)
subcheck_value :: proc(
	h: ^Checker,
	v: rules.Value,
	rec_idx: i32,
	extra_path: []tape.Step,
	owner: ^Record,
	quiet: bool,
	depth: int,
) -> bool {
	sub_quiet := quiet || h.quiet
	// Fast quiet probe avoids initializing a nested `Checker` frame on the stack.
	if sub_quiet {
		if depth_exceeded(h, depth >= MAX_SUB_LEVEL * 4) { return false }
		saved_q, saved_sink, saved_failed := h.quiet, h.sink, h.failed
		h.quiet, h.sink, h.failed = true, nil, false
		ok := eval_value_record(h, rec_idx, v, depth)
		h.quiet, h.sink, h.failed = saved_q, saved_sink, saved_failed
		return ok && h.fatal == .None
	}
	// Fast in-place subcheck when no nested path/schema-site scoping is required.
	if len(extra_path) == 0 && ((h.sink == nil && h.first_recorded) || owner == nil || len(h.plan.uses[owner.meta].site) == 0) {
		if depth_exceeded(h, depth >= MAX_SUB_LEVEL * 4) { return false }
		saved_failed := h.failed
		h.failed = false
		ok := eval_value_record(h, rec_idx, v, depth)
		h.failed = saved_failed || !ok
		return ok && h.fatal == .None
	}
	if depth_exceeded(h, h.sub_level >= MAX_SUB_LEVEL) { return false }
	sub: Checker = ---
	ctx := context
	sub_checker_begin(h, &sub, nil, nil, nil, h.sink, h.expected, &ctx, false, true, owner, nil, extra_path, h.sp + h.nest_depth + 1, 0)
	sub.tracker_dups.skip_val_dups = h.tracker_dups.skip_val_dups
	defer sub_checker_end(h, &sub, true, false)
	ok := eval_value_record(&sub, rec_idx, v, 0)
	return ok && sub.fatal == .None
}

@(private = "file")
eval_value_record :: proc(h: ^Checker, start_rec: i32, v: rules.Value, depth: int) -> bool {
	if h.fatal != .None || !charge_step_one(h) { return false }
	max_d := int(h.budget.depth) if h.budget.depth > 0 else int(tape.DEFAULT_DEPTH)
	if depth_exceeded(h, depth > max_d) { return false }

	// Delegate borrowed tape `Node_Ref`s directly to the document checker.
	if ref, is_ref := v.(rules.Node_Ref); is_ref {
		if ref.doc != nil && uint(ref.node) < uint(len(ref.doc.nodes)) {
			return subcheck_node(h, ref.doc, ref.node, start_rec, nil, &h.plan.records[start_rec], quiet = h.quiet)
		}
		return eval_value_record(h, start_rec, rules.Null{}, depth)
	}

	vk := rules.value_kind(v)
	rec_idx := start_rec
	// Follow verdict-only and disjoint-kind arm redirects when not collecting full error entries.
	if h.sink == nil || h.quiet {
		r_init := &h.plan.records[rec_idx]
		if .Held in r_init.flags {
			tk: tape.Kind = .Object if vk == .Object else (.Array if vk == .Array else .Null)
			r_red, dmiss := redirect_held(h.plan, r_init, tk, true)
			if dmiss {
				u_red := &h.plan.uses[r_red.meta]
				kw := "oneOf" if (len(u_red.applies) > 0 && u_red.applies[0].kind == .One) else "anyOf"
				alt_site := u_red.site if r_red.meta != r_init.meta else nil
				record_first_failure(h, .No_Arm, 0, kw, "", r_init, alt_site = alt_site)
				return false
			}
			if r_red != r_init {
				r_red_idx := i32((uintptr(r_red) - uintptr(&h.plan.records[0])) / size_of(Record))
				if h.quiet || h.first_recorded || len(h.plan.uses[r_init.meta].site) == 0 {
					rec_idx = r_red_idx
				} else if .Held not_in r_red.flags {
					return subcheck_value(h, v, r_red_idx, nil, r_init, quiet = false, depth = depth + 1)
				}
			}
		}
	}

	r := &h.plan.records[rec_idx]
	if .Held in r.flags {
		return eval_value_held(h, r, v, depth)
	}

	if !value_charge_node(h) { return false }

	if vk != .Array && vk != .Object {
		if r.rule_set == 0 { return true }
		l := &h.plan.leaves[r.rule_set - 1]
		fails := eval_value_scalar_leaf(h, l, v)
		if h.fatal != .None { return false }
		if fails == {} { return true }
		emit_leaf_failures(h, l, fails, 0, r, false)
		return false
	}

	if vk == .Array {
		return eval_value_array(h, r, v.([]rules.Value), depth)
	}
	return eval_value_object(h, r, v.([]rules.Member_Value), depth)
}

@(private = "file")
eval_value_number_text :: proc(h: ^Checker, l: ^rules.Leaf, raw: string, want_num, want_int: bool) -> (fails: rules.Failures) {
	if !want_num && !want_int { fails += {.Wrong_Kind} }
	num_buf: [64]u8 = ---
	txt, owned := raw, false
	if !spell.valid_decimal_text(txt) {
		nt, nown, nst := spell.normalize_decimal_text(txt, num_buf[:], h.scratch)
		if nst != .Ok {
			if nst == .Out_Of_Memory { h.fatal = .No_Memory; return {} }
			if !want_num && !want_int {
				if .Has_Enum in l.flags { fails += {.Not_A_Member} }
				return fails
			}
			return judge_non_finite(l, false, false, want_num)
		}
		txt, owned = nt, nown
	}
	defer if owned { delete(txt, h.scratch) }
	if !want_num && !want_int {
		return fails + judge_number_enum(h, l, txt)
	}
	small, is_int := classify_decimal_text(l, txt)
	return judge_number_text(h, l, txt, small, is_int, want_num)
}

@(private = "file")
eval_value_scalar_leaf :: proc(h: ^Checker, l: ^rules.Leaf, v: rules.Value) -> (fails: rules.Failures) {
	if l.kinds == {} { return {.Not_Allowed} }
	want_num, want_int := .Number in l.kinds, .Integer in l.kinds
	buf: [64]u8 = ---
	switch x in v {
	case nil, rules.Null:
		if .Null not_in l.kinds { fails += {.Wrong_Kind} }
		if .Has_Enum in l.flags && !rules.enum_has(l, .Null, "", h.scratch) { fails += {.Not_A_Member} }
	case bool:
		if .Bool not_in l.kinds { fails += {.Wrong_Kind} }
		if .Has_Enum in l.flags && !rules.enum_has(l, .True if x else .False, "", h.scratch) { fails += {.Not_A_Member} }
	case i64:
		if (want_num || want_int) && .Fast in l.flags {
			if l.minimum.set && (x < l.minimum.int || (x == l.minimum.int && l.minimum.exclusive)) { fails += {.Below_Minimum} }
			if l.maximum.set && (x > l.maximum.int || (x == l.maximum.int && l.maximum.exclusive)) { fails += {.Above_Maximum} }
			return
		}
		txt := strconv.write_int(buf[:], x, 10)
		if !want_num && !want_int { return {.Wrong_Kind} + judge_number_enum(h, l, txt) }
		return judge_number_text(h, l, txt, x, true, want_num)
	case u64:
		small: Maybe(i64)
		if x <= u64(max(i64)) {
			si := i64(x)
			if (want_num || want_int) && .Fast in l.flags {
				if l.minimum.set && (si < l.minimum.int || (si == l.minimum.int && l.minimum.exclusive)) { fails += {.Below_Minimum} }
				if l.maximum.set && (si > l.maximum.int || (si == l.maximum.int && l.maximum.exclusive)) { fails += {.Above_Maximum} }
				return
			}
			small = si
		}
		txt := strconv.write_uint(buf[:], x, 10)
		if !want_num && !want_int { return {.Wrong_Kind} + judge_number_enum(h, l, txt) }
		return judge_number_text(h, l, txt, small, true, want_num)
	case f64:
		if math.is_nan(x) || math.is_inf(x, 0) {
			if !want_num && !want_int {
				fails += {.Wrong_Kind}
				if .Has_Enum in l.flags { fails += {.Not_A_Member} }
				return
			}
			return judge_non_finite(l, math.is_inf(x, 1), math.is_inf(x, -1), want_num)
		}
		txt := strconv.write_float(buf[:], x, 'g', -1, 64, {})
		if !want_num && !want_int { return {.Wrong_Kind} + judge_number_enum(h, l, txt) }
		is_int := .Integer_Spelled not_in l.flags && spell.decimal_integral(spell.decimal_parse(txt))
		return judge_number_text(h, l, txt, nil, is_int, want_num)
	case rules.Number_Text:
		return eval_value_number_text(h, l, x.text, want_num, want_int)
	case string:
		return key_fails_leaf(h, l, x)
	case rules.Bytes:
		if .Bytes not_in l.kinds {
			fails += {.Wrong_Kind}
		} else {
			fails += rules.judge_bytes(l, ([]u8)(x))
		}
		if .Has_Enum in l.flags && !rules.enum_has(l, .Bytes, string(([]u8)(x)), h.scratch) { fails += {.Not_A_Member} }
	case []rules.Value, []rules.Member_Value, rules.Node_Ref:
	}
	return
}

@(private = "file")
judge_value_container :: proc(h: ^Checker, owner: ^Record, kind: rules.Kind, members: bool, emit: bool) -> (ok: bool, stop: bool) {
	if owner.rule_set == 0 { return true, false }
	l := &h.plan.leaves[owner.rule_set - 1]
	fails := rules.judge_container(l, kind)
	if fails != {} {
		emit_leaf_failures(h, l, fails, 0, owner, members)
		if !emit { return false, true }
		return false, kind not_in l.kinds
	}
	return true, kind not_in l.kinds
}

@(private = "file")
eval_value_array :: proc(h: ^Checker, owner: ^Record, elems: []rules.Value, depth: int) -> bool {
	emit := h.sink != nil && !h.quiet
	ok, stop := judge_value_container(h, owner, .Array, false, emit)
	if stop { return ok }

	if owner.rule_set != 0 {
		l := &h.plan.leaves[owner.rule_set - 1]
		cfails := rules.judge_count(u64(len(elems)), l.min_items, l.max_items)
		if cfails != {} {
			emit_leaf_failures(h, l, cfails, 0, owner, false)
			ok = false
			if !emit { return false }
		}
	}

	u := &h.plan.uses[owner.meta]
	if u.items == 0 || u.items == h.plan.nothing || len(elems) == 0 {
		return ok
	}

	fr := frame_push_slot(h)
	if fr == nil { return false }
	fr^ = {owner = owner}
	defer h.sp -= 1

	cur_rec := u.items - 1
	for elem, idx in elems {
		if h.fatal != .None { return false }
		h.frames[h.sp - 1].count = u64(idx + 1)
		saved_skip := h.tracker_dups.skip_val_dups
		h.tracker_dups.skip_val_dups = false
		elem_ok := eval_value_record(h, cur_rec, elem, depth + 1)
		h.tracker_dups.skip_val_dups = saved_skip
		if !elem_ok {
			ok = false
			if !emit || h.fatal != .None { return false }
		}
		if .Step in h.plan.records[cur_rec].flags {
			cur_rec += 1
		}
	}
	return ok
}

@(private = "file")
Val_Member :: struct {
	key:   string,
	val:   rules.Value,
	group: [dynamic]rules.Value,
}

@(private = "file")
free_val_members :: proc(list: []Val_Member, scratch: runtime.Allocator) {
	for &m in list {
		if cap(m.group) > 0 { delete(m.group) }
	}
	delete(list, scratch)
}

@(private = "file")
resolve_val_members :: proc(h: ^Checker, raw: []rules.Member_Value, owner: ^Record, emit: bool, report_dups := true) -> (list: []Val_Member, use_raw: bool, dup_failed: bool, ok: bool) {
	if len(raw) <= 1 { return nil, true, false, true }

	policy := h.dups
	if len(raw) <= 24 {
		first_dup := -1
		outer: for i in 0 ..< len(raw) {
			ki := raw[i].key
			for j in i + 1 ..< len(raw) {
				if len(ki) == len(raw[j].key) && ki == raw[j].key {
					first_dup = j
					break outer
				}
			}
		}
		if first_dup < 0 { return nil, true, false, true }
		if policy == .Refuse {
			if !report_dups { return nil, true, true, true }
			for i in first_dup ..< len(raw) {
				ki := raw[i].key
				dup := i == first_dup
				if !dup {
					for j in 0 ..< i {
						if len(ki) == len(raw[j].key) && ki == raw[j].key { dup = true; break }
					}
				}
				if dup {
					emit_or_first(h, .Duplicate_Key, 0, "duplicateKey", ki, owner)
					dup_failed = true
					if !emit { return nil, true, true, true }
				}
			}
			return nil, true, dup_failed, true
		}
	}

	if policy == .Refuse {
		seen, merr := make(map[string]struct{}, len(raw), h.scratch)
		if merr != nil {
			h.fatal = .No_Memory
			return nil, false, false, false
		}
		defer delete(seen)
		for m in raw {
			if m.key in seen {
				if !report_dups { return nil, true, true, true }
				emit_or_first(h, .Duplicate_Key, 0, "duplicateKey", m.key, owner)
				dup_failed = true
				if !emit { return nil, true, true, true }
			} else if _, ierr := map_insert(&seen, m.key, struct{}{}); ierr != nil {
				h.fatal = .No_Memory
				return nil, false, false, false
			}
		}
		return nil, true, dup_failed, true
	}

	eff := tape.Duplicates.Last if policy == .Default || policy == .All else policy
	idx_map, imerr := make(map[string]int, len(raw), h.scratch)
	if imerr != nil {
		h.fatal = .No_Memory
		return nil, false, false, false
	}
	defer delete(idx_map)

	out: [dynamic]Val_Member
	has_out := false
	for m, i in raw {
		if at, exists := idx_map[m.key]; exists {
			if !has_out {
				oerr: runtime.Allocator_Error
				out, oerr = make([dynamic]Val_Member, 0, len(raw), h.scratch)
				if oerr != nil {
					h.fatal = .No_Memory
					return nil, false, false, false
				}
				has_out = true
				for prev in raw[:i] {
					if _, aerr := append(&out, Val_Member{key = prev.key, val = prev.value}); aerr != nil {
						free_val_members(out[:], h.scratch)
						h.fatal = .No_Memory
						return nil, false, false, false
					}
				}
			}
			#partial switch eff {
			case .Last:
				out[at].val = m.value
			case .First:
			case .Group:
				if len(out[at].group) == 0 {
					g, gerr := make([dynamic]rules.Value, 0, 2, h.scratch)
					if gerr != nil {
						free_val_members(out[:], h.scratch)
						h.fatal = .No_Memory
						return nil, false, false, false
					}
					out[at].group = g
					if _, aerr := append(&out[at].group, out[at].val); aerr != nil {
						free_val_members(out[:], h.scratch)
						h.fatal = .No_Memory
						return nil, false, false, false
					}
				}
				if _, aerr := append(&out[at].group, m.value); aerr != nil {
					free_val_members(out[:], h.scratch)
					h.fatal = .No_Memory
					return nil, false, false, false
				}
				out[at].val = out[at].group[:]
			}
		} else {
			if _, ierr := map_insert(&idx_map, m.key, len(out) if has_out else i); ierr != nil {
				if has_out { free_val_members(out[:], h.scratch) }
				h.fatal = .No_Memory
				return nil, false, false, false
			}
			if has_out {
				if _, aerr := append(&out, Val_Member{key = m.key, val = m.value}); aerr != nil {
					free_val_members(out[:], h.scratch)
					h.fatal = .No_Memory
					return nil, false, false, false
				}
			}
		}
	}
	if !has_out { return nil, true, false, true }
	return out[:], false, false, true
}

@(private)
Value_Target :: struct {
	v:     rules.Value,
	depth: int,
}

@(private)
eval_value_held :: proc(h: ^Checker, owner: ^Record, v: rules.Value, depth: int) -> bool {
	u := &h.plan.uses[owner.meta]
	all_ok := true
	emit := h.sink != nil && !h.quiet
	dups_reported := h.tracker_dups.skip_val_dups
	target := Value_Target{v, depth}
	for &ap in u.applies {
		if h.fatal != .None { return false }
		if !eval_apply(h, target, owner, &ap, 0, emit, &dups_reported) {
			all_ok = false
			if !emit { return false }
		}
	}
	return all_ok
}

@(private)
val_object_has_key :: proc "contextless" (members: []rules.Member_Value, want: string) -> bool {
	for m in members {
		if m.key == want { return true }
	}
	return false
}

@(private)
for_val_members :: #force_inline proc(
	h: ^Checker, src: Value_Target, owner: ^Record, ap: ^Apply, emit: bool, dups_reported: ^bool, extra: $E,
	$visit: proc(h: ^Checker, src: Value_Target, owner: ^Record, ap: ^Apply, emit: bool, extra: E, key_str: string, val: rules.Value) -> (ok, stop: bool),
) -> bool {
	raw := src.v.([]rules.Member_Value)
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
		res, stop := visit(h, src, owner, ap, emit, extra, key_str, val)
		if !res { ok = false }
		if stop { return false }
	}
	return ok
}

@(private = "file")
eval_value_object :: proc(h: ^Checker, owner: ^Record, raw_members: []rules.Member_Value, depth: int) -> bool {
	emit := h.sink != nil && !h.quiet
	ok, stop := judge_value_container(h, owner, .Object, true, emit)
	if stop { return ok }

	resolved, use_raw, dup_failed, rok := resolve_val_members(h, raw_members, owner, emit, report_dups = !h.tracker_dups.skip_val_dups)
	if !rok { return false }
	defer if !use_raw { free_val_members(resolved, h.scratch) }
	if dup_failed {
		ok = false
		if !emit { return false }
	}

	count := len(raw_members) if use_raw else len(resolved)
	if owner.rule_set != 0 {
		l := &h.plan.leaves[owner.rule_set - 1]
		cfails := rules.judge_count(u64(count), l.min_members, l.max_members)
		if cfails != {} {
			emit_leaf_failures(h, l, cfails, 0, owner, true)
			ok = false
			if !emit { return false }
		}
	}

	m := &h.plan.meta[owner.meta]
	u := &h.plan.uses[owner.meta]

	if .Trivial_Object in owner.fast_flags {
		return ok
	}

	fr := frame_push_slot(h)
	if fr == nil { return false }
	fr^ = {owner = owner, flags = {.Is_Object}}
	frame_idx := h.sp - 1
	defer {
		if len(h.frames[frame_idx].seen_wide) > 0 {
			delete(h.frames[frame_idx].seen_wide, h.scratch)
			h.frames[frame_idx].seen_wide = nil
		}
		h.sp -= 1
	}

	keys_leaf := &h.plan.leaves[u.keys - 1] if u.keys > 0 else nil
	for i in 0 ..< count {
		if h.fatal != .None { return false }
		k := raw_members[i].key if use_raw else resolved[i].key
		val := raw_members[i].value if use_raw else resolved[i].val

		if keys_leaf != nil {
			h.frames[frame_idx].flags += {.Has_Key}
			h.frames[frame_idx].key_name = k
			if !string_passes_leaf(h, keys_leaf, k, 0, owner, u.keys_site) {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}

		midx := member_find(h.plan, m, k) if m.members > 0 else i32(-1)
		target_rec := i32(-1)
		if midx >= 0 {
			_, sok := frame_mark_seen(h, &h.frames[frame_idx], midx)
			if !sok { return false }
			target_rec = m.block + midx
		} else {
			matched_pat := false
			if u.pattern > 0 && u.regex != nil {
				found, search_ok := run_regex_search(h, u.regex, k)
				if !search_ok { return false }
				if found {
					matched_pat = true
					target_rec = u.pattern - 1
				}
			}
			if !matched_pat {
				if u.add_false {
					h.frames[frame_idx].flags += {.Has_Key}
					h.frames[frame_idx].key_name = k
					add_rec := &h.plan.records[u.additional - 1]
					emit_or_first(h, .Not_Allowed, 0, "false", "", add_rec)
					ok = false
					if !emit { return false }
					continue
				} else if u.additional > 0 {
					target_rec = u.additional - 1
				}
			}
		}

		if target_rec >= 0 {
			h.frames[frame_idx].flags += {.Has_Key}
			h.frames[frame_idx].key_name = k
			saved_skip := h.tracker_dups.skip_val_dups
			h.tracker_dups.skip_val_dups = false
			val_ok := eval_value_record(h, target_rec, val, depth + 1)
			h.tracker_dups.skip_val_dups = saved_skip
			if !val_ok {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}
	}

	h.frames[frame_idx].flags -= {.Has_Key}
	h.frames[frame_idx].key_name = ""

	// Check missing required members and `dependentRequired` / `dependencies`.
	if .Required in owner.flags {
		failed, rstop := check_object_required(h, &h.frames[frame_idx], owner, owner, 0, nil, true, !emit)
		if failed { ok = false }
		if rstop { return false }
	}
	return ok
}
