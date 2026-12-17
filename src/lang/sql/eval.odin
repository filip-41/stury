package sql

import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// Relational SQL evaluator over `query.Heap` and `query.Value`.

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
) -> query.Run_End {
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

// Evaluates only `prog.stmt.where_expr` against a partial or whole row `row`.
// Used by `engine`'s `.Conditional_Whole` predicate callback.
eval_where :: proc(
	prog: ^Program,
	h: ^query.Heap,
	row: query.Value,
	opts := Eval_Options{},
) -> (matched: bool, end: query.Run_End) {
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

// ---- Streaming / pipeline runner

when ODIN_TEST {
	Run_Dict_Bypass_Config :: struct {
		dict_bypass_min_rows:  u64, // 0 => default DICT_BYPASS_MIN_ROWS (100_000)
		dict_bypass_check_min: int, // 0 => default 8192 (cadence mask 1023)
	}
} else {
	Run_Dict_Bypass_Config :: struct {}
}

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
	eff_limit:               i64,
	eff_offset:              i64,
	parallel_limit_mode:     bool, // when true, emit raw matching rows (capped at `parallel_limit_cap` if > 0) for coordinator OFFSET/LIMIT drain
	parallel_limit_cap:      i64,
	parallel_worker_emitted: i64,
	limit_reached:           bool, // true when SQL's own LIMIT stopped streaming (distinct from caller `emit() == false`)
	seen_matched:            i64,
	emitted_count:           i64,
	total_emitted:           u64,
	emitted_const_row:       bool,
	// Bounded top-K max-heap for `ORDER BY ... LIMIT K [OFFSET M]` (no DISTINCT)
	topk_cap:              int,
	topk_defer_select:     bool,
	topk_order_safe:       bool,
	topk_flat_paths_only:  bool,
	topk_verified_partial: ^tape.Partial,
	topk_verified_format:  ^tape.Format,
	order_seq:             int,
	// Streaming GROUP BY / aggregates & window buffering
	use_groups:              bool,
	groups:                  Group_Table,
	using _:                 Run_Dict_Bypass_Config,
	use_windows:             bool,
	win_inputs:              [dynamic]Win_Row_Input,
	// Buffering pipeline state (ORDER BY / DISTINCT / CTE / FROM aux / RIGHT/FULL join)
	deferred_main:           bool,
	main_is_framed:          bool,
	main_rows:               [dynamic]query.Value,
	out_rows:                [dynamic]Output_Row,
	distinct_set:            query.Value_Set,
	row_scratch:             []query.Value,
	select_scratch:          []query.Value,
	agg_scratch:             []query.Value,
	subquery_cache:          ^Subquery_Cache,
	rec_cte_depth:           int,
	top_cte_n:               int,
	finished:                bool,
	err_msg:                 string, // static error literal only; dynamic errors live in `ec.err_msg`
}

run_saw_str_num_cmp :: proc "contextless" (run: ^Run) -> bool {
	return run != nil && run.ec.saw_str_num_cmp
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
	if len(s.set_branches) > 0 {
		return true
	}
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
	return len(s.ctes) > 0 || s.has_windows || s.has_expr_subquery || !from_streams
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
		case .Count_Star, .Count, .Sum, .Avg, .Min, .Max, .Median:
		case .Array_Agg, .String_Agg:
			return false
		}
	}
	return true
}

// True when `prog` is a non-deferred bounded `ORDER BY ... LIMIT K [OFFSET M]` query (no aggregates,
// no GROUP BY, no DISTINCT) whose workers can maintain local top-K max-heaps and merge deterministically in order.
is_parallel_topk :: proc(prog: ^Program) -> bool {
	if prog == nil || prog.stmt == nil || prog.exec_mode != .Pipeline || prog.uses_facts {
		return false
	}
	if stmt_is_deferred(prog) {
		return false
	}
	s := prog.stmt
	if s.has_aggregates || len(s.group_by) > 0 || s.having != nil || s.is_distinct {
		return false
	}
	if len(s.order_by) == 0 || !s.has_limit || s.limit_param != "" || s.offset_param != "" || s.limit <= 0 {
		return false
	}
	off := s.offset if s.has_offset else 0
	return off >= 0 && s.limit <= MAX_TOPK_HEAP && off <= MAX_TOPK_HEAP - s.limit
}

// Returns the fixed output column names when `prog` is a streaming multi-column SELECT whose items are
// all explicit expressions with unique aliases (no `*` or `t.*`), allowing lock-free parallel CSV/TSV formatting.
static_select_columns :: proc(prog: ^Program, alloc: runtime.Allocator) -> (cols: []string, ok: bool) {
	if prog == nil || prog.stmt == nil || prog.exec_mode == .Pipeline {
		return nil, false
	}
	s := prog.stmt
	if len(s.items) < 2 || !s.select_aliases_unique {
		return nil, false
	}
	out, aerr := make([]string, len(s.items), alloc)
	if aerr != nil {
		return nil, false
	}
	for item, i in s.items {
		out[i] = item.alias
	}
	return out, true
}

// True when `prog` is an ungrouped, unfiltered `SELECT COUNT(*) ... FROM input` query that reads no row fields
// and can be answered directly from columnar row-count metadata.
is_metadata_count_star :: proc(prog: ^Program) -> bool {
	if prog == nil || prog.stmt == nil || prog.exec_mode != .Pipeline || prog.uses_facts {
		return false
	}
	if stmt_is_deferred(prog) || prog.plan.main.mode != .None {
		return false
	}
	s := prog.stmt
	if s.where_expr != nil || len(s.group_by) > 0 || s.having != nil || len(s.joins) > 0 {
		return false
	}
	if !s.has_from || s.from.source != .Main || len(s.from.path) > 0 || !s.has_aggregates || len(s.aggregates) == 0 {
		return false
	}
	for spec in s.aggregates {
		if spec.kind != .Count_Star || spec.is_distinct {
			return false
		}
	}
	return true
}

// Feeds `n` empty rows directly into an ungrouped `COUNT(*)` `Group_Table` without materializing row documents.
run_feed_count_star :: proc(run: ^Run, n: u64) -> query.Run_End {
	if run == nil || run.h == nil || run.prog == nil || run.prog.stmt == nil || !run.use_groups {
		return .Failed
	}
	if n == 0 {
		return .Done
	}
	if n > u64(max(i64)) {
		run.err_msg = "integer overflow in COUNT(*)"
		return .Failed
	}
	s := run.prog.stmt
	gt := &run.groups
	alloc := query.heap_allocator(run.h)
	if len(gt.entries) == 0 {
		aggs, aerr := make([]Agg_Acc, len(s.aggregates), alloc)
		if aerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		for spec, ai in s.aggregates {
			aggs[ai] = {spec = spec}
		}
		if _, perr := append(&gt.entries, Group_Entry{hash = 0x9e3779b97f4a7c15 ~ run.h.seed, aggs = aggs}); perr != nil {
			delete(aggs, alloc)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		if len(gt.buckets) == 0 {
			if group_table_rehash(gt, 8) != .Ok {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		} else {
			mask := len(gt.buckets) - 1
			at := int(gt.entries[0].hash) & mask
			for gt.buckets[at] != 0 {
				at = (at + 1) & mask
			}
			gt.buckets[at] = 1
		}
	}
	entry := &gt.entries[0]
	for &acc in entry.aggs {
		if acc.spec.kind == .Count_Star {
			if acc.count > max(i64) - i64(n) {
				run.err_msg = "integer overflow in COUNT(*)"
				return .Failed
			}
			acc.count += i64(n)
		}
	}
	return .Done
}

// Merges worker `src`'s local top-K max-heap into `dst` in deterministic chunk order.
run_merge_topk :: proc(dst, src: ^Run) -> query.Run_End {
	if dst == nil || src == nil || dst.topk_cap <= 0 || src.topk_cap <= 0 {
		return .Failed
	}
	if src.ec.saw_str_num_cmp {
		dst.ec.saw_str_num_cmp = true
	}
	return topk_merge_into(dst, src)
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
		if e.over != nil {
			return false
		}
		#partial switch e.func_kind {
		case .Coalesce, .Nullif, .Ifnull, .Concat, .Concat_Ws, .Typeof:
			for arg in e.list {
				if !expr_safe_for_offset_skip(arg, depth + 1) { return false }
			}
			return true
		}
		return false
	case .Embed, .Array_Embed, .Exists_Embed, .Subquery, .In_Subquery, .Exists_Subquery:
		return false
	}
	return false
}

// True when `prog` is a non-deferred streaming `LIMIT`/`OFFSET` query (no aggregates, GROUP BY, HAVING,
// DISTINCT, or ORDER BY) whose rows emit immediately as they arrive without end-of-stream buffering.
is_stream_limit :: proc(prog: ^Program) -> bool {
	if prog == nil || prog.stmt == nil || prog.exec_mode != .Pipeline {
		return false
	}
	if stmt_is_deferred(prog) {
		return false
	}
	s := prog.stmt
	return !s.has_aggregates && len(s.group_by) == 0 && s.having == nil &&
		!s.is_distinct && len(s.order_by) == 0 && (s.has_limit || s.has_offset)
}

// True when `prog` is a pure streaming `WHERE ... LIMIT K [OFFSET M]` query eligible for
// wave-parallel execution with ordered coordinator-side OFFSET/LIMIT drain and early wave stop.
is_parallel_stream_limit :: proc(prog: ^Program) -> bool {
	if !is_stream_limit(prog) || prog.uses_facts {
		return false
	}
	s := prog.stmt
	if s.limit_param != "" || s.offset_param != "" {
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
run_merge_groups :: proc(dst, src: ^Run) -> query.Run_End {
	if dst == nil || src == nil || !dst.use_groups || !src.use_groups {
		return .Failed
	}
	if src.ec.saw_str_num_cmp {
		dst.ec.saw_str_num_cmp = true
	}
	end := group_table_merge(&dst.groups, &src.groups, &dst.err_msg)
	if end == .Exceeded && dst.err_msg == "" {
		dst.err_msg = "memory budget exceeded"
	}
	return end
}

// Clears accumulated `Group_Table`, top-K heap, and transient counters on `run` so a pooled worker can be reused.
run_reset_groups :: proc(run: ^Run) {
	if run == nil || run.h == nil {
		return
	}
	h := run.h
	alloc := query.heap_allocator(h)
	if run.use_groups {
		group_table_destroy(&run.groups)
		group_table_init(&run.groups, h)
	}
	for &orow in run.out_rows {
		query.release(h, orow.val)
		for k in orow.keys {
			query.release(h, k)
		}
		delete(orow.keys, alloc)
	}
	clear(&run.out_rows)
	run.order_seq = 0
	run.topk_verified_partial = nil
	run.topk_verified_format = nil
	run.finished = false
	run.limit_reached = false
	run.seen_matched = 0
	run.emitted_count = 0
	run.parallel_worker_emitted = 0
	run.total_emitted = 0
	run.ec.saw_str_num_cmp = false
	run.ec.join_expanded = 0
	run.err_msg = ""
	eval_ctx_destroy_err(&run.ec)
	destroy_subquery_cache(h, run.subquery_cache)
	run.subquery_cache = nil
	run.rec_cte_depth = 0
	run.top_cte_n = 0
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

@(private)
resolve_limit_param_val :: proc(ec: ^Eval_Ctx, param_name: string, static_val: i64, is_limit: bool) -> (val: i64, ok: bool) {
	if param_name == "" {
		return static_val, true
	}
	v := query.ABSENT
	found := false
	for pv in ec.params {
		if !pv.is_aux && pv.name == param_name {
			v, found = pv.value, true
			break
		}
	}
	if !found {
		for pv in ec.params {
			if pv.is_aux && pv.name == param_name {
				v, found = pv.value, true
				break
			}
		}
	}
	if !found {
		_, _ = ec_fail_unbound_param(ec, param_name)
		return 0, false
	}
	if found && query.type_of(v) == .Number {
		if iv, ok_i := query.as_i64(v); ok_i && iv >= 0 {
			return iv, true
		}
		fv := query.as_f64(v)
		if !math.is_nan(fv) && !math.is_inf(fv, 0) && fv >= 0 && math.trunc(fv) == fv && fv < 9223372036854775808.0 {
			return i64(fv), true
		}
	} else if found && query.type_of(v) == .String {
		s := strings.trim_space(query.text_of(v))
		if iv, ok_i := strconv.parse_i64_of_base(s, 10); ok_i && iv >= 0 {
			return iv, true
		}
	}
	ec.end = .Failed
	ec.err_msg = "LIMIT expects a non-negative integer" if is_limit else "OFFSET expects a non-negative integer"
	return 0, false
}

@(private)
resolve_run_limit_offset :: proc(run: ^Run, s: ^Select_Stmt) -> query.Run_End {
	if s.has_limit {
		v, ok := resolve_limit_param_val(&run.ec, s.limit_param, s.limit, true)
		if !ok {
			run.err_msg = run.ec.err_msg
			return .Failed
		}
		run.eff_limit = v
	}
	if s.has_offset {
		v, ok := resolve_limit_param_val(&run.ec, s.offset_param, s.offset, false)
		if !ok {
			run.err_msg = run.ec.err_msg
			return .Failed
		}
		run.eff_offset = v
	}
	return .Done
}

run_init :: proc(run: ^Run, prog: ^Program, h: ^query.Heap, aux: []Aux_Table = nil, opts := Eval_Options{}) -> query.Run_End {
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
	run.ec.run = run
	run.main_rows.allocator = alloc
	run.out_rows.allocator = alloc
	run.win_inputs.allocator = alloc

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
	if lend := resolve_run_limit_offset(run, s); lend != .Done {
		return lend
	}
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
	destroy_subquery_cache(h, run.subquery_cache)
	run.subquery_cache = nil
	destroy_prepared_joins(h, run.joins)
	group_table_destroy(&run.groups)
	query.value_set_destroy(&run.distinct_set)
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
	for wi in run.win_inputs {
		for rv in wi.tuple { query.release(h, rv) }
		delete(wi.tuple, alloc)
		for av in wi.agg_vals { query.release(h, av) }
		delete(wi.agg_vals, alloc)
	}
	delete(run.win_inputs)
	delete(run.row_scratch, alloc)
	delete(run.select_scratch, alloc)
	delete(run.agg_scratch, alloc)
	run^ = {}
}

@(private)
map_heap_end :: proc "contextless" (h: ^query.Heap) -> query.Run_End {
	if h.tainted {
		return .Tainted
	}
	return .Exceeded if (h.err.kind == .Memory || h.err.kind == .Budget || h.err.kind == .Depth) else .Failed
}
