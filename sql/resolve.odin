package sql

import "base:runtime"
import "core:strconv"
import "stury:lib/core/tape"

// Semantic analysis for stateless SQL: table/CTE/LATERAL/UNNEST resolution,
// USING desugaring, equi-join key extraction, GROUP BY / aggregate validation,
// and execution-mode classification.

@(private = "file")
is_main_placeholder :: proc "contextless" (name: string) -> bool {
	return name == "_" || name == "$" || ascii_eq_fold(name, "input") || ascii_eq_fold(name, "self")
}

@(private)
in_name_list :: proc "contextless" (list: []string, target: string) -> bool {
	for s in list {
		if s == target {
			return true
		}
	}
	return false
}

@(private = "file")
find_cte :: proc "contextless" (ctes: []Cte, name: string) -> int {
	// Search newest-first so inner CTEs shadow outer CTEs cleanly.
	for i := len(ctes) - 1; i >= 0; i -= 1 {
		if ascii_eq_fold(ctes[i].name, name) {
			return i
		}
	}
	return -1
}

@(private = "file")
resolve_table_ref :: proc(a: ^Analyzer, tbl: ^Table_Ref, ctes: []Cte, is_join: bool) {
	if tbl == nil {
		return
	}
	switch tbl.source {
	case .Subquery, .Unnest:
		return
	case .Embed:
		if tbl.embed_src != nil {
			resolve_table_ref(a, tbl.embed_src, ctes, is_join = false)
		}
		return
	case .Main, .Aux, .Cte:
	}
	if tbl.is_uri {
		tbl.source = .Aux
		tbl.cte_idx = -1
		return
	}
	if tbl.is_param {
		tbl.source = .Aux
		tbl.cte_idx = -1
		record_ref_var(a, tbl.name)
		return
	}
	if idx := find_cte(ctes, tbl.name); idx >= 0 {
		tbl.source = .Cte
		tbl.cte_idx = idx
		return
	}
	if is_main_placeholder(tbl.name) {
		tbl.source = .Main
		tbl.cte_idx = -1
		return
	}
	if is_join || in_name_list(a.opts.aux_names, tbl.name) || in_name_list(a.opts.visible_vars, tbl.name) {
		tbl.source = .Aux
		tbl.cte_idx = -1
		if in_name_list(a.opts.visible_vars, tbl.name) && !in_name_list(a.opts.aux_names, tbl.name) {
			record_ref_var(a, tbl.name)
		}
		return
	}
	tbl.source = .Main
	tbl.cte_idx = -1
}

@(private = "file")
Analyzer :: struct {
	prog:         ^Program,
	opts:         Compile_Options,
	max_depth:    int,
	err:          Compile_Error,
	cur_stmt:      ^Select_Stmt,
	outer_tables:  []Table_Ref,
	blocked_outer: []Table_Ref, // outer explicit table aliases forbidden inside non-LATERAL subqueries
	aggs:          [dynamic]Agg_Spec,
	ref_vars:     [dynamic]string,
	in_agg:       bool,
}

@(private = "file")
record_ref_var :: proc(a: ^Analyzer, name: string) {
	if name == "" || in_name_list(a.ref_vars[:], name) {
		return
	}
	if _, err := append(&a.ref_vars, name); err != nil {
		a_fail(a, .Memory, 0, "out of memory")
	}
}

@(private)
analyze_and_plan :: proc(prog: ^Program, opts: Compile_Options) -> Compile_Error {
	a := Analyzer{
		prog      = prog,
		opts      = opts,
		max_depth = compile_depth_limit(opts),
	}
	a.aggs.allocator = prog.allocator
	a.ref_vars.allocator = prog.backing
	defer delete(a.ref_vars)

	// Collect `$var` names referenced inside embedded queries first.
	for ep in prog.embeds {
		for rv in ep.referenced_vars {
			cloned, cerr := clone_str(rv, prog.allocator)
			if cerr != nil {
				return {kind = .Memory, message = "out of memory"}
			}
			record_ref_var(&a, cloned)
		}
	}

	// Analyze CTEs in declaration order; each CTE sees only earlier CTEs.
	for i in 0 ..< len(prog.stmt.ctes) {
		cte := &prog.stmt.ctes[i]
		analyze_stmt(&a, cte.query, prog.stmt.ctes[:i], nil)
		if a.err.kind != .None {
			return a.err
		}
	}
	analyze_stmt(&a, prog.stmt, prog.stmt.ctes, nil)
	if a.err.kind != .None {
		return a.err
	}

	if len(a.ref_vars) > 0 {
		rv_slice, rerr := make([]string, len(a.ref_vars), prog.backing)
		if rerr != nil {
			return {kind = .Memory, message = "out of memory"}
		}
		copy(rv_slice, a.ref_vars[:])
		prog.referenced_vars = rv_slice
	}

	classify_program(prog)
	if berr := build_plans(prog); berr != nil {
		return {kind = .Memory, message = "out of memory"}
	}
	prog.reads_main = stmt_reads_main(prog.stmt, prog)
	return {}
}

@(private = "file")
a_fail :: proc(a: ^Analyzer, kind: Error_Kind, offset: int, msg: string) {
	if a.err.kind == .None {
		a.err = {kind = kind, offset = offset, message = msg}
	}
}

@(private)
stmt_table_at :: proc "contextless" (stmt: ^Select_Stmt, idx: int) -> Table_Ref {
	return stmt.from if idx == 0 else stmt.joins[idx - 1].table
}

// Concatenates existing ancestor `outer_tables` with `stmt`'s preceding tables `0 ..< count`
// so nested `LATERAL` subqueries preserve visibility of all enclosing scopes.
@(private = "file")
build_outer_tables :: proc(
	ancestors: []Table_Ref,
	stmt: ^Select_Stmt,
	count: int,
	alloc: runtime.Allocator,
) -> ([]Table_Ref, runtime.Allocator_Error) {
	total := len(ancestors) + count
	out, err := make([]Table_Ref, total, alloc)
	if err != nil {
		return nil, err
	}
	copy(out[:len(ancestors)], ancestors)
	for i in 0 ..< count {
		out[len(ancestors) + i] = stmt_table_at(stmt, i)
	}
	return out, nil
}

// Concatenates two `Table_Ref` slices cleanly in `alloc`.
@(private = "file")
concat_table_refs :: proc(a_list, b_list: []Table_Ref, alloc: runtime.Allocator) -> ([]Table_Ref, runtime.Allocator_Error) {
	if len(a_list) == 0 {
		return b_list, nil
	}
	if len(b_list) == 0 {
		return a_list, nil
	}
	out, err := make([]Table_Ref, len(a_list) + len(b_list), alloc)
	if err != nil {
		return nil, err
	}
	copy(out[:len(a_list)], a_list)
	copy(out[len(a_list):], b_list)
	return out, nil
}

@(private = "file")
matches_blocked_outer :: proc "contextless" (blocked: []Table_Ref, name: string) -> bool {
	for bt in blocked {
		if bt.has_alias && bt.alias != "" && ascii_eq_fold(bt.alias, name) {
			return true
		}
		if !bt.has_alias && bt.name != "" && ascii_eq_fold(bt.name, name) {
			return true
		}
	}
	return false
}

@(private = "file")
matches_blocked_outer_bare :: proc "contextless" (blocked: []Table_Ref, name: string, allow_whole_row: bool) -> bool {
	for bt in blocked {
		if (allow_whole_row || is_direct_unnest_alias(bt)) &&
		   ((bt.has_alias && bt.alias != "" && ascii_eq_fold(bt.alias, name)) ||
		    (!bt.has_alias && bt.name != "" && ascii_eq_fold(bt.name, name))) {
			return true
		}
		if len(bt.col_aliases) > 0 {
			for ca in bt.col_aliases {
				if ascii_eq_fold(ca, name) {
					return true
				}
			}
		} else if bt.source == .Unnest && bt.with_ordinality {
			if ascii_eq_fold(name, "unnest") || ascii_eq_fold(name, "ordinality") {
				return true
			}
		}
	}
	return false
}

@(private = "file")
desugar_using_join :: proc(a: ^Analyzer, stmt: ^Select_Stmt, j: ^Join_Clause, right_idx: int) {
	if len(j.using_cols) == 0 {
		return
	}
	cur: ^Expr
	for col in j.using_cols {
		lparts, lerr := make([]Path_Part, 1, a.prog.allocator)
		rparts, rerr := make([]Path_Part, 1, a.prog.allocator)
		if lerr != nil || rerr != nil {
			a_fail(a, .Memory, j.offset, "out of memory")
			return
		}
		lparts[0] = {kind = .Name, name = col}
		rparts[0] = {kind = .Name, name = col}
		lsteps, lserr := parts_to_steps(lparts, a.prog.allocator)
		rsteps, rserr := parts_to_steps(rparts, a.prog.allocator)
		if lserr != nil || rserr != nil {
			a_fail(a, .Memory, j.offset, "out of memory")
			return
		}
		le, le_err := new(Expr, a.prog.allocator)
		re, re_err := new(Expr, a.prog.allocator)
		eq, eq_err := new(Expr, a.prog.allocator)
		if le_err != nil || re_err != nil || eq_err != nil {
			a_fail(a, .Memory, j.offset, "out of memory")
			return
		}
		// Match left side (table 0 when single left table, else unqualified across 0..<right_idx).
		left_ti := 0 if right_idx == 1 else -1
		le^ = {kind = .Path, offset = j.offset, parts = lparts, table_idx = left_ti, steps = lsteps, alias_ref = -1, agg_idx = -1, embed_idx = -1}
		re^ = {kind = .Path, offset = j.offset, parts = rparts, table_idx = right_idx, steps = rsteps, alias_ref = -1, agg_idx = -1, embed_idx = -1}
		eq^ = {kind = .Binary, offset = j.offset, binary_op = .Eq, a = le, b = re, table_idx = -1, alias_ref = -1, agg_idx = -1, embed_idx = -1}
		if cur == nil {
			cur = eq
		} else {
			comb, cerr := new(Expr, a.prog.allocator)
			if cerr != nil {
				a_fail(a, .Memory, j.offset, "out of memory")
				return
			}
			comb^ = {kind = .Binary, offset = j.offset, binary_op = .And, a = cur, b = eq, table_idx = -1, alias_ref = -1, agg_idx = -1, embed_idx = -1}
			cur = comb
		}
	}
	j.on = cur
	// Also populate `equi_keys` directly so USING joins always use O(1) Hash_Index!
	ekeys, kerr := make([]Equi_Key, len(j.using_cols), a.prog.allocator)
	if kerr != nil {
		a_fail(a, .Memory, j.offset, "out of memory")
		return
	}
	terms := make([dynamic]^Expr, 0, len(j.using_cols), a.prog.allocator)
	if ferr := flatten_and(j.on, &terms, 0, a.max_depth); ferr != nil {
		a_fail(a, .Memory, j.offset, "out of memory")
		return
	}
	for t, i in terms {
		ekeys[i] = {left_expr = t.a, right_expr = t.b}
	}
	j.equi_keys = ekeys
	j.residual = nil
	_ = stmt
}

@(private = "file")
analyze_stmt :: proc(a: ^Analyzer, stmt: ^Select_Stmt, visible_ctes: []Cte, outer_tables: []Table_Ref, blocked_outer: []Table_Ref = nil) {
	prev_stmt := a.cur_stmt
	prev_outer := a.outer_tables
	prev_blocked := a.blocked_outer
	a.cur_stmt = stmt
	a.outer_tables = outer_tables
	a.blocked_outer = blocked_outer
	defer {
		a.cur_stmt = prev_stmt
		a.outer_tables = prev_outer
		a.blocked_outer = prev_blocked
	}
	stmt.outer_table_count = len(outer_tables)

	// Analyze CTEs local to a subquery if any, extending outer `visible_ctes`.
	sub_ctes := visible_ctes
	if len(stmt.ctes) > 0 && stmt != a.prog.stmt {
		combined, cerr := make([]Cte, len(visible_ctes) + len(stmt.ctes), a.prog.allocator)
		if cerr != nil {
			a_fail(a, .Memory, stmt.ctes[0].offset, "out of memory")
			return
		}
		copy(combined[:len(visible_ctes)], visible_ctes)
		for i in 0 ..< len(stmt.ctes) {
			cte := &stmt.ctes[i]
			analyze_stmt(a, cte.query, combined[:len(visible_ctes) + i], nil)
			if a.err.kind != .None {
				return
			}
			combined[len(visible_ctes) + i] = cte^
		}
		sub_ctes = combined
	}

	// Resolve FROM table.
	resolve_table_ref(a, &stmt.from, sub_ctes, is_join = false)
	if a.err.kind != .None {
		return
	}
	if stmt.from.source == .Subquery {
		if stmt.from.is_lateral {
			analyze_stmt(a, stmt.from.subquery, sub_ctes, outer_tables, a.blocked_outer)
		} else {
			blk, berr := concat_table_refs(a.blocked_outer, outer_tables, a.prog.allocator)
			if berr != nil {
				a_fail(a, .Memory, stmt.from.offset, "out of memory")
				return
			}
			analyze_stmt(a, stmt.from.subquery, sub_ctes, nil, blk)
		}
		if a.err.kind != .None {
			return
		}
	} else if stmt.from.source == .Unnest {
		// Standalone `FROM UNNEST(expr)` resolves against outer_tables (if in LATERAL) or main input (table 0).
		resolve_expr(a, stmt, stmt.from.unnest_expr, allow_agg = false, allow_alias = false, max_table = 0, allow_whole_row = false)
		if a.err.kind != .None {
			return
		}
	}

	// Resolve JOIN tables in order (supporting correlated LATERAL & UNNEST referencing preceding tables!).
	stmt.table_count = 1 + len(stmt.joins)
	for &j, ji in stmt.joins {
		resolve_table_ref(a, &j.table, sub_ctes, is_join = true)
		if a.err.kind != .None {
			return
		}
		if (j.kind == .Right || j.kind == .Full) && (j.table.source == .Unnest || j.table.is_lateral) {
			a_fail(a, .Semantic, j.offset, "RIGHT/FULL OUTER JOIN cannot be combined with UNNEST or LATERAL")
			return
		}
		if j.table.source == .Unnest {
			resolve_expr(a, stmt, j.table.unnest_expr, allow_agg = false, allow_alias = false, max_table = ji + 1, allow_whole_row = false)
			if a.err.kind != .None {
				return
			}
		} else if j.table.source == .Embed && j.table.is_lateral {
			j.table.embed_src_table = -1
			if j.table.embed_src == nil {
				if ji + 1 > 1 {
					a_fail(a, .Semantic, j.offset, "ambiguous implicit input for LATERAL embedded table; pass explicit table alias or column")
					return
				}
				j.table.embed_src_table = 0
			} else if !j.table.embed_src.is_uri && !j.table.embed_src.is_param {
				if m := match_table_qualifier(stmt, j.table.embed_src.name, ji + 1); m >= 0 {
					j.table.embed_src_table = m
				} else if ji + 1 == 1 {
					// `JOIN LATERAL ~jq('.x', items)` — unqualified column `items` on table 0!
					j.table.embed_src_table = 0
					new_path, perr := make([]tape.Step, 1 + len(j.table.embed_src.path), a.prog.allocator)
					if perr != nil {
						a_fail(a, .Memory, j.offset, "out of memory")
						return
					}
					new_path[0] = tape.Name(j.table.embed_src.name)
					copy(new_path[1:], j.table.embed_src.path)
					j.table.embed_src.path = new_path
				}
			}
		} else if j.table.source == .Subquery {
			prec, perr := build_outer_tables(a.outer_tables, stmt, ji + 1, a.prog.allocator)
			if perr != nil {
				a_fail(a, .Memory, j.offset, "out of memory")
				return
			}
			if j.table.is_lateral {
				analyze_stmt(a, j.table.subquery, sub_ctes, prec, a.blocked_outer)
			} else {
				blk, berr := concat_table_refs(a.blocked_outer, prec, a.prog.allocator)
				if berr != nil {
					a_fail(a, .Memory, j.offset, "out of memory")
					return
				}
				analyze_stmt(a, j.table.subquery, sub_ctes, nil, blk)
			}
			if a.err.kind != .None {
				return
			}
		}
	}

	// Resolve `table.*` targets and synthesize unique output aliases for SELECT items.
	used_names := make([dynamic]string, 0, len(stmt.items), a.prog.allocator)
	for &item, idx in stmt.items {
		switch item.kind {
		case .Star:
		case .Table_Star:
			ti := match_table_qualifier(stmt, item.table)
			if ti < 0 {
				a_fail(a, .Semantic, item.offset, "unknown table qualifier in SELECT table.*")
				return
			}
			item.table_idx = ti
		case .Expr:
			name, nerr := default_col_name(item, idx, a.prog.allocator)
			if nerr != nil {
				a_fail(a, .Memory, item.offset, "out of memory")
				return
			}
			if !item.has_alias && in_name_list(used_names[:], name) {
				suffix := 2
				for {
					num_buf: [24]u8
					num_s := strconv.write_int(num_buf[:], i64(suffix), 10)
					need := len(name) + 1 + len(num_s)
					stack_buf: [64]u8
					cand: string
					heap_buf: []u8
					if need <= len(stack_buf) {
						copy(stack_buf[:len(name)], name)
						stack_buf[len(name)] = '_'
						copy(stack_buf[len(name) + 1:need], num_s)
						cand = string(stack_buf[:need])
					} else {
						cerr: runtime.Allocator_Error
						heap_buf, cerr = make([]u8, need, a.prog.allocator)
						if cerr != nil {
							a_fail(a, .Memory, item.offset, "out of memory")
							return
						}
						copy(heap_buf[:len(name)], name)
						heap_buf[len(name)] = '_'
						copy(heap_buf[len(name) + 1:], num_s)
						cand = string(heap_buf)
					}
					if !in_name_list(used_names[:], cand) {
						if heap_buf != nil {
							name = string(heap_buf)
						} else {
							cloned, cerr := clone_str(cand, a.prog.allocator)
							if cerr != nil {
								a_fail(a, .Memory, item.offset, "out of memory")
								return
							}
							name = cloned
						}
						break
					}
					if heap_buf != nil {
						delete(heap_buf, a.prog.allocator)
					}
					suffix += 1
				}
			}
			item.alias = name
			if _, uerr := append(&used_names, name); uerr != nil {
				a_fail(a, .Memory, item.offset, "out of memory")
				return
			}
		}
	}

	// Collect aggregates specific to this `Select_Stmt`.
	local_aggs := make([dynamic]Agg_Spec, 0, 4, a.prog.allocator)
	prev_aggs := a.aggs
	a.aggs = local_aggs
	defer {
		stmt.aggregates = a.aggs[:]
		stmt.has_aggregates = len(stmt.aggregates) > 0 || len(stmt.group_by) > 0 || stmt.having != nil
		a.aggs = prev_aggs
	}

	// Resolve JOIN ON / USING clauses (no aggregates, no SELECT aliases).
	for &j, ji in stmt.joins {
		if len(j.using_cols) > 0 {
			if j.table.source == .Unnest || j.table.is_lateral {
				a_fail(a, .Semantic, j.offset, "USING cannot be combined with UNNEST or LATERAL")
				return
			}
			desugar_using_join(a, stmt, &j, ji + 1)
			if a.err.kind != .None {
				return
			}
			continue
		}
		if j.on != nil {
			resolve_expr(a, stmt, j.on, allow_agg = false, allow_alias = false, max_table = ji + 2)
			if a.err.kind != .None {
				return
			}
			if j.table.source != .Unnest && !j.table.is_lateral && j.kind != .Cross {
				extract_equi_keys(a, &j, ji + 1)
				if a.err.kind != .None {
					return
				}
			}
		}
	}

	// Resolve WHERE (no aggregates, no SELECT aliases).
	if stmt.where_expr != nil {
		resolve_expr(a, stmt, stmt.where_expr, allow_agg = false, allow_alias = false, max_table = stmt.table_count)
		if a.err.kind != .None {
			return
		}
	}

	// Resolve SELECT item expressions (aggregates allowed, no SELECT aliases).
	for &item in stmt.items {
		if item.kind == .Expr && item.expr != nil {
			resolve_expr(a, stmt, item.expr, allow_agg = true, allow_alias = false, max_table = stmt.table_count)
			if a.err.kind != .None {
				return
			}
		}
	}

	// Resolve GROUP BY (no aggregates; 1-based SELECT ordinals and bare top-level non-shadowing SELECT aliases allowed).
	for &ge in stmt.group_by {
		if ge != nil && ge.kind == .Literal && ge.literal.kind == .Int {
			ord := int(ge.literal.i)
			if ord < 1 || ord > len(stmt.items) {
				a_fail(a, .Semantic, ge.offset, "GROUP BY ordinal is out of range")
				return
			}
			target := stmt.items[ord - 1]
			if target.kind != .Expr || target.expr == nil {
				a_fail(a, .Semantic, ge.offset, "GROUP BY ordinal must refer to an expression column")
				return
			}
			if expr_has_agg(target.expr, 0, a.max_depth) {
				a_fail(a, .Semantic, ge.offset, "aggregate expression is not allowed in GROUP BY")
				return
			}
			ge = target.expr
			continue
		}
		// Only match SELECT aliases for bare top-level GROUP BY identifiers, and never let an alias
		// shadow a bare input column already referenced in SELECT/WHERE/JOIN ON.
		if ge != nil && ge.kind == .Path && len(ge.parts) == 1 && ge.parts[0].kind == .Name {
			nm := ge.parts[0].name
			if idx := match_select_alias(stmt, nm); idx >= 0 && !stmt_references_input_col(stmt, nm, a.max_depth) {
				target := stmt.items[idx].expr
				if target == nil {
					a_fail(a, .Semantic, ge.offset, "invalid SELECT alias reference in GROUP BY")
					return
				}
				if expr_has_agg(target, 0, a.max_depth) {
					a_fail(a, .Semantic, ge.offset, "aggregate alias is not allowed in GROUP BY")
					return
				}
				ge = target
				continue
			}
		}
		resolve_expr(a, stmt, ge, allow_agg = false, allow_alias = false, max_table = stmt.table_count)
		if a.err.kind != .None {
			return
		}
	}

	// Resolve HAVING (aggregates allowed, SELECT aliases allowed).
	if stmt.having != nil {
		resolve_expr(a, stmt, stmt.having, allow_agg = true, allow_alias = true, max_table = stmt.table_count)
		if a.err.kind != .None {
			return
		}
	}

	// Resolve ORDER BY (aggregates allowed, SELECT aliases & 1-based ordinals allowed).
	for &oi in stmt.order_by {
		if oi.expr != nil && oi.expr.kind == .Literal && oi.expr.literal.kind == .Int {
			ord := int(oi.expr.literal.i)
			if ord < 1 || ord > len(stmt.items) {
				a_fail(a, .Semantic, oi.offset, "ORDER BY ordinal is out of range")
				return
			}
			if stmt.items[ord - 1].kind != .Expr {
				a_fail(a, .Semantic, oi.offset, "ORDER BY ordinal must refer to an expression column")
				return
			}
			oi.ordinal = ord
			continue
		}
		resolve_expr(a, stmt, oi.expr, allow_agg = true, allow_alias = true, max_table = stmt.table_count)
		if a.err.kind != .None {
			return
		}
	}

	// Enforce strict SQL grouping rules whenever aggregates, GROUP BY, or HAVING are present.
	if len(a.aggs) > 0 || len(stmt.group_by) > 0 || stmt.having != nil {
		for item in stmt.items {
			if item.kind != .Expr {
				a_fail(a, .Semantic, item.offset, "SELECT * cannot be used with GROUP BY or aggregate functions")
				return
			}
			validate_grouped_expr(a, stmt, item.expr, 0)
			if a.err.kind != .None {
				return
			}
		}
		if stmt.having != nil {
			validate_grouped_expr(a, stmt, stmt.having, 0)
			if a.err.kind != .None {
				return
			}
		}
		for oi in stmt.order_by {
			if oi.ordinal == 0 {
				validate_grouped_expr(a, stmt, oi.expr, 0)
				if a.err.kind != .None {
					return
				}
			}
		}
	}
}

@(private = "file")
expr_has_agg :: proc(e: ^Expr, depth, max_depth: int) -> bool {
	if e == nil || depth > max_depth {
		return false
	}
	switch e.kind {
	case .Literal, .Param, .Path:
		return false
	case .Unary, .Is_Null, .Is_Bool, .Cast, .Embed, .Array_Embed, .Exists_Embed:
		return expr_has_agg(e.a, depth + 1, max_depth)
	case .Binary, .Like:
		return expr_has_agg(e.a, depth + 1, max_depth) || expr_has_agg(e.b, depth + 1, max_depth)
	case .Between:
		return expr_has_agg(e.a, depth + 1, max_depth) || expr_has_agg(e.b, depth + 1, max_depth) || expr_has_agg(e.c, depth + 1, max_depth)
	case .In_List:
		if expr_has_agg(e.a, depth + 1, max_depth) { return true }
		for item in e.list {
			if expr_has_agg(item, depth + 1, max_depth) { return true }
		}
		return false
	case .Case:
		if expr_has_agg(e.a, depth + 1, max_depth) || expr_has_agg(e.b, depth + 1, max_depth) { return true }
		for w in e.whens {
			if expr_has_agg(w.cond, depth + 1, max_depth) || expr_has_agg(w.then, depth + 1, max_depth) { return true }
		}
		return false
	case .Call:
		if is_agg_func(e.func_kind) {
			return true
		}
		for arg in e.list {
			if expr_has_agg(arg, depth + 1, max_depth) { return true }
		}
		return false
	}
	return false
}

// True when `e` (already resolved with `allow_alias = false`) references input column `col` as its first path step.
@(private = "file")
expr_references_input_col :: proc(e: ^Expr, col: string, depth, max_depth: int) -> bool {
	if e == nil || depth > max_depth {
		return false
	}
	switch e.kind {
	case .Literal, .Param:
		return false
	case .Path:
		if e.alias_ref >= 0 || e.whole_row || len(e.steps) == 0 {
			return false
		}
		if nm, ok := e.steps[0].(tape.Name); ok && ascii_eq_fold(string(nm), col) {
			return true
		}
		return false
	case .Unary, .Is_Null, .Is_Bool, .Cast, .Embed, .Array_Embed, .Exists_Embed:
		return expr_references_input_col(e.a, col, depth + 1, max_depth)
	case .Binary, .Like:
		return expr_references_input_col(e.a, col, depth + 1, max_depth) || expr_references_input_col(e.b, col, depth + 1, max_depth)
	case .Between:
		return expr_references_input_col(e.a, col, depth + 1, max_depth) ||
			expr_references_input_col(e.b, col, depth + 1, max_depth) ||
			expr_references_input_col(e.c, col, depth + 1, max_depth)
	case .In_List:
		if expr_references_input_col(e.a, col, depth + 1, max_depth) { return true }
		for item in e.list {
			if expr_references_input_col(item, col, depth + 1, max_depth) { return true }
		}
		return false
	case .Case:
		if expr_references_input_col(e.a, col, depth + 1, max_depth) || expr_references_input_col(e.b, col, depth + 1, max_depth) { return true }
		for w in e.whens {
			if expr_references_input_col(w.cond, col, depth + 1, max_depth) || expr_references_input_col(w.then, col, depth + 1, max_depth) { return true }
		}
		return false
	case .Call:
		for arg in e.list {
			if expr_references_input_col(arg, col, depth + 1, max_depth) { return true }
		}
		return false
	}
	return false
}

@(private = "file")
stmt_references_input_col :: proc(stmt: ^Select_Stmt, col: string, max_depth: int) -> bool {
	if expr_references_input_col(stmt.where_expr, col, 0, max_depth) {
		return true
	}
	for j in stmt.joins {
		if expr_references_input_col(j.on, col, 0, max_depth) {
			return true
		}
	}
	for item in stmt.items {
		if item.kind == .Expr && expr_references_input_col(item.expr, col, 0, max_depth) {
			return true
		}
	}
	return false
}

@(private = "file")
exprs_structurally_equal :: proc(a, b: ^Expr, depth, max_depth: int) -> bool {
	if a == b {
		return true
	}
	if a == nil || b == nil || a.kind != b.kind || depth > max_depth {
		return false
	}
	switch a.kind {
	case .Literal:
		if a.lit_num_raw != "" || b.lit_num_raw != "" {
			return a.lit_num_raw == b.lit_num_raw
		}
		if a.literal.kind != b.literal.kind {
			return false
		}
		#partial switch a.literal.kind {
		case .Null, .True, .False, .Absent: return true
		case .Int:                           return a.literal.i == b.literal.i
		case .Double:                        return a.literal.f == b.literal.f
		case .String:                        return a.literal.n == b.literal.n && string(a.literal.s[:a.literal.n]) == string(b.literal.s[:b.literal.n])
		}
		return false
	case .Param:
		return a.param_name == b.param_name
	case .Path:
		if a.alias_ref != b.alias_ref || a.table_idx != b.table_idx || a.is_outer != b.is_outer || a.whole_row != b.whole_row {
			return false
		}
		return tape.steps_equal(a.steps, b.steps)
	case .Unary:
		return a.unary_op == b.unary_op && exprs_structurally_equal(a.a, b.a, depth + 1, max_depth)
	case .Binary:
		return a.binary_op == b.binary_op &&
			exprs_structurally_equal(a.a, b.a, depth + 1, max_depth) &&
			exprs_structurally_equal(a.b, b.b, depth + 1, max_depth)
	case .Is_Null:
		return a.negated == b.negated && exprs_structurally_equal(a.a, b.a, depth + 1, max_depth)
	case .Is_Bool:
		return a.negated == b.negated && a.bool_target == b.bool_target && exprs_structurally_equal(a.a, b.a, depth + 1, max_depth)
	case .Cast:
		return a.cast_type == b.cast_type && a.try_cast == b.try_cast && exprs_structurally_equal(a.a, b.a, depth + 1, max_depth)
	case .Like:
		return a.negated == b.negated && a.case_insensitive == b.case_insensitive && a.escape == b.escape &&
			exprs_structurally_equal(a.a, b.a, depth + 1, max_depth) &&
			exprs_structurally_equal(a.b, b.b, depth + 1, max_depth)
	case .Between:
		return a.negated == b.negated &&
			exprs_structurally_equal(a.a, b.a, depth + 1, max_depth) &&
			exprs_structurally_equal(a.b, b.b, depth + 1, max_depth) &&
			exprs_structurally_equal(a.c, b.c, depth + 1, max_depth)
	case .In_List:
		if a.negated != b.negated || len(a.list) != len(b.list) || !exprs_structurally_equal(a.a, b.a, depth + 1, max_depth) {
			return false
		}
		for i in 0 ..< len(a.list) {
			if !exprs_structurally_equal(a.list[i], b.list[i], depth + 1, max_depth) {
				return false
			}
		}
		return true
	case .Case:
		if len(a.whens) != len(b.whens) || !exprs_structurally_equal(a.a, b.a, depth + 1, max_depth) || !exprs_structurally_equal(a.b, b.b, depth + 1, max_depth) {
			return false
		}
		for i in 0 ..< len(a.whens) {
			if !exprs_structurally_equal(a.whens[i].cond, b.whens[i].cond, depth + 1, max_depth) ||
			   !exprs_structurally_equal(a.whens[i].then, b.whens[i].then, depth + 1, max_depth) {
				return false
			}
		}
		return true
	case .Call:
		if a.func_kind != b.func_kind || a.is_distinct != b.is_distinct || a.star != b.star || len(a.list) != len(b.list) {
			return false
		}
		for i in 0 ..< len(a.list) {
			if !exprs_structurally_equal(a.list[i], b.list[i], depth + 1, max_depth) {
				return false
			}
		}
		return true
	case .Embed, .Array_Embed, .Exists_Embed:
		return a.embed_idx == b.embed_idx && exprs_structurally_equal(a.a, b.a, depth + 1, max_depth)
	}
	return false
}

@(private = "file")
expr_in_group_by :: proc(stmt: ^Select_Stmt, e: ^Expr, max_depth: int) -> bool {
	for ge in stmt.group_by {
		if exprs_structurally_equal(ge, e, 0, max_depth) {
			return true
		}
	}
	return false
}

@(private = "file")
validate_grouped_expr :: proc(a: ^Analyzer, stmt: ^Select_Stmt, e: ^Expr, depth: int) {
	if e == nil || a.err.kind != .None {
		return
	}
	if depth > a.max_depth {
		a_fail(a, .Depth, e.offset, "maximum expression depth exceeded")
		return
	}
	if expr_in_group_by(stmt, e, a.max_depth) {
		return
	}
	switch e.kind {
	case .Literal, .Param:
	case .Path:
		if e.alias_ref >= 0 || e.is_outer {
			return
		}
		a_fail(a, .Semantic, e.offset, "column must appear in GROUP BY or be used in an aggregate function")
	case .Unary, .Is_Null, .Is_Bool, .Cast:
		validate_grouped_expr(a, stmt, e.a, depth + 1)
	case .Binary, .Like:
		validate_grouped_expr(a, stmt, e.a, depth + 1)
		validate_grouped_expr(a, stmt, e.b, depth + 1)
	case .Between:
		validate_grouped_expr(a, stmt, e.a, depth + 1)
		validate_grouped_expr(a, stmt, e.b, depth + 1)
		validate_grouped_expr(a, stmt, e.c, depth + 1)
	case .In_List:
		validate_grouped_expr(a, stmt, e.a, depth + 1)
		for item in e.list {
			validate_grouped_expr(a, stmt, item, depth + 1)
		}
	case .Case:
		validate_grouped_expr(a, stmt, e.a, depth + 1)
		for w in e.whens {
			validate_grouped_expr(a, stmt, w.cond, depth + 1)
			validate_grouped_expr(a, stmt, w.then, depth + 1)
		}
		validate_grouped_expr(a, stmt, e.b, depth + 1)
	case .Call:
		if is_agg_func(e.func_kind) {
			return
		}
		for arg in e.list {
			validate_grouped_expr(a, stmt, arg, depth + 1)
		}
	case .Embed, .Array_Embed, .Exists_Embed:
		if e.a == nil {
			a_fail(a, .Semantic, e.offset, "implicit-row embedded query cannot be used with GROUP BY or aggregates; pass a grouped column")
			return
		}
		validate_grouped_expr(a, stmt, e.a, depth + 1)
	}
}

@(private = "file")
match_table_list :: proc "contextless" (tables: []Table_Ref, qual: string) -> int {
	// Search innermost (newest) enclosing LATERAL scope first.
	for i := len(tables) - 1; i >= 0; i -= 1 {
		tbl := tables[i]
		if tbl.alias != "" && ascii_eq_fold(tbl.alias, qual) {
			return i
		}
	}
	for i := len(tables) - 1; i >= 0; i -= 1 {
		tbl := tables[i]
		if tbl.name != "" && ascii_eq_fold(tbl.name, qual) {
			return i
		}
	}
	return -1
}

@(private = "file")
canonical_table_col :: proc "contextless" (tbl: Table_Ref, col: string) -> (canonical: string, found: bool) {
	if len(tbl.col_aliases) > 0 {
		for ca in tbl.col_aliases {
			if ascii_eq_fold(ca, col) {
				return ca, true
			}
		}
	} else if tbl.source == .Unnest && tbl.with_ordinality {
		if ascii_eq_fold(col, "unnest") {
			return "unnest", true
		}
		if ascii_eq_fold(col, "ordinality") {
			return "ordinality", true
		}
	}
	return "", false
}

@(private = "file")
match_outer_col :: proc "contextless" (tables: []Table_Ref, col: string) -> (ti: int, canonical: string, found: bool) {
	for i := len(tables) - 1; i >= 0; i -= 1 {
		if ca, ok := canonical_table_col(tables[i], col); ok {
			return i, ca, true
		}
	}
	return -1, "", false
}

@(private = "file")
match_table_qualifier :: proc "contextless" (stmt: ^Select_Stmt, qual: string, max_table := -1) -> int {
	limit := stmt.table_count if max_table < 0 else min(max_table, stmt.table_count)
	matched := -1
	for i in 0 ..< limit {
		tbl := stmt_table_at(stmt, i)
		if tbl.alias != "" && ascii_eq_fold(tbl.alias, qual) {
			if matched >= 0 {
				return -1 // ambiguous alias
			}
			matched = i
		}
	}
	if matched >= 0 {
		return matched
	}
	for i in 0 ..< limit {
		tbl := stmt_table_at(stmt, i)
		if tbl.name != "" && ascii_eq_fold(tbl.name, qual) {
			if matched >= 0 {
				return -1
			}
			matched = i
		}
	}
	return matched
}

// Matches a bare column name against explicit `AS t(col1, col2)` column aliases
// or default `UNNEST ... WITH ORDINALITY` columns (`unnest`, `ordinality`), returning the canonical key spelling.
@(private = "file")
match_table_col_alias :: proc "contextless" (stmt: ^Select_Stmt, col: string, max_table: int) -> (ti: int, canonical: string, found: bool) {
	limit := min(max_table, stmt.table_count)
	matched := -1
	matched_name := ""
	for i in 0 ..< limit {
		if ca, ok := canonical_table_col(stmt_table_at(stmt, i), col); ok {
			if matched >= 0 {
				return -1, "", false
			}
			matched = i
			matched_name = ca
		}
	}
	return matched, matched_name, matched >= 0
}

// True when `tbl` is an unnested table yielding raw element values directly (`UNNEST(tags) AS tag` or unaliased `UNNEST(tags)` -> `unnest`).
@(private = "file")
is_direct_unnest_alias :: proc "contextless" (tbl: Table_Ref) -> bool {
	return tbl.source == .Unnest && !tbl.with_ordinality && len(tbl.col_aliases) == 0
}

@(private = "file")
match_select_alias :: proc "contextless" (stmt: ^Select_Stmt, name: string) -> int {
	for item, idx in stmt.items {
		if item.kind == .Expr && item.has_alias && ascii_eq_fold(item.alias, name) {
			return idx
		}
	}
	return -1
}

@(private = "file")
parts_to_steps :: proc(parts: []Path_Part, alloc: runtime.Allocator) -> (out: []tape.Step, err: runtime.Allocator_Error) {
	out = make([]tape.Step, len(parts), alloc) or_return
	for p, i in parts {
		if p.kind == .Name {
			out[i] = tape.Name(p.name)
		} else {
			out[i] = tape.Index(int(p.index))
		}
	}
	return out, nil
}

@(private = "file")
resolve_expr :: proc(
	a: ^Analyzer,
	stmt: ^Select_Stmt,
	e: ^Expr,
	allow_agg, allow_alias: bool,
	max_table: int,
	allow_whole_row := false,
	depth := 0,
) {
	if e == nil || a.err.kind != .None {
		return
	}
	if depth > a.max_depth {
		a_fail(a, .Depth, e.offset, "maximum expression depth exceeded")
		return
	}
	switch e.kind {
	case .Literal:
	case .Param:
		record_ref_var(a, e.param_name)
	case .Path:
		if allow_alias && len(e.parts) == 1 && e.parts[0].kind == .Name {
			if idx := match_select_alias(stmt, e.parts[0].name); idx >= 0 {
				e.alias_ref = idx
				return
			}
		}

		// Bare single-part name: check whole-row table alias (for `~jq('...', o)` or `UNNEST(tags) [AS tag]`),
		// then explicit column aliases `AS t(c1, c2)`, then outer LATERAL bare alias/col.
		if len(e.parts) == 1 && e.parts[0].kind == .Name {
			nm := e.parts[0].name
			if m := match_table_qualifier(stmt, nm, max_table); m >= 0 {
				tbl := stmt_table_at(stmt, m)
				if allow_whole_row || is_direct_unnest_alias(tbl) {
					e.table_idx = m
					e.whole_row = true
					e.steps = nil
					return
				}
			}
			if uti, ucanon, uok := match_table_col_alias(stmt, nm, max_table); uok {
				steps, serr := parts_to_steps(e.parts, a.prog.allocator)
				if serr != nil {
					a_fail(a, .Memory, e.offset, "out of memory")
					return
				}
				steps[0] = tape.Name(ucanon)
				e.table_idx = uti
				e.steps = steps
				return
			}
			if len(a.outer_tables) > 0 {
				if om := match_table_list(a.outer_tables, nm); om >= 0 {
					otbl := a.outer_tables[om]
					if allow_whole_row || is_direct_unnest_alias(otbl) {
						e.table_idx = om
						e.is_outer = true
						e.whole_row = true
						e.steps = nil
						return
					}
				}
				if outi, ocanon, ouok := match_outer_col(a.outer_tables, nm); ouok {
					steps, serr := parts_to_steps(e.parts, a.prog.allocator)
					if serr != nil {
						a_fail(a, .Memory, e.offset, "out of memory")
						return
					}
					steps[0] = tape.Name(ocanon)
					e.table_idx = outi
					e.is_outer = true
					e.steps = steps
					return
				}
			}
			if len(a.blocked_outer) > 0 && matches_blocked_outer_bare(a.blocked_outer, nm, allow_whole_row) {
				a_fail(a, .Semantic, e.offset, "subquery cannot reference outer table alias without LATERAL")
				return
			}
		}

		start_part := 0
		ti := -1
		is_outer := false
		if len(e.parts) >= 2 && e.parts[0].kind == .Name {
			if m := match_table_qualifier(stmt, e.parts[0].name, max_table); m >= 0 {
				ti = m
				start_part = 1
			} else if om := match_table_list(a.outer_tables, e.parts[0].name); om >= 0 {
				ti = om
				is_outer = true
				start_part = 1
			} else if len(a.blocked_outer) > 0 && matches_blocked_outer(a.blocked_outer, e.parts[0].name) {
				a_fail(a, .Semantic, e.offset, "subquery cannot reference outer table alias without LATERAL")
				return
			}
		}
		if ti < 0 && max_table == 1 && len(a.outer_tables) == 0 {
			ti = 0
		} else if ti < 0 && max_table == 0 {
			// Inside standalone `FROM UNNEST(items)`: if outer_tables has 1 table, bind outer; if multiple, unqualified outer; else root input (slot 0).
			if len(a.outer_tables) == 1 {
				ti = 0
				is_outer = true
			} else if len(a.outer_tables) == 0 {
				ti = 0
			} else {
				is_outer = true
			}
		}
		steps, serr := parts_to_steps(e.parts[start_part:], a.prog.allocator)
		if serr != nil {
			a_fail(a, .Memory, e.offset, "out of memory")
			return
		}
		if ti >= 0 && len(steps) > 0 {
			if nm0, is_nm := steps[0].(tape.Name); is_nm {
				target_tbl: Table_Ref
				has_target := false
				if is_outer && ti < len(a.outer_tables) {
					target_tbl = a.outer_tables[ti]
					has_target = true
				} else if !is_outer && ti < stmt.table_count {
					target_tbl = stmt_table_at(stmt, ti)
					has_target = true
				}
				if has_target {
					if canon, ok_c := canonical_table_col(target_tbl, string(nm0)); ok_c {
						steps[0] = tape.Name(canon)
					}
				}
			}
		}
		e.table_idx = ti
		e.is_outer = is_outer
		e.steps = steps
	case .Unary, .Is_Null, .Is_Bool, .Cast:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1)
	case .Binary, .Like:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1)
		resolve_expr(a, stmt, e.b, allow_agg, allow_alias, max_table, false, depth + 1)
	case .Between:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1)
		resolve_expr(a, stmt, e.b, allow_agg, allow_alias, max_table, false, depth + 1)
		resolve_expr(a, stmt, e.c, allow_agg, allow_alias, max_table, false, depth + 1)
	case .In_List:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1)
		for item in e.list {
			resolve_expr(a, stmt, item, allow_agg, allow_alias, max_table, false, depth + 1)
		}
	case .Case:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1)
		for w in e.whens {
			resolve_expr(a, stmt, w.cond, allow_agg, allow_alias, max_table, false, depth + 1)
			resolve_expr(a, stmt, w.then, allow_agg, allow_alias, max_table, false, depth + 1)
		}
		resolve_expr(a, stmt, e.b, allow_agg, allow_alias, max_table, false, depth + 1)
	case .Embed, .Array_Embed, .Exists_Embed:
		if e.a != nil {
			resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, allow_whole_row = true, depth = depth + 1)
		} else if max_table > 1 {
			a_fail(a, .Semantic, e.offset, "ambiguous implicit input for embedded query in joined query; pass explicit table alias or column")
			return
		}
	case .Call:
		if is_agg_func(e.func_kind) {
			if !allow_agg {
				a_fail(a, .Semantic, e.offset, "aggregate function is not allowed in WHERE, GROUP BY, or JOIN ON")
				return
			}
			if a.in_agg {
				a_fail(a, .Semantic, e.offset, "nested aggregate functions are not allowed")
				return
			}
			a.in_agg = true
			for arg in e.list {
				resolve_expr(a, stmt, arg, allow_agg = false, allow_alias = false, max_table = max_table, depth = depth + 1)
			}
			a.in_agg = false
			if a.err.kind != .None {
				return
			}
			spec := Agg_Spec{is_distinct = e.is_distinct}
			#partial switch e.func_kind {
			case .Count:
				if e.star {
					spec.kind = .Count_Star
				} else {
					spec.kind = .Count
					spec.arg = e.list[0]
				}
			case .Sum:        spec.kind, spec.arg = .Sum, e.list[0]
			case .Avg:        spec.kind, spec.arg = .Avg, e.list[0]
			case .Min:        spec.kind, spec.arg = .Min, e.list[0]
			case .Max:        spec.kind, spec.arg = .Max, e.list[0]
			case .Array_Agg:  spec.kind, spec.arg = .Array_Agg, e.list[0]
			case .String_Agg: spec.kind, spec.arg, spec.delim = .String_Agg, e.list[0], e.list[1]
			}
			e.agg_idx = len(a.aggs)
			if _, aerr := append(&a.aggs, spec); aerr != nil {
				a_fail(a, .Memory, e.offset, "out of memory")
			}
			return
		}
		for arg in e.list {
			resolve_expr(a, stmt, arg, allow_agg, allow_alias, max_table, false, depth + 1)
		}
	}
}

// ---- Equi-Join Key Extraction ----

@(private = "file")
Table_Ref_Info :: struct {
	has_left:  bool, // references table_idx in 0 ..< right_idx
	has_right: bool, // references table_idx == right_idx
	has_unres: bool, // references unqualified table_idx < 0 or > right_idx
}

@(private = "file")
expr_table_refs :: proc(e: ^Expr, right_idx: int, info: ^Table_Ref_Info, depth, max_depth: int) {
	if e == nil {
		return
	}
	if depth > max_depth {
		info.has_unres = true
		return
	}
	switch e.kind {
	case .Literal, .Param:
	case .Path:
		if e.is_outer {
			info.has_left = true
			return
		}
		if e.table_idx < 0 || e.table_idx > right_idx {
			info.has_unres = true
		} else if e.table_idx == right_idx {
			info.has_right = true
		} else {
			info.has_left = true
		}
	case .Unary, .Is_Null, .Is_Bool, .Cast:
		expr_table_refs(e.a, right_idx, info, depth + 1, max_depth)
	case .Embed, .Array_Embed, .Exists_Embed:
		if e.a == nil {
			info.has_unres = true
		} else {
			expr_table_refs(e.a, right_idx, info, depth + 1, max_depth)
		}
	case .Binary, .Like:
		expr_table_refs(e.a, right_idx, info, depth + 1, max_depth)
		expr_table_refs(e.b, right_idx, info, depth + 1, max_depth)
	case .Between:
		expr_table_refs(e.a, right_idx, info, depth + 1, max_depth)
		expr_table_refs(e.b, right_idx, info, depth + 1, max_depth)
		expr_table_refs(e.c, right_idx, info, depth + 1, max_depth)
	case .In_List:
		expr_table_refs(e.a, right_idx, info, depth + 1, max_depth)
		for item in e.list {
			expr_table_refs(item, right_idx, info, depth + 1, max_depth)
		}
	case .Case:
		expr_table_refs(e.a, right_idx, info, depth + 1, max_depth)
		for w in e.whens {
			expr_table_refs(w.cond, right_idx, info, depth + 1, max_depth)
			expr_table_refs(w.then, right_idx, info, depth + 1, max_depth)
		}
		expr_table_refs(e.b, right_idx, info, depth + 1, max_depth)
	case .Call:
		for arg in e.list {
			expr_table_refs(arg, right_idx, info, depth + 1, max_depth)
		}
	}
}

@(private = "file")
flatten_and :: proc(e: ^Expr, out: ^[dynamic]^Expr, depth, max_depth: int) -> runtime.Allocator_Error {
	if e == nil {
		return nil
	}
	if depth < max_depth && e.kind == .Binary && e.binary_op == .And {
		flatten_and(e.a, out, depth + 1, max_depth) or_return
		return flatten_and(e.b, out, depth + 1, max_depth)
	}
	_, err := append(out, e)
	return err
}

@(private = "file")
extract_equi_keys :: proc(a: ^Analyzer, j: ^Join_Clause, right_idx: int) {
	terms := make([dynamic]^Expr, 0, 4, a.prog.allocator)
	if flatten_and(j.on, &terms, 0, a.max_depth) != nil {
		a_fail(a, .Memory, j.offset, "out of memory")
		return
	}
	equis := make([dynamic]Equi_Key, 0, len(terms), a.prog.allocator)
	resids := make([dynamic]^Expr, 0, len(terms), a.prog.allocator)
	for t in terms {
		if t.kind == .Binary && t.binary_op == .Eq {
			ia, ib: Table_Ref_Info
			expr_table_refs(t.a, right_idx, &ia, 0, a.max_depth)
			expr_table_refs(t.b, right_idx, &ib, 0, a.max_depth)
			if !ia.has_unres && !ib.has_unres {
				if ia.has_left && !ia.has_right && ib.has_right && !ib.has_left {
					if _, err := append(&equis, Equi_Key{left_expr = t.a, right_expr = t.b}); err != nil {
						a_fail(a, .Memory, t.offset, "out of memory")
						return
					}
					continue
				}
				if ib.has_left && !ib.has_right && ia.has_right && !ia.has_left {
					if _, err := append(&equis, Equi_Key{left_expr = t.b, right_expr = t.a}); err != nil {
						a_fail(a, .Memory, t.offset, "out of memory")
						return
					}
					continue
				}
			}
		}
		if _, err := append(&resids, t); err != nil {
			a_fail(a, .Memory, t.offset, "out of memory")
			return
		}
	}
	j.equi_keys = equis[:]
	if len(resids) == 1 {
		j.residual = resids[0]
	} else if len(resids) > 1 {
		cur := resids[0]
		for r in resids[1:] {
			comb, err := new(Expr, a.prog.allocator)
			if err != nil {
				a_fail(a, .Memory, r.offset, "out of memory")
				return
			}
			comb^ = {kind = .Binary, offset = r.offset, binary_op = .And, a = cur, b = r, table_idx = -1, alias_ref = -1, agg_idx = -1, embed_idx = -1}
			cur = comb
		}
		j.residual = cur
	}
}

// ---- Program Mode Classification & Main-Input Detection ----

@(private)
table_embed_uses_main :: proc "contextless" (tbl: Table_Ref) -> bool {
	if tbl.source != .Embed {
		return false
	}
	return tbl.embed_src == nil || tbl.embed_src.source == .Main
}

@(private)
stmt_reads_main :: proc(stmt: ^Select_Stmt, prog: ^Program) -> bool {
	if stmt == nil {
		return false
	}
	for cte in stmt.ctes {
		if stmt_reads_main(cte.query, prog) {
			return true
		}
	}
	if !stmt.has_from {
		// Omitted FROM reads main only if a column/embed inside SELECT/WHERE demands main input.
		return prog != nil && stmt == prog.stmt && (prog.plan.main.mode != .None || prog.doc_plan.main.mode != .None)
	}
	switch stmt.from.source {
	case .Main:
		return true
	case .Unnest:
		if stmt.outer_table_count == 0 {
			return true
		}
	case .Embed:
		if table_embed_uses_main(stmt.from) {
			return true
		}
	case .Subquery:
		if stmt_reads_main(stmt.from.subquery, prog) {
			return true
		}
	case .Aux, .Cte:
	}
	for j in stmt.joins {
		switch j.table.source {
		case .Main:
			return true
		case .Embed:
			if j.table.embed_src_table < 0 && table_embed_uses_main(j.table) {
				return true
			}
		case .Subquery:
			if stmt_reads_main(j.table.subquery, prog) {
				return true
			}
		case .Aux, .Cte, .Unnest:
		}
	}
	return false
}

@(private = "file")
classify_program :: proc(prog: ^Program) {
	s := prog.stmt
	prog.is_select_star = len(s.items) == 1 && s.items[0].kind == .Star &&
		len(s.joins) == 0 && s.from.source == .Main &&
		!s.is_distinct && !s.has_aggregates && len(s.group_by) == 0 && len(s.ctes) == 0

	from_streams_main := s.from.source == .Main || s.from.source == .Unnest || table_embed_uses_main(s.from)
	has_pipeline_op := len(s.ctes) > 0 || s.has_aggregates || len(s.group_by) > 0 || s.having != nil ||
		s.is_distinct || len(s.order_by) > 0 || s.has_limit || s.has_offset || !from_streams_main

	if has_pipeline_op {
		prog.exec_mode = .Pipeline
		return
	}

	if len(s.joins) > 0 {
		needs_pipeline := false
		has_aux_join := false
		for j in s.joins {
			if j.kind == .Right || j.kind == .Full {
				needs_pipeline = true
				break
			}
			switch j.table.source {
			case .Aux:
				has_aux_join = true
			case .Unnest:
				// Per-row correlated UNNEST streams cleanly!
			case .Subquery:
				if !j.table.is_lateral || stmt_reads_main(j.table.subquery, prog) {
					needs_pipeline = true
				}
			case .Embed:
				if !j.table.is_lateral {
					needs_pipeline = true
				} else if j.table.embed_src_table < 0 {
					if j.table.embed_src != nil && j.table.embed_src.source == .Aux {
						has_aux_join = true
					} else {
						needs_pipeline = true
					}
				}
			case .Main, .Cte:
				needs_pipeline = true
			}
		}
		if needs_pipeline {
			prog.exec_mode = .Pipeline
		} else if has_aux_join {
			prog.exec_mode = .Row_Stream_With_Aux
		} else {
			prog.exec_mode = .Row_Stream
		}
		return
	}
	prog.exec_mode = .Row_Stream
}
