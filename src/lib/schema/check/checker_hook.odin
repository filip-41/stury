// Hot-path streaming schema `Checker` hook (`checker_hook`, `checker_step_plain`, `on_key`, `on_value`, `open_container`, `on_end`).
package check

import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
fast_scalar_ok :: #force_inline proc "contextless" (r: ^Record, t: tape.Token, bin_mode: Bin_Mode) -> bool #no_bounds_check {
	#partial switch t.kind {
	case .String:
		return .Pure_String in r.fast_flags && .String in r.leaf_kinds
	case .Number:
		if .Pure_Number not_in r.fast_flags { return false }
		if bin_mode == .Text {
			if t.spelling == 0 || (t.spelling & tape.NUMBER_KIND) != 0 { return false }
			return .Number in r.leaf_kinds || (.Integer in r.leaf_kinds && (t.spelling & ~u16(0x1F0)) == 0)
		}
		if bin_mode != .Binary_Typed { return false }
		if t.spelling == 1 { return .Integer in r.leaf_kinds || .Number in r.leaf_kinds }
		return t.spelling == 2 && .Number in r.leaf_kinds
	case .True, .False:
		return .Pure_Scalar in r.fast_flags && .Bool in r.leaf_kinds
	case .Null:
		return .Pure_Scalar in r.fast_flags && .Null in r.leaf_kinds
	}
	return false
}

// Follows up to 4 hops of `verdict_rec` and optional disjoint-kind `obj_arm`/`arr_arm` redirects.
@(private)
redirect_held :: #force_inline proc "contextless" (p: ^Plan, r: ^Record, kind: tape.Kind, allow_arms: bool) -> (out: ^Record, disjoint_miss: bool) #no_bounds_check {
	out = r
	for hops := 0; hops < 4 && (.Held in out.flags); hops += 1 {
		u := &p.uses[out.meta]
		if u.verdict_rec > 0 {
			out = &p.records[u.verdict_rec - 1]
			continue
		}
		if allow_arms {
			arm := u.obj_arm if kind == .Object else u.arr_arm if kind == .Array else 0
			if arm > 0 {
				out = &p.records[arm - 1]
				continue
			}
			if arm < 0 { return out, true }
		}
		break
	}
	return out, false
}

@(private = "file", cold)
on_fact_cold :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.xml_active && t.role == .Attribute { return on_xml_attr(h, s, t) }
	return s, .Next
}

checker_hook :: #force_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if t.role > .Key {
		if !h.direct { return on_fact_cold(h, s, t) }
		return s, .Next
	}
	if h.direct {
		if t.role == .Key { return on_key(h, s, t) }
		if t.kind == .End {
			if h.skip_end {
				h.skip_end = false
				return s, .Next
			}
			if h.sp > 0 {
				f := &h.frames[h.sp - 1]
				if f.flags & CLOSE_COLD == {} {
					owner := f.owner
					if .Is_Object in f.flags {
						if !h.failed && .Counted not_in owner.flags && .Has_Deps not_in owner.fast_flags {
							if .In_Seq in f.flags {
								if f.run_start == 0 && owner.req_end_u16 < 0xFFFF && i32((uintptr(s.b) - uintptr(f.block_start)) / size_of(Record)) >= i32(owner.req_end_u16) {
									h.sp -= 1
									return after_value({s.a, f.parent_b, s.c}), .Next
								}
							} else if .Required not_in owner.flags || (owner.members_u16 <= 64 && (f.seen_mask & h.plan.meta[owner.meta].required_mask) == h.plan.meta[owner.meta].required_mask) {
								h.sp -= 1
								return after_value({s.a, f.parent_b, s.c}), .Next
							}
						}
					} else if .Pure_Array in owner.fast_flags {
						h.sp -= 1
						return after_value({s.a, f.parent_b, s.c}), .Next
					}
				}
			}
			return on_end(h, s, t)
		}
		if h.nf == 0 {
			r := (^Record)(uintptr(s.b) - size_of(Record))
			if t.kind <= .Plain {
				if .Held not_in r.flags && fast_scalar_ok(r, t, h.bin_mode) {
					if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
					return after_value(s), .Next
				}
				return on_value(h, s, t)
			}
			if .Held not_in r.flags && h.sp < len(h.frames) && .Pure_Scalar in r.fast_flags {
				is_obj := t.kind == .Object
				if (is_obj ? .Object : .Array) in r.leaf_kinds {
					if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
					if (is_obj ? (.Trivial_Object in r.fast_flags) : (.Trivial_Array in r.fast_flags)) && h.dups != .Refuse {
						h.skip_end = true
						return after_value(s), .Skip
					}
					can_seq, next_b := container_entry(h, r, is_obj)
					f := &h.frames[h.sp]
					h.sp += 1
					f^ = {owner = r, parent_b = s.b, block_start = r.first if is_obj else nil, open_at = t.lo, tracker_idx = -1, flags = flag_if(is_obj, .Is_Object) + flag_if(can_seq, .In_Seq)}
					return {s.a, next_b, s.c}, .Next
				}
			}
		}
		return on_value(h, s, t)
	}
	return checker_step(h, s, t)
}

@(private)
checker_step :: proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.xml_active { return checker_step_xml(h, s, t) }
	if h.sql_active { return checker_step_sql(h, s, t) }
	return checker_step_plain(h, s, t)
}

@(private)
checker_step_plain :: proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return checker_step_impl(false, h, s, t)
}

@(private, cold)
checker_step_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return checker_step_impl(true, h, s, t)
}

@(private = "file")
checker_step_impl :: #force_inline proc "contextless" ($XML: bool, h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.budget.nodes > 0 && t.kind != .End {
		h.nodes_seen += 1
		if h.nodes_seen > u64(h.budget.nodes) {
			h.fatal = .Exceeded
			return s, .Stop
		}
	}
	if h.capture_depth > 0 { return checker_step_capture(h, s, t) }
	if t.role == .Key { return on_key(h, s, t) }
	if t.kind == .End { return on_end(h, s, t) }
	when XML { return on_value_xml(h, s, t) }
	return on_value(h, s, t)
}

// Key handling (`on_key`).

@(private)
on_key_named :: #force_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, f: ^Frame, owner: ^Record, m: ^Meta, idx: i32, key_str: string) -> (hook.Regs, hook.Action) #no_bounds_check {
	was_seen, seen_ok := frame_mark_seen(h, f, idx)
	if !seen_ok { return s, .Stop }
	if was_seen {
		if h.judge_dups && h.dups == .First { return s, .Skip }
		if h.dups == .First || h.dups == .Last || (h.dups == .Group && !h.in_doc_group) {
			h.need_reread, h.dup_hit = true, true
			return s, .Stop
		}
	}
	f.count += 1
	if .Has_Keys in owner.flags || h.dups == .Group {
		return on_key_named_cold(h, s, t, owner, m, idx, was_seen, key_str)
	}
	rec_idx := int(m.block + idx)
	if h.dups != .Refuse && !h.judge_dups && m.members <= 64 && idx + 1 < m.members && (f.seen_mask & (~u64(0) << uint(idx + 1))) == 0 {
		f.flags += {.In_Seq}
		f.run_start = idx + 1
		return {s.a, u64(uintptr(&h.plan.records[rec_idx + 1])), s.c}, .Next
	}
	return {s.a, u64(uintptr(&h.plan.solo[2 * rec_idx + 1])), s.c}, .Next
}

@(private = "file")
on_key :: #force_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.sp == 0 { return s, .Next }
	f := &h.frames[h.sp - 1]
	if f.flags & KEY_COLD != {} || (t.spelling & tape.SPELLING_DECODE != 0) || t.kind == .Number {
		return on_key_cold(h, s, t)
	}
	if .In_Seq in f.flags && !flush_sequential(h, f, s.b) { return s, .Stop }
	key_str := string(h.src[t.lo:][:t.n])
	f.key_name = key_str
	f.flags += {.Has_Key}
	owner := f.owner
	m := &h.plan.meta[owner.meta]
	if idx := member_find(h.plan, m, key_str); idx >= 0 {
		return on_key_named(h, s, t, f, owner, m, idx, key_str)
	}
	if .Has_Additional not_in owner.flags && .Has_Keys not_in owner.flags && .Counted not_in owner.flags && .Count_Keys not_in f.flags && !h.judge_dups && h.dups != .Refuse {
		return {s.a, u64(uintptr(&h.plan.records[h.plan.nothing])), s.c}, .Skip
	}
	return on_key_unnamed_cold(h, s, t, f, owner, key_str, false)
}

@(private)
on_key_unnamed_cold :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, f: ^Frame, owner: ^Record, key_str: string, owned: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	u := &h.plan.uses[owner.meta]
	counted := .Counted in owner.flags
	need_unk_track := (h.judge_dups && !h.in_doc_group) || ((h.dups == .First || h.dups == .Last) && (u.keys > 0 || u.pattern > 0 || counted || .Count_Keys in f.flags || (u.additional > 0 && (!u.add_false || h.sink != nil)))) || (h.dups == .Group && !h.in_doc_group && (u.pattern > 0 || u.additional > 0 || counted || .Count_Keys in f.flags || u.keys > 0))
	if need_unk_track {
		if .Has_Tracker not_in f.flags {
			tidx := open_tracker(h)
			if tidx < 0 {
				h.fatal = .No_Memory
				return s, .Stop
			}
			f.flags += {.Has_Tracker}
			f.tracker_idx = i16(tidx)
		}
		tr := tracker_at(h, int(f.tracker_idx))
		if tracker_has(tr, key_str) {
			if h.judge_dups && h.dups == .First { return s, .Skip }
			if h.dups == .First || h.dups == .Last || h.dups == .Group {
				h.need_reread, h.dup_hit = true, true
				return s, .Stop
			}
		} else if !tracker_add(h, tr, key_str, owned) {
			h.fatal = .No_Memory
			return s, .Stop
		}
	}
	f.count += 1
	if u.keys > 0 {
		if !string_passes_leaf(h, &h.plan.leaves[u.keys - 1], key_str, t.lo, owner, u.keys_site) {
			h.failed = true
			if can_stop_early(h) { return s, .Stop }
		}
		if h.fatal != .None { return s, .Stop }
	}
	if u.pattern > 0 && u.regex != nil {
		found, rok := run_regex_search(h, u.regex, key_str)
		if !rok { return s, .Stop }
		if found {
			return maybe_group_target(h, {s.a, u64(uintptr(&h.plan.records[u.pattern])), s.c}, t.lo, &h.plan.records[u.pattern - 1], key_str, true)
		}
	}
	if u.additional > 0 {
		return maybe_group_target(h, {s.a, u64(uintptr(&h.plan.records[u.additional])), s.c}, t.lo, &h.plan.records[u.additional - 1], key_str, true)
	}
	nothing_b := u64(uintptr(&h.plan.records[h.plan.nothing]))
	if .Xml_Check in f.flags && xml_has_pending_wc(h) {
		return {s.a, nothing_b, s.c}, .Next
	}
	return skip_key_action(h, f, {s.a, nothing_b, s.c})
}

@(private)
skip_key_action :: #force_inline proc(h: ^Checker, f: ^Frame, s: hook.Regs) -> (hook.Regs, hook.Action) {
	if h.dups != .Refuse {
		if .Xml_Check in f.flags { xml_reset_pending(h, skip_next = true, pop_ns = false) }
		return s, .Skip
	}
	return {s.a, u64(uintptr(&h.plan.records[h.plan.nothing])), s.c}, .Next
}

// Ends `f`'s in-order run, giving the members it passed as `start ..< end`.
@(private)
sequential_run :: #force_inline proc "contextless" (h: ^Checker, f: ^Frame, cur_b: u64) -> (start, end, members: int) #no_bounds_check {
	f.flags -= {.In_Seq}
	start = int(f.run_start)
	end = int((uintptr(cur_b) - uintptr(f.block_start)) / size_of(Record))
	if end <= start { return }
	members = int(f.owner.members_u16)
	if members == 65535 { members = int(h.plan.meta[f.owner.meta].members) }
	end = min(end, members)
	return
}

@(private)
flush_sequential :: #force_inline proc "contextless" (h: ^Checker, f: ^Frame, cur_b: u64) -> bool #no_bounds_check {
	start, cur_idx, members := sequential_run(h, f, cur_b)
	if cur_idx <= start { return true }
	f.count += u64(cur_idx - start)
	if members <= 64 {
		hi := ~u64(0) if cur_idx == 64 else (u64(1) << uint(cur_idx)) - 1
		f.seen_mask |= hi & ~((u64(1) << uint(start)) - 1)
		return true
	}
	for i in start ..< cur_idx {
		if _, ok := frame_mark_seen(h, f, i32(i)); !ok { return false }
	}
	return true
}

@(private)
can_stop_early :: #force_inline proc "contextless" (h: ^Checker) -> bool {
	// A document walk reads each distinct member once, so only a stream must wait for a later duplicate.
	return (h.sink == nil || h.quiet) && h.choice_depth == 0 && !((h.dups == .Group || h.dups == .Last && !stops_under_last(h)) && !h.judge_dups && !h.on_doc && open_object_in(h, true))
}

// A first read with no sink stops at its first failure under `.Last` too. `check_stream` then walks the input once
// more for repeated keys only, and judges it again only when a key repeats. A sub-check judges every key.
@(private)
stops_under_last :: #force_inline proc "contextless" (h: ^Checker) -> bool {
	return h.parent == nil && h.sink == nil && !h.quiet && !h.no_factor && !h.on_doc
}

// Whether a walk left an object open (optionally requiring an unfactored one), whose later repeat of a key could take
// back a failure under `.Last` or `.Group`.
@(private)
open_object_in :: proc "contextless" (h: ^Checker, require_unfactored: bool) -> bool #no_bounds_check {
	for f in h.frames[:h.sp] {
		if .Is_Object in f.flags && (!require_unfactored || .Is_Factored not_in f.flags) { return true }
	}
	return false
}

@(private)
after_value :: #force_inline proc "contextless" (s: hook.Regs) -> hook.Regs #no_bounds_check {
	if s.b == 0 || s.b == u64(uintptr(&DEAD_RECORD)) { return s }
	r := (^Record)(uintptr(s.b) - size_of(Record))
	return {s.a, s.b + size_of(Record), s.c} if .Step in r.flags else s
}

// Hot value, container open, and container close (`on_value`, `open_container`, `on_end`).

@(private)
factor_active :: #force_inline proc "contextless" (h: ^Checker, r: ^Record, k: tape.Kind) -> bool {
	return .Factored in r.flags && !h.no_factor && !h.judge_dups && factor_for_token(&h.plan.uses[r.meta], k) != nil
}

@(private)
on_value :: proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_impl(false, h, s, t)
}

@(private)
on_value_impl :: #force_inline proc "contextless" ($XML: bool, h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.sp > 0 && .Is_Factored in h.frames[h.sp - 1].flags {
		when XML { return on_value_factored_xml(h, s, t) }
		return on_value_factored(h, s, t)
	}
	orig_r := (^Record)(uintptr(s.b) - size_of(Record))
	r := orig_r
	if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
	when XML {
		if xml_has_pending_wc(h) {
			wc_rec, wc_stop := on_value_xml_wc_resolve(h, t.lo)
			if wc_stop { return s, .Stop }
			if wc_rec != nil {
				orig_r = wc_rec
				r = wc_rec
			}
		}
	}
	if .Held in r.flags {
		if h.sink == nil || h.quiet {
			disjoint_miss: bool
			r, disjoint_miss = redirect_held(h.plan, r, t.kind, true)
			if disjoint_miss { return fail_disjoint_arm(h, s, t, orig_r, r) }
		}
		if .Held in r.flags {
			if !h.quiet && r != orig_r && !factor_active(h, r, t.kind) {
				r = orig_r
			}
			when XML {
				if on_value_xml_pre(h, r, t, s.b, false) { return s, .Stop }
				return on_value_held_xml(h, s, t, r)
			}
			return on_value_held(h, s, t, r)
		}
	}
	when XML {
		if on_value_xml_pre(h, r, t, s.b, true) { return s, .Stop }
	}
	if t.kind != .Object && t.kind != .Array {
		when XML {
			if fast_scalar_ok(r, t, h.bin_mode) || r.rule_set == 0 {
				xml_pop_ns_ctx(h)
				return after_value(s), .Next
			}
			out, act := on_value_scalar_slow(h, s, t, r)
			xml_pop_ns_ctx(h)
			return out, act
		}
		if fast_scalar_ok(r, t, h.bin_mode) || r.rule_set == 0 { return after_value(s), .Next }
		return on_value_scalar_slow(h, s, t, r)
	}
	when XML { return open_container_xml(h, s, t, r, is_choice = false) }
	return open_container(h, s, t, r, is_choice = false)
}

@(private = "file")
on_value_scalar_slow :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	l := &h.plan.leaves[r.rule_set - 1]
	if t.kind == .String && (t.spelling & tape.SPELLING_ASCII != 0) && (t.spelling & tape.SPELLING_DECODE == 0) && .String in l.kinds && l.pattern == nil && l.formats == {} && l.flags & {.Has_Enum, .Xsd_Calendar} == {} {
		if u64(t.n) >= l.min_length && u64(t.n) <= l.max_length { return after_value(s), .Next }
	}
	if t.kind == .Number && h.bin_mode == .Text && .Fast in l.flags && t.spelling != 0 && (t.spelling & ~u16(0x1F0)) == 0 && (.Number in l.kinds || .Integer in l.kinds) {
		if ((t.spelling >> 4) & 31) <= 18 && t.n > 0 {
			p := h.src[t.lo:][:t.n]
			neg := p[0] == '-'
			v := i64(0)
			for i := 1 if neg else 0; i < len(p); i += 1 {
				v = v * 10 + i64(p[i] - '0')
			}
			if neg { v = -v }
			if (!l.minimum.set || v > l.minimum.int || (v == l.minimum.int && !l.minimum.exclusive)) && (!l.maximum.set || v < l.maximum.int || (v == l.maximum.int && !l.maximum.exclusive)) {
				return after_value(s), .Next
			}
		}
	}
	context = h.ctx^
	err_owner, alt_site := resolve_err_owner(h, r, s.b, false)
	if !judge_scalar_token(h, l, t, err_owner, alt_site) {
		h.failed = true
		if can_stop_early(h) { return s, .Stop }
	}
	if h.fatal != .None { return s, .Stop }
	return after_value(s), .Next
}

// Refuses with `.Exceeded` a nesting at the depth budget, or when `beyond` says another limit is reached.
@(private)
depth_exceeded :: #force_inline proc "contextless" (h: ^Checker, beyond := false) -> bool {
	if !beyond && h.sp + h.nest_depth < (int(h.budget.depth) if h.budget.depth > 0 else int(tape.DEFAULT_DEPTH)) { return false }
	h.fatal = .Exceeded
	return true
}

@(private)
open_container :: proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record, is_choice: bool, count_keys := false) -> (hook.Regs, hook.Action) #no_bounds_check {
	return open_container_impl(false, h, s, t, r, is_choice, count_keys)
}

@(private)
open_container_impl :: #force_inline proc "contextless" ($XML: bool, h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record, is_choice: bool, count_keys := false) -> (hook.Regs, hook.Action) #no_bounds_check {
	if depth_exceeded(h) { return s, .Stop }
	r := r
	if is_choice && .Held in r.flags && (h.quiet || h.sink == nil) {
		r, _ = redirect_held(h.plan, r, t.kind, true)
	}
	if is_choice && .Held in r.flags {
		when XML { return open_choice_held_cold_xml(h, s, t, r) }
		return open_choice_held_cold(h, s, t, r)
	}

	when XML {
		choice_attr_failed := false
		if is_choice {
			choice_attr_failed = open_container_xml_choice_attrs(h, r, t, s.b)
			if h.fatal != .None { xml_pop_ns_ctx(h); return s, .Stop }
		}
	}
	is_obj := t.kind == .Object
	want := rules.Kind.Object if is_obj else rules.Kind.Array
	if (want not_in r.leaf_kinds || .Pure_Scalar not_in r.fast_flags) && r.rule_set > 0 {
		l := &h.plan.leaves[r.rule_set - 1]
		if want not_in l.kinds || .Has_Enum in l.flags {
			if out, act, handled := open_container_type_err(h, s, t, r, l, is_obj, is_choice, count_keys); handled {
				when XML {
					if act == .Skip || act == .Stop { xml_pop_ns_ctx(h) }
				}
				return out, act
			}
		}
	}
	if (is_obj ? (.Trivial_Object in r.fast_flags) : (.Trivial_Array in r.fast_flags)) && h.dups != .Refuse && !is_choice {
		when XML { xml_pop_ns_ctx(h) }
		h.skip_end = true
		return after_value(s), .Skip
	}
	can_seq, next_b := container_entry(h, r, is_obj)
	saved_failed := h.failed
	f := frame_push_slot(h)
	if f == nil {
		when XML { xml_pop_ns_ctx(h) }
		return s, .Stop
	}
	if is_choice {
		h.failed = choice_attr_failed when XML else false
		h.choice_depth += 1
	}
	when XML {
		has_ns := xml_take_has_ns_ctx(h)
		f^ = {
			owner = r, parent_b = s.b, block_start = r.first if is_obj else nil,
			open_at = t.lo, tracker_idx = -1,
			flags = flag_if(is_obj, .Is_Object) + flag_if(is_choice, .Is_Choice) + flag_if(can_seq, .In_Seq) + flag_if(count_keys && is_obj, .Count_Keys) + flag_if(saved_failed, .Saved_Failed) + flag_if(is_obj, .Xml_Check) + flag_if(has_ns, .Has_Xml_Ns),
		}
		if is_obj && len(h.plan.cm_blocks) > 0 {
			if cm_ref := h.plan.cm_blocks[r.meta]; cm_ref > 0 {
				if !xml_cm_push_ctx(h, h.sp, cm_ref - 1) {
					h.sp -= 1
					if is_choice { h.choice_depth -= 1 }
					if has_ns { xml_pop_ns_ctx(h) }
					return s, .Stop
				}
			}
		}
	} else {
		f^ = {
			owner = r, parent_b = s.b, block_start = r.first if is_obj else nil,
			open_at = t.lo, tracker_idx = -1,
			flags = flag_if(is_obj, .Is_Object) + flag_if(is_choice, .Is_Choice) + flag_if(can_seq, .In_Seq) + flag_if(count_keys && is_obj, .Count_Keys) + flag_if(saved_failed, .Saved_Failed),
		}
	}
	return {s.a, next_b, s.c}, .Next
}

// Whether the members of `r` are matched in schema order, and the record the first token inside is judged against.
@(private)
container_entry :: #force_inline proc "contextless" (h: ^Checker, r: ^Record, is_obj: bool) -> (in_seq: bool, next_b: u64) #no_bounds_check {
	if !is_obj { return false, u64(uintptr(&h.plan.records[h.plan.uses[r.meta].items])) }
	in_seq = .Has_Keys not_in r.flags && !h.judge_dups && r.members_u16 > 0 && h.dups != .Refuse && h.dups != .Group
	return in_seq, u64(uintptr(r.first)) if in_seq else u64(uintptr(&DEAD_RECORD))
}

@(private)
on_end :: proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.skip_end {
		h.skip_end = false
		return s, .Next
	}
	if h.sp == 0 { return s, .Next }
	top := &h.frames[h.sp - 1]
	if top.flags & CLOSE_COLD != {} {
		return on_end_cold(h, s, t)
	}
	h.sp -= 1
	f := &h.frames[h.sp]
	owner := f.owner
	done_ok := false
	if .Is_Object in f.flags {
		if .In_Seq in f.flags && f.run_start == 0 && .Counted not_in owner.flags && .Has_Deps not_in owner.fast_flags && owner.req_end_u16 < 0xFFFF && i32((uintptr(s.b) - uintptr(f.block_start)) / size_of(Record)) >= i32(owner.req_end_u16) {
			done_ok = true
		} else {
			if .In_Seq in f.flags && !flush_sequential(h, f, s.b) { return s, .Stop }
			if len(f.seen_wide) == 0 && .Counted not_in owner.flags && .Has_Deps not_in owner.fast_flags {
				done_ok = .Required not_in owner.flags || (owner.members_u16 <= 64 && (f.seen_mask & h.plan.meta[owner.meta].required_mask) == h.plan.meta[owner.meta].required_mask)
			}
		}
	} else if .Pure_Array in owner.fast_flags || owner.rule_set == 0 {
		done_ok = true
	} else {
		l := &h.plan.leaves[owner.rule_set - 1]
		done_ok = f.count >= l.min_items && f.count <= l.max_items
	}
	if done_ok {
		if .Is_Object in f.flags && h.failed && .Is_Choice not_in f.flags && can_stop_early(h) { return s, .Stop }
		if .Is_Choice in f.flags && h.nf > 0 { return finish_choice_close(h, f, s, false) }
		return after_value({s.a, f.parent_b, s.c}), .Next
	}
	return on_end_settle_cold(h, f, s)
}
