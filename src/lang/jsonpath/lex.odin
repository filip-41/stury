package jsonpath

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/query"

// Strict RFC 9535 lexical helpers for whitespace, literals, strings, numbers, member shorthands, and index/slice selectors.

// RFC 9535 §2.1 blank space: ONLY SP (0x20), HTAB (0x09), LF (0x0A), CR (0x0D).
@(private = "file")
is_blank :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

@(private)
skip_s :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	start := p.i
	for p.i < len(p.src) && is_blank(p.src[p.i]) {
		p.i += 1
	}
	return p.i > start
}

@(private)
is_func_name_char :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'
}

@(private)
peek_and_consume_cmp :: proc(p: ^Parser) -> (op: Compare_Op, ok: bool) {
	@(rodata, static)
	OPS := [6]struct { text: string, op: Compare_Op }{{"==", .Eq}, {"!=", .Ne}, {"<=", .Le}, {">=", .Ge}, {"<", .Lt}, {">", .Gt}}
	s := p.src[p.i:]
	for entry in OPS {
		if strings.has_prefix(s, entry.text) {
			p.i += len(entry.text)
			return entry.op, true
		}
	}
	return {}, false
}

@(private = "file")
match_keyword :: proc(s: string) -> (val: query.Value, kw_len: int, ok: bool) {
	@(rodata, static)
	KWS := [3]struct { text: string, val: query.Value }{{"true", query.TRUE}, {"false", query.FALSE}, {"null", query.NULL}}
	for kw in KWS {
		if strings.has_prefix(s, kw.text) {
			n := len(kw.text)
			if n == len(s) || (!is_func_name_char(s[n]) && s[n] != '(') {
				return kw.val, n, true
			}
			return {}, 0, false
		}
	}
	return {}, 0, false
}

@(private)
starts_bare_keyword_literal :: proc(p: ^Parser) -> bool {
	_, _, ok := match_keyword(p.src[p.i:])
	return ok
}

@(private)
starts_literal :: proc(p: ^Parser) -> bool {
	if p.i >= len(p.src) {
		return false
	}
	c := p.src[p.i]
	return c == '"' || c == '\'' || c == '-' || (c >= '0' && c <= '9') || starts_bare_keyword_literal(p)
}

@(private)
parse_literal :: proc(p: ^Parser) -> (val: query.Value, ok: bool) {
	c := p.src[p.i]
	if c == '"' || c == '\'' {
		s := parse_string_literal(p) or_return
		return query.text_borrowed(s), true
	}
	if c == '-' || (c >= '0' && c <= '9') {
		return parse_filter_number(p)
	}
	if kw_val, kw_len, kw_ok := match_keyword(p.src[p.i:]); kw_ok {
		p.i += kw_len
		return kw_val, true
	}
	return {}, fail(p, .Syntax, p.i, "invalid literal")
}

@(private = "file")
parse_filter_number :: proc(p: ^Parser) -> (val: query.Value, ok: bool) {
	start, n := p.i, len(p.src)
	is_int := true
	if p.i < n && p.src[p.i] == '-' {
		p.i += 1
	}
	for p.i < n && p.src[p.i] >= '0' && p.src[p.i] <= '9' {
		p.i += 1
	}
	if p.i < n && p.src[p.i] == '.' {
		is_int = false
		p.i += 1
		for p.i < n && p.src[p.i] >= '0' && p.src[p.i] <= '9' {
			p.i += 1
		}
	}
	if p.i < n && (p.src[p.i] == 'e' || p.src[p.i] == 'E') {
		is_int = false
		p.i += 1
		if p.i < n && (p.src[p.i] == '+' || p.src[p.i] == '-') {
			p.i += 1
		}
		for p.i < n && p.src[p.i] >= '0' && p.src[p.i] <= '9' {
			p.i += 1
		}
	}
	text := p.src[start:p.i]
	b := transmute([]u8)text
	sn, good := spell.number_strict(b, 0, u64(len(b)))
	if !good {
		return {}, fail(p, .Syntax, start, "invalid number literal")
	}
	if is_int {
		if sn.kind == .Int {
			return query.int_value(i64(sn.bits)), true
		}
		// Rare `> i64` / `< min(i64)` integer literal: freeze into `p.arena` so `destroy_program` frees it wholesale.
		h: query.Heap
		query.heap_init(&h, p.arena)
		num, _, st := query.parse_number(&h, text, loose = false)
		if st != .Ok {
			return {}, fail(p, .Memory, start, "out of memory parsing number literal")
		}
		frozen, fst := query.freeze(&h, num)
		if fst != .Ok {
			return {}, fail(p, .Memory, start, "out of memory parsing number literal")
		}
		return frozen, true
	}
	switch sn.kind {
	case .Int:   return query.double_value(f64(i64(sn.bits))), true
	case .Uint:  return query.double_value(f64(sn.bits)), true
	case .Float: return query.double_value(transmute(f64)sn.bits), true
	case .Wide:  return query.double_value(spell.wide_double(b)), true
	}
	return {}, fail(p, .Syntax, start, "invalid number literal")
}

@(private)
parse_member_shorthand :: proc(p: ^Parser) -> (name: string, ok: bool) {
	start, n := p.i, len(p.src)
	if start >= n {
		return "", fail(p, .Syntax, start, "expected member name")
	}
	for first := true; p.i < n; first = false {
		c := p.src[p.i]
		if c < 0x80 {
			if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || (!first && c >= '0' && c <= '9') {
				p.i += 1
				continue
			}
			break
		}
		w := decode_strict_utf8(p.src[p.i:])
		if w == 0 {
			return "", fail(p, .Syntax, p.i, "invalid UTF-8 in member name shorthand")
		}
		p.i += w
	}
	if p.i == start {
		return "", fail(p, .Syntax, start, "expected member name shorthand")
	}
	cloned, cerr := strings.clone(p.src[start:p.i], p.arena)
	if cerr != nil {
		return "", fail(p, .Memory, start, "out of memory cloning member name")
	}
	return cloned, true
}

@(private)
parse_string_literal :: proc(p: ^Parser) -> (out: string, ok: bool) {
	start, quote, n := p.i, p.src[p.i], len(p.src)
	p.i += 1
	run := p.i
	buf: [dynamic]u8
	has_escape := false
	defer if has_escape {
		delete(buf)
	}
	for p.i < n {
		c := p.src[p.i]
		if c == quote {
			raw: string
			if has_escape {
				if p.i > run {
					if _, aerr := append(&buf, p.src[run:p.i]); aerr != nil {
						return "", fail(p, .Memory, start, "out of memory growing string literal")
					}
				}
				raw = string(buf[:])
			} else {
				raw = p.src[run:p.i]
			}
			p.i += 1
			cloned, cerr := strings.clone(raw, p.arena)
			if cerr != nil {
				return "", fail(p, .Memory, start, "out of memory cloning string literal")
			}
			return cloned, true
		}
		if c < 0x20 {
			return "", fail(p, .Syntax, p.i, "unescaped control character in string literal")
		}
		if c == '\\' {
			esc_off := p.i
			if !has_escape {
				b, berr := make([dynamic]u8, 0, max(p.i - run + 32, 32), p.scratch)
				if berr != nil {
					return "", fail(p, .Memory, start, "out of memory allocating string literal buffer")
				}
				buf = b
				has_escape = true
			}
			if p.i > run {
				if _, aerr := append(&buf, p.src[run:p.i]); aerr != nil {
					return "", fail(p, .Memory, esc_off, "out of memory growing string literal")
				}
			}
			if p.i + 1 >= n {
				return "", fail(p, .Syntax, esc_off, "unterminated escape sequence in string literal")
			}
			ec := p.src[p.i + 1]
			aerr: runtime.Allocator_Error
			if ec == '\'' {
				if quote != '\'' {
					return "", fail(p, .Syntax, esc_off, "'\\'' escape is not allowed in double-quoted string")
				}
				_, aerr = append(&buf, '\'')
				p.i += 2
			} else if ec == '"' && quote != '"' {
				return "", fail(p, .Syntax, esc_off, "'\\\"' escape is not allowed in single-quoted string")
			} else {
				r, ew := spell.string_escape(raw_data(p.src[p.i:]), n - p.i)
				if ew == 0 {
					return "", fail(p, .Syntax, esc_off, "invalid escape sequence in string literal")
				}
				bytes, rw := utf8.encode_rune(r)
				_, aerr = append(&buf, ..bytes[:rw])
				p.i += ew
			}
			if aerr != nil {
				return "", fail(p, .Memory, esc_off, "out of memory growing string literal")
			}
			run = p.i
			continue
		}
		if c < 0x80 {
			p.i += 1
		} else {
			w := decode_strict_utf8(p.src[p.i:])
			if w == 0 {
				return "", fail(p, .Syntax, p.i, "invalid UTF-8 in string literal")
			}
			p.i += w
		}
	}
	return "", fail(p, .Syntax, start, "unterminated string literal")
}

@(private = "file")
parse_safe_int :: proc(p: ^Parser) -> (val: i64, ok: bool) {
	start, n := p.i, len(p.src)
	neg := p.i < n && p.src[p.i] == '-'
	if neg {
		p.i += 1
	}
	if p.i >= n {
		return 0, fail(p, .Syntax, start, "expected integer")
	}
	if p.src[p.i] == '0' {
		if neg {
			return 0, fail(p, .Syntax, start, "-0 is not allowed in index or slice selector")
		}
		p.i += 1
		if p.i < n && p.src[p.i] >= '0' && p.src[p.i] <= '9' {
			return 0, fail(p, .Syntax, start, "leading zeros are not allowed in integer")
		}
		return 0, true
	}
	if p.src[p.i] < '1' || p.src[p.i] > '9' {
		return 0, fail(p, .Syntax, start, "expected integer digit")
	}
	acc: i64
	for p.i < n && p.src[p.i] >= '0' && p.src[p.i] <= '9' {
		d := i64(p.src[p.i] - '0')
		if acc > (MAX_SAFE_INT - d) / 10 {
			return 0, fail(p, .Syntax, start, "integer out of RFC 9535 safe range [-(2^53)+1, (2^53)-1]")
		}
		acc = acc * 10 + d
		p.i += 1
	}
	return -acc if neg else acc, true
}

@(private)
parse_index_or_slice :: proc(p: ^Parser) -> (sel: Selector, ok: bool) {
	has_int :: #force_inline proc(p: ^Parser) -> bool {
		return p.i < len(p.src) && (p.src[p.i] == '-' || (p.src[p.i] >= '0' && p.src[p.i] <= '9'))
	}
	sel = {kind = .Slice, step = 1}
	if p.src[p.i] != ':' {
		sel.start = parse_safe_int(p) or_return
		sel.has_start = true
		saved := p.i
		skip_s(p)
		if p.i >= len(p.src) || p.src[p.i] != ':' {
			p.i = saved
			return {kind = .Index, index = sel.start}, true
		}
	}
	p.i += 1
	skip_s(p)
	if has_int(p) {
		sel.end = parse_safe_int(p) or_return
		sel.has_end = true
		skip_s(p)
	}
	if p.i < len(p.src) && p.src[p.i] == ':' {
		p.i += 1
		skip_s(p)
		if has_int(p) {
			sel.step = parse_safe_int(p) or_return
		}
	}
	return sel, true
}

// Decodes one non-ASCII UTF-8 scalar value at `s` (caller ensures `len(s) > 0 && s[0] >= 0x80`); returns width or 0.
@(private = "file")
decode_strict_utf8 :: proc "contextless" (s: string) -> int {
	r, w := utf8.decode_rune_in_string(s)
	return 0 if (r == utf8.RUNE_ERROR && w == 1) else w
}
