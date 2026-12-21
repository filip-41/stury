// Shared zero-allocation SQL lexer for `lib/schema/ddl` (`Ddl` dialect) and `lang/sql` (`Strict` dialect).
// Supports case-insensitive ASCII keywords, `--`, nested `/* ... */`, and (in `Ddl`) MySQL `#` comments,
// `'...'` strings (plus `E'...'`, `N'...'`, and `$tag$...$tag$` in `Ddl`), `"..."` / `` `...` `` (and `[...]`
// in `Ddl`) quoted identifiers, integers/floats (plus hex in `Ddl`), and SQL operators.
#+vet !unused-imports
package spell

import "core:simd"
import "stury:lib/base/kernel"

Sql_Lex_Dialect :: enum u8 {
	Strict,
	Ddl,
}

Sql_Token_Kind :: enum u8 {
	Eof, Error, Ident, Quoted_Ident, String, Number,
	LParen, RParen, LBracket, RBracket, Comma, Semi, Dot, Empty_Brackets,
	Eq, Neq, Lt, Lte, Gt, Gte,
	Plus, Minus, Star, Slash, Percent, Concat, Cast, Op,
}

Sql_Quote_Escape :: enum u8 {
	None,
	Pg,
	MySQL,
}

// `lo` and `hi` bound the token's bytes, a quoted token's without its quotes.
Sql_Token :: struct {
	lo:         u32,
	hi:         u32,
	kind:       Sql_Token_Kind,
	quote:      u8,
	escape:     Sql_Quote_Escape,
	has_escape: bool,
	is_float:   bool,
}

Sql_Lexer :: struct {
	src:         []u8,
	pos:         int,
	err_msg:     string,
	backslashes: bool, // in `Ddl`, a backticked name enables MySQL backslash string escapes
	dialect:     Sql_Lex_Dialect,
}

sql_lexer_init :: proc "contextless" (l: ^Sql_Lexer, src: []u8, dialect: Sql_Lex_Dialect = .Strict) {
	l^ = {src = src, pos = bom_length(src), dialect = dialect}
}

@(private = "file")
sql_lexer_match :: proc "contextless" (l: ^Sql_Lexer, c: u8) -> bool {
	if l.pos < len(l.src) && l.src[l.pos] == c {
		l.pos += 1
		return true
	}
	return false
}

@(private = "file")
sql_lexer_fail :: proc "contextless" (l: ^Sql_Lexer, offset: int, msg: string) -> Sql_Token {
	l.err_msg = msg
	return Sql_Token{kind = .Error, lo = u32(offset), hi = u32(l.pos)}
}

// Bit 0: identifier start (`a-z`, `A-Z`, `_`, `$`, `>= 0x80`). Bit 1: identifier continuation (start + `0-9`).
@(private = "file", rodata)
SQL_IDENT_CLASS := [256]u8{
	'$'           = 3,
	'0' ..= '9'   = 2,
	'A' ..= 'Z'   = 3,
	'_'           = 3,
	'a' ..= 'z'   = 3,
	0x80 ..= 0xFF = 3,
}

sql_is_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return SQL_IDENT_CLASS[c] & 1 != 0
}

sql_is_ident_cont :: #force_inline proc "contextless" (c: u8) -> bool {
	return SQL_IDENT_CLASS[c] != 0
}

sql_is_digit :: #force_inline proc "contextless" (c: u8) -> bool {
	return c >= '0' && c <= '9'
}

sql_is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || (c >= '\t' && c <= '\r')
}

// Skips to the start of the next line.
sql_lexer_skip_line :: proc "contextless" (l: ^Sql_Lexer) {
	if i := kernel.index_byte(l.src[l.pos:], '\n'); i >= 0 {
		l.pos += i + 1
	} else {
		l.pos = len(l.src)
	}
}

// `#` starts a MySQL line comment after a backtick (MySQL mode), or when not following an expression
// operand (start of input/BOM/line, or after `,`/`;`) unless followed by `>` (PostgreSQL `#>` / `#>>`).
sql_is_hash_comment :: proc "contextless" (l: ^Sql_Lexer, pos: int) -> bool {
	if l.dialect != .Ddl {
		return false
	}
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
	return i < 0 || src[i] == '\n' || src[i] == '\r' || src[i] == ',' || src[i] == ';' || (i == 2 && bom_length(src) == 3)
}

sql_string_escape :: #force_inline proc "contextless" (src: []u8, quote_pos: int, backslashes: bool) -> Sql_Quote_Escape {
	if quote_pos > 0 && src[quote_pos - 1] | 0x20 == 'e' && (quote_pos == 1 || !sql_is_ident_cont(src[quote_pos - 2])) {
		return .Pg
	}
	return .MySQL if backslashes else .None
}

// Right after a name or a `]`, as in `ARRAY[1]` and `int[3][3]`, a `[` opens elements or a dimension, elsewhere a
// quoted identifier.
sql_is_bracket_ident_start :: #force_inline proc "contextless" (src: []u8, pos: int) -> bool {
	return pos == 0 || !(sql_is_ident_cont(src[pos - 1]) || src[pos - 1] == ']')
}

// Skips whitespace and comments, and gives the offset of a block comment that does not end, or -1.
sql_skip_ws_and_comments :: #force_inline proc "contextless" (l: ^Sql_Lexer) -> (fail_at: int) {
	if l.dialect == .Ddl {
		return sql_skip_ws_impl(l, .Ddl)
	}
	return sql_skip_ws_impl(l, .Strict)
}

sql_skip_ws_impl :: proc "contextless" (l: ^Sql_Lexer, $DIALECT: Sql_Lex_Dialect) -> (fail_at: int) {
	src := l.src
	p := raw_data(src)
	n := len(src)
	pos := l.pos
	#no_bounds_check for pos < n {
		c := p[pos]
		if sql_is_ws(c) {
			pos += 1
			continue
		}
		if c == '-' && pos + 1 < n && p[pos + 1] == '-' {
			l.pos = pos + 2
			sql_lexer_skip_line(l)
			pos = l.pos
			continue
		}
		when DIALECT == .Ddl {
			if c == '#' && sql_is_hash_comment(l, pos) {
				l.pos = pos + 1
				sql_lexer_skip_line(l)
				pos = l.pos
				continue
			}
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

sql_lexer_next_dialect :: proc "contextless" (l: ^Sql_Lexer, $DIALECT: Sql_Lex_Dialect) -> Sql_Token {
	src := l.src
	p := raw_data(src)
	n := len(src)
	pos := l.pos
	#no_bounds_check for pos < n && sql_is_ws(p[pos]) {
		pos += 1
	}
	l.pos = pos
	if pos >= n {
		return Sql_Token{kind = .Eof, lo = u32(pos), hi = u32(pos)}
	}
	c := p[pos]
	ws_hit := (c == '-' || c == '/') && pos + 1 < n && (p[pos + 1] == '-' || p[pos + 1] == '*')
	when DIALECT == .Ddl {
		ws_hit ||= c == '#' && sql_is_hash_comment(l, pos)
	}
	if ws_hit {
		if at := sql_skip_ws_impl(l, DIALECT); at >= 0 {
			return Sql_Token{kind = .Error, lo = u32(at), hi = u32(l.pos)}
		}
		pos = l.pos
		if pos >= n {
			return Sql_Token{kind = .Eof, lo = u32(pos), hi = u32(pos)}
		}
		c = p[pos]
	}

	if sql_is_ident_start(c) {
		when DIALECT == .Ddl {
			if c == '$' {
				if tok, ok := sql_scan_dollar_quoted(l, pos); ok {
					return tok
				}
			} else if (c | 0x20 == 'e' || c | 0x20 == 'n') && pos + 1 < n && p[pos + 1] == '\'' {
				l.pos = pos + 1
				return sql_scan_quoted(l, '\'', pos, .String, sql_string_escape(src, pos + 1, l.backslashes))
			}
		}
		end := pos + 1
		#no_bounds_check for end < n && sql_is_ident_cont(p[end]) {
			end += 1
		}
		l.pos = end
		return Sql_Token{kind = .Ident, lo = u32(pos), hi = u32(end)}
	}
	if c == '\'' {
		when DIALECT == .Ddl {
			return sql_scan_quoted(l, '\'', pos, .String, .MySQL if l.backslashes else .None)
		} else {
			return sql_scan_quoted_impl(l, '\'', pos, .String, .None, false)
		}
	}
	if c == '"' || c == '`' {
		when DIALECT == .Ddl {
			l.backslashes ||= c == '`'
			return sql_scan_quoted(l, c, pos, .Quoted_Ident, .None)
		} else {
			return sql_scan_quoted_impl(l, c, pos, .Quoted_Ident, .None, false)
		}
	}
	if sql_is_digit(c) || (c == '.' && pos + 1 < n && sql_is_digit(p[pos + 1])) {
		return sql_scan_number(l, pos, DIALECT)
	}
	when DIALECT == .Ddl {
		if c == '[' {
			if pos + 1 < n && p[pos + 1] == ']' {
				l.pos = pos + 2
				return Sql_Token{kind = .Empty_Brackets, lo = u32(pos), hi = u32(pos + 2)}
			}
			if !sql_is_bracket_ident_start(src, pos) {
				l.pos = pos + 1
				return Sql_Token{kind = .LBracket, lo = u32(pos), hi = u32(pos + 1)}
			}
			return sql_scan_quoted_impl(l, ']', pos, .Quoted_Ident, .None, false)
		}
	}

	l.pos = pos + 1
	kind: Sql_Token_Kind
	switch c {
	case '(': kind = .LParen
	case ')': kind = .RParen
	case '[': kind = .LBracket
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
	case '<': kind = .Lte if sql_lexer_match(l, '=') else (.Neq if sql_lexer_match(l, '>') else .Lt)
	case '>': kind = .Gte if sql_lexer_match(l, '=') else .Gt
	case '!': kind = .Neq if sql_lexer_match(l, '=') else .Op
	case '|': kind = .Concat if sql_lexer_match(l, '|') else .Op
	case ':': kind = .Cast if sql_lexer_match(l, ':') else .Op
	case:     kind = .Op
	}
	return Sql_Token{kind = kind, lo = u32(pos), hi = u32(l.pos)}
}

sql_lexer_next :: #force_inline proc "contextless" (l: ^Sql_Lexer) -> Sql_Token {
	if l.dialect == .Ddl {
		return sql_lexer_next_dialect(l, .Ddl)
	}
	return sql_lexer_next_dialect(l, .Strict)
}

@(private = "file")
sql_scan_quoted_impl :: #force_inline proc "contextless" (
	l: ^Sql_Lexer,
	close: u8,
	pos: int,
	kind: Sql_Token_Kind,
	escape: Sql_Quote_Escape,
	$BACKSLASH: bool,
) -> Sql_Token {
	src := l.src
	p := raw_data(src)
	n := len(src)
	open := p[l.pos]
	cur := l.pos + 1
	content_lo := u32(cur)
	has_escape := false
	when !kernel.NO_SIMD {
		V :: #simd[16]u8
		cv := V(close)
		when BACKSLASH {
			bv := V('\\')
		}
	}
	#no_bounds_check for cur < n {
		when !kernel.NO_SIMD {
			for cur + 16 <= n {
				v := kernel.load16(p[cur:])
				m := simd.lanes_eq(v, cv)
				when BACKSLASH {
					m = simd.bit_or(m, simd.lanes_eq(v, bv))
				}
				if kernel.any_lane16(m) {
					cur += int(kernel.first_lane16(m))
					break
				}
				cur += 16
			}
		}
		for cur < n {
			ch := p[cur]
			if ch == close || (BACKSLASH && ch == '\\') {
				break
			}
			cur += 1
		}
		if cur >= n {
			break
		}
		when BACKSLASH {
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
		} else {
			cur += 1
		}
		if cur < n && p[cur] == close {
			has_escape = true
			cur += 1
			continue
		}
		l.pos = cur
		return Sql_Token{kind = kind, lo = content_lo, hi = u32(cur - 1), quote = open, escape = escape, has_escape = has_escape}
	}
	l.pos = n
	return sql_lexer_fail(l, pos, "unterminated string literal" if kind == .String else "unterminated quoted identifier")
}

sql_scan_quoted :: proc "contextless" (l: ^Sql_Lexer, close: u8, pos: int, kind: Sql_Token_Kind, escape: Sql_Quote_Escape) -> Sql_Token {
	if escape == .None {
		return sql_scan_quoted_impl(l, close, pos, kind, escape, false)
	}
	return sql_scan_quoted_impl(l, close, pos, kind, escape, true)
}

// A PostgreSQL dollar-quoted string, `$tag$...$tag$` with an empty or identifier tag, or false when `$` at `pos` opens
// none, as in a `$1` parameter.
sql_scan_dollar_quoted :: proc "contextless" (l: ^Sql_Lexer, pos: int) -> (Sql_Token, bool) {
	end := pos + 1
	for end < len(l.src) && l.src[end] != '$' && (sql_is_ident_start(l.src[end]) || (end > pos + 1 && sql_is_digit(l.src[end]))) {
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
		return Sql_Token{kind = .String, lo = u32(content_lo), hi = u32(hi), quote = '$'}, true
	}
	l.pos = len(l.src)
	return sql_lexer_fail(l, pos, "unterminated dollar-quoted string"), true
}

@(private = "file")
sql_scan_number :: proc "contextless" (l: ^Sql_Lexer, pos: int, $DIALECT: Sql_Lex_Dialect) -> Sql_Token {
	when DIALECT == .Ddl {
		if l.src[pos] == '0' && pos + 2 < len(l.src) && (l.src[pos + 1] == 'x' || l.src[pos + 1] == 'X') && HEX_NIBBLE[l.src[pos + 2]] != 0xff {
			l.pos = pos + 2
			for l.pos < len(l.src) && HEX_NIBBLE[l.src[l.pos]] != 0xff {
				l.pos += 1
			}
			return Sql_Token{kind = .Number, lo = u32(pos), hi = u32(l.pos)}
		}
	}
	is_float := false
	for l.pos < len(l.src) && sql_is_digit(l.src[l.pos]) {
		l.pos += 1
	}
	if sql_lexer_match(l, '.') {
		when DIALECT == .Strict { is_float = true }
		for l.pos < len(l.src) && sql_is_digit(l.src[l.pos]) {
			l.pos += 1
		}
	}
	if l.pos < len(l.src) && (l.src[l.pos] == 'e' || l.src[l.pos] == 'E') {
		when DIALECT == .Strict { is_float = true }
		l.pos += 1
		if l.pos < len(l.src) && (l.src[l.pos] == '+' || l.src[l.pos] == '-') {
			l.pos += 1
		}
		exp_start := l.pos
		for l.pos < len(l.src) && sql_is_digit(l.src[l.pos]) {
			l.pos += 1
		}
		if l.pos == exp_start {
			return sql_lexer_fail(l, pos, "malformed numeric exponent")
		}
	}
	return Sql_Token{kind = .Number, lo = u32(pos), hi = u32(l.pos), is_float = is_float}
}
