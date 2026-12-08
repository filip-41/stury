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
	s := p.src[p.i:]
	OPS := [6]struct { text: string, op: Compare_Op }{{"==", .Eq}, {"!=", .Ne}, {"<=", .Le}, {">=", .Ge}, {"<", .Lt}, {">", .Gt}}
	for entry in OPS {
		if strings.has_prefix(s, entry.text) {
			p.i += len(entry.text)
			return entry.op, true
		}
	}
	return {}, false
}

@(private)
starts_bare_keyword_literal :: proc(p: ^Parser) -> bool {
	s := p.src[p.i:]
	kw_len := 4 if (strings.has_prefix(s, "true") || strings.has_prefix(s, "null")) else (5 if strings.has_prefix(s, "false") else 0)
	return kw_len > 0 && (kw_len == len(s) || (!is_func_name_char(s[kw_len]) && s[kw_len] != '('))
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
	s := p.src[p.i:]
	switch {
	case strings.has_prefix(s, "true"):  p.i += 4; return query.TRUE, true
	case strings.has_prefix(s, "false"): p.i += 5; return query.FALSE, true
	case strings.has_prefix(s, "null"):  p.i += 4; return query.NULL, true
	}
	fail(p, .Syntax, p.i, "invalid literal")
	return {}, false
}

@(private = "file")
parse_filter_number :: proc(p: ^Parser) -> (val: query.Value, ok: bool) {
	start, n := p.i, len(p.src)
	if p.i < n && p.src[p.i] == '-' {
		p.i += 1
	}
	if p.i >= n {
		return {}, fail(p, .Syntax, start, "invalid number literal")
	}
	if p.src[p.i] == '0' {
		p.i += 1
		if p.i < n && p.src[p.i] >= '0' && p.src[p.i] <= '9' {
			return {}, fail(p, .Syntax, start, "leading zeros are not allowed in number literal")
		}
	} else if p.src[p.i] >= '1' && p.src[p.i] <= '9' {
		for p.i < n && p.src[p.i] >= '0' && p.src[p.i] <= '9' {
			p.i += 1
		}
	} else {
		return {}, fail(p, .Syntax, start, "expected digit in number literal")
	}
	if p.i < n && p.src[p.i] == '.' {
		p.i += 1
		fs := p.i
		for p.i < n && p.src[p.i] >= '0' && p.src[p.i] <= '9' {
			p.i += 1
		}
		if p.i == fs {
			return {}, fail(p, .Syntax, p.i, "expected digit after decimal point in number literal")
		}
	}
	if p.i < n && (p.src[p.i] == 'e' || p.src[p.i] == 'E') {
		p.i += 1
		if p.i < n && (p.src[p.i] == '+' || p.src[p.i] == '-') {
			p.i += 1
		}
		es := p.i
		for p.i < n && p.src[p.i] >= '0' && p.src[p.i] <= '9' {
			p.i += 1
		}
		if p.i == es {
			return {}, fail(p, .Syntax, p.i, "expected digit in number exponent")
		}
	}
	if !p.prog.has_heap {
		query.heap_init(&p.prog.const_heap, p.prog.allocator)
		p.prog.has_heap = true
	}
	num, good, st := query.parse_number(&p.prog.const_heap, p.src[start:p.i], loose = false)
	if st != .Ok {
		return {}, fail(p, .Memory, start, "out of memory parsing number literal")
	}
	if !good {
		return {}, fail(p, .Syntax, start, "invalid number literal")
	}
	frozen, fst := query.freeze(&p.prog.const_heap, num)
	if fst != .Ok {
		return {}, fail(p, .Memory, start, "out of memory parsing number literal")
	}
	return frozen, true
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
		r, w := decode_strict_utf8(p.src[p.i:])
		if w == 0 || !is_scalar_value(r) {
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
	// Fast path for unescaped string literals (avoids scratch buffer allocation).
	body_start := p.i
	has_escape := false
	for p.i < n {
		c := p.src[p.i]
		if c == quote {
			body := p.src[body_start:p.i]
			p.i += 1
			cloned, cerr := strings.clone(body, p.arena)
			if cerr != nil {
				return "", fail(p, .Memory, start, "out of memory cloning string literal")
			}
			return cloned, true
		}
		if c < 0x20 {
			return "", fail(p, .Syntax, p.i, "unescaped control character in string literal")
		}
		if c == '\\' {
			has_escape = true
			break
		}
		if c < 0x80 {
			p.i += 1
		} else {
			r, w := decode_strict_utf8(p.src[p.i:])
			if w == 0 || !is_scalar_value(r) {
				return "", fail(p, .Syntax, p.i, "invalid UTF-8 in string literal")
			}
			p.i += w
		}
	}
	if !has_escape {
		return "", fail(p, .Syntax, start, "unterminated string literal")
	}

	prefix := p.src[body_start:p.i]
	buf, berr := make([dynamic]u8, len(prefix), max(len(prefix) + 32, 32), p.scratch)
	if berr != nil {
		return "", fail(p, .Memory, start, "out of memory allocating string literal buffer")
	}
	defer delete(buf)
	copy(buf[:], prefix)

	for p.i < n {
		c := p.src[p.i]
		if c == quote {
			p.i += 1
			cloned, cerr := strings.clone(string(buf[:]), p.arena)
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
			p.i += 1
			if p.i >= n {
				return "", fail(p, .Syntax, esc_off, "unterminated escape sequence in string literal")
			}
			ec := p.src[p.i]
			p.i += 1
			aerr: runtime.Allocator_Error
			switch ec {
			case 'b':  _, aerr = append(&buf, '\b')
			case 'f':  _, aerr = append(&buf, '\f')
			case 'n':  _, aerr = append(&buf, '\n')
			case 'r':  _, aerr = append(&buf, '\r')
			case 't':  _, aerr = append(&buf, '\t')
			case '/', '\\': _, aerr = append(&buf, ec)
			case '"', '\'':
				if ec != quote {
					return "", fail(p, .Syntax, esc_off, "'\\\"' escape is not allowed in single-quoted string" if ec == '"' else "'\\'' escape is not allowed in double-quoted string")
				}
				_, aerr = append(&buf, ec)
			case 'u':
				if p.i + 4 > n {
					return "", fail(p, .Syntax, esc_off, "invalid \\uXXXX escape sequence")
				}
				u1, uok := spell.hex4(raw_data(p.src[p.i:]))
				if !uok {
					return "", fail(p, .Syntax, esc_off, "invalid \\uXXXX escape sequence")
				}
				p.i += 4
				if spell.low_surrogate(u1) {
					return "", fail(p, .Syntax, esc_off, "unexpected lone low surrogate in string literal")
				}
				cp := rune(u1)
				if spell.high_surrogate(u1) {
					if p.i + 6 > n || p.src[p.i] != '\\' || p.src[p.i + 1] != 'u' {
						return "", fail(p, .Syntax, esc_off, "lone high surrogate without matching low surrogate")
					}
					u2, u2ok := spell.hex4(raw_data(p.src[p.i + 2:]))
					if !u2ok || !spell.low_surrogate(u2) {
						return "", fail(p, .Syntax, esc_off, "invalid low surrogate after high surrogate")
					}
					p.i += 6
					cp = spell.surrogate_pair(u1, u2)
				}
				bytes, w := utf8.encode_rune(cp)
				_, aerr = append(&buf, ..bytes[:w])
			case:
				return "", fail(p, .Syntax, esc_off, "invalid escape sequence in string literal")
			}
			if aerr != nil {
				return "", fail(p, .Memory, esc_off, "out of memory growing string literal")
			}
			continue
		}
		if c < 0x80 {
			if _, aerr := append(&buf, c); aerr != nil {
				return "", fail(p, .Memory, p.i, "out of memory growing string literal")
			}
			p.i += 1
		} else {
			r, w := decode_strict_utf8(p.src[p.i:])
			if w == 0 || !is_scalar_value(r) {
				return "", fail(p, .Syntax, p.i, "invalid UTF-8 in string literal")
			}
			if _, aerr := append(&buf, p.src[p.i:p.i + w]); aerr != nil {
				return "", fail(p, .Memory, p.i, "out of memory growing string literal")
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
			sel.has_step = true
		}
	}
	return sel, true
}

@(private = "file")
decode_strict_utf8 :: proc "contextless" (s: string) -> (r: rune, w: int) {
	if len(s) == 0 {
		return 0, 0
	}
	if s[0] < 0x80 {
		return rune(s[0]), 1
	}
	r, w = utf8.decode_rune_in_string(s)
	if (r == utf8.RUNE_ERROR && w == 1) || !is_scalar_value(r) {
		return 0, 0
	}
	return r, w
}

@(private = "file")
is_scalar_value :: #force_inline proc "contextless" (r: rune) -> bool {
	return r >= 0 && r <= 0x10FFFF && !(r >= 0xD800 && r <= 0xDFFF)
}
