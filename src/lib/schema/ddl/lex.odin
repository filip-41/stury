// SQL DDL lexer: case-insensitive keywords, `--`, nested `/* ... */`, and MySQL `#` comments, `'...'`, `E'...'`,
// `N'...'`, and `$tag$...$tag$` strings, `"ident"` / `` `ident` `` / `[ident]` quoted identifiers, numbers, and
// operators. An operator the parser does not model is one `Op` token, so a statement the parser skips never fails on it.
#+vet !unused-imports
package ddl

import "base:runtime"
import "core:simd"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

@(private)
Token_Kind :: enum u8 {
	Eof, Error, Ident, Quoted_Ident, String, Number,
	LParen, RParen, LBracket, RBracket, Comma, Semi, Dot, Empty_Brackets,
	Eq, Neq, Lt, Lte, Gt, Gte,
	Plus, Minus, Star, Slash, Percent, Concat, Cast, Op,
}

@(private)
Quote_Escape :: enum u8 {
	None,
	Pg,
	MySQL,
}

// `lo` and `hi` bound the token's bytes, a quoted token's without its quotes. An error's line and column are counted
// from `lo` when the error is made.
@(private)
Token :: struct {
	lo:         u32,
	hi:         u32,
	kind:       Token_Kind,
	quote:      u8,
	escape:     Quote_Escape,
	has_escape: bool,
}

@(private)
Lexer :: struct {
	src:         []u8,
	pos:         int,
	err_msg:     string, // why the last `.Error` token, which starts where the error is, was refused
	backslashes: bool, // a backticked name was read, so the text is MySQL's, whose strings escape with a backslash
}

@(private)
lexer_init :: proc "contextless" (l: ^Lexer, src: []u8) {
	l^ = {src = src, pos = spell.bom_length(src)}
}

@(private = "file")
lexer_match :: proc "contextless" (l: ^Lexer, c: u8) -> bool {
	if l.pos < len(l.src) && l.src[l.pos] == c {
		l.pos += 1
		return true
	}
	return false
}

@(private = "file")
lexer_fail :: proc "contextless" (l: ^Lexer, offset: int, msg: string) -> Token {
	l.err_msg = msg
	return Token{kind = .Error, lo = u32(offset), hi = u32(l.pos)}
}

// Bit 0: identifier start (`a-z`, `A-Z`, `_`, `$`, `>= 0x80`). Bit 1: identifier continuation (start + `0-9`).
@(private = "file", rodata)
IDENT_CLASS := [256]u8{
	'$'           = 3,
	'0' ..= '9'   = 2,
	'A' ..= 'Z'   = 3,
	'_'           = 3,
	'a' ..= 'z'   = 3,
	0x80 ..= 0xFF = 3,
}

@(private = "file")
is_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return IDENT_CLASS[c] & 1 != 0
}

@(private)
is_ident_cont :: #force_inline proc "contextless" (c: u8) -> bool {
	return IDENT_CLASS[c] != 0
}

@(private = "file")
is_digit :: #force_inline proc "contextless" (c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private)
is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || (c >= '\t' && c <= '\r')
}

// `#` starts a MySQL line comment after a backtick (MySQL mode), or when not following an expression
// operand (start of input/BOM/line, or after `,`/`;`) unless followed by `>` (PostgreSQL `#>` / `#>>`).
@(private)
is_hash_comment :: proc "contextless" (l: ^Lexer, pos: int) -> bool {
	if l.backslashes {
		return true
	}
	src := l.src
	if pos + 1 < len(src) && src[pos + 1] == '>' {
		return false
	}
	i := pos - 1
	for i >= 0 && (src[i] == ' ' || src[i] == '\t') {
		i -= 1
	}
	return i < 0 || src[i] == '\n' || src[i] == '\r' || src[i] == ',' || src[i] == ';' || (i == 2 && spell.bom_length(src) == 3)
}

@(private)
string_escape :: #force_inline proc "contextless" (src: []u8, quote_pos: int, backslashes: bool) -> Quote_Escape {
	if quote_pos > 0 && src[quote_pos - 1] | 0x20 == 'e' && (quote_pos == 1 || !is_ident_cont(src[quote_pos - 2])) {
		return .Pg
	}
	return .MySQL if backslashes else .None
}

// Right after a name or a `]`, as in `ARRAY[1]` and `int[3][3]`, a `[` opens elements or a dimension, elsewhere a
// quoted identifier.
@(private)
is_bracket_ident_start :: #force_inline proc "contextless" (src: []u8, pos: int) -> bool {
	return pos == 0 || !(is_ident_cont(src[pos - 1]) || src[pos - 1] == ']')
}

// Skips whitespace and comments, and gives the offset of a block comment that does not end, or -1.
@(private)
skip_ws_and_comments :: proc "contextless" (l: ^Lexer) -> (fail_at: int) {
	src := l.src
	p := raw_data(src)
	n := len(src)
	pos := l.pos
	#no_bounds_check for pos < n {
		c := p[pos]
		if is_ws(c) {
			pos += 1
			continue
		}
		if c == '-' && pos + 1 < n && p[pos + 1] == '-' {
			pos += 2
			for pos < n && p[pos] != '\n' {
				pos += 1
			}
			continue
		}
		if c == '#' && is_hash_comment(l, pos) {
			l.pos = pos + 1
			lexer_skip_line(l)
			pos = l.pos
			continue
		}
		if c == '/' && pos + 1 < n && p[pos + 1] == '*' {
			off := pos
			pos += 2
			depth := 1
			for pos < n && depth > 0 {
				if pos + 1 < n && p[pos] == '/' && p[pos + 1] == '*' {
					depth += 1
					pos += 2
				} else if pos + 1 < n && p[pos] == '*' && p[pos + 1] == '/' {
					depth -= 1
					pos += 2
				} else {
					pos += 1
				}
			}
			if depth > 0 {
				l.pos = pos
				l.err_msg = "unterminated block comment"
				return off
			}
			continue
		}
		break
	}
	l.pos = pos
	return -1
}

@(private)
lexer_next :: proc "contextless" (l: ^Lexer) -> Token {
	src := l.src
	p := raw_data(src)
	n := len(src)
	pos := l.pos
	#no_bounds_check for pos < n && is_ws(p[pos]) {
		pos += 1
	}
	l.pos = pos
	if pos >= n {
		return Token{kind = .Eof, lo = u32(pos), hi = u32(pos)}
	}
	c := p[pos]
	if (c == '-' || c == '/') && pos + 1 < n && (p[pos + 1] == '-' || p[pos + 1] == '*') {
		if at := skip_ws_and_comments(l); at >= 0 {
			return Token{kind = .Error, lo = u32(at), hi = u32(l.pos)}
		}
		pos = l.pos
		if pos >= n {
			return Token{kind = .Eof, lo = u32(pos), hi = u32(pos)}
		}
		c = p[pos]
	}

	if is_ident_start(c) {
		if c == '$' {
			if tok, ok := scan_dollar_quoted(l, pos); ok {
				return tok
			}
		} else if (c | 0x20 == 'e' || c | 0x20 == 'n') && pos + 1 < n && p[pos + 1] == '\'' {
			l.pos = pos + 1
			return scan_quoted(l, '\'', pos, .String, string_escape(src, pos + 1, l.backslashes))
		}
		end := pos + 1
		#no_bounds_check for end < n && is_ident_cont(p[end]) {
			end += 1
		}
		l.pos = end
		return Token{kind = .Ident, lo = u32(pos), hi = u32(end)}
	}
	if c == '\'' {
		return scan_quoted(l, '\'', pos, .String, .MySQL if l.backslashes else .None)
	}
	if c == '"' || c == '`' {
		l.backslashes ||= c == '`'
		return scan_quoted(l, c, pos, .Quoted_Ident, .None)
	}
	if is_digit(c) || (c == '.' && pos + 1 < n && is_digit(p[pos + 1])) {
		return scan_number(l, pos)
	}
	if c == '[' {
		if pos + 1 < n && p[pos + 1] == ']' {
			l.pos = pos + 2
			return Token{kind = .Empty_Brackets, lo = u32(pos), hi = u32(pos + 2)}
		}
		if !is_bracket_ident_start(src, pos) {
			l.pos = pos + 1
			return Token{kind = .LBracket, lo = u32(pos), hi = u32(pos + 1)}
		}
		return scan_quoted(l, ']', pos, .Quoted_Ident, .None)
	}

	l.pos = pos + 1
	kind: Token_Kind
	switch c {
	case '(': kind = .LParen
	case ')': kind = .RParen
	case ']': kind = .RBracket
	case ',': kind = .Comma
	case ';': kind = .Semi
	case '.': kind = .Dot
	case '=': kind = .Eq
	case '+': kind = .Plus
	case '-': kind = .Minus
	case '*': kind = .Star
	case '/': kind = .Slash
	case '%': kind = .Percent
	case '<':
		kind = .Lte if lexer_match(l, '=') else (.Neq if lexer_match(l, '>') else .Lt)
	case '>':
		kind = .Gte if lexer_match(l, '=') else .Gt
	case '!':
		kind = .Neq if lexer_match(l, '=') else .Op
	case '|':
		kind = .Concat if lexer_match(l, '|') else .Op
	case ':':
		kind = .Cast if lexer_match(l, ':') else .Op
	case '#':
		if is_hash_comment(l, pos) {
			l.pos = pos
			if at := skip_ws_and_comments(l); at >= 0 {
				return Token{kind = .Error, lo = u32(at), hi = u32(l.pos)}
			}
			return lexer_next(l)
		}
		kind = .Op
	case:
		kind = .Op
	}
	return Token{kind = kind, lo = u32(pos), hi = u32(l.pos)}
}

@(private)
scan_quoted :: proc "contextless" (l: ^Lexer, close: u8, pos: int, kind: Token_Kind, escape: Quote_Escape) -> Token {
	src := l.src
	p := raw_data(src)
	n := len(src)
	open := p[l.pos]
	cur := l.pos + 1
	content_lo := u32(cur)
	has_escape := false

	if escape == .None {
		when !kernel.NO_SIMD {
			V :: #simd[16]u8
			cv := V(close)
		}
		#no_bounds_check for cur < n {
			when !kernel.NO_SIMD {
				for cur + 16 <= n {
					m := simd.lanes_eq(kernel.load16(p[cur:]), cv)
					if kernel.any_lane16(m) {
						cur += int(kernel.first_lane16(m))
						break
					}
					cur += 16
				}
			}
			for cur < n && p[cur] != close {
				cur += 1
			}
			if cur >= n {
				break
			}
			cur += 1
			if cur < n && p[cur] == close {
				has_escape = true
				cur += 1
				continue
			}
			l.pos = cur
			return Token{kind = kind, lo = content_lo, hi = u32(cur - 1), quote = open, escape = escape, has_escape = has_escape}
		}
	} else {
		when !kernel.NO_SIMD {
			V :: #simd[16]u8
			cv := V(close)
			bv := V('\\')
		}
		#no_bounds_check for cur < n {
			when !kernel.NO_SIMD {
				for cur + 16 <= n {
					v := kernel.load16(p[cur:])
					m := simd.bit_or(simd.lanes_eq(v, cv), simd.lanes_eq(v, bv))
					if kernel.any_lane16(m) {
						cur += int(kernel.first_lane16(m))
						break
					}
					cur += 16
				}
			}
			for cur < n {
				ch := p[cur]
				if ch == close || ch == '\\' {
					break
				}
				cur += 1
			}
			if cur >= n {
				break
			}
			ch := p[cur]
			cur += 1
			if ch == '\\' {
				has_escape = true
				if cur < n {
					cur += 1
					continue
				}
				break
			}
			if cur < n && p[cur] == close {
				has_escape = true
				cur += 1
				continue
			}
			l.pos = cur
			return Token{kind = kind, lo = content_lo, hi = u32(cur - 1), quote = open, escape = escape, has_escape = has_escape}
		}
	}
	l.pos = n
	return lexer_fail(l, pos, "unterminated string literal" if kind == .String else "unterminated quoted identifier")
}

// A PostgreSQL dollar-quoted string, `$tag$...$tag$` with an empty or identifier tag, or false when `$` at `pos` opens
// none, as in a `$1` parameter.
@(private)
scan_dollar_quoted :: proc "contextless" (l: ^Lexer, pos: int) -> (Token, bool) {
	end := pos + 1
	for end < len(l.src) && l.src[end] != '$' && (is_ident_start(l.src[end]) || (end > pos + 1 && is_digit(l.src[end]))) {
		end += 1
	}
	if end >= len(l.src) || l.src[end] != '$' {
		return {}, false
	}
	tag := l.src[pos:end + 1]
	l.pos = end + 1
	content_lo := l.pos
	if rel := kernel.index_bytes(l.src[l.pos:], tag); rel >= 0 {
		hi := l.pos + rel
		l.pos = hi + len(tag)
		return Token{kind = .String, lo = u32(content_lo), hi = u32(hi), quote = '$'}, true
	}
	l.pos = len(l.src)
	return lexer_fail(l, pos, "unterminated dollar-quoted string"), true
}

@(private = "file")
scan_number :: proc "contextless" (l: ^Lexer, pos: int) -> Token {
	if l.src[pos] == '0' && pos + 2 < len(l.src) && (l.src[pos + 1] == 'x' || l.src[pos + 1] == 'X') && spell.HEX_NIBBLE[l.src[pos + 2]] != 0xff {
		l.pos = pos + 2
		for l.pos < len(l.src) && spell.HEX_NIBBLE[l.src[l.pos]] != 0xff {
			l.pos += 1
		}
		return Token{kind = .Number, lo = u32(pos), hi = u32(l.pos)}
	}
	for l.pos < len(l.src) && is_digit(l.src[l.pos]) {
		l.pos += 1
	}
	if lexer_match(l, '.') {
		for l.pos < len(l.src) && is_digit(l.src[l.pos]) {
			l.pos += 1
		}
	}
	if l.pos < len(l.src) && (l.src[l.pos] == 'e' || l.src[l.pos] == 'E') {
		l.pos += 1
		if l.pos < len(l.src) && (l.src[l.pos] == '+' || l.src[l.pos] == '-') {
			l.pos += 1
		}
		exp_start := l.pos
		for l.pos < len(l.src) && is_digit(l.src[l.pos]) {
			l.pos += 1
		}
		if l.pos == exp_start {
			return lexer_fail(l, pos, "malformed numeric exponent")
		}
	}
	return Token{kind = .Number, lo = u32(pos), hi = u32(l.pos)}
}

@(private)
token_raw :: proc "contextless" (src: []u8, tok: Token) -> string {
	return string(src[tok.lo:tok.hi])
}

@(private)
ascii_eq_fold :: #force_inline proc "contextless" (a, b: string) -> bool {
	return spell.ascii_eq_fold(a, b)
}

// Compares `a` case-insensitively against an already-uppercase ASCII string `upper`.
@(private)
ascii_eq_upper :: proc "contextless" (a, upper: string) -> bool {
	if len(a) != len(upper) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		if ca >= 'a' && ca <= 'z' { ca -= 32 }
		if ca != upper[i] {
			return false
		}
	}
	return true
}

@(private)
token_is_kw :: proc "contextless" (src: []u8, tok: Token, kw: string) -> bool {
	if tok.kind != .Ident || int(tok.hi - tok.lo) != len(kw) {
		return false
	}
	#no_bounds_check return ascii_eq_upper(string(src[tok.lo:tok.hi]), kw)
}

// The text of a string or quoted name, a view into `src` when it holds no escape.
@(private)
decode_quoted :: proc(src: []u8, tok: Token, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	raw := src[tok.lo:tok.hi]
	if !tok.has_escape {
		return string(raw), nil
	}
	close := u8(']') if tok.quote == '[' else tok.quote
	buf, err := make([]u8, len(raw), allocator)
	if err != nil || len(buf) < len(raw) {
		delete(buf, allocator)
		return "", err if err != nil else .Out_Of_Memory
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
