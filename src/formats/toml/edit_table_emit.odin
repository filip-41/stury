package toml

import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Table reorder and member-insert splice emission for TOML 1.0 and 1.1.

@(private)
emit_toml_table_reorder :: proc(
	cx: ^Section_Cx,
	base_c: tape.Node_Index,
	d: ^edit.Container_Delta,
	fr: Section_Frame,
	members: []Toml_Table_Member,
	allow_arr_owner: bool,
) -> (handled: bool, err: edit.Error) {
	edit.validate_delta_order(d.order[:], members, len(d.inserted_members), cx.allocator) or_return

	span_lo, span_hi := fr.span_hi, fr.span_lo
	total_ranges := 0
	first_sec_lo := u64(max(u64))
	for m in members {
		total_ranges += len(m.ranges)
		for r in m.ranges {
			span_lo, span_hi = min(span_lo, r.lo), max(span_hi, r.hi)
			if r.is_section && r.lo < first_sec_lo {
				first_sec_lo = r.lo
			}
		}
	}
	if span_lo >= span_hi {
		return false, nil
	}
	spans := make([][2]u64, total_ranges, cx.allocator) or_return
	defer delete(spans, cx.allocator)
	sidx := 0
	for m in members {
		for r in m.ranges {
			spans[sidx] = {r.lo, r.hi}
			sidx += 1
		}
	}
	if len(spans) > 1 {
		base_sort.by(spans, proc(a, b: [2]u64) -> bool { return a[0] < b[0] })
	}
	// O(S+R) two-pointer sweep over sections overlapping `[span_lo, span_hi)`.
	pi := 0
	for sec in cx.sections[sections_from_lo(cx, span_lo):] {
		if sec.head_lo >= span_hi {
			break
		}
		for pi < len(spans) && spans[pi][1] <= sec.head_lo {
			pi += 1
		}
		if pi >= len(spans) || sec.head_lo < spans[pi][0] || sec.body_hi > spans[pi][1] {
			return true, reflow_or_refuse(cx, "TOML table reorder spans a foreign section; pass reflow=true")
		}
	}
	if toml_spans_have_foreign_gap(cx.src, spans) {
		return true, reflow_or_refuse(cx, "TOML table reorder spans a foreign key or comment; pass reflow=true")
	}
	_, found_sec := toml_table_insert_pos_ex(cx, fr.path_pref, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
	need_implicit_hdr := len(fr.dot_pref) == 0 && len(fr.path_pref) > 0 && !found_sec
	moves := make([dynamic]edit.Move, 0, len(d.order) * 2 + 2, cx.allocator) or_return
	emitted_implicit_hdr, prev_no_nl, emitted_nonsec, emitted_sec_gap := false, false, false, false
	orig_has_sec_gap := false
	if first_sec_lo < max(u64) {
		_, orig_has_sec_gap = edit.preceded_by_blank_line(cx.src, first_sec_lo, span_lo)
	}
	// Emit non-section keys (pass 0) before `[section]` headers (pass 1) so section scoping never swallows sibling keys.
	for pass in 0 ..< 2 {
		want_sec := pass == 1
		for raw in d.order {
			k := int(raw)
			if k < len(members) {
				for r in members[k].ranges {
					if r.is_section != want_sec {
						continue
					}
					if prev_no_nl {
						append(&moves, edit.Move{text = transmute([]u8)cx.eol, written = true}) or_return
						prev_no_nl = false
					}
					if want_sec && emitted_nonsec && !emitted_sec_gap && orig_has_sec_gap {
						append(&moves, edit.Move{text = transmute([]u8)cx.eol, written = true}) or_return
						emitted_sec_gap = true
					}
					append(&moves, edit.Move{lo = r.lo, hi = r.hi}) or_return
					prev_no_nl = r.hi > r.lo && cx.src[r.hi - 1] != '\n'
					if !want_sec { emitted_nonsec = true }
				}
			} else {
				ins := d.inserted_members[k - len(members)]
				if (len(fr.dot_pref) == 0 && edit.node_kind(cx.ov, ins.value) == .Object) != want_sec {
					continue
				}
				if prev_no_nl {
					append(&moves, edit.Move{text = transmute([]u8)cx.eol, written = true}) or_return
					prev_no_nl = false
				}
				if want_sec && emitted_nonsec && !emitted_sec_gap && orig_has_sec_gap {
					append(&moves, edit.Move{text = transmute([]u8)cx.eol, written = true}) or_return
					emitted_sec_gap = true
				}
				if !want_sec { emitted_nonsec = true }
				if !want_sec && need_implicit_hdr && !emitted_implicit_hdr {
					if _, has_hdr := find_emitted_header(cx, fr.path_pref); !has_hdr {
						hb := make([dynamic]u8, 0, len(fr.out_path_pref) + 4, cx.allocator) or_return
						append_toml_header(&hb, fr.out_path_pref, false, cx.eol) or_return
						append(&moves, edit.Move{text = hb[:], written = true}) or_return
						emitted_implicit_hdr = true
					}
				}
				line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, fr.dot_pref) or_return
				append(&moves, edit.Move{text = line, written = true}) or_return
			}
		}
	}
	edit.push_splice(cx.splices, span_lo, span_hi, base_node = base_c, full_rewalk = true, moves = moves[:]) or_return
	if emitted_implicit_hdr {
		record_emitted_header(cx, fr.path_pref, span_lo, base_c, false) or_return
	}
	return true, nil
}

@(private)
emit_toml_table_inserts :: proc(
	cx: ^Section_Cx,
	base_c: tape.Node_Index,
	d: ^edit.Container_Delta,
	fr: Section_Frame,
	members: []Toml_Table_Member,
	allow_arr_owner: bool,
) -> edit.Error {
	if len(fr.dot_pref) == 0 {
		ins_pos, found_sec := toml_table_insert_pos_ex(cx, fr.path_pref, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
		if !found_sec && len(fr.path_pref) > 0 {
			impl_pos := toml_implicit_insert_pos(cx, fr.path_pref, fr.span_lo, fr.span_hi)
			scalar_batch := make([dynamic]u8, 0, 64, cx.allocator) or_return
			emitted_any_obj := false
			for pass in 0 ..< 2 {
				want_obj := pass == 1
				for ins in d.inserted_members {
					is_obj := edit.node_kind(cx.ov, ins.value) == .Object
					if is_obj != want_obj {
						continue
					}
					if is_obj {
						_, has_bl := edit.preceded_by_blank_line(cx.src, impl_pos, fr.span_lo)
						lb := emitted_any_obj || (impl_pos > 0 && !(impl_pos == fr.span_lo && fr.span_lo == fr.span_hi) && !has_bl)
						line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "", lead_blank = lb) or_return
						append_toml_line_splice(cx, impl_pos, line, base_c, end_insert = true) or_return
						emitted_any_obj = true
						continue
					}
					if len(scalar_batch) == 0 {
						_, has_bl := edit.preceded_by_blank_line(cx.src, impl_pos, fr.span_lo)
						if impl_pos > fr.span_lo && !has_bl {
							append(&scalar_batch, cx.eol) or_return
						}
						append_toml_header(&scalar_batch, fr.out_path_pref, false, cx.eol) or_return
					}
					line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "") or_return
					append(&scalar_batch, ..line) or_return
					delete(line, cx.allocator)
				}
				if pass == 0 && len(scalar_batch) > 0 {
					append_toml_line_splice(cx, impl_pos, scalar_batch[:], base_c, end_insert = true) or_return
					record_emitted_header(cx, fr.path_pref, impl_pos, base_c, true) or_return
					emitted_any_obj = true
				}
			}
			if len(scalar_batch) == 0 {
				delete(scalar_batch)
			}
			return nil
		}
		emitted_any := false
		for pass in 0 ..< 2 {
			want_obj := pass == 1
			for ins in d.inserted_members {
				is_obj_val := edit.node_kind(cx.ov, ins.value) == .Object
				if is_obj_val != want_obj {
					continue
				}
				pos := ins_pos
				if is_obj_val {
					pos = edit.trim_trailing_blank_lines(cx.src, fr.span_lo, fr.span_hi) if fr.span_hi < u64(len(cx.src)) else fr.span_hi
				}
				is_tail := true
				if ins.at >= 0 && ins.at < len(members) && len(members[ins.at].ranges) > 0 && is_obj_val == members[ins.at].is_section {
					pos = members[ins.at].ranges[0].lo
					is_tail = false
				}
				_, has_bl := edit.preceded_by_blank_line(cx.src, pos, fr.span_lo)
				lead_blank := is_obj_val && (emitted_any || (pos > 0 && !(pos == fr.span_lo && fr.span_lo == fr.span_hi) && !has_bl))
				line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "", lead_blank = lead_blank) or_return
				append_toml_line_splice(cx, pos, line, base_c, end_insert = is_tail) or_return
				emitted_any = true
			}
		}
		return nil
	}

	dot_ins_pos, has_non_sec := u64(0), false
	for m in members {
		if m.is_section {
			continue
		}
		for r in m.ranges {
			if !has_non_sec || r.hi > dot_ins_pos {
				dot_ins_pos, has_non_sec = r.hi, true
			}
		}
	}
	if !has_non_sec {
		dot_ins_pos, _ = toml_table_insert_pos_ex(cx, fr.owner_sec, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
	}
	for ins in d.inserted_members {
		pos := dot_ins_pos
		is_tail := true
		if ins.at >= 0 && ins.at < len(members) && !members[ins.at].is_section && len(members[ins.at].ranges) > 0 {
			pos = members[ins.at].ranges[0].lo
			is_tail = false
		}
		line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, fr.dot_pref) or_return
		append_toml_line_splice(cx, pos, line, base_c, end_insert = is_tail) or_return
	}
	return nil
}
