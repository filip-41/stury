package toml

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Structural table, dotted-key, and array-of-tables (`[[aot]]`) editing for TOML 1.0 and 1.1.

// Binary-searches `cx.sections` (strictly ascending by `head_lo`) for the first section with `head_lo >= span_lo`.
@(private = "file")
sections_from_lo :: #force_inline proc "contextless" (cx: ^Section_Cx, span_lo: u64) -> int #no_bounds_check {
	lo, hi := 0, len(cx.sections)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if cx.sections[mid].head_lo < span_lo {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

@(private)
collect_aot_items :: proc(cx: ^Section_Cx, path_pref: string, span_lo, span_hi: u64, deleted_indices: []u32) -> (items: [dynamic]Aot_Item, err: runtime.Allocator_Error) {
	items = make([dynamic]Aot_Item, 0, 4, cx.allocator) or_return
	defer if err != nil {
		delete(items)
	}
	for si := sections_from_lo(cx, span_lo); si < len(cx.sections); si += 1 {
		sec := cx.sections[si]
		if sec.head_lo >= span_hi {
			break
		}
		if sec.body_hi > span_hi || !sec.is_array || sec.path != path_pref {
			continue
		}
		hi := sec.body_hi
		for sub in cx.sections[si + 1:] {
			if sub.body_hi > span_hi || sub.path == path_pref || !path_matches_or_child(sub.path, path_pref) {
				break
			}
			hi = sub.body_hi
		}
		append(&items, Aot_Item{lo = sec.head_lo, hi = hi}) or_return
	}
	for di in deleted_indices {
		if u64(di) < u64(len(items)) {
			items[di].deleted = true
		}
	}
	return items, nil
}

@(private = "file")
leaf_line_range :: proc(cx: ^Section_Cx, kn, vn: tape.Node_Index) -> (Member_Range, bool) {
	klo, _, kok := edit.node_byte_span(cx.doc, kn)
	_, vhi, vok := edit.node_byte_span(cx.doc, vn)
	if !kok || !vok {
		return {}, false
	}
	ls := edit.line_start(cx.src, klo)
	for f in tape.facts_of(cx.doc, vn) {
		if f.kind == .Comment {
			ls = min(ls, edit.line_start(cx.src, f.lo))
		}
	}
	return {lo = ls, hi = edit.next_line(cx.src, vhi), key_lo = klo, is_section = false}, true
}

@(private = "file")
collect_dotted_member_ranges :: proc(cx: ^Section_Cx, base_d: tape.Node_Index, base_path: string, span_lo, span_hi: u64, ranges: ^[dynamic]Member_Range) -> edit.Error {
	Frame :: struct {
		node: tape.Node_Index,
		path: string,
	}
	stack := make([dynamic]Frame, 0, 4, cx.allocator) or_return
	defer delete(stack)
	append(&stack, Frame{base_d, base_path}) or_return
	rd := edit.base_reader(cx.ov)
	for len(stack) > 0 {
		fr := pop(&stack)
		c, p, cerr := tape.children(rd, fr.node, cx.allocator)
		if cerr != nil {
			return cerr
		}
		if p == .Found {
			for {
				kn, vn, np := tape.next_child(rd, &c)
				if np != .Found {
					break
				}
				vnode := cx.doc.nodes[vn]
				st := toml_container_style(cx.doc, vn)
				if (vnode.kind == .Object || vnode.kind == .Array) && (st == .Block || st == .None || st == .Implicit || (vnode.kind == .Object && st == .Dotted)) {
					tk, derr := edit.decode_node_text_tmp(cx.doc, kn, cx.allocator)
					if derr != nil {
						tape.destroy_children(&c)
						return derr
					}
					cp, jerr := join_dotted_path(cx, fr.path, tk.text)
					edit.free_tmp_text(tk, cx.allocator)
					if jerr != nil {
						tape.destroy_children(&c)
						return jerr
					}
					if st == .Dotted {
						if _, aerr := append(&stack, Frame{vn, cp}); aerr != nil {
							tape.destroy_children(&c)
							return aerr
						}
					} else {
						for sec in cx.sections[sections_from_lo(cx, span_lo):] {
							if sec.head_lo >= span_hi {
								break
							}
							if sec.body_hi <= span_hi && path_matches_or_child(sec.path, cp) {
								if _, aerr := append(ranges, Member_Range{lo = sec.head_lo, hi = sec.body_hi, key_lo = sec.header_lo, is_section = true}); aerr != nil {
									tape.destroy_children(&c)
									return aerr
								}
							}
						}
					}
					continue
				}
				if kn != tape.NO_NODE {
					if r, rok := leaf_line_range(cx, kn, vn); rok {
						if _, aerr := append(ranges, r); aerr != nil {
							tape.destroy_children(&c)
							return aerr
						}
					}
				}
			}
		}
		tape.destroy_children(&c)
	}
	return nil
}

// Locates the `seg_idx`-th dotted key segment on the line containing `key_token_lo`.
// Precondition: `key_token_lo` must lie on the `k1.k2 = v` assignment line itself, never on a leading `#` comment line.
@(private = "file")
toml_dotted_segment_span :: proc "contextless" (src: []u8, key_token_lo: u64, seg_idx: int) -> (lo, hi: u64, ok: bool) {
	p, n := edit.line_start(src, key_token_lo), u64(len(src))
	for s := 0; s <= seg_idx; s += 1 {
		p = edit.skip_hws(src, p, n)
		if p >= n || src[p] == '=' || src[p] == '\n' || src[p] == '\r' || src[p] == '#' {
			return 0, 0, false
		}
		seg_lo := p
		if src[p] == '\'' || src[p] == '"' {
			p = skip_toml_quoted(src, p, n)
		} else {
			for p < n && src[p] != '.' && src[p] != '=' && src[p] != ' ' && src[p] != '\t' && src[p] != '\n' && src[p] != '\r' {
				p += 1
			}
		}
		if s == seg_idx {
			return seg_lo, p, p > seg_lo
		}
		p = edit.skip_hws(src, p, n)
		if p >= n || src[p] != '.' {
			return 0, 0, false
		}
		p += 1
	}
	return 0, 0, false
}

@(private = "file")
toml_dotted_depth :: proc "contextless" (dot_pref: string) -> int {
	if len(dot_pref) == 0 {
		return 0
	}
	count := 1
	b := transmute([]u8)dot_pref
	for i, n := u64(0), u64(len(b)); i < n; {
		if b[i] == '"' || b[i] == '\'' {
			i = skip_toml_quoted(b, i, n)
		} else {
			if b[i] == '.' {
				count += 1
			}
			i += 1
		}
	}
	return count
}

@(private = "file")
toml_member_ranges :: proc(
	cx: ^Section_Cx,
	kn, vn: tape.Node_Index,
	full_path: string,
	span_lo, span_hi: u64,
	allocator: runtime.Allocator,
) -> (
	ranges: [dynamic]Member_Range,
	is_section, is_dotted: bool,
	err: edit.Error,
) {
	ranges = make([dynamic]Member_Range, 0, 2, allocator) or_return
	defer if err != nil {
		delete(ranges)
	}
	vnode, st := cx.doc.nodes[vn], toml_container_style(cx.doc, vn)
	if (vnode.kind == .Object || vnode.kind == .Array) && (st == .Block || st == .None || st == .Implicit) {
		for sec in cx.sections[sections_from_lo(cx, span_lo):] {
			if sec.head_lo >= span_hi {
				break
			}
			if sec.body_hi <= span_hi && path_matches_or_child(sec.path, full_path) {
				append(&ranges, Member_Range{lo = sec.head_lo, hi = sec.body_hi, key_lo = sec.header_lo, is_section = true}) or_return
			}
		}
		if len(ranges) > 0 {
			return ranges, true, false, nil
		}
	}
	if vnode.kind == .Object && st == .Dotted {
		collect_dotted_member_ranges(cx, vn, full_path, span_lo, span_hi, &ranges) or_return
		return ranges, false, true, nil
	}
	if r, rok := leaf_line_range(cx, kn, vn); rok {
		append(&ranges, r) or_return
	}
	return ranges, false, false, nil
}

@(private = "file")
toml_table_insert_pos_ex :: proc(cx: ^Section_Cx, sec_path: string, span_lo, span_hi: u64, allow_array := false) -> (u64, bool) {
	if len(sec_path) == 0 {
		for sec in cx.sections[sections_from_lo(cx, span_lo):] {
			if sec.head_lo >= span_hi {
				break
			}
			if sec.body_hi <= span_hi {
				return sec.head_lo, true
			}
		}
		return span_hi, true
	}
	for sec in cx.sections[sections_from_lo(cx, span_lo):] {
		if sec.head_lo >= span_hi {
			break
		}
		if sec.body_hi <= span_hi && sec.path == sec_path && (!sec.is_array || allow_array) {
			return sec.body_hi, true
		}
	}
	return span_hi, false
}

@(private = "file")
toml_implicit_insert_pos :: proc(cx: ^Section_Cx, path_pref: string, span_lo, span_hi: u64) -> u64 {
	best, has_best := span_hi, false
	for sec in cx.sections[sections_from_lo(cx, span_lo):] {
		if sec.head_lo >= span_hi {
			break
		}
		if sec.body_hi <= span_hi && path_matches_or_child(sec.path, path_pref) {
			best, has_best = sec.body_hi, true
		}
	}
	return best if has_best else span_hi
}

@(private = "file")
emit_toml_header_renames :: proc(cx: ^Section_Cx, out_path_pref, old_full, renamed_to: string, base_c: tape.Node_Index, span_lo, span_hi: u64) -> edit.Error {
	new_pref := join_dotted_path(cx, out_path_pref, renamed_to) or_return
	defer delete(new_pref, cx.allocator)
	for sec in cx.sections[sections_from_lo(cx, span_lo):] {
		if sec.head_lo >= span_hi {
			break
		}
		if sec.body_hi > span_hi || !path_matches_or_child(sec.path, old_full) {
			continue
		}
		nb := make([dynamic]u8, 0, len(new_pref) + len(sec.path), cx.allocator) or_return
		append(&nb, new_pref) or_return
		if len(sec.path) > len(old_full) {
			append(&nb, sec.path[len(old_full):]) or_return
		}
		// Replace any less-specific ancestor header rename covering the exact same header key span.
		edit.drop_splices_in_range(cx.splices, sec.header_key_lo, sec.header_key_hi)
		edit.push_splice(cx.splices, sec.header_key_lo, sec.header_key_hi, nb[:], base_c, full_rewalk = true) or_return
	}
	return nil
}

@(private = "file")
is_insert_target :: proc "contextless" (ins: []edit.Member_Insert, idx: int) -> bool {
	for it in ins {
		if it.at == idx {
			return true
		}
	}
	return false
}

@(private = "file")
collect_toml_table_members :: proc(cx: ^Section_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, fr: Section_Frame) -> (members: [dynamic]Toml_Table_Member, err: edit.Error) {
	members = make([dynamic]Toml_Table_Member, 0, 8, cx.allocator) or_return
	defer if err != nil {
		for m in members {
			delete(m.ranges)
		}
		delete(members)
	}
	rd := edit.base_reader(cx.ov)
	c, p, cerr := tape.children(rd, base_c, cx.allocator)
	if cerr != nil {
		return nil, cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return members, nil
	}
	need_all_ranges := len(d.order) > 0 || (len(fr.dot_pref) > 0 && len(d.inserted_members) > 0)
	check_delta_keys := len(d.deleted_keys) > 0 || len(d.renamed_members) > 0
	for idx := 0; ; idx += 1 {
		kn, vn, np := tape.next_child(rd, &c)
		if np != .Found {
			break
		}
		is_del, ren_to := false, ""
		k_tmp: edit.Tmp_Text
		has_k := false
		if check_delta_keys {
			k_tmp = edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
			has_k = true
			is_del, ren_to, _ = edit.base_delta_status(d, k_tmp.text, 0, true)
		}
		vnode := cx.doc.nodes[vn]
		st := toml_container_style(cx.doc, vn)
		is_sec_or_dot := (vnode.kind == .Object || vnode.kind == .Array) && (st == .Block || st == .None || st == .Implicit || (vnode.kind == .Object && st == .Dotted))
		need_ranges := need_all_ranges || is_del || is_insert_target(d.inserted_members[:], idx) || (len(ren_to) > 0 && is_sec_or_dot)
		fp := ""
		ranges: [dynamic]Member_Range
		is_sec, is_dot := false, false
		if need_ranges {
			if is_sec_or_dot {
				if !has_k {
					k_tmp = edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
					has_k = true
				}
				fp_res, jerr := join_dotted_path(cx, fr.path_pref, k_tmp.text)
				if jerr != nil {
					edit.free_tmp_text(k_tmp, cx.allocator)
					return nil, jerr
				}
				fp = fp_res
			}
			r_res, r_sec, r_dot, rerr := toml_member_ranges(cx, kn, vn, fp, fr.span_lo, fr.span_hi, cx.allocator)
			if has_k {
				edit.free_tmp_text(k_tmp, cx.allocator)
				has_k = false
			}
			if rerr != nil {
				return nil, rerr
			}
			ranges, is_sec, is_dot = r_res, r_sec, r_dot
		} else if has_k {
			edit.free_tmp_text(k_tmp, cx.allocator)
		}
		append(&members, Toml_Table_Member{
			kn         = kn,
			vn         = vn,
			full_path  = fp,
			renamed_to = ren_to,
			ranges     = ranges,
			is_section = is_sec,
			is_dotted  = is_dot,
			deleted    = is_del,
		}) or_return
	}
	return members, nil
}

@(private = "file")
emit_toml_table_renames :: proc(cx: ^Section_Cx, base_c: tape.Node_Index, fr: Section_Frame, members: []Toml_Table_Member, stack: ^[dynamic]Section_Frame) -> edit.Error {
	for m in members {
		if m.deleted {
			continue
		}
		if ch, _, ed := edit.find_edited_child(cx.ov, m.vn); ed {
			push_section_child_frame(cx, fr, ch, m.kn, m.vn, true, -1, nil, stack, m.renamed_to) or_return
		}
		if len(m.renamed_to) == 0 {
			continue
		}
		if m.is_section {
			emit_toml_header_renames(cx, fr.out_path_pref, m.full_path, m.renamed_to, base_c, fr.span_lo, fr.span_hi) or_return
		} else if m.is_dotted {
			seg_idx := toml_dotted_depth(fr.dot_pref)
			new_seg := make([dynamic]u8, 0, len(m.renamed_to) + 2, cx.allocator) or_return
			defer delete(new_seg)
			toml_spell_key(m.renamed_to, &new_seg) or_return
			for r in m.ranges {
				if r.is_section {
					continue
				}
				if slo, shi, sok := toml_dotted_segment_span(cx.src, r.key_lo, seg_idx); sok {
					seg_copy := slice.clone(new_seg[:], cx.allocator) or_return
					edit.push_splice(cx.splices, slo, shi, seg_copy, base_c, full_rewalk = true) or_return
				}
			}
			emit_toml_header_renames(cx, fr.out_path_pref, m.full_path, m.renamed_to, base_c, fr.span_lo, fr.span_hi) or_return
		} else if klo, khi, kok := edit.node_byte_span(cx.doc, m.kn); kok {
			kb := make([dynamic]u8, 0, len(m.renamed_to) + 2, cx.allocator) or_return
			toml_spell_key(m.renamed_to, &kb) or_return
			edit.push_splice(cx.splices, klo, khi, kb[:], base_c, full_rewalk = true) or_return
		}
	}
	return nil
}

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
	slice.sort_by(spans, proc(a, b: [2]u64) -> bool { return a[0] < b[0] })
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

@(private = "file")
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
		// Defensive path for implicit tables without `.Dotted` style bits (parsed TOML dotted+subtable
		// tables enter with `len(fr.dot_pref) > 0`).
		if has_base_nonsec && has_ins_scalar {
			rel, ok := toml_implicit_dotted_prefix(cx, fr, span_lo)
			if !ok {
				return true, reflow_or_refuse(cx, "TOML table reorder with dotted keys and implicit header requires reflow=true", base_c)
			}
			use_dotted_ins = true
			ins_dot_pref = rel
		}
	}
	moves := make([dynamic]edit.Move, 0, len(d.order) * 2 + 1, cx.allocator) or_return
	emitted_implicit_hdr, prev_no_nl := false, false
	// Two-pass scoping invariant: `pass == 0` emits non-section keys before `pass == 1` emits
	// `[section]` headers so TOML section scoping never swallows sibling keys into a preceding header.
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
					append(&moves, edit.Move{lo = r.lo, hi = r.hi}) or_return
					prev_no_nl = r.hi > r.lo && cx.src[r.hi - 1] != '\n'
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

@(private = "file")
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
					append_toml_header(&scalar_batch, fr.out_path_pref, false, cx.eol) or_return
				}
				line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "") or_return
				append(&scalar_batch, ..line) or_return
				delete(line, cx.allocator)
			}
			if len(scalar_batch) > 0 {
				append_toml_line_splice(cx, impl_pos, scalar_batch[:], base_c, end_insert = true) or_return
			} else {
				delete(scalar_batch)
			}
			return nil
		}
		for pass in 0 ..< 2 {
			want_obj := pass == 1
			for ins in d.inserted_members {
				is_obj_val := edit.node_kind(cx.ov, ins.value) == .Object
				if is_obj_val != want_obj {
					continue
				}
				pos := fr.span_hi if is_obj_val else ins_pos
				is_tail := true
				if ins.at >= 0 && ins.at < len(members) && len(members[ins.at].ranges) > 0 && is_obj_val == members[ins.at].is_section {
					pos = members[ins.at].ranges[0].lo
					is_tail = false
				}
				line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "") or_return
				append_toml_line_splice(cx, pos, line, base_c, end_insert = is_tail) or_return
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

@(private)
emit_toml_table_delta :: proc(cx: ^Section_Cx, n: ^edit.Edit_Node, fr: Section_Frame, stack: ^[dynamic]Section_Frame) -> edit.Error {
	d := n.delta
	if d == nil {
		return nil
	}
	ensure_toml_sections(cx) or_return
	base_c := n.base
	members := collect_toml_table_members(cx, base_c, d, fr) or_return
	defer {
		for m in members {
			delete(m.ranges)
		}
		delete(members)
	}

	emit_toml_table_renames(cx, base_c, fr, members[:], stack) or_return

	for ins in d.inserted_members {
		if edit.node_kind(cx.ov, ins.value) == .Null {
			return edit.refuse(.Unspellable_Value, "TOML has no null value", base_c)
		}
	}

	allow_arr_owner := len(fr.owner_sec) > 0 && n.base != tape.NO_NODE && n.base != tape.ROOT
	if len(d.order) > 0 {
		if handled := emit_toml_table_reorder(cx, base_c, d, fr, members[:], allow_arr_owner) or_return; handled {
			return nil
		}
	}

	all_deleted := len(members) > 0
	for m in members {
		if !m.deleted {
			all_deleted = false
			continue
		}
		for r in m.ranges {
			edit.push_splice(cx.splices, r.lo, r.hi, base_node = base_c, full_rewalk = true) or_return
		}
	}
	if len(d.inserted_members) == 0 {
		if all_deleted && len(fr.path_pref) > 0 {
			_, found_sec := toml_table_insert_pos_ex(cx, fr.path_pref, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
			if !found_sec {
				impl_pos := toml_implicit_insert_pos(cx, fr.path_pref, fr.span_lo, fr.span_hi)
				hb := make([dynamic]u8, 0, len(fr.out_path_pref) + 4, cx.allocator) or_return
				append_toml_header(&hb, fr.out_path_pref, false, cx.eol) or_return
				need_nl := impl_pos > 0 && impl_pos <= u64(len(cx.src)) && cx.src[impl_pos - 1] != '\n'
				if need_nl {
					for m in members {
						if !m.deleted { continue }
						for r in m.ranges {
							if r.hi == impl_pos && (r.lo == 0 || cx.src[r.lo - 1] == '\n') {
								need_nl = false
							}
						}
					}
				}
				if need_nl {
					append_toml_line_splice(cx, impl_pos, hb[:], base_c, end_insert = true) or_return
				} else {
					edit.push_splice(cx.splices, impl_pos, impl_pos, hb[:], base_c, full_rewalk = true, end_insert = true) or_return
				}
			}
		}
		return nil
	}
	return emit_toml_table_inserts(cx, base_c, d, fr, members[:], allow_arr_owner)
}

@(private)
emit_toml_aot_delta :: proc(cx: ^Section_Cx, n: ^edit.Edit_Node, fr: Section_Frame, stack: ^[dynamic]Section_Frame) -> edit.Error {
	d := n.delta
	if d == nil {
		return nil
	}
	ensure_toml_sections(cx) or_return
	path_pref := fr.path_pref
	out_path := fr.out_path_pref if len(fr.out_path_pref) > 0 else path_pref
	aot_items := collect_aot_items(cx, path_pref, fr.span_lo, fr.span_hi, d.deleted_indices[:]) or_return
	defer delete(aot_items)

	rd := edit.base_reader(cx.ov)
	c, p, cerr := tape.children(rd, n.base, cx.allocator)
	if cerr != nil {
		return cerr
	}
	defer tape.destroy_children(&c)
	if p == .Found {
		for idx := 0; ; idx += 1 {
			kn, vn, np := tape.next_child(rd, &c)
			if np != .Found {
				break
			}
			if idx < len(aot_items) && aot_items[idx].deleted {
				continue
			}
			if ch, _, ed := edit.find_edited_child(cx.ov, vn); ed {
				push_section_child_frame(cx, fr, ch, kn, vn, false, idx, aot_items[:], stack) or_return
			}
		}
	}

	ins_texts: [][]u8
	if len(d.inserted_elems) > 0 {
		ins_texts = make([][]u8, len(d.inserted_elems), cx.allocator) or_return
	}
	defer delete(ins_texts, cx.allocator)
	for ins, i in d.inserted_elems {
		if edit.node_kind(cx.ov, ins.value) != .Object {
			return edit.refuse(.Unspellable_Value, "TOML array of tables requires table elements", n.base)
		}
		b := make([dynamic]u8, 0, 64, cx.allocator) or_return
		vn, vok := edit.get_node(cx.ov, ins.value)
		if vok {
			emit_inserted_head_comments(cx, vn, &b) or_return
		}
		append(&b, "[[") or_return
		append(&b, out_path) or_return
		append(&b, "]]") or_return
		if vok {
			emit_inserted_inline_comments(cx, vn, &b) or_return
		}
		append(&b, cx.eol) or_return
		spell_toml_table_body(cx, ins.value, &b) or_return
		ins_texts[i] = b[:]
	}

	if len(d.order) > 0 {
		deleted_flags := edit.make_deleted_flags(aot_items[:], cx.allocator) or_return
		defer delete(deleted_flags, cx.allocator)
		edit.validate_order(d.order[:], deleted_flags, len(d.inserted_elems), cx.allocator) or_return
		if len(aot_items) > 0 {
			span_lo, span_hi := aot_items[0].lo, aot_items[len(aot_items) - 1].hi
			for sec in cx.sections[sections_from_lo(cx, span_lo):] {
				if sec.head_lo >= span_hi {
					break
				}
				if !path_matches_or_child(sec.path, path_pref) {
					return reflow_or_refuse(cx, "TOML array-of-tables reorder spans a foreign section; pass reflow=true", n.base)
				}
			}
			moves := make([dynamic]edit.Move, 0, len(d.order), cx.allocator) or_return
			for raw in d.order {
				k := int(raw)
				if k < len(aot_items) {
					append(&moves, edit.Move{lo = aot_items[k].lo, hi = aot_items[k].hi}) or_return
				} else {
					append(&moves, edit.Move{text = ins_texts[k - len(aot_items)], written = true}) or_return
				}
			}
			edit.push_splice(cx.splices, span_lo, span_hi, base_node = n.base, full_rewalk = true, moves = moves[:]) or_return
			return nil
		}
	}

	for it in aot_items {
		if it.deleted {
			edit.push_splice(cx.splices, it.lo, it.hi, base_node = n.base, full_rewalk = true) or_return
		}
	}
	for ins, i in d.inserted_elems {
		pos := fr.span_hi
		is_tail := true
		if ins.at >= 0 && ins.at < len(aot_items) {
			pos = aot_items[ins.at].lo
			is_tail = false
		} else if len(aot_items) > 0 {
			pos = aot_items[len(aot_items) - 1].hi
		}
		append_toml_line_splice(cx, pos, ins_texts[i], n.base, end_insert = is_tail) or_return
	}
	return nil
}
