// SQL DDL AST, core parser state, statement dispatch, `ALTER TABLE`, `CREATE TYPE ... AS ENUM`, and statement skipping.
// Zero `core:os`, zero `core:mem/virtual`, zero `context.temp_allocator`, WASM-clean.
package ddl

import "base:runtime"
import "core:mem"
import "core:strings"

MAX_EXPR_DEPTH :: 128

@(private)
Expr_Index :: distinct i32
@(private)
NO_EXPR :: Expr_Index(-1)

@(private)
Sql_Type_Kind :: enum u8 {
	Unknown,
	TinyInt, SmallInt, MediumInt, Int, BigInt,
	SmallSerial, Serial, BigSerial,
	Float, Double, Numeric, Bool,
	Text, Varchar, Char,
	Uuid, Date, Time, Timestamp,
	Json, Bytes, Enum, Named,
}

@(private)
Sql_Type :: struct {
	kind:          Sql_Type_Kind,
	has_len:       bool,
	len:           u64,
	has_scale:     bool,
	scale:         u64,
	unsigned:      bool,
	is_array:      bool,
	zoned:         bool, // a time or timestamp with its time zone
	exact_integer: bool, // spelled `INTEGER` with no length, sign modifier, or array suffix (SQLite rowid alias)
	enum_values:   []string,
	named:         string,
	named_schema:  string,
}

@(private)
Literal_Kind :: enum u8 { Null, Bool, Integer, Decimal, String }

@(private)
Literal :: struct {
	kind:     Literal_Kind,
	bool_val: bool,
	int_val:  i64,
	text:     string,
}

@(private)
Cmp_Op :: enum u8 { Eq, Neq, Lt, Lte, Gt, Gte }

@(private)
Expr_Kind :: enum u8 {
	Ident, Literal, Length_Call, Compare, Between, In_List, Is_Null, Like, And, Or, Not, Unsupported,
}

@(private)
Expr :: struct {
	kind:       Expr_Kind,
	cmp:        Cmp_Op,
	negated:    bool,
	null_listed: bool, // an `IN` list held a NULL, which `literals` leaves out
	lhs:        Expr_Index,
	rhs:        Expr_Index,
	hi:         Expr_Index,
	ident:      string,
	table_qual: string,
	lit:        Literal,
	literals:   []Literal,
	pattern:    string,
	escape:     u8,
	offset:     u64,
}

Foreign_Key :: struct {
	name:        string,
	columns:     []string,
	ref_table:   string,
	ref_columns: []string,
}

@(private)
Unique_Constraint :: struct {
	name:    string,
	columns: []string,
	primary: bool,
}

@(private)
Column_Def :: struct {
	name:              string,
	type:              Sql_Type,
	not_null:          bool,
	explicit_not_null: bool,
	primary_key:       bool,
	pk_desc:           bool,
	unique:            bool,
	has_default:       bool,
	has_default_lit:   bool,
	default_lit:       Literal,
	checks:            []Expr_Index,
	references:        Maybe(Foreign_Key),
	offset:            u64,
}

@(private)
Table_Def :: struct {
	schema_name:  string,
	name:         string,
	columns:      []Column_Def,
	by_name:      map[string]i32, // each column's index by its name in lower case, once there are `INDEXED_COLUMNS`
	primary_key:  []string,
	uniques:      [dynamic]Unique_Constraint,
	foreign_keys: [dynamic]Foreign_Key,
	checks:       [dynamic]Expr_Index,
	offset:       u64,
}

@(private)
Enum_Type_Def :: struct {
	schema_name: string,
	name:        string,
	values:      []string,
}

@(private)
Parsed :: struct {
	src:         []u8, // the text the parse read, which offsets index
	tables:      []Table_Def,
	enums:       []Enum_Type_Def,
	enum_index:  map[string]i32, // each enum type's first index by its name and by `schema.name`, in lower case
	exprs:       []Expr,
	arena:       mem.Dynamic_Arena,
	arena_ready: bool,
}

@(private)
parsed_destroy :: proc(p: ^Parsed) {
	if p == nil {
		return
	}
	if p.arena_ready {
		mem.dynamic_arena_destroy(&p.arena)
	}
	p^ = {}
}

@(private)
Parser :: struct {
	src:       []u8,
	lex:       Lexer,
	cur:       Token,
	peek_tok:  Token,
	has_peek:  bool,
	a:         runtime.Allocator,
	err_alloc: runtime.Allocator,
	exprs:     [dynamic]Expr,
	tables:    [dynamic]Table_Def,
	enums:     [dynamic]Enum_Type_Def,
	enum_index: map[string]i32,
	table:     string, // the table being read, which errors name
	err:       Error,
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
		p.err = make_error(.Syntax, msg, p.err_alloc, p.src, u64(p.cur.lo))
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
		p.err = make_error(kind, msg, p.err_alloc, p.src, u64(tok.lo), table if table != "" else p.table, column)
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

@(private = "file")
token_is_any_kw :: proc "contextless" (src: []u8, tok: Token, kws: ..string) -> bool {
	if tok.kind != .Ident {
		return false
	}
	raw := token_raw(src, tok)
	for kw in kws {
		if ascii_eq_fold(raw, kw) {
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

// An expression the parser does not model, up to the `AND` or `OR` after it.
@(private)
skip_unsupported_atom :: proc(p: ^Parser) {
	skip_to(p, proc(p: ^Parser) -> bool { return p_is_any_kw(p, "AND", "OR") })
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
	e.offset = u64(tok.lo)
	if !p_push(p, &p.exprs, e) {
		return NO_EXPR
	}
	return Expr_Index(len(p.exprs) - 1)
}

@(private)
p_unsupported :: proc(p: ^Parser, tok: Token) -> Expr_Index {
	return p_expr(p, tok, Expr{kind = .Unsupported})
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
		src       = src,
		a         = a,
		err_alloc = allocator,
		exprs     = make([dynamic]Expr, a),
		tables    = make([dynamic]Table_Def, a),
		enums     = make([dynamic]Enum_Type_Def, a),
		enum_index = make(map[string]i32, a),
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
		lexer_skip_statement(&p.lex, 1 if p.cur.kind == .LParen else 0)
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
	for p.cur.kind != .Eof && p.cur.kind != .Semi && p.err.kind == .None {
		from_stdin ||= p_is_kw(p, "STDIN")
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
	for &t in p.tables {
		if ok && ascii_eq_fold(t.name, name) && (schema_name == "" || ascii_eq_fold(t.schema_name, schema_name)) {
			tbl = &t
		}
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
table_column :: proc(tbl: ^Table_Def, name: string) -> ^Column_Def {
	i := column_index(tbl, name)
	return &tbl.columns[i] if i >= 0 else nil
}

// The enum type `schema_name.name` names in any case, or `name` alone when `schema_name` is empty.
@(private)
find_enum :: proc(parsed: ^Parsed, schema_name, name: string) -> (values: []string, found: bool) {
	buf: [128]u8
	if len(schema_name) + 1 + len(name) <= len(buf) {
		n := 0
		if schema_name != "" {
			n = copy(buf[:], schema_name)
			buf[n] = '.'
			n += 1
		}
		n += copy(buf[n:], name)
		key, _ := folded(string(buf[:n]), buf[:], {})
		i := parsed.enum_index[key] or_return
		return parsed.enums[i].values, true
	}
	for e in parsed.enums {
		if ascii_eq_fold(e.name, name) && (schema_name == "" || ascii_eq_fold(e.schema_name, schema_name)) {
			return e.values, true
		}
	}
	return nil, false
}

// A table of fewer columns finds a name faster by a scan than through a map.
@(private = "file")
INDEXED_COLUMNS :: 16

@(private)
add_column :: proc(p: ^Parser, tbl: ^Table_Def, cols: ^[dynamic]Column_Def, col: Column_Def) -> bool {
	tbl.columns = cols[:]
	if column_index(tbl, col.name) >= 0 {
		p_fail(p, .Duplicate_Column, "duplicate column name in CREATE TABLE", Token{lo = u32(col.offset)}, column = col.name)
		return false
	}
	if !p_push(p, cols, col) {
		return false
	}
	if len(cols) < INDEXED_COLUMNS {
		return true
	}
	if len(tbl.by_name) == 0 {
		tbl.by_name = make(map[string]i32, 2 * INDEXED_COLUMNS, p.a)
	}
	for i in len(tbl.by_name) ..< len(cols) {
		key, kerr := folded(cols[i].name, nil, p.a)
		if kerr != nil {
			p_oom(p)
			return false
		}
		if _, merr := map_insert(&tbl.by_name, key, i32(i)); merr != nil {
			p_oom(p)
			return false
		}
	}
	return true
}

// The index of the column `name` names in any case, or -1.
@(private)
column_index :: proc(tbl: ^Table_Def, name: string) -> int {
	buf: [64]u8
	if len(tbl.by_name) > 0 && len(name) <= len(buf) {
		key, _ := folded(name, buf[:], {})
		return int(tbl.by_name[key] or_else -1)
	}
	for col, i in tbl.columns {
		if ascii_eq_fold(col.name, name) {
			return i
		}
	}
	return -1
}

// `s` in lower case ASCII, in `buf` when it fits, else from `a`.
@(private = "file")
folded :: proc(s: string, buf: []u8, a: runtime.Allocator) -> (out_s: string, err: runtime.Allocator_Error) {
	out := buf[:len(s)] if len(s) <= len(buf) else nil
	if out == nil && len(s) > 0 {
		out = make([]u8, len(s), a) or_return
	}
	for c, i in transmute([]u8)s {
		out[i] = c + 32 if c >= 'A' && c <= 'Z' else c
	}
	return string(out), nil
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
	qualified, qerr := strings.concatenate({schema_name, ".", name}, p.a)
	for text in ([2]string{name, qualified if schema_name != "" else ""}) {
		key, kerr := folded(text, nil, p.a)
		if qerr != nil || kerr != nil {
			p_oom(p)
			return
		}
		if text == "" || key in p.enum_index {
			continue
		}
		if _, merr := map_insert(&p.enum_index, key, at); merr != nil {
			p_oom(p)
			return
		}
	}
}

