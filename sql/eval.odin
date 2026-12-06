package sql

import "base:runtime"
import "core:math"
import "stury:lib/core/tape"
import "stury:lib/query"

// Relational SQL evaluator core over `query.Heap` and `query.Value`:
// - Zero-buffer streaming fast path for `.Row_Stream` and `.Row_Stream_With_Aux` (parallel-safe!).
// - Table-valued & scalar embedded `~<lang>(...)` calls via `query.Embed_Provider`.
// - Streaming early-stopping `LIMIT`/`OFFSET` and `max_outputs`.
// - Stable `ORDER BY` with `ASC`/`DESC` and `NULLS FIRST`/`NULLS LAST`.
// - Partial-document pipeline detachment across `Name`/`Index`/`All`/`Slice`/`Descend`.
// Joins, `Shared_Join_Cache`, `UNNEST`, and `LATERAL` live in `join.odin`;
// `GROUP BY`, aggregates, `HAVING`, and `Value_Set` live in `group.odin`.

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

@(private)
Output_Row :: struct {
	val:      query.Value,
	keys:     []query.Value,
	orig_idx: int,
}

@(private)
Cte_Table :: struct {
	rows: [dynamic]query.Value,
}

// Shared capture helper for CTEs, subqueries, LATERAL derived tables, and table-valued `~<lang>` embeds.
@(private)
Row_Capture :: struct {
	h:           ^query.Heap,
	dst:         ^[dynamic]query.Value,
	col_aliases: []string,
	wrap_single: bool, // wrap every emitted value into `{col_aliases[0]: v}` even if object (for table embeds)
	oom:         bool,
	tainted:     bool,
}

@(private)
row_capture_emit :: proc(raw: rawptr, v: query.Value) -> bool {
	c := (^Row_Capture)(raw)
	row := v
	if len(c.col_aliases) > 0 {
		if c.wrap_single && len(c.col_aliases) == 1 {
			obj, ost := query.make_object(c.h, 1)
			if ost != .Ok {
				query.release(c.h, v)
				if c.h.tainted { c.tainted = true } else { c.oom = true }
				return false
			}
			if query.object_put(c.h, &obj, query.text_borrowed(c.col_aliases[0]), v) != .Ok {
				query.release(c.h, obj)
				if c.h.tainted { c.tainted = true } else { c.oom = true }
				return false
			}
			row = obj
		} else if query.type_of(v) == .Object {
			n := query.length_of(c.h, v)
			obj, ost := query.make_object(c.h, max(n, len(c.col_aliases)))
			if ost != .Ok {
				query.release(c.h, v)
				if c.h.tainted { c.tainted = true } else { c.oom = true }
				return false
			}
			cur, cst := query.cursor_open(c.h, v)
			if c.h.tainted || cst != .Ok {
				query.cursor_close(&cur)
				query.release(c.h, obj)
				query.release(c.h, v)
				if c.h.tainted { c.tainted = true } else { c.oom = true }
				return false
			}
			fi := 0
			for {
				fk, fv, more, nst := query.cursor_next(c.h, &cur)
				if c.h.tainted || nst != .Ok {
					query.release(c.h, fk)
					query.release(c.h, fv)
					query.cursor_close(&cur)
					query.release(c.h, obj)
					query.release(c.h, v)
					if c.h.tainted { c.tainted = true } else { c.oom = true }
					return false
				}
				if !more {
					break
				}
				put_k := fk
				if fi < len(c.col_aliases) {
					query.release(c.h, fk)
					put_k = query.text_borrowed(c.col_aliases[fi])
				}
				if query.object_put(c.h, &obj, put_k, fv) != .Ok {
					query.cursor_close(&cur)
					query.release(c.h, obj)
					query.release(c.h, v)
					if c.h.tainted { c.tainted = true } else { c.oom = true }
					return false
				}
				fi += 1
			}
			query.cursor_close(&cur)
			query.release(c.h, v)
			row = obj
		} else if len(c.col_aliases) == 1 {
			obj, ost := query.make_object(c.h, 1)
			if ost != .Ok {
				query.release(c.h, v)
				if c.h.tainted { c.tainted = true } else { c.oom = true }
				return false
			}
			if query.object_put(c.h, &obj, query.text_borrowed(c.col_aliases[0]), v) != .Ok {
				query.release(c.h, obj)
				if c.h.tainted { c.tainted = true } else { c.oom = true }
				return false
			}
			row = obj
		}
	}
	if _, err := append(c.dst, row); err != nil {
		query.release(c.h, row)
		c.oom = true
		return false
	}
	return true
}

@(private = "file")
MAX_TOPK_HEAP :: 16_384

Run :: struct {
	prog:              ^Program,
	h:                 ^query.Heap,
	opts:              Eval_Options,
	ec:                Eval_Ctx,
	aux:               []Aux_Table,
	joins:             []Prepared_Join,
	joins_ready:       bool,
	// Streaming LIMIT/OFFSET & max_outputs counters
	stream_limit:            bool,
	parallel_limit_mode:     bool, // when true, emit raw matching rows (capped at `parallel_limit_cap` if > 0) for coordinator OFFSET/LIMIT drain
	parallel_limit_cap:      i64,
	parallel_worker_emitted: i64,
	limit_reached:           bool, // true when SQL's own LIMIT stopped streaming (distinct from caller `emit() == false`)
	seen_matched:        i64,
	emitted_count:       i64,
	total_emitted:       u64,
	// Bounded top-K max-heap for `ORDER BY ... LIMIT K [OFFSET M]` (no DISTINCT)
	topk_cap:          int,
	topk_defer_select: bool,
	topk_order_safe:   bool,
	order_seq:         int,
	// Streaming GROUP BY / aggregates
	use_groups:        bool,
	groups:            Group_Table,
	// Buffering pipeline state (ORDER BY / DISTINCT / CTE / FROM aux / RIGHT/FULL join)
	deferred_main:     bool,
	main_is_framed:    bool,
	main_rows:         [dynamic]query.Value,
	out_rows:          [dynamic]Output_Row,
	distinct_set:      Value_Set,
	row_scratch:       []query.Value,
	select_scratch:    []query.Value,
	agg_scratch:       []query.Value,
	finished:          bool,
	err_msg:           string, // static error literal only; dynamic errors live in `ec.err_msg`
}

run_error_message :: proc "contextless" (run: ^Run) -> string {
	if run == nil {
		return ""
	}
	return run.err_msg if run.err_msg != "" else run.ec.err_msg
}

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

@(private = "file")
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

@(private = "file")
expr_refs_local_path :: proc(e: ^Expr, depth, max_depth: int) -> bool {
	if e == nil || depth > max_depth {
		return true
	}
	switch e.kind {
	case .Literal, .Param:
		return false
	case .Path:
		return !e.is_outer
	case .Unary, .Is_Null, .Is_Bool, .Cast, .Embed, .Array_Embed, .Exists_Embed:
		return e.a == nil || expr_refs_local_path(e.a, depth + 1, max_depth)
	case .Binary, .Like:
		return expr_refs_local_path(e.a, depth + 1, max_depth) || expr_refs_local_path(e.b, depth + 1, max_depth)
	case .Between:
		return expr_refs_local_path(e.a, depth + 1, max_depth) ||
			expr_refs_local_path(e.b, depth + 1, max_depth) ||
			expr_refs_local_path(e.c, depth + 1, max_depth)
	case .In_List:
		if expr_refs_local_path(e.a, depth + 1, max_depth) { return true }
		for item in e.list {
			if expr_refs_local_path(item, depth + 1, max_depth) { return true }
		}
		return false
	case .Case:
		if expr_refs_local_path(e.a, depth + 1, max_depth) || expr_refs_local_path(e.b, depth + 1, max_depth) {
			return true
		}
		for w in e.whens {
			if expr_refs_local_path(w.cond, depth + 1, max_depth) || expr_refs_local_path(w.then, depth + 1, max_depth) {
				return true
			}
		}
		return false
	case .Call:
		for arg in e.list {
			if expr_refs_local_path(arg, depth + 1, max_depth) { return true }
		}
		return false
	}
	return false
}

// Feeds one document (either a framed record row, an unframed JSON/YAML/CBOR array, or a single object) into `run`.
run_doc :: proc(run: ^Run, root: query.Value, is_framed_row: bool, emit: Emit_Proc, data: rawptr) -> Run_End {
	h := run.h
	run.err_msg = ""
	eval_ctx_destroy_err(&run.ec)
	run.ec.end = .Done
	if h.tainted {
		return .Tainted
	}
	if run.limit_reached {
		return .Stopped
	}
	s := run.prog.stmt

	// Deferred CTE / self-join / FROM-aux / RIGHT-FULL join mode:
	// store detached raw root docs so every CTE/table-ref can navigate its own `tbl.path` cleanly.
	if run.deferred_main {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		run.main_is_framed = is_framed_row
		if uses_main_input(run.prog) {
			dem := plan_for_framing(run.prog, is_framed_row).main
			dv, dst := detach_row_for_pipeline(h, dem, root)
			if dst != .Ok {
				return map_heap_end(h)
			}
			if _, aerr := append(&run.main_rows, dv); aerr != nil {
				query.release(h, dv)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		return .Done
	}

	// Refuse partial framed records up front when one record can expand into >1 tuple inside
	// a stateful streaming pipeline, guaranteeing zero partial commits before taint fallback.
	if is_framed_row && is_stateful_multi_row_pipeline(run.prog) && query.value_has_partial(root) {
		h.tainted = true
		return .Tainted
	}

	if !s.has_from && !is_framed_row {
		return run_row(run, root, emit, data)
	}

	// Table-valued `FROM ~<lang>('...' [, src])` from main input:
	// pass each root document/record directly to the embedded language without unwrapping top-level arrays.
	if s.from.source == .Embed && table_embed_uses_main(s.from) {
		target := query.retain(root)
		if s.from.embed_src != nil && len(s.from.embed_src.path) > 0 {
			next, found, ok := eval_path_on_row(&run.ec, root, s.from.embed_src.path)
			query.release(h, target)
			if !ok {
				return run.ec.end
			}
			if !found || is_sql_null(next) {
				query.release(h, next)
				return .Done
			}
			target = next
		}
		defer query.release(h, target)
		Stream_Embed_Ctx :: struct {
			run:      ^Run,
			emit:     Emit_Proc,
			data:     rawptr,
			wrap_col: string,
			end:      Run_End,
		}
		wrap_col := s.from.col_aliases[0] if len(s.from.col_aliases) == 1 else ""
		sctx := Stream_Embed_Ctx{run = run, emit = emit, data = data, wrap_col = wrap_col, end = .Done}
		scb :: proc(d: rawptr, v: query.Value) -> bool {
			c := (^Stream_Embed_Ctx)(d)
			row := v
			if c.wrap_col != "" {
				obj, ost := query.make_object(c.run.h, 1)
				if ost != .Ok {
					query.release(c.run.h, v)
					c.end = map_heap_end(c.run.h)
					return false
				}
				if query.object_put(c.run.h, &obj, query.text_borrowed(c.wrap_col), v) != .Ok {
					query.release(c.run.h, obj)
					c.end = map_heap_end(c.run.h)
					return false
				}
				row = obj
			}
			end := run_row(c.run, row, c.emit, c.data)
			query.release(c.run.h, row)
			if end != .Done {
				c.end = end
				return false
			}
			return true
		}
		eend := run_embed_program(&run.ec, s.from.embed_idx, target, max_outputs = 0, emit = scb, emit_data = &sctx)
		if sctx.end != .Done {
			return sctx.end
		}
		if eend != .Done && eend != .Stopped {
			return eend
		}
		return .Done
	}

	// Standalone `FROM UNNEST(expr)` streaming directly from root or top-level array rows!
	if s.from.source == .Unnest {
		feed_one_unnest :: proc(run: ^Run, tbl: Table_Ref, row_val: query.Value, emit: Emit_Proc, data: rawptr) -> Run_End {
			h := run.h
			local_row := [1]query.Value{row_val}
			prev_rows := run.ec.rows
			run.ec.rows = local_row[:]
			urows := make([dynamic]query.Value, 0, 8, query.heap_allocator(h))
			defer {
				run.ec.rows = prev_rows
				for ur in urows { query.release(h, ur) }
				delete(urows)
			}
			uend := eval_unnest_rows(&run.ec, tbl, &urows)
			if uend != .Done {
				return uend
			}
			for ur in urows {
				if rend := run_row(run, ur, emit, data); rend != .Done {
					return rend
				}
			}
			return .Done
		}
		if !is_framed_row && query.type_of(root) == .Array && expr_refs_local_path(s.from.unnest_expr, 0, run.ec.max_depth) {
			cur, cst := query.cursor_open(h, root)
			if h.tainted || cst != .Ok {
				query.cursor_close(&cur)
				return .Tainted if h.tainted else map_heap_end(h)
			}
			defer query.cursor_close(&cur)
			for {
				if !tick_step(&run.ec) {
					return run.ec.end
				}
				k, elem, more, nst := query.cursor_next(h, &cur)
				query.release(h, k)
				if h.tainted || nst != .Ok {
					query.release(h, elem)
					return .Tainted if h.tainted else map_heap_end(h)
				}
				if !more {
					break
				}
				end := feed_one_unnest(run, s.from, elem, emit, data)
				query.release(h, elem)
				if end != .Done {
					return end
				}
			}
			return .Done
		}
		return feed_one_unnest(run, s.from, root, emit, data)
	}

	if is_framed_row && len(s.from.path) == 0 {
		return run_row(run, root, emit, data)
	}

	// Navigate optional `FROM input.path` (e.g. `FROM _.orders`).
	target := query.retain(root)
	if len(s.from.path) > 0 {
		next, found, ok := eval_path_on_row(&run.ec, root, s.from.path)
		query.release(h, target)
		if !ok {
			return run.ec.end
		}
		if !found || is_sql_null(next) {
			query.release(h, next)
			return .Done
		}
		target = next
	}
	defer query.release(h, target)

	if h.tainted {
		return .Tainted
	}
	vt := query.type_of(target)
	if vt == .Array {
		// Direct tape-node array walk for complete document arrays: avoids per-row `cursor_next`
		// retain/release churn and binds unique-key `Tabular_Ext` tables for O(1) cached column access.
		if target.kind == .Node {
			d := (^query.Doc_Block)(target.p)
			arr_at := tape.Node_Index(target.n)
			nodes := raw_data(d.doc.nodes)
			arr_node := nodes[arr_at]
			if arr_node.kind == .Array && arr_node.spelling & tape.CONTAINER_PARTIAL == 0 {
				start_at := arr_at + 1
				end_at := arr_at + tape.Node_Index(arr_node.n)
				prev_tab_doc := run.ec.tab_doc
				prev_tab_tbl := run.ec.tab_tbl
				prev_tab_end := run.ec.tab_end
				defer {
					run.ec.tab_doc = prev_tab_doc
					run.ec.tab_tbl = prev_tab_tbl
					run.ec.tab_end = prev_tab_end
					run.ec.tab_cache_n = 0
				}
				if d.doc.ext != nil {
					if tab_ext, is_tab := &d.doc.ext.format.(tape.Tabular_Ext); is_tab {
						for tbl in tab_ext.tables {
							if tbl.node == arr_at {
								start_at = tbl.first_row
								if bool(tbl.unique_keys) && tbl.keys_n > 0 && d.doc.partial == nil {
									run.ec.tab_doc = d
									run.ec.tab_tbl = tbl
									run.ec.tab_end = end_at
									run.ec.tab_cache_n = 0
								}
								break
							}
						}
					}
				}
				need_buf := !run.use_groups && !run.stream_limit && (s.is_distinct || len(s.order_by) > 0)
				no_joins := len(s.joins) == 0
				for at := start_at; at < end_at; {
					if run.limit_reached {
						return .Stopped
					}
					if h.tainted {
						return .Tainted
					}
					if !tick_step(&run.ec) {
						return run.ec.end
					}
					elem_node := nodes[at]
					next_at := at + (tape.Node_Index(elem_node.n) if elem_node.kind > .Plain else 1)
					end: Run_End
					if elem_node.kind >= .Array {
						// Container node: `target` already keeps `d` alive for the whole loop.
						run.row_scratch[0] = {p = d, n = u32(at), kind = .Node, held = true}
						if no_joins {
							end = process_joined_tuple(run, s, run.row_scratch[:1], need_buf, emit, data)
						} else {
							end = expand_joins(run, s, nil, run.joins, 0, run.row_scratch[:s.table_count], need_buf, emit, data)
						}
					} else {
						elem, est := query.node_at(h, d, at)
						if est != .Ok {
							return map_heap_end(h)
						}
						run.row_scratch[0] = elem
						if no_joins {
							end = process_joined_tuple(run, s, run.row_scratch[:1], need_buf, emit, data)
						} else {
							end = expand_joins(run, s, nil, run.joins, 0, run.row_scratch[:s.table_count], need_buf, emit, data)
						}
						query.release(h, elem)
					}
					if end != .Done {
						return end
					}
					at = next_at
				}
				return .Done
			}
		}

		cur, cst := query.cursor_open(h, target)
		if h.tainted || cst != .Ok {
			query.cursor_close(&cur)
			return .Tainted if h.tainted else map_heap_end(h)
		}
		defer query.cursor_close(&cur)
		for {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			k, elem, more, nst := query.cursor_next(h, &cur)
			query.release(h, k)
			if h.tainted || nst != .Ok {
				query.release(h, elem)
				return .Tainted if h.tainted else map_heap_end(h)
			}
			if !more {
				break
			}
			end := run_row(run, elem, emit, data)
			query.release(h, elem)
			if end != .Done {
				return end
			}
		}
		return .Done
	}
	if vt == .Absent {
		return .Done
	}
	return run_row(run, target, emit, data)
}

// Feeds a single input row from the main source into `run`.
run_row :: proc(run: ^Run, row: query.Value, emit: Emit_Proc, data: rawptr) -> Run_End {
	h := run.h
	run.err_msg = ""
	eval_ctx_destroy_err(&run.ec)
	run.ec.end = .Done
	if h.tainted {
		return .Tainted
	}
	if run.limit_reached {
		return .Stopped
	}
	if !tick_step(&run.ec) {
		return run.ec.end
	}

	if run.deferred_main {
		run.main_is_framed = true
		if uses_main_input(run.prog) {
			dem := run.prog.plan.main
			dv, dst := detach_row_for_pipeline(h, dem, row)
			if dst != .Ok {
				return map_heap_end(h)
			}
			if _, aerr := append(&run.main_rows, dv); aerr != nil {
				query.release(h, dv)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		return .Done
	}

	s := run.prog.stmt
	run.row_scratch[0] = row
	need_buf := !run.use_groups && !run.stream_limit && (s.is_distinct || len(s.order_by) > 0)

	if len(s.joins) == 0 {
		return process_joined_tuple(run, s, run.row_scratch[:1], need_buf, emit, data)
	}

	return expand_joins(run, s, nil, run.joins, 0, run.row_scratch[:s.table_count], need_buf, emit, data)
}

// Finalizes any grouped/sorted/distinct/CTE pipeline and emits all remaining rows.
run_finish :: proc(run: ^Run, emit: Emit_Proc, data: rawptr) -> Run_End {
	if run == nil || run.finished {
		return .Done
	}
	run.finished = true
	h := run.h
	if h.tainted {
		return .Tainted
	}
	if run.limit_reached {
		return .Done
	}
	s := run.prog.stmt

	if run.deferred_main {
		return exec_deferred_query(run, emit, data)
	}
	if run.prog.exec_mode != .Pipeline || run.stream_limit {
		return .Done
	}
	if run.use_groups {
		return finalize_groups_and_emit(run, s, &run.groups, emit, data)
	}
	return finalize_output_rows(run, s, &run.out_rows, emit, data)
}

// ---- Row / Pipeline Processing ----

@(private)
process_joined_tuple :: proc(run: ^Run, s: ^Select_Stmt, tuple: []query.Value, need_buf: bool, emit: Emit_Proc, data: rawptr) -> Run_End {
	if !tick_step(&run.ec) {
		return run.ec.end
	}
	run.ec.rows = tuple
	run.ec.agg_vals = nil
	run.ec.select_vals = nil

	if s.where_expr != nil {
		tb, ok := eval_predicate(&run.ec, s.where_expr)
		if !ok {
			return run.ec.end
		}
		if tb != .True {
			return .Done
		}
	}

	if run.use_groups {
		return group_table_feed(run, s, &run.groups, tuple)
	}

	if run.stream_limit {
		if run.parallel_limit_mode {
			if run.parallel_limit_cap > 0 && run.parallel_worker_emitted >= run.parallel_limit_cap {
				return .Stopped
			}
			out_val, ok := build_select_row(run, s, tuple, nil, nil)
			if !ok {
				return run.ec.end
			}
			if run.h.tainted || query.value_has_partial(out_val) {
				query.release(run.h, out_val)
				run.h.tainted = true
				return .Tainted
			}
			if end := emit_checked(run, out_val, emit, data); end != .Done {
				return end
			}
			run.parallel_worker_emitted += 1
			if run.parallel_limit_cap > 0 && run.parallel_worker_emitted >= run.parallel_limit_cap {
				return .Stopped
			}
			return .Done
		}
		if s.has_limit && (s.limit == 0 || run.emitted_count >= s.limit) {
			run.limit_reached = true
			return .Stopped
		}
		if s.has_offset && run.seen_matched < s.offset {
			run.seen_matched += 1
			return .Done
		}
		out_val, ok := build_select_row(run, s, tuple, nil, nil)
		if !ok {
			return run.ec.end
		}
		if run.h.tainted || query.value_has_partial(out_val) {
			query.release(run.h, out_val)
			run.h.tainted = true
			return .Tainted
		}
		run.seen_matched += 1
		if end := emit_checked(run, out_val, emit, data); end != .Done {
			return end
		}
		run.emitted_count += 1
		if s.has_limit && run.emitted_count >= s.limit {
			run.limit_reached = true
			return .Stopped
		}
		return .Done
	}

	if !need_buf {
		out_val, ok := build_select_row(run, s, tuple, nil, nil)
		if !ok {
			return run.ec.end
		}
		return emit_checked(run, out_val, emit, data)
	}

	return buffer_output_row(run, s, tuple, nil, &run.out_rows)
}

@(private)
emit_checked :: #force_inline proc(run: ^Run, val: query.Value, emit: Emit_Proc, data: rawptr) -> Run_End {
	h := run.h
	if h.tainted || query.value_has_partial(val) {
		query.release(h, val)
		h.tainted = true
		return .Tainted
	}
	cont := emit(data, val)
	if h.tainted {
		return .Tainted
	}
	run.total_emitted += 1
	if run.opts.max_outputs > 0 && run.total_emitted >= run.opts.max_outputs {
		return .Stopped
	}
	return .Done if cont else .Stopped
}

@(private = "file")
scalar_star_key :: proc "contextless" (tbl: Table_Ref) -> string {
	if tbl.has_alias && tbl.alias != "" {
		return tbl.alias
	}
	if tbl.source == .Unnest {
		return "unnest"
	}
	return "value"
}

// Builds the output row object for `s.items` (reusing already-populated non-`.Absent` entries in `out_select_vals`).
@(private)
build_select_row :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	tuple: []query.Value,
	agg_vals: []query.Value,
	out_select_vals: []query.Value,
) -> (res: query.Value, ok: bool) {
	h := run.h
	// Zero-copy fast path for `SELECT *` with no joins!
	if len(s.items) == 1 && s.items[0].kind == .Star && len(tuple) == 1 && out_select_vals == nil {
		row := tuple[0]
		if query.type_of(row) == .Object {
			return query.retain(row), true
		}
		obj, ost := query.make_object(h, 1)
		if ost != .Ok {
			_, _ = ec_fail_heap(&run.ec)
			return query.ABSENT, false
		}
		key := scalar_star_key(s.from)
		if query.object_put(h, &obj, query.text_borrowed(key), query.retain(row)) != .Ok {
			query.release(h, obj)
			_, _ = ec_fail_heap(&run.ec)
			return query.ABSENT, false
		}
		return obj, true
	}

	run.ec.rows = tuple
	run.ec.agg_vals = agg_vals
	run.ec.select_vals = nil

	obj, ost := query.make_object(h, len(s.items))
	if ost != .Ok {
		_, _ = ec_fail_heap(&run.ec)
		return query.ABSENT, false
	}
	defer if !ok {
		query.release(h, obj)
	}

	single_from := len(s.joins) == 0
	for item, i in s.items {
		switch item.kind {
		case .Star:
			for row, ti in tuple {
				tbl := stmt_table_at(s, ti)
				using_skip: []string
				if ti > 0 && ti - 1 < len(s.joins) {
					using_skip = s.joins[ti - 1].using_cols
				}
				if !copy_table_star_members(h, &obj, row, tbl, &run.ec, using_skip, single_from) {
					return query.ABSENT, false
				}
			}
			if out_select_vals != nil {
				out_select_vals[i] = query.NULL
			}
		case .Table_Star:
			if item.table_idx >= 0 && item.table_idx < len(tuple) {
				tbl := stmt_table_at(s, item.table_idx)
				if !copy_table_star_members(h, &obj, tuple[item.table_idx], tbl, &run.ec, nil, single_from) {
					return query.ABSENT, false
				}
			}
			if out_select_vals != nil {
				out_select_vals[i] = query.NULL
			}
		case .Expr:
			v: query.Value
			if out_select_vals != nil && out_select_vals[i].kind != .Absent {
				v = query.retain(out_select_vals[i])
			} else {
				vok: bool
				v, vok = eval_expr(&run.ec, item.expr)
				if !vok {
					return query.ABSENT, false
				}
				if v.kind == .Absent {
					v = query.NULL
				}
				if out_select_vals != nil {
					out_select_vals[i] = query.retain(v)
				}
			}
			// `item.alias` lives in `prog.arena` and outlives the run -> zero-alloc borrowed key!
			if query.object_put(h, &obj, query.text_borrowed(item.alias), v) != .Ok {
				_, _ = ec_fail_heap(&run.ec)
				return query.ABSENT, false
			}
		}
	}
	return obj, true
}

@(private = "file")
copy_table_star_members :: proc(
	h: ^query.Heap,
	dst: ^query.Value,
	src: query.Value,
	tbl: Table_Ref,
	ec: ^Eval_Ctx,
	skip_existing: []string = nil,
	single_from := false,
) -> bool {
	if is_sql_null(src) {
		// Preserve null scalar rows consistently with the single-table fast path (and unmatched LEFT JOIN UNNEST).
		if single_from || (tbl.source == .Unnest && len(tbl.col_aliases) == 0 && !tbl.with_ordinality) {
			if query.object_put(h, dst, query.text_borrowed(scalar_star_key(tbl)), query.NULL) != .Ok {
				_, _ = ec_fail_heap(ec)
				return false
			}
		}
		return true
	}
	if query.type_of(src) != .Object {
		// Scalar/array row (e.g. `UNNEST(o.tags) AS tag` or scalar table embed): emit `{key: src}` instead of dropping!
		if query.object_put(h, dst, query.text_borrowed(scalar_star_key(tbl)), query.retain(src)) != .Ok {
			_, _ = ec_fail_heap(ec)
			return false
		}
		return true
	}
	cur, cst := query.cursor_open(h, src)
	if h.tainted || cst != .Ok {
		query.cursor_close(&cur)
		_, _ = ec_fail_heap(ec)
		return false
	}
	defer query.cursor_close(&cur)
	for {
		k, v, more, nst := query.cursor_next(h, &cur)
		if h.tainted || nst != .Ok {
			query.release(h, k)
			query.release(h, v)
			_, _ = ec_fail_heap(ec)
			return false
		}
		if !more {
			break
		}
		if len(skip_existing) > 0 && in_name_list(skip_existing, query.text_of(k)) {
			existing, est := query.member(h, dst^, query.text_of(k))
			if est == .Ok {
				keep_existing := !is_sql_null(existing)
				query.release(h, existing)
				if keep_existing {
					query.release(h, k)
					query.release(h, v)
					continue
				}
			}
		}
		if query.object_put(h, dst, k, v) != .Ok {
			_, _ = ec_fail_heap(ec)
			return false
		}
	}
	return true
}

// ---- Table Row Materialization (CTEs, Main, Aux, Subqueries, Unnest, Embeds) ----

@(private = "file")
lookup_aux_value :: proc(run: ^Run, name: string) -> (query.Value, bool) {
	for a in run.aux {
		if a.name == name {
			return a.value, true
		}
	}
	// Prefer explicit `--with` / URI aux entries (`pv.is_aux`) over lexical `$var` / arg-2 bindings.
	for pv in run.opts.params {
		if pv.is_aux && pv.name == name {
			return pv.value, true
		}
	}
	for pv in run.opts.params {
		if !pv.is_aux && pv.name == name {
			return pv.value, true
		}
	}
	return query.ABSENT, false
}

@(private)
run_table_embed_on_value :: proc(run: ^Run, tbl: Table_Ref, base: query.Value, out: ^[dynamic]query.Value) -> Run_End {
	h := run.h
	src_in := query.retain(base)
	if tbl.embed_src != nil && len(tbl.embed_src.path) > 0 {
		next, ok_p, ok_e := eval_path_on_row(&run.ec, base, tbl.embed_src.path)
		query.release(h, src_in)
		if !ok_e { return run.ec.end }
		if !ok_p || is_sql_null(next) { query.release(h, next); return .Done }
		src_in = next
	}
	defer query.release(h, src_in)
	rcap := Row_Capture{
		h           = h,
		dst         = out,
		col_aliases = tbl.col_aliases if len(tbl.col_aliases) == 1 else nil,
		wrap_single = len(tbl.col_aliases) == 1,
	}
	eend := run_embed_program(&run.ec, tbl.embed_idx, src_in, max_outputs = 0, emit = row_capture_emit, emit_data = &rcap)
	if h.tainted || rcap.tainted {
		return .Tainted
	}
	if rcap.oom {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	if eend != .Done && eend != .Stopped {
		return eend
	}
	return .Done
}

@(private)
collect_table_rows :: proc(
	run: ^Run,
	tbl: Table_Ref,
	ctes: []Cte_Table,
	out: ^[dynamic]query.Value,
) -> Run_End {
	h := run.h
	switch tbl.source {
	case .Cte:
		if tbl.cte_idx >= 0 && tbl.cte_idx < len(ctes) {
			for r in ctes[tbl.cte_idx].rows {
				if !tick_step(&run.ec) {
					return run.ec.end
				}
				if _, aerr := append(out, query.retain(r)); aerr != nil {
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			}
		}
		return .Done

	case .Main:
		for mr in run.main_rows {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			target := query.retain(mr)
			if len(tbl.path) > 0 {
				next, ok_p, ok_e := eval_path_on_row(&run.ec, mr, tbl.path)
				query.release(h, target)
				if !ok_e {
					return run.ec.end
				}
				if !ok_p || is_sql_null(next) {
					query.release(h, next)
					continue
				}
				target = next
			}
			unwrap_arr := (!run.main_is_framed || len(tbl.path) > 0) && query.type_of(target) == .Array
			if unwrap_arr {
				cur, cst := query.cursor_open(h, target)
				if h.tainted || cst != .Ok {
					query.cursor_close(&cur)
					query.release(h, target)
					return .Tainted if h.tainted else map_heap_end(h)
				}
				for {
					if !tick_step(&run.ec) {
						query.cursor_close(&cur)
						query.release(h, target)
						return run.ec.end
					}
					k, elem, more, nst := query.cursor_next(h, &cur)
					query.release(h, k)
					if h.tainted || nst != .Ok {
						query.release(h, elem)
						query.cursor_close(&cur)
						query.release(h, target)
						return .Tainted if h.tainted else map_heap_end(h)
					}
					if !more {
						break
					}
					if _, aerr := append(out, elem); aerr != nil {
						query.release(h, elem)
						query.cursor_close(&cur)
						query.release(h, target)
						run.err_msg = "memory budget exceeded"
						return .Exceeded
					}
				}
				query.cursor_close(&cur)
				query.release(h, target)
			} else if target.kind != .Absent {
				if _, aerr := append(out, target); aerr != nil {
					query.release(h, target)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			} else {
				query.release(h, target)
			}
		}
		return .Done

	case .Subquery:
		rcap := Row_Capture{h = h, dst = out, col_aliases = tbl.col_aliases}
		sub_outer := run.ec.outer_rows if tbl.is_lateral else nil
		cend := exec_materialized_stmt(run, tbl.subquery, ctes, sub_outer, row_capture_emit, &rcap)
		if h.tainted || rcap.tainted {
			return .Tainted
		}
		if rcap.oom {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		if cend != .Done && cend != .Stopped {
			return cend
		}
		return .Done

	case .Unnest:
		// Standalone `FROM UNNEST(...)` inside a LATERAL subquery evaluates against `outer_rows`;
		// inside a top-level CTE/subquery, evaluates against buffered `main_rows` using a local 1-slot slice
		// so outer `run.row_scratch` is never clobbered.
		prev_rows := run.ec.rows
		prev_aggs := run.ec.agg_vals
		prev_sel := run.ec.select_vals
		run.ec.agg_vals = nil
		run.ec.select_vals = nil
		defer {
			run.ec.rows = prev_rows
			run.ec.agg_vals = prev_aggs
			run.ec.select_vals = prev_sel
		}
		if len(run.ec.outer_rows) > 0 {
			run.ec.rows = nil
			return eval_unnest_rows(&run.ec, tbl, out)
		}
		for mr in run.main_rows {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			if !run.main_is_framed && query.type_of(mr) == .Array && expr_refs_local_path(tbl.unnest_expr, 0, run.ec.max_depth) {
				cur, cst := query.cursor_open(h, mr)
				if h.tainted || cst != .Ok {
					query.cursor_close(&cur)
					return .Tainted if h.tainted else map_heap_end(h)
				}
				for {
					if !tick_step(&run.ec) {
						query.cursor_close(&cur)
						return run.ec.end
					}
					k, elem, more, nst := query.cursor_next(h, &cur)
					query.release(h, k)
					if h.tainted || nst != .Ok {
						query.release(h, elem)
						query.cursor_close(&cur)
						return .Tainted if h.tainted else map_heap_end(h)
					}
					if !more {
						break
					}
					local_row := [1]query.Value{elem}
					run.ec.rows = local_row[:]
					uend := eval_unnest_rows(&run.ec, tbl, out)
					query.release(h, elem)
					if uend != .Done {
						query.cursor_close(&cur)
						return uend
					}
				}
				query.cursor_close(&cur)
			} else {
				local_row := [1]query.Value{mr}
				run.ec.rows = local_row[:]
				if uend := eval_unnest_rows(&run.ec, tbl, out); uend != .Done {
					return uend
				}
			}
		}
		return .Done

	case .Embed:
		if tbl.embed_src == nil || tbl.embed_src.source == .Main {
			for mr in run.main_rows {
				if !tick_step(&run.ec) {
					return run.ec.end
				}
				if rend := run_table_embed_on_value(run, tbl, mr, out); rend != .Done {
					return rend
				}
			}
			return .Done
		}
		if tbl.embed_src.source == .Aux {
			av, found := lookup_aux_value(run, tbl.embed_src.name)
			if !found {
				if tbl.embed_src.is_uri {
					run.err_msg = "unbound external source URI in FROM/JOIN"
					return .Failed
				}
				return .Done
			}
			return run_table_embed_on_value(run, tbl, av, out)
		}
		if tbl.embed_src.source == .Cte && tbl.embed_src.cte_idx >= 0 && tbl.embed_src.cte_idx < len(ctes) {
			arr, ast := query.make_array(h, len(ctes[tbl.embed_src.cte_idx].rows))
			if ast != .Ok { return map_heap_end(h) }
			for cr in ctes[tbl.embed_src.cte_idx].rows {
				if !tick_step(&run.ec) {
					query.release(h, arr)
					return run.ec.end
				}
				if query.append_owned(h, &arr, query.retain(cr)) != .Ok {
					query.release(h, arr)
					return map_heap_end(h)
				}
			}
			defer query.release(h, arr)
			return run_table_embed_on_value(run, tbl, arr, out)
		}
		return .Done

	case .Aux:
		val, found := lookup_aux_value(run, tbl.name)
		if !found {
			if tbl.is_uri {
				run.err_msg = "unbound external source URI in FROM/JOIN"
				return .Failed
			}
			return .Done
		}
		if is_sql_null(val) {
			return .Done
		}
		target := query.retain(val)
		if len(tbl.path) > 0 {
			next, ok_p, ok_e := eval_path_on_row(&run.ec, val, tbl.path)
			query.release(h, target)
			if !ok_e {
				return run.ec.end
			}
			if !ok_p || is_sql_null(next) {
				query.release(h, next)
				return .Done
			}
			target = next
		}
		defer query.release(h, target)
		if query.type_of(target) == .Array {
			cur, cst := query.cursor_open(h, target)
			if h.tainted || cst != .Ok {
				query.cursor_close(&cur)
				return .Tainted if h.tainted else map_heap_end(h)
			}
			defer query.cursor_close(&cur)
			for {
				if !tick_step(&run.ec) {
					return run.ec.end
				}
				k, elem, more, nst := query.cursor_next(h, &cur)
				query.release(h, k)
				if h.tainted || nst != .Ok {
					query.release(h, elem)
					return .Tainted if h.tainted else map_heap_end(h)
				}
				if !more {
					break
				}
				if _, aerr := append(out, elem); aerr != nil {
					query.release(h, elem)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			}
		} else if !is_sql_null(target) {
			if _, aerr := append(out, query.retain(target)); aerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		return .Done
	}
	return .Done
}

// ---- Output Row Buffering, Bounded Top-K Heap, DISTINCT, ORDER BY, LIMIT/OFFSET ----

@(private = "file")
expr_safe_to_defer :: proc(e: ^Expr, depth := 0) -> bool {
	if e == nil {
		return true
	}
	if depth > 16 {
		return false
	}
	#partial switch e.kind {
	case .Literal:
		return e.lit_num_raw == ""
	case .Param:
		return true
	case .Path:
		return e.alias_ref < 0
	}
	return false
}

@(private = "file")
expr_uses_select_alias :: proc(e: ^Expr, depth := 0) -> bool {
	if e == nil || depth > 64 {
		return true
	}
	switch e.kind {
	case .Literal, .Param:
		return false
	case .Path:
		return e.alias_ref >= 0
	case .Unary, .Is_Null, .Is_Bool, .Cast, .Embed, .Array_Embed, .Exists_Embed:
		return expr_uses_select_alias(e.a, depth + 1)
	case .Binary, .Like:
		return expr_uses_select_alias(e.a, depth + 1) || expr_uses_select_alias(e.b, depth + 1)
	case .Between:
		return expr_uses_select_alias(e.a, depth + 1) || expr_uses_select_alias(e.b, depth + 1) || expr_uses_select_alias(e.c, depth + 1)
	case .In_List:
		if expr_uses_select_alias(e.a, depth + 1) { return true }
		for item in e.list {
			if expr_uses_select_alias(item, depth + 1) { return true }
		}
		return false
	case .Case:
		if expr_uses_select_alias(e.a, depth + 1) || expr_uses_select_alias(e.b, depth + 1) { return true }
		for w in e.whens {
			if expr_uses_select_alias(w.cond, depth + 1) || expr_uses_select_alias(w.then, depth + 1) { return true }
		}
		return false
	case .Call:
		for arg in e.list {
			if expr_uses_select_alias(arg, depth + 1) { return true }
		}
		return false
	}
	return true
}

@(private = "file")
configure_topk :: proc(run: ^Run, s: ^Select_Stmt) {
	run.topk_cap = 0
	run.topk_defer_select = false
	run.topk_order_safe = false
	run.order_seq = 0
	if run.use_groups || run.stream_limit || s.is_distinct || len(s.order_by) == 0 || !s.has_limit || s.limit <= 0 {
		return
	}
	off := s.offset if s.has_offset else 0
	if off < 0 || s.limit > MAX_TOPK_HEAP || off > MAX_TOPK_HEAP - s.limit {
		return
	}
	run.topk_cap = int(off + s.limit)

	can_defer := true
	for item in s.items {
		if item.kind == .Expr && !expr_safe_to_defer(item.expr) {
			can_defer = false
			break
		}
	}
	if can_defer {
		for oi in s.order_by {
			if oi.ordinal > 0 || expr_uses_select_alias(oi.expr) {
				can_defer = false
				break
			}
		}
	}
	run.topk_defer_select = can_defer

	order_safe := true
	for i in 1 ..< len(s.order_by) {
		if !expr_safe_to_defer(s.order_by[i].expr) {
			order_safe = false
			break
		}
	}
	run.topk_order_safe = order_safe
}

// Materializes plain numeric `.Node` order keys into inline `.Int`/`.Double` values so comparisons
// never re-parse ASCII numbers; falls back to `query.detach_borrowed` for all other values.
@(private = "file")
detach_order_key :: #force_inline proc(h: ^query.Heap, k: query.Value) -> (res: query.Value, status: query.Status) {
	if k.kind == .Node {
		d := (^query.Doc_Block)(k.p)
		at := tape.Node_Index(k.n)
		t := d.doc.nodes[at]
		#partial switch t.kind {
		case .Null:  return query.NULL, .Ok
		case .False: return query.FALSE, .Ok
		case .True:  return query.TRUE, .Ok
		case .Number:
			if n, nok := tape.node_number(&d.doc, at); nok {
				if n.kind == .Int {
					return query.int_value(i64(n.bits)), .Ok
				}
				if n.kind == .Float {
					f := transmute(f64)n.bits
					is_bin := d.doc.format != nil && .Binary in d.doc.format.caps
					if is_bin {
						if (f > -f64(u64(1) << 53) && f < f64(u64(1) << 53)) || f != math.trunc(f) {
							return query.double_value(f), .Ok
						}
					} else if node_float_is_exact(&d.doc, at) {
						return query.double_value(f), .Ok
					}
				}
			}
		}
	}
	return query.detach_borrowed(h, k)
}

@(private = "file")
tuple_has_partial :: #force_inline proc(tuple: []query.Value) -> bool {
	for v in tuple {
		if query.value_has_partial(v) {
			return true
		}
	}
	return false
}

@(private = "file")
compare_output_rows_stable :: proc(run: ^Run, order_by: []Order_Item, a, b: Output_Row) -> (cmp: int, end: Run_End) {
	c, cend := compare_output_rows(run, order_by, a, b)
	if cend != .Done || c != 0 {
		return c, cend
	}
	return int(a.orig_idx > b.orig_idx) - int(a.orig_idx < b.orig_idx), .Done
}

// Sifts element at `pos` upward in max-heap `heap` (`heap[0]` holds the largest/worst row).
@(private = "file")
topk_sift_up :: proc(run: ^Run, order_by: []Order_Item, heap: []Output_Row, start: int) -> Run_End {
	pos := start
	for pos > 0 {
		parent := (pos - 1) >> 1
		cmp, cend := compare_output_rows_stable(run, order_by, heap[pos], heap[parent])
		if cend != .Done {
			return cend
		}
		if cmp <= 0 {
			break
		}
		heap[pos], heap[parent] = heap[parent], heap[pos]
		pos = parent
	}
	return .Done
}

// Sifts element at `start` downward in max-heap `heap`.
@(private = "file")
topk_sift_down :: proc(run: ^Run, order_by: []Order_Item, heap: []Output_Row, start: int) -> Run_End {
	n := len(heap)
	pos := start
	for {
		left := pos * 2 + 1
		if left >= n {
			break
		}
		best := left
		right := left + 1
		if right < n {
			rcmp, rend := compare_output_rows_stable(run, order_by, heap[right], heap[left])
			if rend != .Done {
				return rend
			}
			if rcmp > 0 {
				best = right
			}
		}
		cmp, cend := compare_output_rows_stable(run, order_by, heap[best], heap[pos])
		if cend != .Done {
			return cend
		}
		if cmp <= 0 {
			break
		}
		heap[pos], heap[best] = heap[best], heap[pos]
		pos = best
	}
	return .Done
}

@(private)
eval_order_keys :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	tuple: []query.Value,
	agg_vals: []query.Value,
	select_vals: []query.Value,
) -> (keys: []query.Value, ok: bool) {
	if len(s.order_by) == 0 {
		return nil, true
	}
	h := run.h
	alloc := query.heap_allocator(h)
	out, err := make([]query.Value, len(s.order_by), alloc)
	if err != nil {
		run.err_msg = "memory budget exceeded"
		run.ec.end = .Exceeded
		return nil, false
	}
	filled := 0
	defer if !ok {
		for i in 0 ..< filled { query.release(h, out[i]) }
		delete(out, alloc)
	}
	run.ec.rows = tuple
	run.ec.agg_vals = agg_vals
	run.ec.select_vals = select_vals
	for oi, i in s.order_by {
		if oi.ordinal > 0 && oi.ordinal <= len(select_vals) {
			out[i] = query.retain(select_vals[oi.ordinal - 1])
			filled = i + 1
			continue
		}
		kv, kok := eval_expr(&run.ec, oi.expr)
		if !kok {
			return nil, false
		}
		if kv.kind == .Absent {
			kv = query.NULL
		}
		out[i] = kv
		filled = i + 1
	}
	return out, true
}

@(private = "file")
buffer_output_row :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	tuple: []query.Value,
	agg_vals: []query.Value,
	dst: ^[dynamic]Output_Row,
) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	// Fast key-first pruning when the bounded top-K max-heap is full and `SELECT` projection can be deferred.
	if run.topk_cap > 0 && len(dst^) == run.topk_cap && run.topk_defer_select && !run.ec.has_steps && !tuple_has_partial(tuple) {
		seq := run.order_seq
		run.order_seq += 1

		nk := len(s.order_by)
		stack_keys: [8]query.Value
		heap_keys: []query.Value
		kbuf: []query.Value
		if nk <= len(stack_keys) {
			kbuf = stack_keys[:nk]
		} else {
			hk, hkerr := make([]query.Value, nk, alloc)
			if hkerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			heap_keys = hk
			kbuf = hk
		}
		filled := 0
		defer {
			for i in 0 ..< filled {
				query.release(h, kbuf[i])
			}
			if heap_keys != nil {
				delete(heap_keys, alloc)
			}
		}

		run.ec.rows = tuple
		run.ec.agg_vals = agg_vals
		run.ec.select_vals = nil

		// Evaluate key 0 first; when remaining order keys are pure, reject immediately if key 0 is strictly worse than `dst[0]`.
		oi0 := s.order_by[0]
		k0, k0_ok := eval_expr(&run.ec, oi0.expr)
		if !k0_ok {
			return run.ec.end
		}
		if k0.kind == .Absent {
			k0 = query.NULL
		}
		kbuf[0] = k0
		filled = 1

		c0, st0 := sql_order_compare(h, k0, dst[0].keys[0], oi0.desc, oi0.nulls_first)
		if st0 != .Ok {
			return map_heap_end(h)
		}
		if c0 > 0 && (nk == 1 || run.topk_order_safe) {
			return .Done
		}
		if c0 == 0 && nk == 1 {
			// Exact tie with `dst[0]` and `seq > dst[0].orig_idx` -> strictly worse.
			return .Done
		}

		cmp := c0
		for ki in 1 ..< nk {
			oi := s.order_by[ki]
			kv, kok := eval_expr(&run.ec, oi.expr)
			if !kok {
				return run.ec.end
			}
			if kv.kind == .Absent {
				kv = query.NULL
			}
			kbuf[ki] = kv
			filled = ki + 1
			if cmp == 0 {
				ck, stk := sql_order_compare(h, kv, dst[0].keys[ki], oi.desc, oi.nulls_first)
				if stk != .Ok {
					return map_heap_end(h)
				}
				cmp = ck
				if cmp > 0 && run.topk_order_safe {
					return .Done
				}
			}
		}
		// Candidate enters the top-K heap only if strictly better than `dst[0]` (ties have `seq > dst[0].orig_idx`).
		if cmp >= 0 {
			return .Done
		}

		out_val, bok := build_select_row(run, s, tuple, agg_vals, nil)
		if !bok {
			return run.ec.end
		}
		dov, dov_st := query.detach_borrowed(h, out_val)
		query.release(h, out_val)
		if dov_st != .Ok {
			return map_heap_end(h)
		}
		out_val = dov

		// Detach keys into `kbuf` before replacing `dst[0]` (reusing `dst[0].keys` slice!).
		for ki in 0 ..< nk {
			dk, dk_st := detach_order_key(h, kbuf[ki])
			query.release(h, kbuf[ki])
			if dk_st != .Ok {
				kbuf[ki] = query.ABSENT
				query.release(h, out_val)
				return map_heap_end(h)
			}
			kbuf[ki] = dk
		}

		// Move `out_val` and `kbuf` into `dst[0]`, releasing old `dst[0]` contents.
		query.release(h, dst[0].val)
		for ki in 0 ..< nk {
			query.release(h, dst[0].keys[ki])
			dst[0].keys[ki] = kbuf[ki]
			kbuf[ki] = query.ABSENT
		}
		filled = 0
		dst[0].val = out_val
		dst[0].orig_idx = seq
		return topk_sift_down(run, s.order_by, dst[:], 0)
	}

	sel_vals := run.select_scratch
	for i in 0 ..< len(sel_vals) {
		sel_vals[i] = query.ABSENT
	}
	defer for i in 0 ..< len(sel_vals) {
		query.release(h, sel_vals[i])
		sel_vals[i] = query.ABSENT
	}

	out_val, bok := build_select_row(run, s, tuple, agg_vals, sel_vals if len(s.order_by) > 0 else nil)
	if !bok {
		return run.ec.end
	}
	dov, dov_st := query.detach_borrowed(h, out_val)
	query.release(h, out_val)
	if dov_st != .Ok {
		return map_heap_end(h)
	}
	out_val = dov
	if s.is_distinct && len(s.order_by) == 0 {
		if run.distinct_set.h == nil {
			value_set_init(&run.distinct_set, h)
		}
		added, st := value_set_insert(&run.distinct_set, out_val)
		if st != .Ok {
			query.release(h, out_val)
			return map_heap_end(h)
		}
		if !added {
			query.release(h, out_val)
			return .Done
		}
	}

	keys, kok := eval_order_keys(run, s, tuple, agg_vals, sel_vals)
	if !kok {
		query.release(h, out_val)
		return run.ec.end
	}
	for ki in 0 ..< len(keys) {
		dk, dst_st := detach_order_key(h, keys[ki])
		query.release(h, keys[ki])
		if dst_st != .Ok {
			keys[ki] = query.ABSENT
			query.release(h, out_val)
			for k in keys { query.release(h, k) }
			delete(keys, alloc)
			return map_heap_end(h)
		}
		keys[ki] = dk
	}

	if run.topk_cap > 0 {
		seq := run.order_seq
		run.order_seq += 1
		cand := Output_Row{val = out_val, keys = keys, orig_idx = seq}
		if len(dst^) < run.topk_cap {
			if cap(dst^) == 0 {
				if rerr := reserve(dst, min(run.topk_cap, 256)); rerr != nil {
					query.release(h, out_val)
					for k in keys { query.release(h, k) }
					delete(keys, alloc)
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
			}
			if _, aerr := append(dst, cand); aerr != nil {
				query.release(h, out_val)
				for k in keys { query.release(h, k) }
				delete(keys, alloc)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			return topk_sift_up(run, s.order_by, dst[:], len(dst^) - 1)
		}
		cmp, cend := compare_output_rows_stable(run, s.order_by, cand, dst[0])
		if cend != .Done {
			query.release(h, out_val)
			for k in keys { query.release(h, k) }
			delete(keys, alloc)
			return cend
		}
		if cmp >= 0 {
			query.release(h, out_val)
			for k in keys { query.release(h, k) }
			delete(keys, alloc)
			return .Done
		}
		query.release(h, dst[0].val)
		for k in dst[0].keys { query.release(h, k) }
		delete(dst[0].keys, alloc)
		dst[0] = cand
		return topk_sift_down(run, s.order_by, dst[:], 0)
	}

	if _, aerr := append(dst, Output_Row{val = out_val, keys = keys, orig_idx = len(dst^)}); aerr != nil {
		query.release(h, out_val)
		for k in keys { query.release(h, k) }
		delete(keys, alloc)
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	return .Done
}

@(private = "file")
compare_output_rows :: proc(run: ^Run, order_by: []Order_Item, a, b: Output_Row) -> (cmp: int, end: Run_End) {
	if !tick_step(&run.ec) {
		return 0, run.ec.end
	}
	for oi, ki in order_by {
		c, st := sql_order_compare(run.h, a.keys[ki], b.keys[ki], oi.desc, oi.nulls_first)
		if st != .Ok {
			return 0, map_heap_end(run.h)
		}
		if c != 0 {
			return c, .Done
		}
	}
	return 0, .Done
}

@(private)
finalize_output_rows :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	rows: ^[dynamic]Output_Row,
	emit: Emit_Proc,
	data: rawptr,
) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	if s.is_distinct && (len(s.order_by) > 0 || run.use_groups || run.deferred_main) {
		dset: Value_Set
		value_set_init(&dset, h)
		defer value_set_destroy(&dset)
		write_i := 0
		for i in 0 ..< len(rows^) {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			added, st := value_set_insert(&dset, rows[i].val)
			if st != .Ok {
				return map_heap_end(h)
			}
			if added {
				if write_i != i {
					rows[write_i] = rows[i]
					rows[i] = {}
				}
				write_i += 1
			} else {
				query.release(h, rows[i].val)
				for k in rows[i].keys { query.release(h, k) }
				delete(rows[i].keys, alloc)
				rows[i] = {}
			}
		}
		resize(rows, write_i)
	}

	n := len(rows^)
	order: []int
	tmp_order: []int
	defer {
		delete(order, alloc)
		delete(tmp_order, alloc)
	}
	if len(s.order_by) > 0 && n > 1 {
		// Stable iterative bottom-up merge sort over row indices with immediate abort on budget/comparison errors.
		ord, oerr := make([]int, n, alloc)
		if oerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		order = ord
		tmp, terr := make([]int, n, alloc)
		if terr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		tmp_order = tmp
		for i in 0 ..< n {
			order[i] = i
		}
		src, dst := order, tmp_order
		for width := 1; width < n; width *= 2 {
			for lo_i := 0; lo_i < n; lo_i += 2 * width {
				mid := min(lo_i + width, n)
				hi_i := min(lo_i + 2 * width, n)
				i, j, k := lo_i, mid, lo_i
				for i < mid && j < hi_i {
					cmp: int
					cend: Run_End
					if run.topk_cap > 0 {
						cmp, cend = compare_output_rows_stable(run, s.order_by, rows[src[j]], rows[src[i]])
					} else {
						cmp, cend = compare_output_rows(run, s.order_by, rows[src[j]], rows[src[i]])
					}
					if cend != .Done {
						return cend
					}
					if cmp < 0 {
						dst[k], j = src[j], j + 1
					} else {
						dst[k], i = src[i], i + 1
					}
					k += 1
				}
				for ; i < mid; i += 1 { dst[k] = src[i]; k += 1 }
				for ; j < hi_i; j += 1 { dst[k] = src[j]; k += 1 }
			}
			src, dst = dst, src
		}
		if raw_data(src) != raw_data(order) {
			copy(order, src)
		}
	}

	lo := int(min(s.offset, i64(n))) if s.has_offset else 0
	hi := n
	if s.has_limit {
		hi = min(hi, lo + int(min(s.limit, i64(n - lo))))
	}
	for i in lo ..< hi {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		idx := order[i] if len(order) > 0 else i
		val := rows[idx].val
		rows[idx].val = query.ABSENT
		if end := emit_checked(run, val, emit, data); end != .Done {
			return end
		}
	}
	return .Done
}

// ---- Deferred CTE / FROM-aux / Self-Join Execution ----

@(private = "file")
exec_deferred_query :: proc(run: ^Run, emit: Emit_Proc, data: rawptr) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	s := run.prog.stmt

	ctes := make([]Cte_Table, len(s.ctes), alloc)
	if ctes == nil && len(s.ctes) > 0 {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer {
		for &ct in ctes {
			for r in ct.rows { query.release(h, r) }
			delete(ct.rows)
		}
		delete(ctes, alloc)
	}

	for cte, ci in s.ctes {
		ctes[ci].rows.allocator = alloc
		rcap := Row_Capture{h = h, dst = &ctes[ci].rows}
		cend := exec_materialized_stmt(run, cte.query, ctes[:ci], nil, row_capture_emit, &rcap)
		if h.tainted || rcap.tainted {
			return .Tainted
		}
		if rcap.oom {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		if cend != .Done && cend != .Stopped {
			return cend
		}
	}

	return exec_materialized_stmt(run, s, ctes, nil, emit, data)
}

@(private)
exec_materialized_stmt :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	ctes: []Cte_Table,
	outer_rows: []query.Value,
	emit: Emit_Proc,
	data: rawptr,
) -> Run_End {
	h := run.h
	alloc := query.heap_allocator(h)

	prev_outer := run.ec.outer_rows
	run.ec.outer_rows = outer_rows
	defer run.ec.outer_rows = prev_outer

	// Support CTEs local to a derived subquery, extending outer `ctes` (matching `resolve.odin`).
	local_ctes := ctes
	owned_ctes: []Cte_Table
	combined_ctes: []Cte_Table
	defer {
		if len(owned_ctes) > 0 {
			for &ct in owned_ctes {
				for r in ct.rows { query.release(h, r) }
				delete(ct.rows)
			}
			delete(owned_ctes, alloc)
		}
		delete(combined_ctes, alloc)
	}
	if len(s.ctes) > 0 && s != run.prog.stmt {
		oc, cerr := make([]Cte_Table, len(s.ctes), alloc)
		if cerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		owned_ctes = oc
		comb, ccerr := make([]Cte_Table, len(ctes) + len(s.ctes), alloc)
		if ccerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		combined_ctes = comb
		copy(combined_ctes[:len(ctes)], ctes)
		for cte, ci in s.ctes {
			owned_ctes[ci].rows.allocator = alloc
			rcap := Row_Capture{h = h, dst = &owned_ctes[ci].rows}
			cend := exec_materialized_stmt(run, cte.query, combined_ctes[:len(ctes) + ci], nil, row_capture_emit, &rcap)
			if h.tainted || rcap.tainted {
				return .Tainted
			}
			if rcap.oom {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			if cend != .Done && cend != .Stopped {
				return cend
			}
			combined_ctes[len(ctes) + ci] = owned_ctes[ci]
		}
		local_ctes = combined_ctes
	}

	left_rows := make([dynamic]query.Value, 0, 32, alloc)
	defer {
		for r in left_rows { query.release(h, r) }
		delete(left_rows)
	}
	if !s.has_from {
		if _, aerr := append(&left_rows, query.NULL); aerr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	} else {
		cend := collect_table_rows(run, s.from, local_ctes, &left_rows)
		if cend != .Done {
			return cend
		}
	}

	pjoins: []Prepared_Join
	if jend := prepare_stmt_joins(run, s, local_ctes, nil, &pjoins); jend != .Done {
		return jend
	}
	defer destroy_prepared_joins(h, pjoins)

	sub_uses_groups := s.has_aggregates || len(s.group_by) > 0 || s.having != nil
	sub := Run{
		prog           = run.prog,
		h              = h,
		opts           = run.opts,
		aux            = run.aux,
		main_rows      = run.main_rows, // borrowed read-only view for nested `.Main` / LATERAL subqueries
		main_is_framed = run.main_is_framed,
		use_groups     = sub_uses_groups,
		stream_limit   = !sub_uses_groups && !s.is_distinct && len(s.order_by) == 0 && (s.has_limit || s.has_offset),
	}
	if s != run.prog.stmt {
		sub.opts.max_outputs = 0
	}
	sub.ec = run.ec
	sub.ec.outer_rows = outer_rows
	sub.out_rows.allocator = alloc
	configure_topk(&sub, s)
	defer {
		run.ec = sub.ec
		run.ec.outer_rows = prev_outer
		if sub.err_msg != "" { run.err_msg = sub.err_msg }
		group_table_destroy(&sub.groups)
		value_set_destroy(&sub.distinct_set)
		for &orow in sub.out_rows {
			query.release(h, orow.val)
			for k in orow.keys { query.release(h, k) }
			delete(orow.keys, alloc)
		}
		delete(sub.out_rows)
		delete(sub.row_scratch, alloc)
		delete(sub.select_scratch, alloc)
		delete(sub.agg_scratch, alloc)
	}

	if sub.use_groups {
		group_table_init(&sub.groups, h)
	}
	rb, e1 := make([]query.Value, max(s.table_count, 1), alloc)
	sb, e2 := make([]query.Value, len(s.items), alloc)
	ab: []query.Value
	e3: runtime.Allocator_Error
	if len(s.aggregates) > 0 {
		ab, e3 = make([]query.Value, len(s.aggregates), alloc)
	}
	sub.row_scratch, sub.select_scratch, sub.agg_scratch = rb, sb, ab
	if e1 != nil || e2 != nil || e3 != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}

	need_buf := !sub.use_groups && !sub.stream_limit && (s.is_distinct || len(s.order_by) > 0)
	// Phase 1: expand every left row through all joins (recording `right_matched` for RIGHT/FULL joins).
	for row in left_rows {
		if !tick_step(&sub.ec) {
			return sub.ec.end
		}
		sub.row_scratch[0] = row
		end: Run_End
		if len(s.joins) == 0 {
			end = process_joined_tuple(&sub, s, sub.row_scratch[:1], need_buf, emit, data)
		} else {
			end = expand_joins(&sub, s, local_ctes, pjoins, 0, sub.row_scratch[:s.table_count], need_buf, emit, data)
		}
		if end != .Done {
			if end == .Stopped && sub.limit_reached {
				return .Done
			}
			return end
		}
	}

	// Phase 2: emit unmatched right rows for any `RIGHT [OUTER]` or `FULL [OUTER]` join!
	for j, ji in s.joins {
		if j.kind != .Right && j.kind != .Full {
			continue
		}
		pj := &pjoins[ji]
		for k in 0 ..= ji {
			sub.row_scratch[k] = query.NULL
		}
		for r, ri in pj.rows {
			if !tick_step(&sub.ec) {
				return sub.ec.end
			}
			if ri < len(pj.right_matched) && pj.right_matched[ri] {
				continue
			}
			sub.row_scratch[ji + 1] = r
			if end := expand_joins(&sub, s, local_ctes, pjoins, ji + 1, sub.row_scratch[:s.table_count], need_buf, emit, data); end != .Done {
				if end == .Stopped && sub.limit_reached {
					return .Done
				}
				return end
			}
		}
	}

	if sub.use_groups {
		return finalize_groups_and_emit(&sub, s, &sub.groups, emit, data)
	}
	if need_buf {
		return finalize_output_rows(&sub, s, &sub.out_rows, emit, data)
	}
	return .Done
}

// ---- Partial-Document Pipeline Detachment ----

@(private = "file")
ensure_non_absent_child :: proc(h: ^query.Heap, child: query.Value, sub: ^query.Value, for_array: bool) -> (keep: bool, status: query.Status) {
	if sub.kind != .Absent {
		return true, .Ok
	}
	if child.kind == .Absent {
		if for_array {
			sub^ = query.NULL
			return true, .Ok
		}
		return false, .Ok
	}
	switch query.type_of(child) {
	case .Object:
		obj := query.make_object(h, 0) or_return
		sub^ = obj
		return true, .Ok
	case .Array:
		arr := query.make_array(h, 0) or_return
		sub^ = arr
		return true, .Ok
	case .Null, .Absent:
		sub^ = query.NULL
		return true, .Ok
	case .False, .True, .Number, .String, .Bytes:
		if !query.value_has_partial(child) {
			dv := query.detach_borrowed(h, child) or_return
			sub^ = dv
			return true, .Ok
		}
		sub^ = query.NULL
		return true, .Ok
	}
	sub^ = query.NULL
	return true, .Ok
}

@(private)
detach_row_for_pipeline :: proc(h: ^query.Heap, dem: query.Source_Demand, row: query.Value) -> (out: query.Value, status: query.Status) {
	if !query.value_has_partial(row) {
		return query.detach_borrowed(h, row)
	}
	if dem.mode == .None {
		return query.NULL, .Ok
	}
	if dem.mode == .Whole || len(dem.paths) == 0 {
		return query.detach_borrowed(h, row)
	}
	out = query.ABSENT
	defer if status != .Ok {
		query.release(h, out)
		out = query.ABSENT
	}
	for dp in dem.paths {
		if len(dp.steps) == 0 {
			if dp.grain == .Exists && query.value_has_partial(row) {
				if out.kind == .Absent {
					_ = ensure_non_absent_child(h, row, &out, for_array = true) or_return
				}
				continue
			}
			dv := query.detach_borrowed(h, row) or_return
			query.release(h, out)
			return dv, .Ok
		}
		merge_demanded_path(h, &out, row, dp.steps, dp.grain) or_return
	}
	if out.kind == .Absent {
		_ = ensure_non_absent_child(h, row, &out, for_array = true) or_return
	}
	return out, .Ok
}

@(private = "file")
merge_demanded_path :: proc(h: ^query.Heap, dst: ^query.Value, src: query.Value, steps: []tape.Step, grain: tape.Grain) -> query.Status {
	if len(steps) == 0 {
		if grain == .Exists && query.value_has_partial(src) {
			if dst.kind == .Absent {
				_ = ensure_non_absent_child(h, src, dst, for_array = true) or_return
			}
			return .Ok
		}
		dv := query.detach_borrowed(h, src) or_return
		query.release(h, dst^)
		dst^ = dv
		return .Ok
	}
	step := steps[0]
	rest := steps[1:]
	switch s in step {
	case tape.Name:
		if query.type_of(src) != .Object {
			return .Ok
		}
		child := query.member(h, src, string(s)) or_return
		defer query.release(h, child)
		if h.tainted {
			return .Error
		}
		if child.kind == .Absent {
			return .Ok
		}
		if dst.kind != .Object {
			obj := query.make_object(h, 4) or_return
			query.release(h, dst^)
			dst^ = obj
		}
		sub, sst := query.member(h, dst^, string(s))
		if sst != .Ok {
			return sst
		}
		if mst := merge_demanded_path(h, &sub, child, rest, grain); mst != .Ok {
			query.release(h, sub)
			return mst
		}
		keep, kerr := ensure_non_absent_child(h, child, &sub, for_array = false)
		if kerr != .Ok {
			query.release(h, sub)
			return kerr
		}
		if !keep {
			return .Ok
		}
		k, kst := query.text_value(h, string(s))
		if kst != .Ok {
			query.release(h, sub)
			return kst
		}
		return query.object_put(h, dst, k, sub)

	case tape.Index:
		if query.type_of(src) != .Array {
			return .Ok
		}
		idx := int(s)
		neg_idx := idx < 0
		arr_len := 0
		if neg_idx {
			arr_len = query.length_of(h, src)
			if h.tainted {
				return .Error
			}
			idx = arr_len + idx
			if idx < 0 || idx >= arr_len {
				return .Ok
			}
		}
		child := query.element(h, src, idx) or_return
		defer query.release(h, child)
		if h.tainted {
			return .Error
		}
		if child.kind == .Absent {
			return .Ok
		}
		if dst.kind != .Array {
			arr := query.make_array(h, max(arr_len, idx + 1)) or_return
			query.release(h, dst^)
			dst^ = arr
		}
		sub := query.ABSENT
		if idx < query.length_of(h, dst^) {
			est: query.Status
			sub, est = query.element(h, dst^, idx)
			if est != .Ok {
				return est
			}
		}
		if mst := merge_demanded_path(h, &sub, child, rest, grain); mst != .Ok {
			query.release(h, sub)
			return mst
		}
		_, kerr := ensure_non_absent_child(h, child, &sub, for_array = true)
		if kerr != .Ok {
			query.release(h, sub)
			return kerr
		}
		query.array_put(h, dst, idx, sub) or_return
		// Pad detached array to original length so negative indices remain invariant.
		if neg_idx && arr_len > 0 && query.length_of(h, dst^) < arr_len {
			query.array_put(h, dst, arr_len - 1, query.NULL) or_return
		}
		return .Ok

	case tape.Slice:
		if query.type_of(src) != .Array {
			return .Ok
		}
		if !query.value_has_partial(src) {
			dv := query.detach_borrowed(h, src) or_return
			query.release(h, dst^)
			dst^ = dv
			return .Ok
		}
		arr_len := query.length_of(h, src)
		if h.tainted {
			return .Error
		}
		neg_bound := s.lo < 0
		lo := int(s.lo)
		if lo < 0 { lo = max(0, arr_len + lo) }
		lo = min(lo, arr_len)
		hi := arr_len
		if hv, has_hi := s.hi.?; has_hi {
			if hv < 0 { neg_bound = true }
			hi = int(hv)
			if hi < 0 { hi = max(0, arr_len + hi) }
			hi = min(hi, arr_len)
		}
		if s.limit > 0 && hi - lo > int(s.limit) {
			hi = lo + int(s.limit)
		}
		if dst.kind != .Array {
			arr := query.make_array(h, max(arr_len if neg_bound else hi, 0)) or_return
			query.release(h, dst^)
			dst^ = arr
		}
		for idx in lo ..< hi {
			child := query.element(h, src, idx) or_return
			if h.tainted {
				query.release(h, child)
				return .Error
			}
			if child.kind == .Absent {
				continue
			}
			sub := query.ABSENT
			if idx < query.length_of(h, dst^) {
				est: query.Status
				sub, est = query.element(h, dst^, idx)
				if est != .Ok {
					query.release(h, child)
					return est
				}
			}
			mst := merge_demanded_path(h, &sub, child, rest, grain)
			if mst != .Ok {
				query.release(h, child)
				query.release(h, sub)
				return mst
			}
			_, kerr := ensure_non_absent_child(h, child, &sub, for_array = true)
			query.release(h, child)
			if kerr != .Ok {
				query.release(h, sub)
				return kerr
			}
			query.array_put(h, dst, idx, sub) or_return
		}
		if neg_bound && arr_len > 0 && query.length_of(h, dst^) < arr_len {
			query.array_put(h, dst, arr_len - 1, query.NULL) or_return
		}
		return .Ok

	case tape.All:
		if !query.value_has_partial(src) {
			dv := query.detach_borrowed(h, src) or_return
			query.release(h, dst^)
			dst^ = dv
			return .Ok
		}
		st := query.type_of(src)
		if st == .Array {
			if dst.kind != .Array {
				arr := query.make_array(h, query.length_of(h, src)) or_return
				query.release(h, dst^)
				dst^ = arr
			}
			cur := query.cursor_open(h, src) or_return
			defer query.cursor_close(&cur)
			if h.tainted {
				return .Error
			}
			idx := 0
			for {
				k, elem, more := query.cursor_next(h, &cur) or_return
				query.release(h, k)
				if h.tainted {
					query.release(h, elem)
					return .Error
				}
				if !more {
					break
				}
				sub := query.ABSENT
				if idx < query.length_of(h, dst^) {
					est: query.Status
					sub, est = query.element(h, dst^, idx)
					if est != .Ok {
						query.release(h, elem)
						return est
					}
				}
				mst := merge_demanded_path(h, &sub, elem, rest, grain)
				if mst != .Ok {
					query.release(h, elem)
					query.release(h, sub)
					return mst
				}
				_, kerr := ensure_non_absent_child(h, elem, &sub, for_array = true)
				query.release(h, elem)
				if kerr != .Ok {
					query.release(h, sub)
					return kerr
				}
				query.array_put(h, dst, idx, sub) or_return
				idx += 1
			}
			return .Ok
		}
		if st == .Object {
			if dst.kind != .Object {
				obj := query.make_object(h, query.length_of(h, src)) or_return
				query.release(h, dst^)
				dst^ = obj
			}
			cur := query.cursor_open(h, src) or_return
			defer query.cursor_close(&cur)
			if h.tainted {
				return .Error
			}
			for {
				k, val, more := query.cursor_next(h, &cur) or_return
				if h.tainted {
					query.release(h, k)
					query.release(h, val)
					return .Error
				}
				if !more {
					query.release(h, k)
					break
				}
				ks := query.text_of(k)
				sub, sst := query.member(h, dst^, ks)
				if sst != .Ok {
					query.release(h, k)
					query.release(h, val)
					return sst
				}
				mst := merge_demanded_path(h, &sub, val, rest, grain)
				if mst != .Ok {
					query.release(h, val)
					query.release(h, k)
					query.release(h, sub)
					return mst
				}
				keep, kerr := ensure_non_absent_child(h, val, &sub, for_array = false)
				query.release(h, val)
				if kerr != .Ok {
					query.release(h, k)
					query.release(h, sub)
					return kerr
				}
				if !keep {
					query.release(h, k)
					continue
				}
				dk, kst := query.text_value(h, ks)
				query.release(h, k)
				if kst != .Ok {
					query.release(h, sub)
					return kst
				}
				query.object_put(h, dst, dk, sub) or_return
			}
			return .Ok
		}

	case tape.Descend:
		// Recursive descent: detach whole subtree (taints cleanly on unkept partial nodes for whole-doc fallback).
		dv := query.detach_borrowed(h, src) or_return
		query.release(h, dst^)
		dst^ = dv
		return .Ok
	}
	return .Ok
}

@(private)
map_heap_end :: proc "contextless" (h: ^query.Heap) -> Run_End {
	if h.tainted {
		return .Tainted
	}
	return .Exceeded if (h.err.kind == .Memory || h.err.kind == .Budget || h.err.kind == .Depth) else .Failed
}
