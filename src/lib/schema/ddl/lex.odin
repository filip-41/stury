// SQL DDL lexer wrappers over `stury:lib/base/spell`'s shared SQL lexer plus DDL quoted-string decoding.
package ddl

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/schema/rules"

@(private) Token_Kind :: spell.Sql_Token_Kind
@(private) Quote_Escape :: spell.Sql_Quote_Escape
@(private) Token :: spell.Sql_Token
@(private) Lexer :: spell.Sql_Lexer

@(private)
lexer_init :: #force_inline proc "contextless" (l: ^Lexer, src: []u8) {
	spell.sql_lexer_init(l, src, .Ddl)
}

@(private)
is_ident_cont :: #force_inline proc "contextless" (c: u8) -> bool {
	return spell.sql_is_ident_cont(c)
}

@(private)
is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return spell.sql_is_ws(c)
}

@(private)
is_hash_comment :: #force_inline proc "contextless" (l: ^Lexer, pos: int) -> bool {
	return spell.sql_is_hash_comment(l, pos)
}

@(private)
string_escape :: #force_inline proc "contextless" (src: []u8, quote_pos: int, backslashes: bool) -> Quote_Escape {
	return spell.sql_string_escape(src, quote_pos, backslashes)
}

@(private)
is_bracket_ident_start :: #force_inline proc "contextless" (src: []u8, pos: int) -> bool {
	return spell.sql_is_bracket_ident_start(src, pos)
}

@(private)
skip_ws_and_comments :: #force_inline proc "contextless" (l: ^Lexer) -> int {
	return spell.sql_skip_ws_impl(l, .Ddl)
}

@(private)
lexer_next :: #force_inline proc "contextless" (l: ^Lexer) -> Token {
	return spell.sql_lexer_next_dialect(l, .Ddl)
}

@(private)
lexer_skip_line :: #force_inline proc "contextless" (l: ^Lexer) {
	spell.sql_lexer_skip_line(l)
}

@(private)
scan_quoted :: #force_inline proc "contextless" (l: ^Lexer, close: u8, pos: int, kind: Token_Kind, escape: Quote_Escape) -> Token {
	return spell.sql_scan_quoted(l, close, pos, kind, escape)
}

@(private)
scan_dollar_quoted :: #force_inline proc "contextless" (l: ^Lexer, pos: int) -> (Token, bool) {
	return spell.sql_scan_dollar_quoted(l, pos)
}

@(private)
ascii_eq_fold :: #force_inline proc "contextless" (a, b: string) -> bool {
	return spell.ascii_eq_fold(a, b)
}

@(private)
token_raw :: proc "contextless" (src: []u8, tok: Token) -> string {
	return string(src[tok.lo:tok.hi])
}

@(private)
token_is_kw :: proc "contextless" (src: []u8, tok: Token, kw: string) -> bool {
	return tok.kind == .Ident && ascii_eq_fold(token_raw(src, tok), kw)
}

// The text of a string or quoted name, a view into `src` when it holds no escape.
@(private)
decode_quoted :: proc(src: []u8, tok: Token, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	raw := src[tok.lo:tok.hi]
	if !tok.has_escape {
		return string(raw), nil
	}
	close := u8(']') if tok.quote == '[' else tok.quote
	buf, err := rules.make_slice_checked(u8, len(raw), allocator)
	if err != nil {
		return "", err
	}
	mysql := tok.escape == .MySQL
	n := 0
	for i := 0; i < len(raw); {
		if tok.escape != .None && raw[i] == '\\' && i + 1 < len(raw) {
			i += 2
			switch raw[i - 1] {
			case 'n':  buf[n] = '\n'
			case 'r':  buf[n] = '\r'
			case 't':  buf[n] = '\t'
			case 'b':  buf[n] = '\b'
			case 'f':  buf[n] = '\f'
			case '%', '_':
				// MySQL keeps the backslash, so a `LIKE` reads the character as literal.
				if mysql {
					buf[n] = '\\'
					n += 1
				}
				buf[n] = raw[i - 1]
			case 'Z':
				buf[n] = 0x1A if mysql else 'Z'
			case '0' ..= '7':
				if mysql {
					buf[n] = 0 if raw[i - 1] == '0' else raw[i - 1]
					break
				}
				v, used := escape_digits(raw[i - 1:], 8, 3)
				buf[n] = u8(v)
				i += used - 1
			case 'x', 'u', 'U':
				width := 2 if raw[i - 1] == 'x' else 4 if raw[i - 1] == 'u' else 8
				v, used := escape_digits(raw[i:], 16, 0 if mysql else width)
				if used == 0 {
					buf[n] = raw[i - 1]
				} else if raw[i - 1] == 'x' {
					buf[n] = u8(v)
				} else {
					bytes, size := utf8.encode_rune(rune(v))
					n += copy(buf[n:], bytes[:size]) - 1
				}
				i += used
			case:      buf[n] = raw[i - 1]
			}
		} else if raw[i] == close && i + 1 < len(raw) && raw[i + 1] == close {
			buf[n] = close
			i += 2
		} else {
			buf[n] = raw[i]
			i += 1
		}
		n += 1
	}
	return string(buf[:n]), nil
}

// The value of up to `width` digits in `base` at the start of `s`, and how many it read.
@(private = "file")
escape_digits :: proc "contextless" (s: []u8, base: u32, width: int) -> (v: u32, used: int) {
	for used < min(width, len(s)) {
		d := u32(spell.HEX_NIBBLE[s[used]])
		if d >= base {
			return
		}
		v = v * base + d
		used += 1
	}
	return
}
