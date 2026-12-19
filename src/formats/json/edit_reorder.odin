package json

import "core:bytes"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Layout detection, container reorder, and reflow emission for JSON, JSONC, and JSON5 editing.

@(private = "file")
json_doc_compact_empty :: proc(cx: ^Json_Compose_Cx) -> bool {
	if cx.doc_layout_checked {
		return cx.doc_compact_empty
	}
	cx.doc_layout_checked = true
	if json_is_multiline_doc(cx.src) {
		cx.doc_compact_empty = false
		return false
	}
	doc := cx.doc
	limit := tape.Node_Index(len(doc.nodes))
	for i := tape.Node_Index(0); i < limit; i += 1 {
		nd := doc.nodes[i]
		if (nd.kind != .Object && nd.kind != .Array) || nd.n <= 1 {
			continue
		}
		end := i + tape.Node_Index(nd.n)
		if end > limit {
			continue
		}
		if nd.kind == .Object {
			kn := i + 1
			vn := kn + 1
			if vn >= end {
				continue
			}
			_, khi, kok := edit.node_byte_span(doc, kn)
			vlo, vhi, vok := edit.node_byte_span(doc, vn)
			if kok && vok && khi < vlo && bytes.index(cx.src[khi:vlo], transmute([]u8)string(": ")) >= 0 {
				cx.doc_compact_empty = false
				return false
			}
			kn2 := tape.node_after(doc, vn)
			if kn2 < end {
				k2lo, _, k2ok := edit.node_byte_span(doc, kn2)
				if vok && k2ok && vhi < k2lo && bytes.index(cx.src[vhi:k2lo], transmute([]u8)string(", ")) >= 0 {
					cx.doc_compact_empty = false
					return false
				}
			}
		} else {
			el0 := i + 1
			el1 := tape.node_after(doc, el0)
			if el1 < end {
				_, e0hi, ok0 := edit.node_byte_span(doc, el0)
				e1lo, _, ok1 := edit.node_byte_span(doc, el1)
				if ok0 && ok1 && e0hi < e1lo && bytes.index(cx.src[e0hi:e1lo], transmute([]u8)string(", ")) >= 0 {
					cx.doc_compact_empty = false
					return false
				}
			}
		}
	}
	cx.doc_compact_empty = true
	return true
}

@(private)
detect_json_layout :: proc(cx: ^Json_Compose_Cx, c_lo, c_hi: u64, items: []Json_Item, is_obj: bool, is_root := false) -> (l: Json_Layout, err: Edit_Error) {
	l = Json_Layout {
		key_quote    = '"',
		colon        = ": ",
		sep          = ", ",
		close_indent = edit.line_indent(cx.src, c_lo),
		unit         = edit.default_indent_unit(cx.opts),
	}
	if len(items) == 0 {
		l.multiline = bytes.index_byte(cx.src[c_lo:c_hi], '\n') >= 0
		if l.multiline {
			ib := make([dynamic]u8, 0, len(l.close_indent) + len(l.unit), cx.allocator) or_return
			if len(l.close_indent) > 0 {
				append(&ib, l.close_indent) or_return
			}
			if len(l.unit) > 0 {
				append(&ib, l.unit) or_return
			}
			l.item_indent = string(ib[:])
		} else {
			l.unit = ""
			inner := cx.src[c_lo + 1 : c_hi - 1]
			has_inner_ws := bytes.index_byte(inner, ' ') >= 0 || bytes.index_byte(inner, '\t') >= 0
			if !has_inner_ws && (is_root && !json_is_multiline_doc(cx.src) || json_doc_compact_empty(cx)) {
				l.colon = ":"
				l.sep = ","
			}
		}
		return l, nil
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
	} else if len(items) == 1 && !l.multiline && ((is_obj && l.colon == ":") || (!is_obj && (!json_is_multiline_doc(cx.src) || json_doc_compact_empty(cx)))) {
		l.sep = ","
	}
	l.trailing_comma = cx.trailing_comma && scan_for_comma(cx.src, items[len(items) - 1].hi, c_hi - 1, cx.spec == .Json5) >= 0
	return l, nil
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
json_item_has_line_inline_comment :: proc(cx: ^Json_Compose_Cx, it: Json_Item) -> bool {
	for f in tape.facts_of(cx.doc, it.val_node) {
		if f.kind != .Comment_Inline || f.n < 2 || f.lo + 1 >= u64(len(cx.src)) {
			continue
		}
		if cx.src[f.lo] == '/' && cx.src[f.lo + 1] == '/' {
			return true
		}
	}
	return false
}

@(private)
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
			} else if k < n && items[k].head_lo < items[k].lo {
				// A head comment after `, ` on one line reattaches to the preceding item as
				// inline; starting the chunk on its own line keeps it this item's head comment.
				edit.push_move_str(&moves, cx.eol if len(cx.eol) > 0 else "\n", cx.allocator) or_return
			} else if pos > 0 && int(order[pos - 1]) < n && json_item_has_line_inline_comment(cx, items[int(order[pos - 1])]) {
				// A moved item may end in a `//` comment; a space or comma after it would stay
				// inside that comment and swallow the following item.
				edit.push_move_str(&moves, cx.eol if len(cx.eol) > 0 else "\n", cx.allocator) or_return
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
	if len(order) > 0 {
		last := int(order[len(order) - 1])
		if last < n && json_item_has_line_inline_comment(cx, items[last]) && span_hi < u64(len(cx.src)) && cx.src[span_hi] != '\n' && cx.src[span_hi] != '\r' {
			// A trailing `//` chunk must end the line before the preserved suffix, or the
			// closing bracket is inside the comment and the commit faults.
			edit.push_move_str(&moves, cx.eol if len(cx.eol) > 0 else "\n", cx.allocator) or_return
		}
	}
	edit.push_splice(cx.splices, item_lo[0], span_hi, base_node = base_c, moves = moves[:]) or_return
	return true, nil
}
