package html

import "base:runtime"
import "core:container/handle_map"
import "core:slice"
import "core:strings"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// HTML5 edit element-span locators, read-on tail detection, and two-pass trimming/excision.

@(private = "file")
leaf_element_of :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> (e: markup.Element) {
	src := doc.src
	k, n := doc.nodes[v - 1], doc.nodes[v]
	if k.n == 0 {
		e.lo, e.name, e.open = k.lo, k.lo, k.lo
	} else {
		e.lo, e.name = k.lo - 1, k.lo + u64(k.n)
		e.open = html_tag_end(src, e.lo)
	}
	c := max(e.open, n.lo + u64(n.n))
	if n.kind == .Plain && n.spelling & TEXT_PIECES != 0 { c = max(e.open, min(c, text_before_read_on(doc, n.lo))) }
	for f in tape.facts_of(doc, v) {
		if (f.kind == .Comment || f.kind == .Instruction) && f.lo >= e.open { c = max(c, f.lo + u64(f.n)) }
	}
	e.close, e.hi = c, c
	if k.n > 0 && end_tag_matches_key(doc, k, c) {
		e.hi, e.end_tag = html_tag_end(src, c), true
	} else if k.n > 0 && key_namespace(k) != .Html && c == e.open && e.open >= 2 && src[e.open - 2] == '/' {
		e.open, e.close, e.empty = e.open - 2, e.open - 2, true
	}
	return
}

@(private)
html_element_of :: proc "contextless" (doc: ^tape.Document, v_in: tape.Node_Index) -> (e: markup.Element) {
	src, v := doc.src, v_in
	if v == tape.ROOT {
		if doc.format == as(.Fragment) { e.close, e.hi = u64(len(src)), u64(len(src)); return }
		if len(doc.nodes) <= 2 { return {} }
		v = tape.ROOT + 2
	}
	k, n := doc.nodes[v - 1], doc.nodes[v]
	if n.kind != .Object { return leaf_element_of(doc, v) }
	if k.n == 0 {
		e.lo, e.name, e.open = k.lo, k.lo, k.lo
	} else {
		e.lo, e.name = k.lo - 1, k.lo + u64(k.n)
		e.open = html_tag_end(src, e.lo)
	}
	e.hi, _ = close_end(doc, v)
	e.close = e.hi
	last := tape.NO_NODE
	for ck, end := v + 1, tape.node_after(doc, v); ck < end; {
		cv := tape.node_after(doc, ck)
		last, ck = cv, tape.node_after(doc, cv)
	}
	after := e.open
	if last != tape.NO_NODE {
		if doc.nodes[last].kind == .Object {
			after, _ = close_end(doc, last)
		} else if tape.is_text_key(doc.nodes[last - 1]) {
			ln := doc.nodes[last]
			after = ln.lo + u64(ln.n)
			if ln.kind == .Plain && ln.spelling & TEXT_PIECES != 0 { after = min(after, text_before_read_on(doc, ln.lo)) }
		} else {
			after = leaf_element_of(doc, last).hi
		}
	}
	for lt := e.hi; lt > after; lt -= 1 {
		if src[lt - 1] == '<' {
			if end_tag_matches_key(doc, k, lt - 1) && html_tag_end(src, lt - 1) == e.hi { e.close, e.end_tag = lt - 1, true }
			break
		}
	}
	return
}

@(private = "file")
text_before_read_on :: proc "contextless" (doc: ^tape.Document, lo: u64) -> u64 {
	if doc.ext == nil { return lo }
	he, entry, ok := find_text_entry(&doc.ext.format, lo)
	if !ok || entry.count == 0 { return lo }
	k := entry.count - 1
	for k > 0 {
		cur, prev := he.pieces[entry.first + k], he.pieces[entry.first + k - 1]
		if cur.lo <= prev.lo + u64(prev.n) { break }
		all_ws := true
		if cur.lo + u64(cur.n) <= u64(len(doc.src)) {
			for c in doc.src[cur.lo:][:cur.n] { if !is_space(c) { all_ws = false; break } }
		}
		if !all_ws { return cur.lo + u64(cur.n) }
		k -= 1
	}
	last := he.pieces[entry.first + k]
	return last.lo + u64(last.n)
}

@(private = "file")
html_tag_end :: proc "contextless" (src: []u8, lo: u64) -> u64 {
	quote: u8
	for i := lo + 1; i < u64(len(src)); i += 1 {
		c := src[i]
		if quote != 0 { if c == quote { quote = 0 }; continue }
		if c == '"' || c == '\'' { quote = c } else if c == '>' { return i + 1 }
	}
	return u64(len(src))
}

@(private = "file")
end_tag_at :: proc "contextless" (src: []u8, at: u64, name: string) -> bool {
	lo, hi := at + 2, at + 2 + u64(len(name))
	if hi >= u64(len(src)) || src[at] != '<' || src[at + 1] != '/' || !fold_name_equal(src[lo:hi], name) { return false }
	return is_space(src[hi]) || src[hi] == '/' || src[hi] == '>'
}

@(private = "file")
end_tag_matches_key :: proc "contextless" (doc: ^tape.Document, k: tape.Token, at: u64) -> bool {
	src := doc.src
	if at + 2 >= u64(len(src)) || src[at] != '<' || src[at + 1] != '/' { return false }
	if fx := table_key_text(src, k); len(fx) > 0 { return end_tag_at(src, at, fx) }
	if k.n == 0 { return false }
	if k.spelling & tape.SPELLING_DECODE == 0 && .Held not_in doc.flags { return end_tag_at(src, at, string(src[k.lo:][:k.n])) }
	buf: [256]u8 = ---
	if s, ok := tape.node_text(doc, k, buf[:]); ok { return end_tag_at(src, at, s) }
	if .Held not_in doc.flags && k.lo + u64(k.n) <= u64(len(src)) {
		sp, lax, pos := src[k.lo:][:k.n], k.spelling & tape.SPELLING_LAX != 0, at + 2
		for c in sp {
			if lax && c == 0 {
				if pos + 3 > u64(len(src)) || src[pos] != 0xEF || src[pos + 1] != 0xBF || src[pos + 2] != 0xBD { return false }
				pos += 3
				continue
			}
			if pos >= u64(len(src)) { return false }
			sc := src[pos]
			if (c | 0x20 if c - 'A' < 26 else c) != (sc | 0x20 if sc - 'A' < 26 else sc) { return false }
			pos += 1
		}
		return pos < u64(len(src)) && (is_space(src[pos]) || src[pos] == '/' || src[pos] == '>')
	}
	return false
}

// ---------- Read-on detection and two-pass trimming / excision ----------

@(private)
Read_On_Edit :: struct {
	node:       ^edit.Edit_Node,
	tail:       []edit.Byte_Range,
	joined:     int,
	trimmed:    string,
	can_trim:   bool,
	old_val:    edit.Edit_Value,
	old_inline: bool,
	old_buf:    [16]u8,
}

@(private)
collect_read_ons :: proc(ov: ^Overlay, allocator: runtime.Allocator) -> (out: [dynamic]Read_On_Edit, err: Edit_Error) {
	out = make([dynamic]Read_On_Edit, 0, 2, allocator) or_return
	doc := ov.base
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	ebuf: [128]u8 = ---
	for n in edit.dynamic_iter_next(&it) {
		if !n.has_edits || n.state != .Replaced || n.base == tape.NO_NODE || n.base == tape.ROOT || tape.is_text_key(doc.nodes[n.base - 1]) { continue }
		el := html_element_of(doc, n.base)
		ename, ename_owned := key_name_temp(doc, n.base - 1, ebuf[:], allocator)
		is_void := key_namespace(doc.nodes[n.base - 1]) == .Html && is_void_ci(ename)
		skip := (el.end_tag && ename != "body") || el.empty || is_void || el.close >= u64(len(doc.src))
		if ename_owned { delete(ename, allocator) }
		if skip { continue }
		if err := edit.ensure_parents(ov); err != nil { destroy_read_ons(&out, allocator); return {}, err }
		tail, terr := text_past(doc, ov.parents, n.base, el.close, allocator)
		if terr != nil { destroy_read_ons(&out, allocator); return {}, terr }
		if len(tail) == 0 { delete(tail); continue }
		joined := 0
		for sp in tail { joined += int(sp.hi - sp.lo) }
		ro := Read_On_Edit{node = n, tail = tail[:], joined = joined}
		if n.val.kind != .Raw && n.val.kind < .Array {
			buf: [64]u8 = ---
			txt := scalar_edit_val_str(&n.val, buf[:])
			if len(txt) >= joined && ends_with_byte_ranges(txt, doc.src, tail[:]) {
				cloned, cerr := strings.clone(txt[:len(txt) - joined], allocator)
				if cerr != nil { delete(ro.tail, allocator); destroy_read_ons(&out, allocator); return {}, cerr }
				ro.can_trim = true
				ro.trimmed = cloned
			}
		}
		if _, aerr := append(&out, ro); aerr != nil {
			delete(ro.tail, allocator); delete(ro.trimmed, allocator)
			destroy_read_ons(&out, allocator)
			return {}, aerr
		}
	}
	return out, nil
}

@(private)
destroy_read_ons :: proc(items: ^[dynamic]Read_On_Edit, allocator: runtime.Allocator) {
	for &ro in items { delete(ro.tail, allocator); delete(ro.trimmed, allocator) }
	delete(items^)
}

@(private)
apply_keep_trim :: proc(items: []Read_On_Edit) -> (kept: bool) {
	for &ro in items {
		if !ro.can_trim { continue }
		n := ro.node
		ro.old_val, ro.old_inline, ro.old_buf = n.val, n.val_inline, n.inline_buf
		n.val, n.val_inline = edit.val_string(ro.trimmed), false
		kept = true
	}
	return
}

@(private)
restore_keep_trim :: proc(items: []Read_On_Edit) {
	for &ro in items {
		if !ro.can_trim { continue }
		ro.node.val, ro.node.val_inline, ro.node.inline_buf = ro.old_val, ro.old_inline, ro.old_buf
	}
}

@(private = "file")
ends_with_byte_ranges :: proc(text: string, src: []u8, spans: []edit.Byte_Range) -> bool {
	at := len(text)
	#reverse for sp in spans {
		n := int(sp.hi - sp.lo)
		if at < n || string(src[sp.lo:sp.hi]) != text[at - n:at] { return false }
		at -= n
	}
	return true
}

@(private = "file")
text_past :: proc(doc: ^tape.Document, parents: []tape.Node_Index, v: tape.Node_Index, close: u64, allocator: runtime.Allocator) -> (res: [dynamic]edit.Byte_Range, err: runtime.Allocator_Error) {
	Past :: struct { src: []u8, name: string, closes: [dynamic]u64, texts: [dynamic]edit.Byte_Range, allocator: runtime.Allocator, ctx: runtime.Context, oom: bool }
	on :: proc "contextless" (p: ^Past, t: ^Html_Token) -> Token_Action {
		context = p.ctx
		context.allocator = p.allocator
		#partial switch t.kind {
		case .Text:
			if _, err := append(&p.texts, edit.Byte_Range{lo = t.lo, hi = t.hi}); err != nil { p.oom = true; return .Stop }
		case .Comment, .Error:
		case .End_Tag:
			name := p.src[t.name.lo:][:t.name.n]
			if fold_name_equal(name, "body") || fold_name_equal(name, "html") { return .Next }
			if fold_name_equal(name, p.name) || slice.contains(p.closes[:], t.lo) { return .Stop }
		case: return .Stop
		}
		return .Next
	}
	nbuf: [128]u8 = ---
	name, name_owned := key_name_temp(doc, v - 1, nbuf[:], allocator)
	defer if name_owned { delete(name, allocator) }
	closes := make([dynamic]u64, 0, 8, allocator) or_return
	texts := make([dynamic]edit.Byte_Range, 0, 4, allocator) or_return
	p := Past{src = doc.src, name = name, closes = closes, texts = texts, allocator = allocator, ctx = context}
	defer delete(p.closes)
	if parents != nil {
		for a := parents[v]; a != tape.ROOT && a != tape.NO_NODE; a = parents[a] {
			if doc.nodes[a].kind == .Object {
				if el := html_element_of(doc, a); el.end_tag {
					if _, aerr := append(&p.closes, el.close); aerr != nil {
						delete(p.texts)
						return nil, aerr
					}
				}
			}
		}
	}
	_, _, _ = tokenize(doc.src, &p, on, from = close, allocator = allocator)
	if p.oom {
		delete(p.texts)
		return nil, .Out_Of_Memory
	}
	return p.texts, nil
}

@(private)
apply_read_on_cuts :: proc(res: ^Commit_Result, items: []Read_On_Edit, allocator: runtime.Allocator) -> edit.Error {
	Cut_Span :: struct { src_lo, src_hi, pre_lo, pre_hi: u64, base_node: tape.Node_Index }
	cuts := make([dynamic]Cut_Span, 0, 4, allocator) or_return
	defer delete(cuts)
	for ro in items {
		for sp in ro.tail {
			covered, shift := false, i64(0)
			for sr in res.splices {
				if sp.lo >= sr.src_lo && sp.hi <= sr.src_hi { covered = true; break }
				if sr.src_hi <= sp.lo { shift += i64(sr.dst_hi - sr.dst_lo) - i64(sr.src_hi - sr.src_lo) }
			}
			if covered { continue }
			dst_lo, dst_hi := u64(i64(sp.lo) + shift), u64(i64(sp.hi) + shift)
			if dst_hi <= u64(len(res.bytes)) && dst_lo < dst_hi {
				append(&cuts, Cut_Span{sp.lo, sp.hi, dst_lo, dst_hi, ro.node.base}) or_return
			}
		}
	}
	if len(cuts) == 0 { return nil }
	slice.sort_by(cuts[:], proc(a, b: Cut_Span) -> bool { return a.pre_lo < b.pre_lo if a.pre_lo != b.pre_lo else a.src_lo < b.src_lo })
	merged := make([dynamic]Cut_Span, 0, len(cuts), allocator) or_return
	defer delete(merged)
	for c in cuts {
		if len(merged) == 0 || c.pre_lo > merged[len(merged) - 1].pre_hi {
			append(&merged, c) or_return
		} else {
			prev := &merged[len(merged) - 1]
			has_boundary_sr := false
			if c.pre_lo == prev.pre_hi && c.src_lo > prev.src_hi {
				for sr in res.splices {
					if sr.src_lo >= prev.src_hi && sr.src_hi <= c.src_lo { has_boundary_sr = true; break }
				}
			}
			if has_boundary_sr {
				append(&merged, c) or_return
			} else {
				prev.pre_hi = max(prev.pre_hi, c.pre_hi)
				prev.src_hi = max(prev.src_hi, c.src_hi)
				prev.src_lo = min(prev.src_lo, c.src_lo)
			}
		}
	}
	drop_len := 0
	for c in merged { drop_len += int(c.pre_hi - c.pre_lo) }
	new_bytes, err := runtime.mem_alloc_non_zeroed(len(res.bytes) - drop_len, 1, allocator)
	if err != nil { return err }
	new_splices, serr := make([]edit.Splice_Record, len(res.splices) + len(merged), allocator)
	if serr != nil { delete(new_bytes, allocator); return serr }

	pos, w := u64(0), 0
	for c in merged {
		if c.pre_lo > pos { w += copy(new_bytes[w:], res.bytes[pos:c.pre_lo]) }
		pos = c.pre_hi
	}
	if pos < u64(len(res.bytes)) { copy(new_bytes[w:], res.bytes[pos:]) }

	cut_before := proc "contextless" (merged: []Cut_Span, p, src_p: u64, check_src: bool) -> (acc: u64) {
		for c in merged {
			if c.pre_hi < p || (c.pre_hi == p && (!check_src || c.src_hi <= src_p)) { acc += c.pre_hi - c.pre_lo } else { break }
		}
		return
	}
	for &rw in res.rewritten { rw.lo -= cut_before(merged[:], rw.lo, 0, false); rw.hi -= cut_before(merged[:], rw.hi, 0, false) }
	si := 0
	for sr in res.splices {
		drop := cut_before(merged[:], sr.dst_lo, sr.src_lo, true)
		adj := sr
		adj.dst_lo -= drop; adj.dst_hi -= drop; adj.full_rewalk = true
		new_splices[si] = adj; si += 1
	}
	for c in merged {
		adj_pos := c.pre_lo - cut_before(merged[:], c.pre_lo, c.src_lo, true)
		new_splices[si] = {base_node = c.base_node, src_lo = c.src_lo, src_hi = c.src_hi, dst_lo = adj_pos, dst_hi = adj_pos, full_rewalk = true}
		si += 1
	}
	slice.sort_by(new_splices, proc(a, b: edit.Splice_Record) -> bool {
		if a.src_lo != b.src_lo { return a.src_lo < b.src_lo }
		return a.dst_lo < b.dst_lo if a.dst_lo != b.dst_lo else a.src_hi < b.src_hi
	})
	delete(res.bytes, allocator); delete(res.splices, allocator)
	res.bytes, res.splices = new_bytes, new_splices
	return nil
}

@(private)
collect_children_pairs :: proc(doc: ^tape.Document, c: tape.Node_Index, a: runtime.Allocator) -> (pairs: []Child_Pair, err: runtime.Allocator_Error) {
	if c == tape.NO_NODE || int(c) >= len(doc.nodes) || doc.nodes[c].kind != .Object { return nil, nil }
	out := make([dynamic]Child_Pair, 0, 8, a) or_return
	for k, end := c + 1, tape.node_after(doc, c); k < end; {
		v := tape.node_after(doc, k)
		if _, aerr := append(&out, Child_Pair{k, v}); aerr != nil {
			delete(out)
			return nil, aerr
		}
		k = tape.node_after(doc, v)
	}
	return out[:], nil
}

@(private)
key_name_temp :: proc(doc: ^tape.Document, k: tape.Node_Index, buf: []u8, a: runtime.Allocator) -> (string, bool) {
	t := doc.nodes[k]
	if fx := table_key_text(doc.src, t); len(fx) > 0 { return fx, false }
	if !tape.text_decodes(t) && .Held not_in doc.flags { return string(doc.src[t.lo:][:t.n]), false }
	if res, ok := tape.node_text(doc, k, buf); ok { return res, false }
	return scalar_name_of(doc, k, a), true
}

@(private)
scalar_name_of :: proc(doc: ^tape.Document, k: tape.Node_Index, a: runtime.Allocator) -> string {
	s, owned, st := tape.decode_text(doc, k, nil, a)
	if st == .Ok && len(owned) > 0 && raw_data(s) == raw_data(owned) && len(s) == len(owned) {
		return string(owned)
	}
	out, err := strings.clone(s if st == .Ok else "div", a)
	delete(owned, a)
	return out if err == nil else ""
}

@(private)
same_scalar :: proc(x: ^tape.Document, ia: tape.Node_Index, y: ^tape.Document, ib: tape.Node_Index, sc: runtime.Allocator) -> bool {
	buf_a, buf_b: [dynamic]u8
	buf_a.allocator, buf_b.allocator = sc, sc
	defer { delete(buf_a); delete(buf_b) }
	ok, _ := same_scalar_buf(x, ia, y, ib, &buf_a, &buf_b)
	return ok
}

@(private)
scalar_sc :: proc(doc: ^tape.Document, at: tape.Node_Index, sc: runtime.Allocator) -> string {
	if s, ok := scalar_temp(doc, at); ok { return s }
	s, _, st := tape.decode_text(doc, at, nil, sc)
	return s if st == .Ok else ""
}

@(private)
scalar_tok_sc :: proc(doc: ^tape.Document, tok: tape.Token, sc: runtime.Allocator) -> string {
	s, _, st := tape.decode_text(doc, tok, nil, sc)
	return s if st == .Ok else ""
}

@(private)
count_elem_children :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> (cnt: int) {
	if doc.nodes[v].kind != .Object { return 0 }
	for k, end := v + 1, tape.node_after(doc, v); k < end; {
		val := tape.node_after(doc, k)
		if !tape.is_text_key(doc.nodes[k]) { cnt += 1 }
		k = tape.node_after(doc, val)
	}
	return
}
