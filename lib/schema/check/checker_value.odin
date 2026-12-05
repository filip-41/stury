// Direct validation of programmatic `rules.Value`s against a compiled `Plan` without serializing through `Token_Tape`.
// Supports every compiled `Plan` feature (scalars, `Bytes`, arrays, objects, `Node_Ref`, `Apply` combinators,
// `Key_Constraint`, `unevaluated*`, budgets, and `Sink` error reporting) with parity against `check_document`.
package check

import "base:runtime"
import "core:math"
import "core:slice"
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
	rb: hook.Read_Budget
	local_mb: hook.Memory_Budget
	scratch: runtime.Allocator
	mem_b: ^hook.Memory_Budget
	if opts.budget.memory > 0 {
		out_alloc := hook.read_budget(untracked_ptr(&rb), t_opts, allocator)
		scratch = hook.scratch(t_opts, out_alloc, untracked_ptr(&local_mb))
		mem_b = untracked_ptr(&rb.main)
	} else {
		scratch = opts.scratch if opts.scratch.procedure != nil else allocator
	}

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

@(private = "file")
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
	if len(extra_path) == 0 && (h.sink == nil || (owner != nil && len(h.plan.uses[owner.meta].site) == 0)) {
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

	// Delegate borrowed tape `Node_Ref`s directly to the document checker (zero copying).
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
				emit_or_first(h, .No_Arm, 0, "anyOf", "", r_red)
				return false
			}
			rec_idx = i32((uintptr(r_red) - uintptr(&h.plan.records[0])) / size_of(Record))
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
		if l.has_enum && !rules.enum_has(l, .Null, "", h.scratch) { fails += {.Not_A_Member} }
	case bool:
		if .Bool not_in l.kinds { fails += {.Wrong_Kind} }
		if l.has_enum && !rules.enum_has(l, .True if x else .False, "", h.scratch) { fails += {.Not_A_Member} }
	case i64:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
			if l.has_enum { fails += {.Not_A_Member} }
			return
		}
		if l.fast {
			if l.minimum.set && (x < l.minimum.int || (x == l.minimum.int && l.minimum.exclusive)) { fails += {.Below_Minimum} }
			if l.maximum.set && (x > l.maximum.int || (x == l.maximum.int && l.maximum.exclusive)) { fails += {.Above_Maximum} }
			return
		}
		buf: [32]u8 = ---
		txt := strconv.write_int(buf[:], x, 10)
		fails += rules.judge_number(l, txt, x)
		if l.has_enum && !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
	case u64:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
			if l.has_enum { fails += {.Not_A_Member} }
			return
		}
		small: Maybe(i64)
		if x <= u64(max(i64)) { small = i64(x) }
		buf: [32]u8 = ---
		txt := strconv.write_uint(buf[:], x, 10)
		fails += rules.judge_number(l, txt, small)
		if l.has_enum && !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
	case f64:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
			if l.has_enum { fails += {.Not_A_Member} }
			return
		}
		if math.is_nan(x) || math.is_inf(x, 0) {
			if !want_num { fails += {.Wrong_Kind} }
			if l.minimum.set && !math.is_inf(x, 1) { fails += {.Below_Minimum} }
			if l.maximum.set && !math.is_inf(x, -1) { fails += {.Above_Maximum} }
			if l.multiple_of.set { fails += {.Not_Multiple} }
			if l.has_enum { fails += {.Not_A_Member} }
			return
		}
		buf: [64]u8 = ---
		txt := strconv.write_float(buf[:], x, 'g', -1, 64, {})
		is_int := !l.integer_spelled && rules.integral(rules.decimal_of(txt))
		if !want_num && !is_int { fails += {.Wrong_Kind} }
		fails += rules.judge_number(l, txt, nil)
		if l.has_enum && !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
	case rules.Number_Text:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
			if l.has_enum { fails += {.Not_A_Member} }
			return
		}
		num_buf: [64]u8 = ---
		txt, owned := x.text, false
		if !rules.valid_decimal_text(txt) {
			nt, nown, nok := rules.normalize_decimal_text(txt, num_buf[:], h.scratch)
			if !nok {
				if !want_num { fails += {.Wrong_Kind} }
				if l.minimum.set { fails += {.Below_Minimum} }
				if l.maximum.set { fails += {.Above_Maximum} }
				if l.multiple_of.set { fails += {.Not_Multiple} }
				if l.has_enum { fails += {.Not_A_Member} }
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
			is_int = !l.integer_spelled && rules.integral(rules.decimal_of(txt))
		}
		if !want_num && !is_int { fails += {.Wrong_Kind} }
		fails += rules.judge_number(l, txt, small)
		if l.has_enum && !rules.enum_has(l, .Number, txt, h.scratch) { fails += {.Not_A_Member} }
	case string:
		if .String not_in l.kinds {
			fails += {.Wrong_Kind}
		} else {
			sf, sok := run_judge_string(h, l, x)
			if !sok { return }
			fails += sf
		}
		if l.has_enum && !rules.enum_has(l, .String, x, h.scratch) { fails += {.Not_A_Member} }
	case rules.Bytes:
		if .Bytes not_in l.kinds {
			fails += {.Wrong_Kind}
		} else {
			fails += rules.judge_bytes(l, ([]u8)(x))
		}
		if l.has_enum && !rules.enum_has(l, .Bytes, string(([]u8)(x)), h.scratch) { fails += {.Not_A_Member} }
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

@(private = "file")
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
		if emit && hits == 0 && h.arm_errors {
			for rec in ap.arms {
				subcheck_value(h, v, rec, nil, owner, quiet = false, depth = depth + 1)
				if h.fatal != .None { return false }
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
		heads[hv] = n + 1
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
			heads[hv] = n_entries
		}

		delete(row_vals, h.scratch)
		delete(entries, h.scratch)
		delete(heads)
		if h.fatal != .None || (!all_ok && !emit) { return false }
	}
	return all_ok
}

@(private = "file")
Val_Eval_Collector :: struct {
	is_items:   bool,
	all_eval:   bool,
	statics:    [dynamic]^Static_Eval,
	prefix_max: int,
	eval_bits:  []bool,
}

@(private = "file")
gather_value_inner_parts :: proc(h: ^Checker, v: rules.Value, root_inner: []Inner, c: ^Val_Eval_Collector, depth: int) {
	queue_eval :: proc(h: ^Checker, pending: ^[dynamic][]Inner, ev: ^Evaluates, c: ^Val_Eval_Collector) {
		if ev == nil || c.all_eval || h.fatal != .None { return }
		st := ev.static
		if st == nil || slice.contains(c.statics[:], st) { return }
		if _, err := append(&c.statics, st); err != nil {
			h.fatal = .No_Memory
			return
		}
		if c.is_items ? st.all_items : st.all_members {
			c.all_eval = true
			return
		}
		c.prefix_max = max(c.prefix_max, st.items)
		if len(st.inner) > 0 {
			if _, err := append(pending, st.inner); err != nil {
				h.fatal = .No_Memory
			}
		}
	}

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
						queue_eval(h, &pending, inn.evals[i], c)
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
				if hits == 1 { queue_eval(h, &pending, inn.evals[hit_idx], c) }
			case .If:
				cond_ok := subcheck_value(h, v, inn.test, nil, nil, quiet = true, depth = depth + 1)
				if h.fatal != .None { return }
				if cond_ok {
					queue_eval(h, &pending, inn.test_eval, c)
					if !c.all_eval && h.fatal == .None && inn.then >= 0 && subcheck_value(h, v, inn.then, nil, nil, quiet = true, depth = depth + 1) {
						queue_eval(h, &pending, inn.then_eval, c)
					}
				} else if inn.other >= 0 && subcheck_value(h, v, inn.other, nil, nil, quiet = true, depth = depth + 1) {
					queue_eval(h, &pending, inn.other_eval, c)
				}
			case .Dependent:
				if !c.is_items {
					if members, is_obj := v.([]rules.Member_Value); is_obj && val_object_has_key(members, inn.name) {
						if subcheck_value(h, v, inn.body, nil, nil, quiet = true, depth = depth + 1) {
							queue_eval(h, &pending, inn.body_eval, c)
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
	c := Val_Eval_Collector{statics = make([dynamic]^Static_Eval, h.scratch)}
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
		evaluated := key_str in s.names
		for st in c.statics {
			if evaluated { break }
			evaluated = key_str in st.names
		}
		for si := -1; si < len(c.statics) && !evaluated; si += 1 {
			for re in (s.patterns if si < 0 else c.statics[si].patterns) {
				found, s_ok := run_regex_search(h, re, key_str)
				if !s_ok { return false }
				if found { evaluated = true; break }
			}
		}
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
	c := Val_Eval_Collector{is_items = true, prefix_max = s.items, statics = make([dynamic]^Static_Eval, h.scratch)}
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
