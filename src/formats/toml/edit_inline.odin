package toml

import "base:runtime"
import "core:bytes"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Inline container editing (arrays and `{ ... }` inline tables) for TOML 1.0 and 1.1.

@(private = "file")
Toml_Inline_Item :: struct {
	vn:                tape.Node_Index,
	head_lo, lo, hi:   u64,
	key_lo, key_hi:    u64,
	renamed_to:        string,
	deleted, has_head: bool,
}

@(private = "file")
inline_item_span :: proc(doc: ^tape.Document, kn, vn: tape.Node_Index, is_obj: bool) -> (ilo, vhi, klo, khi: u64, ok: bool) {
	vlo: u64
	vlo, vhi, ok = edit.node_byte_span(doc, vn)
	if !ok {
		return
	}
	ilo = vlo
	if is_obj && kn != tape.NO_NODE {
		if lo_k, hi_k, kok := edit.node_byte_span(doc, kn); kok {
			ilo, klo, khi = lo_k, lo_k, hi_k
		}
	}
	return
}

// Checks whether an inline container `[c_lo, c_hi)` has any structural newline outside item spans.
// TOML 1.0 forbids newlines inside inline tables (`is_obj`) outside multiline strings.
@(private)
detect_inline_multiline_spans :: proc(cx: ^Section_Cx, c_lo, c_hi: u64, is_obj: bool, base_c: tape.Node_Index) -> (multiline: bool, err: edit.Error) {
	if is_obj && cx.spec != .Toml_1_1 {
		return false, nil
	}
	rd := edit.base_reader(cx.ov)
	c, p, cerr := tape.children(rd, base_c, cx.allocator)
	if cerr != nil {
		return false, cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return false, nil
	}
	prev_hi := c_lo + 1
	for {
		kn, vn, np := tape.next_child(rd, &c)
		if np != .Found {
			break
		}
		ilo, vhi, _, _, vok := inline_item_span(cx.doc, kn, vn, is_obj)
		if !vok {
			return false, nil
		}
		if ilo > prev_hi && bytes.index_byte(cx.src[prev_hi:ilo], '\n') >= 0 {
			return true, nil
		}
		prev_hi = vhi
	}
	if prev_hi > c_lo + 1 && c_hi > 1 && prev_hi < c_hi - 1 && bytes.index_byte(cx.src[prev_hi : c_hi - 1], '\n') >= 0 {
		return true, nil
	}
	return false, nil
}

@(private = "file")
collect_toml_inline_items :: proc(cx: ^Section_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, is_obj: bool) -> (items: [dynamic]Toml_Inline_Item, err: edit.Error) {
	items = make([dynamic]Toml_Inline_Item, 0, 8, cx.allocator) or_return
	defer if err != nil {
		delete(items)
	}
	rd := edit.base_reader(cx.ov)
	c, p, cerr := tape.children(rd, base_c, cx.allocator)
	if cerr != nil {
		return nil, cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return items, nil
	}
	check_delta_keys := is_obj && (len(d.deleted_keys) > 0 || len(d.renamed_members) > 0)
	check_delta_idx := len(d.deleted_indices) > 0
	for idx := u32(0); ; idx += 1 {
		kn, vn, np := tape.next_child(rd, &c)
		if np != .Found {
			break
		}
		ilo, vhi, klo, khi, vok := inline_item_span(cx.doc, kn, vn, is_obj)
		if !vok {
			return nil, edit.refuse(.Bad_Handle, "cannot locate inline item span")
		}
		is_del, ren_to := false, ""
		if check_delta_keys {
			k := edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
			is_del, ren_to, _ = edit.base_delta_status(d, k.text, idx, true)
			edit.free_tmp_text(k, cx.allocator)
		} else if check_delta_idx {
			is_del, _, _ = edit.base_delta_status(d, "", idx, false)
		}
		append(&items, Toml_Inline_Item{vn = vn, head_lo = ilo, lo = ilo, hi = vhi, key_lo = klo, key_hi = khi, renamed_to = ren_to, deleted = is_del}) or_return
	}
	return items, nil
}

@(private = "file")
Inline_Gap :: struct {
	lo, hi:          u64,
	has_lead_blank:  bool,
	has_trail_blank: bool,
}

@(private = "file")
scan_inline_gap :: proc "contextless" (src: []u8, g_lo, g_hi: u64) -> Inline_Gap {
	if g_lo >= g_hi {
		return {}
	}
	c_lo, c_hi := u64(0), u64(0)
	p := g_lo
	for p < g_hi {
		nl := min(edit.next_line(src, p), g_hi)
		if pq := edit.skip_hws(src, p, nl); pq < nl && src[pq] == '#' {
			if c_hi == 0 {
				c_lo = p
			}
			c_hi = nl
		}
		if nl <= p {
			break
		}
		p = nl
	}
	if c_hi == 0 {
		return {}
	}
	return {
		lo              = c_lo,
		hi              = c_hi,
		has_lead_blank  = c_lo > g_lo,
		has_trail_blank = c_hi < g_hi,
	}
}

// Detects multiline layout from structural gaps outside item spans (so multiline strings inside
// single-line `{ a = """\nhi\n""", b = 2 }` stay single-line) and attaches leading `#` comment lines.
@(private = "file")
detect_toml_inline_layout :: proc(cx: ^Section_Cx, c_lo, c_hi: u64, is_obj: bool, items: []Toml_Inline_Item) -> (multiline: bool, item_indent: string, splice_lo: u64, gaps: []Inline_Gap, err: runtime.Allocator_Error) {
	splice_lo = c_lo + 1
	if is_obj && cx.spec != .Toml_1_1 {
		return false, "", splice_lo, nil, nil
	}
	prev_hi := c_lo + 1
	for it in items {
		if it.lo > prev_hi && bytes.index_byte(cx.src[prev_hi:it.lo], '\n') >= 0 {
			multiline = true
			if len(item_indent) == 0 && edit.first_on_line(cx.src, it.lo) {
				item_indent = edit.line_indent(cx.src, it.lo)
			}
		}
		prev_hi = it.hi
	}
	if !multiline && c_hi > 1 && prev_hi < c_hi - 1 && bytes.index_byte(cx.src[prev_hi : c_hi - 1], '\n') >= 0 {
		multiline = true
	}
	if !multiline {
		return false, "", splice_lo, nil, nil
	}
	// Preserve any inline `#` comment sitting on the opening `[` / `{` line.
	q := edit.skip_hws(cx.src, splice_lo, c_hi - 1)
	if q < c_hi - 1 && cx.src[q] == '#' {
		for q < c_hi - 1 && cx.src[q] != '\n' && cx.src[q] != '\r' {
			q += 1
		}
		splice_lo = q
	}
	open_next := edit.next_line(cx.src, c_lo)
	close_ls := edit.line_start(cx.src, c_hi - 1)
	has_hash := bytes.index_byte(cx.src[splice_lo : c_hi - 1], '#') >= 0
	if len(items) == 0 {
		if has_hash {
			gaps = make([]Inline_Gap, 1, cx.allocator) or_return
			gaps[0] = scan_inline_gap(cx.src, open_next, close_ls)
		}
		if len(gaps) > 0 && gaps[0].hi > gaps[0].lo {
			item_indent = edit.line_indent(cx.src, gaps[0].lo)
		} else {
			item_indent = edit.line_indent(cx.src, c_hi - 1)
		}
		return true, item_indent, splice_lo, gaps, nil
	}
	if len(item_indent) == 0 {
		item_indent = edit.line_indent(cx.src, items[0].lo) if edit.first_on_line(cx.src, items[0].lo) else edit.line_indent(cx.src, c_hi - 1)
	}
	if !has_hash {
		return true, item_indent, splice_lo, nil, nil
	}
	// Attach preceding `#` comment lines to each item that starts its own line.
	for &it, idx in items {
		if !edit.first_on_line(cx.src, it.lo) {
			continue
		}
		bound := edit.next_line(cx.src, items[idx - 1].hi) if idx > 0 else open_next
		item_ls := edit.line_start(cx.src, it.lo)
		head_lo, _ := edit.comment_head(cx.src, item_ls, bound)
		if head_lo < item_ls {
			it.head_lo = head_lo
			it.has_head = true
		}
	}
	// Capture blank-line-fenced floating `#` comments before/between/after items.
	gaps = make([]Inline_Gap, len(items) + 1, cx.allocator) or_return
	gaps[0] = scan_inline_gap(cx.src, open_next, edit.line_start(cx.src, items[0].head_lo))
	for i in 1 ..< len(items) {
		gaps[i] = scan_inline_gap(cx.src, edit.next_line(cx.src, items[i - 1].hi), edit.line_start(cx.src, items[i].head_lo))
	}
	gaps[len(items)] = scan_inline_gap(cx.src, edit.next_line(cx.src, items[len(items) - 1].hi), close_ls)
	return true, item_indent, splice_lo, gaps, nil
}

@(private = "file")
Inline_Insert :: struct {
	head, body, inline: []u8,
}

@(private = "file")
spell_toml_inline_inserts :: proc(cx: ^Section_Cx, base_c: tape.Node_Index, c_lo, c_hi: u64, d: ^edit.Container_Delta, is_obj, allow_comments: bool, ins_count: int) -> (ins_texts: []Inline_Insert, probed: edit.Sibling_Style, err: edit.Error) {
	if ins_count == 0 {
		return nil, {}, nil
	}
	_ = c_lo
	probed = edit.probe_sibling_style(cx.doc, toml_style_spec(cx), base_c, nil, nil, c_hi, c_hi, cx.allocator)
	fb := toml_quote_style(probed.quote)
	ins_texts = make([]Inline_Insert, ins_count, cx.allocator) or_return
	defer if err != nil {
		delete(ins_texts, cx.allocator)
	}
	for i in 0 ..< ins_count {
		b := make([dynamic]u8, 0, 32, cx.allocator) or_return
		hb: [dynamic]u8
		ib: [dynamic]u8
		hb.allocator, ib.allocator = cx.allocator, cx.allocator
		vh: edit.Handle
		if is_obj {
			toml_spell_key(d.inserted_members[i].key, &b) or_return
			append(&b, " = ") or_return
			vh = d.inserted_members[i].value
		} else {
			vh = d.inserted_elems[i].value
		}
		if vn, vok := edit.get_node(cx.ov, vh); vok && len(vn.facts) > 0 {
			for f in vn.facts {
				if !f.deleted && (f.kind == .Comment || f.kind == .Comment_Inline) && !allow_comments {
					msg := "cannot place comment inside TOML 1.0 inline table" if (is_obj && cx.spec != .Toml_1_1) else "cannot place comment inside single-line TOML inline container"
					return nil, {}, edit.refuse(.Fact_No_Place, msg)
				}
			}
			emit_inserted_head_comments(cx, vn, &hb) or_return
			emit_inserted_inline_comments(cx, vn, &ib) or_return
		}
		spell_toml_val(cx, vh, &b, fallback_style = fb) or_return
		ins_texts[i] = {head = hb[:], body = b[:], inline = ib[:]}
	}
	return ins_texts, probed, nil
}

@(private)
emit_toml_inline_delta :: proc(cx: ^Section_Cx, n: ^edit.Edit_Node, fr: Section_Frame, stack: ^[dynamic]Section_Frame) -> edit.Error {
	d := n.delta
	if d == nil {
		return nil
	}
	base_c := n.base
	is_obj := cx.doc.nodes[base_c].kind == .Object
	c_lo, c_hi, cok := edit.node_byte_span(cx.doc, base_c)
	if !cok || c_hi < c_lo + 2 {
		return edit.refuse(.Bad_Handle, "cannot locate inline TOML container span")
	}

	items := collect_toml_inline_items(cx, base_c, d, is_obj) or_return
	defer delete(items)

	multiline, item_indent, splice_lo, gaps := detect_toml_inline_layout(cx, c_lo, c_hi, is_obj, items[:]) or_return
	defer delete(gaps, cx.allocator)

	allow_comments := multiline && !(is_obj && cx.spec != .Toml_1_1)
	for it in items {
		if !it.deleted {
			if ch, _, ed := edit.find_edited_child(cx.ov, it.vn); ed {
				append(stack, Section_Frame{
					h                = ch,
					span_lo          = fr.span_lo,
					span_hi          = fr.span_hi,
					inline_lo        = c_lo,
					inline_hi        = c_hi,
					inline_h         = n.handle,
					in_inline        = true,
					inline_multiline = multiline,
					inline_is_obj    = is_obj,
					in_inline_delta  = true,
				}) or_return
			}
		}
	}

	ins_count := len(d.inserted_members) if is_obj else len(d.inserted_elems)
	ins_texts, probed := spell_toml_inline_inserts(cx, base_c, c_lo, c_hi, d, is_obj, allow_comments, ins_count) or_return
	defer delete(ins_texts, cx.allocator)

	deleted_flags := edit.make_deleted_flags(items[:], cx.allocator) or_return
	defer delete(deleted_flags, cx.allocator)
	if len(d.order) > 0 {
		edit.validate_order(d.order[:], deleted_flags, ins_count, cx.allocator) or_return
	}
	order: [dynamic]int
	if is_obj {
		order = edit.build_effective_slots(len(items), deleted_flags, d.inserted_members[:], d.order[:], cx.allocator) or_return
	} else {
		order = edit.build_effective_slots(len(items), deleted_flags, d.inserted_elems[:], d.order[:], cx.allocator) or_return
	}
	defer delete(order)

	nl_only, comma_nl, nl_indent, comma_nl_indent, inline_sep, comma_tok: []u8
	if multiline {
		nl_only = transmute([]u8)cx.eol
		comma_nl = transmute([]u8)string(",\r\n" if cx.eol == "\r\n" else ",\n")
		comma_tok = transmute([]u8)string(",")
		if len(item_indent) > 0 {
			b1 := make([]u8, len(cx.eol) + len(item_indent), cx.allocator) or_return
			copy(b1, cx.eol)
			copy(b1[len(cx.eol):], item_indent)
			nl_indent = b1
			b2 := make([]u8, 1 + len(b1), cx.allocator) or_return
			b2[0] = ','
			copy(b2[1:], b1)
			comma_nl_indent = b2
		} else {
			nl_indent = nl_only
			comma_nl_indent = comma_nl
		}
	} else {
		inline_sep = transmute([]u8)string(", ")
	}

	moves := make([dynamic]edit.Move, 0, len(order) * 4 + len(gaps) * 3 + 4, cx.allocator) or_return
	if is_obj && len(order) > 0 && !multiline {
		edit.push_move_str(&moves, " ", cx.allocator) or_return
	}
	Gap_Flag :: enum u8 { Emitted, At_Line_Start, Last_Blank, Prev_Comma }
	Gap_State :: bit_set[Gap_Flag; u8]
	gs: Gap_State
	next_gap := 0
	is_in_order := true
	last_base := -1
	for raw in order {
		if raw < len(items) {
			if raw < last_base {
				is_in_order = false
				break
			}
			last_base = raw
		}
	}
	last_nonempty_gap := -1
	for g, i in gaps {
		if g.hi > g.lo {
			last_nonempty_gap = i
		}
	}
	emit_gap :: proc(moves: ^[dynamic]edit.Move, g: Inline_Gap, has_more: bool, nl_only, comma_tok: []u8, gs: ^Gap_State) -> runtime.Allocator_Error {
		if g.hi <= g.lo {
			return nil
		}
		if .Emitted not_in gs^ {
			append(moves, edit.Move{text = nl_only, written = true}) or_return
		} else if .At_Line_Start not_in gs^ {
			if has_more && .Prev_Comma not_in gs^ {
				append(moves, edit.Move{text = comma_tok, written = true}) or_return
				gs^ += {.Prev_Comma}
			}
			append(moves, edit.Move{text = nl_only, written = true}) or_return
			if g.has_lead_blank {
				append(moves, edit.Move{text = nl_only, written = true}) or_return
			}
		} else if g.has_lead_blank && .Last_Blank not_in gs^ {
			append(moves, edit.Move{text = nl_only, written = true}) or_return
		}
		append(moves, edit.Move{lo = g.lo, hi = g.hi}) or_return
		gs^ -= {.Last_Blank}
		if has_more && g.has_trail_blank {
			append(moves, edit.Move{text = nl_only, written = true}) or_return
			gs^ += {.Last_Blank}
		}
		gs^ += {.Emitted, .At_Line_Start}
		return nil
	}

	if multiline && len(gaps) > 0 {
		emit_gap(&moves, gaps[0], len(order) > 0 || last_nonempty_gap > 0, nl_only, comma_tok, &gs) or_return
		next_gap = 1
	}

	for k, pos in order {
		if multiline && len(gaps) > 0 {
			if is_in_order && k < len(items) {
				for next_gap <= k {
					emit_gap(&moves, gaps[next_gap], true, nl_only, comma_tok, &gs) or_return
					next_gap += 1
				}
			} else if !is_in_order && pos > 0 && next_gap < len(items) {
				emit_gap(&moves, gaps[next_gap], true, nl_only, comma_tok, &gs) or_return
				next_gap += 1
			}
		}
		item_has_head := (k < len(items) && items[k].has_head) || (k >= len(items) && len(ins_texts[k - len(items)].head) > 0)
		// Check child comment overrides on surviving base items so comments are not lost during reorder/delta.
		has_head_ov, del_head_ov := false, false
		has_in_ov, del_in_ov := false, false
		head_ov, in_ov: edit.Fact_Override
		if k < len(items) {
			if ch, _, ed := edit.find_edited_child(cx.ov, items[k].vn); ed {
				if cn, cnok := edit.get_node(cx.ov, ch); cnok {
					for cf in cn.facts {
						if cf.kind == .Comment {
							if cf.deleted || len(cf.values) == 0 {
								del_head_ov = true
							} else {
								if !allow_comments {
									msg := "cannot place comment inside TOML 1.0 inline table" if (is_obj && cx.spec != .Toml_1_1) else "cannot place comment inside single-line TOML inline container"
									return edit.refuse(.Fact_No_Place, msg, items[k].lo)
								}
								head_ov, has_head_ov = cf, true
								item_has_head = true
							}
						} else if cf.kind == .Comment_Inline {
							if cf.deleted || len(cf.values) == 0 {
								del_in_ov = true
							} else {
								if !allow_comments {
									msg := "cannot place comment inside TOML 1.0 inline table" if (is_obj && cx.spec != .Toml_1_1) else "cannot place comment inside single-line TOML inline container"
									return edit.refuse(.Fact_No_Place, msg, items[k].hi)
								}
								in_ov, has_in_ov = cf, true
							}
						}
					}
				}
			}
		}
		if .At_Line_Start in gs {
			if !item_has_head && len(item_indent) > 0 {
				edit.push_move_str(&moves, item_indent, cx.allocator) or_return
			}
		} else if pos > 0 {
			if multiline {
				if item_has_head {
					append(&moves, edit.Move{text = nl_only if .Prev_Comma in gs else comma_nl, written = true}) or_return
				} else {
					append(&moves, edit.Move{text = nl_indent if .Prev_Comma in gs else comma_nl_indent, written = true}) or_return
				}
			} else {
				append(&moves, edit.Move{text = inline_sep, written = true}) or_return
			}
		} else if multiline {
			append(&moves, edit.Move{text = nl_only if item_has_head else nl_indent, written = true}) or_return
		}
		gs = gs + {.Emitted} - {.At_Line_Start, .Last_Blank, .Prev_Comma}
		if k < len(items) {
			it := items[k]
			emit_base_head := it.has_head && !has_head_ov && !del_head_ov
			if has_head_ov {
				hb := make([dynamic]u8, 0, 32, cx.allocator) or_return
				edit.validate_comment_lines(head_ov.values, false, at = it.lo) or_return
				edit.append_comment_lines(&hb, head_ov.values, head_ov.padded, "#", transmute([]u8)item_indent, cx.eol) or_return
				append(&moves, edit.Move{text = hb[:], written = true}) or_return
				if len(item_indent) > 0 {
					edit.push_move_str(&moves, item_indent, cx.allocator) or_return
				}
			} else if del_head_ov && it.has_head && len(item_indent) > 0 {
				edit.push_move_str(&moves, item_indent, cx.allocator) or_return
			}
			if len(it.renamed_to) > 0 && it.key_hi > it.key_lo {
				if emit_base_head {
					append(&moves, edit.Move{lo = it.head_lo, hi = it.key_lo}) or_return
				}
				kb := make([dynamic]u8, 0, len(it.renamed_to) + 2, cx.allocator) or_return
				toml_spell_key(it.renamed_to, &kb) or_return
				append(&moves, edit.Move{text = kb[:], written = true}) or_return
				append(&moves, edit.Move{lo = it.key_hi, hi = it.hi}) or_return
			} else {
				append(&moves, edit.Move{lo = it.head_lo if emit_base_head else it.lo, hi = it.hi}) or_return
			}
			if multiline {
				next_b := items[k + 1].head_lo if k + 1 < len(items) else c_hi - 1
				q := it.hi
				for q < next_b && (cx.src[q] == ' ' || cx.src[q] == '\t' || cx.src[q] == ',') {
					q += 1
				}
				if has_in_ov {
					if pos + 1 < len(order) {
						append(&moves, edit.Move{text = comma_tok, written = true}) or_return
						gs += {.Prev_Comma}
					}
					ib := make([dynamic]u8, 0, 32, cx.allocator) or_return
					edit.validate_comment_lines(in_ov.values, true, at = it.hi) or_return
					edit.append_comment_lines(&ib, in_ov.values, in_ov.padded, " #", nil, cx.eol, ended = false) or_return
					append(&moves, edit.Move{text = ib[:], written = true}) or_return
				} else if !del_in_ov && q < next_b && cx.src[q] == '#' {
					end_c := q
					for end_c < next_b && cx.src[end_c] != '\n' && cx.src[end_c] != '\r' {
						end_c += 1
					}
					if pos + 1 < len(order) {
						append(&moves, edit.Move{text = comma_tok, written = true}) or_return
						gs += {.Prev_Comma}
					}
					// Clamp to `it.hi` so `trim_left_hws` never reaches back onto the value or comma.
					ws_lo := max(it.hi, edit.trim_left_hws(cx.src, q))
					append(&moves, edit.Move{lo = ws_lo, hi = end_c}) or_return
				}
			}
		} else {
			ins := ins_texts[k - len(items)]
			if len(ins.head) > 0 {
				append(&moves, edit.Move{text = ins.head, written = true}) or_return
				if len(item_indent) > 0 {
					edit.push_move_str(&moves, item_indent, cx.allocator) or_return
				}
			}
			append(&moves, edit.Move{text = ins.body, written = true}) or_return
			if len(ins.inline) > 0 {
				if pos + 1 < len(order) {
					append(&moves, edit.Move{text = comma_tok, written = true}) or_return
					gs += {.Prev_Comma}
				}
				append(&moves, edit.Move{text = ins.inline, written = true}) or_return
			}
		}
	}
	if multiline && ins_count > 0 && probed.trailing_comma && len(order) > 0 && (!is_obj || cx.spec == .Toml_1_1) && .Prev_Comma not_in gs && .At_Line_Start not_in gs {
		append(&moves, edit.Move{text = comma_tok, written = true}) or_return
		gs += {.Prev_Comma}
	}
	if multiline {
		for g_idx := next_gap; g_idx < len(gaps); g_idx += 1 {
			emit_gap(&moves, gaps[g_idx], g_idx < last_nonempty_gap, nl_only, comma_tok, &gs) or_return
		}
	}
	if is_obj && len(order) > 0 && !multiline {
		edit.push_move_str(&moves, " ", cx.allocator) or_return
	} else if multiline && .Emitted in gs {
		close_indent := edit.line_indent(cx.src, c_hi - 1)
		if .At_Line_Start not_in gs {
			edit.push_move_str(&moves, cx.eol, cx.allocator) or_return
		}
		if len(close_indent) > 0 {
			edit.push_move_str(&moves, close_indent, cx.allocator) or_return
		}
	}
	edit.push_splice(cx.splices, splice_lo, c_hi - 1, base_node = base_c, moves = moves[:]) or_return
	return nil
}
