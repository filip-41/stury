// Single-pass factored error buffering, first-failure recording, and sink emission.
package check

import "base:intrinsics"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// Single-pass factored error emission.

@(private = "file")
factored_outer_paths :: proc(h: ^Checker, fo: ^Factored_Open, outer_inst, outer_kw: ^[dynamic]tape.Step) {
	saved_sp := h.sp
	h.sp = int(fo.parent_sp)
	defer h.sp = saved_sp
	inst_owner := fo.owner
	alt_site: []tape.Step
	if fo.parent_sp >= 0 && int(fo.parent_sp) < len(h.frames) {
		fr := &h.frames[fo.parent_sp]
		inst_owner, alt_site = resolve_err_owner(h, fo.owner, fr.parent_b, .Is_Choice in fr.flags)
	}
	if append_current_instance_path(h, outer_inst, inst_owner) {
		append_current_keyword_path(h, outer_kw, inst_owner, alt_site)
	}
}

@(private = "file")
first_alive_site :: proc "contextless" (sites: []Member_Site, no_emit_mask: u64) -> (part: u8, site: []tape.Step, ok: bool) {
	for ms in sites {
		if alive := ms.parts & ~no_emit_mask; alive != 0 {
			return u8(intrinsics.count_trailing_zeros(alive)), ms.site, true
		}
	}
	return
}

@(private)
record_first_factored_err :: proc(
	h: ^Checker,
	fo: ^Factored_Open,
	kind: Error_Kind,
	at: u64,
	keyword, expected, member_name: string,
	elem_idx: u64,
	has_member: bool,
	sites: []Member_Site,
	part: u8 = 0,
	extra_kw := "",
	spine := false,
) {
	if h.first_recorded { return }
	f := fo.factor
	outer_kw := make([dynamic]tape.Step, h.scratch)
	inst_buf := make([dynamic]tape.Step, h.scratch)
	kw_buf := make([dynamic]tape.Step, h.scratch)
	defer {
		delete(outer_kw)
		delete(inst_buf)
		delete(kw_buf)
	}
	factored_outer_paths(h, fo, &inst_buf, &outer_kw)
	if has_member {
		append_steps(h, &inst_buf, tape.Step(tape.Name(member_name)) if f.arr == nil else tape.Step(tape.Index(int(elem_idx))))
	}
	if len(sites) > 0 {
		b, ms_site, ok := first_alive_site(sites, f.no_emit_mask)
		if !ok { return }
		append_kw_tail(h, &kw_buf, outer_kw[:], f.part_meta[b].site, ms_site, extra_kw, keyword)
		emit_built_factored_err(h, fo, nil, kind, at, keyword, expected, inst_buf[:], kw_buf[:])
		return
	}
	if !spine && (f.no_emit_mask & (u64(1) << part)) != 0 { return }
	append_kw_tail(h, &kw_buf, outer_kw[:], nil if spine else f.part_meta[part].site, nil, extra_kw, keyword)
	emit_built_factored_err(h, fo, nil, kind, at, keyword, expected, inst_buf[:], kw_buf[:])
}

@(private = "file")
append_kw_tail :: proc(h: ^Checker, dst: ^[dynamic]tape.Step, base, mid1, mid2: []tape.Step, extra_kw, keyword: string) {
	clear(dst)
	append_steps(h, dst, ..base)
	append_steps(h, dst, ..mid1)
	append_steps(h, dst, ..mid2)
	if len(extra_kw) > 0 { append_steps(h, dst, tape.Name(extra_kw)) }
	if len(keyword) > 0 && keyword != "false" { append_steps(h, dst, tape.Name(keyword)) }
}

@(private = "file")
emit_choice_span_entry :: proc(h: ^Checker, fo: ^Factored_Open, target: ^Sink, ce: ^Check_Error, no_ms: bool, base_kw_len: int, part_site, ms_site: []tape.Step, kw_buf: ^[dynamic]tape.Step) {
	clear(kw_buf)
	split := min(base_kw_len, len(ce.keyword_path))
	append_steps(h, kw_buf, ..ce.keyword_path[:split])
	append_steps(h, kw_buf, ..part_site)
	if !no_ms { append_steps(h, kw_buf, ..ms_site) }
	append_steps(h, kw_buf, ..ce.keyword_path[split:])
	emit_built_factored_err(h, fo, target, ce.kind, ce.at - h.at_bias, ce.keyword, ce.expected, ce.path, kw_buf[:])
}

@(private)
emit_first_choice_span_entry :: proc(h: ^Checker, fo: ^Factored_Open, mark, base_kw_len: int, sites: []Member_Site) {
	if h.first_recorded || fo.choice_sink == nil || mark >= len(fo.choice_sink.entries) { return }
	f := fo.factor
	ce := &fo.choice_sink.entries[mark]
	no_ms := mark < len(fo.choice_no_member) && fo.choice_no_member[mark]
	b, ms_site, ok := first_alive_site(sites, f.no_emit_mask)
	if !ok { return }
	kw_buf := make([dynamic]tape.Step, h.scratch)
	defer delete(kw_buf)
	emit_choice_span_entry(h, fo, nil, ce, no_ms, base_kw_len, f.part_meta[b].site, ms_site, &kw_buf)
}

@(private, cold)
finish_choice_span :: proc(h: ^Checker, fo: ^Factored_Open, mark, base_kw_len: int, sites: []Member_Site, collect: bool, rec_first: ^bool) {
	if fo.choice_sink == nil { return }
	if end := len(fo.choice_sink.entries); end > mark {
		if collect {
			factored_buf_err(h, fo, Factored_Err{
				kind = .Choice_Span, no_emit_mask = fo.factor.no_emit_mask,
				choice_from = i32(mark), choice_to = i32(end), base_kw_len = i32(base_kw_len), sites = sites,
			})
		} else {
			emit_first_choice_span_entry(h, fo, mark, base_kw_len, sites)
			if rec_first != nil { rec_first^ = false }
		}
	}
}

@(private = "file")
stop_emit :: #force_inline proc "contextless" (h: ^Checker, first_only: bool) -> bool {
	return h.fatal != .None || (first_only && h.first_recorded)
}

@(private = "file")
emit_factored_count_fails :: proc(h: ^Checker, fo: ^Factored_Open, target: ^Sink, lo, hi: u64, is_obj: bool, outer_inst, outer_kw, mid_site: []tape.Step, first_only: bool) -> bool {
	fails := rules.judge_count(fo.seen_count, lo, hi)
	if fails == {} { return false }
	fake := rules.Leaf{min_members = lo, max_members = hi, min_items = lo, max_items = hi}
	for k in fails {
		kw := keyword_of_kind(k, &fake, is_obj)
		exp := rules.operand_text(&fake, k, is_obj, h.scratch)
		emit_built_factored_err(h, fo, target, k, fo.open_at, kw, exp, outer_inst, outer_kw, mid_site = mid_site, extra_step = tape.Name(kw))
		if len(exp) > 0 { delete(exp, h.scratch) }
		if stop_emit(h, first_only) { return true }
	}
	return false
}

@(private)
emit_factored_errors :: proc(h: ^Checker, fo: ^Factored_Open, failed: u64, first_only := false) {
	f := fo.factor
	target := fo.saved_sink
	if target == nil && !first_only { return }
	outer_inst := make([dynamic]tape.Step, h.scratch)
	outer_kw := make([dynamic]tape.Step, h.scratch)
	defer { delete(outer_inst); delete(outer_kw) }
	factored_outer_paths(h, fo, &outer_inst, &outer_kw)

	is_obj := f.arr == nil
	if f.spine_leaf > 0 {
		l := &h.plan.leaves[f.spine_leaf - 1]
		lo := l.min_members if is_obj else l.min_items
		hi := l.max_members if is_obj else l.max_items
		if emit_factored_count_fails(h, fo, target, lo, hi, is_obj, outer_inst[:], outer_kw[:], nil, first_only) { return }
	}
	if f.arr != nil && f.arr.spine_unique && fo.arr_unique_failed {
		emit_built_factored_err(h, fo, target, .Not_Unique, fo.open_at, "uniqueItems", "", outer_inst[:], outer_kw[:], extra_step = tape.Name("uniqueItems"))
		if stop_emit(h, first_only) { return }
	}
	if !factor_eval(f, failed, 0) {
		emit_op_errors(h, fo, target, failed, 0, outer_inst[:], outer_kw[:], first_only)
		if stop_emit(h, first_only) { return }
	}
	want_uneval := !first_only && f.uneval_false
	if want_uneval || f.has_schema_closings {
		_, active := eval_parts(f, failed, 0, true)
		if want_uneval {
			u_kw := "unevaluatedProperties" if is_obj else "unevaluatedItems"
			emit_uneval_errors(h, fo, target, active, failed, outer_inst[:], outer_kw[:], {tape.Name(u_kw)})
			if stop_emit(h, first_only) { return }
		}
		if f.has_schema_closings {
			for cl, ci in f.closings {
				if cl.part != CLOSING_ROOT { continue }
				emit_closing_schema_errors(h, fo, target, ci, cl, active, failed, outer_inst[:], outer_kw[:], first_only)
				if stop_emit(h, first_only) { return }
			}
		}
	}
}

@(private = "file")
emit_op_errors :: proc(h: ^Checker, fo: ^Factored_Open, target: ^Sink, failed: u64, op_idx: i16, outer_inst, outer_kw: []tape.Step, first_only := false) #no_bounds_check {
	if stop_emit(h, first_only) { return }
	f := fo.factor
	op := f.ops[op_idx]
	switch op.kind {
	case .Part:
		if (failed & (u64(1) << op.bit)) != 0 {
			emit_part_errors(h, fo, target, failed, op.bit, outer_inst, outer_kw, first_only)
		}
	case .Any_Mask, .One_Mask, .Any, .One:
		is_mask := op.kind == .Any_Mask || op.kind == .One_Mask
		is_one := op.kind == .One_Mask || op.kind == .One
		if op.kind == .Any_Mask && op.is_enum {
			if (op.mask & ~failed) == 0 {
				emit_built_factored_err(h, fo, target, .Not_A_Member, fo.open_at, "enum", "", outer_inst, outer_kw, mid_site = op.site, extra_step = tape.Name("enum"))
			}
			return
		}
		hits := 0
		if is_mask {
			hits = int(intrinsics.count_ones(op.mask & ~failed))
		} else {
			for i in 0 ..< op.count {
				if factor_eval(f, failed, op.first + i) { hits += 1 }
			}
		}
		if (!is_one && hits > 0) || (is_one && hits == 1) { return }
		// Only a check without `arm_errors` collects a circuit that holds a choice, so the choice is named once.
		kw := "oneOf" if is_one else "anyOf"
		emit_built_factored_err(h, fo, target, .No_Arm if hits == 0 else .Many_Arms, fo.open_at, kw, "", outer_inst, outer_kw, mid_site = op.site, extra_step = tape.Name(kw))
	case .All:
		for i in 0 ..< op.count {
			if ch := op.first + i; !factor_eval(f, failed, ch) {
				emit_op_errors(h, fo, target, failed, ch, outer_inst, outer_kw, first_only)
				if stop_emit(h, first_only) { return }
			}
		}
	case .Not:
		if factor_eval(f, failed, op.first) {
			emit_built_factored_err(h, fo, target, .Not_Allowed, fo.open_at, "not", "", outer_inst, outer_kw, mid_site = op.site, extra_step = tape.Name("not"))
		}
	case .If:
		branch := op.count if factor_eval(f, failed, op.first) else op.else_op
		if branch >= 0 && !factor_eval(f, failed, branch) {
			emit_op_errors(h, fo, target, failed, branch, outer_inst, outer_kw, first_only)
		}
	}
}

@(private = "file")
emit_part_errors :: proc(h: ^Checker, fo: ^Factored_Open, target: ^Sink, failed: u64, b: u8, outer_inst, outer_kw: []tape.Step, first_only := false) #no_bounds_check {
	f := fo.factor
	pm := f.part_meta[b]
	bit := u64(1) << b
	is_obj := f.arr == nil

	if pm.const_kind != .None {
		kw := "const" if pm.const_kind == .Const else "enum"
		emit_built_factored_err(h, fo, target, .Not_A_Member, fo.open_at, kw, "", outer_inst, outer_kw, mid_site = pm.site, extra_step = tape.Name(kw))
		return
	}
	if pm.fail_leaf > 0 {
		l := &h.plan.leaves[pm.fail_leaf - 1]
		want := rules.Kind.Object if is_obj else rules.Kind.Array
		for kind in rules.judge_container(l, want) {
			kw := keyword_of_kind(kind, l, is_obj)
			exp := rules.operand_text(l, kind, is_obj, h.scratch)
			step: Maybe(tape.Step) = nil if (kind == .Not_Allowed && kw == "false") else tape.Step(tape.Name(kw))
			emit_built_factored_err(h, fo, target, kind, fo.open_at, kw, exp, outer_inst, outer_kw, mid_site = pm.site, extra_step = step)
			if len(exp) > 0 { delete(exp, h.scratch) }
			if first_only { break }
		}
		return
	}
	if pm.uneval_kw != "" {
		for cl, ci in f.closings {
			if cl.part == b {
				_, active_cl := eval_parts(f, failed, cl.root_op, true)
				if cl.is_false {
					if !first_only {
						emit_uneval_errors(h, fo, target, active_cl, failed, outer_inst, outer_kw, pm.site)
					}
				} else {
					emit_closing_schema_errors(h, fo, target, ci, cl, active_cl, failed, outer_inst, outer_kw, first_only)
				}
				break
			}
		}
		return
	}

	inst_buf := make([dynamic]tape.Step, h.scratch)
	kw_buf := make([dynamic]tape.Step, h.scratch)
	defer { delete(inst_buf); delete(kw_buf) }

	for &e in fo.err_entries {
		if (e.no_emit_mask & bit) != 0 { continue }
		switch e.kind {
		case .Direct:
			clear(&inst_buf)
			append_steps(h, &inst_buf, ..outer_inst)
			if e.has_member {
				append_steps(h, &inst_buf, tape.Step(tape.Name(e.member_name)) if is_obj else tape.Step(tape.Index(int(e.elem_idx))))
			}
			if len(e.sites) > 0 {
				for ms in e.sites {
					if (ms.parts & bit) == 0 { continue }
					append_kw_tail(h, &kw_buf, outer_kw, pm.site, ms.site, e.extra_kw, e.keyword)
					emit_built_factored_err(h, fo, target, e.err_kind, e.at, e.keyword, e.expected, inst_buf[:], kw_buf[:])
					if stop_emit(h, first_only) { return }
				}
			} else if e.part == b {
				append_kw_tail(h, &kw_buf, outer_kw, pm.site, nil, e.extra_kw, e.keyword)
				emit_built_factored_err(h, fo, target, e.err_kind, e.at, e.keyword, e.expected, inst_buf[:], kw_buf[:])
				if stop_emit(h, first_only) { return }
			}
		case .Choice_Span:
			for ms in e.sites {
				if (ms.parts & bit) == 0 { continue }
				for ci in e.choice_from ..< e.choice_to {
					no_ms := int(ci) < len(fo.choice_no_member) && fo.choice_no_member[ci]
					emit_choice_span_entry(h, fo, target, &fo.choice_sink.entries[ci], no_ms, int(e.base_kw_len), pm.site, ms.site, &kw_buf)
					if stop_emit(h, first_only) { return }
				}
			}
		}
	}

	if is_obj {
		for req in f.required {
			if (req.parts & bit) != 0 && !factored_is_seen(fo, req.member) {
				emit_built_factored_err(h, fo, target, .Missing_Field, fo.open_at, "required", h.plan.meta[f.block + req.member].name, outer_inst, outer_kw, mid_site = pm.site, extra_step = tape.Name("required"))
				if stop_emit(h, first_only) { return }
			}
		}
		for dr in f.dep_required {
			if (dr.parts & bit) != 0 && factored_is_seen(fo, dr.trigger) {
				for w in dr.wants {
					if !factored_is_seen(fo, w) {
						emit_built_factored_err(h, fo, target, .Missing_Field, fo.open_at, dr.keyword, h.plan.meta[f.block + w].name, outer_inst, outer_kw, mid_site = pm.site, extra_step = tape.Name(dr.keyword))
						if stop_emit(h, first_only) { return }
					}
				}
			}
		}
	} else {
		fa, st := f.arr, fo.arr_state
		if (fa.unique_parts & bit) != 0 && fo.arr_unique_failed {
			emit_built_factored_err(h, fo, target, .Not_Unique, fo.open_at, "uniqueItems", "", outer_inst, outer_kw, mid_site = pm.site, extra_step = tape.Name("uniqueItems"))
			if stop_emit(h, first_only) { return }
		}
		for c, ci in fa.contains {
			if c.part != b { continue }
			hits := st.contains_hits[ci] if (st != nil && ci < len(st.contains_hits)) else 0
			if hits < c.min_contains {
				kw := "minContains" if c.min_contains > 1 else "contains"
				emit_built_factored_err(h, fo, target, .Too_Few, fo.open_at, kw, "", outer_inst, outer_kw, mid_site = pm.site, extra_step = tape.Name(kw))
				if stop_emit(h, first_only) { return }
			}
			if hits > c.max_contains {
				emit_built_factored_err(h, fo, target, .Too_Many, fo.open_at, "maxContains", "", outer_inst, outer_kw, mid_site = pm.site, extra_step = tape.Name("maxContains"))
				if stop_emit(h, first_only) { return }
			}
		}
	}
	for cnt in (f.counts if is_obj else f.arr.counts) {
		if (cnt.parts & bit) != 0 && emit_factored_count_fails(h, fo, target, cnt.min_n, cnt.max_n, is_obj, outer_inst, outer_kw, pm.site, first_only) {
			return
		}
	}
}

@(private = "file")
emit_uneval_errors :: proc(h: ^Checker, fo: ^Factored_Open, target: ^Sink, active, failed: u64, outer_inst, outer_kw, u_site: []tape.Step) #no_bounds_check {
	f := fo.factor
	kw_buf := make([dynamic]tape.Step, h.scratch)
	inst_buf := make([dynamic]tape.Step, h.scratch)
	defer {
		delete(kw_buf)
		delete(inst_buf)
	}
	append_steps(h, &kw_buf, ..outer_kw)
	append_steps(h, &kw_buf, ..u_site)

	if f.arr == nil {
		if (active & f.eval_all) != 0 { return }
		for &sp in fo.seen_pos {
			fm := h.plan.uses[int(f.block) + int(sp.member_idx)].member if sp.member_idx >= 0 else factor_class(f, sp.cls)
			if (fm.evals & active) != 0 { continue }
			clear(&inst_buf)
			append_steps(h, &inst_buf, ..outer_inst)
			append_steps(h, &inst_buf, tape.Name(sp.name))
			emit_built_factored_err(h, fo, target, .Not_Allowed, sp.val_at, "false", "", inst_buf[:], kw_buf[:])
			if h.fatal != .None { return }
		}
		return
	}

	fa := f.arr
	eval_all := (active & fa.eval_all_items) != 0
	if fo.seen_count == 0 || eval_all { return }
	active_contains := active_contains_mask(fa, active, failed)
	st := fo.arr_state
	for i in 0 ..< int(fo.seen_count) {
		if i < len(fa.prefix) && (fa.prefix[i].evals & active) != 0 { continue }
		if st != nil && i < len(st.contains_evals) && (st.contains_evals[i] & active_contains) != 0 {
			continue
		}
		clear(&inst_buf)
		append_steps(h, &inst_buf, ..outer_inst)
		append_steps(h, &inst_buf, tape.Index(i))
		vat := st.elem_at[i] if (st != nil && i < len(st.elem_at)) else fo.open_at
		emit_built_factored_err(h, fo, target, .Not_Allowed, vat, "false", "", inst_buf[:], kw_buf[:])
		if h.fatal != .None { return }
	}
}

@(private = "file")
emit_closing_schema_errors :: proc(
	h: ^Checker,
	fo: ^Factored_Open,
	target: ^Sink,
	ci: int,
	cl: Factor_Closing,
	active, failed: u64,
	outer_inst, outer_kw: []tape.Step,
	first_only: bool,
) #no_bounds_check {
	if fo.extra == nil || len(fo.extra.uneval_fails) == 0 { return }
	f := fo.factor
	is_obj := f.arr == nil
	if is_obj {
		if (active & f.eval_all) != 0 { return }
	} else {
		fa := f.arr
		if (active & fa.eval_all_items) != 0 { return }
	}
	active_contains := active_contains_mask(f.arr, active, failed) if !is_obj else u64(0)
	inst_buf := make([dynamic]tape.Step, h.scratch)
	kw_buf := make([dynamic]tape.Step, h.scratch)
	defer {
		delete(inst_buf)
		delete(kw_buf)
	}
	for &u in fo.extra.uneval_fails {
		if int(u.closing_idx) != ci { continue }
		if (u.evals & active) != 0 { continue }
		if !is_obj {
			st := fo.arr_state
			if st != nil && int(u.elem_idx) < len(st.contains_evals) && (st.contains_evals[u.elem_idx] & active_contains) != 0 { continue }
		}
		if u.is_choice {
			for ei in u.choice_from ..< u.choice_to {
				no_ms := int(ei) < len(fo.choice_no_member) && fo.choice_no_member[ei]
				emit_choice_span_entry(h, fo, target, &fo.choice_sink.entries[ei], no_ms, int(u.base_kw_len), cl.site, nil, &kw_buf)
				if stop_emit(h, first_only) { return }
			}
		} else if u.leaf > 0 {
			l := &h.plan.leaves[u.leaf - 1]
			clear(&inst_buf)
			append_steps(h, &inst_buf, ..outer_inst)
			append_steps(h, &inst_buf, tape.Step(tape.Name(u.member_name)) if is_obj else tape.Step(tape.Index(int(u.elem_idx))))
			for k in u.fails {
				kw := keyword_of_kind(k, l, false)
				exp := rules.operand_text(l, k, false, h.scratch)
				append_kw_tail(h, &kw_buf, outer_kw, cl.site, nil, "", kw)
				emit_built_factored_err(h, fo, target, k, u.at, kw, exp, inst_buf[:], kw_buf[:])
				if len(exp) > 0 { delete(exp, h.scratch) }
				if stop_emit(h, first_only) { return }
			}
		}
	}
}

@(private = "file")
emit_built_factored_err :: proc(
	h: ^Checker,
	fo: ^Factored_Open,
	target: ^Sink,
	kind: Error_Kind,
	at: u64,
	keyword, expected: string,
	inst_steps, kw_base: []tape.Step,
	mid_site: []tape.Step = nil,
	extra_step: Maybe(tape.Step) = nil,
) {
	if target == nil && h.first_recorded { return }
	kw_steps_dyn: [dynamic]tape.Step
	kw_steps := kw_base
	if len(mid_site) > 0 || extra_step != nil {
		kw_steps_dyn.allocator = h.scratch
		append_steps(h, &kw_steps_dyn, ..kw_base)
		append_steps(h, &kw_steps_dyn, ..mid_site)
		if ex, has_ex := extra_step.?; has_ex { append_steps(h, &kw_steps_dyn, ex) }
		kw_steps = kw_steps_dyn[:]
	}
	defer delete(kw_steps_dyn)
	emit_check_error_steps(h, target, kind, at, keyword, expected, inst_steps, kw_steps, fo.saved_buffering)
}

