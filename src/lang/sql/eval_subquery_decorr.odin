package sql

import "base:runtime"
import "stury:lib/query"

// Uncorrelated subquery hoisting/caching and equi-correlated subquery decorrelation.

@(private)
MAX_DECORR_KEYS :: 8

@(private)
Subquery_Cache_Kind :: enum u8 {
	Correlated_Fallback,
	Uncorr_Exists,
	Uncorr_Scalar,
	Uncorr_In,
	Decorr_Exists,
	Decorr_Scalar,
	Decorr_In,
	Decorr_Agg,
}

@(private)
In_Set :: struct {
	idx:           query.Hash_Index,
	saw_any:       bool,
	saw_null:      bool,
	first_str_ord: int,
	first_num_ord: int,
}

@(private)
Decorr_Key :: struct {
	inner_expr: ^Expr,
	outer_expr: ^Expr,
}

@(private)
Subquery_Cache_Entry :: struct {
	stmt:              ^Select_Stmt,
	expr_kind:         Expr_Kind,
	kind:              Subquery_Cache_Kind,
	exists_hit:        bool,
	scalar_too_many:   bool,
	inner_saw_str_num: bool,
	has_nonempty_idx:  bool,
	scalar_val:        query.Value,
	empty_val:         query.Value,
	in_set:            In_Set,
	idx:               query.Hash_Index,
	nonempty_idx:      query.Hash_Index,
	n_keys:            int,
	outer_exprs:       [MAX_DECORR_KEYS]^Expr,
	first_str_ord:     [MAX_DECORR_KEYS]int,
	first_num_ord:     [MAX_DECORR_KEYS]int,
	big_groups:        map[rawptr]In_Set,
}

@(private)
Subquery_Cache :: struct {
	by_stmt: map[^Select_Stmt]^Subquery_Cache_Entry,
}

// ---- In_Set & cache lifecycle

@(private = "file")
in_set_init :: proc(s: ^In_Set, h: ^query.Heap) {
	s^ = {first_str_ord = -1, first_num_ord = -1}
	query.hash_index_init(&s.idx, h)
}

@(private = "file")
in_set_destroy :: proc(s: ^In_Set) {
	query.hash_index_destroy(&s.idx)
}

@(private = "file")
in_set_add :: proc(s: ^In_Set, v: query.Value, ord: int) -> bool {
	s.saw_any = true
	if is_sql_null(v) { s.saw_null = true; return true }
	t := query.type_of(v)
	if t == .String && s.first_str_ord < 0 { s.first_str_ord = ord }
	else if t == .Number && s.first_num_ord < 0 { s.first_num_ord = ord }
	if !(t == .Number && query.is_nan_value(v)) {
		return query.hash_index_add(&s.idx, v, query.int_value(i64(ord))) == .Ok
	}
	return true
}

@(private = "file")
key_ord_hit :: proc "contextless" (v: query.Value, str_ord, num_ord, limit: int) -> bool {
	t := query.type_of(v)
	return (t == .String && num_ord >= 0 && (limit < 0 || num_ord < limit)) ||
	       (t == .Number && str_ord >= 0 && (limit < 0 || str_ord < limit))
}

@(private = "file")
in_set_probe :: proc(ec: ^Eval_Ctx, s: ^In_Set, lv: query.Value, lv_null, negated: bool) -> (query.Value, bool) {
	if !s.saw_any { return query.bool_value(negated), true }
	if lv_null { return query.NULL, true }
	if query.type_of(lv) == .Number && query.is_nan_value(lv) {
		if s.first_str_ord >= 0 { ec.saw_str_num_cmp = true }
		return query.NULL if s.saw_null else query.bool_value(negated), true
	}
	matches, lst := query.hash_index_lookup(&s.idx, lv)
	if lst != .Ok { return ec_fail_heap(ec) }
	if len(matches) > 0 {
		if key_ord_hit(lv, s.first_str_ord, s.first_num_ord, int(matches[0].i)) { ec.saw_str_num_cmp = true }
		return query.bool_value(!negated), true
	}
	if key_ord_hit(lv, s.first_str_ord, s.first_num_ord, -1) { ec.saw_str_num_cmp = true }
	return query.NULL if s.saw_null else query.bool_value(negated), true
}

@(private = "file")
destroy_cache_entry :: proc(h: ^query.Heap, e: ^Subquery_Cache_Entry) {
	if e == nil { return }
	query.release(h, e.scalar_val)
	query.release(h, e.empty_val)
	in_set_destroy(&e.in_set)
	query.hash_index_destroy(&e.idx)
	if e.has_nonempty_idx { query.hash_index_destroy(&e.nonempty_idx) }
	for _, &bg in e.big_groups { in_set_destroy(&bg) }
	delete(e.big_groups)
	e^ = {}
}

@(private)
destroy_subquery_cache :: proc(h: ^query.Heap, cache: ^Subquery_Cache) {
	if cache == nil || h == nil { return }
	alloc := query.heap_allocator(h)
	for _, entry in cache.by_stmt {
		destroy_cache_entry(h, entry)
		free(entry, alloc)
	}
	delete(cache.by_stmt)
	free(cache, alloc)
}

@(private = "file")
entry_begin :: proc(run: ^Run, e: ^Expr) -> (entry: ^Subquery_Cache_Entry, ok: bool) {
	alloc := query.heap_allocator(run.h)
	ep, eerr := new(Subquery_Cache_Entry, alloc)
	if eerr != nil { _, _ = ec_fail(&run.ec, .Exceeded, "memory budget exceeded"); return nil, false }
	ep.stmt, ep.expr_kind = e.subquery, e.kind
	ep.scalar_val, ep.empty_val = query.NULL, query.NULL
	for i in 0 ..< MAX_DECORR_KEYS { ep.first_str_ord[i], ep.first_num_ord[i] = -1, -1 }
	ep.big_groups.allocator = alloc
	return ep, true
}

@(private = "file")
cache_store_entry :: proc(run: ^Run, entry: ^Subquery_Cache_Entry) -> bool {
	h := run.h
	alloc := query.heap_allocator(h)
	if run.subquery_cache == nil {
		c, cerr := new(Subquery_Cache, alloc)
		if cerr != nil { return false }
		m, merr := make(map[^Select_Stmt]^Subquery_Cache_Entry, 8, alloc)
		if merr != nil { free(c, alloc); return false }
		c.by_stmt = m
		run.subquery_cache = c
	}
	if prev, exists := run.subquery_cache.by_stmt[entry.stmt]; exists {
		destroy_cache_entry(h, prev)
		free(prev, alloc)
	}
	run.subquery_cache.by_stmt[entry.stmt] = entry
	return true
}

@(private = "file")
cache_store_fallback :: proc(run: ^Run, stmt: ^Select_Stmt, ekind: Expr_Kind) {
	if run.rec_cte_depth > 0 { return }
	alloc := query.heap_allocator(run.h)
	if entry, err := new(Subquery_Cache_Entry, alloc); err == nil {
		entry^ = {stmt = stmt, expr_kind = ekind, kind = .Correlated_Fallback}
		if !cache_store_entry(run, entry) { free(entry, alloc) }
	}
}

@(private = "file")
finish_speculative_build :: proc(ec: ^Eval_Ctx, end: Run_End, prev_saw: bool) -> (fell_back, ok: bool) {
	if end == .Done { return false, true }
	if end == .Failed && !ec.h.tainted {
		eval_ctx_destroy_err(ec)
		ec.end = .Done
		if ec.run != nil { ec.run.err_msg = "" }
		query.clear_error(ec.h)
		ec.saw_str_num_cmp = prev_saw
		return true, false
	}
	_, _ = propagate_subquery_end(ec, ec.run, end)
	return false, false
}

// ---- Scope inspection & top-level CTE visibility

// Returns the prefix length of `saved_ctes` guaranteed to match `prog.stmt.ctes`
// (zero inside recursive CTEs so local CTEs in subqueries never alias top-level slots).
@(private)
sub_top_cte_count :: proc "contextless" (run: ^Run, s: ^Select_Stmt, incoming_cte_n: int) -> int {
	if run.rec_cte_depth > 0 || run.prog == nil || run.prog.stmt == nil { return 0 }
	if s == run.prog.stmt { return len(s.ctes) }
	for cte, ci in run.prog.stmt.ctes {
		if cte.query == s { return 0 if cte.is_recursive else ci }
	}
	return min(run.top_cte_n, incoming_cte_n)
}

@(private = "file")
Scope_Info :: struct {
	has_outer, has_local, has_unqualified, has_lateral, has_unnest, has_embed, has_subquery_or_agg, has_bad_cte: bool,
}

@(private = "file")
Scope_Ctx :: struct {
	info:            ^Scope_Info,
	top_ctes:        []Cte,
	outer_cte_limit: int,
	top_cte_n:       int,
	rec_depth:       int,
	depth:           int,
	max_depth:       int,
}

@(private = "file")
make_scope_ctx :: proc "contextless" (run: ^Run, outer_cte_limit: int, info: ^Scope_Info) -> Scope_Ctx {
	top_ctes := run.prog.stmt.ctes if (run.prog != nil && run.prog.stmt != nil) else nil
	return {info = info, top_ctes = top_ctes, outer_cte_limit = outer_cte_limit, top_cte_n = min(run.top_cte_n, len(top_ctes)), rec_depth = run.rec_cte_depth, max_depth = run.ec.max_depth}
}

@(private = "file")
inspect_expr_scope :: proc(c: ^Scope_Ctx, e: ^Expr, depth: int) -> bool {
	if e == nil { return true }
	c.depth = depth
	pred :: proc(node: ^Expr, raw: rawptr) -> (abort, stop: bool) {
		c := (^Scope_Ctx)(raw)
		#partial switch node.kind {
		case .Path:
			if node.is_outer { c.info.has_outer = true }
			else if node.alias_ref < 0 {
				c.info.has_local = true
				if node.table_idx < 0 { c.info.has_unqualified = true }
			}
		case .Call:
			if node.over != nil || is_agg_func(node.func_kind) { c.info.has_subquery_or_agg = true }
		case .Embed, .Array_Embed, .Exists_Embed:
			c.info.has_embed = true; c.info.has_subquery_or_agg = true
		case .Subquery, .Exists_Subquery, .In_Subquery:
			c.info.has_subquery_or_agg = true
			if !inspect_stmt_scope(c, node.subquery, c.depth + 1) { return true, true }
		}
		return false, false
	}
	return !expr_any(e, pred, c, c.max_depth, on_depth = true, depth = depth)
}

@(private = "file")
inspect_table_scope :: proc(c: ^Scope_Ctx, tbl: ^Table_Ref, depth: int) -> bool {
	if tbl == nil { return true }
	if depth > c.max_depth { return false }
	if tbl.is_lateral { c.info.has_lateral = true }
	switch tbl.source {
	case .Main, .Aux:
		return true
	case .Cte:
		if tbl.cte_idx < c.outer_cte_limit &&
		   (c.rec_depth > 0 || tbl.cte_idx < 0 || tbl.cte_idx >= c.top_cte_n || c.top_ctes[tbl.cte_idx].is_recursive) {
			c.info.has_bad_cte = true
		}
		return true
	case .Subquery:
		return inspect_stmt_scope(c, tbl.subquery, depth + 1)
	case .Unnest:
		c.info.has_unnest = true
		return inspect_expr_scope(c, tbl.unnest_expr, depth + 1)
	case .Embed:
		c.info.has_embed = true
		return inspect_table_scope(c, tbl.embed_src, depth + 1)
	case .Pivot:
		if tbl.pivot == nil { return true }
		if !inspect_table_scope(c, tbl.pivot.input, depth + 1) || !inspect_expr_scope(c, tbl.pivot.on_expr, depth + 1) { return false }
		for ii in tbl.pivot.in_items { if !inspect_expr_scope(c, ii.expr, depth + 1) { return false } }
		for pa in tbl.pivot.aggs { if !inspect_expr_scope(c, pa.expr, depth + 1) { return false } }
		for ge in tbl.pivot.group_by { if !inspect_expr_scope(c, ge, depth + 1) { return false } }
		return true
	case .Unpivot:
		return tbl.unpivot == nil || inspect_table_scope(c, tbl.unpivot.input, depth + 1)
	case .Describe, .Summarize:
		return inspect_table_scope(c, tbl.meta_src, depth + 1)
	}
	return false
}

@(private = "file")
inspect_stmt_scope :: proc(c: ^Scope_Ctx, s: ^Select_Stmt, depth: int, skip_where := false) -> bool {
	if s == nil { return true }
	if depth > c.max_depth { return false }
	for cte in s.ctes { if !inspect_stmt_scope(c, cte.query, depth + 1) { return false } }
	if !inspect_table_scope(c, &s.from, depth) { return false }
	for &j in s.joins { if !inspect_table_scope(c, &j.table, depth) || !inspect_expr_scope(c, j.on, depth + 1) { return false } }
	for item in s.items { if item.kind == .Expr && !inspect_expr_scope(c, item.expr, depth + 1) { return false } }
	if !skip_where && !inspect_expr_scope(c, s.where_expr, depth + 1) { return false }
	for ge in s.group_by { if !inspect_expr_scope(c, ge, depth + 1) { return false } }
	if !inspect_expr_scope(c, s.having, depth + 1) { return false }
	for oi in s.order_by { if oi.ordinal == 0 && !inspect_expr_scope(c, oi.expr, depth + 1) { return false } }
	for &nw in s.named_windows {
		for pe in nw.spec.partition_by { if !inspect_expr_scope(c, pe, depth + 1) { return false } }
		for oi in nw.spec.order_by { if !inspect_expr_scope(c, oi.expr, depth + 1) { return false } }
		if !inspect_expr_scope(c, nw.spec.frame_start.expr, depth + 1) || !inspect_expr_scope(c, nw.spec.frame_end.expr, depth + 1) { return false }
	}
	for br in s.set_branches { if !inspect_stmt_scope(c, br.stmt, depth + 1) { return false } }
	return true
}

@(private = "file")
can_cache_uncorrelated :: proc(s: ^Select_Stmt, run: ^Run, outer_cte_limit: int, has_outer_rows: bool) -> bool {
	info: Scope_Info
	ctx := make_scope_ctx(run, outer_cte_limit, &info)
	if !inspect_stmt_scope(&ctx, s, 0) || info.has_outer || info.has_lateral || info.has_embed || info.has_bad_cte { return false }
	// Disallow unqualified inner columns when outer rows exist: NULL/Absent inner rows hide outer-scope fallback.
	return !(has_outer_rows && (info.has_unnest || info.has_unqualified))
}

// ---- Uncorrelated build & probe

@(private = "file")
build_uncorrelated_entry :: proc(ec: ^Eval_Ctx, e: ^Expr, saved_ctes: []Cte_Table) -> (entry: ^Subquery_Cache_Entry, ok: bool) {
	run := ec.run
	h := ec.h
	ep := entry_begin(run, e) or_return
	keep := false
	defer if !keep { destroy_cache_entry(h, ep); free(ep, query.heap_allocator(h)) }

	prev_saw := ec.saw_str_num_cmp
	ec.saw_str_num_cmp = false
	defer if prev_saw { ec.saw_str_num_cmp = true }

	cend: Run_End
	emsg := ""
	herr := false
	#partial switch e.kind {
	case .Exists_Subquery:
		ep.kind = .Uncorr_Exists
		ep.exists_hit, cend = collect_exists_subquery(run, e.subquery, saved_ctes, nil)
	case .Subquery:
		ep.kind = .Uncorr_Scalar
		ep.scalar_val, ep.scalar_too_many, emsg, herr, cend = collect_scalar_subquery(run, e.subquery, saved_ctes, nil)
	case .In_Subquery:
		ep.kind = .Uncorr_In
		in_set_init(&ep.in_set, h)
		In_Sink :: struct { h: ^query.Heap, set: ^In_Set, ord: int, herr: bool, emsg: string }
		sink := In_Sink{h = h, set = &ep.in_set}
		cb :: proc(d: rawptr, v: query.Value) -> bool {
			s := (^In_Sink)(d)
			defer query.release(s.h, v)
			rv, rok, msg, he := extract_single_col(s.h, v, is_in = true)
			if !rok { s.emsg = msg; s.herr = he; return false }
			defer query.release(s.h, rv)
			ord := s.ord; s.ord += 1
			if !in_set_add(s.set, rv, ord) { s.herr = true; return false }
			return true
		}
		cend = exec_materialized_stmt(run, e.subquery, saved_ctes, nil, cb, &sink)
		emsg, herr = sink.emsg, sink.herr
		if emsg == "" && !herr && (cend == .Done || cend == .Stopped) && query.hash_index_seal(&ep.in_set.idx) != .Ok { herr = true }
	}

	if emsg != "" { _, _ = ec_fail(ec, .Failed, emsg); return nil, false }
	if herr { _, _ = ec_fail_heap(ec); return nil, false }
	if !ep.scalar_too_many && cend != .Done && cend != .Stopped { _, _ = propagate_subquery_end(ec, run, cend); return nil, false }

	ep.inner_saw_str_num = ec.saw_str_num_cmp
	if !cache_store_entry(run, ep) { _, _ = ec_fail(ec, .Exceeded, "memory budget exceeded"); return nil, false }
	keep = true
	return ep, true
}

@(private = "file")
probe_uncorrelated_entry :: proc(ec: ^Eval_Ctx, e: ^Expr, entry: ^Subquery_Cache_Entry, lv: query.Value, lv_null: bool) -> (query.Value, bool) {
	if !tick_step(ec) { return query.ABSENT, false }
	if entry.inner_saw_str_num { ec.saw_str_num_cmp = true }
	#partial switch entry.kind {
	case .Uncorr_Exists: return query.bool_value(entry.exists_hit), true
	case .Uncorr_Scalar:
		if entry.scalar_too_many { return ec_fail(ec, .Failed, "scalar subquery returned more than one row") }
		return query.retain(entry.scalar_val), true
	case .Uncorr_In:
		return in_set_probe(ec, &entry.in_set, lv, lv_null, e.negated)
	}
	return query.NULL, true
}

// ---- Equi-correlated decorrelation planning

@(private = "file")
Decorr_Plan :: struct {
	corr_keys:      []Decorr_Key,
	residual_where: ^Expr,
	tmp_exprs:      [dynamic]^Expr,
	is_agg:         bool,
}

@(private = "file")
destroy_decorr_plan :: proc(alloc: runtime.Allocator, p: ^Decorr_Plan) {
	delete(p.corr_keys, alloc)
	for te in p.tmp_exprs { free(te, alloc) }
	delete(p.tmp_exprs)
	p^ = {}
}

@(private = "file")
scope_disallows_decorr :: proc "contextless" (info: Scope_Info) -> bool {
	return info.has_outer || info.has_lateral || info.has_unnest || info.has_embed || info.has_bad_cte || info.has_unqualified
}

@(private = "file")
expr_scope :: proc(run: ^Run, outer_cte_limit: int, e: ^Expr) -> (info: Scope_Info, ok: bool) {
	ctx := make_scope_ctx(run, outer_cte_limit, &info)
	ok = inspect_expr_scope(&ctx, e, 0)
	return
}

@(private = "file")
extract_decorr_plan :: proc(s: ^Select_Stmt, ekind: Expr_Kind, run: ^Run, outer_cte_limit: int, plan: ^Decorr_Plan) -> bool {
	if s == nil || !s.has_from || len(s.set_branches) > 0 || s.has_limit || s.has_offset { return false }
	if s.has_windows || len(s.windows) > 0 || len(s.named_windows) > 0 || len(s.group_by) > 0 || s.where_expr == nil { return false }
	is_agg := s.has_aggregates || len(s.aggregates) > 0 || s.having != nil
	if (ekind == .Exists_Subquery || ekind == .In_Subquery) && is_agg { return false }
	if (ekind == .In_Subquery || ekind == .Subquery) && (len(s.items) != 1 || s.items[0].kind != .Expr || s.items[0].expr == nil) { return false }
	if s.from.is_lateral || s.from.source == .Unnest || s.from.source == .Embed { return false }
	for &j in s.joins { if j.table.is_lateral || j.table.source == .Unnest || j.table.source == .Embed { return false } }

	non_where: Scope_Info
	ctx := make_scope_ctx(run, outer_cte_limit, &non_where)
	if !inspect_stmt_scope(&ctx, s, 0, skip_where = true) || scope_disallows_decorr(non_where) { return false }
	if is_agg && len(s.ctes) > 0 {
		ai1, ok1 := expr_scope(run, outer_cte_limit, s.items[0].expr)
		ai2, ok2 := expr_scope(run, outer_cte_limit, s.having)
		if !ok1 || !ok2 || ai1.has_subquery_or_agg || ai2.has_subquery_or_agg { return false }
	}
	if s.pre_where != nil {
		if pi, ok := expr_scope(run, outer_cte_limit, s.pre_where); !ok || scope_disallows_decorr(pi) { return false }
	}

	alloc := query.heap_allocator(run.h)
	terms, terr := make([dynamic]^Expr, 0, 8, alloc)
	if terr != nil { return false }
	defer delete(terms)
	if flatten_and(s.post_where if s.pre_where != nil else s.where_expr, &terms, 0, ctx.max_depth) != nil { return false }

	corr_keys, ck_err := make([dynamic]Decorr_Key, 0, 4, alloc)
	residual, res_err := make([dynamic]^Expr, 0, len(terms), alloc)
	tmp_exprs, te_err := make([dynamic]^Expr, 0, 4, alloc)
	if ck_err != nil || res_err != nil || te_err != nil {
		delete(corr_keys); delete(residual); delete(tmp_exprs); return false
	}
	defer delete(residual)

	ok := false
	defer if !ok {
		delete(corr_keys)
		for te in tmp_exprs { free(te, alloc) }
		delete(tmp_exprs)
	}

	for t in terms {
		ti, tok := expr_scope(run, outer_cte_limit, t)
		if !tok || ti.has_embed || ti.has_bad_cte || ti.has_unqualified { return false }
		if !ti.has_outer {
			if _, err := append(&residual, t); err != nil { return false }
			continue
		}
		if t.kind != .Binary || t.binary_op != .Eq { return false }
		ai, aok := expr_scope(run, outer_cte_limit, t.a)
		bi, bok := expr_scope(run, outer_cte_limit, t.b)
		if !aok || !bok || ai.has_subquery_or_agg || bi.has_subquery_or_agg || ai.has_bad_cte || bi.has_bad_cte || ai.has_unqualified || bi.has_unqualified {
			return false
		}
		inner_e, outer_e: ^Expr
		if !ai.has_outer && ai.has_local && bi.has_outer && !bi.has_local { inner_e, outer_e = t.a, t.b }
		else if !bi.has_outer && bi.has_local && ai.has_outer && !ai.has_local { inner_e, outer_e = t.b, t.a }
		else { return false }
		if _, err := append(&corr_keys, Decorr_Key{inner_expr = inner_e, outer_expr = outer_e}); err != nil { return false }
	}
	if len(corr_keys) == 0 || len(corr_keys) > MAX_DECORR_KEYS { return false }

	for ck in corr_keys {
		nn, nerr := new(Expr, alloc)
		if nerr != nil { return false }
		nn^ = {kind = .Is_Null, offset = ck.inner_expr.offset, a = ck.inner_expr, negated = true, table_idx = -1, alias_ref = -1, agg_idx = -1, win_idx = -1, embed_idx = -1}
		if _, e1 := append(&tmp_exprs, nn); e1 != nil { free(nn, alloc); return false }
		if _, e2 := append(&residual, nn); e2 != nil { return false }
	}

	res_expr := residual[0]
	for ex in residual[1:] {
		node, nerr := new(Expr, alloc)
		if nerr != nil { return false }
		node^ = {kind = .Binary, offset = ex.offset, binary_op = .And, a = res_expr, b = ex, table_idx = -1, alias_ref = -1, agg_idx = -1, win_idx = -1, embed_idx = -1}
		if _, aerr := append(&tmp_exprs, node); aerr != nil { free(node, alloc); return false }
		res_expr = node
	}

	plan^ = {corr_keys = corr_keys[:], residual_where = res_expr, tmp_exprs = tmp_exprs, is_agg = is_agg}
	ok = true
	return true
}

// ---- Decorrelated build & probe

@(private = "file")
extract_corr_key_from_row :: proc(h: ^query.Heap, row: query.Value, n_keys, val_offset: int) -> (key: query.Value, valid, ok: bool) {
	ea := query.entries_of(row)
	if row.kind != .Object || len(ea) < val_offset + n_keys { return query.ABSENT, false, false }
	arr := query.ABSENT
	if n_keys > 1 {
		ast: query.Status
		arr, ast = query.make_array(h, n_keys)
		if ast != .Ok { return query.ABSENT, false, false }
	}
	for ki in 0 ..< n_keys {
		kv := ea[val_offset + ki].value
		if is_sql_null(kv) || (query.type_of(kv) == .Number && query.is_nan_value(kv)) {
			query.release(h, arr)
			return query.ABSENT, false, true
		}
		if n_keys == 1 { return query.retain(kv), true, true }
		if query.append_owned(h, &arr, query.retain(kv)) != .Ok { query.release(h, arr); return query.ABSENT, false, false }
	}
	return arr, true, true
}

@(private = "file")
eval_outer_corr_key :: proc(ec: ^Eval_Ctx, entry: ^Subquery_Cache_Entry, sub_outer: []query.Value) -> (key: query.Value, valid, str_num_hit, ok: bool) {
	h := ec.h
	ec.outer_rows = sub_outer
	ec.rows, ec.agg_vals, ec.select_vals = nil, nil, nil
	arr := query.ABSENT
	if entry.n_keys > 1 {
		ast: query.Status
		arr, ast = query.make_array(h, entry.n_keys)
		if ast != .Ok { _, _ = ec_fail_heap(ec); return query.ABSENT, false, false, false }
	}
	all_valid := true
	for ki in 0 ..< entry.n_keys {
		v, vok := eval_expr(ec, entry.outer_exprs[ki])
		if !vok { query.release(h, arr); return query.ABSENT, false, false, false }
		if is_sql_null(v) { query.release(h, v); all_valid = false; continue }
		if key_ord_hit(v, entry.first_str_ord[ki], entry.first_num_ord[ki], -1) { str_num_hit = true }
		if query.type_of(v) == .Number && query.is_nan_value(v) { query.release(h, v); all_valid = false; continue }
		if entry.n_keys == 1 { return v, true, str_num_hit, true }
		if all_valid {
			if query.append_owned(h, &arr, v) != .Ok { query.release(h, arr); _, _ = ec_fail_heap(ec); return query.ABSENT, false, false, false }
		} else {
			query.release(h, v)
		}
	}
	if !all_valid { query.release(h, arr); return query.ABSENT, false, str_num_hit, true }
	return arr, true, str_num_hit, true
}

@(private = "file")
eval_decorr_agg_empty_group :: proc(run: ^Run, s: ^Select_Stmt, saved_ctes: []Cte_Table) -> (val: query.Value, end: Run_End) {
	h := run.h
	alloc := query.heap_allocator(h)
	agg_vals: []query.Value
	if len(s.aggregates) > 0 {
		av, aerr := make([]query.Value, len(s.aggregates), alloc)
		if aerr != nil { run.err_msg = "memory budget exceeded"; return query.ABSENT, .Exceeded }
		agg_vals = av
		for spec, ai in s.aggregates {
			acc := Agg_Acc{spec = spec}
			fv, fend := finalize_agg_acc(run, &acc)
			destroy_agg_acc(h, &acc)
			if fend != .Done {
				for j in 0 ..< ai { query.release(h, agg_vals[j]) }
				delete(agg_vals, alloc)
				return query.ABSENT, fend
			}
			agg_vals[ai] = fv
		}
	}
	defer { for av in agg_vals { query.release(h, av) }; delete(agg_vals, alloc) }

	sel_vals := [1]query.Value{query.ABSENT}
	defer query.release(h, sel_vals[0])

	prev_rows, prev_outer, prev_aggs, prev_sel, prev_stmt, prev_ctes := run.ec.rows, run.ec.outer_rows, run.ec.agg_vals, run.ec.select_vals, run.ec.select_stmt, run.ec.ctes
	defer { run.ec.rows, run.ec.outer_rows, run.ec.agg_vals, run.ec.select_vals, run.ec.select_stmt, run.ec.ctes = prev_rows, prev_outer, prev_aggs, prev_sel, prev_stmt, prev_ctes }
	run.ec.rows, run.ec.outer_rows, run.ec.agg_vals, run.ec.select_vals, run.ec.select_stmt, run.ec.ctes = nil, nil, agg_vals, sel_vals[:], s, saved_ctes

	if s.having != nil {
		tb, hok := eval_predicate(&run.ec, s.having)
		if !hok { return query.ABSENT, run.ec.end }
		if tb != .True { return query.NULL, .Done }
	}
	if sel_vals[0].kind != .Absent { return query.retain(sel_vals[0]), .Done }
	out_v, ok := eval_expr(&run.ec, s.items[0].expr)
	if !ok { return query.ABSENT, run.ec.end }
	return (query.NULL if out_v.kind == .Absent else out_v), .Done
}

@(private = "file")
run_decorr_index_build :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	plan: ^Decorr_Plan,
	saved_ctes: []Cte_Table,
	include_val, is_agg, is_distinct: bool,
	idx: ^query.Hash_Index,
	first_str_ord: []int = nil,
	first_num_ord: []int = nil,
) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	key_names := [MAX_DECORR_KEYS]string{"__k0", "__k1", "__k2", "__k3", "__k4", "__k5", "__k6", "__k7"}
	n_keys := len(plan.corr_keys)
	val_offset := 1 if include_val else 0

	items, ierr := make([]Select_Item, val_offset + n_keys, alloc)
	if ierr != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
	defer delete(items, alloc)
	if include_val { items[0] = {kind = .Expr, expr = s.items[0].expr, alias = "__v", has_alias = true, offset = s.items[0].offset} }
	for ck, ki in plan.corr_keys { items[val_offset + ki] = {kind = .Expr, expr = ck.inner_expr, alias = key_names[ki], has_alias = true, offset = ck.inner_expr.offset} }

	cloned := s^
	cloned.items, cloned.select_aliases_unique, cloned.order_by, cloned.is_distinct = items, true, nil, is_distinct
	if !include_val { cloned.aggregates, cloned.has_aggregates, cloned.having, cloned.group_by = nil, false, nil, nil }
	if s.pre_where != nil { cloned.post_where = plan.residual_where } else { cloned.where_expr = plan.residual_where; cloned.post_where = plan.residual_where }

	gb_buf: []^Expr
	defer delete(gb_buf, alloc)
	if is_agg {
		gb, gerr := make([]^Expr, n_keys, alloc)
		if gerr != nil { run.err_msg = "memory budget exceeded"; return .Exceeded }
		for ck, ki in plan.corr_keys { gb[ki] = ck.inner_expr }
		gb_buf = gb; cloned.group_by = gb_buf
	}

	Index_Build_Sink :: struct {
		h:             ^query.Heap,
		idx:           ^query.Hash_Index,
		n_keys:        int,
		val_offset:    int,
		include_val:   bool,
		first_str_ord: []int,
		first_num_ord: []int,
		ord:           int,
		herr:          bool,
	}
	sink := Index_Build_Sink{h = h, idx = idx, n_keys = n_keys, val_offset = val_offset, include_val = include_val, first_str_ord = first_str_ord, first_num_ord = first_num_ord}
	cb :: proc(d: rawptr, row: query.Value) -> bool {
		b := (^Index_Build_Sink)(d)
		defer query.release(b.h, row)
		k, valid, ok := extract_corr_key_from_row(b.h, row, b.n_keys, b.val_offset)
		if !ok { b.herr = true; return false }
		if !valid { return true }
		defer query.release(b.h, k)
		ea := query.entries_of(row)
		if len(b.first_str_ord) >= b.n_keys {
			for ki in 0 ..< b.n_keys {
				kt := query.type_of(ea[b.val_offset + ki].value)
				if kt == .String && b.first_str_ord[ki] < 0 { b.first_str_ord[ki] = b.ord }
				else if kt == .Number && b.first_num_ord[ki] < 0 { b.first_num_ord[ki] = b.ord }
			}
		}
		val := query.int_value(i64(b.ord))
		if b.include_val {
			mv := ea[0].value
			val = query.NULL if mv.kind == .Absent else query.retain(mv)
		}
		defer if b.include_val { query.release(b.h, val) }
		if query.hash_index_add(b.idx, k, val) != .Ok { b.herr = true; return false }
		b.ord += 1
		return true
	}
	cend := exec_materialized_stmt(run, &cloned, saved_ctes, nil, cb, &sink)
	if sink.herr { return map_heap_end(h) }
	if cend != .Done && cend != .Stopped { return cend }
	if query.hash_index_seal(idx) != .Ok { return map_heap_end(h) }
	return .Done
}

@(private = "file")
build_decorr_entry :: proc(ec: ^Eval_Ctx, e: ^Expr, saved_ctes: []Cte_Table, plan: ^Decorr_Plan) -> (entry: ^Subquery_Cache_Entry, fell_back, ok: bool) {
	run := ec.run
	h := ec.h
	ep := entry_begin(run, e) or_return
	keep := false
	defer if !keep { destroy_cache_entry(h, ep); free(ep, query.heap_allocator(h)) }

	ep.n_keys = len(plan.corr_keys)
	for ck, ki in plan.corr_keys { ep.outer_exprs[ki] = ck.outer_expr }
	query.hash_index_init(&ep.idx, h)

	prev_saw := ec.saw_str_num_cmp
	ec.saw_str_num_cmp = false
	defer if prev_saw { ec.saw_str_num_cmp = true }

	s := e.subquery
	if e.kind == .Exists_Subquery { ep.kind = .Decorr_Exists }
	else if plan.is_agg { ep.kind = .Decorr_Agg }
	else if e.kind == .Subquery { ep.kind = .Decorr_Scalar }
	else { ep.kind = .Decorr_In }

	bend := run_decorr_index_build(
		run, s, plan, saved_ctes, e.kind != .Exists_Subquery, plan.is_agg, e.kind == .Subquery && !plan.is_agg && s.is_distinct,
		&ep.idx, ep.first_str_ord[:ep.n_keys], ep.first_num_ord[:ep.n_keys],
	)
	if fb, bok := finish_speculative_build(ec, bend, prev_saw); !bok { return nil, fb, false }

	if plan.is_agg {
		ev, eend := eval_decorr_agg_empty_group(run, s, saved_ctes)
		if fb, bok := finish_speculative_build(ec, eend, prev_saw); !bok { return nil, fb, false }
		ep.empty_val = ev
		if s.having != nil && !is_sql_null(ep.empty_val) {
			query.hash_index_init(&ep.nonempty_idx, h)
			ep.has_nonempty_idx = true
			ne_end := run_decorr_index_build(run, s, plan, saved_ctes, false, false, false, &ep.nonempty_idx)
			if fb, bok := finish_speculative_build(ec, ne_end, prev_saw); !bok { return nil, fb, false }
		}
	}

	ep.inner_saw_str_num = ec.saw_str_num_cmp
	if !cache_store_entry(run, ep) { _, _ = ec_fail(ec, .Exceeded, "memory budget exceeded"); return nil, false, false }
	keep = true
	return ep, false, true
}

@(private = "file")
get_or_build_big_in_group :: proc(h: ^query.Heap, entry: ^Subquery_Cache_Entry, matches: []query.Value) -> (bg: ^In_Set, ok: bool) {
	// Sealed `entry.idx.packed` slices are immutable, so `raw_data(matches)` uniquely identifies the group.
	key := rawptr(raw_data(matches))
	if existing, found := &entry.big_groups[key]; found { return existing, true }
	new_bg: In_Set
	in_set_init(&new_bg, h)
	build_ok := false
	defer if !build_ok { in_set_destroy(&new_bg) }
	for mv, ord in matches { if !in_set_add(&new_bg, mv, ord) { return nil, false } }
	if query.hash_index_seal(&new_bg.idx) != .Ok { return nil, false }
	if reserve(&entry.big_groups, len(entry.big_groups) + 1) != nil { _ = query.fail_memory(h); return nil, false }
	entry.big_groups[key] = new_bg
	build_ok = true
	return &entry.big_groups[key], true
}

@(private = "file")
probe_decorr_entry :: proc(ec: ^Eval_Ctx, e: ^Expr, entry: ^Subquery_Cache_Entry, sub_outer: []query.Value, lv: query.Value, lv_null: bool) -> (query.Value, bool) {
	if !tick_step(ec) { return query.ABSENT, false }
	h := ec.h
	if entry.inner_saw_str_num { ec.saw_str_num_cmp = true }
	outer_k, kvalid, str_num_hit, kok := eval_outer_corr_key(ec, entry, sub_outer)
	if !kok { return query.ABSENT, false }
	defer query.release(h, outer_k)

	if !kvalid {
		if str_num_hit { ec.saw_str_num_cmp = true }
		#partial switch entry.kind {
		case .Decorr_Exists: return query.FALSE, true
		case .Decorr_Scalar: return query.NULL, true
		case .Decorr_In:     return query.bool_value(e.negated), true
		case .Decorr_Agg:    return query.retain(entry.empty_val), true
		}
		return query.NULL, true
	}

	matches, lst := query.hash_index_lookup(&entry.idx, outer_k)
	if lst != .Ok { return ec_fail_heap(ec) }
	if entry.kind == .Decorr_Exists {
		if len(matches) > 0 {
			m_ord := int(matches[0].i)
			keys := []query.Value{outer_k} if entry.n_keys == 1 else query.items_of(outer_k)
			for kv, ki in keys {
				if ki < entry.n_keys && key_ord_hit(kv, entry.first_str_ord[ki], entry.first_num_ord[ki], m_ord) {
					ec.saw_str_num_cmp = true
				}
			}
			return query.TRUE, true
		}
		if str_num_hit { ec.saw_str_num_cmp = true }
		return query.FALSE, true
	}
	if str_num_hit { ec.saw_str_num_cmp = true }

	#partial switch entry.kind {
	case .Decorr_Scalar:
		if len(matches) == 0 { return query.NULL, true }
		if len(matches) > 1 { return ec_fail(ec, .Failed, "scalar subquery returned more than one row") }
		return query.retain(matches[0]), true
	case .Decorr_Agg:
		if len(matches) > 0 { return query.retain(matches[0]), true }
		if entry.has_nonempty_idx {
			ne_m, ne_st := query.hash_index_lookup(&entry.nonempty_idx, outer_k)
			if ne_st != .Ok { return ec_fail_heap(ec) }
			if len(ne_m) > 0 { return query.NULL, true }
		}
		return query.retain(entry.empty_val), true
	case .Decorr_In:
		if len(matches) == 0 { return query.bool_value(e.negated), true }
		if lv_null { return query.NULL, true }
		if len(matches) > 32 {
			bg, bg_ok := get_or_build_big_in_group(h, entry, matches)
			if !bg_ok { return ec_fail_heap(ec) }
			return in_set_probe(ec, bg, lv, false, e.negated)
		}
		saw_null := false
		for rv in matches {
			if is_sql_null(rv) { saw_null = true; continue }
			eq, est := sql_equal(h, lv, rv, &ec.saw_str_num_cmp)
			if est != .Ok { return ec_fail_heap(ec) }
			if eq { return query.bool_value(!e.negated), true }
		}
		return query.NULL if saw_null else query.bool_value(e.negated), true
	}
	return query.NULL, true
}

@(private)
eval_subquery_cached_or_decorr :: proc(
	ec: ^Eval_Ctx,
	e: ^Expr,
	saved_ctes: []Cte_Table,
	sub_outer: []query.Value,
	lv: query.Value,
	lv_null: bool,
) -> (val: query.Value, handled, ok: bool) {
	run := ec.run
	entry: ^Subquery_Cache_Entry
	if run.subquery_cache != nil {
		if found_e, found := run.subquery_cache.by_stmt[e.subquery]; found {
			if found_e.kind == .Correlated_Fallback { return query.ABSENT, false, false }
			if found_e.expr_kind == e.kind { entry = found_e }
		}
	}

	if entry == nil {
		if can_cache_uncorrelated(e.subquery, run, len(saved_ctes), len(sub_outer) > 0) {
			built, bok := build_uncorrelated_entry(ec, e, saved_ctes)
			if !bok { return query.ABSENT, true, false }
			entry = built
		} else {
			plan: Decorr_Plan
			if !extract_decorr_plan(e.subquery, e.kind, run, len(saved_ctes), &plan) {
				cache_store_fallback(run, e.subquery, e.kind)
				return query.ABSENT, false, false
			}
			defer destroy_decorr_plan(query.heap_allocator(ec.h), &plan)
			built, fell_back, bok := build_decorr_entry(ec, e, saved_ctes, &plan)
			if !bok {
				if fell_back { cache_store_fallback(run, e.subquery, e.kind); return query.ABSENT, false, false }
				return query.ABSENT, true, false
			}
			entry = built
		}
	}

	if entry.kind <= .Uncorr_In {
		v, vok := probe_uncorrelated_entry(ec, e, entry, lv, lv_null)
		return v, true, vok
	}
	v, vok := probe_decorr_entry(ec, e, entry, sub_outer, lv, lv_null)
	return v, true, vok
}
