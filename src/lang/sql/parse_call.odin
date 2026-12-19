package sql

import "core:strconv"
import "stury:lib/query"

// Function classification, arity validation, and parsing of calls, CASE, CAST, EXTRACT,
// scalar `~<lang>(...)` embeds, and dotted/indexed path expressions.

@(private = "file")
classify_func :: proc "contextless" (name: string) -> Func_Kind {
	switch len(name) {
	case 2:
		if ascii_eq_fold(name, "LN") { return .Ln }
	case 3:
		switch {
		case ascii_eq_fold(name, "SUM"): return .Sum
		case ascii_eq_fold(name, "AVG"): return .Avg
		case ascii_eq_fold(name, "MIN"): return .Min
		case ascii_eq_fold(name, "MAX"): return .Max
		case ascii_eq_fold(name, "ABS"): return .Abs
		case ascii_eq_fold(name, "MOD"): return .Mod
		case ascii_eq_fold(name, "POW"): return .Power
		case ascii_eq_fold(name, "LAG"): return .Lag
		}
	case 4:
		switch {
		case ascii_eq_fold(name, "TRIM"): return .Trim
		case ascii_eq_fold(name, "LEFT"): return .Left_Str
		case ascii_eq_fold(name, "CEIL"): return .Ceil
		case ascii_eq_fold(name, "SQRT"): return .Sqrt
		case ascii_eq_fold(name, "SIGN"): return .Sign
		case ascii_eq_fold(name, "DATE"): return .Date
		case ascii_eq_fold(name, "RANK"): return .Rank
		case ascii_eq_fold(name, "LEAD"): return .Lead
		}
	case 5:
		switch {
		case ascii_eq_fold(name, "COUNT"): return .Count
		case ascii_eq_fold(name, "LOWER"), ascii_eq_fold(name, "LCASE"): return .Lower
		case ascii_eq_fold(name, "UPPER"), ascii_eq_fold(name, "UCASE"): return .Upper
		case ascii_eq_fold(name, "LEAST"): return .Least
		case ascii_eq_fold(name, "LTRIM"): return .Ltrim
		case ascii_eq_fold(name, "RTRIM"): return .Rtrim
		case ascii_eq_fold(name, "RIGHT"): return .Right_Str
		case ascii_eq_fold(name, "INSTR"): return .Instr
		case ascii_eq_fold(name, "ROUND"): return .Round
		case ascii_eq_fold(name, "FLOOR"): return .Floor
		case ascii_eq_fold(name, "POWER"): return .Power
		case ascii_eq_fold(name, "LOG10"): return .Log10
		case ascii_eq_fold(name, "EPOCH"): return .Epoch_Seconds
		case ascii_eq_fold(name, "NTILE"): return .Ntile
		}
	case 6:
		switch {
		case ascii_eq_fold(name, "NULLIF"): return .Nullif
		case ascii_eq_fold(name, "IFNULL"): return .Ifnull
		case ascii_eq_fold(name, "LENGTH"): return .Length
		case ascii_eq_fold(name, "SUBSTR"): return .Substr
		case ascii_eq_fold(name, "CONCAT"): return .Concat
		case ascii_eq_fold(name, "STRPOS"): return .Instr
		case ascii_eq_fold(name, "TYPEOF"): return .Typeof
		case ascii_eq_fold(name, "MEDIAN"): return .Median
		case ascii_eq_fold(name, "STDDEV"): return .Stddev_Samp
		}
	case 7:
		switch {
		case ascii_eq_fold(name, "REPLACE"): return .Replace
		case ascii_eq_fold(name, "CEILING"): return .Ceil
		case ascii_eq_fold(name, "VAR_POP"): return .Var_Pop
		}
	case 8:
		switch {
		case ascii_eq_fold(name, "COALESCE"): return .Coalesce
		case ascii_eq_fold(name, "GREATEST"): return .Greatest
		case ascii_eq_fold(name, "CONTAINS"): return .Contains
		case ascii_eq_fold(name, "STRFTIME"): return .Strftime
		case ascii_eq_fold(name, "VARIANCE"), ascii_eq_fold(name, "VAR_SAMP"): return .Var_Samp
		case ascii_eq_fold(name, "QUANTILE"): return .Quantile
		}
	case 9:
		switch {
		case ascii_eq_fold(name, "SUBSTRING"): return .Substr
		case ascii_eq_fold(name, "CONCAT_WS"): return .Concat_Ws
		case ascii_eq_fold(name, "ENDS_WITH"): return .Ends_With
		case ascii_eq_fold(name, "JSON_TYPE"): return .Typeof
		case ascii_eq_fold(name, "JSON_KEYS"): return .Json_Keys
		case ascii_eq_fold(name, "DATE_PART"): return .Date_Part
		case ascii_eq_fold(name, "DATE_DIFF"): return .Date_Diff
		case ascii_eq_fold(name, "ARRAY_AGG"): return .Array_Agg
		case ascii_eq_fold(name, "CUME_DIST"): return .Cume_Dist
		case ascii_eq_fold(name, "NTH_VALUE"): return .Nth_Value
		}
	case 10:
		switch {
		case ascii_eq_fold(name, "SPLIT_PART"): return .Split_Part
		case ascii_eq_fold(name, "DATE_TRUNC"): return .Date_Trunc
		case ascii_eq_fold(name, "STRING_AGG"): return .String_Agg
		case ascii_eq_fold(name, "STDDEV_POP"): return .Stddev_Pop
		case ascii_eq_fold(name, "ROW_NUMBER"): return .Row_Number
		case ascii_eq_fold(name, "DENSE_RANK"): return .Dense_Rank
		case ascii_eq_fold(name, "LAST_VALUE"): return .Last_Value
		}
	case 11:
		switch {
		case ascii_eq_fold(name, "CHAR_LENGTH"), ascii_eq_fold(name, "JSON_LENGTH"):
			return .Length
		case ascii_eq_fold(name, "STARTS_WITH"):
			return .Starts_With
		case ascii_eq_fold(name, "STDDEV_SAMP"):
			return .Stddev_Samp
		case ascii_eq_fold(name, "FIRST_VALUE"):
			return .First_Value
		}
	case 12:
		switch {
		case ascii_eq_fold(name, "ARRAY_LENGTH"): return .Length
		case ascii_eq_fold(name, "TO_TIMESTAMP"): return .To_Timestamp
		case ascii_eq_fold(name, "PERCENT_RANK"): return .Percent_Rank
		}
	case 13:
		if ascii_eq_fold(name, "EPOCH_SECONDS") { return .Epoch_Seconds }
	case 14:
		if ascii_eq_fold(name, "ARRAY_CONTAINS") { return .Array_Contains }
	case 15:
		if ascii_eq_fold(name, "PERCENTILE_CONT") { return .Quantile }
	case 16:
		if ascii_eq_fold(name, "CHARACTER_LENGTH") { return .Length }
	}
	return .Unknown
}

@(private)
parse_expr_embed :: proc(p: ^Parser, kind: Expr_Kind) -> ^Expr {
	if p.cur.kind == .Embed_Raw {
		raw_tok := p_advance(p)
		lang_tok, body_tok := embed_raw_parts(p.src, raw_tok)
		target: ^Expr
		if p.cur.kind == .LParen && p.cur.lo == raw_tok.hi {
			p_advance(p)
			target = parse_expr(p)
			if p.err.kind != .None {
				return nil
			}
			if !p_expect(p, .RParen, "expected ')' after embedded query target expression") {
				return nil
			}
		}
		eidx, eok := compile_sql_embed(p, raw_tok, lang_tok, body_tok, token_raw(p.src, body_tok))
		if !eok {
			return nil
		}
		return p_new_expr(p, {
			kind      = kind,
			offset    = int(raw_tok.lo),
			a         = target,
			embed_idx = eidx,
		})
	}
	tilde_tok := p_advance(p) // '~'
	lang_tok := p.cur
	if lang_tok.kind != .Ident || lang_tok.lo != tilde_tok.hi {
		p_fail(p, .Syntax, "unary '~' is reserved for embedded ~<lang>(...) queries", tilde_tok)
		return nil
	}
	p_advance(p)
	if !p_expect(p, .LParen, "expected '(' after embedded query language tag") {
		return nil
	}
	lit_tok := p.cur
	if lit_tok.kind != .String {
		p_fail(p, .Syntax, "embedded query must be a constant single-quoted string literal", lit_tok)
		return nil
	}
	p_advance(p)
	decoded, derr := decode_quoted_owned(p.src, lit_tok, p.alloc)
	if derr != nil {
		p_fail(p, .Memory, "out of memory", lit_tok)
		return nil
	}
	target: ^Expr
	if p.cur.kind == .Comma {
		p_advance(p)
		target = parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
	}
	if !p_expect(p, .RParen, "expected ')' to close embedded query call") {
		return nil
	}
	eidx, eok := compile_sql_embed(p, tilde_tok, lang_tok, lit_tok, decoded)
	if !eok {
		return nil
	}
	return p_new_expr(p, {
		kind      = kind,
		offset    = int(tilde_tok.lo),
		a         = target,
		embed_idx = eidx,
	})
}

@(private)
parse_extract_expr :: proc(p: ^Parser) -> ^Expr {
	tok := p_advance(p) // EXTRACT
	if !p_expect(p, .LParen, "expected '(' after EXTRACT") {
		return nil
	}
	part_tok := p.cur
	part_name, pok := p_read_ident(p)
	if !pok {
		return nil
	}
	if !p_eat_kw(p, "FROM") {
		p_fail(p, .Syntax, "expected FROM in EXTRACT(part FROM expr)", p.cur)
		return nil
	}
	arg := parse_expr(p)
	if p.err.kind != .None {
		return nil
	}
	if !p_expect(p, .RParen, "expected ')' to close EXTRACT") {
		return nil
	}
	part_lit := p_new_expr(p, {kind = .Literal, offset = int(part_tok.lo), literal = query.text_borrowed(part_name)})
	if part_lit == nil {
		return nil
	}
	args, aerr := make([]^Expr, 2, p.alloc)
	if aerr != nil {
		p_fail(p, .Memory, "out of memory", tok)
		return nil
	}
	args[0] = part_lit
	args[1] = arg
	return p_new_expr(p, {
		kind      = .Call,
		offset    = int(tok.lo),
		func_name = "extract",
		func_kind = .Date_Part,
		list      = args,
	})
}

@(private)
parse_case :: proc(p: ^Parser) -> ^Expr {
	tok := p_advance(p) // CASE
	operand: ^Expr
	if !p_is_kw(p, "WHEN") {
		operand = parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
	}
	whens := make([dynamic]Case_When, 0, 4, p.alloc)
	for p.err.kind == .None && p_eat_kw(p, "WHEN") {
		cond := parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
		if !p_eat_kw(p, "THEN") {
			p_fail(p, .Syntax, "expected THEN in CASE expression", p.cur)
			return nil
		}
		val := parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
		if _, aerr := append(&whens, Case_When{cond = cond, then = val}); aerr != nil {
			p_fail(p, .Memory, "out of memory", p.cur)
			return nil
		}
	}
	if len(whens) == 0 {
		p_fail(p, .Syntax, "CASE requires at least one WHEN branch", p.cur)
		return nil
	}
	else_expr: ^Expr
	if p_eat_kw(p, "ELSE") {
		else_expr = parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
	}
	if !p_eat_kw(p, "END") {
		p_fail(p, .Syntax, "expected END to close CASE expression", p.cur)
		return nil
	}
	return p_new_expr(p, {kind = .Case, offset = int(tok.lo), a = operand, b = else_expr, whens = whens[:]})
}

@(private)
parse_cast_expr :: proc(p: ^Parser, is_try: bool) -> ^Expr {
	tok := p_advance(p) // CAST / TRY_CAST
	if !p_expect(p, .LParen, "expected '(' after CAST") {
		return nil
	}
	inner := parse_expr(p)
	if p.err.kind != .None {
		return nil
	}
	if !p_eat_kw(p, "AS") {
		p_fail(p, .Syntax, "expected AS in CAST expression", p.cur)
		return nil
	}
	ct, ok := parse_cast_type(p)
	if !ok {
		return nil
	}
	if !p_expect(p, .RParen, "expected ')' after CAST type") {
		return nil
	}
	return p_new_expr(p, {kind = .Cast, offset = int(tok.lo), a = inner, cast_type = ct, try_cast = is_try})
}

@(private)
parse_call :: proc(p: ^Parser) -> ^Expr {
	tok := p.cur
	name, nok := p_read_ident(p)
	if !nok {
		return nil
	}
	fk := classify_func(name)
	if fk == .Unknown {
		p_fail_parts(p, .Semantic, tok, "unknown SQL function", "unknown SQL function '", name, "'")
		return nil
	}
	if !p_expect(p, .LParen, "expected '(' after function name") {
		return nil
	}
	star := false
	is_distinct := false
	args := make([dynamic]^Expr, 0, 3, p.alloc)
	if p.cur.kind == .Star {
		if fk != .Count {
			p_fail(p, .Syntax, "'*' argument is only valid in COUNT(*)", p.cur)
			return nil
		}
		p_advance(p)
		star = true
	} else if p.cur.kind != .RParen {
		if p_eat_kw(p, "DISTINCT") {
			if !is_agg_func(fk) {
				p_fail(p, .Syntax, "DISTINCT is only valid in aggregate functions", tok)
				return nil
			}
			is_distinct = true
		}
		for p.err.kind == .None {
			arg := parse_expr(p)
			if p.err.kind != .None {
				return nil
			}
			if _, aerr := append(&args, arg); aerr != nil {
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
	if !p_expect(p, .RParen, "expected ')' to close function call") {
		return nil
	}
	filter_expr: ^Expr
	if p_is_kw(p, "FILTER") {
		if !is_agg_func(fk) {
			p_fail(p, .Syntax, "FILTER (WHERE ...) is only valid on aggregate functions", p.cur)
			return nil
		}
		p_advance(p)
		if !p_expect(p, .LParen, "expected '(' after FILTER") {
			return nil
		}
		if !p_eat_kw(p, "WHERE") {
			p_fail(p, .Syntax, "expected WHERE inside FILTER (...)", p.cur)
			return nil
		}
		filter_expr = parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
		if !p_expect(p, .RParen, "expected ')' after FILTER (WHERE ...)") {
			return nil
		}
	}
	over: ^Window_Spec
	if p_is_kw(p, "OVER") {
		if !is_window_capable_func(fk) {
			p_fail_parts(
				p, .Semantic, tok,
				"function cannot be used as a window function",
				"SQL function '", name, "' cannot be used as a window function",
			)
			return nil
		}
		over = parse_over_clause(p)
		if p.err.kind != .None {
			return nil
		}
	} else if is_window_only_func(fk) {
		p_fail_parts(
			p, .Semantic, tok,
			"window function requires an OVER clause",
			"window function '", name, "' requires an OVER clause",
		)
		return nil
	}
	if !validate_func_arity(p, name, fk, len(args), star, tok) {
		return nil
	}
	return p_new_expr(p, {
		kind        = .Call,
		offset      = int(tok.lo),
		func_name   = name,
		func_kind   = fk,
		list        = args[:],
		is_distinct = is_distinct,
		star        = star,
		filter      = filter_expr,
		over        = over,
	})
}

@(private = "file")
validate_func_arity :: proc(p: ^Parser, name: string, fk: Func_Kind, argc: int, star: bool, tok: Token) -> bool {
	min_a, max_a := 1, 1
	switch fk {
	case .Unknown:
		return false
	case .Coalesce, .Concat, .Greatest, .Least:
		min_a, max_a = 1, 64
	case .Concat_Ws:
		min_a, max_a = 2, 64
	case .Nullif, .Ifnull, .Starts_With, .Ends_With, .Contains, .Left_Str, .Right_Str,
	     .Instr, .Mod, .Power, .Array_Contains, .Date_Part, .Date_Trunc, .Strftime:
		min_a, max_a = 2, 2
	case .Replace, .Split_Part, .Date_Diff:
		min_a, max_a = 3, 3
	case .Lower, .Upper, .Length, .Abs, .Floor, .Ceil, .Sqrt, .Ln, .Log10, .Sign,
	     .Typeof, .Json_Keys, .Date, .Epoch_Seconds, .To_Timestamp:
		min_a, max_a = 1, 1
	case .Trim, .Ltrim, .Rtrim, .Round:
		min_a, max_a = 1, 2
	case .Substr:
		min_a, max_a = 2, 3
	case .Count:
		if star {
			return true
		}
		min_a, max_a = 1, 1
	case .Sum, .Avg, .Min, .Max, .Array_Agg, .Median, .Stddev_Samp, .Stddev_Pop, .Var_Samp, .Var_Pop:
		min_a, max_a = 1, 1
	case .String_Agg, .Quantile:
		min_a, max_a = 2, 2
	case .Row_Number, .Rank, .Dense_Rank, .Percent_Rank, .Cume_Dist:
		min_a, max_a = 0, 0
	case .Ntile, .First_Value, .Last_Value:
		min_a, max_a = 1, 1
	case .Nth_Value:
		min_a, max_a = 2, 2
	case .Lag, .Lead:
		min_a, max_a = 1, 3
	}
	if argc < min_a || argc > max_a {
		min_buf, max_buf, got_buf: [24]u8
		min_s := strconv.write_int(min_buf[:], i64(min_a), 10)
		max_s := strconv.write_int(max_buf[:], i64(max_a), 10)
		got_s := strconv.write_int(got_buf[:], i64(argc), 10)
		fallback :: "wrong number of arguments for SQL function"
		if min_a == max_a {
			noun := " argument, got " if min_a == 1 else " arguments, got "
			p_fail_parts(p, .Semantic, tok, fallback, "SQL function '", name, "' expects ", min_s, noun, got_s)
		} else if max_a == 64 {
			if argc < min_a {
				noun := " argument, got " if min_a == 1 else " arguments, got "
				p_fail_parts(p, .Semantic, tok, fallback, "SQL function '", name, "' expects at least ", min_s, noun, got_s)
			} else {
				p_fail_parts(p, .Semantic, tok, fallback, "SQL function '", name, "' expects at most ", max_s, " arguments, got ", got_s)
			}
		} else if max_a == min_a + 1 {
			p_fail_parts(p, .Semantic, tok, fallback, "SQL function '", name, "' expects ", min_s, " or ", max_s, " arguments, got ", got_s)
		} else {
			p_fail_parts(p, .Semantic, tok, fallback, "SQL function '", name, "' expects ", min_s, " to ", max_s, " arguments, got ", got_s)
		}
		return false
	}
	return true
}

@(private)
parse_path_expr :: proc(p: ^Parser) -> ^Expr {
	tok := p.cur
	first, first_quoted, ok := p_read_ident_quoted(p)
	if !ok {
		return nil
	}
	parts := make([dynamic]Path_Part, 0, 4, p.alloc)
	if _, aerr := append(&parts, Path_Part{kind = .Name, name = first, quoted = first_quoted}); aerr != nil {
		p_fail(p, .Memory, "out of memory", tok)
		return nil
	}
	for p.err.kind == .None {
		if p.cur.kind == .Dot {
			if len(parts) >= p.max_depth {
				p_fail(p, .Depth, "maximum path depth exceeded", p.cur)
				return nil
			}
			p_advance(p)
			seg, seg_quoted, sok := p_read_ident_quoted(p)
			if !sok {
				return nil
			}
			if _, aerr := append(&parts, Path_Part{kind = .Name, name = seg, quoted = seg_quoted}); aerr != nil {
				p_fail(p, .Memory, "out of memory", p.cur)
				return nil
			}
			continue
		}
		if p.cur.kind == .LBracket {
			if len(parts) >= p.max_depth {
				p_fail(p, .Depth, "maximum path depth exceeded", p.cur)
				return nil
			}
			p_advance(p)
			neg := false
			if p.cur.kind == .Minus {
				neg = true
				p_advance(p)
			}
			itok := p.cur
			if itok.kind != .Int {
				p_fail(p, .Syntax, "expected integer array index inside '[...]'", itok)
				return nil
			}
			p_advance(p)
			idx_v, iok := strconv.parse_i64_of_base(token_raw(p.src, itok), 10)
			if !iok {
				p_fail(p, .Syntax, "invalid array index", itok)
				return nil
			}
			if neg {
				idx_v = -idx_v
			}
			if !p_expect(p, .RBracket, "expected ']' after array index") {
				return nil
			}
			if _, aerr := append(&parts, Path_Part{kind = .Index, index = idx_v}); aerr != nil {
				p_fail(p, .Memory, "out of memory", itok)
				return nil
			}
			continue
		}
		break
	}
	return p_new_expr(p, {kind = .Path, offset = int(tok.lo), parts = parts[:]})
}
