package peg

import "base:runtime"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/regex"
import "stury:lib/base/spell"

@(private)
Node_Kind :: enum u8 {
	Lit, Class, Any, Regex, Call, Seq, Choice, Repeat, And, Not, Obj, Arr, Capture, Field, Const_Field, Coerce,
}

@(private)
Ast_Node :: struct {
	kind:        Node_Kind,
	offset:      int,
	s:           string, // literal text, rule name, field name, or regex pattern
	children:    []^Ast_Node,
	child:       ^Ast_Node,
	id:          i32, // class_id for .Class, regex_id for .Regex
	rule_id:     u16,
	min_rep:     i32,
	max_rep:     i32, // -1 for unbounded (*, +, {m,})
	coerce:      Coerce_Kind,
	const_val:   Const_Val,
	regex_flags: regex.Flags,
	first:       First_Set,
}

@(private)
Ast_Rule :: struct {
	name:       string,
	offset:     int,
	is_lexical: bool,
	is_silent:  bool,
	is_skip:    bool,
	body:       ^Ast_Node,
}

@(private)
Ast_Grammar :: struct {
	rules:      [dynamic]Ast_Rule,
	classes:    [dynamic]Char_Class,
	warnings:   [dynamic]Warning,
	entry_rule: u16,
	skip_rule:  u16,
	has_skip:   bool,
}

@(private = "file")
Tok_Kind :: enum u8 {
	Eof, Error, Ident, Kw_Skip, Arrow_Left, Colon_Eq, Slash, Semicolon, Colon, Eq, Comma,
	Amp, Bang, Question, Star, Plus, Dot, LParen, RParen, LBrace, RBrace, Arr_Open, RBracket,
	LAngle, RAngle, String_Raw, String_Esc, Char_Class, Regex, Number,
}

@(private = "file")
Token :: struct {
	kind:           Tok_Kind,
	lo, hi:         int,
	aux_lo, aux_hi: int, // flags slice for .Regex
	spaced:         bool,
	err:            string,
}

@(private = "file")
Parser :: struct {
	src:         string,
	pos:         int,
	cur, peek:   Token,
	arena_alloc: runtime.Allocator,
	out_alloc:   runtime.Allocator,
	err_alloc:   runtime.Allocator,
	oom:         ^bool,
	err:         Error,
	has_err:     bool,
	depth:       int,
	in_lexical:  bool,
	in_obj:      bool,
	classes:     [dynamic]Char_Class,
	warnings:    [dynamic]Warning,
}

@(private = "file")
ERR_SYNTAX_RULE_ONLY :: "field captures and '{ ... }' object constructors require a syntax rule ('<-'), not ':=' or '<...>'"

@(private)
make_error :: proc "contextless" (src: string, offset: int, msg: string) -> Error {
	line, col := offset_to_line_col(src, offset)
	return Error{message = msg, offset = offset, line = line, col = col}
}

@(private)
make_error_parts :: proc(src: string, offset: int, alloc: runtime.Allocator, parts: ..string) -> Error {
	line, col := offset_to_line_col(src, offset)
	msg, aerr := strings.concatenate(parts, alloc)
	if aerr != nil { return Error{message = "out of memory", offset = offset, line = line, col = col} }
	return Error{message = msg, offset = offset, line = line, col = col, owned = true}
}

@(private = "file")
fail_parse :: proc(p: ^Parser, offset: int, msg: string) {
	if !p.has_err {
		p.err = make_error(p.src, offset, msg)
		p.has_err = true
	}
}

@(private = "file")
is_ident_start :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

@(private = "file")
is_ident_cont :: proc "contextless" (c: u8) -> bool {
	return is_ident_start(c) || (c >= '0' && c <= '9')
}

@(private = "file")
is_digit :: proc "contextless" (c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private = "file")
hex_val :: proc "contextless" (c: u8) -> (u32, bool) {
	v := spell.HEX_NIBBLE[c]
	return u32(v), v != 0xFF
}

// Scans a single- or double-quoted PEG string literal starting at `src[start]` (handling `\` escapes and `''`).
// Returns `(end_pos, true)` pointing just past the closing quote, or `(i, false)` on EOF / trailing backslash.
scan_string_literal :: proc "contextless" (src: string, start: int) -> (end_pos: int, ok: bool) {
	n := len(src)
	quote := src[start]
	i := start + 1
	for i < n {
		ch := src[i]
		if ch == '\\' {
			if i + 1 >= n { break }
			i += 2
			continue
		}
		if ch == quote {
			if quote == '\'' && i + 1 < n && src[i + 1] == '\'' { i += 2; continue }
			return i + 1, true
		}
		i += 1
	}
	return i, false
}

// Scans a PEG `[...]` character class starting at `src[start]` (handling leading `^` and `\` escapes).
// Returns `(end_pos, true)` pointing just past `]`, or `(i, false)` on EOF / trailing backslash.
scan_class_literal :: proc "contextless" (src: string, start: int) -> (end_pos: int, ok: bool) {
	n := len(src)
	i := start + 1
	if i < n && src[i] == '^' { i += 1 }
	for i < n {
		if src[i] == '\\' {
			if i + 1 >= n { break }
			i += 2
			continue
		}
		if src[i] == ']' { return i + 1, true }
		i += 1
	}
	return i, false
}

// Skips a POSIX bracket expression (`[:...:]`, `[....]`, `[=...=]`) inside a regex `[...]` class.
@(private = "file")
skip_posix_bracket :: proc "contextless" (src: string, i: int) -> (next: int, ok: bool) {
	n := len(src)
	if i + 1 >= n || src[i] != '[' { return i, false }
	delim := src[i + 1]
	if delim != ':' && delim != '.' && delim != '=' { return i, false }
	for j := i + 2; j + 1 < n && src[j] != ']'; j += 1 {
		if src[j] == delim && src[j + 1] == ']' { return j + 2, true }
	}
	return i, false
}

// Returns the byte index past `)` of a `(?#...)` regex comment starting at `at`, or -1 if unclosed.
@(private = "file")
regex_comment_end :: proc "contextless" (src: string, at: int) -> int {
	for j := at + 3; j < len(src); j += 1 {
		if src[j] == '\\' { j += 1 } else if src[j] == ')' { return j + 1 }
	}
	return -1
}

// Advances one step inside a regex `[...]` class (escapes, POSIX brackets, nested `&&[...]`, and `]`).
@(private = "file")
regex_step_class :: proc "contextless" (src: string, i: int, cls_depth: ^int, cls_start: ^bool) -> (next: int, ok: bool) {
	n, ch := len(src), src[i]
	if ch == '\\' {
		if i + 1 >= n { return n, false }
		cls_start^ = false
		return i + 2, true
	}
	if nxt, matched := skip_posix_bracket(src, i); matched {
		cls_start^ = false
		return nxt, true
	}
	if ch == '&' && i + 2 < n && src[i + 1] == '&' && src[i + 2] == '[' {
		cls_depth^ += 1
		cls_start^ = true
		nxt := i + 3
		if nxt < n && src[nxt] == '^' { nxt += 1 }
		return nxt, true
	}
	if ch == ']' && !cls_start^ { cls_depth^ -= 1 }
	cls_start^ = false
	return i + 1, true
}

// Returns whether a subroutine call target starting at `pat[start:]` up to `close` resolves to group 0.
@(private = "file")
regex_is_call0 :: proc "contextless" (pat: string, start: int, close: u8, opened_groups: int) -> bool {
	j, n := start, len(pat)
	neg := false
	if j < n && pat[j] == '-' { neg = true; j += 1 }
	if j >= n || pat[j] < '0' || pat[j] > '9' { return false }
	val := 0
	for j < n && pat[j] >= '0' && pat[j] <= '9' {
		val = min(val * 10 + int(pat[j] - '0'), 1_000_000)
		j += 1
	}
	if j >= n || pat[j] != close { return false }
	return (val == opened_groups + 1) if neg else (val == 0)
}

@(private)
Regex_Scan :: struct {
	end_pos:        int,
	closed:         bool,
	has_zero_width: bool,
	uses_behind:    bool,
	uses_rec0:      bool,
	unclosed_quote: bool,
	end_extend:     bool,
}

// Scans an Oniguruma regex body starting at `start`, optionally stopping at an unescaped `/` delimiter,
// while tracking escapes, `\Q...\E` literal quotes, `(?#...)` comments, inline `(?x)` / `(?-x)` `#` comments,
// POSIX bracket expressions, nested `&&[...]` classes, zero-width/behind assertions, and group-0 recursion.
@(private)
scan_regex_body :: proc "contextless" (src: string, start: int, init_extend, stop_slash: bool) -> (r: Regex_Scan) {
	n := len(src)
	i, cls_depth, depth, opened_groups := start, 0, 0, 0
	cls_start, in_quote, extend := false, false, init_extend
	ext_stack: [128]bool

	scan: for i < n {
		if cls_depth > 0 {
			nxt, cok := regex_step_class(src, i, &cls_depth, &cls_start)
			if !cok { break scan }
			i = nxt
			continue
		}
		ch := src[i]
		if in_quote {
			if ch == '\\' && i + 1 < n {
				nc := src[i + 1]
				if nc == 'E' { in_quote = false; i += 2; continue }
				if stop_slash && nc == '/' { i += 2; continue }
			}
			if stop_slash && ch == '/' { r.closed = true; break scan }
			i += 1
			continue
		}
		if extend && ch == '#' {
			for i += 1; i < n && src[i] != '\n' && (!stop_slash || src[i] != '/'); i += 1 {
				if stop_slash && src[i] == '\\' && i + 1 < n && src[i + 1] == '/' { i += 1 }
			}
			continue
		}
		if ch == '\\' {
			if i + 1 >= n { break scan }
			switch src[i + 1] {
			case 'Q':                in_quote = true
			case 'b', 'B', 'A', 'G': r.has_zero_width, r.uses_behind = true, true
			case 'Z', 'z':           r.has_zero_width = true
			case 'g':
				if i + 2 < n && (src[i + 2] == '<' || src[i + 2] == '\'') {
					close: u8 = '>' if src[i + 2] == '<' else '\''
					if regex_is_call0(src, i + 3, close, opened_groups) { r.uses_rec0 = true }
				}
			}
			i += 2
			continue
		}
		switch ch {
		case '[':
			cls_depth, cls_start = 1, true
			i += 1
			if i < n && src[i] == '^' { i += 1 }
			continue
		case '^': r.has_zero_width, r.uses_behind = true, true
		case '$': r.has_zero_width = true
		case '/':
			if stop_slash { r.closed = true; break scan }
		case ')':
			if depth > 0 {
				depth -= 1
				if depth < len(ext_stack) { extend = ext_stack[depth] }
			}
		case '(':
			if i + 2 < n && src[i + 1] == '?' {
				c2 := src[i + 2]
				switch c2 {
				case '#':
					next := regex_comment_end(src, i)
					if next < 0 { break scan }
					i = next
					continue scan
				case '=', '!':
					r.has_zero_width = true
				case '<':
					if i + 3 < n && (src[i + 3] == '=' || src[i + 3] == '!') {
						r.has_zero_width, r.uses_behind = true, true
					} else {
						opened_groups += 1
					}
				case '\'':
					opened_groups += 1
				case 'R':
					if i + 3 < n && src[i + 3] == ')' { r.uses_rec0 = true }
				case '0' ..= '9', '-', '+', 'i', 'm', 's', 'x':
					if (c2 >= '0' && c2 <= '9') || (c2 == '-' && i + 3 < n && src[i + 3] >= '0' && src[i + 3] <= '9') {
						if regex_is_call0(src, i + 2, ')', opened_groups) { r.uses_rec0 = true }
					} else if c2 != '+' {
						j, neg, new_ext := i + 2, false, extend
						for j < n {
							oc := src[j]
							if oc == '-' { neg = true; j += 1 } else if oc == 'x' { new_ext = !neg; j += 1 } else if oc == 'i' || oc == 'm' || oc == 's' { j += 1 } else { break }
						}
						if j < n && src[j] == ')' { extend = new_ext; i = j + 1; continue scan }
						if j < n && src[j] == ':' {
							if depth < len(ext_stack) { ext_stack[depth] = extend }
							depth += 1
							extend = new_ext
							i = j + 1
							continue scan
						}
					}
				}
			} else if !(i + 1 < n && src[i + 1] == '*') {
				opened_groups += 1
			}
			if depth < len(ext_stack) { ext_stack[depth] = extend }
			depth += 1
		}
		i += 1
	}

	r.end_pos = i
	r.unclosed_quote = in_quote
	r.end_extend = extend
	return r
}

// Scans a `~r/.../flags` regex literal starting at `tilde_pos`, handling escapes, `\Q...\E`
// literal quotes, `(?#...)` comments, inline `(?x)` / `(?-x)` `#` comments, POSIX bracket
// expressions, and nested Oniguruma `&&[...]` character classes.
@(require_results)
scan_regex_literal :: proc "contextless" (src: string, tilde_pos: int) -> (pat_lo, pat_hi, flags_lo, flags_hi, end_pos: int, ok: bool) {
	n := len(src)
	if tilde_pos < 0 || tilde_pos + 2 >= n || src[tilde_pos] != '~' || src[tilde_pos + 1] != 'r' || src[tilde_pos + 2] != '/' {
		return 0, 0, 0, 0, tilde_pos, false
	}
	pat_lo = tilde_pos + 3
	sc := scan_regex_body(src, pat_lo, init_extend = false, stop_slash = true)
	if !sc.closed { return 0, 0, 0, 0, n, false }
	pat_hi = sc.end_pos
	i := pat_hi + 1
	flags_lo = i
	for i < n && ((src[i] >= 'a' && src[i] <= 'z') || (src[i] >= 'A' && src[i] <= 'Z')) { i += 1 }
	return pat_lo, pat_hi, flags_lo, i, i, true
}

@(private = "file")
lex_next :: proc(p: ^Parser) -> Token {
	src := p.src
	n := len(src)
	i := p.pos
	spaced := false

	// Skip whitespace and `# ...` line comments.
	for i < n {
		c := src[i]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			spaced = true
			i += 1
		} else if c == '#' {
			spaced = true
			for i += 1; i < n && src[i] != '\n'; i += 1 {}
		} else {
			break
		}
	}

	p.pos = i
	if i >= n { return Token{kind = .Eof, lo = i, hi = i, spaced = spaced} }

	start := i
	c := src[i]

	if idx := strings.index_byte("/;=,&!?*+.(){}]>", c); idx >= 0 {
		kinds := [16]Tok_Kind{
			.Slash, .Semicolon, .Eq, .Comma, .Amp, .Bang, .Question, .Star,
			.Plus, .Dot, .LParen, .RParen, .LBrace, .RBrace, .RBracket, .RAngle,
		}
		p.pos = i + 1
		return Token{kind = kinds[idx], lo = start, hi = i + 1, spaced = spaced}
	}

	switch c {
	case '<':
		if i + 1 < n && src[i + 1] == '-' { p.pos = i + 2; return Token{kind = .Arrow_Left, lo = start, hi = i + 2, spaced = spaced} }
		p.pos = i + 1
		return Token{kind = .LAngle, lo = start, hi = i + 1, spaced = spaced}
	case ':':
		if i + 1 < n && src[i + 1] == '=' { p.pos = i + 2; return Token{kind = .Colon_Eq, lo = start, hi = i + 2, spaced = spaced} }
		p.pos = i + 1
		return Token{kind = .Colon, lo = start, hi = i + 1, spaced = spaced}
	case '@':
		if i + 1 < n && src[i + 1] == '[' { p.pos = i + 2; return Token{kind = .Arr_Open, lo = start, hi = i + 2, spaced = spaced} }
		p.pos = i + 1
		return Token{kind = .Error, lo = start, hi = i + 1, spaced = spaced, err = "expected '@[' array constructor"}
	case '%':
		for i += 1; i < n && is_ident_cont(src[i]); i += 1 {}
		p.pos = i
		if src[start:i] == "%skip" { return Token{kind = .Kw_Skip, lo = start, hi = i, spaced = spaced} }
		return Token{kind = .Error, lo = start, hi = i, spaced = spaced, err = "unknown PEG directive (only '%skip' is supported)"}
	case '\'', '"':
		end_pos, ok := scan_string_literal(src, start)
		p.pos = end_pos
		if ok {
			return Token{kind = .String_Raw if c == '\'' else .String_Esc, lo = start, hi = end_pos, spaced = spaced}
		}
		msg := "unterminated single-quoted string literal" if c == '\'' else "unterminated double-quoted string literal"
		return Token{kind = .Error, lo = start, hi = end_pos, spaced = spaced, err = msg}
	case '[':
		end_pos, ok := scan_class_literal(src, start)
		p.pos = end_pos
		if ok {
			return Token{kind = .Char_Class, lo = start, hi = end_pos, spaced = spaced}
		}
		return Token{kind = .Error, lo = start, hi = end_pos, spaced = spaced, err = "unterminated character class"}
	case '~':
		if i + 2 >= n || src[i + 1] != 'r' || src[i + 2] != '/' {
			p.pos = i + 1
			return Token{kind = .Error, lo = start, hi = i + 1, spaced = spaced, err = "expected '~r/.../' regex terminal"}
		}
		pat_lo, pat_hi, flags_lo, flags_hi, end_pos, ok := scan_regex_literal(src, i)
		if !ok {
			p.pos = n
			return Token{kind = .Error, lo = start, hi = n, spaced = spaced, err = "unterminated '~r/.../' regex terminal"}
		}
		p.pos = end_pos
		return Token{kind = .Regex, lo = pat_lo, hi = pat_hi, aux_lo = flags_lo, aux_hi = flags_hi, spaced = spaced}
	}

	if is_ident_start(c) {
		for i += 1; i < n && is_ident_cont(src[i]); i += 1 {}
		p.pos = i
		return Token{kind = .Ident, lo = start, hi = i, spaced = spaced}
	}

	if is_digit(c) || (c == '-' && i + 1 < n && is_digit(src[i + 1])) {
		if c == '-' { i += 1 }
		for i < n && is_digit(src[i]) { i += 1 }
		if i < n && src[i] == '.' && i + 1 < n && is_digit(src[i + 1]) {
			for i += 1; i < n && is_digit(src[i]); i += 1 {}
		}
		if i < n && (src[i] == 'e' || src[i] == 'E') {
			j := i + 1
			if j < n && (src[j] == '+' || src[j] == '-') { j += 1 }
			if j < n && is_digit(src[j]) { for i = j; i < n && is_digit(src[i]); i += 1 {} }
		}
		p.pos = i
		return Token{kind = .Number, lo = start, hi = i, spaced = spaced}
	}

	p.pos = i + 1
	return Token{kind = .Error, lo = start, hi = i + 1, spaced = spaced, err = "unexpected character in PEG grammar"}
}

@(private = "file")
advance :: proc(p: ^Parser) {
	p.cur = p.peek
	p.peek = lex_next(p)
}

@(private = "file")
tok_text :: proc "contextless" (p: ^Parser, t: Token) -> string {
	return p.src[t.lo:t.hi]
}

@(private = "file")
make_node :: proc(p: ^Parser, val: Ast_Node) -> ^Ast_Node {
	node, aerr := new(Ast_Node, p.arena_alloc)
	if aerr != nil || node == nil || p.oom^ {
		fail_parse(p, val.offset, "out of memory")
		return nil
	}
	node^ = val
	return node
}

@(private = "file")
decode_escape :: proc(src: string, i: int) -> (r: rune, next_i: int, err: string) {
	n := len(src)
	if i >= n { return 0, i, "unterminated escape sequence" }
	if idx := strings.index_byte("nrt0\\\"'", src[i]); idx >= 0 {
		vals := [7]rune{'\n', '\r', '\t', 0, '\\', '"', '\''}
		return vals[idx], i + 1, ""
	}
	switch src[i] {
	case 'x':
		if i + 2 >= n { return 0, i, "invalid \\xHH escape" }
		h1, ok1 := hex_val(src[i + 1])
		h2, ok2 := hex_val(src[i + 2])
		if !ok1 || !ok2 { return 0, i, "invalid \\xHH escape" }
		return rune((h1 << 4) | h2), i + 3, ""
	case 'u':
		if i + 1 < n && src[i + 1] == '{' {
			j := i + 2
			val, digits := u32(0), 0
			for j < n && src[j] != '}' {
				h, ok := hex_val(src[j])
				if !ok || digits >= 6 { return 0, i, "invalid \\u{...} escape" }
				val = (val << 4) | h
				digits += 1
				j += 1
			}
			if j >= n || src[j] != '}' || digits == 0 || val > 0x10FFFF || (val >= 0xD800 && val <= 0xDFFF) {
				return 0, i, "invalid \\u{...} Unicode scalar value"
			}
			return rune(val), j + 1, ""
		}
		if i + 4 >= n { return 0, i, "invalid \\uXXXX escape" }
		val: u32 = 0
		for k in 1 ..= 4 {
			h, ok := hex_val(src[i + k])
			if !ok { return 0, i, "invalid \\uXXXX escape" }
			val = (val << 4) | h
		}
		if val >= 0xD800 && val <= 0xDFFF { return 0, i, "invalid surrogate in \\uXXXX escape" }
		return rune(val), i + 5, ""
	}
	return 0, i, "invalid escape sequence"
}

@(private = "file")
decode_string :: proc(p: ^Parser, tok: Token, alloc: runtime.Allocator, borrow_ok := false) -> string {
	raw := p.src[tok.lo + 1 : tok.hi - 1]
	is_single := tok.kind == .String_Raw
	if strings.index_byte(raw, '\\') < 0 && (!is_single || !strings.contains(raw, "''")) {
		if borrow_ok { return raw }
		cloned, _ := strings.clone(raw, alloc)
		if p.oom^ { fail_parse(p, tok.lo, "out of memory"); return "" }
		return cloned
	}
	b := strings.builder_make(alloc)
	for i := 0; i < len(raw); {
		if is_single && raw[i] == '\'' && i + 1 < len(raw) && raw[i + 1] == '\'' {
			strings.write_byte(&b, '\'')
			i += 2
			continue
		}
		if raw[i] == '\\' {
			r, next_i, esc_err := decode_escape(raw, i + 1)
			if esc_err != "" { fail_parse(p, tok.lo + 1 + i, esc_err); return "" }
			if raw[i + 1] == 'x' { strings.write_byte(&b, u8(r)) } else { strings.write_rune(&b, r) }
			i = next_i
			continue
		}
		strings.write_byte(&b, raw[i])
		i += 1
	}
	if p.oom^ { fail_parse(p, tok.lo, "out of memory"); return "" }
	return strings.to_string(b)
}

@(private = "file")
class_set_ascii :: proc(cc: ^Char_Class, b: u8) {
	if b < 128 { cc.ascii[b >> 6] |= u64(1) << (b & 63) }
}

@(private = "file")
class_add_range :: proc(cc: ^Char_Class, ranges: ^[dynamic]Rune_Range, lo, hi: rune) {
	if lo <= 0x7F {
		for r := lo; r <= min(hi, rune(0x7F)); r += 1 { class_set_ascii(cc, u8(r)) }
	}
	if hi >= 0x80 && ranges != nil {
		append(ranges, Rune_Range{lo = max(lo, rune(0x80)), hi = hi})
	}
}

@(private = "file")
class_add_shorthand :: proc(cc: ^Char_Class, ranges: ^[dynamic]Rune_Range, code: u8) {
	lower := code | 0x20
	tmp: Char_Class
	switch lower {
	case 'd': class_add_range(&tmp, nil, '0', '9')
	case 's': for ch in ([6]u8{' ', '\t', '\r', '\n', '\f', '\v'}) { class_set_ascii(&tmp, ch) }
	case 'w':
		class_add_range(&tmp, nil, '0', '9')
		class_add_range(&tmp, nil, 'A', 'Z')
		class_add_range(&tmp, nil, 'a', 'z')
		class_set_ascii(&tmp, '_')
	}
	if code == lower {
		cc.ascii[0] |= tmp.ascii[0]
		cc.ascii[1] |= tmp.ascii[1]
	} else {
		cc.ascii[0] |= ~tmp.ascii[0]
		cc.ascii[1] |= ~tmp.ascii[1]
		append(ranges, Rune_Range{lo = 0x80, hi = utf8.MAX_RUNE})
	}
}

@(private = "file")
parse_class_atom :: proc(raw: string, i: int) -> (r: rune, is_shorthand: bool, short_code: u8, next_i: int, err: string) {
	if raw[i] == '\\' {
		if i + 1 >= len(raw) { return 0, false, 0, i, "unterminated escape in character class" }
		ch := raw[i + 1]
		switch ch {
		case 'd', 'D', 's', 'S', 'w', 'W': return 0, true, ch, i + 2, ""
		case ']', '-', '^', '[', '{', '}': return rune(ch), false, 0, i + 2, ""
		}
		dr, ni, derr := decode_escape(raw, i + 1)
		return dr, false, 0, ni, derr
	}
	dr, w := utf8.decode_rune_in_string(raw[i:])
	return dr, false, 0, i + max(w, 1), ""
}

@(private = "file")
parse_char_class :: proc(p: ^Parser, tok: Token) -> i32 {
	raw := p.src[tok.lo + 1 : tok.hi - 1]
	cc: Char_Class
	i := 0
	if i < len(raw) && raw[i] == '^' { cc.negated = true; i += 1 }
	if i >= len(raw) { fail_parse(p, tok.lo, "empty character class"); return -1 }

	ranges := make([dynamic]Rune_Range, 0, 0, p.out_alloc)
	for i < len(raw) {
		r1, is_short1, code1, next1, err1 := parse_class_atom(raw, i)
		if err1 != "" { fail_parse(p, tok.lo + 1 + i, err1); return -1 }
		if is_short1 {
			class_add_shorthand(&cc, &ranges, code1)
			i = next1
			continue
		}
		if next1 + 1 < len(raw) && raw[next1] == '-' {
			r2, is_short2, _, next2, err2 := parse_class_atom(raw, next1 + 1)
			if err2 != "" { fail_parse(p, tok.lo + 1 + next1 + 1, err2); return -1 }
			if is_short2 { fail_parse(p, tok.lo + 1 + next1, "cannot use character class shorthand in range"); return -1 }
			if r1 > r2 { fail_parse(p, tok.lo + 1 + i, "invalid character class range (start > end)"); return -1 }
			class_add_range(&cc, &ranges, r1, r2)
			i = next2
			continue
		}
		class_add_range(&cc, &ranges, r1, r1)
		i = next1
	}
	cc.ranges = ranges[:]
	raw_clone, _ := strings.clone(p.src[tok.lo:tok.hi], p.out_alloc)
	cc.raw = raw_clone
	id := i32(len(p.classes))
	append(&p.classes, cc)
	if p.oom^ { fail_parse(p, tok.lo, "out of memory"); return -1 }
	return id
}

@(private)
parse_coerce_kind :: proc "contextless" (name: string) -> (Coerce_Kind, bool) {
	switch name {
	case "int":   return .Int, true
	case "float": return .Float, true
	case "bool":  return .Bool, true
	case "null":  return .Null, true
	case "str":   return .Str, true
	}
	return .None, false
}

@(private = "file")
parse_coerce_suffix :: proc(p: ^Parser) -> (kind: Coerce_Kind, offset: int, ok: bool) {
	offset = p.cur.lo
	advance(p)
	if p.cur.kind != .Ident { fail_parse(p, offset, "expected coercion type after ':'"); return .None, offset, false }
	valid: bool
	kind, valid = parse_coerce_kind(tok_text(p, p.cur))
	if !valid {
		fail_parse(p, p.cur.lo, "unknown PEG coercion (expected int, float, bool, null, or str)")
		return .None, offset, false
	}
	advance(p)
	return kind, offset, true
}

@(private = "file")
is_seq_end :: proc "contextless" (p: ^Parser) -> bool {
	#partial switch p.cur.kind {
	case .Eof, .Error, .Slash, .Semicolon, .RParen, .RBrace, .RBracket, .RAngle, .Kw_Skip: return true
	case .Ident: return p.peek.kind == .Arrow_Left || p.peek.kind == .Colon_Eq
	}
	return false
}

@(private)
parse_grammar :: proc(src: string, arena_alloc, out_alloc, err_alloc: runtime.Allocator, oom: ^bool) -> (g: Ast_Grammar, err: Error, ok: bool) {
	p := Parser{
		src         = src,
		arena_alloc = arena_alloc,
		out_alloc   = out_alloc,
		err_alloc   = err_alloc,
		oom         = oom,
		classes     = make([dynamic]Char_Class, 0, 0, out_alloc),
		warnings    = make([dynamic]Warning, 0, 0, out_alloc),
	}
	p.cur = lex_next(&p)
	p.peek = lex_next(&p)
	g.rules = make([dynamic]Ast_Rule, 0, 16, arena_alloc)
	has_entry := false

	for p.cur.kind != .Eof && !p.has_err && !oom^ {
		if p.cur.kind == .Error { fail_parse(&p, p.cur.lo, p.cur.err); break }
		if len(g.rules) >= MAX_RULES { fail_parse(&p, p.cur.lo, "PEG grammar exceeds maximum rule limit"); break }

		is_skip := p.cur.kind == .Kw_Skip
		rule_offset := p.cur.lo
		rule_name: string
		if is_skip {
			rule_name = "%skip"
			advance(&p)
		} else if p.cur.kind == .Ident {
			rule_name = tok_text(&p, p.cur)
			advance(&p)
		} else {
			fail_parse(&p, p.cur.lo, "expected rule name or '%skip'")
			break
		}

		is_lexical := false
		if p.cur.kind == .Arrow_Left {
			if is_skip { fail_parse(&p, p.cur.lo, "%skip rule must use ':=' (lexical)"); break }
			advance(&p)
		} else if p.cur.kind == .Colon_Eq {
			is_lexical = true
			advance(&p)
		} else {
			fail_parse(&p, p.cur.lo, "expected '<-' or ':=' after rule name")
			break
		}

		for existing in g.rules {
			if existing.name == rule_name {
				if !p.has_err && !p.oom^ {
					p.err = make_error_parts(p.src, rule_offset, p.err_alloc, "duplicate PEG rule '", rule_name, "'")
					p.has_err = true
				}
				break
			}
		}
		if p.has_err { break }

		p.in_lexical, p.in_obj = is_lexical, false
		body := parse_choice(&p)
		if p.has_err || body == nil { break }
		if p.cur.kind == .Semicolon { advance(&p) }

		rule_idx := u16(len(g.rules))
		is_silent := is_skip || (len(rule_name) > 0 && rule_name[0] == '_')
		append(&g.rules, Ast_Rule{rule_name, rule_offset, is_lexical, is_silent, is_skip, body})
		if is_skip {
			g.skip_rule, g.has_skip = rule_idx, true
		} else if !has_entry {
			g.entry_rule, has_entry = rule_idx, true
		}
	}

	if oom^ { error_destroy(&p.err, err_alloc); return {}, make_error(src, 0, "out of memory"), false }
	if p.has_err { return {}, p.err, false }
	if !has_entry { return {}, make_error(src, 0, "PEG grammar must define at least one non-%skip rule"), false }
	g.classes = p.classes
	g.warnings = p.warnings
	return g, {}, true
}

@(private = "file")
parse_choice :: proc(p: ^Parser) -> ^Ast_Node {
	p.depth += 1
	defer p.depth -= 1
	if p.depth > MAX_NESTING { fail_parse(p, p.cur.lo, "PEG nesting depth exceeds limit"); return nil }

	start_off := p.cur.lo
	first := parse_seq(p)
	if p.has_err || first == nil { return nil }
	if p.cur.kind != .Slash { return first }

	alts := make([dynamic]^Ast_Node, 0, 4, p.arena_alloc)
	append(&alts, first)
	for p.cur.kind == .Slash && !p.has_err {
		advance(p)
		alt := parse_seq(p)
		if p.has_err || alt == nil { return nil }
		append(&alts, alt)
	}
	return make_node(p, Ast_Node{kind = .Choice, offset = start_off, children = alts[:]})
}

@(private = "file")
is_consuming_atom :: proc "contextless" (n: ^Ast_Node) -> bool {
	if n == nil { return false }
	#partial switch n.kind {
	case .Lit, .Class, .Any, .Regex, .Call, .Repeat, .Obj, .Arr:
		return true
	}
	return false
}

@(private = "file")
parse_seq :: proc(p: ^Parser) -> ^Ast_Node {
	start_off := p.cur.lo
	if p.cur.kind == .Error { fail_parse(p, p.cur.lo, p.cur.err); return nil }
	if is_seq_end(p) { fail_parse(p, p.cur.lo, "expected PEG expression"); return nil }

	terms := make([dynamic]^Ast_Node, 0, 4, p.arena_alloc)
	for !is_seq_end(p) && !p.has_err {
		if p.cur.kind == .Error { fail_parse(p, p.cur.lo, p.cur.err); return nil }
		term_tok := p.cur
		term := parse_term(p)
		if p.has_err || term == nil { return nil }
		if len(terms) > 0 && terms[len(terms) - 1].kind == .Field && !term_tok.spaced && is_consuming_atom(term) {
			line, col := offset_to_line_col(p.src, term_tok.lo)
			append(&p.warnings, Warning{
				message = "adjacent uncaptured term immediately follows field capture (add whitespace or group inside the field value)",
				offset  = term_tok.lo,
				line    = line,
				col     = col,
			})
		}

		if p.cur.kind == .Colon {
			kind, coerce_off, ok_c := parse_coerce_suffix(p)
			if !ok_c { return nil }
			// Outside `{ ... }`, a `:coerce` at the end of a flat sequence with no structured terms
			// coerces the whole sequence (e.g. `'-'? [0-9]+ ('.' [0-9]+)? :float`, `[0-9]+ ![^\s] :int`).
			if !p.in_obj && is_seq_end(p) && len(terms) > 0 {
				has_structured := false
				for prev in terms {
					#partial switch prev.kind {
					case .Field, .Const_Field, .Obj, .Arr, .Coerce: has_structured = true
					}
					if has_structured { break }
				}
				if !has_structured {
					append(&terms, term)
					seq_node := make_node(p, Ast_Node{kind = .Seq, offset = start_off, children = terms[:]})
					if seq_node == nil { return nil }
					return make_node(p, Ast_Node{kind = .Coerce, offset = coerce_off, child = seq_node, coerce = kind})
				}
			}
			term = make_node(p, Ast_Node{kind = .Coerce, offset = coerce_off, child = term, coerce = kind})
			if term == nil { return nil }
		}

		append(&terms, term)
		if p.oom^ { fail_parse(p, start_off, "out of memory"); return nil }
		// Inside `{ ... }` object constructors, commas are optional separators between terms.
		if p.in_obj && p.cur.kind == .Comma { advance(p) }
	}

	if p.has_err { return nil }
	if len(terms) == 1 { return terms[0] }
	return make_node(p, Ast_Node{kind = .Seq, offset = start_off, children = terms[:]})
}

@(private = "file")
parse_const_val :: proc(p: ^Parser) -> (val: Const_Val, ok: bool) {
	tok := p.cur
	#partial switch tok.kind {
	case .String_Raw, .String_Esc:
		s := decode_string(p, tok, p.out_alloc)
		if p.has_err { return nil, false }
		advance(p)
		return s, true
	case .Ident:
		switch tok_text(p, tok) {
		case "true":  advance(p); return true, true
		case "false": advance(p); return false, true
		case "null":  advance(p); return nil, true
		}
		fail_parse(p, tok.lo, "expected literal after '=' (string, number, true, false, or null)")
		return nil, false
	case .Number:
		text := tok_text(p, tok)
		num, nok := spell.number_strict(transmute([]u8)text, 0, u64(len(text)))
		if !nok || num.kind == .Wide { fail_parse(p, tok.lo, "invalid numeric literal in constant field"); return nil, false }
		advance(p)
		if num.kind == .Int { return i64(num.bits), true }
		if num.kind == .Uint { return num.bits, true }
		return transmute(f64)num.bits, true
	}
	fail_parse(p, tok.lo, "expected literal after '='")
	return {}, false
}

@(private = "file")
parse_term :: proc(p: ^Parser) -> ^Ast_Node {
	start_off := p.cur.lo

	// Lookahead: `&e` or `!e` (leaves trailing `:coerce` for enclosing `seq`).
	if p.cur.kind == .Amp || p.cur.kind == .Bang {
		kind := Node_Kind.And if p.cur.kind == .Amp else Node_Kind.Not
		advance(p)
		inner := parse_postfix(p, allow_coerce = false)
		return nil if p.has_err || inner == nil else make_node(p, Ast_Node{kind = kind, offset = start_off, child = inner})
	}

	// Named constant field `ident '=' literal` or named field capture `ident ':' postfix`.
	if p.cur.kind == .Ident {
		if p.peek.kind == .Eq {
			if p.in_lexical {
				fail_parse(p, start_off, ERR_SYNTAX_RULE_ONLY)
				return nil
			}
			field_name := tok_text(p, p.cur)
			advance(p)
			advance(p)
			cv, cok := parse_const_val(p)
			return nil if !cok else make_node(p, Ast_Node{kind = .Const_Field, offset = start_off, s = field_name, const_val = cv})
		}
		if p.peek.kind == .Colon {
			// Disambiguate `ident: postfix` (field capture) from `ident :int` (coercion on nonterminal).
			is_field := true
			if p.peek.spaced || p.in_lexical {
				saved_pos, saved_cur, saved_peek := p.pos, p.cur, p.peek
				advance(p)
				advance(p)
				if p.cur.kind == .Ident && !p.cur.spaced {
					if _, ok_c := parse_coerce_kind(tok_text(p, p.cur)); ok_c { is_field = false }
				}
				p.pos, p.cur, p.peek = saved_pos, saved_cur, saved_peek
			}
			if is_field {
				if p.in_lexical {
					fail_parse(p, start_off, ERR_SYNTAX_RULE_ONLY)
					return nil
				}
				field_name := tok_text(p, p.cur)
				advance(p)
				advance(p)
				val := parse_postfix(p, allow_coerce = true)
				return nil if p.has_err || val == nil else make_node(p, Ast_Node{kind = .Field, offset = start_off, s = field_name, child = val})
			}
		}
	}

	return parse_postfix(p, allow_coerce = false)
}

@(private = "file")
parse_repeat_count :: proc(p: ^Parser) -> (i32, bool) {
	if p.cur.kind != .Number { fail_parse(p, p.cur.lo, "expected integer repeat count"); return 0, false }
	val, ok := strconv.parse_int(tok_text(p, p.cur), 10)
	if !ok || val < 0 || val > MAX_REPEAT { fail_parse(p, p.cur.lo, "PEG repeat count out of bounds (0..1024)"); return 0, false }
	advance(p)
	return i32(val), true
}

@(private = "file")
parse_postfix :: proc(p: ^Parser, allow_coerce: bool) -> ^Ast_Node {
	node := parse_primary(p)
	if p.has_err || node == nil { return nil }

	quant_loop: for reps := 0; !p.has_err; {
		off := p.cur.lo
		min_c, max_c: i32
		#partial switch p.cur.kind {
		case .Question: min_c, max_c = 0, 1; advance(p)
		case .Star:     min_c, max_c = 0, -1; advance(p)
		case .Plus:     min_c, max_c = 1, -1; advance(p)
		case .LBrace:
			// Distinguish `{m}`, `{m,}`, `{m,n}` repeat quantifier from `{ choice }` object constructor.
			if p.peek.kind != .Number { break quant_loop }
			advance(p)
			ok_min: bool
			min_c, ok_min = parse_repeat_count(p)
			if !ok_min { return nil }
			max_c = min_c
			if p.cur.kind == .Comma {
				advance(p)
				if p.cur.kind == .RBrace {
					max_c = -1
				} else {
					ok_max: bool
					max_c, ok_max = parse_repeat_count(p)
					if !ok_max { return nil }
					if max_c < min_c { fail_parse(p, off, "PEG repeat upper bound is less than lower bound"); return nil }
				}
			}
			if p.cur.kind != .RBrace { fail_parse(p, p.cur.lo, "expected '}' to close repeat quantifier"); return nil }
			advance(p)
		case:
			break quant_loop
		}
		reps += 1
		if p.depth + reps > MAX_NESTING { fail_parse(p, off, "PEG nesting depth exceeds limit"); return nil }
		node = make_node(p, Ast_Node{kind = .Repeat, offset = off, child = node, min_rep = min_c, max_rep = max_c})
		if node == nil { return nil }
	}

	if allow_coerce && p.cur.kind == .Colon {
		kind, coerce_off, ok_c := parse_coerce_suffix(p)
		if !ok_c { return nil }
		return make_node(p, Ast_Node{kind = .Coerce, offset = coerce_off, child = node, coerce = kind})
	}
	return node
}

@(private = "file")
parse_delimited :: proc(p: ^Parser, close: Tok_Kind, close_err: string, set_obj, set_lex: bool) -> ^Ast_Node {
	advance(p)
	saved_obj, saved_lex := p.in_obj, p.in_lexical
	p.in_obj = set_obj
	if set_lex { p.in_lexical = true }
	inner := parse_choice(p)
	p.in_obj, p.in_lexical = saved_obj, saved_lex
	if p.has_err || inner == nil { return nil }
	if p.cur.kind != close { fail_parse(p, p.cur.lo, close_err); return nil }
	advance(p)
	return inner
}

@(private = "file")
parse_primary :: proc(p: ^Parser) -> ^Ast_Node {
	tok := p.cur
	#partial switch tok.kind {
	case .String_Raw, .String_Esc:
		s := decode_string(p, tok, p.arena_alloc, borrow_ok = true)
		if p.has_err { return nil }
		advance(p)
		return make_node(p, Ast_Node{kind = .Lit, offset = tok.lo, s = s})
	case .Char_Class:
		cid := parse_char_class(p, tok)
		if p.has_err { return nil }
		advance(p)
		return make_node(p, Ast_Node{kind = .Class, offset = tok.lo, id = cid})
	case .Dot:
		advance(p)
		return make_node(p, Ast_Node{kind = .Any, offset = tok.lo})
	case .Regex:
		raw_pat, flags_str := p.src[tok.lo:tok.hi], p.src[tok.aux_lo:tok.aux_hi]
		flags: regex.Flags
		for fi in 0 ..< len(flags_str) {
			switch flags_str[fi] {
			case 'i': flags.fold = true
			case 'm': flags.multiline = true
			case 's': flags.dotall = true
			case 'x': flags.extend = true
			case:     fail_parse(p, tok.aux_lo + fi, "unknown regex flag (expected i, m, s, or x)"); return nil
			}
		}
		pat := raw_pat
		if strings.contains(raw_pat, `\/`) {
			// Unescape `\/` -> `/` while preserving all other Oniguruma escape sequences.
			b := strings.builder_make(p.arena_alloc)
			for i := 0; i < len(raw_pat); {
				if raw_pat[i] == '\\' && i + 1 < len(raw_pat) {
					if raw_pat[i + 1] == '/' { strings.write_byte(&b, '/') } else { strings.write_string(&b, raw_pat[i : i + 2]) }
					i += 2
					continue
				}
				strings.write_byte(&b, raw_pat[i])
				i += 1
			}
			pat = strings.to_string(b)
		}
		advance(p)
		return make_node(p, Ast_Node{kind = .Regex, offset = tok.lo, s = pat, regex_flags = flags})
	case .Ident:
		name := tok_text(p, tok)
		advance(p)
		return make_node(p, Ast_Node{kind = .Call, offset = tok.lo, s = name})
	case .LParen:
		return parse_delimited(p, .RParen, "expected ')'", false, false)
	case .LBrace:
		if p.in_lexical {
			fail_parse(p, tok.lo, ERR_SYNTAX_RULE_ONLY)
			return nil
		}
		inner := parse_delimited(p, .RBrace, "expected '}'", true, false)
		return nil if inner == nil else make_node(p, Ast_Node{kind = .Obj, offset = tok.lo, child = inner})
	case .Arr_Open:
		inner := parse_delimited(p, .RBracket, "expected ']' to close '@['", false, false)
		return nil if inner == nil else make_node(p, Ast_Node{kind = .Arr, offset = tok.lo, child = inner})
	case .LAngle:
		inner := parse_delimited(p, .RAngle, "expected '>' to close '<'", false, true)
		return nil if inner == nil else make_node(p, Ast_Node{kind = .Capture, offset = tok.lo, child = inner})
	case .Error:
		fail_parse(p, tok.lo, tok.err)
		return nil
	}
	fail_parse(p, tok.lo, "unexpected token in PEG expression")
	return nil
}
