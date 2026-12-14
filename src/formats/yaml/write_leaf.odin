package yaml

import "base:intrinsics"
import "core:math"
import "core:strconv"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Document writer leaf, key, style-preservation, and number formatting helpers over `Layout`.

// Bitmask classes for `plain_direct_body`: 1 = always bad (`\t`, `#`); 2 = colon (`:`);
// 4 = flow indicator (`,`, `[`, `]`, `{`, `}`); 8 = UTF-8 special lead (`0xc2`, `0xe2`, `0xef`).
@(private = "file", rodata)
PLAIN_DIRECT_CLASS := [256]u8 {
	'\t' = 1, '#' = 1,
	':' = 2,
	',' = 4, '[' = 4, ']' = 4, '{' = 4, '}' = 4,
	0xc2 = 8, 0xe2 = 8, 0xef = 8,
}

@(private = "file")
plain_direct_body :: #force_inline proc(l: ^Layout, node: tape.Node_Index, flow: bool) -> (span: []u8, ok: bool) #no_bounds_check {
	if !l.plain_fast { return nil, false }
	n := l.w.nodes[node]
	if n.kind != .String || (n.spelling & tape.TEXT_STYLE) != 0 || (n.spelling & tape.SPELLING_DECODE != 0) || n.n == 0 { return nil, false }
	ascii := (n.spelling & tape.SPELLING_ASCII) != 0
	if l.opts.ascii && !ascii { return nil, false }
	s := tape.span_bytes(l.w.doc, n.lo, n.n)
	if s[0] == ' ' || s[len(s) - 1] == ' ' || s[0] == '!' { return nil, false }
	if l.dialect != .Failsafe && RESOLVABLE_LEAD[s[0]] != 0 && classify(s) != .Text { return nil, false }
	if len(s) >= 3 && (string(s[:3]) == "---" || string(s[:3]) == "...") { return nil, false }
	mask := u8(3) | (u8(4) if flow else 0) | (u8(8) if !ascii else 0)
	for b, i in s {
		if c := PLAIN_DIRECT_CLASS[b] & mask; c != 0 {
			if c != 2 { return nil, false }
			if i + 1 == len(s) || s[i + 1] == ' ' || (flow && is_flow_indicator(s[i + 1])) { return nil, false }
		}
	}
	return s, true
}

@(private = "file")
put_single_quoted_fast :: #force_inline proc(out: ^write.Out, body: string) #no_bounds_check {
	if len(body) + 2 <= write.ROOM_MAX {
		if p := write.room(out, len(body) + 2); p != nil {
			p[0] = '\''
			copy(p[1:1 + len(body)], body)
			p[1 + len(body)] = '\''
			out.cursor += len(body) + 2
		}
		return
	}
	write.put_byte(out, '\''); put_str(out, body); write.put_byte(out, '\'')
}

@(private)
put_key :: proc(l: ^Layout, key, val: tape.Node_Index, flow: bool) -> (explicit, ok: bool) {
	if intrinsics.expect(key == tape.NO_NODE, false) { return put_cell_key(l, flow) }
	n := l.w.nodes[key]
	if n.kind > .Plain || (l.dialect == .Failsafe && n.kind != .String && n.kind != .Plain) {
		return false, refuse(l, key, .No_Spelling)
	}
	if n.kind == .Bytes {
		tag_str := "!!binary"
		if l.commented && l.own {
			for f in tape.facts_of(l.w.doc, key) {
				if f.kind == .Tag && tag_str == "!!binary" { tag_str = string(tape.span_bytes(l.w.doc, f.lo, f.n)) }
				if f.kind != .Style && f.kind != .Tag { l.skipped += {f.kind} }
			}
		}
		encoded: string
		bok: bool
		if l.own || n.role == .Key { encoded, bok = write.text_of(&l.w, key) } else { encoded, bok = write.bytes_base64(&l.w, key) }
		if !bok { return false, false }
		explicit = len(tag_str) + 1 + max(len(encoded), 2) > KEY_MAX
		if explicit { put_str(l.out, "? ") }
		put_str(l.out, tag_str)
		write.put_byte(l.out, ' ')
		put_scalar(l.out, encoded, .Plain if len(encoded) > 0 else .Double, false)
		return explicit, true
	}
	has_tag := false
	if l.commented && l.own {
		for f in tape.facts_of(l.w.doc, key) {
			if f.kind == .Tag { has_tag = true }
			if f.kind != .Style { l.skipped += {f.kind} }
		}
	}
	// Non-string keys (`.Null`, `.False`, `.True`, `.Number`) stay plain so YAML does not re-read them as `.String`.
	if n.kind < .Bytes {
		text: string
		#partial switch n.kind {
		case .Null:  text = "null"
		case .False: text = "false"
		case .True:  text = "true"
		case .Number:
			if nv, is_num := tape.node_number(l.w.doc, key); is_num && nv.kind == .Float {
				f := transmute(f64)nv.bits
				if math.is_nan(f) || math.is_inf(f) {
					if l.dialect == .Json { return false, refuse(l, key, .No_Spelling) }
					text = ".nan" if math.is_nan(f) else ("-.inf" if f < 0 else ".inf")
				}
			}
			if len(text) == 0 {
				tok: bool
				text, tok = write.text_of(&l.w, key)
				if !tok { return false, false }
			}
		}
		explicit = len(text) > KEY_MAX
		if explicit { put_str(l.out, "? ") }
		put_str(l.out, text)
		return explicit, true
	}
	if !l.sort && !has_tag && n.n <= KEY_MAX {
		if span, fast := plain_direct_body(l, key, flow); fast { write.put(l.out, span); return false, true }
		if body, whole := single_quoted_body(l, key); whole && len(body) + 2 <= KEY_MAX { put_single_quoted_fast(l.out, body); return false, true }
	}
	text, tok := write.text_of(&l.w, key)
	if !tok { return false, false }
	explicit = len(text) > KEY_MAX
	if explicit { put_str(l.out, "? ") }
	keeps := tape.Style.None
	if l.own {
		if !has_tag && n.kind == .String && (n.spelling & tape.TEXT_STYLE) == 0 {
			if (l.dialect == .Yaml_1_1 && text == "<<" && val != tape.NO_NODE && (l.w.nodes[val].kind >= .Array || has_fact(l, val, .Alias))) ||
				(!l.opts.sort_keys && (l.dialect == .Failsafe || (l.dialect != .Yaml_1_1 && classify(transmute([]u8)text) == .Text))) {
				keeps = .Plain
			}
		} else if !l.opts.sort_keys {
			if has_tag {
				if n.kind == .String && text_style_of(n.spelling) != .Plain { keeps = text_style_of(n.spelling) }
			} else {
				keeps = text_style_of(n.spelling)
			}
		}
	} else if l.styled {
		keeps = kept_scalar_style(tape.style(l.w.doc, key))
	}
	shape, valid := shape_of(text, Place{flow = flow, key = true, ascii = l.opts.ascii, keeps = keeps})
	if !valid { return false, refuse(l, key, .No_Spelling) }
	if shape == .Plain && explicit { shape = .Single }
	put_scalar(l.out, text, shape, l.opts.ascii)
	return explicit, true
}

@(private = "file", cold)
put_cell_key :: #force_no_inline proc(l: ^Layout, flow: bool) -> (explicit, ok: bool) {
	text: string
	if l.cell_named {
		text = l.cell_name
	} else {
		tok: bool
		text, tok = write.text_of_token(&l.w, l.cell_key)
		if !tok { return false, false }
	}
	explicit = len(text) > KEY_MAX
	if explicit { put_str(l.out, "? ") }
	shape, valid := shape_of(text, Place{flow = flow, key = true, ascii = l.opts.ascii})
	if !valid { return false, refuse(l, l.cell_at, .No_Spelling) }
	if shape == .Plain && explicit { shape = .Single }
	put_scalar(l.out, text, shape, l.opts.ascii)
	return explicit, true
}

@(private)
kept_flow :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	if l.own {
		return is_flow(l.w.doc, l.w.nodes[node]) && !holds_inner_fact(l.w.doc, node)
	}
	if l.styled && tape.style(l.w.doc, node) == .Flow {
		return !holds_inner_fact(l.w.doc, node)
	}
	return false
}

@(private = "file")
holds_inner_fact :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index) -> bool #no_bounds_check {
	if doc.present & tape.COMMENTS == {} || len(doc.facts) == 0 { return false }
	end := tape.node_after(doc, node)
	lo, hi := 0, len(doc.facts)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if doc.facts[mid].node <= node {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for i := lo; i < len(doc.facts) && doc.facts[i].node < end; i += 1 {
		if doc.facts[i].kind in tape.COMMENTS { return true }
	}
	return false
}

@(private = "file")
kept_scalar_style :: proc "contextless" (st: tape.Style) -> tape.Style {
	#partial switch st {
	case .Single, .Double, .Literal, .Folded:
		return st
	case .Multiline_Double, .Multiline_Single:
		return .Literal
	}
	return .None
}

@(private)
kept_style :: proc(l: ^Layout, node: tape.Node_Index) -> tape.Style {
	if l.own {
		return text_style_of(l.w.nodes[node].spelling)
	}
	if l.styled {
		return kept_scalar_style(tape.style(l.w.doc, node))
	}
	return .None
}

@(private = "file", cold)
leaf_yaml11_adjust :: #force_no_inline proc "contextless" (text: string, keeps: tape.Style, tagged: bool) -> (tape.Style, bool) {
	if !tagged && keeps == .Plain && reads_as_other(text) {
		return .None, false
	}
	return keeps, tagged
}

@(private)
put_leaf :: proc(l: ^Layout, node: tape.Node_Index, k: tape.Kind, flow, key: bool, ind: int, tagged: bool) -> (ended: bool, ok: bool) {
	if l.dialect == .Failsafe && k != .String && k != .Plain { return false, refuse(l, node, .No_Spelling) }
	#partial switch k {
	case .String, .Plain:
		if k == .String {
			if span, fast := plain_direct_body(l, node, flow); fast { write.put(l.out, span); return false, true }
			if body, whole := single_quoted_body(l, node); whole { put_single_quoted_fast(l.out, body); return false, true }
		}
		text, tok := write.text_of(&l.w, node)
		if !tok { return false, false }
		keeps := kept_style(l, node)
		is_tagged := tagged
		if intrinsics.expect(l.dialect == .Yaml_1_1, false) {
			keeps, is_tagged = leaf_yaml11_adjust(text, keeps, is_tagged)
		}
		shape, valid := shape_of(text, Place{flow = flow, key = key, block = l.pretty && !flow && !key, ascii = l.opts.ascii, keeps = keeps, tagged = is_tagged})
		if !valid { return false, refuse(l, node, .No_Spelling) }
		if shape == .Literal || shape == .Folded { put_block(l.out, text, shape, ind if ind > 0 else l.step); return true, true }
		put_scalar(l.out, text, shape, l.opts.ascii)
	case .Number: return put_number(l, node, flow, ind, tagged)
	case .True:   put_str(l.out, own_word(l, node, "true"))
	case .False:  put_str(l.out, own_word(l, node, "false"))
	case .Null:   put_str(l.out, own_word(l, node, "null"))
	case .Bytes:
		encoded, bok := write.bytes_base64(&l.w, node)
		if !bok { return false, false }
		if !tagged { put_str(l.out, "!!binary ") }
		put_scalar(l.out, encoded, .Plain if len(encoded) > 0 else .Double, false)
	case:
		return false, refuse(l, node, .No_Spelling)
	}
	return false, true
}

@(private = "file", cold)
verbatim_number_ok :: #force_no_inline proc "contextless" (dialect: tape.Yaml_Dialect, nk: Number_Spelling, span: []u8) -> bool #no_bounds_check {
	if dialect == .Core {
		#partial switch nk {
		case .Inf, .Nan: return true
		case .Hex:       return len(span) > 2 && span[0] == '0' && span[1] == 'x' && !has_underscore(span)
		case .Octal:     return len(span) > 2 && span[0] == '0' && span[1] == 'o' && !has_underscore(span)
		case .Binary:    return false
		case .Decimal:   return !has_underscore(span)
		}
		return false
	}
	if dialect == .Yaml_1_1 {
		#partial switch nk {
		case .Inf, .Nan, .Hex, .Binary: return true
		case .Octal:
			s := span[1:] if len(span) > 0 && (span[0] == '+' || span[0] == '-') else span
			return len(s) > 1 && s[0] == '0' && s[1] != 'o'
		case .Decimal:
			s := span[1:] if len(span) > 0 && (span[0] == '+' || span[0] == '-') else span
			if len(s) > 1 && s[0] == '0' {
				for b in s[1:] { if b == '.' || b == 'e' || b == 'E' { return true } }
				return false
			}
			return true
		}
		return false
	}
	return false
}

@(private)
yaml_radix_spec :: proc "contextless" (dialect: tape.Yaml_Dialect, st: tape.Style) -> (prefix: string, base: int, ok: bool) {
	if dialect == .Core {
		#partial switch st {
		case .Hex:   return "0x", 16, true
		case .Octal: return "0o", 8, true
		}
	} else if dialect == .Yaml_1_1 {
		#partial switch st {
		case .Hex:    return "0x", 16, true
		case .Octal:  return "0", 8, true
		case .Binary: return "0b", 2, true
		}
	}
	return "", 0, false
}

@(private = "file", cold)
put_tagged_own_number :: #force_no_inline proc(l: ^Layout, at: tape.Node_Index, nk: Number_Spelling, flow: bool, ind: int) -> (handled, ended, ok: bool) {
	doc := l.w.doc
	n := l.w.nodes[at]
	text: string
	tok: bool
	dec_buf: [512]u8 = ---
	if number_is_quoted(nk) || number_is_block(nk) {
		span := tape.span_bytes(doc, n.lo, n.n)
		if len(span) <= len(dec_buf) {
			o := Decoded{buf = dec_buf[:]}
			_ = stream_number_scalar_bytes(span, n.spelling, &o, decoded_emit)
			text, tok = string(dec_buf[:o.n]), !o.over
		}
	} else {
		text, tok = write.text_of(&l.w, at)
		if !tok { return true, false, false }
	}
	if tok && (l.fast_core || nk == .Plain || verbatim_number_ok(l.dialect, nk, transmute([]u8)text)) {
		keeps := text_style_of(n.spelling) if (number_is_quoted(nk) || number_is_block(nk)) else .None
		if shape, valid := shape_of(text, Place{flow = flow, block = l.pretty && !flow, ascii = l.opts.ascii, keeps = keeps, tagged = true}); valid {
			if shape == .Literal || shape == .Folded {
				put_block(l.out, text, shape, ind if ind > 0 else l.step)
				return true, true, true
			}
			put_scalar(l.out, text, shape, l.opts.ascii)
			return true, false, true
		}
	}
	return false, false, true
}

@(private = "file")
put_number :: proc(l: ^Layout, at: tape.Node_Index, flow: bool, ind: int, tagged: bool) -> (ended, ok: bool) {
	doc := l.w.doc
	n := l.w.nodes[at]
	if l.own {
		nk := Number_Spelling(n.spelling & tape.NUMBER_KIND)
		if (l.fast_core || nk == .Plain) && !number_is_quoted(nk) && !number_is_block(nk) {
			if span := tape.span_bytes(doc, n.lo, n.n); len(span) > 0 { write.put(l.out, span); return false, true }
		}
		if !l.fast_core && !number_is_quoted(nk) && !number_is_block(nk) {
			if span := tape.span_bytes(doc, n.lo, n.n); len(span) > 0 && verbatim_number_ok(l.dialect, nk, span) {
				write.put(l.out, span)
				return false, true
			}
		}
		if intrinsics.expect(tagged && (l.dialect == .Core || l.dialect == .Yaml_1_1 || nk == .Plain), false) {
			if handled, is_end, tok := put_tagged_own_number(l, at, nk, flow, ind); handled {
				return is_end, tok
			}
		}
	}
	buf: [write.NUMBER_ROOM]u8 = ---
	nv, _ := tape.node_number(doc, at)
	if nv.kind == .Float {
		f := transmute(f64)nv.bits
		if math.is_nan(f) || math.is_inf(f) {
			if s, nok := write.number_text(&l.w, at, &buf); nok && tape.is_json_number(transmute([]u8)s) {
				put_str(l.out, s)
				return false, true
			}
			if l.w.err != nil { return false, false }
			if l.dialect == .Json { return false, refuse(l, at, .No_Spelling) }
			put_str(l.out, ".nan" if math.is_nan(f) else ("-.inf" if f < 0 else ".inf"))
			return false, true
		}
	}
	if prefix, base, rok := yaml_radix_spec(l.dialect, tape.style(doc, at) if l.styled else .None); rok && (nv.kind == .Uint || nv.kind == .Int && i64(nv.bits) >= 0) {
		put_str(l.out, prefix)
		put_str(l.out, strconv.write_bits(buf[:], nv.bits, base, false, 64, "0123456789abcdef", {}))
		return false, true
	}
	s, nok := write.number_text(&l.w, at, &buf)
	if !nok { return false, refuse(l, at, .No_Spelling) }
	put_str(l.out, s)
	return false, true
}

@(private = "file")
single_quoted_body :: #force_inline proc(l: ^Layout, node: tape.Node_Index) -> (string, bool) {
	if !l.own || l.opts.ascii { return "", false }
	n := l.w.nodes[node]
	if n.kind == .String && (n.spelling & tape.TEXT_STYLE) == tape.text_style_bits(.Single) && n.spelling & tape.SPELLING_DECODE == 0 && n.spelling & tape.SPELLING_ASCII != 0 {
		return string(tape.span_bytes(l.w.doc, n.lo, n.n)), true
	}
	return "", false
}

@(private = "file", cold)
own_word_v11 :: #force_no_inline proc(l: ^Layout, node: tape.Node_Index, word: string) -> string #no_bounds_check {
	n := l.w.nodes[node]
	if (n.spelling & tape.TEXT_STYLE) == 0 && n.spelling & tape.SPELLING_DECODE == 0 {
		if span := tape.span_bytes(l.w.doc, n.lo, n.n); len(span) > 0 {
			if l.dialect == .Yaml_1_1 || n.kind == .Null ||
				(n.kind == .True && (span[0] == 't' || span[0] == 'T')) ||
				(n.kind == .False && (span[0] == 'f' || span[0] == 'F')) {
				return string(span)
			}
		}
	}
	return word
}

@(private = "file")
own_word :: proc(l: ^Layout, node: tape.Node_Index, word: string) -> string #no_bounds_check {
	if l.fast_core {
		n := l.w.nodes[node]
		if (n.spelling & tape.TEXT_STYLE) == 0 && n.spelling & tape.SPELLING_DECODE == 0 {
			if span := tape.span_bytes(l.w.doc, n.lo, n.n); len(span) > 0 { return string(span) }
		}
		return word
	}
	if intrinsics.expect(l.own && (l.dialect == .Core || l.dialect == .Yaml_1_1), false) {
		return own_word_v11(l, node, word)
	}
	return word
}
