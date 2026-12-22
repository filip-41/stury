package toml

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Array-of-tables (`[[aot]]`) editing, emitted-header tracking, and member-line spelling for TOML 1.0 and 1.1.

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
			if sub.body_hi > span_hi || (sub.is_array && sub.path == path_pref) {
				break
			}
			if !path_matches_or_child(sub.path, path_pref) {
				continue
			}
			hi = max(hi, sub.body_hi)
		}
		append(&items, Aot_Item{lo = sec.head_lo, hi = hi, sec_idx = si}) or_return
	}
	for di in deleted_indices {
		if u64(di) < u64(len(items)) {
			items[di].deleted = true
		}
	}
	return items, nil
}

@(private)
append_aot_item_spans :: proc(cx: ^Section_Cx, path_pref: string, span_hi: u64, it: Aot_Item, out: ^[dynamic][2]u64) -> runtime.Allocator_Error {
	if it.sec_idx < 0 || it.sec_idx >= len(cx.sections) {
		append(out, [2]u64{it.lo, it.hi}) or_return
		return nil
	}
	first := cx.sections[it.sec_idx]
	append(out, [2]u64{first.head_lo, first.body_hi}) or_return
	for sub in cx.sections[it.sec_idx + 1:] {
		if sub.body_hi > span_hi || (sub.is_array && sub.path == path_pref) {
			break
		}
		if !path_matches_or_child(sub.path, path_pref) {
			continue
		}
		append(out, [2]u64{sub.head_lo, sub.body_hi}) or_return
	}
	return nil
}

@(private)
record_emitted_header :: proc(cx: ^Section_Cx, path: string, pos: u64, base_node: tape.Node_Index, end_insert: bool) -> edit.Error {
	if cx.emitted_headers.allocator.procedure == nil {
		cx.emitted_headers = make([dynamic]Emitted_Header, 0, 4, cx.allocator) or_return
	}
	append(&cx.emitted_headers, Emitted_Header{path = path, pos = pos, base_node = base_node, end_insert = end_insert}) or_return
	return nil
}

@(private)
find_emitted_header :: proc "contextless" (cx: ^Section_Cx, path: string) -> (Emitted_Header, bool) {
	for h in cx.emitted_headers {
		if h.path == path {
			return h, true
		}
	}
	return {}, false
}

@(private = "file")
emit_toml_aot_empty :: proc(cx: ^Section_Cx, base_node: tape.Node_Index, fr: Section_Frame, del_aots: [][2]u64) -> edit.Error {
	if len(fr.leaf_key) == 0 {
		return push_deleted_section_splices(cx, del_aots, fr.span_lo, base_node, true)
	}
	for s in cx.splices^ {
		if len(s.moves) == 0 {
			continue
		}
		for sp in del_aots {
			if sp[0] < s.hi && s.lo < sp[1] {
				return reflow_or_refuse(cx, "emptying an array of tables inside a reordered table requires reflow")
			}
		}
	}
	emit_empty :: proc(cx: ^Section_Cx, pos: u64, dot_pref, hdr_path: string, leaf_key: string, dels: [][2]u64, base: tape.Node_Index, floor: u64, trim_tail, end_ins: bool) -> edit.Error {
		b := make([dynamic]u8, 0, len(hdr_path) + len(dot_pref) + len(leaf_key) + 12, cx.allocator) or_return
		if len(hdr_path) > 0 {
			append_toml_header(&b, hdr_path, false, cx.eol) or_return
		}
		if len(dot_pref) > 0 {
			append(&b, dot_pref) or_return
			append(&b, '.') or_return
		}
		append(&b, leaf_key) or_return
		append(&b, " = []") or_return
		append(&b, cx.eol) or_return
		push_deleted_section_splices(cx, dels, floor, base, trim_tail) or_return
		return append_toml_line_splice(cx, pos, b[:], base, end_insert = end_ins)
	}
	if len(fr.parent_dot_pref) > 0 {
		if pos, found := toml_table_insert_pos_ex(cx, fr.parent_owner_sec, fr.span_lo, fr.span_hi, allow_array = true); found {
			return emit_empty(cx, pos, fr.parent_dot_pref, "", fr.leaf_key, del_aots, base_node, fr.span_lo, true, true)
		}
	}
	if len(fr.parent_path) == 0 {
		pos, _ := toml_table_insert_pos_ex(cx, "", fr.span_lo, fr.span_hi)
		return emit_empty(cx, pos, "", "", fr.leaf_key, del_aots, base_node, fr.span_lo, true, true)
	}
	if pos, found := toml_table_insert_pos_ex(cx, fr.parent_path, fr.span_lo, fr.span_hi, allow_array = true); found {
		return emit_empty(cx, pos, "", "", fr.leaf_key, del_aots, base_node, fr.span_lo, true, true)
	}
	if hdr, has_hdr := find_emitted_header(cx, fr.parent_path); has_hdr {
		split_dels := make([dynamic][2]u64, 0, len(del_aots) + 1, cx.allocator) or_return
		defer delete(split_dels)
		covers_prefix := hdr.pos > 0
		for sp in del_aots {
			if sp[0] < hdr.pos && hdr.pos < sp[1] {
				append(&split_dels, [2]u64{sp[0], hdr.pos}) or_return
				append(&split_dels, [2]u64{hdr.pos, sp[1]}) or_return
			} else {
				append(&split_dels, sp) or_return
			}
		}
		if covers_prefix {
			covered := u64(0)
			for sp in split_dels {
				if sp[0] <= covered && sp[1] > covered {
					covered = sp[1]
				}
			}
			// Also account for existing deletions covering `[0, hdr.pos)`.
			for s in cx.splices^ {
				if len(s.text) == 0 && len(s.moves) == 0 && s.lo <= covered && s.hi > covered {
					covered = s.hi
				}
			}
			if covered >= hdr.pos {
				for &s in cx.splices^ {
					if s.lo == hdr.pos && s.hi == hdr.pos && s.base_node == hdr.base_node && len(s.text) > len(cx.eol) && string(s.text[:len(cx.eol)]) == cx.eol {
						s.text = s.text[len(cx.eol):]
						break
					}
				}
			}
		}
		return emit_empty(cx, hdr.pos, "", "", fr.leaf_key, split_dels[:], hdr.base_node, fr.span_lo, false, hdr.end_insert)
	}
	pos := del_aots[0][0]
	parent_out := fr.parent_out_path if len(fr.parent_out_path) > 0 else fr.parent_path
	emit_empty(cx, pos, "", parent_out, fr.leaf_key, del_aots, base_node, fr.span_lo, false, false) or_return
	return record_emitted_header(cx, fr.parent_path, pos, base_node, false)
}

@(private)
emit_toml_aot_replace_empty :: proc(cx: ^Section_Cx, base_node: tape.Node_Index, fr: Section_Frame) -> edit.Error {
	ensure_toml_sections(cx) or_return
	aot_items := collect_aot_items(cx, fr.path_pref, fr.span_lo, fr.span_hi, nil) or_return
	defer delete(aot_items)
	if len(aot_items) == 0 {
		return reflow_or_refuse(cx, "replacing a TOML array of tables requires reflow")
	}
	del_aots := make([dynamic][2]u64, 0, len(aot_items), cx.allocator) or_return
	defer delete(del_aots)
	for it in aot_items {
		append_aot_item_spans(cx, fr.path_pref, fr.span_hi, it, &del_aots) or_return
	}
	return emit_toml_aot_empty(cx, base_node, fr, del_aots[:])
}

@(private = "file")
spell_toml_table_body :: proc(cx: ^Section_Cx, obj_h: edit.Handle, out: ^[dynamic]u8) -> edit.Error {
	mems, owned := edit.effective_members(cx.ov, obj_h, cx.allocator) or_return
	defer edit.destroy_effective_members(mems, owned, cx.allocator)
	for m in mems {
		mn: ^edit.Edit_Node
		has_mn := false
		if m.handle != edit.NO_HANDLE {
			mn, has_mn = edit.get_node(cx.ov, m.handle)
		}
		if has_mn {
			emit_inserted_head_comments(cx, mn, out) or_return
		}
		toml_spell_key(m.key, out) or_return
		append(out, " = ") or_return
		spell_toml_val(cx, m.handle, out, m.base_val) or_return
		if has_mn {
			emit_inserted_inline_comments(cx, mn, out) or_return
		}
		append(out, cx.eol) or_return
	}
	return nil
}

@(private)
spell_toml_member_line :: proc(cx: ^Section_Cx, key: string, val_h: edit.Handle, out_path_pref, dot_pref: string, lead_blank := true, align_col := 0, fallback_style := tape.Style.None) -> (out: []u8, err: edit.Error) {
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	defer if err != nil {
		delete(b)
	}
	vn, vok := edit.get_node(cx.ov, val_h)
	if edit.node_kind(cx.ov, val_h) == .Object && len(dot_pref) == 0 {
		if lead_blank {
			append(&b, cx.eol) or_return
		}
		if vok {
			emit_inserted_head_comments(cx, vn, &b) or_return
		}
		append(&b, '[') or_return
		if len(out_path_pref) > 0 {
			append(&b, out_path_pref) or_return
			append(&b, '.') or_return
		}
		toml_spell_key(key, &b) or_return
		append(&b, ']') or_return
		if vok {
			emit_inserted_inline_comments(cx, vn, &b) or_return
		}
		append(&b, cx.eol) or_return
		spell_toml_table_body(cx, val_h, &b) or_return
		return b[:], nil
	}
	if vok {
		emit_inserted_head_comments(cx, vn, &b) or_return
	}
	key_start := len(b)
	if len(dot_pref) > 0 {
		append(&b, dot_pref) or_return
		append(&b, '.') or_return
	}
	toml_spell_key(key, &b) or_return
	if align_col > 0 {
		cur_col := edit.utf8_cols(b[key_start:])
		if cur_col < align_col {
			for _ in cur_col ..< align_col {
				append(&b, ' ') or_return
			}
		} else {
			append(&b, ' ') or_return
		}
		append(&b, "= ") or_return
	} else {
		append(&b, " = ") or_return
	}
	spell_toml_val(cx, val_h, &b, fallback_style = fallback_style) or_return
	if vok {
		emit_inserted_inline_comments(cx, vn, &b) or_return
	}
	append(&b, cx.eol) or_return
	return b[:], nil
}

@(private)
spell_toml_table_body_pub :: proc(cx: ^Section_Cx, obj_h: edit.Handle, out: ^[dynamic]u8) -> edit.Error {
	return spell_toml_table_body(cx, obj_h, out)
}

@(private = "file")
emit_toml_aot_disjoint_reorder :: proc(
	cx: ^Section_Cx,
	base_c: tape.Node_Index,
	aot_items: []Aot_Item,
	order: []u32,
	ins_texts: [][]u8,
) -> edit.Error {
	// Per-slot disjoint replacement so foreign sections/comments between `[[aot]]` blocks stay byte-exact.
	n_slots := len(aot_items)
	n_ord := len(order)
	for si in 0 ..< n_slots {
		it := aot_items[si]
		slot_buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
		prev_no_nl := false
		emit_from := si
		emit_to := min(si + 1, n_ord)
		if si == n_slots - 1 && n_ord > n_slots {
			emit_to = n_ord
		}
		for oi := emit_from; oi < emit_to; oi += 1 {
			if prev_no_nl {
				append(&slot_buf, cx.eol) or_return
				prev_no_nl = false
			}
			k := int(order[oi])
			if k < n_slots {
				src_it := aot_items[k]
				append(&slot_buf, ..cx.src[src_it.lo:src_it.hi]) or_return
				prev_no_nl = src_it.hi > src_it.lo && cx.src[src_it.hi - 1] != '\n'
			} else {
				append(&slot_buf, ..ins_texts[k - n_slots]) or_return
			}
		}
		edit.push_splice(cx.splices, it.lo, it.hi, slot_buf[:], base_c, full_rewalk = true, rewritten = true) or_return
	}
	return nil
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
			return reflow_or_refuse(cx, "TOML array of tables requires table elements; pass reflow=true")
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
		edit.validate_delta_order(d.order[:], aot_items[:], len(d.inserted_elems), cx.allocator) or_return
		if len(aot_items) > 0 {
			span_lo, span_hi := aot_items[0].lo, aot_items[len(aot_items) - 1].hi
			has_foreign := false
			for sec in cx.sections[sections_from_lo(cx, span_lo):] {
				if sec.head_lo >= span_hi {
					break
				}
				if !path_matches_or_child(sec.path, path_pref) {
					has_foreign = true
					break
				}
			}
			if !has_foreign {
				aot_spans := make([][2]u64, len(aot_items), cx.allocator) or_return
				defer delete(aot_spans, cx.allocator)
				for it, ai in aot_items {
					aot_spans[ai] = {it.lo, it.hi}
				}
				base_sort.by(aot_spans, proc(a, b: [2]u64) -> bool { return a[0] < b[0] })
				has_foreign = toml_spans_have_foreign_gap(cx.src, aot_spans)
			}
			if has_foreign {
				if !cx.opts.reflow {
					return edit.refuse(.Layout_Reflow_Needed, "TOML array-of-tables reorder spans a foreign section or comment; pass reflow=true")
				}
				return emit_toml_aot_disjoint_reorder(cx, n.base, aot_items[:], d.order[:], ins_texts)
			}
			moves := make([dynamic]edit.Move, 0, len(d.order), cx.allocator) or_return
			prev_no_nl := false
			for raw in d.order {
				if prev_no_nl {
					append(&moves, edit.Move{text = transmute([]u8)cx.eol, written = true}) or_return
					prev_no_nl = false
				}
				k := int(raw)
				if k < len(aot_items) {
					it := aot_items[k]
					append(&moves, edit.Move{lo = it.lo, hi = it.hi}) or_return
					prev_no_nl = it.hi > it.lo && cx.src[it.hi - 1] != '\n'
				} else {
					append(&moves, edit.Move{text = ins_texts[k - len(aot_items)], written = true}) or_return
				}
			}
			edit.push_splice(cx.splices, span_lo, span_hi, base_node = n.base, full_rewalk = true, moves = moves[:]) or_return
			return nil
		}
	}

	del_aots := make([dynamic][2]u64, 0, len(d.deleted_indices), cx.allocator) or_return
	defer delete(del_aots)
	for it in aot_items {
		if it.deleted {
			append_aot_item_spans(cx, path_pref, fr.span_hi, it, &del_aots) or_return
		}
	}
	if len(aot_items) > 0 && len(d.deleted_indices) > 0 {
		all_del := true
		for it in aot_items {
			if !it.deleted {
				all_del = false
				break
			}
		}
		if all_del && len(d.inserted_elems) == 0 {
			return emit_toml_aot_empty(cx, n.base, fr, del_aots[:])
		}
	}
	push_deleted_section_splices(cx, del_aots[:], fr.span_lo, n.base, len(d.inserted_elems) == 0) or_return
	for ins, i in d.inserted_elems {
		pos := fr.span_hi
		is_tail := true
		if ins.at >= 0 && ins.at < len(aot_items) {
			pos = aot_items[ins.at].lo
			is_tail = false
		} else if len(aot_items) > 0 {
			last_live := -1
			for j := len(aot_items) - 1; j >= 0; j -= 1 {
				if !aot_items[j].deleted {
					last_live = j
					break
				}
			}
			if last_live >= 0 {
				it := aot_items[last_live]
				pos = edit.trim_trailing_blank_lines(cx.src, it.lo, it.hi)
			} else {
				pos = aot_items[0].lo
				is_tail = false
			}
		}
		_, has_bl := edit.preceded_by_blank_line(cx.src, pos, fr.span_lo)
		append_toml_line_splice(cx, pos, ins_texts[i], n.base, end_insert = is_tail, lead_blank = is_tail && pos > fr.span_lo && !has_bl) or_return
	}
	return nil
}
