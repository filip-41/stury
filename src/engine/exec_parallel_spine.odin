package engine

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// `.Spine_Parallel` execution: per-element array splitting across worker threads
// for `.Stream`, `.Collect`, `.Reduce`, and `.Length`.

@(private)
spine_fallback_whole :: proc(dec: ^Decision, src: []u8, opts: ^Exec_Options, reran := false) -> Exec_Result {
	notify_worker_fallback(opts, opts.file_index, 0)
	if opts.eval == nil {
		return {err = .Failed}
	}
	wres := exec_whole(dec, src, opts)
	wres.reran_whole ||= reran
	return wres
}

@(private = "file")
spine_fallback :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	if opts.eval == nil {
		return {err = .Failed}
	}
	if dec.demand_mode != .Whole && dec.entry.supports_scan && plan != nil && plan.main.mode == .Partial {
		return exec_scan(plan, dec, src, opts)
	}
	return exec_whole(dec, src, opts)
}

@(private = "file")
finish_guard_emit :: #force_inline proc "contextless" (cerr: Exec_Error, g: Guard_Emit, res: ^Exec_Result) {
	res.emitted += g.emitted
	res.err = .Stopped if (g.stopped && cerr == .None) else cerr
}

@(private)
finish_spine_length :: proc(total_count: u64, opts: ^Exec_Options, res: ^Exec_Result) {
	g := Guard_Emit{inner = opts.emit}
	finish_guard_emit(opts.emit_spine_length(opts.eval_ctx, total_count, Emitter{fn = guard_emit_fn, data = &g}), g, res)
}

@(private)
finish_spine_gather :: proc(item_outputs: [][]u8, cb: Spine_Collect_Proc, opts: ^Exec_Options, res: ^Exec_Result) {
	g := Guard_Emit{inner = opts.emit}
	finish_guard_emit(cb(opts.eval_ctx, nil, item_outputs, Emitter{fn = guard_emit_fn, data = &g}), g, res)
}

@(private = "file")
check_spine_records_end :: proc(
	recs: ^tape.Records,
	dec: ^Decision,
	src: []u8,
	sp: ^query.Per_Element_Split,
	opts: ^Exec_Options,
	count: u64,
	res: ^Exec_Result,
) -> (fallback_whole, has_err: bool) {
	if recs.err != nil {
		if bo, is_bo := recs.err.(tape.Bad_Option); is_bo && bo.option == "framing" && count == 0 {
			return true, false
		}
		res.err, res.read_err = tape_err_kind(recs.err), recs.err
		return false, true
	}
	if count == 0 {
		if ans, ferr := find(src, sp.prefix, dec.spec, {stop_early = true}, build_tape_opts(opts, false), opts.allocator); ferr != nil || ans.outcome != .Found || ans.kind != .Array {
			return true, false
		}
	}
	return false, false
}

// Splits array elements reached by `prefix` across `opts.runner` in element order
// (`.Stream`, `.Collect`, `.Reduce`, `.Length`).
@(private)
exec_spine_parallel :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	if plan == nil {
		return spine_fallback_whole(dec, src, opts)
	}
	sp := &plan.hints.split
	is_length := sp.kind == .Length
	is_count := is_length && !sp.has_each
	is_gather := sp.kind == .Collect || sp.kind == .Reduce
	gather_cb := opts.spine_collect if is_gather else nil
	if dups_needs_build(dec.entry, opts.read.dups) || opts.read.dups == .First || (!is_count && opts.eval_each == nil) {
		return spine_fallback_whole(dec, src, opts)
	}
	if opts.runner == nil || opts.runner.threads <= 0 || len(src) < SPINE_PARALLEL_FROM ||
	   opts.read.budget.nodes != 0 ||
	   (sp.kind == .Collect && gather_cb == nil && (!opts.spine_collect_compact || sp.has_tail)) ||
	   (sp.kind == .Reduce && gather_cb == nil) ||
	   (is_length && (opts.emit_spine_length == nil || (!is_count && opts.eval_each_count == nil))) {
		return spine_fallback(plan, dec, src, opts)
	}

	can_par_each := can_parallel_eval(opts.workers.init != nil, opts.eval_each_ctx, true, opts.eval_ctx_thread_safe)
	if .Coarse_Spine_Json in dec.entry.caps && opts.read.pieces == nil && opts.read.tolerate == {} && opts.read.budget == {} &&
	   len(src) >= max(SPINE_PARALLEL_FROM, 4096) && (can_par_each || is_count) && opts.workers.merge == nil {
		if cres, handled := exec_spine_coarse_parallel(plan, dec, src, opts, is_length, is_count, is_gather, gather_cb); handled {
			return cres
		}
	}
	if is_gather && gather_cb == nil {
		return spine_fallback(plan, dec, src, opts)
	}

	recs, open_err_res, open_ok := open_framed_records(src, dec.spec, .Elements, build_tape_opts(opts, false), sp.prefix, opts)
	if !open_ok {
		return open_err_res if open_err_res.err == .No_Memory else spine_fallback_whole(dec, src, opts)
	}
	defer tape.destroy_records(recs)

	if is_count {
		res: Exec_Result
		bad: [1]tape.Record = ---
		t_parse := stats_tick_now() if opts.stats != nil else {}
		nbad := tape.records_validate(recs, bad[:], opts.allocator)
		if opts.stats != nil { opts.stats.parse_ms += stats_tick_ms(t_parse) }
		count := u64(recs.index)
		if nbad > 0 {
			res.err, res.read_err = tape_err_kind(bad[0].err), bad[0].err
			return res
		}
		if fb, herr := check_spine_records_end(recs, dec, src, sp, opts, count, &res); fb {
			return spine_fallback_whole(dec, src, opts)
		} else if herr {
			return res
		}
		res.records = count
		t_eval := stats_tick_now() if opts.stats != nil else {}
		finish_spine_length(count, opts, &res)
		if opts.stats != nil { opts.stats.eval_ms += stats_tick_ms(t_eval) }
		return res
	}

	use_partial := dec.entry.supports_scan && sp.each_demand.mode == .Partial
	dem, dem_owned, derr := prepare_demand(&sp.each_demand if use_partial else nil, dec.keep_facts || !use_partial, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}

	collected: [dynamic][]u8
	collected.allocator = opts.allocator
	defer if is_gather {
		for item in collected {
			delete(item, opts.allocator)
		}
		delete(collected)
	}

	Collect_Emit :: struct {
		list:  ^[dynamic][]u8,
		alloc: runtime.Allocator,
		oom:   bool,
	}
	collect_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
		ce := (^Collect_Emit)(data)
		copy_buf, merr := make([]u8, len(bytes), ce.alloc)
		if merr != nil {
			ce.oom = true
			return false
		}
		copy(copy_buf, bytes)
		if _, aerr := append(ce.list, copy_buf); aerr != nil {
			delete(copy_buf, ce.alloc)
			ce.oom = true
			return false
		}
		return true
	}

	each_opts := opts^
	each_opts.eval, each_opts.eval_ctx = opts.eval_each, opts.eval_each_ctx
	ce := Collect_Emit{list = &collected, alloc = opts.allocator}
	if is_gather {
		each_opts.emit = Emitter{fn = collect_emit_fn, data = &ce}
	}

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	res: Exec_Result
	downstream_emitted, length_total := u64(0), u64(0)
	track_stats := opts.stats != nil

	for {
		t_parse := stats_tick_now() if track_stats else {}
		n := tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		err_idx := -1
		for i in 0 ..< n {
			if out_recs[i].err != nil {
				err_idx = i
				break
			}
		}
		valid_n := err_idx if err_idx >= 0 else n
		if valid_n > 0 {
			t_eval := stats_tick_now() if track_stats else {}
			if is_length {
				cnt, csub := eval_spine_count_batch(src, out_recs[:valid_n], docs[:valid_n], !use_partial, res.records, can_par_each, &each_opts)
				if track_stats {
					opts.stats.eval_ms += stats_tick_ms(t_eval)
				}
				res.records += csub.records
				res.tainted ||= csub.tainted
				if csub.err == .Tainted && (opts.rerun_whole_on_taint || dec.rerun_safe) {
					return spine_fallback_whole(dec, src, opts, reran = true)
				}
				if csub.err != .None {
					res.err, res.read_err, res.write_err = csub.err, csub.read_err, csub.write_err
					return res
				}
				length_total += cnt
			} else {
				sub: Exec_Result
				if can_par_each && valid_n > 1 {
					sub = eval_record_batch_parallel(dec, src, out_recs[:valid_n], &each_opts, docs = docs[:valid_n], clear_partial = !use_partial, base_rec_idx = res.records)
				} else {
					_ = eval_serial_batch(dec, src, out_recs[:valid_n], docs[:valid_n], !use_partial, false, nil, &each_opts, &sub, rec_idx_bias = res.records)
				}
				if track_stats {
					opts.stats.eval_ms += stats_tick_ms(t_eval)
				}
				res.records += sub.records
				if sp.kind == .Stream {
					res.emitted += sub.emitted
					downstream_emitted += sub.emitted
				}
				res.tainted ||= sub.tainted
				res.reran_whole ||= sub.reran_whole
				if ce.oom || sub.err == .No_Memory {
					res.err = .No_Memory
					res.read_err = runtime.Allocator_Error.Out_Of_Memory if sub.read_err == nil else sub.read_err
					return res
				}
				if sub.err != .None {
					if sub.err == .Tainted && downstream_emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
						return spine_fallback_whole(dec, src, opts, reran = true)
					}
					res.err, res.read_err, res.write_err = sub.err, sub.read_err, sub.write_err
					return res
				}
			}
		}
		if err_idx >= 0 {
			res.records += 1
			res.bad_records += 1
			res.err, res.read_err = tape_err_kind(out_recs[err_idx].err), out_recs[err_idx].err
			return res
		}
	}
	if fb, herr := check_spine_records_end(recs, dec, src, sp, opts, res.records, &res); fb {
		return spine_fallback_whole(dec, src, opts)
	} else if herr {
		return res
	}
	if is_length {
		t_eval := stats_tick_now() if track_stats else {}
		finish_spine_length(length_total, opts, &res)
		if track_stats { opts.stats.eval_ms += stats_tick_ms(t_eval) }
	} else if is_gather && gather_cb != nil {
		t_eval := stats_tick_now() if track_stats else {}
		finish_spine_gather(collected[:], gather_cb, opts, &res)
		if track_stats { opts.stats.eval_ms += stats_tick_ms(t_eval) }
	}
	return res
}

@(private = "file")
eval_spine_count_batch :: proc(
	src: []u8,
	out_recs: []tape.Record,
	docs: []tape.Document,
	clear_partial: bool,
	base_rec_idx: u64,
	can_par_each: bool,
	each_opts: ^Exec_Options,
) -> (total: u64, res: Exec_Result) {
	if !can_par_each || len(out_recs) <= 1 {
		for r_info, i in out_recs {
			res.records += 1
			doc_val := docs[i]
			if clear_partial && doc_val.partial != nil {
				doc_val.partial = nil
			}
			cnt, err := each_opts.eval_each_count(each_opts.eval_ctx, &doc_val, make_record_meta(each_opts, base_rec_idx + u64(i), r_info, record_slice(src, r_info)))
			if err != .None {
				res.err, res.tainted = err, err == .Tainted
				return total, res
			}
			total += cnt
		}
		return total, res
	}

	Count_Slot :: struct #align(tape.CACHE_LINE) {
		count:   u64,
		records: u64,
		err:     Exec_Error,
	}
	n := len(out_recs)
	threads := each_opts.runner.threads if (each_opts.runner != nil && each_opts.runner.threads > 0) else 0
	nw := min(n, threads + 1)
	slots, serr := make([]Count_Slot, nw, each_opts.allocator)
	if serr != nil {
		return 0, {err = .No_Memory, read_err = serr}
	}
	defer delete(slots, each_opts.allocator)

	Count_Job :: struct {
		src:           []u8,
		out_recs:      []tape.Record,
		docs:          []tape.Document,
		clear_partial: bool,
		base_rec_idx:  u64,
		nw:            int,
		opts:          ^Exec_Options,
		slots:         []Count_Slot,
		alloc_wrap:    hook.Locked_Allocator,
	}
	job := Count_Job{src = src, out_recs = out_recs, docs = docs, clear_partial = clear_partial, base_rec_idx = base_rec_idx, nw = nw, opts = each_opts, slots = slots}
	hook.locked_allocator_init(&job.alloc_wrap, each_opts.allocator)

	worker_fn :: proc(arg: rawptr, k: int) {
		j := (^Count_Job)(arg)
		n_recs := len(j.out_recs)
		lo := int((i64(k) * i64(n_recs)) / i64(j.nw))
		hi := int((i64(k + 1) * i64(n_recs)) / i64(j.nw))
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		wctx := j.opts.eval_ctx
		has_wctx := false
		if j.opts.workers.init != nil {
			wctx = j.opts.workers.init(j.opts.eval_ctx, k, lalloc)
			has_wctx = true
		}
		defer if has_wctx && j.opts.workers.fini != nil {
			j.opts.workers.fini(j.opts.eval_ctx, k, wctx)
		}
		acc, done := u64(0), u64(0)
		for i in lo ..< hi {
			done += 1
			doc_val := j.docs[i]
			if j.clear_partial && doc_val.partial != nil {
				doc_val.partial = nil
			}
			cnt, err := j.opts.eval_each_count(wctx, &doc_val, make_record_meta(j.opts, j.base_rec_idx + u64(i), j.out_recs[i], record_slice(j.src, j.out_recs[i])))
			if err != .None {
				j.slots[k] = {count = acc, records = done, err = err}
				return
			}
			acc += cnt
		}
		j.slots[k] = {count = acc, records = done}
	}
	tape.fan_each(each_opts.runner, nw, worker_fn, &job)
	for s in slots {
		res.records += s.records
		if s.err != .None {
			res.err, res.tainted = s.err, s.err == .Tainted
			return total, res
		}
		total += s.count
	}
	return total, res
}
