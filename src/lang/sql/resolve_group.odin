package sql

import "base:runtime"
import "stury:lib/core/tape"

// GROUP BY structural validation, aggregate/column predicate checks, and equi-join key extraction.

@(private)
expr_has_agg :: proc(e: ^Expr, max_depth: int) -> bool {
	pred :: proc(node: ^Expr, _: rawptr) -> (hit, stop_children: bool) {
		return node.kind == .Call && node.over == nil && is_agg_func(node.func_kind), false
	}
	return expr_any(e, pred, nil, max_depth, on_depth = false)
}

@(private)
expr_has_win :: proc(e: ^Expr, max_depth: int) -> bool {
	pred :: proc(node: ^Expr, _: rawptr) -> (hit, stop_children: bool) {
		return node.kind == .Call && node.over != nil, false
	}
	return expr_any(e, pred, nil, max_depth, on_depth = false)
}

// True when `e` (already resolved with `allow_alias = false`) references input column `col` as its first path step.
@(private = "file")
expr_references_input_col :: proc(e: ^Expr, col: string, max_depth: int) -> bool {
	Col_Ctx :: struct { col: string }
	ctx := Col_Ctx{col = col}
	pred :: proc(node: ^Expr, raw: rawptr) -> (hit, stop_children: bool) {
		if node.kind != .Path || node.alias_ref >= 0 || node.whole_row || len(node.steps) == 0 {
			return false, false
		}
		if nm, ok := node.steps[0].(tape.Name); ok && ascii_eq_fold(string(nm), (^Col_Ctx)(raw).col) {
			return true, true
		}
		return false, false
	}
	return expr_any(e, pred, &ctx, max_depth, on_depth = false)
}

@(private)
stmt_references_input_col :: proc(stmt: ^Select_Stmt, col: string, max_depth: int) -> bool {
	if expr_references_input_col(stmt.where_expr, col, max_depth) {
		return true
	}
	for j in stmt.joins {
		if expr_references_input_col(j.on, col, max_depth) {
			return true
		}
	}
	for item in stmt.items {
		if item.kind == .Expr && expr_references_input_col(item.expr, col, max_depth) {
			return true
		}
	}
	return false
}

@(private = "file")
sql_steps_equal :: proc "contextless" (a: []tape.Step, a_ci: []bool, b: []tape.Step, b_ci: []bool) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		na, a_nm := a[i].(tape.Name)
		nb, b_nm := b[i].(tape.Name)
		if a_nm && b_nm {
			ci := (i < len(a_ci) && a_ci[i]) && (i < len(b_ci) && b_ci[i])
			if ci {
				if !ascii_eq_fold(string(na), string(nb)) { return false }
			} else {
				if string(na) != string(nb) { return false }
			}
		} else {
			if a[i] != b[i] { return false }
		}
	}
	return true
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
	case .Interval:
		return a.interval == b.interval
	case .Param:
		return a.param_name == b.param_name
	case .Path:
		if a.alias_ref != b.alias_ref || a.table_idx != b.table_idx || a.is_outer != b.is_outer || a.whole_row != b.whole_row {
			return false
		}
		return sql_steps_equal(a.steps, a.step_ci, b.steps, b.step_ci)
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
		return a.cast_type == b.cast_type && a.cast_has_scale == b.cast_has_scale && a.cast_scale == b.cast_scale && a.try_cast == b.try_cast && exprs_structurally_equal(a.a, b.a, depth + 1, max_depth)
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
		if a.func_kind != b.func_kind || a.is_distinct != b.is_distinct || a.star != b.star || len(a.list) != len(b.list) || (a.over != nil) != (b.over != nil) || (a.filter != nil) != (b.filter != nil) {
			return false
		}
		if a.filter != nil && !exprs_structurally_equal(a.filter, b.filter, depth + 1, max_depth) {
			return false
		}
		if a.over != nil {
			aw, bw := a.over, b.over
			if aw.frame_mode != bw.frame_mode ||
			   aw.frame_start.kind != bw.frame_start.kind || aw.frame_end.kind != bw.frame_end.kind ||
			   len(aw.partition_by) != len(bw.partition_by) || len(aw.order_by) != len(bw.order_by) ||
			   !ascii_eq_fold(aw.ref_name, bw.ref_name) ||
			   !exprs_structurally_equal(aw.frame_start.expr, bw.frame_start.expr, depth + 1, max_depth) ||
			   !exprs_structurally_equal(aw.frame_end.expr, bw.frame_end.expr, depth + 1, max_depth) {
				return false
			}
			for i in 0 ..< len(aw.partition_by) {
				if !exprs_structurally_equal(aw.partition_by[i], bw.partition_by[i], depth + 1, max_depth) {
					return false
				}
			}
			for i in 0 ..< len(aw.order_by) {
				ao, bo := aw.order_by[i], bw.order_by[i]
				if ao.desc != bo.desc || ao.nulls_first != bo.nulls_first || ao.ordinal != bo.ordinal ||
				   !exprs_structurally_equal(ao.expr, bo.expr, depth + 1, max_depth) {
					return false
				}
			}
		}
		for i in 0 ..< len(a.list) {
			if !exprs_structurally_equal(a.list[i], b.list[i], depth + 1, max_depth) {
				return false
			}
		}
		return true
	case .Embed, .Array_Embed, .Exists_Embed:
		return a.embed_idx == b.embed_idx && exprs_structurally_equal(a.a, b.a, depth + 1, max_depth)
	case .Subquery, .In_Subquery, .Exists_Subquery:
		return false
	}
	return false
}

@(private = "file")
expr_in_select_items :: proc(stmt: ^Select_Stmt, e: ^Expr, max_depth: int) -> bool {
	for item in stmt.items {
		if item.kind == .Expr && exprs_structurally_equal(item.expr, e, 0, max_depth) {
			return true
		}
	}
	return false
}

@(private)
validate_distinct_order_expr :: proc(a: ^Analyzer, stmt: ^Select_Stmt, e: ^Expr, depth: int) {
	if e == nil || a.err.kind != .None {
		return
	}
	Ctx :: struct {
		a:    ^Analyzer,
		stmt: ^Select_Stmt,
	}
	ctx := Ctx{a = a, stmt = stmt}
	pred :: proc(node: ^Expr, raw: rawptr) -> (hit, stop: bool) {
		c := (^Ctx)(raw)
		if expr_in_select_items(c.stmt, node, c.a.max_depth) {
			return false, true
		}
		#partial switch node.kind {
		case .Path:
			if node.alias_ref >= 0 || node.is_outer {
				return false, true
			}
			if node.table_idx >= 0 {
				for item in c.stmt.items {
					if item.kind == .Table_Star && item.table_idx == node.table_idx {
						return false, true
					}
				}
			}
			a_fail(c.a, .Semantic, node.offset, "ORDER BY expressions must appear in SELECT list when using DISTINCT")
			return true, true
		case .Call:
			if node.over != nil || is_agg_func(node.func_kind) {
				a_fail(c.a, .Semantic, node.offset, "ORDER BY expressions must appear in SELECT list when using DISTINCT")
				return true, true
			}
		case .Embed, .Array_Embed, .Exists_Embed:
			if node.a == nil {
				a_fail(c.a, .Semantic, node.offset, "ORDER BY expressions must appear in SELECT list when using DISTINCT")
				return true, true
			}
		case .Subquery, .In_Subquery, .Exists_Subquery:
			a_fail(c.a, .Semantic, node.offset, "ORDER BY expressions must appear in SELECT list when using DISTINCT")
			return true, true
		}
		return false, false
	}
	if expr_any(e, pred, &ctx, a.max_depth, on_depth = true, depth = depth) && a.err.kind == .None {
		a_fail(a, .Depth, e.offset, "maximum expression depth exceeded")
	}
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

@(private)
validate_grouped_expr :: proc(a: ^Analyzer, stmt: ^Select_Stmt, e: ^Expr, depth: int) {
	if e == nil || a.err.kind != .None {
		return
	}
	Ctx :: struct {
		a:     ^Analyzer,
		stmt:  ^Select_Stmt,
		depth: int,
	}
	ctx := Ctx{a = a, stmt = stmt, depth = depth}
	pred :: proc(node: ^Expr, raw: rawptr) -> (hit, stop: bool) {
		c := (^Ctx)(raw)
		if expr_in_group_by(c.stmt, node, c.a.max_depth) {
			return false, true
		}
		#partial switch node.kind {
		case .Path:
			if node.alias_ref >= 0 || node.is_outer {
				return false, true
			}
			a_fail(c.a, .Semantic, node.offset, "column must appear in GROUP BY or be used in an aggregate function")
			return true, true
		case .Call:
			if node.over == nil && is_agg_func(node.func_kind) {
				return false, true
			}
		case .Embed, .Array_Embed, .Exists_Embed:
			if node.a == nil {
				a_fail(c.a, .Semantic, node.offset, "implicit-row embedded query cannot be used with GROUP BY or aggregates; pass a grouped column")
				return true, true
			}
		case .Subquery, .Exists_Subquery:
			validate_grouped_subquery_stmt(c.a, c.stmt, node.subquery, c.depth + 1)
			return c.a.err.kind != .None, true
		case .In_Subquery:
			validate_grouped_subquery_stmt(c.a, c.stmt, node.subquery, c.depth + 1)
			return c.a.err.kind != .None, false
		}
		return false, false
	}
	if expr_any(e, pred, &ctx, a.max_depth, on_depth = true, depth = depth) && a.err.kind == .None {
		a_fail(a, .Depth, e.offset, "maximum expression depth exceeded")
	}
}

@(private = "file")
validate_grouped_subquery_expr :: proc(a: ^Analyzer, grp, sub: ^Select_Stmt, e: ^Expr, depth: int) {
	if e == nil || a.err.kind != .None {
		return
	}
	Sub_Check_Ctx :: struct {
		a:     ^Analyzer,
		grp:   ^Select_Stmt,
		sub:   ^Select_Stmt,
		depth: int,
	}
	ctx := Sub_Check_Ctx{a = a, grp = grp, sub = sub, depth = depth}
	pred :: proc(node: ^Expr, raw: rawptr) -> (hit, stop_children: bool) {
		c := (^Sub_Check_Ctx)(raw)
		#partial switch node.kind {
		case .Path:
			if !node.is_outer && !(c.sub != nil && !c.sub.has_from && node.table_idx < 0 && node.alias_ref < 0) {
				return false, false
			}
			lo := c.grp.outer_table_count
			hi := lo + c.grp.table_count
			if node.table_idx >= lo && node.table_idx < hi {
				local_e := node^
				local_e.is_outer = false
				local_e.table_idx = node.table_idx - lo
				if !expr_in_group_by(c.grp, &local_e, c.a.max_depth) {
					a_fail(c.a, .Semantic, node.offset, "column must appear in GROUP BY or be used in an aggregate function")
					return true, true
				}
			} else if node.table_idx < 0 && c.grp.outer_table_count == 0 && (c.sub == nil || !c.sub.has_from || c.sub.outer_table_count <= c.grp.table_count) {
				matched := false
				for ge in c.grp.group_by {
					if ge != nil && ge.kind == .Path && !ge.is_outer && sql_steps_equal(ge.steps, ge.step_ci, node.steps, node.step_ci) {
						matched = true
						break
					}
				}
				if !matched {
					a_fail(c.a, .Semantic, node.offset, "column must appear in GROUP BY or be used in an aggregate function")
					return true, true
				}
			}
		case .Subquery, .Exists_Subquery, .In_Subquery:
			validate_grouped_subquery_stmt(c.a, c.grp, node.subquery, c.depth + 1)
			return c.a.err.kind != .None, false
		}
		return false, false
	}
	if expr_any(e, pred, &ctx, a.max_depth, on_depth = true, depth = depth) && a.err.kind == .None {
		a_fail(a, .Depth, e.offset, "maximum expression depth exceeded")
	}
}

@(private = "file")
validate_grouped_subquery_stmt :: proc(a: ^Analyzer, grp: ^Select_Stmt, sub: ^Select_Stmt, depth: int) {
	if sub == nil || a.err.kind != .None {
		return
	}
	Sub_Stmt_Ctx :: struct {
		a:   ^Analyzer,
		grp: ^Select_Stmt,
	}
	ctx := Sub_Stmt_Ctx{a = a, grp = grp}
	on_stmt :: proc(s: ^Select_Stmt, _: int, raw: rawptr) -> (hit, stop: bool) {
		c := (^Sub_Stmt_Ctx)(raw)
		if c.a.err.kind != .None { return true, true }
		if s.outer_table_count == 0 { return false, true }
		return false, false
	}
	on_expr :: proc(e: ^Expr, s: ^Select_Stmt, d: int, raw: rawptr) -> bool {
		c := (^Sub_Stmt_Ctx)(raw)
		validate_grouped_subquery_expr(c.a, c.grp, s, e, d)
		return c.a.err.kind != .None
	}
	w := Stmt_Walker{
		ctx       = &ctx,
		max_depth = a.max_depth,
		on_depth  = true,
		on_stmt   = on_stmt,
		on_expr   = on_expr,
	}
	if stmt_walk(&w, sub, include_branches = true, depth = depth) && a.err.kind == .None {
		a_fail(a, .Depth, 0, "maximum expression depth exceeded")
	}
}

// ---- Equi-join key extraction

@(private = "file")
Table_Ref_Info :: struct {
	has_left:  bool, // references table_idx in 0 ..< right_idx
	has_right: bool, // references table_idx == right_idx
	has_unres: bool, // references unqualified table_idx < 0 or > right_idx
}

@(private = "file")
expr_table_refs :: proc(e: ^Expr, right_idx: int, info: ^Table_Ref_Info, depth, max_depth: int) {
	Ctx :: struct {
		right_idx: int,
		info:      ^Table_Ref_Info,
	}
	ctx := Ctx{right_idx = right_idx, info = info}
	pred :: proc(node: ^Expr, raw: rawptr) -> (hit, stop: bool) {
		c := (^Ctx)(raw)
		#partial switch node.kind {
		case .Path:
			if node.is_outer {
				c.info.has_left = true
			} else if node.table_idx < 0 || node.table_idx > c.right_idx {
				c.info.has_unres = true
			} else if node.table_idx == c.right_idx {
				c.info.has_right = true
			} else {
				c.info.has_left = true
			}
			return false, true
		case .Embed, .Array_Embed, .Exists_Embed:
			if node.a == nil {
				c.info.has_unres = true
				return false, true
			}
		case .Subquery, .In_Subquery, .Exists_Subquery:
			c.info.has_unres = true
			return false, true
		}
		return false, false
	}
	if expr_any(e, pred, &ctx, max_depth, on_depth = true, depth = depth) {
		info.has_unres = true
	}
}

@(private)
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

@(private)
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
			if !append_and_term(&cur, r, a.prog.allocator) {
				a_fail(a, .Memory, r.offset, "out of memory")
				return
			}
		}
		j.residual = cur
	}
}

@(private)
append_and_term :: proc(cur: ^^Expr, term: ^Expr, alloc: runtime.Allocator, track: ^[dynamic]^Expr = nil) -> bool {
	if cur^ == nil {
		cur^ = term
		return true
	}
	comb, err := new(Expr, alloc)
	if err != nil {
		return false
	}
	comb^ = {kind = .Binary, offset = term.offset, binary_op = .And, a = cur^, b = term, table_idx = -1, alias_ref = -1, agg_idx = -1, win_idx = -1, embed_idx = -1}
	if track != nil {
		if _, aerr := append(track, comb); aerr != nil {
			free(comb, alloc)
			return false
		}
	}
	cur^ = comb
	return true
}

@(private = "file")
expr_only_table0 :: proc(e: ^Expr, max_depth: int) -> bool {
	return !expr_any(e, proc(n: ^Expr, _: rawptr) -> (bool, bool) {
		if n.kind == .Path {
			return n.table_idx != 0 || n.is_outer || n.alias_ref >= 0, true
		}
		return false, false
	}, nil, max_depth, on_depth = true)
}

// Partitions a leading error-free table-0 prefix of `stmt.where_expr` into `embed_where`
// (for `FROM ~jq(...)` / `FROM ~jsonpath(...)`) or `pre_where` (before `expand_joins`),
// stopping pushdown at the first non-pushable conjunct to preserve left-to-right `AND` error order.
@(private)
split_join_where :: proc(a: ^Analyzer, stmt: ^Select_Stmt) {
	stmt.embed_where = nil
	stmt.pre_where = nil
	stmt.post_where = stmt.where_expr
	if stmt.where_expr == nil {
		return
	}
	can_embed := len(a.prog.embeds) > 0 && stmt.from.source == .Embed && len(stmt.from.col_aliases) <= 1 &&
		stmt.from.embed_idx >= 0 && stmt.from.embed_idx < len(a.prog.embeds) &&
		(a.prog.embeds[stmt.from.embed_idx].lang == .Jq || a.prog.embeds[stmt.from.embed_idx].lang == .Jsonpath)
	has_joins := len(stmt.joins) > 0
	if !can_embed && !has_joins {
		return
	}
	for j in stmt.joins {
		if j.kind == .Right || j.kind == .Full {
			return
		}
	}
	terms, terr := make([dynamic]^Expr, 0, 8, a.prog.allocator)
	if terr != nil {
		a_fail(a, .Memory, stmt.where_expr.offset, "out of memory")
		return
	}
	if ferr := flatten_and(stmt.where_expr, &terms, 0, a.max_depth); ferr != nil {
		a_fail(a, .Memory, stmt.where_expr.offset, "out of memory")
		return
	}
	embed_cur, pre_cur, post_cur: ^Expr
	push_ok := true
	for t in terms {
		if push_ok && expr_safe_for_offset_skip(t) && expr_only_table0(t, a.max_depth) {
			target := &embed_cur if can_embed else &pre_cur
			if !append_and_term(target, t, a.prog.allocator) {
				a_fail(a, .Memory, t.offset, "out of memory")
				return
			}
		} else {
			push_ok = false
			if !append_and_term(&post_cur, t, a.prog.allocator) {
				a_fail(a, .Memory, t.offset, "out of memory")
				return
			}
		}
	}
	if embed_cur != nil || pre_cur != nil {
		stmt.embed_where = embed_cur
		stmt.pre_where = pre_cur
		stmt.post_where = post_cur
	}
}

@(private)
desugar_using_join :: proc(a: ^Analyzer, prev_joins: []Join_Clause, j: ^Join_Clause, right_idx: int) {
	if len(j.using_cols) == 0 {
		return
	}
	ekeys, kerr := make([]Equi_Key, len(j.using_cols), a.prog.allocator)
	if kerr != nil {
		a_fail(a, .Memory, j.offset, "out of memory")
		return
	}
	cur: ^Expr
	for col, ci in j.using_cols {
		quoted := ci < len(j.using_quoted) && j.using_quoted[ci]
		lparts, lerr := make([]Path_Part, 1, a.prog.allocator)
		rparts, rerr := make([]Path_Part, 1, a.prog.allocator)
		if lerr != nil || rerr != nil {
			a_fail(a, .Memory, j.offset, "out of memory")
			return
		}
		lparts[0] = {kind = .Name, name = col, quoted = quoted}
		rparts[0] = {kind = .Name, name = col, quoted = quoted}
		lsteps, lci, lserr := parts_to_steps_ci(lparts, a.prog.allocator)
		rsteps, rci, rserr := parts_to_steps_ci(rparts, a.prog.allocator)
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
		left_umask := u64(0)
		if left_ti < 0 {
			for pj, pji in prev_joins {
				if pji + 1 < 64 && in_name_list_fold(pj.using_cols, col) {
					left_umask |= u64(1) << uint(pji + 1)
				}
			}
		}
		le^ = {kind = .Path, offset = j.offset, parts = lparts, table_idx = left_ti, using_mask = left_umask, steps = lsteps, step_ci = lci, alias_ref = -1, agg_idx = -1, win_idx = -1, embed_idx = -1}
		re^ = {kind = .Path, offset = j.offset, parts = rparts, table_idx = right_idx, steps = rsteps, step_ci = rci, alias_ref = -1, agg_idx = -1, win_idx = -1, embed_idx = -1}
		eq^ = {kind = .Binary, offset = j.offset, binary_op = .Eq, a = le, b = re, table_idx = -1, alias_ref = -1, agg_idx = -1, win_idx = -1, embed_idx = -1}
		ekeys[ci] = {left_expr = le, right_expr = re}
		if cur == nil {
			cur = eq
		} else {
			comb, cerr := new(Expr, a.prog.allocator)
			if cerr != nil {
				a_fail(a, .Memory, j.offset, "out of memory")
				return
			}
			comb^ = {kind = .Binary, offset = j.offset, binary_op = .And, a = cur, b = eq, table_idx = -1, alias_ref = -1, agg_idx = -1, win_idx = -1, embed_idx = -1}
			cur = comb
		}
	}
	j.on = cur
	j.equi_keys = ekeys
	j.residual = nil
}

// ---- Execution mode and main-input detection

@(private)
table_embed_uses_main :: proc "contextless" (tbl: Table_Ref) -> bool {
	if tbl.source != .Embed {
		return false
	}
	return tbl.embed_src == nil || tbl.embed_src.source == .Main
}

@(private)
stmt_reads_main :: proc(stmt: ^Select_Stmt, prog: ^Program) -> bool {
	Reads_Main_Ctx :: struct {
		prog:   ^Program,
		walker: ^Stmt_Walker,
	}
	ctx := Reads_Main_Ctx{prog = prog}
	on_stmt :: proc(s: ^Select_Stmt, _: int, raw: rawptr) -> (hit, stop: bool) {
		p := (^Reads_Main_Ctx)(raw).prog
		if !s.has_from && p != nil && s == p.stmt && (p.plan.main.mode != .None || p.doc_plan.main.mode != .None) {
			return true, true
		}
		return false, false
	}
	on_table :: proc(tbl: ^Table_Ref, s: ^Select_Stmt, is_join: bool, _: int, _: rawptr) -> (hit, stop: bool) {
		#partial switch tbl.source {
		case .Main:
			return true, true
		case .Unnest:
			return (!is_join && s.outer_table_count == 0), false
		case .Embed:
			return tbl.embed_src_table < 0 && table_embed_uses_main(tbl^), true
		}
		return false, false
	}
	on_expr :: proc(e: ^Expr, _: ^Select_Stmt, d: int, raw: rawptr) -> bool {
		pred :: proc(node: ^Expr, p: rawptr) -> (hit, stop: bool) {
			c := (^Reads_Main_Ctx)(p)
			#partial switch node.kind {
			case .Subquery, .Exists_Subquery:
				return stmt_walk(c.walker, node.subquery, include_branches = true), true
			case .In_Subquery:
				return stmt_walk(c.walker, node.subquery, include_branches = true), false
			}
			return false, false
		}
		return expr_any(e, pred, raw, DEFAULT_MAX_DEPTH, on_depth = false, depth = d)
	}
	w := Stmt_Walker{
		ctx       = &ctx,
		max_depth = DEFAULT_MAX_DEPTH,
		on_depth  = false,
		on_stmt   = on_stmt,
		on_table  = on_table,
		on_expr   = on_expr,
	}
	ctx.walker = &w
	return stmt_walk(&w, stmt, include_branches = true)
}

@(private)
classify_program :: proc(prog: ^Program) {
	s := prog.stmt
	if len(s.set_branches) > 0 {
		prog.is_select_star = false
		prog.exec_mode = .Pipeline
		return
	}
	prog.is_select_star = len(s.items) == 1 && s.items[0].kind == .Star &&
		len(s.joins) == 0 && s.from.source == .Main &&
		!s.is_distinct && !s.has_aggregates && !s.has_windows && !s.has_expr_subquery &&
		len(s.group_by) == 0 && len(s.ctes) == 0

	from_streams_main := s.from.source == .Main || s.from.source == .Unnest || table_embed_uses_main(s.from)
	has_pipeline_op := len(s.ctes) > 0 || s.has_aggregates || s.has_windows || s.has_expr_subquery ||
		len(s.group_by) > 0 || s.having != nil ||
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
				// Per-row correlated UNNEST streams directly.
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
			case .Main, .Cte, .Pivot, .Unpivot, .Describe, .Summarize:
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
