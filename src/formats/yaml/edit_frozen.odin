package yaml

import "core:bytes"
import "core:container/handle_map"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// YAML edit frozen-node detection, container item indexing, and line/indent/comment layout helpers.

@(private)
yaml_style_spec :: proc "contextless" (cx: ^Cx) -> edit.Style_Spec {
	return {
		syntax          = {.Hash_Comments, .Quote_Styles, .Align_Colon, .Value_Splice},
		yaml_rules      = true,
		indent_override = cx.opts.indent,
	}
}

@(private)
yaml_probe_style :: proc(cx: ^Cx, c: u32, items_empty: bool) -> edit.Sibling_Style {
	probe_c := tape.Node_Index(c)
	probe_lo, probe_hi := cx.hi[c], cx.hi[c]
	if items_empty && cx.parent[c] != u32(tape.NO_NODE) {
		probe_c = tape.Node_Index(cx.parent[c])
		probe_lo, probe_hi = cx.lo[c], cx.hi[c]
	}
	return edit.probe_sibling_style(cx.doc, yaml_style_spec(cx), probe_c, nil, nil, probe_lo, probe_hi, cx.a)
}

@(private)
yaml_quote_to_style :: proc "contextless" (q: edit.Quote_Style) -> tape.Style {
	#partial switch q {
	case .Single: return .Single
	case .Double: return .Double
	}
	return .None
}

@(private)
mark_deleted_items :: proc(cx: ^Cx, items: []Item, d: ^edit.Container_Delta, removed: []bool, is_obj: bool) -> edit.Error {
	if is_obj && len(d.deleted_keys) > 0 {
		del_set := make(map[string]struct{}, len(d.deleted_keys), cx.a) or_return
		for dk in d.deleted_keys { if _, merr := map_insert(&del_set, dk, struct{}{}); merr != nil { return merr } }
		for it, idx in items {
			kn := cx.doc.nodes[it.key]
			if kn.kind != .String && kn.kind != .Plain { continue }
			tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
			if tk_tmp.text in del_set { removed[idx] = true }
		}
	} else if !is_obj {
		for di in d.deleted_indices {
			if uint(di) < uint(len(items)) { removed[di] = true }
		}
	}
	return nil
}

@(private)
build_rename_map :: proc(cx: ^Cx, renamed: []edit.Member_Rename) -> (renames: map[string]string, err: edit.Error) {
	renames = make(map[string]string, len(renamed), cx.a) or_return
	for r in renamed {
		if _, merr := map_insert(&renames, r.old_key, r.new_key); merr != nil { return nil, merr }
	}
	return renames, nil
}

@(private)
mark_frozen :: proc(cx: ^Cx) -> edit.Error {
	if !cx.has_alias && len(cx.merge_maps) == 0 && len(cx.merge_aliases) == 0 { return nil }
	doc, nodes := cx.doc, cx.doc.nodes
	cx.frozen = make([]Frozen_Kind, len(nodes), cx.a) or_return

	aliases := make([dynamic]u32, 0, 8, cx.a) or_return
	if cx.has_alias {
		for i := u32(0); i < u32(len(nodes)); i += 1 {
			if .Alias in cx.flags[i] && cx.frozen[i] == .None {
				for j in i + 1 ..< u32(tape.node_after(doc, tape.Node_Index(i))) { cx.frozen[j] = .Aliased }
				append(&aliases, i) or_return
			}
		}
	}
	if len(cx.merge_of) > 0 {
		for i := u32(0); i < u32(len(nodes)); i += 1 {
			if cx.merge_of[i] >= 0 && cx.frozen[i] == .None {
				for j in i ..< u32(tape.node_after(doc, tape.Node_Index(i))) {
					if cx.frozen[j] == .None { cx.frozen[j] = .Merged }
				}
			}
		}
	}
	if !cx.has_alias && len(cx.merge_aliases) == 0 { return nil }

	gone := make([]bool, len(nodes), cx.a) or_return
	writes_alias := false
	ov := cx.ov
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for en, _ in handle_map.dynamic_iterate(&it) {
		if !en.has_edits && en.state != .Replaced { continue }
		for fo in en.facts {
			if !fo.deleted && fo.kind == .Alias { writes_alias = true }
		}
		if en.state == .Replaced {
			if en.val.kind == .Raw && bytes.index_byte(transmute([]u8)en.val.text, '*') >= 0 { writes_alias = true }
			if en.base != tape.NO_NODE && uint(en.base) < uint(len(nodes)) && nodes[en.base].role == .Value { gone[en.base] = true }
		} else if en.state == .Container_Delta && en.base != tape.NO_NODE && en.delta != nil {
			bc := u32(en.base)
			items := items_of(cx, bc) or_return
			is_obj := nodes[bc].kind == .Object
			rm := make([]bool, len(items), cx.a) or_return
			mark_deleted_items(cx, items, en.delta, rm, is_obj) or_return
			for item, idx in items {
				if rm[idx] { gone[item.value] = true }
			}
		}
	}

	if writes_alias {
		slice.fill(gone, false)
	} else {
		for i in 1 ..< len(nodes) { gone[i] ||= gone[cx.parent[i]] }
	}
	cx.gone = gone
	cx.writes_alias = writes_alias

	read_anchors := make(map[[2]u64]struct{}, len(aliases) + len(cx.merge_aliases), cx.a) or_return
	for i in aliases {
		if !gone[i] {
			if _, merr := map_insert(&read_anchors, [2]u64{nodes[i].lo, u64(nodes[i].kind)}, struct{}{}); merr != nil { return merr }
		}
	}
	for ma in cx.merge_aliases {
		owner_gone := ma.owner_node != u32(tape.NO_NODE) && gone[ma.owner_node]
		if !owner_gone {
			if _, merr := map_insert(&read_anchors, [2]u64{ma.anchor_lo, u64(ma.anchor_kind)}, struct{}{}); merr != nil { return merr }
		}
	}
	if len(read_anchors) == 0 { return nil }
	for i := u32(0); i < u32(len(nodes)); i += 1 {
		if .Alias not_in cx.flags[i] && .Merged_Member not_in cx.flags[i] && cx.frozen[i] != .Aliased && ([2]u64{nodes[i].lo, u64(nodes[i].kind)} in read_anchors) {
			cx.flags[i] += {.Live_Anchor}
			for j in i ..< u32(tape.node_after(doc, tape.Node_Index(i))) {
				if cx.frozen[j] == .None || cx.frozen[j] == .Merged { cx.frozen[j] = .Anchored }
			}
		}
	}
	return nil
}

@(private)
items_of :: proc(cx: ^Cx, c: u32) -> (out: []Item, err: edit.Error) {
	if cached, ok := cx.items[c]; ok { return cached, nil }
	nodes := cx.doc.nodes
	list := make([dynamic]Item, 0, 8, cx.a) or_return
	end := u32(tape.node_after(cx.doc, tape.Node_Index(c)))
	for j := c + 1; j < end; {
		it := Item{key = u32(tape.NO_NODE), value = j}
		if nodes[c].kind == .Object {
			it.key, it.value = j, j + 1
			it.start = key_start(cx.doc, cx.src, j, cx.lo[j] if .Alias in cx.flags[j] else min(cx.lo[j], nodes[j].lo))
		} else if .Bracket in cx.flags[c] {
			it.start = props_lo(cx.doc, j, cx.lo[j])
		} else {
			it.start = cx.lo[c] if len(list) == 0 else dash_after(cx.src, list[len(list) - 1].end)
		}
		it.end = cx.hi[it.value]
		append(&list, it) or_return
		j = u32(tape.node_after(cx.doc, tape.Node_Index(it.value)))
	}
	if _, merr := map_insert(&cx.items, c, list[:]); merr != nil { return nil, merr }
	return list[:], nil
}

@(private = "file")
dash_after :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	for i := p; i < u64(len(src)); {
		switch src[i] {
		case ' ', '\t', '\r', '\n': i += 1
		case '#':                   i = content_end(src, i)
		case:                       return i
		}
	}
	return u64(len(src))
}

@(private)
cut_line_or_inline :: proc(cx: ^Cx, node: tape.Node_Index, lo, hi: u64) -> edit.Error {
	if yaml_first_on_line(cx.src, lo) { edit.push_splice(cx.splices, yaml_line_start(cx.src, lo), edit.next_line(cx.src, hi), nil, node) or_return; return nil }
	edit.push_splice(cx.splices, edit.trim_left_hws(cx.src, lo), hi, nil, node) or_return; return nil
}

@(private)
colon_after :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := p
	for i < u64(len(src)) && (src[i] == ' ' || src[i] == '\t') { i += 1 }
	for j := i; j < u64(len(src)); {
		switch src[j] {
		case ' ', '\t', '\r', '\n': j += 1
		case '#':                   j = content_end(src, j)
		case ':':                   return j
		case:                       return i
		}
	}
	return i
}

@(private)
member_text :: proc(cx: ^Cx, key: string, raw_val: []u8, is_obj: bool, col: int) -> (out: []u8, err: edit.Error) {
	t := trim_break(raw_val)
	sh := shape_text(cx, t)
	b := make([dynamic]u8, 0, len(key) + len(t) + 16, cx.a) or_return
	if !is_obj {
		append(&b, "- ") or_return
		put_lines(cx, &b, t, col + 2 if sh.form == .Block else col) or_return
		return b[:], nil
	}
	k := spell_key(key, false, cx.a) or_return
	append(&b, ..k) or_return
	if sh.form != .Block {
		append(&b, ": ") or_return
		put_lines(cx, &b, t, col) or_return
		return b[:], nil
	}
	learn_layout(cx)
	bcol := col + (cx.seq_off if sh.seq else cx.step)
	body := t
	if sh.head > 0 {
		append(&b, ": ") or_return; append(&b, ..t[:sh.head]) or_return
		body = t[bytes.index_byte(t, '\n') + 1:]
	} else {
		append(&b, ':') or_return
	}
	append_eol_indent(cx, &b, bcol) or_return
	put_lines(cx, &b, body, bcol) or_return
	return b[:], nil
}

@(private)
slot_at :: proc(cx: ^Cx, items: []Item, j: int, compact: bool) -> u64 {
	if j == 0 { return items[0].start if compact else yaml_line_start(cx.src, head_of(cx, items, 0)) }
	if j < len(items) { return yaml_line_start(cx.src, head_of(cx, items, j)) }
	return member_end(cx, items[len(items) - 1], column_of(cx.src, items[0].start))
}

@(private = "file")
has_blank_gap :: proc "contextless" (src: []u8, a, b: u64) -> bool #no_bounds_check {
	breaks := 0
	for i := a; i < b; i += 1 {
		if src[i] == '\n' || src[i] == '\r' {
			if src[i] == '\r' && i + 1 < b && src[i + 1] == '\n' { continue }
			breaks += 1
			if breaks > 1 { return true }
		}
	}
	return false
}

@(private)
head_of :: proc "contextless" (cx: ^Cx, items: []Item, j: int) -> u64 #no_bounds_check {
	src, nodes := cx.src, cx.doc.nodes
	h := items[j].start
	after := items[j - 1].end if j > 0 else 0
	cur := items[j].value
	for {
		facts := tape.facts_of(cx.doc, tape.Node_Index(cur))
		#reverse for f in facts {
			if f.kind != .Comment || f.lo >= h || f.lo < after || !yaml_first_on_line(src, f.lo) { continue }
			if has_blank_gap(src, f.lo + u64(f.n), h) { break }
			h = f.lo
		}
		if !is_block(cx, cur) { break }
		nd := nodes[cur]
		if nd.kind == .Object && nd.n > 2 {
			cur += 2
		} else if nd.kind == .Array && nd.n > 1 {
			cur += 1
		} else {
			break
		}
	}
	return h
}

@(private)
trailing_comment_block_end :: proc "contextless" (src: []u8, start_hi: u64, min_col: int, allow_after_blank: bool) -> (next_q, last_end: u64) #no_bounds_check {
	last_end = start_hi
	q := start_hi
	if !(q > 0 && (src[q - 1] == '\n' || src[q - 1] == '\r')) { q = edit.next_line(src, q) }
	for q < u64(len(src)) {
		r := q
		for r < u64(len(src)) && blank_line(src, r) { r = edit.next_line(src, r) }
		if r >= u64(len(src)) { break }
		i := r
		for i < u64(len(src)) && (src[i] == ' ' || src[i] == '\t') { i += 1 }
		if i >= u64(len(src)) || src[i] != '#' || int(i - r) < min_col || (r > q && !allow_after_blank) { break }
		last_end = content_end(src, r)
		q = edit.next_line(src, r)
	}
	return q, last_end
}

@(private)
member_end :: proc "contextless" (cx: ^Cx, it: Item, col: int) -> u64 #no_bounds_check {
	q, _ := trailing_comment_block_end(cx.src, it.end, col + 1, is_block(cx, it.value))
	return q
}

@(private)
blank_line :: proc "contextless" (src: []u8, ls: u64) -> bool #no_bounds_check {
	for i := ls; i < u64(len(src)); i += 1 {
		if src[i] == '\n' || src[i] == '\r' { return true }
		if src[i] != ' ' && src[i] != '\t' { return false }
	}
	return true
}

@(private)
member_start :: proc(cx: ^Cx, v: u32) -> (start: u64, err: edit.Error) {
	p := cx.parent[v]
	if p == u32(tape.NO_NODE) { return props_lo(cx.doc, v, cx.lo[v]), nil }
	items := items_of(cx, p) or_return
	lo, hi := 0, len(items)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if items[mid].value == v { return items[mid].start, nil }
		if items[mid].value < v { lo = mid + 1 } else { hi = mid }
	}
	return cx.lo[v], nil
}

@(private)
yaml_append_comments :: proc(cx: ^Cx, b: ^[dynamic]u8, lines: []string, padded: bool, col: int, ended, indent_first: bool) -> edit.Error {
	sp_buf: [64]u8 = ' '
	ind: []u8
	if col > 0 {
		if col <= len(sp_buf) {
			ind = sp_buf[:col]
		} else {
			ind = make([]u8, col, cx.a) or_return
			slice.fill(ind, ' ')
		}
	}
	edit.append_comment_lines(b, lines, padded, "#", ind, cx.eol, ended = ended, indent_first = indent_first, pad_trim_space = true) or_return; return nil
}

@(private)
basis_of :: proc(cx: ^Cx, v: u32) -> int {
	if is_block(cx, v) { return column_of(cx.src, cx.lo[v]) }
	p := cx.parent[v]
	return 0 if p == u32(tape.NO_NODE) || (.Flow in cx.flags[p]) else column_of(cx.src, cx.lo[p])
}

@(private)
learn_layout :: proc(cx: ^Cx) {
	if cx.learnt { return }
	cx.learnt = true
	step, seq := -1, -1
	nodes := cx.doc.nodes
	for i in 1 ..< len(nodes) {
		p := cx.parent[i]
		if p == u32(tape.NO_NODE) || nodes[p].kind != .Object || nodes[i].role != .Value || !is_block(cx, u32(i)) || !is_block(cx, p) { continue }
		off := column_of(cx.src, cx.lo[i]) - column_of(cx.src, cx.lo[i - 1])
		if nodes[i].kind == .Object && step < 0 && off > 0 { step = off } else if nodes[i].kind == .Array && seq < 0 && off >= 0 { seq = off }
		if step >= 0 && seq >= 0 { break }
	}
	cx.step = step if step > 0 else 2
	cx.seq_off = seq if seq >= 0 else cx.step
}

@(private)
yaml_line_start :: #force_inline proc "contextless" (src: []u8, p: u64) -> u64 {
	ls := edit.line_start(src, p)
	if ls == 0 {
		if bom := u64(spell.bom_length(src)); p >= bom { return bom }
	}
	return ls
}

@(private)
yaml_first_on_line :: #force_inline proc "contextless" (src: []u8, p: u64) -> bool {
	return edit.skip_hws(src, yaml_line_start(src, p), p) == p
}

@(private)
yaml_line_indent :: #force_inline proc "contextless" (src: []u8, p: u64) -> string {
	ls := yaml_line_start(src, p)
	return string(src[ls:edit.skip_hws(src, ls, u64(len(src)))])
}

@(private)
indent_end :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	ls := yaml_line_start(src, p)
	if i := bytes.index_byte(src[ls:p], '\t'); i >= 0 { return ls + u64(i) }
	return p
}

@(private)
content_end :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := p
	for i < u64(len(src)) && src[i] != '\n' && src[i] != '\r' { i += 1 }
	return i
}

@(private)
column_of :: #force_inline proc "contextless" (src: []u8, p: u64) -> int { return int(p - yaml_line_start(src, p)) }

@(private)
rest_is_blank :: proc "contextless" (src: []u8, p: u64) -> bool #no_bounds_check {
	for i := p; i < u64(len(src)) && src[i] != '\n' && src[i] != '\r'; i += 1 {
		if src[i] == '#' { return true }
		if src[i] != ' ' && src[i] != '\t' { return false }
	}
	return true
}

@(private = "file", rodata)
SPACES_64 := "                                                                "

@(private)
put_spaces_to :: proc(b: ^[dynamic]u8, n: int) -> edit.Error {
	left := n
	for left > len(SPACES_64) {
		append(b, SPACES_64) or_return
		left -= len(SPACES_64)
	}
	if left > 0 { append(b, SPACES_64[:left]) or_return }
	return nil
}

@(private)
append_eol_indent :: proc(cx: ^Cx, b: ^[dynamic]u8, col: int) -> edit.Error {
	append(b, cx.eol) or_return
	return put_spaces_to(b, col)
}

@(private)
put_lines :: proc(cx: ^Cx, b: ^[dynamic]u8, text: []u8, n: int) -> edit.Error {
	ls := 0
	for {
		nl := bytes.index_byte(text[ls:], '\n')
		line := text[ls:] if nl < 0 else text[ls:ls + nl]
		if len(line) > 0 && line[len(line) - 1] == '\r' { line = line[:len(line) - 1] }
		if ls > 0 && len(line) > 0 { put_spaces_to(b, n) or_return }
		append(b, ..line) or_return
		if nl < 0 { return nil }
		append(b, cx.eol) or_return
		ls += nl + 1
	}
}
