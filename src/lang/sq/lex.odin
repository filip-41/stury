package sq

import "stury:lib/base/peg"
import "stury:lib/query"

// Zero-allocation sq lexer with recursive interpolated-string mode tracking.

@(private)
Token_Kind :: enum u8 {
	Eof,
	Error,
	Ident,
	Keyword,
	Underscore,
	Int,
	Float,
	String,
	FStr_Start,
	FStr_Text,
	FStr_Expr_Start,
	FStr_Expr_End,
	FStr_End,
	Regex,
	Glob,
	Pattern_Start,
	Peg_Literal,
	LParen,
	RParen,
	LBracket,
	RBracket,
	LBrace,
	RBrace,
	Comma,
	Semi,
	Colon,
	Dot,
	Question,
	At,
	Amp,
	Plus,
	Minus,
	Star,
	Slash,
	Percent,
	Assign,
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	Coalesce,
	Ellipsis,
	Arrow,
	Opt_Bracket,
	Star_Bracket,
	Opt_Dot,
	Dot_Fact,
	Dot_Attr,
	Pipe,
}

@(private)
Token :: struct {
	kind:           Token_Kind,
	lo:             int,
	hi:             int,
	flags_lo:       int,
	flags_hi:       int,
	newline_before: bool,
	quote:          u8,
}

@(private)
Lex_Mode_Kind :: enum u8 {
	FStr_Text,
	FStr_Expr,
}

@(private)
Lex_Mode :: struct {
	kind:   Lex_Mode_Kind,
	quote:  u8,
	depth:  int,
	is_raw: bool,
}

@(private)
MAX_LEX_MODES :: 64

@(private)
Lexer :: struct {
	src:      []u8,
	pos:      int,
	err_msg:  string,
	err_pos:  int,
	modes:    [MAX_LEX_MODES]Lex_Mode,
	mode_len: int,
}

@(private)
lexer_init :: proc(l: ^Lexer, src: []u8) {
	l.src = src
	l.pos = 0
	l.err_msg = ""
	l.err_pos = 0
	l.mode_len = 0
}

@(private)
is_alpha :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

@(private)
is_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return is_alpha(c) || c == '_'
}

@(private)
is_ident_cont :: #force_inline proc "contextless" (c: u8) -> bool {
	return is_ident_start(c) || (c >= '0' && c <= '9')
}

@(private)
is_digit :: #force_inline proc "contextless" (c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private)
is_keyword :: proc "contextless" (s: string) -> bool {
	switch s {
	case "absent", "and", "break", "def", "elif", "else", "false", "for", "group",
		"if", "in", "input", "is", "let", "match", "not", "null",
		"or", "same", "then", "true", "where", "with", "yield":
		return true
	}
	return false
}

@(private)
is_contextual_keyword :: proc "contextless" (s: string) -> bool {
	if is_update_verb(s) || is_check_verb(s) { return true }
	switch s {
	case "order", "limit", "offset", "by", "into", "on", "before", "after",
		"join", "left_join", "semi_join", "anti_join",
		"shape", "source", "update", "check",
		"nulls", "asc", "desc", "from", "to":
		return true
	}
	return false
}

@(private)
is_update_verb :: proc "contextless" (s: string) -> bool {
	switch s {
	case "set", "drop", "rename", "insert", "append", "prepend", "move", "merge":
		return true
	}
	return false
}

@(private)
is_check_verb :: proc "contextless" (s: string) -> bool {
	return s == "assert" || s == "warn"
}

@(private)
lex_mode_top :: #force_inline proc(l: ^Lexer) -> ^Lex_Mode {
	if l.mode_len == 0 { return nil }
	return &l.modes[l.mode_len - 1]
}

@(private)
lex_push_mode :: proc(l: ^Lexer, m: Lex_Mode) -> bool {
	if l.mode_len >= MAX_LEX_MODES {
		l.err_msg = "interpolated strings nested too deeply"
		l.err_pos = l.pos
		return false
	}
	l.modes[l.mode_len] = m
	l.mode_len += 1
	return true
}

@(private)
lex_fail :: proc(l: ^Lexer, msg: string, pos: int) -> Token {
	if l.err_msg == "" {
		l.err_msg = msg
		l.err_pos = pos
	}
	return {kind = .Error, lo = l.err_pos, hi = l.err_pos}
}

@(private)
lex_skip_ws :: proc(l: ^Lexer) -> bool {
	newline := false
	for l.pos < len(l.src) {
		c := l.src[l.pos]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v' {
			if c == '\n' { newline = true }
			l.pos += 1
			continue
		}
		if l.pos == 0 && len(l.src) >= 3 && l.src[0] == 0xEF && l.src[1] == 0xBB && l.src[2] == 0xBF {
			l.pos = 3
			continue
		}
		if c == '#' {
			l.pos += 1
			for l.pos < len(l.src) && l.src[l.pos] != '\n' {
				l.pos += 1
			}
			continue
		}
		break
	}
	return newline
}

@(private)
lex_fstr_text :: proc(l: ^Lexer) -> Token {
	m := &l.modes[l.mode_len - 1]
	start := l.pos
	n := len(l.src)
	for l.pos < n {
		c := l.src[l.pos]
		if m.is_raw {
			if c == m.quote {
				if l.pos + 1 < n && l.src[l.pos + 1] == m.quote {
					l.pos += 2
					continue
				}
				break
			}
		} else {
			if c == '\\' {
				if l.pos + 1 >= n {
					return lex_fail(l, "unterminated interpolated string", start)
				}
				l.pos += 2
				continue
			}
			if c == m.quote {
				break
			}
			if c < 0x20 {
				return lex_fail(l, "unescaped control character in string literal", l.pos)
			}
		}
		if c == '{' {
			if l.pos + 1 < n && l.src[l.pos + 1] == '{' {
				l.pos += 2
				continue
			}
			break
		}
		if c == '}' {
			if l.pos + 1 < n && l.src[l.pos + 1] == '}' {
				l.pos += 2
				continue
			}
			return lex_fail(l, "single '}' in interpolated string (use '}}')", l.pos)
		}
		l.pos += 1
	}
	if l.pos > start {
		return {kind = .FStr_Text, lo = start, hi = l.pos, quote = m.quote}
	}
	if l.pos >= n {
		return lex_fail(l, "unterminated interpolated string", start)
	}
	c := l.src[l.pos]
	if c == m.quote {
		lo := l.pos
		l.pos += 1
		l.mode_len -= 1
		return {kind = .FStr_End, lo = lo, hi = l.pos, quote = m.quote}
	}
	if c == '{' {
		lo := l.pos
		l.pos += 1
		if !lex_push_mode(l, Lex_Mode{kind = .FStr_Expr, quote = m.quote, depth = 0}) {
			return lex_fail(l, l.err_msg, lo)
		}
		return {kind = .FStr_Expr_Start, lo = lo, hi = l.pos}
	}
	return lex_fail(l, "unterminated interpolated string", start)
}

@(private)
lex_is_meta_dot :: #force_inline proc "contextless" (l: ^Lexer) -> bool {
	return l.pos + 1 < len(l.src) && (l.src[l.pos + 1] == '@' || l.src[l.pos + 1] == '&')
}

@(private)
lex_scan_number :: proc(l: ^Lexer, nl: bool) -> Token {
	start := l.pos
	n := len(l.src)
	c := l.src[l.pos]
	is_float := false
	if c == '0' {
		l.pos += 1
		if l.pos < n && is_digit(l.src[l.pos]) {
			return lex_fail(l, "leading zero in number literal", start)
		}
	} else {
		for l.pos < n && is_digit(l.src[l.pos]) { l.pos += 1 }
	}
	if l.pos < n && l.src[l.pos] == '.' {
		if l.pos + 1 < n && is_digit(l.src[l.pos + 1]) {
			is_float = true
			l.pos += 2
			for l.pos < n && is_digit(l.src[l.pos]) { l.pos += 1 }
		} else if !lex_is_meta_dot(l) {
			return lex_fail(l, "unexpected '.' after number literal (use parentheses for member access)", l.pos)
		}
	}
	if l.pos < n && (l.src[l.pos] == 'e' || l.src[l.pos] == 'E') {
		is_float = true
		l.pos += 1
		if l.pos < n && (l.src[l.pos] == '+' || l.src[l.pos] == '-') { l.pos += 1 }
		if l.pos >= n || !is_digit(l.src[l.pos]) {
			return lex_fail(l, "missing exponent digits in number literal", l.pos)
		}
		for l.pos < n && is_digit(l.src[l.pos]) { l.pos += 1 }
	}
	if l.pos < n && l.src[l.pos] == '.' && !lex_is_meta_dot(l) {
		return lex_fail(l, "unexpected '.' after number literal (use parentheses for member access)", l.pos)
	}
	if l.pos < n && is_ident_start(l.src[l.pos]) {
		return lex_fail(l, "invalid suffix on number literal", l.pos)
	}
	return {
		kind = .Float if is_float else .Int,
		lo = start,
		hi = l.pos,
		newline_before = nl,
	}
}

@(private)
lex_scan_slash_pattern :: proc(l: ^Lexer, start: int, nl: bool, is_regex: bool) -> Token {
	if is_regex {
		pat_lo, pat_hi, flags_lo, flags_hi, end_pos, ok := peg.scan_regex_literal(string(l.src), start)
		if !ok {
			return lex_fail(l, "unterminated regex literal", start)
		}
		for j := flags_lo; j < flags_hi; j += 1 {
			fc := l.src[j]
			if !(fc == 'i' || fc == 'm' || fc == 's' || fc == 'x') {
				return lex_fail(l, "invalid regex flag (expected i, m, s, or x)", j)
			}
		}
		l.pos = end_pos
		return {
			kind           = .Regex,
			lo             = pat_lo,
			hi             = pat_hi,
			flags_lo       = flags_lo,
			flags_hi       = flags_hi,
			newline_before = nl,
		}
	}
	n := len(l.src)
	pat_start := l.pos + 3
	i := pat_start
	for i < n {
		if l.src[i] == '\\' {
			if i + 1 >= n { return lex_fail(l, "unterminated glob literal", start) }
			i += 2
			continue
		}
		if l.src[i] == '/' { break }
		i += 1
	}
	if i >= n || l.src[i] != '/' {
		return lex_fail(l, "unterminated glob literal", start)
	}
	l.pos = i + 1
	return {kind = .Glob, lo = pat_start, hi = i, newline_before = nl}
}

@(private)
lexer_next :: proc(l: ^Lexer) -> Token {
	if l.err_msg != "" {
		return {kind = .Error, lo = l.err_pos, hi = l.err_pos}
	}
	if l.mode_len > 0 && l.modes[l.mode_len - 1].kind == .FStr_Text {
		return lex_fstr_text(l)
	}
	nl := lex_skip_ws(l)
	if l.pos >= len(l.src) {
		return {kind = .Eof, lo = l.pos, hi = l.pos, newline_before = nl}
	}
	start := l.pos
	c := l.src[l.pos]
	n := len(l.src)

	if c == '{' {
		if m := lex_mode_top(l); m != nil && m.kind == .FStr_Expr {
			m.depth += 1
		}
		l.pos += 1
		return {kind = .LBrace, lo = start, hi = l.pos, newline_before = nl}
	}
	if c == '}' {
		if m := lex_mode_top(l); m != nil && m.kind == .FStr_Expr {
			if m.depth == 0 {
				l.pos += 1
				l.mode_len -= 1
				return {kind = .FStr_Expr_End, lo = start, hi = l.pos, newline_before = nl}
			}
			m.depth -= 1
		}
		l.pos += 1
		return {kind = .RBrace, lo = start, hi = l.pos, newline_before = nl}
	}

	if is_ident_start(c) {
		if c == 'f' && l.pos + 1 < n && (l.src[l.pos + 1] == '"' || l.src[l.pos + 1] == '\'') {
			quote := l.src[l.pos + 1]
			l.pos += 2
			if !lex_push_mode(l, Lex_Mode{kind = .FStr_Text, quote = quote, is_raw = quote == '\''}) {
				return lex_fail(l, l.err_msg, start)
			}
			return {kind = .FStr_Start, lo = start, hi = l.pos, newline_before = nl, quote = quote}
		}
		l.pos += 1
		for l.pos < n && is_ident_cont(l.src[l.pos]) { l.pos += 1 }
		text := string(l.src[start:l.pos])
		if text == "_" {
			return {kind = .Underscore, lo = start, hi = l.pos, newline_before = nl}
		}
		kind: Token_Kind = .Keyword if is_keyword(text) else .Ident
		return {kind = kind, lo = start, hi = l.pos, newline_before = nl}
	}

	if is_digit(c) {
		tok := lex_scan_number(l, nl)
		return tok
	}

	switch c {
	case '"':
		l.pos += 1
		content_start := l.pos
		for l.pos < n {
			ch := l.src[l.pos]
			if ch == '\\' {
				if l.pos + 1 >= n {
					return lex_fail(l, "unterminated string literal", start)
				}
				l.pos += 2
				continue
			}
			if ch == '"' {
				end := l.pos
				l.pos += 1
				return {kind = .String, lo = content_start, hi = end, newline_before = nl, quote = '"'}
			}
			if ch < 0x20 {
				return lex_fail(l, "unescaped control character in string literal", l.pos)
			}
			l.pos += 1
		}
		return lex_fail(l, "unterminated string literal", start)

	case '\'':
		l.pos += 1
		content_start := l.pos
		for l.pos < n {
			ch := l.src[l.pos]
			if ch == '\'' {
				if l.pos + 1 < n && l.src[l.pos + 1] == '\'' {
					l.pos += 2
					continue
				}
				end := l.pos
				l.pos += 1
				return {kind = .String, lo = content_start, hi = end, newline_before = nl, quote = '\''}
			}
			l.pos += 1
		}
		return lex_fail(l, "unterminated string literal", start)

	case '~':
		if l.pos + 2 < n && l.src[l.pos + 2] == '/' && (l.src[l.pos + 1] == 'r' || l.src[l.pos + 1] == 'g') {
			return lex_scan_slash_pattern(l, start, nl, l.src[l.pos + 1] == 'r')
		}
		if l.pos + 2 < n && l.src[l.pos + 1] == 'p' && l.src[l.pos + 2] == '{' {
			l.pos += 2
			return {kind = .Pattern_Start, lo = start, hi = l.pos, newline_before = nl}
		}
		if body_lo, body_hi, end_pos, err_pos, err_msg, ok := query.scan_peg_literal(string(l.src), start); ok {
			if len(err_msg) > 0 {
				return lex_fail(l, err_msg, err_pos)
			}
			l.pos = end_pos
			return {kind = .Peg_Literal, lo = body_lo, hi = body_hi, newline_before = nl}
		}
		return lex_fail(l, "invalid pattern literal (expected ~r/, ~g/, ~p{, or ~peg{)", start)

	case '!':
		if l.pos + 1 < n && l.src[l.pos + 1] == '=' {
			l.pos += 2
			return {kind = .Ne, lo = start, hi = l.pos, newline_before = nl}
		}
		return lex_fail(l, "unexpected '!' (use '!=' or 'not')", start)

	case '&':
		if l.pos + 1 < n && l.src[l.pos + 1] == '&' {
			return lex_fail(l, "unexpected '&&' (use 'and')", start)
		}

	case '|':
		if l.pos + 1 < n && l.src[l.pos + 1] == '|' {
			return lex_fail(l, "unexpected '||' (use 'or')", start)
		}

	case '.':
		if l.pos + 2 < n && l.src[l.pos + 1] == '.' && l.src[l.pos + 2] == '.' {
			l.pos += 3
			return {kind = .Ellipsis, lo = start, hi = l.pos, newline_before = nl}
		}
	case '[':
		if l.pos + 2 < n && l.src[l.pos + 1] == '*' && l.src[l.pos + 2] == ']' {
			l.pos += 3
			return {kind = .Star_Bracket, lo = start, hi = l.pos, newline_before = nl}
		}
	}

	if l.pos + 1 < n {
		c2 := l.src[l.pos + 1]
		for p in LEX_TWO_BYTE_OPS {
			if p.a == c && p.b == c2 {
				l.pos += 2
				return {kind = p.kind, lo = start, hi = l.pos, newline_before = nl}
			}
		}
	}
	if kind := LEX_ONE_BYTE_OPS[c]; kind != .Eof {
		l.pos += 1
		return {kind = kind, lo = start, hi = l.pos, newline_before = nl}
	}
	return lex_fail(l, "unexpected character", start)
}

@(private = "file")
Lex_Two_Op :: struct {
	a, b: u8,
	kind: Token_Kind,
}

@(rodata, private = "file")
LEX_TWO_BYTE_OPS := [?]Lex_Two_Op{
	{'.', '@', .Dot_Fact},
	{'.', '&', .Dot_Attr},
	{'?', '?', .Coalesce},
	{'?', '[', .Opt_Bracket},
	{'?', '.', .Opt_Dot},
	{'-', '>', .Arrow},
	{'=', '=', .Eq},
	{'<', '=', .Le},
	{'>', '=', .Ge},
}

@(rodata, private = "file")
LEX_ONE_BYTE_OPS := #partial [256]Token_Kind{
	'.' = .Dot,
	'?' = .Question,
	'[' = .LBracket,
	']' = .RBracket,
	'-' = .Minus,
	'=' = .Assign,
	'<' = .Lt,
	'>' = .Gt,
	'(' = .LParen,
	')' = .RParen,
	',' = .Comma,
	';' = .Semi,
	':' = .Colon,
	'+' = .Plus,
	'*' = .Star,
	'/' = .Slash,
	'%' = .Percent,
	'|' = .Pipe,
	'@' = .At,
	'&' = .Amp,
}

@(private)
token_text :: #force_inline proc "contextless" (src: []u8, t: Token) -> string {
	return string(src[t.lo:t.hi])
}
