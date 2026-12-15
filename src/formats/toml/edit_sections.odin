package toml

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Section header scanning, path normalization, array-of-tables (`[[aot]]`) editing, and member-line spelling.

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
					r, next, spells := escape_at(raw, int(i), int(n))
					if spells {
						enc, en := utf8.encode_rune(r)
						append(&seg, ..enc[:en]) or_return
					}
					i = u64(next)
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
	root_comment_hi := u64(0)
	for f in tape.facts_of(cx.doc, tape.ROOT) {
		if f.kind == .Comment {
			root_comment_hi = max(root_comment_hi, edit.next_line(src, f.lo + u64(f.n)))
		}
	}
	last_content_end := u64(0)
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
			for head_lo > root_comment_hi {
				prev_ls := edit.line_start(src, head_lo - 1)
				if prev_ls < root_comment_hi {
					break
				}
				if pq := edit.skip_hws(src, prev_ls, head_lo); pq < head_lo && src[pq] == '#' {
					head_lo = prev_ls
				} else {
					break
				}
			}
			if len(cx.sections) > 0 {
				prev := &cx.sections[len(cx.sections) - 1]
				floor := edit.next_line(src, last_content_end) if last_content_end > prev.body_lo else prev.body_lo
				prev.body_hi = trim_trailing_fenced_comments(src, max(prev.body_lo, floor), head_lo)
			}
			nl := edit.next_line(src, r)
			if _, aerr := append(&cx.sections, Toml_Section{ls, start, r, nl, n, head_lo, norm, is_arr}); aerr != nil {
				if norm_owned {
					delete(norm, cx.allocator)
				}
				return aerr
			}
			last_content_end = nl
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
				last_content_end = p
				continue
			}
			if c == '[' || c == '{' {
				in_bracket += 1
			} else if (c == ']' || c == '}') && in_bracket > 0 {
				in_bracket -= 1
			}
			p += 1
			if c != ' ' && c != '\t' && c != '\r' {
				last_content_end = p
			}
		}
		if p < n && src[p] == '\n' {
			p += 1
		}
	}
	if len(cx.sections) > 0 {
		last := &cx.sections[len(cx.sections) - 1]
		floor := edit.next_line(src, last_content_end) if last_content_end > last.body_lo else last.body_lo
		last.body_hi = trim_trailing_fenced_comments(src, max(last.body_lo, floor), last.body_hi)
	}
	return nil
}

@(private = "file")
trim_trailing_fenced_comments :: proc "contextless" (src: []u8, floor_lo, end_hi: u64) -> u64 #no_bounds_check {
	p := end_hi
	for p > floor_lo {
		q := toml_trim_blank_tail(src, floor_lo, p)
		c_lo := q
		for c_lo > floor_lo {
			ls := edit.line_start(src, c_lo - 1)
			if ls < floor_lo { break }
			r := edit.skip_hws(src, ls, c_lo)
			if r < c_lo && src[r] == '#' {
				c_lo = ls
			} else {
				break
			}
		}
		if c_lo == q || c_lo <= floor_lo || !toml_ends_with_blank_line(src, floor_lo, c_lo) {
			break
		}
		p = c_lo
	}
	return p
}

// Binary-searches `cx.sections` (sorted by `head_lo`) for the first section with `head_lo >= span_lo`.
@(private)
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

// Trims trailing blank lines inside `[lo, hi)` so insertions land directly after the last
// member of a table instead of after the blank-line gap separating the next `[section]`.
@(private)
toml_trim_blank_tail :: proc "contextless" (src: []u8, lo, hi: u64) -> u64 #no_bounds_check {
	p := hi
	for p > lo {
		ls := edit.line_start(src, p - 1)
		if ls < lo {
			break
		}
		q := ls
		for q < p && (src[q] == ' ' || src[q] == '\t' || src[q] == '\r' || src[q] == '\n') {
			q += 1
		}
		if q < p {
			break
		}
		p = ls
	}
	return p
}

@(private)
toml_ends_with_blank_line :: proc "contextless" (src: []u8, lo, pos: u64) -> bool #no_bounds_check {
	if pos <= lo || src[pos - 1] != '\n' {
		return false
	}
	ls := edit.line_start(src, pos - 1)
	if ls < lo {
		return false
	}
	for q := ls; q < pos; q += 1 {
		if src[q] != ' ' && src[q] != '\t' && src[q] != '\r' && src[q] != '\n' {
			return false
		}
	}
	return true
}

@(private)
toml_preceding_blank_line :: proc "contextless" (src: []u8, lo, floor: u64) -> (new_lo: u64, ok: bool) #no_bounds_check {
	if lo <= floor || src[lo - 1] != '\n' {
		return lo, false
	}
	ls := edit.line_start(src, lo - 1)
	if ls <= floor {
		return lo, false
	}
	for q := ls; q < lo; q += 1 {
		if src[q] != ' ' && src[q] != '\t' && src[q] != '\r' && src[q] != '\n' {
			return lo, false
		}
	}
	return ls, true
}

// Coalesces contiguous deleted section spans and, when the last merged span reaches EOF
// and `trim_tail_blank` is true, consumes a single preceding blank separator line.
@(private)
push_deleted_section_splices :: proc(
	cx: ^Section_Cx,
	spans: [][2]u64,
	floor: u64,
	base_node: tape.Node_Index,
	trim_tail_blank: bool,
) -> edit.Error {
	if len(spans) == 0 {
		return nil
	}
	if len(spans) > 1 {
		base_sort.by(spans, proc(a, b: [2]u64) -> bool { return a[0] < b[0] })
	}
	merged := make([dynamic][2]u64, 0, len(spans), cx.allocator) or_return
	defer delete(merged)
	for sp in spans {
		if len(merged) > 0 && sp[0] <= merged[len(merged) - 1][1] {
			merged[len(merged) - 1][1] = max(merged[len(merged) - 1][1], sp[1])
		} else {
			append(&merged, sp) or_return
		}
	}
	if trim_tail_blank {
		last := &merged[len(merged) - 1]
		if last[1] == u64(len(cx.src)) {
			if trimmed_lo, ok := toml_preceding_blank_line(cx.src, last[0], floor); ok {
				overlaps := false
				for s in cx.splices^ {
					if s.lo < last[0] && s.hi > trimmed_lo {
						overlaps = true
						break
					}
				}
				if !overlaps {
					last[0] = trimmed_lo
				}
			}
		}
	}
	for sp in merged {
		lo, hi := sp[0], sp[1]
		for s in cx.splices^ {
			if len(s.text) == 0 && len(s.moves) == 0 && s.lo < s.hi {
				if lo < s.lo && hi > s.lo {
					hi = s.lo
				} else if lo < s.hi && hi > s.hi {
					lo = s.hi
				}
			}
		}
		if lo < hi {
			edit.push_splice(cx.splices, lo, hi, base_node = base_node, full_rewalk = true) or_return
		}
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

@(private = "file")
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
	if len(del_aots) == 0 || len(fr.leaf_key) == 0 {
		return push_deleted_section_splices(cx, del_aots, fr.span_lo, base_node, true)
	}
	if len(fr.parent_dot_pref) > 0 {
		pos, _ := toml_table_insert_pos_ex(cx, fr.parent_owner_sec, fr.span_lo, fr.span_hi, allow_array = true)
		b := make([dynamic]u8, 0, len(fr.parent_dot_pref) + len(fr.leaf_key) + 8, cx.allocator) or_return
		append(&b, fr.parent_dot_pref) or_return
		append(&b, '.') or_return
		append(&b, fr.leaf_key) or_return
		append(&b, " = []") or_return
		append(&b, cx.eol) or_return
		push_deleted_section_splices(cx, del_aots, fr.span_lo, base_node, true) or_return
		return append_toml_line_splice(cx, pos, b[:], base_node, end_insert = true)
	}
	if len(fr.parent_path) == 0 {
		pos, _ := toml_table_insert_pos_ex(cx, "", fr.span_lo, fr.span_hi)
		b := make([dynamic]u8, 0, len(fr.leaf_key) + 8, cx.allocator) or_return
		append(&b, fr.leaf_key) or_return
		append(&b, " = []") or_return
		append(&b, cx.eol) or_return
		push_deleted_section_splices(cx, del_aots, fr.span_lo, base_node, true) or_return
		return append_toml_line_splice(cx, pos, b[:], base_node, end_insert = true)
	}
	if pos, found := toml_table_insert_pos_ex(cx, fr.parent_path, fr.span_lo, fr.span_hi, allow_array = true); found {
		b := make([dynamic]u8, 0, len(fr.leaf_key) + 8, cx.allocator) or_return
		append(&b, fr.leaf_key) or_return
		append(&b, " = []") or_return
		append(&b, cx.eol) or_return
		push_deleted_section_splices(cx, del_aots, fr.span_lo, base_node, true) or_return
		return append_toml_line_splice(cx, pos, b[:], base_node, end_insert = true)
	}
	if hdr, has_hdr := find_emitted_header(cx, fr.parent_path); has_hdr {
		split_dels := make([dynamic][2]u64, 0, len(del_aots) + 1, cx.allocator) or_return
		defer delete(split_dels)
		for sp in del_aots {
			if sp[0] < hdr.pos && hdr.pos < sp[1] {
				append(&split_dels, [2]u64{sp[0], hdr.pos}) or_return
				append(&split_dels, [2]u64{hdr.pos, sp[1]}) or_return
			} else {
				append(&split_dels, sp) or_return
			}
		}
		b := make([dynamic]u8, 0, len(fr.leaf_key) + 8, cx.allocator) or_return
		append(&b, fr.leaf_key) or_return
		append(&b, " = []") or_return
		append(&b, cx.eol) or_return
		push_deleted_section_splices(cx, split_dels[:], fr.span_lo, base_node, false) or_return
		return append_toml_line_splice(cx, hdr.pos, b[:], hdr.base_node, end_insert = hdr.end_insert)
	}
	pos := del_aots[0][0]
	parent_out := fr.parent_out_path if len(fr.parent_out_path) > 0 else fr.parent_path
	b := make([dynamic]u8, 0, len(parent_out) + len(fr.leaf_key) + 12, cx.allocator) or_return
	append_toml_header(&b, parent_out, false, cx.eol) or_return
	append(&b, fr.leaf_key) or_return
	append(&b, " = []") or_return
	append(&b, cx.eol) or_return
	push_deleted_section_splices(cx, del_aots, fr.span_lo, base_node, false) or_return
	append_toml_line_splice(cx, pos, b[:], base_node, end_insert = false) or_return
	return record_emitted_header(cx, fr.parent_path, pos, base_node, false)
}

@(private)
emit_toml_aot_replace_empty :: proc(cx: ^Section_Cx, base_node: tape.Node_Index, fr: Section_Frame) -> edit.Error {
	ensure_toml_sections(cx) or_return
	aot_items := collect_aot_items(cx, fr.path_pref, fr.span_lo, fr.span_hi, nil) or_return
	defer delete(aot_items)
	if len(aot_items) == 0 {
		return reflow_or_refuse(cx, "replacing a TOML array of tables requires reflow", base_node)
	}
	del_aots := make([dynamic][2]u64, 0, len(aot_items), cx.allocator) or_return
	defer delete(del_aots)
	for it in aot_items {
		append(&del_aots, [2]u64{it.lo, it.hi}) or_return
	}
	return emit_toml_aot_empty(cx, base_node, fr, del_aots[:])
}

@(private)
append_toml_line_splice :: proc(cx: ^Section_Cx, pos: u64, txt: []u8, base_node: tape.Node_Index, end_insert := false) -> edit.Error {
	out_txt := txt
	if pos > 0 && pos <= u64(len(cx.src)) && cx.src[pos - 1] != '\n' {
		prefixed := make([dynamic]u8, 0, len(cx.eol) + len(txt), cx.allocator) or_return
		append(&prefixed, cx.eol) or_return
		append(&prefixed, ..txt) or_return
		delete(txt, cx.allocator)
		out_txt = prefixed[:]
	}
	edit.push_splice(cx.splices, pos, pos, out_txt, base_node, full_rewalk = true, end_insert = end_insert) or_return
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

	del_aots := make([dynamic][2]u64, 0, len(d.deleted_indices), cx.allocator) or_return
	defer delete(del_aots)
	for it in aot_items {
		if it.deleted {
			append(&del_aots, [2]u64{it.lo, it.hi}) or_return
		}
	}
	if len(aot_items) > 0 && len(del_aots) == len(aot_items) && len(d.inserted_elems) == 0 {
		return emit_toml_aot_empty(cx, n.base, fr, del_aots[:])
	}
	push_deleted_section_splices(cx, del_aots[:], fr.span_lo, n.base, len(d.inserted_elems) == 0) or_return
	for ins, i in d.inserted_elems {
		pos := fr.span_hi
		is_tail := true
		if ins.at >= 0 && ins.at < len(aot_items) {
			pos = aot_items[ins.at].lo
			is_tail = false
		} else if len(aot_items) > 0 {
			last := aot_items[len(aot_items) - 1]
			pos = toml_trim_blank_tail(cx.src, last.lo, last.hi)
		}
		txt := ins_texts[i]
		if is_tail && pos > fr.span_lo && !toml_ends_with_blank_line(cx.src, fr.span_lo, pos) {
			pref := make([dynamic]u8, 0, len(cx.eol) + len(txt), cx.allocator) or_return
			append(&pref, cx.eol) or_return
			append(&pref, ..txt) or_return
			delete(txt, cx.allocator)
			txt = pref[:]
		}
		append_toml_line_splice(cx, pos, txt, n.base, end_insert = is_tail) or_return
	}
	return nil
}
