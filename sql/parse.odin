package sql

import "base:runtime"
import "core:mem"
import "core:strconv"
import "stury:lib/query"

// Bounded-depth recursive-descent SQL parser and compiler entry point (`compile`, `parse_query`, `parse_select`).
// Table/JOIN/embed source parsing lives in `parse_table.odin`; expression parsing lives in `parse_expr.odin` and `parse_call.odin`.

// Compiles a SQL `SELECT` (optionally prefixed with `WITH ...`) query into an immutable `^Program`,
// including `query.Plan` demand analysis and engine hints. Caller frees with `destroy_program(prog)`.
@(require_results)
compile :: proc(src: string, opts := Compile_Options{}, allocator := context.allocator) -> (prog: ^Program, err: Compile_Error) {
	p_obj, aerr := new(Program, allocator)
	if aerr != nil || p_obj == nil {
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

@(private)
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

@(private)
p_fail :: proc(p: ^Parser, kind: Error_Kind, msg: string, tok: Token) {
	if p.err.kind == .None {
		p.err = {kind = kind, offset = int(tok.lo), message = msg}
	}
}

@(private)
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

@(private)
p_peek :: proc(p: ^Parser) -> Token {
	if !p.has_peek {
		p.peek = lexer_next(&p.lex)
		p.has_peek = true
	}
	return p.peek
}

@(private)
p_is_kw :: #force_inline proc "contextless" (p: ^Parser, kw: string) -> bool {
	return token_is_kw(p.src, p.cur, kw)
}

@(private)
p_eat_kw :: proc(p: ^Parser, kw: string) -> bool {
	if p_is_kw(p, kw) {
		p_advance(p)
		return true
	}
	return false
}

@(private)
p_expect :: proc(p: ^Parser, kind: Token_Kind, msg: string) -> bool {
	if p.cur.kind != kind {
		p_fail(p, .Syntax, msg, p.cur)
		return false
	}
	p_advance(p)
	return true
}

@(private)
p_enter :: proc(p: ^Parser) -> bool {
	p.depth += 1
	if p.depth > p.max_depth {
		p_fail(p, .Depth, "maximum nesting depth exceeded", p.cur)
		return false
	}
	return true
}

@(private)
p_leave :: #force_inline proc "contextless" (p: ^Parser) {
	p.depth -= 1
}

@(private)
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

@(private)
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

@(private)
is_clause_kw :: proc "contextless" (s: string) -> bool {
	switch len(s) {
	case 2:
		return ascii_eq_fold(s, "ON") || ascii_eq_fold(s, "OR") || ascii_eq_fold(s, "AS")
	case 3:
		return ascii_eq_fold(s, "SET") || ascii_eq_fold(s, "END") || ascii_eq_fold(s, "AND") || ascii_eq_fold(s, "ASC")
	case 4:
		return ascii_eq_fold(s, "FROM") || ascii_eq_fold(s, "JOIN") || ascii_eq_fold(s, "LEFT") ||
			ascii_eq_fold(s, "FULL") || ascii_eq_fold(s, "SEMI") || ascii_eq_fold(s, "ANTI") ||
			ascii_eq_fold(s, "INTO") || ascii_eq_fold(s, "WHEN") || ascii_eq_fold(s, "THEN") ||
			ascii_eq_fold(s, "ELSE") || ascii_eq_fold(s, "DESC") || ascii_eq_fold(s, "WITH")
	case 5:
		return ascii_eq_fold(s, "WHERE") || ascii_eq_fold(s, "GROUP") || ascii_eq_fold(s, "ORDER") ||
			ascii_eq_fold(s, "LIMIT") || ascii_eq_fold(s, "INNER") || ascii_eq_fold(s, "RIGHT") ||
			ascii_eq_fold(s, "CROSS") || ascii_eq_fold(s, "OUTER") || ascii_eq_fold(s, "USING") ||
			ascii_eq_fold(s, "UNION") || ascii_eq_fold(s, "NULLS")
	case 6:
		return ascii_eq_fold(s, "HAVING") || ascii_eq_fold(s, "OFFSET") ||
			ascii_eq_fold(s, "EXCEPT") || ascii_eq_fold(s, "VALUES")
	case 7:
		return ascii_eq_fold(s, "LATERAL")
	case 9:
		return ascii_eq_fold(s, "INTERSECT")
	}
	return false
}

@(private)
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

@(private)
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
parse_select_items :: proc(p: ^Parser) -> []Select_Item {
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
	return items[:]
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

	stmt.items = parse_select_items(p)
	if p.err.kind != .None {
		return nil
	}

	if p_eat_kw(p, "FROM") {
		stmt.has_from = true
		stmt.from = parse_table_ref(p)
		if p.err.kind != .None {
			return nil
		}
	} else {
		stmt.from = {source = .Main, name = "_", alias = "_", cte_idx = -1, embed_idx = -1}
	}

	stmt.joins = parse_join_clauses(p, stmt.has_from)
	if p.err.kind != .None {
		return nil
	}

	if p_eat_kw(p, "WHERE") {
		stmt.where_expr = parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
	}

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

	if p_eat_kw(p, "HAVING") {
		stmt.having = parse_expr(p)
		if p.err.kind != .None {
			return nil
		}
	}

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
