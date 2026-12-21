// Factored nested container dispatch, schema closing evaluation, and choice-sink error buffering.
package check

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
choice_sink_enter :: proc(h: ^Checker, fo: ^Factored_Open, fo_idx: int) -> (g: Choice_Sink_Guard, mark, outer_kw: int, ok: bool) {
	if !choice_sink_ensure(h, fo) { return }
	g = {h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo}
	mark = len(fo.choice_sink.entries)
	outer_kw = factored_outer_kw_len(h, fo)
	h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo = fo.choice_sink, false, true, i8(fo_idx)
	ok = true
	return
}

@(private)
choice_sink_leave :: #force_inline proc(h: ^Checker, g: Choice_Sink_Guard) {
	h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo = g.sink, g.quiet, g.buffering, g.choice_fo
}

@(private)
want_closing_err :: #force_inline proc "contextless" (h: ^Checker, fo: ^Factored_Open) -> bool {
	return fo.collect_errors || (h.sink == nil && !fo.saved_quiet && !h.first_recorded && h.choice_depth == 0 && h.subwalk_fn == nil && fo.doc == nil)
}

@(private)
need_closing_choice_sink :: #force_inline proc "contextless" (h: ^Checker, fo: ^Factored_Open) -> bool #no_bounds_check {
	if fo.active_closing < 0 { return false }
	return fo.factor.closings[fo.active_closing].can_emit && want_closing_err(h, fo)
}

// Opens the error span of the choice `fo` has active. A choice whose parts collect no errors is walked quietly.
@(private)
choice_sink_enter_open :: proc(h: ^Checker, fo: ^Factored_Open, fo_idx: int) {
	cur_mark := i32(len(fo.choice_sink.entries)) if fo.choice_sink != nil else 0
	if fo.active_closing >= 0 {
		if !need_closing_choice_sink(h, fo) {
			fo.choice_mark, h.quiet = cur_mark, true
			return
		}
		_, mk, bk, ok := choice_sink_enter(h, fo, fo_idx)
		if !ok { return }
		fo.choice_mark, fo.choice_base_kw, fo.choice_sink_entered = i32(mk), i32(bk), true
		return
	}
	if fm := fo.active_member; fm != nil && (fo.active_choice < 0 || (fm.choices[fo.active_choice].parts & ~fo.factor.no_emit_mask) == 0) {
		fo.choice_mark, h.quiet = cur_mark, true
		return
	}
	_, mk, bk, ok := choice_sink_enter(h, fo, fo_idx)
	if !ok { return }
	fo.choice_mark, fo.choice_base_kw = i32(mk), i32(bk)
}

@(private)
choice_sink_restore_fo :: #force_inline proc(h: ^Checker, fo: ^Factored_Open, quiet := true) {
	h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo = fo.saved_sink, quiet, fo.saved_buffering, fo.saved_choice_fo
}

@(private = "file")
choice_sink_ensure :: proc(h: ^Checker, fo: ^Factored_Open) -> bool {
	if fo.choice_sink != nil { return true }
	sk := h.free_choice_sink
	if sk != nil {
		h.free_choice_sink = nil
		sink_clear(sk)
		if fo.choice_no_member.allocator.procedure == nil { fo.choice_no_member.allocator = h.scratch }
		fo.choice_sink = sk
		return true
	}
	err: runtime.Allocator_Error
	sk, err = new(Sink, h.scratch)
	if err != nil {
		h.fatal = .No_Memory
		return false
	}
	sink_init(sk, h.scratch)
	if fo.choice_no_member.allocator.procedure == nil { fo.choice_no_member.allocator = h.scratch }
	// The sink lives for one factored value, so blocks of the arena's default size would cost a large allocation
	// per value.
	sk.arena.block_size, sk.arena.out_band_size = 1024, 256
	fo.choice_sink = sk
	return true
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
clone_member_key :: proc(h: ^Checker, s: string, need: bool) -> (string, bool, bool) {
	if !need || len(s) == 0 { return s, false, true }
	cp, err := strings.clone(s, h.scratch)
	if err != nil {
		h.fatal = .No_Memory
		return "", false, false
	}
	return cp, true, true
}

@(private, cold)
maybe_record_first_refuse :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, fm: ^Factor_Member, at: u64, key: string, elem_idx: u64, rec_first, probed: ^bool) {
	if fo.collect_errors || (fm.refuse & ~fo.factor.no_emit_mask) == 0 { return }
	can := probe_record_first(h, fo, rec_first, probed) if rec_first != nil else factored_can_record_first(h, fo)
	if !can { return }
	record_first_factored_err(h, fo, .Not_Allowed, at, "false", "", key, elem_idx, true, fm.refuse_sites)
	if rec_first != nil { rec_first^ = !h.first_recorded }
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
			nm, nm_owned, ok := clone_member_key(h, member_name, has_member && fo.factor.arr == nil && member_need_clone)
			if !ok {
				if len(exp) > 0 { delete(exp, h.scratch) }
				return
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
	nm, nm_owned, ok := clone_member_key(h, e.member_name, fo.factor.arr == nil && key_owned)
	if !ok { return }
	e.member_name, e.member_owned = nm, nm_owned
	if _, aerr := append(&ex.uneval_fails, e); aerr != nil {
		if e.member_owned { delete(e.member_name, h.scratch) }
		h.fatal = .No_Memory
	}
}

@(private)
record_uneval_leaf_fail :: proc(h: ^Checker, fo: ^Factored_Open, ci: int, evals, elem_idx, at: u64, key: string, key_owned: bool, leaf: i32, fails: rules.Failures) {
	append_uneval_fail(h, fo, Uneval_Fail{
		closing_idx = u16(ci), evals = evals, elem_idx = elem_idx, at = at,
		member_name = key, leaf = leaf, fails = fails,
	}, key_owned)
}

@(private)
record_uneval_choice_fail :: proc(h: ^Checker, fo: ^Factored_Open, ci: int, evals, elem_idx: u64, key: string, key_owned: bool, mark, end, base_kw: int) {
	append_uneval_fail(h, fo, Uneval_Fail{
		closing_idx = u16(ci), is_choice = true, evals = evals, elem_idx = elem_idx,
		member_name = key, choice_from = i32(mark), choice_to = i32(end), base_kw_len = i32(base_kw),
	}, key_owned)
}

@(private)
eval_closings_loop :: proc(
	h: ^Checker,
	fo_idx: int,
	fm: ^Factor_Member,
	cur_key: string,
	cur_owned: bool,
	elem_idx: u64,
	at: u64,
	ctx: $C,
	$eval_leaf: proc(h: ^Checker, l: ^rules.Leaf, ctx: C) -> (rules.Failures, bool),
	$eval_rec: proc(h: ^Checker, rec: i32, fo: ^Factored_Open, loud: bool, ctx: C) -> bool,
) -> bool {
	fo := factored_at(h, fo_idx)
	f := fo.factor
	fm_evals := fm.evals if fm != nil else u64(0)
	want_rec_err := want_closing_err(h, fo)
	for cl, ci in f.closings {
		if cl.is_false || (fm_evals & cl.always_eval) != 0 { continue }
		if !charge_step_one(h) { return false }
		fo = factored_at(h, fo_idx)
		if cl.leaf > 0 {
			fails, skip := eval_leaf(h, &h.plan.leaves[cl.leaf - 1], ctx)
			if h.fatal != .None { return false }
			if !skip && fails != {} {
				record_uneval_leaf_fail(h, fo, ci, fm_evals, elem_idx, at, cur_key, cur_owned, cl.leaf, fails)
				if h.fatal != .None { return false }
			}
		} else if cl.record >= 0 {
			loud := cl.can_emit && want_rec_err
			if loud && !fo.collect_errors && ci < 64 && fo.extra != nil && (fo.extra.uneval_err_seen & (u64(1) << uint(ci))) != 0 {
				loud = false
			}
			guard: Choice_Sink_Guard
			mark, outer_kw: int
			if loud {
				cs_ok: bool
				guard, mark, outer_kw, cs_ok = choice_sink_enter(h, fo, fo_idx)
				if !cs_ok { return false }
			}
			passed := eval_rec(h, cl.record, fo, loud, ctx)
			if loud { choice_sink_leave(h, guard) }
			if h.fatal != .None { return false }
			fo = factored_at(h, fo_idx)
			if !passed {
				end := len(fo.choice_sink.entries) if (loud && fo.choice_sink != nil) else 0
				record_uneval_choice_fail(h, fo, ci, fm_evals, elem_idx, cur_key, cur_owned, mark, end, outer_kw)
				if h.fatal != .None { return false }
				if !fo.collect_errors && ci < 64 && cl.always_eval == 0 && fm_evals == 0 && (f.arr == nil || len(f.arr.contains) == 0) && fo.extra != nil {
					fo.extra.uneval_err_seen |= u64(1) << uint(ci)
				}
			}
		}
	}
	return true
}

@(private, cold)
note_container_table_leaves :: #force_no_inline proc(
	h: ^Checker,
	fo_idx: int,
	fm: ^Factor_Member,
	want_kind: rules.Kind,
	at: u64,
	cur_key: string,
	cur_owned: bool,
	elem_idx: u64,
	rec_first: ^bool,
	collect: bool,
	members: bool,
) -> bool {
	fo := factored_at(h, fo_idx)
	for tfl in fm.table_leaves {
		if (tfl.parts & ~fo.factor.no_emit_mask) == 0 { continue }
		l := &h.plan.leaves[tfl.leaf - 1]
		if fails := rules.judge_container(l, want_kind); fails != {} {
			factored_note_leaf_fails(h, fo, l, fails, at, members, tfl.sites, 0, cur_key, cur_owned, elem_idx, true, rec_first)
			if h.fatal != .None { return false }
			fo = factored_at(h, fo_idx)
			if !collect { break }
		}
	}
	return true
}

@(private, cold)
eval_scalar_closings :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, fm: ^Factor_Member, t: tape.Token, cur_key: string, cur_owned: bool, elem_idx: u64) #no_bounds_check {
	_ = eval_closings_loop(h, h.nf - 1, fm, cur_key, cur_owned, elem_idx, t.lo, t,
		proc(h: ^Checker, l: ^rules.Leaf, tok: tape.Token) -> (rules.Failures, bool) {
			return eval_scalar_leaf(h, l, tok), false
		},
		proc(h: ^Checker, rec: i32, fo: ^Factored_Open, loud: bool, tok: tape.Token) -> bool {
			return scalar_passes_record_emit(h, rec, tok, fo.owner) if loud else scalar_passes_record(h, rec, tok)
		},
	)
}

@(private)
factored_container :: proc(h: ^Checker, fo: ^Factored_Open, t: tape.Token) -> (choice_rec: ^Record, use_fork: bool, skip: bool, doomed: bool) #no_bounds_check {
	fo := fo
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
	if !collect && fm.refuse != 0 { maybe_record_first_refuse(h, fo, fm, t.lo, cur_key, elem_idx, &rec_first, &probed) }
	if tbl := fm.table; tbl != nil {
		if !charge_step_one(h) { return nil, false, false, true }
		fo.failed |= tbl.all
		if (tbl.all & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
			if !note_container_table_leaves(h, h.nf - 1, fm, want_kind, t.lo, cur_key, cur_owned, elem_idx, &rec_first, collect, false) {
				return nil, false, false, true
			}
			fo = factored_at(h, h.nf - 1)
		}
	}
	for fl in fm.leaves {
		if !charge_step_one(h) { return nil, false, false, true }
		if judged(fo, fl.parts) { continue }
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
	return select_container_target(h, fo, fm, t.kind == .Object, live_count, live_idx, 0, -1)
}

@(private = "file")
select_container_target :: #force_inline proc "contextless" (
	h: ^Checker, fo: ^Factored_Open, fm: ^Factor_Member, is_obj: bool,
	live_count, live_idx, live_cl_count, live_cl_idx: int,
) -> (choice_rec: ^Record, use_fork: bool, skip: bool, doomed: bool) #no_bounds_check {
	total_live := live_count + live_cl_count
	if total_live == 0 {
		if fm != nil && fm_has_count_leaves(h.plan, fm, is_obj) {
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
		return &h.plan.records[fo.factor.closings[live_cl_idx].record], false, false, false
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
				record_uneval_leaf_fail(h, fo, ci, fm_evals, elem_idx, t.lo, cur_key, cur_owned, cl.leaf, fails)
				if h.fatal != .None { return nil, false, false, true }
			}
		} else if cl.record >= 0 {
			live_cl_count, live_cl_idx = live_cl_count + 1, ci
		}
	}
	return select_container_target(h, fo, fm, t.kind == .Object, live_count, live_idx, live_cl_count, live_cl_idx)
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
finish_choice_leaf_counts :: proc(h: ^Checker, outer_fo: ^Factored_Open, is_object: bool, cnt: u64, open_at: u64) #no_bounds_check {
	if outer_fo.active_member == nil { return }
	f := outer_fo.factor
	collect := outer_fo.collect_errors
	if outer_fo.choice_sink_entered && !collect {
		choice_sink_restore_fo(h, outer_fo)
		outer_fo.choice_sink_entered = false
	}
	cur_key, cur_owned, elem_idx := value_place(h, outer_fo)
	rec_first, probed := false, collect
	for fl in outer_fo.active_member.leaves {
		if judged(outer_fo, fl.parts) { continue }
		l := &h.plan.leaves[fl.leaf - 1]
		fails := rules.judge_count(cnt, l.min_members, l.max_members) if is_object else rules.judge_count(cnt, l.min_items, l.max_items)
		if fails != {} {
			outer_fo.failed |= fl.parts
			if (fl.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, outer_fo, &rec_first, &probed) {
				factored_note_leaf_fails(h, outer_fo, l, fails, open_at, is_object, fl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
				if h.fatal != .None { return }
			}
		}
	}
}
