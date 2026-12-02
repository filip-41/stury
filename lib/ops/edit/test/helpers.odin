package edit_test

import "base:runtime"
import "core:encoding/endian"
import "core:math"
import "core:slice"
import "core:testing"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import mt "stury:test/mock_tape"

// Format-free mock formats, lightweight parsers, composers, and synthetic document builders
// for `lib/ops/edit` root unit tests (zero format-package imports).

// The spellings of a single-quoted text in a document flagged `.Styles` and of a local date in one flagged `.Dates`.
MOCK_STYLE_SINGLE :: (u16(tape.Style.Single) - u16(tape.Style.Plain)) << tape.TEXT_STYLE_SHIFT
MOCK_TAG_DATE     :: tape.STYLE_DATED | (u16(tape.Date_Kind.Local_Date) - 1) << tape.DATE_SHIFT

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

// ---------------------------------------------------------------------------
// Mock JSON-like text format + lightweight parser (comments, escapes, close_end)
// ---------------------------------------------------------------------------

mj_bounds    :: mt.bounds_quoted
mj_number    :: mt.number_strict
mj_close_end :: mt.close_end_json

mj_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return 24
	}
	return int(t.n)
}

mj_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.spelling & tape.SPELLING_PLACED != 0 {
		if len(buf) < 24 {
			return "", false
		}
		buf[0] = 'c'
		n := spell.put_u64(&buf[1], t.lo)
		return string(buf[:1 + n]), true
	}
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	return mt.unescape_json(raw, buf, allow_bmp = false)
}

mj_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return mt.same_text_with(src, t, other, o, mj_decode, raw_if_undecoded = true, fallback_raw = false)
}

mj_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	return mt.key_hash_with(src, t, mj_decode, raw_if_undecoded = true)
}

@(rodata)
MOCK_JSON_FMT := tape.Format {
	name      = "mock_json",
	id        = tape.Format_Id(160),
	facts     = tape.COMMENTS + {.Style, .Tag},
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mj_bounds,
	decode    = mj_decode,
	room      = mj_room,
	number    = mj_number,
	same_text = mj_same_text,
	key_hash  = mj_key_hash,
	close_end = mj_close_end,
}

@(rodata)
MOCK_JSON_ALT_FMT := tape.Format {
	name      = "mock_json_alt",
	id        = tape.Format_Id(161),
	facts     = tape.COMMENTS + {.Style, .Tag},
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mj_bounds,
	decode    = mj_decode,
	room      = mj_room,
	number    = mj_number,
	same_text = mj_same_text,
	key_hash  = mj_key_hash,
	close_end = mj_close_end,
}

mj_build :: proc(src: []u8, alloc: runtime.Allocator, fmt: ^tape.Format = nil) -> (tape.Document, tape.Error) {
	return mt.parse_json_doc(src, fmt if fmt != nil else &MOCK_JSON_FMT, alloc, {
		comments    = true,
		require_eof = true,
		rules       = &MOCK_RULES,
	})
}

mj_walk_fragment :: proc(_: rawptr, src: []u8, r: edit.Byte_Range, _: edit.Fragment_Context, alloc: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	sub := src[r.lo:r.hi]
	d := mj_build(sub, alloc) or_return
	ft = edit.shift_fragment_tape(&d, r.lo, 0, 0, alloc) or_return
	return ft, nil
}

mj_full_build :: proc(_: rawptr, src: []u8, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
	return mj_build(src, alloc)
}

// ---------------------------------------------------------------------------
// Mock Binary TLV wire format + parser + `edit.Binary_Spec`
// ---------------------------------------------------------------------------
// Wire encoding:
//   0x00 = null, 0x01 = false, 0x02 = true
//   0x10 + le64 = i64, 0x11 + le64 = u64, 0x12 + le64 = f64
//   0x20 + u8 len + utf8 = string, 0x21 + u8 len + raw = bytes
//   0x30 + u8 n = definite array (head=2), 0x31 + le16 n = wide array head (head=3), 0x3F..0xFF = indefinite array
//   0x40 + u8 n = definite map (head=2),   0x41 + le16 n = wide map head (head=3),   0x4F..0xFF = indefinite map
//   0x50 + u8 tag = tag prefix (2 bytes)

MB_NULL      :: u8(0x00)
MB_FALSE     :: u8(0x01)
MB_TRUE      :: u8(0x02)
MB_INT       :: u8(0x10)
MB_UINT      :: u8(0x11)
MB_FLOAT     :: u8(0x12)
MB_STR       :: u8(0x20)
MB_BYTES     :: u8(0x21)
MB_ARR       :: u8(0x30)
MB_ARR_WIDE  :: u8(0x31)
MB_ARR_INDEF :: u8(0x3F)
MB_MAP       :: u8(0x40)
MB_MAP_WIDE  :: u8(0x41)
MB_MAP_INDEF :: u8(0x4F)
MB_TAG       :: u8(0x50)
MB_BREAK     :: u8(0xFF)

mb_head_len :: proc "contextless" (src: []u8, at: u64) -> u64 {
	if at >= u64(len(src)) {
		return 0
	}
	switch src[at] {
	case MB_ARR, MB_MAP:             return 2
	case MB_ARR_WIDE, MB_MAP_WIDE:   return 3
	case MB_ARR_INDEF, MB_MAP_INDEF: return 1
	}
	return 1
}

mb_is_indefinite :: proc "contextless" (src: []u8, at: u64) -> bool {
	return at < u64(len(src)) && (src[at] == MB_ARR_INDEF || src[at] == MB_MAP_INDEF)
}

mb_skip_item :: proc "contextless" (src: []u8, at: u64) -> (u64, bool) {
	pos := at
	for pos < u64(len(src)) && src[pos] == MB_TAG {
		if pos + 2 > u64(len(src)) {
			return 0, false
		}
		pos += 2
	}
	if pos >= u64(len(src)) {
		return 0, false
	}
	b := src[pos]
	switch b {
	case MB_NULL, MB_FALSE, MB_TRUE:
		return pos + 1, true
	case MB_INT, MB_UINT, MB_FLOAT:
		if pos + 9 <= u64(len(src)) {
			return pos + 9, true
		}
		return 0, false
	case MB_STR, MB_BYTES:
		if pos + 2 > u64(len(src)) {
			return 0, false
		}
		n := u64(src[pos + 1])
		if pos + 2 + n <= u64(len(src)) {
			return pos + 2 + n, true
		}
		return 0, false
	case MB_ARR, MB_MAP:
		if pos + 2 > u64(len(src)) {
			return 0, false
		}
		cnt := int(src[pos + 1]) * (2 if b == MB_MAP else 1)
		pos += 2
		for _ in 0 ..< cnt {
			ok: bool
			pos, ok = mb_skip_item(src, pos)
			if !ok {
				return 0, false
			}
		}
		return pos, true
	case MB_ARR_WIDE, MB_MAP_WIDE:
		if pos + 3 > u64(len(src)) {
			return 0, false
		}
		cnt := int(u16(src[pos + 1]) | (u16(src[pos + 2]) << 8)) * (2 if b == MB_MAP_WIDE else 1)
		pos += 3
		for _ in 0 ..< cnt {
			ok: bool
			pos, ok = mb_skip_item(src, pos)
			if !ok {
				return 0, false
			}
		}
		return pos, true
	case MB_ARR_INDEF, MB_MAP_INDEF:
		pos += 1
		for pos < u64(len(src)) && src[pos] != MB_BREAK {
			ok: bool
			pos, ok = mb_skip_item(src, pos)
			if !ok {
				return 0, false
			}
			if b == MB_MAP_INDEF {
				pos, ok = mb_skip_item(src, pos)
				if !ok {
					return 0, false
				}
			}
		}
		if pos >= u64(len(src)) || src[pos] != MB_BREAK {
			return 0, false
		}
		return pos + 1, true
	}
	return 0, false
}

mb_bounds :: proc "contextless" (_: []u8, t: tape.Token) -> (head, tail: u8) {
	if t.kind == .String || t.kind == .Bytes {
		return 2, 0
	}
	return 0, 0
}

mb_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	if t.n != 9 || t.lo + 9 > u64(len(src)) {
		return {kind = .Wide}
	}
	bits, ok := endian.get_u64(src[t.lo + 1 : t.lo + 9], .Little)
	if !ok {
		return {kind = .Wide}
	}
	switch src[t.lo] {
	case MB_INT:   return {kind = .Int, bits = bits}
	case MB_UINT:  return {kind = .Uint, bits = bits}
	case MB_FLOAT: return {kind = .Float, bits = bits}
	}
	return {kind = .Wide}
}

mb_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.kind == .Number {
		return 32
	}
	return int(t.n)
}

mb_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.kind == .Number {
		return mt.format_number(mb_number(src, t), buf)
	}
	return string(src[t.lo:][:t.n]), true
}

mb_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return mt.same_text_with(src, t, other, o, mb_decode, fallback_raw = false)
}

mb_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	return mt.key_hash_with(src, t, mb_decode)
}

mb_close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0, false
	}
	return mb_skip_item(doc.src, doc.nodes[at].lo)
}

@(rodata)
MOCK_BIN_FMT := tape.Format {
	name      = "mock_bin",
	id        = tape.Format_Id(162),
	facts     = {.Tag_Number},
	caps      = {.Binary},
	dups      = .Last,
	bounds    = mb_bounds,
	decode    = mb_decode,
	room      = mb_room,
	number    = mb_number,
	same_text = mb_same_text,
	key_hash  = mb_key_hash,
	close_end = mb_close_end,
}

@(rodata)
MOCK_BIN_STRICT_FMT := tape.Format {
	name      = "mock_bin_strict",
	id        = tape.Format_Id(163),
	facts     = {.Tag_Number},
	caps      = {.Binary},
	dups      = .Last,
	bounds    = mb_bounds,
	decode    = mb_decode,
	room      = mb_room,
	number    = mb_number,
	same_text = mb_same_text,
	key_hash  = mb_key_hash,
	close_end = mb_close_end,
}

Mb_Parser :: struct {
	src:     []u8,
	pos:     u64,
	nodes:   [dynamic]tape.Node,
	facts:   [dynamic]tape.Fact,
	present: tape.Facts,
	err:     tape.Error,
}

@(private = "file")
mbp_parse :: proc(p: ^Mb_Parser, role: tape.Role) -> bool {
	idx := tape.Node_Index(len(p.nodes))
	for p.pos < u64(len(p.src)) && p.src[p.pos] == MB_TAG {
		if p.pos + 2 > u64(len(p.src)) {
			p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
			return false
		}
		append(&p.facts, tape.Fact{lo = p.pos, node = idx, n = 2, kind = .Tag_Number, value_at = u32(p.src[p.pos + 1])})
		p.present += {.Tag_Number}
		p.pos += 2
	}
	if p.pos >= u64(len(p.src)) {
		p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
		return false
	}
	lo := p.pos
	b := p.src[p.pos]
	p.pos += 1
	switch b {
	case MB_NULL:
		append(&p.nodes, tape.Node{lo = lo, n = 1, kind = .Null, role = role})
		return true
	case MB_FALSE:
		append(&p.nodes, tape.Node{lo = lo, n = 1, kind = .False, role = role})
		return true
	case MB_TRUE:
		append(&p.nodes, tape.Node{lo = lo, n = 1, kind = .True, role = role})
		return true
	case MB_INT, MB_UINT, MB_FLOAT:
		if p.pos + 8 > u64(len(p.src)) {
			p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
			return false
		}
		p.pos += 8
		sp := tape.SPELLING_DECODE if role == .Key else u16(0)
		append(&p.nodes, tape.Node{lo = lo, n = 9, kind = .Number, role = role, spelling = sp})
		return true
	case MB_STR, MB_BYTES:
		if p.pos >= u64(len(p.src)) {
			p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
			return false
		}
		n := u64(p.src[p.pos])
		p.pos += 1
		if p.pos + n > u64(len(p.src)) {
			p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
			return false
		}
		pay_lo := p.pos
		p.pos += n
		append(&p.nodes, tape.Node{lo = pay_lo, n = u32(n), kind = .String if b == MB_STR else .Bytes, role = role})
		return true
	case MB_ARR, MB_ARR_WIDE, MB_ARR_INDEF, MB_MAP, MB_MAP_WIDE, MB_MAP_INDEF:
		is_obj := b == MB_MAP || b == MB_MAP_WIDE || b == MB_MAP_INDEF
		append(&p.nodes, tape.Node{lo = lo, n = 1, kind = .Object if is_obj else .Array, role = role})
		cnt := 0
		if b == MB_ARR_INDEF || b == MB_MAP_INDEF {
			for p.pos < u64(len(p.src)) && p.src[p.pos] != MB_BREAK {
				if is_obj {
					if !mbp_parse(p, .Key) || !mbp_parse(p, .Value) {
						return false
					}
				} else {
					if !mbp_parse(p, .Value) {
						return false
					}
				}
				cnt += 1
			}
			if p.pos >= u64(len(p.src)) || p.src[p.pos] != MB_BREAK {
				p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
				return false
			}
			p.pos += 1
		} else {
			want := 0
			if b == MB_ARR || b == MB_MAP {
				if p.pos >= u64(len(p.src)) {
					p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
					return false
				}
				want = int(p.src[p.pos])
				p.pos += 1
			} else {
				if p.pos + 2 > u64(len(p.src)) {
					p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
					return false
				}
				want = int(u16(p.src[p.pos]) | (u16(p.src[p.pos + 1]) << 8))
				p.pos += 2
			}
			for _ in 0 ..< want {
				if is_obj {
					if !mbp_parse(p, .Key) || !mbp_parse(p, .Value) {
						return false
					}
				} else {
					if !mbp_parse(p, .Value) {
						return false
					}
				}
				cnt += 1
			}
		}
		p.nodes[idx].n = u32(len(p.nodes)) - u32(idx)
		p.nodes[idx].spelling = u16(min(cnt, int(tape.MAX_CHILDREN)))
		return true
	}
	p.err = tape.Fault{at = lo, rules = &MOCK_RULES, kind = .Bad_Char}
	return false
}

mb_build :: proc(src: []u8, alloc: runtime.Allocator, fmt: ^tape.Format = nil) -> (doc: tape.Document, err: tape.Error) {
	p := Mb_Parser{src = src}
	defer if err != nil {
		delete(p.nodes)
		delete(p.facts)
	}
	p.nodes = make([dynamic]tape.Node, 0, 16, alloc) or_return
	p.facts = make([dynamic]tape.Fact, 0, 4, alloc) or_return
	if !mbp_parse(&p, .Value) {
		return {}, p.err
	}
	if p.pos != u64(len(src)) {
		return {}, tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
	}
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
		format     = fmt if fmt != nil else &MOCK_BIN_FMT,
		root_close = p.pos,
		present    = p.present,
		allocator  = alloc,
	}, nil
}

mb_put_i64 :: proc(out: ^[dynamic]u8, v: i64) -> runtime.Allocator_Error {
	buf: [8]u8
	endian.put_u64(buf[:], .Little, u64(v))
	append(out, MB_INT) or_return
	append(out, ..buf[:]) or_return
	return nil
}

mb_put_u64 :: proc(out: ^[dynamic]u8, v: u64) -> runtime.Allocator_Error {
	buf: [8]u8
	endian.put_u64(buf[:], .Little, v)
	append(out, MB_UINT) or_return
	append(out, ..buf[:]) or_return
	return nil
}

mb_put_f64 :: proc(out: ^[dynamic]u8, v: f64) -> runtime.Allocator_Error {
	buf: [8]u8
	endian.put_u64(buf[:], .Little, transmute(u64)v)
	append(out, MB_FLOAT) or_return
	append(out, ..buf[:]) or_return
	return nil
}

mb_put_str :: proc(out: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	append(out, MB_STR, u8(len(s))) or_return
	append(out, s) or_return
	return nil
}

mb_put_bytes :: proc(out: ^[dynamic]u8, b: []u8) -> runtime.Allocator_Error {
	append(out, MB_BYTES, u8(len(b))) or_return
	append(out, ..b) or_return
	return nil
}

mb_put_head :: proc(_: rawptr, is_obj: bool, count: u64, out: ^[dynamic]u8) -> edit.Error {
	append(out, MB_MAP if is_obj else MB_ARR, u8(count)) or_return
	return nil
}

mb_put_indefinite :: proc(_: rawptr, is_obj: bool, out: ^[dynamic]u8) -> edit.Error {
	append(out, MB_MAP_INDEF if is_obj else MB_ARR_INDEF) or_return
	return nil
}

mb_put_break :: proc(_: rawptr, out: ^[dynamic]u8) -> edit.Error {
	append(out, MB_BREAK) or_return
	return nil
}

mb_put_key :: proc(_: rawptr, key: string, _: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error {
	mb_put_str(out, key) or_return
	return nil
}

mb_put_base_key :: proc(_: rawptr, doc: ^tape.Document, base_key: tape.Node_Index, _: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error {
	kn := doc.nodes[base_key]
	if kn.kind == .Number {
		n := mb_number(doc.src, kn)
		if n.kind == .Int {
			mb_put_i64(out, i64(n.bits)) or_return
			return nil
		}
		if n.kind == .Uint {
			mb_put_u64(out, n.bits) or_return
			return nil
		}
	}
	mb_put_str(out, string(doc.src[kn.lo:][:kn.n])) or_return
	return nil
}

mb_emit_tags :: proc(_: rawptr, doc: ^tape.Document, n: ^edit.Edit_Node, base_c: tape.Node_Index, tags_lo, item_lo: u64, dropped: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error {
	has_override := false
	for f in n.facts {
		if f.kind != .Tag_Number {
			if !f.deleted {
				dropped^ += {f.kind}
			}
			continue
		}
		has_override = true
		if !f.deleted {
			append(out, MB_TAG, u8(f.number)) or_return
		}
	}
	if !has_override && base_c != tape.NO_NODE && tags_lo < item_lo {
		append(out, ..doc.src[tags_lo:item_lo]) or_return
	}
	return nil
}

mb_spell_value :: proc(_: rawptr, ov: ^edit.Overlay, h: edit.Handle, base_node: tape.Node_Index, dropped: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error {
	if h != edit.NO_HANDLE {
		n, ok := edit.get_node(ov, h)
		if !ok {
			return edit.refuse(.Bad_Handle, "bad handle in mb_spell_value")
		}
		base_c := base_node if base_node != tape.NO_NODE else edit.node_base_container(n)
		tlo, ilo: u64 = 0, 0
		if base_c != tape.NO_NODE {
			tlo, ilo, _ = edit.binary_item_span(ov.base, base_c)
		}
		mb_emit_tags(nil, ov.base, n, base_c, tlo, ilo, dropped, out) or_return
		if n.state == .Replaced {
			switch n.val.kind {
			case .None, .Null: append(out, MB_NULL) or_return
			case .False:       append(out, MB_FALSE) or_return
			case .True:        append(out, MB_TRUE) or_return
			case .Int:         mb_put_i64(out, n.val.i) or_return
			case .Uint:        mb_put_u64(out, n.val.u) or_return
			case .Float:       mb_put_f64(out, n.val.f) or_return
			case .String:      mb_put_str(out, n.val.text) or_return
			case .Bytes:       mb_put_bytes(out, n.val.raw) or_return
			case .Number_Text, .Raw:
				mb_put_str(out, n.val.text) or_return
			case .Array:
				append(out, MB_ARR, u8(len(n.elems))) or_return
				for eh in n.elems {
					mb_spell_value(nil, ov, eh, tape.NO_NODE, dropped, out) or_return
				}
			case .Object:
				append(out, MB_MAP, u8(len(n.members))) or_return
				for m in n.members {
					mb_put_str(out, m.key) or_return
					mb_spell_value(nil, ov, m.value, tape.NO_NODE, dropped, out) or_return
				}
			case .Base_Ref:
				return mb_spell_value(nil, ov, edit.NO_HANDLE, n.val.base_ref, dropped, out)
			}
			return nil
		}
		if base_c != tape.NO_NODE {
			bn := ov.base.nodes[base_c]
			if bn.kind < .Array {
				_, item_lo, item_hi := edit.binary_item_span(ov.base, base_c)
				append(out, ..ov.base.src[item_lo:item_hi]) or_return
				return nil
			}
		}
	}
	if base_node != tape.NO_NODE {
		tags_lo, _, item_hi := edit.binary_item_span(ov.base, base_node)
		append(out, ..ov.base.src[tags_lo:item_hi]) or_return
		return nil
	}
	append(out, MB_NULL) or_return
	return nil
}

mb_validate :: proc(_: rawptr, src: []u8, alloc: runtime.Allocator) -> tape.Error {
	d, err := mb_build(src, alloc)
	if err != nil {
		return err
	}
	tape.destroy_document(&d)
	return nil
}

mb_spec :: proc(fmt: ^tape.Format, flags: edit.Binary_Flags) -> edit.Binary_Spec {
	return {
		target         = fmt,
		flags          = flags,
		head_len       = mb_head_len,
		is_indefinite  = mb_is_indefinite,
		put_indefinite = mb_put_indefinite,
		put_break      = mb_put_break,
		put_head       = mb_put_head,
		put_key        = mb_put_key,
		put_base_key   = mb_put_base_key,
		emit_tags      = mb_emit_tags,
		spell_value    = mb_spell_value,
		validate       = mb_validate,
	}
}

mb_walk_fragment :: proc(_: rawptr, src: []u8, r: edit.Byte_Range, _: edit.Fragment_Context, alloc: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	d := mb_build(src[r.lo:r.hi], alloc) or_return
	ft = edit.shift_fragment_tape(&d, r.lo, 0, 0, alloc) or_return
	return ft, nil
}

mb_full_build :: proc(_: rawptr, src: []u8, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
	return mb_build(src, alloc)
}

// ---------------------------------------------------------------------------
// Mock Markup (XML / HTML5) format + parser + `edit.Markup_Spec`
// ---------------------------------------------------------------------------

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
mm_scan_element_at :: proc "contextless" (src: []u8, tag_lo: u64, is_html: bool) -> edit.Markup_Element {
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

mm_element_xml :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> edit.Markup_Element {
	if v == tape.ROOT {
		return {lo = 0, name = 0, open = 0, close = u64(len(doc.src)), hi = u64(len(doc.src))}
	}
	tag_lo := doc.nodes[v - 1].lo - 1
	return mm_scan_element_at(doc.src, tag_lo, false)
}

mm_element_html :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> edit.Markup_Element {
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
	number    = mj_number,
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
	number    = mj_number,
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
mmp_parse_children :: proc(p: ^Mm_Parser, parent_idx: tape.Node_Index, end_tag_name: string) -> (child_n: int, ok: bool) {
	n := u64(len(p.src))
	pending := make([dynamic]edit.Byte_Range, 0, 2, p.nodes.allocator)
	defer delete(pending)
	for p.pos < n {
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
			child_n += 1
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
			if len(end_tag_name) == 0 {
				p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Bad_Char}
				return 0, false
			}
			for r in pending {
				append(&p.facts, tape.Fact{lo = r.lo, node = parent_idx, n = u32(r.hi - r.lo), spelling = tape.fact_spelling(4, 3), kind = .Comment_Foot})
				p.present += {.Comment_Foot}
			}
			clear(&pending)
			p.pos += 2
			c_lo := p.pos
			for p.pos < n && !kernel.is_markup_ws(p.src[p.pos]) && p.src[p.pos] != '>' {
				p.pos += 1
			}
			cname := string(p.src[c_lo:p.pos])
			match := mm_name_eq_ci(cname, end_tag_name) if p.is_html else cname == end_tag_name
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
			return child_n, true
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
		for r in pending {
			append(&p.facts, tape.Fact{lo = r.lo, node = val_idx, n = u32(r.hi - r.lo), spelling = tape.fact_spelling(4, 3), kind = .Comment})
			p.present += {.Comment}
		}
		clear(&pending)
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
			child_n += 1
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
				child_n += 1
				continue
			}
		}
		// Container element.
		append(&p.nodes, tape.Node{lo = open_hi, n = 1, kind = .Object, role = .Value})
		sub_cnt, sub_ok := mmp_parse_children(p, val_idx, tag_name)
		if !sub_ok {
			return 0, false
		}
		p.nodes[val_idx].n = u32(len(p.nodes)) - u32(val_idx)
		p.nodes[val_idx].spelling = u16(min(sub_cnt, int(tape.MAX_CHILDREN)))
		child_n += 1
	}
	if len(end_tag_name) > 0 {
		p.err = tape.Fault{at = p.pos, rules = &MOCK_RULES, kind = .Truncated}
		return 0, false
	}
	for r in pending {
		append(&p.facts, tape.Fact{lo = r.lo, node = parent_idx, n = u32(r.hi - r.lo), spelling = tape.fact_spelling(4, 3), kind = .Comment_Foot})
		p.present += {.Comment_Foot}
	}
	return child_n, true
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

mm_spec :: proc(is_html: bool) -> edit.Markup_Spec {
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
		comment_valid  = nil,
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

// ---------------------------------------------------------------------------
// Synthetic Document builder (thin wrappers over `test/mock_tape`)
// ---------------------------------------------------------------------------

Doc_Builder :: mt.Doc_Builder
db_destroy  :: mt.destroy
db_scalar   :: mt.scalar
db_fact     :: mt.fact

db_init :: proc(b: ^Doc_Builder, fmt: ^tape.Format = nil, alloc := context.allocator) {
	mt.init(b, fmt if fmt != nil else &MOCK_JSON_FMT, {}, alloc)
}

db_doc :: proc(b: ^Doc_Builder) -> tape.Document {
	return mt.doc(b)
}

db_open :: proc(b: ^Doc_Builder, kind: tape.Kind, role := tape.Role.Value) -> tape.Node_Index {
	return mt.open(b, kind, role)
}

db_close :: proc(b: ^Doc_Builder, open_at: tape.Node_Index, children: int) {
	mt.close(b, open_at, children)
}

db_build_table :: proc(b: ^Doc_Builder, headers: []string, rows: [][]string) {
	mt.build_table(b, headers, rows, {
		dups           = .Last,
		unique_keys    = true,
		key_kind       = .Plain,
		cell_kind      = .Plain,
		csv_separators = true,
	})
}

// Keep `math` referenced cleanly for non-finite float helpers.
mock_nan :: proc "contextless" () -> f64 { return math.nan_f64() }
mock_inf :: proc "contextless" (sign: int) -> f64 { return math.inf_f64(sign) }
