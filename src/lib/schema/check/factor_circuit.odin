// Factored boolean circuit evaluation, lifecycle (open/close/cleanup), and `unevaluated*` settlement.
package check

import "base:intrinsics"

@(private)
factor_eval :: #force_inline proc "contextless" (f: ^Factor, failed: u64, op_idx: i16 = 0) -> bool #no_bounds_check {
	ok, _ := eval_parts(f, failed, op_idx, false)
	return ok
}

// Collects active parts for `unevaluated*` settlement (`for_errors = false`) or error-mode annotation gathering (`for_errors = true`).
@(private)
eval_parts :: proc "contextless" (f: ^Factor, failed: u64, op_idx: i16, $for_errors: bool) -> (passed: bool, active: u64) #no_bounds_check {
	op := f.ops[op_idx]
	switch op.kind {
	case .Part:
		bit := u64(1) << op.bit
		ok := (failed & bit) == 0
		return ok, bit if (ok || for_errors) else 0
	case .Any_Mask:
		alive := op.mask & ~failed
		return alive != 0, alive
	case .One_Mask:
		alive := op.mask & ~failed
		ok := alive != 0 && (alive & (alive - 1)) == 0
		return ok, alive if ok else 0
	case .All:
		acc, all_ok := u64(0), true
		for i in 0 ..< op.count {
			ok, sub := eval_parts(f, failed, op.first + i, for_errors)
			if !ok {
				if !for_errors { return false, 0 }
				all_ok = false
			}
			acc |= sub
		}
		return all_ok, acc
	case .Any:
		acc, hit := u64(0), false
		for i in 0 ..< op.count {
			if ok, sub := eval_parts(f, failed, op.first + i, for_errors); ok { hit, acc = true, acc | sub }
		}
		return hit, acc
	case .One:
		acc, hits := u64(0), 0
		for i in 0 ..< op.count {
			if ok, sub := eval_parts(f, failed, op.first + i, for_errors); ok { hits, acc = hits + 1, sub }
		}
		return hits == 1, acc if hits == 1 else 0
	case .Not:
		ok, _ := eval_parts(f, failed, op.first, false)
		return !ok, 0
	case .If:
		cond_ok, cond_parts := eval_parts(f, failed, op.first, for_errors)
		if cond_ok {
			if op.count < 0 { return true, cond_parts }
			th_ok, th_parts := eval_parts(f, failed, op.count, for_errors)
			when for_errors { return th_ok, cond_parts | (th_parts if th_ok else 0) }
			else { return th_ok, (cond_parts | th_parts) if th_ok else 0 }
		}
		if op.else_op < 0 { return true, 0 }
		el_ok, el_parts := eval_parts(f, failed, op.else_op, for_errors)
		return el_ok, el_parts if el_ok else 0
	}
	return false, 0
}

// Whether `parts` need no more judging: each has failed in a monotone circuit and none collects errors.
@(private)
judged :: #force_inline proc "contextless" (fo: ^Factored_Open, parts: u64) -> bool {
	return fo.factor.monotone && (parts & ~fo.failed) == 0 && !(fo.collect_errors && (parts & ~fo.factor.no_emit_mask) != 0)
}

@(private = "file")
factor_doomed :: proc "contextless" (f: ^Factor, failed: u64) -> bool {
	return f.monotone && !op_can_pass(f, failed, 0)
}

@(private = "file")
op_can_pass :: proc "contextless" (f: ^Factor, failed: u64, op_idx: i16) -> bool #no_bounds_check {
	op := f.ops[op_idx]
	switch op.kind {
	case .Part:                return (failed & (u64(1) << op.bit)) == 0
	case .Any_Mask, .One_Mask: return (op.mask & ~failed) != 0
	case .All:
		for i in 0 ..< op.count {
			if !op_can_pass(f, failed, op.first + i) { return false }
		}
		return true
	case .Any, .One:
		for i in 0 ..< op.count {
			if op_can_pass(f, failed, op.first + i) { return true }
		}
		return false
	case .Not, .If:
		return true
	}
	return true
}

@(private)
fail_doomed_factored :: proc(h: ^Checker, fo: ^Factored_Open) {
	if h.nf > 0 { h.quiet = factored_at(h, 0).saved_quiet }
	h.failed = true
	if fo.arr_unique_failed {
		record_first_failure(h, .Not_Unique, fo.open_at, "uniqueItems", "", fo.owner)
		return
	}
	kind, kw := factored_circuit_first_err(fo.factor, fo.failed)
	record_first_failure(h, kind, fo.open_at, kw, "", fo.owner)
}

@(private = "file")
factored_failing_op :: proc "contextless" (f: ^Factor, failed: u64) -> i16 #no_bounds_check {
	if len(f.ops) == 0 { return -1 }
	idx := i16(0)
	for {
		op := f.ops[idx]
		#partial switch op.kind {
		case .All:
			next := i16(-1)
			for i in 0 ..< op.count {
				if !factor_eval(f, failed, op.first + i) { next = op.first + i; break }
			}
			if next < 0 { return idx }
			idx = next
		case .If:
			if !op.is_dep { return idx }
			branch := op.count if factor_eval(f, failed, op.first) else op.else_op
			if branch < 0 || factor_eval(f, failed, branch) { return idx }
			idx = branch
		case:
			return idx
		}
	}
}

@(private, cold)
circuit_fail_needs_replay :: #force_no_inline proc "contextless" (f: ^Factor, failed: u64) -> bool #no_bounds_check {
	if len(f.ops) == 0 { return false }
	idx := i16(0)
	via_dep := false
	for {
		op := f.ops[idx]
		#partial switch op.kind {
		case .All:
			next := i16(-1)
			for i in 0 ..< op.count {
				if !factor_eval(f, failed, op.first + i) { next = op.first + i; break }
			}
			if next < 0 { return false }
			idx = next
		case .If:
			if op.is_dep { via_dep = true }
			branch := op.count if factor_eval(f, failed, op.first) else op.else_op
			if branch < 0 || factor_eval(f, failed, branch) { return false }
			idx = branch
		case .Part:
			return via_dep || (f.replay_parts & (u64(1) << op.bit)) != 0
		case:
			return false
		}
	}
}

@(private)
factored_circuit_first_err :: proc "contextless" (f: ^Factor, failed: u64) -> (kind: Error_Kind, kw: string) #no_bounds_check {
	if idx := factored_failing_op(f, failed); idx >= 0 {
		op := f.ops[idx]
		#partial switch op.kind {
		case .Any_Mask:
			if op.is_enum { return .Not_A_Member, "enum" }
		case .One_Mask:
			return (.Many_Arms if intrinsics.count_ones(op.mask & ~failed) > 1 else .No_Arm), "oneOf"
		case .One:
			hits := 0
			for i in 0 ..< op.count {
				if factor_eval(f, failed, op.first + i) { hits += 1 }
			}
			return (.Many_Arms if hits > 1 else .No_Arm), "oneOf"
		case .Not:
			return .Not_Allowed, "not"
		}
	}
	return .No_Arm, "anyOf"
}

@(private)
factored_can_record_first_outer :: proc "contextless" (h: ^Checker, fo: ^Factored_Open, stop_at_fo := true) -> bool #no_bounds_check {
	if h.sink != nil || h.first_recorded || fo.saved_quiet || h.choice_depth > 0 {
		return false
	}
	for i in 0 ..< h.nf {
		afi := factored_at(h, i)
		if stop_at_fo && afi == fo { break }
		if afi.saved_quiet || !afi.factor.direct_errors { return false }
	}
	return true
}

@(private)
factored_can_record_first :: proc "contextless" (h: ^Checker, fo: ^Factored_Open, stop_at_fo := true) -> bool #no_bounds_check {
	return fo.factor.direct_errors && factored_can_record_first_outer(h, fo, stop_at_fo)
}

@(private)
can_doom_factored :: #force_inline proc "contextless" (h: ^Checker, f: ^Factor, failed: u64) -> bool {
	if h.sink != nil || h.dups == .Last || h.dups == .Group || h.nest_depth != 0 || h.nf != 1 || h.choice_depth != 0 || !factor_doomed(f, failed) {
		return false
	}
	if !h.first_recorded && f.direct_errors && !factored_at(h, 0).saved_quiet && (h.subwalk_fn != nil || factored_at(h, 0).doc != nil) {
		return false
	}
	return true
}

@(private)
factored_at :: #force_inline proc "contextless" (h: ^Checker, idx: int) -> ^Factored_Open #no_bounds_check {
	return &h.factored_buf[idx] if idx < INLINE_FACTORED else &h.pool.factored[idx - INLINE_FACTORED]
}

@(private)
factored_open :: proc(h: ^Checker, owner: ^Record, f: ^Factor, at: u64) -> bool {
	if h.nf >= MAX_FACTOR_DEPTH { return false }
	fo: ^Factored_Open
	if h.nf < INLINE_FACTORED {
		fo = &h.factored_buf[h.nf]
	} else {
		pool := pool_ensure(h)
		if pool == nil { return false }
		pidx := h.nf - INLINE_FACTORED
		if pidx >= len(pool.factored) && resize(&pool.factored, pidx + 1) != nil {
			h.fatal = .No_Memory
			return false
		}
		fo = &pool.factored[pidx]
	}
	collect := h.sink != nil && !h.quiet && (f.direct_errors || h.choice_mode == .Default)
	fo.factor, fo.owner = f, owner
	fo.failed, fo.seen_mask, fo.seen_wide, fo.seen_count, fo.unknown_classes = 0, 0, nil, 0, 0
	fo.active_member, fo.saved_sink, fo.open_at, fo.arr_state, fo.doc, fo.extra = nil, h.sink, at, nil, nil, nil
	fo.err_entries, fo.seen_pos, fo.choice_no_member = nil, nil, nil
	fo.choice_sink.entries, fo.choice_sink.arena_ready = nil, false
	fo.doc_node, fo.active_choice, fo.parent_sp, fo.unk_tracker = 0, -1, i32(h.sp), -1
	fo.choice_mark, fo.choice_base_kw, fo.outer_kw_len, fo.outer_kw_sp, fo.cur_seen_idx = 0, 0, 0, 0, 0
	fo.active_closing, fo.cur_seen_cls, fo.last_cls, fo.saved_choice_fo = -1, 0, 0, h.choice_sink_fo
	fo.saved_quiet, fo.saved_buffering, fo.saved_no_factor, fo.saved_failed = h.quiet, h.buffering_choice, h.no_factor, h.failed
	fo.using_inline_uniq, fo.arr_unique_failed, fo.choice_sink_entered, fo.collect_errors = false, false, false, collect
	if collect {
		fo.err_entries.allocator = h.scratch
		fo.seen_pos.allocator = h.scratch
		fo.choice_no_member.allocator = h.scratch
	}
	if f.members > 64 {
		pool := pool_ensure(h)
		if pool == nil { return false }
		buf := pool_seen_wide(h, pool, h.nf, (int(f.members) + 63) / 64)
		if buf == nil { return false }
		fo.seen_wide = buf
	}
	if f.arr != nil && !factored_arr_open(h, fo) { return false }
	h.nf += 1
	h.quiet, h.failed = true, false
	return true
}

@(private)
factored_cleanup :: #force_inline proc(h: ^Checker, fo: ^Factored_Open) {
	if fo.unk_tracker < 0 && !fo.using_inline_uniq && fo.arr_state == nil && fo.extra == nil && !fo.choice_sink.arena_ready && cap(fo.err_entries) == 0 && cap(fo.seen_pos) == 0 && cap(fo.choice_no_member) == 0 {
		return
	}
	factored_cleanup_slow(h, fo)
}

@(private = "file", cold)
factored_cleanup_slow :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open) {
	if fo.unk_tracker >= 0 {
		close_tracker(h)
		fo.unk_tracker = -1
	}
	if fo.using_inline_uniq { h.arr_uniq_n &= ~ARR_UNIQ_IN_USE; fo.using_inline_uniq = false }
	if fo.arr_state != nil {
		free_arr_state(h, fo.arr_state)
		fo.arr_state = nil
	}
	if cap(fo.err_entries) > 0 {
		for &e in fo.err_entries {
			if len(e.expected) > 0 { delete(e.expected, h.scratch) }
			if e.member_owned { delete(e.member_name, h.scratch) }
		}
		delete(fo.err_entries)
		fo.err_entries = nil
	}
	if cap(fo.seen_pos) > 0 {
		for &sp in fo.seen_pos {
			if sp.name_owned { delete(sp.name, h.scratch) }
		}
		delete(fo.seen_pos)
		fo.seen_pos = nil
	}
	if cap(fo.choice_no_member) > 0 {
		delete(fo.choice_no_member)
		fo.choice_no_member = nil
	}
	if ex := fo.extra; ex != nil {
		if cap(ex.uneval_fails) > 0 {
			for &u in ex.uneval_fails {
				if u.member_owned { delete(u.member_name, h.scratch) }
			}
			delete(ex.uneval_fails)
		}
		free(ex, h.scratch)
		fo.extra = nil
	}
	if fo.choice_sink.arena_ready { sink_destroy(&fo.choice_sink) }
}

// Closes the innermost open factored container (object OR array), settling all deferred constraints.
@(private)
factored_close :: proc(h: ^Checker) -> (owner: ^Record, open_at: u64, final_failed: u64, flags: Factored_Close_Flags) {
	h.nf -= 1
	fo := factored_at(h, h.nf)
	f := fo.factor
	defer factored_cleanup(h, fo)

	owner, open_at = fo.owner, fo.open_at
	if fo.arr_unique_failed { flags += {.Arr_Unique_Failed} }
	choice_sink_restore_fo(h, fo, fo.saved_quiet)
	h.no_factor, h.failed = fo.saved_no_factor, fo.saved_failed

	if h.budget.steps > 0 {
		work := u64(len(f.ops) + len(f.required) + len(f.dep_required) + len(f.presence) + len(f.counts) + len(f.closings))
		if f.arr != nil { work += u64(len(f.arr.counts) + len(f.arr.contains)) }
		charge_steps(h, max(work, 1))
		if h.fatal != .None { return owner, open_at, fo.failed, flags }
	}

	failed := fo.failed
	spine_fail := false
	is_arr := f.arr != nil
	if is_arr {
		fa, st := f.arr, fo.arr_state
		if len(fa.contains) > 0 && st != nil {
			for c, ci in fa.contains {
				if hits := st.contains_hits[ci]; hits < c.min_contains || hits > c.max_contains {
					failed |= u64(1) << c.part
				}
			}
		}
		for cnt in fa.counts {
			if fo.seen_count < cnt.min_n || fo.seen_count > cnt.max_n { failed |= cnt.parts }
		}
		spine_fail = fa.spine_unique && fo.arr_unique_failed
	} else if f.members <= 64 {
		// The masks hold exactly the members the loops below would test, so iterating the
		// missing bits ORs the same part masks into `failed` as the per-entry loops.
		if missing := f.required_mask & ~fo.seen_mask; missing != 0 {
			for m := missing; m != 0; m &= m - 1 {
				failed |= f.req_parts[intrinsics.count_trailing_zeros(m)]
			}
		}
		for dr in f.dep_required {
			if (fo.seen_mask & (u64(1) << uint(dr.trigger))) != 0 && (dr.want_mask & ~fo.seen_mask) != 0 {
				failed |= dr.parts
			}
		}
		if missing := f.presence_mask & ~fo.seen_mask; missing != 0 {
			for m := missing; m != 0; m &= m - 1 {
				failed |= f.pres_parts[intrinsics.count_trailing_zeros(m)]
			}
		}
		for cnt in f.counts {
			if fo.seen_count < cnt.min_n || fo.seen_count > cnt.max_n { failed |= cnt.parts }
		}
	} else {
		for req in f.required {
			if !factored_is_seen(fo, req.member) { failed |= req.parts }
		}
		for dr in f.dep_required {
			if factored_is_seen(fo, dr.trigger) {
				for w in dr.wants {
					if !factored_is_seen(fo, w) {
						failed |= dr.parts
						break
					}
				}
			}
		}
		for pr in f.presence {
			if !factored_is_seen(fo, pr.member) { failed |= u64(1) << pr.part }
		}
		for cnt in f.counts {
			if fo.seen_count < cnt.min_n || fo.seen_count > cnt.max_n { failed |= cnt.parts }
		}
	}
	if len(f.closings) > 0 {
		failed = settle_nested_closings(h.plan, fo, failed)
	}

	if f.spine_leaf > 0 {
		l := &h.plan.leaves[f.spine_leaf - 1]
		lo := l.min_items if is_arr else l.min_members
		hi := l.max_items if is_arr else l.max_members
		if fo.seen_count < lo || fo.seen_count > hi { spine_fail = true }
	}
	circuit_ok := factor_eval(f, failed, 0)
	uneval_ok := true
	if f.uneval_false {
		ok, active := eval_parts(f, failed, 0, false)
		all_ev := all_items_evaluated(f.arr, fo.arr_state, fo.seen_count, active) if is_arr else all_members_evaluated(h.plan, fo, active)
		if !ok || !all_ev { uneval_ok = false }
	}
	if uneval_ok && f.has_schema_closings {
		uneval_ok = settle_root_closings(h.plan, fo, failed)
	}
	if !spine_fail && circuit_ok && uneval_ok {
		return owner, open_at, failed, flags + {.Passed}
	}
	uneval_only := !spine_fail && circuit_ok && !uneval_ok
	if uneval_only { flags += {.Uneval_Only_Fail} }
	if fo.collect_errors {
		emit_factored_errors(h, fo, failed)
		flags += {.Emitted}
	} else if factored_can_record_first(h, fo, stop_at_fo = false) || (uneval_only && factored_can_record_first_outer(h, fo, stop_at_fo = false)) {
		emit_factored_errors(h, fo, failed, first_only = true)
		if h.first_recorded { flags += {.Emitted} }
	}
	return owner, open_at, failed, flags
}

@(private = "file", cold)
settle_nested_closings :: #force_no_inline proc "contextless" (p: ^Plan, fo: ^Factored_Open, failed: u64) -> u64 #no_bounds_check {
	f := fo.factor
	res := failed
	for cl, ci in f.closings {
		if cl.part == CLOSING_ROOT { continue }
		cl_ok, cl_active := eval_parts(f, res, cl.root_op, false)
		if !cl_ok || !closing_passes(p, fo, ci, cl, cl_active, res) {
			res |= u64(1) << cl.part
		}
	}
	return res
}

@(private = "file", cold)
settle_root_closings :: #force_no_inline proc "contextless" (p: ^Plan, fo: ^Factored_Open, failed: u64) -> bool #no_bounds_check {
	f := fo.factor
	for cl, ci in f.closings {
		if cl.part != CLOSING_ROOT { continue }
		ok, active := eval_parts(f, failed, 0, false)
		if !ok || !closing_passes(p, fo, ci, cl, active, failed) {
			return false
		}
	}
	return true
}

@(private = "file")
closing_passes :: proc "contextless" (p: ^Plan, fo: ^Factored_Open, ci: int, cl: Factor_Closing, active, failed: u64) -> bool #no_bounds_check {
	f := fo.factor
	is_arr := f.arr != nil
	if cl.is_false {
		return all_items_evaluated(f.arr, fo.arr_state, fo.seen_count, active) if is_arr else all_members_evaluated(p, fo, active)
	}
	if fo.extra == nil || len(fo.extra.uneval_fails) == 0 { return true }
	if !is_arr {
		if (active & f.eval_all) != 0 { return true }
		for &u in fo.extra.uneval_fails {
			if int(u.closing_idx) == ci && (u.evals & active) == 0 { return false }
		}
		return true
	}
	fa, st := f.arr, fo.arr_state
	if (active & fa.eval_all_items) != 0 { return true }
	active_contains := u64(0)
	for c, c_i in fa.contains {
		c_bit := u64(1) << c.part
		if c.evals && ((c_bit & active) != 0) && ((c_bit & failed) == 0) {
			active_contains |= u64(1) << uint(c_i)
		}
	}
	for &u in fo.extra.uneval_fails {
		if int(u.closing_idx) != ci { continue }
		if (u.evals & active) != 0 { continue }
		if st != nil && int(u.elem_idx) < len(st.contains_evals) && (st.contains_evals[u.elem_idx] & active_contains) != 0 { continue }
		return false
	}
	return true
}

@(private = "file")
all_members_evaluated :: proc "contextless" (p: ^Plan, fo: ^Factored_Open, active: u64) -> bool #no_bounds_check {
	f := fo.factor
	if (active & f.eval_all) != 0 { return true }
	if f.members <= 64 {
		for mask := fo.seen_mask; mask != 0; mask &= mask - 1 {
			fm := p.uses[int(f.block) + int(intrinsics.count_trailing_zeros(mask))].member
			if (fm.evals & active) == 0 { return false }
		}
	} else {
		for word, w in fo.seen_wide {
			for m := word; m != 0; m &= m - 1 {
				fm := p.uses[int(f.block) + w * 64 + int(intrinsics.count_trailing_zeros(m))].member
				if (fm.evals & active) == 0 { return false }
			}
		}
	}
	for cls_mask := fo.unknown_classes; cls_mask != 0; cls_mask &= cls_mask - 1 {
		fm := factor_class(f, u8(intrinsics.count_trailing_zeros(cls_mask)))
		if (fm.evals & active) == 0 { return false }
	}
	if fo.extra != nil && fo.extra.has_unk_hi {
		for word, w in fo.extra.unknown_hi {
			for m := word; m != 0; m &= m - 1 {
				fm := factor_class(f, u8((w + 1) * 64 + int(intrinsics.count_trailing_zeros(m))))
				if (fm.evals & active) == 0 { return false }
			}
		}
	}
	return true
}
