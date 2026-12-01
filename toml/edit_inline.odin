package toml

import "base:runtime"
import "core:bytes"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Inline container editing (arrays and `{ ... }` inline tables), section header scanning, and line spelling helpers.

@(private)
section_in_span :: #force_inline proc "contextless" (sec: Toml_Section, lo, hi: u64) -> bool {
	return sec.head_lo >= lo && sec.body_hi <= hi
}

@(private)
path_matches_or_child :: proc "contextless" (sec_path, pref: string) -> bool {
	return sec_path == pref || (len(sec_path) > len(pref) && sec_path[:len(pref)] == pref && sec_path[len(pref)] == '.')
}

@(private)
skip_toml_quoted :: proc "contextless" (src: []u8, start, hi: u64, allow_multiline := false) -> u64 {
	c, p := src[start], start
	if allow_multiline && p + 2 < hi && src[p + 1] == c && src[p + 2] == c {
		p += 3
		for p + 2 < hi {
			if c == '"' && src[p] == '\\' {
				p += 2
				continue
			}
			if src[p] == c && src[p + 1] == c && src[p + 2] == c {
				p += 3
				for p < hi && src[p] == c {
					p += 1
				}
				return p
			}
			p += 1
		}
		return p
	}
	p += 1
	for p < hi && src[p] != '\n' {
		if c == '"' && src[p] == '\\' && p + 1 < hi {
			p += 2
			continue
		}
		if src[p] == c {
			return p + 1
		}
		p += 1
	}
	return p
}

// Zero-alloc fast check for already-normalized bare or dotted-bare header paths (`a`, `a.b.c`).
@(private = "file")
is_normalized_bare_path :: #force_inline proc "contextless" (raw: []u8) -> bool #no_bounds_check {
	n := len(raw)
	if n == 0 || !bare_byte(raw[0]) || !bare_byte(raw[n - 1]) {
		return false
	}
	prev_dot := false
	for i in 1 ..< n {
		b := raw[i]
		if bare_byte(b) {
			prev_dot = false
		} else if b == '.' && !prev_dot {
			prev_dot = true
		} else {
			return false
		}
	}
	return true
}

@(private = "file")
normalize_toml_header_path :: proc(cx: ^Section_Cx, raw: []u8) -> (res: string, owned: bool, err: edit.Error) {
	if is_normalized_bare_path(raw) {
		return string(raw), false, nil
	}
	out := make([dynamic]u8, 0, len(raw) + 4, cx.allocator) or_return
	defer if err != nil {
		delete(out)
	}
	seg := make([dynamic]u8, 0, len(raw), cx.allocator) or_return
	defer delete(seg)
	n := u64(len(raw))
	for i, first := u64(0), true; i < n; {
		i = edit.skip_hws(raw, i, n)
		if i >= n {
			break
		}
		clear(&seg)
		if raw[i] == '\'' {
			i += 1
			for i < n && raw[i] != '\'' {
				append(&seg, raw[i]) or_return
				i += 1
			}
			if i < n {
				i += 1
			}
		} else if raw[i] == '"' {
			i += 1
			for i < n && raw[i] != '"' {
				if raw[i] == '\\' && i + 1 < n {
					i += 1
					switch raw[i] {
					case 'b': append(&seg, '\b') or_return
					case 't': append(&seg, '\t') or_return
					case 'n': append(&seg, '\n') or_return
					case 'f': append(&seg, '\f') or_return
					case 'r': append(&seg, '\r') or_return
					case 'e': append(&seg, 0x1B) or_return
					case 'x', 'u', 'U':
						digits := 2 if raw[i] == 'x' else (4 if raw[i] == 'u' else 8)
						if r, _, ok := hex_run(raw, int(i + 1), digits); ok {
							enc, en := utf8.encode_rune(rune(r))
							append(&seg, ..enc[:en]) or_return
							i += u64(digits)
						}
					case:
						append(&seg, raw[i]) or_return
					}
					i += 1
					continue
				}
				append(&seg, raw[i]) or_return
				i += 1
			}
			if i < n {
				i += 1
			}
		} else {
			start := i
			for i < n && raw[i] != '.' && raw[i] != ' ' && raw[i] != '\t' {
				i += 1
			}
			append(&seg, ..raw[start:i]) or_return
		}
		if !first {
			append(&out, '.') or_return
		}
		first = false
		toml_spell_key(string(seg[:]), &out) or_return
		i = edit.skip_hws(raw, i, n)
		if i < n && raw[i] == '.' {
			i += 1
		}
	}
	return string(out[:]), true, nil
}

@(private)
ensure_toml_sections :: proc(cx: ^Section_Cx) -> edit.Error {
	if cx.sections_ready {
		return nil
	}
	cx.sections = make([dynamic]Toml_Section, 0, 8, cx.allocator) or_return
	scan_toml_sections(cx) or_return
	cx.sections_ready = true
	return nil
}

@(private = "file")
scan_toml_sections :: proc(cx: ^Section_Cx) -> edit.Error {
	src, n, in_bracket := cx.src, u64(len(cx.src)), 0
	for p := u64(0); p < n; {
		ls := p
		if q := edit.skip_hws(src, ls, n); in_bracket == 0 && q < n && src[q] == '[' {
			is_arr := q + 1 < n && src[q + 1] == '['
			start := q + (2 if is_arr else 1)
			r := start
			for r < n && src[r] != '\n' && src[r] != '\r' && src[r] != ']' {
				r = skip_toml_quoted(src, r, n) if (src[r] == '"' || src[r] == '\'') else r + 1
			}
			norm, norm_owned := normalize_toml_header_path(cx, src[start:r]) or_return
			head_lo := ls
			for head_lo > 0 {
				prev_ls := edit.line_start(src, head_lo - 1)
				if pq := edit.skip_hws(src, prev_ls, head_lo); pq < head_lo && src[pq] == '#' {
					head_lo = prev_ls
				} else {
					break
				}
			}
			if len(cx.sections) > 0 {
				cx.sections[len(cx.sections) - 1].body_hi = head_lo
			}
			nl := edit.next_line(src, r)
			if _, aerr := append(&cx.sections, Toml_Section{ls, start, r, nl, n, head_lo, norm, is_arr}); aerr != nil {
				if norm_owned {
					delete(norm, cx.allocator)
				}
				return aerr
			}
			p = nl
			continue
		}
		for p < n && src[p] != '\n' {
			c := src[p]
			if c == '#' {
				for p < n && src[p] != '\n' {
					p += 1
				}
				break
			}
			if c == '"' || c == '\'' {
				p = skip_toml_quoted(src, p, n, allow_multiline = true)
				continue
			}
			if c == '[' || c == '{' {
				in_bracket += 1
			} else if (c == ']' || c == '}') && in_bracket > 0 {
				in_bracket -= 1
			}
			p += 1
		}
		if p < n && src[p] == '\n' {
			p += 1
		}
	}
	return nil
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

// Detects multiline layout from structural gaps outside item spans (so multiline strings inside
// single-line `{ a = """\nhi\n""", b = 2 }` stay single-line) and attaches leading `#` comment lines.
@(private = "file")
detect_toml_inline_layout :: proc(cx: ^Section_Cx, c_lo, c_hi: u64, is_obj: bool, items: []Toml_Inline_Item) -> (multiline: bool, item_indent: string, splice_lo, foot_lo, foot_hi: u64) {
	splice_lo = c_lo + 1
	if len(items) == 0 || (is_obj && cx.spec != .Toml_1_1) {
		return false, "", splice_lo, 0, 0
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
		return false, "", splice_lo, 0, 0
	}
	if len(item_indent) == 0 {
		item_indent = edit.line_indent(cx.src, items[0].lo) if edit.first_on_line(cx.src, items[0].lo) else edit.line_indent(cx.src, c_hi - 1)
	}
	// Preserve any inline `#` comment sitting on the opening `[` / `{` line.
	q := edit.skip_hws(cx.src, splice_lo, c_hi - 1)
	if q < c_hi - 1 && cx.src[q] == '#' {
		for q < c_hi - 1 && cx.src[q] != '\n' && cx.src[q] != '\r' {
			q += 1
		}
		splice_lo = q
	}
	// Attach preceding `#` comment lines to each item that starts its own line.
	open_next := edit.next_line(cx.src, c_lo)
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
	// Preserve trailing `#` foot comment lines between the last item and the closing `]` / `}`.
	after_last := edit.next_line(cx.src, items[len(items) - 1].hi)
	close_ls := edit.line_start(cx.src, c_hi - 1)
	if after_last < close_ls {
		p := after_last
		for p < close_ls {
			nl := edit.next_line(cx.src, p)
			if pq := edit.skip_hws(cx.src, p, nl); pq < nl && cx.src[pq] == '#' {
				if foot_hi == 0 {
					foot_lo = p
				}
				foot_hi = min(nl, close_ls)
			}
			if nl <= p {
				break
			}
			p = nl
		}
	}
	return true, item_indent, splice_lo, foot_lo, foot_hi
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

	multiline, item_indent, splice_lo, foot_lo, foot_hi := detect_toml_inline_layout(cx, c_lo, c_hi, is_obj, items[:])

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

	// Hoist constant separator slices out of the item loop (all live in `cx.allocator` scratch arena).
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

	moves := make([dynamic]edit.Move, 0, len(order) * 4 + 4, cx.allocator) or_return
	if is_obj && len(order) > 0 && !multiline {
		edit.push_move_str(&moves, " ", cx.allocator) or_return
	}
	prev_had_comma := false
	for k, pos in order {
		item_has_head := k < len(items) && items[k].has_head
		if pos > 0 {
			if multiline {
				if item_has_head {
					append(&moves, edit.Move{text = nl_only if prev_had_comma else comma_nl, written = true}) or_return
				} else {
					append(&moves, edit.Move{text = nl_indent if prev_had_comma else comma_nl_indent, written = true}) or_return
				}
			} else {
				append(&moves, edit.Move{text = inline_sep, written = true}) or_return
			}
		} else if multiline {
			append(&moves, edit.Move{text = nl_only if item_has_head else nl_indent, written = true}) or_return
		}
		prev_had_comma = false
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
						prev_had_comma = true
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
	if is_obj && len(order) > 0 && !multiline {
		edit.push_move_str(&moves, " ", cx.allocator) or_return
	} else if multiline && (len(order) > 0 || foot_hi > foot_lo) {
		if foot_hi > foot_lo {
			append(&moves, edit.Move{text = nl_only, written = true}) or_return
			append(&moves, edit.Move{lo = foot_lo, hi = foot_hi}) or_return
			close_indent := edit.line_indent(cx.src, c_hi - 1)
			if len(close_indent) > 0 {
				edit.push_move_str(&moves, close_indent, cx.allocator) or_return
			}
		} else {
			edit.push_move_nl_indent(&moves, cx.eol, edit.line_indent(cx.src, c_hi - 1), false, cx.allocator) or_return
		}
	}
	edit.push_splice(cx.splices, splice_lo, c_hi - 1, base_node = base_c, moves = moves[:]) or_return
	return nil
}

@(private)
append_toml_line_splice :: proc(cx: ^Section_Cx, pos: u64, txt: []u8, base_node: tape.Node_Index) -> edit.Error {
	out_txt := txt
	if pos > 0 && pos <= u64(len(cx.src)) && cx.src[pos - 1] != '\n' {
		prefixed := make([dynamic]u8, 0, len(cx.eol) + len(txt), cx.allocator) or_return
		append(&prefixed, cx.eol) or_return
		append(&prefixed, ..txt) or_return
		delete(txt, cx.allocator)
		out_txt = prefixed[:]
	}
	edit.push_splice(cx.splices, pos, pos, out_txt, base_node, full_rewalk = true) or_return
	return nil
}

@(private)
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
spell_toml_member_line :: proc(cx: ^Section_Cx, key: string, val_h: edit.Handle, out_path_pref, dot_pref: string) -> (out: []u8, err: edit.Error) {
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	defer if err != nil {
		delete(b)
	}
	vn, vok := edit.get_node(cx.ov, val_h)
	if edit.node_kind(cx.ov, val_h) == .Object && len(dot_pref) == 0 {
		append(&b, cx.eol) or_return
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
	if len(dot_pref) > 0 {
		append(&b, dot_pref) or_return
		append(&b, '.') or_return
	}
	toml_spell_key(key, &b) or_return
	append(&b, " = ") or_return
	spell_toml_val(cx, val_h, &b) or_return
	if vok {
		emit_inserted_inline_comments(cx, vn, &b) or_return
	}
	append(&b, cx.eol) or_return
	return b[:], nil
}
