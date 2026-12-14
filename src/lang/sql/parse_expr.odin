package sql

import "core:strconv"
import "stury:lib/query"

// Precedence-climbing expression parser: OR, AND, NOT, IS, comparisons/IN/BETWEEN/LIKE,
// concat, additive, multiplicative, unary, postfix ::CAST, and primary atoms.

@(private = "file")
starts_subquery :: proc(p: ^Parser) -> bool {
	if p_is_kw(p, "SELECT") || p_is_kw(p, "WITH") {
		return true
	}
	if !(p_is_kw(p, "PIVOT") || p_is_kw(p, "UNPIVOT") || p_is_kw(p, "DESCRIBE") || p_is_kw(p, "SUMMARIZE")) {
		return false
	}
	pk := p_peek(p)
	#partial switch pk.kind {
	case .Quoted_Ident, .LParen, .Tilde, .Embed_Raw:
		return true
	case .Ident:
		raw := token_raw(p.src, pk)
		return !(ascii_eq_fold(raw, "AND") || ascii_eq_fold(raw, "OR") || ascii_eq_fold(raw, "IS") ||
			ascii_eq_fold(raw, "IN") || ascii_eq_fold(raw, "NOT") || ascii_eq_fold(raw, "BETWEEN") ||
			ascii_eq_fold(raw, "LIKE") || ascii_eq_fold(raw, "ILIKE"))
	}
	return false
}

@(private)
parse_expr :: proc(p: ^Parser) -> ^Expr {
	if !p_enter(p) {
		return nil
	}
	defer p_leave(p)
	return parse_or(p)
}

@(private = "file")
parse_or :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_and(p)
	added := 0
	defer p.depth -= added
	for p.err.kind == .None && p_is_kw(p, "OR") {
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		added += 1
		rhs := parse_and(p)
		if p.err.kind != .None {
			return nil
		}
		lhs = p_new_expr(p, {kind = .Binary, offset = int(tok.lo), binary_op = .Or, a = lhs, b = rhs})
	}
	return lhs
}

@(private = "file")
parse_and :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_not(p)
	added := 0
	defer p.depth -= added
	for p.err.kind == .None && p_is_kw(p, "AND") {
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		added += 1
		rhs := parse_not(p)
		if p.err.kind != .None {
			return nil
		}
		lhs = p_new_expr(p, {kind = .Binary, offset = int(tok.lo), binary_op = .And, a = lhs, b = rhs})
	}
	return lhs
}

@(private = "file")
parse_not :: proc(p: ^Parser) -> ^Expr {
	if p_is_kw(p, "NOT") {
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		defer p_leave(p)
		operand := parse_not(p)
		if p.err.kind != .None {
			return nil
		}
		return p_new_expr(p, {kind = .Unary, offset = int(tok.lo), unary_op = .Not, a = operand})
	}
	return parse_is_test(p)
}

// `IS [NOT] NULL / TRUE / FALSE` binds looser than `=`, `IN`, `BETWEEN`, `LIKE` per ISO SQL
// (so `a = 1 IS NULL` parses as `(a = 1) IS NULL`).
@(private = "file")
parse_is_test :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_comparison(p)
	added := 0
	defer p.depth -= added
	for p.err.kind == .None && p_is_kw(p, "IS") {
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		added += 1
		neg := p_eat_kw(p, "NOT")
		if p_eat_kw(p, "NULL") {
			lhs = p_new_expr(p, {kind = .Is_Null, offset = int(tok.lo), a = lhs, negated = neg})
			continue
		}
		if p_eat_kw(p, "TRUE") {
			lhs = p_new_expr(p, {kind = .Is_Bool, offset = int(tok.lo), a = lhs, negated = neg, bool_target = true})
			continue
		}
		if p_eat_kw(p, "FALSE") {
			lhs = p_new_expr(p, {kind = .Is_Bool, offset = int(tok.lo), a = lhs, negated = neg, bool_target = false})
			continue
		}
		p_fail(p, .Syntax, "expected NULL, TRUE, or FALSE after IS", p.cur)
		return nil
	}
	return lhs
}

@(private = "file")
parse_comparison :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_concat(p)
	if p.err.kind != .None {
		return nil
	}

	// [NOT] IN / BETWEEN / LIKE / ILIKE
	neg := false
	op_tok := p.cur
	if p_is_kw(p, "NOT") {
		pk := p_peek(p)
		if token_is_kw(p.src, pk, "IN") || token_is_kw(p.src, pk, "BETWEEN") ||
		   token_is_kw(p.src, pk, "LIKE") || token_is_kw(p.src, pk, "ILIKE") {
			neg = true
			p_advance(p)
		}
	}

	if p_eat_kw(p, "IN") {
		if !p_expect(p, .LParen, "expected '(' after IN") {
			return nil
		}
		if starts_subquery(p) {
			sub := parse_query(p)
			if p.err.kind != .None {
				return nil
			}
			if !p_expect(p, .RParen, "expected ')' to close IN subquery") {
				return nil
			}
			return p_new_expr(p, {kind = .In_Subquery, offset = int(op_tok.lo), a = lhs, subquery = sub, negated = neg})
		}
		list := make([dynamic]^Expr, 0, 4, p.alloc)
		if p.cur.kind != .RParen {
			for p.err.kind == .None {
				elem := parse_expr(p)
				if p.err.kind != .None {
					return nil
				}
				if _, aerr := append(&list, elem); aerr != nil {
					p_fail(p, .Memory, "out of memory", p.cur)
					return nil
				}
				if p.cur.kind == .Comma {
					p_advance(p)
					continue
				}
				break
			}
		}
		if !p_expect(p, .RParen, "expected ')' to close IN list") {
			return nil
		}
		return p_new_expr(p, {kind = .In_List, offset = int(op_tok.lo), a = lhs, list = list[:], negated = neg})
	}

	if p_eat_kw(p, "BETWEEN") {
		lo := parse_concat(p)
		if p.err.kind != .None {
			return nil
		}
		if !p_eat_kw(p, "AND") {
			p_fail(p, .Syntax, "expected AND in BETWEEN expression", p.cur)
			return nil
		}
		hi := parse_concat(p)
		if p.err.kind != .None {
			return nil
		}
		return p_new_expr(p, {kind = .Between, offset = int(op_tok.lo), a = lhs, b = lo, c = hi, negated = neg})
	}

	if p_is_kw(p, "LIKE") || p_is_kw(p, "ILIKE") {
		ci := p_is_kw(p, "ILIKE")
		p_advance(p)
		pat := parse_concat(p)
		if p.err.kind != .None {
			return nil
		}
		esc := u8('\\')
		if p_eat_kw(p, "ESCAPE") {
			etok := p.cur
			if etok.kind != .String {
				p_fail(p, .Syntax, "expected string literal after ESCAPE", etok)
				return nil
			}
			p_advance(p)
			es, err := decode_quoted_owned(p.src, etok, p.alloc)
			if err != nil {
				p_fail(p, .Memory, "out of memory", etok)
				return nil
			}
			if len(es) > 1 {
				p_fail(p, .Syntax, "ESCAPE expects a single character or empty string", etok)
				return nil
			}
			esc = es[0] if len(es) == 1 else 0
		}
		return p_new_expr(p, {
			kind             = .Like,
			offset           = int(op_tok.lo),
			a                = lhs,
			b                = pat,
			negated          = neg,
			case_insensitive = ci,
			escape           = esc,
		})
	}

	// Standard binary comparisons `=`, `!=`/`<>`, `<`, `<=`, `>`, `>=`
	cmp_op: Binary_Op
	is_cmp := true
	#partial switch p.cur.kind {
	case .Eq: cmp_op = .Eq
	case .Ne: cmp_op = .Ne
	case .Lt: cmp_op = .Lt
	case .Le: cmp_op = .Le
	case .Gt: cmp_op = .Gt
	case .Ge: cmp_op = .Ge
	case:     is_cmp = false
	}
	if is_cmp {
		tok := p_advance(p)
		rhs := parse_concat(p)
		if p.err.kind != .None {
			return nil
		}
		return p_new_expr(p, {kind = .Binary, offset = int(tok.lo), binary_op = cmp_op, a = lhs, b = rhs})
	}

	return lhs
}

@(private)
parse_concat :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_additive(p)
	added := 0
	defer p.depth -= added
	for p.err.kind == .None && p.cur.kind == .Concat {
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		added += 1
		rhs := parse_additive(p)
		if p.err.kind != .None {
			return nil
		}
		lhs = p_new_expr(p, {kind = .Binary, offset = int(tok.lo), binary_op = .Concat, a = lhs, b = rhs})
	}
	return lhs
}

@(private = "file")
parse_additive :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_multiplicative(p)
	added := 0
	defer p.depth -= added
	for p.err.kind == .None && (p.cur.kind == .Plus || p.cur.kind == .Minus) {
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		added += 1
		op: Binary_Op = .Add if tok.kind == .Plus else .Sub
		rhs := parse_multiplicative(p)
		if p.err.kind != .None {
			return nil
		}
		lhs = p_new_expr(p, {kind = .Binary, offset = int(tok.lo), binary_op = op, a = lhs, b = rhs})
	}
	return lhs
}

@(private = "file")
parse_multiplicative :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_unary(p)
	added := 0
	defer p.depth -= added
	for p.err.kind == .None && (p.cur.kind == .Star || p.cur.kind == .Slash || p.cur.kind == .Percent) {
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		added += 1
		op: Binary_Op = .Mul if tok.kind == .Star else (.Div if tok.kind == .Slash else .Mod)
		rhs := parse_unary(p)
		if p.err.kind != .None {
			return nil
		}
		lhs = p_new_expr(p, {kind = .Binary, offset = int(tok.lo), binary_op = op, a = lhs, b = rhs})
	}
	return lhs
}

@(private = "file")
parse_unary :: proc(p: ^Parser) -> ^Expr {
	if p.cur.kind == .Minus || p.cur.kind == .Plus {
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		defer p_leave(p)
		op: Unary_Op = .Neg if tok.kind == .Minus else .Pos
		rhs := parse_unary(p)
		if p.err.kind != .None {
			return nil
		}
		// Fold unary sign into numeric literal constants so `WHERE x > -5` exposes a constant literal for hints,
		// and `-9223372036854775808` folds to exact `min(i64)`.
		if rhs != nil && rhs.kind == .Literal {
			if op == .Pos && (rhs.literal.kind == .Int || rhs.literal.kind == .Double || rhs.lit_num_raw != "") {
				return rhs
			}
			if op == .Neg {
				if rhs.lit_num_raw != "" {
					if rhs.lit_num_raw == "9223372036854775808" {
						rhs.literal = query.int_value(min(i64))
						rhs.lit_num_raw = ""
						return rhs
					}
					if rhs.lit_num_raw[0] == '-' {
						rhs.lit_num_raw = rhs.lit_num_raw[1:]
						return rhs
					}
					neg_buf, nerr := make([]u8, 1 + len(rhs.lit_num_raw), p.alloc)
					if nerr != nil {
						p_fail(p, .Memory, "out of memory", tok)
						return nil
					}
					neg_buf[0] = '-'
					copy(neg_buf[1:], rhs.lit_num_raw)
					rhs.lit_num_raw = string(neg_buf)
					return rhs
				}
				if rhs.literal.kind == .Int && rhs.literal.i != min(i64) {
					rhs.literal.i = -rhs.literal.i
					return rhs
				}
				if rhs.literal.kind == .Double {
					rhs.literal.f = -rhs.literal.f
					return rhs
				}
			}
		}
		return p_new_expr(p, {kind = .Unary, offset = int(tok.lo), unary_op = op, a = rhs})
	}
	return parse_postfix(p)
}

@(private = "file")
parse_postfix :: proc(p: ^Parser) -> ^Expr {
	lhs := parse_primary(p)
	added := 0
	defer p.depth -= added
	for p.err.kind == .None && p.cur.kind == .Cast {
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		added += 1
		ct, ok := parse_cast_type(p)
		if !ok {
			return nil
		}
		lhs = p_new_expr(p, {kind = .Cast, offset = int(tok.lo), a = lhs, cast_type = ct})
	}
	return lhs
}

@(private)
parse_cast_type :: proc(p: ^Parser) -> (Cast_Type, bool) {
	tok := p.cur
	if tok.kind != .Ident {
		p_fail(p, .Syntax, "expected type name (INT, FLOAT, TEXT, BOOL, DATE, TIME, TIMESTAMP)", tok)
		return .Int, false
	}
	raw := token_raw(p.src, tok)
	p_advance(p)
	switch {
	case ascii_eq_fold(raw, "INT"), ascii_eq_fold(raw, "INTEGER"), ascii_eq_fold(raw, "BIGINT"), ascii_eq_fold(raw, "SMALLINT"):
		return .Int, true
	case ascii_eq_fold(raw, "FLOAT"), ascii_eq_fold(raw, "DOUBLE"), ascii_eq_fold(raw, "REAL"), ascii_eq_fold(raw, "NUMERIC"), ascii_eq_fold(raw, "DECIMAL"):
		return .Float, true
	case ascii_eq_fold(raw, "TEXT"), ascii_eq_fold(raw, "VARCHAR"), ascii_eq_fold(raw, "CHAR"), ascii_eq_fold(raw, "STRING"):
		// Skip optional VARCHAR(N) length specifier.
		if p.cur.kind == .LParen {
			p_advance(p)
			if p.cur.kind == .Int {
				p_advance(p)
			}
			_ = p_expect(p, .RParen, "expected ')' after type length")
		}
		return .Text, p.err.kind == .None
	case ascii_eq_fold(raw, "BOOL"), ascii_eq_fold(raw, "BOOLEAN"):
		return .Bool, true
	case ascii_eq_fold(raw, "DATE"):
		return .Date, true
	case ascii_eq_fold(raw, "TIME"):
		return .Time, true
	case ascii_eq_fold(raw, "TIMESTAMPTZ"):
		return .Timestamp_Tz, true
	case ascii_eq_fold(raw, "TIMESTAMP"), ascii_eq_fold(raw, "DATETIME"):
		// Handle optional `WITH TIME ZONE` / `WITHOUT TIME ZONE`.
		if p.cur.kind == .Ident {
			next_raw := token_raw(p.src, p.cur)
			if ascii_eq_fold(next_raw, "WITH") || ascii_eq_fold(next_raw, "WITHOUT") {
				with_tz := ascii_eq_fold(next_raw, "WITH")
				p_advance(p)
				if p.cur.kind == .Ident && ascii_eq_fold(token_raw(p.src, p.cur), "TIME") {
					p_advance(p)
					if p.cur.kind == .Ident && ascii_eq_fold(token_raw(p.src, p.cur), "ZONE") {
						p_advance(p)
						return .Timestamp_Tz if with_tz else .Timestamp, true
					}
				}
				p_fail(p, .Syntax, "expected TIME ZONE after WITH/WITHOUT", p.cur)
				return .Timestamp, false
			}
		}
		return .Timestamp, true
	}
	p_fail(p, .Syntax, "unsupported CAST target type (supported: INT, FLOAT, TEXT, BOOL, DATE, TIME, TIMESTAMP)", tok)
	return .Int, false
}

@(private = "file")
parse_primary :: proc(p: ^Parser) -> ^Expr {
	tok := p.cur
	if tok.kind == .Tilde || tok.kind == .Embed_Raw {
		return parse_expr_embed(p, .Scalar, .Embed)
	}
	if tok.kind == .LParen {
		p_advance(p)
		if starts_subquery(p) {
			sub := parse_query(p)
			if p.err.kind != .None {
				return nil
			}
			if !p_expect(p, .RParen, "expected ')' after scalar subquery") {
				return nil
			}
			return p_new_expr(p, {kind = .Subquery, offset = int(tok.lo), subquery = sub})
		}
		inner := parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
		if !p_expect(p, .RParen, "expected ')'") {
			return nil
		}
		return inner
	}

	if tok.kind == .String {
		p_advance(p)
		s, err := decode_quoted_owned(p.src, tok, p.alloc)
		if err != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return nil
		}
		return p_new_expr(p, {kind = .Literal, offset = int(tok.lo), literal = query.text_borrowed(s)})
	}

	if tok.kind == .Int {
		p_advance(p)
		raw := token_raw(p.src, tok)
		trimmed := raw
		for len(trimmed) > 1 && trimmed[0] == '0' {
			trimmed = trimmed[1:]
		}
		if iv, ok := strconv.parse_i64_of_base(trimmed, 10); ok {
			return p_new_expr(p, {kind = .Literal, offset = int(tok.lo), literal = query.int_value(iv)})
		}
		// Keep exact decimal spelling for wide integers past `max(i64)` (and `9223372036854775808` before unary `-`).
		cloned, cerr := clone_str(trimmed, p.alloc)
		if cerr != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return nil
		}
		return p_new_expr(p, {kind = .Literal, offset = int(tok.lo), lit_num_raw = cloned})
	}

	if tok.kind == .Float {
		p_advance(p)
		fv, ok := strconv.parse_f64(token_raw(p.src, tok))
		if !ok {
			p_fail(p, .Syntax, "invalid floating-point literal", tok)
			return nil
		}
		return p_new_expr(p, {kind = .Literal, offset = int(tok.lo), literal = query.double_value(fv)})
	}

	if tok.kind == .Ident {
		raw := token_raw(p.src, tok)
		if ascii_eq_fold(raw, "NULL") {
			p_advance(p)
			return p_new_expr(p, {kind = .Literal, offset = int(tok.lo), literal = query.NULL})
		}
		if ascii_eq_fold(raw, "TRUE") {
			p_advance(p)
			return p_new_expr(p, {kind = .Literal, offset = int(tok.lo), literal = query.TRUE})
		}
		if ascii_eq_fold(raw, "FALSE") {
			p_advance(p)
			return p_new_expr(p, {kind = .Literal, offset = int(tok.lo), literal = query.FALSE})
		}
		if ascii_eq_fold(raw, "CASE") {
			return parse_case(p)
		}
		if (ascii_eq_fold(raw, "CAST") || ascii_eq_fold(raw, "TRY_CAST")) && p_peek(p).kind == .LParen {
			return parse_cast_expr(p, ascii_eq_fold(raw, "TRY_CAST"))
		}
		if ascii_eq_fold(raw, "EXTRACT") && p_peek(p).kind == .LParen {
			return parse_extract_expr(p)
		}
		if (ascii_eq_fold(raw, "ARRAY") || ascii_eq_fold(raw, "EXISTS")) && p_peek(p).kind == .LParen {
			is_arr := ascii_eq_fold(raw, "ARRAY")
			p_advance(p) // ARRAY / EXISTS
			p_advance(p) // '('
			if p.cur.kind == .Tilde || p.cur.kind == .Embed_Raw {
				em := parse_expr_embed(p, .Stream, .Array_Embed if is_arr else .Exists_Embed)
				if p.err.kind != .None {
					return nil
				}
				if !p_expect(p, .RParen, "expected ')' after embedded call") {
					return nil
				}
				em.offset = int(tok.lo)
				return em
			}
			if !is_arr && (starts_subquery(p) || p_is_kw(p, "DESCRIBE") || p_is_kw(p, "SUMMARIZE")) {
				sub := parse_query(p)
				if p.err.kind != .None {
					return nil
				}
				if !p_expect(p, .RParen, "expected ')' after EXISTS subquery") {
					return nil
				}
				return p_new_expr(p, {kind = .Exists_Subquery, offset = int(tok.lo), subquery = sub})
			}
			p_fail(p, .Syntax, "ARRAY(...) expects ~<lang>(...); EXISTS(...) expects a subquery or ~<lang>(...)", p.cur)
			return nil
		}
		if p_peek(p).kind == .LParen {
			return parse_call(p)
		}
		if len(raw) > 1 && raw[0] == '$' {
			p_advance(p)
			pname, perr := clone_str(raw[1:], p.alloc)
			if perr != nil {
				p_fail(p, .Memory, "out of memory", tok)
				return nil
			}
			return p_new_expr(p, {kind = .Param, offset = int(tok.lo), param_name = pname})
		}
		if is_clause_kw(raw) || ascii_eq_fold(raw, "SELECT") || ascii_eq_fold(raw, "NOT") || ascii_eq_fold(raw, "BY") {
			p_fail(p, .Syntax, "unexpected keyword in expression", tok)
			return nil
		}
		return parse_path_expr(p)
	}
	if tok.kind == .Quoted_Ident {
		return parse_path_expr(p)
	}

	p_fail(p, .Syntax, "expected expression", tok)
	return nil
}
