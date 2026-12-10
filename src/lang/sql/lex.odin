package sql

import "base:runtime"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/query"

// Zero-allocation stateless SQL lexer.
// Supports case-insensitive ASCII keywords, `--` line comments, nested `/* ... */` block comments,
// `'...'` single-quoted string literals (`''` escape), `"..."` / `` `...` `` quoted identifiers,
// integer/float numbers (including scientific notation), and SQL operators.

@(private)
Token_Kind :: enum u8 {
	Eof,
	Error,
	Ident,
	Quoted_Ident,
	String,
	Int,
	Float,
	LParen,
	RParen,
	LBracket,
	RBracket,
	Comma,
	Semi,
	Dot,
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	Plus,
	Minus,
	Star,
	Slash,
	Percent,
	Concat,
	Cast,
	Tilde,
	Embed_Raw,
}

@(private)
Token :: struct {
	lo:    u32,
	hi:    u32,
	kind:  Token_Kind,
	quote: u8,
}

@(private)
Lexer :: struct {
	src:     []u8,
	pos:     int,
	err_msg: string,
}

@(private)
lexer_init :: proc "contextless" (l: ^Lexer, src: []u8) {
	l^ = {src = src}
}

@(private = "file")
is_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$' || c >= 0x80
}

@(private = "file")
is_digit :: #force_inline proc "contextless" (c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private = "file")
is_ident_cont :: #force_inline proc "contextless" (c: u8) -> bool {
	return is_ident_start(c) || is_digit(c)
}

@(private = "file")
skip_ws_and_comments :: proc "contextless" (l: ^Lexer) -> int {
	for l.pos < len(l.src) {
		c := l.src[l.pos]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v' {
			l.pos += 1
			continue
		}
		if l.pos == 0 && len(l.src) >= 3 && l.src[0] == 0xEF && l.src[1] == 0xBB && l.src[2] == 0xBF {
			l.pos += 3
			continue
		}
		if c == '-' && l.pos + 1 < len(l.src) && l.src[l.pos + 1] == '-' {
			l.pos += 2
			for l.pos < len(l.src) && l.src[l.pos] != '\n' {
				l.pos += 1
			}
			continue
		}
		if c == '/' && l.pos + 1 < len(l.src) && l.src[l.pos + 1] == '*' {
			start := l.pos
			l.pos += 2
			depth := 1
			for l.pos < len(l.src) && depth > 0 {
				if l.pos + 1 < len(l.src) && l.src[l.pos] == '/' && l.src[l.pos + 1] == '*' {
					depth += 1
					l.pos += 2
				} else if l.pos + 1 < len(l.src) && l.src[l.pos] == '*' && l.src[l.pos + 1] == '/' {
					depth -= 1
					l.pos += 2
				} else {
					l.pos += 1
				}
			}
			if depth > 0 {
				l.err_msg = "unterminated block comment"
				return start
			}
			continue
		}
		break
	}
	return -1
}

@(private)
lexer_next :: proc "contextless" (l: ^Lexer) -> Token {
	if fail_at := skip_ws_and_comments(l); fail_at >= 0 {
		return {kind = .Error, lo = u32(fail_at), hi = u32(l.pos)}
	}
	if l.pos >= len(l.src) {
		return {kind = .Eof, lo = u32(l.pos), hi = u32(l.pos)}
	}

	pos := l.pos
	c := l.src[pos]
	has_next := pos + 1 < len(l.src)

	if c == '\'' {
		return scan_quoted(l, '\'', pos, .String)
	}
	if c == '"' || c == '`' {
		return scan_quoted(l, c, pos, .Quoted_Ident)
	}
	if is_digit(c) || (c == '.' && has_next && is_digit(l.src[pos + 1])) {
		return scan_number(l, pos)
	}
	if is_ident_start(c) {
		end := pos + 1
		for end < len(l.src) && is_ident_cont(l.src[end]) {
			end += 1
		}
		l.pos = end
		return {kind = .Ident, lo = u32(pos), hi = u32(end)}
	}

	l.pos += 1
	switch c {
	case '(': return {kind = .LParen, lo = u32(pos), hi = u32(l.pos)}
	case ')': return {kind = .RParen, lo = u32(pos), hi = u32(l.pos)}
	case '[': return {kind = .LBracket, lo = u32(pos), hi = u32(l.pos)}
	case ']': return {kind = .RBracket, lo = u32(pos), hi = u32(l.pos)}
	case ',': return {kind = .Comma, lo = u32(pos), hi = u32(l.pos)}
	case ';': return {kind = .Semi, lo = u32(pos), hi = u32(l.pos)}
	case '.': return {kind = .Dot, lo = u32(pos), hi = u32(l.pos)}
	case '+': return {kind = .Plus, lo = u32(pos), hi = u32(l.pos)}
	case '-': return {kind = .Minus, lo = u32(pos), hi = u32(l.pos)}
	case '*': return {kind = .Star, lo = u32(pos), hi = u32(l.pos)}
	case '/': return {kind = .Slash, lo = u32(pos), hi = u32(l.pos)}
	case '%': return {kind = .Percent, lo = u32(pos), hi = u32(l.pos)}
	case '~':
		if l.pos < len(l.src) && query.is_embed_tag_start(l.src[l.pos]) {
			tag_end := l.pos + 1
			for tag_end < len(l.src) && query.is_embed_tag_byte(l.src[tag_end]) {
				tag_end += 1
			}
			tag := string(l.src[l.pos:tag_end])
			if res, matched := query.scan_embed_raw(l.src, tag, tag_end, case_insensitive = true); matched {
				l.pos = res.end_pos
				if res.err == .Unterminated {
					l.err_msg = "unterminated ~<lang>{...} embedded query"
					return {kind = .Error, lo = u32(pos), hi = u32(min(tag_end + 1, len(l.src)))}
				}
				if res.err == .Depth_Exceeded {
					l.err_msg = "embedded query nesting exceeds depth limit"
					return {kind = .Error, lo = u32(pos), hi = u32(res.end_pos)}
				}
				return {kind = .Embed_Raw, lo = u32(pos), hi = u32(res.end_pos)}
			}
		}
		return {kind = .Tilde, lo = u32(pos), hi = u32(l.pos)}
	case '=':
		return {kind = .Eq, lo = u32(pos), hi = u32(l.pos)}
	case '<':
		if l.pos < len(l.src) && l.src[l.pos] == '=' {
			l.pos += 1
			return {kind = .Le, lo = u32(pos), hi = u32(l.pos)}
		}
		if l.pos < len(l.src) && l.src[l.pos] == '>' {
			l.pos += 1
			return {kind = .Ne, lo = u32(pos), hi = u32(l.pos)}
		}
		return {kind = .Lt, lo = u32(pos), hi = u32(l.pos)}
	case '>':
		if l.pos < len(l.src) && l.src[l.pos] == '=' {
			l.pos += 1
			return {kind = .Ge, lo = u32(pos), hi = u32(l.pos)}
		}
		return {kind = .Gt, lo = u32(pos), hi = u32(l.pos)}
	case '!':
		if l.pos < len(l.src) && l.src[l.pos] == '=' {
			l.pos += 1
			return {kind = .Ne, lo = u32(pos), hi = u32(l.pos)}
		}
		l.err_msg = "unexpected '!'"
		return {kind = .Error, lo = u32(pos), hi = u32(l.pos)}
	case '|':
		if l.pos < len(l.src) && l.src[l.pos] == '|' {
			l.pos += 1
			return {kind = .Concat, lo = u32(pos), hi = u32(l.pos)}
		}
		l.err_msg = "unexpected '|' (use '||' for string concatenation)"
		return {kind = .Error, lo = u32(pos), hi = u32(l.pos)}
	case ':':
		if l.pos < len(l.src) && l.src[l.pos] == ':' {
			l.pos += 1
			return {kind = .Cast, lo = u32(pos), hi = u32(l.pos)}
		}
		l.err_msg = "unexpected ':'"
		return {kind = .Error, lo = u32(pos), hi = u32(l.pos)}
	}
	l.err_msg = "unexpected character"
	return {kind = .Error, lo = u32(pos), hi = u32(l.pos)}
}

@(private = "file")
scan_quoted :: proc "contextless" (l: ^Lexer, q: u8, pos: int, kind: Token_Kind) -> Token {
	l.pos = pos + 1
	content_lo := u32(l.pos)
	for l.pos < len(l.src) {
		ch := l.src[l.pos]
		l.pos += 1
		if ch == q {
			if l.pos < len(l.src) && l.src[l.pos] == q {
				l.pos += 1
				continue
			}
			return {kind = kind, lo = content_lo, hi = u32(l.pos - 1), quote = q}
		}
	}
	l.err_msg = "unterminated string literal" if kind == .String else "unterminated quoted identifier"
	return {kind = .Error, lo = u32(pos), hi = u32(l.pos)}
}

@(private = "file")
scan_number :: proc "contextless" (l: ^Lexer, pos: int) -> Token {
	is_float := false
	for l.pos < len(l.src) && is_digit(l.src[l.pos]) {
		l.pos += 1
	}
	if l.pos < len(l.src) && l.src[l.pos] == '.' {
		is_float = true
		l.pos += 1
		for l.pos < len(l.src) && is_digit(l.src[l.pos]) {
			l.pos += 1
		}
	}
	if l.pos < len(l.src) && (l.src[l.pos] == 'e' || l.src[l.pos] == 'E') {
		is_float = true
		l.pos += 1
		if l.pos < len(l.src) && (l.src[l.pos] == '+' || l.src[l.pos] == '-') {
			l.pos += 1
		}
		exp_start := l.pos
		for l.pos < len(l.src) && is_digit(l.src[l.pos]) {
			l.pos += 1
		}
		if l.pos == exp_start {
			l.err_msg = "malformed numeric exponent"
			return {kind = .Error, lo = u32(pos), hi = u32(l.pos)}
		}
	}
	return {kind = .Float if is_float else .Int, lo = u32(pos), hi = u32(l.pos)}
}

@(private)
token_raw :: #force_inline proc "contextless" (src: []u8, tok: Token) -> string {
	return string(src[tok.lo:tok.hi])
}

// Extracts the language tag token and raw body token from a `.Embed_Raw` token (`~lang{...}` or `~lang#{...}#`).
@(private)
embed_raw_parts :: proc "contextless" (src: []u8, tok: Token) -> (tag_tok: Token, body_tok: Token) {
	tag_lo, tag_hi, body_lo, body_hi := query.embed_raw_parts(src, int(tok.lo), int(tok.hi), case_insensitive = true)
	return {kind = .Ident, lo = u32(tag_lo), hi = u32(tag_hi)}, {kind = .Embed_Raw, lo = u32(body_lo), hi = u32(body_hi)}
}

@(private)
ascii_eq_fold :: #force_inline proc "contextless" (a, b: string) -> bool {
	return spell.ascii_eq_fold(a, b)
}

@(private)
token_is_kw :: #force_inline proc "contextless" (src: []u8, tok: Token, kw: string) -> bool {
	return tok.kind == .Ident && ascii_eq_fold(token_raw(src, tok), kw)
}

// Decodes a `'...'` string or `"..."`/`\`...\`` quoted identifier into `allocator`,
// collapsing doubled quote escapes (`''` -> `'`). Clones bytes into `allocator` so the
// compiled `Program` never borrows caller source text after `compile` returns.
@(private)
decode_quoted_owned :: proc(src: []u8, tok: Token, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	raw := src[tok.lo:tok.hi]
	if len(raw) == 0 {
		return "", nil
	}
	if !slice.contains(raw, tok.quote) {
		buf, err := make([]u8, len(raw), allocator)
		if err != nil {
			return "", err
		}
		copy(buf, raw)
		return string(buf), nil
	}
	buf, err := make([]u8, len(raw), allocator)
	if err != nil {
		return "", err
	}
	n := 0
	for i := 0; i < len(raw); {
		if raw[i] == tok.quote && i + 1 < len(raw) && raw[i + 1] == tok.quote {
			buf[n] = tok.quote
			i += 2
		} else {
			buf[n] = raw[i]
			i += 1
		}
		n += 1
	}
	return string(buf[:n]), nil
}

@(private)
clone_str :: proc(s: string, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if len(s) == 0 {
		return "", nil
	}
	buf, err := make([]u8, len(s), allocator)
	if err != nil {
		return "", err
	}
	copy(buf, transmute([]u8)s)
	return string(buf), nil
}
