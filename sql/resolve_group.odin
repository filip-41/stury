package sql

import "base:runtime"
import "stury:lib/core/tape"

// GROUP BY structural validation, aggregate/column predicate checks, and equi-join key extraction.

@(private)
expr_has_agg :: proc(e: ^Expr, max_depth: int) -> bool {
	pred :: proc(node: ^Expr, _: rawptr) -> (hit, stop_children: bool) {
		return node.kind == .Call && is_agg_func(node.func_kind), false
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

@(private)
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

// ---- Equi-join key extraction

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

@(private = "file")
expr_only_table0 :: proc(e: ^Expr, max_depth: int) -> bool {
	return !expr_any(e, proc(n: ^Expr, _: rawptr) -> (bool, bool) {
		if n.kind == .Path {
			return n.table_idx != 0 || n.is_outer || n.alias_ref >= 0, true
		}
		return false, false
	}, nil, max_depth, on_depth = true)
}

// Partitions `stmt.where_expr` into pure table-0 conjuncts (`pre_where`, evaluated before
// `expand_joins` to prune unmatched left rows before hash-join probing) and `post_where`.
@(private)
split_join_where :: proc(a: ^Analyzer, stmt: ^Select_Stmt) {
	stmt.pre_where = nil
	stmt.post_where = stmt.where_expr
	if stmt.where_expr == nil || len(stmt.joins) == 0 {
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
	pre_cur: ^Expr
	post_cur: ^Expr
	for t in terms {
		if expr_safe_for_offset_skip(t) && expr_only_table0(t, a.max_depth) {
			if pre_cur == nil {
				pre_cur = t
			} else {
				comb, cerr := new(Expr, a.prog.allocator)
				if cerr != nil {
					a_fail(a, .Memory, t.offset, "out of memory")
					return
				}
				comb^ = {kind = .Binary, offset = t.offset, binary_op = .And, a = pre_cur, b = t, table_idx = -1, alias_ref = -1, agg_idx = -1, embed_idx = -1}
				pre_cur = comb
			}
		} else {
			if post_cur == nil {
				post_cur = t
			} else {
				comb, cerr := new(Expr, a.prog.allocator)
				if cerr != nil {
					a_fail(a, .Memory, t.offset, "out of memory")
					return
				}
				comb^ = {kind = .Binary, offset = t.offset, binary_op = .And, a = post_cur, b = t, table_idx = -1, alias_ref = -1, agg_idx = -1, embed_idx = -1}
				post_cur = comb
			}
		}
	}
	if pre_cur != nil {
		stmt.pre_where = pre_cur
		stmt.post_where = post_cur
	}
}

@(private)
desugar_using_join :: proc(a: ^Analyzer, j: ^Join_Clause, right_idx: int) {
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
	// Also populate `equi_keys` directly so USING joins always use O(1) Hash_Index.
	ekeys, kerr := make([]Equi_Key, len(j.using_cols), a.prog.allocator)
	if kerr != nil {
		a_fail(a, .Memory, j.offset, "out of memory")
		return
	}
	terms, terr := make([dynamic]^Expr, 0, len(j.using_cols), a.prog.allocator)
	if terr != nil {
		a_fail(a, .Memory, j.offset, "out of memory")
		return
	}
	if ferr := flatten_and(j.on, &terms, 0, a.max_depth); ferr != nil {
		a_fail(a, .Memory, j.offset, "out of memory")
		return
	}
	for t, i in terms {
		ekeys[i] = {left_expr = t.a, right_expr = t.b}
	}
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
	if stmt == nil {
		return false
	}
	for cte in stmt.ctes {
		if stmt_reads_main(cte.query, prog) {
			return true
		}
	}
	for br in stmt.set_branches {
		if stmt_reads_main(br.stmt, prog) {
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
