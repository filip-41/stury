package xpath

import "core:unicode/utf8"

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
	end:    int,
	text:   string,
	prefix: string, // for `.Name` / `.Var` with `prefix:local` or `prefix:*`
	local:  string, // for `.Name` / `.Var` (local name, or `"*"` for `prefix:*`)
	err:    string,
}

@(private)
Lexer :: struct {
	src:      string,
	pos:      int,
	prev:     Tok_Kind,
	has_prev: bool,
}

@(private = "file")
is_xpath_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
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
	case r < 0x80:
		return is_ncname_start_ascii(u8(r))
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
	if r < 0x80 {
		return is_ncname_char_ascii(u8(r))
	}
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

// XPath 1.0 §3.7: returns true when `*` and `and`/`or`/`mod`/`div` must be recognized as operators.
@(private = "file")
expect_operator :: proc "contextless" (l: ^Lexer) -> bool {
	if !l.has_prev {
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
	for l.pos < len(l.src) && is_xpath_ws(l.src[l.pos]) {
		l.pos += 1
	}
	if l.pos >= len(l.src) {
		return {kind = .Eof, start = l.pos, end = l.pos}
	}
	start := l.pos
	c := l.src[start]
	op_ctx := expect_operator(l)

	defer {
		if tok.kind != .Eof && tok.kind != .Error {
			l.prev = tok.kind
			l.has_prev = true
		}
	}

	switch c {
	case '/':
		if start + 1 < len(l.src) && l.src[start + 1] == '/' {
			l.pos = start + 2
			return {kind = .Dbl_Slash, start = start, end = l.pos, text = "//"}
		}
		l.pos = start + 1
		return {kind = .Slash, start = start, end = l.pos, text = "/"}
	case '|':
		l.pos = start + 1
		return {kind = .Pipe, start = start, end = l.pos, text = "|"}
	case '+':
		l.pos = start + 1
		return {kind = .Plus, start = start, end = l.pos, text = "+"}
	case '-':
		l.pos = start + 1
		return {kind = .Minus, start = start, end = l.pos, text = "-"}
	case '=':
		l.pos = start + 1
		return {kind = .Eq, start = start, end = l.pos, text = "="}
	case '!':
		if start + 1 < len(l.src) && l.src[start + 1] == '=' {
			l.pos = start + 2
			return {kind = .Neq, start = start, end = l.pos, text = "!="}
		}
		return {kind = .Error, start = start, end = start + 1, err = "unexpected '!' (expected '!=')"}
	case '<':
		if start + 1 < len(l.src) && l.src[start + 1] == '=' {
			l.pos = start + 2
			return {kind = .Le, start = start, end = l.pos, text = "<="}
		}
		l.pos = start + 1
		return {kind = .Lt, start = start, end = l.pos, text = "<"}
	case '>':
		if start + 1 < len(l.src) && l.src[start + 1] == '=' {
			l.pos = start + 2
			return {kind = .Ge, start = start, end = l.pos, text = ">="}
		}
		l.pos = start + 1
		return {kind = .Gt, start = start, end = l.pos, text = ">"}
	case '(':
		l.pos = start + 1
		return {kind = .LParen, start = start, end = l.pos, text = "("}
	case ')':
		l.pos = start + 1
		return {kind = .RParen, start = start, end = l.pos, text = ")"}
	case '[':
		l.pos = start + 1
		return {kind = .LBracket, start = start, end = l.pos, text = "["}
	case ']':
		l.pos = start + 1
		return {kind = .RBracket, start = start, end = l.pos, text = "]"}
	case '@':
		l.pos = start + 1
		return {kind = .At, start = start, end = l.pos, text = "@"}
	case ',':
		l.pos = start + 1
		return {kind = .Comma, start = start, end = l.pos, text = ","}
	case ':':
		if start + 1 < len(l.src) && l.src[start + 1] == ':' {
			l.pos = start + 2
			return {kind = .Dbl_Colon, start = start, end = l.pos, text = "::"}
		}
		return {kind = .Error, start = start, end = start + 1, err = "unexpected ':' (expected '::')"}
	case '*':
		l.pos = start + 1
		k := Tok_Kind.Star_Mul if op_ctx else Tok_Kind.Star_Wild
		return {kind = k, start = start, end = l.pos, text = "*"}
	case '.':
		if start + 1 < len(l.src) && l.src[start + 1] == '.' {
			l.pos = start + 2
			return {kind = .Dot_Dot, start = start, end = l.pos, text = ".."}
		}
		if start + 1 < len(l.src) && l.src[start + 1] >= '0' && l.src[start + 1] <= '9' {
			p := start + 1
			for p < len(l.src) && l.src[p] >= '0' && l.src[p] <= '9' {
				p += 1
			}
			l.pos = p
			return {kind = .Number, start = start, end = p, text = l.src[start:p]}
		}
		l.pos = start + 1
		return {kind = .Dot, start = start, end = l.pos, text = "."}
	case '\'', '"':
		quote := c
		p := start + 1
		for p < len(l.src) && l.src[p] != quote {
			p += 1
		}
		if p >= len(l.src) {
			return {kind = .Error, start = start, end = p, err = "unterminated string literal"}
		}
		l.pos = p + 1
		return {kind = .String, start = start, end = l.pos, text = l.src[start + 1 : p]}
	case '$':
		n1_end, ok := scan_ncname(l.src, start + 1)
		if !ok {
			return {kind = .Error, start = start, end = start + 1, err = "expected variable name after '$'"}
		}
		if n1_end < len(l.src) && l.src[n1_end] == ':' && !(n1_end + 1 < len(l.src) && l.src[n1_end + 1] == ':') {
			n2_end, ok2 := scan_ncname(l.src, n1_end + 1)
			if !ok2 {
				return {kind = .Error, start = n1_end + 1, end = n1_end + 1, err = "expected local variable name after ':'"}
			}
			l.pos = n2_end
			return {
				kind   = .Var,
				start  = start,
				end    = n2_end,
				text   = l.src[start + 1 : n2_end],
				prefix = l.src[start + 1 : n1_end],
				local  = l.src[n1_end + 1 : n2_end],
			}
		}
		l.pos = n1_end
		name := l.src[start + 1 : n1_end]
		return {kind = .Var, start = start, end = n1_end, text = name, local = name}
	case '0' ..= '9':
		p := start
		for p < len(l.src) && l.src[p] >= '0' && l.src[p] <= '9' {
			p += 1
		}
		if p < len(l.src) && l.src[p] == '.' {
			p += 1
			for p < len(l.src) && l.src[p] >= '0' && l.src[p] <= '9' {
				p += 1
			}
		}
		l.pos = p
		return {kind = .Number, start = start, end = p, text = l.src[start:p]}
	}

	// NCName, QName (`prefix:local`), `prefix:*`, or OperatorName (`and`/`or`/`mod`/`div`).
	n1_end, ok := scan_ncname(l.src, start)
	if !ok {
		return {kind = .Error, start = start, end = start + 1, err = "unexpected character in XPath expression"}
	}
	first := l.src[start:n1_end]

	if op_ctx {
		switch first {
		case "and":
			l.pos = n1_end
			return {kind = .Op_And, start = start, end = n1_end, text = first}
		case "or":
			l.pos = n1_end
			return {kind = .Op_Or, start = start, end = n1_end, text = first}
		case "mod":
			l.pos = n1_end
			return {kind = .Op_Mod, start = start, end = n1_end, text = first}
		case "div":
			l.pos = n1_end
			return {kind = .Op_Div, start = start, end = n1_end, text = first}
		}
	}

	// Check for `prefix:local` or `prefix:*` (but NOT `axis::`!).
	if n1_end < len(l.src) && l.src[n1_end] == ':' && !(n1_end + 1 < len(l.src) && l.src[n1_end + 1] == ':') {
		if n1_end + 1 < len(l.src) && l.src[n1_end + 1] == '*' {
			l.pos = n1_end + 2
			return {
				kind   = .Name,
				start  = start,
				end    = l.pos,
				text   = l.src[start:l.pos],
				prefix = first,
				local  = "*",
			}
		}
		n2_end, ok2 := scan_ncname(l.src, n1_end + 1)
		if !ok2 {
			return {kind = .Error, start = n1_end + 1, end = n1_end + 1, err = "expected local name or '*' after ':'"}
		}
		l.pos = n2_end
		return {
			kind   = .Name,
			start  = start,
			end    = n2_end,
			text   = l.src[start:n2_end],
			prefix = first,
			local  = l.src[n1_end + 1 : n2_end],
		}
	}

	l.pos = n1_end
	return {kind = .Name, start = start, end = n1_end, text = first, local = first}
}
