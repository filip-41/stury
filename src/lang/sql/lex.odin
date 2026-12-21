package sql

import "base:runtime"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/query"

// SQL query lexer wrapper over `stury:lib/base/spell`'s shared SQL lexer (`Strict` dialect)
// plus `~<lang>{...}` embedded-query scanning and owned quote decoding.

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
	lo:      u32,
	hi:      u32,
	tag_hi:  u32,
	body_lo: u32,
	body_hi: u32,
	kind:    Token_Kind,
	quote:   u8,
}

@(private)
Lexer :: struct {
	using inner: spell.Sql_Lexer,
}

@(private)
lexer_init :: #force_inline proc "contextless" (l: ^Lexer, src: []u8) {
	spell.sql_lexer_init(&l.inner, src, .Strict)
}

@(private)
lexer_next :: proc "contextless" (l: ^Lexer) -> Token {
	pos := l.pos
	n := len(l.src)
	for pos < n && spell.sql_is_ws(l.src[pos]) {
		pos += 1
	}
	l.pos = pos
	if pos < n && l.src[pos] == '~' {
		l.pos = pos + 1
		if l.pos < n && query.is_embed_tag_start(l.src[l.pos]) {
			tag_end := l.pos + 1
			for tag_end < n && query.is_embed_tag_byte(l.src[tag_end]) {
				tag_end += 1
			}
			tag := string(l.src[l.pos:tag_end])
			if res, matched := query.scan_embed_raw(l.src, tag, tag_end, case_insensitive = true); matched {
				l.pos = res.end_pos
				if res.err == .Unterminated {
					l.err_msg = "unterminated ~<lang>{...} embedded query"
					return {kind = .Error, lo = u32(pos), hi = u32(min(tag_end + 1, n))}
				}
				if res.err == .Depth_Exceeded {
					l.err_msg = "embedded query nesting exceeds depth limit"
					return {kind = .Error, lo = u32(pos), hi = u32(res.end_pos)}
				}
				return {kind = .Embed_Raw, lo = u32(pos), hi = u32(res.end_pos), tag_hi = u32(tag_end), body_lo = u32(res.body_lo), body_hi = u32(res.body_hi)}
			}
		}
		return {kind = .Tilde, lo = u32(pos), hi = u32(l.pos)}
	}
	st := spell.sql_lexer_next_dialect(&l.inner, .Strict)
	kind: Token_Kind
	switch st.kind {
	case .Eof:          kind = .Eof
	case .Error:        kind = .Error
	case .Ident:        kind = .Ident
	case .Quoted_Ident: kind = .Quoted_Ident
	case .String:       kind = .String
	case .Number:       kind = .Float if st.is_float else .Int
	case .LParen:       kind = .LParen
	case .RParen:       kind = .RParen
	case .LBracket:     kind = .LBracket
	case .RBracket:     kind = .RBracket
	case .Comma:        kind = .Comma
	case .Semi:         kind = .Semi
	case .Dot:          kind = .Dot
	case .Eq:           kind = .Eq
	case .Neq:          kind = .Ne
	case .Lt:           kind = .Lt
	case .Lte:          kind = .Le
	case .Gt:           kind = .Gt
	case .Gte:          kind = .Ge
	case .Plus:         kind = .Plus
	case .Minus:        kind = .Minus
	case .Star:         kind = .Star
	case .Slash:        kind = .Slash
	case .Percent:      kind = .Percent
	case .Concat:       kind = .Concat
	case .Cast:         kind = .Cast
	case .Empty_Brackets, .Op:
		switch l.src[st.lo] {
		case '!': l.err_msg = "unexpected '!'"
		case '|': l.err_msg = "unexpected '|' (use '||' for string concatenation)"
		case ':': l.err_msg = "unexpected ':'"
		case:     l.err_msg = "unexpected character"
		}
		return {kind = .Error, lo = st.lo, hi = st.hi}
	}
	return {kind = kind, lo = st.lo, hi = st.hi, quote = st.quote}
}

@(private)
token_raw :: #force_inline proc "contextless" (src: []u8, tok: Token) -> string {
	return string(src[tok.lo:tok.hi])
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
