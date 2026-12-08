package sql

// Parsing for window specifications (`OVER (...)`, `WINDOW w AS (...)`),
// `PIVOT` / `UNPIVOT` (both `FROM tbl PIVOT (...)` and DuckDB-style top-level statements),
// and `DESCRIBE` / `SUMMARIZE` statements.

@(private)
parse_order_by_list :: proc(p: ^Parser) -> ([]Order_Item, bool) {
	oitems := make([dynamic]Order_Item, 0, 4, p.alloc)
	for p.err.kind == .None {
		otok := p.cur
		oe := parse_expr(p)
		if p.err.kind != .None {
			return nil, false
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
				return nil, false
			}
		}
		if _, err := append(&oitems, oi); err != nil {
			p_fail(p, .Memory, "out of memory", otok)
			return nil, false
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	return oitems[:], true
}

@(private = "file")
parse_frame_bound :: proc(p: ^Parser) -> (bound: Frame_Bound, ok: bool) {
	if p_eat_kw(p, "UNBOUNDED") {
		if p_eat_kw(p, "PRECEDING") {
			return {kind = .Unbounded_Preceding}, true
		}
		if p_eat_kw(p, "FOLLOWING") {
			return {kind = .Unbounded_Following}, true
		}
		p_fail(p, .Syntax, "expected PRECEDING or FOLLOWING after UNBOUNDED", p.cur)
		return {}, false
	}
	if p_eat_kw(p, "CURRENT") {
		if !p_eat_kw(p, "ROW") {
			p_fail(p, .Syntax, "expected ROW after CURRENT", p.cur)
			return {}, false
		}
		return {kind = .Current_Row}, true
	}
	e := parse_expr(p)
	if p.err.kind != .None {
		return {}, false
	}
	if p_eat_kw(p, "PRECEDING") {
		return {kind = .Preceding, expr = e}, true
	}
	if p_eat_kw(p, "FOLLOWING") {
		return {kind = .Following, expr = e}, true
	}
	p_fail(p, .Syntax, "expected PRECEDING or FOLLOWING in window frame bound", p.cur)
	return {}, false
}

@(private)
parse_window_spec_body :: proc(p: ^Parser) -> (spec: Window_Spec, ok: bool) {
	spec.offset = int(p.cur.lo)
	if !p_expect(p, .LParen, "expected '(' to start window specification") {
		return {}, false
	}
	// Optional base window name reference: `OVER (w ORDER BY ...)`
	if (p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident) &&
	   !p_is_kw(p, "PARTITION") && !p_is_kw(p, "ORDER") &&
	   !p_is_kw(p, "ROWS") && !p_is_kw(p, "RANGE") && !p_is_kw(p, "GROUPS") {
		rname, rok := p_read_ident(p)
		if !rok {
			return {}, false
		}
		spec.ref_name = rname
	}
	if p_eat_kw(p, "PARTITION") {
		if !p_eat_kw(p, "BY") {
			p_fail(p, .Syntax, "expected BY after PARTITION", p.cur)
			return {}, false
		}
		pexprs := make([dynamic]^Expr, 0, 4, p.alloc)
		for p.err.kind == .None {
			pe := parse_expr(p)
			if p.err.kind != .None {
				return {}, false
			}
			if _, aerr := append(&pexprs, pe); aerr != nil {
				p_fail(p, .Memory, "out of memory", p.cur)
				return {}, false
			}
			if p.cur.kind == .Comma {
				p_advance(p)
				continue
			}
			break
		}
		spec.partition_by = pexprs[:]
	}
	if p_eat_kw(p, "ORDER") {
		if !p_eat_kw(p, "BY") {
			p_fail(p, .Syntax, "expected BY after ORDER in OVER clause", p.cur)
			return {}, false
		}
		oitems, ook := parse_order_by_list(p)
		if !ook {
			return {}, false
		}
		spec.order_by = oitems
	}
	if p_is_kw(p, "GROUPS") {
		p_fail(p, .Syntax, "GROUPS window frame mode is not supported", p.cur)
		return {}, false
	}
	if p_is_kw(p, "ROWS") || p_is_kw(p, "RANGE") {
		spec.frame_mode = .Rows if p_is_kw(p, "ROWS") else .Range
		spec.has_frame = true
		p_advance(p)
		if p_eat_kw(p, "BETWEEN") {
			sbound, sok := parse_frame_bound(p)
			if !sok {
				return {}, false
			}
			if !p_eat_kw(p, "AND") {
				p_fail(p, .Syntax, "expected AND in window frame BETWEEN clause", p.cur)
				return {}, false
			}
			ebound, eok := parse_frame_bound(p)
			if !eok {
				return {}, false
			}
			spec.frame_start = sbound
			spec.frame_end = ebound
		} else {
			sbound, sok := parse_frame_bound(p)
			if !sok {
				return {}, false
			}
			spec.frame_start = sbound
			spec.frame_end = {kind = .Current_Row}
		}
	}
	if !p_expect(p, .RParen, "expected ')' to close window specification") {
		return {}, false
	}
	return spec, true
}

@(private)
parse_over_clause :: proc(p: ^Parser) -> ^Window_Spec {
	tok := p_advance(p) // OVER
	ws, aerr := new(Window_Spec, p.alloc)
	if aerr != nil {
		p_fail(p, .Memory, "out of memory", tok)
		return nil
	}
	if p.cur.kind == .LParen {
		spec, ok := parse_window_spec_body(p)
		if !ok {
			return nil
		}
		ws^ = spec
		return ws
	}
	rname, rok := p_read_ident(p)
	if !rok {
		return nil
	}
	ws^ = {ref_name = rname, offset = int(tok.lo)}
	return ws
}

@(private)
parse_named_windows :: proc(p: ^Parser) -> []Named_Window {
	wins := make([dynamic]Named_Window, 0, 2, p.alloc)
	for p.err.kind == .None {
		tok := p.cur
		wname, wok := p_read_ident(p)
		if !wok {
			return nil
		}
		for prev in wins {
			if ascii_eq_fold(prev.name, wname) {
				p_fail(p, .Semantic, "duplicate window name in WINDOW clause", tok)
				return nil
			}
		}
		if !p_eat_kw(p, "AS") {
			p_fail(p, .Syntax, "expected AS after window name", p.cur)
			return nil
		}
		spec, sok := parse_window_spec_body(p)
		if !sok {
			return nil
		}
		if _, aerr := append(&wins, Named_Window{name = wname, spec = spec, offset = int(tok.lo)}); aerr != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return nil
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	return wins[:]
}

// ---- PIVOT / UNPIVOT parsing

@(private = "file")
parse_pivot_agg_list :: proc(p: ^Parser) -> ([]Pivot_Agg, bool) {
	aggs := make([dynamic]Pivot_Agg, 0, 2, p.alloc)
	for p.err.kind == .None {
		tok := p.cur
		e := parse_expr(p)
		if p.err.kind != .None {
			return nil, false
		}
		if e == nil || e.kind != .Call || !is_agg_func(e.func_kind) || e.over != nil {
			p_fail(p, .Semantic, "PIVOT requires aggregate functions (e.g. SUM, COUNT, AVG, MIN, MAX)", tok)
			return nil, false
		}
		alias, has_alias := p_parse_optional_alias(p)
		if p.err.kind != .None {
			return nil, false
		}
		if _, aerr := append(&aggs, Pivot_Agg{expr = e, alias = alias, has_alias = has_alias, offset = int(tok.lo)}); aerr != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return nil, false
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	return aggs[:], true
}

@(private = "file")
parse_pivot_in_list :: proc(p: ^Parser) -> ([]Pivot_In_Item, bool) {
	if !p_expect(p, .LParen, "expected '(' after IN in PIVOT") {
		return nil, false
	}
	if p.cur.kind == .RParen {
		p_fail(p, .Syntax, "PIVOT IN list cannot be empty", p.cur)
		return nil, false
	}
	items := make([dynamic]Pivot_In_Item, 0, 4, p.alloc)
	for p.err.kind == .None {
		tok := p.cur
		e := parse_expr(p)
		if p.err.kind != .None {
			return nil, false
		}
		alias, has_alias := p_parse_optional_alias(p)
		if p.err.kind != .None {
			return nil, false
		}
		if _, aerr := append(&items, Pivot_In_Item{expr = e, alias = alias, has_alias = has_alias, offset = int(tok.lo)}); aerr != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return nil, false
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	if !p_expect(p, .RParen, "expected ')' to close PIVOT IN list") {
		return nil, false
	}
	return items[:], true
}

@(private)
parse_pivot_suffix :: proc(p: ^Parser, base: Table_Ref) -> Table_Ref {
	tok := p_advance(p) // PIVOT
	if !p_expect(p, .LParen, "expected '(' after PIVOT") {
		return {cte_idx = -1, embed_idx = -1}
	}
	aggs, aok := parse_pivot_agg_list(p)
	if !aok {
		return {cte_idx = -1, embed_idx = -1}
	}
	if !p_eat_kw(p, "FOR") {
		p_fail(p, .Syntax, "expected FOR after PIVOT aggregate list", p.cur)
		return {cte_idx = -1, embed_idx = -1}
	}
	on_expr := parse_concat(p)
	if p.err.kind != .None {
		return {cte_idx = -1, embed_idx = -1}
	}
	in_items: []Pivot_In_Item
	if p_eat_kw(p, "IN") {
		ii, iok := parse_pivot_in_list(p)
		if !iok {
			return {cte_idx = -1, embed_idx = -1}
		}
		in_items = ii
	}
	if !p_expect(p, .RParen, "expected ')' to close PIVOT") {
		return {cte_idx = -1, embed_idx = -1}
	}
	alias, has_alias := p_parse_optional_alias(p)
	if p.err.kind != .None {
		return {cte_idx = -1, embed_idx = -1}
	}

	inp, ierr := new(Table_Ref, p.alloc)
	spec, serr := new(Pivot_Spec, p.alloc)
	if ierr != nil || serr != nil {
		p_fail(p, .Memory, "out of memory", tok)
		return {cte_idx = -1, embed_idx = -1}
	}
	inp^ = base
	spec^ = {
		input    = inp,
		on_expr  = on_expr,
		in_items = in_items,
		aggs     = aggs,
		offset   = int(tok.lo),
	}
	return {
		source    = .Pivot,
		name      = alias if has_alias else "_pivot",
		alias     = alias if has_alias else "_pivot",
		has_alias = has_alias,
		cte_idx   = -1,
		embed_idx = -1,
		pivot     = spec,
		offset    = int(tok.lo),
	}
}

@(private)
parse_unpivot_suffix :: proc(p: ^Parser, base: Table_Ref) -> Table_Ref {
	tok := p_advance(p) // UNPIVOT
	include_nulls := false
	if p_eat_kw(p, "INCLUDE") {
		if !p_eat_kw(p, "NULLS") {
			p_fail(p, .Syntax, "expected NULLS after INCLUDE", p.cur)
			return {cte_idx = -1, embed_idx = -1}
		}
		include_nulls = true
	} else if p_eat_kw(p, "EXCLUDE") {
		if !p_eat_kw(p, "NULLS") {
			p_fail(p, .Syntax, "expected NULLS after EXCLUDE", p.cur)
			return {cte_idx = -1, embed_idx = -1}
		}
	}
	if !p_expect(p, .LParen, "expected '(' after UNPIVOT") {
		return {cte_idx = -1, embed_idx = -1}
	}
	val_col, vok := p_read_ident(p)
	if !vok {
		return {cte_idx = -1, embed_idx = -1}
	}
	if !p_eat_kw(p, "FOR") {
		p_fail(p, .Syntax, "expected FOR in UNPIVOT", p.cur)
		return {cte_idx = -1, embed_idx = -1}
	}
	name_col, nok := p_read_ident(p)
	if !nok {
		return {cte_idx = -1, embed_idx = -1}
	}
	if !p_eat_kw(p, "IN") {
		p_fail(p, .Syntax, "expected IN in UNPIVOT", p.cur)
		return {cte_idx = -1, embed_idx = -1}
	}
	if !p_expect(p, .LParen, "expected '(' after IN in UNPIVOT") {
		return {cte_idx = -1, embed_idx = -1}
	}
	if p.cur.kind == .RParen {
		p_fail(p, .Syntax, "UNPIVOT IN list cannot be empty", p.cur)
		return {cte_idx = -1, embed_idx = -1}
	}
	cols := make([dynamic]Unpivot_Col, 0, 4, p.alloc)
	for p.err.kind == .None {
		ctok := p.cur
		cname, cok := p_read_ident(p)
		if !cok {
			return {cte_idx = -1, embed_idx = -1}
		}
		calias, has_ca := p_parse_optional_alias(p)
		if p.err.kind != .None {
			return {cte_idx = -1, embed_idx = -1}
		}
		if _, aerr := append(&cols, Unpivot_Col{col = cname, alias = calias, has_alias = has_ca, offset = int(ctok.lo)}); aerr != nil {
			p_fail(p, .Memory, "out of memory", ctok)
			return {cte_idx = -1, embed_idx = -1}
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	if !p_expect(p, .RParen, "expected ')' after UNPIVOT IN list") {
		return {cte_idx = -1, embed_idx = -1}
	}
	if !p_expect(p, .RParen, "expected ')' to close UNPIVOT") {
		return {cte_idx = -1, embed_idx = -1}
	}
	alias, has_alias := p_parse_optional_alias(p)
	if p.err.kind != .None {
		return {cte_idx = -1, embed_idx = -1}
	}

	inp, ierr := new(Table_Ref, p.alloc)
	spec, serr := new(Unpivot_Spec, p.alloc)
	if ierr != nil || serr != nil {
		p_fail(p, .Memory, "out of memory", tok)
		return {cte_idx = -1, embed_idx = -1}
	}
	inp^ = base
	spec^ = {
		input         = inp,
		value_col     = val_col,
		name_col      = name_col,
		cols          = cols[:],
		include_nulls = include_nulls,
		offset        = int(tok.lo),
	}
	return {
		source    = .Unpivot,
		name      = alias if has_alias else "_unpivot",
		alias     = alias if has_alias else "_unpivot",
		has_alias = has_alias,
		cte_idx   = -1,
		embed_idx = -1,
		unpivot   = spec,
		offset    = int(tok.lo),
	}
}

@(private = "file")
wrap_table_as_select_star :: proc(p: ^Parser, tbl: Table_Ref) -> ^Select_Stmt {
	stmt, serr := new(Select_Stmt, p.alloc)
	items, ierr := make([]Select_Item, 1, p.alloc)
	if serr != nil || ierr != nil {
		p_fail(p, .Memory, "out of memory", p.cur)
		return nil
	}
	items[0] = {kind = .Star, table_idx = -1, offset = tbl.offset}
	stmt^ = {
		items    = items,
		has_from = true,
		from     = tbl,
	}
	return stmt
}

// DuckDB-style `PIVOT <tbl> ON <expr> [IN (...)] [USING <agg>, ...] [GROUP BY ...] [ORDER BY ...] [LIMIT ...] [OFFSET ...]`
@(private)
parse_pivot_stmt :: proc(p: ^Parser) -> ^Select_Stmt {
	tok := p_advance(p) // PIVOT
	base := parse_table_ref(p)
	if p.err.kind != .None {
		return nil
	}
	if !p_eat_kw(p, "ON") {
		p_fail(p, .Syntax, "expected ON after PIVOT table", p.cur)
		return nil
	}
	// Parse ON column expression without swallowing `IN (...)` as an `In_List` boolean operator.
	on_expr := parse_concat(p)
	if p.err.kind != .None {
		return nil
	}
	in_items: []Pivot_In_Item
	if p_eat_kw(p, "IN") {
		ii, iok := parse_pivot_in_list(p)
		if !iok {
			return nil
		}
		in_items = ii
	}
	aggs: []Pivot_Agg
	if p_eat_kw(p, "USING") {
		al, aok := parse_pivot_agg_list(p)
		if !aok {
			return nil
		}
		aggs = al
	} else {
		// Default to COUNT(*) when USING is omitted.
		cnt := p_new_expr(p, {kind = .Call, offset = int(tok.lo), func_name = "count", func_kind = .Count, star = true})
		al, aerr := make([]Pivot_Agg, 1, p.alloc)
		if cnt == nil || aerr != nil {
			p_fail(p, .Memory, "out of memory", tok)
			return nil
		}
		al[0] = {expr = cnt, offset = int(tok.lo)}
		aggs = al
	}
	group_by: []^Expr
	has_group_by := false
	if p_eat_kw(p, "GROUP") {
		if !p_eat_kw(p, "BY") {
			p_fail(p, .Syntax, "expected BY after GROUP in PIVOT", p.cur)
			return nil
		}
		has_group_by = true
		gexprs := make([dynamic]^Expr, 0, 4, p.alloc)
		for p.err.kind == .None {
			ge := parse_expr(p)
			if p.err.kind != .None {
				return nil
			}
			if _, gerr := append(&gexprs, ge); gerr != nil {
				p_fail(p, .Memory, "out of memory", p.cur)
				return nil
			}
			if p.cur.kind == .Comma {
				p_advance(p)
				continue
			}
			break
		}
		group_by = gexprs[:]
	}

	inp, ierr := new(Table_Ref, p.alloc)
	spec, serr := new(Pivot_Spec, p.alloc)
	if ierr != nil || serr != nil {
		p_fail(p, .Memory, "out of memory", tok)
		return nil
	}
	inp^ = base
	spec^ = {
		input        = inp,
		on_expr      = on_expr,
		in_items     = in_items,
		aggs         = aggs,
		group_by     = group_by,
		has_group_by = has_group_by,
		offset       = int(tok.lo),
	}
	tbl := Table_Ref{
		source    = .Pivot,
		name      = "_pivot",
		alias     = "_pivot",
		cte_idx   = -1,
		embed_idx = -1,
		pivot     = spec,
		offset    = int(tok.lo),
	}
	stmt := wrap_table_as_select_star(p, tbl)
	if stmt == nil {
		return nil
	}
	if !parse_order_by_and_limit(p, &stmt.order_by, &stmt.limit, &stmt.limit_param, &stmt.has_limit, &stmt.offset, &stmt.offset_param, &stmt.has_offset) {
		return nil
	}
	return stmt
}

@(private = "file")
is_unpivot_nulls_kw :: proc(p: ^Parser) -> bool {
	return (p_is_kw(p, "INCLUDE") || p_is_kw(p, "EXCLUDE")) && token_is_kw(p.src, p_peek(p), "NULLS")
}

@(private = "file")
eat_unpivot_nulls_opt :: proc(p: ^Parser, include_nulls: ^bool) -> bool {
	if p_eat_kw(p, "INCLUDE") {
		if !p_eat_kw(p, "NULLS") {
			p_fail(p, .Syntax, "expected NULLS after INCLUDE", p.cur)
			return false
		}
		include_nulls^ = true
	} else if p_eat_kw(p, "EXCLUDE") {
		if !p_eat_kw(p, "NULLS") {
			p_fail(p, .Syntax, "expected NULLS after EXCLUDE", p.cur)
			return false
		}
		include_nulls^ = false
	}
	return true
}

// DuckDB-style `UNPIVOT [INCLUDE|EXCLUDE NULLS] <tbl> ON col1, col2, ... [INTO NAME <name_col> VALUE <val_col>] [INCLUDE|EXCLUDE NULLS] [ORDER BY ...] [LIMIT ...]`
@(private)
parse_unpivot_stmt :: proc(p: ^Parser) -> ^Select_Stmt {
	tok := p_advance(p) // UNPIVOT
	include_nulls := false
	if is_unpivot_nulls_kw(p) {
		if !eat_unpivot_nulls_opt(p, &include_nulls) {
			return nil
		}
	}
	base := parse_table_ref(p)
	if p.err.kind != .None {
		return nil
	}
	if !p_eat_kw(p, "ON") {
		p_fail(p, .Syntax, "expected ON after UNPIVOT table", p.cur)
		return nil
	}
	cols := make([dynamic]Unpivot_Col, 0, 4, p.alloc)
	for p.err.kind == .None {
		ctok := p.cur
		cname, cok := p_read_ident(p)
		if !cok {
			return nil
		}
		calias := ""
		has_ca := false
		if !is_unpivot_nulls_kw(p) {
			calias, has_ca = p_parse_optional_alias(p)
			if p.err.kind != .None {
				return nil
			}
		}
		if _, aerr := append(&cols, Unpivot_Col{col = cname, alias = calias, has_alias = has_ca, offset = int(ctok.lo)}); aerr != nil {
			p_fail(p, .Memory, "out of memory", ctok)
			return nil
		}
		if p.cur.kind == .Comma {
			p_advance(p)
			continue
		}
		break
	}
	if is_unpivot_nulls_kw(p) {
		if !eat_unpivot_nulls_opt(p, &include_nulls) {
			return nil
		}
	}
	name_col := "name"
	val_col := "value"
	if p_eat_kw(p, "INTO") {
		if !p_eat_kw(p, "NAME") {
			p_fail(p, .Syntax, "expected NAME after INTO in UNPIVOT", p.cur)
			return nil
		}
		nc, nok := p_read_ident(p)
		if !nok {
			return nil
		}
		name_col = nc
		if !p_eat_kw(p, "VALUE") {
			p_fail(p, .Syntax, "expected VALUE after NAME column in UNPIVOT", p.cur)
			return nil
		}
		vc, vok := p_read_ident(p)
		if !vok {
			return nil
		}
		val_col = vc
	}
	if is_unpivot_nulls_kw(p) {
		if !eat_unpivot_nulls_opt(p, &include_nulls) {
			return nil
		}
	}
	inp, ierr := new(Table_Ref, p.alloc)
	spec, serr := new(Unpivot_Spec, p.alloc)
	if ierr != nil || serr != nil {
		p_fail(p, .Memory, "out of memory", tok)
		return nil
	}
	inp^ = base
	spec^ = {
		input         = inp,
		value_col     = val_col,
		name_col      = name_col,
		cols          = cols[:],
		include_nulls = include_nulls,
		offset        = int(tok.lo),
	}
	tbl := Table_Ref{
		source    = .Unpivot,
		name      = "_unpivot",
		alias     = "_unpivot",
		cte_idx   = -1,
		embed_idx = -1,
		unpivot   = spec,
		offset    = int(tok.lo),
	}
	stmt := wrap_table_as_select_star(p, tbl)
	if stmt == nil {
		return nil
	}
	if !parse_order_by_and_limit(p, &stmt.order_by, &stmt.limit, &stmt.limit_param, &stmt.has_limit, &stmt.offset, &stmt.offset_param, &stmt.has_offset) {
		return nil
	}
	return stmt
}

// `DESCRIBE [tbl | SELECT ...]` / `DESC [tbl | SELECT ...]` / `SUMMARIZE [tbl | SELECT ...]`
@(private)
parse_meta_stmt :: proc(p: ^Parser, is_summarize: bool) -> ^Select_Stmt {
	tok := p_advance(p) // DESCRIBE / DESC / SUMMARIZE
	src_tbl, aerr := new(Table_Ref, p.alloc)
	if aerr != nil {
		p_fail(p, .Memory, "out of memory", tok)
		return nil
	}
	consumed_query := false
	if p.cur.kind == .Eof || p.cur.kind == .Semi || p.cur.kind == .RParen ||
	   p_is_kw(p, "ORDER") || p_is_kw(p, "LIMIT") || p_is_kw(p, "OFFSET") {
		src_tbl^ = {source = .Main, name = "_", alias = "_", cte_idx = -1, embed_idx = -1, offset = int(tok.lo)}
	} else if p_is_kw(p, "SELECT") || p_is_kw(p, "WITH") || p_is_kw(p, "PIVOT") || p_is_kw(p, "UNPIVOT") {
		sub := parse_query(p)
		if p.err.kind != .None {
			return nil
		}
		src_tbl^ = {source = .Subquery, name = "_meta_src", alias = "_meta_src", subquery = sub, cte_idx = -1, embed_idx = -1, offset = int(tok.lo)}
		consumed_query = true
	} else {
		src_tbl^ = parse_table_ref(p)
		if p.err.kind != .None {
			return nil
		}
	}
	tbl := Table_Ref{
		source    = .Summarize if is_summarize else .Describe,
		name      = "_summarize" if is_summarize else "_describe",
		alias     = "_summarize" if is_summarize else "_describe",
		cte_idx   = -1,
		embed_idx = -1,
		meta_src  = src_tbl,
		offset    = int(tok.lo),
	}
	stmt := wrap_table_as_select_star(p, tbl)
	if stmt == nil {
		return nil
	}
	if !consumed_query {
		if !parse_order_by_and_limit(p, &stmt.order_by, &stmt.limit, &stmt.limit_param, &stmt.has_limit, &stmt.offset, &stmt.offset_param, &stmt.has_offset) {
			return nil
		}
	}
	return stmt
}
