// SQL `CREATE TABLE` column, type, default, and constraint parsing.
package ddl

import "core:strconv"
import "core:strings"
import "stury:lib/schema/rules"

@(private)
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
	without_rowid := false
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
		} else if depth == 0 && p_eat_kw(p, "WITHOUT") {
			if p_eat_kw(p, "ROWID") {
				without_rowid = true
			}
			continue
		}
		p_advance(p)
	}
	if p.err.kind != .None {
		return
	}

	// In SQLite, a non-composite `INTEGER PRIMARY KEY` (without `DESC`, `WITHOUT ROWID`, or explicit `NOT NULL`)
	// is a rowid alias auto-generated when omitted.
	if !without_rowid {
		if len(tbl.primary_key) == 0 {
			pk_idx, pk_count := -1, 0
			for col, i in cols {
				if col.primary_key {
					pk_idx = i
					pk_count += 1
				}
			}
			if pk_count == 1 && cols[pk_idx].type.exact_integer && !cols[pk_idx].explicit_not_null && !cols[pk_idx].pk_desc {
				cols[pk_idx].has_default = true
			}
		} else if len(tbl.primary_key) == 1 {
			for &col in cols {
				if ascii_eq_fold(col.name, tbl.primary_key[0]) {
					if col.type.exact_integer && !col.explicit_not_null {
						col.has_default = true
					}
					break
				}
			}
		}
	}

	tbl.columns = cols[:]
	_ = p_push(p, &p.tables, tbl)
}

@(private)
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

@(private)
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

@(private)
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
				col.explicit_not_null = true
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
			if p_eat_kw(p, "DESC") {
				col.pk_desc = true
			} else {
				_ = p_eat_kw(p, "ASC")
			}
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

@(private = "file", rodata)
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
		t.exact_integer = spec.name == "INTEGER"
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
	if t.has_len || t.unsigned || t.is_array {
		t.exact_integer = false
	}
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

@(private)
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

@(private)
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

@(private)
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

