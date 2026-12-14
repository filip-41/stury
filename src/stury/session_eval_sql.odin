package stury

import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lang/sql"

// SQL evaluation callbacks and pipeline finalization for `Query_Session`.

@(private = "file")
sql_bridge_sink :: proc(d: rawptr, val: query.Value) -> bool {
	b := (^Eval_Bridge)(d)
	defer query.release(&b.w.h, val)
	vt := query.type_of(val)
	if err := emit_session_value(b.w, val, b.meta, b.emit, "", true, false); err != .None {
		b.err = err
		return false
	}
	b.w.out_count += 1
	b.w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
	return true
}

@(private)
finish_sql_run_end :: proc(cur_w: ^Query_Worker, end: sql.Run_End, bridge_err: engine.Exec_Error) -> engine.Exec_Error {
	if bridge_err != .None {
		return bridge_err
	}
	s := cur_w.session
	switch end {
	case .Done:
		return .None
	case .Stopped:
		return .Stopped
	case .Tainted:
		cur_w.h.tainted = false
		if cur_w.sql_reset_on_taint && s != nil && s.sql_prog != nil && s.sql_prog.exec_mode == .Pipeline {
			prev_par_lim := cur_w.sql_run.parallel_limit_mode
			prev_par_cap := cur_w.sql_run.parallel_limit_cap
			sql.run_destroy(&cur_w.sql_run)
			if iend := sql.run_init(&cur_w.sql_run, s.sql_prog, &cur_w.h, cur_w.sql_aux, {
				budget       = s.budget,
				params       = cur_w.sql_params,
				shared_joins = s.sql_shared_joins,
				cancel       = s.cancel,
				embed_host   = &cur_w.embed_host,
				keep_origins = s.want_paths,
			}); iend != .Done {
				if is_budget_exceeded(s) {
					cur_w.err_query_kind = .Exceeded if s.budget.memory > 0 else .No_Memory
					return .No_Memory
				}
				if cur_w.err_msg != "" { delete(cur_w.err_msg, cur_w.alloc) }
				msg := sql.run_error_message(&cur_w.sql_run)
				cur_w.err_msg = strings.clone(msg if msg != "" else "SQL pipeline reset failed", cur_w.alloc)
				cur_w.err_query_kind = .Exceeded if iend == .Exceeded else .Failed
				sql.run_destroy(&cur_w.sql_run)
				return .No_Memory if iend == .Exceeded else .Failed
			}
			cur_w.sql_run.parallel_limit_mode = prev_par_lim
			cur_w.sql_run.parallel_limit_cap = prev_par_cap
			cur_w.sql_run.parallel_worker_emitted = 0
		}
		return .Tainted
	case .Exceeded:
		cur_w.err_query_kind = .Exceeded
		if is_budget_exceeded(s) {
			return .No_Memory
		}
		if cur_w.err_msg != "" { delete(cur_w.err_msg, cur_w.alloc) }
		msg := sql.run_error_message(&cur_w.sql_run)
		cur_w.err_msg = strings.clone(msg if msg != "" else "SQL budget exceeded", cur_w.alloc)
		return .Failed
	case .Failed:
		cur_w.err_query_kind = .Failed
		if cur_w.err_msg != "" { delete(cur_w.err_msg, cur_w.alloc) }
		msg := sql.run_error_message(&cur_w.sql_run)
		cur_w.err_msg = strings.clone(msg if msg != "" else "SQL runtime error", cur_w.alloc)
		return .Failed
	}
	return .None
}

session_eval_sql_value :: proc(cur_w: ^Query_Worker, inp: query.Value, is_framed: bool, meta: engine.Record_Meta, emit: engine.Emitter, as_row := false) -> engine.Exec_Error {
	s := cur_w.session
	was_unwritten := s.hooks.pre_eval_mark(s.hooks.ctx, cur_w) if s.hooks.pre_eval_mark != nil else false
	cur_w.sql_bridge = {w = cur_w, meta = meta, emit = emit}
	defer cur_w.sql_bridge = {}
	end := sql.run_row(&cur_w.sql_run, inp, sql_bridge_sink, &cur_w.sql_bridge) if as_row else sql.run_doc(&cur_w.sql_run, inp, is_framed, sql_bridge_sink, &cur_w.sql_bridge)
	ret := finish_sql_run_end(cur_w, end, cur_w.sql_bridge.err)
	if s.hooks.post_eval != nil {
		s.hooks.post_eval(s.hooks.ctx, cur_w, was_unwritten, &ret)
	}
	record_eval_outcome(s, cur_w, meta, ret, true)
	return ret
}

@(private = "file")
sql_doc_input :: proc(h: ^query.Heap, doc: ^tape.Document, prog: ^sql.Program) -> (inp: query.Value, err: engine.Exec_Error) {
	if doc == nil || len(doc.nodes) == 0 {
		return query.NULL, .None
	}
	if prog != nil && prog.exec_mode == .Pipeline && (prog.uses_facts || prog.plan.main.facts || prog.doc_plan.main.facts) {
		tmp := doc^
		tmp.flags -= {.Borrowed}
		tmp.flags += {.Owns_Src}
		cloned, cerr := tape.clone_document(&tmp, query.heap_allocator(h))
		if cerr != nil {
			return query.NULL, .No_Memory
		}
		v, st := query.document_value(h, cloned, owned = true)
		if st != .Ok {
			tape.destroy_document(&cloned)
			return query.NULL, .No_Memory if h.err.kind == .Memory else .Failed
		}
		return v, .None
	}
	v, st := query.document_value(h, doc^, owned = false)
	if st != .Ok {
		return query.NULL, .No_Memory if h.err.kind == .Memory else .Failed
	}
	return v, .None
}

@(private = "file")
eval_sql_with :: proc(w: ^Query_Worker, as_row: bool, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	if w == nil { return .No_Memory }
	s := w.session
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { session_release_worker(s, cur_w) }
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, true)
		return perr
	}
	inp, ierr := sql_doc_input(&cur_w.h, doc, s.sql_prog)
	if ierr != .None {
		cur_w.err_query_kind = .Exceeded if (ierr == .No_Memory && s.budget.memory > 0) else .No_Memory if ierr == .No_Memory else .Failed
		session_merge_outcome(s, cur_w, order_key_of(meta), ierr, true)
		return ierr
	}
	defer query.release(&cur_w.h, inp)
	return session_eval_sql_value(cur_w, inp, true if as_row else cur_w.sql_framed, meta, emit, as_row = as_row)
}

@(private)
session_eval_sql_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	return eval_sql_with((^Query_Worker)(ctx), false, doc, meta, emit)
}


// Fused column-batch feed: updates the worker's grouped SQL run from one
// decoded columnar batch. Emits nothing (groups finalize at pipeline end);
// a `.Tainted` result resets the run via `finish_sql_run_end` so the engine
// can rerun the generic whole path.
@(private)
session_agg_batch_sql :: proc(ctx: rawptr, batch: ^tape.Column_Batch) -> engine.Exec_Error {
	cur_w := (^Query_Worker)(ctx)
	if cur_w == nil || cur_w.session == nil || cur_w.session.sql_prog == nil {
		return .Unsupported
	}
	end := sql.feed_column_batch(&cur_w.sql_run, batch)
	ee := finish_sql_run_end(cur_w, end, .None)
	if ee != .None && ee != .Tainted {
		session_merge_outcome(cur_w.session, cur_w, {file_idx = max(int), lo = max(u64), rec_idx = max(u64)}, ee, false)
	}
	return ee
}

@(private)
session_eval_sql_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	return eval_sql_with((^Query_Worker)(ctx), true, doc, meta, emit)
}

@(private = "file")
eval_sql_pred_with :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	if w == nil { return false, .No_Memory }
	s := w.session
	if s == nil || s.sql_prog == nil { return false, .Unsupported }
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return false, perr }
	defer if acquired { session_release_worker(s, cur_w) }
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, false)
		return false, perr
	}
	inp := query.NULL
	if doc != nil && len(doc.nodes) > 0 {
		st: query.Status
		inp, st = query.document_value(&cur_w.h, doc^, owned = false)
		if st != .Ok {
			return false, doc_value_fail(s, cur_w, order_key_of(meta), false)
		}
	}
	defer query.release(&cur_w.h, inp)
	m, end := sql.eval_where(s.sql_prog, &cur_w.h, inp, {
		budget     = s.budget,
		params     = cur_w.sql_params,
		cancel     = s.cancel,
		embed_host = &cur_w.embed_host,
	})
	ee: engine.Exec_Error
	switch end {
	case .Done:
		return m, .None
	case .Stopped:
		ee = .Stopped
	case .Tainted:
		return false, .Tainted
	case .Exceeded:
		cur_w.err_query_kind = .Exceeded
		ee = .No_Memory if is_budget_exceeded(s) else .Failed
		if ee == .Failed {
			cur_w.err_msg = strings.clone("SQL budget exceeded", cur_w.alloc)
		}
	case .Failed:
		cur_w.err_query_kind = .Failed
		cur_w.err_msg = strings.clone("SQL runtime error", cur_w.alloc)
		ee = .Failed
	}
	session_merge_outcome(s, cur_w, order_key_of(meta), ee, false)
	return false, ee
}

@(private)
session_eval_sql_pred :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	s := (^Query_Session)(ctx)
	if s == nil || s.sql_prog == nil { return false, .Unsupported }
	w, ok := session_acquire_worker(s)
	if !ok { return false, .No_Memory }
	defer session_release_worker(s, w)
	return eval_sql_pred_with(w, doc, meta)
}

@(private)
session_eval_sql_pred_worker :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	return eval_sql_pred_with((^Query_Worker)(ctx), doc, meta)
}

session_finish_sql_pipeline :: proc(w: ^Query_Worker, emit: engine.Emitter, file_path := "") -> (emitted: u64, err: engine.Exec_Error) {
	if w == nil || w.session == nil || w.session.lang != .Sql || w.session.sql_prog == nil || w.session.sql_prog.exec_mode != .Pipeline {
		return 0, .None
	}
	if w.sql_run.finished {
		return 0, .None
	}
	s := w.session
	session_reset_worker_errs(w)
	end_meta := engine.Record_Meta{file_index = max(int), lo = max(u64), record_index = max(u64), file_path = file_path}
	w.sql_bridge = {w = w, meta = end_meta, emit = emit}
	defer w.sql_bridge = {}
	end := sql.run_finish(&w.sql_run, sql_bridge_sink, &w.sql_bridge)
	if end == .Stopped && w.sql_run.limit_reached && w.sql_bridge.err == .None {
		end = .Done
	}
	ret := finish_sql_run_end(w, end, w.sql_bridge.err)
	emitted = w.out_count
	session_merge_outcome(s, w, order_key_of(end_meta), ret, true)
	return emitted, ret
}

// Re-initializes a SQL worker's run state so the same worker can evaluate an independent file (`--each`).
session_reset_sql_run :: proc(w: ^Query_Worker) -> bool {
	if w == nil || w.session == nil || w.session.sql_prog == nil {
		return true
	}
	s := w.session
	sql.run_destroy(&w.sql_run)
	iend := sql.run_init(&w.sql_run, s.sql_prog, &w.h, w.sql_aux, {
		budget       = s.budget,
		params       = w.sql_params,
		shared_joins = s.sql_shared_joins,
		cancel       = s.cancel,
		embed_host   = &w.embed_host,
		keep_origins = s.want_paths,
	})
	if iend != .Done {
		sql.run_destroy(&w.sql_run)
		return false
	}
	w.sql_run.parallel_limit_mode = false
	w.sql_run.parallel_limit_cap = 0
	w.sql_run.parallel_worker_emitted = 0
	return true
}
