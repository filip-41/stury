package sql

import "stury:lib/core/tape"
import "stury:lib/query"

// Parsing for FROM/JOIN table references, JOIN clauses, UNNEST, LATERAL,
// subqueries, quoted URI sources, and embedded `~<lang>(...)` compile wiring.

@(private)
parse_join_clauses :: proc(p: ^Parser, has_from: bool) -> []Join_Clause {
	joins := make([dynamic]Join_Clause, 0, 2, p.alloc)
	for p.err.kind == .None {
		jk: Join_Kind
		is_join := false
		if has_from && p.cur.kind == .Comma {
			p_advance(p)
			jk = .Cross
			is_join = true
		} else {
			jk, is_join = try_parse_join_kind(p)
		}
		if !is_join {
			break
		}
		jtok := p.cur
		tbl := parse_table_ref(p)
		if p.err.kind != .None {
			return nil
		}
		on_expr: ^Expr
		using_cols: []string
		using_quoted: []bool
		if jk == .Cross {
			if p_is_kw(p, "ON") || p_is_kw(p, "USING") {
				p_fail(p, .Syntax, "CROSS JOIN cannot have an ON or USING clause", p.cur)
				return nil
			}
		} else if p_eat_kw(p, "ON") {
			on_expr = parse_expr(p)
			if p.err.kind != .None {
				return nil
			}
		} else if p_eat_kw(p, "USING") {
			if !p_expect(p, .LParen, "expected '(' after USING") {
				return nil
			}
			ucols, uquoted, uok := parse_paren_name_list(p, "USING requires at least one column name", "expected ')' after USING column list")
			if !uok {
				return nil
			}
			using_cols = ucols
			using_quoted = uquoted
		} else {
			p_fail(p, .Syntax, "expected ON or USING clause after JOIN table", p.cur)
			return nil
		}
		if _, err := append(&joins, Join_Clause{
			kind         = jk,
			table        = tbl,
			on           = on_expr,
			using_cols   = using_cols,
			using_quoted = using_quoted,
			offset       = int(jtok.lo),
		}); err != nil {
			p_fail(p, .Memory, "out of memory", jtok)
			return nil
		}
	}
	return joins[:]
}

@(private = "file")
join_tail :: proc(p: ^Parser, kind: Join_Kind, msg: string, allow_outer := false) -> (Join_Kind, bool) {
	if allow_outer {
		_ = p_eat_kw(p, "OUTER")
	}
	if !p_eat_kw(p, "JOIN") {
		p_fail(p, .Syntax, msg, p.cur)
		return kind, false
	}
	return kind, true
}

@(private = "file")
try_parse_join_kind :: proc(p: ^Parser) -> (Join_Kind, bool) {
	if p_eat_kw(p, "JOIN") { return .Inner, true }
	if p_eat_kw(p, "INNER") { return join_tail(p, .Inner, "expected JOIN after INNER") }
	if p_eat_kw(p, "LEFT") {
		if p_eat_kw(p, "SEMI") { return join_tail(p, .Semi, "expected JOIN after LEFT SEMI") }
		if p_eat_kw(p, "ANTI") { return join_tail(p, .Anti, "expected JOIN after LEFT ANTI") }
		return join_tail(p, .Left, "expected JOIN after LEFT", allow_outer = true)
	}
	if p_eat_kw(p, "RIGHT") { return join_tail(p, .Right, "expected JOIN after RIGHT", allow_outer = true) }
	if p_eat_kw(p, "FULL")  { return join_tail(p, .Full,  "expected JOIN after FULL", allow_outer = true) }
	if p_eat_kw(p, "CROSS") { return join_tail(p, .Cross, "expected JOIN after CROSS") }
	if p_eat_kw(p, "SEMI")  { return join_tail(p, .Semi,  "expected JOIN after SEMI") }
	if p_eat_kw(p, "ANTI")  { return join_tail(p, .Anti,  "expected JOIN after ANTI") }
	return .Inner, false
}

@(private = "file")
parse_paren_name_list :: proc(p: ^Parser, empty_msg, close_msg: string) -> (names: []string, quoted: []bool, ok: bool) {
	list := make([dynamic]string, 0, 2, p.alloc)
	qlist := make([dynamic]bool, 0, 2, p.alloc)
	for p.err.kind == .None {
		c, q, cok := p_read_ident_quoted(p)
		if !cok {
			return nil, nil, false
		}
		if _, aerr := append(&list, c); aerr != nil {
			p_fail(p, .Memory, "out of memory", p.cur)
			return nil, nil, false
		}
		if _, qerr := append(&qlist, q); qerr != nil {
			p_fail(p, .Memory, "out of memory", p.cur)
			return nil, nil, false
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	if len(list) == 0 {
		p_fail(p, .Syntax, empty_msg, p.cur)
		return nil, nil, false
	}
	if !p_expect(p, .RParen, close_msg) {
		return nil, nil, false
	}
	return list[:], qlist[:], true
}

@(private = "file")
parse_dotted_path :: proc(p: ^Parser) -> (path: []tape.Step, last: string, ok: bool) {
	steps := make([dynamic]tape.Step, 0, 2, p.alloc)
	for p.cur.kind == .Dot {
		p_advance(p)
		seg, sok := p_read_ident(p)
		if !sok {
			return nil, "", false
		}
		if _, perr := append(&steps, tape.Step(tape.Name(seg))); perr != nil {
			p_fail(p, .Memory, "out of memory", p.cur)
			return nil, "", false
		}
		last = seg
	}
	return steps[:], last, true
}

@(private)
parse_embed_head :: proc(p: ^Parser) -> (tilde_tok, lang_tok, lit_tok: Token, decoded: string, is_raw: bool, ok: bool) {
	if p.cur.kind == .Embed_Raw {
		tilde_tok = p_advance(p)
		lang_tok = {kind = .Ident, lo = tilde_tok.lo + 1, hi = tilde_tok.tag_hi}
		lit_tok = {kind = .Embed_Raw, lo = tilde_tok.body_lo, hi = tilde_tok.body_hi}
		return tilde_tok, lang_tok, lit_tok, token_raw(p.src, lit_tok), true, true
	}
	tilde_tok = p_advance(p)
	lang_tok = p.cur
	if lang_tok.kind != .Ident || lang_tok.lo != tilde_tok.hi {
		p_fail(p, .Syntax, "unary '~' is reserved for embedded ~<lang>(...) queries", tilde_tok)
		return {}, {}, {}, "", false, false
	}
	p_advance(p)
	if !p_expect(p, .LParen, "expected '(' after embedded query language tag") {
		return {}, {}, {}, "", false, false
	}
	lit_tok = p.cur
	if lit_tok.kind != .String {
		p_fail(p, .Syntax, "embedded query must be a constant single-quoted string literal", lit_tok)
		return {}, {}, {}, "", false, false
	}
	p_advance(p)
	dec, derr := decode_quoted_owned(p.src, lit_tok, p.alloc)
	if derr != nil {
		p_fail(p, .Memory, "out of memory", lit_tok)
		return {}, {}, {}, "", false, false
	}
	return tilde_tok, lang_tok, lit_tok, dec, false, true
}

@(private)
p_parse_optional_col_aliases :: proc(p: ^Parser) -> (cols: []string) {
	if p.cur.kind != .LParen {
		return nil
	}
	p_advance(p)
	parsed, _, ok := parse_paren_name_list(p, "column alias list cannot be empty", "expected ')' after column alias list")
	return parsed if ok else nil
}

@(private)
compile_sql_embed :: proc(
	p: ^Parser,
	tilde_tok: Token,
	lang_tok: Token,
	lit_tok: Token,
	decoded_src: string,
) -> (idx: int, ok: bool) {
	tag := token_raw(p.src, lang_tok)
	lang, is_fmt, lang_ok := query.embed_lang_from_tag(tag, case_insensitive = true)
	if is_fmt {
		p_fail(p, .Semantic, "embedded ~ tag names a data format, not a query language; use --from/--to or a source argument", tilde_tok)
		return -1, false
	}
	if !lang_ok {
		p_fail(p, .Semantic, "unknown embedded query language; expected ~sql, ~jq, ~jsonpath, ~css, ~xpath, ~sq, or ~peg", tilde_tok)
		return -1, false
	}
	ep, cerr := query.compile_embed(p.opts.embed, lang, {
		src             = decoded_src,
		embed_depth     = p.opts.embed_depth,
		max_embed_depth = p.opts.max_embed_depth,
		max_depth       = p.max_depth,
		aux_names       = p.opts.aux_names,
		visible_vars    = p.opts.visible_vars,
		allocator       = p.backing,
	})
	if cerr.kind != .None {
		if p.err.kind == .None {
			if cerr.kind == .Unsupported_Lang {
				cerr.kind = .Semantic
			}
			// Map inner byte offset onto the outer literal token span (`lit_tok.lo` is already past the opening quote).
			outer_off := int(lit_tok.lo) + max(cerr.offset, 0)
			if outer_off > int(lit_tok.hi) {
				outer_off = int(lit_tok.lo)
			}
			cerr.offset = outer_off
			p.err = cerr
		} else {
			query.destroy_compile_error(&cerr)
		}
		return -1, false
	}
	idx = len(p.embeds)
	if _, aerr := append(&p.embeds, ep); aerr != nil {
		query.destroy_embed_program(&ep)
		p_fail(p, .Memory, "out of memory", tilde_tok)
		return -1, false
	}
	return idx, true
}

@(private = "file")
parse_embed_source_ref :: proc(p: ^Parser) -> ^Table_Ref {
	tok := p.cur
	tr, aerr := new(Table_Ref, p.alloc)
	if aerr != nil {
		p_fail(p, .Memory, "out of memory", tok)
		return nil
	}
	tr^ = {cte_idx = -1, embed_idx = -1, offset = int(tok.lo)}
	if tok.kind == .String {
		p_advance(p)
		uri, err := decode_quoted_owned(p.src, tok, p.alloc)
		if err != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return nil
		}
		tr.source = .Aux
		tr.name = uri
		tr.alias = uri
		tr.is_uri = true
		return tr
	}
	name, ok := p_read_ident(p)
	if !ok {
		return nil
	}
	if tok.kind == .Ident && len(name) > 1 && name[0] == '$' {
		tr.source = .Aux
		tr.name = name[1:]
		tr.alias = name[1:]
		tr.is_param = true
	} else {
		tr.source = .Main
		tr.name = name
		tr.alias = name
	}
	path, _, pok := parse_dotted_path(p)
	if !pok {
		return nil
	}
	tr.path = path
	return tr
}

@(private)
parse_table_ref :: proc(p: ^Parser) -> Table_Ref {
	tbl := parse_table_primary(p)
	added := 0
	defer p.depth -= added
	for p.err.kind == .None {
		if p_is_kw(p, "PIVOT") {
			if !p_enter(p) {
				return {cte_idx = -1, embed_idx = -1}
			}
			added += 1
			tbl = parse_pivot_suffix(p, tbl)
			continue
		}
		if p_is_kw(p, "UNPIVOT") {
			if !p_enter(p) {
				return {cte_idx = -1, embed_idx = -1}
			}
			added += 1
			tbl = parse_unpivot_suffix(p, tbl)
			continue
		}
		break
	}
	return tbl
}

@(private = "file")
parse_table_primary :: proc(p: ^Parser) -> Table_Ref {
	tok := p.cur
	is_lateral := p_eat_kw(p, "LATERAL")
	if is_lateral {
		tok = p.cur
	}

	// 1. ISO SQL `UNNEST(expr) [WITH ORDINALITY] [[AS] alias [(col1 [, col2])]]`
	if p_is_kw(p, "UNNEST") && p_peek(p).kind == .LParen {
		p_advance(p) // UNNEST
		p_advance(p) // '('
		uexpr := parse_expr(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
		}
		if !p_expect(p, .RParen, "expected ')' after UNNEST expression") {
			return {cte_idx = -1, embed_idx = -1}
		}
		with_ord := false
		if p_eat_kw(p, "WITH") {
			if !p_eat_kw(p, "ORDINALITY") {
				p_fail(p, .Syntax, "expected ORDINALITY after WITH", p.cur)
				return {cte_idx = -1, embed_idx = -1}
			}
			with_ord = true
		}
		alias, has_alias := p_parse_optional_alias(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
		}
		col_aliases: []string
		if has_alias {
			col_aliases = p_parse_optional_col_aliases(p)
			if p.err.kind != .None {
				return {cte_idx = -1, embed_idx = -1}
			}
		}
		max_cols := 2 if with_ord else 1
		if len(col_aliases) > max_cols {
			p_fail(p, .Semantic, "too many column aliases for UNNEST", tok)
			return {cte_idx = -1, embed_idx = -1}
		}
		return {
			source          = .Unnest,
			name            = "unnest",
			alias           = alias if has_alias else "unnest",
			has_alias       = has_alias,
			cte_idx         = -1,
			embed_idx       = -1,
			is_lateral      = is_lateral,
			unnest_expr     = uexpr,
			with_ordinality = with_ord,
			col_aliases     = col_aliases,
			offset          = int(tok.lo),
		}
	}

	// 2. Table-valued embedded query: `~<lang>('query' [, source])` or `~<lang>{...}[(source)] [[AS] alias]`
	if p.cur.kind == .Tilde || p.cur.kind == .Embed_Raw {
		tilde_tok, lang_tok, lit_tok, decoded, is_raw, hok := parse_embed_head(p)
		if !hok {
			return {cte_idx = -1, embed_idx = -1}
		}
		src_ref: ^Table_Ref
		if is_raw {
			if p.cur.kind == .LParen {
				p_advance(p)
				src_ref = parse_embed_source_ref(p)
				if p.err.kind != .None {
					return {cte_idx = -1, embed_idx = -1}
				}
				if !p_expect(p, .RParen, "expected ')' after embedded query source") {
					return {cte_idx = -1, embed_idx = -1}
				}
			}
		} else {
			if p.cur.kind == .Comma {
				p_advance(p)
				src_ref = parse_embed_source_ref(p)
				if p.err.kind != .None {
					return {cte_idx = -1, embed_idx = -1}
				}
			}
			if !p_expect(p, .RParen, "expected ')' to close embedded query call") {
				return {cte_idx = -1, embed_idx = -1}
			}
		}
		eidx, eok := compile_sql_embed(p, tilde_tok, lang_tok, lit_tok, decoded)
		if !eok {
			return {cte_idx = -1, embed_idx = -1}
		}
		alias, has_alias := p_parse_optional_alias(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
		}
		col_aliases: []string
		if has_alias {
			col_aliases = p_parse_optional_col_aliases(p)
			if p.err.kind != .None {
				return {cte_idx = -1, embed_idx = -1}
			}
		}
		if len(col_aliases) > 1 {
			p_fail(p, .Semantic, "at most one column alias is supported for embedded table sources", tilde_tok)
			return {cte_idx = -1, embed_idx = -1}
		}
		return {
			source          = .Embed,
			name            = token_raw(p.src, lang_tok),
			alias           = alias if has_alias else "_",
			has_alias       = has_alias,
			cte_idx         = -1,
			embed_idx       = eidx,
			embed_src       = src_ref,
			embed_src_table = -1,
			col_aliases     = col_aliases,
			is_lateral      = is_lateral,
			offset          = int(tilde_tok.lo),
		}
	}

	// 3. Derived table / subquery: `[LATERAL] (SELECT ...) [[AS] alias [(col1, ...)]]`
	if p.cur.kind == .LParen {
		p_advance(p)
		sub := parse_query(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
		}
		if !p_expect(p, .RParen, "expected ')' to close subquery") {
			return {cte_idx = -1, embed_idx = -1}
		}
		alias, has_alias := p_parse_optional_alias(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
		}
		col_aliases: []string
		if has_alias {
			col_aliases = p_parse_optional_col_aliases(p)
			if p.err.kind != .None {
				return {cte_idx = -1, embed_idx = -1}
			}
		}
		return {
			source      = .Subquery,
			name        = alias if has_alias else "_subquery",
			alias       = alias if has_alias else "_subquery",
			has_alias   = has_alias,
			cte_idx     = -1,
			embed_idx   = -1,
			is_lateral  = is_lateral,
			subquery    = sub,
			col_aliases = col_aliases,
			offset      = int(tok.lo),
		}
	}

	if is_lateral {
		p_fail(p, .Syntax, "LATERAL can only precede a subquery, UNNEST(...), or ~<lang>(...)", tok)
		return {cte_idx = -1, embed_idx = -1}
	}

	// 4. Quoted file path URI: `FROM 'users.json' [AS u]`
	if p.cur.kind == .String {
		p_advance(p)
		uri, err := decode_quoted_owned(p.src, tok, p.alloc)
		if err != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return {cte_idx = -1, embed_idx = -1}
		}
		alias, has_alias := p_parse_optional_alias(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
		}
		return {
			source    = .Aux,
			name      = uri,
			alias     = alias if has_alias else uri,
			has_alias = has_alias,
			is_uri    = true,
			cte_idx   = -1,
			embed_idx = -1,
			offset    = int(tok.lo),
		}
	}

	// 5. Named table, main placeholder (`_`, `input`, `data`, `self`, `$`), `$var`, or nested path (`input.items`)
	is_ident_tok := tok.kind == .Ident
	name, ok := p_read_ident(p)
	if !ok {
		return {cte_idx = -1, embed_idx = -1}
	}
	is_param := is_ident_tok && len(name) > 1 && name[0] == '$'
	base_name := name[1:] if is_param else name
	path, last_seg, pok := parse_dotted_path(p)
	if !pok {
		return {cte_idx = -1, embed_idx = -1}
	}
	last_name := last_seg if len(path) > 0 else base_name
	alias, has_alias := p_parse_optional_alias(p)
	if p.err.kind != .None {
		return {cte_idx = -1, embed_idx = -1}
	}
	return {
		source    = .Aux if is_param else .Main,
		name      = base_name,
		alias     = alias if has_alias else last_name,
		has_alias = has_alias,
		path      = path,
		is_param  = is_param,
		cte_idx   = -1,
		embed_idx = -1,
		offset    = int(tok.lo),
	}
}
