package stury

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"

// jq and RFC 9535 JSONPath evaluation callbacks for `Query_Session`, plus shared eval outcome helpers.

@(private)
doc_value_fail :: proc(s: ^Query_Session, w: ^Query_Worker, key: Order_Key, count_e: bool) -> engine.Exec_Error {
	w.err_query_kind = .Exceeded if s.budget.memory > 0 else .No_Memory
	ee := engine.Exec_Error.Failed if s.budget.memory > 0 else .No_Memory
	session_merge_outcome(s, w, key, ee, count_e)
	return ee
}

@(private)
record_eval_outcome :: #force_inline proc(
	s: ^Query_Session,
	w: ^Query_Worker,
	meta: engine.Record_Meta,
	ee: engine.Exec_Error,
	count_e: bool,
) {
	if ee == .None && count_e {
		ok_key := order_key_of(meta)
		if !w.has_ok_rec || !order_key_lt(ok_key, w.max_ok_key) {
			w.has_ok_rec, w.max_ok_key = true, ok_key
		}
	}
	if !((ee == .None || ee == .Stopped) && !s.track_exit_status && !w.nul_err && !w.cancelled && sync.atomic_load(&s.had_any_err) == 0) {
		session_merge_outcome(s, w, order_key_of(meta), ee, count_e, rec_failed = false)
	}
}

// ---- jq evaluation

@(private = "file")
finish_jq_end :: proc(w: ^Query_Worker, run_ptr: ^jq.Run, end: jq.Run_End) -> engine.Exec_Error {
	if jq.run_cancelled(run_ptr) {
		w.cancelled = true
		w.err_query_kind = .Stopped
		return .Stopped
	}
	if w.h.tainted || end == .Tainted { return .Tainted }
	switch end {
	case .Done:    return .None
	case .Stopped: return .Stopped
	case .Tainted: return .Tainted
	case .Halted:
		hs := jq.run_halt(run_ptr)
		w.has_halt, w.halt_code = true, hs.code
		w.err_query_kind = .Halted
		if msg := session_format_halt_text(&w.h, hs, w.alloc); msg != "" {
			if w.halt_msg != "" { delete(w.halt_msg, w.alloc) }
			w.halt_msg = msg
		}
		return .Halted
	case .Failed:
		e := query.take_error(&w.h)
		defer query.destroy_error(&w.h, &e)
		s := w.session
		if e.kind == .Memory || is_budget_exceeded(s) {
			w.err_query_kind = .Exceeded if (s != nil && s.budget.memory > 0) else .No_Memory
			return .No_Memory
		}
		if e.kind == .Budget || e.kind == .Depth {
			w.err_query_kind = .Exceeded
		} else {
			w.err_query_kind = .Failed
		}
		if w.err_msg != "" { delete(w.err_msg, w.alloc); w.err_msg = "" }
		w.err_msg = jq.error_message(&w.h, &e, w.alloc)
		return .Failed
	}
	return .None
}

session_run_jq_value :: proc(
	w: ^Query_Worker,
	run_ptr: ^jq.Run,
	inp: query.Value,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	allow_tabular := true,
	compact_override := false,
) -> engine.Exec_Error {
	session_reset_worker_errs(w)
	w.jq_bridge = {w = w, meta = meta, emit = emit, allow_tabular = allow_tabular, compact_override = compact_override}
	defer w.jq_bridge = {}
	end := jq.run_value(run_ptr, inp, proc(d: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		b := (^Jq_Eval_Bridge)(d)
		defer query.release(h, v)
		vt := query.type_of(v)
		b.w.out_count += 1
		b.w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
		if err := emit_session_value(b.w, v, b.meta, b.emit, "", b.allow_tabular, b.compact_override); err != .None {
			b.err = err
			return false
		}
		return true
	}, &w.jq_bridge)
	if w.jq_bridge.err != .None { return w.jq_bridge.err }
	return finish_jq_end(w, run_ptr, end)
}

@(private = "file")
eval_jq_with :: proc(w: ^Query_Worker, use_each: bool, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	s := w.session
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { session_release_worker(s, cur_w) }

	count_e := !(use_each && s.collect_each)
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, count_e)
		return perr
	}
	run_ptr := &cur_w.each_run if (use_each && cur_w.has_each_run) else &cur_w.run
	compact_ovr := use_each && s.collect_each
	was_unwritten := s.hooks.pre_eval_mark(s.hooks.ctx, cur_w) if s.hooks.pre_eval_mark != nil else false

	ee: engine.Exec_Error
	if doc == nil || len(doc.nodes) == 0 {
		ee = session_run_jq_value(cur_w, run_ptr, query.NULL, meta, emit, count_e, compact_ovr)
	} else if !use_each && s.needs_overlay && doc.partial == nil {
		inp, _, ost := query.overlay_from_doc(&cur_w.h, doc^, doc_owned = false)
		if ost != .Ok {
			cur_w.err_query_kind = .Exceeded if s.budget.memory > 0 else .No_Memory
			ee = .No_Memory if s.budget.memory == 0 else .Failed
		} else {
			_ = query.retain(inp)
			ee = session_run_jq_value(cur_w, run_ptr, inp, meta, emit, count_e, compact_ovr)
			query.release(&cur_w.h, inp)
		}
	} else {
		inp, st := query.document_value(&cur_w.h, doc^, owned = false)
		if st != .Ok {
			cur_w.err_query_kind = .Exceeded if s.budget.memory > 0 else .No_Memory
			ee = .No_Memory if s.budget.memory == 0 else .Failed
		} else {
			ee = session_run_jq_value(cur_w, run_ptr, inp, meta, emit, count_e, compact_ovr)
		}
	}
	if s.hooks.post_eval != nil {
		s.hooks.post_eval(s.hooks.ctx, cur_w, was_unwritten, &ee)
	}
	if ee == .Failed && !use_each && s.lang == .Jq && s.hooks.on_record_err != nil {
		if s.hooks.on_record_err(s.hooks.ctx, cur_w, meta, count_e) {
			return .None
		}
	}
	record_eval_outcome(s, cur_w, meta, ee, count_e)
	return ee
}

@(private)
session_eval_jq_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	return eval_jq_with(w, false, doc, meta, emit) if w != nil else .No_Memory
}

@(private)
session_eval_jq_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	return eval_jq_with(w, true, doc, meta, emit) if w != nil else .No_Memory
}

@(private)
session_eval_jq_each_count :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (count: u64, err: engine.Exec_Error) {
	w := (^Query_Worker)(ctx)
	if w == nil { return 0, .No_Memory }
	s := w.session
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return 0, perr }
	defer if acquired { session_release_worker(s, cur_w) }
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, false)
		return 0, perr
	}
	inp := query.NULL
	if doc != nil && len(doc.nodes) > 0 {
		st: query.Status
		inp, st = query.document_value(&cur_w.h, doc^, owned = false)
		if st != .Ok {
			return 0, doc_value_fail(s, cur_w, order_key_of(meta), false)
		}
	}
	run_ptr := &cur_w.each_run if cur_w.has_each_run else &cur_w.run
	cnt, end := jq.run_count(run_ptr, inp)
	ee := finish_jq_end(cur_w, run_ptr, end)
	if ee != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), ee, false)
		return 0, ee
	}
	return cnt, .None
}

@(private)
session_emit_jq_spine_length :: proc(ctx: rawptr, total: u64, emit: engine.Emitter) -> engine.Exec_Error {
	pw := (^Query_Worker)(ctx)
	if pw == nil || pw.session == nil { return .No_Memory }
	s := pw.session
	cur_w, acquired, perr := prepare_worker_doc(pw, nil, {})
	if cur_w == nil { return perr }
	defer if acquired { session_release_worker(s, cur_w) }
	end_key := Order_Key{file_idx = max(int), lo = max(u64), rec_idx = max(u64)}
	if perr != .None {
		session_merge_outcome(s, cur_w, end_key, perr, true)
		return perr
	}
	cur_w.out_count = 1
	val := query.int_value(i64(total)) if total <= u64(max(i64)) else query.double_value(f64(total))
	ee := emit_session_value(cur_w, val, {}, emit)
	if !((ee == .None || ee == .Stopped) && !s.track_exit_status && !cur_w.nul_err) {
		session_merge_outcome(s, cur_w, end_key, ee, true)
	}
	return ee
}

@(private = "file")
Jq_Pred_State :: struct {
	matched: bool,
}

@(private = "file")
eval_jq_pred_with :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	if w == nil { return false, .No_Memory }
	s := w.session
	if s == nil || s.pred_prog == nil { return false, .Unsupported }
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
	ps := Jq_Pred_State{}
	end := jq.run_value(&cur_w.pred_run, inp, proc(d: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		p := (^Jq_Pred_State)(d)
		defer query.release(h, v)
		vt := query.type_of(v)
		if vt != .Null && vt != .False && vt != .Absent { p.matched = true }
		return !p.matched
	}, &ps)
	ee := finish_jq_end(cur_w, &cur_w.pred_run, end)
	if cur_w.cancelled {
		session_merge_outcome(s, cur_w, order_key_of(meta), .Stopped, false)
		return false, .Stopped
	}
	if ee == .None || ee == .Stopped {
		if sync.atomic_load(&s.had_any_err) != 0 {
			session_merge_outcome(s, cur_w, order_key_of(meta), .None, true, rec_failed = false, rec_hi = meta.hi)
		}
		return ps.matched, .None
	}
	if ee == .Failed && s.lang == .Jq && s.hooks.on_record_err != nil {
		if s.hooks.on_record_err(s.hooks.ctx, cur_w, meta, true) {
			return false, .None
		}
	}
	session_merge_outcome(s, cur_w, order_key_of(meta), ee, false)
	return false, ee
}

@(private)
session_eval_jq_pred :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	s := (^Query_Session)(ctx)
	if s == nil || s.pred_prog == nil { return false, .Unsupported }
	w, ok := session_acquire_worker(s)
	if !ok { return false, .No_Memory }
	defer session_release_worker(s, w)
	return eval_jq_pred_with(w, doc, meta)
}

@(private)
session_eval_jq_pred_worker :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	return eval_jq_pred_with((^Query_Worker)(ctx), doc, meta)
}

@(private)
session_eval_spine_collect :: proc(ctx: rawptr, _: ^tape.Document, item_outputs: [][]u8, emit: engine.Emitter) -> engine.Exec_Error {
	pw := (^Query_Worker)(ctx)
	if pw == nil || pw.session == nil || pw.session.tail_prog == nil { return .Failed }
	s := pw.session
	balloc := s.budget_alloc if s.budget_alloc.procedure != nil else s.locked_alloc

	// Compute exact JSON array byte length in one pass so we allocate once with zero growth copies.
	total := 2
	for item, idx in item_outputs {
		add := len(item) + (1 if idx > 0 else 0)
		if add > max(int) - total {
			return .No_Memory
		}
		total += add
	}
	buf: [dynamic]u8
	buf.allocator = balloc
	if rerr := non_zero_reserve(&buf, total); rerr != nil || cap(buf) < total {
		delete(buf)
		return .No_Memory
	}
	defer delete(buf)
	non_zero_resize(&buf, total)
	buf[0] = '['
	pos := 1
	for item, idx in item_outputs {
		if idx > 0 {
			buf[pos] = ','
			pos += 1
		}
		copy(buf[pos:], item)
		pos += len(item)
	}
	buf[pos] = ']'

	ro := tape.Options{budget = s.budget}
	if s.budget_exceeded != nil && s.budget.memory > 0 { ro.scratch = balloc }
	adoc, berr := engine.build(buf[:], engine.spec_of_id(.Json), ro, balloc)
	if berr != nil {
		sync.mutex_lock(&s.merge_lock)
		if s.merge.read_err == nil { s.merge.read_err = berr }
		sync.mutex_unlock(&s.merge_lock)
		if is_budget_exceeded(s) { return .No_Memory }
		if _, is_a := berr.(runtime.Allocator_Error); is_a { return .No_Memory }
		if ex, is_ex := berr.(tape.Exceeded); is_ex && ex.kind == .Memory { return .No_Memory }
		return .Read_Error
	}
	defer tape.destroy_document(&adoc)

	// Run tail on `pw` directly (it is exclusive and already holds any caller writer handles).
	pw.h.tainted = false
	query.clear_error(&pw.h)
	tail_run: jq.Run
	jq.run_init(&tail_run, s.tail_prog, &pw.h, pw.globals, &pw.hooks, jq.Run_Options{
		steps        = int(min(s.budget.steps, u64(max(int)))),
		cancel       = s.cancel,
		keep_origins = s.want_paths,
		embed_vars   = pw.jq_embed_aux,
	})
	defer jq.run_destroy(&tail_run)
	end_key := Order_Key{file_idx = max(int), lo = max(u64), rec_idx = max(u64)}
	inp, st := query.document_value(&pw.h, adoc, owned = false)
	if st != .Ok {
		return doc_value_fail(s, pw, end_key, true)
	}
	ee := session_run_jq_value(pw, &tail_run, inp, {}, emit, allow_tabular = true, compact_override = false)
	session_merge_outcome(s, pw, end_key, ee, true)
	return ee
}

// ---- JSONPath evaluation

session_eval_jp_value :: proc(cur_w: ^Query_Worker, inp: query.Value, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	s := cur_w.session
	was_unwritten := s.hooks.pre_eval_mark(s.hooks.ctx, cur_w) if s.hooks.pre_eval_mark != nil else false
	cur_w.jp_bridge = {w = cur_w, meta = meta, emit = emit}
	defer cur_w.jp_bridge = {}
	end := jsonpath.run_value(&cur_w.jp_run, inp, proc(d: rawptr, val: query.Value, norm_path: string) -> bool {
		b := (^Eval_Bridge)(d)
		defer query.release(&b.w.h, val)
		vt := query.type_of(val)
		b.w.out_count += 1
		b.w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
		if err := emit_session_value(b.w, val, b.meta, b.emit, norm_path, true, false); err != .None {
			b.err = err
			return false
		}
		return true
	}, &cur_w.jp_bridge)
	ret := cur_w.jp_bridge.err
	if ret == .None {
		switch end {
		case .Done:
		case .Stopped: ret = .Stopped
		case .Tainted: ret = .Tainted
		case .Exceeded:
			if s != nil && s.cancel != nil && intrinsics.atomic_load_explicit(s.cancel, .Relaxed) != 0 {
				cur_w.cancelled = true
				ret = .Stopped
			} else {
				cur_w.err_query_kind = .Exceeded
				ret = .Failed
			}
		case .Failed:
			e := query.take_error(&cur_w.h)
			defer query.destroy_error(&cur_w.h, &e)
			if e.kind == .Memory || is_budget_exceeded(s) {
				cur_w.err_query_kind = .Exceeded if (s != nil && s.budget.memory > 0) else .No_Memory
				ret = .Failed if cur_w.err_query_kind == .Exceeded else .No_Memory
			} else {
				cur_w.err_query_kind = .Failed
				ret = .Failed
			}
		}
	}
	if s.hooks.post_eval != nil {
		s.hooks.post_eval(s.hooks.ctx, cur_w, was_unwritten, &ret)
	}
	record_eval_outcome(s, cur_w, meta, ret, true)
	return ret
}

@(private)
session_eval_jp_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	if w == nil { return .No_Memory }
	s := w.session
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { session_release_worker(s, cur_w) }
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, true)
		return perr
	}
	inp := query.ABSENT
	if doc != nil {
		st: query.Status
		inp, st = query.document_value(&cur_w.h, doc^, owned = false)
		if st != .Ok {
			return doc_value_fail(s, cur_w, order_key_of(meta), true)
		}
	}
	defer query.release(&cur_w.h, inp)
	return session_eval_jp_value(cur_w, inp, meta, emit)
}
