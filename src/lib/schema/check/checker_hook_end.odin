// Cold container close (`on_end_cold`), choice settlement, `refusing_hook`, repeat probe, and markup group-array helpers.
package check

import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// The walk gives this hook every token, as every key needs tracking under `.Refuse`, so the hook keeps from the checker
// what a walk with `.Skips` would not have given it.
refusing_hook :: #force_inline proc "contextless" (h: ^Refusing_Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if t.role > .Key {
		if h.checker.xml_active && h.skip.mode == .None && t.role == .Attribute { return on_xml_attr(&h.checker, s, t) }
		return s, .Next
	}
	if h.checker.dups == .Refuse {
		k := &h.open_keys
		hook.open_keys_token(k, t)
		if k.refused != nil { return s, .Stop }
		if h.spent || k.repeat != hook.NO_REPEAT {
			if !h.spent { h.spent = true }
			return {s.a, u64(uintptr(&DEAD_RECORD)), s.c}, .Next
		}
	}
	if h.skip.mode != .None && hook.skip_gate_withheld(&h.skip, t) { return s, .Next }
	out, act := checker_step(&h.checker, s, t)
	if h.checker.fatal != .None { return out, .Stop }
	#partial switch act {
	case .Stop:
		if h.checker.dups != .Refuse { return out, .Stop }
		h.spent = true
		return {out.a, u64(uintptr(&DEAD_RECORD)), out.c}, .Next
	case .Skip, .Rest:
		hook.skip_gate_record(&h.skip, act, t)
		return out, .Next
	}
	return out, act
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

@(private)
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

@(private)
release_frame_scratch :: #force_inline proc(h: ^Checker, f: ^Frame) {
	if .Key_Owned in f.flags {
		delete(f.key_name, h.scratch)
		f.flags -= {.Key_Owned}
	}
	if len(f.seen_wide) > 0 {
		delete(f.seen_wide, h.scratch)
		f.seen_wide = nil
	}
	if .Has_Tracker in f.flags {
		close_tracker(h)
		f.flags -= {.Has_Tracker}
	}
}

@(private, cold)
on_end_cold :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	s := s
	if .Is_Group_Array in h.frames[h.sp - 1].flags {
		act: hook.Action
		s, act = close_group_array(h, s)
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
	if .Is_Factored in f.flags {
		release_frame_scratch(h, f)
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
			} else if close_end := t.lo + u64(t.n); h.subwalk_fn != nil && close_end <= u64(len(h.src)) && close_end > open_at {
				emitted = replay_factored(h, owner, inst_owner, orig_owner, nil, 0, open_at, close_end)
			}
			if h.fatal != .None { return s, .Stop }
			if h.need_reread || (!emitted && (h.sink != nil || h.parent == nil)) {
				if h.xml_active && h.plan.has_xml_ids { xml_staged_rollback_to_sp(h, h.sp) }
				if .Is_Choice in f.flags && h.nf > 0 {
					outer_fo := factored_at(h, h.nf - 1)
					choice_sink_restore_fo(h, outer_fo, outer_fo.saved_quiet)
				}
				if !h.need_reread { h.need_reread, h.reread_runs = true, true }
				return s, .Stop
			}
		}
		if .Is_Choice in f.flags && h.nf > 0 {
			outer_fo := factored_at(h, h.nf - 1)
			finish_choice_leaf_counts(h, outer_fo, .Is_Object in f.flags, inner_cnt, open_at)
			if h.xml_active && h.plan.has_xml_ids {
				xml_staged_settle_sp(h, h.sp, passed && h.fatal == .None && !h.need_reread)
			}
			if settle_choice(h, outer_fo, !passed) { return s, .Stop }
			return {s.a, f.parent_b, s.c}, .Next
		}
		if h.xml_active && h.plan.has_xml_ids {
			xml_staged_settle_sp(h, h.sp, passed && h.fatal == .None && !h.need_reread)
		}
		if !passed {
			h.failed = true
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
		return after_value({s.a, f.parent_b, s.c}), .Next
	}
	if .Key_Owned in f.flags {
		delete(f.key_name, h.scratch)
		f.flags -= {.Key_Owned}
	}
	if .Has_Tracker in f.flags {
		close_tracker(h)
		f.flags -= {.Has_Tracker}
	}
	if .Is_Object in f.flags && .In_Seq in f.flags && !flush_sequential(h, f, s.b) { return s, .Stop }
	return on_end_settle_cold(h, f, s)
}

@(private = "file")
judge_array_count :: #force_inline proc(h: ^Checker, f: ^Frame, owner: ^Record, err_owner: ^Record, alt_site: []tape.Step, emit_here: bool) -> (failed, stop: bool) {
	if owner.rule_set == 0 { return false, false }
	l := &h.plan.leaves[owner.rule_set - 1]
	fails := rules.judge_count(f.count, l.min_items, l.max_items)
	if fails == {} { return false, false }
	if emit_here {
		emit_leaf_failures(h, l, fails, f.open_at, err_owner, false, alt_site)
		h.failed = true
		if .Is_Choice not_in f.flags && can_stop_early(h) { return true, true }
	}
	return true, false
}

@(private)
on_end_settle_cold :: #force_no_inline proc "contextless" (h: ^Checker, f: ^Frame, s: hook.Regs) -> (hook.Regs, hook.Action) #no_bounds_check {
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
			need_req := m.members > 0 && (m.members > 64 || (f.seen_mask & m.required_mask) != m.required_mask)
			if need_req || .Has_Deps in owner.fast_flags {
				is_choice := .Is_Choice in f.flags
				failed, stop := check_object_required(h, f, owner, err_owner, f.open_at, alt_site, emit_here, !is_choice && can_stop_early(h))
				if failed { choice_failed = true }
				if stop { return s, .Stop }
			}
		}
		if h.failed && .Is_Choice not_in f.flags && can_stop_early(h) { return s, .Stop }
	} else if .Pure_Array not_in owner.fast_flags {
		failed, stop := judge_array_count(h, f, owner, err_owner, alt_site, emit_here)
		if failed { choice_failed = true }
		if stop { return s, .Stop }
	}
	if .Is_Choice in f.flags && h.nf > 0 { return finish_choice_close(h, f, s, choice_failed) }
	return after_value({s.a, f.parent_b, s.c}), .Next
}

@(private)
check_object_required :: #force_no_inline proc(h: ^Checker, f: ^Frame, owner, err_owner: ^Record, at: u64, alt_site: []tape.Step, emit_here, stop_on_fail: bool) -> (failed: bool, stop: bool) {
	m := &h.plan.meta[owner.meta]
	check_missing :: proc(h: ^Checker, f: ^Frame, m: ^Meta, idx: i32, kw: string, err_owner: ^Record, at: u64, alt_site: []tape.Step, emit_here, stop_on_fail: bool, failed: ^bool) -> bool {
		if frame_is_seen(f, idx) { return false }
		failed^ = true
		if emit_here {
			emit_or_first(h, .Missing_Field, at, kw, h.plan.meta[m.block + idx].name, err_owner, alt_site = alt_site)
			h.failed = true
			return stop_on_fail
		}
		return false
	}
	if m.members > 0 && (m.members > 64 || (f.seen_mask & m.required_mask) != m.required_mask) {
		for req_idx in h.plan.meta[m.block + m.members].required {
			if check_missing(h, f, m, req_idx, "required", err_owner, at, alt_site, emit_here, stop_on_fail, &failed) {
				return true, true
			}
		}
	}
	if .Has_Deps in owner.fast_flags {
		for req in h.plan.uses[owner.meta].requires {
			if frame_is_seen(f, req.trigger) {
				for want_idx in req.wants {
					if check_missing(h, f, m, want_idx, req.keyword, err_owner, at, alt_site, emit_here, stop_on_fail, &failed) {
						return true, true
					}
				}
			}
		}
	}
	return failed, false
}

@(private = "file")
record_choice_span :: proc(h: ^Checker, outer_fo: ^Factored_Open) {
	if !outer_fo.collect_errors || outer_fo.active_member == nil || outer_fo.active_choice < 0 { return }
	finish_choice_span(h, outer_fo, int(outer_fo.choice_mark), int(outer_fo.choice_base_kw), outer_fo.active_member.choices[outer_fo.active_choice].sites, true, nil)
}

@(private)
finish_choice_close :: #force_no_inline proc "contextless" (h: ^Checker, f: ^Frame, s: hook.Regs, choice_failed: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	// Only the count is read past a choice close, so the run is counted without marking a seen set on the popped frame.
	if .Is_Object in f.flags && .In_Seq in f.flags {
		start, end, _ := sequential_run(h, f, s.b)
		if end > start { f.count += u64(end - start) }
	}
	h.choice_depth -= 1
	failed_here := choice_failed || h.failed
	h.failed = .Saved_Failed in f.flags
	if h.xml_active && h.plan.has_xml_ids {
		xml_staged_settle_sp(h, h.sp, !failed_here && h.fatal == .None)
	}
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
		end := len(fo.choice_sink.entries) if fo.choice_sink != nil else 0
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

@(private)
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

@(private)
close_group_array :: proc(h: ^Checker, s: hook.Regs) -> (hook.Regs, hook.Action) #no_bounds_check {
	h.sp -= 1
	f := &h.frames[h.sp]
	if .Xml_Check in f.flags { xml_clear_pending_attrs(h) }
	if .Key_Owned in f.flags {
		delete(f.key_name, h.scratch)
		f.flags -= {.Key_Owned}
	}
	if _, stop := judge_array_count(h, f, f.owner, f.owner, nil, true); stop { return s, .Stop }
	return after_value({s.a, f.parent_b, s.c}), .Next
}
