// Direct validation of programmatic `rules.Value`s against a compiled `Plan` without serializing through `Token_Tape`.
// Supports every compiled `Plan` feature (scalars, `Bytes`, arrays, objects, `Node_Ref`, `Apply` combinators,
// `Key_Constraint`, `unevaluated*`, budgets, and `Sink` error reporting) with parity against `check_document`.
package check

import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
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

	t_opts := tape.Options{budget = opts.budget, scratch = opts.scratch}
	rb: hook.Read_Budget = ---
	local_mb: hook.Memory_Budget = ---
	scratch, mem_b := init_check_scratch(&rb, &local_mb, t_opts, allocator)

	h: Checker = ---
	memo: hook.Expected_Memo = ---
	ctx := context
	root_src: []u8
	root_fmt: ^tape.Format
	root_ext: ^tape.Doc_Ext
	if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil {
		root_src, root_fmt, root_ext = ref.doc.src, ref.doc.format, ref.doc.ext
	}
	_ = checker_start(&h, plan, root_src, root_fmt, opts, sink, &memo, allocator, scratch, mem_b, &ctx)
	h.xml_ext = root_ext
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
				kw := u_red.applies[0].keyword if len(u_red.applies) > 0 else "anyOf"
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
eval_value_scalar_leaf :: proc(h: ^Checker, l: ^rules.Leaf, v: rules.Value) -> (fails: rules.Failures) {
	if l.kinds == {} { return {.Not_Allowed} }
	switch x in v {
	case nil, rules.Null:
		if .Null not_in l.kinds { fails += {.Wrong_Kind} }
		if .Has_Enum in l.flags && !rules.enum_has(l, .Null, "", h.scratch) { fails += {.Not_A_Member} }
	case bool:
		if .Bool not_in l.kinds { fails += {.Wrong_Kind} }
		if .Has_Enum in l.flags && !rules.enum_has(l, .True if x else .False, "", h.scratch) { fails += {.Not_A_Member} }
	case i64:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
			if .Has_Enum in l.flags {
				buf: [32]u8 = ---
				txt := strconv.write_int(buf[:], x, 10)
				if !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
			}
			return
		}
		if .Fast in l.flags {
			if l.minimum.set && (x < l.minimum.int || (x == l.minimum.int && l.minimum.exclusive)) { fails += {.Below_Minimum} }
			if l.maximum.set && (x > l.maximum.int || (x == l.maximum.int && l.maximum.exclusive)) { fails += {.Above_Maximum} }
			return
		}
		buf: [32]u8 = ---
		txt := strconv.write_int(buf[:], x, 10)
		fails += rules.judge_number(l, txt, x)
		if .Has_Enum in l.flags && !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
	case u64:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
			if .Has_Enum in l.flags {
				buf: [32]u8 = ---
				txt := strconv.write_uint(buf[:], x, 10)
				if !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
			}
			return
		}
		small: Maybe(i64)
		if x <= u64(max(i64)) { small = i64(x) }
		buf: [32]u8 = ---
		txt := strconv.write_uint(buf[:], x, 10)
		fails += rules.judge_number(l, txt, small)
		if .Has_Enum in l.flags && !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
	case f64:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
			if .Has_Enum in l.flags {
				if math.is_nan(x) || math.is_inf(x, 0) {
					fails += {.Not_A_Member}
				} else {
					buf: [64]u8 = ---
					txt := strconv.write_float(buf[:], x, 'g', -1, 64, {})
					if !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
				}
			}
			return
		}
		if math.is_nan(x) || math.is_inf(x, 0) {
			if !want_num { fails += {.Wrong_Kind} }
			if l.minimum.set && !math.is_inf(x, 1) { fails += {.Below_Minimum} }
			if l.maximum.set && !math.is_inf(x, -1) { fails += {.Above_Maximum} }
			if l.multiple_of.set { fails += {.Not_Multiple} }
			if .Has_Enum in l.flags { fails += {.Not_A_Member} }
			return
		}
		buf: [64]u8 = ---
		txt := strconv.write_float(buf[:], x, 'g', -1, 64, {})
		is_int := .Integer_Spelled not_in l.flags && rules.integral(rules.decimal_of(txt))
		if !want_num && !is_int { fails += {.Wrong_Kind} }
		fails += rules.judge_number(l, txt, nil)
		if .Has_Enum in l.flags && !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
	case rules.Number_Text:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
			if .Has_Enum in l.flags {
				num_buf: [64]u8 = ---
				txt, owned := x.text, false
				if !rules.valid_decimal_text(txt) {
					nt, nown, nst := rules.normalize_decimal_text(txt, num_buf[:], h.scratch)
					if nst != .Ok {
						if nst == .Out_Of_Memory { h.fatal = .No_Memory; return }
						fails += {.Not_A_Member}
						return
					}
					txt, owned = nt, nown
				}
				defer if owned { delete(txt, h.scratch) }
				if !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
			}
			return
		}
		num_buf: [64]u8 = ---
		txt, owned := x.text, false
		if !rules.valid_decimal_text(txt) {
			nt, nown, nst := rules.normalize_decimal_text(txt, num_buf[:], h.scratch)
			if nst != .Ok {
				if nst == .Out_Of_Memory { h.fatal = .No_Memory; return }
				if !want_num { fails += {.Wrong_Kind} }
				if l.minimum.set { fails += {.Below_Minimum} }
				if l.maximum.set { fails += {.Above_Maximum} }
				if l.multiple_of.set { fails += {.Not_Multiple} }
				if .Has_Enum in l.flags { fails += {.Not_A_Member} }
				return
			}
			txt, owned = nt, nown
		}
		defer if owned { delete(txt, h.scratch) }
		small: Maybe(i64)
		is_int := false
		if len(txt) > 0 && !strings.contains_any(txt, ".eE") {
			is_int = true
			if num, ok := spell.number_strict(transmute([]u8)txt, 0, u64(len(txt))); ok {
				if num.kind == .Int {
					small = i64(num.bits)
				} else if num.kind == .Uint && num.bits <= u64(max(i64)) {
					small = i64(num.bits)
				}
			}
		} else {
			is_int = .Integer_Spelled not_in l.flags && rules.integral(rules.decimal_of(txt))
		}
		if !want_num && !is_int { fails += {.Wrong_Kind} }
		fails += rules.judge_number(l, txt, small)
		if .Has_Enum in l.flags && !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
	case string:
		if .String not_in l.kinds {
			fails += {.Wrong_Kind}
		} else {
			sf, sok := run_judge_string(h, l, x)
			if !sok { return }
			fails += sf
		}
		if .Has_Enum in l.flags && !rules.enum_has(l, .String, x, h.scratch) { fails += {.Not_A_Member} }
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
eval_value_array :: proc(h: ^Checker, owner: ^Record, elems: []rules.Value, depth: int) -> bool {
	emit := h.sink != nil && !h.quiet
	ok := true

	if owner.rule_set != 0 {
		l := &h.plan.leaves[owner.rule_set - 1]
		fails := rules.judge_container(l, .Array)
		if fails != {} {
			emit_leaf_failures(h, l, fails, 0, owner, false)
			ok = false
			if !emit { return false }
		}
		if .Array in l.kinds {
			cfails := rules.judge_count(u64(len(elems)), l.min_items, l.max_items)
			if cfails != {} {
				emit_leaf_failures(h, l, cfails, 0, owner, false)
				ok = false
				if !emit { return false }
			}
		}
	}

	u := &h.plan.uses[owner.meta]
	if u.items == 0 || u.items == h.plan.nothing || len(elems) == 0 {
		return ok
	}

	// Only evaluate items if this record actually accepts arrays (matches `check_document`).
	if owner.rule_set != 0 && .Array not_in h.plan.leaves[owner.rule_set - 1].kinds {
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
		if !eval_value_record(h, cur_rec, elem, depth + 1) {
			ok = false
			if !emit || h.fatal != .None { return false }
		}
		if .Step in h.plan.records[cur_rec].flags {
			cur_rec += 1
		}
	}
	return ok
}

@(private)
Val_Member :: struct {
	key:   string,
	val:   rules.Value,
	group: [dynamic]rules.Value,
}

@(private)
free_val_members :: proc(list: []Val_Member, scratch: runtime.Allocator) {
	for &m in list {
		if cap(m.group) > 0 { delete(m.group) }
	}
	delete(list, scratch)
}

@(private)
resolve_val_members :: proc(h: ^Checker, raw: []rules.Member_Value, owner: ^Record, emit: bool, report_dups := true) -> (list: []Val_Member, use_raw: bool, dup_failed: bool, ok: bool) {
	if len(raw) <= 1 { return nil, true, false, true }

	// Fast check for duplicate keys: length-guarded linear scan for small objects, map for larger objects.
	has_dup := false
	if len(raw) <= 24 {
		outer: for i in 0 ..< len(raw) {
			ki := raw[i].key
			for j in i + 1 ..< len(raw) {
				if len(ki) == len(raw[j].key) && ki == raw[j].key {
					has_dup = true
					break outer
				}
			}
		}
	} else {
		seen_k, merr := make(map[string]struct{}, len(raw), h.scratch)
		if merr != nil {
			h.fatal = .No_Memory
			return nil, false, false, false
		}
		defer delete(seen_k)
		for m in raw {
			if m.key in seen_k {
				has_dup = true
				break
			}
			if _, ierr := map_insert(&seen_k, m.key, struct{}{}); ierr != nil {
				h.fatal = .No_Memory
				return nil, false, false, false
			}
		}
	}
	if !has_dup { return nil, true, false, true }

	policy := h.dups
	if policy == .Refuse {
		if !report_dups { return nil, true, true, true }
		seen_r, merr := make(map[string]struct{}, len(raw), h.scratch)
		if merr != nil {
			h.fatal = .No_Memory
			return nil, false, false, false
		}
		defer delete(seen_r)
		for m in raw {
			if m.key in seen_r {
				emit_or_first(h, .Duplicate_Key, 0, "duplicateKey", m.key, owner)
				dup_failed = true
				if !emit { return nil, true, true, true }
			} else if _, ierr := map_insert(&seen_r, m.key, struct{}{}); ierr != nil {
				h.fatal = .No_Memory
				return nil, false, false, false
			}
		}
		return nil, true, dup_failed, true
	}

	eff := tape.Duplicates.Last if policy == .Default || policy == .All else policy
	out, oerr := make([dynamic]Val_Member, 0, len(raw), h.scratch)
	if oerr != nil {
		h.fatal = .No_Memory
		return nil, false, false, false
	}
	idx_map, imerr := make(map[string]int, len(raw), h.scratch)
	if imerr != nil {
		delete(out)
		h.fatal = .No_Memory
		return nil, false, false, false
	}
	defer delete(idx_map)

	for m in raw {
		if at, exists := idx_map[m.key]; exists {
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
			if _, ierr := map_insert(&idx_map, m.key, len(out)); ierr != nil {
				free_val_members(out[:], h.scratch)
				h.fatal = .No_Memory
				return nil, false, false, false
			}
			if _, aerr := append(&out, Val_Member{key = m.key, val = m.value}); aerr != nil {
				free_val_members(out[:], h.scratch)
				h.fatal = .No_Memory
				return nil, false, false, false
			}
		}
	}
	return out[:], false, false, true
}

@(private = "file")
eval_value_object :: proc(h: ^Checker, owner: ^Record, raw_members: []rules.Member_Value, depth: int) -> bool {
	emit := h.sink != nil && !h.quiet
	ok := true

	if owner.rule_set != 0 {
		l := &h.plan.leaves[owner.rule_set - 1]
		fails := rules.judge_container(l, .Object)
		if fails != {} {
			emit_leaf_failures(h, l, fails, 0, owner, true)
			ok = false
			if !emit { return false }
		}
		if .Object not_in l.kinds {
			return ok
		}
	}

	resolved, use_raw, dup_failed, rok := resolve_val_members(h, raw_members, owner, emit)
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
			if !eval_value_record(h, target_rec, val, depth + 1) {
				ok = false
				if !emit || h.fatal != .None { return false }
			}
		}
	}

	h.frames[frame_idx].flags -= {.Has_Key}
	h.frames[frame_idx].key_name = ""

	// Check missing required members and `dependentRequired` / `dependencies`.
	if .Required in owner.flags {
		is_seen :: proc "contextless" (f: ^Frame, members_u16: u16, idx: i32) -> bool {
			if members_u16 <= 64 {
				return (f.seen_mask & (u64(1) << uint(idx))) != 0
			}
			if len(f.seen_wide) == 0 { return false }
			return (f.seen_wide[idx >> 6] & (u64(1) << uint(idx & 63))) != 0
		}
		if m.members > 0 {
			end_meta := &h.plan.meta[m.block + m.members]
			for req_idx in end_meta.required {
				if !is_seen(&h.frames[frame_idx], owner.members_u16, req_idx) {
					emit_or_first(h, .Missing_Field, 0, "required", h.plan.meta[m.block + req_idx].name, owner)
					ok = false
					if !emit { return false }
				}
			}
		}
		for dep in u.requires {
			if !is_seen(&h.frames[frame_idx], owner.members_u16, dep.trigger) { continue }
			for want_idx in dep.wants {
				if !is_seen(&h.frames[frame_idx], owner.members_u16, want_idx) {
					emit_or_first(h, .Missing_Field, 0, dep.keyword, h.plan.meta[m.block + want_idx].name, owner)
					ok = false
					if !emit { return false }
				}
			}
		}
	}
	return ok
}
