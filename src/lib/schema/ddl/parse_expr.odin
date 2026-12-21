// Explicit-stack, bounded-depth SQL `CHECK` expression parser.
package ddl

@(private = "file")
Op_Kind :: enum u8 { LParen, Or, And, Not } // ordered by precedence

@(private)
Op_Entry :: struct {
	kind: Op_Kind,
	tok:  Token,
}

// An expression the parser does not model, up to the `AND` or `OR` after it.
@(private = "file")
skip_unsupported_atom :: proc(p: ^Parser) {
	skip_to(p, proc(p: ^Parser) -> bool { return p_is_any_kw(p, "AND", "OR") })
}

@(private = "file")
reduce_op :: proc(p: ^Parser, op: Op_Entry, vals: ^[dynamic]Expr_Index, not_depth: ^int) -> bool {
	if op.kind == .Not {
		not_depth^ -= 1
		if len(vals) < 1 {
			p_fail(p, .Syntax, "missing operand for NOT in CHECK expression", op.tok)
			return false
		}
		child_idx := pop(vals)
		if child_idx != NO_EXPR {
			child := &p.exprs[child_idx]
			if child.kind == .In_List || child.kind == .Between || child.kind == .Like {
				child.negated = !child.negated
				return p_push(p, vals, child_idx)
			}
		}
		idx := p_expr(p, op.tok, Expr{kind = .Not, lhs = child_idx})
		return idx != NO_EXPR && p_push(p, vals, idx)
	}
	if len(vals) < 2 {
		p_fail(p, .Syntax, "missing operand for boolean operator in CHECK expression", op.tok)
		return false
	}
	rhs := pop(vals)
	lhs := pop(vals)
	ek: Expr_Kind = .And if op.kind == .And else .Or
	idx := p_expr(p, op.tok, Expr{kind = ek, lhs = lhs, rhs = rhs})
	return idx != NO_EXPR && p_push(p, vals, idx)
}

@(private)
parse_expr :: proc(p: ^Parser) -> Expr_Index {
	clear(&p.expr_ops)
	clear(&p.expr_vals)
	ops := &p.expr_ops
	vals := &p.expr_vals
	paren_depth := 0
	not_depth := 0
	expect_operand := true

	for p.cur.kind != .Eof && p.err.kind == .None {
		if expect_operand {
			if p.cur.kind == .LParen || p_is_kw(p, "NOT") {
				okind: Op_Kind = .LParen if p.cur.kind == .LParen else .Not
				if okind == .LParen { paren_depth += 1 } else { not_depth += 1 }
				if paren_depth + not_depth > MAX_EXPR_DEPTH {
					p_fail(p, .Depth_Limit, "CHECK expression nesting depth exceeded", p.cur)
					return NO_EXPR
				}
				if !p_push(p, ops, Op_Entry{kind = okind, tok = p_advance(p)}) {
					return NO_EXPR
				}
				continue
			}
			lhs := parse_term(p)
			if p.err.kind != .None {
				return NO_EXPR
			}
			atom := parse_predicate_rhs(p, lhs)
			if p.err.kind != .None || !p_push(p, vals, atom) {
				return NO_EXPR
			}
			expect_operand = false
			continue
		}

		if p.cur.kind == .RParen {
			if paren_depth == 0 {
				break
			}
			p_advance(p)
			paren_depth -= 1
			matched := false
			for len(ops) > 0 {
				top := pop(ops)
				if top.kind == .LParen {
					matched = true
					break
				}
				if !reduce_op(p, top, vals, &not_depth) {
					return NO_EXPR
				}
			}
			if !matched {
				p_fail(p, .Syntax, "mismatched ')' in CHECK expression", p.cur)
				return NO_EXPR
			}
			skip_pg_cast(p)
			if len(vals) > 0 {
				pred := parse_predicate_rhs(p, pop(vals))
				if p.err.kind != .None || !p_push(p, vals, pred) {
					return NO_EXPR
				}
			}
			continue
		}

		if p_is_any_kw(p, "AND", "OR") {
			tok := p_advance(p)
			okind: Op_Kind = .And if token_is_kw(p.src, tok, "AND") else .Or
			for len(ops) > 0 && ops[len(ops) - 1].kind != .LParen && ops[len(ops) - 1].kind >= okind {
				if !reduce_op(p, pop(ops), vals, &not_depth) {
					return NO_EXPR
				}
			}
			if !p_push(p, ops, Op_Entry{kind = okind, tok = tok}) {
				return NO_EXPR
			}
			expect_operand = true
			continue
		}

		// An operand followed by what the parser does not model, as `x COLLATE "C" = 'a'`, is one unsupported atom.
		if len(vals) == 0 || p.cur.kind == .Semi {
			p_fail(p, .Syntax, "unexpected token in CHECK expression", p.cur)
			return NO_EXPR
		}
		tok := p.cur
		skip_unsupported_atom(p)
		vals[len(vals) - 1] = p_unsupported(p, tok)
		if vals[len(vals) - 1] == NO_EXPR {
			return NO_EXPR
		}
	}

	if p.err.kind != .None {
		return NO_EXPR
	}
	if expect_operand {
		p_fail(p, .Syntax, "unexpected end of CHECK expression", p.cur)
		return NO_EXPR
	}
	if paren_depth > 0 {
		p_fail(p, .Syntax, "unclosed '(' in CHECK expression", p.cur)
		return NO_EXPR
	}
	for len(ops) > 0 {
		if !reduce_op(p, pop(ops), vals, &not_depth) {
			return NO_EXPR
		}
	}
	if len(vals) != 1 {
		p_fail(p, .Syntax, "malformed CHECK expression", p.cur)
		return NO_EXPR
	}
	return vals[0]
}

@(private = "file")
parse_predicate_rhs :: proc(p: ^Parser, lhs: Expr_Index) -> Expr_Index {
	if is_arith_op(p.cur.kind) {
		tok := p.cur
		skip_unsupported_atom(p)
		return p_unsupported(p, tok)
	}

	if p_is_kw(p, "IS") {
		tok := p_advance(p)
		neg := p_eat_kw(p, "NOT")
		if p_eat_kw(p, "NULL") {
			return p_expr(p, tok, Expr{kind = .Is_Null, lhs = lhs, negated = neg})
		}
		if p_is_any_kw(p, "TRUE", "FALSE") {
			bval := p_is_kw(p, "TRUE")
			p_advance(p)
			return p_expr(p, tok, Expr{kind = .Is_Bool, lhs = lhs, negated = neg, lit = {kind = .Bool, bool_val = bval}})
		}
		// `IS DISTINCT FROM`, `IS UNKNOWN` and the like are not modelled.
		skip_unsupported_atom(p)
		return p_unsupported(p, tok)
	}

	neg := false
	start_tok := p.cur
	if p_is_kw(p, "NOT") && p_peek_any_kw(p, "BETWEEN", "IN", "LIKE", "ILIKE") {
		neg = true
		p_advance(p)
	}

	if p_eat_kw(p, "BETWEEN") {
		lo := parse_term(p)
		if p.err.kind != .None {
			return NO_EXPR
		}
		if is_arith_op(p.cur.kind) {
			skip_unsupported_atom(p)
			if p_eat_kw(p, "AND") {
				skip_unsupported_atom(p)
			}
			return p_unsupported(p, start_tok)
		}
		if !p_eat_kw(p, "AND") {
			p_fail(p, .Syntax, "expected AND in BETWEEN expression", p.cur)
			return NO_EXPR
		}
		hi := parse_term(p)
		if p.err.kind != .None {
			return NO_EXPR
		}
		return p_expr(p, start_tok, Expr{kind = .Between, lhs = lhs, rhs = lo, hi = hi, negated = neg})
	}

	if p_eat_kw(p, "IN") {
		if !p_expect(p, .LParen, "expected '(' after IN") {
			return NO_EXPR
		}
		lits, null_listed, all_literal := parse_literal_list(p, .RParen)
		if !p_expect(p, .RParen, "expected ')' after IN list") {
			return NO_EXPR
		}
		if !all_literal {
			return p_unsupported(p, start_tok)
		}
		return p_expr(p, start_tok, Expr{kind = .In_List, lhs = lhs, literals = lits, negated = neg, null_listed = null_listed})
	}

	if p_eat_kw(p, "LIKE") {
		pat, pok := p_read_string(p)
		if !pok {
			skip_unsupported_atom(p)
			return p_unsupported(p, start_tok)
		}
		skip_pg_cast(p)
		// PostgreSQL and MySQL escape with a backslash unless `ESCAPE` names another character or, as `''`, none.
		esc := u8('\\')
		if p_eat_kw(p, "ESCAPE") {
			esc_tok := p.cur
			es, eok := p_read_string(p)
			if !eok || len(es) > 1 {
				p_fail(p, .Syntax, "expected single-ASCII-byte string literal after ESCAPE", esc_tok)
				return NO_EXPR
			}
			skip_pg_cast(p)
			esc = es[0] if len(es) == 1 else 0
		}
		return p_expr(p, start_tok, Expr{kind = .Like, lhs = lhs, pattern = pat, escape = esc, negated = neg})
	}

	if p_eat_kw(p, "ILIKE") {
		skip_unsupported_atom(p)
		return p_unsupported(p, start_tok)
	}

	if cmp, is_cmp := token_to_cmp(p.cur.kind); is_cmp {
		tok := p_advance(p)
		if p_is_any_kw(p, "ANY", "SOME", "ALL") && p_peek(p).kind == .LParen {
			return parse_quantified(p, lhs, cmp, tok)
		}
		rhs := parse_term(p)
		if p.err.kind != .None {
			return NO_EXPR
		}
		if is_arith_op(p.cur.kind) {
			skip_unsupported_atom(p)
			return p_unsupported(p, tok)
		}
		return p_expr(p, tok, Expr{kind = .Compare, cmp = cmp, lhs = lhs, rhs = rhs})
	}

	return lhs
}

// The literals of a list up to `close` but its NULLs, whether it held a NULL, and whether every item was a literal.
@(private = "file")
parse_literal_list :: proc(p: ^Parser, close: Token_Kind) -> (lits: []Literal, null_listed, all_literal: bool) {
	list := make([dynamic]Literal, p.a)
	all_literal = true
	for p.cur.kind != close && p.cur.kind != .Eof && p.err.kind == .None {
		valid := false
		if l, lok := try_parse_literal(p); lok {
			skip_pg_cast(p)
			if p.cur.kind == .Comma || p.cur.kind == close {
				valid = true
				if l.kind == .Null {
					null_listed = true
				} else if !p_push(p, &list, l) {
					return nil, false, false
				}
			}
		}
		if !valid {
			all_literal = false
			if close == .RBracket {
				skip_to(p, proc(p: ^Parser) -> bool { return p.cur.kind == .Comma || p.cur.kind == .RBracket })
			} else {
				skip_to(p, proc(p: ^Parser) -> bool { return p.cur.kind == .Comma })
			}
		}
		if p.cur.kind != .Comma {
			break
		}
		p_advance(p)
	}
	return list[:], null_listed, all_literal
}

// `x = ANY (ARRAY[...])` and `x <> ALL (ARRAY[...])`, which `pg_dump` writes for `IN` and `NOT IN`, as those lists.
// pg_dump wraps a cast array in one more pair of parentheses: `= ANY ((ARRAY[...])::text[])`.
@(private = "file")
parse_quantified :: proc(p: ^Parser, lhs: Expr_Index, cmp: Cmp_Op, tok: Token) -> Expr_Index {
	all := p_is_kw(p, "ALL")
	p_advance(p)
	p_advance(p)
	wrapped := p.cur.kind == .LParen
	if wrapped {
		p_advance(p)
	}
	listed := (cmp == .Eq && !all) || (cmp == .Neq && all)
	if !listed || !p_is_kw(p, "ARRAY") || p_peek(p).kind != .LBracket {
		skip_open_parens(p, 2 if wrapped else 1)
		skip_pg_cast(p)
		return p_unsupported(p, tok)
	}
	p_advance(p)
	p_advance(p)
	lits, null_listed, all_literal := parse_literal_list(p, .RBracket)
	if !p_expect(p, .RBracket, "expected ']' closing ARRAY") {
		return NO_EXPR
	}
	skip_pg_cast(p)
	if wrapped {
		if p.cur.kind != .RParen && p.cur.kind != .Eof && p.cur.kind != .Semi {
			skip_open_parens(p, 2)
			skip_pg_cast(p)
			return p_unsupported(p, tok)
		}
		if !p_expect(p, .RParen, "expected ')' closing ARRAY") {
			return NO_EXPR
		}
		skip_pg_cast(p)
	}
	if p.cur.kind != .RParen && p.cur.kind != .Eof && p.cur.kind != .Semi {
		skip_open_parens(p, 1)
		skip_pg_cast(p)
		return p_unsupported(p, tok)
	}
	if !p_expect(p, .RParen, "expected ')' after ANY or ALL") {
		return NO_EXPR
	}
	if !all_literal {
		return p_unsupported(p, tok)
	}
	return p_expr(p, tok, Expr{kind = .In_List, lhs = lhs, literals = lits, negated = all, null_listed = null_listed})
}

@(private = "file")
token_to_cmp :: proc "contextless" (k: Token_Kind) -> (Cmp_Op, bool) {
	#partial switch k {
	case .Eq:  return .Eq, true
	case .Neq: return .Neq, true
	case .Lt:  return .Lt, true
	case .Lte: return .Lte, true
	case .Gt:  return .Gt, true
	case .Gte: return .Gte, true
	}
	return .Eq, false
}

@(private = "file")
parse_term :: proc(p: ^Parser) -> Expr_Index {
	tok := p.cur
	if p_eat_kw(p, "CASE") {
		prev_dot := false
		for depth := 1; p.cur.kind != .Eof && depth > 0 && p.err.kind == .None; {
			if !prev_dot {
				if p_is_kw(p, "CASE") { depth += 1 } else if p_is_kw(p, "END") { depth -= 1 }
			}
			prev_dot = p.cur.kind == .Dot
			p_advance(p)
		}
		skip_pg_cast(p)
		return p_unsupported(p, tok)
	}
	if lit, lok := try_parse_literal(p); lok {
		skip_pg_cast(p)
		return p_expr(p, tok, Expr{kind = .Literal, lit = lit})
	}

	if tok.kind == .Ident || tok.kind == .Quoted_Ident {
		first_raw := token_raw(p.src, tok)
		is_unquoted := tok.kind == .Ident
		qual, name, nok := p_read_qualified_name(p)
		if !nok {
			return NO_EXPR
		}

		if p.cur.kind == .LParen {
			if qual == "" && is_unquoted && (ascii_eq_upper(first_raw, "LENGTH") || ascii_eq_upper(first_raw, "CHAR_LENGTH") || ascii_eq_upper(first_raw, "CHARACTER_LENGTH")) {
				p_advance(p)
				// Unwrap `length((col)::text)` and `length(col::text)` as `pg_dump` writes them.
				arg_depth := 0
				for p.cur.kind == .LParen {
					p_advance(p)
					arg_depth += 1
				}
				arg_qual, arg_col, aok := p_read_qualified_name(p)
				for aok && arg_depth > 0 {
					skip_pg_cast(p)
					if p.cur.kind != .RParen {
						aok = false
						break
					}
					p_advance(p)
					arg_depth -= 1
				}
				if aok {
					skip_pg_cast(p)
				}
				if aok && p.cur.kind == .RParen {
					p_advance(p)
					skip_pg_cast(p)
					return p_expr(p, tok, Expr{kind = .Length_Call, ident = arg_col, table_qual = arg_qual})
				}
				skip_open_parens(p, 1 + arg_depth)
			} else {
				skip_balanced_parens(p)
			}
			skip_pg_cast(p)
			return p_unsupported(p, tok)
		}

		skip_pg_cast(p)
		return p_expr(p, tok, Expr{kind = .Ident, ident = name, table_qual = qual})
	}

	#partial switch tok.kind {
	case .RParen, .Comma, .Semi, .Eof:
		p_fail(p, .Syntax, "expected column, literal, or expression in CHECK", tok)
		return NO_EXPR
	}
	skip_unsupported_atom(p)
	return p_unsupported(p, tok)
}
