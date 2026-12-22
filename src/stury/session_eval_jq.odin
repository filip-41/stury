package stury

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import ops_edit "stury:lib/ops/edit"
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
		w.err_not_string = e.kind == .Raised && e.detail == "" && !query.is_text(e.a)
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
		if err := emit_bridge_value(b.w, v, b.meta, b.emit, "", b.allow_tabular, b.compact_override, count_before = true); err != .None {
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
	count_e := !(use_each && s.collect_each)
	if perr := prepare_worker_doc(w, doc, meta); perr != .None {
		session_merge_outcome(s, w, order_key_of(meta), perr, count_e)
		return perr
	}
	run_ptr := &w.each_run if (use_each && w.has_each_run) else &w.run
	compact_ovr := use_each && s.collect_each
	was_unwritten := s.hooks.pre_eval_mark(s.hooks.ctx, w) if s.hooks.pre_eval_mark != nil else false

	ee: engine.Exec_Error
	if doc == nil || len(doc.nodes) == 0 {
		ee = session_run_jq_value(w, run_ptr, query.NULL, meta, emit, count_e, compact_ovr)
	} else if !use_each && s.needs_overlay && doc.partial == nil {
		inp, _, ost := query.overlay_from_doc(&w.h, doc^, doc_owned = false)
		if ost != .Ok {
			ee = doc_value_fail(s, w, order_key_of(meta), count_e)
		} else {
			_ = query.retain(inp)
			ee = session_run_jq_value(w, run_ptr, inp, meta, emit, count_e, compact_ovr)
			query.release(&w.h, inp)
		}
	} else {
		inp, st := query.document_value(&w.h, doc^, owned = false)
		if st != .Ok {
			ee = doc_value_fail(s, w, order_key_of(meta), count_e)
		} else {
			ee = session_run_jq_value(w, run_ptr, inp, meta, emit, count_e, compact_ovr)
		}
	}
	if s.hooks.post_eval != nil {
		s.hooks.post_eval(s.hooks.ctx, w, was_unwritten, &ee)
	}
	if ee == .Failed && !use_each && s.lang == .Jq && s.hooks.on_record_err != nil {
		if s.hooks.on_record_err(s.hooks.ctx, w, meta, count_e) {
			return .None
		}
	}
	record_eval_outcome(s, w, meta, ee, count_e)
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
	inp, _, oerr := open_worker_doc(w, doc, meta, false)
	if oerr != .None { return 0, oerr }
	run_ptr := &w.each_run if w.has_each_run else &w.run
	cnt, end := jq.run_count(run_ptr, inp)
	ee := finish_jq_end(w, run_ptr, end)
	if ee != .None {
		session_merge_outcome(s, w, order_key_of(meta), ee, false)
		return 0, ee
	}
	return cnt, .None
}

@(private)
session_emit_total :: proc(ctx: rawptr, total: u64, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	if w == nil || w.session == nil { return .No_Memory }
	s := w.session
	end_key := Order_Key{file_idx = max(int), lo = max(u64), rec_idx = max(u64)}
	if perr := prepare_worker_doc(w, nil, {}); perr != .None {
		session_merge_outcome(s, w, end_key, perr, true)
		return perr
	}
	w.out_count = 1
	w.last_falsy = false
	val := query.int_value(i64(total)) if total <= u64(max(i64)) else query.double_value(f64(total))
	ee := emit_session_value(w, val, {}, emit)
	if !((ee == .None || ee == .Stopped) && !s.track_exit_status && !w.nul_err) {
		session_merge_outcome(s, w, end_key, ee, true)
	}
	return ee
}

@(private = "file")
eval_jq_pred_with :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	if w == nil { return false, .No_Memory }
	s := w.session
	if s == nil || s.pred_prog == nil { return false, .Unsupported }
	inp, _, oerr := open_worker_doc(w, doc, meta, false)
	if oerr != .None { return false, oerr }
	found := false
	end := jq.run_value(&w.pred_run, inp, proc(d: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		p := (^bool)(d)
		defer query.release(h, v)
		vt := query.type_of(v)
		if vt != .Null && vt != .False && vt != .Absent { p^ = true }
		return !p^
	}, rawptr(&found))
	ee := finish_jq_end(w, &w.pred_run, end)
	if w.cancelled {
		session_merge_outcome(s, w, order_key_of(meta), .Stopped, false)
		return false, .Stopped
	}
	if ee == .None || ee == .Stopped {
		if sync.atomic_load(&s.had_any_err) != 0 {
			session_merge_outcome(s, w, order_key_of(meta), .None, true, rec_failed = false, rec_hi = meta.hi)
		}
		return found, .None
	}
	if ee == .Failed && s.pred_is_fold && w.err_query_kind != .Exceeded {
		return false, .Tainted
	}
	if ee == .Failed && !s.pred_is_fold && s.lang == .Jq && s.hooks.on_record_err != nil {
		if s.hooks.on_record_err(s.hooks.ctx, w, meta, true) {
			return false, .None
		}
	}
	session_merge_outcome(s, w, order_key_of(meta), ee, false)
	return false, ee
}

@(private)
session_eval_jq_pred :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	s := (^Query_Session)(ctx)
	return run_session_pred(s, s != nil && s.pred_prog != nil, doc, meta, eval_jq_pred_with)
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
	jq.run_init(&tail_run, s.tail_prog, &pw.h, pw.globals, jq.Run_Options{
		hooks        = &pw.hooks,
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

session_eval_jp_value :: proc(cur_w: ^Query_Worker, inp: query.Value, meta: engine.Record_Meta, emit: engine.Emitter, use_each := false) -> engine.Exec_Error {
	session_reset_worker_errs(cur_w)
	s := cur_w.session
	was_unwritten := s.hooks.pre_eval_mark(s.hooks.ctx, cur_w) if s.hooks.pre_eval_mark != nil else false
	cur_w.jp_bridge = {w = cur_w, meta = meta, emit = emit}
	defer cur_w.jp_bridge = {}
	jp_emit_cb :: proc(d: rawptr, val: query.Value, norm_path: string) -> bool {
		return eval_bridge_sink(d, val, norm_path, true)
	}
	end := jsonpath.run_each(&cur_w.jp_run, inp, jp_emit_cb, &cur_w.jp_bridge) if use_each else jsonpath.run_value(&cur_w.jp_run, inp, jp_emit_cb, &cur_w.jp_bridge)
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
			mem_budget := s.budget.memory if s != nil else 0
			qerr, exec_err := classify_query_heap_err(&e, mem_budget, is_budget_exceeded(s))
			cur_w.err_query_kind = qerr
			ret = exec_err
		}
	}
	if s.hooks.post_eval != nil {
		s.hooks.post_eval(s.hooks.ctx, cur_w, was_unwritten, &ret)
	}
	record_eval_outcome(s, cur_w, meta, ret, true)
	return ret
}

@(private = "file")
eval_jp_with :: proc(w: ^Query_Worker, use_each: bool, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	if w == nil { return .No_Memory }
	inp, release_inp, oerr := open_worker_doc(w, doc, meta, true, empty_val = query.ABSENT)
	if oerr != .None { return oerr }
	defer if release_inp { query.release(&w.h, inp) }
	return session_eval_jp_value(w, inp, meta, emit, use_each)
}

@(private)
session_eval_jp_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	return eval_jp_with((^Query_Worker)(ctx), false, doc, meta, emit)
}

@(private)
session_eval_jp_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	return eval_jp_with((^Query_Worker)(ctx), true, doc, meta, emit)
}

// Evaluates compiled jq update program `prog` against the current state of `ov` (preserving document-origin
// provenance) and reconciles the single resulting value back onto `ov`.
@(require_results)
overlay_apply_jq :: proc(
	ov: ^ops_edit.Overlay,
	prog: ^Jq_Program,
	budget := tape.Budget{},
	allocator := context.allocator,
) -> (res: Query_Result) {
	res.allocator = allocator
	if ov == nil || ov.base == nil {
		res.err, res.message = .Bad_Option, "overlay_apply_jq requires an initialized overlay"
		return res
	}
	if prog == nil || prog.prog == nil {
		res.err, res.message = .Bad_Option, "nil jq program"
		return res
	}

	h: query.Heap
	query.heap_init(&h, allocator, budget.memory, clamp_depth(budget.depth))
	defer query.heap_destroy(&h)

	orig_base := ov.base
	if len(orig_base.nodes) == 0 {
		res.err, res.message = .Failed, "overlay base document is empty"
		return res
	}

	// Build an evaluation view backed by a heap `Doc_Block` copy of `ov.base^` and keep that
	// `Doc_Block` alive through `reconcile_overlay`. Binding `ov.base = reconcile_base` for the
	// reconciliation call preserves base-document provenance (`&db.doc == ov.base`) for untouched
	// nodes (Excel formulas, scalar formatting, YAML comments, and array LCS anchors).
	reconcile_base: ^tape.Document
	inp: query.Value
	keep_ref := query.ABSENT
	defer if keep_ref.kind != .Absent { query.release(&h, keep_ref) }

	if ov.dirty {
		ov_val, bdoc, ost := query.overlay_from_existing(&h, ov)
		if ost != .Ok {
			e := query.take_error(&h)
			defer query.destroy_error(&h, &e)
			res.err = .Exceeded if (e.kind == .Memory && budget.memory > 0) else (.No_Memory if e.kind == .Memory else .Failed)
			return res
		}
		db_keep, dok := query.overlay_base_root(ov_val)
		if !dok {
			query.release(&h, ov_val)
			res.err, res.message = .Failed, "failed to prepare overlay evaluation view"
			return res
		}
		keep_ref = db_keep
		inp = ov_val
		reconcile_base = bdoc
	} else {
		ov_val, tmp_ov, ost := query.overlay_from_doc(&h, orig_base^, doc_owned = false)
		if ost != .Ok {
			res.err = .Exceeded if budget.memory > 0 else .No_Memory
			return res
		}
		keep_ref = ov_val
		doc_inp, dok := query.overlay_base_root(ov_val)
		if !dok {
			res.err, res.message = .Failed, "failed to prepare base document view"
			return res
		}
		inp = doc_inp
		reconcile_base = tmp_ov.base
	}

	Collect_Ctx :: struct {
		outs: [dynamic]query.Value,
		oom:  bool,
	}
	cctx := Collect_Ctx{outs = make([dynamic]query.Value, 0, 2, allocator)}
	defer {
		for v in cctx.outs { query.release(&h, v) }
		delete(cctx.outs)
	}

	collect_cb :: proc(data: rawptr, v: query.Value, heap: ^query.Heap) -> bool {
		c := (^Collect_Ctx)(data)
		if len(c.outs) >= 2 {
			query.release(heap, v)
			return false
		}
		if _, aerr := append(&c.outs, v); aerr != nil {
			query.release(heap, v)
			c.oom = true
			return false
		}
		return true
	}

	run: jq.Run
	steps := int(min(budget.steps, u64(max(int)))) if budget.steps > 0 else 0
	jq.run_init(&run, prog.prog, &h, nil, jq.Run_Options{steps = steps, keep_origins = true})
	defer jq.run_destroy(&run)

	end := jq.run_value(&run, inp, collect_cb, &cctx)
	if cctx.oom {
		res.err = .No_Memory
		return res
	}
	switch end {
	case .Done:
	case .Stopped:
		if len(cctx.outs) > 1 {
			res.err, res.message = .Failed, "jq update filter must produce exactly 1 output"
			return res
		}
		res.err = .Stopped
		return res
	case .Halted:
		res.err = .Halted
		hs := jq.run_halt(&run)
		if msg := session_format_halt_text(&h, hs, allocator); len(msg) > 0 {
			res.message, res.message_owned = msg, true
		} else {
			res.message = "jq update program halted"
		}
		return res
	case .Tainted:
		res.err, res.message = .Tainted, "partial document read miss"
		return res
	case .Failed:
		e := query.take_error(&h)
		defer query.destroy_error(&h, &e)
		if e.kind == .Budget || e.kind == .Depth || (e.kind == .Memory && budget.memory > 0) {
			res.err = .Exceeded
		} else if e.kind == .Memory {
			res.err = .No_Memory
		} else {
			res.err = .Failed
		}
		if msg := jq.error_message(&h, &e, allocator); len(msg) > 0 {
			res.message, res.message_owned = msg, true
		} else if len(e.detail) > 0 {
			if cl, cerr := strings.clone(e.detail, allocator); cerr == nil && len(cl) > 0 {
				res.message, res.message_owned = cl, true
			}
		}
		return res
	}

	if len(cctx.outs) != 1 {
		res.err, res.message = .Failed, "jq update filter must produce exactly 1 output"
		return res
	}
	ov.base = reconcile_base
	defer ov.base = orig_base
	if rerr := query.reconcile_overlay(&h, ov, cctx.outs[0]); rerr != nil {
		res.edit_err = rerr
		return res
	}
	return res
}
