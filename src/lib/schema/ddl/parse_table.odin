// SQL `CREATE TABLE`, table constraint, and column definition parsing.
package ddl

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
	p_advance(p)

	tbl := Table_Def {
		schema_name  = schema_name,
		name         = name,
		offset       = name_tok.lo,
		uniques      = make([dynamic]Unique_Constraint, p.a),
		foreign_keys = make([dynamic]Foreign_Key, p.a),
		checks       = make([dynamic]Expr_Index, p.a),
	}
	cols := make([dynamic]Column_Def, p.a)

	for p.cur.kind != .RParen && p.cur.kind != .Eof && p.err.kind == .None {
		if is_table_constraint_start(p) {
			parse_table_constraint(p, &tbl)
		} else if p.cur.kind == .Ident && p.cur.hi - p.cur.lo == 4 && p.src[p.cur.lo] | 0x20 == 'l' && is_table_like_start(p) {
			skip_constraint_tail(p)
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

	tbl.columns = cols[:]
	// In SQLite, a non-composite `INTEGER PRIMARY KEY` (without `DESC`, `WITHOUT ROWID`, or explicit `NOT NULL`)
	// is a rowid alias auto-generated when omitted (inline or single-column table-level).
	if !without_rowid {
		pk_idx, pk_count := -1, 0
		if len(tbl.primary_key) == 1 {
			pk_idx = column_index(&tbl, tbl.primary_key[0])
			pk_count = 1 if pk_idx >= 0 else 0
		} else if len(tbl.primary_key) == 0 {
			for col, i in tbl.columns {
				if col.primary_key {
					pk_idx = i
					pk_count += 1
				}
			}
		}
		if pk_count == 1 {
			col := &tbl.columns[pk_idx]
			if col.type.exact_integer && !col.explicit_not_null && !col.pk_desc && !tbl.pk_desc {
				col.has_default = true
			}
		}
	}

	_ = p_push(p, &p.tables, tbl)
}

@(private = "file", rodata)
TABLE_CONSTRAINT_KWS := [?]string{"CONSTRAINT", "PRIMARY", "UNIQUE", "FOREIGN", "CHECK", "FULLTEXT", "SPATIAL"}

@(private = "file")
is_table_like_start :: proc(p: ^Parser) -> bool {
	if !p_is_kw(p, "LIKE") {
		return false
	}
	ahead := p.lex
	t := p.peek_tok if p.has_peek else lexer_next(&ahead)
	if t.kind != .Ident && t.kind != .Quoted_Ident {
		return false
	}
	t = lexer_next(&ahead)
	if t.kind == .Dot {
		t = lexer_next(&ahead)
		if t.kind != .Ident && t.kind != .Quoted_Ident {
			return false
		}
		t = lexer_next(&ahead)
	}
	return token_is_any_kw(p.src, t, "INCLUDING", "EXCLUDING")
}

@(private)
is_table_constraint_start :: proc(p: ^Parser) -> bool {
	if p.cur.kind != .Ident {
		return false
	}
	if token_is_any_kw(p.src, p.cur, ..TABLE_CONSTRAINT_KWS[:]) {
		return true
	}
	if p_is_any_kw(p, "INDEX", "KEY") {
		pk := p_peek(p)
		if pk.kind == .LParen || token_is_kw(p.src, pk, "USING") {
			return true
		}
		if pk.kind == .Quoted_Ident || (pk.kind == .Ident && !is_param_sql_type(token_raw(p.src, pk))) {
			// `KEY name (cols)` or `KEY name USING ...` names an index, `key mood` is a column of a named type.
			ahead := p.lex
			next := lexer_next(&ahead)
			return next.kind == .LParen || token_is_kw(p.src, next, "USING")
		}
	}
	if p_is_kw(p, "EXCLUDE") {
		pk := p_peek(p)
		return pk.kind == .LParen || token_is_kw(p.src, pk, "USING")
	}
	return false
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
		if p_eat_kw(p, "USING") && p.cur.kind == .Ident { p_advance(p) }
		cols, single_desc := parse_column_name_list(p)
		if p.err.kind != .None {
			return
		}
		skip_constraint_tail(p)
		tbl.primary_key = cols
		tbl.pk_desc = single_desc
		_ = p_push(p, &tbl.uniques, Unique_Constraint{columns = cols, primary = true})
		return
	}

	if p_eat_kw(p, "UNIQUE") {
		if p_eat_kw(p, "NULLS") {
			_ = p_eat_kw(p, "NOT")
			_ = p_eat_kw(p, "DISTINCT")
		}
		_ = p_eat_any_kw(p, "INDEX", "KEY")
		if (p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident) && !p_is_kw(p, "USING") {
			_, _ = p_read_ident(p)
		}
		if p_eat_kw(p, "USING") && p.cur.kind == .Ident { p_advance(p) }
		cols, _ := parse_column_name_list(p)
		if p.err.kind != .None {
			return
		}
		skip_constraint_tail(p)
		_ = p_push(p, &tbl.uniques, Unique_Constraint{columns = cols})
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
		cols, _ := parse_column_name_list(p)
		if p.err.kind != .None {
			return
		}
		if !p_eat_kw(p, "REFERENCES") {
			p_fail(p, .Syntax, "expected REFERENCES in FOREIGN KEY constraint", p.cur)
			return
		}
		if fk, fok := parse_references_clause(p, cname, cols); fok {
			skip_constraint_tail(p)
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
parse_column_name_list :: proc(p: ^Parser) -> (cols: []string, single_desc: bool) {
	if !p_expect(p, .LParen, "expected '(' for column list") {
		return nil, false
	}
	list := make([dynamic]string, p.a)
	desc_seen := false
	for p.cur.kind != .RParen && p.cur.kind != .Eof && p.err.kind == .None {
		nm, ok := p_read_ident(p)
		if !ok {
			p_fail(p, .Syntax, "expected column name in constraint column list", p.cur)
			return nil, false
		}
		if !p_push(p, &list, nm) {
			return nil, false
		}
		skip_balanced_parens(p)
		for {
			if p_eat_kw(p, "DESC") {
				desc_seen = true
				continue
			}
			if p_eat_kw(p, "ASC") {
				continue
			}
			if p_eat_kw(p, "COLLATE") {
				_ = skip_qualified_name(p, allow_string = true)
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
		return nil, false
	}
	return list[:], len(list) == 1 && desc_seen
}

@(private = "file")
parse_references_clause :: proc(p: ^Parser, cname: string, cols: []string) -> (fk: Foreign_Key, ok: bool) {
	ref_schema, ref_tbl, rok := p_read_qualified_name(p)
	if !rok {
		p_fail(p, .Syntax, "expected referenced table name after REFERENCES", p.cur)
		return {}, false
	}
	full_ref, jok := join_qualified(p, ref_schema, ref_tbl)
	if !jok {
		return {}, false
	}
	ref_cols: []string
	if p.cur.kind == .LParen {
		ref_cols, _ = parse_column_name_list(p)
		if p.err.kind != .None {
			return {}, false
		}
		if len(ref_cols) > 0 && len(ref_cols) != len(cols) {
			p_fail(p, .Syntax, "foreign key column count mismatch: REFERENCES lists a different number of columns than the local columns", p.cur, column = cols[0] if len(cols) > 0 else "")
			return {}, false
		}
	}
	match_full := false
	for p.err.kind == .None {
		if p_eat_kw(p, "MATCH") {
			if p_eat_kw(p, "FULL") {
				match_full = true
			} else if p.cur.kind == .Ident {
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
	return Foreign_Key{name = cname, columns = cols, ref_table = full_ref, ref_columns = ref_cols, match_full = match_full}, true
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

@(private = "file", rodata)
COL_CONSTRAINT_KWS := [?]string{
	"NOT", "NULL", "PRIMARY", "UNIQUE", "DEFAULT", "CHECK", "REFERENCES",
	"CONSTRAINT", "COLLATE", "COMMENT", "AUTO_INCREMENT", "AUTOINCREMENT",
	"GENERATED", "ON", "DEFERRABLE", "INITIALLY", "ENFORCED", "AS",
}

@(private)
is_col_constraint_kw :: proc "contextless" (p: ^Parser) -> bool {
	if p.cur.kind != .Ident {
		return false
	}
	return token_is_any_kw(p.src, p.cur, ..COL_CONSTRAINT_KWS[:])
}

@(private = "file")
parse_column_def :: proc(p: ^Parser) -> (col: Column_Def, ok: bool) {
	tok := p.cur
	cname, nok := p_read_ident(p)
	if !nok {
		p_fail(p, .Syntax, "expected column name in CREATE TABLE", tok)
		return {}, false
	}
	col = {name = cname, offset = tok.lo}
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
			local_cols, rerr := rules.make_slice_checked(string, 1, p.a)
			if rerr != nil {
				p_oom(p)
				return {}, false
			}
			local_cols[0] = col.name
			fk, fok := parse_references_clause(p, cname_c, local_cols)
			if !fok {
				return {}, false
			}
			col.references = fk
		} else if p_eat_kw(p, "GENERATED") || (p_is_kw(p, "AS") && p_peek(p).kind == .LParen) {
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
			_ = skip_qualified_name(p, allow_string = true)
		} else if p_eat_kw(p, "COMMENT") {
			if p.cur.kind == .String {
				p_advance(p)
			}
		} else if p_eat_kw(p, "ON") {
			_ = p_eat_any_kw(p, "UPDATE", "DELETE")
			skip_default_expr_tail(p)
		} else if p_is_any_kw(p, "DEFERRABLE", "INITIALLY", "ENFORCED") {
			consume_deferrable(p)
		} else {
			p_fail(p, .Syntax, "unexpected token in column definition", p.cur, column = col.name)
			return {}, false
		}
	}

	col.checks = checks[:]
	return col, true
}
