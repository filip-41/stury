// SQL DDL parser: parses `CREATE TABLE` definitions (columns, types, constraints, `CHECK` expressions)
// and `CREATE TYPE ... AS ENUM` while safely skipping non-table statements.
// Explicit heap operator stack with bounded depth (`MAX_EXPR_DEPTH`); `mem.Dynamic_Arena` for O(1) cleanup.
// Zero `core:os`, zero `core:mem/virtual`, zero `context.temp_allocator`, WASM-clean.
package ddl

import "base:runtime"
import "core:mem"
import "core:strconv"
import "core:strings"
import "stury:lib/schema/rules"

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
	kind:        Sql_Type_Kind,
	has_len:     bool,
	len:         u64,
	has_scale:   bool,
	scale:       u64,
	unsigned:    bool,
	is_array:    bool,
	zoned:       bool, // a time or timestamp with its time zone
	enum_values: []string,
	named:       string,
	named_schema: string,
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
	name:            string,
	type:            Sql_Type,
	not_null:        bool,
	primary_key:     bool,
	unique:          bool,
	has_default:     bool,
	has_default_lit: bool,
	default_lit:     Literal,
	checks:          []Expr_Index,
	references:      Maybe(Foreign_Key),
	offset:          u64,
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
p_peek :: proc(p: ^Parser) -> Token {
	if !p.has_peek {
		p.peek_tok = lexer_next(&p.lex)
		p.has_peek = true
	}
	return p.peek_tok
}

@(private = "file")
p_fail :: proc(p: ^Parser, kind: Error_Kind, msg: string, tok: Token, table := "", column := "") {
	if p.err.kind == .None {
		p.err = make_error(kind, msg, p.err_alloc, p.src, u64(tok.lo), table if table != "" else p.table, column)
	}
}

@(private = "file")
p_oom :: proc(p: ^Parser) {
	p_fail(p, .No_Memory, "out of memory", p.cur)
}

@(private = "file")
p_push :: proc(p: ^Parser, arr: ^[dynamic]$T, val: T) -> bool {
	if _, err := append(arr, val); err != nil {
		p_oom(p)
		return false
	}
	return true
}

@(private = "file")
p_is_kw :: proc "contextless" (p: ^Parser, kw: string) -> bool {
	return token_is_kw(p.src, p.cur, kw)
}

@(private = "file")
p_is_any_kw :: proc "contextless" (p: ^Parser, kws: ..string) -> bool {
	return token_is_any_kw(p.src, p.cur, ..kws)
}

@(private = "file")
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
@(private = "file")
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
@(private = "file")
skip_constraint_tail :: proc(p: ^Parser) {
	skip_to(p, proc(p: ^Parser) -> bool { return p.cur.kind == .Comma })
}

// A default's expression, up to the next column constraint.
@(private = "file")
skip_default_expr_tail :: proc(p: ^Parser) {
	skip_to(p, proc(p: ^Parser) -> bool { return p.cur.kind == .Comma || is_col_constraint_kw(p) })
}

// An expression the parser does not model, up to the `AND` or `OR` after it.
@(private = "file")
skip_unsupported_atom :: proc(p: ^Parser) {
	skip_to(p, proc(p: ^Parser) -> bool { return p_is_any_kw(p, "AND", "OR") })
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
p_eat_any_kw :: proc(p: ^Parser, kws: ..string) -> bool {
	if p_is_any_kw(p, ..kws) {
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
p_expr :: proc(p: ^Parser, tok: Token, e: Expr) -> Expr_Index {
	e := e
	e.offset = u64(tok.lo)
	if !p_push(p, &p.exprs, e) {
		return NO_EXPR
	}
	return Expr_Index(len(p.exprs) - 1)
}

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
parse_create_table :: proc(p: ^Parser) {
	if p_eat_kw(p, "IF") && (!p_eat_kw(p, "NOT") || !p_eat_kw(p, "EXISTS")) {
		p_fail(p, .Syntax, "expected 'NOT EXISTS' after 'IF'", p.cur)
		return
	}

	name_tok := p.cur
	schema_name, name, ok := p_read_qualified_name(p)
	p.table = name
	if !ok {
		p_fail(p, .Syntax, "expected table name after CREATE TABLE", name_tok)
		return
	}
	// `AS SELECT`, `PARTITION OF` and `OF type` take their columns from elsewhere.
	if p.cur.kind != .LParen {
		skip_statement(p)
		return
	}
	if !p_expect(p, .LParen, "expected '(' after table name") {
		return
	}

	tbl := Table_Def {
		schema_name  = schema_name,
		name         = name,
		offset       = u64(name_tok.lo),
		uniques      = make([dynamic]Unique_Constraint, p.a),
		foreign_keys = make([dynamic]Foreign_Key, p.a),
		checks       = make([dynamic]Expr_Index, p.a),
	}
	cols := make([dynamic]Column_Def, p.a)

	for p.cur.kind != .RParen && p.cur.kind != .Eof && p.err.kind == .None {
		if is_table_constraint_start(p) {
			parse_table_constraint(p, &tbl)
		} else {
			col, cok := parse_column_def(p)
			if !cok {
				return
			}
			if !add_column(p, &tbl, &cols, col) {
				return
			}
		}
		if p.err.kind != .None {
			return
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			if p.cur.kind == .RParen {
				p_fail(p, .Syntax, "unexpected trailing ',' before ')' in CREATE TABLE", p.cur)
				return
			}
			continue
		}
		break
	}

	if !p_expect(p, .RParen, "expected ')' or ',' in CREATE TABLE column list") {
		return
	}
	// Skip trailing table options (`ENGINE=InnoDB`, `WITHOUT ROWID`, `WITH (...)`, etc.) up to `;`, EOF, or next `CREATE`.
	for depth := 0; p.cur.kind != .Eof && p.err.kind == .None; {
		if p.cur.kind == .LParen {
			depth += 1
		} else if p.cur.kind == .RParen {
			if depth == 0 {
				p_fail(p, .Syntax, "unexpected ')' in table options", p.cur)
				return
			}
			depth -= 1
		} else if p.cur.kind == .Semi && depth == 0 {
			p_advance(p)
			break
		} else if depth == 0 && p_is_kw(p, "CREATE") {
			break
		}
		p_advance(p)
	}
	if p.err.kind != .None {
		return
	}

	tbl.columns = cols[:]
	_ = p_push(p, &p.tables, tbl)
}

@(private = "file")
is_table_constraint_start :: proc(p: ^Parser) -> bool {
	if p_is_any_kw(p, "CONSTRAINT", "PRIMARY", "UNIQUE", "FOREIGN", "CHECK", "FULLTEXT", "SPATIAL") {
		return true
	}
	pk := p_peek(p)
	if p_is_any_kw(p, "INDEX", "KEY") {
		if pk.kind == .LParen {
			return true
		}
		if pk.kind == .Quoted_Ident || (pk.kind == .Ident && !is_sql_type(token_raw(p.src, pk))) {
			// `KEY name (cols)` or `KEY name USING ...` names an index, `key mood` is a column of a named type.
			ahead := p.lex
			next := lexer_next(&ahead)
			return next.kind == .LParen || token_is_kw(p.src, next, "USING")
		}
	}
	return p_is_kw(p, "EXCLUDE") && (pk.kind == .LParen || token_is_kw(p.src, pk, "USING"))
}

@(private = "file")
parse_check_parens :: proc(p: ^Parser) -> (Expr_Index, bool) {
	if !p_expect(p, .LParen, "expected '(' after CHECK") {
		return NO_EXPR, false
	}
	ex := parse_expr(p)
	if p.err.kind != .None || !p_expect(p, .RParen, "expected ')' closing CHECK expression") {
		return NO_EXPR, false
	}
	return ex, true
}

@(private = "file")
parse_table_constraint :: proc(p: ^Parser, tbl: ^Table_Def) {
	cname := ""
	if p_eat_kw(p, "CONSTRAINT") {
		nm, ok := p_read_ident(p)
		if !ok {
			p_fail(p, .Syntax, "expected constraint name after CONSTRAINT", p.cur)
			return
		}
		cname = nm
	}

	if p_eat_kw(p, "PRIMARY") {
		if !p_eat_kw(p, "KEY") {
			p_fail(p, .Syntax, "expected KEY after PRIMARY", p.cur)
			return
		}
		cols := parse_column_name_list(p)
		if p.err.kind != .None {
			return
		}
		skip_constraint_tail(p)
		tbl.primary_key = cols
		_ = p_push(p, &tbl.uniques, Unique_Constraint{name = cname, columns = cols, primary = true})
		return
	}

	if p_eat_kw(p, "UNIQUE") {
		if p_eat_kw(p, "NULLS") {
			_ = p_eat_kw(p, "NOT")
			_ = p_eat_kw(p, "DISTINCT")
		}
		_ = p_eat_any_kw(p, "INDEX", "KEY")
		if p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident {
			idx_name, _ := p_read_ident(p)
			if cname == "" {
				cname = idx_name
			}
		}
		cols := parse_column_name_list(p)
		if p.err.kind != .None {
			return
		}
		skip_constraint_tail(p)
		_ = p_push(p, &tbl.uniques, Unique_Constraint{name = cname, columns = cols})
		return
	}

	if p_eat_kw(p, "FOREIGN") {
		if !p_eat_kw(p, "KEY") {
			p_fail(p, .Syntax, "expected KEY after FOREIGN", p.cur)
			return
		}
		if p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident {
			_, _ = p_read_ident(p)
		}
		cols := parse_column_name_list(p)
		if p.err.kind != .None {
			return
		}
		if !p_eat_kw(p, "REFERENCES") {
			p_fail(p, .Syntax, "expected REFERENCES in FOREIGN KEY constraint", p.cur)
			return
		}
		if fk, fok := parse_references_clause(p, cname, cols); fok {
			_ = p_push(p, &tbl.foreign_keys, fk)
		}
		return
	}

	if p_eat_kw(p, "CHECK") {
		if ex, cok := parse_check_parens(p); cok {
			skip_constraint_tail(p)
			_ = p_push(p, &tbl.checks, ex)
		}
		return
	}

	skip_constraint_tail(p)
}

@(private = "file")
parse_column_name_list :: proc(p: ^Parser) -> []string {
	if !p_expect(p, .LParen, "expected '(' for column list") {
		return nil
	}
	list := make([dynamic]string, p.a)
	for p.cur.kind != .RParen && p.cur.kind != .Eof && p.err.kind == .None {
		nm, ok := p_read_ident(p)
		if !ok {
			p_fail(p, .Syntax, "expected column name in constraint column list", p.cur)
			return nil
		}
		if !p_push(p, &list, nm) {
			return nil
		}
		skip_balanced_parens(p)
		for {
			if p_eat_any_kw(p, "ASC", "DESC") {
				continue
			}
			if p_eat_kw(p, "COLLATE") {
				if p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident || p.cur.kind == .String {
					p_advance(p)
				}
				continue
			}
			if p_eat_kw(p, "NULLS") {
				_ = p_eat_any_kw(p, "FIRST", "LAST")
				continue
			}
			break
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	if !p_expect(p, .RParen, "expected ')' after column list") {
		return nil
	}
	return list[:]
}

@(private = "file")
parse_references_clause :: proc(p: ^Parser, cname: string, cols: []string) -> (fk: Foreign_Key, ok: bool) {
	ref_schema, ref_tbl, rok := p_read_qualified_name(p)
	if !rok {
		p_fail(p, .Syntax, "expected referenced table name after REFERENCES", p.cur)
		return {}, false
	}
	full_ref := ref_tbl
	if ref_schema != "" {
		joined, jerr := strings.concatenate({ref_schema, ".", ref_tbl}, p.a)
		if jerr != nil {
			p_oom(p)
			return {}, false
		}
		full_ref = joined
	}
	ref_cols: []string
	if p.cur.kind == .LParen {
		ref_cols = parse_column_name_list(p)
		if p.err.kind != .None {
			return {}, false
		}
	}
	for p.err.kind == .None {
		if p_eat_kw(p, "MATCH") {
			if p.cur.kind == .Ident {
				p_advance(p)
			}
			continue
		}
		if p_eat_kw(p, "ON") {
			_ = p_eat_any_kw(p, "DELETE", "UPDATE")
			if p_eat_kw(p, "NO") {
				_ = p_eat_kw(p, "ACTION")
			} else if p_eat_kw(p, "SET") {
				_ = p_eat_any_kw(p, "NULL", "DEFAULT")
				skip_balanced_parens(p)
			} else {
				_ = p_eat_any_kw(p, "CASCADE", "RESTRICT")
			}
			continue
		}
		break
	}
	consume_deferrable(p)
	return Foreign_Key{name = cname, columns = cols, ref_table = full_ref, ref_columns = ref_cols}, true
}

@(private = "file")
consume_deferrable :: proc(p: ^Parser) {
	for p.err.kind == .None {
		if p_is_kw(p, "NOT") && p_peek_any_kw(p, "DEFERRABLE", "ENFORCED", "VALID") {
			p_advance(p)
			p_advance(p)
		} else if p_eat_any_kw(p, "DEFERRABLE", "ENFORCED") {
			// consumed
		} else if p_eat_kw(p, "INITIALLY") {
			_ = p_eat_any_kw(p, "DEFERRED", "IMMEDIATE")
		} else {
			break
		}
	}
}

@(private = "file")
is_col_constraint_kw :: proc "contextless" (p: ^Parser) -> bool {
	return p_is_any_kw(
		p,
		"NOT", "NULL", "PRIMARY", "UNIQUE", "DEFAULT", "CHECK", "REFERENCES",
		"CONSTRAINT", "COLLATE", "COMMENT", "AUTO_INCREMENT", "AUTOINCREMENT",
		"GENERATED", "ON", "DEFERRABLE",
	)
}

@(private = "file")
parse_column_def :: proc(p: ^Parser) -> (col: Column_Def, ok: bool) {
	tok := p.cur
	cname, nok := p_read_ident(p)
	if !nok {
		p_fail(p, .Syntax, "expected column name in CREATE TABLE", tok)
		return {}, false
	}
	col = {name = cname, offset = u64(tok.lo)}
	col.type, ok = parse_sql_type(p, cname)
	if !ok {
		return {}, false
	}
	// A serial column is not null, and its sequence fills it in.
	if col.type.kind == .SmallSerial || col.type.kind == .Serial || col.type.kind == .BigSerial {
		col.not_null, col.has_default = true, true
	}

	checks := make([dynamic]Expr_Index, p.a)
	for p.cur.kind != .Comma && p.cur.kind != .RParen && p.cur.kind != .Eof && p.err.kind == .None {
		cname_c := ""
		if p_eat_kw(p, "CONSTRAINT") {
			nm, cok := p_read_ident(p)
			if !cok {
				p_fail(p, .Syntax, "expected constraint name after CONSTRAINT", p.cur, column = col.name)
				return {}, false
			}
			cname_c = nm
		}

		if p_eat_kw(p, "NOT") {
			if p_eat_kw(p, "NULL") {
				col.not_null = true
			} else if !p_eat_any_kw(p, "DEFERRABLE", "ENFORCED", "VALID") {
				p_fail(p, .Syntax, "expected NULL after NOT in column constraint", p.cur, column = col.name)
				return {}, false
			}
		} else if p_eat_kw(p, "NULL") {
			// accepted no-op
		} else if p_eat_any_kw(p, "AUTO_INCREMENT", "AUTOINCREMENT") {
			col.has_default = true
		} else if p_eat_kw(p, "PRIMARY") {
			if !p_eat_kw(p, "KEY") {
				p_fail(p, .Syntax, "expected KEY after PRIMARY", p.cur, column = col.name)
				return {}, false
			}
			col.primary_key = true
			col.not_null = true
			col.unique = true
			_ = p_eat_any_kw(p, "ASC", "DESC")
			if p_eat_kw(p, "AUTOINCREMENT") {
				col.has_default = true
			}
			if p_eat_kw(p, "ON") && p_eat_kw(p, "CONFLICT") && p.cur.kind == .Ident {
				p_advance(p)
			}
		} else if p_eat_kw(p, "UNIQUE") {
			col.unique = true
			if p_eat_kw(p, "NULLS") {
				_ = p_eat_kw(p, "NOT")
				_ = p_eat_kw(p, "DISTINCT")
			}
			if p_eat_kw(p, "ON") && p_eat_kw(p, "CONFLICT") && p.cur.kind == .Ident {
				p_advance(p)
			}
		} else if p_eat_kw(p, "DEFAULT") {
			col.has_default = true
			lit, has_lit := parse_default_value(p)
			if p.err.kind != .None {
				return {}, false
			}
			if has_lit {
				col.has_default_lit = true
				col.default_lit = lit
			}
		} else if p_eat_kw(p, "CHECK") {
			ex, cok := parse_check_parens(p)
			if !cok || !p_push(p, &checks, ex) {
				return {}, false
			}
		} else if p_eat_kw(p, "REFERENCES") {
			ref_cols, rerr := make([]string, 1, p.a)
			if rerr != nil {
				p_oom(p)
				return {}, false
			}
			ref_cols[0] = col.name
			fk, fok := parse_references_clause(p, cname_c, ref_cols)
			if !fok {
				return {}, false
			}
			col.references = fk
		} else if p_eat_kw(p, "GENERATED") {
			col.has_default = true
			_ = p_eat_kw(p, "ALWAYS") || (p_eat_kw(p, "BY") && p_eat_kw(p, "DEFAULT"))
			if p_eat_kw(p, "AS") {
				if p_eat_kw(p, "IDENTITY") {
					skip_balanced_parens(p)
				} else if p.cur.kind == .LParen {
					skip_balanced_parens(p)
					_ = p_eat_any_kw(p, "STORED", "VIRTUAL")
				}
			}
		} else if p_eat_kw(p, "COLLATE") {
			if p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident || p.cur.kind == .String {
				p_advance(p)
			}
		} else if p_eat_kw(p, "COMMENT") {
			if p.cur.kind == .String {
				p_advance(p)
			}
		} else if p_eat_kw(p, "ON") {
			_ = p_eat_any_kw(p, "UPDATE", "DELETE")
			for p.cur.kind != .Comma && p.cur.kind != .RParen && p.cur.kind != .Eof && p.err.kind == .None && !is_col_constraint_kw(p) {
				if p.cur.kind == .LParen {
					skip_balanced_parens(p)
				} else {
					p_advance(p)
				}
			}
		} else if p_eat_any_kw(p, "DEFERRABLE", "INITIALLY", "ENFORCED") {
			consume_deferrable(p)
		} else {
			p_fail(p, .Syntax, "unexpected token in column definition", p.cur, column = col.name)
			return {}, false
		}
	}

	col.checks = checks[:]
	return col, true
}

@(private = "file")
Type_Flag :: enum u8 { Params, Signed, Charset, Time_Zone, Zoned, Double_Prec, Char_Varying, Bit, Enum }

@(private = "file")
Type_Spec :: struct {
	name:  string,
	kind:  Sql_Type_Kind,
	flags: bit_set[Type_Flag],
}

@(private = "file")
SQL_TYPES := [?]Type_Spec{
	{"TINYINT",     .TinyInt,     {.Params, .Signed}},
	{"SMALLINT",    .SmallInt,    {.Params, .Signed}},
	{"INT2",        .SmallInt,    {.Params, .Signed}},
	{"MEDIUMINT",   .MediumInt,   {.Params, .Signed}},
	{"INT",         .Int,         {.Params, .Signed}},
	{"INTEGER",     .Int,         {.Params, .Signed}},
	{"INT4",        .Int,         {.Params, .Signed}},
	{"BIGINT",      .BigInt,      {.Params, .Signed}},
	{"INT8",        .BigInt,      {.Params, .Signed}},
	{"SMALLSERIAL", .SmallSerial, {}},
	{"SERIAL2",     .SmallSerial, {}},
	{"SERIAL",      .Serial,      {}},
	{"SERIAL4",     .Serial,      {}},
	{"BIGSERIAL",   .BigSerial,   {}},
	{"SERIAL8",     .BigSerial,   {}},
	{"REAL",        .Float,       {.Params, .Signed}},
	{"FLOAT",       .Float,       {.Params, .Signed}},
	{"FLOAT4",      .Float,       {.Params, .Signed}},
	{"DOUBLE",      .Double,      {.Params, .Signed, .Double_Prec}},
	{"FLOAT8",      .Double,      {.Params, .Signed, .Double_Prec}},
	{"NUMERIC",     .Numeric,     {.Params, .Signed}},
	{"DECIMAL",     .Numeric,     {.Params, .Signed}},
	{"DEC",         .Numeric,     {.Params, .Signed}},
	{"FIXED",       .Numeric,     {.Params, .Signed}},
	{"MONEY",       .Numeric,     {.Params, .Signed}},
	{"BOOL",        .Bool,        {}},
	{"BOOLEAN",     .Bool,        {}},
	{"BIT",         .Bool,        {.Params, .Bit}},
	{"CHARACTER",   .Char,        {.Params, .Charset, .Char_Varying}},
	{"CHAR",        .Char,        {.Params, .Charset, .Char_Varying}},
	{"NCHAR",       .Char,        {.Params, .Charset, .Char_Varying}},
	{"BPCHAR",      .Char,        {.Params, .Charset, .Char_Varying}},
	{"VARCHAR",     .Varchar,     {.Params, .Charset}},
	{"NVARCHAR",    .Varchar,     {.Params, .Charset}},
	{"VARCHAR2",    .Varchar,     {.Params, .Charset}},
	{"TEXT",        .Text,        {.Params, .Charset}},
	{"CLOB",        .Text,        {.Params, .Charset}},
	{"TINYTEXT",    .Text,        {.Params, .Charset}},
	{"MEDIUMTEXT",  .Text,        {.Params, .Charset}},
	{"LONGTEXT",    .Text,        {.Params, .Charset}},
	{"STRING",      .Text,        {.Params, .Charset}},
	{"CITEXT",      .Text,        {.Params, .Charset}},
	{"UUID",        .Uuid,        {}},
	{"DATE",        .Date,        {}},
	{"TIME",        .Time,        {.Params, .Time_Zone}},
	{"TIMETZ",      .Time,        {.Params, .Time_Zone, .Zoned}},
	{"TIMESTAMP",   .Timestamp,   {.Params, .Time_Zone}},
	{"TIMESTAMPTZ", .Timestamp,   {.Params, .Time_Zone, .Zoned}},
	{"DATETIME",    .Timestamp,   {.Params, .Time_Zone}},
	{"JSON",        .Json,        {}},
	{"JSONB",       .Json,        {}},
	{"BYTEA",       .Bytes,       {.Params}},
	{"BLOB",        .Bytes,       {.Params}},
	{"TINYBLOB",    .Bytes,       {.Params}},
	{"MEDIUMBLOB",  .Bytes,       {.Params}},
	{"LONGBLOB",    .Bytes,       {.Params}},
	{"BINARY",      .Bytes,       {.Params}},
	{"VARBINARY",   .Bytes,       {.Params}},
	{"ENUM",        .Enum,        {.Enum}},
}

@(private = "file")
is_sql_type :: proc "contextless" (s: string) -> bool {
	_, known := lookup_sql_type(s)
	return known
}

@(private = "file")
lookup_sql_type :: proc "contextless" (s: string) -> (Type_Spec, bool) {
	for spec in SQL_TYPES {
		if ascii_eq_fold(s, spec.name) {
			return spec, true
		}
	}
	return {}, false
}

@(private = "file")
parse_sql_type :: proc(p: ^Parser, col_name: string) -> (t: Sql_Type, ok: bool) {
	leading_unsigned := false
	if p_eat_kw(p, "UNSIGNED") {
		leading_unsigned = true
		if p_is_kw(p, "UNSIGNED") {
			p_fail(p, .Syntax, "duplicate UNSIGNED modifier in SQL type", p.cur, column = col_name)
			return {}, false
		}
	} else if p_eat_kw(p, "SIGNED") {
		if p_is_any_kw(p, "SIGNED", "UNSIGNED") {
			p_fail(p, .Syntax, "duplicate signedness modifier in SQL type", p.cur, column = col_name)
			return {}, false
		}
	}

	tok := p.cur
	// SQLite lets a column have no type.
	if !leading_unsigned && (tok.kind == .Comma || tok.kind == .RParen || is_col_constraint_kw(p)) {
		return {kind = .Unknown}, true
	}
	if tok.kind != .Ident && tok.kind != .Quoted_Ident {
		p_fail(p, .Syntax, "expected SQL type name for column", tok, column = col_name)
		return {}, false
	}

	first_raw := token_raw(p.src, tok)
	first_quoted := tok.kind == .Quoted_Ident
	first_name, nok := p_read_ident(p)
	if !nok {
		return {}, false
	}

	if p.cur.kind == .Dot {
		p_advance(p)
		second_name, sok := p_read_ident(p)
		if !sok {
			p_fail(p, .Syntax, "expected type name after '.'", p.cur, column = col_name)
			return {}, false
		}
		t = {kind = .Named, named = second_name, named_schema = first_name}
		parse_array_suffix(p, &t)
		return t, true
	}

	if first_quoted {
		t = {kind = .Named, named = first_name}
		parse_array_suffix(p, &t)
		return t, true
	}

	if spec, found := lookup_sql_type(first_raw); found {
		t.kind = spec.kind
		if .Double_Prec in spec.flags {
			_ = p_eat_kw(p, "PRECISION")
		}
		if .Char_Varying in spec.flags && p_eat_kw(p, "VARYING") {
			t.kind = .Varchar
		}
		if .Enum in spec.flags {
			vals, vok := parse_enum_values(p, col_name)
			if !vok {
				return {}, false
			}
			t.enum_values = vals
		}
		if .Params in spec.flags {
			parse_type_params(p, &t)
			if p.err.kind != .None {
				return {}, false
			}
		}
		if .Bit in spec.flags && t.has_len && t.len != 1 {
			t.kind = .Bytes
		}
		if .Signed in spec.flags {
			for {
				if p_eat_kw(p, "UNSIGNED") {
					t.unsigned = true
				} else if !p_eat_any_kw(p, "SIGNED", "ZEROFILL") {
					break
				}
			}
		}
		if .Charset in spec.flags {
			if (p_eat_kw(p, "CHARACTER") && p_eat_kw(p, "SET")) || p_eat_kw(p, "CHARSET") {
				if p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident {
					p_advance(p)
				}
			}
		}
		if .Time_Zone in spec.flags {
			t.zoned = skip_time_zone(p) || .Zoned in spec.flags
		}
	} else {
		t = {kind = .Named, named = first_name}
		skip_balanced_parens(p)
	}

	if p.err.kind != .None {
		return {}, false
	}
	if leading_unsigned {
		t.unsigned = true
	}
	parse_array_suffix(p, &t)
	return t, true
}

@(private = "file")
parse_nonneg_int_param :: proc(p: ^Parser, msg: string) -> (u64, bool) {
	if p.cur.kind != .Number {
		p_fail(p, .Syntax, msg, p.cur)
		return 0, false
	}
	raw := token_raw(p.src, p.cur)
	if strings.contains_any(raw, ".eE") {
		p_fail(p, .Syntax, msg, p.cur)
		return 0, false
	}
	n, nok := strconv.parse_u64(raw)
	if !nok {
		p_fail(p, .Syntax, msg, p.cur)
		return 0, false
	}
	p_advance(p)
	return n, true
}

@(private = "file")
parse_type_params :: proc(p: ^Parser, t: ^Sql_Type) {
	if p.cur.kind != .LParen {
		return
	}
	p_advance(p)
	if !p_eat_kw(p, "MAX") {
		n, nok := parse_nonneg_int_param(p, "invalid integer length/precision in SQL type parameter")
		if !nok {
			return
		}
		t.has_len = true
		t.len = n
	}
	if p.cur.kind == .Comma {
		p_advance(p)
		sc, sok := parse_nonneg_int_param(p, "invalid integer scale in SQL type parameter")
		if !sok {
			return
		}
		t.has_scale = true
		t.scale = sc
	}
	_ = p_eat_any_kw(p, "CHAR", "BYTE")
	_ = p_expect(p, .RParen, "expected ')' closing type parameters")
}

@(private = "file")
// Skips `WITH TIME ZONE` or `WITHOUT TIME ZONE`, reporting the first.
skip_time_zone :: proc(p: ^Parser) -> (with: bool) {
	with = p_is_kw(p, "WITH")
	if p_eat_any_kw(p, "WITH", "WITHOUT") {
		_ = p_eat_kw(p, "TIME")
		_ = p_eat_kw(p, "ZONE")
	}
	return
}

@(private = "file")
parse_array_suffix :: proc(p: ^Parser, t: ^Sql_Type) {
	for {
		if p.cur.kind == .LBracket {
			p_advance(p)
			if p.cur.kind == .Number {
				p_advance(p)
			}
			if !p_expect(p, .RBracket, "expected ']' closing an array dimension") {
				return
			}
		} else if p.cur.kind == .Empty_Brackets || p_is_kw(p, "ARRAY") {
			p_advance(p)
		} else {
			return
		}
		t.is_array = true
	}
}

@(private = "file")
is_arith_op :: proc "contextless" (k: Token_Kind) -> bool {
	#partial switch k {
	case .Plus, .Minus, .Star, .Slash, .Percent, .Concat, .Op:
		return true
	}
	return false
}

@(private = "file")
parse_default_value :: proc(p: ^Parser) -> (Literal, bool) {
	unwrapped := p.cur.kind == .LParen
	if unwrapped {
		p_advance(p)
	}
	if l, ok := try_parse_literal(p); ok {
		skip_pg_cast(p)
		if unwrapped {
			if p.cur.kind == .RParen {
				p_advance(p)
				skip_pg_cast(p)
				return l, true
			}
			skip_open_parens(p, 1)
			skip_pg_cast(p)
			return {}, false
		}
		if is_arith_op(p.cur.kind) {
			skip_default_expr_tail(p)
			return {}, false
		}
		return l, true
	}
	if unwrapped {
		skip_open_parens(p, 1)
		skip_pg_cast(p)
	} else {
		skip_default_expr_tail(p)
	}
	return {}, false
}

@(private = "file")
skip_pg_cast :: proc(p: ^Parser) {
	for p.cur.kind == .Cast {
		p_advance(p)
		if p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident {
			p_advance(p)
			if p.cur.kind == .Dot {
				p_advance(p)
				if p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident {
					p_advance(p)
				}
			}
			_ = p_eat_any_kw(p, "VARYING", "PRECISION")
			skip_balanced_parens(p)
			_ = skip_time_zone(p)
			for p.cur.kind == .Empty_Brackets {
				p_advance(p)
			}
		}
	}
}

@(private = "file")
try_parse_literal :: proc(p: ^Parser) -> (Literal, bool) {
	if p_eat_kw(p, "NULL") {
		return {kind = .Null}, true
	}
	if p_eat_kw(p, "TRUE") {
		return {kind = .Bool, bool_val = true}, true
	}
	if p_eat_kw(p, "FALSE") {
		return {kind = .Bool, bool_val = false}, true
	}
	if p.cur.kind == .String {
		s, sok := p_read_string(p)
		return {kind = .String, text = s}, sok
	}
	neg := false
	if p.cur.kind == .Minus || p.cur.kind == .Plus {
		if p_peek(p).kind != .Number {
			return {}, false
		}
		neg = p.cur.kind == .Minus
		p_advance(p)
	}
	// A hexadecimal number names bytes, not a number.
	if p.cur.kind != .Number || (p.cur.hi - p.cur.lo > 1 && p.src[p.cur.lo + 1] | 0x20 == 'x') {
		return {}, false
	}
	raw := token_raw(p.src, p_advance(p))
	text: string
	if neg {
		joined, jerr := strings.concatenate({"-", raw}, p.a)
		if jerr != nil {
			p_oom(p)
			return {}, false
		}
		text = joined
	} else {
		text = raw
	}
	if !rules.valid_decimal_text(text) || strings.has_prefix(text, ".") || strings.has_prefix(text, "-.") || strings.has_suffix(text, ".") {
		if norm, _, nok := rules.normalize_decimal_text(text, nil, p.a); nok {
			text = norm
		}
	}
	if !strings.contains_any(text, ".eE") {
		if iv, iok := strconv.parse_i64(text); iok {
			return {kind = .Integer, int_val = iv, text = text}, true
		}
	}
	return {kind = .Decimal, text = text}, true
}

// ============================================================================
// Explicit-stack, bounded-depth SQL `CHECK` expression parser
// ============================================================================

@(private = "file")
Op_Kind :: enum u8 { LParen, Or, And, Not } // ordered by precedence

@(private = "file")
Op_Entry :: struct {
	kind: Op_Kind,
	tok:  Token,
}

@(private = "file")
reduce_op :: proc(p: ^Parser, op: Op_Entry, vals: ^[dynamic]Expr_Index) -> bool {
	if op.kind == .Not {
		if len(vals) < 1 {
			p_fail(p, .Syntax, "missing operand for NOT in CHECK expression", op.tok)
			return false
		}
		idx := p_expr(p, op.tok, Expr{kind = .Not, lhs = pop(vals)})
		return idx != NO_EXPR && p_push(p, vals, idx)
	}
	if op.kind == .And || op.kind == .Or {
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
	return false
}

@(private = "file")
parse_expr :: proc(p: ^Parser) -> Expr_Index {
	ops := make([dynamic]Op_Entry, p.a)
	vals := make([dynamic]Expr_Index, p.a)
	paren_depth := 0
	not_chain := 0
	expect_operand := true

	for p.cur.kind != .Eof && p.err.kind == .None {
		if expect_operand {
			if p.cur.kind == .LParen || p_is_kw(p, "NOT") {
				okind: Op_Kind = .LParen if p.cur.kind == .LParen else .Not
				if okind == .LParen { paren_depth += 1 } else { not_chain += 1 }
				if paren_depth + not_chain > MAX_EXPR_DEPTH {
					p_fail(p, .Depth_Limit, "CHECK expression nesting depth exceeded", p.cur)
					return NO_EXPR
				}
				if !p_push(p, &ops, Op_Entry{kind = okind, tok = p_advance(p)}) {
					return NO_EXPR
				}
				continue
			}
			lhs := parse_term(p)
			if p.err.kind != .None {
				return NO_EXPR
			}
			atom := parse_predicate_rhs(p, lhs)
			if p.err.kind != .None || !p_push(p, &vals, atom) {
				return NO_EXPR
			}
			not_chain = 0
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
				top := pop(&ops)
				if top.kind == .LParen {
					matched = true
					break
				}
				if !reduce_op(p, top, &vals) {
					return NO_EXPR
				}
			}
			if !matched {
				p_fail(p, .Syntax, "mismatched ')' in CHECK expression", p.cur)
				return NO_EXPR
			}
			skip_pg_cast(p)
			if len(vals) > 0 && is_predicate_continuation(p) {
				pred := parse_predicate_rhs(p, pop(&vals))
				if p.err.kind != .None || !p_push(p, &vals, pred) {
					return NO_EXPR
				}
			}
			continue
		}

		if p_is_any_kw(p, "AND", "OR") {
			tok := p_advance(p)
			okind: Op_Kind = .And if token_is_kw(p.src, tok, "AND") else .Or
			for len(ops) > 0 && ops[len(ops) - 1].kind != .LParen && ops[len(ops) - 1].kind >= okind {
				if !reduce_op(p, pop(&ops), &vals) {
					return NO_EXPR
				}
			}
			if !p_push(p, &ops, Op_Entry{kind = okind, tok = tok}) {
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
		top := pop(&ops)
		if top.kind == .LParen {
			p_fail(p, .Syntax, "unclosed '(' in CHECK expression", p.cur)
			return NO_EXPR
		}
		if !reduce_op(p, top, &vals) {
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
is_predicate_continuation :: proc(p: ^Parser) -> bool {
	if _, ok := token_to_cmp(p.cur.kind); ok || is_arith_op(p.cur.kind) {
		return true
	}
	return p_is_any_kw(p, "BETWEEN", "IN", "IS", "LIKE", "ILIKE") ||
		(p_is_kw(p, "NOT") && p_peek_any_kw(p, "BETWEEN", "IN", "LIKE", "ILIKE"))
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
			lit_idx := p_expr(p, p_advance(p), Expr{kind = .Literal, lit = {kind = .Bool, bool_val = bval}})
			if lit_idx == NO_EXPR {
				return NO_EXPR
			}
			return p_expr(p, tok, Expr{kind = .Compare, cmp = .Neq if neg else .Eq, lhs = lhs, rhs = lit_idx})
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
			es, eok := p_read_string(p)
			if !eok || len(es) > 1 {
				p_fail(p, .Syntax, "expected single-character string literal after ESCAPE", p.cur)
				return NO_EXPR
			}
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
		if l, lok := try_parse_literal(p); lok {
			skip_pg_cast(p)
			if l.kind == .Null {
				null_listed = true
			} else if !p_push(p, &list, l) {
				return nil, false, false
			}
		} else {
			all_literal = false
			skip_to(p, proc(p: ^Parser) -> bool { return p.cur.kind == .Comma || p.cur.kind == .RBracket })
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
		if !p_expect(p, .RParen, "expected ')' closing ARRAY") {
			return NO_EXPR
		}
		skip_pg_cast(p)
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
		for depth := 1; p.cur.kind != .Eof && depth > 0 && p.err.kind == .None; {
			if p_is_kw(p, "CASE") { depth += 1 } else if p_is_kw(p, "END") { depth -= 1 }
			p_advance(p)
		}
		return p_unsupported(p, tok)
	}
	if lit, lok := try_parse_literal(p); lok {
		skip_pg_cast(p)
		return p_expr(p, tok, Expr{kind = .Literal, lit = lit})
	}

	if tok.kind == .Ident || tok.kind == .Quoted_Ident {
		first_raw := token_raw(p.src, tok)
		is_unquoted := tok.kind == .Ident
		name, nok := p_read_ident(p)
		if !nok {
			return NO_EXPR
		}

		if p.cur.kind == .LParen {
			if is_unquoted && (ascii_eq_fold(first_raw, "LENGTH") || ascii_eq_fold(first_raw, "CHAR_LENGTH") || ascii_eq_fold(first_raw, "CHARACTER_LENGTH")) {
				p_advance(p)
				arg_qual, arg_col, aok := p_read_qualified_name(p)
				if aok && p.cur.kind == .RParen {
					p_advance(p)
					skip_pg_cast(p)
					return p_expr(p, tok, Expr{kind = .Length_Call, ident = arg_col, table_qual = arg_qual})
				}
				skip_open_parens(p, 1)
			} else {
				skip_balanced_parens(p)
			}
			skip_pg_cast(p)
			return p_unsupported(p, tok)
		}

		qual := ""
		if p.cur.kind == .Dot {
			p_advance(p)
			second, sok := p_read_ident(p)
			if !sok {
				p_fail(p, .Syntax, "expected column name after '.' in CHECK expression", p.cur)
				return NO_EXPR
			}
			qual = name
			name = second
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

