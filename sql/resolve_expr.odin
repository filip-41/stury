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

@(private)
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
			case .Median:     spec.kind, spec.arg = .Median, e.list[0]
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
