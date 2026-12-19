package sql

import "base:runtime"
import "stury:lib/core/tape"

// Expression & path name resolution: table qualifier matching, outer LATERAL scope lookup,
// blocked non-LATERAL outer alias enforcement, SELECT alias binding, and aggregate registration.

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

@(private)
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
match_table_col_alias :: proc "contextless" (stmt: ^Select_Stmt, col: string, max_table: int) -> (ti: int, canonical: string, found: bool, ambiguous: bool) {
	limit := min(max_table, stmt.table_count)
	matched := -1
	matched_name := ""
	any_using := false
	for i in 0 ..< limit {
		coalesced := i > 0 && i - 1 < len(stmt.joins) && in_name_list_fold(stmt.joins[i - 1].using_cols, col)
		if coalesced {
			any_using = true
		}
		if ca, ok := canonical_table_col(stmt_table_at(stmt, i), col); ok {
			if coalesced {
				continue
			}
			if matched >= 0 {
				return -1, "", false, true
			}
			matched = i
			matched_name = ca
		}
	}
	if any_using {
		return -1, "", false, false
	}
	return matched, matched_name, matched >= 0, false
}

// True when `tbl` is an unnested table yielding raw element values directly (`UNNEST(tags) AS tag` or unaliased `UNNEST(tags)` -> `unnest`).
@(private = "file")
is_direct_unnest_alias :: proc "contextless" (tbl: Table_Ref) -> bool {
	return tbl.source == .Unnest && !tbl.with_ordinality && len(tbl.col_aliases) == 0
}

@(private)
match_select_alias :: proc "contextless" (stmt: ^Select_Stmt, name: string) -> int {
	for item, idx in stmt.items {
		if item.kind == .Expr && item.has_alias && ascii_eq_fold(item.alias, name) {
			return idx
		}
	}
	return -1
}

@(private)
parts_to_steps_ci :: proc(parts: []Path_Part, alloc: runtime.Allocator) -> (steps: []tape.Step, ci: []bool, err: runtime.Allocator_Error) {
	steps = parts_to_steps(parts, alloc) or_return
	ci = make([]bool, len(parts), alloc) or_return
	for p, i in parts {
		ci[i] = p.kind == .Name && !p.quoted
	}
	return steps, ci, nil
}

@(private)
parts_to_steps :: proc(parts: []Path_Part, alloc: runtime.Allocator) -> (out: []tape.Step, err: runtime.Allocator_Error) {
	out = make([]tape.Step, len(parts), alloc) or_return
	for p, i in parts {
		if p.kind == .Name {
			out[i] = tape.Name(p.name)
		} else {
			// Clamp `i64` index to `int` range so out-of-range indices never wrap modulo 2^32 on wasm32.
			idx: int
			if p.index > i64(max(int)) {
				idx = max(int)
			} else if p.index < i64(min(int)) {
				idx = min(int)
			} else {
				idx = int(p.index)
			}
			out[i] = tape.Index(idx)
		}
	}
	return out, nil
}

@(private = "file")
find_named_window :: proc "contextless" (stmt: ^Select_Stmt, name: string) -> int {
	for nw, i in stmt.named_windows {
		if ascii_eq_fold(nw.name, name) {
			return i
		}
	}
	return -1
}

@(private = "file")
merge_window_from_base :: proc(a: ^Analyzer, spec, base: ^Window_Spec) -> bool {
	if len(spec.partition_by) > 0 && len(base.partition_by) > 0 {
		a_fail(a, .Semantic, spec.offset, "cannot override PARTITION BY of referenced WINDOW")
		return false
	}
	if len(spec.order_by) > 0 && len(base.order_by) > 0 {
		a_fail(a, .Semantic, spec.offset, "cannot override ORDER BY of referenced WINDOW")
		return false
	}
	if spec.has_frame && base.has_frame {
		a_fail(a, .Semantic, spec.offset, "cannot override frame clause of referenced WINDOW")
		return false
	}
	if len(spec.partition_by) == 0 {
		spec.partition_by = base.partition_by
		spec.part_resolved = base.part_resolved
	}
	if len(spec.order_by) == 0 {
		spec.order_by = base.order_by
		spec.ord_resolved = base.ord_resolved
	}
	if !spec.has_frame && base.has_frame {
		spec.has_frame = true
		spec.frame_mode = base.frame_mode
		spec.frame_start = base.frame_start
		spec.frame_end = base.frame_end
		spec.frame_resolved = base.frame_resolved
	}
	return true
}

@(private)
resolve_named_window :: proc(
	a: ^Analyzer,
	stmt: ^Select_Stmt,
	idx: int,
	allow_agg: bool,
	max_table: int,
	expr_depth := 0,
	chain_depth := 0,
) -> bool {
	if chain_depth > len(stmt.named_windows) {
		a_fail(a, .Semantic, stmt.named_windows[idx].spec.offset, "cyclic named WINDOW reference")
		return false
	}
	spec := &stmt.named_windows[idx].spec
	if spec.ref_name != "" {
		found := find_named_window(stmt, spec.ref_name)
		if found < 0 {
			a_fail(a, .Semantic, spec.offset, "unknown named WINDOW reference")
			return false
		}
		if found == idx {
			a_fail(a, .Semantic, spec.offset, "cyclic named WINDOW reference")
			return false
		}
		if !resolve_named_window(a, stmt, found, allow_agg, max_table, expr_depth, chain_depth + 1) {
			return false
		}
		if !merge_window_from_base(a, spec, &stmt.named_windows[found].spec) {
			return false
		}
		spec.ref_name = ""
	}
	resolve_window_spec_exprs(a, stmt, spec, allow_agg = allow_agg, max_table = max_table, depth = expr_depth)
	if a.err.kind != .None {
		return false
	}
	return validate_window_frame(a, spec)
}

@(private)
merge_named_window :: proc(a: ^Analyzer, stmt: ^Select_Stmt, spec: ^Window_Spec, allow_agg: bool, max_table: int, expr_depth := 0) -> bool {
	if spec == nil || spec.ref_name == "" {
		return true
	}
	found := find_named_window(stmt, spec.ref_name)
	if found < 0 {
		a_fail(a, .Semantic, spec.offset, "unknown named WINDOW reference")
		return false
	}
	if !resolve_named_window(a, stmt, found, allow_agg, max_table, expr_depth) {
		return false
	}
	if !merge_window_from_base(a, spec, &stmt.named_windows[found].spec) {
		return false
	}
	spec.ref_name = ""
	return true
}

@(private)
validate_window_frame :: proc(a: ^Analyzer, spec: ^Window_Spec) -> bool {
	if spec == nil || !spec.has_frame {
		return true
	}
	s := spec.frame_start.kind
	e := spec.frame_end.kind
	if s == .Unbounded_Following {
		a_fail(a, .Semantic, spec.offset, "window frame start cannot be UNBOUNDED FOLLOWING")
		return false
	}
	if e == .Unbounded_Preceding {
		a_fail(a, .Semantic, spec.offset, "window frame end cannot be UNBOUNDED PRECEDING")
		return false
	}
	if s == .Current_Row && e == .Preceding {
		a_fail(a, .Semantic, spec.offset, "window frame start CURRENT ROW cannot precede PRECEDING end")
		return false
	}
	if s == .Following && (e == .Preceding || e == .Current_Row) {
		a_fail(a, .Semantic, spec.offset, "window frame start FOLLOWING cannot precede PRECEDING or CURRENT ROW end")
		return false
	}
	if spec.frame_mode == .Range && (s == .Preceding || s == .Following || e == .Preceding || e == .Following) {
		if len(spec.order_by) != 1 {
			a_fail(a, .Semantic, spec.offset, "RANGE with offset frame bounds requires exactly one ORDER BY expression")
			return false
		}
	}
	return true
}

@(private)
resolve_window_spec_exprs :: proc(
	a: ^Analyzer,
	stmt: ^Select_Stmt,
	spec: ^Window_Spec,
	allow_agg: bool,
	max_table: int,
	depth := 0,
) {
	if spec == nil || a.err.kind != .None {
		return
	}
	prev_in_win := a.in_win
	a.in_win = true
	defer a.in_win = prev_in_win

	if !spec.part_resolved {
		for pe in spec.partition_by {
			resolve_expr(a, stmt, pe, allow_agg = allow_agg, allow_alias = false, max_table = max_table, depth = depth + 1, allow_win = false)
		}
		spec.part_resolved = true
	}
	if !spec.ord_resolved {
		for oi in spec.order_by {
			resolve_expr(a, stmt, oi.expr, allow_agg = allow_agg, allow_alias = false, max_table = max_table, depth = depth + 1, allow_win = false)
		}
		spec.ord_resolved = true
	}
	if !spec.frame_resolved {
		if spec.frame_start.expr != nil {
			resolve_expr(a, stmt, spec.frame_start.expr, allow_agg = false, allow_alias = false, max_table = max_table, depth = depth + 1, allow_win = false)
		}
		if spec.frame_end.expr != nil {
			resolve_expr(a, stmt, spec.frame_end.expr, allow_agg = false, allow_alias = false, max_table = max_table, depth = depth + 1, allow_win = false)
		}
		spec.frame_resolved = true
	}
}

@(private)
resolve_expr :: proc(
	a: ^Analyzer,
	stmt: ^Select_Stmt,
	e: ^Expr,
	allow_agg, allow_alias: bool,
	max_table: int,
	allow_whole_row := false,
	depth := 0,
	allow_win := false,
	allow_cols := true,
	expand_where_alias := false,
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
		if !allow_cols {
			a_fail(a, .Semantic, e.offset, "column reference is not allowed in constant expression")
			return
		}
		if allow_alias && len(e.parts) == 1 && e.parts[0].kind == .Name {
			if idx := match_select_alias(stmt, e.parts[0].name); idx >= 0 {
				if !allow_win && stmt.items[idx].expr != nil && expr_has_win(stmt.items[idx].expr, a.max_depth) {
					a_fail(a, .Semantic, e.offset, "window function is not allowed in HAVING")
					return
				}
				e.alias_ref = idx
				return
			}
		}
		if expand_where_alias && len(e.parts) == 1 && e.parts[0].kind == .Name {
			nm := e.parts[0].name
			if idx := match_select_alias(stmt, nm); idx >= 0 && !stmt_references_input_col(stmt, nm, a.max_depth) {
				target := stmt.items[idx].expr
				if target != nil {
					if expr_has_agg(target, a.max_depth) {
						a_fail(a, .Semantic, e.offset, "aggregate alias is not allowed in WHERE")
						return
					}
					if expr_has_win(target, a.max_depth) {
						a_fail(a, .Semantic, e.offset, "window alias is not allowed in WHERE")
						return
					}
					e^ = target^
					return
				}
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
			if uti, ucanon, uok, uamb := match_table_col_alias(stmt, nm, max_table); uamb {
				a_fail(a, .Semantic, e.offset, "ambiguous column reference")
				return
			} else if uok {
				steps, ci, serr := parts_to_steps_ci(e.parts, a.prog.allocator)
				if serr != nil {
					a_fail(a, .Memory, e.offset, "out of memory")
					return
				}
				steps[0] = tape.Name(ucanon)
				e.table_idx = uti
				e.steps = steps
				e.step_ci = ci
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
					steps, ci, serr := parts_to_steps_ci(e.parts, a.prog.allocator)
					if serr != nil {
						a_fail(a, .Memory, e.offset, "out of memory")
						return
					}
					steps[0] = tape.Name(ocanon)
					e.table_idx = outi
					e.is_outer = true
					e.steps = steps
					e.step_ci = ci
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
		steps, ci, serr := parts_to_steps_ci(e.parts[start_part:], a.prog.allocator)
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
		using_mask := u64(0)
		if ti < 0 && !is_outer && stmt.table_count > 1 && len(steps) > 0 {
			if nm0, is_nm := steps[0].(tape.Name); is_nm {
				jlimit := min(len(stmt.joins), max_table - 1) if max_table > 0 else len(stmt.joins)
				for ji in 0 ..< jlimit {
					if ji + 1 < 64 && in_name_list_fold(stmt.joins[ji].using_cols, string(nm0)) {
						using_mask |= u64(1) << uint(ji + 1)
					}
				}
			}
		}
		e.table_idx = ti
		e.is_outer = is_outer
		e.using_mask = using_mask
		e.steps = steps
		e.step_ci = ci
	case .Unary, .Is_Null, .Is_Bool, .Cast:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
	case .Binary, .Like:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
		resolve_expr(a, stmt, e.b, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
	case .Between:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
		resolve_expr(a, stmt, e.b, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
		resolve_expr(a, stmt, e.c, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
	case .In_List:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
		for item in e.list {
			resolve_expr(a, stmt, item, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
		}
	case .Case:
		resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
		for w in e.whens {
			resolve_expr(a, stmt, w.cond, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
			resolve_expr(a, stmt, w.then, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
		}
		resolve_expr(a, stmt, e.b, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
	case .Embed, .Array_Embed, .Exists_Embed:
		if e.a != nil {
			resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, allow_whole_row = true, depth = depth + 1, allow_win = allow_win, allow_cols = allow_cols, expand_where_alias = expand_where_alias)
		} else if max_table > 1 {
			a_fail(a, .Semantic, e.offset, "ambiguous implicit input for embedded query in joined query; pass explicit table alias or column")
			return
		}
	case .Subquery, .In_Subquery, .Exists_Subquery:
		stmt.has_expr_subquery = true
		if e.kind == .In_Subquery {
			resolve_expr(a, stmt, e.a, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
			if a.err.kind != .None {
				return
			}
		}
		prec_n := max_table if stmt.has_from else 0
		prec, perr := build_outer_tables(a.outer_tables, stmt, prec_n, a.prog.allocator)
		if perr != nil {
			a_fail(a, .Memory, e.offset, "out of memory")
			return
		}
		analyze_stmt(a, e.subquery, a.visible_ctes, prec, nil)
		if a.err.kind != .None {
			return
		}
		if e.kind == .Subquery || e.kind == .In_Subquery {
			has_star := false
			for it in e.subquery.items {
				if it.kind != .Expr {
					has_star = true
					break
				}
			}
			if !has_star && len(e.subquery.items) != 1 {
				msg := "scalar subquery must return a single column" if e.kind == .Subquery else "IN subquery must return a single column"
				a_fail(a, .Semantic, e.offset, msg)
				return
			}
		}
	case .Call:
		if e.over != nil {
			if !allow_win {
				a_fail(a, .Semantic, e.offset, "window function is not allowed in WHERE, GROUP BY, HAVING, or JOIN ON")
				return
			}
			if a.in_win {
				a_fail(a, .Semantic, e.offset, "nested window functions are not allowed")
				return
			}
			if a.in_agg {
				a_fail(a, .Semantic, e.offset, "window function cannot be nested inside an aggregate function")
				return
			}
			if !merge_named_window(a, stmt, e.over, allow_agg, max_table, depth) {
				return
			}
			if !validate_window_frame(a, e.over) {
				return
			}
			a.in_win = true
			for arg in e.list {
				resolve_expr(a, stmt, arg, allow_agg = allow_agg, allow_alias = false, max_table = max_table, depth = depth + 1, allow_win = false, allow_cols = allow_cols)
			}
			if e.filter != nil {
				resolve_expr(a, stmt, e.filter, allow_agg = allow_agg, allow_alias = false, max_table = max_table, depth = depth + 1, allow_win = false, allow_cols = allow_cols)
			}
			a.in_win = false
			resolve_window_spec_exprs(a, stmt, e.over, allow_agg, max_table, depth)
			if a.err.kind != .None {
				return
			}
			wspec := Win_Call_Spec{
				func_kind   = e.func_kind,
				args        = e.list,
				filter      = e.filter,
				star        = e.star,
				is_distinct = e.is_distinct,
				over        = e.over,
			}
			e.win_idx = len(a.windows)
			if _, aerr := append(&a.windows, wspec); aerr != nil {
				a_fail(a, .Memory, e.offset, "out of memory")
			}
			return
		}
		if is_agg_func(e.func_kind) {
			if e.agg_idx >= 0 {
				return
			}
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
				resolve_expr(a, stmt, arg, allow_agg = false, allow_alias = false, max_table = max_table, depth = depth + 1, allow_win = false)
			}
			if e.filter != nil {
				resolve_expr(a, stmt, e.filter, allow_agg = false, allow_alias = false, max_table = max_table, depth = depth + 1, allow_win = false)
			}
			a.in_agg = false
			if a.err.kind != .None {
				return
			}
			spec := Agg_Spec{is_distinct = e.is_distinct, filter = e.filter}
			#partial switch e.func_kind {
			case .Count:
				if e.star {
					spec.kind = .Count_Star
				} else {
					spec.kind = .Count
					spec.arg = e.list[0]
				}
			case .Sum:         spec.kind, spec.arg = .Sum, e.list[0]
			case .Avg:         spec.kind, spec.arg = .Avg, e.list[0]
			case .Min:         spec.kind, spec.arg = .Min, e.list[0]
			case .Max:         spec.kind, spec.arg = .Max, e.list[0]
			case .Array_Agg:   spec.kind, spec.arg = .Array_Agg, e.list[0]
			case .String_Agg:  spec.kind, spec.arg, spec.delim = .String_Agg, e.list[0], e.list[1]
			case .Median:      spec.kind, spec.arg = .Median, e.list[0]
			case .Stddev_Samp: spec.kind, spec.arg = .Stddev_Samp, e.list[0]
			case .Stddev_Pop:  spec.kind, spec.arg = .Stddev_Pop, e.list[0]
			case .Var_Samp:    spec.kind, spec.arg = .Var_Samp, e.list[0]
			case .Var_Pop:     spec.kind, spec.arg = .Var_Pop, e.list[0]
			case .Quantile:    spec.kind, spec.arg, spec.delim = .Quantile, e.list[0], e.list[1]
			}
			e.agg_idx = len(a.aggs)
			if _, aerr := append(&a.aggs, spec); aerr != nil {
				a_fail(a, .Memory, e.offset, "out of memory")
			}
			return
		}
		for arg in e.list {
			resolve_expr(a, stmt, arg, allow_agg, allow_alias, max_table, false, depth + 1, allow_win, allow_cols, expand_where_alias)
		}
	}
}
