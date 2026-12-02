// SQL DDL lexer: case-insensitive keywords, `--` and nested `/* ... */` comments, `'...'` and `$tag$...$tag$`
// strings, `"ident"` / `` `ident` `` / `[ident]` quoted identifiers, numbers, and operators. An operator the parser
// does not model is one `Op` token, so a statement the parser skips never fails on it.
package ddl

import "base:runtime"
import "core:slice"
import "core:unicode/utf8"
import "stury:lib/base/kernel"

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
	lo:     u32,
	hi:     u32,
	kind:   Token_Kind,
	quote:  u8,
	escape: Quote_Escape,
}

@(private)
Lexer :: struct {
	src:        []u8,
	pos:        int,
	err_msg:    string, // why the last `.Error` token, which starts where the error is, was refused
	statement:  kernel.Byte_Set, // `STATEMENT_BYTES`
	backslashes: bool, // a backticked name was read, so the text is MySQL's, whose strings escape with a backslash
}

@(private)
lexer_init :: proc "contextless" (l: ^Lexer, src: []u8) {
	l^ = {src = src, statement = kernel.byte_set(STATEMENT_BYTES)}
}

@(private = "file")
lexer_advance :: proc "contextless" (l: ^Lexer) -> u8 {
	c := l.src[l.pos]
	l.pos += 1
	return c
}

@(private = "file")
lexer_match :: proc "contextless" (l: ^Lexer, c: u8) -> bool {
	if l.pos < len(l.src) && l.src[l.pos] == c {
		lexer_advance(l)
		return true
	}
	return false
}

@(private = "file")
lexer_match2 :: proc "contextless" (l: ^Lexer, a, b: u8) -> bool {
	if l.pos + 1 < len(l.src) && l.src[l.pos] == a && l.src[l.pos + 1] == b {
		lexer_advance(l)
		lexer_advance(l)
		return true
	}
	return false
}

@(private = "file")
lexer_fail :: proc "contextless" (l: ^Lexer, offset: u64, msg: string) -> Token {
	l.err_msg = msg
	return Token{kind = .Error, lo = u32(offset), hi = u32(l.pos)}
}

@(private = "file")
is_ident_start :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$' || c >= 0x80
}

@(private = "file")
is_digit :: proc "contextless" (c: u8) -> bool {
	return c >= '0' && c <= '9'
}

// The bytes that can hide a `;` from a statement's end, or end it: quotes, comment starts, parentheses and `;`.
@(private = "file")
STATEMENT_BYTES :: [4]u64{
	1 << '"' | 1 << '$' | 1 << '\'' | 1 << '(' | 1 << ')' | 1 << '-' | 1 << '/' | 1 << ';',
	1 << ('`' - 64),
	0,
	0,
}

// Skips the bytes of a statement from `l.pos`, at parenthesis depth `depth`, past the `;` that ends it, reading only
// its strings, quoted names, comments and parentheses. A string or comment that does not end stops the skip at its
// start, where the next token reports it.
@(private)
lexer_skip_statement :: proc "contextless" (l: ^Lexer, depth: int) {
	depth := depth
	for l.pos < len(l.src) {
		i := kernel.index_set(l.src[l.pos:], l.statement)
		if i < 0 {
			l.pos = len(l.src)
			return
		}
		pos := l.pos + i
		c := l.src[pos]
		l.pos = pos + 1
		next := l.src[pos + 1] if pos + 1 < len(l.src) else 0
		switch c {
		case ';':
			if depth == 0 {
				return
			}
		case '(':
			depth += 1
		case ')':
			depth = max(depth - 1, 0)
		case '\'', '"', '`':
			l.pos = pos
			l.backslashes ||= c == '`'
			esc: Quote_Escape
			if c == '\'' {
				if l.backslashes {
					esc = .MySQL
				} else if pos > 0 && l.src[pos - 1] | 0x20 == 'e' && (pos == 1 || !(is_ident_start(l.src[pos - 2]) || is_digit(l.src[pos - 2]))) {
					esc = .Pg
				}
			}
			if scan_quoted(l, c, pos, .String, esc).kind == .Error {
				l.pos = pos
				return
			}
		case '$':
			if tok, ok := scan_dollar_quoted(l, pos); ok && tok.kind == .Error {
				l.pos = pos
				return
			}
		case '-':
			if next == '-' {
				lexer_skip_line(l)
			}
		case '/':
			if next == '*' {
				l.pos = pos
				if skip_ws_and_comments(l) >= 0 {
					l.pos = pos
					return
				}
			}
		}
	}
}

// Skips to the start of the next line.
@(private)
lexer_skip_line :: proc "contextless" (l: ^Lexer) {
	for l.pos < len(l.src) && lexer_advance(l) != '\n' {
	}
}

// Skips the rest of the line of a `COPY ... FROM stdin;` and its rows, up to and past the line of `\.` that ends them.
@(private)
lexer_skip_copy_rows :: proc "contextless" (l: ^Lexer) {
	lexer_skip_line(l)
	for l.pos < len(l.src) {
		end := l.pos + 2 <= len(l.src) && l.src[l.pos] == '\\' && l.src[l.pos + 1] == '.'
		lexer_skip_line(l)
		if end {
			return
		}
	}
}

@(private = "file")
is_hex_digit :: proc "contextless" (c: u8) -> bool {
	return is_digit(c) || (c | 0x20 >= 'a' && c | 0x20 <= 'f')
}

// Skips whitespace and comments, and gives the offset of a block comment that does not end, or -1.
@(private = "file")
skip_ws_and_comments :: proc "contextless" (l: ^Lexer) -> (fail_at: int) {
	for l.pos < len(l.src) {
		c := l.src[l.pos]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v' {
			lexer_advance(l)
			continue
		}
		if l.pos == 0 && len(l.src) >= 3 && l.src[0] == 0xEF && l.src[1] == 0xBB && l.src[2] == 0xBF {
			l.pos += 3
			continue
		}
		if lexer_match2(l, '-', '-') {
			for l.pos < len(l.src) && l.src[l.pos] != '\n' {
				lexer_advance(l)
			}
			continue
		}
		if l.pos + 1 < len(l.src) && c == '/' && l.src[l.pos + 1] == '*' {
			off := l.pos
			lexer_advance(l)
			lexer_advance(l)
			depth := 1
			for l.pos < len(l.src) && depth > 0 {
				if lexer_match2(l, '/', '*') {
					depth += 1
				} else if lexer_match2(l, '*', '/') {
					depth -= 1
				} else {
					lexer_advance(l)
				}
			}
			if depth > 0 {
				l.err_msg = "unterminated block comment"
				return off
			}
			continue
		}
		break
	}
	return -1
}

@(private)
lexer_next :: proc "contextless" (l: ^Lexer) -> Token {
	if at := skip_ws_and_comments(l); at >= 0 {
		return Token{kind = .Error, lo = u32(at), hi = u32(l.pos)}
	}
	if l.pos >= len(l.src) {
		return Token{kind = .Eof, lo = u32(l.pos), hi = u32(l.pos)}
	}

	pos := l.pos
	c := l.src[pos]
	has_next := pos + 1 < len(l.src)

	if has_next && l.src[pos + 1] == '\'' && (c == 'E' || c == 'e' || c == 'N' || c == 'n') {
		lexer_advance(l)
		esc: Quote_Escape = .Pg if (c == 'E' || c == 'e') else (.MySQL if l.backslashes else .None)
		return scan_quoted(l, '\'', pos, .String, esc)
	}
	if c == '\'' {
		return scan_quoted(l, '\'', pos, .String, .MySQL if l.backslashes else .None)
	}
	if c == '"' || c == '`' {
		l.backslashes ||= c == '`'
		return scan_quoted(l, c, pos, .Quoted_Ident, .None)
	}
	if c == '[' {
		if lexer_match2(l, '[', ']') {
			return Token{kind = .Empty_Brackets, lo = u32(pos), hi = u32(l.pos)}
		}
		// Right after a name or a `]`, as in `ARRAY[1]` and `int[3][3]`, a `[` opens elements or a dimension, elsewhere a
		// quoted identifier.
		if prev := l.src[max(pos, 1) - 1]; pos > 0 && (is_ident_start(prev) || is_digit(prev) || prev == ']') {
			lexer_advance(l)
			return Token{kind = .LBracket, lo = u32(pos), hi = u32(l.pos)}
		}
		return scan_quoted(l, ']', pos, .Quoted_Ident, .None)
	}
	if is_digit(c) || (c == '.' && has_next && is_digit(l.src[pos + 1])) {
		return scan_number(l, pos)
	}
	if c == '$' {
		if tok, ok := scan_dollar_quoted(l, pos); ok {
			return tok
		}
	}
	if is_ident_start(c) {
		end := pos + 1
		for end < len(l.src) && (is_ident_start(l.src[end]) || is_digit(l.src[end])) {
			end += 1
		}
		l.pos = end
		return Token{kind = .Ident, lo = u32(pos), hi = u32(end)}
	}

	lexer_advance(l)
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
	case:
		kind = .Op
	}
	return Token{kind = kind, lo = u32(pos), hi = u32(l.pos)}
}

@(private = "file")
scan_quoted :: proc "contextless" (l: ^Lexer, close: u8, pos: int, kind: Token_Kind, escape: Quote_Escape) -> Token {
	open := lexer_advance(l)
	content_lo := u32(l.pos)
	for l.pos < len(l.src) {
		ch := lexer_advance(l)
		if escape != .None && ch == '\\' {
			if l.pos < len(l.src) {
				lexer_advance(l)
				continue
			}
			break
		}
		if ch == close {
			if lexer_match(l, close) {
				continue
			}
			return Token{kind = kind, lo = content_lo, hi = u32(l.pos - 1), quote = open, escape = escape}
		}
	}
	return lexer_fail(l, u64(pos), "unterminated string literal" if kind == .String else "unterminated quoted identifier")
}

// A PostgreSQL dollar-quoted string, `$tag$...$tag$` with an empty or identifier tag, or false when `$` at `pos` opens
// none, as in a `$1` parameter.
@(private = "file")
scan_dollar_quoted :: proc "contextless" (l: ^Lexer, pos: int) -> (Token, bool) {
	end := pos + 1
	for end < len(l.src) && l.src[end] != '$' && (is_ident_start(l.src[end]) || (end > pos + 1 && is_digit(l.src[end]))) {
		end += 1
	}
	if end >= len(l.src) || l.src[end] != '$' {
		return {}, false
	}
	tag := l.src[pos:end + 1]
	for l.pos <= end {
		lexer_advance(l)
	}
	content_lo := l.pos
	for l.pos + len(tag) <= len(l.src) {
		if l.src[l.pos] == '$' && string(l.src[l.pos:l.pos + len(tag)]) == string(tag) {
			hi := l.pos
			for _ in 0 ..< len(tag) {
				lexer_advance(l)
			}
			return Token{kind = .String, lo = u32(content_lo), hi = u32(hi), quote = '$'}, true
		}
		lexer_advance(l)
	}
	for l.pos < len(l.src) {
		lexer_advance(l)
	}
	return lexer_fail(l, u64(pos), "unterminated dollar-quoted string"), true
}

@(private = "file")
scan_number :: proc "contextless" (l: ^Lexer, pos: int) -> Token {
	if l.src[pos] == '0' && pos + 2 < len(l.src) && (l.src[pos + 1] == 'x' || l.src[pos + 1] == 'X') && is_hex_digit(l.src[pos + 2]) {
		lexer_advance(l)
		lexer_advance(l)
		for l.pos < len(l.src) && is_hex_digit(l.src[l.pos]) {
			lexer_advance(l)
		}
		return Token{kind = .Number, lo = u32(pos), hi = u32(l.pos)}
	}
	for l.pos < len(l.src) && is_digit(l.src[l.pos]) {
		lexer_advance(l)
	}
	if lexer_match(l, '.') {
		for l.pos < len(l.src) && is_digit(l.src[l.pos]) {
			lexer_advance(l)
		}
	}
	if l.pos < len(l.src) && (l.src[l.pos] == 'e' || l.src[l.pos] == 'E') {
		lexer_advance(l)
		if l.pos < len(l.src) && (l.src[l.pos] == '+' || l.src[l.pos] == '-') {
			lexer_advance(l)
		}
		exp_start := l.pos
		for l.pos < len(l.src) && is_digit(l.src[l.pos]) {
			lexer_advance(l)
		}
		if l.pos == exp_start {
			return lexer_fail(l, u64(pos), "malformed numeric exponent")
		}
	}
	return Token{kind = .Number, lo = u32(pos), hi = u32(l.pos)}
}

@(private)
token_raw :: proc "contextless" (src: []u8, tok: Token) -> string {
	return string(src[tok.lo:tok.hi])
}

@(private)
ascii_eq_fold :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca, cb := a[i], b[i]
		if ca >= 'a' && ca <= 'z' { ca -= 32 }
		if cb >= 'a' && cb <= 'z' { cb -= 32 }
		if ca != cb {
			return false
		}
	}
	return true
}

@(private)
token_is_kw :: proc "contextless" (src: []u8, tok: Token, kw: string) -> bool {
	return tok.kind == .Ident && ascii_eq_fold(token_raw(src, tok), kw)
}

// The text of a string or quoted name, a view into `src` when it holds no escape.
@(private)
decode_quoted :: proc(src: []u8, tok: Token, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	raw := src[tok.lo:tok.hi]
	close := u8(']') if tok.quote == '[' else tok.quote
	if tok.quote == '$' || !slice.contains(raw, close) && !(tok.escape != .None && slice.contains(raw, '\\')) {
		return string(raw), nil
	}
	buf, err := make([]u8, len(raw), allocator)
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
		c := u32(s[used] | 0x20)
		d := c - '0' if c >= '0' && c <= '9' else c - 'a' + 10 if c >= 'a' && c <= 'f' else 16
		if d >= base {
			return
		}
		v = v * base + d
		used += 1
	}
	return
}
