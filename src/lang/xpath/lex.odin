package xpath

import "core:unicode/utf8"
import "stury:lib/base/kernel"

// W3C XPath 1.0 §3.7 context-sensitive lexer.

@(private)
Tok_Kind :: enum u8 {
	Eof,
	Error,
	Slash,      // `/`
	Dbl_Slash,  // `//`
	Pipe,       // `|`
	Plus,       // `+`
	Minus,      // `-`
	Eq,         // `=`
	Neq,        // `!=`
	Lt,         // `<`
	Le,         // `<=`
	Gt,         // `>`
	Ge,         // `>=`
	LParen,     // `(`
	RParen,     // `)`
	LBracket,   // `[`
	RBracket,   // `]`
	Dot,        // `.`
	Dot_Dot,    // `..`
	At,         // `@`
	Comma,      // `,`
	Dbl_Colon,  // `::`
	Star_Wild,  // `*` as NameTest
	Star_Mul,   // `*` as MultiplyOperator
	Op_And,     // `and`
	Op_Or,      // `or`
	Op_Mod,     // `mod`
	Op_Div,     // `div`
	Name,       // NCName or QName (`prefix:local` or `prefix:*`)
	Number,     // numeric literal
	String,     // `'...'` or `"..."` (text excludes quotes)
	Var,        // `$QName` (text excludes `$`)
}

@(private)
Token :: struct {
	kind:   Tok_Kind,
	start:  int,
	text:   string,
	prefix: string, // for `.Name` / `.Var` with `prefix:local` or `prefix:*`
	local:  string, // for `.Name` / `.Var` (local name, or `"*"` for `prefix:*`)
	err:    string,
}

@(private)
Lexer :: struct {
	src:  string,
	pos:  int,
	prev: Tok_Kind,
}

@(private = "file")
is_ncname_start_ascii :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

@(private = "file")
is_ncname_char_ascii :: #force_inline proc "contextless" (c: u8) -> bool {
	return is_ncname_start_ascii(c) || (c >= '0' && c <= '9') || c == '-' || c == '.'
}

@(private = "file")
is_ncname_start_rune :: proc "contextless" (r: rune) -> bool {
	switch {
	case 0xC0 <= r && r <= 0xD6, 0xD8 <= r && r <= 0xF6, 0xF8 <= r && r <= 0x2FF:
		return true
	case 0x370 <= r && r <= 0x37D, 0x37F <= r && r <= 0x1FFF:
		return true
	case 0x200C <= r && r <= 0x200D, 0x2070 <= r && r <= 0x218F:
		return true
	case 0x2C00 <= r && r <= 0x2FEF, 0x3001 <= r && r <= 0xD7FF:
		return true
	case 0xF900 <= r && r <= 0xFDCF, 0xFDF0 <= r && r <= 0xFFFD, 0x10000 <= r && r <= 0xEFFFF:
		return true
	}
	return false
}

@(private = "file")
is_ncname_rune :: proc "contextless" (r: rune) -> bool {
	return is_ncname_start_rune(r) || r == 0xB7 || (0x300 <= r && r <= 0x36F) || (0x203F <= r && r <= 0x2040)
}

@(private = "file")
scan_ncname :: proc "contextless" (src: string, start: int) -> (end: int, ok: bool) {
	if start >= len(src) {
		return start, false
	}
	p := start
	if src[p] < 0x80 {
		if !is_ncname_start_ascii(src[p]) {
			return start, false
		}
		p += 1
	} else {
		r, w := utf8.decode_rune_in_string(src[p:])
		if r == utf8.RUNE_ERROR && w <= 1 || !is_ncname_start_rune(r) {
			return start, false
		}
		p += w
	}
	for p < len(src) {
		if src[p] < 0x80 {
			if !is_ncname_char_ascii(src[p]) {
				break
			}
			p += 1
		} else {
			r, w := utf8.decode_rune_in_string(src[p:])
			if r == utf8.RUNE_ERROR && w <= 1 || !is_ncname_rune(r) {
				break
			}
			p += w
		}
	}
	return p, true
}

@(private = "file")
scan_number :: proc "contextless" (l: ^Lexer, start: int, saw_dot: bool) -> Token {
	p := start + 1 if saw_dot else start
	for p < len(l.src) && l.src[p] >= '0' && l.src[p] <= '9' {
		p += 1
	}
	if !saw_dot && p < len(l.src) && l.src[p] == '.' {
		p += 1
		for p < len(l.src) && l.src[p] >= '0' && l.src[p] <= '9' {
			p += 1
		}
	}
	l.pos = p
	return {kind = .Number, start = start, text = l.src[start:p]}
}

@(private = "file")
scan_qname :: proc "contextless" (l: ^Lexer, kind: Tok_Kind, tok_start, name_start, n1_end: int, allow_wild: bool) -> Token {
	first := l.src[name_start:n1_end]
	if n1_end < len(l.src) && l.src[n1_end] == ':' && !(n1_end + 1 < len(l.src) && l.src[n1_end + 1] == ':') {
		if allow_wild && n1_end + 1 < len(l.src) && l.src[n1_end + 1] == '*' {
			l.pos = n1_end + 2
			return {kind = kind, start = tok_start, text = l.src[name_start:l.pos], prefix = first, local = "*"}
		}
		n2_end, ok2 := scan_ncname(l.src, n1_end + 1)
		if !ok2 {
			msg := "expected local name or '*' after ':'" if allow_wild else "expected local variable name after ':'"
			return {kind = .Error, start = n1_end + 1, err = msg}
		}
		l.pos = n2_end
		return {
			kind   = kind,
			start  = tok_start,
			text   = l.src[name_start:n2_end],
			prefix = first,
			local  = l.src[n1_end + 1 : n2_end],
		}
	}
	l.pos = n1_end
	return {kind = kind, start = tok_start, text = first, local = first}
}

// XPath 1.0 §3.7: returns true when `*` and `and`/`or`/`mod`/`div` must be recognized as operators.
@(private = "file")
expect_operator :: proc "contextless" (l: ^Lexer) -> bool {
	if l.prev == .Eof {
		return false
	}
	#partial switch l.prev {
	case .At, .Dbl_Colon, .LParen, .LBracket, .Comma,
	     .Slash, .Dbl_Slash, .Pipe, .Plus, .Minus,
	     .Eq, .Neq, .Lt, .Le, .Gt, .Ge,
	     .Star_Mul, .Op_And, .Op_Or, .Op_Mod, .Op_Div:
		return false
	}
	return true
}

@(private)
lex_next :: proc "contextless" (l: ^Lexer) -> (tok: Token) {
	for l.pos < len(l.src) && kernel.is_ws(l.src[l.pos]) {
		l.pos += 1
	}
	if l.pos >= len(l.src) {
		return {kind = .Eof, start = l.pos}
	}
	start := l.pos
	c := l.src[start]
	op_ctx := expect_operator(l)

	defer {
		if tok.kind != .Eof && tok.kind != .Error {
			l.prev = tok.kind
		}
	}

	switch c {
	case '/':
		if start + 1 < len(l.src) && l.src[start + 1] == '/' {
			l.pos = start + 2
			return {kind = .Dbl_Slash, start = start, text = "//"}
		}
		l.pos = start + 1
		return {kind = .Slash, start = start, text = "/"}
	case '|', '+', '-', '=', '(', ')', '[', ']', '@', ',':
		l.pos = start + 1
		kind: Tok_Kind
		switch c {
		case '|': kind = .Pipe
		case '+': kind = .Plus
		case '-': kind = .Minus
		case '=': kind = .Eq
		case '(': kind = .LParen
		case ')': kind = .RParen
		case '[': kind = .LBracket
		case ']': kind = .RBracket
		case '@': kind = .At
		case ',': kind = .Comma
		}
		return {kind = kind, start = start, text = l.src[start : start + 1]}
	case '!':
		if start + 1 < len(l.src) && l.src[start + 1] == '=' {
			l.pos = start + 2
			return {kind = .Neq, start = start, text = "!="}
		}
		return {kind = .Error, start = start, err = "unexpected '!' (expected '!=')"}
	case '<':
		if start + 1 < len(l.src) && l.src[start + 1] == '=' {
			l.pos = start + 2
			return {kind = .Le, start = start, text = "<="}
		}
		l.pos = start + 1
		return {kind = .Lt, start = start, text = "<"}
	case '>':
		if start + 1 < len(l.src) && l.src[start + 1] == '=' {
			l.pos = start + 2
			return {kind = .Ge, start = start, text = ">="}
		}
		l.pos = start + 1
		return {kind = .Gt, start = start, text = ">"}
	case ':':
		if start + 1 < len(l.src) && l.src[start + 1] == ':' {
			l.pos = start + 2
			return {kind = .Dbl_Colon, start = start, text = "::"}
		}
		return {kind = .Error, start = start, err = "unexpected ':' (expected '::')"}
	case '*':
		l.pos = start + 1
		return {kind = .Star_Mul if op_ctx else .Star_Wild, start = start, text = "*"}
	case '.':
		if start + 1 < len(l.src) && l.src[start + 1] == '.' {
			l.pos = start + 2
			return {kind = .Dot_Dot, start = start, text = ".."}
		}
		if start + 1 < len(l.src) && l.src[start + 1] >= '0' && l.src[start + 1] <= '9' {
			return scan_number(l, start, true)
		}
		l.pos = start + 1
		return {kind = .Dot, start = start, text = "."}
	case '\'', '"':
		quote := c
		p := start + 1
		for p < len(l.src) && l.src[p] != quote {
			p += 1
		}
		if p >= len(l.src) {
			return {kind = .Error, start = start, err = "unterminated string literal"}
		}
		l.pos = p + 1
		return {kind = .String, start = start, text = l.src[start + 1 : p]}
	case '$':
		n1_end, ok := scan_ncname(l.src, start + 1)
		if !ok {
			return {kind = .Error, start = start, err = "expected variable name after '$'"}
		}
		return scan_qname(l, .Var, start, start + 1, n1_end, false)
	case '0' ..= '9':
		return scan_number(l, start, false)
	}

	// NCName, QName (`prefix:local`), `prefix:*`, or OperatorName (`and`/`or`/`mod`/`div`).
	n1_end, ok := scan_ncname(l.src, start)
	if !ok {
		return {kind = .Error, start = start, err = "unexpected character in XPath expression"}
	}
	first := l.src[start:n1_end]

	if op_ctx {
		switch first {
		case "and":
			l.pos = n1_end
			return {kind = .Op_And, start = start, text = first}
		case "or":
			l.pos = n1_end
			return {kind = .Op_Or, start = start, text = first}
		case "mod":
			l.pos = n1_end
			return {kind = .Op_Mod, start = start, text = first}
		case "div":
			l.pos = n1_end
			return {kind = .Op_Div, start = start, text = first}
		}
	}

	return scan_qname(l, .Name, start, start, n1_end, true)
}
