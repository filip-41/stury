// Factored held-object key routing and single-pass scalar evaluation runtime.
package check

import "base:intrinsics"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
factor_class :: #force_inline proc "contextless" (f: ^Factor, cls: u8) -> ^Factor_Member #no_bounds_check {
	return f.class0 if len(f.classes) == 0 else f.classes[cls]
}

@(private = "file")
mark_unknown_class :: #force_inline proc(h: ^Checker, fo: ^Factored_Open, cls: u8) -> bool #no_bounds_check {
	if cls < 64 {
		fo.unknown_classes |= u64(1) << cls
		return true
	}
	return mark_unknown_class_hi(h, fo, cls)
}

@(private, cold)
ensure_factored_extra :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open) -> ^Factored_Extra {
	if fo.extra != nil { return fo.extra }
	ex, err := new(Factored_Extra, h.scratch)
	if err != nil {
		h.fatal = .No_Memory
		return nil
	}
	ex.uneval_fails.allocator = h.scratch
	fo.extra = ex
	return ex
}

@(private = "file", cold)
mark_unknown_class_hi :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, cls: u8) -> bool #no_bounds_check {
	ex := ensure_factored_extra(h, fo)
	if ex == nil { return false }
	ex.has_unk_hi = true
	ex.unknown_hi[(cls - 64) >> 6] |= u64(1) << ((cls - 64) & 63)
	return true
}

@(private = "file")
factored_mark_seen :: #force_inline proc "contextless" (fo: ^Factored_Open, idx: i32) -> bool #no_bounds_check {
	if fo.factor.members <= 64 {
		bit := u64(1) << uint(idx)
		if (fo.seen_mask & bit) != 0 { return true }
		fo.seen_mask |= bit
		return false
	}
	w, bit := idx >> 6, u64(1) << uint(idx & 63)
	if (fo.seen_wide[w] & bit) != 0 { return true }
	fo.seen_wide[w] |= bit
	return false
}

@(private)
factored_is_seen :: #force_inline proc "contextless" (fo: ^Factored_Open, idx: i32) -> bool #no_bounds_check {
	if fo.factor.members <= 64 { return (fo.seen_mask & (u64(1) << uint(idx))) != 0 }
	return (fo.seen_wide[idx >> 6] & (u64(1) << uint(idx & 63))) != 0
}

@(private)
factored_key :: proc(h: ^Checker, fo: ^Factored_Open, key: string, key_owned: bool, at: u64) -> (skip: bool, doomed: bool) #no_bounds_check {
	return factored_key_impl(false, h, fo, key, key_owned, at)
}

@(private, cold)
factored_key_xml :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, key: string, key_owned: bool, at: u64) -> (skip: bool, doomed: bool) #no_bounds_check {
	skip, doomed = factored_key_impl(true, h, fo, key, key_owned, at)
	return skip, doomed
}

@(private = "file")
factored_key_impl :: #force_inline proc($XML: bool, h: ^Checker, fo: ^Factored_Open, key: string, key_owned: bool, at: u64) -> (skip: bool, doomed: bool) #no_bounds_check {
	if !charge_step_one(h) { return false, true }
	fo := fo
	f := fo.factor
	failed_before := fo.failed
	fo.seen_count += 1

	m := &h.plan.meta[f.block + f.members]
	idx := member_find(h.plan, m, key)
	when XML {
		colon := strings.index_byte(key, ':')
		if idx < 0 && colon > 0 {
			if lidx := member_find(h.plan, m, key[colon + 1:]); lidx >= 0 {
				idx = lidx
			}
		}
		if h.sp > 0 && .Is_Object in h.frames[h.sp - 1].flags {
			if xml_cm_step(h, h.sp, key, at, key_owned = key_owned, key_owner = fo.owner, is_unknown = idx < 0) {
				return false, true
			}
		}
		if idx >= 0 {
			if colon > 0 {
				if !xml_note_key_ns(h, key, key_owned, colon, at, fo.owner) { return false, true }
			} else if len(h.plan.target_ns) > 0 {
				if !xml_note_key_ns(h, key, key_owned, -1, at, fo.owner) { return false, true }
			}
		}
	}
	fm: ^Factor_Member
	if idx >= 0 {
		if factored_mark_seen(fo, idx) && (h.dups == .First || h.dups == .Last || (h.dups == .Group && !h.in_doc_group)) {
			h.need_reread = true
			return false, true
		}
		fm = h.plan.uses[f.block + idx].member
	} else {
		if h.dups == .First || h.dups == .Last || (h.dups == .Group && !h.in_doc_group) {
			if fo.unk_tracker < 0 {
				fo.unk_tracker = i32(open_tracker(h))
				if fo.unk_tracker < 0 {
					h.fatal = .No_Memory
					return false, true
				}
			}
			tr := tracker_at(h, int(fo.unk_tracker))
			if tracker_has(tr, key) {
				h.need_reread = true
				return false, true
			}
			if !tracker_add(h, tr, key, key_owned) {
				h.fatal = .No_Memory
				return false, true
			}
		}
		if len(f.patterns) == 0 {
			fo.last_cls = 0
			fo.unknown_classes |= 1
			fm = f.class0
		} else {
			cls := pattern_class(h, f, key)
			if h.fatal != .None { return false, true }
			fo.last_cls = cls
			if !mark_unknown_class(h, fo, cls) { return false, true }
			fm = f.classes[cls]
		}
	}

	if len(f.keys) > 0 {
		rec_first := !fo.collect_errors && factored_can_record_first(h, fo)
		fo_idx := h.nf - 1
		for fk in f.keys {
			if !charge_step_one(h) { return false, true }
			if judged(fo, fk.parts) { continue }
			if fk.record >= 0 {
				if !eval_key_record(h, fo_idx, fk, key, &rec_first) { return false, true }
				fo = factored_at(h, fo_idx)
				continue
			}
			l := &h.plan.leaves[fk.leaf - 1]
			kfails := key_fails_leaf(h, l, key)
			if h.fatal != .None { return false, true }
			if kfails != {} {
				fo.failed |= fk.parts
				if (fo.collect_errors || rec_first) && (fk.parts & ~f.no_emit_mask) != 0 {
					for m := fk.parts & ~f.no_emit_mask; m != 0; m &= m - 1 {
						factored_note_leaf_fails(h, fo, l, kfails, at, false, nil, u8(intrinsics.count_trailing_zeros(m)), key, key_owned, 0, true, &rec_first, "propertyNames")
						if h.fatal != .None { return false, true }
						if !fo.collect_errors { break }
					}
				}
			}
		}
		if fo.failed != failed_before && can_doom_factored(h, f, fo.failed) {
			fo.active_member = nil
			return false, true
		}
	}

	fo.active_member = fm
	if fo.collect_errors && f.arr == nil { fo.cur_seen_idx, fo.cur_seen_cls = idx, fo.last_cls }
	need_err_val := fo.collect_errors && ((fm != nil && fm.refuse != 0) || f.has_false_closings || names_unevaluated(fo, fm))
	if fm == nil {
		when XML {
			if xml_has_pending_wc(h) { return false, false }
		}
		return !(need_err_val || (f.has_schema_closings && need_schema_closing_cold(f, nil))), false
	}
	fo.failed |= fm.refuse
	need_refuse_val_err := fm.refuse != 0 && !fo.collect_errors && factored_can_record_first(h, fo) && (fm.refuse & ~f.no_emit_mask) != 0
	if !need_refuse_val_err && fo.failed != failed_before && can_doom_factored(h, f, fo.failed) { return false, true }
	if need_refuse_val_err { return false, false }
	alive := f.all_parts if (fo.collect_errors || !f.monotone) else (f.all_parts & ~fo.failed)
	need_val := fm.table != nil && (fm.table.all & alive) != 0
	for fl in fm.leaves {
		if need_val { break }
		need_val = (fl.parts & alive) != 0
	}
	for ch in fm.choices {
		if need_val { break }
		need_val = (ch.parts & alive) != 0
	}
	if need_val || need_err_val { return false, false }
	return !(f.has_schema_closings && need_schema_closing_cold(f, fm)), false
}

@(private = "file", cold)
eval_key_record :: #force_no_inline proc(h: ^Checker, fo_idx: int, fk: Factor_Keys, key: string, rec_first: ^bool) -> bool {
	fo := factored_at(h, fo_idx)
	f := fo.factor
	loud := (fo.collect_errors || rec_first^) && (fk.parts & ~f.no_emit_mask) != 0
	fr := &h.frames[h.sp - 1]
	had_key := .Has_Key in fr.flags
	if had_key { fr.flags -= {.Has_Key} }
	passed: bool
	mark, outer_kw: int
	if loud {
		guard: Choice_Sink_Guard
		guard, mark, outer_kw = choice_sink_enter(h, fo, fo_idx)
		passed = subcheck_key_string(h, key, h.format, fk.record, fo.owner, quiet = false)
		choice_sink_leave(h, guard)
	} else {
		passed = subcheck_key_string(h, key, h.format, fk.record, nil, quiet = true)
	}
	if had_key { h.frames[h.sp - 1].flags += {.Has_Key} }
	if h.fatal != .None { return false }
	fo = factored_at(h, fo_idx)
	if !passed {
		fo.failed |= fk.parts
		if loud {
			if end := len(fo.choice_sink.entries); end > mark {
				if fo.collect_errors {
					factored_buf_err(h, fo, Factored_Err{
						kind = .Choice_Span, no_emit_mask = f.no_emit_mask,
						choice_from = mark, choice_to = end, base_kw_len = outer_kw, sites = fk.sites,
					})
				} else {
					emit_first_choice_span_entry(h, fo, mark, outer_kw, fk.sites)
					rec_first^ = false
				}
			}
		}
	}
	return h.fatal == .None
}

@(private = "file", cold)
need_schema_closing_cold :: #force_no_inline proc "contextless" (f: ^Factor, fm: ^Factor_Member) -> bool #no_bounds_check {
	evals := fm.evals if fm != nil else u64(0)
	for cl in f.closings {
		if !cl.is_false && (evals & cl.always_eval) == 0 { return true }
	}
	return false
}

@(private = "file")
pattern_class :: proc(h: ^Checker, f: ^Factor, key: string) -> u8 {
	cls := u8(0)
	for re, i in f.patterns {
		found, ok := run_regex_search(h, re, key)
		if !ok { return 0 }
		if found { cls |= u8(1) << uint(i) }
	}
	return cls
}

// Where the value being judged sits in the container `fo` has open: the key of the member under an object, the index
// of the element under an array.
@(private)
value_place :: #force_inline proc "contextless" (h: ^Checker, fo: ^Factored_Open) -> (key: string, key_owned: bool, elem_idx: u64) {
	if fo.factor.arr != nil { return "", false, fo.seen_count - 1 }
	if h.sp > 0 { return h.frames[h.sp - 1].key_name, .Key_Owned in h.frames[h.sp - 1].flags, 0 }
	return
}

// Whether the value of member `fm` may be named by `unevaluated*: false`: a member no part evaluates, or any member when
// errors are collected over a circuit that may pass with a failed part, whose annotations are then dropped.
@(private = "file")
names_unevaluated :: #force_inline proc "contextless" (fo: ^Factored_Open, fm: ^Factor_Member) -> bool {
	f := fo.factor
	if !f.uneval_false { return false }
	if fo.collect_errors && !f.direct_errors { return true }
	return f.eval_all == 0 && (fm == nil || fm.evals == 0)
}

@(private)
factored_begin_value :: proc(h: ^Checker, fo: ^Factored_Open, fm: ^Factor_Member, val_at: u64) {
	if !fo.collect_errors || fo.factor.arr != nil { return }
	f := fo.factor
	has_key := h.sp > 0 && .Has_Key in h.frames[h.sp - 1].flags
	cur_key := h.frames[h.sp - 1].key_name if has_key else ""
	cur_owned := .Key_Owned in h.frames[h.sp - 1].flags if has_key else false
	clone_if :: proc(h: ^Checker, s: string, need: bool) -> (string, bool, bool) {
		if !need || len(s) == 0 { return s, false, true }
		cp, err := strings.clone(s, h.scratch)
		if err != nil {
			h.fatal = .No_Memory
			return "", false, false
		}
		return cp, true, true
	}
	need_uneval := names_unevaluated(fo, fm)
	if (need_uneval || f.has_false_closings) && has_key {
		nm, nm_owned, ok := clone_if(h, cur_key, cur_owned)
		if !ok { return }
		if _, aerr := append(&fo.seen_pos, Seen_Member_Pos{name = nm, name_owned = nm_owned, val_at = val_at, member_idx = fo.cur_seen_idx, cls = fo.cur_seen_cls}); aerr != nil {
			if nm_owned { delete(nm, h.scratch) }
			h.fatal = .No_Memory
			return
		}
	}
	if fm != nil && fm.refuse != 0 && (fm.refuse & ~f.no_emit_mask) != 0 {
		nm, nm_owned, ok := clone_if(h, cur_key, cur_owned)
		if !ok { return }
		factored_buf_err(h, fo, Factored_Err{
			kind = .Direct, no_emit_mask = f.no_emit_mask, err_kind = .Not_Allowed, at = val_at,
			keyword = "false", member_name = nm, member_owned = nm_owned, has_member = true, sites = fm.refuse_sites,
		})
	}
}

@(private)
factored_scalar :: proc(h: ^Checker, fo: ^Factored_Open, t: tape.Token) -> (doomed: bool) #no_bounds_check {
	fm := fo.active_member
	fo.active_member = nil
	if fo.collect_errors && fo.factor.arr == nil {
		factored_begin_value(h, fo, fm, t.lo)
		if h.fatal != .None { return true }
	}
	if fm == nil {
		if fo.factor.has_schema_closings {
			return factored_scalar_closings_only(h, fo, t)
		}
		return false
	}
	f := fo.factor
	failed_before := fo.failed
	collect := fo.collect_errors
	cur_key, cur_owned, elem_idx := value_place(h, fo)
	rec_first, probed := false, collect
	if !collect && fm.refuse != 0 && (fm.refuse & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
		record_first_factored_err(h, fo, .Not_Allowed, t.lo, "false", "", cur_key, elem_idx, true, fm.refuse_sites)
		rec_first = !h.first_recorded
	}

	fo_idx := h.nf - 1
	if h.xml_active {
		return factored_scalar_xml(h, fo, fm, f, fo_idx, t, cur_key, cur_owned, elem_idx, collect, failed_before, rec_first, probed)
	}

	if tbl := fm.table; tbl != nil {
		if !factored_eval_table(h, fo, fm, f, tbl, t, cur_key, cur_owned, elem_idx, collect, &rec_first, &probed) {
			return true
		}
	}

	for fl in fm.leaves {
		if !charge_step_one(h) { return true }
		if judged(fo, fl.parts) { continue }
		l := &h.plan.leaves[fl.leaf - 1]
		fails := eval_scalar_leaf(h, l, t)
		if h.fatal != .None { return true }
		if fails != {} {
			fo.failed |= fl.parts
			if (fl.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
				factored_note_leaf_fails(h, fo, l, fails, t.lo, false, fl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
				if h.fatal != .None { return true }
			}
		}
	}

	if len(fm.choices) > 0 {
		for ch in fm.choices {
			if !charge_step_one(h) { return true }
			if judged(fo, ch.parts) { continue }
			if (ch.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
				guard, mark, outer_kw := choice_sink_enter(h, fo, fo_idx)
				passed := scalar_passes_record_emit(h, ch.record, t, fo.owner)
				choice_sink_leave(h, guard)
				if !passed {
					fo.failed |= ch.parts
					if end := len(fo.choice_sink.entries); end > mark {
						if collect {
							factored_buf_err(h, fo, Factored_Err{
								kind = .Choice_Span, no_emit_mask = f.no_emit_mask,
								choice_from = mark, choice_to = end, base_kw_len = outer_kw, sites = ch.sites,
							})
						} else {
							emit_first_choice_span_entry(h, fo, mark, outer_kw, ch.sites)
							rec_first = false
						}
					}
				}
			} else {
				if !scalar_passes_record(h, ch.record, t) {
					fo.failed |= ch.parts
				}
			}
			if h.fatal != .None { return true }
		}
	}
	if f.has_schema_closings {
		eval_scalar_closings(h, fo, fm, t, cur_key, cur_owned, elem_idx)
		if h.fatal != .None { return true }
	}
	return fo.failed != failed_before && can_doom_factored(h, f, fo.failed)
}

@(private = "file")
factored_eval_table :: #force_inline proc(
	h: ^Checker,
	fo: ^Factored_Open,
	fm: ^Factor_Member,
	f: ^Factor,
	tbl: ^Factor_Table,
	t: tape.Token,
	cur_key: string,
	cur_owned: bool,
	elem_idx: u64,
	collect: bool,
	rec_first, probed: ^bool,
) -> bool #no_bounds_check {
	if !charge_step_one(h) { return false }
	matched_parts := u64(0)
	buf: [128]u8 = ---
	text, owned, text_ok := token_decoded_scalar(h, t, buf[:])
	if !text_ok {
		if t.kind != .Number {
			h.fatal = .No_Memory
			return false
		}
		fo.failed |= tbl.all
	} else {
		defer if owned {
			delete(text, h.scratch)
		}
		tk := tape.Kind.String if t.kind == .Plain else t.kind
		num_buf: [64]u8 = ---
		lookup_text, lookup_owned, valid_scalar := text, false, true
		if tk == .Number {
			nt, nown, nok := normalize_token_number(h, t, text, num_buf[:])
			if !nok {
				valid_scalar = false
			} else {
				lookup_text, lookup_owned = nt, nown
			}
		} else if t.kind == .Plain {
			str_parts := u64(0)
			if idx, found := rules.enum_find(tbl.keys, .String, text, h.scratch); found {
				str_parts = tbl.parts[idx]
			}
			tk, lookup_text = infer_plain_scalar_kind(text)
			if tk == .String {
				matched_parts = str_parts
				valid_scalar = false
			} else if str_parts != 0 {
				// A leaf that accepts the inferred plain kind resolves `text` as `tk`, not `.String`,
				// matching `resolve_plain_token`.
				for tfl in fm.table_leaves {
					if (tfl.parts & str_parts) == 0 { continue }
					pl := h.plan.leaves[tfl.leaf - 1].plain
					prefers_inferred :=
						(tk == .Null && .Null in pl) ||
						((tk == .True || tk == .False) && .Bool in pl) ||
						(tk == .Number && (.Number in pl || .Integer in pl))
					if prefers_inferred { str_parts &~= tfl.parts }
				}
				matched_parts = str_parts
			}
		}
		if valid_scalar {
			if idx, found := rules.enum_find(tbl.keys, tk, lookup_text, h.scratch); found {
				matched_parts |= tbl.parts[idx]
			}
		}
		fo.failed |= tbl.all & ~matched_parts
		if lookup_owned { delete(lookup_text, h.scratch) }
	}
	bad_tbl := tbl.all & ~matched_parts
	if bad_tbl != 0 && (bad_tbl & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, rec_first, probed) {
		for tfl in fm.table_leaves {
			if (tfl.parts & bad_tbl & ~f.no_emit_mask) == 0 { continue }
			l := &h.plan.leaves[tfl.leaf - 1]
			fails := eval_scalar_leaf(h, l, t)
			if h.fatal != .None { return false }
			if fails != {} {
				factored_note_leaf_fails(h, fo, l, fails, t.lo, false, tfl.sites, 0, cur_key, cur_owned, elem_idx, true, rec_first)
				if h.fatal != .None { return false }
				if !collect { break }
			}
		}
	}
	return true
}

@(private = "file", cold)
factored_scalar_xml :: #force_no_inline proc(
	h: ^Checker,
	fo: ^Factored_Open,
	fm: ^Factor_Member,
	f: ^Factor,
	fo_idx: int,
	t: tape.Token,
	cur_key: string,
	cur_owned: bool,
	elem_idx: u64,
	collect: bool,
	failed_before: u64,
	rec_first_in, probed_in: bool,
) -> (doomed: bool) #no_bounds_check {
	rec_first, probed := rec_first_in, probed_in
	eval_xml_resolved :: proc(
		h: ^Checker,
		fo: ^Factored_Open,
		fo_idx: int,
		rec_idx: i32,
		parts: u64,
		sites: []Member_Site,
		t: tape.Token,
		skip_root_xsi, collect: bool,
		rec_first, probed: ^bool,
	) -> bool {
		f := fo.factor
		commit_ids := (parts & ~f.no_emit_mask) != 0 && f.direct_errors && !xml_in_speculative_scope(h)
		if (parts & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, rec_first, probed) {
			guard, mark, outer_kw := choice_sink_enter(h, fo, fo_idx)
			passed := xml_factored_resolved_passes(h, rec_idx, fo.owner, t, emit = true, skip_root_xsi = skip_root_xsi, commit_ids = commit_ids)
			choice_sink_leave(h, guard)
			if !passed {
				fo.failed |= parts
				if end := len(fo.choice_sink.entries); end > mark {
					if collect {
						factored_buf_err(h, fo, Factored_Err{
							kind = .Choice_Span, no_emit_mask = f.no_emit_mask,
							choice_from = mark, choice_to = end, base_kw_len = outer_kw, sites = sites,
						})
					} else {
						emit_first_choice_span_entry(h, fo, mark, outer_kw, sites)
						rec_first^ = false
					}
				}
			}
		} else {
			if !xml_factored_resolved_passes(h, rec_idx, fo.owner, t, emit = false, skip_root_xsi = skip_root_xsi, commit_ids = commit_ids) {
				fo.failed |= parts
			}
		}
		return h.fatal == .None
	}

	eval_leaf_list :: proc(
		h: ^Checker,
		fo: ^Factored_Open,
		fo_idx: int,
		leaves: []Factor_Leaf,
		t: tape.Token,
		cur_key: string,
		cur_owned: bool,
		elem_idx: u64,
		collect: bool,
		rec_first, probed: ^bool,
	) -> bool {
		f := fo.factor
		for fl in leaves {
			if !charge_step_one(h) { return false }
			if judged(fo, fl.parts) { continue }
			l := &h.plan.leaves[fl.leaf - 1]
			fails: rules.Failures
			resolved_rec_idx := i32(-1)
			xml_handled := false
			xml_handled, resolved_rec_idx, fails = xml_preflight_factored_leaf(h, fl.leaf, fo.owner, t)
			if h.fatal != .None { return false }
			if xml_handled {
				if resolved_rec_idx >= 0 {
					if !eval_xml_resolved(h, fo, fo_idx, resolved_rec_idx, fl.parts, fl.sites, t, true, collect, rec_first, probed) {
						return false
					}
					continue
				}
			} else {
				fails = eval_scalar_leaf(h, l, t)
				if h.fatal != .None { return false }
				if .Wrong_Kind in fails && h.is_xml && t.kind == .String {
					fails = eval_xml_scalar_leaf(h, l, t, fails)
					if h.fatal != .None { return false }
				}
				if fails == {} && h.plan.has_xml_ids && t.kind != .Null {
					if role := rules.leaf_id_role(l); role != .None {
						commit := (fl.parts & ~f.no_emit_mask) != 0 && f.direct_errors && !xml_in_speculative_scope(h)
						if !xml_record_factored_leaf_id(h, role, t, fl.leaf, commit) {
							if h.fatal != .None { return false }
							fails += {.Not_Unique}
						}
					}
				}
			}
			if fails != {} {
				fo.failed |= fl.parts
				if (fl.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, rec_first, probed) {
					factored_note_leaf_fails(h, fo, l, fails, t.lo, false, fl.sites, 0, cur_key, cur_owned, elem_idx, true, rec_first)
					if h.fatal != .None { return false }
				}
			}
		}
		return true
	}

	bypass_tbl := false
	if fm.table != nil {
		if h.xml_state != nil && len(h.xml_state.pending_attrs) > 0 {
			bypass_tbl = true
		} else if len(h.plan.xml_leaf_info) > 0 {
			for tfl in fm.table_leaves {
				if .Abstract in h.plan.xml_leaf_info[tfl.leaf - 1].flags {
					bypass_tbl = true
					break
				}
			}
		}
	}

	if tbl := fm.table; tbl != nil && !bypass_tbl {
		if !factored_eval_table(h, fo, fm, f, tbl, t, cur_key, cur_owned, elem_idx, collect, &rec_first, &probed) {
			return true
		}
	} else if bypass_tbl {
		if !eval_leaf_list(h, fo, fo_idx, fm.table_leaves, t, cur_key, cur_owned, elem_idx, collect, &rec_first, &probed) {
			return true
		}
	}

	if !eval_leaf_list(h, fo, fo_idx, fm.leaves, t, cur_key, cur_owned, elem_idx, collect, &rec_first, &probed) {
		return true
	}

	if len(fm.choices) > 0 {
		for ch in fm.choices {
			if !charge_step_one(h) { return true }
			if judged(fo, ch.parts) { continue }
			if !eval_xml_resolved(h, fo, fo_idx, ch.record, ch.parts, ch.sites, t, false, collect, &rec_first, &probed) {
				return true
			}
		}
	}
	if f.has_schema_closings {
		eval_scalar_closings(h, fo, fm, t, cur_key, cur_owned, elem_idx)
		if h.fatal != .None { return true }
	}
	return fo.failed != failed_before && can_doom_factored(h, f, fo.failed)
}

// True when the first error of this value may still be recorded. A value that fails nothing never asks.
@(private)
probe_record_first :: #force_inline proc "contextless" (h: ^Checker, fo: ^Factored_Open, rec_first, probed: ^bool) -> bool {
	if !probed^ {
		probed^ = true
		rec_first^ = factored_can_record_first(h, fo)
	}
	return fo.collect_errors || rec_first^
}

@(private)
scalar_passes_record_emit :: proc(h: ^Checker, rec_idx: i32, t: tape.Token, owner: ^Record) -> bool {
	r := &h.plan.records[rec_idx]
	if .Held in r.flags { return eval_held_scalar(h, r, t) }
	if .Has_Attrs not_in r.fast_flags || !h.xml_active {
		return true if r.rule_set == 0 else judge_scalar_token(h, &h.plan.leaves[r.rule_set - 1], t, r)
	}
	ok := scalar_passes_record_emit_attrs(h, r, t)
	if h.fatal != .None { return false }
	if !ok && h.sink == nil { return false }
	if r.rule_set > 0 && !judge_scalar_token(h, &h.plan.leaves[r.rule_set - 1], t, r) { ok = false }
	return ok
}

@(private = "file")
infer_plain_scalar_kind :: proc "contextless" (text: string) -> (tape.Kind, string) {
	if len(text) == 0 || text == "null" { return .Null, "" }
	if text == "true" { return .True, "" }
	if text == "false" { return .False, "" }
	if _, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); ok { return .Number, text }
	return .String, text
}
