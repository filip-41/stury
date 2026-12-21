package toml

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Structural table and dotted-key editing for TOML 1.0 and 1.1.

@(private = "file")
is_section_or_dotted :: proc "contextless" (vnode: tape.Node, st: tape.Style) -> bool {
	return (vnode.kind == .Object || vnode.kind == .Array) && (st == .Block || st == .None || st == .Implicit || (vnode.kind == .Object && st == .Dotted))
}

@(private = "file")
append_section_ranges :: proc(cx: ^Section_Cx, path: string, span_lo, span_hi: u64, ranges: ^[dynamic]Member_Range) -> edit.Error {
	for sec in cx.sections[sections_from_lo(cx, span_lo):] {
		if sec.head_lo >= span_hi {
			break
		}
		if sec.body_hi <= span_hi && path_matches_or_child(sec.path, path) {
			append(ranges, Member_Range{lo = sec.head_lo, hi = sec.body_hi, key_lo = sec.header_lo, is_section = true}) or_return
		}
	}
	return nil
}

@(private = "file")
advance_toml_key_seg :: proc "contextless" (src: []u8, p0, n: u64, stop_at_eq: bool) -> (seg_lo, seg_hi, next: u64, ok: bool) {
	p := edit.skip_hws(src, p0, n)
	if p >= n || src[p] == '\n' || src[p] == '\r' || src[p] == '#' || (stop_at_eq && src[p] == '=') {
		return 0, 0, p, false
	}
	seg_lo = p
	if src[p] == '\'' || src[p] == '"' {
		p = skip_toml_quoted(src, p, n)
	} else {
		for p < n && src[p] != '.' && src[p] != ' ' && src[p] != '\t' && src[p] != '\n' && src[p] != '\r' && (!stop_at_eq || src[p] != '=') {
			p += 1
		}
	}
	seg_hi = p
	p = edit.skip_hws(src, p, n)
	if p < n && src[p] == '.' {
		p += 1
	} else {
		p = n
	}
	return seg_lo, seg_hi, p, seg_hi > seg_lo
}

@(private = "file")
leaf_line_range :: proc(cx: ^Section_Cx, kn, vn: tape.Node_Index) -> (Member_Range, bool) {
	klo, _, kok := edit.node_byte_span(cx.doc, kn)
	_, vhi, vok := edit.node_byte_span(cx.doc, vn)
	if !kok || !vok {
		return {}, false
	}
	ls := edit.leading_comment_line_lo(cx.doc, vn, edit.line_start(cx.src, klo), 0)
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
				st := tape.style(cx.doc, vn)
				if is_section_or_dotted(vnode, st) {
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
					} else if serr := append_section_ranges(cx, cp, span_lo, span_hi, ranges); serr != nil {
						tape.destroy_children(&c)
						return serr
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
		slo, shi, next, sok := advance_toml_key_seg(src, p, n, true)
		if !sok {
			return 0, 0, false
		}
		if s == seg_idx {
			return slo, shi, true
		}
		p = next
	}
	return 0, 0, false
}

@(private = "file")
toml_dotted_depth :: proc "contextless" (dot_pref: string) -> int {
	b, n := transmute([]u8)dot_pref, u64(len(dot_pref))
	count := 0
	for p := u64(0); p < n; {
		_, _, next, ok := advance_toml_key_seg(b, p, n, false)
		if !ok {
			break
		}
		count += 1
		p = next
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
	vnode, st := cx.doc.nodes[vn], tape.style(cx.doc, vn)
	if (vnode.kind == .Object || vnode.kind == .Array) && (st == .Block || st == .None || st == .Implicit) {
		append_section_ranges(cx, full_path, span_lo, span_hi, &ranges) or_return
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

@(private)
toml_table_insert_pos_ex :: proc(cx: ^Section_Cx, sec_path: string, span_lo, span_hi: u64, allow_array := false) -> (u64, bool) {
	if len(sec_path) == 0 {
		for sec in cx.sections[sections_from_lo(cx, span_lo):] {
			if sec.head_lo >= span_hi {
				break
			}
			if sec.body_hi <= span_hi {
				return edit.trim_trailing_blank_lines(cx.src, span_lo, sec.head_lo), true
			}
		}
		return edit.trim_trailing_blank_lines(cx.src, span_lo, span_hi), true
	}
	for sec in cx.sections[sections_from_lo(cx, span_lo):] {
		if sec.head_lo >= span_hi {
			break
		}
		if sec.body_hi <= span_hi && sec.path == sec_path && (!sec.is_array || allow_array) {
			return edit.trim_trailing_blank_lines(cx.src, sec.body_lo, sec.body_hi), true
		}
	}
	return span_hi, false
}

@(private)
toml_implicit_insert_pos :: proc(cx: ^Section_Cx, path_pref: string, span_lo, span_hi: u64) -> u64 {
	best_lo, best_hi, has_best := span_lo, span_hi, false
	for sec in cx.sections[sections_from_lo(cx, span_lo):] {
		if sec.head_lo >= span_hi {
			break
		}
		if sec.body_hi <= span_hi && path_matches_or_child(sec.path, path_pref) {
			best_lo, best_hi, has_best = sec.body_lo, sec.body_hi, true
		}
	}
	return edit.trim_trailing_blank_lines(cx.src, best_lo, best_hi) if has_best else edit.trim_trailing_blank_lines(cx.src, span_lo, span_hi)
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
		st := tape.style(cx.doc, vn)
		is_sec_or_dot := is_section_or_dotted(vnode, st)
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
			return edit.refuse(.Unspellable_Value, "TOML has no null value")
		}
	}

	allow_arr_owner := len(fr.owner_sec) > 0 && n.base != tape.NO_NODE && n.base != tape.ROOT
	if len(d.order) > 0 {
		if handled := emit_toml_table_reorder(cx, base_c, d, fr, members[:], allow_arr_owner) or_return; handled {
			return nil
		}
	}

	all_deleted := len(members) > 0
	del_secs := make([dynamic][2]u64, 0, len(d.deleted_keys), cx.allocator) or_return
	defer delete(del_secs)
	for m in members {
		if !m.deleted {
			all_deleted = false
			continue
		}
		for r in m.ranges {
			if r.is_section {
				append(&del_secs, [2]u64{r.lo, r.hi}) or_return
			} else {
				edit.push_splice(cx.splices, r.lo, r.hi, base_node = base_c, full_rewalk = true) or_return
			}
		}
	}
	if len(d.inserted_members) == 0 {
		need_impl_hdr := false
		if all_deleted && len(fr.path_pref) > 0 {
			_, found_sec := toml_table_insert_pos_ex(cx, fr.path_pref, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
			need_impl_hdr = !found_sec
		}
		impl_pos := u64(0)
		if need_impl_hdr {
			impl_pos = toml_implicit_insert_pos(cx, fr.path_pref, fr.span_lo, fr.span_hi)
			for &sp in del_secs {
				if sp[0] < impl_pos && impl_pos < sp[1] {
					sp[1] = impl_pos
				}
			}
		}
		push_deleted_section_splices(cx, del_secs[:], fr.span_lo, base_c, !need_impl_hdr) or_return
		if need_impl_hdr {
			hb := make([dynamic]u8, 0, len(fr.out_path_pref) + 4, cx.allocator) or_return
			append_toml_header(&hb, fr.out_path_pref, false, cx.eol) or_return
			append_toml_line_splice(cx, impl_pos, hb[:], base_c, end_insert = true) or_return
		}
		return nil
	}
	if len(fr.dot_pref) == 0 && len(fr.path_pref) > 0 {
		_, found_sec := toml_table_insert_pos_ex(cx, fr.path_pref, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
		if !found_sec {
			impl_pos := toml_implicit_insert_pos(cx, fr.path_pref, fr.span_lo, fr.span_hi)
			for &sp in del_secs {
				if sp[0] < impl_pos && impl_pos < sp[1] {
					sp[1] = impl_pos
				}
			}
		}
	}
	trim_tail := true
	for ins in d.inserted_members {
		if ins.at >= 0 && ins.at < len(members) && members[ins.at].deleted && members[ins.at].is_section {
			trim_tail = false
			break
		}
	}
	push_deleted_section_splices(cx, del_secs[:], fr.span_lo, base_c, trim_tail) or_return
	return emit_toml_table_inserts(cx, base_c, d, fr, members[:], allow_arr_owner)
}
