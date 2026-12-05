package sql

import "base:runtime"
import "core:mem"
import "core:strconv"
import "stury:lib/core/tape"
import "stury:lib/query"

// Bounded-depth recursive-descent parser and compiler for stateless SQL queries.

// Compiles a SQL `SELECT` (optionally prefixed with `WITH ...`) query into an immutable `^Program`,
// including `query.Plan` demand analysis and engine hints. Caller frees with `destroy_program(prog)`.
@(require_results)
compile :: proc(src: string, opts := Compile_Options{}, allocator := context.allocator) -> (prog: ^Program, err: Compile_Error) {
	p_obj, aerr := new(Program, allocator)
	if aerr != nil {
		return nil, {kind = .Memory, message = "out of memory"}
	}
	p_obj.backing = allocator
	mem.dynamic_arena_init(&p_obj.arena, allocator, allocator, block_size = 4096, out_band_size = 1024)
	p_obj.allocator = mem.dynamic_arena_allocator(&p_obj.arena)
	ok := false
	defer if !ok {
		destroy_program(p_obj)
	}

	parser := Parser{
		src       = transmute([]u8)src,
		alloc     = p_obj.allocator,
		backing   = allocator,
		opts      = opts,
		max_depth = compile_depth_limit(opts),
	}
	parser.embeds.allocator = allocator
	defer {
		for &ep in parser.embeds {
			query.destroy_embed_program(&ep)
		}
		delete(parser.embeds)
	}
	lexer_init(&parser.lex, parser.src)
	p_advance(&parser)
	if parser.err.kind != .None {
		return nil, parser.err
	}

	stmt := parse_query(&parser)
	if parser.err.kind != .None {
		return nil, parser.err
	}
	if parser.cur.kind == .Semi {
		p_advance(&parser)
	}
	if parser.cur.kind != .Eof {
		p_fail(&parser, .Syntax, "unexpected trailing token", parser.cur)
		return nil, parser.err
	}

	p_obj.stmt = stmt
	p_obj.embeds = parser.embeds[:]
	parser.embeds = {}
	for ep in p_obj.embeds {
		if ep.uses_where { p_obj.uses_where = true }
		if ep.uses_facts { p_obj.uses_facts = true }
	}
	if berr := analyze_and_plan(p_obj, opts); berr.kind != .None {
		return nil, berr
	}
	ok = true
	return p_obj, {}
}

@(private = "file")
Parser :: struct {
	src:       []u8,
	lex:       Lexer,
	cur:       Token,
	peek:      Token,
	has_peek:  bool,
	alloc:     runtime.Allocator,
	backing:   runtime.Allocator,
	embeds:    [dynamic]query.Embed_Program,
	opts:      Compile_Options,
	depth:     int,
	max_depth: int,
	err:       Compile_Error,
}

@(private = "file")
p_fail :: proc(p: ^Parser, kind: Error_Kind, msg: string, tok: Token) {
	if p.err.kind == .None {
		p.err = {kind = kind, offset = int(tok.lo), message = msg}
	}
}

@(private = "file")
p_advance :: proc(p: ^Parser) -> Token {
	prev := p.cur
	if p.has_peek {
		p.cur = p.peek
		p.has_peek = false
	} else {
		p.cur = lexer_next(&p.lex)
	}
	if p.cur.kind == .Error {
		p_fail(p, .Syntax, p.lex.err_msg if p.lex.err_msg != "" else "lexical error", p.cur)
	}
	return prev
}

@(private = "file")
p_peek :: proc(p: ^Parser) -> Token {
	if !p.has_peek {
		p.peek = lexer_next(&p.lex)
		p.has_peek = true
	}
	return p.peek
}

@(private = "file")
p_is_kw :: #force_inline proc "contextless" (p: ^Parser, kw: string) -> bool {
	return token_is_kw(p.src, p.cur, kw)
}

@(private = "file")
p_eat_kw :: proc(p: ^Parser, kw: string) -> bool {
	if p_is_kw(p, kw) {
		p_advance(p)
		return true
	}
	return false
}

@(private = "file")
p_expect :: proc(p: ^Parser, kind: Token_Kind, msg: string) -> bool {
	if p.cur.kind != kind {
		p_fail(p, .Syntax, msg, p.cur)
		return false
	}
	p_advance(p)
	return true
}

@(private = "file")
p_enter :: proc(p: ^Parser) -> bool {
	p.depth += 1
	if p.depth > p.max_depth {
		p_fail(p, .Depth, "maximum nesting depth exceeded", p.cur)
		return false
	}
	return true
}

@(private = "file")
p_leave :: #force_inline proc "contextless" (p: ^Parser) {
	p.depth -= 1
}

@(private = "file")
p_new_expr :: proc(p: ^Parser, e: Expr) -> ^Expr {
	ptr, err := new(Expr, p.alloc)
	if err != nil {
		p_fail(p, .Memory, "out of memory", p.cur)
		return nil
	}
	ptr^ = e
	ptr.table_idx = -1
	ptr.alias_ref = -1
	ptr.agg_idx = -1
	if e.kind != .Embed && e.kind != .Array_Embed && e.kind != .Exists_Embed {
		ptr.embed_idx = -1
	}
	return ptr
}

@(private = "file")
p_read_ident :: proc(p: ^Parser) -> (name: string, ok: bool) {
	tok := p.cur
	if tok.kind == .Ident {
		p_advance(p)
		s, err := clone_str(token_raw(p.src, tok), p.alloc)
		if err != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return "", false
		}
		return s, true
	}
	if tok.kind == .Quoted_Ident {
		p_advance(p)
		s, err := decode_quoted_owned(p.src, tok, p.alloc)
		if err != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return "", false
		}
		return s, true
	}
	p_fail(p, .Syntax, "expected identifier", tok)
	return "", false
}

@(private = "file", rodata)
CLAUSE_KEYWORDS := [?]string{
	"FROM", "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "OFFSET",
	"JOIN", "INNER", "LEFT", "RIGHT", "FULL", "CROSS", "OUTER", "SEMI", "ANTI",
	"ON", "USING", "UNION", "INTERSECT", "EXCEPT", "INTO", "SET", "VALUES",
	"WHEN", "THEN", "ELSE", "END", "AND", "OR", "AS", "ASC", "DESC", "NULLS",
	"LATERAL", "WITH",
}

@(private = "file")
is_clause_kw :: proc "contextless" (s: string) -> bool {
	for kw in CLAUSE_KEYWORDS {
		if ascii_eq_fold(s, kw) {
			return true
		}
	}
	return false
}

@(private = "file")
p_parse_optional_alias :: proc(p: ^Parser) -> (alias: string, has_alias: bool) {
	if p_eat_kw(p, "AS") {
		name, ok := p_read_ident(p)
		return name, ok
	}
	if p.cur.kind == .Quoted_Ident {
		name, ok := p_read_ident(p)
		return name, ok
	}
	if p.cur.kind == .Ident && !is_clause_kw(token_raw(p.src, p.cur)) {
		name, ok := p_read_ident(p)
		return name, ok
	}
	return "", false
}

// ---- Query / Clause Parsing ----

@(private = "file")
is_dml_or_ddl_kw :: proc "contextless" (s: string) -> bool {
	return ascii_eq_fold(s, "CREATE") || ascii_eq_fold(s, "INSERT") ||
		ascii_eq_fold(s, "UPDATE") || ascii_eq_fold(s, "DELETE") ||
		ascii_eq_fold(s, "DROP") || ascii_eq_fold(s, "ALTER") ||
		ascii_eq_fold(s, "TRUNCATE") || ascii_eq_fold(s, "MERGE") ||
		ascii_eq_fold(s, "BEGIN") || ascii_eq_fold(s, "COMMIT") ||
		ascii_eq_fold(s, "ROLLBACK") || ascii_eq_fold(s, "GRANT") ||
		ascii_eq_fold(s, "REVOKE") || ascii_eq_fold(s, "PRAGMA")
}

@(private = "file")
parse_query :: proc(p: ^Parser) -> ^Select_Stmt {
	if !p_enter(p) {
		return nil
	}
	defer p_leave(p)

	if p.cur.kind == .Ident && is_dml_or_ddl_kw(token_raw(p.src, p.cur)) {
		p_fail(p, .Syntax, "stateless SQL is read-only; DDL/DML statements are not supported", p.cur)
		return nil
	}

	ctes: [dynamic]Cte
	ctes.allocator = p.alloc
	if p_eat_kw(p, "WITH") {
		if p_is_kw(p, "RECURSIVE") {
			p_fail(p, .Semantic, "WITH RECURSIVE is not supported in stateless SQL", p.cur)
			return nil
		}
		for p.err.kind == .None {
			tok := p.cur
			cname, cok := p_read_ident(p)
			if !cok {
				return nil
			}
			for prev in ctes {
				if ascii_eq_fold(prev.name, cname) {
					p_fail(p, .Semantic, "duplicate CTE name in WITH clause", tok)
					return nil
				}
			}
			if !p_eat_kw(p, "AS") {
				p_fail(p, .Syntax, "expected AS after CTE name", p.cur)
				return nil
			}
			if !p_expect(p, .LParen, "expected '(' to start CTE query") {
				return nil
			}
			sub := parse_select(p)
			if p.err.kind != .None {
				return nil
			}
			if !p_expect(p, .RParen, "expected ')' to close CTE query") {
				return nil
			}
			if _, aerr := append(&ctes, Cte{name = cname, query = sub, offset = int(tok.lo)}); aerr != nil {
				p_fail(p, .Memory, "out of memory", tok)
				return nil
			}
			if p.cur.kind == .Comma {
				p_advance(p)
				continue
			}
			break
		}
	}

	stmt := parse_select(p)
	if stmt != nil {
		stmt.ctes = ctes[:]
	}
	return stmt
}

@(private = "file")
parse_select :: proc(p: ^Parser) -> ^Select_Stmt {
	if !p_enter(p) {
		return nil
	}
	defer p_leave(p)

	if !p_eat_kw(p, "SELECT") {
		p_fail(p, .Syntax, "expected SELECT", p.cur)
		return nil
	}

	stmt, aerr := new(Select_Stmt, p.alloc)
	if aerr != nil {
		p_fail(p, .Memory, "out of memory", p.cur)
		return nil
	}
	stmt.from.cte_idx = -1
	stmt.from.embed_idx = -1

	if p_eat_kw(p, "DISTINCT") {
		stmt.is_distinct = true
	} else {
		_ = p_eat_kw(p, "ALL")
	}

	// SELECT list
	items := make([dynamic]Select_Item, 0, 8, p.alloc)
	for p.err.kind == .None {
		tok := p.cur
		item := Select_Item{table_idx = -1, offset = int(tok.lo)}
		if tok.kind == .Star {
			p_advance(p)
			item.kind = .Star
		} else if (tok.kind == .Ident || tok.kind == .Quoted_Ident) && p_peek(p).kind == .Dot {
			// Check for `table.*` without losing arbitrary nested path expressions `a.b.c`.
			saved_lex := p.lex
			saved_cur := p.cur
			saved_peek := p.peek
			saved_has := p.has_peek
			tname, tok_ok := p_read_ident(p)
			if !tok_ok {
				return nil
			}
			p_advance(p) // '.'
			if p.cur.kind == .Star {
				p_advance(p)
				item.kind = .Table_Star
				item.table = tname
			} else {
				// Restore and parse as general expression.
				p.lex, p.cur, p.peek, p.has_peek = saved_lex, saved_cur, saved_peek, saved_has
				item.kind = .Expr
				item.expr = parse_expr(p)
				if p.err.kind != .None {
					return nil
				}
				item.alias, item.has_alias = p_parse_optional_alias(p)
				if p.err.kind != .None {
					return nil
				}
			}
		} else {
			item.kind = .Expr
			item.expr = parse_expr(p)
			if p.err.kind != .None {
				return nil
			}
			item.alias, item.has_alias = p_parse_optional_alias(p)
			if p.err.kind != .None {
				return nil
			}
		}
		if _, err := append(&items, item); err != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return nil
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	if len(items) == 0 {
		p_fail(p, .Syntax, "SELECT list cannot be empty", p.cur)
		return nil
	}
	stmt.items = items[:]

	// Optional FROM clause
	if p_eat_kw(p, "FROM") {
		stmt.has_from = true
		stmt.from = parse_table_ref(p)
		if p.err.kind != .None {
			return nil
		}
	} else {
		stmt.from = {source = .Main, name = "_", alias = "_", cte_idx = -1, embed_idx = -1}
	}

	// Optional JOIN / comma-join clauses
	joins := make([dynamic]Join_Clause, 0, 2, p.alloc)
	for p.err.kind == .None {
		jk: Join_Kind
		is_join := false
		if stmt.has_from && p.cur.kind == .Comma {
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
			ucols := make([dynamic]string, 0, 2, p.alloc)
			for p.err.kind == .None {
				cname, cok := p_read_ident(p)
				if !cok {
					return nil
				}
				if _, uerr := append(&ucols, cname); uerr != nil {
					p_fail(p, .Memory, "out of memory", p.cur)
					return nil
				}
				if p.cur.kind == .Comma {
					p_advance(p)
					continue
				}
				break
			}
			if len(ucols) == 0 {
				p_fail(p, .Syntax, "USING requires at least one column name", p.cur)
				return nil
			}
			if !p_expect(p, .RParen, "expected ')' after USING column list") {
				return nil
			}
			using_cols = ucols[:]
		} else {
			p_fail(p, .Syntax, "expected ON or USING clause after JOIN table", p.cur)
			return nil
		}
		if _, err := append(&joins, Join_Clause{
			kind       = jk,
			table      = tbl,
			on         = on_expr,
			using_cols = using_cols,
			offset     = int(jtok.lo),
		}); err != nil {
			p_fail(p, .Memory, "out of memory", jtok)
			return nil
		}
	}
	stmt.joins = joins[:]

	// Optional WHERE clause
	if p_eat_kw(p, "WHERE") {
		stmt.where_expr = parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
	}

	// Optional GROUP BY clause
	if p_eat_kw(p, "GROUP") {
		if !p_eat_kw(p, "BY") {
			p_fail(p, .Syntax, "expected BY after GROUP", p.cur)
			return nil
		}
		gexprs := make([dynamic]^Expr, 0, 4, p.alloc)
		for p.err.kind == .None {
			ge := parse_expr(p)
			if p.err.kind != .None {
				return nil
			}
			if _, err := append(&gexprs, ge); err != nil {
				p_fail(p, .Memory, "out of memory", p.cur)
				return nil
			}
			if p.cur.kind == .Comma {
				p_advance(p)
				continue
			}
			break
		}
		stmt.group_by = gexprs[:]
	}

	// Optional HAVING clause
	if p_eat_kw(p, "HAVING") {
		stmt.having = parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
	}

	// Optional ORDER BY clause
	if p_eat_kw(p, "ORDER") {
		if !p_eat_kw(p, "BY") {
			p_fail(p, .Syntax, "expected BY after ORDER", p.cur)
			return nil
		}
		oitems := make([dynamic]Order_Item, 0, 4, p.alloc)
		for p.err.kind == .None {
			otok := p.cur
			oe := parse_expr(p)
			if p.err.kind != .None {
				return nil
			}
			oi := Order_Item{expr = oe, offset = int(otok.lo)}
			if p_eat_kw(p, "DESC") {
				oi.desc = true
			} else {
				_ = p_eat_kw(p, "ASC")
			}
			if p_eat_kw(p, "NULLS") {
				if p_eat_kw(p, "FIRST") {
					oi.nulls_first = true
				} else if p_eat_kw(p, "LAST") {
					oi.nulls_first = false
				} else {
					p_fail(p, .Syntax, "expected FIRST or LAST after NULLS", p.cur)
					return nil
				}
			}
			if _, err := append(&oitems, oi); err != nil {
				p_fail(p, .Memory, "out of memory", otok)
				return nil
			}
			if p.cur.kind == .Comma {
				p_advance(p)
				continue
			}
			break
		}
		stmt.order_by = oitems[:]
	}

	// Optional LIMIT / OFFSET (either order)
	for _ in 0 ..< 2 {
		if !stmt.has_limit && p_eat_kw(p, "LIMIT") {
			n, ok := parse_nonneg_int(p, "LIMIT")
			if !ok {
				return nil
			}
			stmt.limit = n
			stmt.has_limit = true
			continue
		}
		if !stmt.has_offset && p_eat_kw(p, "OFFSET") {
			n, ok := parse_nonneg_int(p, "OFFSET")
			if !ok {
				return nil
			}
			stmt.offset = n
			stmt.has_offset = true
			continue
		}
		break
	}

	return stmt
}

@(private = "file")
parse_nonneg_int :: proc(p: ^Parser, clause: string) -> (i64, bool) {
	tok := p.cur
	if tok.kind != .Int {
		msg := "LIMIT expects a non-negative integer" if clause == "LIMIT" else "OFFSET expects a non-negative integer"
		p_fail(p, .Syntax, msg, tok)
		return 0, false
	}
	p_advance(p)
	n, ok := strconv.parse_i64_of_base(token_raw(p.src, tok), 10)
	if !ok || n < 0 {
		msg := "invalid LIMIT integer" if clause == "LIMIT" else "invalid OFFSET integer"
		p_fail(p, .Syntax, msg, tok)
		return 0, false
	}
	return n, true
}

@(private = "file")
try_parse_join_kind :: proc(p: ^Parser) -> (Join_Kind, bool) {
	if p_eat_kw(p, "JOIN") {
		return .Inner, true
	}
	if p_eat_kw(p, "INNER") {
		if !p_eat_kw(p, "JOIN") {
			p_fail(p, .Syntax, "expected JOIN after INNER", p.cur)
			return .Inner, false
		}
		return .Inner, true
	}
	if p_eat_kw(p, "LEFT") {
		if p_eat_kw(p, "SEMI") {
			if !p_eat_kw(p, "JOIN") {
				p_fail(p, .Syntax, "expected JOIN after LEFT SEMI", p.cur)
				return .Semi, false
			}
			return .Semi, true
		}
		if p_eat_kw(p, "ANTI") {
			if !p_eat_kw(p, "JOIN") {
				p_fail(p, .Syntax, "expected JOIN after LEFT ANTI", p.cur)
				return .Anti, false
			}
			return .Anti, true
		}
		_ = p_eat_kw(p, "OUTER")
		if !p_eat_kw(p, "JOIN") {
			p_fail(p, .Syntax, "expected JOIN after LEFT", p.cur)
			return .Left, false
		}
		return .Left, true
	}
	if p_eat_kw(p, "RIGHT") {
		_ = p_eat_kw(p, "OUTER")
		if !p_eat_kw(p, "JOIN") {
			p_fail(p, .Syntax, "expected JOIN after RIGHT", p.cur)
			return .Right, false
		}
		return .Right, true
	}
	if p_eat_kw(p, "FULL") {
		_ = p_eat_kw(p, "OUTER")
		if !p_eat_kw(p, "JOIN") {
			p_fail(p, .Syntax, "expected JOIN after FULL", p.cur)
			return .Full, false
		}
		return .Full, true
	}
	if p_eat_kw(p, "CROSS") {
		if !p_eat_kw(p, "JOIN") {
			p_fail(p, .Syntax, "expected JOIN after CROSS", p.cur)
			return .Cross, false
		}
		return .Cross, true
	}
	if p_eat_kw(p, "SEMI") {
		if !p_eat_kw(p, "JOIN") {
			p_fail(p, .Syntax, "expected JOIN after SEMI", p.cur)
			return .Semi, false
		}
		return .Semi, true
	}
	if p_eat_kw(p, "ANTI") {
		if !p_eat_kw(p, "JOIN") {
			p_fail(p, .Syntax, "expected JOIN after ANTI", p.cur)
			return .Anti, false
		}
		return .Anti, true
	}
	return .Inner, false
}

@(private = "file")
p_parse_optional_col_aliases :: proc(p: ^Parser) -> (cols: []string) {
	if p.cur.kind != .LParen {
		return nil
	}
	p_advance(p)
	list := make([dynamic]string, 0, 2, p.alloc)
	for p.err.kind == .None {
		c, cok := p_read_ident(p)
		if !cok {
			return nil
		}
		if _, aerr := append(&list, c); aerr != nil {
			p_fail(p, .Memory, "out of memory", p.cur)
			return nil
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	if len(list) == 0 {
		p_fail(p, .Syntax, "column alias list cannot be empty", p.cur)
		return nil
	}
	if !p_expect(p, .RParen, "expected ')' after column alias list") {
		return nil
	}
	return list[:]
}

@(private = "file")
compile_sql_embed :: proc(
	p: ^Parser,
	tilde_tok: Token,
	lang_tok: Token,
	lit_tok: Token,
	decoded_src: string,
	mode: query.Embed_Mode,
) -> (idx: int, ok: bool) {
	tag := token_raw(p.src, lang_tok)
	lang, is_fmt, lang_ok := query.embed_lang_from_tag(tag, case_insensitive = true)
	if is_fmt {
		p_fail(p, .Semantic, "embedded ~ tag names a data format, not a query language; use --from/--to or a source argument", tilde_tok)
		return -1, false
	}
	if !lang_ok {
		p_fail(p, .Semantic, "unknown embedded query language; expected ~sql, ~jq, ~jsonpath, or ~css", tilde_tok)
		return -1, false
	}
	ep, cerr := query.compile_embed(p.opts.embed, lang, {
		src             = decoded_src,
		mode            = mode,
		embed_depth     = p.opts.embed_depth,
		max_embed_depth = p.opts.max_embed_depth,
		max_depth       = p.max_depth,
		aux_names       = p.opts.aux_names,
		visible_vars    = p.opts.visible_vars,
		allocator       = p.backing,
	})
	if cerr.kind != .None {
		defer query.destroy_embed_compile_error(&cerr)
		ek: Error_Kind = .Syntax
		switch cerr.kind {
		case .None:
		case .Unsupported_Lang, .Semantic: ek = .Semantic
		case .Syntax:                      ek = .Syntax
		case .Depth:                       ek = .Depth
		case .Memory:                      ek = .Memory
		}
		if p.err.kind == .None {
			msg, merr := clone_str(cerr.message, p.backing)
			if merr != nil {
				p_fail(p, .Memory, "out of memory", lit_tok)
				return -1, false
			}
			// Map inner byte offset onto the outer literal token span (`lit_tok.lo` is already past the opening quote).
			outer_off := int(lit_tok.lo) + max(cerr.offset, 0)
			if outer_off > int(lit_tok.hi) {
				outer_off = int(lit_tok.lo)
			}
			p.err = {
				kind          = ek,
				offset        = outer_off,
				message       = msg,
				message_owned = len(msg) > 0,
				allocator     = p.backing,
			}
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
	path := make([dynamic]tape.Step, 0, 2, p.alloc)
	for p.cur.kind == .Dot {
		p_advance(p)
		seg, sok := p_read_ident(p)
		if !sok {
			return nil
		}
		if _, perr := append(&path, tape.Step(tape.Name(seg))); perr != nil {
			p_fail(p, .Memory, "out of memory", p.cur)
			return nil
		}
	}
	tr.path = path[:]
	return tr
}

@(private = "file")
parse_table_ref :: proc(p: ^Parser) -> Table_Ref {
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
		col_aliases := p_parse_optional_col_aliases(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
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

	// 2. Table-valued embedded query: `~<lang>('query' [, source]) [[AS] alias]`
	if p.cur.kind == .Tilde {
		tilde_tok := p_advance(p)
		lang_tok := p.cur
		if lang_tok.kind != .Ident || lang_tok.lo != tilde_tok.hi {
			p_fail(p, .Syntax, "unary '~' is reserved for embedded ~<lang>(...) queries", tilde_tok)
			return {cte_idx = -1, embed_idx = -1}
		}
		p_advance(p)
		if !p_expect(p, .LParen, "expected '(' after embedded query language tag") {
			return {cte_idx = -1, embed_idx = -1}
		}
		lit_tok := p.cur
		if lit_tok.kind != .String {
			p_fail(p, .Syntax, "embedded query must be a constant single-quoted string literal", lit_tok)
			return {cte_idx = -1, embed_idx = -1}
		}
		p_advance(p)
		decoded, derr := decode_quoted_owned(p.src, lit_tok, p.alloc)
		if derr != nil {
			p_fail(p, .Memory, "out of memory", lit_tok)
			return {cte_idx = -1, embed_idx = -1}
		}
		src_ref: ^Table_Ref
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
		eidx, eok := compile_sql_embed(p, tilde_tok, lang_tok, lit_tok, decoded, .Stream)
		if !eok {
			return {cte_idx = -1, embed_idx = -1}
		}
		alias, has_alias := p_parse_optional_alias(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
		}
		col_aliases := p_parse_optional_col_aliases(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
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
		col_aliases := p_parse_optional_col_aliases(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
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
	path := make([dynamic]tape.Step, 0, 2, p.alloc)
	last_name := base_name
	for p.cur.kind == .Dot {
		p_advance(p)
		seg, sok := p_read_ident(p)
		if !sok {
			return {cte_idx = -1, embed_idx = -1}
		}
		if _, aerr := append(&path, tape.Step(tape.Name(seg))); aerr != nil {
			p_fail(p, .Memory, "out of memory", p.cur)
			return {cte_idx = -1, embed_idx = -1}
		}
		last_name = seg
	}
	alias, has_alias := p_parse_optional_alias(p)
	if p.err.kind != .None {
		return {cte_idx = -1, embed_idx = -1}
	}
	return {
		source    = .Aux if is_param else .Main,
		name      = base_name,
		alias     = alias if has_alias else last_name,
		has_alias = has_alias,
		path      = path[:],
		is_param  = is_param,
		cte_idx   = -1,
		embed_idx = -1,
		offset    = int(tok.lo),
	}
}

// ---- Expression Parsing (Precedence Climbing) ----

@(private = "file")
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

@(private = "file")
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
		// Fold unary sign directly into numeric literal constants so `WHERE x > -5` exposes a constant literal for hints,
		// and `-9223372036854775808` folds cleanly to exact `min(i64)`.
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

@(private = "file")
parse_cast_type :: proc(p: ^Parser) -> (Cast_Type, bool) {
	tok := p.cur
	if tok.kind != .Ident {
		p_fail(p, .Syntax, "expected type name (INT, FLOAT, TEXT, BOOL)", tok)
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
		// Consume optional VARCHAR(N) length specifier gracefully.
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
	}
	p_fail(p, .Syntax, "unsupported CAST target type (supported: INT, FLOAT, TEXT, BOOL)", tok)
	return .Int, false
}

@(private = "file")
classify_func :: proc "contextless" (name: string) -> Func_Kind {
	switch {
	case ascii_eq_fold(name, "COALESCE"):                                      return .Coalesce
	case ascii_eq_fold(name, "NULLIF"):                                        return .Nullif
	case ascii_eq_fold(name, "IFNULL"):                                        return .Ifnull
	case ascii_eq_fold(name, "GREATEST"):                                      return .Greatest
	case ascii_eq_fold(name, "LEAST"):                                         return .Least
	case ascii_eq_fold(name, "LOWER"), ascii_eq_fold(name, "LCASE"):           return .Lower
	case ascii_eq_fold(name, "UPPER"), ascii_eq_fold(name, "UCASE"):           return .Upper
	case ascii_eq_fold(name, "LENGTH"), ascii_eq_fold(name, "CHAR_LENGTH"),
	     ascii_eq_fold(name, "CHARACTER_LENGTH"), ascii_eq_fold(name, "JSON_LENGTH"),
	     ascii_eq_fold(name, "ARRAY_LENGTH"):
		return .Length
	case ascii_eq_fold(name, "SUBSTR"), ascii_eq_fold(name, "SUBSTRING"):      return .Substr
	case ascii_eq_fold(name, "TRIM"):                                          return .Trim
	case ascii_eq_fold(name, "LTRIM"):                                         return .Ltrim
	case ascii_eq_fold(name, "RTRIM"):                                         return .Rtrim
	case ascii_eq_fold(name, "CONCAT"):                                        return .Concat
	case ascii_eq_fold(name, "CONCAT_WS"):                                     return .Concat_Ws
	case ascii_eq_fold(name, "REPLACE"):                                       return .Replace
	case ascii_eq_fold(name, "SPLIT_PART"):                                    return .Split_Part
	case ascii_eq_fold(name, "STARTS_WITH"):                                   return .Starts_With
	case ascii_eq_fold(name, "ENDS_WITH"):                                     return .Ends_With
	case ascii_eq_fold(name, "CONTAINS"):                                      return .Contains
	case ascii_eq_fold(name, "LEFT"):                                          return .Left_Str
	case ascii_eq_fold(name, "RIGHT"):                                         return .Right_Str
	case ascii_eq_fold(name, "INSTR"), ascii_eq_fold(name, "STRPOS"):          return .Instr
	case ascii_eq_fold(name, "ABS"):                                           return .Abs
	case ascii_eq_fold(name, "ROUND"):                                         return .Round
	case ascii_eq_fold(name, "FLOOR"):                                         return .Floor
	case ascii_eq_fold(name, "CEIL"), ascii_eq_fold(name, "CEILING"):          return .Ceil
	case ascii_eq_fold(name, "MOD"):                                           return .Mod
	case ascii_eq_fold(name, "POWER"), ascii_eq_fold(name, "POW"):             return .Power
	case ascii_eq_fold(name, "SQRT"):                                          return .Sqrt
	case ascii_eq_fold(name, "LN"):                                            return .Ln
	case ascii_eq_fold(name, "LOG10"):                                         return .Log10
	case ascii_eq_fold(name, "SIGN"):                                          return .Sign
	case ascii_eq_fold(name, "TYPEOF"), ascii_eq_fold(name, "JSON_TYPE"):      return .Typeof
	case ascii_eq_fold(name, "JSON_KEYS"):                                     return .Json_Keys
	case ascii_eq_fold(name, "ARRAY_CONTAINS"):                                return .Array_Contains
	case ascii_eq_fold(name, "DATE_PART"):                                     return .Date_Part
	case ascii_eq_fold(name, "DATE_TRUNC"):                                    return .Date_Trunc
	case ascii_eq_fold(name, "EPOCH_SECONDS"), ascii_eq_fold(name, "EPOCH"):   return .Epoch_Seconds
	case ascii_eq_fold(name, "TO_TIMESTAMP"):                                  return .To_Timestamp
	case ascii_eq_fold(name, "COUNT"):                                         return .Count
	case ascii_eq_fold(name, "SUM"):                                           return .Sum
	case ascii_eq_fold(name, "AVG"):                                           return .Avg
	case ascii_eq_fold(name, "MIN"):                                           return .Min
	case ascii_eq_fold(name, "MAX"):                                           return .Max
	case ascii_eq_fold(name, "ARRAY_AGG"):                                     return .Array_Agg
	case ascii_eq_fold(name, "STRING_AGG"):                                    return .String_Agg
	}
	return .Unknown
}

@(private = "file")
parse_expr_embed :: proc(p: ^Parser, mode: query.Embed_Mode, kind: Expr_Kind) -> ^Expr {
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
	eidx, eok := compile_sql_embed(p, tilde_tok, lang_tok, lit_tok, decoded, mode)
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

@(private = "file")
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

@(private = "file")
parse_primary :: proc(p: ^Parser) -> ^Expr {
	tok := p.cur
	if tok.kind == .Tilde {
		return parse_expr_embed(p, .Scalar, .Embed)
	}
	if tok.kind == .LParen {
		p_advance(p)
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
			if p.cur.kind != .Tilde {
				p_fail(p, .Syntax, "ARRAY(...) / EXISTS(...) expects an embedded ~<lang>(...) call", p.cur)
				return nil
			}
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
	}

	if tok.kind == .Ident {
		raw := token_raw(p.src, tok)
		if is_clause_kw(raw) || ascii_eq_fold(raw, "SELECT") || ascii_eq_fold(raw, "WITH") ||
			ascii_eq_fold(raw, "AS") || ascii_eq_fold(raw, "AND") || ascii_eq_fold(raw, "OR") ||
			ascii_eq_fold(raw, "NOT") || ascii_eq_fold(raw, "WHEN") || ascii_eq_fold(raw, "THEN") ||
			ascii_eq_fold(raw, "ELSE") || ascii_eq_fold(raw, "END") || ascii_eq_fold(raw, "BY") {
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

@(private = "file")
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

@(private = "file")
parse_call :: proc(p: ^Parser) -> ^Expr {
	tok := p.cur
	name, nok := p_read_ident(p)
	if !nok {
		return nil
	}
	fk := classify_func(name)
	if fk == .Unknown {
		p_fail(p, .Semantic, "unknown SQL function", tok)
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
	if p_is_kw(p, "OVER") {
		p_fail(p, .Syntax, "window functions (OVER) are not supported", p.cur)
		return nil
	}
	if !validate_func_arity(p, fk, len(args), star, tok) {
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
	})
}

@(private = "file")
validate_func_arity :: proc(p: ^Parser, fk: Func_Kind, argc: int, star: bool, tok: Token) -> bool {
	min_a, max_a := 1, 1
	switch fk {
	case .Unknown:
		return false
	case .Coalesce, .Concat, .Greatest, .Least:
		min_a, max_a = 1, 64
	case .Concat_Ws:
		min_a, max_a = 2, 64
	case .Nullif, .Ifnull, .Starts_With, .Ends_With, .Contains, .Left_Str, .Right_Str,
	     .Instr, .Mod, .Power, .Array_Contains, .Date_Part, .Date_Trunc:
		min_a, max_a = 2, 2
	case .Replace, .Split_Part:
		min_a, max_a = 3, 3
	case .Lower, .Upper, .Length, .Abs, .Floor, .Ceil, .Sqrt, .Ln, .Log10, .Sign,
	     .Typeof, .Json_Keys, .Epoch_Seconds, .To_Timestamp:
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
	case .Sum, .Avg, .Min, .Max, .Array_Agg:
		min_a, max_a = 1, 1
	case .String_Agg:
		min_a, max_a = 2, 2
	}
	if argc < min_a || argc > max_a {
		p_fail(p, .Semantic, "wrong number of arguments for SQL function", tok)
		return false
	}
	return true
}

@(private = "file")
parse_path_expr :: proc(p: ^Parser) -> ^Expr {
	tok := p.cur
	first, ok := p_read_ident(p)
	if !ok {
		return nil
	}
	parts := make([dynamic]Path_Part, 0, 4, p.alloc)
	if _, aerr := append(&parts, Path_Part{kind = .Name, name = first}); aerr != nil {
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
			seg, sok := p_read_ident(p)
			if !sok {
				return nil
			}
			if _, aerr := append(&parts, Path_Part{kind = .Name, name = seg}); aerr != nil {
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

// Formats a compile error message cleanly for caller/CLI display.
@(private)
default_col_name :: proc(item: Select_Item, idx: int, alloc: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if item.has_alias {
		return item.alias, nil
	}
	if item.kind == .Expr && item.expr != nil {
		e := item.expr
		if e.kind == .Path && len(e.parts) > 0 {
			for i := len(e.parts) - 1; i >= 0; i -= 1 {
				if e.parts[i].kind == .Name {
					return e.parts[i].name, nil
				}
			}
		}
		if e.kind == .Call {
			#partial switch e.func_kind {
			case .Count:      return "count", nil
			case .Sum:        return "sum", nil
			case .Avg:        return "avg", nil
			case .Min:        return "min", nil
			case .Max:        return "max", nil
			case .Array_Agg:  return "array_agg", nil
			case .String_Agg: return "string_agg", nil
			}
		}
	}
	num_buf: [24]u8
	num_s := strconv.write_int(num_buf[:], i64(idx + 1), 10)
	buf: [32]u8
	copy(buf[:3], "col")
	copy(buf[3:3 + len(num_s)], num_s)
	return clone_str(string(buf[:3 + len(num_s)]), alloc)
}
