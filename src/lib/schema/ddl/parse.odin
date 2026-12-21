// SQL DDL core parser state, statement dispatch, `ALTER TABLE`, `CREATE TYPE ... AS ENUM`, and statement skipping.
package ddl

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/kernel"

@(private)
Parser :: struct {
	src:        []u8,
	lex:        Lexer,
	statement:  kernel.Byte_Set, // `STATEMENT_BYTES`
	cur:        Token,
	peek_tok:   Token,
	has_peek:   bool,
	a:          runtime.Allocator,
	err_alloc:  runtime.Allocator,
	exprs:      [dynamic]Expr,
	tables:     [dynamic]Table_Def,
	enums:         [dynamic]Enum_Type_Def,
	enum_index:    map[string]i32,
	table_index:   map[string]i32, // `name`, `schema.name`, and `.name` (for bare tables) in lower case
	table_indexed: int,
	expr_ops:      [dynamic]Op_Entry,
	expr_vals:  [dynamic]Expr_Index,
	table:      string, // the table being read, which errors name
	err:        Error,
}

@(private)
p_advance :: proc(p: ^Parser) -> Token {
	prev := p.cur
	if p.has_peek {
		p.cur = p.peek_tok
		p.has_peek = false
	} else {
		p.cur = lexer_next(&p.lex)
	}
	if p.cur.kind == .Error && p.err.kind == .None {
		msg := p.lex.err_msg if p.lex.err_msg != "" else "lexical error in SQL DDL"
		p_fail(p, .Syntax, msg, p.cur)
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
p_fail :: proc(p: ^Parser, kind: Error_Kind, msg: string, tok: Token, table := "", column := "") {
	if p.err.kind == .None {
		p.err = make_error(kind, msg, p.err_alloc, p.src, tok.lo, table if table != "" else p.table, column)
	}
}

@(private)
p_oom :: proc(p: ^Parser) {
	p_fail(p, .No_Memory, "out of memory", p.cur)
}

@(private)
p_push :: proc(p: ^Parser, arr: ^[dynamic]$T, val: T) -> bool {
	if _, err := append(arr, val); err != nil {
		p_oom(p)
		return false
	}
	return true
}

@(private)
p_is_kw :: proc "contextless" (p: ^Parser, kw: string) -> bool {
	return token_is_kw(p.src, p.cur, kw)
}

@(private)
p_is_any_kw :: proc "contextless" (p: ^Parser, kws: ..string) -> bool {
	return token_is_any_kw(p.src, p.cur, ..kws)
}

@(private)
p_peek_any_kw :: proc(p: ^Parser, kws: ..string) -> bool {
	return token_is_any_kw(p.src, p_peek(p), ..kws)
}

@(private)
token_is_any_kw :: proc "contextless" (src: []u8, tok: Token, kws: ..string) -> bool {
	if tok.kind != .Ident {
		return false
	}
	raw := token_raw(src, tok)
	for kw in kws {
		if ascii_eq_upper(raw, kw) {
			return true
		}
	}
	return false
}

// Skips tokens up to what ends a clause outside parentheses: `stop`, a `;`, or the `)` that closes an enclosing one.
@(private)
skip_to :: proc(p: ^Parser, $stop: proc(p: ^Parser) -> bool) {
	for depth := 0; p.cur.kind != .Eof && p.cur.kind != .Semi && p.err.kind == .None; {
		if p.cur.kind == .LParen {
			depth += 1
		} else if p.cur.kind == .RParen {
			if depth == 0 {
				return
			}
			depth -= 1
		} else if depth == 0 && stop(p) {
			return
		}
		p_advance(p)
	}
}

// A constraint's tail, up to the `,` or `)` after it.
@(private)
skip_constraint_tail :: proc(p: ^Parser) {
	skip_to(p, proc(p: ^Parser) -> bool { return p.cur.kind == .Comma })
}

// A default's expression, up to the next column constraint.
@(private)
skip_default_expr_tail :: proc(p: ^Parser) {
	skip_to(p, proc(p: ^Parser) -> bool { return p.cur.kind == .Comma || is_col_constraint_kw(p) })
}

// Skips an optional `[schema.]name` identifier (also accepting a string literal when `allow_string`).
@(private)
skip_qualified_name :: proc(p: ^Parser, allow_string := false) -> bool {
	if p.cur.kind != .Ident && p.cur.kind != .Quoted_Ident && !(allow_string && p.cur.kind == .String) {
		return false
	}
	p_advance(p)
	if p.cur.kind == .Dot {
		p_advance(p)
		if p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident {
			p_advance(p)
		}
	}
	return true
}

@(private)
join_qualified :: proc(p: ^Parser, schema_name, name: string) -> (string, bool) {
	if schema_name == "" {
		return name, true
	}
	joined, jerr := strings.concatenate({schema_name, ".", name}, p.a)
	if jerr != nil {
		p_oom(p)
		return "", false
	}
	return joined, true
}

@(private = "file")
p_map_put :: proc(p: ^Parser, m: ^map[string]i32, text: string, val: i32, keep_first := false) -> bool {
	if text == "" {
		return true
	}
	key, kerr := folded(text, nil, p.a)
	if kerr != nil {
		p_oom(p)
		return false
	}
	if keep_first && key in m^ {
		return true
	}
	if _, merr := map_insert(m, key, val); merr != nil {
		p_oom(p)
		return false
	}
	return true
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
p_eat_any_kw :: proc(p: ^Parser, kws: ..string) -> bool {
	if p_is_any_kw(p, ..kws) {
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
p_read_ident :: proc(p: ^Parser) -> (string, bool) {
	if p.cur.kind == .Ident {
		return token_raw(p.src, p_advance(p)), true
	}
	if p.cur.kind == .Quoted_Ident {
		dec, err := decode_quoted(p.src, p_advance(p), p.a)
		if err != nil {
			p_oom(p)
			return "", false
		}
		return dec, true
	}
	return "", false
}

@(private)
p_read_string :: proc(p: ^Parser) -> (string, bool) {
	if p.cur.kind != .String {
		return "", false
	}
	dec, err := decode_quoted(p.src, p_advance(p), p.a)
	if err != nil {
		p_oom(p)
		return "", false
	}
	return dec, true
}

@(private)
p_read_qualified_name :: proc(p: ^Parser) -> (schema_name, name: string, ok: bool) {
	first, ok1 := p_read_ident(p)
	if !ok1 {
		return "", "", false
	}
	if p.cur.kind == .Dot {
		p_advance(p)
		second, ok2 := p_read_ident(p)
		if !ok2 {
			p_fail(p, .Syntax, "expected identifier after '.'", p.cur)
			return "", "", false
		}
		return first, second, true
	}
	return "", first, true
}

@(private)
p_expr :: proc(p: ^Parser, tok: Token, e: Expr) -> Expr_Index {
	e := e
	e.offset = tok.lo
	if !p_push(p, &p.exprs, e) {
		return NO_EXPR
	}
	return Expr_Index(len(p.exprs) - 1)
}

@(private)
p_unsupported :: proc(p: ^Parser, tok: Token) -> Expr_Index {
	return p_expr(p, tok, Expr{kind = .Unsupported})
}

// Whether `data` looks like SQL DDL (for extensionless stdin sniffing): skips a UTF-8 BOM, whitespace, and SQL
// comments, rejects JSON/XML/YAML shapes, and detects top-level `CREATE [modifiers] TABLE|TYPE` via `Lexer`.
@(require_results)
looks_like_ddl :: proc "contextless" (data: []u8) -> bool {
	if u64(len(data)) > u64(max(u32)) { return false }
	lex: Lexer
	lexer_init(&lex, data)
	for lex.pos < len(data) && is_ws(data[lex.pos]) { lex.pos += 1 }
	if lex.pos + 2 < len(data) && data[lex.pos] == '-' && data[lex.pos + 1] == '-' && data[lex.pos + 2] == '-' &&
		(lex.pos + 3 == len(data) || is_ws(data[lex.pos + 3])) {
		return false
	}
	if skip_ws_and_comments(&lex) >= 0 || lex.pos >= len(data) { return false }
	if first := data[lex.pos]; first == '{' || first == '[' || first == '<' || first == '"' {
		return false
	}
	depth := 0
	after_create := false
	for {
		tok := lexer_next(&lex)
		if tok.kind == .Eof || tok.kind == .Error { return false }
		if tok.kind == .LParen { depth += 1; after_create = false; continue }
		if tok.kind == .RParen { if depth > 0 { depth -= 1 }; after_create = false; continue }
		if depth == 0 {
			if tok.kind == .Op {
				ch := data[tok.lo]
				if ch == '{' || (ch == ':' && (int(tok.hi) >= len(data) || is_ws(data[tok.hi]))) { return false }
			}
			if token_is_kw(data, tok, "CREATE") { after_create = true; continue }
			if after_create {
				if token_is_any_kw(data, tok, "TABLE", "TYPE") { return true }
				if token_is_any_kw(data, tok, "OR", "REPLACE", "GLOBAL", "LOCAL", "TEMPORARY", "TEMP", "UNLOGGED") { continue }
			}
		}
		after_create = false
	}
}

// Parses `src` into `out`, in place, as its lists and maps keep the address of its arena.
@(private, require_results)
parse_ddl :: proc(out: ^Parsed, src: []u8, allocator: runtime.Allocator) -> Error {
	if u64(len(src)) > u64(max(u32)) {
		return make_error(.Too_Large, "SQL DDL text past 4 GiB", allocator)
	}
	mem.dynamic_arena_init(&out.arena, allocator, allocator)
	out.arena_ready = true
	a := mem.dynamic_arena_allocator(&out.arena)

	p := Parser {
		statement  = kernel.byte_set(STATEMENT_BYTES),
		src        = src,
		a          = a,
		err_alloc  = allocator,
		exprs      = make([dynamic]Expr, a),
		tables     = make([dynamic]Table_Def, a),
		enums       = make([dynamic]Enum_Type_Def, a),
		enum_index  = make(map[string]i32, a),
		table_index = make(map[string]i32, a),
		expr_ops    = make([dynamic]Op_Entry, a),
		expr_vals  = make([dynamic]Expr_Index, a),
	}
	lexer_init(&p.lex, src)
	p_advance(&p)

	for p.cur.kind != .Eof && p.err.kind == .None {
		p.table = ""
		if p.cur.kind == .Semi {
			p_advance(&p)
		} else if p_is_kw(&p, "CREATE") {
			parse_create(&p)
		} else if p_is_kw(&p, "ALTER") && p_peek_any_kw(&p, "TABLE") {
			p_advance(&p)
			p_advance(&p)
			parse_alter_table(&p)
		} else if p.cur.kind == .Op && p.src[p.cur.lo] == '\\' && !p.has_peek {
			// A psql meta-command, as `\restrict` in a pg_dump, runs to the end of its line.
			p.lex.pos = int(p.cur.lo)
			lexer_skip_line(&p.lex)
			p_advance(&p)
		} else if p_is_kw(&p, "COPY") {
			skip_copy(&p)
		} else {
			skip_statement(&p)
		}
	}

	// One primary key per table: inline marks, a table-level PRIMARY KEY, and
	// ALTER-added keys all count, so the three key derivations (meta, ext,
	// array checker) cannot disagree over two inline marks.
	for &tbl in p.tables {
		if p.err.kind != .None { break }
		pk_defs := 0
		for u in tbl.uniques {
			if u.primary { pk_defs += 1 }
		}
		for &col in tbl.columns {
			if !col.primary_key { continue }
			pk_defs += 1
			if pk_defs > 1 {
				p_fail(&p, .Syntax, "multiple primary keys defined for table", Token{lo = col.offset}, tbl.name, col.name)
				break
			}
		}
		if p.err.kind == .None && pk_defs > 1 {
			p_fail(&p, .Syntax, "multiple primary keys defined for table", Token{lo = tbl.offset}, tbl.name)
		}
	}

	if p.err.kind != .None {
		parsed_destroy(out)
		return p.err
	}
	out.src = src
	out.tables = p.tables[:]
	out.enums = p.enums[:]
	out.enum_index = p.enum_index
	out.exprs = p.exprs[:]
	return {}
}

@(private)
skip_statement :: proc(p: ^Parser) {
	if !p.has_peek && p.cur.kind != .Semi && p.cur.kind != .Eof && p.cur.kind != .Error {
		lexer_skip_statement(&p.lex, 1 if p.cur.kind == .LParen else 0, &p.statement)
		p_advance(p)
		return
	}
	depth := 0
	for p.cur.kind != .Eof && p.err.kind == .None {
		if p.cur.kind == .LParen {
			depth += 1
		} else if p.cur.kind == .RParen && depth > 0 {
			depth -= 1
		} else if p.cur.kind == .Semi && depth == 0 {
			p_advance(p)
			return
		}
		p_advance(p)
	}
}

@(private)
skip_open_parens :: proc(p: ^Parser, initial_depth: int) {
	depth := initial_depth
	for p.cur.kind != .Eof && depth > 0 && p.err.kind == .None {
		if p.cur.kind == .LParen {
			depth += 1
		} else if p.cur.kind == .RParen {
			depth -= 1
		}
		p_advance(p)
	}
}

@(private)
skip_balanced_parens :: proc(p: ^Parser) {
	if p.cur.kind == .LParen {
		p_advance(p)
		skip_open_parens(p, 1)
	}
}

// `COPY ... FROM stdin;` and its rows, which run to a line of `\.`.
@(private = "file")
skip_copy :: proc(p: ^Parser) {
	from_stdin := false
	prev_from := false
	for p.cur.kind != .Eof && p.cur.kind != .Semi && p.err.kind == .None {
		if prev_from && p_is_kw(p, "STDIN") {
			from_stdin = true
		}
		prev_from = p_is_kw(p, "FROM")
		p_advance(p)
	}
	if from_stdin && p.cur.kind == .Semi && !p.has_peek {
		lexer_skip_copy_rows(&p.lex)
	}
	p_advance(p)
}

// `ALTER TABLE [IF EXISTS] [ONLY] name`, after `ALTER TABLE`: the constraints it adds, and the defaults and `NOT NULL`
// it sets or drops, as a `pg_dump` writes them after its tables. Other actions are skipped.
@(private = "file")
parse_alter_table :: proc(p: ^Parser) {
	_ = p_eat_kw(p, "IF") && p_eat_kw(p, "EXISTS")
	_ = p_eat_kw(p, "ONLY")
	schema_name, name, ok := p_read_qualified_name(p)
	p.table = name
	tbl: ^Table_Def
	if ok {
		tbl = lookup_alter_table(p, schema_name, name)
	}
	for tbl != nil && p.err.kind == .None {
		if p_eat_kw(p, "ADD") && is_table_constraint_start(p) {
			parse_table_constraint(p, tbl)
		} else if p_eat_kw(p, "ALTER") {
			_ = p_eat_kw(p, "COLUMN")
			cname, cok := p_read_ident(p)
			col := table_column(tbl, cname) if cok else nil
			set := p_eat_kw(p, "SET")
			if !set && !p_eat_kw(p, "DROP") {
				col = nil
			}
			if col != nil && p_eat_kw(p, "DEFAULT") {
				col.has_default = set
				col.has_default_lit = false
			} else if col != nil && p_eat_kw(p, "NOT") && p_eat_kw(p, "NULL") {
				col.not_null = set
			}
		}
		skip_constraint_tail(p)
		if p.cur.kind != .Comma {
			break
		}
		p_advance(p)
	}
	skip_statement(p)
}

@(private = "file")
lookup_alter_table :: proc(p: ^Parser, schema_name, name: string) -> ^Table_Def {
	if len(p.tables) < INDEXED_COLUMNS {
		return find_table(p.tables[:], schema_name, name, allow_bare = true)
	}
	for p.table_indexed < len(p.tables) {
		i := p.table_indexed
		t := &p.tables[i]
		p.table_indexed += 1
		if !p_map_put(p, &p.table_index, t.name, i32(i), keep_first = true) {
			return nil
		}
		qual, qok := join_qualified(p, t.schema_name, t.name)
		if !qok {
			return nil
		}
		if t.schema_name != "" {
			if !p_map_put(p, &p.table_index, qual, i32(i), keep_first = true) {
				return nil
			}
		} else {
			bare, berr := strings.concatenate({".", t.name}, p.a)
			if berr != nil {
				p_oom(p)
				return nil
			}
			if !p_map_put(p, &p.table_index, bare, i32(i), keep_first = true) {
				return nil
			}
		}
	}
	buf: [256]u8 = ---
	if len(schema_name) + 1 + len(name) > len(buf) {
		return find_table(p.tables[:], schema_name, name, allow_bare = true)
	}
	if schema_name == "" {
		key, _ := folded(name, buf[:], {})
		if idx, found := p.table_index[key]; found {
			return &p.tables[idx]
		}
		return nil
	}
	n := copy(buf[:], schema_name)
	buf[n] = '.'
	n += 1
	n += copy(buf[n:], name)
	key, _ := folded(string(buf[:n]), buf[:], {})
	if idx, found := p.table_index[key]; found {
		return &p.tables[idx]
	}
	buf[0] = '.'
	copy(buf[1:], name)
	bkey, _ := folded(string(buf[:1 + len(name)]), buf[:], {})
	if idx, found := p.table_index[bkey]; found {
		return &p.tables[idx]
	}
	return nil
}

@(private = "file")
table_column :: proc(tbl: ^Table_Def, name: string) -> ^Column_Def {
	i := column_index(tbl, name)
	return &tbl.columns[i] if i >= 0 else nil
}

@(private)
add_column :: proc(p: ^Parser, tbl: ^Table_Def, cols: ^[dynamic]Column_Def, col: Column_Def) -> bool {
	tbl.columns = cols[:]
	if column_index(tbl, col.name) >= 0 {
		p_fail(p, .Duplicate_Column, "duplicate column name in CREATE TABLE", Token{lo = col.offset}, column = col.name)
		return false
	}
	if !p_push(p, cols, col) {
		return false
	}
	if len(cols) < INDEXED_COLUMNS {
		return true
	}
	if len(tbl.by_name) == 0 {
		bm, berr := make(map[string]i32, 2 * INDEXED_COLUMNS, p.a)
		if berr != nil {
			p_oom(p)
			return false
		}
		tbl.by_name = bm
	}
	for i in len(tbl.by_name) ..< len(cols) {
		if !p_map_put(p, &tbl.by_name, cols[i].name, i32(i)) {
			return false
		}
	}
	return true
}

@(private = "file")
parse_create :: proc(p: ^Parser) {
	p_advance(p) // CREATE
	_ = p_eat_kw(p, "OR") && p_eat_kw(p, "REPLACE")
	_ = p_eat_any_kw(p, "GLOBAL", "LOCAL")
	_ = p_eat_any_kw(p, "TEMPORARY", "TEMP", "UNLOGGED")

	if p_eat_kw(p, "TABLE") {
		parse_create_table(p)
	} else if p_eat_kw(p, "TYPE") {
		parse_create_type(p)
	} else {
		skip_statement(p)
	}
}

@(private)
parse_enum_values :: proc(p: ^Parser, col := "") -> ([]string, bool) {
	if !p_expect(p, .LParen, "expected '(' after ENUM") {
		return nil, false
	}
	vals := make([dynamic]string, p.a)
	for p.cur.kind != .RParen && p.cur.kind != .Eof && p.err.kind == .None {
		s, sok := p_read_string(p)
		if !sok {
			p_fail(p, .Syntax, "expected string literal in ENUM definition", p.cur, column = col)
			return nil, false
		}
		if !p_push(p, &vals, s) {
			return nil, false
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	if !p_expect(p, .RParen, "expected ')' after ENUM values") {
		return nil, false
	}
	return vals[:], true
}

@(private = "file")
parse_create_type :: proc(p: ^Parser) {
	schema_name, name, ok := p_read_qualified_name(p)
	if !ok || !p_eat_kw(p, "AS") || !p_eat_kw(p, "ENUM") {
		skip_statement(p)
		return
	}
	vals, vok := parse_enum_values(p)
	if !vok {
		return
	}
	if p.cur.kind == .Semi {
		p_advance(p)
	}
	at := i32(len(p.enums))
	if !p_push(p, &p.enums, Enum_Type_Def{schema_name = schema_name, name = name, values = vals}) {
		return
	}
	if !p_map_put(p, &p.enum_index, name, at, keep_first = true) {
		return
	}
	if schema_name != "" {
		qualified, qok := join_qualified(p, schema_name, name)
		if !qok || !p_map_put(p, &p.enum_index, qualified, at, keep_first = true) {
			return
		}
	}
}
