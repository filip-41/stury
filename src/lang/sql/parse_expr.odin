package sql

import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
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
parse_left_binop :: proc(p: ^Parser, next: proc(p: ^Parser) -> ^Expr, match: proc(p: ^Parser) -> (Binary_Op, bool)) -> ^Expr {
	lhs := next(p)
	added := 0
	defer p.depth -= added
	for p.err.kind == .None {
		op, ok := match(p)
		if !ok {
			break
		}
		tok := p_advance(p)
		if !p_enter(p) {
			return nil
		}
		added += 1
		rhs := next(p)
		if p.err.kind != .None {
			return nil
		}
		lhs = p_new_expr(p, {kind = .Binary, offset = int(tok.lo), binary_op = op, a = lhs, b = rhs})
	}
	return lhs
}

@(private = "file")
parse_or :: proc(p: ^Parser) -> ^Expr {
	match :: proc(p: ^Parser) -> (Binary_Op, bool) { return .Or, p_is_kw(p, "OR") }
	return parse_left_binop(p, parse_and, match)
}

@(private = "file")
parse_and :: proc(p: ^Parser) -> ^Expr {
	match :: proc(p: ^Parser) -> (Binary_Op, bool) { return .And, p_is_kw(p, "AND") }
	return parse_left_binop(p, parse_not, match)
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
	match :: proc(p: ^Parser) -> (Binary_Op, bool) { return .Concat, p.cur.kind == .Concat }
	return parse_left_binop(p, parse_additive, match)
}

@(private = "file")
parse_additive :: proc(p: ^Parser) -> ^Expr {
	match :: proc(p: ^Parser) -> (Binary_Op, bool) {
		if p.cur.kind == .Plus { return .Add, true }
		if p.cur.kind == .Minus { return .Sub, true }
		return .Add, false
	}
	return parse_left_binop(p, parse_multiplicative, match)
}

@(private = "file")
parse_multiplicative :: proc(p: ^Parser) -> ^Expr {
	match :: proc(p: ^Parser) -> (Binary_Op, bool) {
		if p.cur.kind == .Star { return .Mul, true }
		if p.cur.kind == .Slash { return .Div, true }
		if p.cur.kind == .Percent { return .Mod, true }
		return .Mul, false
	}
	return parse_left_binop(p, parse_unary, match)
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
		// Fold unary sign into numeric/interval literal constants so `WHERE x > -5` exposes a constant literal for hints,
		// and `-9223372036854775808` folds to exact `min(i64)`.
		if rhs != nil && rhs.kind == .Interval {
			if op == .Pos { return rhs }
			if rhs.interval.amount == min(i64) {
				p_fail(p, .Syntax, "INTERVAL amount overflows i64", tok)
				return nil
			}
			rhs.interval.amount = -rhs.interval.amount
			return rhs
		}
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
		ct, scale, has_scale, ok := parse_cast_type(p)
		if !ok {
			return nil
		}
		lhs = p_new_expr(p, {kind = .Cast, offset = int(tok.lo), a = lhs, cast_type = ct, cast_scale = scale, cast_has_scale = has_scale})
	}
	return lhs
}

@(private)
parse_cast_type :: proc(p: ^Parser) -> (ct: Cast_Type, scale: i8, has_scale: bool, ok: bool) {
	tok := p.cur
	if tok.kind != .Ident {
		p_fail(p, .Syntax, "expected type name (INT, FLOAT, TEXT, BOOL, DATE, TIME, TIMESTAMP)", tok)
		return .Int, 0, false, false
	}
	raw := token_raw(p.src, tok)
	p_advance(p)
	switch {
	case ascii_eq_fold(raw, "INT"), ascii_eq_fold(raw, "INTEGER"), ascii_eq_fold(raw, "BIGINT"), ascii_eq_fold(raw, "SMALLINT"):
		return .Int, 0, false, true
	case ascii_eq_fold(raw, "FLOAT"), ascii_eq_fold(raw, "DOUBLE"), ascii_eq_fold(raw, "REAL"):
		return .Float, 0, false, true
	case ascii_eq_fold(raw, "NUMERIC"), ascii_eq_fold(raw, "DECIMAL"):
		if p.cur.kind == .LParen {
			p_advance(p)
			if p.cur.kind != .Int {
				p_fail(p, .Syntax, "expected precision integer in DECIMAL/NUMERIC(p[, s])", p.cur)
				return .Float, 0, false, false
			}
			prec, pok := strconv.parse_i64_of_base(token_raw(p.src, p.cur), 10)
			if !pok || prec < 1 || prec > 38 {
				p_fail(p, .Syntax, "DECIMAL/NUMERIC precision must be between 1 and 38", p.cur)
				return .Float, 0, false, false
			}
			p_advance(p)
			sc := i64(0)
			if p.cur.kind == .Comma {
				p_advance(p)
				if p.cur.kind != .Int {
					p_fail(p, .Syntax, "expected scale integer in DECIMAL/NUMERIC(p, s)", p.cur)
					return .Float, 0, false, false
				}
				sok: bool
				sc, sok = strconv.parse_i64_of_base(token_raw(p.src, p.cur), 10)
				if !sok || sc < 0 || sc > prec || sc > 18 {
					p_fail(p, .Syntax, "DECIMAL/NUMERIC scale must be between 0 and min(precision, 18)", p.cur)
					return .Float, 0, false, false
				}
				p_advance(p)
			}
			if !p_expect(p, .RParen, "expected ')' after DECIMAL/NUMERIC parameters") {
				return .Float, 0, false, false
			}
			return .Float, i8(sc), true, true
		}
		return .Float, 0, false, true
	case ascii_eq_fold(raw, "TEXT"), ascii_eq_fold(raw, "VARCHAR"), ascii_eq_fold(raw, "CHAR"), ascii_eq_fold(raw, "STRING"):
		// Skip optional VARCHAR(N) length specifier.
		if p.cur.kind == .LParen {
			p_advance(p)
			if p.cur.kind == .Int {
				p_advance(p)
			}
			_ = p_expect(p, .RParen, "expected ')' after type length")
		}
		return .Text, 0, false, p.err.kind == .None
	case ascii_eq_fold(raw, "BOOL"), ascii_eq_fold(raw, "BOOLEAN"):
		return .Bool, 0, false, true
	case ascii_eq_fold(raw, "DATE"):
		return .Date, 0, false, true
	case ascii_eq_fold(raw, "TIME"):
		return .Time, 0, false, true
	case ascii_eq_fold(raw, "TIMESTAMPTZ"):
		return .Timestamp_Tz, 0, false, true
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
						return .Timestamp_Tz if with_tz else .Timestamp, 0, false, true
					}
				}
				p_fail(p, .Syntax, "expected TIME ZONE after WITH/WITHOUT", p.cur)
				return .Timestamp, 0, false, false
			}
		}
		return .Timestamp, 0, false, true
	}
	p_fail(p, .Syntax, "unsupported CAST target type (supported: INT, FLOAT, TEXT, BOOL, DATE, TIME, TIMESTAMP)", tok)
	return .Int, 0, false, false
}

@(private = "file")
parse_primary :: proc(p: ^Parser) -> ^Expr {
	tok := p.cur
	if tok.kind == .Tilde || tok.kind == .Embed_Raw {
		return parse_expr_embed(p, .Embed)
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
		if ascii_eq_fold(raw, "INTERVAL") {
			pk := p_peek(p).kind
			if pk == .String || pk == .Int || pk == .Minus || pk == .Plus {
				return parse_interval_literal(p)
			}
		}
		if tlit, tok_lit := try_parse_typed_temporal_literal(p, tok, raw); tok_lit {
			return tlit
		}
		if (ascii_eq_fold(raw, "ARRAY") || ascii_eq_fold(raw, "EXISTS")) && p_peek(p).kind == .LParen {
			is_arr := ascii_eq_fold(raw, "ARRAY")
			p_advance(p) // ARRAY / EXISTS
			p_advance(p) // '('
			if p.cur.kind == .Tilde || p.cur.kind == .Embed_Raw {
				em := parse_expr_embed(p, .Array_Embed if is_arr else .Exists_Embed)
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

@(private = "file")
parse_interval_unit :: proc "contextless" (s: string) -> (unit: Interval_Unit, ok: bool) {
	switch {
	case ascii_eq_fold(s, "year"), ascii_eq_fold(s, "years"):     return .Year, true
	case ascii_eq_fold(s, "month"), ascii_eq_fold(s, "months"):   return .Month, true
	case ascii_eq_fold(s, "week"), ascii_eq_fold(s, "weeks"):     return .Week, true
	case ascii_eq_fold(s, "day"), ascii_eq_fold(s, "days"):       return .Day, true
	case ascii_eq_fold(s, "hour"), ascii_eq_fold(s, "hours"):     return .Hour, true
	case ascii_eq_fold(s, "minute"), ascii_eq_fold(s, "minutes"): return .Minute, true
	case ascii_eq_fold(s, "second"), ascii_eq_fold(s, "seconds"): return .Second, true
	}
	return .Day, false
}

@(private = "file")
parse_interval_literal :: proc(p: ^Parser) -> ^Expr {
	tok := p_advance(p) // INTERVAL
	neg := false
	amount: i64
	unit: Interval_Unit
	have_unit := false

	if p.cur.kind == .String {
		stok := p_advance(p)
		raw, err := decode_quoted_owned(p.src, stok, p.alloc)
		if err != nil {
			p_fail(p, .Memory, "out of memory", stok)
			return nil
		}
		i := 0
		for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t') { i += 1 }
		num_start := i
		if i < len(raw) && (raw[i] == '-' || raw[i] == '+') { i += 1 }
		dig_start := i
		for i < len(raw) && raw[i] >= '0' && raw[i] <= '9' { i += 1 }
		if i == dig_start {
			p_fail(p, .Syntax, "expected integer amount in INTERVAL literal", stok)
			return nil
		}
		iv, iok := strconv.parse_i64_of_base(raw[num_start:i], 10)
		if !iok {
			p_fail(p, .Syntax, "INTERVAL amount out of range", stok)
			return nil
		}
		amount = iv
		for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t') { i += 1 }
		if i < len(raw) {
			u_start := i
			for i < len(raw) && raw[i] != ' ' && raw[i] != '\t' { i += 1 }
			u_end := i
			for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t') { i += 1 }
			if i != len(raw) {
				p_fail(p, .Syntax, "unexpected trailing text in INTERVAL literal", stok)
				return nil
			}
			u, uok := parse_interval_unit(raw[u_start:u_end])
			if !uok {
				p_fail(p, .Syntax, "unsupported INTERVAL unit (supported: year, month, week, day, hour, minute, second)", stok)
				return nil
			}
			unit = u
			have_unit = true
		}
	} else {
		if p.cur.kind == .Minus {
			neg = true
			p_advance(p)
		} else if p.cur.kind == .Plus {
			p_advance(p)
		}
		if p.cur.kind != .Int {
			p_fail(p, .Syntax, "expected integer or string after INTERVAL", p.cur)
			return nil
		}
		ntok := p_advance(p)
		raw := token_raw(p.src, ntok)
		if neg && raw == "9223372036854775808" {
			amount = min(i64)
		} else {
			iv, iok := strconv.parse_i64_of_base(raw, 10)
			if !iok {
				p_fail(p, .Syntax, "INTERVAL amount out of range", ntok)
				return nil
			}
			amount = -iv if neg else iv
		}
	}

	if !have_unit {
		utok := p.cur
		if utok.kind != .Ident {
			p_fail(p, .Syntax, "expected INTERVAL unit (year, month, week, day, hour, minute, second)", utok)
			return nil
		}
		u, uok := parse_interval_unit(token_raw(p.src, utok))
		if !uok {
			p_fail(p, .Syntax, "unsupported INTERVAL unit (supported: year, month, week, day, hour, minute, second)", utok)
			return nil
		}
		p_advance(p)
		unit = u
	}

	return p_new_expr(p, {
		kind     = .Interval,
		offset   = int(tok.lo),
		interval = {amount = amount, unit = unit},
	})
}

@(private = "file")
try_parse_typed_temporal_literal :: proc(p: ^Parser, tok: Token, raw: string) -> (^Expr, bool) {
	ct: Cast_Type
	matched := false
	is_ts_tz_candidate := false
	switch {
	case ascii_eq_fold(raw, "DATE"):
		ct, matched = .Date, true
	case ascii_eq_fold(raw, "TIME"):
		ct, matched = .Time, true
	case ascii_eq_fold(raw, "TIMESTAMPTZ"):
		ct, matched = .Timestamp_Tz, true
	case ascii_eq_fold(raw, "TIMESTAMP"):
		ct, matched, is_ts_tz_candidate = .Timestamp, true, true
	}
	if !matched {
		return nil, false
	}
	pk := p_peek(p)
	if pk.kind == .String {
		p_advance(p)
		return finish_typed_temporal_literal(p, tok, ct), true
	}
	if is_ts_tz_candidate && pk.kind == .Ident {
		pkr := token_raw(p.src, pk)
		if ascii_eq_fold(pkr, "WITH") || ascii_eq_fold(pkr, "WITHOUT") {
			saved_lex := p.lex
			saved_cur := p.cur
			saved_peek := p.peek
			saved_has_peek := p.has_peek
			with_tz := ascii_eq_fold(pkr, "WITH")
			p_advance(p) // TIMESTAMP
			p_advance(p) // WITH / WITHOUT
			if p.cur.kind == .Ident && ascii_eq_fold(token_raw(p.src, p.cur), "TIME") {
				p_advance(p)
				if p.cur.kind == .Ident && ascii_eq_fold(token_raw(p.src, p.cur), "ZONE") {
					p_advance(p)
					if p.cur.kind == .String {
						return finish_typed_temporal_literal(p, tok, .Timestamp_Tz if with_tz else .Timestamp), true
					}
				}
			}
			p.lex = saved_lex
			p.cur = saved_cur
			p.peek = saved_peek
			p.has_peek = saved_has_peek
		}
	}
	return nil, false
}

@(private = "file")
finish_typed_temporal_literal :: proc(p: ^Parser, kw_tok: Token, ct: Cast_Type) -> ^Expr {
	stok := p_advance(p)
	s, err := decode_quoted_owned(p.src, stok, p.alloc)
	if err != nil {
		p_fail(p, .Memory, "out of memory", stok)
		return nil
	}
	trimmed := strings.trim_space(s)
	valid := false
	#partial switch ct {
	case .Date:
		days, consumed, dok := spell.parse_date_days_prefix(trimmed)
		if dok && (consumed == len(trimmed) || trimmed[consumed] == 'T' || trimmed[consumed] == 't' || trimmed[consumed] == ' ') {
			ts_ok := true
			if consumed < len(trimmed) {
				_, _, ts_ok = spell.parse_timestamp(trimmed, 6)
			}
			dbuf: [32]u8
			_, fok := spell.format_date_days(days, dbuf[:])
			valid = ts_ok && fok
		}
	case .Time:
		tv, _, tok := spell.parse_time_of_day(trimmed, 6)
		if tok {
			tbuf: [32]u8
			_, fok := spell.format_time_of_day(tv, 6, false, tbuf[:])
			valid = fok
		}
	case .Timestamp, .Timestamp_Tz:
		ts, has_off, tok := spell.parse_timestamp(trimmed, 6)
		if !tok {
			if days, dok := spell.parse_date_days(trimmed); dok {
				MAX_DAY :: max(i64) / 86_400_000_000
				MIN_DAY :: min(i64) / 86_400_000_000
				if days >= MIN_DAY && days <= MAX_DAY {
					ts = days * 86_400_000_000
					has_off = ct == .Timestamp_Tz
					tok = true
				}
			}
		}
		if tok {
			tsbuf: [64]u8
			_, fok := spell.format_timestamp(ts, 6, ct == .Timestamp_Tz || has_off, tsbuf[:])
			valid = fok
		}
	}
	if !valid {
		msg := "invalid DATE literal"
		#partial switch ct {
		case .Time:                     msg = "invalid TIME literal"
		case .Timestamp, .Timestamp_Tz: msg = "invalid TIMESTAMP literal"
		}
		p_fail(p, .Syntax, msg, stok)
		return nil
	}
	lit := p_new_expr(p, {kind = .Literal, offset = int(stok.lo), literal = query.text_borrowed(s)})
	if p.err.kind != .None {
		return nil
	}
	return p_new_expr(p, {kind = .Cast, offset = int(kw_tok.lo), a = lit, cast_type = ct})
}
