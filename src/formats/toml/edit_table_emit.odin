package toml

import "base:runtime"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Table reorder and member-insert splice emission for TOML 1.0 and 1.1.

@(private = "file")
toml_ranges_have_foreign_gap :: proc(cx: ^Section_Cx, members: []Toml_Table_Member) -> (has_gap: bool, err: runtime.Allocator_Error) {
	total := 0
	for m in members {
		total += len(m.ranges)
	}
	if total <= 1 {
		return false, nil
	}
	spans := make([][2]u64, total, cx.allocator) or_return
	defer delete(spans, cx.allocator)
	idx := 0
	for m in members {
		for r in m.ranges {
			spans[idx] = {r.lo, r.hi}
			idx += 1
		}
	}
	base_sort.by(spans, proc(a, b: [2]u64) -> bool { return a[0] < b[0] })
	max_hi := spans[0][1]
	for sp in spans[1:] {
		if sp[0] > max_hi {
			for b in cx.src[max_hi:sp[0]] {
				if b != ' ' && b != '\t' && b != '\r' && b != '\n' {
					return true, nil
				}
			}
		}
		max_hi = max(max_hi, sp[1])
	}
	return false, nil
}

@(private = "file")
toml_implicit_dotted_prefix :: proc "contextless" (cx: ^Section_Cx, fr: Section_Frame, span_lo: u64) -> (rel: string, ok: bool) {
	out_pref := fr.out_path_pref if len(fr.out_path_pref) > 0 else fr.path_pref
	if len(out_pref) == 0 {
		return "", false
	}
	idx := sections_from_lo(cx, span_lo)
	if idx == 0 {
		if len(cx.sections) > 0 && span_lo >= cx.sections[0].head_lo {
			return "", false
		}
		return out_pref, true
	}
	prev_sec := cx.sections[idx - 1]
	if span_lo < prev_sec.body_lo || span_lo >= prev_sec.body_hi {
		return "", false
	}
	if !path_matches_or_child(fr.path_pref, prev_sec.path) || len(fr.path_pref) <= len(prev_sec.path) {
		return "", false
	}
	depth := toml_dotted_depth(prev_sec.path)
	b := transmute([]u8)out_pref
	i, n := u64(0), u64(len(b))
	for _ in 0 ..< depth {
		if i >= n {
			return "", false
		}
		if b[i] == '"' || b[i] == '\'' {
			i = skip_toml_quoted(b, i, n)
		} else {
			for i < n && b[i] != '.' {
				i += 1
			}
		}
		if i >= n || b[i] != '.' {
			return "", false
		}
		i += 1
	}
	return out_pref[i:], i < n
}

@(private)
emit_toml_table_reorder :: proc(
	cx: ^Section_Cx,
	base_c: tape.Node_Index,
	d: ^edit.Container_Delta,
	fr: Section_Frame,
	members: []Toml_Table_Member,
	allow_arr_owner: bool,
) -> (handled: bool, err: edit.Error) {
	deleted_flags := edit.make_deleted_flags(members, cx.allocator) or_return
	defer delete(deleted_flags, cx.allocator)
	edit.validate_order(d.order[:], deleted_flags, len(d.inserted_members), cx.allocator) or_return

	span_lo, span_hi := fr.span_hi, fr.span_lo
	for m in members {
		for r in m.ranges {
			span_lo, span_hi = min(span_lo, r.lo), max(span_hi, r.hi)
		}
	}
	if span_lo >= span_hi {
		return false, nil
	}
	for sec in cx.sections[sections_from_lo(cx, span_lo):] {
		if sec.head_lo >= span_hi {
			break
		}
		owned := false
		outer: for m in members {
			for r in m.ranges {
				if sec.head_lo >= r.lo && sec.body_hi <= r.hi {
					owned = true
					break outer
				}
			}
		}
		if !owned {
			return true, reflow_or_refuse(cx, "TOML table reorder spans a foreign section; pass reflow=true", base_c)
		}
	}
	_, found_sec := toml_table_insert_pos_ex(cx, fr.path_pref, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
	need_implicit_hdr := len(fr.dot_pref) == 0 && len(fr.path_pref) > 0 && !found_sec
	use_dotted_ins := false
	ins_dot_pref := fr.dot_pref
	if need_implicit_hdr || len(fr.dot_pref) > 0 {
		if has_gap := toml_ranges_have_foreign_gap(cx, members) or_return; has_gap {
			return true, reflow_or_refuse(cx, "TOML table reorder with dotted keys spans a foreign key; pass reflow=true", base_c)
		}
	}
	if need_implicit_hdr {
		has_base_nonsec, has_ins_scalar := false, false
		for raw in d.order {
			k := int(raw)
			if k < len(members) {
				for r in members[k].ranges {
					if !r.is_section {
						has_base_nonsec = true
						break
					}
				}
			} else if edit.node_kind(cx.ov, d.inserted_members[k - len(members)].value) != .Object {
				has_ins_scalar = true
			}
		}
		// Fallback for implicit tables without `.Dotted` style bits (parsed dotted+subtable entries have `len(fr.dot_pref) > 0`).
		if has_base_nonsec && has_ins_scalar {
			rel, ok := toml_implicit_dotted_prefix(cx, fr, span_lo)
			if !ok {
				return true, reflow_or_refuse(cx, "TOML table reorder with dotted keys and implicit header requires reflow=true", base_c)
			}
			use_dotted_ins = true
			ins_dot_pref = rel
		}
	}
	moves := make([dynamic]edit.Move, 0, len(d.order) * 2 + 2, cx.allocator) or_return
	emitted_implicit_hdr, prev_no_nl, emitted_nonsec, emitted_sec_gap := false, false, false, false
	// Check whether the original span had a blank line before its first `[section]` header.
	orig_has_sec_gap := false
	{
		first_sec_lo := u64(max(u64))
		for m in members {
			for r in m.ranges {
				if r.is_section && r.lo < first_sec_lo { first_sec_lo = r.lo }
			}
		}
		if first_sec_lo < max(u64) && first_sec_lo > span_lo {
			p := first_sec_lo
			for p > span_lo && (cx.src[p - 1] == ' ' || cx.src[p - 1] == '\t') { p -= 1 }
			if p > span_lo && cx.src[p - 1] == '\n' {
				p -= 1
				if p > span_lo && cx.src[p - 1] == '\r' { p -= 1 }
				for p > span_lo && (cx.src[p - 1] == ' ' || cx.src[p - 1] == '\t') { p -= 1 }
				if p > span_lo && cx.src[p - 1] == '\n' {
					orig_has_sec_gap = true
				}
			}
		}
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
				if !want_sec && need_implicit_hdr && !use_dotted_ins && !emitted_implicit_hdr {
					emitted_implicit_hdr = true
					hb := make([dynamic]u8, 0, len(fr.out_path_pref) + 4, cx.allocator) or_return
					append_toml_header(&hb, fr.out_path_pref, false, cx.eol) or_return
					append(&moves, edit.Move{text = hb[:], written = true}) or_return
				}
				dot_p := ins_dot_pref if !want_sec else fr.dot_pref
				line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, dot_p) or_return
				append(&moves, edit.Move{text = line, written = true}) or_return
			}
		}
	}
	edit.push_splice(cx.splices, span_lo, span_hi, base_node = base_c, full_rewalk = true, moves = moves[:]) or_return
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
			for ins in d.inserted_members {
				if edit.node_kind(cx.ov, ins.value) == .Object {
					line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "") or_return
					append_toml_line_splice(cx, impl_pos, line, base_c, end_insert = true) or_return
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
			if len(scalar_batch) > 0 {
				append_toml_line_splice(cx, impl_pos, scalar_batch[:], base_c, end_insert = true) or_return
				record_emitted_header(cx, fr.path_pref, impl_pos, base_c, true) or_return
			} else {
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
				pos := (edit.trim_trailing_blank_lines(cx.src, fr.span_lo, fr.span_hi) if fr.span_hi < u64(len(cx.src)) else fr.span_hi) if is_obj_val else ins_pos
				is_tail := true
				if ins.at >= 0 && ins.at < len(members) && len(members[ins.at].ranges) > 0 && is_obj_val == members[ins.at].is_section {
					pos = members[ins.at].ranges[0].lo
					is_tail = false
				}
				line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "") or_return
				_, has_bl := edit.preceded_by_blank_line(cx.src, pos, fr.span_lo)
				if is_obj_val && !emitted_any && ((pos == fr.span_lo && fr.span_lo == fr.span_hi) || has_bl) && len(line) >= len(cx.eol) && string(line[:len(cx.eol)]) == cx.eol {
					trimmed := slice.clone(line[len(cx.eol):], cx.allocator) or_return
					delete(line, cx.allocator)
					line = trimmed
				}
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
