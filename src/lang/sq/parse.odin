package sq

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/regex"
import "stury:lib/base/spell"

// Bounded recursive-descent parser for sq programs, declarations, blocks, types, and patterns.

@(private)
Parser :: struct {
	src:           []u8,
	file_id:       u32,
	lex:           Lexer,
	cur:           Token,
	last_tok:      Token,
	peek_tok:      Token,
	has_peek:      bool,
	alloc:         runtime.Allocator,
	depth:         int,
	max_depth:     int,
	implicit_mode: Body_Kind,
	library_only:  bool,
	has_err:       bool,
	err_kind:      Compile_Error_Kind,
	err_offset:    int,
	err_span:      Span,
	err_msg:       string,
}

@(private)
p_tok_span :: #force_inline proc "contextless" (p: ^Parser, tok: Token) -> Span {
	return {file_id = p.file_id, lo = tok.lo, hi = max(tok.hi, tok.lo)}
}

@(private)
p_span_to :: #force_inline proc "contextless" (p: ^Parser, lo: int, hi: int) -> Span {
	return {file_id = p.file_id, lo = lo, hi = max(hi, lo)}
}

@(private)
p_end_hi :: #force_inline proc "contextless" (p: ^Parser, fallback: int) -> int {
	return p.last_tok.hi if p.last_tok.hi > fallback else fallback
}

@(private)
p_fail :: proc(p: ^Parser, kind: Compile_Error_Kind, msg: string, tok: Token) {
	if p.has_err { return }
	p.has_err = true
	p.err_kind = kind
	p.err_offset = tok.lo
	p.err_span = p_tok_span(p, tok)
	p.err_msg = msg
}

@(private)
p_fail_parts :: proc(p: ^Parser, kind: Compile_Error_Kind, tok: Token, fallback: string, parts: ..string) {
	if p.has_err { return }
	msg, err := strings.concatenate(parts, p.alloc)
	if err != nil || len(msg) == 0 {
		p_fail(p, kind, fallback, tok)
		return
	}
	p_fail(p, kind, msg, tok)
}

@(private)
p_new :: proc(p: ^Parser, $T: typeid) -> ^T {
	ptr, err := new(T, p.alloc)
	if err != nil {
		p_fail(p, .Memory, "out of memory", p.cur)
		return nil
	}
	return ptr
}

@(private)
p_clone :: proc(p: ^Parser, s: string) -> string {
	if len(s) == 0 { return "" }
	out, err := strings.clone(s, p.alloc)
	if err != nil {
		p_fail(p, .Memory, "out of memory", p.cur)
		return ""
	}
	return out
}

@(private)
p_append :: proc(p: ^Parser, arr: ^[dynamic]$T, elem: T) -> bool {
	if _, err := append(arr, elem); err != nil {
		p_fail(p, .Memory, "out of memory", p.cur)
		return false
	}
	return true
}

@(private)
p_new_expr :: proc(p: ^Parser, kind: Expr_Kind, offset: int, hi := -1) -> ^Expr {
	e := p_new(p, Expr)
	if e == nil { return nil }
	e.kind = kind
	e.offset = offset
	e.span = {file_id = p.file_id, lo = offset, hi = hi if hi >= offset else offset}
	e.pattern_index = -1
	e.slot = -1
	e.param_id = -1
	e.call_def = -1
	e.map_arg_idx = -1
	return e
}

@(private)
p_new_pattern :: proc(p: ^Parser, kind: Pattern_Kind, offset: int, hi := -1) -> ^Pattern {
	pat := p_new(p, Pattern)
	if pat == nil { return nil }
	pat.kind = kind
	pat.offset = offset
	pat.span = {file_id = p.file_id, lo = offset, hi = hi if hi >= offset else offset}
	pat.pattern_index = -1
	pat.slot = -1
	pat.rest_slot = -1
	return pat
}

@(private)
p_advance :: proc(p: ^Parser) -> Token {
	prev := p.cur
	p.last_tok = prev
	if p.has_peek {
		p.cur = p.peek_tok
		p.has_peek = false
	} else {
		p.cur = lexer_next(&p.lex)
	}
	if p.cur.kind == .Error && !p.has_err {
		msg := p.lex.err_msg if p.lex.err_msg != "" else "lexical error"
		p_fail(p, .Lexical, msg, p.cur)
	}
	return prev
}

@(private)
p_peek :: proc(p: ^Parser) -> Token {
	if !p.has_peek {
		p.peek_tok = lexer_next(&p.lex)
		p.has_peek = true
	}
	return p.peek_tok
}

@(private)
p_enter :: proc(p: ^Parser) -> bool {
	if p.depth >= p.max_depth {
		p_fail(p, .Depth, "nesting too deep", p.cur)
		return false
	}
	p.depth += 1
	return true
}

@(private)
p_leave :: #force_inline proc "contextless" (p: ^Parser) {
	p.depth -= 1
}

@(private)
p_kw :: #force_inline proc "contextless" (p: ^Parser, kw: string) -> bool {
	return p.cur.kind == .Keyword && token_text(p.src, p.cur) == kw
}

@(private)
p_peek_kw :: #force_inline proc "contextless" (p: ^Parser, t: Token, kw: string) -> bool {
	return t.kind == .Keyword && token_text(p.src, t) == kw
}

@(private)
p_is_contextual :: #force_inline proc "contextless" (p: ^Parser, word: string) -> bool {
	return p.cur.kind == .Ident && token_text(p.src, p.cur) == word
}

@(private)
p_expect_contextual :: proc(p: ^Parser, word: string, msg: string) -> bool {
	if p_is_contextual(p, word) {
		p_advance(p)
		return true
	}
	p_fail(p, .Syntax, msg, p.cur)
	return false
}

@(private)
p_eat_kind :: proc(p: ^Parser, kind: Token_Kind) -> bool {
	if p.cur.kind == kind {
		p_advance(p)
		return true
	}
	return false
}

@(private)
p_expect_kind :: proc(p: ^Parser, kind: Token_Kind, msg: string) -> bool {
	if p.cur.kind == kind {
		p_advance(p)
		return true
	}
	p_fail(p, .Syntax, msg, p.cur)
	return false
}

@(private)
p_expect_kw :: proc(p: ^Parser, kw: string, msg: string) -> bool {
	if p_kw(p, kw) {
		p_advance(p)
		return true
	}
	p_fail(p, .Syntax, msg, p.cur)
	return false
}

@(private)
p_is_word_token :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k == .Ident || k == .Keyword
}

@(private)
p_expect_ident :: proc(p: ^Parser, msg: string) -> (name: string, tok: Token, ok: bool) {
	if p.cur.kind != .Ident {
		p_fail(p, .Syntax, msg, p.cur)
		return "", {}, false
	}
	tok = p_advance(p)
	name = p_clone(p, token_text(p.src, tok))
	return name, tok, !p.has_err
}

@(private)
p_parse_name_or_string :: proc(p: ^Parser, msg: string) -> (name: string, tok: Token, ok: bool) {
	if p.cur.kind == .String {
		tok = p_advance(p)
		name = p_decode_string(p, tok)
		return name, tok, !p.has_err
	}
	if p_is_word_token(p.cur.kind) {
		tok = p_advance(p)
		name = p_clone(p, token_text(p.src, tok))
		return name, tok, !p.has_err
	}
	p_fail(p, .Syntax, msg, p.cur)
	return "", {}, false
}

@(private)
p_reject_misplaced_verb :: proc(p: ^Parser, allow_update := false, allow_check := false) -> bool {
	if p.cur.kind != .Ident { return false }
	word := token_text(p.src, p.cur)
	if !allow_update && is_update_verb(word) {
		p_fail_parts(p, .Syntax, p.cur, "update verb outside update block", "update verb '", word, "' is only allowed inside update { ... }")
		return true
	}
	if !allow_check && is_check_verb(word) {
		p_fail_parts(p, .Syntax, p.cur, "check verb outside check block", "check verb '", word, "' is only allowed inside check { ... }")
		return true
	}
	return false
}

@(private)
p_parse_regex_fields :: proc(p: ^Parser, tok: Token) -> (pat_text, flags_text: string, rflags: regex.Flags, ok: bool) {
	raw := string(p.src[tok.lo:tok.hi])
	pat_text = p_decode_regex_source(p, raw, tok)
	flags_text = p_clone(p, string(p.src[tok.flags_lo:tok.flags_hi]))
	if p.has_err { return "", "", {}, false }
	return pat_text, flags_text, flags_from_text(flags_text), true
}

@(private)
parse_call_args :: proc(p: ^Parser, close_msg: string) -> ([]^Expr, bool) {
	args: [dynamic]^Expr
	args.allocator = p.alloc
	for !p.has_err && p.cur.kind != .RParen {
		e := parse_expr(p)
		if p.has_err || !p_append(p, &args, e) { return nil, false }
		if p_eat_kind(p, .Comma) {
			if p.cur.kind == .RParen { break }
			continue
		}
		break
	}
	if !p_expect_kind(p, .RParen, close_msg) { return nil, false }
	return args[:], true
}

@(private)
p_parse_before_after :: proc(p: ^Parser, msg: string) -> (before: bool, ok: bool) {
	if p_is_contextual(p, "before") {
		p_advance(p)
		return true, true
	}
	if p_is_contextual(p, "after") {
		p_advance(p)
		return false, true
	}
	p_fail(p, .Syntax, msg, p.cur)
	return false, false
}

@(private)
p_parse_dot_word :: proc(p: ^Parser, dot: Token, err_msg: string) -> (string, bool) {
	if !p_is_word_token(p.cur.kind) || p.cur.lo != dot.hi {
		p_fail(p, .Syntax, err_msg, p.cur)
		return "", false
	}
	ntok := p_advance(p)
	return p_clone(p, token_text(p.src, ntok)), !p.has_err
}

@(private)
p_parse_dot_attr_name :: proc(p: ^Parser, dot: Token) -> (string, bool) {
	near := p.cur.lo == dot.hi || (p.cur.kind == .String && p.cur.lo > 0 && p.cur.lo - 1 == dot.hi)
	if !near {
		p_fail(p, .Syntax, "expected attribute name immediately after '.&'", p.cur)
		return "", false
	}
	name, _, ok := p_parse_name_or_string(p, "expected attribute name immediately after '.&'")
	return name, ok
}

@(private)
p_is_clause_start :: proc(p: ^Parser) -> bool {
	if !p_is_word_token(p.cur.kind) { return false }
	s := token_text(p.src, p.cur)
	if p.cur.kind == .Keyword {
		switch s {
		case "let", "where", "yield", "for", "group":
			return true
		}
		return false
	}
	if is_update_verb(s) || is_check_verb(s) { return true }
	switch s {
	case "order", "limit", "offset", "join", "left_join", "semi_join", "anti_join":
		return true
	}
	return false
}

// ---------------------------------------------------------------------------
// String and pattern-literal decoding
// ---------------------------------------------------------------------------

@(private)
p_decode_text_span :: proc(p: ^Parser, raw: string, quote: u8, braces: bool, tok: Token) -> string {
	out := make([]u8, len(raw) + 4, p.alloc)
	if out == nil {
		p_fail(p, .Memory, "out of memory", tok)
		return ""
	}
	n := 0
	i := 0
	is_raw := quote == '\''
	for i < len(raw) {
		c := raw[i]
		if braces && (c == '{' || c == '}') && i + 1 < len(raw) && raw[i + 1] == c {
			out[n] = c
			n += 1
			i += 2
			continue
		}
		if is_raw {
			if c == '\'' && i + 1 < len(raw) && raw[i + 1] == '\'' {
				out[n] = '\''
				n += 1
				i += 2
				continue
			}
			out[n] = c
			n += 1
			i += 1
			continue
		}
		if c == '\\' {
			r, consumed := spell.string_escape(raw_data(raw[i:]), len(raw) - i)
			if consumed == 0 {
				p_fail(p, .Lexical, "invalid escape in string", tok)
				return ""
			}
			enc, w := utf8.encode_rune(r)
			copy(out[n:], enc[:w])
			n += w
			i += consumed
			continue
		}
		out[n] = c
		n += 1
		i += 1
	}
	return string(out[:n])
}

@(private)
p_decode_string :: proc(p: ^Parser, tok: Token) -> string {
	raw := string(p.src[tok.lo:tok.hi])
	return p_decode_text_span(p, raw, tok.quote, false, tok)
}

@(private)
p_decode_regex_source :: proc(p: ^Parser, raw: string, tok: Token) -> string {
	out := make([]u8, len(raw), p.alloc)
	if out == nil && len(raw) > 0 {
		p_fail(p, .Memory, "out of memory", tok)
		return ""
	}
	n := 0
	i := 0
	for i < len(raw) {
		if raw[i] == '\\' && i + 1 < len(raw) {
			if raw[i + 1] == '/' {
				out[n] = '/'
				n += 1
				i += 2
				continue
			}
			out[n] = raw[i]
			out[n + 1] = raw[i + 1]
			n += 2
			i += 2
			continue
		}
		out[n] = raw[i]
		n += 1
		i += 1
	}
	return string(out[:n])
}

@(private)
flags_from_text :: proc(text: string) -> regex.Flags {
	f: regex.Flags
	for i in 0 ..< len(text) {
		switch text[i] {
		case 'i': f.fold = true
		case 'm': f.multiline = true
		case 's': f.dotall = true
		case 'x': f.extend = true
		}
	}
	return f
}

// ---------------------------------------------------------------------------
// Program, declarations, types, and shapes
// ---------------------------------------------------------------------------

@(private)
parse_program :: proc(p: ^Parser) -> (decls: []Decl, body_kind: Body_Kind, body: ^Expr, update: ^Update_Block, check_blk: ^Check_Block) {
	list: [dynamic]Decl
	list.allocator = p.alloc
	loop := block_begin()
	decl_loop: for !p.has_err {
		if !block_sep(p, &loop) { break }
		d: Decl
		if p.cur.kind == .Keyword {
			switch token_text(p.src, p.cur) {
			case "input":
				if p_peek(p).kind != .Colon { break decl_loop }
				if p.library_only {
					p_fail(p, .Syntax, "'input:' declarations are not allowed in an included file", p.cur)
					return
				}
				d = parse_input_decl(p)
			case "let": d = parse_let_decl(p)
			case "def": d = parse_def_decl(p)
			case:       break decl_loop
			}
		} else if p.cur.kind == .Ident {
			switch token_text(p.src, p.cur) {
			case "shape":
				pk := p_peek(p).kind
				if pk != .Ident && pk != .LBrace { break decl_loop }
				d = parse_shape_decl(p)
				loop.separated = true // a shape ends at its closing '}'
			case "source":
				if p_peek(p).kind != .Ident { break decl_loop }
				d = parse_source_decl(p)
			case "include":
				if p_peek(p).kind != .String { break decl_loop }
				d = parse_include_decl(p)
			case:
				break decl_loop
			}
		} else {
			break decl_loop
		}
		if p.has_err || !p_append(p, &list, d) { break }
		block_mark(&loop)
	}
	decls = list[:]
	if p.has_err { return }
	is_update_blk := p_is_contextual(p, "update") && p_peek(p).kind == .LBrace
	is_check_blk := p_is_contextual(p, "check") && p_peek(p).kind == .LBrace
	if p.library_only {
		if p.cur.kind != .Eof {
			if is_update_blk {
				p_fail(p, .Syntax, "update blocks are not allowed in an included file", p.cur)
			} else if is_check_blk {
				p_fail(p, .Syntax, "check blocks are not allowed in an included file", p.cur)
			} else {
				p_fail(p, .Syntax, "only declarations (def, shape, let, source, include) are allowed in an included file", p.cur)
			}
		}
		return
	}
	switch p.implicit_mode {
	case .Expr:
		if p.cur.kind == .Eof {
			p_fail(p, .Syntax, "expected an expression, update block, or check block", p.cur)
			return
		}
		if is_update_blk {
			update, body_kind = parse_update_block(p), .Update
		} else if is_check_blk {
			check_blk, body_kind = parse_check_block(p), .Check
		} else {
			body, body_kind = parse_expr(p), .Expr
		}
	case .Check:
		body_kind = .Check
		if is_check_blk {
			check_blk = parse_check_block(p)
		} else if is_update_blk {
			p_fail(p, .Syntax, "update blocks cannot be used in check mode", p.cur)
			return
		} else {
			start_tok := p.cur
			items: []Check_Item
			if p.cur.kind == .Eof {
				// Empty check block (e.g. only `input: Shape;` declarations).
			} else if p_kw(p, "for") || (p.cur.kind == .Ident && is_check_verb(token_text(p.src, p.cur))) {
				_, items = p_parse_stmt_body(p, Check_Item, false, stop_at_eof = true)
			} else {
				cond := parse_expr(p)
				if p.has_err { return }
				item := Check_Item{kind = .Assert, offset = start_tok.lo, cond = cond}
				if p_kw(p, "else") {
					p_advance(p)
					item.has_else = true
					item.message = parse_expr(p)
				}
				if p.has_err { return }
				for p.cur.kind == .Semi { p_advance(p) }
				one, aerr := make([]Check_Item, 1, p.alloc)
				if aerr != nil {
					p_fail(p, .Memory, "out of memory", start_tok)
					return
				}
				one[0] = item
				items = one
			}
			if p.has_err { return }
			if cb := p_new(p, Check_Block); cb != nil {
				cb.items, cb.offset = items, start_tok.lo
				check_blk = cb
			}
		}
	case .Update:
		body_kind = .Update
		if p.cur.kind == .Eof {
			p_fail(p, .Syntax, "expected update block or update statement", p.cur)
			return
		} else if is_update_blk {
			update = parse_update_block(p)
		} else if is_check_blk {
			p_fail(p, .Syntax, "check blocks cannot be used in edit mode", p.cur)
			return
		} else if p_kw(p, "for") || (p.cur.kind == .Ident && is_update_verb(token_text(p.src, p.cur))) {
			start_off := p.cur.lo
			_, items := p_parse_stmt_body(p, Update_Item, false, stop_at_eof = true)
			if p.has_err { return }
			if ub := p_new(p, Update_Block); ub != nil {
				ub.items, ub.offset = items, start_off
				update = ub
			}
		} else if p_is_contextual(p, "del") {
			p_fail(p, .Syntax, "unknown update verb 'del' (use 'drop' to remove a member or element)", p.cur)
			return
		} else {
			p_fail(p, .Syntax, "expected update block or update statement (set, drop, rename, insert, append, prepend, move, merge, or for)", p.cur)
			return
		}
	}
	if p.has_err { return }
	if p.cur.kind != .Eof {
		p_fail(p, .Syntax, "unexpected trailing token", p.cur)
	}
	return
}

@(private)
parse_include_decl :: proc(p: ^Parser) -> Decl {
	tok := p_advance(p) // include
	if p.cur.kind != .String {
		p_fail(p, .Syntax, "expected string path after 'include'", p.cur)
		return {}
	}
	ptok := p_advance(p)
	path := p_decode_string(p, ptok)
	if p.has_err { return {} }
	if len(path) == 0 {
		p_fail(p, .Syntax, "include path cannot be empty", ptok)
		return {}
	}
	return {kind = .Include, offset = tok.lo, span = p_span_to(p, tok.lo, p_end_hi(p, ptok.hi)), name = path, name_offset = ptok.lo}
}

@(private)
parse_input_decl :: proc(p: ^Parser) -> Decl {
	tok := p_advance(p) // input
	if !p_expect_kind(p, .Colon, "expected ':' after 'input'") { return {} }
	te := parse_type_expr(p)
	return {kind = .Input, offset = tok.lo, span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi)), name = "input", type_expr = te, has_type = true}
}

@(private)
parse_let_decl :: proc(p: ^Parser) -> Decl {
	cl := parse_let_clause(p)
	if p.has_err { return {} }
	return {kind = .Let, offset = cl.offset, span = cl.span, name = cl.name, pattern = cl.pattern, type_expr = cl.type_expr, has_type = cl.has_type, expr = cl.expr, slot = -1}
}

@(private)
parse_shape_fields :: proc(p: ^Parser, close_msg: string) -> (fields: []Shape_Field, open: bool, ok: bool) {
	list: [dynamic]Shape_Field
	list.allocator = p.alloc
	for !p.has_err && p.cur.kind != .RBrace {
		if p.cur.kind == .Ellipsis {
			etok := p_advance(p)
			open = true
			p_eat_kind(p, .Comma)
			if p.cur.kind != .RBrace {
				p_fail(p, .Syntax, "'...' must be the last item in a shape", etok)
				return nil, false, false
			}
			break
		}
		if !p_is_word_token(p.cur.kind) {
			p_fail(p, .Syntax, "expected shape field name", p.cur)
			return nil, false, false
		}
		ftok := p_advance(p)
		fname := p_clone(p, token_text(p.src, ftok))
		optional := p_eat_kind(p, .Question)
		if !p_expect_kind(p, .Colon, "expected ':' after shape field name") { return nil, false, false }
		te := parse_type_expr(p)
		if p.has_err || !p_append(p, &list, Shape_Field{name = fname, optional = optional, type_expr = te, offset = ftok.lo}) { return nil, false, false }
		if p_eat_kind(p, .Comma) { continue }
		if p.cur.kind == .RBrace { break }
		p_fail(p, .Syntax, "expected ',' or '}' in shape", p.cur)
		return nil, false, false
	}
	if !p_expect_kind(p, .RBrace, close_msg) { return nil, false, false }
	return list[:], open, !p.has_err
}

@(private)
parse_shape_decl :: proc(p: ^Parser) -> Decl {
	tok := p_advance(p) // shape
	name, _, nok := p_expect_ident(p, "expected shape name")
	if !nok || !p_expect_kind(p, .LBrace, "expected '{' after shape name") { return {} }
	fields, open, fok := parse_shape_fields(p, "expected '}' to close shape")
	if !fok { return {} }
	sd := p_new(p, Shape_Decl)
	if sd == nil { return {} }
	sd^ = Shape_Decl{name = name, fields = fields, open = open, offset = tok.lo, span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi))}
	return {kind = .Shape, offset = tok.lo, span = sd.span, name = name, shape = sd}
}

@(private)
parse_source_spec :: proc(p: ^Parser) -> Source_Spec {
	tok := p.cur
	if tok.kind == .String {
		p_advance(p)
		text := p_decode_string(p, tok)
		if p.has_err { return {} }
		return {kind = .Text, text = text, offset = tok.lo}
	}
	if tok.kind == .Ident {
		ntok := p_advance(p)
		name := p_clone(p, token_text(p.src, ntok))
		if !p_expect_kind(p, .LParen, "expected '(' after source provider name") { return {} }
		args, aok := parse_call_args(p, "expected ')' after source arguments")
		if !aok { return {} }
		return {kind = .Call, name = name, args = args, offset = tok.lo}
	}
	p_fail(p, .Syntax, "expected string or provider call as source specification", tok)
	return {}
}

@(private)
parse_source_decl :: proc(p: ^Parser) -> Decl {
	tok := p_advance(p) // source
	name, ntok, nok := p_expect_ident(p, "expected identifier after 'source'")
	if !nok { return {} }
	te: ^Type_Expr
	has_type := p_eat_kind(p, .Colon)
	if has_type {
		te = parse_type_expr(p)
		if p.has_err { return {} }
	}
	if !p_expect_kind(p, .Assign, "expected '=' in source declaration") { return {} }
	spec := parse_source_spec(p)
	if p.has_err { return {} }
	return {kind = .Source, offset = tok.lo, span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi)), name = name, name_offset = ntok.lo, type_expr = te, has_type = has_type, source_spec = spec}
}

@(private)
parse_def_decl :: proc(p: ^Parser) -> Decl {
	tok := p_advance(p) // def
	name, ntok, nok := p_expect_ident(p, "expected function name after 'def'")
	if !nok || !p_expect_kind(p, .LParen, "expected '(' after def name") { return {} }
	params: [dynamic]Def_Param
	params.allocator = p.alloc
	for !p.has_err && p.cur.kind != .RParen {
		pname, ptok, pok := p_expect_ident(p, "expected parameter name")
		if !pok { return {} }
		param := Def_Param{name = pname, offset = ptok.lo}
		if p_eat_kind(p, .Colon) {
			if p_is_contextual(p, "seq") {
				p_advance(p)
				param.is_seq = true
			} else {
				param.type_expr = parse_type_expr(p)
				if p.has_err { return {} }
			}
			label, err := strings.concatenate({"parameter '", pname, "' of '", name, "'"}, p.alloc)
			if err != nil {
				p_fail(p, .Memory, "out of memory", ptok)
				return {}
			}
			param.label = label
		}
		if !p_append(p, &params, param) { return {} }
		if p_eat_kind(p, .Comma) {
			if p.cur.kind == .RParen { break }
			continue
		}
		break
	}
	if !p_expect_kind(p, .RParen, "expected ')' after def parameters") { return {} }
	ret_type: ^Type_Expr
	has_ret_type := p_eat_kind(p, .Colon)
	if has_ret_type {
		ret_type = parse_type_expr(p)
		if p.has_err { return {} }
	}
	if !p_expect_kind(p, .Assign, "expected '=' in def declaration") { return {} }
	body := parse_expr(p)
	if p.has_err { return {} }
	return {kind = .Def, offset = tok.lo, span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi)), name = name, name_offset = ntok.lo, type_expr = ret_type, has_type = has_ret_type, params = params[:], expr = body}
}

@(private)
parse_type_expr :: proc(p: ^Parser) -> ^Type_Expr {
	if !p_enter(p) { return nil }
	defer p_leave(p)
	tok := p.cur
	te := p_new(p, Type_Expr)
	if te == nil { return nil }
	te.offset = tok.lo
	if tok.kind == .Ident {
		p_advance(p)
		name := token_text(p.src, tok)
		kind: Type_Kind
		switch name {
		case "bool":     kind = .Bool
		case "int":      kind = .Int
		case "float":    kind = .Float
		case "number":   kind = .Number
		case "string":   kind = .String
		case "bytes":    kind = .Bytes
		case "date":     kind = .Date
		case "time":     kind = .Time
		case "datetime": kind = .Datetime
		case "any":      kind = .Any
		case:
			kind = .Named
			te.name = p_clone(p, name)
		}
		te.kind = kind
	} else if tok.kind == .LBracket {
		p_advance(p)
		inner := parse_type_expr(p)
		if p.has_err { return nil }
		if !p_expect_kind(p, .RBracket, "expected ']' in array type") { return nil }
		te.kind = .Array
		te.element = inner
	} else if tok.kind == .LBrace {
		p_advance(p)
		if p.cur.kind == .LBracket {
			p_advance(p)
			key := parse_type_expr(p)
			if p.has_err { return nil }
			if !p_expect_kind(p, .RBracket, "expected ']' in map key type") { return nil }
			if !p_expect_kind(p, .Colon, "expected ':' in map type") { return nil }
			val := parse_type_expr(p)
			if p.has_err { return nil }
			if !p_expect_kind(p, .RBrace, "expected '}' in map type") { return nil }
			te.kind = .Map
			te.key = key
			te.element = val
		} else {
			fields, open, fok := parse_shape_fields(p, "expected '}' to close object type")
			if !fok { return nil }
			te.kind = .Named
			te.is_inline = true
			te.fields = fields
			te.open = open
		}
	} else {
		p_fail(p, .Syntax, "expected type expression", tok)
		return nil
	}
	if p.cur.kind == .Question {
		p_advance(p)
		te.nullable = true
	}
	return te
}

// ---------------------------------------------------------------------------
// Patterns
// ---------------------------------------------------------------------------

@(private)
min_i64_literal :: proc(p: ^Parser, tok: Token) -> bool {
	return tok.kind == .Int && token_text(p.src, tok) == "9223372036854775808"
}

@(private)
p_number_pattern :: proc(p: ^Parser, offset: int, ntok: Token, neg: bool) -> ^Pattern {
	if neg && min_i64_literal(p, ntok) {
		p_advance(p)
		pat := p_new_pattern(p, .Int, offset)
		if pat != nil { pat.int_val = min(i64) }
		return pat
	}
	num := parse_number_literal(p, ntok)
	if p.has_err { return nil }
	pat := p_new_pattern(p, .Int if num.kind == .Int else .Float, offset)
	if pat == nil { return nil }
	if num.kind == .Int {
		pat.int_val = -num.int_val if neg else num.int_val
	} else {
		pat.float_val = -num.float_val if neg else num.float_val
	}
	return pat
}

@(private)
p_parse_rest_pattern :: proc(p: ^Parser, close_kind: Token_Kind, err_msg: string) -> (rest_name: string, ok: bool) {
	p_advance(p) // '...'
	if p.cur.kind == .Ident {
		rtok := p_advance(p)
		rest_name = p_clone(p, token_text(p.src, rtok))
	} else if p.cur.kind == .Underscore {
		p_advance(p)
	}
	if p_eat_kind(p, .Comma) && p.cur.kind != close_kind {
		p_fail(p, .Syntax, err_msg, p.cur)
		return "", false
	}
	return rest_name, !p.has_err
}

@(private)
parse_pattern :: proc(p: ^Parser) -> ^Pattern {
	first := parse_pattern_atom(p)
	if p.has_err || first == nil || !p_kw(p, "or") {
		return first
	}
	alts: [dynamic]^Pattern
	alts.allocator = p.alloc
	if !p_append(p, &alts, first) { return nil }
	for !p.has_err && p_kw(p, "or") {
		p_advance(p)
		nxt := parse_pattern_atom(p)
		if p.has_err || !p_append(p, &alts, nxt) { return nil }
	}
	pat := p_new_pattern(p, .Or, first.offset)
	if pat != nil { pat.alts = alts[:] }
	return pat
}

@(private)
parse_pattern_atom :: proc(p: ^Parser) -> ^Pattern {
	if !p_enter(p) { return nil }
	defer p_leave(p)
	tok := p.cur
	#partial switch tok.kind {
	case .Underscore:
		p_advance(p)
		return p_new_pattern(p, .Wildcard, tok.lo, tok.hi)
	case .Ident:
		p_advance(p)
		pat := p_new_pattern(p, .Bind, tok.lo, tok.hi)
		if pat != nil { pat.name = p_clone(p, token_text(p.src, tok)) }
		return pat
	case .Keyword:
		word := token_text(p.src, tok)
		if word == "absent" {
			p_advance(p)
			return p_new_pattern(p, .Absent, tok.lo, tok.hi)
		}
		if word == "null" {
			p_advance(p)
			return p_new_pattern(p, .Null, tok.lo, tok.hi)
		}
		if word == "true" || word == "false" {
			p_advance(p)
			pat := p_new_pattern(p, .Bool, tok.lo, tok.hi)
			if pat != nil { pat.bool_val = word == "true" }
			return pat
		}
		p_fail_parts(p, .Syntax, tok, "expected pattern", "unexpected keyword '", word, "' in pattern")
		return nil
	case .Int, .Float:
		return p_number_pattern(p, tok.lo, tok, false)
	case .Minus:
		p_advance(p)
		if p.cur.kind != .Int && p.cur.kind != .Float {
			p_fail(p, .Syntax, "expected number after '-' in pattern", p.cur)
			return nil
		}
		return p_number_pattern(p, tok.lo, p.cur, true)
	case .String:
		p_advance(p)
		text := p_decode_string(p, tok)
		if p.has_err { return nil }
		pat := p_new_pattern(p, .String, tok.lo)
		if pat != nil { pat.text = text }
		return pat
	case .Regex:
		p_advance(p)
		pat_text, flags_text, rflags, rok := p_parse_regex_fields(p, tok)
		if !rok { return nil }
		pat := p_new_pattern(p, .Regex, tok.lo)
		if pat != nil {
			pat.text = pat_text
			pat.flags = flags_text
			pat.regex_flags = rflags
		}
		return pat
	case .Glob:
		p_advance(p)
		pat := p_new_pattern(p, .Glob, tok.lo)
		if pat != nil { pat.text = p_clone(p, string(p.src[tok.lo:tok.hi])) }
		return pat
	case .Pattern_Start:
		p_advance(p)
		inner := parse_structural_pattern(p)
		if p.has_err { return nil }
		pat := p_new_pattern(p, .Structural, tok.lo)
		if pat != nil { pat.inner = inner }
		return pat
	case .Peg_Literal:
		p_advance(p)
		pat := p_new_pattern(p, .Peg, tok.lo)
		if pat != nil { pat.text = p_clone(p, string(p.src[tok.lo:tok.hi])) }
		return pat
	case .LBracket:
		p_advance(p)
		items: [dynamic]^Pattern
		items.allocator = p.alloc
		has_rest := false
		rest_name := ""
		for !p.has_err && p.cur.kind != .RBracket {
			if p.cur.kind == .Ellipsis {
				rname, rok := p_parse_rest_pattern(p, .RBracket, "rest pattern must be last in array pattern")
				if !rok { return nil }
				has_rest, rest_name = true, rname
				break
			}
			item := parse_pattern(p)
			if p.has_err || !p_append(p, &items, item) { return nil }
			if !p_eat_kind(p, .Comma) { break }
		}
		if !p_expect_kind(p, .RBracket, "expected ']' to close array pattern") { return nil }
		pat := p_new_pattern(p, .Array, tok.lo)
		if pat != nil {
			pat.items, pat.has_rest, pat.rest_name = items[:], has_rest, rest_name
		}
		return pat
	case .LBrace:
		p_advance(p)
		fields: [dynamic]Pattern_Field
		fields.allocator = p.alloc
		has_rest := false
		rest_name := ""
		for !p.has_err && p.cur.kind != .RBrace {
			if p.cur.kind == .Ellipsis {
				rname, rok := p_parse_rest_pattern(p, .RBrace, "rest pattern must be last in record pattern")
				if !rok { return nil }
				has_rest, rest_name = true, rname
				break
			}
			var_key, ktok, kok := p_parse_name_or_string(p, "expected record pattern field")
			if !kok { return nil }
			if p_eat_kind(p, .Colon) {
				valpat := parse_pattern(p)
				if p.has_err || !p_append(p, &fields, Pattern_Field{key = var_key, pattern = valpat}) { return nil }
			} else {
				if ktok.kind != .Ident {
					p_fail(p, .Syntax, "record pattern keyword field requires ':' and a subpattern", ktok)
					return nil
				}
				shorthand := p_new_pattern(p, .Bind, ktok.lo)
				if shorthand == nil { return nil }
				shorthand.name = var_key
				if !p_append(p, &fields, Pattern_Field{key = var_key, pattern = shorthand}) { return nil }
			}
			if !p_eat_kind(p, .Comma) { break }
		}
		if !p_expect_kind(p, .RBrace, "expected '}' to close record pattern") { return nil }
		pat := p_new_pattern(p, .Record, tok.lo)
		if pat != nil {
			pat.fields, pat.has_rest, pat.rest_name = fields[:], has_rest, rest_name
		}
		return pat
	}
	p_fail(p, .Syntax, "expected pattern", tok)
	return nil
}

// Parses the `{ ... }` body of a structural pattern literal `~p{ ... }`.
// Record patterns (`~p{ host: _, tls: absent }`, `~p{ a, b }`, `~p{}`, `~p{ ...rest }`)
// parse directly as `.Record`; any other inner pattern (`~p{ absent }`, `~p{ absent or null }`,
// `~p{ [1, _] }`, `~p{ 1 or 2 }`) is unwrapped from its delimiting braces.
@(private)
parse_structural_pattern :: proc(p: ^Parser) -> ^Pattern {
	if p.cur.kind != .LBrace {
		return parse_pattern(p)
	}
	saved := p^
	p_advance(p) // '{'
	is_record := false
	#partial switch p.cur.kind {
	case .RBrace, .Ellipsis:
		is_record = true
	case .Ident:
		pk := p_peek(p).kind
		is_record = pk == .Colon || pk == .Comma || pk == .RBrace
	case .Keyword, .String:
		is_record = p_peek(p).kind == .Colon
	}
	if is_record {
		p^ = saved
		return parse_pattern(p)
	}
	inner := parse_pattern(p)
	if p.has_err { return nil }
	if !p_expect_kind(p, .RBrace, "expected '}' to close structural pattern") { return nil }
	return inner
}

// ---------------------------------------------------------------------------
// Scope blocks: for, group, update, check
// ---------------------------------------------------------------------------

@(private)
Block_Loop :: struct {
	first:     bool,
	separated: bool,
}

@(private)
block_begin :: proc() -> Block_Loop {
	return {first = true, separated = false}
}

@(private)
is_unclosed_brace_delim :: #force_inline proc "contextless" (kind: Token_Kind) -> bool {
	return kind == .Eof || kind == .RBracket || kind == .RParen || kind == .Comma
}

// Consumes separators and reports whether the next item is legally separated.
@(private)
block_sep :: proc(p: ^Parser, loop: ^Block_Loop, in_brace := false) -> bool {
	for p.cur.kind == .Semi {
		p_advance(p)
		loop.separated = true
	}
	if p.cur.kind == .RBrace || p.cur.kind == .Eof { return true }
	if in_brace && is_unclosed_brace_delim(p.cur.kind) { return true }
	if !loop.first && !p.cur.newline_before && !loop.separated {
		p_fail(p, .Syntax, "expected ';' or newline between statements", p.cur)
		return false
	}
	loop.separated = false
	return true
}

@(private)
block_mark :: proc(loop: ^Block_Loop) {
	loop.first = false
}

@(private)
parse_opt_header_where :: proc(p: ^Parser) -> (clause: Clause, has_where: bool) {
	if !p_kw(p, "where") { return {}, false }
	wtok := p_advance(p)
	if p.cur.kind == .LBrace {
		p_fail(p, .Syntax, "expected condition expression after 'where'", p.cur)
		return {}, false
	}
	we := parse_expr(p)
	if p.has_err { return {}, false }
	return Clause{kind = .Where, offset = wtok.lo, expr = we}, true
}

@(private)
parse_for_expr :: proc(p: ^Parser) -> ^Expr {
	if !p_enter(p) { return nil }
	defer p_leave(p)
	tok := p_advance(p) // for
	pat := parse_pattern(p)
	if p.has_err { return nil }
	if !p_expect_kw(p, "in", "expected 'in' after for pattern") { return nil }
	src := parse_expr(p)
	if p.has_err { return nil }
	hw, has_hw := parse_opt_header_where(p)
	if p.has_err { return nil }
	if !p_expect_kind(p, .LBrace, "expected '{' to open for block") { return nil }
	fb := p_new(p, For_Block)
	if fb == nil { return nil }
	fb.pattern = pat
	fb.source = src
	fb.offset = tok.lo
	fb.span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi))
	fb.bind_slot = -1
	fb.order_idx = -1
	fb.clauses, fb.terminal, fb.terminal_expr, fb.nested = parse_flow_body(p, true, hw, has_hw)
	if p.has_err { return nil }
	fb.span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi))
	e := p_new_expr(p, .For, tok.lo, fb.span.hi)
	if e == nil { return nil }
	e.for_block = fb
	return e
}

@(private)
p_finish_flow_terminal :: proc(p: ^Parser, err_msg: string) -> bool {
	for p.cur.kind == .Semi { p_advance(p) }
	if p.cur.kind != .RBrace {
		if is_unclosed_brace_delim(p.cur.kind) {
			p_fail(p, .Syntax, "unclosed '{' block (expected '}')", p.cur)
		} else {
			p_fail(p, .Syntax, err_msg, p.cur)
		}
		return false
	}
	p_advance(p)
	return true
}

@(private)
parse_flow_body :: proc(
	p: ^Parser,
	allow_for_extras: bool,
	header_where: Clause = {},
	has_header_where := false,
) -> (clauses: []Clause, terminal: Terminal_Kind, terminal_expr: ^Expr, nested: ^Expr) {
	list: [dynamic]Clause
	list.allocator = p.alloc
	if has_header_where {
		if !p_append(p, &list, header_where) { return }
	}
	loop := block_begin()
	for !p.has_err && p.cur.kind != .RBrace {
		if !block_sep(p, &loop, in_brace = true) { return }
		if p.cur.kind == .RBrace { break }
		if p_kw(p, "let") {
			lc := parse_let_clause(p)
			if p.has_err || !p_append(p, &list, lc) { return }
			block_mark(&loop)
			continue
		}
		if p_kw(p, "where") || p_is_contextual(p, "limit") || p_is_contextual(p, "offset") {
			ktok := p_advance(p)
			w := token_text(p.src, ktok)
			kind: Clause_Kind = .Where if w == "where" else (.Limit if w == "limit" else .Offset)
			ce := parse_expr(p)
			if p.has_err || !p_append(p, &list, Clause{kind = kind, offset = ktok.lo, expr = ce}) { return }
			block_mark(&loop)
			continue
		}
		if p_is_contextual(p, "order") {
			oc := parse_order_clause(p)
			if p.has_err || !p_append(p, &list, oc) { return }
			block_mark(&loop)
			continue
		}
		if p_is_contextual(p, "join") || p_is_contextual(p, "left_join") || p_is_contextual(p, "semi_join") || p_is_contextual(p, "anti_join") {
			if !allow_for_extras {
				p_fail(p, .Syntax, "joins are not allowed in group blocks", p.cur)
				return
			}
			jc := parse_join_clause(p)
			if p.has_err || !p_append(p, &list, jc) { return }
			block_mark(&loop)
			continue
		}
		if p_kw(p, "yield") {
			p_advance(p)
			te := parse_expr(p)
			if p.has_err { return }
			if !p_finish_flow_terminal(p, "unexpected token after yield terminal") { return }
			return list[:], .Yield, te, nil
		}
		if allow_for_extras && (p_kw(p, "for") || p_kw(p, "group")) {
			is_for := p_kw(p, "for")
			ne := parse_for_expr(p) if is_for else parse_group_nested_expr(p)
			if p.has_err { return }
			msg := "unexpected token after nested for terminal" if is_for else "unexpected token after nested group terminal"
			if !p_finish_flow_terminal(p, msg) { return }
			return list[:], .Nested, nil, ne
		}
		if p_reject_misplaced_verb(p) { return }
		if is_unclosed_brace_delim(p.cur.kind) {
			p_fail(p, .Syntax, "unclosed '{' block (expected '}')", p.cur)
			return
		}
		p_fail(p, .Syntax, "expected for clause or terminal (yield/for/group)" if allow_for_extras else "expected group clause or terminal", p.cur)
		return
	}
	if !p.has_err {
		if is_unclosed_brace_delim(p.cur.kind) {
			p_fail(p, .Syntax, "unclosed '{' block (expected '}')", p.cur)
		} else {
			p_fail(p, .Syntax, "for block is missing a terminal yield/nested block" if allow_for_extras else "group block is missing a terminal yield", p.cur)
		}
	}
	return
}

@(private)
parse_let_clause :: proc(p: ^Parser) -> Clause {
	tok := p_advance(p) // let
	pat := parse_pattern(p)
	if p.has_err || pat == nil { return {} }
	name := pat.name if pat.kind == .Bind else ""
	te: ^Type_Expr
	has_type := p_eat_kind(p, .Colon)
	if has_type {
		te = parse_type_expr(p)
		if p.has_err { return {} }
	}
	if !p_expect_kind(p, .Assign, "expected '=' in let clause") { return {} }
	e := parse_expr(p)
	if p.has_err { return {} }
	return {kind = .Let, offset = tok.lo, span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi)), name = name, pattern = pat, type_expr = te, has_type = has_type, expr = e, slot = -1}
}

@(private)
parse_join_clause :: proc(p: ^Parser) -> Clause {
	tok := p_advance(p)
	jk: Join_Kind
	switch token_text(p.src, tok) {
	case "join":       jk = .Inner
	case "left_join":  jk = .Left
	case "semi_join":  jk = .Semi
	case "anti_join":  jk = .Anti
	}
	pat := parse_pattern(p)
	if p.has_err { return {} }
	if !p_expect_kw(p, "in", "expected 'in' after join pattern") { return {} }
	src := parse_expr(p)
	if p.has_err { return {} }
	if !p_expect_contextual(p, "on", "expected 'on' after join source") { return {} }
	on := parse_expr(p)
	if p.has_err { return {} }
	return {kind = .Join, offset = tok.lo, join_kind = jk, pattern = pat, expr = src, on = on}
}

@(private = "file")
p_is_order_word :: proc(p: ^Parser, word: string) -> bool {
	return p.cur.kind == .Ident && strings.equal_fold(token_text(p.src, p.cur), word)
}

@(private)
parse_order_clause :: proc(p: ^Parser) -> Clause {
	tok := p_advance(p) // order
	if !p_expect_contextual(p, "by", "expected 'by' after 'order'") { return {} }
	items: [dynamic]Order_Item
	items.allocator = p.alloc
	for !p.has_err {
		e := parse_expr(p)
		if p.has_err { return {} }
		item := Order_Item{expr = e}
		if p_is_order_word(p, "asc") {
			p_advance(p)
		} else if p_is_order_word(p, "desc") {
			p_advance(p)
			item.descending = true
		}
		if p_is_order_word(p, "nulls") {
			p_advance(p)
			item.has_nulls = true
			if p_is_order_word(p, "first") {
				p_advance(p)
				item.nulls_first = true
			} else if p_is_order_word(p, "last") {
				p_advance(p)
				item.nulls_first = false
			} else {
				p_fail(p, .Syntax, "expected 'first' or 'last' after 'nulls'", p.cur)
				return {}
			}
		}
		if !p_append(p, &items, item) { return {} }
		if p_eat_kind(p, .Comma) {
			if p.cur.kind == .RBrace || p.cur.kind == .Semi ||
			   (p.cur.kind == .Keyword && p_is_clause_start(p)) ||
			   (p.cur.newline_before && p_is_clause_start(p)) {
				break
			}
			continue
		}
		break
	}
	return {kind = .Order, offset = tok.lo, order_items = items[:]}
}

@(private)
parse_group_keys :: proc(p: ^Parser) -> []Group_Key {
	keys: [dynamic]Group_Key
	keys.allocator = p.alloc
	for !p.has_err {
		gk := Group_Key{offset = p.cur.lo}
		if p.cur.kind == .Ident && p_peek(p).kind == .Assign {
			ntok := p_advance(p)
			_ = p_advance(p) // '='
			gk.name = p_clone(p, token_text(p.src, ntok))
			gk.has_name = true
			gk.expr = parse_expr(p)
		} else {
			gk.expr = parse_expr(p)
		}
		if p.has_err || !p_append(p, &keys, gk) { return nil }
		if p_eat_kind(p, .Comma) {
			if p_is_contextual(p, "into") || p.cur.kind == .RBrace || p.cur.kind == .Semi ||
			   (p.cur.kind == .Keyword && p_is_clause_start(p)) {
				break
			}
			continue
		}
		break
	}
	return keys[:]
}

@(private)
parse_group_tail :: proc(p: ^Parser, gb: ^Group_Block, tok: Token, into_msg: string) -> ^Expr {
	gb.bind_slot = -1
	if p_is_contextual(p, "by") {
		p_advance(p)
		gb.keys = parse_group_keys(p)
		if p.has_err { return nil }
	}
	if !p_expect_contextual(p, "into", into_msg) { return nil }
	iname, itok, iok := p_expect_ident(p, "expected identifier after 'into'")
	if !iok { return nil }
	gb.into_name = iname
	gb.into_has_name = true
	gb.into_offset = itok.lo
	hw, has_hw := parse_opt_header_where(p)
	if p.has_err { return nil }
	if !p_expect_kind(p, .LBrace, "expected '{' to open group block") { return nil }
	gb.clauses, gb.terminal, gb.terminal_expr, _ = parse_flow_body(p, false, hw, has_hw)
	if p.has_err { return nil }
	gb.span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi))
	e := p_new_expr(p, .Group, tok.lo, gb.span.hi)
	if e == nil { return nil }
	e.group_block = gb
	return e
}

@(private)
parse_group_expr :: proc(p: ^Parser) -> ^Expr {
	tok := p_advance(p) // group
	pat := parse_pattern(p)
	if p.has_err { return nil }
	if !p_expect_kw(p, "in", "expected 'in' after group pattern (use 'group expr by ... into rows' only inside a for terminal)") { return nil }
	src := parse_expr(p)
	if p.has_err { return nil }
	gb := p_new(p, Group_Block)
	if gb == nil { return nil }
	gb.offset = tok.lo
	gb.pattern = pat
	gb.source = src
	return parse_group_tail(p, gb, tok, "expected 'into' after group clauses")
}

@(private)
parse_group_nested_expr :: proc(p: ^Parser) -> ^Expr {
	tok := p_advance(p) // group
	elem := parse_expr(p)
	if p.has_err { return nil }
	gb := p_new(p, Group_Block)
	if gb == nil { return nil }
	gb.is_nested = true
	gb.offset = tok.lo
	gb.element = elem
	return parse_group_tail(p, gb, tok, "expected 'into' after nested group")
}

// ---------------------------------------------------------------------------
// Update blocks
// ---------------------------------------------------------------------------

@(private)
parse_lvalue :: proc(p: ^Parser) -> ^LValue {
	tok := p.cur
	if tok.kind != .Ident && !(tok.kind == .Keyword && token_text(p.src, tok) == "input") {
		p_fail(p, .Syntax, "expected lvalue", tok)
		return nil
	}
	p_advance(p)
	name := p_clone(p, token_text(p.src, tok))
	lv := p_new(p, LValue)
	if lv == nil { return nil }
	lv.kind = .Root
	lv.offset = tok.lo
	lv.name = name
	lv.slot = -1
	cur := lv
	chain_depth := 0
	for !p.has_err {
		#partial switch p.cur.kind {
		case .Dot, .Dot_Fact:
			if p.depth + chain_depth >= p.max_depth {
				p_fail(p, .Depth, "nesting too deep", p.cur)
				return nil
			}
			chain_depth += 1
			is_dot := p.cur.kind == .Dot
			dot := p_advance(p)
			msg := "expected field name immediately after '.'" if is_dot else "expected fact name immediately after '.@'"
			fname, ok := p_parse_dot_word(p, dot, msg)
			if !ok { return nil }
			seg := p_new(p, LValue)
			if seg == nil { return nil }
			seg.kind = .Member if is_dot else .Fact
			seg.offset = dot.lo
			seg.base = cur
			seg.name = fname
			cur = seg
		case .Dot_Attr:
			if p.depth + chain_depth >= p.max_depth {
				p_fail(p, .Depth, "nesting too deep", p.cur)
				return nil
			}
			chain_depth += 1
			dot := p_advance(p)
			aname, ok := p_parse_dot_attr_name(p, dot)
			if !ok { return nil }
			seg := p_new(p, LValue)
			if seg == nil { return nil }
			seg.kind = .Attr
			seg.offset = dot.lo
			seg.base = cur
			seg.name = aname
			cur = seg
		case .LBracket:
			if p.depth + chain_depth >= p.max_depth {
				p_fail(p, .Depth, "nesting too deep", p.cur)
				return nil
			}
			chain_depth += 1
			btok := p_advance(p)
			idx := parse_expr(p)
			if p.has_err { return nil }
			if !p_expect_kind(p, .RBracket, "expected ']' in lvalue index") { return nil }
			seg := p_new(p, LValue)
			if seg == nil { return nil }
			seg.kind = .Index
			seg.offset = btok.lo
			seg.base = cur
			seg.index = idx
			cur = seg
		case:
			return cur
		}
	}
	return cur
}

@(private)
parse_change :: proc(p: ^Parser) -> Change {
	tok := p.cur
	p_advance(p)
	word := token_text(p.src, tok)
	ch := Change{offset = tok.lo}
	switch word {
	case "set":
		ch.kind = .Set
		ch.lvalue = parse_lvalue(p)
		if p.has_err { return ch }
		if !p_expect_kind(p, .Assign, "expected '=' after lvalue in set") { return ch }
		ch.value = parse_expr(p)
	case "drop":
		ch.kind = .Drop
		ch.lvalue = parse_lvalue(p)
	case "rename":
		ch.kind = .Rename
		ch.lvalue = parse_lvalue(p)
		if p.has_err || !p_expect_kind(p, .Arrow, "expected '->' in rename") { return ch }
		ch.new_name, _, _ = p_parse_name_or_string(p, "expected field name or string after '->' in rename")
	case "insert":
		ch.kind = .Insert
		if p_is_word_token(p.cur.kind) && p_peek(p).kind == .Assign {
			ktok := p_advance(p)
			_ = p_advance(p) // '='
			ch.insert_is_obj = true
			ch.insert_key = p_clone(p, token_text(p.src, ktok))
			ch.value = parse_expr(p)
		} else if p.cur.kind == .String && p_peek(p).kind == .Assign {
			ktok := p_advance(p)
			_ = p_advance(p) // '='
			ch.insert_is_obj = true
			ch.insert_key = p_decode_string(p, ktok)
			if p.has_err { return ch }
			ch.value = parse_expr(p)
		} else if p.cur.kind == .LBracket {
			saved := p^
			p_advance(p) // '['
			ke := parse_expr(p)
			if !p.has_err && p.cur.kind == .RBracket {
				p_advance(p) // ']'
				if p.cur.kind == .Assign {
					p_advance(p) // '='
					ch.insert_is_obj = true
					ch.insert_key_expr = ke
					ch.value = parse_expr(p)
				} else {
					p^ = saved
					ch.value = parse_expr(p)
				}
			} else {
				p^ = saved
				ch.value = parse_expr(p)
			}
		} else {
			ch.value = parse_expr(p)
		}
		if p.has_err { return ch }
		before, bok := p_parse_before_after(p, "expected 'before' or 'after' in insert")
		if !bok { return ch }
		ch.before = before
		ch.lvalue = parse_lvalue(p)
	case "append", "prepend", "merge":
		ch.kind = .Append if word == "append" else (.Prepend if word == "prepend" else .Merge)
		ch.lvalue = parse_lvalue(p)
		if p.has_err || !p_expect_kind(p, .Assign, "expected '=' after lvalue") { return ch }
		ch.value = parse_expr(p)
	case "move":
		ch.kind = .Move
		ch.lvalue = parse_lvalue(p)
		if p.has_err { return ch }
		before, bok := p_parse_before_after(p, "expected 'before' or 'after' in move")
		if !bok { return ch }
		ch.before = before
		ch.target = parse_lvalue(p)
	}
	return ch
}

@(private)
parse_stmt_for_head :: proc(p: ^Parser, kind_name: string) -> (pat: ^Pattern, src: ^Expr, header_where: Clause, has_header_where: bool, ok: bool) {
	p_advance(p) // for
	pat = parse_pattern(p)
	if p.has_err { return nil, nil, {}, false, false }
	in_msg := "expected 'in' after update for pattern" if kind_name == "update" else "expected 'in' after check for pattern"
	if !p_expect_kw(p, "in", in_msg) { return nil, nil, {}, false, false }
	src = parse_expr(p)
	if p.has_err { return nil, nil, {}, false, false }
	header_where, has_header_where = parse_opt_header_where(p)
	if p.has_err { return nil, nil, {}, false, false }
	open_msg := "expected '{' to open update for block" if kind_name == "update" else "expected '{' to open check for block"
	if !p_expect_kind(p, .LBrace, open_msg) { return nil, nil, {}, false, false }
	return pat, src, header_where, has_header_where, true
}

@(private)
parse_stmt_for_clause :: proc(p: ^Parser, clauses: ^[dynamic]Clause, has_items: bool, order_msg: string) -> bool {
	if !p_kw(p, "where") && !p_kw(p, "let") { return false }
	if has_items {
		p_fail(p, .Syntax, order_msg, p.cur)
		return true
	}
	if p_kw(p, "where") {
		wtok := p_advance(p)
		we := parse_expr(p)
		if !p.has_err { _ = p_append(p, clauses, Clause{kind = .Where, offset = wtok.lo, expr = we}) }
	} else {
		lc := parse_let_clause(p)
		if !p.has_err { _ = p_append(p, clauses, lc) }
	}
	return true
}

@(private = "file")
p_parse_stmt_body :: proc(
	p: ^Parser,
	$Item: typeid,
	allow_clauses: bool,
	header_where: Clause = {},
	has_header_where := false,
	stop_at_eof := false,
) -> (clauses: []Clause, items: []Item) {
	is_update :: Item == Update_Item
	cl_list: [dynamic]Clause
	cl_list.allocator = p.alloc
	if has_header_where {
		if !p_append(p, &cl_list, header_where) { return }
	}
	it_list: [dynamic]Item
	it_list.allocator = p.alloc
	stop_kind := Token_Kind.Eof if stop_at_eof else Token_Kind.RBrace
	loop := block_begin()
	for !p.has_err && p.cur.kind != stop_kind {
		if !block_sep(p, &loop) { return }
		if p.cur.kind == stop_kind { break }
		if allow_clauses {
			try_clause := p_kw(p, "where") || (p_kw(p, "let") && (is_update || len(it_list) == 0))
			order_msg := "update clauses must precede changes" if is_update else "check clauses must precede assertions"
			if try_clause && parse_stmt_for_clause(p, &cl_list, len(it_list) > 0, order_msg) {
				if p.has_err { return }
				block_mark(&loop)
				continue
			}
		} else if p_kw(p, "where") || (is_update && p_kw(p, "let")) {
			msg := "where/let clauses are only allowed inside update for blocks" if is_update else "where clauses are only allowed inside check for blocks"
			p_fail(p, .Syntax, msg, p.cur)
			return
		} else if is_update && p_kw(p, "yield") {
			p_fail(p, .Syntax, "yield is not allowed inside update blocks", p.cur)
			return
		}
		when is_update {
			if p_reject_misplaced_verb(p, allow_update = true) { return }
			if p_is_contextual(p, "del") {
				p_fail(p, .Syntax, "unknown update verb 'del' (use 'drop' to remove a member or element)", p.cur)
				return
			}
			is_item := p_kw(p, "for") || (p.cur.kind == .Ident && is_update_verb(token_text(p.src, p.cur)))
		} else {
			if p_kw(p, "let") {
				cl := parse_let_clause(p)
				if p.has_err { return }
				cls, cerr := make([]Clause, 1, p.alloc)
				if cerr != nil {
					p_fail(p, .Memory, "out of memory", p.cur)
					return
				}
				cls[0] = cl
				if !p_append(p, &it_list, Check_Item{kind = .For, is_let = true, offset = cl.offset, clauses = cls}) { return }
				block_mark(&loop)
				continue
			}
			is_item := p_kw(p, "for") || (p.cur.kind == .Ident && is_check_verb(token_text(p.src, p.cur)))
		}
		if is_item {
			when is_update {
				it := parse_update_item(p)
			} else {
				it := parse_check_item(p)
			}
			if p.has_err || !p_append(p, &it_list, it) { return }
			block_mark(&loop)
			continue
		}
		when !is_update {
			if p_reject_misplaced_verb(p, allow_check = true) { return }
		}
		fail_msg := ("expected update clause or change" if allow_clauses else "expected update item inside update block") when is_update else
			("expected check clause or assertion" if allow_clauses else "expected check item inside check block")
		p_fail(p, .Syntax, fail_msg, p.cur)
		return
	}
	if !stop_at_eof {
		close_msg := ("expected '}' to close update for block" if allow_clauses else "expected '}' to close update block") when is_update else
			("expected '}' to close check for block" if allow_clauses else "expected '}' to close check block")
		if !p_expect_kind(p, .RBrace, close_msg) { return }
	}
	return cl_list[:], it_list[:]
}

@(private)
parse_update_item :: proc(p: ^Parser) -> Update_Item {
	if !p_enter(p) { return {} }
	defer p_leave(p)
	tok := p.cur
	if p_kw(p, "for") {
		pat, src, hw, has_hw, hok := parse_stmt_for_head(p, "update")
		if !hok { return {} }
		clauses, items := p_parse_stmt_body(p, Update_Item, true, hw, has_hw)
		if p.has_err { return {} }
		return {kind = .For, offset = tok.lo, pattern = pat, source = src, clauses = clauses, items = items}
	}
	ch := parse_change(p)
	if p.has_err { return {} }
	return {kind = .Change, offset = tok.lo, change = ch}
}

@(private)
parse_update_block :: proc(p: ^Parser) -> ^Update_Block {
	tok := p_advance(p) // update
	if !p_expect_kind(p, .LBrace, "expected '{' after update") { return nil }
	_, items := p_parse_stmt_body(p, Update_Item, false)
	if p.has_err { return nil }
	ub := p_new(p, Update_Block)
	if ub == nil { return nil }
	ub.items = items
	ub.offset = tok.lo
	ub.span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi))
	return ub
}

// ---------------------------------------------------------------------------
// Check blocks
// ---------------------------------------------------------------------------

@(private)
parse_check_item :: proc(p: ^Parser) -> Check_Item {
	if !p_enter(p) { return {} }
	defer p_leave(p)
	tok := p.cur
	if tok.kind == .Ident && is_check_verb(token_text(p.src, tok)) {
		word := token_text(p.src, tok)
		p_advance(p)
		item := Check_Item{kind = .Assert if word == "assert" else .Warn, offset = tok.lo}
		if p_is_contextual(p, "on") {
			pk := p_peek(p)
			can_be_on_clause := false
			must_be_on_clause := false
			#partial switch pk.kind {
			case .Ident:
				can_be_on_clause = true
				must_be_on_clause = true
			case .Keyword:
				w := token_text(p.src, pk)
				switch w {
				case "input", "for", "group", "match", "if", "not", "null", "true", "false", "absent":
					can_be_on_clause = true
					must_be_on_clause = true
				}
			case .LParen, .LBracket, .LBrace, .String, .Int, .Float, .FStr_Start:
				can_be_on_clause = true
			}
			if can_be_on_clause {
				saved := p^
				p_advance(p) // on
				target := parse_expr(p)
				if !p.has_err && p.cur.kind == .Colon {
					p_advance(p) // ':'
					item.has_on = true
					item.target = target
				} else if must_be_on_clause {
					if !p.has_err {
						p_fail(p, .Syntax, "expected ':' after on target", p.cur)
					}
					return {}
				} else {
					p^ = saved
				}
			}
		}
		item.cond = parse_expr(p)
		if p.has_err { return {} }
		if p_kw(p, "else") {
			p_advance(p)
			item.has_else = true
			item.message = parse_expr(p)
			if p.has_err { return {} }
		}
		return item
	}
	if p_kw(p, "for") {
		pat, src, hw, has_hw, hok := parse_stmt_for_head(p, "check")
		if !hok { return {} }
		clauses, items := p_parse_stmt_body(p, Check_Item, true, hw, has_hw)
		if p.has_err { return {} }
		return {kind = .For, offset = tok.lo, pattern = pat, source = src, clauses = clauses, items = items}
	}
	if p_reject_misplaced_verb(p, allow_check = true) { return {} }
	p_fail(p, .Syntax, "expected check item (assert, warn, or for)", tok)
	return {}
}

@(private)
parse_check_block :: proc(p: ^Parser) -> ^Check_Block {
	tok := p_advance(p) // check
	if !p_expect_kind(p, .LBrace, "expected '{' after check") { return nil }
	_, items := p_parse_stmt_body(p, Check_Item, false)
	if p.has_err { return nil }
	cb := p_new(p, Check_Block)
	if cb == nil { return nil }
	cb.items = items
	cb.offset = tok.lo
	cb.span = p_span_to(p, tok.lo, p_end_hi(p, tok.hi))
	return cb
}
