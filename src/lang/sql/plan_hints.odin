package sql

import "base:runtime"
import "core:mem"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Engine hints (`Per_Element_Split`, `Projection_Template`, `Conditional_Whole` with `sql_nulls`)
// and `static_paths` extraction for `stury check --filter`.

@(private)
is_static_path_expr :: proc "contextless" (e: ^Expr) -> bool {
	if e == nil || e.kind != .Path || len(e.steps) == 0 || e.whole_row {
		return false
	}
	for s in e.steps {
		#partial switch _ in s {
		case tape.Name, tape.Index:
		case:
			return false
		}
	}
	return true
}

@(private = "file")
collect_sql_column_preds :: proc(e: ^Expr, strict_columns: bool, out: ^[dynamic]query.Column_Pred, depth := 0) {
	if e == nil || depth > 32 || len(out^) >= 16 {
		return
	}
	if e.kind == .Binary && e.binary_op == .And {
		collect_sql_column_preds(e.a, strict_columns, out, depth + 1)
		collect_sql_column_preds(e.b, strict_columns, out, depth + 1)
		return
	}
	if e.kind != .Binary {
		return
	}
	op: query.Compare_Op
	#partial switch e.binary_op {
	case .Eq: op = .Eq
	case .Ne: op = .Ne
	case .Lt: op = .Lt
	case .Le: op = .Le
	case .Gt: op = .Gt
	case .Ge: op = .Ge
	case:
		return
	}
	path_e, lit_e: ^Expr
	if is_static_path_expr(e.a) && !e.a.is_outer && e.a.table_idx <= 0 && e.b != nil && e.b.kind == .Literal && e.b.lit_num_raw == "" {
		path_e, lit_e = e.a, e.b
	} else if is_static_path_expr(e.b) && !e.b.is_outer && e.b.table_idx <= 0 && e.a != nil && e.a.kind == .Literal && e.a.lit_num_raw == "" {
		path_e, lit_e = e.b, e.a
		op = query.flip_compare_op(op)
	} else {
		return
	}
	if len(path_e.steps) != 1 {
		return
	}
	nm, is_name := path_e.steps[0].(tape.Name)
	if !is_name {
		return
	}
	lt := query.type_of(lit_e.literal)
	if lt != .Number && lt != .String && lt != .True && lt != .False {
		return
	}
	_, _ = append(out, query.Column_Pred{
		column         = string(nm),
		op             = op,
		strict_columns = strict_columns,
		ci             = len(path_e.step_ci) > 0 && path_e.step_ci[0],
		literal        = lit_e.literal,
	})
}

@(private = "file")
step_ci_uniform :: proc "contextless" (e: ^Expr) -> (ci: bool, ok: bool) {
	if e == nil || len(e.step_ci) == 0 {
		return false, true
	}
	first := e.step_ci[0]
	for b in e.step_ci[1:] {
		if b != first {
			return false, false
		}
	}
	return first, true
}

@(private, require_results)
plain_col_ref :: proc(e: ^Expr) -> (name: string, ci: bool, ok: bool) {
	if e == nil || e.kind != .Path || e.alias_ref >= 0 || e.whole_row || e.is_outer || e.table_idx > 0 || len(e.steps) != 1 {
		return "", false, false
	}
	nm, is_name := e.steps[0].(tape.Name)
	if !is_name {
		return "", false, false
	}
	return string(nm), len(e.step_ci) > 0 && e.step_ci[0], true
}

@(private, require_results)
col_agg_where_leaf_count :: proc(e: ^Expr, depth := 0) -> int {
	if e == nil || depth > 32 {
		return -1
	}
	if e.kind == .Binary && e.binary_op == .And {
		la := col_agg_where_leaf_count(e.a, depth + 1)
		lb := col_agg_where_leaf_count(e.b, depth + 1)
		if la < 0 || lb < 0 {
			return -1
		}
		return la + lb
	}
	if e.kind != .Binary {
		return -1
	}
	#partial switch e.binary_op {
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
	case:
		return -1
	}
	path_ok := proc(x: ^Expr) -> bool {
		if x == nil || x.kind != .Path || x.is_outer || x.table_idx > 0 || len(x.steps) != 1 {
			return false
		}
		_, is_name := x.steps[0].(tape.Name)
		return is_name
	}
	lit_ok := proc(x: ^Expr) -> bool {
		if x == nil || x.kind != .Literal || x.lit_num_raw != "" {
			return false
		}
		lt := query.type_of(x.literal)
		return lt == .Number || lt == .String || lt == .True || lt == .False
	}
	if (path_ok(e.a) && lit_ok(e.b)) || (path_ok(e.b) && lit_ok(e.a)) {
		return 1
	}
	return -1
}

@(private, require_results)
col_agg_expr_ok :: proc(e: ^Expr, group_cols: []tape.Batch_Col, n_aggs: int, allow_alias: bool, depth := 0) -> bool {
	if e == nil {
		return true
	}
	if depth > 64 {
		return false
	}
	#partial switch e.kind {
	case .Literal, .Param:
		return true
	case .Path:
		if e.alias_ref >= 0 {
			return allow_alias
		}
		name, ci, ok := plain_col_ref(e)
		if !ok {
			return false
		}
		for gc in group_cols {
			if gc.name == name || ((gc.ci || ci) && ascii_eq_fold(gc.name, name)) {
				return true
			}
		}
		return false
	case .Call:
		if e.over != nil {
			return false
		}
		if is_agg_func(e.func_kind) {
			return e.agg_idx >= 0 && e.agg_idx < n_aggs
		}
		for a in e.list {
			if !col_agg_expr_ok(a, group_cols, n_aggs, allow_alias, depth + 1) {
				return false
			}
		}
		return true
	case .Unary, .Is_Null, .Is_Bool, .Cast:
		return col_agg_expr_ok(e.a, group_cols, n_aggs, allow_alias, depth + 1)
	case .Binary, .Like:
		return col_agg_expr_ok(e.a, group_cols, n_aggs, allow_alias, depth + 1) &&
			col_agg_expr_ok(e.b, group_cols, n_aggs, allow_alias, depth + 1)
	case .Between:
		return col_agg_expr_ok(e.a, group_cols, n_aggs, allow_alias, depth + 1) &&
			col_agg_expr_ok(e.b, group_cols, n_aggs, allow_alias, depth + 1) &&
			col_agg_expr_ok(e.c, group_cols, n_aggs, allow_alias, depth + 1)
	case .In_List:
		if !col_agg_expr_ok(e.a, group_cols, n_aggs, allow_alias, depth + 1) {
			return false
		}
		for a in e.list {
			if !col_agg_expr_ok(a, group_cols, n_aggs, allow_alias, depth + 1) {
				return false
			}
		}
		return true
	case:
		return false
	}
}

// Marks `plan.hints.column_agg` when the statement is a single-table grouped
// query over plain top-level columns with supported aggregates, no joins,
// windows, CTEs, or set operations, and a WHERE clause fully covered by the
// collected column predicates (or absent). Anything else keeps the generic
// per-row path.
@(private, require_results)
extract_column_agg_hint :: proc(prog: ^Program, plan: ^query.Plan, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	s := prog.stmt
	if prog.exec_mode != .Pipeline || prog.uses_facts || stmt_is_deferred(prog) {
		return nil
	}
	if s.from.source != .Main || len(s.from.path) > 0 || len(s.joins) > 0 || len(s.ctes) > 0 ||
	   len(s.set_branches) > 0 || s.is_distinct || s.has_windows || len(s.named_windows) > 0 ||
	   len(s.windows) > 0 || s.has_expr_subquery {
		return nil
	}
	if !(s.has_aggregates || len(s.group_by) > 0) {
		return nil
	}
	group_cols := make([]tape.Batch_Col, len(s.group_by), out_alloc) or_return
	ok := false
	defer if !ok {
		delete(group_cols, out_alloc)
	}
	for ge, i in s.group_by {
		name, ci, gok := plain_col_ref(ge)
		if !gok {
			return nil
		}
		group_cols[i] = {name = name, ci = ci}
	}
	aggs := make([]query.Column_Agg_Spec, len(s.aggregates), out_alloc) or_return
	defer if !ok {
		delete(aggs, out_alloc)
	}
	for spec, i in s.aggregates {
		if spec.is_distinct || spec.filter != nil {
			return nil
		}
		kind: query.Column_Agg_Kind
		switch spec.kind {
		case .Count_Star: kind = .Count_Star
		case .Count:      kind = .Count
		case .Sum:        kind = .Sum
		case .Avg:        kind = .Avg
		case .Min:        kind = .Min
		case .Max:        kind = .Max
		case .Array_Agg, .String_Agg, .Median, .Stddev_Samp, .Stddev_Pop, .Var_Samp, .Var_Pop, .Quantile:
			return nil
		}
		if spec.kind == .Count_Star {
			if spec.arg != nil {
				return nil
			}
			aggs[i] = {kind = kind}
			continue
		}
		name, ci, aok := plain_col_ref(spec.arg)
		if !aok {
			return nil
		}
		aggs[i] = {kind = kind, column = name, ci = ci}
	}
	if s.where_expr != nil {
		n_leaves := col_agg_where_leaf_count(s.where_expr)
		if n_leaves <= 0 || n_leaves > 16 || n_leaves != len(plan.hints.column_preds) {
			return nil
		}
	}
	for item in s.items {
		if item.kind != .Expr || !col_agg_expr_ok(item.expr, group_cols, len(aggs), false) {
			return nil
		}
	}
	if !col_agg_expr_ok(s.having, group_cols, len(aggs), true) {
		return nil
	}
	for oi in s.order_by {
		if oi.ordinal == 0 && !col_agg_expr_ok(oi.expr, group_cols, len(aggs), true) {
			return nil
		}
	}
	ok = true
	plan.hints.column_agg = {active = true, group_cols = group_cols, aggs = aggs}
	return nil
}

@(private = "file")
sql_expr_uses_row_col :: proc "contextless" (e: ^Expr, depth := 0) -> bool {
	if e == nil || depth > 64 {
		return depth > 64
	}
	#partial switch e.kind {
	case .Literal, .Param:
		return false
	case .Path:
		return e.alias_ref < 0
	case .Call:
		if e.over != nil {
			return true
		}
		if is_agg_func(e.func_kind) {
			return sql_expr_uses_row_col(e.filter, depth + 1)
		}
		for a in e.list {
			if sql_expr_uses_row_col(a, depth + 1) { return true }
		}
		return false
	case .Unary, .Is_Null, .Is_Bool, .Cast:
		return sql_expr_uses_row_col(e.a, depth + 1)
	case .Binary, .Like:
		return sql_expr_uses_row_col(e.a, depth + 1) || sql_expr_uses_row_col(e.b, depth + 1)
	case .Between:
		return sql_expr_uses_row_col(e.a, depth + 1) || sql_expr_uses_row_col(e.b, depth + 1) || sql_expr_uses_row_col(e.c, depth + 1)
	case .In_List:
		if sql_expr_uses_row_col(e.a, depth + 1) { return true }
		for a in e.list {
			if sql_expr_uses_row_col(a, depth + 1) { return true }
		}
		return false
	case .Case:
		if sql_expr_uses_row_col(e.a, depth + 1) || sql_expr_uses_row_col(e.b, depth + 1) { return true }
		for w in e.whens {
			if sql_expr_uses_row_col(w.cond, depth + 1) || sql_expr_uses_row_col(w.then, depth + 1) { return true }
		}
		return false
	case:
		return true
	}
}

@(private = "file")
extract_sql_where_cond :: proc(
	prog: ^Program,
	where_expr: ^Expr,
	strict_cols: bool,
	scratch, out_alloc: runtime.Allocator,
) -> (cw: query.Conditional_Whole, ok: bool, err: runtime.Allocator_Error) {
	if where_expr == nil {
		return {}, false, nil
	}
	pds := Demand_Set{prog = prog, scratch = scratch, max_depth = DEFAULT_MAX_DEPTH}
	pds.main.paths.allocator = scratch
	pds.main_doc.paths.allocator = scratch
	pds.aux.allocator = scratch
	pds.embeds.allocator = scratch
	pds.extra_serial.allocator = scratch
	slots := make([]Source_Collector, 1, scratch) or_return
	slots[0].paths.allocator = scratch
	ptmap := Table_Need_Map{slots = slots}
	collect_expr_demands(&pds, &ptmap, where_expr, .Whole)
	if pds.err != nil {
		return {}, false, pds.err
	}
	// Keep parameterized predicates on `sql.run_*` so `ec.param_str_num_mask` is preserved for `--arg` warnings.
	if pds.has_param {
		return {}, false, nil
	}
	pdem := finalize_collector(&slots[0], out_alloc)
	if pdem.mode != .Partial {
		query.destroy_source_demand(&pdem)
		return {}, false, nil
	}
	cw = {active = true, pred_demand = pdem}
	if cmp, cmp_ok := extract_sql_simple_compare(where_expr, strict_cols, out_alloc); cmp_ok {
		if ops, oerr := make([]query.Cond_Op, 1, out_alloc); oerr == nil {
			ops[0] = {kind = .Compare, cmp = cmp}
			cw.pred_ops = ops
		} else {
			delete(cmp.path, out_alloc)
		}
	}
	return cw, true, nil
}

@(private = "file", require_results)
extract_sql_fold_hint :: proc(prog: ^Program, plan: ^query.Plan, scratch, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	s := prog.stmt
	if prog.exec_mode != .Pipeline || prog.uses_facts || stmt_is_deferred(prog) {
		return nil
	}
	if !s.has_from || s.from.source != .Main || len(s.from.path) > 0 || len(s.joins) > 0 || len(s.group_by) > 0 ||
	   s.having != nil || len(s.ctes) > 0 || len(s.set_branches) > 0 || s.has_windows ||
	   len(s.named_windows) > 0 || len(s.windows) > 0 || s.has_expr_subquery {
		return nil
	}
	if !s.has_aggregates || len(s.aggregates) == 0 {
		return nil
	}
	for spec in s.aggregates {
		if spec.kind != .Count_Star || spec.is_distinct || spec.arg != nil || spec.filter != nil {
			return nil
		}
	}
	for item in s.items {
		if item.kind != .Expr || sql_expr_uses_row_col(item.expr) {
			return nil
		}
	}
	for oi in s.order_by {
		if oi.ordinal == 0 && sql_expr_uses_row_col(oi.expr) {
			return nil
		}
	}
	if s.where_expr == nil {
		plan.hints.fold = {kind = .Count, source = .Records, has_tail = true}
		return nil
	}
	cw, cw_ok := extract_sql_where_cond(prog, s.where_expr, !prog.permissive, scratch, out_alloc) or_return
	if cw_ok {
		cw_ptr, ok := query.alloc_fold_pred(cw, out_alloc)
		if !ok {
			return .Out_Of_Memory
		}
		plan.hints.fold = {kind = .Count_If, source = .Records, pred = cw_ptr, has_tail = true}
	}
	return nil
}

@(private)
extract_record_hints :: proc(prog: ^Program, plan: ^query.Plan, scratch, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	s := prog.stmt
	strict_cols := !prog.permissive
	if !stmt_is_deferred(prog) && s.from.source == .Main && len(s.from.path) == 0 && len(s.joins) == 0 && s.where_expr != nil {
		preds := make([dynamic]query.Column_Pred, 0, 4, scratch)
		collect_sql_column_preds(s.where_expr, strict_cols, &preds)
		if len(preds) > 0 {
			cloned := slice.clone(preds[:], out_alloc) or_return
			plan.hints.column_preds = cloned
		}
	}
	extract_column_agg_hint(prog, plan, out_alloc) or_return
	extract_sql_fold_hint(prog, plan, scratch, out_alloc) or_return
	if prog.exec_mode != .Row_Stream || s.from.source != .Main || len(s.from.path) > 0 || len(s.joins) > 0 {
		return nil
	}

	// `Projection_Template` for `SELECT col1, nested.col2 AS alias FROM _` with no WHERE.
	// Skip when aliases collide so `object_put_unique` disambiguation (`_2`, `_3`) runs on the evaluator path.
	if s.where_expr == nil && len(s.items) > 0 && s.select_aliases_unique {
		all_static := true
		for item in s.items {
			if item.kind != .Expr || !is_static_path_expr(item.expr) {
				all_static = false
				break
			}
			if _, uok := step_ci_uniform(item.expr); !uok {
				all_static = false
				break
			}
		}
		if all_static {
			scratch_fields := make([]query.Projection_Field, len(s.items), scratch) or_return
			for item, i in s.items {
				ci, _ := step_ci_uniform(item.expr)
				scratch_fields[i] = {key = item.alias, path = item.expr.steps, ci = ci}
			}
			fields := query.clone_projection_fields(scratch_fields, out_alloc) or_return
			plan.hints.projection = {shape = .Object, omit_absent = false, strict_columns = strict_cols, fields = fields}
			return nil
		}
	}

	// `Conditional_Whole` for `SELECT * FROM _ WHERE <pred>`.
	if prog.is_select_star && s.where_expr != nil {
		cw, cw_ok := extract_sql_where_cond(prog, s.where_expr, strict_cols, scratch, out_alloc) or_return
		if cw_ok {
			plan.hints.conditional = cw
		}
	}
	return nil
}

@(private = "file")
extract_sql_simple_compare :: proc(e: ^Expr, strict_columns: bool, out_alloc: runtime.Allocator) -> (cmp: query.Simple_Compare, ok: bool) {
	if e == nil || e.kind != .Binary {
		return {}, false
	}
	op: query.Compare_Op
	#partial switch e.binary_op {
	case .Eq: op = .Eq
	case .Ne: op = .Ne
	case .Lt: op = .Lt
	case .Le: op = .Le
	case .Gt: op = .Gt
	case .Ge: op = .Ge
	case:
		return {}, false
	}
	path_e, lit_e: ^Expr
	if is_static_path_expr(e.a) && e.b != nil && e.b.kind == .Literal && e.b.lit_num_raw == "" {
		path_e, lit_e = e.a, e.b
	} else if is_static_path_expr(e.b) && e.a != nil && e.a.kind == .Literal && e.a.lit_num_raw == "" {
		path_e, lit_e = e.b, e.a
		op = query.flip_compare_op(op)
	} else {
		return {}, false
	}
	lt := query.type_of(lit_e.literal)
	if lt == .Null || lt == .Absent || lt == .Array || lt == .Object {
		return {}, false
	}
	ci0, uok := step_ci_uniform(path_e)
	if !uok {
		return {}, false
	}
	cloned, cerr := slice.clone(path_e.steps, out_alloc)
	if cerr != nil {
		return {}, false
	}
	return {path = cloned, op = op, sql_nulls = true, strict_columns = strict_columns, ci = ci0, literal = lit_e.literal}, true
}

@(private)
extract_doc_hints :: proc(prog: ^Program, ds: ^Demand_Set, doc_plan: ^query.Plan, scratch, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	if prog.exec_mode != .Row_Stream && prog.exec_mode != .Row_Stream_With_Aux {
		return nil
	}
	s := prog.stmt
	if s.from.source == .Embed {
		if ds.has_from_split && len(s.joins) == 0 && prog.exec_mode == .Row_Stream {
			pfx := slice.clone(ds.from_embed_sp.prefix, out_alloc) or_return
			doc_plan.hints.split = {
				kind        = .Stream,
				prefix      = pfx,
				each_demand = query.clone_source_demand(ds.from_embed_sp.each_demand, out_alloc),
				has_each    = true,
			}
		}
		return nil
	}
	if s.from.source != .Main {
		return nil
	}
	// `Per_Element_Split` over root array (or `FROM input.prefix` array) for single-document JSON/CBOR.
	prefix: []tape.Step
	if len(s.from.path) > 0 {
		prefix = slice.clone(s.from.path, out_alloc) or_return
	}
	each_d: query.Source_Demand
	if len(s.slot_demands) > 0 {
		each_d = query.clone_source_demand(s.slot_demands[0], out_alloc)
	}
	_ = scratch
	doc_plan.hints.split = {
		kind        = .Stream,
		prefix      = prefix,
		each_demand = each_d,
		has_each    = true,
	}
	return nil
}

// Extracts deduplicated static main-source column/path accesses from `prog` for `stury check --filter`,
// including paths across `FROM ~jq(...)` / `FROM ~jsonpath(...)`, scalar `~<lang>('...', col)`, and `UNNEST(o.items)`.
// Caller frees the returned slice with `query.destroy_demand_paths(paths, allocator)`.
@(require_results)
static_paths :: proc(prog: ^Program, allocator := context.allocator, include_single_aux := true) -> (paths: []query.Demand_Path, err: runtime.Allocator_Error) {
	if prog == nil || prog.stmt == nil {
		return nil, nil
	}
	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena, allocator, allocator, block_size = 4096, out_band_size = 1024)
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)

	raw := make([dynamic]query.Demand_Path, 0, 16, scratch) or_return
	collect_static_stmt(prog, &raw, prog.stmt, include_single_aux, scratch, 0) or_return
	if len(raw) == 0 {
		return nil, nil
	}

	return query.dedupe_clone_demand_paths(raw[:], scratch, allocator)
}

@(private = "file")
stmt_has_only_derived_joins :: proc "contextless" (stmt: ^Select_Stmt) -> bool {
	for j in stmt.joins {
		if j.table.source != .Unnest && !(j.table.source == .Embed && j.table.embed_src_table >= 0) {
			return false
		}
	}
	return true
}

@(private = "file")
collect_static_stmt :: proc(prog: ^Program, out: ^[dynamic]query.Demand_Path, stmt: ^Select_Stmt, include_single_aux: bool, scratch: runtime.Allocator, depth: int) -> runtime.Allocator_Error {
	if stmt == nil || depth > DEFAULT_MAX_DEPTH {
		return nil
	}
	for cte in stmt.ctes {
		collect_static_stmt(prog, out, cte.query, include_single_aux, scratch, depth + 1) or_return
	}

	has_t0_prefix := false
	t0_prefix: []tape.Step
	t0_wrap_col := ""
	single_aux_from := include_single_aux && !prog.reads_main && stmt_has_only_derived_joins(stmt)
	if stmt.from.source == .Main {
		has_t0_prefix = true
		t0_prefix = stmt.from.path
	} else if stmt.from.source == .Aux && single_aux_from {
		has_t0_prefix = true
		t0_prefix = stmt.from.path
	} else if stmt.from.source == .Embed &&
		(table_embed_uses_main(stmt.from) || (single_aux_from && stmt.from.embed_src != nil && stmt.from.embed_src.source == .Aux)) &&
		stmt.from.embed_idx >= 0 && stmt.from.embed_idx < len(prog.embeds) {
		ep := &prog.embeds[stmt.from.embed_idx]
		base_pfx := stmt.from.embed_src.path if stmt.from.embed_src != nil else nil
		if len(stmt.from.col_aliases) == 1 {
			t0_wrap_col = stmt.from.col_aliases[0]
		}
		if ep.provider.static_paths != nil {
			ep_paths := ep.provider.static_paths(ep.handle, scratch) or_return
			for ep_p in ep_paths {
				if len(ep_p.steps) == 0 { continue }
				comb := make([]tape.Step, len(base_pfx) + len(ep_p.steps), scratch) or_return
				copy(comb[:len(base_pfx)], base_pfx)
				copy(comb[len(base_pfx):], ep_p.steps)
				append(out, query.Demand_Path{steps = comb, grain = .Whole}) or_return
			}
		}
		if ep.provider.output_prefix != nil {
			opfx, ok := ep.provider.output_prefix(ep.handle, scratch) or_return
			if ok {
				comb := make([]tape.Step, len(base_pfx) + len(opfx), scratch) or_return
				copy(comb[:len(base_pfx)], base_pfx)
				copy(comb[len(base_pfx):], opfx)
				t0_prefix = comb
				has_t0_prefix = true
			}
		}
	} else if stmt.from.source == .Subquery {
		collect_static_stmt(prog, out, stmt.from.subquery, include_single_aux, scratch, depth + 1) or_return
	} else if stmt.from.source == .Unnest {
		collect_static_expr(prog, out, stmt, stmt.from.unnest_expr, true, nil, "", include_single_aux, scratch, depth + 1) or_return
	} else if stmt.from.source == .Pivot && stmt.from.pivot != nil {
		if stmt.from.pivot.input != nil && stmt.from.pivot.input.source == .Subquery {
			collect_static_stmt(prog, out, stmt.from.pivot.input.subquery, include_single_aux, scratch, depth + 1) or_return
		} else if stmt.from.pivot.input != nil && (stmt.from.pivot.input.source == .Main || (stmt.from.pivot.input.source == .Aux && single_aux_from)) {
			has_t0_prefix = true
			t0_prefix = stmt.from.pivot.input.path
			collect_static_expr(prog, out, stmt, stmt.from.pivot.on_expr, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
			for pa in stmt.from.pivot.aggs {
				collect_static_expr(prog, out, stmt, pa.expr, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
			}
			for ge in stmt.from.pivot.group_by {
				collect_static_expr(prog, out, stmt, ge, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
			}
		}
	} else if stmt.from.source == .Unpivot && stmt.from.unpivot != nil && stmt.from.unpivot.input != nil {
		if stmt.from.unpivot.input.source == .Subquery {
			collect_static_stmt(prog, out, stmt.from.unpivot.input.subquery, include_single_aux, scratch, depth + 1) or_return
		} else if stmt.from.unpivot.input.source == .Main || (stmt.from.unpivot.input.source == .Aux && single_aux_from) {
			has_t0_prefix = true
			t0_prefix = stmt.from.unpivot.input.path
		}
	} else if (stmt.from.source == .Describe || stmt.from.source == .Summarize) && stmt.from.meta_src != nil {
		if stmt.from.meta_src.source == .Subquery {
			collect_static_stmt(prog, out, stmt.from.meta_src.subquery, include_single_aux, scratch, depth + 1) or_return
		} else if stmt.from.meta_src.source == .Main || (stmt.from.meta_src.source == .Aux && single_aux_from) {
			has_t0_prefix = true
			t0_prefix = stmt.from.meta_src.path
		}
	}

	for j in stmt.joins {
		if j.table.source == .Unnest {
			collect_static_expr(prog, out, stmt, j.table.unnest_expr, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		} else if j.table.source == .Subquery {
			collect_static_stmt(prog, out, j.table.subquery, include_single_aux, scratch, depth + 1) or_return
		}
		collect_static_expr(prog, out, stmt, j.on, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
	}
	for item in stmt.items {
		if item.kind == .Expr {
			collect_static_expr(prog, out, stmt, item.expr, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		}
	}
	collect_static_expr(prog, out, stmt, stmt.where_expr, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
	for ge in stmt.group_by {
		collect_static_expr(prog, out, stmt, ge, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
	}
	collect_static_expr(prog, out, stmt, stmt.having, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
	for oi in stmt.order_by {
		if oi.ordinal == 0 {
			collect_static_expr(prog, out, stmt, oi.expr, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		}
	}
	for br in stmt.set_branches {
		collect_static_stmt(prog, out, br.stmt, include_single_aux, scratch, depth + 1) or_return
	}
	return nil
}

@(private = "file")
strip_wrap_col :: proc "contextless" (steps: []tape.Step, wrap_col: string) -> []tape.Step {
	if wrap_col == "" || len(steps) == 0 {
		return steps
	}
	if nm, is_nm := steps[0].(tape.Name); is_nm && ascii_eq_fold(string(nm), wrap_col) {
		return steps[1:]
	}
	return steps
}

@(private = "file")
collect_static_expr :: proc(
	prog: ^Program,
	out: ^[dynamic]query.Demand_Path,
	stmt: ^Select_Stmt,
	e: ^Expr,
	has_t0_prefix: bool,
	t0_prefix: []tape.Step,
	t0_wrap_col: string,
	include_single_aux: bool,
	scratch: runtime.Allocator,
	depth: int,
) -> runtime.Allocator_Error {
	if e == nil || len(out^) >= MAX_PLAN_RAW_PATHS || depth > DEFAULT_MAX_DEPTH {
		return nil
	}
	#partial switch e.kind {
	case .Literal, .Param:
	case .Path:
		if e.alias_ref >= 0 || len(e.steps) == 0 || e.whole_row || e.is_outer {
			return nil
		}
		if e.table_idx == 0 && has_t0_prefix {
			eff := strip_wrap_col(e.steps, t0_wrap_col)
			if len(eff) == 0 {
				return nil
			}
			steps := make([]tape.Step, len(t0_prefix) + len(eff), scratch) or_return
			copy(steps[:len(t0_prefix)], t0_prefix)
			copy(steps[len(t0_prefix):], eff)
			append(out, query.Demand_Path{steps = steps, grain = .Whole}) or_return
		}
	case .Unary, .Is_Null, .Is_Bool, .Cast:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
	case .Binary, .Like:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		collect_static_expr(prog, out, stmt, e.b, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
	case .Between:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		collect_static_expr(prog, out, stmt, e.b, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		collect_static_expr(prog, out, stmt, e.c, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
	case .In_List:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		for item in e.list {
			collect_static_expr(prog, out, stmt, item, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		}
	case .Case:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		for w in e.whens {
			collect_static_expr(prog, out, stmt, w.cond, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
			collect_static_expr(prog, out, stmt, w.then, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		}
		collect_static_expr(prog, out, stmt, e.b, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
	case .Call:
		for arg in e.list {
			collect_static_expr(prog, out, stmt, arg, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		}
		if e.filter != nil {
			collect_static_expr(prog, out, stmt, e.filter, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		}
		if e.over != nil {
			for pe in e.over.partition_by {
				collect_static_expr(prog, out, stmt, pe, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
			}
			for oi in e.over.order_by {
				collect_static_expr(prog, out, stmt, oi.expr, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
			}
			collect_static_expr(prog, out, stmt, e.over.frame_start.expr, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
			collect_static_expr(prog, out, stmt, e.over.frame_end.expr, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		}
	case .Subquery, .Exists_Subquery:
		collect_static_stmt(prog, out, e.subquery, include_single_aux, scratch, depth + 1) or_return
	case .In_Subquery:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
		collect_static_stmt(prog, out, e.subquery, include_single_aux, scratch, depth + 1) or_return
	case .Embed, .Array_Embed, .Exists_Embed:
		if e.embed_idx >= 0 && e.embed_idx < len(prog.embeds) {
			ep := &prog.embeds[e.embed_idx]
			if ep.provider.static_paths != nil && has_t0_prefix {
				base: []tape.Step
				ok_base := false
				if e.a == nil {
					base = t0_prefix
					ok_base = true
				} else if e.a.kind == .Path && e.a.alias_ref < 0 && !e.a.is_outer && e.a.table_idx == 0 {
					if e.a.whole_row {
						base = t0_prefix
						ok_base = true
					} else if is_static_path_expr(e.a) {
						eff := strip_wrap_col(e.a.steps, t0_wrap_col)
						comb := make([]tape.Step, len(t0_prefix) + len(eff), scratch) or_return
						copy(comb[:len(t0_prefix)], t0_prefix)
						copy(comb[len(t0_prefix):], eff)
						base = comb
						ok_base = true
					}
				}
				if ok_base {
					ep_paths := ep.provider.static_paths(ep.handle, scratch) or_return
					for ep_p in ep_paths {
						if len(ep_p.steps) == 0 { continue }
						comb := make([]tape.Step, len(base) + len(ep_p.steps), scratch) or_return
						copy(comb[:len(base)], base)
						copy(comb[len(base):], ep_p.steps)
						append(out, query.Demand_Path{steps = comb, grain = .Whole}) or_return
					}
					return nil
				}
			}
		}
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, include_single_aux, scratch, depth + 1) or_return
	}
	return nil
}

@(private = "file")
is_sql_num_literal :: proc "contextless" (e: ^Expr) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Literal {
		return query.type_of(e.literal) == .Number || e.lit_num_raw != ""
	}
	if e.kind == .Unary && (e.unary_op == .Neg || e.unary_op == .Pos) {
		return is_sql_num_literal(e.a)
	}
	return false
}

@(private = "file")
is_sql_input_field :: proc "contextless" (stmt: ^Select_Stmt, e: ^Expr) -> bool {
	if e == nil || e.kind != .Path || e.alias_ref >= 0 || e.whole_row || e.is_outer || len(e.steps) == 0 {
		return false
	}
	if e.table_idx >= 0 && e.table_idx < stmt.table_count {
		src := stmt_table_at(stmt, e.table_idx).source
		return src == .Main || src == .Aux
	}
	if e.table_idx < 0 {
		for i in 0 ..< stmt.table_count {
			src := stmt_table_at(stmt, i).source
			if src == .Main || src == .Aux {
				return true
			}
		}
	}
	return false
}

// True when `prog` compares a primary-input column against a numeric literal without `CAST`.
// Used by the CLI to emit a TTY hint recommending `--infer` on CSV/TSV inputs.
program_has_field_num_cmp :: proc(prog: ^Program) -> bool {
	if prog == nil || prog.stmt == nil {
		return false
	}
	Walk_Ctx :: struct {
		walker: ^Stmt_Walker,
		stmt:   ^Select_Stmt,
		depth:  int,
	}
	on_expr :: proc(e: ^Expr, stmt: ^Select_Stmt, depth: int, ctx: rawptr) -> bool {
		if e == nil {
			return false
		}
		w := (^Stmt_Walker)(ctx)
		ec := Walk_Ctx{walker = w, stmt = stmt, depth = depth}
		expr_pred :: proc(node: ^Expr, raw: rawptr) -> (hit, stop_children: bool) {
			c := (^Walk_Ctx)(raw)
			s := c.stmt
			if node.kind == .Binary && node.binary_op >= .Eq && node.binary_op <= .Ge {
				if (is_sql_input_field(s, node.a) && is_sql_num_literal(node.b)) || (is_sql_input_field(s, node.b) && is_sql_num_literal(node.a)) {
					return true, true
				}
			}
			if node.kind == .Between && is_sql_input_field(s, node.a) && (is_sql_num_literal(node.b) || is_sql_num_literal(node.c)) {
				return true, true
			}
			if node.kind == .In_List && is_sql_input_field(s, node.a) {
				for item in node.list {
					if is_sql_num_literal(item) {
						return true, true
					}
				}
			}
			if node.subquery != nil && stmt_walk(c.walker, node.subquery, include_branches = true, depth = c.depth + 1) {
				return true, true
			}
			return false, false
		}
		return expr_any(e, expr_pred, &ec, 64, depth = depth)
	}
	w := Stmt_Walker{max_depth = 32, on_expr = on_expr}
	w.ctx = &w
	return stmt_walk(&w, prog.stmt, include_branches = true)
}
