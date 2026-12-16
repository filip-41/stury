// Cold streaming hook paths: key cold paths, capture step, XML value/container hooks, factored/held entry, and container type errors.
package check

import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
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

@(private)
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

@(private)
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

@(private)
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

@(private, cold)
on_value_xml_wc_resolve :: #force_no_inline proc "contextless" (h: ^Checker, at: u64) -> (wc_rec: ^Record, stop: bool) {
	context = h.ctx^
	wc_ok, rec := xml_check_pending_wc(h, at)
	if !wc_ok {
		h.failed = true
		if h.fatal != .None || can_stop_early(h) {
			xml_clear_pending_attrs(h)
			xml_pop_ns(h)
			return nil, true
		}
		return nil, false
	}
	return rec, h.fatal != .None
}

@(private, cold)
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

@(private, cold)
xml_pop_ns_ctx :: #force_no_inline proc "contextless" (h: ^Checker) {
	context = h.ctx^
	xml_pop_ns(h)
}

@(private, cold)
xml_take_has_ns_ctx :: #force_no_inline proc "contextless" (h: ^Checker) -> bool {
	if xs := h.xml_state; xs != nil && xs.pending_has_ns {
		xs.pending_has_ns = false
		return true
	}
	return false
}

@(private, cold)
open_container_xml_choice_attrs :: #force_no_inline proc "contextless" (h: ^Checker, r: ^Record, t: tape.Token, parent_b: u64) -> (failed: bool) #no_bounds_check {
	context = h.ctx^
	if h.plan.has_xml_ids {
		xml_staged_push_sp(h, h.sp)
		if h.fatal != .None {
			xml_clear_pending_attrs(h)
			return true
		}
	}
	if .Has_Attrs in r.fast_flags {
		if !xml_validate_pending_attrs(h, r, h.plan.attr_blocks[r.meta] - 1, t.lo, parent_b, is_choice = true) {
			failed = true
		}
	}
	xml_clear_pending_attrs(h)
	return failed
}

@(private, cold)
on_value_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_impl(true, h, s, t)
}

@(private, cold)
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

@(private)
on_value_factored :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_factored_impl(false, h, s, t)
}

@(private, cold)
on_value_factored_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_factored_impl(true, h, s, t)
}

@(private = "file")
on_value_factored_impl :: #force_inline proc "contextless" ($XML: bool, h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	fo := factored_at(h, h.nf - 1)
	when XML {
		if xml_has_pending_wc(h) {
			wc_ok, wc_rec := xml_check_pending_wc(h, t.lo)
			if !wc_ok {
				xml_clear_pending_attrs(h)
				xml_pop_ns(h)
				fo.failed = fo.factor.all_parts
				fail_doomed_factored(h, fo)
				return s, .Stop
			}
			if wc_rec != nil {
				if t.kind != .Object && t.kind != .Array {
					if .Has_Attrs in wc_rec.fast_flags {
						if !xml_validate_pending_attrs(h, wc_rec, h.plan.attr_blocks[wc_rec.meta] - 1, t.lo, s.b) {
							xml_clear_pending_attrs(h)
							xml_pop_ns(h)
							fo.failed = fo.factor.all_parts
							fail_doomed_factored(h, fo)
							return s, .Stop
						}
					}
					xml_clear_pending_attrs(h)
					sok := scalar_passes_record(h, i32(wc_rec.meta), t)
					xml_pop_ns(h)
					if h.fatal != .None { return s, .Stop }
					if !sok {
						fo.failed = fo.factor.all_parts
						fail_doomed_factored(h, fo)
						return s, .Stop
					}
					return s, .Next
				}
				return open_container_impl(true, h, s, t, wc_rec, is_choice = false)
			}
		}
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
				speculative_xml := h.plan.has_xml_ids && (is_choice || !fac.direct_errors || xml_in_speculative_scope(h))
				if speculative_xml {
					xml_staged_push_sp(h, h.sp)
					if h.fatal != .None {
						xml_clear_pending_attrs(h)
						xml_pop_ns(h)
						return s, .Stop, true
					}
				}
				attr_failed := false
				if fac.attrs > 0 {
					if !xml_validate_pending_attrs(h, r, fac.attrs - 1, t.lo, s.b, is_choice = is_choice) {
						attr_failed = true
					}
				}
				xml_clear_pending_attrs(h)
				if h.fatal != .None {
					if speculative_xml { xml_staged_rollback_to_sp(h, h.sp) }
					xml_pop_ns(h)
					return s, .Stop, true
				}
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
					when XML {
						if speculative_xml { xml_staged_rollback_to_sp(h, h.sp) }
						xml_pop_ns(h)
					}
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
							if speculative_xml { xml_staged_rollback_to_sp(h, h.sp) }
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
			when XML {
				if speculative_xml { xml_staged_rollback_to_sp(h, h.sp) }
			}
			if h.fatal != .None {
				when XML { xml_pop_ns(h) }
				return s, .Stop, true
			}
		}
	}
	return s, .Next, false
}

@(private)
on_value_held :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	return on_value_held_impl(false, h, s, t, r)
}

@(private, cold)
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

@(private, cold)
open_container_xml :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record, is_choice: bool, count_keys := false) -> (hook.Regs, hook.Action) #no_bounds_check {
	return open_container_impl(true, h, s, t, r, is_choice, count_keys)
}

@(private, cold)
open_choice_held_cold :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	return open_choice_held_cold_impl(false, h, s, t, r)
}

@(private, cold)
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

@(private, cold)
open_container_type_err :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token, r: ^Record, l: ^rules.Leaf, is_obj, is_choice, count_keys: bool) -> (hook.Regs, hook.Action, bool) #no_bounds_check {
	context = h.ctx^
	if !is_choice || (h.sink != nil && !h.quiet) {
		err_owner, alt_site := resolve_err_owner(h, r, s.b, is_choice)
		emit_leaf_failures(h, l, rules.judge_container(l, .Object if is_obj else .Array), t.lo, err_owner, is_obj, alt_site)
		if !is_choice { h.failed = true }
	}
	if is_choice {
		if h.xml_active && h.plan.has_xml_ids {
			xml_staged_rollback_to_sp(h, h.sp)
		}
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
