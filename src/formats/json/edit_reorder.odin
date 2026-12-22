package json

import "base:runtime"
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
	if json_is_multiline_doc(cx) {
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
		is_obj := nd.kind == .Object
		first_val := i + 2 if is_obj else i + 1
		if first_val >= end {
			continue
		}
		vlo, vhi, vok := edit.node_byte_span(doc, first_val)
		if is_obj {
			_, khi, kok := edit.node_byte_span(doc, i + 1)
			if kok && vok && khi < vlo && bytes.index(cx.src[khi:vlo], transmute([]u8)string(": ")) >= 0 {
				cx.doc_compact_empty = false
				return false
			}
		}
		next := tape.node_after(doc, first_val)
		if next < end {
			nlo, _, nok := edit.node_byte_span(doc, next)
			if vok && nok && vhi < nlo && bytes.index(cx.src[vhi:nlo], transmute([]u8)string(", ")) >= 0 {
				cx.doc_compact_empty = false
				return false
			}
		}
	}
	cx.doc_compact_empty = true
	return true
}

@(private)
json_layout_item_indent :: proc(cx: ^Json_Compose_Cx, layout: Json_Layout) -> (res: string, err: runtime.Allocator_Error) {
	if len(layout.item_indent) > 0 {
		return layout.item_indent, nil
	}
	ib := make([dynamic]u8, 0, len(layout.close_indent) + len(layout.unit), cx.allocator) or_return
	if len(layout.close_indent) > 0 { append(&ib, layout.close_indent) or_return }
	if len(layout.unit) > 0 { append(&ib, layout.unit) or_return }
	return string(ib[:]), nil
}

@(private = "file")
json_style_spec :: proc "contextless" (cx: ^Json_Compose_Cx) -> edit.Style_Spec {
	return {
		syntax          = {.C_Comments, .Quote_Styles, .Align_Colon, .Trim_Sel_Comma, .Value_Splice},
		json_rules      = true,
		trail_comma_all = cx.spec != .Json,
		indent_override = cx.opts.indent,
		tab_override    = cx.opts.tab,
	}
}

@(private)
detect_json_layout :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_lo, c_hi: u64, items: []Json_Item, is_obj: bool, ins_count: int, is_root := false) -> (l: Json_Layout, err: edit.Error) {
	l = Json_Layout {
		key_quote    = '"',
		colon        = ": ",
		sep          = ", ",
		close_indent = edit.line_indent(cx.src, c_lo),
		unit         = edit.default_indent_unit(cx.opts),
	}
	probed: edit.Sibling_Style
	did_probe := false
	if ins_count > 0 && cx.spec == .Json5 {
		probe_c := base_c
		probe_lo, probe_hi := c_hi, c_hi
		if len(items) == 0 && !is_root {
			// Empty nested container: probe enclosing container around `[c_lo, c_hi)`.
			for i := int(base_c) - 1; i >= 0; i -= 1 {
				nd := cx.doc.nodes[i]
				if nd.kind >= .Array && i + int(nd.n) > int(base_c) {
					probe_c = tape.Node_Index(i)
					probe_lo, probe_hi = c_lo, c_hi
					break
				}
			}
		}
		probed = edit.probe_sibling_style(cx.doc, json_style_spec(cx), probe_c, nil, nil, probe_lo, probe_hi, cx.allocator)
		did_probe = true
		l.val_quote = probed.quote
	}
	if len(items) == 0 {
		l.multiline = bytes.index_byte(cx.src[c_lo:c_hi], '\n') >= 0
		if l.multiline {
			l.item_indent = json_layout_item_indent(cx, l) or_return
		} else {
			l.unit = ""
			inner := cx.src[c_lo + 1 : c_hi - 1]
			has_inner_ws := bytes.index_byte(inner, ' ') >= 0 || bytes.index_byte(inner, '\t') >= 0
			if !has_inner_ws && (is_root && !json_is_multiline_doc(cx) || json_doc_compact_empty(cx)) {
				l.colon = ":"
				l.sep = ","
			}
		}
		if did_probe {
			#partial switch probed.key_quote {
			case .Single: l.key_quote = '\''
			case .Plain:  l.key_quote = 0
			}
			l.trailing_comma = cx.trailing_comma && probed.trailing_comma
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
	} else if len(items) == 1 && !l.multiline && ((is_obj && l.colon == ":") || (!is_obj && (!json_is_multiline_doc(cx) || json_doc_compact_empty(cx)))) {
		l.sep = ","
	}
	l.trailing_comma = cx.trailing_comma && scan_for_comma(cx.src, items[len(items) - 1].hi, c_hi - 1, cx.spec == .Json5) >= 0
	return l, nil
}

@(private)
emit_json_reflow :: proc(cx: ^Json_Compose_Cx, h: edit.Handle, n: ^edit.Edit_Node, base_c: tape.Node_Index, c_lo, c_hi: u64, reemit_outer := true) -> edit.Error {
	if c_hi > c_lo + 1 {
		edit.drop_splices_in_range(cx.splices, c_lo + 1, c_hi - 1)
	}
	is_multiline := bytes.index_byte(cx.src[c_lo:c_hi], '\n') >= 0
	buf := make([dynamic]u8, 0, 128, cx.allocator) or_return
	json_spell_value(cx, h, &buf, edit.line_indent(cx.src, c_lo), edit.default_indent_unit(cx.opts) if is_multiline else "", cx.eol, .None) or_return
	edit.push_splice(cx.splices, c_lo, c_hi, buf[:], base_c, subtree_only = true, rewritten = true) or_return
	if reemit_outer && len(n.facts) > 0 {
		emit_json_facts(cx, h, n, skip_foot = true, skip_span = {c_lo, c_hi}) or_return
	}
	if len(n.facts) > 0 {
		strip_post_root_foot_comments(cx, n, {c_lo, c_hi}, drop_prior = !reemit_outer) or_return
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
emit_json_reorder :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_hi: u64, items: []Json_Item, order: []u32, ins_texts: [][]u8, layout: Json_Layout) -> (ok: bool, err: edit.Error) {
	n := len(items)
	if n == 0 || len(order) == 0 {
		return false, nil
	}
	json5 := cx.spec == .Json5
	eol := cx.eol if len(cx.eol) > 0 else "\n"
	item_lo := make([]u64, n, cx.allocator) or_return
	defer delete(item_lo, cx.allocator)
	item_hi := make([]u64, n, cx.allocator) or_return
	defer delete(item_hi, cx.allocator)

	for it, k in items {
		hi := it.hi
		next_bound := items[k + 1].head_lo if k + 1 < n else c_hi - 1
		if comma_pos := scan_for_comma(cx.src, hi, next_bound, json5); comma_pos >= 0 {
			hi = u64(comma_pos) + 1
			for {
				if end_c, is_c := skip_json_comment(cx.src, edit.skip_hws(cx.src, hi, next_bound), next_bound, json5); is_c {
					hi = end_c
				} else {
					break
				}
			}
		}
		if it.inline_hi > hi && it.inline_hi <= next_bound {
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
		sep_buf := make([dynamic]u8, 0, len(eol) + len(layout.item_indent), cx.allocator) or_return
		append(&sep_buf, eol) or_return
		append(&sep_buf, layout.item_indent) or_return
		ml_sep = sep_buf[:]
	}
	for raw, pos in order {
		k := int(raw)
		if pos > 0 {
			if layout.multiline {
				append(&moves, edit.Move{text = ml_sep, written = true}) or_return
			} else if (k < n && items[k].head_lo < items[k].lo) || (int(order[pos - 1]) < n && json_item_has_line_inline_comment(cx, items[int(order[pos - 1])])) {
				// Keep a head comment on its own line, and end a trailing `//` comment before the next item.
				edit.push_move_str(&moves, eol, cx.allocator) or_return
			} else if len(flow_after_comma) > 0 {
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
	last := int(order[len(order) - 1])
	if last < n && json_item_has_line_inline_comment(cx, items[last]) && span_hi < u64(len(cx.src)) && cx.src[span_hi] != '\n' && cx.src[span_hi] != '\r' {
		// A trailing `//` chunk must end the line before the preserved suffix, or the
		// closing bracket is inside the comment and the commit faults.
		edit.push_move_str(&moves, eol, cx.allocator) or_return
	}
	edit.push_splice(cx.splices, item_lo[0], span_hi, base_node = base_c, moves = moves[:]) or_return
	return true, nil
}
