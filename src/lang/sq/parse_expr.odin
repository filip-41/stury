package sq

import "core:math"
import "core:strconv"

// Expression parsing: precedence climbing from conditional down to primary, postfix accessors,
// constructors, interpolated strings, and match expressions.

@(private)
Number_Lit_Kind :: enum u8 {
	Int,
	Float,
}

@(private)
Number_Lit :: struct {
	kind:      Number_Lit_Kind,
	int_val:   i64,
	float_val: f64,
}

@(private)
parse_number_literal :: proc(p: ^Parser, tok: Token) -> Number_Lit {
	text := token_text(p.src, tok)
	p_advance(p)
	if tok.kind == .Int {
		val, ok := strconv.parse_i64_of_base(text, 10)
		if !ok {
			p_fail(p, .Syntax, "integer literal out of range", tok)
			return {}
		}
		return {kind = .Int, int_val = val}
	}
	val, ok := strconv.parse_f64(text)
	if !ok || math.is_inf(val, 0) || math.is_nan(val) {
		p_fail(p, .Syntax, "number literal out of range", tok)
		return {}
	}
	return {kind = .Float, float_val = val}
}

@(private)
parse_expr :: proc(p: ^Parser) -> ^Expr {
	if !p_enter(p) { return nil }
	defer p_leave(p)
	return parse_conditional(p)
}

@(private = "file")
parse_if_chain :: proc(p: ^Parser) -> ^Expr {
	if !p_enter(p) { return nil }
	defer p_leave(p)
	tok := p_advance(p) // if or elif
	cond := parse_left_binop(p, 1, 2, parse_not)
	if p.has_err || !p_expect_kw(p, "then", "expected 'then' after if condition") { return nil }
	then_e := parse_expr(p)
	if p.has_err { return nil }
	e := p_new_expr(p, .If, tok.lo)
	if e == nil { return nil }
	e.cond = cond
	e.then_expr = then_e
	if p_kw(p, "elif") {
		el := parse_if_chain(p)
		if p.has_err { return nil }
		e.else_expr = el
		e.has_else = true
	} else if p_kw(p, "else") {
		p_advance(p)
		el := parse_expr(p)
		if p.has_err { return nil }
		e.else_expr = el
		e.has_else = true
	}
	return e
}

@(private)
parse_conditional :: proc(p: ^Parser) -> ^Expr {
	if p_kw(p, "if") {
		return parse_if_chain(p)
	}
	return parse_left_binop(p, 1, 2, parse_not)
}

@(private)
peek_left_binop :: proc(p: ^Parser) -> (op: Bin_Op, prec: int, ok: bool) {
	#partial switch p.cur.kind {
	case .Keyword:
		w := token_text(p.src, p.cur)
		if w == "or"  { return .Or, 1, true }
		if w == "and" { return .And, 2, true }
	case .Coalesce: return .Coalesce, 3, true
	case .Plus:     return .Add, 4, true
	case .Minus:    return .Sub, 4, true
	case .Star:     return .Mul, 5, true
	case .Slash:    return .Div, 5, true
	case .Percent:  return .Rem, 5, true
	}
	return {}, 0, false
}

@(private)
parse_left_binop :: proc(p: ^Parser, min_prec, max_prec: int, leaf: proc(^Parser) -> ^Expr) -> ^Expr {
	lhs := leaf(p)
	for !p.has_err {
		op, prec, ok := peek_left_binop(p)
		if !ok || prec < min_prec || prec > max_prec { break }
		tok := p_advance(p)
		rhs := parse_left_binop(p, prec + 1, max_prec, leaf) if prec < max_prec else leaf(p)
		if p.has_err { return nil }
		e := p_new_expr(p, .Binary, tok.lo)
		if e == nil { return nil }
		e.op, e.a, e.b = op, lhs, rhs
		lhs = e
	}
	return lhs
}

@(private)
parse_not :: proc(p: ^Parser) -> ^Expr {
	count := 0
	first_tok := p.cur
	for p_kw(p, "not") {
		if p.depth + count >= p.max_depth {
			p_fail(p, .Depth, "nesting too deep", p.cur)
			return nil
		}
		if count == 0 { first_tok = p.cur }
		p_advance(p)
		count += 1
	}
	res := parse_comparison(p)
	if p.has_err { return nil }
	for _ in 0 ..< count {
		u := p_new_expr(p, .Unary, first_tok.lo)
		if u == nil { return nil }
		u.unop, u.a = .Not, res
		res = u
	}
	return res
}

@(private)
peek_comparison_op :: proc(p: ^Parser) -> (op: Bin_Op, two_tokens: bool, ok: bool) {
	#partial switch p.cur.kind {
	case .Eq: return .Eq, false, true
	case .Ne: return .Ne, false, true
	case .Lt: return .Lt, false, true
	case .Le: return .Le, false, true
	case .Gt: return .Gt, false, true
	case .Ge: return .Ge, false, true
	case .Keyword:
		switch token_text(p.src, p.cur) {
		case "in":   return .In, false, true
		case "same": return .Same, false, true
		case "is":   return .Is, false, true
		case "not":
			if p_peek_kw(p, p_peek(p), "in") { return .Not_In, true, true }
		}
	}
	return {}, false, false
}

@(private)
parse_comparison :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_pipe(p)
	if p.has_err { return nil }
	op, two_tokens, has_op := peek_comparison_op(p)
	if !has_op {
		if p.cur.kind == .Assign {
			p_fail(p, .Syntax, "unexpected '=' in expression (did you mean '=='?)", p.cur)
			return nil
		}
		return lhs
	}
	op_tok := p_advance(p)
	if two_tokens { p_advance(p) }
	rhs := parse_pipe(p)
	if p.has_err { return nil }
	e := p_new_expr(p, .Binary, op_tok.lo)
	if e == nil { return nil }
	e.op, e.a, e.b = op, lhs, rhs
	if _, _, more := peek_comparison_op(p); more {
		p_fail(p, .Syntax, "comparisons are non-associative; use parentheses", p.cur)
		return nil
	}
	return e
}

@(private)
parse_with_clause :: proc(p: ^Parser, lhs: ^Expr) -> ^Expr {
	wtok := p_advance(p) // 'with'
	if !p_expect_kind(p, .LBrace, "expected '{' after 'with'") { return nil }
	entries: [dynamic]With_Entry
	entries.allocator = p.alloc
	for !p.has_err && p.cur.kind != .RBrace {
		entry := With_Entry{}
		if p_eat_kind(p, .At) {
			if !p_is_word_token(p.cur.kind) {
				p_fail(p, .Syntax, "expected fact name after '@'", p.cur)
				return nil
			}
			entry.name = p_clone(p, token_text(p.src, p_advance(p)))
		} else if p_eat_kind(p, .Amp) {
			name, _, nok := p_parse_name_or_string(p, "expected attribute name or string after '&'")
			if !nok { return nil }
			entry.is_attr, entry.name = true, name
		} else {
			p_fail(p, .Syntax, "expected '@fact:' or '&attr:' in with block", p.cur)
			return nil
		}
		if !p_expect_kind(p, .Colon, "expected ':' after with entry name") { return nil }
		val := parse_expr(p)
		if p.has_err { return nil }
		entry.value = val
		append(&entries, entry)
		if p_eat_kind(p, .Comma) {
			if p.cur.kind == .RBrace { break }
			continue
		}
		break
	}
	if !p_expect_kind(p, .RBrace, "expected '}' to close with block") { return nil }
	e := p_new_expr(p, .With, wtok.lo)
	if e == nil { return nil }
	e.base, e.with_entries = lhs, entries[:]
	return e
}

@(private)
parse_pipe :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_left_binop(p, 3, 5, parse_unary)
	if p.has_err { return nil }
	for p.cur.kind == .Pipe || p_kw(p, "with") {
		if p_kw(p, "with") {
			lhs = parse_with_clause(p, lhs)
			if p.has_err { return nil }
			continue
		}
		pipetok := p_advance(p)
		#partial switch p.cur.kind {
		case .Dot, .Opt_Dot, .Dot_Fact, .Dot_Attr, .Star_Bracket, .LBracket, .Opt_Bracket:
			lhs = parse_postfix_chain(p, lhs)
			if p.has_err { return nil }
			continue
		}
		if p.cur.kind == .Ident {
			if p_peek(p).kind != .LParen {
				name := token_text(p.src, p.cur)
				p_fail_parts(p, .Syntax, p.cur, "function calls on the right side of '|' require '()'",
					"function calls on the right side of '|' require '()' (use '| ", name, "()')")
				return nil
			}
			ntok := p_advance(p)
			name := p_clone(p, token_text(p.src, ntok))
			_ = p_advance(p) // '('
			extra_args, aok := parse_call_args(p, "expected ')' after call arguments")
			if !aok { return nil }
			new_args := make([]^Expr, len(extra_args) + 1, p.alloc)
			if new_args == nil {
				p_fail(p, .Memory, "out of memory", pipetok)
				return nil
			}
			new_args[0] = lhs
			copy(new_args[1:], extra_args)
			call := p_new_expr(p, .Call, pipetok.lo)
			if call == nil { return nil }
			call.call_name, call.args, call.from_pipe = name, new_args, true
			lhs = parse_postfix_chain(p, call)
			if p.has_err { return nil }
			continue
		}
		p_fail(p, .Syntax, "right side of '|' must be a function call with '()' or a postfix accessor", pipetok)
		return nil
	}
	return lhs
}

@(private)
parse_unary :: proc(p: ^Parser) -> ^Expr {
	count := 0
	first_tok := p.cur
	for p.cur.kind == .Minus {
		if p.depth + count >= p.max_depth {
			p_fail(p, .Depth, "nesting too deep", p.cur)
			return nil
		}
		if count == 0 { first_tok = p.cur }
		p_advance(p)
		count += 1
	}
	// `-9223372036854775808` is the one negative i64 literal whose magnitude does
	// not fit in i64 on its own; fold the unary minus into min(i64) directly.
	if count > 0 && p.cur.kind == .Int && token_text(p.src, p.cur) == "9223372036854775808" {
		tok := p.cur
		if count != 1 {
			p_fail(p, .Syntax, "integer literal out of range", tok)
			return nil
		}
		p_advance(p)
		e := p_new_expr(p, .Int, tok.lo)
		if e == nil { return nil }
		e.int_val = min(i64)
		return parse_postfix_chain(p, e)
	}
	res := parse_postfix(p)
	if p.has_err { return nil }
	for _ in 0 ..< count {
		u := p_new_expr(p, .Unary, first_tok.lo)
		if u == nil { return nil }
		u.unop, u.a = .Neg, res
		res = u
	}
	return res
}

@(private)
parse_postfix :: proc(p: ^Parser) -> ^Expr {
	e := parse_primary(p)
	if p.has_err { return nil }
	return parse_postfix_chain(p, e)
}

@(private)
parse_postfix_chain :: proc(p: ^Parser, initial: ^Expr) -> ^Expr {
	e := initial
	for !p.has_err {
		#partial switch p.cur.kind {
		case .Dot, .Opt_Dot, .Dot_Fact:
			tok_kind := p.cur.kind
			dot := p_advance(p)
			msg := "expected field name immediately after '.'" if tok_kind == .Dot else (
				"expected field name immediately after '?.'" if tok_kind == .Opt_Dot else "expected fact name immediately after '.@'")
			fname, ok := p_parse_dot_word(p, dot, msg)
			if !ok { return nil }
			ekind: Expr_Kind = .Member if tok_kind == .Dot else (.Opt_Member if tok_kind == .Opt_Dot else .Fact)
			ne := p_new_expr(p, ekind, dot.lo)
			if ne == nil { return nil }
			ne.base = e
			ne.name = fname
			e = ne
		case .Dot_Attr:
			dot := p_advance(p)
			aname, ok := p_parse_dot_attr_name(p, dot)
			if !ok { return nil }
			ne := p_new_expr(p, .Attr, dot.lo)
			if ne == nil { return nil }
			ne.base = e
			ne.name = aname
			e = ne
		case .Star_Bracket:
			tok := p_advance(p)
			ne := p_new_expr(p, .Projection, tok.lo)
			if ne == nil { return nil }
			ne.base = e
			e = ne
		case .LBracket, .Opt_Bracket:
			btok := p_advance(p)
			opt := btok.kind == .Opt_Bracket
			lo: ^Expr
			if p.cur.kind != .Colon {
				lo = parse_expr(p)
				if p.has_err { return nil }
			}
			if p_eat_kind(p, .Colon) {
				hi: ^Expr
				if p.cur.kind != .RBracket {
					hi = parse_expr(p)
					if p.has_err { return nil }
				}
				if !p_expect_kind(p, .RBracket, "expected ']' to close slice") { return nil }
				ne := p_new_expr(p, .Opt_Slice if opt else .Slice, btok.lo)
				if ne == nil { return nil }
				ne.base, ne.lo, ne.hi = e, lo, hi
				e = ne
				continue
			}
			if !p_expect_kind(p, .RBracket, "expected ']' to close index") { return nil }
			ne := p_new_expr(p, .Opt_Index if opt else .Index, btok.lo)
			if ne == nil { return nil }
			ne.base, ne.lo = e, lo
			e = ne
		case:
			return e
		}
	}
	return e
}

@(private)
parse_primary :: proc(p: ^Parser) -> ^Expr {
	tok := p.cur
	#partial switch tok.kind {
	case .Keyword:
		word := token_text(p.src, tok)
		switch word {
		case "absent":
			p_advance(p)
			return p_new_expr(p, .Absent, tok.lo)
		case "null":
			p_advance(p)
			return p_new_expr(p, .Null, tok.lo)
		case "true", "false":
			p_advance(p)
			e := p_new_expr(p, .Bool, tok.lo)
			if e == nil { return nil }
			e.bool_val = word == "true"
			return e
		case "input":
			p_advance(p)
			e := p_new_expr(p, .Ident, tok.lo)
			if e == nil { return nil }
			e.name = p_clone(p, "input")
			return e
		case "for":
			return parse_for_expr(p)
		case "group":
			return parse_group_expr(p)
		case "match":
			return parse_match_expr(p)
		case "if":
			p_fail(p, .Syntax, "if expression must be parenthesized when used as an operand", tok)
			return nil
		case "update":
			p_fail(p, .Syntax, "update blocks are only allowed at the top level of a program", tok)
			return nil
		case "check":
			p_fail(p, .Syntax, "check blocks are only allowed at the top level of a program", tok)
			return nil
		}
		if p_reject_misplaced_verb(p) { return nil }
		p_fail_parts(p, .Syntax, tok, "unexpected keyword", "unexpected keyword '", word, "'")
		return nil

	case .Ident:
		p_advance(p)
		name := p_clone(p, token_text(p.src, tok))
		if p.cur.kind == .LBrace && (name == "update" || name == "check") {
			msg := "update blocks are only allowed at the top level of a program" if name == "update" else "check blocks are only allowed at the top level of a program"
			p_fail(p, .Syntax, msg, tok)
			return nil
		}
		if p_eat_kind(p, .LParen) {
			args, aok := parse_call_args(p, "expected ')' after call arguments")
			if !aok { return nil }
			e := p_new_expr(p, .Call, tok.lo)
			if e != nil { e.call_name, e.args = name, args }
			return e
		}
		e := p_new_expr(p, .Ident, tok.lo)
		if e != nil { e.name = name }
		return e

	case .Underscore:
		p_fail(p, .Syntax, "wildcard '_' is not a value expression", tok)
		return nil

	case .Int, .Float:
		num := parse_number_literal(p, tok)
		if p.has_err { return nil }
		if num.kind == .Int {
			e := p_new_expr(p, .Int, tok.lo)
			if e == nil { return nil }
			e.int_val = num.int_val
			return e
		}
		e := p_new_expr(p, .Float, tok.lo)
		if e == nil { return nil }
		e.float_val = num.float_val
		return e

	case .String:
		p_advance(p)
		text := p_decode_string(p, tok)
		if p.has_err { return nil }
		e := p_new_expr(p, .String, tok.lo)
		if e == nil { return nil }
		e.text = text
		return e

	case .FStr_Start:
		return parse_interp_expr(p)

	case .Regex:
		p_advance(p)
		pat_text, flags_text, rflags, rok := p_parse_regex_fields(p, tok)
		if !rok { return nil }
		e := p_new_expr(p, .Pattern_Literal, tok.lo)
		if e != nil {
			e.pattern_kind, e.pattern_text, e.pattern_flags, e.regex_flags = .Regex, pat_text, flags_text, rflags
		}
		return e

	case .Glob:
		p_advance(p)
		raw := string(p.src[tok.lo:tok.hi])
		e := p_new_expr(p, .Pattern_Literal, tok.lo)
		if e == nil { return nil }
		e.pattern_kind = .Glob
		e.pattern_text = p_clone(p, raw)
		return e

	case .Pattern_Start:
		p_advance(p)
		inner := parse_structural_pattern(p)
		if p.has_err { return nil }
		e := p_new_expr(p, .Pattern_Literal, tok.lo)
		if e == nil { return nil }
		e.pattern_kind = .Structural
		e.pattern = inner
		return e

	case .Peg_Literal:
		p_advance(p)
		raw := string(p.src[tok.lo:tok.hi])
		e := p_new_expr(p, .Pattern_Literal, tok.lo)
		if e == nil { return nil }
		e.pattern_kind = .Peg
		e.pattern_text = p_clone(p, raw)
		return e

	case .LParen:
		p_advance(p)
		inner := parse_expr(p)
		if p.has_err { return nil }
		if !p_expect_kind(p, .RParen, "expected ')'") { return nil }
		return inner

	case .LBracket:
		return parse_array_literal(p)

	case .LBrace:
		return parse_object_literal(p)
	}
	p_fail(p, .Syntax, "expected expression", tok)
	return nil
}

@(private)
parse_array_literal :: proc(p: ^Parser) -> ^Expr {
	if !p_enter(p) { return nil }
	defer p_leave(p)
	tok := p_advance(p) // '['
	items: [dynamic]Array_Item
	items.allocator = p.alloc
	for !p.has_err && p.cur.kind != .RBracket {
		if p.cur.kind == .Ellipsis {
			p_advance(p)
			e := parse_expr(p)
			if p.has_err { return nil }
			append(&items, Array_Item{expr = e, spread = true})
		} else {
			e := parse_expr(p)
			if p.has_err { return nil }
			append(&items, Array_Item{expr = e})
		}
		if p_eat_kind(p, .Comma) {
			if p.cur.kind == .RBracket { break }
			continue
		}
		break
	}
	if !p_expect_kind(p, .RBracket, "expected ']' to close array literal") { return nil }
	e := p_new_expr(p, .Array, tok.lo)
	if e == nil { return nil }
	e.items = items[:]
	return e
}

@(private)
parse_object_literal :: proc(p: ^Parser) -> ^Expr {
	if !p_enter(p) { return nil }
	defer p_leave(p)
	tok := p_advance(p) // '{'
	fields: [dynamic]Object_Field
	fields.allocator = p.alloc
	for !p.has_err && p.cur.kind != .RBrace {
		if p.cur.kind == .Ellipsis {
			p_advance(p)
			val := parse_expr(p)
			if p.has_err { return nil }
			append(&fields, Object_Field{spread = true, value = val})
		} else if p.cur.kind == .LBracket {
			p_advance(p)
			ke := parse_expr(p)
			if p.has_err { return nil }
			if !p_expect_kind(p, .RBracket, "expected ']' after computed object key") { return nil }
			if !p_expect_kind(p, .Colon, "expected ':' after computed object key") { return nil }
			val := parse_expr(p)
			if p.has_err { return nil }
			append(&fields, Object_Field{key_expr = ke, value = val})
		} else if p.cur.kind == .String && p_peek(p).kind == .Colon {
			ktok := p_advance(p)
			key := p_decode_string(p, ktok)
			if p.has_err { return nil }
			p_advance(p) // ':'
			val := parse_expr(p)
			if p.has_err { return nil }
			append(&fields, Object_Field{key = key, value = val})
		} else if p_is_word_token(p.cur.kind) && p_peek(p).kind == .Colon {
			ktok := p_advance(p)
			key := p_clone(p, token_text(p.src, ktok))
			p_advance(p) // ':'
			val := parse_expr(p)
			if p.has_err { return nil }
			append(&fields, Object_Field{key = key, value = val})
		} else {
			sh := parse_postfix(p)
			if p.has_err { return nil }
			key := ""
			if sh != nil && sh.kind == .Ident {
				key = sh.name
			} else if sh != nil && sh.kind == .Member {
				key = sh.name
			} else {
				p_fail(p, .Syntax, "object shorthand must be an identifier or field path", p.cur)
				return nil
			}
			append(&fields, Object_Field{key = key, value = sh})
		}
		if p_eat_kind(p, .Comma) {
			if p.cur.kind == .RBrace { break }
			continue
		}
		if p.cur.kind == .RBrace { break }
		p_fail(p, .Syntax, "expected ',' or '}' in object literal", p.cur)
		return nil
	}
	if !p_expect_kind(p, .RBrace, "expected '}' to close object literal") { return nil }
	e := p_new_expr(p, .Object, tok.lo)
	if e == nil { return nil }
	e.fields = fields[:]
	return e
}

@(private)
parse_interp_expr :: proc(p: ^Parser) -> ^Expr {
	start := p_advance(p) // FStr_Start
	parts: [dynamic]Interp_Part
	parts.allocator = p.alloc
	for !p.has_err && p.cur.kind != .FStr_End {
		if p.cur.kind == .FStr_Text {
			tok := p_advance(p)
			raw := string(p.src[tok.lo:tok.hi])
			text := p_decode_text_span(p, raw, tok.quote, true, tok)
			if p.has_err { return nil }
			append(&parts, Interp_Part{text = text})
			continue
		}
		if p.cur.kind == .FStr_Expr_Start {
			p_advance(p)
			e := parse_expr(p)
			if p.has_err { return nil }
			if p.cur.kind != .FStr_Expr_End {
				p_fail(p, .Syntax, "expected '}' to close string interpolation", p.cur)
				return nil
			}
			p_advance(p)
			append(&parts, Interp_Part{expr = e})
			continue
		}
		p_fail(p, .Syntax, "unexpected token in interpolated string", p.cur)
		return nil
	}
	if p.cur.kind != .FStr_End {
		p_fail(p, .Syntax, "unterminated interpolated string", p.cur)
		return nil
	}
	p_advance(p)
	e := p_new_expr(p, .Interp, start.lo)
	if e == nil { return nil }
	e.parts = parts[:]
	return e
}

@(private)
parse_match_expr :: proc(p: ^Parser) -> ^Expr {
	tok := p_advance(p) // match
	subject := parse_expr(p)
	if p.has_err { return nil }
	if !p_expect_kind(p, .LBrace, "expected '{' after match subject") { return nil }
	arms: [dynamic]Match_Arm
	arms.allocator = p.alloc
	for !p.has_err && p.cur.kind != .RBrace {
		arm_offset := p.cur.lo
		pat := parse_pattern(p)
		if p.has_err { return nil }
		guard: ^Expr
		has_guard := false
		if p_kw(p, "if") {
			p_advance(p)
			guard = parse_expr(p)
			has_guard = true
			if p.has_err { return nil }
		}
		if !p_expect_kind(p, .Arrow, "expected '->' in match arm") { return nil }
		body := parse_expr(p)
		if p.has_err { return nil }
		append(&arms, Match_Arm{pattern = pat, guard = guard, has_guard = has_guard, body = body, offset = arm_offset})
		if p_eat_kind(p, .Comma) { continue }
		if p.cur.kind == .RBrace { break }
		p_fail(p, .Syntax, "expected ',' or '}' between match arms", p.cur)
		return nil
	}
	if !p_expect_kind(p, .RBrace, "expected '}' to close match expression") { return nil }
	e := p_new_expr(p, .Match, tok.lo)
	if e == nil { return nil }
	e.subject = subject
	e.arms = arms[:]
	return e
}
