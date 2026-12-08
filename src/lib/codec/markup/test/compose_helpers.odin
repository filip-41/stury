package markup_test

import "base:runtime"
import "core:slice"
import "core:testing"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import mt "stury:testkit/mock_tape"

// Mock Markup (XML / HTML5) format + parser + `markup.Compose_Spec` for `lib/codec/markup` unit tests.

@(rodata)
MOCK_RULES := tape.Rules {
	format = "mock",
	details = {
		{},
		{"bad_syntax", "Bad mock syntax"},
	},
}

docs_semantically_equal :: proc(t: ^testing.T, a, b: ^tape.Document, label: string) {
	testing.expectf(t, len(a.nodes) == len(b.nodes), "%s: node count mismatch: spliced=%d fresh=%d", label, len(a.nodes), len(b.nodes))
	if len(a.nodes) != len(b.nodes) {
		return
	}
	for i in 0 ..< len(a.nodes) {
		na, nb := a.nodes[i], b.nodes[i]
		testing.expectf(t, na.kind == nb.kind && na.role == nb.role && na.lo == nb.lo && na.n == nb.n && na.spelling == nb.spelling,
			"%s: node[%d] mismatch: spliced=%v fresh=%v", label, i, na, nb)
	}
	testing.expectf(t, len(a.facts) == len(b.facts), "%s: fact count mismatch: spliced=%d fresh=%d", label, len(a.facts), len(b.facts))
	for i in 0 ..< min(len(a.facts), len(b.facts)) {
		fa, fb := a.facts[i], b.facts[i]
		testing.expectf(t, fa == fb, "%s: fact[%d] mismatch: spliced=%v fresh=%v", label, i, fa, fb)
	}
	testing.expectf(t, len(a.counts) == len(b.counts), "%s: count len mismatch: spliced=%d fresh=%d", label, len(a.counts), len(b.counts))
	for i in 0 ..< min(len(a.counts), len(b.counts)) {
		testing.expectf(t, a.counts[i] == b.counts[i], "%s: count[%d] mismatch: spliced=%v fresh=%v", label, i, a.counts[i], b.counts[i])
	}
	testing.expectf(t, a.root_close == b.root_close, "%s: root_close mismatch: spliced=%d fresh=%d", label, a.root_close, b.root_close)
}

mm_is_name :: proc "contextless" (name: []u8) -> bool {
	if len(name) == 0 {
		return false
	}
	for b, i in name {
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == ':' || (i > 0 && ((b >= '0' && b <= '9') || b == '-' || b == '.'))
		if !ok {
			return false
		}
	}
	return true
}

mm_is_void_html :: proc "contextless" (name: string) -> bool {
	switch name {
	case "br", "BR", "input", "INPUT", "img", "IMG", "hr", "HR":
		return true
	}
	return false
}

mm_xml_comment_valid :: proc(body: string, _: bool) -> bool {
	if len(body) > 0 && body[len(body) - 1] == '-' {
		return false
	}
	b := transmute([]u8)body
	for i := 0; i < len(b); i += 1 {
		c := b[i]
		if (c < 0x20 && c != '\t' && c != '\n' && c != '\r') || (c == '-' && i + 1 < len(b) && b[i + 1] == '-') {
			return false
		}
	}
	return true
}

mm_html_comment_valid :: proc(body: string, _: bool) -> bool {
	for b in transmute([]u8)body {
		if b == 0 {
			return false
		}
	}
	return true
}

mm_name_eq_ci     :: mt.name_eq_ci
mm_same_text_xml  :: mt.same_text_markup
mm_same_text_html :: mt.same_text_markup_ci
mm_key_hash_xml   :: mt.key_hash_markup
mm_key_hash_html  :: mt.key_hash_markup_ci
mm_decode         :: mt.decode_markup
mm_room           :: mt.room_markup

// Scans a markup element starting at `tag_lo` (`src[tag_lo] == '<'`).
mm_scan_element_at :: proc "contextless" (src: []u8, tag_lo: u64, is_html: bool) -> markup.Element {
	n := u64(len(src))
	if tag_lo >= n || src[tag_lo] != '<' {
		return {}
	}
	name_hi := tag_lo + 1
	for name_hi < n && !kernel.is_markup_ws(src[name_hi]) && src[name_hi] != '>' && src[name_hi] != '/' {
		name_hi += 1
	}
	tag_name := string(src[tag_lo + 1 : name_hi])
	pos := name_hi
	in_q: u8 = 0
	for pos < n {
		c := src[pos]
		if in_q != 0 {
			if c == in_q { in_q = 0 }
			pos += 1
			continue
		}
		if c == '"' || c == '\'' {
			in_q = c
			pos += 1
			continue
		}
		if c == '>' {
			break
		}
		pos += 1
	}
	if pos >= n {
		return {}
	}
	if pos > name_hi && src[pos - 1] == '/' {
		return {lo = tag_lo, name = name_hi, open = pos - 1, close = pos - 1, hi = pos + 1, empty = true, end_tag = false}
	}
	open_hi := pos + 1
	if is_html && mm_is_void_html(tag_name) {
		return {lo = tag_lo, name = name_hi, open = open_hi, close = open_hi, hi = open_hi, empty = false, end_tag = false}
	}
	// Find matching closing tag, tracking nested same-name tags.
	depth := 1
	cur := open_hi
	for cur < n {
		if src[cur] != '<' {
			cur += 1
			continue
		}
		if cur + 4 <= n && string(src[cur : cur + 4]) == "<!--" {
			cur += 4
			for cur + 3 <= n && string(src[cur : cur + 3]) != "-->" {
				cur += 1
			}
			cur = min(cur + 3, n)
			continue
		}
		if cur + 2 <= n && src[cur + 1] == '?' {
			cur += 2
			for cur + 2 <= n && !(src[cur] == '?' && src[cur + 1] == '>') {
				cur += 1
			}
			cur = min(cur + 2, n)
			continue
		}
		if cur + 2 <= n && src[cur + 1] == '/' {
			cname_lo := cur + 2
			cname_hi := cname_lo
			for cname_hi < n && !kernel.is_markup_ws(src[cname_hi]) && src[cname_hi] != '>' {
				cname_hi += 1
			}
			cname := string(src[cname_lo:cname_hi])
			gt := cname_hi
			for gt < n && src[gt] != '>' {
				gt += 1
			}
			match := mm_name_eq_ci(cname, tag_name) if is_html else cname == tag_name
			if match {
				depth -= 1
				if depth == 0 {
					return {lo = tag_lo, name = name_hi, open = open_hi, close = cur, hi = min(gt + 1, n), empty = false, end_tag = true}
				}
			}
			cur = min(gt + 1, n)
			continue
		}
		oname_lo := cur + 1
		oname_hi := oname_lo
		for oname_hi < n && !kernel.is_markup_ws(src[oname_hi]) && src[oname_hi] != '>' && src[oname_hi] != '/' {
			oname_hi += 1
		}
		oname := string(src[oname_lo:oname_hi])
		gt := oname_hi
		q: u8 = 0
		for gt < n {
			c := src[gt]
			if q != 0 {
				if c == q { q = 0 }
				gt += 1
				continue
			}
			if c == '"' || c == '\'' { q = c; gt += 1; continue }
			if c == '>' { break }
			gt += 1
		}
		self_c := gt > oname_hi && gt < n && src[gt - 1] == '/'
		if !self_c && !(is_html && mm_is_void_html(oname)) {
			match := mm_name_eq_ci(oname, tag_name) if is_html else oname == tag_name
			if match {
				depth += 1
			}
		}
		cur = min(gt + 1, n)
	}
	return {lo = tag_lo, name = name_hi, open = open_hi, close = n, hi = n, empty = false, end_tag = false}
}

mm_element_xml :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> markup.Element {
	if v == tape.ROOT {
		return {lo = 0, name = 0, open = 0, close = u64(len(doc.src)), hi = u64(len(doc.src))}
	}
	tag_lo := doc.nodes[v - 1].lo - 1
	return mm_scan_element_at(doc.src, tag_lo, false)
}

mm_element_html :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> markup.Element {
	if v == tape.ROOT {
		return {lo = 0, name = 0, open = 0, close = u64(len(doc.src)), hi = u64(len(doc.src))}
	}
	tag_lo := doc.nodes[v - 1].lo - 1
	return mm_scan_element_at(doc.src, tag_lo, true)
}

@(rodata)
MOCK_XML_FMT := tape.Format {
	name      = "mock_xml",
	id        = tape.Format_Id(164),
	facts     = tape.COMMENTS + {.Attribute},
	dups      = .All,
	decode    = mm_decode,
	room      = mm_room,
	number    = mt.number_strict,
	same_text = mm_same_text_xml,
	key_hash  = mm_key_hash_xml,
}

@(rodata)
MOCK_HTML_FMT := tape.Format {
	name      = "mock_html",
	id        = tape.Format_Id(165),
	facts     = tape.COMMENTS + {.Attribute},
	dups      = .All,
	decode    = mm_decode,
	room      = mm_room,
	number    = mt.number_strict,
	same_text = mm_same_text_html,
	key_hash  = mm_key_hash_html,
}

Mm_Parser :: struct {
	src:     []u8,
	pos:     u64,
	is_html: bool,
	nodes:   [dynamic]tape.Node,
	facts:   [dynamic]tape.Fact,
	present: tape.Facts,
	err:     tape.Error,
}

@(private = "file")
Mm_Frame :: struct {
	parent_idx:   tape.Node_Index,
	end_tag_name: string,
	child_n:      int,
	pending_lo:   int,
}

@(private = "file")
mmp_parse_children :: proc(p: ^Mm_Parser, parent_idx: tape.Node_Index, end_tag_name: string) -> (child_n: int, ok: bool) {
	n := u64(len(p.src))
	pending := make([dynamic]edit.Byte_Range, 0, 4, p.nodes.allocator)
	defer delete(pending)
	frames := make([dynamic]Mm_Frame, 0, 16, p.nodes.allocator)
	defer delete(frames)
	append(&frames, Mm_Frame{parent_idx = parent_idx, end_tag_name = end_tag_name, pending_lo = 0})

	for p.pos < n {
		cur := &frames[len(frames) - 1]
		if p.src[p.pos] != '<' {
			t_lo := p.pos
			for p.pos < n && p.src[p.pos] != '<' {
				p.pos += 1
			}
			// Ignore pure inter-tag whitespace in element-only containers.
			all_ws := true
			for q := t_lo; q < p.pos; q += 1 {
				if !kernel.is_markup_ws(p.src[q]) {
					all_ws = false
					break
				}
			}
			if all_ws {
				continue
			}
			append(&p.nodes, tape.Node{lo = t_lo, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_TEXT_KEY | tape.SPELLING_DECODE})
			append(&p.nodes, tape.Node{lo = t_lo, n = u32(p.pos - t_lo), kind = .String, role = .Value})
			cur.child_n += 1
			continue
		}
		if p.pos + 4 <= n && string(p.src[p.pos : p.pos + 4]) == "<!--" {
			clo := p.pos
			p.pos += 4
			for p.pos + 3 <= n && string(p.src[p.pos : p.pos + 3]) != "-->" {
				p.pos += 1
			}
			if p.pos + 3 > n {
				p.err = tape.Fault{at = clo, rules = &MOCK_RULES, kind = .Truncated}
				return 0, false
			}
			p.pos += 3
			append(&pending, edit.Byte_Range{clo, p.pos})
			continue
		}
		if p.pos + 2 <= n && p.src[p.pos + 1] == '?' {
			p.pos += 2
			for p.pos + 2 <= n && !(p.src[p.pos] == '?' && p.src[p.pos + 1] == '>') {
				p.pos += 1
			}
			if p.pos + 2 > n {
				p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
				return 0, false
			}
			p.pos += 2
			continue
		}
		if p.pos + 2 <= n && p.src[p.pos + 1] == '/' {
			if len(cur.end_tag_name) == 0 {
				p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
				return 0, false
			}
			for r in pending[cur.pending_lo:] {
				append(&p.facts, tape.Fact{lo = r.lo, node = cur.parent_idx, n = u32(r.hi - r.lo), spelling = tape.fact_spelling(4, 3), kind = .Comment_Foot})
				p.present += {.Comment_Foot}
			}
			resize(&pending, cur.pending_lo)
			p.pos += 2
			c_lo := p.pos
			for p.pos < n && !kernel.is_markup_ws(p.src[p.pos]) && p.src[p.pos] != '>' {
				p.pos += 1
			}
			cname := string(p.src[c_lo:p.pos])
			match := mm_name_eq_ci(cname, cur.end_tag_name) if p.is_html else cname == cur.end_tag_name
			if !match {
				p.err = tape.Fault{at = c_lo, rules = &MOCK_RULES, kind = .Bad_Char}
				return 0, false
			}
			for p.pos < n && p.src[p.pos] != '>' {
				p.pos += 1
			}
			if p.pos >= n {
				p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
				return 0, false
			}
			p.pos += 1
			closed := pop(&frames)
			if len(frames) == 0 {
				return closed.child_n, true
			}
			p.nodes[closed.parent_idx].n = u32(len(p.nodes)) - u32(closed.parent_idx)
			p.nodes[closed.parent_idx].spelling = u16(min(closed.child_n, int(tape.MAX_CHILDREN)))
			frames[len(frames) - 1].child_n += 1
			continue
		}
		// Start tag: `<name ...>` or `<name .../>`.
		tag_lo := p.pos
		p.pos += 1
		name_lo := p.pos
		for p.pos < n && !kernel.is_markup_ws(p.src[p.pos]) && p.src[p.pos] != '>' && p.src[p.pos] != '/' {
			p.pos += 1
		}
		tag_name := string(p.src[name_lo:p.pos])
		if len(tag_name) == 0 {
			p.err = tape.Fault{at = tag_lo, rules = &MOCK_RULES, kind = .Bad_Char}
			return 0, false
		}
		append(&p.nodes, tape.Node{lo = name_lo, n = u32(len(tag_name)), kind = .String, role = .Key})
		val_idx := tape.Node_Index(len(p.nodes))
		for r in pending[cur.pending_lo:] {
			append(&p.facts, tape.Fact{lo = r.lo, node = val_idx, n = u32(r.hi - r.lo), spelling = tape.fact_spelling(4, 3), kind = .Comment})
			p.present += {.Comment}
		}
		resize(&pending, cur.pending_lo)
		// Parse attributes.
		for p.pos < n {
			for p.pos < n && kernel.is_markup_ws(p.src[p.pos]) {
				p.pos += 1
			}
			if p.pos >= n || p.src[p.pos] == '>' || p.src[p.pos] == '/' {
				break
			}
			alo := p.pos
			for p.pos < n && !kernel.is_markup_ws(p.src[p.pos]) && p.src[p.pos] != '=' && p.src[p.pos] != '>' && p.src[p.pos] != '/' {
				p.pos += 1
			}
			name_n := u16(p.pos - alo)
			if p.pos < n && p.src[p.pos] == '=' {
				p.pos += 1
				for p.pos < n && kernel.is_markup_ws(p.src[p.pos]) {
					p.pos += 1
				}
				if p.pos < n && (p.src[p.pos] == '"' || p.src[p.pos] == '\'') {
					q := p.src[p.pos]
					p.pos += 1
					for p.pos < n && p.src[p.pos] != q {
						p.pos += 1
					}
					if p.pos >= n {
						p.err = tape.Fault{at = alo, rules = &MOCK_RULES, kind = .Truncated}
						return 0, false
					}
					p.pos += 1
				} else {
					for p.pos < n && !kernel.is_markup_ws(p.src[p.pos]) && p.src[p.pos] != '>' && p.src[p.pos] != '/' {
						p.pos += 1
					}
				}
			}
			append(&p.facts, tape.Fact{lo = alo, node = val_idx, n = u32(p.pos - alo), kind = .Attribute, spelling = name_n})
			p.present += {.Attribute}
		}
		self_close := false
		if p.pos < n && p.src[p.pos] == '/' {
			self_close = true
			p.pos += 1
		}
		if p.pos >= n || p.src[p.pos] != '>' {
			p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
			return 0, false
		}
		open_hi := p.pos + 1
		p.pos = open_hi
		if self_close || (p.is_html && mm_is_void_html(tag_name)) {
			lo_node := (open_hi - 2) if self_close else open_hi
			append(&p.nodes, tape.Node{lo = lo_node, n = 0, kind = .String, role = .Value})
			cur.child_n += 1
			continue
		}
		// Check if body is pure text (no child tags or comments before `</tag>`).
		scan := open_hi
		for scan < n && p.src[scan] != '<' {
			scan += 1
		}
		if scan + 2 <= n && p.src[scan] == '<' && p.src[scan + 1] == '/' {
			c_lo := scan + 2
			c_hi := c_lo
			for c_hi < n && !kernel.is_markup_ws(p.src[c_hi]) && p.src[c_hi] != '>' {
				c_hi += 1
			}
			cname := string(p.src[c_lo:c_hi])
			match := mm_name_eq_ci(cname, tag_name) if p.is_html else cname == tag_name
			if match {
				gt := c_hi
				for gt < n && p.src[gt] != '>' {
					gt += 1
				}
				if gt >= n {
					p.err = tape.Fault{at = c_lo, rules = &MOCK_RULES, kind = .Truncated}
					return 0, false
				}
				append(&p.nodes, tape.Node{lo = open_hi, n = u32(scan - open_hi), kind = .String, role = .Value})
				p.pos = gt + 1
				cur.child_n += 1
				continue
			}
		}
		// Container element.
		append(&p.nodes, tape.Node{lo = open_hi, n = 1, kind = .Object, role = .Value})
		append(&frames, Mm_Frame{parent_idx = val_idx, end_tag_name = tag_name, pending_lo = len(pending)})
	}
	if len(frames) != 1 || len(frames[0].end_tag_name) > 0 {
		p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
		return 0, false
	}
	for r in pending[frames[0].pending_lo:] {
		append(&p.facts, tape.Fact{lo = r.lo, node = frames[0].parent_idx, n = u32(r.hi - r.lo), spelling = tape.fact_spelling(4, 3), kind = .Comment_Foot})
		p.present += {.Comment_Foot}
	}
	return frames[0].child_n, true
}

mm_build :: proc(src: []u8, is_html: bool, alloc: runtime.Allocator) -> (doc: tape.Document, err: tape.Error) {
	p := Mm_Parser{src = src, is_html = is_html}
	defer if err != nil {
		delete(p.nodes)
		delete(p.facts)
	}
	p.nodes = make([dynamic]tape.Node, 0, 16, alloc) or_return
	p.facts = make([dynamic]tape.Fact, 0, 8, alloc) or_return
	append(&p.nodes, tape.Node{lo = 0, n = 1, kind = .Object, role = .Value})
	cnt, ok := mmp_parse_children(&p, tape.ROOT, "")
	if !ok {
		return {}, p.err
	}
	p.nodes[0].n = u32(len(p.nodes))
	p.nodes[0].spelling = u16(min(cnt, int(tape.MAX_CHILDREN)))
	if len(p.facts) > 1 {
		slice.stable_sort_by(p.facts[:], proc(a, b: tape.Fact) -> bool {
			return a.node < b.node
		})
	}
	nodes := p.nodes[:] if len(p.nodes) > 0 else nil
	if nodes == nil { delete(p.nodes) }
	facts := p.facts[:] if len(p.facts) > 0 else nil
	if facts == nil { delete(p.facts) }
	return tape.Document{
		src        = src,
		nodes      = nodes,
		facts      = facts,
		format     = &MOCK_HTML_FMT if is_html else &MOCK_XML_FMT,
		root_close = u64(len(src)),
		present    = p.present,
		allocator  = alloc,
	}, nil
}

mm_spell_escaped_text :: proc(s: string, out: ^[dynamic]u8) -> runtime.Allocator_Error {
	for c in transmute([]u8)s {
		switch c {
		case '&': append(out, "&amp;") or_return
		case '<': append(out, "&lt;") or_return
		case '>': append(out, "&gt;") or_return
		case:     append(out, c) or_return
		}
	}
	return nil
}

mm_spell_attr_val :: proc(_: rawptr, val: string, quote: u8, out: ^[dynamic]u8) -> edit.Error {
	for c in transmute([]u8)val {
		switch c {
		case '&': append(out, "&amp;") or_return
		case '<': append(out, "&lt;") or_return
		case '"':
			if quote == '"' {
				append(out, "&quot;") or_return
			} else {
				append(out, '"') or_return
			}
		case '\'':
			if quote == '\'' {
				append(out, "&apos;") or_return
			} else {
				append(out, '\'') or_return
			}
		case:
			append(out, c) or_return
		}
	}
	return nil
}

mm_spell_content :: proc(_: rawptr, ov: ^edit.Overlay, h: edit.Handle, base_node: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error {
	if h != edit.NO_HANDLE {
		n, ok := edit.get_node(ov, h)
		if !ok {
			return edit.refuse(.Bad_Handle, "bad handle in mm_spell_content")
		}
		if n.state == .Replaced {
			nbuf: [64]u8 = ---
			switch n.val.kind {
			case .None, .Null:
			case .False: append(out, "false") or_return
			case .True:  append(out, "true") or_return
			case .Int:   append(out, string(nbuf[:spell.put_i64(&nbuf[0], n.val.i)])) or_return
			case .Uint:  append(out, string(nbuf[:spell.put_u64(&nbuf[0], n.val.u)])) or_return
			case .Float:
				ln, fok := spell.put_f64(&nbuf[0], n.val.f)
				if fok { append(out, string(nbuf[:ln])) or_return }
			case .Number_Text: append(out, n.val.text) or_return
			case .String:      mm_spell_escaped_text(n.val.text, out) or_return
			case .Raw:         append(out, n.val.text) or_return
			case .Bytes:       append(out, ..n.val.raw) or_return
			case .Object:
				for m in n.members {
					if m.key == tape.TEXT_KEY {
						mm_spell_content(nil, ov, m.value, tape.NO_NODE, out) or_return
					} else {
						append(out, '<') or_return
						append(out, m.key) or_return
						append(out, '>') or_return
						mm_spell_content(nil, ov, m.value, tape.NO_NODE, out) or_return
						append(out, "</") or_return
						append(out, m.key) or_return
						append(out, '>') or_return
					}
				}
			case .Array:
				return edit.refuse(.Nested_Markup_Array, "unexpected array in mm_spell_content")
			case .Base_Ref:
				return mm_spell_content(nil, ov, edit.NO_HANDLE, n.val.base_ref, out)
			}
			return nil
		}
		// Container_Delta / Ancestor reflow: spell effective members.
		ms, oks := edit.effective_members(ov, h, ov.allocator) or_return
		defer edit.destroy_effective_members(ms, oks, ov.allocator)
		for m in ms {
			if m.key == tape.TEXT_KEY {
				mm_spell_content(nil, ov, m.handle, m.base_val, out) or_return
			} else {
				append(out, '<') or_return
				append(out, m.key) or_return
				append(out, '>') or_return
				mm_spell_content(nil, ov, m.handle, m.base_val, out) or_return
				append(out, "</") or_return
				append(out, m.key) or_return
				append(out, '>') or_return
			}
		}
		return nil
	}
	if base_node != tape.NO_NODE {
		bn := ov.base.nodes[base_node]
		if bn.kind == .String {
			append(out, ..ov.base.src[bn.lo : bn.lo + u64(bn.n)]) or_return
		} else if bn.kind == .Object {
			el := mm_element_xml(ov.base, base_node)
			if el.close > el.open {
				append(out, ..ov.base.src[el.open:el.close]) or_return
			}
		}
	}
	return nil
}

mm_validate_xml :: proc(_: rawptr, src: []u8, alloc: runtime.Allocator) -> tape.Error {
	d, err := mm_build(src, false, alloc)
	if err != nil { return err }
	tape.destroy_document(&d)
	return nil
}

mm_validate_html :: proc(_: rawptr, src: []u8, alloc: runtime.Allocator) -> tape.Error {
	d, err := mm_build(src, true, alloc)
	if err != nil { return err }
	tape.destroy_document(&d)
	return nil
}

mm_spec :: proc(is_html: bool) -> markup.Compose_Spec {
	if is_html {
		return {
			target         = &MOCK_HTML_FMT,
			self_closing   = false,
			case_fold      = true,
			multi_root     = true,
			element        = mm_element_html,
			is_name        = mm_is_name,
			is_void        = mm_is_void_html,
			comment_valid  = mm_html_comment_valid,
			spell_content  = mm_spell_content,
			spell_attr_val = mm_spell_attr_val,
			validate       = mm_validate_html,
		}
	}
	return {
		target         = &MOCK_XML_FMT,
		self_closing   = true,
		case_fold      = false,
		multi_root     = false,
		element        = mm_element_xml,
		is_name        = mm_is_name,
		is_void        = nil,
		comment_valid  = mm_xml_comment_valid,
		spell_content  = mm_spell_content,
		spell_attr_val = mm_spell_attr_val,
		validate       = mm_validate_xml,
	}
}

mm_walk_fragment_xml :: proc(_: rawptr, src: []u8, r: edit.Byte_Range, ctx: edit.Fragment_Context, alloc: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	// Wrap content inside a synthetic tag `<_>...</_>` (3-byte prefix, 2 wrapper nodes: root + key("_")).
	frag := src[r.lo:r.hi]
	wrapped := make([]u8, len(frag) + 7, alloc) or_return
	defer delete(wrapped, alloc)
	copy(wrapped[:3], "<_>")
	copy(wrapped[3 : 3 + len(frag)], frag)
	copy(wrapped[3 + len(frag):], "</_>")
	d, berr := mm_build(wrapped, false, alloc)
	if berr != nil {
		return {}, berr
	}
	_ = ctx
	ft = edit.shift_fragment_tape(&d, r.lo, 2, 3, alloc) or_return
	return ft, nil
}

mm_full_build_xml :: proc(_: rawptr, src: []u8, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
	return mm_build(src, false, alloc)
}
