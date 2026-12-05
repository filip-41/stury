// Streaming schema `Checker` hook (`hook.Protocol({.Skips, .Expects}, ...)`) and `Refusing_Checker`.
package check

import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// ============================================================================
// Streaming hook callbacks (`checker_hook` & `refusing_hook`)
// ============================================================================

@(private)
fast_scalar_ok :: #force_inline proc "contextless" (r: ^Record, t: tape.Token, is_binary: bool) -> bool #no_bounds_check {
	#partial switch t.kind {
	case .String:
		return .Pure_String in r.fast_flags && .String in r.leaf_kinds
	case .Number:
		if .Pure_Number not_in r.fast_flags { return false }
		if !is_binary {
			if t.spelling == 0 || (t.spelling & tape.NUMBER_KIND) != 0 { return false }
			return .Number in r.leaf_kinds || (.Integer in r.leaf_kinds && (t.spelling & ~u16(0x1F0)) == 0)
		}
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
									return after_value(h, {s.a, f.parent_b, s.c}), .Next
								}
							} else if .Required not_in owner.flags || (owner.members_u16 <= 64 && (f.seen_mask & h.plan.meta[owner.meta].required_mask) == h.plan.meta[owner.meta].required_mask) {
								h.sp -= 1
								return after_value(h, {s.a, f.parent_b, s.c}), .Next
							}
						}
					} else if .Pure_Array in owner.fast_flags {
						h.sp -= 1
						return after_value(h, {s.a, f.parent_b, s.c}), .Next
					}
				}
			}
			return on_end(h, s, t)
		}
		if h.nf == 0 {
			r := (^Record)(uintptr(s.b) - size_of(Record))
			if t.kind <= .Plain {
				if .Held not_in r.flags && fast_scalar_ok(r, t, h.is_binary) {
					if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
					return after_value(h, s), .Next
				}
				return on_value(h, s, t)
			}
			if .Held not_in r.flags && h.sp < len(h.frames) && .Pure_Scalar in r.fast_flags {
				is_obj := t.kind == .Object
				if (is_obj ? .Object : .Array) in r.leaf_kinds {
					if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
					if (is_obj ? (.Trivial_Object in r.fast_flags) : (.Trivial_Array in r.fast_flags)) && h.dups != .Refuse {
						h.skip_end = true
						return after_value(h, s), .Skip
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

// The walk gives this hook every token, as every key needs tracking under `.Refuse`, so the hook keeps from the checker
// what a walk with `.Skips` would not have given it.
refusing_hook :: #force_inline proc "contextless" (h: ^Refusing_Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if t.role > .Key {
		if h.checker.xml_active && h.nest == .None && t.role == .Attribute { return on_xml_attr(&h.checker, s, t) }
		return s, .Next
	}
	if h.checker.dups == .Refuse {
		k := &h.open_keys
		hook.open_keys_token(k, t)
		if k.refused != nil { return s, .Stop }
		if h.spent || k.repeat != hook.NO_REPEAT {
			if !h.spent { h.spent, h.held = true, s }
			return {s.a, u64(uintptr(&DEAD_RECORD)), s.c}, .Next
		}
	}
	if h.nest != .None && refusing_withheld(h, t) { return s, .Next }
	out, act := checker_step(&h.checker, s, t)
	if h.checker.fatal != .None { return out, .Stop }
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	#partial switch act {
	case .Stop:
		if h.checker.dups != .Refuse { return out, .Stop }
		h.spent, h.held = true, out
		return {out.a, u64(uintptr(&DEAD_RECORD)), out.c}, .Next
	case .Skip:
		if opens {
			h.nest, h.nest_open = .Skip, 0
		} else if t.role == .Key {
			h.nest, h.nest_open = .Pass, 0
		}
		return out, .Next
	case .Rest:
		if opens { h.nest = .Rest }
		return out, .Next
	}
	return out, act
}

// Whether `t` lies in what the checker skipped: a skipped container's inner tokens, the whole value of a skipped key,
// or everything after a container it skipped to the end. A skipped container's `.End` still reaches the checker.
@(private = "file")
refusing_withheld :: proc "contextless" (h: ^Refusing_Checker, t: tape.Token) -> bool {
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	switch h.nest {
	case .None:
		return false
	case .Rest:
		return true
	case .Pass:
		if t.kind == .End {
			h.nest_open -= 1
		} else if opens {
			h.nest_open += 1
		}
		if h.nest_open == 0 { h.nest = .None }
		return true
	case .Skip:
		if t.kind != .End {
			if opens { h.nest_open += 1 }
			return true
		}
		if h.nest_open > 0 {
			h.nest_open -= 1
			return true
		}
		h.nest = .None
	}
	return false
}

@(private)
checker_step :: proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.xml_active { return checker_step_xml(h, s, t) }
	return checker_step_plain(h, s, t)
}

@(private)
checker_step_plain :: proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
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
	return on_value(h, s, t)
}

@(private, cold)
checker_step_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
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
	return on_value_xml(h, s, t)
}

@(private = "file")
checker_step_capture :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if p := h.repeat_probe; p != nil { return repeat_probe_step(h, p, s, t) }
	context = h.ctx^
	done, ok := capture_feed(h, t)
	if !ok || h.fatal != .None { return s, .Stop }
	if !done { return s, .Next }
	cap_slot := h.pool.captures[h.capture_depth - 1]
	saved_b := cap_slot.saved_b
	in_factored := cap_slot.for_factor || cap_slot.for_arr_elem
	passed := capture_finish(h)
	if h.fatal != .None { return s, .Stop }
	restored := hook.Regs{s.a, saved_b, s.c}
	if !passed {
		if in_factored {
			if !h.need_reread { fail_doomed_factored(h, factored_at(h, h.nf - 1)) }
			return restored, .Stop
		}
		h.failed = true
		if can_stop_early(h) { return restored, .Stop }
	}
	return restored if in_factored else after_value(h, restored), .Next
}

// ============================================================================
// Key handling (`on_key`)
// ============================================================================

@(private = "file")
on_key_named :: #force_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, f: ^Frame, owner: ^Record, m: ^Meta, idx: i32, key_str: string) -> (hook.Regs, hook.Action) #no_bounds_check {
	was_seen, seen_ok := frame_mark_seen(h, f, idx)
	if !seen_ok { return s, .Stop }
	if was_seen {
		if h.judge_dups && h.dups == .First { return s, .Skip if h.dups != .Refuse else .Next }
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

@(private)
on_key :: #force_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.sp == 0 { return s, .Next }
	f := &h.frames[h.sp - 1]
	if f.flags & KEY_COLD != {} || (t.spelling & tape.SPELLING_DECODE != 0) || (t.kind == .Number && h.is_binary) {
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
	return on_key_unnamed_cold(h, s, t, f, owner, m, key_str, false)
}

@(private = "file")
maybe_group_target :: proc(h: ^Checker, next_s: hook.Regs, at: u64, target_r: ^Record, key_name: string, clone_key: bool, was_seen := false) -> (hook.Regs, hook.Action) {
	if h.dups == .Group && !h.in_doc_group {
		if .Held in target_r.flags && record_accepts_kind(h.plan, i32(target_r.meta), .Array, 0) {
			h.need_reread = true
			return next_s, .Stop
		}
		if collects_markup(h, target_r) {
			if was_seen {
				h.need_reread = true
				return next_s, .Stop
			}
			return open_group_array(h, next_s, at, target_r, key_name, clone_key)
		}
	}
	return next_s, .Next
}

@(private = "file")
on_key_named_cold :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, owner: ^Record, m: ^Meta, idx: i32, was_seen: bool, key_str: string) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	if .Has_Keys in owner.flags {
		u := &h.plan.uses[owner.meta]
		if !string_passes_leaf(h, &h.plan.leaves[u.keys - 1], key_str, t.lo, owner, u.keys_site) {
			h.failed = true
			if can_stop_early(h) { return s, .Stop }
		}
		if h.fatal != .None { return s, .Stop }
	}
	rec_idx := int(m.block + idx)
	next_s := hook.Regs{s.a, u64(uintptr(&h.plan.solo[2 * rec_idx + 1])), s.c}
	return maybe_group_target(h, next_s, t.lo, &h.plan.records[rec_idx], h.plan.meta[rec_idx].name, false, was_seen)
}

@(private = "file")
on_key_unnamed_cold :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, f: ^Frame, owner: ^Record, m: ^Meta, key_str: string, owned: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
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
			if h.judge_dups && h.dups == .First { return s, .Skip if h.dups != .Refuse else .Next }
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
	if h.dups != .Refuse {
		if .Xml_Check in f.flags { xml_set_skip_attrs(h) }
		return {s.a, nothing_b, s.c}, .Skip
	}
	return {s.a, nothing_b, s.c}, .Next
}

@(private = "file")
on_key_cold :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	s := s
	top_flags := h.frames[h.sp - 1].flags
	if .Xml_Check in top_flags { xml_clear_pending_before_key(h) }
	if .Is_Group_Array in top_flags {
		key_str, owned, ok := token_key_text(h, t)
		if !ok {
			h.fatal = .No_Memory
			return s, .Stop
		}
		same := key_str == h.frames[h.sp - 1].key_name
		colon := -1
		if !same && .Xml_Check in top_flags {
			colon = strings.index_byte(key_str, ':')
			if colon > 0 && key_str[colon + 1:] == h.frames[h.sp - 1].key_name { same = true }
		}
		if same {
			if .Xml_Check in top_flags {
				if !on_key_group_xml(h, key_str, owned, colon, t.lo) {
					if owned { delete(key_str, h.scratch) }
					return s, .Stop
				}
			}
			if owned { delete(key_str, h.scratch) }
			return s, .Next
		}
		if owned { delete(key_str, h.scratch) }
		act: hook.Action
		s, act = close_group_array(h, s, t.lo)
		if act == .Stop || h.fatal != .None { return s, .Stop }
	}
	f := &h.frames[h.sp - 1]
	if .Key_Owned in f.flags {
		delete(f.key_name, h.scratch)
		f.flags -= {.Key_Owned}
	}
	key_str, owned, ok := token_key_text(h, t)
	if !ok {
		h.fatal = .No_Memory
		return s, .Stop
	}
	if .Is_Factored in f.flags {
		fo := factored_at(h, h.nf - 1)
		save_key := fo.collect_errors || (!h.first_recorded && h.sink == nil && !fo.saved_quiet && fo.factor.need_key_name)
		f.flags -= {.Has_Key}
		if save_key {
			f.key_name = key_str
			f.flags += {.Has_Key, .Key_Owned} if owned else {.Has_Key}
		}
		defer if !save_key && owned {
			delete(key_str, h.scratch)
		}
		skip, doomed: bool
		if .Xml_Check in f.flags {
			skip, doomed = factored_key_xml(h, fo, key_str, owned, t.lo)
		} else {
			skip, doomed = factored_key(h, fo, key_str, owned, t.lo)
		}
		if h.fatal != .None || doomed {
			if h.fatal == .None && !h.need_reread { fail_doomed_factored(h, fo) }
			return s, .Stop
		}
		if skip {
			if h.dups != .Refuse {
				if .Xml_Check in f.flags { xml_set_skip_attrs(h) }
				return s, .Skip
			}
			return {s.a, u64(uintptr(&h.plan.records[h.plan.nothing])), s.c}, .Next
		}
		return s, .Next
	}
	if .In_Seq in f.flags && !flush_sequential(h, f, s.b) {
		if owned { delete(key_str, h.scratch) }
		return s, .Stop
	}
	f.key_name = key_str
	f.flags += {.Has_Key, .Key_Owned} if owned else {.Has_Key}
	owner := f.owner
	m := &h.plan.meta[owner.meta]
	idx := member_find(h.plan, m, key_str)
	if .Xml_Check in f.flags {
		ok_x: bool
		idx, ok_x = on_key_xml_resolve(h, m, idx, key_str, owned, t.lo, owner)
		if !ok_x { return s, .Stop }
	}
	if idx >= 0 {
		return on_key_named(h, s, t, f, owner, m, idx, key_str)
	}
	return on_key_unnamed_cold(h, s, t, f, owner, m, key_str, owned)
}

// Ends `f`'s in-order run, giving the members it passed as `start ..< end`.
@(private = "file")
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

// ============================================================================
// Value handling (`on_value`)
// ============================================================================

@(private = "file", cold)
on_value_xml_pre :: #force_no_inline proc "contextless" (h: ^Checker, r: ^Record, t: tape.Token, parent_b: u64, check_attrs: bool) -> (stop: bool) #no_bounds_check {
	context = h.ctx^
	if !xml_check_pending_ns(h, t.lo) {
		h.failed = true
		if h.fatal != .None || can_stop_early(h) {
			xml_clear_pending_attrs(h)
			xml_pop_ns(h)
			return true
		}
	}
	if check_attrs {
		if .Has_Attrs in r.fast_flags {
			if !xml_validate_pending_attrs(h, r, h.plan.attr_blocks[r.meta] - 1, t.lo, parent_b) {
				h.failed = true
				if h.fatal != .None || can_stop_early(h) {
					xml_clear_pending_attrs(h)
					xml_pop_ns(h)
					return true
				}
			}
		}
		xml_clear_pending_attrs(h)
	}
	return h.fatal != .None
}

@(private = "file", cold)
xml_pop_ns_ctx :: #force_no_inline proc "contextless" (h: ^Checker) {
	context = h.ctx^
	xml_pop_ns(h)
}

@(private = "file", cold)
xml_take_has_ns_ctx :: #force_no_inline proc "contextless" (h: ^Checker) -> bool {
	if xs := h.xml_state; xs != nil && xs.pending_has_ns {
		xs.pending_has_ns = false
		return true
	}
	return false
}

@(private = "file", cold)
open_container_xml_choice_attrs :: #force_no_inline proc "contextless" (h: ^Checker, r: ^Record, t: tape.Token, parent_b: u64) -> (failed: bool) #no_bounds_check {
	context = h.ctx^
	if .Has_Attrs in r.fast_flags {
		if !xml_validate_pending_attrs(h, r, h.plan.attr_blocks[r.meta] - 1, t.lo, parent_b, is_choice = true) {
			failed = true
		}
	}
	xml_clear_pending_attrs(h)
	return failed
}

@(private)
on_value :: proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_impl(false, h, s, t)
}

@(private, cold)
on_value_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_impl(true, h, s, t)
}

@(private = "file")
on_value_impl :: #force_inline proc "contextless" ($XML: bool, h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if h.sp > 0 && .Is_Factored in h.frames[h.sp - 1].flags {
		when XML { return on_value_factored_xml(h, s, t) }
		return on_value_factored(h, s, t)
	}
	orig_r := (^Record)(uintptr(s.b) - size_of(Record))
	r := orig_r
	if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
	if .Held in r.flags {
		if h.sink == nil || h.quiet {
			disjoint_miss: bool
			r, disjoint_miss = redirect_held(h.plan, r, t.kind, true)
			if disjoint_miss { return fail_disjoint_arm(h, s, t, orig_r, r) }
		}
		if .Held in r.flags {
			if !h.quiet && r != orig_r && !(.Factored in r.flags && factor_for_token(&h.plan.uses[r.meta], t.kind) != nil && !h.no_factor && !h.judge_dups) {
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
			if fast_scalar_ok(r, t, h.is_binary) || r.rule_set == 0 {
				xml_pop_ns_ctx(h)
				return after_value(h, s), .Next
			}
			out, act := on_value_scalar_slow(h, s, t, r)
			xml_pop_ns_ctx(h)
			return out, act
		}
		if fast_scalar_ok(r, t, h.is_binary) || r.rule_set == 0 { return after_value(h, s), .Next }
		return on_value_scalar_slow(h, s, t, r)
	}
	when XML { return open_container_xml(h, s, t, r, is_choice = false) }
	return open_container(h, s, t, r, is_choice = false)
}

@(private = "file", cold)
fail_disjoint_arm :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, orig_owner, cur_owner: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	if h.xml_active {
		xml_clear_pending_attrs(h)
		xml_pop_ns(h)
	}
	u := &h.plan.uses[cur_owner.meta]
	kw := u.applies[0].keyword if len(u.applies) > 0 else "anyOf"
	alt_site := u.site if cur_owner.meta != orig_owner.meta else nil
	record_first_failure(h, .No_Arm, t.lo, kw, "", orig_owner, alt_site = alt_site)
	h.failed = true
	if can_stop_early(h) { return s, .Stop }
	if h.dups != .Refuse {
		h.skip_end = true
		return after_value(h, s), .Skip
	}
	return open_container(h, s, t, &h.plan.records[h.plan.nothing - 1], is_choice = false)
}

@(private = "file")
on_value_scalar_slow :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	l := &h.plan.leaves[r.rule_set - 1]
	if t.kind == .String && (t.spelling & tape.SPELLING_ASCII != 0) && (t.spelling & tape.SPELLING_DECODE == 0) && .String in l.kinds && l.pattern == nil && l.formats == {} && !l.has_enum {
		if u64(t.n) >= l.min_length && u64(t.n) <= l.max_length { return after_value(h, s), .Next }
	}
	if t.kind == .Number && !h.is_binary && l.fast && t.spelling != 0 && (t.spelling & ~u16(0x1F0)) == 0 && (.Number in l.kinds || .Integer in l.kinds) {
		if ((t.spelling >> 4) & 31) <= 18 && t.n > 0 {
			p := h.src[t.lo:][:t.n]
			neg := p[0] == '-'
			v := i64(0)
			for i := 1 if neg else 0; i < len(p); i += 1 {
				v = v * 10 + i64(p[i] - '0')
			}
			if neg { v = -v }
			if (!l.minimum.set || v > l.minimum.int || (v == l.minimum.int && !l.minimum.exclusive)) && (!l.maximum.set || v < l.maximum.int || (v == l.maximum.int && !l.maximum.exclusive)) {
				return after_value(h, s), .Next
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
	return after_value(h, s), .Next
}

@(private = "file")
on_value_factored :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_factored_impl(false, h, s, t)
}

@(private = "file", cold)
on_value_factored_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_factored_impl(true, h, s, t)
}

@(private = "file")
on_value_factored_impl :: #force_inline proc "contextless" ($XML: bool, h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	fo := factored_at(h, h.nf - 1)
	when XML {
		if !xml_check_pending_ns(h, t.lo) {
			xml_clear_pending_attrs(h)
			xml_pop_ns(h)
			fo.failed = fo.factor.all_parts
			fail_doomed_factored(h, fo)
			return s, .Stop
		}
	}
	is_arr := fo.factor.arr != nil
	if is_arr { h.frames[h.sp - 1].count += 1 }
	if t.kind != .Object && t.kind != .Array {
		doomed := factored_arr_scalar(h, fo, t) if is_arr else factored_scalar(h, fo, t)
		when XML {
			xml_clear_pending_attrs(h)
			xml_pop_ns(h)
		}
		if h.fatal != .None { return s, .Stop }
		if doomed {
			fail_doomed_factored(h, fo)
			return s, .Stop
		}
		return s, .Next
	}
	choice_rec: ^Record
	use_fork, for_elem, skip, doomed: bool
	if is_arr {
		choice_rec, use_fork, for_elem, skip, doomed = factored_arr_container(h, fo, t)
	} else {
		choice_rec, use_fork, skip, doomed = factored_container(h, fo, t)
	}
	if h.fatal != .None {
		when XML { xml_clear_pending_attrs(h); xml_pop_ns(h) }
		return s, .Stop
	}
	if doomed {
		when XML { xml_clear_pending_attrs(h); xml_pop_ns(h) }
		fail_doomed_factored(h, fo)
		return s, .Stop
	}
	if skip {
		when XML { xml_clear_pending_attrs(h); xml_pop_ns(h) }
		if h.dups != .Refuse {
			h.skip_end = true
			return s, .Skip
		}
		return open_container_impl(XML, h, s, t, &h.plan.records[h.plan.nothing - 1], is_choice = false)
	}
	if for_elem || use_fork {
		if !capture_start(h, fo.owner, t.lo, s.b, for_factor = !for_elem, fm = fo.active_member, for_arr_elem = for_elem) {
			return s, .Stop
		}
		if _, ok := capture_feed(h, t); !ok { return s, .Stop }
		return {s.a, u64(uintptr(&DEAD_RECORD)), s.c}, .Next
	}
	count_keys := fm_has_count_leaves(h.plan, fo.active_member, t.kind == .Object)
	if fo.collect_errors || need_closing_choice_sink(h, fo) { choice_sink_enter_open(h, fo, h.nf - 1) }
	return open_container_impl(XML, h, s, t, choice_rec, is_choice = true, count_keys = count_keys)
}

@(private = "file")
try_open_factored :: proc($XML: bool, h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record, is_choice: bool) -> (out: hook.Regs, act: hook.Action, opened: bool) {
	u := &h.plan.uses[r.meta]
	if .Factored in r.flags && !h.no_factor && !h.judge_dups {
		if fac := factor_for_token(u, t.kind); fac != nil {
			when XML {
				attr_failed := false
				if fac.attrs > 0 {
					if !xml_validate_pending_attrs(h, r, fac.attrs - 1, t.lo, s.b, is_choice = is_choice) {
						attr_failed = true
					}
				}
				xml_clear_pending_attrs(h)
				if h.fatal != .None { xml_pop_ns(h); return s, .Stop, true }
			}
			if factored_open(h, r, fac, t.lo) {
				when XML {
					if attr_failed {
						factored_at(h, h.nf - 1).failed = fac.all_parts
					}
				}
				f := frame_push_slot(h)
				if f == nil {
					h.nf -= 1
					factored_cleanup(h, factored_at(h, h.nf))
					when XML { xml_pop_ns(h) }
					return s, .Stop, true
				}
				when XML {
					has_ns := xml_take_has_ns_ctx(h)
					f^ = {flags = flag_if(t.kind == .Object, .Is_Object) + {.Is_Factored} + flag_if(is_choice, .Is_Choice) + flag_if(t.kind == .Object, .Xml_Check) + flag_if(has_ns, .Has_Xml_Ns), owner = r, parent_b = s.b, open_at = t.lo, tracker_idx = -1}
					if t.kind == .Object && fac.cm > 0 {
						if !xml_cm_push(h, h.sp, fac.cm - 1) {
							h.sp -= 1
							h.nf -= 1
							factored_cleanup(h, factored_at(h, h.nf))
							if has_ns { xml_pop_ns(h) }
							return s, .Stop, true
						}
					}
				} else {
					f^ = {flags = flag_if(t.kind == .Object, .Is_Object) + {.Is_Factored} + flag_if(is_choice, .Is_Choice), owner = r, parent_b = s.b, open_at = t.lo, tracker_idx = -1}
				}
				if is_choice { h.choice_depth += 1 }
				return {s.a, u64(uintptr(&DEAD_RECORD)), s.c}, .Next, true
			}
			if h.fatal != .None {
				when XML { xml_pop_ns(h) }
				return s, .Stop, true
			}
		}
	}
	return s, .Next, false
}

@(private = "file")
on_value_held :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_held_impl(false, h, s, t, r)
}

@(private = "file", cold)
on_value_held_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_held_impl(true, h, s, t, r)
}

@(private = "file")
on_value_held_impl :: #force_inline proc "contextless" ($XML: bool, h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	if h.dups == .Group && !h.in_doc_group && t.kind == .Object {
		h.need_reread = true
		return s, .Stop
	}
	if out, act, opened := try_open_factored(XML, h, s, t, r, false); opened { return out, act }
	if t.kind != .Object && t.kind != .Array {
		passed := eval_held_scalar(h, r, t)
		when XML {
			xml_clear_pending_attrs(h)
			xml_pop_ns(h)
		}
		if !passed {
			h.failed = true
			if can_stop_early(h) { return s, .Stop }
		}
		if h.fatal != .None { return s, .Stop }
		return after_value(h, s), .Next
	}
	if !capture_start(h, r, t.lo, s.b) { return s, .Stop }
	if _, ok := capture_feed(h, t); !ok { return s, .Stop }
	return {s.a, u64(uintptr(&DEAD_RECORD)), s.c}, .Next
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

@(private, cold)
open_container_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record, is_choice: bool, count_keys := false) -> (hook.Regs, hook.Action) #no_bounds_check {
	return open_container_impl(true, h, s, t, r, is_choice, count_keys)
}

@(private = "file")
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
		if want not_in l.kinds || l.has_enum {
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
		return after_value(h, s), .Skip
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
@(private = "file")
container_entry :: #force_inline proc "contextless" (h: ^Checker, r: ^Record, is_obj: bool) -> (in_seq: bool, next_b: u64) #no_bounds_check {
	if !is_obj { return false, u64(uintptr(&h.plan.records[h.plan.uses[r.meta].items])) }
	in_seq = .Has_Keys not_in r.flags && !h.judge_dups && r.members_u16 > 0 && h.dups != .Refuse && h.dups != .Group
	return in_seq, u64(uintptr(r.first)) if in_seq else u64(uintptr(&DEAD_RECORD))
}

@(private = "file", cold)
open_choice_held_cold :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	return open_choice_held_cold_impl(false, h, s, t, r)
}

@(private = "file", cold)
open_choice_held_cold_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	return open_choice_held_cold_impl(true, h, s, t, r)
}

@(private = "file")
open_choice_held_cold_impl :: #force_inline proc "contextless" ($XML: bool, h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	if out, act, opened := try_open_factored(XML, h, s, t, r, true); opened { return out, act }
	outer_fo := factored_at(h, h.nf - 1)
	if outer_fo.collect_errors || outer_fo.choice_sink_entered {
		choice_sink_restore_fo(h, outer_fo)
		outer_fo.choice_sink_entered = false
	}
	if !capture_start(h, r, t.lo, s.b, for_factor = true, fm = outer_fo.active_member) { return s, .Stop }
	if _, ok := capture_feed(h, t); !ok { return s, .Stop }
	return {s.a, u64(uintptr(&DEAD_RECORD)), s.c}, .Next
}

@(private = "file", cold)
open_container_type_err :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record, l: ^rules.Leaf, is_obj, is_choice, count_keys: bool) -> (hook.Regs, hook.Action, bool) #no_bounds_check {
	context = h.ctx^
	if !is_choice || (h.sink != nil && !h.quiet) {
		err_owner, alt_site := resolve_err_owner(h, r, s.b, is_choice)
		emit_leaf_failures(h, l, rules.judge_container(l, .Object if is_obj else .Array), t.lo, err_owner, is_obj, alt_site)
		if !is_choice { h.failed = true }
	}
	if is_choice {
		fo := factored_at(h, h.nf - 1)
		saved_fm := fo.active_member if count_keys else nil
		if settle_choice(h, fo, true) { return s, .Stop, true }
		if saved_fm != nil {
			fo = factored_at(h, h.nf - 1)
			fo.active_member, fo.active_choice, fo.active_closing = saved_fm, -1, -1
			out: hook.Regs
			act: hook.Action
			if h.xml_active {
				out, act = open_container_xml(h, s, t, &h.plan.records[h.plan.nothing - 1], is_choice = true, count_keys = true)
			} else {
				out, act = open_container(h, s, t, &h.plan.records[h.plan.nothing - 1], is_choice = true, count_keys = true)
			}
			return out, act, true
		}
		if h.dups != .Refuse {
			h.skip_end = true
			return s, .Skip, true
		}
		out, act := open_container(h, s, t, &h.plan.records[h.plan.nothing - 1], is_choice = false)
		return out, act, true
	} else if can_stop_early(h) {
		return s, .Stop, true
	}
	return s, .Next, false
}

// ============================================================================
// Container close (`on_end`)
// ============================================================================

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
		if .Is_Choice in f.flags && h.nf > 0 { return finish_choice_close_ctx(h, f, s, false) }
		return after_value(h, {s.a, f.parent_b, s.c}), .Next
	}
	return on_end_settle_cold(h, f, s, t)
}

@(private = "file")
finish_choice_close_ctx :: #force_no_inline proc "contextless" (h: ^Checker, f: ^Frame, s: hook.Regs, choice_failed: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	return finish_choice_close(h, f, s, choice_failed)
}

@(private = "file", cold)
on_end_cold :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	s := s
	if .Is_Group_Array in h.frames[h.sp - 1].flags {
		act: hook.Action
		s, act = close_group_array(h, s, t.lo)
		if act == .Stop || h.fatal != .None { return s, .Stop }
		if h.sp == 0 { return s, .Next }
	}
	h.sp -= 1
	f := &h.frames[h.sp]
	if .Has_Xml_Ns in f.flags { xml_pop_ns(h) }
	if .Xml_Check in f.flags {
		if out_s, out_act, handled := on_end_xml_cold(h, f, s); handled {
			return out_s, out_act
		}
	}
	if .Key_Owned in f.flags {
		delete(f.key_name, h.scratch)
		f.flags -= {.Key_Owned}
	}
	defer if len(f.seen_wide) > 0 {
		delete(f.seen_wide, h.scratch)
		f.seen_wide = nil
	}
	if .Has_Tracker in f.flags { close_tracker(h) }
	if .Is_Factored in f.flags {
		if .Is_Choice in f.flags { h.choice_depth -= 1 }
		closing_fo := factored_at(h, h.nf - 1)
		closing_factor, inner_cnt := closing_fo.factor, closing_fo.seen_count
		fo_doc, fo_doc_node := closing_fo.doc, closing_fo.doc_node
		owner, open_at, closing_failed, cflags := factored_close(h)
		if h.fatal != .None { return s, .Stop }
		passed := .Passed in cflags
		emitted := .Emitted in cflags
		arr_uniq_fail := .Arr_Unique_Failed in cflags
		uneval_only_fail := .Uneval_Only_Fail in cflags
		if !passed && !emitted && !h.quiet && (h.sink != nil || (!h.first_recorded && (closing_factor.direct_errors || uneval_only_fail || (closing_factor.has_replay_op && circuit_fail_needs_replay(closing_factor, closing_failed))))) {
			inst_owner, _ := resolve_err_owner(h, owner, f.parent_b, .Is_Choice in f.flags)
			orig_owner := inst_owner if inst_owner != owner else nil
			if fo_doc != nil {
				emitted = replay_factored(h, owner, inst_owner, orig_owner, fo_doc, fo_doc_node, 0, 0)
			} else if h.subwalk_fn != nil && t.lo < u64(len(h.src)) && t.lo >= open_at {
				emitted = replay_factored(h, owner, inst_owner, orig_owner, nil, 0, open_at, t.lo + 1)
			}
			if h.fatal != .None { return s, .Stop }
			if h.need_reread {
				if .Is_Choice in f.flags && h.nf > 0 {
					outer_fo := factored_at(h, h.nf - 1)
					choice_sink_restore_fo(h, outer_fo, outer_fo.saved_quiet)
				}
				return s, .Stop
			}
			if !emitted && (h.sink != nil || h.parent == nil) {
				if .Is_Choice in f.flags && h.nf > 0 {
					outer_fo := factored_at(h, h.nf - 1)
					choice_sink_restore_fo(h, outer_fo, outer_fo.saved_quiet)
				}
				h.need_reread, h.reread_runs = true, true
				return s, .Stop
			}
		}
		if .Is_Choice in f.flags && h.nf > 0 {
			outer_fo := factored_at(h, h.nf - 1)
			finish_choice_leaf_counts(h, outer_fo, .Is_Object in f.flags, inner_cnt, open_at)
			if settle_choice(h, outer_fo, !passed) { return s, .Stop }
			return {s.a, f.parent_b, s.c}, .Next
		}
		if !passed {
			h.failed = true
			if !emitted && h.sink != nil && !h.quiet {
				h.need_reread, h.reread_runs = true, true
				return s, .Stop
			}
			if !emitted {
				err_owner, alt_site := resolve_err_owner(h, owner, f.parent_b, .Is_Choice in f.flags)
				if arr_uniq_fail {
					record_first_failure(h, .Not_Unique, open_at, "uniqueItems", "", err_owner, alt_site = alt_site)
				} else {
					kind, kw := factored_circuit_first_err(closing_factor, closing_failed)
					record_first_failure(h, kind, open_at, kw, "", err_owner, alt_site = alt_site)
				}
			}
			if can_stop_early(h) { return s, .Stop }
		}
		return after_value(h, {s.a, f.parent_b, s.c}), .Next
	}
	if .Is_Object in f.flags && .In_Seq in f.flags && !flush_sequential(h, f, s.b) { return s, .Stop }
	return on_end_settle_cold(h, f, s, t)
}

@(private = "file")
on_end_settle_cold :: #force_no_inline proc "contextless" (h: ^Checker, f: ^Frame, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	defer if len(f.seen_wide) > 0 {
		delete(f.seen_wide, h.scratch)
		f.seen_wide = nil
	}
	owner := f.owner
	err_owner, alt_site := resolve_err_owner(h, owner, f.parent_b, .Is_Choice in f.flags)
	choice_failed := false
	emit_here := .Is_Choice not_in f.flags || (h.sink != nil && !h.quiet)

	if .Is_Object in f.flags {
		if .Counted in owner.flags {
			l := &h.plan.leaves[owner.rule_set - 1]
			if fails := rules.judge_count(f.count, l.min_members, l.max_members); fails != {} {
				choice_failed = true
				if emit_here {
					emit_leaf_failures(h, l, fails, f.open_at, err_owner, true, alt_site)
					h.failed = true
					if .Is_Choice not_in f.flags && can_stop_early(h) { return s, .Stop }
				}
			}
		}
		if .Required in owner.flags {
			m := &h.plan.meta[owner.meta]
			check_missing :: proc(h: ^Checker, f: ^Frame, m: ^Meta, idx: i32, kw: string, err_owner: ^Record, alt_site: []tape.Step, emit_here: bool, choice_failed: ^bool) -> bool {
				if frame_is_seen(f, idx) { return false }
				choice_failed^ = true
				if emit_here {
					emit_or_first(h, .Missing_Field, f.open_at, kw, h.plan.meta[m.block + idx].name, err_owner, alt_site = alt_site)
					h.failed = true
					return .Is_Choice not_in f.flags && can_stop_early(h)
				}
				return false
			}
			if m.members > 0 && (m.members > 64 || (f.seen_mask & m.required_mask) != m.required_mask) {
				for req_idx in h.plan.meta[m.block + m.members].required {
					if check_missing(h, f, m, req_idx, "required", err_owner, alt_site, emit_here, &choice_failed) {
						return s, .Stop
					}
				}
			}
			if .Has_Deps in owner.fast_flags {
				for req in h.plan.uses[owner.meta].requires {
					if frame_is_seen(f, req.trigger) {
						for want_idx in req.wants {
							if check_missing(h, f, m, want_idx, req.keyword, err_owner, alt_site, emit_here, &choice_failed) {
								return s, .Stop
							}
						}
					}
				}
			}
		}
		if h.failed && .Is_Choice not_in f.flags && can_stop_early(h) { return s, .Stop }
	} else if .Pure_Array not_in owner.fast_flags && owner.rule_set > 0 {
		l := &h.plan.leaves[owner.rule_set - 1]
		if fails := rules.judge_count(f.count, l.min_items, l.max_items); fails != {} {
			choice_failed = true
			if emit_here {
				emit_leaf_failures(h, l, fails, f.open_at, err_owner, false, alt_site)
				h.failed = true
				if .Is_Choice not_in f.flags && can_stop_early(h) { return s, .Stop }
			}
		}
	}
	if .Is_Choice in f.flags && h.nf > 0 { return finish_choice_close(h, f, s, choice_failed) }
	return after_value(h, {s.a, f.parent_b, s.c}), .Next
}

@(private)
record_choice_span :: proc(h: ^Checker, outer_fo: ^Factored_Open) {
	if !outer_fo.collect_errors || outer_fo.active_member == nil || outer_fo.active_choice < 0 { return }
	if end := len(outer_fo.choice_sink.entries); end > int(outer_fo.choice_mark) {
		factored_buf_err(h, outer_fo, Factored_Err{
			kind = .Choice_Span, no_emit_mask = outer_fo.factor.no_emit_mask,
			choice_from = int(outer_fo.choice_mark), choice_to = end, base_kw_len = int(outer_fo.choice_base_kw),
			sites = outer_fo.active_member.choices[outer_fo.active_choice].sites,
		})
	}
}

@(private = "file")
finish_choice_close :: proc(h: ^Checker, f: ^Frame, s: hook.Regs, choice_failed: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	// Only the count is read past a choice close, so the run is counted without marking a seen set on the popped frame.
	if .Is_Object in f.flags && .In_Seq in f.flags {
		start, end, _ := sequential_run(h, f, s.b)
		if end > start { f.count += u64(end - start) }
	}
	h.choice_depth -= 1
	failed_here := choice_failed || h.failed
	h.failed = .Saved_Failed in f.flags
	outer_fo := factored_at(h, h.nf - 1)
	finish_choice_leaf_counts(h, outer_fo, .Is_Object in f.flags, f.count, f.open_at)
	if h.fatal != .None { return s, .Stop }
	if settle_choice(h, outer_fo, failed_here) { return s, .Stop }
	return {s.a, f.parent_b, s.c}, .Next
}

// Ends the choice `fo` has open: marks its parts failed when `failed`, records its error span, and reports whether the
// factored circuit is now doomed.
@(private = "file", cold)
settle_closing_choice :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, failed: bool) -> bool {
	ci := int(fo.active_closing)
	if failed {
		fm_evals := fo.active_member.evals if fo.active_member != nil else u64(0)
		cur_key, cur_owned, elem_idx := value_place(h, fo)
		end := len(fo.choice_sink.entries) if fo.choice_sink.arena_ready else 0
		record_uneval_choice_fail(h, fo, ci, fm_evals, elem_idx, cur_key, cur_owned, int(fo.choice_mark), end, int(fo.choice_base_kw))
	}
	if fo.collect_errors || fo.choice_sink_entered {
		choice_sink_restore_fo(h, fo)
		fo.choice_sink_entered = false
	}
	fo.active_member, fo.active_choice, fo.active_closing = nil, -1, -1
	return h.fatal != .None
}

@(private)
settle_choice :: proc(h: ^Checker, fo: ^Factored_Open, failed: bool) -> (doomed: bool) {
	if fo.active_closing >= 0 { return settle_closing_choice(h, fo, failed) }
	if failed && fo.active_member != nil && fo.active_choice >= 0 {
		fo.failed |= fo.active_member.choices[fo.active_choice].parts
	}
	if fo.collect_errors {
		record_choice_span(h, fo)
		choice_sink_restore_fo(h, fo)
	}
	fo.active_member, fo.active_choice = nil, -1
	if h.fatal != .None { return true }
	if can_doom_factored(h, fo.factor, fo.failed) {
		fail_doomed_factored(h, fo)
		return true
	}
	return false
}

@(private)
can_stop_early :: #force_inline proc "contextless" (h: ^Checker) -> bool {
	// A document walk reads each distinct member once, so only a stream must wait for a later duplicate.
	return (h.sink == nil || h.quiet) && h.choice_depth == 0 && !((h.dups == .Group || h.dups == .Last && !stops_under_last(h)) && !h.judge_dups && !h.on_doc && h.sp > 0 && .Is_Object in h.frames[h.sp - 1].flags && .Is_Factored not_in h.frames[h.sp - 1].flags)
}

// A first read with no sink stops at its first failure under `.Last` too. `check_stream` then walks the input once
// more for repeated keys only, and judges it again only when a key repeats. A sub-check judges every key.
@(private)
stops_under_last :: #force_inline proc "contextless" (h: ^Checker) -> bool {
	return h.parent == nil && h.sink == nil && !h.quiet && !h.no_factor && !h.on_doc
}

// The walk `check_stream` makes after a check stopped under `.Last` with objects open. Only a repeated key of a container
// open at the stop, `h.frames[:h.sp]`, can take the failure back, so the walk records their keys and skips every other
// container. `reached` short of `h.sp` means a frame was not met, and the check reads again.
@(private)
Repeat_Probe :: struct {
	keys:    hook.Open_Keys,
	entered: int,
	reached: int,
	skipped: bool,
}

@(private = "file")
repeat_probe_step :: proc "contextless" (h: ^Checker, p: ^Repeat_Probe, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	if t.role == .Key {
		if p.entered > 0 && .Is_Object in h.frames[p.entered - 1].flags { hook.open_keys_key(&p.keys, t) }
		return s, .Next
	}
	#partial switch t.kind {
	case .End:
		if p.skipped {
			p.skipped = false
			return s, .Next
		}
		hook.open_keys_close(&p.keys)
		p.entered -= 1
		return s, .Stop if p.keys.repeat != hook.NO_REPEAT || p.keys.refused != nil else .Next
	case .Object, .Array:
		if p.entered < h.sp && t.lo == h.frames[p.entered].open_at {
			p.entered += 1
			p.reached = max(p.reached, p.entered)
			hook.open_keys_open(&p.keys)
			return s, .Next
		}
		p.skipped = true
		return s, .Skip
	}
	return s, .Next
}

// Whether a walk left an object open, as only a stopped one does, whose later repeat of a key could take back a
// failure under `.Last`.
@(private)
object_open :: proc "contextless" (h: ^Checker) -> bool #no_bounds_check {
	for f in h.frames[:h.sp] {
		if .Is_Object in f.flags { return true }
	}
	return false
}

@(private)
collects_markup :: #force_inline proc "contextless" (h: ^Checker, r: ^Record) -> bool #no_bounds_check {
	if r == nil || .Held in r.flags { return false }
	if r.rule_set == 0 { return .Inside in r.flags }
	l := &h.plan.leaves[r.rule_set - 1]
	return l.kinds - {.Null} == {.Array} || (l.kinds == rules.EVERY_KIND && (.Inside in r.flags || l.min_items > 0 || l.max_items < max(u64)))
}

@(private)
collects_markup_any :: proc(h: ^Checker, r: ^Record) -> bool {
	if r == nil { return false }
	if .Held not_in r.flags { return collects_markup(h, r) }
	idx := i32(r.meta)
	if !record_accepts_kind(h.plan, idx, .Array, 0) { return false }
	for k in ([?]rules.Kind{.Object, .String, .Number, .Integer, .Bool}) {
		if record_accepts_kind(h.plan, idx, k, 0) { return false }
	}
	return true
}

@(private)
fm_collects_markup :: proc(h: ^Checker, fm: ^Factor_Member) -> bool {
	if fm == nil || fm.table != nil || (len(fm.leaves) == 0 && len(fm.choices) == 0) { return false }
	for fl in fm.leaves {
		if h.plan.leaves[fl.leaf - 1].kinds - {.Null} != {.Array} { return false }
	}
	for ch in fm.choices {
		if !collects_markup_any(h, &h.plan.records[ch.record]) { return false }
	}
	return true
}

@(private = "file")
open_group_array :: proc(h: ^Checker, s: hook.Regs, at: u64, r: ^Record, key_name: string, clone_key: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	if depth_exceeded(h) { return s, .Stop }
	stored_key, owned := key_name, false
	if clone_key {
		cp, cerr := strings.clone(key_name, h.scratch)
		if cerr != nil {
			h.fatal = .No_Memory
			return s, .Stop
		}
		stored_key, owned = cp, true
	}
	f := frame_push_slot(h)
	if f == nil {
		if owned { delete(stored_key, h.scratch) }
		return s, .Stop
	}
	f^ = {flags = ({.Is_Group_Array, .Key_Owned} if owned else {.Is_Group_Array}) + flag_if(h.xml_active, .Xml_Check), owner = r, parent_b = s.b, open_at = at, key_name = stored_key, tracker_idx = -1}
	return {s.a, u64(uintptr(&h.plan.records[h.plan.uses[r.meta].items])), s.c}, .Next
}

@(private = "file")
close_group_array :: proc(h: ^Checker, s: hook.Regs, at: u64) -> (hook.Regs, hook.Action) #no_bounds_check {
	h.sp -= 1
	f := &h.frames[h.sp]
	if .Has_Xml_Ns in f.flags { xml_pop_ns(h) }
	if .Xml_Check in f.flags { xml_clear_pending_attrs(h) }
	if .Key_Owned in f.flags {
		delete(f.key_name, h.scratch)
		f.flags -= {.Key_Owned}
	}
	owner := f.owner
	if owner.rule_set > 0 {
		l := &h.plan.leaves[owner.rule_set - 1]
		if fails := rules.judge_count(f.count, l.min_items, l.max_items); fails != {} {
			emit_leaf_failures(h, l, fails, f.open_at, owner, false)
			h.failed = true
			if can_stop_early(h) { return s, .Stop }
		}
	}
	return after_value(h, {s.a, f.parent_b, s.c}), .Next
}

@(private)
after_value :: #force_inline proc "contextless" (h: ^Checker, s: hook.Regs) -> hook.Regs #no_bounds_check {
	if s.b == 0 || s.b == u64(uintptr(&DEAD_RECORD)) { return s }
	r := (^Record)(uintptr(s.b) - size_of(Record))
	return {s.a, s.b + size_of(Record), s.c} if .Step in r.flags else s
}

