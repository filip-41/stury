// Factored nested container dispatch, schema closing evaluation, and choice-sink error buffering.
package check

import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
choice_sink_enter :: proc(h: ^Checker, fo: ^Factored_Open, fo_idx: int) -> (g: Choice_Sink_Guard, mark, outer_kw: int) {
	choice_sink_ensure(h, fo)
	g = {h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo}
	mark = len(fo.choice_sink.entries)
	outer_kw = factored_outer_kw_len(h, fo)
	h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo = &fo.choice_sink, false, true, i8(fo_idx)
	return
}

@(private)
choice_sink_leave :: #force_inline proc(h: ^Checker, g: Choice_Sink_Guard) {
	h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo = g.sink, g.quiet, g.buffering, g.choice_fo
}

@(private)
need_closing_choice_sink :: #force_inline proc "contextless" (h: ^Checker, fo: ^Factored_Open) -> bool #no_bounds_check {
	if fo.active_closing < 0 { return false }
	cl := fo.factor.closings[fo.active_closing]
	if !cl.can_emit { return false }
	return fo.collect_errors || (h.sink == nil && !fo.saved_quiet && !h.first_recorded && h.choice_depth == 0 && h.subwalk_fn == nil && fo.doc == nil)
}

// Opens the error span of the choice `fo` has active. A choice whose parts collect no errors is walked quietly.
@(private)
choice_sink_enter_open :: proc(h: ^Checker, fo: ^Factored_Open, fo_idx: int) {
	if fo.active_closing >= 0 {
		if !need_closing_choice_sink(h, fo) {
			fo.choice_mark, h.quiet = i32(len(fo.choice_sink.entries)), true
			return
		}
		_, mk, bk := choice_sink_enter(h, fo, fo_idx)
		fo.choice_mark, fo.choice_base_kw, fo.choice_sink_entered = i32(mk), i32(bk), true
		return
	}
	if fm := fo.active_member; fm != nil && fo.active_choice >= 0 && (fm.choices[fo.active_choice].parts & ~fo.factor.no_emit_mask) == 0 {
		fo.choice_mark, h.quiet = i32(len(fo.choice_sink.entries)), true
		return
	}
	_, mk, bk := choice_sink_enter(h, fo, fo_idx)
	fo.choice_mark, fo.choice_base_kw = i32(mk), i32(bk)
}

@(private)
choice_sink_restore_fo :: #force_inline proc(h: ^Checker, fo: ^Factored_Open, quiet := true) {
	h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo = fo.saved_sink, quiet, fo.saved_buffering, fo.saved_choice_fo
}

@(private = "file")
choice_sink_ensure :: proc(h: ^Checker, fo: ^Factored_Open) {
	if fo.choice_sink.arena_ready { return }
	sink_init(&fo.choice_sink, h.scratch)
	if fo.choice_no_member.allocator.procedure == nil { fo.choice_no_member.allocator = h.scratch }
	// The sink lives for one factored value, so blocks of the arena's default size would cost a large allocation
	// per value.
	fo.choice_sink.arena.block_size, fo.choice_sink.arena.out_band_size = 1024, 256
}

@(private = "file")
factored_outer_kw_len :: proc(h: ^Checker, fo: ^Factored_Open) -> int {
	if int(fo.outer_kw_sp) == h.sp + 1 { return int(fo.outer_kw_len) }
	tmp := make([dynamic]tape.Step, h.scratch)
	defer delete(tmp)
	append_current_keyword_path(h, &tmp, fo.owner)
	fo.outer_kw_len, fo.outer_kw_sp = i32(len(tmp)), i32(h.sp + 1)
	return len(tmp)
}

@(private)
factored_buf_err :: proc(h: ^Checker, fo: ^Factored_Open, e: Factored_Err) {
	if _, err := append(&fo.err_entries, e); err != nil {
		if len(e.expected) > 0 { delete(e.expected, h.scratch) }
		if e.member_owned { delete(e.member_name, h.scratch) }
		h.fatal = .No_Memory
	}
}

@(private)
factored_note_leaf_fails :: proc(
	h: ^Checker,
	fo: ^Factored_Open,
	l: ^rules.Leaf,
	fails: rules.Failures,
	at: u64,
	members: bool,
	sites: []Member_Site,
	part: u8,
	member_name: string,
	member_need_clone: bool,
	elem_idx: u64,
	has_member: bool,
	rec_first: ^bool,
	extra_kw := "",
) {
	if fo.collect_errors {
		for k in fails {
			kw := keyword_of_kind(k, l, members)
			exp := rules.operand_text(l, k, members, h.scratch)
			nm, nm_owned := member_name, false
			if has_member && fo.factor.arr == nil && member_need_clone && len(member_name) > 0 {
				cp, cerr := strings.clone(member_name, h.scratch)
				if cerr != nil {
					if len(exp) > 0 { delete(exp, h.scratch) }
					h.fatal = .No_Memory
					return
				}
				nm, nm_owned = cp, true
			}
			factored_buf_err(h, fo, Factored_Err{
				kind = .Direct, no_emit_mask = fo.factor.no_emit_mask, err_kind = k, at = at,
				keyword = kw, expected = exp, member_name = nm, member_owned = nm_owned,
				elem_idx = elem_idx, has_member = has_member, sites = sites, part = part, extra_kw = extra_kw,
			})
			if h.fatal != .None { return }
		}
		return
	}
	if rec_first != nil && rec_first^ && !h.first_recorded {
		for k in fails {
			kw := keyword_of_kind(k, l, members)
			exp := rules.operand_text(l, k, members, h.scratch)
			record_first_factored_err(h, fo, k, at, kw, exp, member_name, elem_idx, has_member, sites, part, extra_kw)
			if len(exp) > 0 { delete(exp, h.scratch) }
			rec_first^ = false
			return
		}
	}
}

@(private)
append_uneval_fail :: proc(h: ^Checker, fo: ^Factored_Open, entry: Uneval_Fail, key_owned: bool) {
	ex := ensure_factored_extra(h, fo)
	if ex == nil { return }
	e := entry
	if fo.factor.arr == nil && key_owned && len(e.member_name) > 0 {
		cp, cerr := strings.clone(e.member_name, h.scratch)
		if cerr != nil {
			h.fatal = .No_Memory
			return
		}
		e.member_name, e.member_owned = cp, true
	}
	if _, aerr := append(&ex.uneval_fails, e); aerr != nil {
		if e.member_owned { delete(e.member_name, h.scratch) }
		h.fatal = .No_Memory
	}
}

@(private)
record_uneval_choice_fail :: proc(h: ^Checker, fo: ^Factored_Open, ci: int, evals, elem_idx: u64, key: string, key_owned: bool, mark, end, base_kw: int) {
	append_uneval_fail(h, fo, Uneval_Fail{
		closing_idx = u16(ci), is_choice = true, evals = evals, elem_idx = elem_idx,
		member_name = key, choice_from = mark, choice_to = end, base_kw_len = base_kw,
	}, key_owned)
}

@(private, cold)
factored_scalar_closings_only :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, t: tape.Token) -> bool #no_bounds_check {
	cur_key, cur_owned, elem_idx := value_place(h, fo)
	eval_scalar_closings(h, fo, nil, t, cur_key, cur_owned, elem_idx)
	return h.fatal != .None
}

@(private, cold)
eval_scalar_closings :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, fm: ^Factor_Member, t: tape.Token, cur_key: string, cur_owned: bool, elem_idx: u64) #no_bounds_check {
	fo := fo
	f := fo.factor
	fm_evals := fm.evals if fm != nil else u64(0)
	fo_idx := h.nf - 1
	want_rec_err := fo.collect_errors || (h.sink == nil && !fo.saved_quiet && !h.first_recorded && h.choice_depth == 0 && h.subwalk_fn == nil && fo.doc == nil)
	for cl, ci in f.closings {
		if cl.is_false || (fm_evals & cl.always_eval) != 0 { continue }
		if !charge_step_one(h) { return }
		if cl.leaf > 0 {
			l := &h.plan.leaves[cl.leaf - 1]
			fails := eval_scalar_leaf(h, l, t)
			if h.fatal != .None { return }
			if fails != {} {
				append_uneval_fail(h, fo, Uneval_Fail{
					closing_idx = u16(ci), evals = fm_evals, elem_idx = elem_idx, at = t.lo,
					member_name = cur_key, leaf = cl.leaf, fails = fails,
				}, cur_owned)
				if h.fatal != .None { return }
			}
		} else if cl.record >= 0 {
			loud := cl.can_emit && want_rec_err
			passed: bool
			mark, outer_kw: int
			if loud {
				guard: Choice_Sink_Guard
				guard, mark, outer_kw = choice_sink_enter(h, fo, fo_idx)
				passed = scalar_passes_record_emit(h, cl.record, t, fo.owner)
				choice_sink_leave(h, guard)
			} else {
				passed = scalar_passes_record(h, cl.record, t)
			}
			if h.fatal != .None { return }
			fo = factored_at(h, fo_idx)
			if !passed {
				end := len(fo.choice_sink.entries) if loud else 0
				record_uneval_choice_fail(h, fo, ci, fm_evals, elem_idx, cur_key, cur_owned, mark, end, outer_kw)
				if h.fatal != .None { return }
			}
		}
	}
}

@(private)
factored_container :: proc(h: ^Checker, fo: ^Factored_Open, t: tape.Token) -> (choice_rec: ^Record, use_fork: bool, skip: bool, doomed: bool) #no_bounds_check {
	fm := fo.active_member
	if fo.collect_errors && fo.factor.arr == nil {
		factored_begin_value(h, fo, fm, t.lo)
		if h.fatal != .None {
			fo.active_member = nil
			return nil, false, false, true
		}
	}
	f := fo.factor
	if fm == nil {
		if f.has_schema_closings {
			return factored_container_with_closings(h, fo, nil, t, 0, -1)
		}
		fo.active_member = nil
		return nil, false, true, false
	}
	collect := fo.collect_errors
	cur_key, cur_owned, elem_idx := value_place(h, fo)
	rec_first, probed := false, collect
	want_kind := rules.Kind.Object if t.kind == .Object else rules.Kind.Array
	if !collect && fm.refuse != 0 && (fm.refuse & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
		record_first_factored_err(h, fo, .Not_Allowed, t.lo, "false", "", cur_key, elem_idx, true, fm.refuse_sites)
		rec_first = !h.first_recorded
	}
	if tbl := fm.table; tbl != nil {
		fo.failed |= tbl.all
		if (tbl.all & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
			for tfl in fm.table_leaves {
				if (tfl.parts & ~f.no_emit_mask) == 0 { continue }
				l := &h.plan.leaves[tfl.leaf - 1]
				if fails := rules.judge_container(l, want_kind); fails != {} {
					factored_note_leaf_fails(h, fo, l, fails, t.lo, false, tfl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
					if h.fatal != .None { return nil, false, false, true }
					if !collect { break }
				}
			}
		}
	}
	for fl in fm.leaves {
		if !charge_step_one(h) { return nil, false, false, true }
		l := &h.plan.leaves[fl.leaf - 1]
		if fails := rules.judge_container(l, want_kind); fails != {} {
			fo.failed |= fl.parts
			if (fl.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
				factored_note_leaf_fails(h, fo, l, fails, t.lo, false, fl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
				if h.fatal != .None { return nil, false, false, true }
			}
		}
	}
	if can_doom_factored(h, f, fo.failed) {
		fo.active_member = nil
		return nil, false, false, true
	}

	live_count, live_idx := 0, -1
	for ch, i in fm.choices {
		if !charge_step_one(h) { return nil, false, false, true }
		if judged(fo, ch.parts) { continue }
		live_count, live_idx = live_count + 1, i
	}
	if f.has_schema_closings {
		return factored_container_with_closings(h, fo, fm, t, live_count, live_idx)
	}
	if live_count == 0 {
		if fm_has_count_leaves(h.plan, fm, t.kind == .Object) {
			fo.active_choice = -1
			return &h.plan.records[h.plan.nothing - 1], false, false, false
		}
		fo.active_member = nil
		return nil, false, true, false
	}
	if live_count == 1 {
		fo.active_choice = i32(live_idx)
		return &h.plan.records[fm.choices[live_idx].record], false, false, false
	}
	return nil, true, false, false
}

@(private = "file", cold)
factored_container_with_closings :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, fm: ^Factor_Member, t: tape.Token, live_count, live_idx: int) -> (choice_rec: ^Record, use_fork: bool, skip: bool, doomed: bool) #no_bounds_check {
	f := fo.factor
	want_kind := rules.Kind.Object if t.kind == .Object else rules.Kind.Array
	cur_key, cur_owned, elem_idx := value_place(h, fo)
	fm_evals := fm.evals if fm != nil else u64(0)
	live_cl_count, live_cl_idx := 0, -1
	for cl, ci in f.closings {
		if cl.is_false || (fm_evals & cl.always_eval) != 0 { continue }
		if !charge_step_one(h) { return nil, false, false, true }
		if cl.leaf > 0 {
			l := &h.plan.leaves[cl.leaf - 1]
			if fails := rules.judge_container(l, want_kind); fails != {} {
				append_uneval_fail(h, fo, Uneval_Fail{
					closing_idx = u16(ci), evals = fm_evals, elem_idx = elem_idx, at = t.lo,
					member_name = cur_key, leaf = cl.leaf, fails = fails,
				}, cur_owned)
				if h.fatal != .None { return nil, false, false, true }
			}
		} else if cl.record >= 0 {
			live_cl_count, live_cl_idx = live_cl_count + 1, ci
		}
	}
	total_live := live_count + live_cl_count
	if total_live == 0 {
		if fm != nil && fm_has_count_leaves(h.plan, fm, t.kind == .Object) {
			fo.active_choice, fo.active_closing = -1, -1
			return &h.plan.records[h.plan.nothing - 1], false, false, false
		}
		fo.active_member = nil
		return nil, false, true, false
	}
	if total_live == 1 {
		if live_count == 1 {
			fo.active_choice, fo.active_closing = i32(live_idx), -1
			return &h.plan.records[fm.choices[live_idx].record], false, false, false
		}
		fo.active_choice, fo.active_closing = -1, i16(live_cl_idx)
		return &h.plan.records[f.closings[live_cl_idx].record], false, false, false
	}
	return nil, true, false, false
}

@(private)
fm_has_count_leaves :: proc "contextless" (p: ^Plan, fm: ^Factor_Member, is_obj: bool) -> bool #no_bounds_check {
	if fm == nil { return false }
	for fl in fm.leaves {
		l := &p.leaves[fl.leaf - 1]
		counted := (l.min_members > 0 || l.max_members < max(u64)) if is_obj else (l.min_items > 0 || l.max_items < max(u64))
		if counted { return true }
	}
	return false
}

@(private)
finish_choice_leaf_counts :: proc "contextless" (h: ^Checker, outer_fo: ^Factored_Open, is_object: bool, cnt: u64, open_at: u64) #no_bounds_check {
	if outer_fo.active_member == nil { return }
	context = h.ctx^
	f := outer_fo.factor
	collect := outer_fo.collect_errors
	cur_key, cur_owned, elem_idx := value_place(h, outer_fo)
	rec_first, probed := false, collect
	for fl in outer_fo.active_member.leaves {
		l := &h.plan.leaves[fl.leaf - 1]
		fails := rules.judge_count(cnt, l.min_members, l.max_members) if is_object else rules.judge_count(cnt, l.min_items, l.max_items)
		if fails != {} {
			outer_fo.failed |= fl.parts
			if (fl.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, outer_fo, &rec_first, &probed) {
				factored_note_leaf_fails(h, outer_fo, l, fails, open_at, is_object, fl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
			}
		}
	}
}
