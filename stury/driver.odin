package stury

import "core:bytes"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"

// Shared query execution driver (`session_execute_bytes`, `session_execute_files`).
// Zero `core:os`, zero `context.temp_allocator`, freestanding-Wasm clean.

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
	on_bad_record:         engine.Bad_Record_Proc,
	bad_ctx:               rawptr,
	disable_workers:       bool,
	file_index:            int,
	file_path:             string,
}

// Builds `engine.Exec_Options` uniformly for jq, JSONPath, and SQL over `s` and `worker`.
@(private = "package")
session_make_exec_opts :: proc(
	s: ^Query_Session,
	worker: ^Query_Worker,
	plan: ^query.Plan,
	opts: Session_Exec_Options,
) -> engine.Exec_Options {
	wh := engine.Worker_Hooks{on_fallback = session_worker_hook_fallback} if opts.disable_workers else engine.Worker_Hooks{init = session_worker_hook_init, fini = session_worker_hook_fini, on_fallback = session_worker_hook_fallback}
	exec_alloc := s.budget_alloc if s.budget_alloc.procedure != nil else s.locked_alloc

	bad_cb := opts.on_bad_record if opts.on_bad_record != nil else s.hooks.on_bad_record
	bad_ctx := opts.bad_ctx if opts.bad_ctx != nil else s.hooks.bad_ctx

	switch s.lang {
	case .Jsonpath:
		return {
			eval                 = session_eval_jp_doc,
			eval_ctx             = worker,
			workers              = wh,
			emit                 = opts.emit,
			read                 = opts.read,
			runner               = opts.runner,
			direct_out           = opts.direct_out,
			direct_csv_header    = opts.direct_csv_header,
			direct_append_nl     = opts.direct_append_nl,
			eval_ctx_thread_safe = !opts.disable_workers,
			rerun_whole_on_taint = true,
			need_record_index    = false,
			file_index           = opts.file_index,
			file_path            = opts.file_path,
			allocator            = exec_alloc,
		}

	case .Sql:
		has_each := s.sql_prog != nil && s.sql_prog.doc_plan.hints.split.kind == .Stream
		has_pred := plan != nil && plan.hints.conditional.active && plan.hints.conditional.cmp.op == .None
		fast_main := s.fast_json if (s.sql_prog != nil && s.sql_prog.is_select_star && plan != nil && plan.hints.conditional.active && plan.hints.conditional.cmp.op != .None) else .None
		return {
			eval                 = session_eval_sql_doc,
			eval_ctx             = worker,
			eval_each            = session_eval_sql_each if has_each else nil,
			eval_each_ctx        = worker if has_each else nil,
			pred_eval            = session_eval_sql_pred if has_pred else nil,
			pred_ctx             = s if has_pred else nil,
			direct_tabular_cond  = opts.direct_tabular_cond,
			on_bad_record        = bad_cb if opts.skip_bad else nil,
			bad_ctx              = bad_ctx,
			workers              = wh,
			emit                 = opts.emit,
			read                 = opts.read,
			runner               = opts.runner,
			direct_out           = opts.direct_out,
			direct_csv_header    = opts.direct_csv_header,
			skip_bad             = opts.skip_bad,
			fast_json            = fast_main,
			coalesce_emit        = opts.coalesce_emit,
			direct_append_nl     = opts.direct_append_nl,
			eval_ctx_thread_safe = !opts.disable_workers,
			rerun_whole_on_taint = true,
			need_record_index    = false,
			file_index           = opts.file_index,
			file_path            = opts.file_path,
			allocator            = exec_alloc,
		}

	case .Jq:
		sp_hint := &plan.hints.split if plan != nil else nil
		has_count := s.each_prog != nil && sp_hint != nil && sp_hint.kind == .Length && sp_hint.has_each
		fast_each := s.fast_json if (sp_hint != nil && (sp_hint.kind == .Stream || (sp_hint.kind == .Collect && !sp_hint.has_tail)) && !sp_hint.has_each) else .None
		fast_main := s.fast_json if (s.ident_main || (plan != nil && plan.hints.conditional.active && (plan.hints.conditional.cmp.op != .None || plan.hints.conditional.num_pred.active))) else .None
		return {
			eval                  = session_eval_jq_doc,
			eval_ctx              = worker,
			eval_each             = session_eval_jq_each if s.each_prog != nil else nil,
			eval_each_ctx         = worker if s.each_prog != nil else nil,
			eval_each_count       = session_eval_jq_each_count if has_count else nil,
			emit_spine_length     = session_emit_jq_spine_length if has_count else nil,
			pred_eval             = session_eval_jq_pred if s.pred_prog != nil else nil,
			pred_ctx              = s if s.pred_prog != nil else nil,
			direct_tabular_cond   = opts.direct_tabular_cond,
			spine_collect         = session_eval_spine_collect if s.tail_prog != nil else nil,
			on_bad_record         = bad_cb if opts.skip_bad else nil,
			bad_ctx               = bad_ctx,
			workers               = wh,
			emit                  = opts.emit,
			read                  = opts.read,
			runner                = opts.runner,
			direct_out            = opts.direct_out,
			direct_csv_header     = opts.direct_csv_header,
			skip_bad              = opts.skip_bad,
			fast_json             = fast_main,
			fast_json_each        = fast_each,
			coalesce_emit         = opts.coalesce_emit,
			direct_append_nl      = opts.direct_append_nl,
			spine_collect_compact = opts.spine_collect_compact,
			eval_ctx_thread_safe  = !opts.disable_workers,
			rerun_whole_on_taint  = true,
			need_record_index     = s.need_record_index,
			file_index            = opts.file_index,
			file_path             = opts.file_path,
			allocator             = exec_alloc,
		}
	}
	return {}
}

// Updates `s.merge` after a `.Projection_Direct` run that emitted records directly without invoking `eval_*`.
@(private = "package")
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
		m.has_last = true
		m.last_falsy = res.last_falsy
	}
	if res.emitted > 0 && m.has_last_rec && m.last_was_err {
		if m.last_rec_key.file_idx < fidx || (m.last_rec_key.file_idx == fidx && (m.last_rec_key.rec_idx + 1 < res.records || (m.last_rec_hi > 0 && m.last_rec_hi < u64(len(src)) && len(bytes.trim_space(src[m.last_rec_hi:])) > 0))) {
			m.last_was_err = false
		}
	}
	sync.mutex_unlock(&s.merge_lock)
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
	eopts := session_make_exec_opts(s, worker, plan, opts)
	res = engine.execute(plan, dec, src, eopts)
	if res.err == .None || res.err == .Stopped {
		sync.mutex_lock(&s.merge_lock)
		if s.merge.has_err && s.merge.err_key.file_idx >= opts.file_index {
			if s.merge.err_msg != "" { delete(s.merge.err_msg, s.locked_alloc); s.merge.err_msg = "" }
			if s.merge.halt_msg != "" { delete(s.merge.halt_msg, s.locked_alloc); s.merge.halt_msg = "" }
			s.merge.has_err, s.merge.err_kind, s.merge.err_query_kind, s.merge.read_err, s.merge.halt_code = false, .None, .None, nil, 0
		}
		sync.mutex_unlock(&s.merge_lock)
	}
	if dec.kind == .Projection_Direct {
		session_record_direct_outcome(s, res, opts.file_index, src)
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
) -> engine.Exec_Result {
	eopts := session_make_exec_opts(s, worker, plan, opts)
	return engine.execute_files(plan, finputs, route_opts, eopts)
}
