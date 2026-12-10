package sql

import "base:runtime"
import "core:strconv"
import "stury:lib/core/tape"

// Semantic analysis for stateless SQL: table, CTE, LATERAL, UNNEST, and USING resolution,
// statement analysis, and execution-mode classification.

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

@(private)
find_name_fold :: proc "contextless" (list: []string, target: string) -> (canon: string, ok: bool) {
	for s in list {
		if ascii_eq_fold(s, target) {
			return s, true
		}
	}
	return "", false
}

@(private)
in_name_list_fold :: proc "contextless" (list: []string, target: string) -> bool {
	_, ok := find_name_fold(list, target)
	return ok
}

@(private = "file")
find_cte :: proc "contextless" (ctes: []Cte, name: string) -> int {
	// Search newest-first so inner CTEs shadow outer CTEs.
	for i := len(ctes) - 1; i >= 0; i -= 1 {
		if ascii_eq_fold(ctes[i].name, name) {
			return i
		}
	}
	return -1
}

@(private = "file")
resolve_nested_table_input :: proc(a: ^Analyzer, inp: ^Table_Ref, ctes: []Cte, is_join: bool, depth: int) {
	resolve_table_ref(a, inp, ctes, is_join = is_join, depth = depth + 1)
	if a.err.kind != .None { return }
	if inp.source == .Subquery {
		analyze_stmt(a, inp.subquery, ctes, nil, nil)
	} else if inp.source == .Unnest {
		resolve_expr(a, a.cur_stmt, inp.unnest_expr, allow_agg = false, allow_alias = false, max_table = 0, allow_whole_row = false)
	}
}

@(private = "file")
resolve_table_ref :: proc(a: ^Analyzer, tbl: ^Table_Ref, ctes: []Cte, is_join: bool, depth := 0) {
	if tbl == nil {
		return
	}
	if depth > a.max_depth {
		a_fail(a, .Depth, tbl.offset, "maximum nesting depth exceeded")
		return
	}
	switch tbl.source {
	case .Subquery, .Unnest:
		return
	case .Embed:
		if tbl.embed_src != nil {
			resolve_table_ref(a, tbl.embed_src, ctes, is_join = false, depth = depth + 1)
		}
		return
	case .Pivot:
		if tbl.pivot != nil && tbl.pivot.input != nil {
			resolve_nested_table_input(a, tbl.pivot.input, ctes, is_join, depth)
			if a.err.kind != .None { return }
			// Resolve PIVOT expressions against a synthetic single-table scope wrapping `input`.
			syn := Select_Stmt{has_from = true, from = tbl.pivot.input^, table_count = 1}
			prev_stmt := a.cur_stmt
			prev_outer := a.outer_tables
			prev_blocked := a.blocked_outer
			prev_ctes := a.visible_ctes
			a.cur_stmt = &syn
			a.outer_tables = nil
			a.blocked_outer = nil
			a.visible_ctes = ctes
			defer {
				if syn.has_expr_subquery && prev_stmt != nil {
					prev_stmt.has_expr_subquery = true
				}
				a.cur_stmt = prev_stmt
				a.outer_tables = prev_outer
				a.blocked_outer = prev_blocked
				a.visible_ctes = prev_ctes
			}
			resolve_expr(a, &syn, tbl.pivot.on_expr, allow_agg = false, allow_alias = false, max_table = 1, allow_win = false)
			if a.err.kind != .None { return }
			for &ii in tbl.pivot.in_items {
				resolve_expr(a, &syn, ii.expr, allow_agg = false, allow_alias = false, max_table = 0, allow_win = false, allow_cols = false)
				if a.err.kind != .None { return }
			}
			for &pa in tbl.pivot.aggs {
				if pa.expr != nil && pa.expr.kind == .Call {
					for arg in pa.expr.list {
						resolve_expr(a, &syn, arg, allow_agg = false, allow_alias = false, max_table = 1, allow_win = false)
						if a.err.kind != .None { return }
					}
				}
			}
			for ge in tbl.pivot.group_by {
				resolve_expr(a, &syn, ge, allow_agg = false, allow_alias = false, max_table = 1, allow_win = false)
				if a.err.kind != .None { return }
			}
		}
		return
	case .Unpivot:
		if tbl.unpivot != nil && tbl.unpivot.input != nil {
			resolve_nested_table_input(a, tbl.unpivot.input, ctes, is_join, depth)
		}
		return
	case .Describe, .Summarize:
		if tbl.meta_src != nil {
			resolve_nested_table_input(a, tbl.meta_src, ctes, false, depth)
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
	if is_main_placeholder(tbl.name) || in_name_list_fold(a.opts.allow_main_tables, tbl.name) {
		tbl.source = .Main
		tbl.cte_idx = -1
		return
	}
	if in_name_list_fold(a.opts.aux_names, tbl.name) {
		tbl.source = .Aux
		tbl.cte_idx = -1
		return
	}
	if canon, ok := find_name_fold(a.opts.visible_vars, tbl.name); ok {
		tbl.source = .Aux
		tbl.cte_idx = -1
		record_ref_var(a, canon)
		return
	}
	if a.opts.dynamic_aux {
		tbl.source = .Aux
		tbl.cte_idx = -1
		return
	}
	if !a.opts.permissive || a.opts.strict_from {
		a_fail(a, .Semantic, tbl.offset, "unknown table in FROM/JOIN (use _ or input for the input document, or --with for auxiliary tables)")
		return
	}
	if is_join {
		tbl.source = .Aux
		tbl.cte_idx = -1
		return
	}
	tbl.source = .Main
	tbl.cte_idx = -1
}

@(private)
Analyzer :: struct {
	prog:          ^Program,
	opts:          Compile_Options,
	max_depth:     int,
	err:           Compile_Error,
	cur_stmt:      ^Select_Stmt,
	visible_ctes:  []Cte,
	outer_tables:  []Table_Ref,
	blocked_outer: []Table_Ref, // outer explicit table aliases forbidden inside non-LATERAL subqueries
	aggs:          [dynamic]Agg_Spec,
	windows:       [dynamic]Win_Call_Spec,
	ref_vars:      [dynamic]string,
	in_agg:        bool,
	in_win:        bool,
}

@(private)
record_ref_var :: proc(a: ^Analyzer, name: string) {
	if name == "" || in_name_list(a.ref_vars[:], name) {
		return
	}
	if _, err := append(&a.ref_vars, name); err != nil {
		a_fail(a, .Memory, 0, "out of memory")
	}
}

@(private = "file")
table_ref_uses_cte :: proc(tbl: ^Table_Ref, target_idx: int, depth: int, max_depth: int) -> bool {
	if tbl == nil || depth > max_depth {
		return false
	}
	switch tbl.source {
	case .Cte:
		return tbl.cte_idx == target_idx
	case .Subquery:
		return stmt_uses_cte(tbl.subquery, target_idx, include_branches = true, depth = depth + 1, max_depth = max_depth)
	case .Embed:
		return table_ref_uses_cte(tbl.embed_src, target_idx, depth + 1, max_depth)
	case .Pivot:
		if tbl.pivot == nil { return false }
		if table_ref_uses_cte(tbl.pivot.input, target_idx, depth + 1, max_depth) { return true }
		if expr_uses_cte(tbl.pivot.on_expr, target_idx, depth + 1, max_depth) { return true }
		for ii in tbl.pivot.in_items {
			if expr_uses_cte(ii.expr, target_idx, depth + 1, max_depth) { return true }
		}
		for pa in tbl.pivot.aggs {
			if expr_uses_cte(pa.expr, target_idx, depth + 1, max_depth) { return true }
		}
		for ge in tbl.pivot.group_by {
			if expr_uses_cte(ge, target_idx, depth + 1, max_depth) { return true }
		}
		return false
	case .Unpivot:
		return tbl.unpivot != nil && table_ref_uses_cte(tbl.unpivot.input, target_idx, depth + 1, max_depth)
	case .Describe, .Summarize:
		return table_ref_uses_cte(tbl.meta_src, target_idx, depth + 1, max_depth)
	case .Unnest:
		return expr_uses_cte(tbl.unnest_expr, target_idx, depth + 1, max_depth)
	case .Main, .Aux:
		return false
	}
	return false
}

@(private = "file")
expr_uses_cte :: proc(e: ^Expr, target_idx: int, depth: int, max_depth: int) -> bool {
	if e == nil || depth > max_depth {
		return false
	}
	switch e.kind {
	case .Literal, .Param, .Path:
		return false
	case .Unary, .Is_Null, .Is_Bool, .Cast, .Embed, .Array_Embed, .Exists_Embed:
		return expr_uses_cte(e.a, target_idx, depth + 1, max_depth)
	case .Binary, .Like:
		return expr_uses_cte(e.a, target_idx, depth + 1, max_depth) || expr_uses_cte(e.b, target_idx, depth + 1, max_depth)
	case .Between:
		return expr_uses_cte(e.a, target_idx, depth + 1, max_depth) ||
			expr_uses_cte(e.b, target_idx, depth + 1, max_depth) ||
			expr_uses_cte(e.c, target_idx, depth + 1, max_depth)
	case .In_List:
		if expr_uses_cte(e.a, target_idx, depth + 1, max_depth) { return true }
		for item in e.list {
			if expr_uses_cte(item, target_idx, depth + 1, max_depth) { return true }
		}
		return false
	case .Case:
		if expr_uses_cte(e.a, target_idx, depth + 1, max_depth) || expr_uses_cte(e.b, target_idx, depth + 1, max_depth) {
			return true
		}
		for w in e.whens {
			if expr_uses_cte(w.cond, target_idx, depth + 1, max_depth) || expr_uses_cte(w.then, target_idx, depth + 1, max_depth) {
				return true
			}
		}
		return false
	case .Call:
		for arg in e.list {
			if expr_uses_cte(arg, target_idx, depth + 1, max_depth) { return true }
		}
		if e.over != nil {
			for pe in e.over.partition_by {
				if expr_uses_cte(pe, target_idx, depth + 1, max_depth) { return true }
			}
			for oi in e.over.order_by {
				if expr_uses_cte(oi.expr, target_idx, depth + 1, max_depth) { return true }
			}
			if expr_uses_cte(e.over.frame_start.expr, target_idx, depth + 1, max_depth) { return true }
			if expr_uses_cte(e.over.frame_end.expr, target_idx, depth + 1, max_depth) { return true }
		}
		return false
	case .Subquery, .Exists_Subquery:
		return stmt_uses_cte(e.subquery, target_idx, include_branches = true, depth = depth + 1, max_depth = max_depth)
	case .In_Subquery:
		return expr_uses_cte(e.a, target_idx, depth + 1, max_depth) ||
			stmt_uses_cte(e.subquery, target_idx, include_branches = true, depth = depth + 1, max_depth = max_depth)
	}
	return false
}

@(private)
stmt_uses_cte :: proc(stmt: ^Select_Stmt, target_idx: int, include_branches: bool, depth := 0, max_depth := DEFAULT_MAX_DEPTH) -> bool {
	if stmt == nil || depth > max_depth {
		return false
	}
	for cte in stmt.ctes {
		if stmt_uses_cte(cte.query, target_idx, include_branches = true, depth = depth + 1, max_depth = max_depth) {
			return true
		}
	}
	if table_ref_uses_cte(&stmt.from, target_idx, depth, max_depth) {
		return true
	}
	for &j in stmt.joins {
		if table_ref_uses_cte(&j.table, target_idx, depth, max_depth) { return true }
		if expr_uses_cte(j.on, target_idx, depth + 1, max_depth) { return true }
	}
	for item in stmt.items {
		if item.kind == .Expr && expr_uses_cte(item.expr, target_idx, depth + 1, max_depth) { return true }
	}
	if expr_uses_cte(stmt.where_expr, target_idx, depth + 1, max_depth) { return true }
	for ge in stmt.group_by {
		if expr_uses_cte(ge, target_idx, depth + 1, max_depth) { return true }
	}
	if expr_uses_cte(stmt.having, target_idx, depth + 1, max_depth) { return true }
	for oi in stmt.order_by {
		if oi.ordinal == 0 && expr_uses_cte(oi.expr, target_idx, depth + 1, max_depth) { return true }
	}
	if include_branches {
		for br in stmt.set_branches {
			if stmt_uses_cte(br.stmt, target_idx, include_branches = true, depth = depth + 1, max_depth = max_depth) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
validate_cte_col_aliases :: proc(a: ^Analyzer, cte: ^Cte) {
	if len(cte.col_aliases) == 0 || cte.query == nil {
		return
	}
	has_star := false
	for item in cte.query.items {
		if item.kind != .Expr {
			has_star = true
			break
		}
	}
	if !has_star && len(cte.query.items) != len(cte.col_aliases) {
		a_fail(a, .Semantic, cte.offset, "CTE column alias count does not match query columns")
	}
}

@(private = "file")
analyze_cte_list :: proc(a: ^Analyzer, ctes: []Cte, outer_ctes: []Cte) -> []Cte {
	if len(ctes) == 0 {
		return outer_ctes
	}
	base_n := len(outer_ctes)
	combined, cerr := make([]Cte, base_n + len(ctes), a.prog.allocator)
	if cerr != nil {
		a_fail(a, .Memory, ctes[0].offset, "out of memory")
		return nil
	}
	copy(combined[:base_n], outer_ctes)
	for i in 0 ..< len(ctes) {
		cte := &ctes[i]
		self_idx := base_n + i
		combined[self_idx] = cte^
		if cte.allow_self {
			analyze_stmt(a, cte.query, combined[:self_idx + 1], nil)
			if a.err.kind != .None {
				return nil
			}
			if stmt_uses_cte(cte.query, self_idx, include_branches = false, max_depth = a.max_depth) {
				a_fail(a, .Semantic, cte.offset, "recursive CTE base term cannot reference itself")
				return nil
			}
			for br in cte.query.set_branches {
				if stmt_uses_cte(br.stmt, self_idx, include_branches = true, max_depth = a.max_depth) {
					cte.is_recursive = true
					break
				}
			}
			if cte.is_recursive {
				for br in cte.query.set_branches {
					if br.op != .Union && br.op != .Union_All {
						a_fail(a, .Semantic, cte.offset, "recursive CTE only supports UNION and UNION ALL")
						return nil
					}
				}
			}
		} else {
			analyze_stmt(a, cte.query, combined[:self_idx], nil)
			if a.err.kind != .None {
				return nil
			}
		}
		validate_cte_col_aliases(a, cte)
		if a.err.kind != .None {
			return nil
		}
		combined[self_idx] = cte^
	}
	return combined
}

@(private)
analyze_and_plan :: proc(prog: ^Program, opts: Compile_Options) -> Compile_Error {
	a := Analyzer{
		prog      = prog,
		opts      = opts,
		max_depth = compile_depth_limit(opts),
	}
	a.aggs.allocator = prog.allocator
	a.windows.allocator = prog.allocator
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

	// Analyze CTEs in declaration order (recursive CTEs may reference themselves in UNION branches).
	vis_ctes := analyze_cte_list(&a, prog.stmt.ctes, nil)
	if a.err.kind != .None {
		return a.err
	}
	analyze_stmt(&a, prog.stmt, vis_ctes, nil)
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

	prog.strict_from = !opts.permissive || opts.strict_from
	prog.permissive = opts.permissive
	classify_program(prog)
	if berr := build_plans(prog); berr != nil {
		return {kind = .Memory, message = "out of memory"}
	}
	prog.reads_main = stmt_reads_main(prog.stmt, prog)
	return {}
}

@(private)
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
@(private)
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
synthesize_select_aliases :: proc(a: ^Analyzer, stmt: ^Select_Stmt) {
	used_names := make([dynamic]string, 0, len(stmt.items), a.prog.allocator)
	all_expr := true
	all_unique := true
	for &item, idx in stmt.items {
		switch item.kind {
		case .Star:
			all_expr = false
		case .Table_Star:
			all_expr = false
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
			if all_unique && in_name_list(used_names[:], name) {
				all_unique = false
			}
			if _, uerr := append(&used_names, name); uerr != nil {
				a_fail(a, .Memory, item.offset, "out of memory")
				return
			}
		}
	}
	stmt.select_aliases_unique = all_expr && all_unique
}

@(private)
analyze_stmt :: proc(a: ^Analyzer, stmt: ^Select_Stmt, visible_ctes: []Cte, outer_tables: []Table_Ref, blocked_outer: []Table_Ref = nil) {
	prev_stmt := a.cur_stmt
	prev_ctes := a.visible_ctes
	prev_outer := a.outer_tables
	prev_blocked := a.blocked_outer
	a.cur_stmt = stmt
	a.visible_ctes = visible_ctes
	a.outer_tables = outer_tables
	a.blocked_outer = blocked_outer
	defer {
		a.cur_stmt = prev_stmt
		a.visible_ctes = prev_ctes
		a.outer_tables = prev_outer
		a.blocked_outer = prev_blocked
	}
	stmt.outer_table_count = len(outer_tables)

	// Analyze CTEs local to a subquery if any, extending outer `visible_ctes`.
	sub_ctes := visible_ctes
	if len(stmt.ctes) > 0 && stmt != a.prog.stmt {
		sub_ctes = analyze_cte_list(a, stmt.ctes, visible_ctes)
		if a.err.kind != .None {
			return
		}
	}
	a.visible_ctes = sub_ctes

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

	// Resolve JOIN tables in order (correlated LATERAL and UNNEST may reference preceding tables).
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
					// `JOIN LATERAL ~jq('.x', items)`: unqualified column `items` on table 0.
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

	synthesize_select_aliases(a, stmt)
	if a.err.kind != .None {
		return
	}

	// Collect aggregates and window calls specific to this `Select_Stmt`.
	local_aggs := make([dynamic]Agg_Spec, 0, 4, a.prog.allocator)
	local_wins := make([dynamic]Win_Call_Spec, 0, 4, a.prog.allocator)
	prev_aggs := a.aggs
	prev_wins := a.windows
	prev_in_agg := a.in_agg
	prev_in_win := a.in_win
	a.aggs = local_aggs
	a.windows = local_wins
	a.in_agg = false
	a.in_win = false
	defer {
		stmt.aggregates = a.aggs[:]
		stmt.has_aggregates = len(stmt.aggregates) > 0 || len(stmt.group_by) > 0 || stmt.having != nil
		stmt.windows = a.windows[:]
		stmt.has_windows = len(stmt.windows) > 0
		a.aggs = prev_aggs
		a.windows = prev_wins
		a.in_agg = prev_in_agg
		a.in_win = prev_in_win
	}

	// Resolve JOIN ON / USING clauses (no aggregates, no SELECT aliases).
	for &j, ji in stmt.joins {
		if len(j.using_cols) > 0 {
			if j.table.source == .Unnest || j.table.is_lateral {
				a_fail(a, .Semantic, j.offset, "USING cannot be combined with UNNEST or LATERAL")
				return
			}
			desugar_using_join(a, stmt.joins[:ji], &j, ji + 1)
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

	for &item in stmt.items {
		if item.kind == .Expr && item.expr != nil {
			resolve_expr(a, stmt, item.expr, allow_agg = true, allow_alias = false, max_table = stmt.table_count, allow_win = true)
			if a.err.kind != .None {
				return
			}
		}
	}

	if stmt.where_expr != nil {
		resolve_expr(a, stmt, stmt.where_expr, allow_agg = false, allow_alias = false, max_table = stmt.table_count, expand_where_alias = true)
		if a.err.kind != .None {
			return
		}
		split_join_where(a, stmt)
		if a.err.kind != .None {
			return
		}
	}

	// Resolve GROUP BY (no aggregates; 1-based SELECT ordinals and bare top-level non-shadowing SELECT aliases allowed).
	for &ge in stmt.group_by {
		if ge != nil && ge.kind == .Literal && ge.literal.kind == .Int {
			if ge.literal.i < 1 || ge.literal.i > i64(len(stmt.items)) {
				a_fail(a, .Semantic, ge.offset, "GROUP BY ordinal is out of range")
				return
			}
			ord := int(ge.literal.i)
			target := stmt.items[ord - 1]
			if target.kind != .Expr || target.expr == nil {
				a_fail(a, .Semantic, ge.offset, "GROUP BY ordinal must refer to an expression column")
				return
			}
			if expr_has_agg(target.expr, a.max_depth) {
				a_fail(a, .Semantic, ge.offset, "aggregate expression is not allowed in GROUP BY")
				return
			}
			if expr_has_win(target.expr, a.max_depth) {
				a_fail(a, .Semantic, ge.offset, "window function is not allowed in GROUP BY")
				return
			}
			ge = target.expr
			continue
		}
		if ge != nil && ge.kind == .Path && len(ge.parts) == 1 && ge.parts[0].kind == .Name {
			nm := ge.parts[0].name
			if idx := match_select_alias(stmt, nm); idx >= 0 && !stmt_references_input_col(stmt, nm, a.max_depth) {
				target := stmt.items[idx].expr
				if target == nil {
					a_fail(a, .Semantic, ge.offset, "invalid SELECT alias reference in GROUP BY")
					return
				}
				if expr_has_agg(target, a.max_depth) {
					a_fail(a, .Semantic, ge.offset, "aggregate alias is not allowed in GROUP BY")
					return
				}
				if expr_has_win(target, a.max_depth) {
					a_fail(a, .Semantic, ge.offset, "window alias is not allowed in GROUP BY")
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

	if stmt.having != nil {
		resolve_expr(a, stmt, stmt.having, allow_agg = true, allow_alias = true, max_table = stmt.table_count)
		if a.err.kind != .None {
			return
		}
	}

	for &oi in stmt.order_by {
		if oi.expr != nil && oi.expr.kind == .Literal && oi.expr.literal.kind == .Int {
			if oi.expr.literal.i < 1 || oi.expr.literal.i > i64(len(stmt.items)) {
				a_fail(a, .Semantic, oi.offset, "ORDER BY ordinal is out of range")
				return
			}
			ord := int(oi.expr.literal.i)
			if stmt.items[ord - 1].kind != .Expr {
				a_fail(a, .Semantic, oi.offset, "ORDER BY ordinal must refer to an expression column")
				return
			}
			oi.ordinal = ord
			continue
		}
		resolve_expr(a, stmt, oi.expr, allow_agg = true, allow_alias = true, max_table = stmt.table_count, allow_win = true)
		if a.err.kind != .None {
			return
		}
	}

	// Validate unreferenced named WINDOW definitions without registering their aggregates on `stmt`.
	if len(stmt.named_windows) > 0 {
		saved_aggs := a.aggs
		scratch_aggs := make([dynamic]Agg_Spec, 0, 0, a.prog.allocator)
		a.aggs = scratch_aggs
		defer {
			delete(a.aggs)
			a.aggs = saved_aggs
		}
		for &nw, ni in stmt.named_windows {
			if nw.spec.ref_name != "" || !nw.spec.part_resolved || !nw.spec.ord_resolved || !nw.spec.frame_resolved {
				if !resolve_named_window(a, stmt, ni, allow_agg = true, max_table = stmt.table_count) {
					return
				}
			}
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

	if stmt.is_distinct && len(stmt.order_by) > 0 {
		has_star := false
		for item in stmt.items {
			if item.kind == .Star {
				has_star = true
				break
			}
		}
		if !has_star {
			for oi in stmt.order_by {
				if oi.ordinal == 0 {
					validate_distinct_order_expr(a, stmt, oi.expr, 0)
					if a.err.kind != .None {
						return
					}
				}
			}
		}
	}

	if stmt.limit_param != "" { record_ref_var(a, stmt.limit_param) }
	if stmt.offset_param != "" { record_ref_var(a, stmt.offset_param) }
	if stmt.set_limit_param != "" { record_ref_var(a, stmt.set_limit_param) }
	if stmt.set_offset_param != "" { record_ref_var(a, stmt.set_offset_param) }

	// Analyze compound `UNION [ALL]` branches and compound `ORDER BY`.
	if len(stmt.set_branches) > 0 {
		lead_has_star := false
		for item in stmt.items {
			if item.kind != .Expr {
				lead_has_star = true
				break
			}
		}
		if !lead_has_star && !stmt.select_aliases_unique {
			off := stmt.items[0].offset if len(stmt.items) > 0 else 0
			a_fail(a, .Semantic, off, "UNION branch has duplicate output column alias")
			return
		}
		for br in stmt.set_branches {
			analyze_stmt(a, br.stmt, sub_ctes, outer_tables, blocked_outer)
			if a.err.kind != .None {
				return
			}
			br_has_star := false
			for item in br.stmt.items {
				if item.kind != .Expr {
					br_has_star = true
					break
				}
			}
			if !br_has_star && !br.stmt.select_aliases_unique {
				off := br.stmt.items[0].offset if len(br.stmt.items) > 0 else 0
				a_fail(a, .Semantic, off, "UNION branch has duplicate output column alias")
				return
			}
			if !lead_has_star && !br_has_star && len(br.stmt.items) != len(stmt.items) {
				off := br.stmt.items[0].offset if len(br.stmt.items) > 0 else 0
				a_fail(a, .Semantic, off, "UNION queries must have the same number of columns")
				return
			}
		}
		for &oi in stmt.set_order_by {
			if oi.expr != nil && oi.expr.kind == .Literal && oi.expr.literal.kind == .Int {
				if oi.expr.literal.i < 1 || (!lead_has_star && oi.expr.literal.i > i64(len(stmt.items))) {
					a_fail(a, .Semantic, oi.offset, "ORDER BY ordinal is out of range")
					return
				}
				oi.ordinal = int(oi.expr.literal.i)
				continue
			}
			if oi.expr != nil && oi.expr.kind == .Path && len(oi.expr.parts) == 1 && oi.expr.parts[0].kind == .Name {
				cname := oi.expr.parts[0].name
				matched := -1
				star_before := false
				for item, idx in stmt.items {
					if item.kind != .Expr {
						star_before = true
						continue
					}
					if item.alias == cname {
						matched = idx
						break
					}
				}
				if matched < 0 {
					star_before = false
					for item, idx in stmt.items {
						if item.kind != .Expr {
							star_before = true
							continue
						}
						if ascii_eq_fold(item.alias, cname) {
							matched = idx
							break
						}
					}
				}
				if matched >= 0 && !star_before {
					oi.ordinal = matched + 1
					continue
				}
				if lead_has_star {
					// Resolve dynamically by column name on the projected row object.
					steps, serr := make([]tape.Step, 1, a.prog.allocator)
					if serr != nil {
						a_fail(a, .Memory, oi.offset, "out of memory")
						return
					}
					steps[0] = tape.Name(cname)
					oi.expr.table_idx = 0
					oi.expr.steps = steps
					continue
				}
				a_fail(a, .Semantic, oi.offset, "ORDER BY column not found in UNION result")
				return
			}
			a_fail(a, .Semantic, oi.offset, "UNION ORDER BY items must be output column names or ordinals")
			return
		}
	}
}

