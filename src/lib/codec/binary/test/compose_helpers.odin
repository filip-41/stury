package binary_test

import "base:runtime"
import "core:encoding/endian"
import "core:slice"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/codec/binary"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import mt "stury:testkit/mock_tape"

// Mock Binary TLV wire format + parser + `binary.Compose_Spec` for `lib/codec/binary/compose.odin` tests.
//
// Wire encoding:
//   0x00 = null, 0x01 = false, 0x02 = true
//   0x10 + le64 = i64, 0x11 + le64 = u64, 0x12 + le64 = f64
//   0x20 + u8 len + utf8 = string, 0x21 + u8 len + raw = bytes
//   0x30 + u8 n = definite array (head=2), 0x31 + le16 n = wide array head (head=3), 0x3F..0xFF = indefinite array
//   0x40 + u8 n = definite map (head=2),   0x41 + le16 n = wide map head (head=3),   0x4F..0xFF = indefinite map
//   0x50 + u8 tag = tag prefix (2 bytes)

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

mb_spell_value :: proc(_: rawptr, ov: ^edit.Overlay, h: edit.Handle, base_node: tape.Node_Index, verbatim_ok: bool, dropped: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error {
	if h != edit.NO_HANDLE {
		n, ok := edit.get_node(ov, h)
		if !ok {
			return edit.refuse(.Bad_Handle, "bad handle in mb_spell_value")
		}
		base_c := base_node if base_node != tape.NO_NODE else edit.node_base_container(n)
		tlo, ilo: u64 = 0, 0
		if base_c != tape.NO_NODE {
			tlo, ilo, _ = binary.item_span(ov.base, base_c)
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
					mb_spell_value(nil, ov, eh, tape.NO_NODE, verbatim_ok, dropped, out) or_return
				}
			case .Object:
				append(out, MB_MAP, u8(len(n.members))) or_return
				for m in n.members {
					mb_put_str(out, m.key) or_return
					mb_spell_value(nil, ov, m.value, tape.NO_NODE, verbatim_ok, dropped, out) or_return
				}
			case .Base_Ref:
				return mb_spell_value(nil, ov, edit.NO_HANDLE, n.val.base_ref, verbatim_ok, dropped, out)
			}
			return nil
		}
		if base_c != tape.NO_NODE {
			bn := ov.base.nodes[base_c]
			if bn.kind < .Array {
				_, item_lo, item_hi := binary.item_span(ov.base, base_c)
				append(out, ..ov.base.src[item_lo:item_hi]) or_return
				return nil
			}
		}
	}
	if base_node != tape.NO_NODE {
		tags_lo, _, item_hi := binary.item_span(ov.base, base_node)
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

mb_spec :: proc(fmt: ^tape.Format, flags: binary.Compose_Flags) -> binary.Compose_Spec {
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
