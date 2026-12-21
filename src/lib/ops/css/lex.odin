package css

import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// CSS Syntax Level 3 lexical primitives for the selector compiler: identifiers, quoted strings,
// and hex/character escape decoding.

@(private)
is_name_byte :: #force_inline proc "contextless" (c: u8) -> bool {
	return c - 'a' < 26 || c - 'A' < 26 || c - '0' < 10 || c == '-' || c == '_' || c >= 0x80
}

// Whether an escape starts at byte `k` past the reader: a backslash not followed by a line end.
@(private)
escape_at :: proc "contextless" (p: ^Parser, k: int) -> bool {
	return peek(p, k) == '\\' && peek(p, k + 1) != '\n' && peek(p, k + 1) != '\r' && peek(p, k + 1) != '\f'
}

// Whether an identifier starts at the reader.
@(private)
ident_starts :: proc "contextless" (p: ^Parser) -> bool {
	k := 1 if peek(p) == '-' else 0
	c := peek(p, k)
	if k == 1 && c == '-' {
		return true
	}
	return c - 'a' < 26 || c - 'A' < 26 || c == '_' || c >= 0x80 || (p.at + k < len(p.src) && c == 0) || escape_at(p, k)
}

// Whether a name character or an escape sits `k` bytes past the reader.
@(private)
name_continues_at :: #force_inline proc "contextless" (p: ^Parser, k: int) -> bool {
	return p.at + k < len(p.src) && (is_name_byte(p.src[p.at + k]) || p.src[p.at + k] == 0) || escape_at(p, k)
}

// The name characters and escapes at the reader, decoded into the selector's text.
@(private)
parse_name :: proc(p: ^Parser) -> (r: Run, ok: bool) {
	lo := len(p.sel.text)
	for {
		seg := p.at
		for p.at < len(p.src) && is_name_byte(p.src[p.at]) {
			p.at += 1
		}
		if p.at > seg {
			if _, err := append(&p.sel.text, ..transmute([]u8)p.src[seg:p.at]); err != nil {
				return {}, no_memory(p)
			}
		}
		if p.at < len(p.src) && p.src[p.at] == 0 {
			if _, err := append(&p.sel.text, spell.REPLACEMENT[0], spell.REPLACEMENT[1], spell.REPLACEMENT[2]); err != nil {
				return {}, no_memory(p)
			}
			p.at += 1
			continue
		}
		if !escape_at(p, 0) {
			break
		}
		put_escape(p) or_return
	}
	if u64(len(p.sel.text)) > u64(max(u32)) {
		return {}, no_memory(p)
	}
	return {u32(lo), u32(len(p.sel.text) - lo)}, true
}

// A quoted string, its escapes decoded and an escaped line end dropped. A line end in it is a fault.
@(private)
parse_string :: proc(p: ^Parser) -> (r: Run, ok: bool) {
	quote := p.src[p.at]
	p.at += 1
	lo := len(p.sel.text)
	for {
		seg := p.at
		for p.at < len(p.src) {
			c := p.src[p.at]
			if c == quote || c == '\\' || c == '\n' || c == '\r' || c == '\f' || c == 0 {
				break
			}
			p.at += 1
		}
		if p.at > seg {
			if _, err := append(&p.sel.text, ..transmute([]u8)p.src[seg:p.at]); err != nil {
				return {}, no_memory(p)
			}
		}
		if p.at >= len(p.src) {
			return {}, refuse(p, p.at, .Syntax)
		}
		switch p.src[p.at] {
		case quote:
			p.at += 1
			if u64(len(p.sel.text)) > u64(max(u32)) {
				return {}, no_memory(p)
			}
			return {u32(lo), u32(len(p.sel.text) - lo)}, true
		case 0:
			if _, err := append(&p.sel.text, spell.REPLACEMENT[0], spell.REPLACEMENT[1], spell.REPLACEMENT[2]); err != nil {
				return {}, no_memory(p)
			}
			p.at += 1
		case '\n', '\r', '\f':
			return {}, refuse(p, p.at, .Syntax)
		case '\\':
			if next := peek(p, 1); next == '\n' || next == '\f' {
				p.at += 2
			} else if next == '\r' {
				p.at += 3 if peek(p, 2) == '\n' else 2
			} else if p.at + 1 < len(p.src) {
				put_escape(p) or_return
			} else {
				p.at += 1
			}
		}
	}
}

// Decodes the escape at the reader into up to 4 UTF-8 bytes: up to six hex digits and one white space after them
// (U+FFFD for zero, a surrogate or past U+10FFFF), or the byte after the backslash as it stands.
@(private)
scan_escape :: proc "contextless" (p: ^Parser) -> (bytes: [4]u8, n: int) {
	p.at += 1
	if p.at >= len(p.src) {
		return utf8.encode_rune(utf8.RUNE_ERROR)
	}
	cp: u32
	digits := 0
	for digits < 6 && p.at < len(p.src) {
		v := u32(spell.HEX_NIBBLE[p.src[p.at]])
		if v > 15 {
			break
		}
		cp = cp * 16 + v
		digits += 1
		p.at += 1
	}
	if digits == 0 {
		b := p.src[p.at]
		p.at += 1
		if b == 0 {
			return utf8.encode_rune(utf8.RUNE_ERROR)
		}
		return {b, 0, 0, 0}, 1
	}
	if p.at + 1 < len(p.src) && p.src[p.at] == '\r' && p.src[p.at + 1] == '\n' {
		p.at += 2
	} else if p.at < len(p.src) && kernel.is_markup_ws(p.src[p.at]) {
		p.at += 1
	}
	if cp == 0 {
		cp = u32(utf8.RUNE_ERROR)
	}
	return utf8.encode_rune(rune(cp))
}

@(private = "file")
put_escape :: proc(p: ^Parser) -> bool {
	b, n := scan_escape(p)
	_, err := append(&p.sel.text, ..b[:n])
	return err == nil || no_memory(p)
}
