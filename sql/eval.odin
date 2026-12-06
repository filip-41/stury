package sql

import "stury:lib/core/tape"
import "stury:lib/query"

// Relational SQL evaluator core over `query.Heap` and `query.Value`:
// - Public entry points (`eval`, `eval_where`, `Run` lifecycle, parallel capability queries).
// - Streaming execution & projection live in `eval_stream.odin`;
// - Materialized CTE/aux/subquery/embed execution lives in `eval_table.odin`;
// - Top-K heap, DISTINCT, and ORDER BY live in `eval_order.odin`;
// - Partial-document pipeline detachment lives in `eval_detach.odin`.

Eval_Options :: struct {
	budget:          tape.Budget,
	cancel:          ^u32,
	params:          []query.Embed_Var,
	shared_joins:    ^Shared_Join_Cache,
	embed_host:      ^query.Embed_Host,
	embed_depth:     u8,
	max_embed_depth: u8,
	keep_origins:    bool,
	max_outputs:     u64, // 0 = unbounded; stops with `.Stopped` once reached
}

Aux_Table :: struct {
	name:  string,
	value: query.Value, // borrowed collection (`.Array` of rows or `.Object` single row)
}

// Output callback. Receives an owned `value` (caller must release). Return false to stop early.
Emit_Proc :: #type proc(data: rawptr, value: query.Value) -> bool

// Evaluates `prog` in one shot against `root` (array of rows, nested `FROM _.path`, or single object row).
eval :: proc(
	prog: ^Program,
	h: ^query.Heap,
	root: query.Value,
	emit: Emit_Proc,
	data: rawptr,
	aux: []Aux_Table = nil,
	opts := Eval_Options{},
) -> Run_End {
	run: Run
	if init_end := run_init(&run, prog, h, aux, opts); init_end != .Done {
		run_destroy(&run)
		return init_end
	}
	defer run_destroy(&run)
	if feed_end := run_doc(&run, root, is_framed_row = false, emit = emit, data = data); feed_end != .Done {
		if feed_end == .Stopped && run.limit_reached {
			return .Done
		}
		return feed_end
	}
	fin_end := run_finish(&run, emit, data)
	if fin_end == .Stopped && run.limit_reached {
		return .Done
	}
	return fin_end
}

// Evaluates ONLY `prog.stmt.where_expr` against a partial or whole row `row`.
// Used by `engine`'s Hint 3 (`.Conditional_Whole` `pred_eval`) callback.
eval_where :: proc(
	prog: ^Program,
	h: ^query.Heap,
	row: query.Value,
	opts := Eval_Options{},
) -> (matched: bool, end: Run_End) {
	if prog == nil || prog.stmt == nil || prog.stmt.where_expr == nil {
		return true, .Done
	}
	if h == nil {
		return false, .Failed
	}
	if h.tainted {
		return false, .Tainted
	}
	ec: Eval_Ctx
	eval_ctx_init(&ec, prog, h, opts)
	defer eval_ctx_destroy_err(&ec)
	row_arr := [1]query.Value{row}
	ec.rows = row_arr[:]
	tb, ok := eval_predicate(&ec, prog.stmt.where_expr)
	if !ok {
		return false, ec.end
	}
	if h.tainted {
		return false, .Tainted
	}
	return tb == .True, .Done
}

// ---- Reusable Streaming / Pipeline Runner ----

Run :: struct {
	prog:                    ^Program,
	h:                       ^query.Heap,
	opts:                    Eval_Options,
	ec:                      Eval_Ctx,
	aux:                     []Aux_Table,
	joins:                   []Prepared_Join,
	joins_ready:             bool,
	// Streaming LIMIT/OFFSET & max_outputs counters
	stream_limit:            bool,
	parallel_limit_mode:     bool, // when true, emit raw matching rows (capped at `parallel_limit_cap` if > 0) for coordinator OFFSET/LIMIT drain
	parallel_limit_cap:      i64,
	parallel_worker_emitted: i64,
	limit_reached:           bool, // true when SQL's own LIMIT stopped streaming (distinct from caller `emit() == false`)
	seen_matched:            i64,
	emitted_count:           i64,
	total_emitted:           u64,
	// Bounded top-K max-heap for `ORDER BY ... LIMIT K [OFFSET M]` (no DISTINCT)
	topk_cap:                int,
	topk_defer_select:       bool,
	topk_order_safe:         bool,
	order_seq:               int,
	// Streaming GROUP BY / aggregates
	use_groups:              bool,
	groups:                  Group_Table,
	// Buffering pipeline state (ORDER BY / DISTINCT / CTE / FROM aux / RIGHT/FULL join)
	deferred_main:           bool,
	main_is_framed:          bool,
	main_rows:               [dynamic]query.Value,
	out_rows:                [dynamic]Output_Row,
	distinct_set:            Value_Set,
	row_scratch:             []query.Value,
	select_scratch:          []query.Value,
	agg_scratch:             []query.Value,
	finished:                bool,
	err_msg:                 string, // static error literal only; dynamic errors live in `ec.err_msg`
}

run_error_message :: proc "contextless" (run: ^Run) -> string {
	if run == nil {
		return ""
	}
	return run.err_msg if run.err_msg != "" else run.ec.err_msg
}

@(private)
run_steps_remaining :: proc "contextless" (run: ^Run) -> (rem: u64, limited: bool) {
	if run == nil {
		return 0, false
	}
	return ec_total_steps_left(&run.ec)
}

@(private)
stmt_is_deferred :: proc(prog: ^Program) -> bool {
	if prog == nil || prog.stmt == nil {
		return true
	}
	s := prog.stmt
	for j in s.joins {
		if j.kind == .Right || j.kind == .Full {
			return true
		}
		if j.table.source != .Aux &&
		   j.table.source != .Unnest &&
		   !(j.table.source == .Subquery && j.table.is_lateral && !stmt_reads_main(j.table.subquery, prog)) &&
		   !(j.table.source == .Embed && j.table.is_lateral && (j.table.embed_src_table >= 0 || (j.table.embed_src != nil && j.table.embed_src.source == .Aux))) {
			return true
		}
	}
	from_streams := s.from.source == .Main || s.from.source == .Unnest || table_embed_uses_main(s.from)
	return len(s.ctes) > 0 || !from_streams
}

// True when `prog` is a non-deferred grouped/aggregate pipeline whose aggregates are purely
// algebraic (`COUNT`, `SUM`, `AVG`, `MIN`, `MAX` without `DISTINCT`, `ARRAY_AGG`, or `STRING_AGG`),
// allowing parallel workers to accumulate local `Group_Table`s and merge deterministically in order.
is_parallel_algebraic_group :: proc(prog: ^Program) -> bool {
	if prog == nil || prog.stmt == nil || prog.exec_mode != .Pipeline || prog.uses_facts {
		return false
	}
	if stmt_is_deferred(prog) {
		return false
	}
	s := prog.stmt
	if !(s.has_aggregates || len(s.group_by) > 0 || s.having != nil) {
		return false
	}
	for spec in s.aggregates {
		if spec.is_distinct {
			return false
		}
		switch spec.kind {
		case .Count_Star, .Count, .Sum, .Avg, .Min, .Max:
		case .Array_Agg, .String_Agg:
			return false
		}
	}
	return true
}

@(private)
expr_safe_for_offset_skip :: proc(e: ^Expr, depth := 0) -> bool {
	if e == nil {
		return true
	}
	if depth > 32 {
		return false
	}
	switch e.kind {
	case .Literal:
		return e.lit_num_raw == ""
	case .Param:
		return true
	case .Path:
		return e.alias_ref < 0
	case .Is_Null, .Is_Bool:
		return expr_safe_for_offset_skip(e.a, depth + 1)
	case .Cast:
		return e.try_cast && expr_safe_for_offset_skip(e.a, depth + 1)
	case .Unary:
		return e.unary_op == .Not && expr_safe_for_offset_skip(e.a, depth + 1)
	case .Binary:
		#partial switch e.binary_op {
		case .And, .Or, .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .Concat:
			return expr_safe_for_offset_skip(e.a, depth + 1) && expr_safe_for_offset_skip(e.b, depth + 1)
		}
		return false
	case .Like:
		return false
	case .Between:
		return expr_safe_for_offset_skip(e.a, depth + 1) &&
			expr_safe_for_offset_skip(e.b, depth + 1) &&
			expr_safe_for_offset_skip(e.c, depth + 1)
	case .In_List:
		if !expr_safe_for_offset_skip(e.a, depth + 1) { return false }
		for item in e.list {
			if !expr_safe_for_offset_skip(item, depth + 1) { return false }
		}
		return true
	case .Case:
		if !expr_safe_for_offset_skip(e.a, depth + 1) || !expr_safe_for_offset_skip(e.b, depth + 1) {
			return false
		}
		for w in e.whens {
			if !expr_safe_for_offset_skip(w.cond, depth + 1) || !expr_safe_for_offset_skip(w.then, depth + 1) {
				return false
			}
		}
		return true
	case .Call:
		#partial switch e.func_kind {
		case .Coalesce, .Nullif, .Ifnull, .Concat, .Concat_Ws, .Typeof:
			for arg in e.list {
				if !expr_safe_for_offset_skip(arg, depth + 1) { return false }
			}
			return true
		}
		return false
	case .Embed, .Array_Embed, .Exists_Embed:
		return false
	}
	return false
}

// True when `prog` is a pure streaming `WHERE ... LIMIT K [OFFSET M]` query eligible for
// wave-parallel execution with ordered coordinator-side OFFSET/LIMIT drain and early wave stop.
is_parallel_stream_limit :: proc(prog: ^Program) -> bool {
	if prog == nil || prog.stmt == nil || prog.exec_mode != .Pipeline || prog.uses_facts {
		return false
	}
	if stmt_is_deferred(prog) {
		return false
	}
	s := prog.stmt
	if s.has_aggregates || len(s.group_by) > 0 || s.having != nil || s.is_distinct || len(s.order_by) > 0 {
		return false
	}
	if !s.has_limit && !s.has_offset {
		return false
	}
	if s.has_limit && s.limit <= 0 {
		return false
	}
	if s.has_limit && s.has_offset && s.offset > max(i64) - s.limit {
		return false
	}
	if s.has_offset && s.offset > 0 {
		for item in s.items {
			if item.kind == .Expr && !expr_safe_for_offset_skip(item.expr) {
				return false
			}
		}
	}
	return true
}

// Merges worker `src`'s algebraic `Group_Table` into `dst`'s `Group_Table` in deterministic order.
run_merge_groups :: proc(dst, src: ^Run) -> Run_End {
	if dst == nil || src == nil || !dst.use_groups || !src.use_groups {
		return .Failed
	}
	end := group_table_merge(&dst.groups, &src.groups)
	if end == .Exceeded && dst.err_msg == "" {
		dst.err_msg = "memory budget exceeded"
	}
	return end
}

// Clears accumulated `Group_Table` and transient counters on `run` so a pooled worker can be reused cleanly.
run_reset_groups :: proc(run: ^Run) {
	if run == nil || run.h == nil {
		return
	}
	if run.use_groups {
		group_table_destroy(&run.groups)
		group_table_init(&run.groups, run.h)
	}
	run.finished = false
	run.limit_reached = false
	run.seen_matched = 0
	run.emitted_count = 0
	run.parallel_worker_emitted = 0
	run.total_emitted = 0
	run.err_msg = ""
	eval_ctx_destroy_err(&run.ec)
}

// True when `prog` uses a non-deferred stateful streaming pipeline whose single framed record
// can expand into multiple tuples (`UNNEST`, `FROM ~embed`, `FROM _.path`, or any `JOIN`),
// so a partial taint on tuple #1 could otherwise leave tuple #0 committed.
@(private)
is_stateful_multi_row_pipeline :: proc(prog: ^Program) -> bool {
	if prog == nil || prog.stmt == nil || prog.exec_mode != .Pipeline || stmt_is_deferred(prog) {
		return false
	}
	s := prog.stmt
	return s.from.source == .Unnest || s.from.source == .Embed || len(s.from.path) > 0 || len(s.joins) > 0
}

run_init :: proc(run: ^Run, prog: ^Program, h: ^query.Heap, aux: []Aux_Table = nil, opts := Eval_Options{}) -> Run_End {
	if run == nil || prog == nil || prog.stmt == nil || h == nil {
		return .Failed
	}
	alloc := query.heap_allocator(h)
	s := prog.stmt
	run^ = {
		prog = prog,
		h    = h,
		opts = opts,
		aux  = aux,
	}
	eval_ctx_init(&run.ec, prog, h, opts, aux)
	run.main_rows.allocator = alloc
	run.out_rows.allocator = alloc

	r_buf, rerr := make([]query.Value, max(s.table_count, 1), alloc)
	if rerr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	run.row_scratch = r_buf

	s_buf, serr := make([]query.Value, len(s.items), alloc)
	if serr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	run.select_scratch = s_buf

	if len(s.aggregates) > 0 {
		a_buf, aerr := make([]query.Value, len(s.aggregates), alloc)
		if aerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		run.agg_scratch = a_buf
	}

	run.deferred_main = stmt_is_deferred(prog)
	run.use_groups = !run.deferred_main && (s.has_aggregates || len(s.group_by) > 0 || s.having != nil)
	run.stream_limit = !run.deferred_main && !run.use_groups && !s.is_distinct && len(s.order_by) == 0 && (s.has_limit || s.has_offset)
	if !run.deferred_main {
		configure_topk(run, s)
	}

	if run.use_groups {
		group_table_init(&run.groups, h)
	}
	if !run.deferred_main && len(s.joins) > 0 {
		jend := prepare_stmt_joins(run, s, nil, opts.shared_joins, &run.joins)
		if jend != .Done {
			return jend
		}
		run.joins_ready = true
	}
	return .Done
}

run_destroy :: proc(run: ^Run) {
	if run == nil || run.h == nil {
		return
	}
	h := run.h
	alloc := query.heap_allocator(h)
	eval_ctx_destroy_err(&run.ec)
	destroy_prepared_joins(h, run.joins)
	group_table_destroy(&run.groups)
	value_set_destroy(&run.distinct_set)
	for r in run.main_rows {
		query.release(h, r)
	}
	delete(run.main_rows)
	for &orow in run.out_rows {
		query.release(h, orow.val)
		for k in orow.keys {
			query.release(h, k)
		}
		delete(orow.keys, alloc)
	}
	delete(run.out_rows)
	delete(run.row_scratch, alloc)
	delete(run.select_scratch, alloc)
	delete(run.agg_scratch, alloc)
	run^ = {}
}

@(private)
map_heap_end :: proc "contextless" (h: ^query.Heap) -> Run_End {
	if h.tainted {
		return .Tainted
	}
	return .Exceeded if (h.err.kind == .Memory || h.err.kind == .Budget || h.err.kind == .Depth) else .Failed
}
