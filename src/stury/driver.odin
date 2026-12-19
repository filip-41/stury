package stury

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/sql"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/query"

// Shared query execution driver (`session_execute_bytes`, `session_execute_files`)
// and single route-options/callback builder.

Route_Request :: struct {
	read:                      tape.Options,
	budget:                    tape.Budget,
	runner:                    ^tape.Runner,
	dups:                      tape.Duplicates,
	where_mode:                bool,
	comments_out:              bool,
	facts:                     bool,
	force_whole:               bool,
	slurp:                     bool,
	file_count:                int,
	input_bytes:               int,
	serial_eval_ctx:           bool,
	disable_projection_direct: bool,
	disable_fold:              bool,
	avail_callbacks:           engine.Avail_Callbacks,
}

build_route_options :: proc "contextless" (req: Route_Request) -> engine.Route_Options {
	budget := tape.merge_budget(req.read.budget, req.budget)
	runner := req.runner if req.runner != nil else req.read.runner
	dups := req.dups if req.dups != .Default else req.read.dups
	return {
		runner                    = runner,
		where_mode                = req.where_mode,
		comments_out              = req.comments_out,
		facts                     = req.facts,
		force_whole               = req.force_whole,
		slurp                     = req.slurp,
		dups                      = dups,
		file_count                = req.file_count,
		input_bytes               = req.input_bytes,
		serial_eval_ctx           = req.serial_eval_ctx,
		allow_rerun_whole         = true,
		disable_projection_direct = req.disable_projection_direct || budget.steps > 0 || (budget.memory > 0 && budget.memory < MEM_PARALLEL_MIN),
		disable_fold              = req.disable_fold || budget.steps > 0,
		avail_callbacks           = req.avail_callbacks,
	}
}

@(private = "file")
jq_avail_from_flags :: proc "contextless" (
	plan: ^query.Plan,
	has_each, has_tail, has_pred, compact_collect: bool,
) -> engine.Avail_Callbacks {
	avail := engine.AVAIL_EVAL_ONLY
	sp := &plan.hints.split if plan != nil else nil
	fold := &plan.hints.fold if plan != nil else nil
	if has_each {
		avail += {.Eval_Each}
		if sp != nil && sp.kind == .Length && sp.has_each {
			avail += {.Eval_Each_Count}
		}
	}
	if (sp != nil && sp.kind == .Length) || (fold != nil && (fold.kind == .Count || fold.kind == .Count_If)) {
		avail += {.Emit_Total}
	}
	if has_tail || (compact_collect && sp != nil && sp.kind == .Collect && !sp.has_tail) {
		avail += {.Spine_Collect}
	}
	if has_pred {
		avail += {.Eval_Pred}
	}
	return avail
}

jq_avail_callbacks :: proc "contextless" (plan: ^jq.Plan, compact_collect := false) -> engine.Avail_Callbacks {
	if plan == nil {
		return engine.AVAIL_EVAL_ONLY
	}
	sp := &plan.hints.split
	fold := &plan.hints.fold
	has_each := ((sp.kind == .Stream || sp.kind == .Collect || (sp.kind == .Length && sp.has_each)) && (!sp.has_each || plan.each_body != nil)) ||
		fold.kind == .First || fold.kind == .Last || fold.kind == .Index
	has_tail := sp.kind == .Collect && (!sp.has_tail || plan.tail_body != nil)
	has_pred := plan.pred_body != nil && ((plan.hints.conditional.active && !query.conditional_has_fast_pred(&plan.hints.conditional)) ||
		(fold.kind == .Count_If && !query.conditional_has_fast_pred(fold.pred)))
	return jq_avail_from_flags(&plan.contract, has_each, has_tail, has_pred, compact_collect)
}

@(private = "file")
plan_needs_pred_eval :: proc "contextless" (plan: ^query.Plan, include_first_if := false) -> bool {
	if plan == nil { return false }
	fold := &plan.hints.fold
	return (plan.hints.conditional.active && !query.conditional_has_fast_pred(&plan.hints.conditional)) ||
		(fold.kind == .Count_If && !query.conditional_has_fast_pred(fold.pred)) ||
		(include_first_if && fold.kind == .First_If && !query.conditional_has_fast_pred(fold.pred))
}

sql_avail_callbacks :: proc "contextless" (prog: ^Sql_Program, plan: ^query.Plan) -> engine.Avail_Callbacks {
	avail := engine.AVAIL_EVAL_ONLY
	if prog != nil && prog.doc_plan.hints.split.kind == .Stream {
		avail += {.Eval_Each}
	}
	if plan != nil {
		fold := &plan.hints.fold
		if fold.kind == .Count || fold.kind == .Count_If { avail += {.Emit_Total} }
		if plan_needs_pred_eval(plan) { avail += {.Eval_Pred} }
	}
	return avail
}

sq_avail_callbacks :: proc "contextless" (prog: ^Sq_Program, plan: ^query.Plan) -> engine.Avail_Callbacks {
	_ = prog
	avail := engine.AVAIL_EVAL_ONLY
	if plan == nil { return avail }
	fold := &plan.hints.fold
	split := &plan.hints.split
	if fold.kind == .First || fold.kind == .Last || fold.kind == .Index || fold.kind == .First_If ||
		split.kind == .Stream || split.kind == .Collect || split.kind == .Length {
		avail += {.Eval_Each}
	}
	if fold.kind == .Count || fold.kind == .Count_If || split.kind == .Length {
		avail += {.Emit_Total}
	}
	if plan_needs_pred_eval(plan, include_first_if = true) {
		avail += {.Eval_Pred}
	}
	return avail
}

jsonpath_avail_callbacks :: proc "contextless" (prog: ^Jsonpath_Program, want_paths := false) -> engine.Avail_Callbacks {
	avail := engine.AVAIL_EVAL_ONLY
	if !want_paths && prog != nil && prog.plan.hints.split.kind == .Stream {
		avail += {.Eval_Each}
	}
	return avail
}

// Must match `session_make_exec_opts` 1:1.
session_avail_callbacks :: proc "contextless" (s: ^Query_Session, plan: ^query.Plan, compact_collect := false) -> engine.Avail_Callbacks {
	if s == nil {
		return engine.AVAIL_EVAL_ONLY
	}
	switch s.lang {
	case .Jsonpath:
		return jsonpath_avail_callbacks(s.jp_prog, s.want_paths)
	case .Sql:
		return sql_avail_callbacks(s.sql_prog, plan)
	case .Jq:
		return jq_avail_from_flags(plan, s.each_prog != nil, s.tail_prog != nil, s.pred_prog != nil, compact_collect)
	case .Sq:
		return sq_avail_callbacks(s.sq_prog, plan)
	}
	return engine.AVAIL_EVAL_ONLY
}

session_is_pipeline :: proc(s: ^Query_Session) -> bool {
	return s != nil && s.lang == .Sql && s.sql_prog != nil && s.sql_prog.exec_mode == .Pipeline && !sql.is_stream_limit(s.sql_prog)
}

@(private = "file")
MEM_PARALLEL_MIN :: u64(16 << 20)

session_needs_serial_eval :: proc "contextless" (s: ^Query_Session, budget: tape.Budget) -> bool {
	return s != nil && s.lang == .Sql && (budget.steps > 0 || (budget.memory > 0 && budget.memory < MEM_PARALLEL_MIN))
}

session_needs_serial_pipeline :: proc "contextless" (s: ^Query_Session, budget: tape.Budget) -> bool {
	return s != nil && s.lang == .Sql && s.sql_prog != nil && s.sql_prog.exec_mode == .Pipeline && (budget.steps > 0 || (budget.memory > 0 && budget.memory < MEM_PARALLEL_MIN))
}

Session_Exec_Options :: struct {
	read:                  tape.Options,
	runner:                ^tape.Runner,
	emit:                  engine.Emitter,
	direct_out:            engine.Direct_Output,
	direct_csv_header:     bool,
	direct_append_nl:      bool,
	direct_tabular_cond:   bool,
	coalesce_emit:         bool,
	spine_collect_compact: bool,
	skip_bad:              bool,
	skip_budget_errors:    bool,
	on_bad_record:         engine.Bad_Record_Proc,
	bad_ctx:               rawptr,
	disable_workers:       bool,
	file_index:            int,
	file_path:             string,
	stats:                 ^engine.Exec_Stats,
	release_input:         proc(ctx: rawptr, upto: u64),
	release_input_ctx:     rawptr,
}

// Builds `engine.Exec_Options` uniformly for jq, JSONPath, and SQL over `s` and `worker`.
@(private = "file")
session_make_exec_opts :: proc(
	s: ^Query_Session,
	worker: ^Query_Worker,
	plan: ^query.Plan,
	opts: Session_Exec_Options,
) -> engine.Exec_Options {
	wh := engine.Worker_Hooks{on_fallback = session_worker_hook_fallback} if opts.disable_workers else engine.Worker_Hooks{init = session_worker_hook_init, fini = session_worker_hook_fini, on_fallback = session_worker_hook_fallback}

	eopts := engine.Exec_Options {
		eval_ctx             = worker,
		workers              = wh,
		emit                 = opts.emit,
		release_input        = opts.release_input,
		release_input_ctx    = opts.release_input_ctx,
		read                 = opts.read,
		runner               = opts.runner,
		direct_out           = opts.direct_out,
		direct_csv_header    = opts.direct_csv_header,
		direct_append_nl     = opts.direct_append_nl,
		direct_tabular_cond  = opts.direct_tabular_cond,
		on_bad_record        = opts.on_bad_record if opts.skip_bad else nil,
		bad_ctx              = opts.bad_ctx,
		skip_bad             = opts.skip_bad,
		coalesce_emit        = opts.coalesce_emit,
		eval_ctx_thread_safe = !opts.disable_workers,
		rerun_whole_on_taint = true,
		file_index           = opts.file_index,
		file_path            = opts.file_path,
		stats                = opts.stats,
		skip_budget_errors   = opts.skip_budget_errors,
		allocator            = s.budget_alloc,
	}

	switch s.lang {
	case .Jsonpath:
		sp_hint := &plan.hints.split if plan != nil else nil
		has_each := !s.want_paths && sp_hint != nil && sp_hint.kind == .Stream
		eopts.eval = session_eval_jp_doc
		eopts.eval_each = session_eval_jp_each if has_each else nil
		eopts.eval_each_ctx = worker if has_each else nil
		eopts.fast_json_each = s.fast_json if (has_each && !sp_hint.has_each) else .None

	case .Sql:
		has_each := s.sql_prog != nil && s.sql_prog.doc_plan.hints.split.kind == .Stream
		fold_h := &plan.hints.fold if plan != nil else nil
		has_fold_total := fold_h != nil && (fold_h.kind == .Count || fold_h.kind == .Count_If)
		has_pred := plan != nil && ((plan.hints.conditional.active && !query.conditional_has_fast_pred(&plan.hints.conditional)) ||
			(fold_h != nil && fold_h.kind == .Count_If && !query.conditional_has_fast_pred(fold_h.pred)))
		is_par_grp := s.sql_prog != nil && sql.is_parallel_algebraic_group(s.sql_prog) && !opts.disable_workers
		is_par_topk := s.sql_prog != nil && sql.is_parallel_topk(s.sql_prog) && !opts.disable_workers
		is_par_lim := s.sql_prog != nil && sql.is_parallel_stream_limit(s.sql_prog) && !opts.disable_workers
		if is_par_grp || is_par_topk {
			eopts.workers.merge = session_worker_hook_merge
		}
		eopts.eval = session_eval_sql_doc
		if plan != nil && plan.hints.column_agg.active {
			eopts.agg_batch = session_agg_batch_sql
		}
		eopts.eval_each = session_eval_sql_each if has_each else nil
		eopts.eval_each_ctx = worker if has_each else nil
		eopts.emit_total = session_emit_sql_total if has_fold_total else nil
		eopts.pred_eval = session_eval_sql_pred if has_pred else nil
		eopts.pred_ctx = s if has_pred else nil
		eopts.pred_eval_worker = session_eval_sql_pred_worker if (has_pred && !opts.disable_workers) else nil
		eopts.fast_json = s.fast_json if (s.sql_prog != nil && s.sql_prog.is_select_star && plan != nil && plan.hints.conditional.active && query.conditional_has_fast_pred(&plan.hints.conditional)) else .None
		if is_par_lim {
			eopts.coalesce_emit = false
		}

	case .Sq:
		sp_hint := &plan.hints.split if plan != nil else nil
		avail := sq_avail_callbacks(s.sq_prog, plan)
		sq_need_each := .Eval_Each in avail
		sq_need_total := .Emit_Total in avail
		sq_need_pred := .Eval_Pred in avail
		eopts.eval = session_eval_sq_doc
		eopts.eval_each = session_eval_sq_each if sq_need_each else nil
		eopts.eval_each_ctx = worker if sq_need_each else nil
		eopts.emit_total = session_emit_total if sq_need_total else nil
		eopts.pred_eval = session_eval_sq_pred if sq_need_pred else nil
		eopts.pred_ctx = s if sq_need_pred else nil
		eopts.pred_eval_worker = session_eval_sq_pred_worker if (sq_need_pred && !opts.disable_workers) else nil
		eopts.fast_json = s.fast_json if sq_program_is_identity(s.sq_prog) else .None
		eopts.fast_json_each = s.fast_json if (sp_hint != nil && sp_hint.kind == .Stream && !sp_hint.has_each) else .None

	case .Jq:
		sp_hint := &plan.hints.split if plan != nil else nil
		fold_hint := &plan.hints.fold if plan != nil else nil
		has_count := s.each_prog != nil && sp_hint != nil && sp_hint.kind == .Length && sp_hint.has_each
		has_total := (sp_hint != nil && sp_hint.kind == .Length) || (fold_hint != nil && (fold_hint.kind == .Count || fold_hint.kind == .Count_If))
		eopts.eval = session_eval_jq_doc
		eopts.eval_each = session_eval_jq_each if s.each_prog != nil else nil
		eopts.eval_each_ctx = worker if s.each_prog != nil else nil
		eopts.eval_each_count = session_eval_jq_each_count if has_count else nil
		eopts.emit_total = session_emit_total if has_total else nil
		eopts.pred_eval = session_eval_jq_pred if s.pred_prog != nil else nil
		eopts.pred_ctx = s if s.pred_prog != nil else nil
		eopts.pred_eval_worker = session_eval_jq_pred_worker if (s.pred_prog != nil && !opts.disable_workers) else nil
		eopts.spine_collect = session_eval_spine_collect if s.tail_prog != nil else nil
		eopts.fast_json = s.fast_json if (s.ident_main || (plan != nil && plan.hints.conditional.active && (query.conditional_has_fast_pred(&plan.hints.conditional) || plan.hints.conditional.num_pred.active))) else .None
		eopts.fast_json_each = s.fast_json if (sp_hint != nil && (sp_hint.kind == .Stream || (sp_hint.kind == .Collect && !sp_hint.has_tail)) && !sp_hint.has_each) else .None
		eopts.spine_collect_compact = opts.spine_collect_compact
		eopts.need_record_index = s.need_record_index
	}
	return eopts
}

// Updates `s.merge` after a `.Projection_Direct` run that emitted records directly without invoking `eval_*`.
@(private = "file")
session_record_direct_outcome :: proc(s: ^Query_Session, res: engine.Exec_Result, fidx: int, src: []u8) {
	if res.err != .None && res.err != .Stopped {
		return
	}
	sync.mutex_lock(&s.merge_lock)
	m := &s.merge
	if res.emitted > 0 {
		m.total_emitted += res.emitted
	}
	if res.has_last {
		last_key := Order_Key{file_idx = fidx, lo = u64(len(src)), rec_idx = res.records}
		if !m.has_last || !order_key_lt(last_key, m.last_key) {
			m.has_last = true
			m.last_key = last_key
			m.last_falsy = res.last_falsy
		}
	}
	if res.emitted > 0 && m.has_last_rec && m.last_was_err {
		if m.last_rec_key.file_idx < fidx || (m.last_rec_key.file_idx == fidx && ((res.records > 0 && m.last_rec_key.rec_idx < res.records - 1) || (m.last_rec_hi > 0 && m.last_rec_hi < u64(len(src)) && len(bytes.trim_space(src[m.last_rec_hi:])) > 0))) {
			m.last_was_err = false
		}
	}
	sync.mutex_unlock(&s.merge_lock)
}

@(private = "file")
Sql_Limit_Emit_Ctx :: struct {
	run:               ^sql.Run,
	inner:             engine.Emitter,
	emitted_to_caller: u64,
}

@(private = "file")
sql_limit_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
	c := (^Sql_Limit_Emit_Ctx)(data)
	st := c.run.prog.stmt
	if st.has_limit && c.run.emitted_count >= st.limit {
		c.run.limit_reached = true
		return false
	}
	if st.has_offset && c.run.seen_matched < st.offset {
		c.run.seen_matched += 1
		return true
	}
	c.run.seen_matched += 1
	if !engine.emit_bytes(c.inner, bytes) {
		return false
	}
	c.run.emitted_count += 1
	c.emitted_to_caller += 1
	if st.has_limit && c.run.emitted_count >= st.limit {
		c.run.limit_reached = true
		return false
	}
	return true
}

@(private = "file")
sql_parallel_limit_cap_for :: proc "contextless" (run: ^sql.Run) -> (cap_rows: i64, already_done: bool) {
	st := run.prog.stmt
	if !st.has_limit {
		return 0, false
	}
	rem_lim := max(i64(0), st.limit - run.emitted_count)
	if rem_lim == 0 {
		return 0, true
	}
	rem_off := max(i64(0), st.offset - run.seen_matched) if st.has_offset else i64(0)
	if rem_off > max(i64) - rem_lim {
		return 0, false
	}
	return rem_off + rem_lim, false
}

@(private = "file")
Sql_Limit_Guard :: struct {
	active:       bool,
	already_done: bool,
	prev_mode:    bool,
	worker:       ^Query_Worker,
	prev_cap:     i64,
	lim_ctx:      Sql_Limit_Emit_Ctx,
}

@(private = "file")
sql_limit_guard_begin :: proc(g: ^Sql_Limit_Guard, worker: ^Query_Worker, eff_opts: ^Session_Exec_Options) {
	cap_rows, already_done := sql_parallel_limit_cap_for(&worker.sql_run)
	if already_done {
		worker.sql_run.limit_reached = true
		g.already_done = true
		return
	}
	g.active = true
	g.worker = worker
	g.prev_mode = worker.sql_run.parallel_limit_mode
	g.prev_cap = worker.sql_run.parallel_limit_cap
	worker.sql_run.parallel_limit_mode = true
	worker.sql_run.parallel_limit_cap = cap_rows
	worker.sql_run.parallel_worker_emitted = 0
	g.lim_ctx = {run = &worker.sql_run, inner = eff_opts.emit}
	eff_opts.emit = {fn = sql_limit_emit_fn, data = &g.lim_ctx}
}

@(private = "file")
sql_limit_guard_end :: proc(g: ^Sql_Limit_Guard) {
	if !g.active {
		return
	}
	g.worker.sql_run.parallel_limit_mode = g.prev_mode
	g.worker.sql_run.parallel_limit_cap = g.prev_cap
}

@(private = "file")
sql_limit_has_partial_offset :: proc "contextless" (s: ^Query_Session, plan: ^query.Plan) -> bool {
	return s.sql_prog != nil && s.sql_prog.stmt != nil && s.sql_prog.stmt.has_offset && s.sql_prog.stmt.offset > 0 && plan != nil && plan.main.mode == .Partial
}

@(private = "file")
exec_sq_raw_only :: proc(
	worker: ^Query_Worker,
	finputs: []engine.File_Input,
	base_file_idx: int,
	opts: Session_Exec_Options,
) -> (res: engine.Exec_Result) {
	for fi, fidx in finputs {
		t_eval := engine.stats_tick_now() if opts.stats != nil else {}
		meta := engine.Record_Meta{file_index = base_file_idx + fidx, file_path = fi.path}
		ee := session_eval_sq_value(worker, query.NULL, false, meta, opts.emit, raw_source = string(fi.src), has_raw_source = true)
		res.emitted += worker.out_count
		res.records += 1
		if opts.stats != nil {
			opts.stats.eval_ms += engine.stats_tick_ms(t_eval)
			opts.stats.bytes_in += u64(len(fi.src))
			opts.stats.bytes_scanned += u64(len(fi.src))
			opts.stats.records_scanned += 1
			if worker.out_count > 0 { opts.stats.records_matched += 1 }
		}
		if ee != .None {
			res.err = ee
			return res
		}
	}
	return res
}

@(private)
SQ_LINE_BLOCK :: 4096

@(private = "file")
sq_build_line_blocks :: proc(src: []u8, alloc: runtime.Allocator) -> []u64 {
	if len(src) < SQ_LINE_BLOCK {
		return nil
	}
	n_blocks := len(src) / SQ_LINE_BLOCK + 1
	blocks, err := make([]u64, n_blocks, alloc)
	if err != nil {
		return nil
	}
	acc: u64
	for b in 0 ..< n_blocks - 1 {
		blocks[b] = acc
		lo := b * SQ_LINE_BLOCK
		acc += u64(kernel.count_byte(src[lo : lo + SQ_LINE_BLOCK], '\n'))
	}
	blocks[n_blocks - 1] = acc
	return blocks
}

// Executes a planned query over `src`.
session_execute_bytes :: proc(
	s: ^Query_Session,
	worker: ^Query_Worker,
	plan: ^query.Plan,
	dec: ^engine.Decision,
	src: []u8,
	opts: Session_Exec_Options,
) -> (res: engine.Exec_Result) {
	if s == nil || worker == nil || dec == nil {
		return {err = .Unsupported}
	}
	if s.cancel != nil && intrinsics.atomic_load_explicit(s.cancel, .Relaxed) != 0 {
		sync.mutex_lock(&s.merge_lock)
		s.merge.cancelled = true
		sync.mutex_unlock(&s.merge_lock)
		return {err = .Stopped}
	}
	if s.lang == .Sq && s.sq_prog != nil && s.sq_prog.raw_only {
		single := [1]engine.File_Input{{src = src, path = opts.file_path}}
		return exec_sq_raw_only(worker, single[:], opts.file_index, opts)
	}
	eff_dec := dec^
	eff_opts := opts
	if s.lang == .Sql {
		worker.sql_run.topk_verified_partial = nil
		worker.sql_run.topk_verified_format = nil
	}
	is_par_lim := s.lang == .Sql && s.sql_prog != nil && sql.is_parallel_stream_limit(s.sql_prog) && !opts.disable_workers && dec.parallel && dec.kind == .Records_Parallel
	if is_par_lim && s.track_exit_status {
		eff_dec.parallel = false
		eff_dec.kind = .Records_Serial
		eff_opts.disable_workers = true
		is_par_lim = false
	}
	if is_par_lim && sql_limit_has_partial_offset(s, plan) {
		eff_dec.demand_mode = .Whole
	}

	lim_guard: Sql_Limit_Guard
	if is_par_lim {
		sql_limit_guard_begin(&lim_guard, worker, &eff_opts)
		if lim_guard.already_done {
			return {err = .Stopped}
		}
	}
	defer sql_limit_guard_end(&lim_guard)

	eopts := session_make_exec_opts(s, worker, plan, eff_opts)
	sq_needs_origin := s.lang == .Sq && s.sq_prog != nil && s.sq_prog.prog != nil &&
		(s.sq_prog.prog.uses_provenance || len(s.sq_prog.prog.pegs) > 0) &&
		eff_dec.framing != .Single && len(src) > 0
	if sq_needs_origin {
		// Prefix bytes must stay readable while workers resolve chunk-start line/column origins.
		eopts.release_input = nil
		eopts.release_input_ctx = nil
	}
	prev_sq_src, prev_sq_blocks, prev_sq_finputs, prev_sq_fidx, prev_sq_has_origin := s.sq_exec_src, s.sq_exec_line_blocks, s.sq_exec_finputs, s.sq_exec_file_idx, s.sq_has_origin
	cur_blocks: []u64
	if sq_needs_origin {
		if eff_dec.parallel || s.sq_prog.prog.uses_provenance {
			cur_blocks = sq_build_line_blocks(src, s.alloc)
		}
		s.sq_exec_src = src
		s.sq_exec_line_blocks = cur_blocks
		s.sq_exec_finputs = nil
		s.sq_exec_file_idx = opts.file_index
		s.sq_has_origin = true
		s.sq_exec_gen += 1
	}
	defer {
		s.sq_exec_src = prev_sq_src
		s.sq_exec_line_blocks = prev_sq_blocks
		s.sq_exec_finputs = prev_sq_finputs
		s.sq_exec_file_idx = prev_sq_fidx
		s.sq_has_origin = prev_sq_has_origin
		if cur_blocks != nil { delete(cur_blocks, s.alloc) }
	}
	res = engine.execute(plan, &eff_dec, src, eopts)
	if lim_guard.active {
		res.emitted = lim_guard.lim_ctx.emitted_to_caller
	}
	if res.err == .None || res.err == .Stopped {
		sync.mutex_lock(&s.merge_lock)
		if s.merge.has_err && s.merge.err_key.file_idx >= opts.file_index {
			session_clear_merge_err(s)
		}
		sync.mutex_unlock(&s.merge_lock)
	}
	if eff_dec.kind == .Projection_Direct {
		session_record_direct_outcome(s, res, opts.file_index, src)
	} else if eopts.fast_json != .None && res.emitted > 0 && (res.err == .None || res.err == .Stopped) {
		sync.mutex_lock(&s.merge_lock)
		if s.merge.has_last_rec && s.merge.last_was_err && s.merge.last_rec_key.file_idx < opts.file_index {
			s.merge.last_was_err = false
		}
		sync.mutex_unlock(&s.merge_lock)
	}
	return res
}

// Executes a planned query across multiple files via `engine.execute_files`.
session_execute_files :: proc(
	s: ^Query_Session,
	worker: ^Query_Worker,
	plan: ^query.Plan,
	finputs: []engine.File_Input,
	route_opts: engine.Route_Options,
	opts: Session_Exec_Options,
) -> (res: engine.Exec_Result) {
	if s == nil || worker == nil {
		return {err = .Unsupported}
	}
	if s.cancel != nil && intrinsics.atomic_load_explicit(s.cancel, .Relaxed) != 0 {
		sync.mutex_lock(&s.merge_lock)
		s.merge.cancelled = true
		sync.mutex_unlock(&s.merge_lock)
		return {err = .Stopped}
	}
	if s.lang == .Sq && s.sq_prog != nil && s.sq_prog.raw_only {
		return exec_sq_raw_only(worker, finputs, 0, opts)
	}
	eff_route := route_opts
	eff_opts := opts
	may_run_par := len(finputs) > 1 || (len(finputs) == 1 && finputs[0].framing != .Single)
	is_par_lim := s.lang == .Sql && s.sql_prog != nil && sql.is_parallel_stream_limit(s.sql_prog) && !opts.disable_workers && may_run_par && (opts.runner != nil || route_opts.runner != nil || opts.read.runner != nil)
	if is_par_lim && s.track_exit_status {
		eff_route.serial_eval_ctx = true
		eff_opts.disable_workers = true
		is_par_lim = false
	}
	if is_par_lim && sql_limit_has_partial_offset(s, plan) {
		eff_route.force_whole = true
	}

	lim_guard: Sql_Limit_Guard
	if is_par_lim {
		sql_limit_guard_begin(&lim_guard, worker, &eff_opts)
		if lim_guard.already_done {
			return {err = .Stopped}
		}
	}
	defer sql_limit_guard_end(&lim_guard)

	eopts := session_make_exec_opts(s, worker, plan, eff_opts)
	sq_needs_origin := s.lang == .Sq && s.sq_prog != nil && s.sq_prog.prog != nil &&
		(s.sq_prog.prog.uses_provenance || len(s.sq_prog.prog.pegs) > 0) && len(finputs) > 0
	if sq_needs_origin {
		eopts.release_input = nil
		eopts.release_input_ctx = nil
	}
	prev_sq_src, prev_sq_blocks, prev_sq_finputs, prev_sq_fidx, prev_sq_has_origin := s.sq_exec_src, s.sq_exec_line_blocks, s.sq_exec_finputs, s.sq_exec_file_idx, s.sq_has_origin
	if sq_needs_origin {
		s.sq_exec_src = nil
		s.sq_exec_line_blocks = nil
		s.sq_exec_finputs = finputs
		s.sq_exec_file_idx = -1
		s.sq_has_origin = true
		s.sq_exec_gen += 1
	}
	defer {
		s.sq_exec_src = prev_sq_src
		s.sq_exec_line_blocks = prev_sq_blocks
		s.sq_exec_finputs = prev_sq_finputs
		s.sq_exec_file_idx = prev_sq_fidx
		s.sq_has_origin = prev_sq_has_origin
	}
	res = engine.execute_files(plan, finputs, eff_route, eopts)
	if lim_guard.active {
		res.emitted = lim_guard.lim_ctx.emitted_to_caller
	}
	return res
}
