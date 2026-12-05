package json

import "base:runtime"
import "core:bytes"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Container delta emission (insert, delete, rename, reorder, reflow) and layout detection
// for JSON, JSONC, and JSON5 editing.

@(private = "file")
Json_Item :: struct {
	key_node, val_node:         tape.Node_Index,
	lo, hi, head_lo, inline_hi: u64,
	deleted:                    bool,
}

@(private = "file")
Json_Layout :: struct {
	multiline, trailing_comma:                   bool,
	key_quote:                                   u8,
	colon, sep, item_indent, close_indent, unit: string,
}

@(private)
emit_json_container_delta :: proc(cx: ^Json_Compose_Cx, h: Handle, n: ^edit.Edit_Node, stack: ^[dynamic]Handle) -> Edit_Error {
	base_c, d := n.base, n.delta
	if d == nil {
		return push_edited_base_children(cx, h, base_c, stack)
	}
	c_lo, c_hi, cok := edit.node_byte_span(cx.doc, base_c)
	if !cok || c_hi < c_lo + 2 {
		return edit.refuse(.Bad_Handle, "cannot locate container span", base_c)
	}
	is_obj := cx.doc.nodes[base_c].kind == .Object

	items := make([dynamic]Json_Item, 0, 8, cx.allocator) or_return
	defer delete(items)
	r := edit.base_reader(cx.ov)
	c, p, cerr := tape.children(r, base_c, cx.allocator)
	if cerr != nil {
		return cerr
	}
	defer tape.destroy_children(&c)
	has_del := false
	if p == .Found {
		for idx := u32(0); ; idx += 1 {
			kn, vn, np := tape.next_child(r, &c)
			if np != .Found {
				break
			}
			vlo, vhi, vok := edit.node_byte_span(cx.doc, vn)
			if !vok {
				return edit.refuse(.Bad_Handle, "cannot locate child span", vn)
			}
			ilo := vlo
			if is_obj && kn != tape.NO_NODE {
				if klo, _, kok := edit.node_byte_span(cx.doc, kn); kok {
					ilo = klo
				}
			}
			head_lo, inline_hi := edit.base_item_comment_bounds(cx.doc, vn, ilo, vhi)
			is_del, ren_to, is_ren := false, "", false
			if is_obj {
				kstr := edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
				is_del, ren_to, is_ren = edit.base_delta_status(d, kstr.text, idx, true)
				edit.free_tmp_text(kstr, cx.allocator)
				if !is_del && is_ren {
					if klo, khi, kok := edit.node_byte_span(cx.doc, kn); kok {
						q := cx.src[klo] if klo < u64(len(cx.src)) && (cx.src[klo] == '"' || cx.src[klo] == '\'') else u8('"')
						kb := make([dynamic]u8, 0, len(ren_to) + 2, cx.allocator) or_return
						json_spell_key(cx.spec, ren_to, &kb, q) or_return
						edit.push_splice(cx.splices, klo, khi, kb[:], base_c) or_return
					}
				}
			} else {
				is_del, _, _ = edit.base_delta_status(d, "", idx, false)
			}
			if is_del {
				has_del = true
			}
			append(&items, Json_Item{kn, vn, ilo, vhi, head_lo, inline_hi, is_del}) or_return
		}
	}

	for it in items {
		if !it.deleted {
			if ch, _, ed := edit.find_edited_child(cx.ov, it.val_node); ed {
				append(stack, ch) or_return
			}
		}
	}

	layout := detect_json_layout(cx, c_lo, c_hi, items[:], is_obj)
	ins_count := len(d.inserted_members) if is_obj else len(d.inserted_elems)
	if !has_del && ins_count == 0 && len(d.order) == 0 {
		return nil
	}
	ins_texts := make([][]u8, ins_count, cx.allocator) or_return
	ins_ats := make([]int, ins_count, cx.allocator) or_return
	for i in 0 ..< ins_count {
		if is_obj {
			ins_texts[i] = spell_json_insert(cx, d.inserted_members[i].key, d.inserted_members[i].value, true, layout) or_return
			ins_ats[i] = d.inserted_members[i].at
		} else {
			ins_texts[i] = spell_json_insert(cx, "", d.inserted_elems[i].value, false, layout) or_return
			ins_ats[i] = d.inserted_elems[i].at
		}
	}

	if len(d.order) > 0 {
		deleted_flags := edit.make_deleted_flags(items[:], cx.allocator) or_return
		defer delete(deleted_flags, cx.allocator)
		edit.validate_order(d.order[:], deleted_flags, ins_count, cx.allocator) or_return
		if emit_json_reorder(cx, base_c, c_hi, items[:], d.order[:], ins_texts, layout) or_return {
			return nil
		}
		if !cx.opts.reflow {
			return edit.refuse(.Layout_Reflow_Needed, "container reorder requires reflow", base_c, c_lo)
		}
		return emit_json_reflow(cx, h, n, base_c, c_lo, c_hi, reemit_outer = false)
	}
	return emit_json_insert_delete(cx, base_c, c_lo, c_hi, items[:], ins_texts, ins_ats, layout)
}

@(private = "file")
spell_json_insert :: proc(cx: ^Json_Compose_Cx, key: string, val_h: Handle, is_obj: bool, layout: Json_Layout) -> (out: []u8, err: Edit_Error) {
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	ins_n, has_n := edit.get_node(cx.ov, val_h)
	style := tape.Style.None
	if has_n {
		style, _ = edit.explicit_style(ins_n)
		for f in ins_n.facts {
			if f.deleted {
				continue
			}
			#partial switch f.kind {
			case .Comment:
				if !cx.allows_comments {
					cx.dropped += {.Comment}
					continue
				}
				for line in f.values {
					if layout.multiline {
						append_comment_line(&b, cx.spec, line, f.padded) or_return
						append(&b, cx.eol) or_return
						append(&b, layout.item_indent) or_return
					} else {
						append_block_comment(&b, line, f.padded) or_return
						append(&b, ' ') or_return
					}
				}
			case .Comment_Inline, .Comment_Foot, .Style:
			case:
				cx.dropped += {f.kind}
			}
		}
	}
	if is_obj {
		json_spell_key(cx.spec, key, &b, layout.key_quote) or_return
		append(&b, layout.colon) or_return
	}
	json_spell_value(cx.spec, cx.ov, val_h, &b, layout.item_indent, layout.unit, cx.eol, style) or_return
	if has_n {
		for f in ins_n.facts {
			if !f.deleted && f.kind == .Comment_Inline && len(f.values) > 0 {
				if !cx.allows_comments {
					cx.dropped += {.Comment_Inline}
				} else {
					for v in f.values {
						append(&b, ' ') or_return
						append_block_comment(&b, v, f.padded) or_return
					}
				}
			}
		}
	}
	return b[:], nil
}

@(private = "file")
detect_json_layout :: proc(cx: ^Json_Compose_Cx, c_lo, c_hi: u64, items: []Json_Item, is_obj: bool) -> Json_Layout {
	l := Json_Layout {
		key_quote    = '"',
		colon        = ": ",
		sep          = ", ",
		close_indent = edit.line_indent(cx.src, c_lo),
		unit         = edit.default_indent_unit(cx.opts),
	}
	if len(items) == 0 {
		l.multiline = bytes.index_byte(cx.src[c_lo:c_hi], '\n') >= 0
		if l.multiline {
			ib := make([dynamic]u8, 0, len(l.close_indent) + len(l.unit), cx.allocator)
			if len(l.close_indent) > 0 {
				append(&ib, l.close_indent)
			}
			if len(l.unit) > 0 {
				append(&ib, l.unit)
			}
			l.item_indent = string(ib[:])
		} else {
			l.unit = ""
		}
		return l
	}
	first := items[0]
	l.multiline = edit.first_on_line(cx.src, first.lo) && bytes.index_byte(cx.src[c_lo:first.lo], '\n') >= 0
	if l.multiline {
		l.item_indent = edit.line_indent(cx.src, first.lo)
		if len(l.item_indent) > len(l.close_indent) && bytes.has_prefix(transmute([]u8)l.item_indent, transmute([]u8)l.close_indent) {
			l.unit = l.item_indent[len(l.close_indent):]
		}
	} else {
		l.unit = ""
	}
	if is_obj && first.key_node != tape.NO_NODE {
		klo, khi, kok := edit.node_byte_span(cx.doc, first.key_node)
		vlo, _, vok := edit.node_byte_span(cx.doc, first.val_node)
		if kok && klo < u64(len(cx.src)) {
			l.key_quote = cx.src[klo] if (cx.src[klo] == '"' || cx.src[klo] == '\'') else 0
		}
		if kok && vok && khi < vlo {
			gap := cx.src[khi:vlo]
			if bytes.index_byte(gap, '/') < 0 && bytes.index_byte(gap, '\n') < 0 {
				l.colon = string(gap)
			}
		}
	}
	if len(items) >= 2 && !l.multiline {
		gap := cx.src[items[0].hi:items[1].lo]
		if bytes.index_byte(gap, '/') < 0 && bytes.index_byte(gap, '\n') < 0 && bytes.index_byte(gap, ',') >= 0 {
			l.sep = string(gap)
		}
	} else if len(items) == 1 && !l.multiline && is_obj && l.colon == ":" {
		l.sep = ","
	}
	l.trailing_comma = cx.trailing_comma && scan_for_comma(cx.src, items[len(items) - 1].hi, c_hi - 1, cx.spec == .Json5) >= 0
	return l
}

@(private)
emit_json_reflow :: proc(cx: ^Json_Compose_Cx, h: Handle, n: ^edit.Edit_Node, base_c: tape.Node_Index, c_lo, c_hi: u64, reemit_outer := true) -> Edit_Error {
	if c_hi > c_lo + 1 {
		edit.drop_splices_in_range(cx.splices, c_lo + 1, c_hi - 1)
	}
	is_multiline := bytes.index_byte(cx.src[c_lo:c_hi], '\n') >= 0
	buf := make([dynamic]u8, 0, 128, cx.allocator) or_return
	json_spell_value(cx.spec, cx.ov, h, &buf, edit.line_indent(cx.src, c_lo), edit.default_indent_unit(cx.opts) if is_multiline else "", cx.eol, .None) or_return
	edit.push_splice(cx.splices, c_lo, c_hi, buf[:], base_c, subtree_only = true, rewritten = true) or_return
	if reemit_outer && len(n.facts) > 0 {
		emit_json_facts(cx, h, n, skip_foot = true, skip_span = {c_lo, c_hi}) or_return
	}
	return nil
}

@(private = "file")
emit_json_reorder :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_hi: u64, items: []Json_Item, order: []u32, ins_texts: [][]u8, layout: Json_Layout) -> (ok: bool, err: Edit_Error) {
	n := len(items)
	if n == 0 || len(order) == 0 {
		return false, nil
	}
	json5 := cx.spec == .Json5
	item_lo := make([]u64, n, cx.allocator) or_return
	defer delete(item_lo, cx.allocator)
	item_hi := make([]u64, n, cx.allocator) or_return
	defer delete(item_hi, cx.allocator)

	for it, k in items {
		hi := it.hi
		next_bound := items[k + 1].head_lo if k + 1 < n else c_hi - 1
		if comma_pos := scan_for_comma(cx.src, hi, next_bound, json5); comma_pos >= 0 {
			hi = u64(comma_pos) + 1
			if end_c, is_c := skip_json_comment(cx.src, edit.skip_hws(cx.src, hi, next_bound), next_bound, json5); is_c {
				hi = end_c
			}
		} else if it.inline_hi > hi {
			hi = it.inline_hi
		}
		item_lo[k], item_hi[k] = it.head_lo, hi
	}

	moves := make([dynamic]edit.Move, 0, len(order) * 3, cx.allocator) or_return
	flow_after_comma := " "
	if ci := bytes.index_byte(transmute([]u8)layout.sep, ','); ci >= 0 {
		flow_after_comma = layout.sep[ci + 1:]
	}
	ml_sep: []u8
	if layout.multiline && len(order) > 1 {
		sep_buf := make([dynamic]u8, 0, len(cx.eol) + len(layout.item_indent), cx.allocator) or_return
		append(&sep_buf, cx.eol) or_return
		append(&sep_buf, layout.item_indent) or_return
		ml_sep = sep_buf[:]
	}
	for raw, pos in order {
		k := int(raw)
		if pos > 0 {
			if layout.multiline {
				append(&moves, edit.Move{text = ml_sep, written = true}) or_return
			} else {
				edit.push_move_str(&moves, flow_after_comma, cx.allocator) or_return
			}
		}
		want_comma := pos + 1 < len(order) || layout.trailing_comma
		if k < n {
			it := items[k]
			comma_pos := scan_for_comma(cx.src, it.hi, item_hi[k], json5)
			if (comma_pos >= 0) == want_comma {
				append(&moves, edit.Move{lo = item_lo[k], hi = item_hi[k]}) or_return
			} else if comma_pos >= 0 {
				before_comma := max(item_lo[k], edit.trim_left_hws(cx.src, u64(comma_pos)))
				append(&moves, edit.Move{lo = item_lo[k], hi = before_comma}) or_return
				if u64(comma_pos) + 1 < item_hi[k] {
					append(&moves, edit.Move{lo = u64(comma_pos) + 1, hi = item_hi[k]}) or_return
				}
			} else {
				append(&moves, edit.Move{lo = item_lo[k], hi = it.hi}) or_return
				edit.push_move_str(&moves, ",", cx.allocator) or_return
				if it.hi < item_hi[k] {
					append(&moves, edit.Move{lo = it.hi, hi = item_hi[k]}) or_return
				}
			}
		} else {
			txt := ins_texts[k - n]
			tbuf := make([dynamic]u8, 0, len(txt) + 1, cx.allocator) or_return
			append(&tbuf, ..txt) or_return
			if want_comma {
				append(&tbuf, ',') or_return
			}
			append(&moves, edit.Move{text = tbuf[:], written = true}) or_return
		}
	}

	span_hi := item_hi[n - 1]
	if tc := scan_for_comma(cx.src, span_hi, c_hi - 1, json5); tc >= 0 {
		span_hi = u64(tc) + 1
	}
	edit.push_splice(cx.splices, item_lo[0], span_hi, base_node = base_c, moves = moves[:]) or_return
	return true, nil
}

@(private = "file")
append_json_sep :: proc(b: ^[dynamic]u8, layout: Json_Layout, eol, indent: string, extra_indent := "") -> runtime.Allocator_Error {
	if layout.multiline {
		append(b, ',') or_return
		append(b, eol) or_return
		append(b, indent) or_return
		if len(extra_indent) > 0 {
			append(b, extra_indent) or_return
		}
	} else {
		append(b, layout.sep) or_return
	}
	return nil
}

@(private = "file")
emit_json_delete_item :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, it: Json_Item, bound: u64, multiline: bool, prev_surv_hi: u64 = 0, trim_after_prev_comma := false) -> Edit_Error {
	json5 := cx.spec == .Json5
	del_lo, del_hi, extra_comma := json_delete_item_span(cx.src, it.lo, it.hi, it.inline_hi, bound, multiline, json5)
	if trim_after_prev_comma {
		if comma := scan_for_comma(cx.src, prev_surv_hi, it.lo, json5); comma >= 0 {
			if q := u64(comma) + 1; q <= del_lo && bytes.index_byte(cx.src[q:del_lo], '/') < 0 {
				del_lo = q
			}
		}
	}
	// Remove pre-emitted comment-strip splices inside the deleted span and trim any empty deletion
	// splice that shares boundary whitespace with `[del_lo, del_hi)`.
	if cx.has_comment_strips {
		edit.drop_splices_in_range(cx.splices, del_lo, del_hi)
		for &s in cx.splices^ {
			if len(s.text) == 0 && len(s.moves) == 0 {
				if s.lo < del_hi && s.hi > del_hi {
					s.lo = del_hi
				} else if s.lo < del_lo && s.hi > del_lo {
					s.hi = del_lo
				}
			}
		}
	}
	edit.push_splice(cx.splices, del_lo, del_hi, base_node = base_c) or_return
	if extra_comma >= 0 {
		edit.push_splice(cx.splices, u64(extra_comma), u64(extra_comma) + 1, base_node = base_c) or_return
	}
	return nil
}

@(private = "file")
emit_json_empty_insert :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_lo, c_hi: u64, n: int, ins_texts: [][]u8, layout: Json_Layout) -> Edit_Error {
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	if n > 0 && layout.multiline && edit.first_on_line(cx.src, c_hi - 1) {
		item_ind := layout.item_indent
		if len(item_ind) == 0 {
			ib := make([dynamic]u8, 0, len(layout.close_indent) + len(layout.unit), cx.allocator) or_return
			append(&ib, layout.close_indent) or_return
			append(&ib, layout.unit) or_return
			item_ind = string(ib[:])
		}
		for t, i in ins_texts {
			if i > 0 {
				append(&b, ',') or_return
				append(&b, cx.eol) or_return
			}
			append(&b, item_ind) or_return
			append(&b, ..t) or_return
		}
		if layout.trailing_comma {
			append(&b, ',') or_return
		}
		append(&b, cx.eol) or_return
		ins_at := edit.line_start(cx.src, c_hi - 1)
		edit.push_splice(cx.splices, ins_at, ins_at, b[:], base_c) or_return
		return nil
	}
	has_interior_comment := n == 0 && cx.allows_comments && bytes.index_byte(cx.src[c_lo + 1 : c_hi - 1], '/') >= 0
	for t, i in ins_texts {
		if i > 0 {
			append_json_sep(&b, layout, cx.eol, layout.close_indent, layout.unit) or_return
		} else if layout.multiline {
			append(&b, cx.eol) or_return
			append(&b, layout.close_indent) or_return
			append(&b, layout.unit) or_return
		}
		append(&b, ..t) or_return
	}
	if layout.multiline && layout.trailing_comma {
		append(&b, ',') or_return
	}
	if has_interior_comment {
		if layout.multiline {
			if cx.src[c_lo + 1] != '\n' && cx.src[c_lo + 1] != '\r' {
				append(&b, cx.eol) or_return
			}
		} else if cx.src[c_lo + 1] != ' ' && cx.src[c_lo + 1] != '\t' {
			append(&b, ' ') or_return
		}
		edit.push_splice(cx.splices, c_lo + 1, c_lo + 1, b[:], base_c) or_return
		return nil
	}
	if layout.multiline {
		append(&b, cx.eol) or_return
		append(&b, layout.close_indent) or_return
	}
	if cx.has_comment_strips && n == 0 && c_hi > c_lo + 1 {
		edit.drop_splices_in_range(cx.splices, c_lo + 1, c_hi - 1)
	}
	edit.push_splice(cx.splices, c_lo + 1 if n == 0 else c_hi - 1, c_hi - 1, b[:], base_c) or_return
	return nil
}

@(private = "file")
emit_json_tail_insert :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_hi: u64, items: []Json_Item, last_surv: int, tail_slots: []int, ins_texts: [][]u8, layout: Json_Layout) -> Edit_Error {
	ls := items[last_surv]
	tail_bound := items[last_surv + 1].lo if last_surv + 1 < len(items) else c_hi - 1
	existing_comma := scan_for_comma(cx.src, ls.hi, tail_bound, cx.spec == .Json5)
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	ins_pos := ls.hi
	if existing_comma >= 0 {
		ins_pos = u64(existing_comma) + 1
		if layout.multiline {
			nl := edit.next_line(cx.src, ins_pos)
			if nl <= tail_bound && nl > ins_pos && cx.src[nl - 1] == '\n' {
				ins_pos = nl
				for ins_i, idx in tail_slots {
					if idx > 0 {
						append(&b, ',') or_return
						append(&b, cx.eol) or_return
					}
					append(&b, layout.item_indent) or_return
					append(&b, ..ins_texts[ins_i]) or_return
				}
				if layout.trailing_comma {
					append(&b, ',') or_return
				}
				append(&b, cx.eol) or_return
			} else {
				// Closing delimiter shares the last item's line (e.g. `{\n  a: 1, }`):
				// stay strictly before `c_hi - 1` by inserting on new line(s) right after the comma.
				for ins_i, idx in tail_slots {
					if idx > 0 {
						append(&b, ',') or_return
					}
					append(&b, cx.eol) or_return
					append(&b, layout.item_indent) or_return
					append(&b, ..ins_texts[ins_i]) or_return
				}
				if layout.trailing_comma {
					append(&b, ',') or_return
				}
			}
		} else {
			for ins_i, idx in tail_slots {
				append(&b, layout.sep if idx > 0 else " ") or_return
				append(&b, ..ins_texts[ins_i]) or_return
			}
		}
	} else if layout.multiline && ls.inline_hi > ls.hi {
		edit.push_splice(cx.splices, ls.hi, ls.hi, transmute([]u8)string(","), base_c) or_return
		nl := edit.next_line(cx.src, ls.inline_hi)
		if nl <= tail_bound && nl > ls.inline_hi && cx.src[nl - 1] == '\n' {
			ins_pos = nl
			for ins_i, idx in tail_slots {
				if idx > 0 {
					append(&b, ',') or_return
					append(&b, cx.eol) or_return
				}
				append(&b, layout.item_indent) or_return
				append(&b, ..ins_texts[ins_i]) or_return
			}
			if layout.trailing_comma {
				append(&b, ',') or_return
			}
			append(&b, cx.eol) or_return
		} else {
			ins_pos = ls.inline_hi
			for ins_i, idx in tail_slots {
				if idx > 0 {
					append(&b, ',') or_return
				}
				append(&b, cx.eol) or_return
				append(&b, layout.item_indent) or_return
				append(&b, ..ins_texts[ins_i]) or_return
			}
			if layout.trailing_comma {
				append(&b, ',') or_return
			}
		}
	} else {
		for ins_i in tail_slots {
			append_json_sep(&b, layout, cx.eol, layout.item_indent) or_return
			append(&b, ..ins_texts[ins_i]) or_return
		}
		if layout.multiline && layout.trailing_comma {
			append(&b, ',') or_return
		}
	}
	if !layout.multiline && bytes.index(b[:], transmute([]u8)string("//")) >= 0 {
		append(&b, cx.eol) or_return
	}
	edit.push_splice(cx.splices, ins_pos, ins_pos, b[:], base_c) or_return
	return nil
}

@(private = "file")
emit_json_insert_delete :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_lo, c_hi: u64, items: []Json_Item, ins_texts: [][]u8, ins_ats: []int, layout: Json_Layout) -> Edit_Error {
	n, last_surv := len(items), -1
	for it, k in items {
		if !it.deleted {
			last_surv = k
		}
	}

	if last_surv < 0 {
		for k in 0 ..< n {
			emit_json_delete_item(cx, base_c, items[k], items[k + 1].lo if k + 1 < n else c_hi - 1, layout.multiline) or_return
		}
		if len(ins_texts) == 0 {
			return nil
		}
		return emit_json_empty_insert(cx, base_c, c_lo, c_hi, n, ins_texts, layout)
	}

	slots := make([][dynamic]int, n + 1, cx.allocator) or_return
	for at, ins_i in ins_ats {
		slot := n
		if at >= 0 && at < n {
			for k := at; k < n; k += 1 {
				if !items[k].deleted {
					slot = k
					break
				}
			}
		}
		if slots[slot].allocator.procedure == nil {
			slots[slot] = make([dynamic]int, 0, 2, cx.allocator) or_return
		}
		append(&slots[slot], ins_i) or_return
	}
	has_tail_ins := len(slots[n]) > 0
	json5 := cx.spec == .Json5

	for k in 0 ..< n {
		if !items[k].deleted {
			continue
		}
		it := items[k]
		if k == last_surv + 1 && !has_tail_ins && !layout.trailing_comma {
			if comma := scan_for_comma(cx.src, items[last_surv].hi, it.lo, json5); comma >= 0 {
				edit.push_splice(cx.splices, u64(comma), u64(comma) + 1, base_node = base_c) or_return
			}
		}
		emit_json_delete_item(cx, base_c, it, items[k + 1].lo if k + 1 < n else c_hi - 1, layout.multiline, items[last_surv].hi, !layout.multiline && k == last_surv + 1) or_return
	}

	for k in 0 ..< n {
		if len(slots[k]) == 0 {
			continue
		}
		b := make([dynamic]u8, 0, 64, cx.allocator) or_return
		for ins_i in slots[k] {
			append(&b, ..ins_texts[ins_i]) or_return
			append_json_sep(&b, layout, cx.eol, layout.item_indent) or_return
		}
		edit.push_splice(cx.splices, items[k].head_lo, items[k].head_lo, b[:], base_c) or_return
	}

	if has_tail_ins {
		emit_json_tail_insert(cx, base_c, c_hi, items, last_surv, slots[n][:], ins_texts, layout) or_return
	}
	return nil
}

@(private = "file")
json_delete_item_span :: proc "contextless" (src: []u8, lo, hi, inline_hi, bound: u64, multiline, json5: bool) -> (del_lo, del_hi: u64, extra_comma: i64) {
	del_lo, del_hi, extra_comma = lo, hi, -1
	if comma := scan_for_comma(src, hi, bound, json5); comma >= 0 {
		if bytes.index_byte(src[hi:u64(comma)], '/') < 0 {
			del_hi = u64(comma) + 1
		} else {
			extra_comma = comma
		}
	}
	if extra_comma >= 0 {
		return del_lo, del_hi, extra_comma
	}
	if multiline && edit.first_on_line(src, del_lo) {
		if inline_hi > del_hi && inline_hi <= bound {
			del_hi = inline_hi
		}
		q := del_hi
		for q < bound && (src[q] == ' ' || src[q] == '\t' || src[q] == '\r') {
			q += 1
		}
		if q < bound && src[q] == '\n' {
			del_lo, del_hi = edit.line_start(src, del_lo), q + 1
		}
	} else if !multiline {
		q := edit.skip_hws(src, del_hi, bound)
		if q < bound && src[q] == '/' && q > del_hi {
			del_hi = q - 1
		} else {
			del_hi = q
		}
	}
	return del_lo, del_hi, extra_comma
}
