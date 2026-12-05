package yaml

import "base:intrinsics"
import "core:bytes"
import "core:math"
import "core:strconv"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// How a YAML string or key is spelled: plain when safe under both YAML 1.2 Core Schema and YAML 1.1 readers,
// single-quoted when free of control escapes or line breaks, literal/folded block when multi-line in a block context,
// and double-quoted otherwise.

@(private)
Shape :: enum u8 { Plain, Single, Double, Literal, Folded }

@(private)
Text_Facts :: struct { escapes, line_ends, tab, invalid: bool }

@(private)
Place :: struct {
	flow, key, block, ascii, tagged: bool,
	keeps:                           tape.Style,
}

@(private, rodata)
SAFE_PLAIN := [256]bool {
	'a' ..= 'z' = true, 'A' ..= 'Z' = true, '0' ..= '9' = true,
	'_' = true, '.' = true, '/' = true, '-' = true, '+' = true, '=' = true, ' ' = true, '(' = true, ')' = true, '$' = true, '~' = true, ';' = true,
}

@(private, rodata)
DOUBLE_ESC := [128]u8 {
	'"' = '"', '\\' = '\\', '\n' = 'n', '\t' = 't', '\r' = 'r',
	0 = '0', 7 = 'a', 8 = 'b', 11 = 'v', 12 = 'f', 27 = 'e',
}

@(private)
put_str :: #force_inline proc(out: ^write.Out, s: string) { write.put(out, transmute([]u8)s) }

@(private)
put_run :: #force_inline proc(out: ^write.Out, n: int, c: u8) #no_bounds_check {
	if n <= 0 { return }
	if c == ' ' && n + 7 <= write.ROOM_MAX {
		p := write.room(out, n + 7)
		SPACES :: u64(0x2020_2020_2020_2020)
		for at := 0; at < n; at += 8 { intrinsics.unaligned_store((^u64)(p[at:]), SPACES) }
		out.cursor += n
		return
	}
	put_run_slow(out, n, c)
}

@(private = "file", cold)
put_run_slow :: #force_no_inline proc(out: ^write.Out, n: int, c: u8) {
	buf: [128]u8 = c
	left := n
	for left > len(buf) { write.put(out, buf[:]); left -= len(buf) }
	write.put(out, buf[:left])
}

@(private)
put_hex_escape :: proc(out: ^write.Out, prefix: string, code: u32, digits: int) {
	hex := "0123456789abcdef"
	put_str(out, prefix)
	if digits <= 0 { return }
	buf: [8]u8
	for i := digits - 1; i >= 0; i -= 1 { buf[i] = hex[(code >> uint((digits - 1 - i) * 4)) & 0xF] }
	write.put(out, buf[:digits])
}

@(private)
printable :: #force_inline proc "contextless" (r: rune) -> bool {
	if r < 0xa0 { return r >= 0x20 && r < 0x7f }
	if r == 0x2028 || r == 0x2029 || r == 0xfeff { return false }
	return r <= 0xd7ff || r >= 0xe000 && r <= 0xfffd || r >= 0x10000
}

@(private)
facts_of_text :: proc "contextless" (s: string, ascii: bool) -> (f: Text_Facts) #no_bounds_check {
	for i := 0; i < len(s); {
		c := s[i]
		if c < 0x80 {
			switch {
			case c == '\n':             f.line_ends = true
			case c == '\t':             f.tab = true
			case c < 0x20 || c == 0x7f: f.escapes = true
			}
			i += 1
		} else {
			r, width := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && width <= 1 { f.invalid = true; return }
			if ascii || !printable(r) { f.escapes = true }
			i += width
		}
	}
	return
}

@(private)
plain_fits :: proc "contextless" (s: string, flow: bool) -> bool #no_bounds_check {
	if len(s) == 0 || s[0] == ' ' || s[len(s) - 1] == ' ' || s[len(s) - 1] == ':' { return false }
	switch s[0] {
	case ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`': return false
	case '-', '?', ':':
		if len(s) == 1 || s[1] == ' ' || flow && is_flow_indicator(s[1]) { return false }
	}
	if len(s) >= 3 && (s[:3] == "---" || s[:3] == "...") { return false }
	for i in 0 ..< len(s) {
		switch s[i] {
		case ':':                   if i + 1 < len(s) && (s[i + 1] == ' ' || flow && is_flow_indicator(s[i + 1])) { return false }
		case '#':                   if s[i - 1] == ' ' { return false }
		case ',', '[', ']', '{', '}': if flow { return false }
		}
	}
	return true
}

@(private)
plainly_safe :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) == 0 || s[len(s) - 1] == ' ' { return false }
	switch s[0] {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '/':
	case: return false
	}
	for c in transmute([]u8)s { if !SAFE_PLAIN[c] { return false } }
	return true
}

@(private)
reads_as_other :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) > 0 && s[0] | 0x20 >= 'a' && s[0] | 0x20 <= 'z' {
		switch s[0] | 0x20 {
		case 'y', 'n', 'o', 't', 'f': if len(s) > 5 { return false }
		case: return false
		}
	}
	if classify(transmute([]u8)s) != .Text { return true }
	if len(s) <= 5 {
		lower: [5]u8
		for c, i in transmute([]u8)s { lower[i] = c | 0x20 if c >= 'A' && c <= 'Z' else c }
		switch string(lower[:len(s)]) {
		case "y", "n", "yes", "no", "on", "off", "true", "false", "null", "=", "<<": return true
		}
	}
	return looks_numeric_11(s) || looks_timestamp(s)
}

@(private)
digit_run :: proc "contextless" (s: string, from: int) -> int #no_bounds_check {
	i := from
	for i < len(s) && (s[i] >= '0' && s[i] <= '9' || s[i] == '_') { i += 1 }
	return i
}

@(private)
looks_numeric_11 :: proc "contextless" (s: string) -> bool #no_bounds_check {
	i := 1 if len(s) > 0 && (s[0] == '-' || s[0] == '+') else 0
	if i >= len(s) { return false }
	if s[i] == '0' && i + 1 < len(s) {
		switch s[i + 1] | 0x20 {
		case 'b', 'x', 'o': return i + 2 < len(s)
		}
	}
	at := digit_run(s, i)
	if (at > i && s[i] == '_') || (at == i && s[i] != '.') { return false }
	if at < len(s) && s[at] == ':' {
		for at < len(s) && s[at] == ':' {
			next := at + 1
			for next < len(s) && next < at + 3 && s[next] >= '0' && s[next] <= '9' { next += 1 }
			if next == at + 1 { return false }
			at = next
		}
		if at < len(s) && s[at] == '.' { return digit_run(s, at + 1) == len(s) }
		return at == len(s)
	}
	if at == len(s) { return true }
	if s[at] == '.' {
		at = digit_run(s, at + 1)
		if at == len(s) { return true }
	}
	if s[at] | 0x20 != 'e' { return false }
	at += 1
	if at < len(s) && (s[at] == '-' || s[at] == '+') { at += 1 }
	if at >= len(s) || s[at] < '0' || s[at] > '9' { return false }
	for at < len(s) && s[at] >= '0' && s[at] <= '9' { at += 1 }
	return at == len(s)
}

@(private)
looks_timestamp :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) < 8 || s[4] != '-' { return false }
	for c in transmute([]u8)s[:4] { if c < '0' || c > '9' { return false } }
	at := 5
	for at < len(s) && at < 7 && s[at] >= '0' && s[at] <= '9' { at += 1 }
	return at > 5 && at + 1 < len(s) && s[at] == '-' && s[at + 1] >= '0' && s[at + 1] <= '9'
}

@(private)
block_fits :: proc "contextless" (s: string, f: Text_Facts, place: Place) -> bool #no_bounds_check {
	if !place.block || place.key || place.flow || f.escapes || len(s) == 0 || s[0] == ' ' || s[0] == '\n' || s[0] == '\t' { return false }
	body := s
	for len(body) > 0 && body[len(body) - 1] == '\n' { body = body[:len(body) - 1] }
	if len(body) == 0 { return false }
	line_start := 0
	for i in 0 ..= len(body) {
		if i == len(body) || body[i] == '\n' {
			blank := i > line_start
			for c in transmute([]u8)body[line_start:i] { blank &&= c == ' ' || c == '\t' }
			if blank { return false }
			line_start = i + 1
		}
	}
	return true
}

@(private)
shape_of :: proc "contextless" (s: string, place: Place) -> (shape: Shape, valid_utf8: bool) {
	if (place.keeps == .None || place.keeps == .Plain) && plainly_safe(s) && !reads_as_other(s) { return .Plain, true }
	f := facts_of_text(s, place.ascii)
	if f.invalid { return .Double, false }
	#partial switch place.keeps {
	case .Plain:
		if !f.escapes && !f.line_ends && !f.tab && plain_fits(s, place.flow) && (place.key || place.tagged || classify(transmute([]u8)s) == .Text) {
			return .Plain, true
		}
	case .Single:
		return .Single if !f.escapes && !f.line_ends else .Double, true
	case .Double:
		return .Double, true
	case .Literal:
		if block_fits(s, f, place) { return .Literal, true }
	case .Folded:
		if block_fits(s, f, place) { return .Folded, true }
	}
	switch {
	case len(s) == 0:                                                                                               return .Double, true
	case !f.escapes && !f.line_ends && !f.tab && plain_fits(s, place.flow) && (place.tagged || !reads_as_other(s)): return .Plain, true
	case f.line_ends && block_fits(s, f, place):                                                                    return .Literal, true
	case !f.escapes && !f.line_ends:                                                                                return .Single, true
	}
	return .Double, true
}

@(private)
put_single :: proc(out: ^write.Out, s: string) {
	write.put_byte(out, '\'')
	run := 0
	for i in 0 ..< len(s) {
		if s[i] == '\'' { put_str(out, s[run:i + 1]); write.put_byte(out, '\''); run = i + 1 }
	}
	put_str(out, s[run:])
	write.put_byte(out, '\'')
}

@(private)
put_double :: proc(out: ^write.Out, s: string, ascii: bool) {
	write.put_byte(out, '"')
	run := 0
	for i := 0; i < len(s); {
		c := s[i]
		escape: string
		width, digits, code := 1, 0, u32(c)
		if c < 0x80 {
			if ch := DOUBLE_ESC[c]; ch != 0 {
				put_str(out, s[run:i])
				write.put_byte(out, '\\')
				write.put_byte(out, ch)
				i += 1
				run = i
				continue
			}
			if c >= 0x20 && c < 0x7f { i += 1; continue }
			escape, digits = `\x`, 2
		} else {
			r, w := utf8.decode_rune_in_string(s[i:])
			width = w
			switch {
			case r == 0x85:                   escape = `\N`
			case r == 0xa0 && ascii:          escape = `\_`
			case r == 0x2028:                 escape = `\L`
			case r == 0x2029:                 escape = `\P`
			case !ascii && printable(r):      i += w; continue
			case r > 0xffff:                  escape, digits, code = `\U`, 8, u32(r)
			case r > 0xff:                    escape, digits, code = `\u`, 4, u32(r)
			case:                             escape, digits, code = `\x`, 2, u32(r)
			}
		}
		put_str(out, s[run:i])
		put_hex_escape(out, escape, code, digits)
		i += width
		run = i
	}
	put_str(out, s[run:])
	write.put_byte(out, '"')
}

@(private)
put_scalar :: proc(out: ^write.Out, s: string, shape: Shape, ascii: bool) {
	switch shape {
	case .Plain, .Literal, .Folded: put_str(out, s)
	case .Single:                   put_single(out, s)
	case .Double:                   put_double(out, s, ascii)
	}
}

@(private)
put_block :: proc(out: ^write.Out, s: string, shape: Shape, ind: int) {
	body := s
	for len(body) > 0 && body[len(body) - 1] == '\n' { body = body[:len(body) - 1] }
	ends := len(s) - len(body)
	write.put_byte(out, '>' if shape == .Folded else '|')
	if ends == 0 { write.put_byte(out, '-') } else if ends > 1 { write.put_byte(out, '+') }
	write.put_byte(out, '\n')
	rest, spaced := body, true
	for {
		cut := bytes.index_byte(transmute([]u8)rest, '\n')
		line := rest[:cut] if cut >= 0 else rest
		if len(line) > 0 {
			if shape == .Folded {
				if !spaced && line[0] != ' ' && line[0] != '\t' { write.put_byte(out, '\n') }
				spaced = line[0] == ' ' || line[0] == '\t'
			}
			put_run(out, ind, ' ')
			put_str(out, line)
		}
		write.put_byte(out, '\n')
		if cut < 0 { break }
		rest = rest[cut + 1:]
	}
	for _ in 1 ..< ends { write.put_byte(out, '\n') }
}

@(private)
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
	for b, i in s {
		if b == '\t' || b == '#' || (flow && is_flow_indicator(b)) { return nil, false }
		if b == ':' && (i + 1 == len(s) || s[i + 1] == ' ' || (flow && is_flow_indicator(s[i + 1]))) { return nil, false }
		if !ascii && (b == 0xc2 || b == 0xe2 || b == 0xef) { return nil, false }
	}
	return s, true
}

@(private)
put_single_quoted_fast :: #force_inline proc(out: ^write.Out, body: string) #no_bounds_check {
	if len(body) + 2 <= write.ROOM_MAX {
		p := write.room(out, len(body) + 2)
		p[0] = '\''
		copy(p[1:1 + len(body)], body)
		p[1 + len(body)] = '\''
		out.cursor += len(body) + 2
		return
	}
	write.put_byte(out, '\''); put_str(out, body); write.put_byte(out, '\'')
}

@(private)
put_key :: proc(l: ^Layout, key: tape.Node_Index, flow: bool) -> (explicit, ok: bool) {
	if intrinsics.expect(key == tape.NO_NODE, false) { return put_cell_key(l, flow) }
	n := l.w.nodes[key]
	if n.kind > .Plain || (l.dialect == .Failsafe && n.kind != .String && n.kind != .Plain) {
		return false, refuse(l, key, .No_Spelling)
	}
	if l.dialect == .Json && n.kind == .Number {
		if nv, is_num := tape.node_number(l.w.doc, key); is_num && nv.kind == .Float {
			f := transmute(f64)nv.bits
			if math.is_nan(f) || math.is_inf(f) { return false, refuse(l, key, .No_Spelling) }
		}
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
	if !l.sort && !has_tag && n.n <= KEY_MAX {
		if span, fast := plain_direct_body(l, key, flow); fast { write.put(l.out, span); return false, true }
		if body, whole := single_quoted_body(l, key); whole && len(body) + 2 <= KEY_MAX { put_single_quoted_fast(l.out, body); return false, true }
	}
	text, tok := write.text_of(&l.w, key)
	if !tok { return false, false }
	explicit = len(text) > KEY_MAX
	if explicit { put_str(l.out, "? ") }
	keeps := tape.Style.None
	if l.own && !l.opts.sort_keys {
		if has_tag {
			if n.kind == .String && text_style_of(n.spelling) != .Plain { keeps = text_style_of(n.spelling) }
		} else if n.kind == .Number {
			keeps = text_style_of(n.spelling) if number_is_quoted(Number_Spelling(n.spelling & tape.NUMBER_KIND)) else .Plain
		} else if n.kind == .String && (n.spelling & tape.TEXT_STYLE) == 0 {
			if l.dialect == .Failsafe || (l.dialect != .Yaml_1_1 && classify(transmute([]u8)text) == .Text) { keeps = .Plain }
		} else {
			keeps = text_style_of(n.spelling)
		}
	} else if !l.own && l.styled {
		keeps = kept_scalar_style(tape.style(l.w.doc, key))
	}
	shape, valid := shape_of(text, Place{flow = flow, key = true, ascii = l.opts.ascii, keeps = keeps})
	if !valid { return false, refuse(l, key, .No_Spelling) }
	if shape == .Plain && explicit { shape = .Single }
	put_scalar(l.out, text, shape, l.opts.ascii)
	return explicit, true
}

@(private, cold)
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
	if l.own { return is_flow(l.w.doc, l.w.nodes[node]) }
	if l.styled && tape.style(l.w.doc, node) == .Flow {
		return !holds_inner_fact(l.w.doc, node)
	}
	return false
}

@(private)
holds_inner_fact :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index) -> bool #no_bounds_check {
	if len(doc.facts) == 0 { return false }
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

@(private)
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
	case .Number: return false, put_number(l, node, flow, ind, tagged)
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

@(private)
put_number :: proc(l: ^Layout, at: tape.Node_Index, flow: bool, ind: int, tagged: bool) -> bool {
	doc := l.w.doc
	n := l.w.nodes[at]
	if l.own {
		nk := Number_Spelling(n.spelling & tape.NUMBER_KIND)
		if (l.fast_core || nk == .Plain) && !number_is_quoted(nk) && !number_is_block(nk) {
			if span := tape.span_bytes(doc, n.lo, n.n); len(span) > 0 { write.put(l.out, span); return true }
		}
		if !l.fast_core && !number_is_quoted(nk) && !number_is_block(nk) {
			if span := tape.span_bytes(doc, n.lo, n.n); len(span) > 0 && verbatim_number_ok(l.dialect, nk, span) {
				write.put(l.out, span)
				return true
			}
		}
		if tagged && (l.dialect == .Core || l.dialect == .Yaml_1_1 || nk == .Plain) {
			text := write.text_of(&l.w, at) or_return
			if l.fast_core || nk == .Plain || verbatim_number_ok(l.dialect, nk, transmute([]u8)text) {
				keeps := text_style_of(n.spelling) if (number_is_quoted(nk) || number_is_block(nk)) else .None
				if shape, valid := shape_of(text, Place{flow = flow, block = l.pretty && !flow, ascii = l.opts.ascii, keeps = keeps, tagged = true}); valid {
					if shape == .Literal || shape == .Folded { put_block(l.out, text, shape, ind if ind > 0 else l.step) } else { put_scalar(l.out, text, shape, l.opts.ascii) }
					return true
				}
			}
		}
	}
	buf: [write.NUMBER_ROOM]u8 = ---
	nv, _ := tape.node_number(doc, at)
	if nv.kind == .Float {
		f := transmute(f64)nv.bits
		if math.is_nan(f) || math.is_inf(f) {
			if s, ok := write.number_text(&l.w, at, &buf); ok && tape.is_json_number(transmute([]u8)s) {
				put_str(l.out, s)
				return true
			}
			if l.w.err != nil { return false }
			if l.dialect == .Json { return refuse(l, at, .No_Spelling) }
			put_str(l.out, ".nan" if math.is_nan(f) else ("-.inf" if f < 0 else ".inf"))
			return true
		}
	}
	if prefix, base, rok := yaml_radix_spec(l.dialect, tape.style(doc, at) if l.styled else .None); rok && (nv.kind == .Uint || nv.kind == .Int && i64(nv.bits) >= 0) {
		put_str(l.out, prefix)
		put_str(l.out, strconv.write_bits(buf[:], nv.bits, base, false, 64, "0123456789abcdef", {}))
		return true
	}
	s, ok := write.number_text(&l.w, at, &buf)
	if !ok { return refuse(l, at, .No_Spelling) }
	put_str(l.out, s)
	return true
}

@(private)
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

@(private)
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
