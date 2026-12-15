package toml

import "base:runtime"
import "core:bytes"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Inline container editing (arrays and `{ ... }` inline tables) for TOML 1.0 and 1.1.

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
	has_any := false
	for {
		kn, vn, np := tape.next_child(rd, &c)
		if np != .Found {
			break
		}
		vlo, vhi, vok := edit.node_byte_span(cx.doc, vn)
		if !vok {
			return false, nil
		}
		ilo := vlo
		if is_obj && kn != tape.NO_NODE {
			if lo_k, _, kok := edit.node_byte_span(cx.doc, kn); kok {
				ilo = lo_k
			}
		}
		if ilo > prev_hi && bytes.index_byte(cx.src[prev_hi:ilo], '\n') >= 0 {
			return true, nil
		}
		prev_hi = vhi
		has_any = true
	}
	if has_any && c_hi > 1 && prev_hi < c_hi - 1 && bytes.index_byte(cx.src[prev_hi : c_hi - 1], '\n') >= 0 {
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
	for idx := u32(0); ; idx += 1 {
		kn, vn, np := tape.next_child(rd, &c)
		if np != .Found {
			break
		}
		vlo, vhi, vok := edit.node_byte_span(cx.doc, vn)
		if !vok {
			return nil, edit.refuse(.Bad_Handle, "cannot locate inline item span", vn)
		}
		ilo, klo, khi := vlo, u64(0), u64(0)
		if is_obj && kn != tape.NO_NODE {
			if lo_k, hi_k, kok := edit.node_byte_span(cx.doc, kn); kok {
				ilo, klo, khi = lo_k, lo_k, hi_k
			}
		}
		is_del, ren_to := false, ""
		if is_obj {
			k := edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
			is_del, ren_to, _ = edit.base_delta_status(d, k.text, idx, true)
			edit.free_tmp_text(k, cx.allocator)
		} else {
			is_del, _, _ = edit.base_delta_status(d, "", idx, false)
		}
		append(&items, Toml_Inline_Item{kn = kn, vn = vn, head_lo = ilo, lo = ilo, hi = vhi, key_lo = klo, key_hi = khi, renamed_to = ren_to, deleted = is_del}) or_return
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
		head_lo := item_ls
		for head_lo > bound {
			prev_ls := edit.line_start(cx.src, head_lo - 1)
			if prev_ls < bound {
				break
			}
			if pq := edit.skip_hws(cx.src, prev_ls, head_lo); pq < head_lo && cx.src[pq] == '#' {
				head_lo = prev_ls
			} else {
				break
			}
		}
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
spell_toml_inline_inserts :: proc(cx: ^Section_Cx, d: ^edit.Container_Delta, is_obj: bool, ins_count: int) -> (ins_texts: [][]u8, err: edit.Error) {
	if ins_count == 0 {
		return nil, nil
	}
	ins_texts = make([][]u8, ins_count, cx.allocator) or_return
	defer if err != nil {
		delete(ins_texts, cx.allocator)
	}
	for i in 0 ..< ins_count {
		b := make([dynamic]u8, 0, 32, cx.allocator) or_return
		vh: edit.Handle
		if is_obj {
			toml_spell_key(d.inserted_members[i].key, &b) or_return
			append(&b, " = ") or_return
			vh = d.inserted_members[i].value
		} else {
			vh = d.inserted_elems[i].value
		}
		spell_toml_val(cx, vh, &b) or_return
		ins_texts[i] = b[:]
	}
	return ins_texts, nil
}

@(private = "file")
make_sep_bytes :: proc(parts: []string, allocator: runtime.Allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	total := 0
	for p in parts {
		total += len(p)
	}
	b := make([]u8, total, allocator) or_return
	w := 0
	for p in parts {
		w += copy(b[w:], p)
	}
	return b, nil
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
		return edit.refuse(.Bad_Handle, "cannot locate inline TOML container span", base_c)
	}

	items := collect_toml_inline_items(cx, base_c, d, is_obj) or_return
	defer delete(items)

	multiline, item_indent, splice_lo, gaps := detect_toml_inline_layout(cx, c_lo, c_hi, is_obj, items[:]) or_return
	defer delete(gaps, cx.allocator)

	for it in items {
		if !it.deleted {
			if ch, _, ed := edit.find_edited_child(cx.ov, it.vn); ed {
				append(stack, Section_Frame{
					h                = ch,
					span_lo          = fr.span_lo,
					span_hi          = fr.span_hi,
					in_inline        = true,
					inline_multiline = multiline,
					inline_is_obj    = is_obj,
				}) or_return
			}
		}
	}

	ins_count := len(d.inserted_members) if is_obj else len(d.inserted_elems)
	ins_texts := spell_toml_inline_inserts(cx, d, is_obj, ins_count) or_return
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
		nl_only = make_sep_bytes({cx.eol}, cx.allocator) or_return
		comma_nl = make_sep_bytes({",", cx.eol}, cx.allocator) or_return
		nl_indent = make_sep_bytes({cx.eol, item_indent}, cx.allocator) or_return
		comma_nl_indent = make_sep_bytes({",", cx.eol, item_indent}, cx.allocator) or_return
		comma_tok = make_sep_bytes({","}, cx.allocator) or_return
	} else {
		inline_sep = make_sep_bytes({", "}, cx.allocator) or_return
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
		item_has_head := k < len(items) && items[k].has_head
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
			if len(it.renamed_to) > 0 && it.key_hi > it.key_lo {
				if it.has_head {
					append(&moves, edit.Move{lo = it.head_lo, hi = it.key_lo}) or_return
				}
				kb := make([dynamic]u8, 0, len(it.renamed_to) + 2, cx.allocator) or_return
				toml_spell_key(it.renamed_to, &kb) or_return
				append(&moves, edit.Move{text = kb[:], written = true}) or_return
				append(&moves, edit.Move{lo = it.key_hi, hi = it.hi}) or_return
			} else {
				append(&moves, edit.Move{lo = it.head_lo if it.has_head else it.lo, hi = it.hi}) or_return
			}
			if multiline {
				next_b := items[k + 1].head_lo if k + 1 < len(items) else c_hi - 1
				q := it.hi
				for q < next_b && (cx.src[q] == ' ' || cx.src[q] == '\t' || cx.src[q] == ',') {
					q += 1
				}
				if q < next_b && cx.src[q] == '#' {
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
			append(&moves, edit.Move{text = ins_texts[k - len(items)], written = true}) or_return
		}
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
		if .At_Line_Start in gs {
			if len(close_indent) > 0 {
				edit.push_move_str(&moves, close_indent, cx.allocator) or_return
			}
		} else {
			edit.push_move_nl_indent(&moves, cx.eol, close_indent, false, cx.allocator) or_return
		}
	}
	edit.push_splice(cx.splices, splice_lo, c_hi - 1, base_node = base_c, moves = moves[:]) or_return
	return nil
}
