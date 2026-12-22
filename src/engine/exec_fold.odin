package engine

import "base:runtime"
import "core:time"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// `.Fold`: structural fold over a framed record stream or single-document array prefix
// (`Count`, `Count_If`, `First`, `Last`, `Index`) without building intermediate collections.
// Every mode validates the bytes it reads before emitting; unless `stop_early`, trailing records are validated too.

@(private = "file")
fold_is_records :: #force_inline proc "contextless" (fold: ^query.Fold_Hint, dec: ^Decision) -> bool {
	return (fold.source == .Records && dec.framing != .Single) ||
		(fold.source == .Array_Prefix && len(fold.prefix) == 0 && dec.slurp && dec.framing != .Single)
}

@(private = "file")
fold_root_array_prefix :: #force_inline proc "contextless" (fold: ^query.Fold_Hint, dec: ^Decision) -> bool {
	return !fold_is_records(fold, dec)
}

@(private)
exec_fold :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	if plan == nil || dec.keep_origins || dups_needs_build(dec.entry, opts.read.dups) ||
	   (fold_root_array_prefix(&plan.hints.fold, dec) && opts.read.budget.nodes != 0) ||
	   (plan.hints.fold.source == .Records && dec.framing == .Single && len(plan.hints.fold.prefix) != 0) {
		return fold_fallback(plan, dec, src, opts)
	}
	fold := &plan.hints.fold
	switch fold.kind {
	case .Count:
		return exec_fold_count(plan, dec, src, fold, opts)
	case .Count_If:
		return exec_fold_count_if(plan, dec, src, fold, opts)
	case .First, .Last, .Index:
		return exec_fold_select(plan, dec, src, fold, opts)
	case .First_If:
		return exec_fold_first_if(plan, dec, src, fold, opts)
	case .Sum, .Avg, .Min, .Max:
		return exec_fold_aggregate(plan, dec, src, fold, opts)
	case .None:
	}
	return fold_fallback(plan, dec, src, opts)
}

@(private = "file")
fold_fallback :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	opts: ^Exec_Options,
	force_whole := false,
	reran := false,
) -> Exec_Result {
	if dec.slurp {
		return {err = .Tainted, tainted = true}
	}
	if dec.framing != .Single {
		if opts.eval == nil {
			return {err = .Tainted, tainted = true}
		}
		wres := exec_records(plan, dec, src, opts, dec.parallel, force_whole = force_whole)
		wres.reran_whole ||= reran
		return wres
	}
	if opts.eval == nil {
		return {err = .Failed}
	}
	if !force_whole && dec.demand_mode != .Whole && dec.entry.supports_scan && plan != nil && plan.main.mode == .Partial {
		return exec_scan(plan, dec, src, opts)
	}
	wres := exec_whole(dec, src, opts)
	wres.reran_whole ||= reran
	return wres
}

@(private = "file")
open_fold_records :: proc(
	fold: ^query.Fold_Hint,
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	opts: ^Exec_Options,
) -> (
	recs: ^tape.Records,
	err_res: Exec_Result,
	fallback: bool,
	ok: bool,
) {
	tf: tape.Framing
	path: []tape.Step
	if fold_is_records(fold, dec) {
		framed: bool
		tf, framed = to_tape_framing(dec.framing)
		if !framed {
			return nil, {}, true, false
		}
	} else {
		if fold.source == .Records && len(fold.prefix) != 0 {
			return nil, {}, true, false
		}
		tf = .Elements
		path = fold.prefix
	}
	r, open_err_res, open_ok := open_framed_records(src, dec.spec, tf, ro, path, opts)
	if !open_ok {
		if open_err_res.err == .No_Memory {
			return nil, open_err_res, false, false
		}
		if fold_root_array_prefix(fold, dec) {
			if bo, is_bo := open_err_res.read_err.(tape.Bad_Option); is_bo && bo.option == "framing" {
				return nil, {}, true, false
			}
		}
		return nil, open_err_res, false, false
	}
	return r, {}, false, true
}

// Drains all remaining records in `recs` via zero-DOM validation, routing any faulting record through
// `handle_bad_record`. Returns `false` if a non-skipped fault stopped validation.
@(private = "file")
validate_remaining_records :: proc(recs: ^tape.Records, src: []u8, opts: ^Exec_Options, res: ^Exec_Result) -> bool {
	bad: [RECORD_BATCH_SIZE]tape.Record = ---
	track_stats := opts.stats != nil
	for {
		if exec_cancelled(opts.cancel) {
			res.err = .Stopped
			return false
		}
		t_parse := stats_tick_now() if track_stats else {}
		nbad := tape.records_validate(recs, bad[:], opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		for i in 0 ..< nbad {
			if !handle_bad_record(opts, src, bad[i], res) {
				return false
			}
		}
		if nbad < len(bad) {
			break
		}
	}
	return true
}

// Strictly validates every trailing record in `recs` (or the full columnar input) before emitting a selected record.
@(private = "file")
validate_fold_tail :: proc(
	recs: ^tape.Records,
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	is_columnar: bool,
	opts: ^Exec_Options,
	res: ^Exec_Result,
) -> bool {
	if is_columnar {
		t_parse := stats_tick_now() if opts.stats != nil else {}
		verr := validate(src, dec.spec, ro, opts.allocator)
		if opts.stats != nil {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if verr != nil {
			res.err, res.read_err = tape_err_kind(verr), verr
			return false
		}
		return true
	}
	return validate_remaining_records(recs, src, opts, res)
}

@(private = "file")
Fold_Pred_Step :: enum u8 {
	Continue,
	Matched,
	Stop,
}

// Shared bad-record handling and predicate evaluation step for `.Count_If` and `.First_If`.
@(private = "file")
eval_fold_pred_record :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	cw: ^query.Conditional_Whole,
	r_info: tape.Record,
	doc: ^tape.Document,
	opts: ^Exec_Options,
	pred_heap: ^query.Heap,
	pred_heap_ready: ^bool,
	t_eval: ^time.Tick,
	res: ^Exec_Result,
	tot_nodes: ^u64 = nil,
) -> (step: Fold_Pred_Step, raw: []u8, meta: Record_Meta, stop_res: Exec_Result) {
	track_stats := opts.stats != nil
	if r_info.err != nil {
		if track_stats {
			opts.stats.eval_ms += stats_tick_ms(t_eval^)
		}
		if !handle_bad_record(opts, src, r_info, res) {
			return .Stop, nil, {}, res^
		}
		if track_stats {
			t_eval^ = stats_tick_now()
		}
		return .Continue, nil, {}, {}
	}
	raw = record_slice(src, r_info)
	meta = make_record_meta(opts, res.records, r_info, raw)
	res.records += 1
	if track_stats && tot_nodes != nil {
		tot_nodes^ += u64(len(doc.nodes))
	}
	matched, wrong, perr := eval_predicate_doc(doc, cw, meta, opts, pred_heap, pred_heap_ready, &res.saw_str_num_cmp)
	if wrong || perr == .Tainted {
		if track_stats {
			opts.stats.eval_ms += stats_tick_ms(t_eval^)
		}
		stats_set_fallback(opts.stats, "partial_scan_tainted" if perr == .Tainted else "predicate_type_mismatch")
		return .Stop, nil, {}, fold_fallback(plan, dec, src, opts, force_whole = true, reran = perr == .Tainted)
	}
	if perr != .None {
		if track_stats {
			opts.stats.eval_ms += stats_tick_ms(t_eval^)
		}
		res.err = perr
		return .Stop, nil, {}, res^
	}
	return .Matched if matched else .Continue, raw, meta, {}
}

// ---- `.Count`

@(private = "file")
fold_prefix_end :: proc(
	recs: ^tape.Records,
	dec: ^Decision,
	plan: ^query.Plan,
	fold: ^query.Fold_Hint,
	src: []u8,
	opts: ^Exec_Options,
	count: u64,
	res: ^Exec_Result,
) -> (handled: bool, out: Exec_Result) {
	if fb, herr := check_prefix_records_end(recs, dec, src, fold_root_array_prefix(fold, dec), fold.prefix, opts, count, res); fb {
		return true, fold_fallback(plan, dec, src, opts)
	} else if herr {
		return true, res^
	}
	return false, {}
}

@(private = "file")
exec_fold_count :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	fold: ^query.Fold_Hint,
	opts: ^Exec_Options,
) -> Exec_Result {
	if opts.emit_total == nil {
		return fold_fallback(plan, dec, src, opts)
	}
	track_stats := opts.stats != nil

	// O(1) columnar metadata count (Parquet footer / Arrow IPC batches) for both SQL and slurp count.
	if fold_is_records(fold, dec) && dec.framing == .Elements && !opts.skip_bad && opts.read.budget == {} && opts.read.pieces == nil {
		t_parse := stats_tick_now() if track_stats else {}
		n, supported, cerr := count_rows(src, dec.spec, opts.read, opts.allocator)
		if supported {
			if track_stats {
				opts.stats.parse_ms += stats_tick_ms(t_parse)
			}
			if cerr != nil {
				return {err = tape_err_kind(cerr), read_err = cerr}
			}
			res := Exec_Result{records = n}
			finish_emit_total(n, opts, &res)
			if track_stats {
				stats_add_records(opts.stats, n, n, 0)
			}
			return res
		}
	}

	if fold_is_records(fold, dec) && dec.parallel && opts.read.pieces == nil {
		if pres, handled := exec_fold_json_parallel(plan, dec, src, fold, nil, opts); handled {
			return pres
		}
	}

	ro := build_tape_opts(opts, allow_parallel = false)
	recs, open_err_res, open_fb, open_ok := open_fold_records(fold, dec, src, ro, opts)
	if !open_ok {
		return fold_fallback(plan, dec, src, opts) if open_fb else open_err_res
	}
	defer tape.destroy_records(recs)

	res: Exec_Result
	if !validate_remaining_records(recs, src, opts, &res) {
		return res
	}
	total_recs := u64(recs.index)
	if done, fout := fold_prefix_end(recs, dec, plan, fold, src, opts, total_recs, &res); done { return fout }
	good_count := total_recs - res.bad_records if total_recs >= res.bad_records else 0
	res.records = total_recs
	finish_emit_total(good_count, opts, &res)
	if track_stats {
		stats_add_records(opts.stats, total_recs, good_count, 0)
	}
	return res
}

// ---- `.Count_If`

@(private = "file")
exec_fold_count_if :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	fold: ^query.Fold_Hint,
	opts: ^Exec_Options,
) -> Exec_Result {
	cw := fold.pred
	// Bail before consuming records if `on_bad_record` is installed, since a late `wrong_kind`/taint
	// fallback would otherwise report the same bad records a second time.
	if cw == nil || opts.emit_total == nil || opts.on_bad_record != nil ||
	   (!query.conditional_has_fast_pred(cw) && opts.pred_eval == nil) || opts.read.dups == .First {
		return fold_fallback(plan, dec, src, opts)
	}
	dem, dem_owned, derr := prepare_demand(&cw.pred_demand, keep_facts = false, alloc = opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}

	if fold_is_records(fold, dec) && dec.parallel && opts.read.pieces == nil {
		if pres, handled := exec_fold_json_parallel(plan, dec, src, fold, &dem, opts); handled {
			return pres
		}
	}

	ro := build_tape_opts(opts, allow_parallel = false)
	recs, open_err_res, open_fb, open_ok := open_fold_records(fold, dec, src, ro, opts)
	if !open_ok {
		return fold_fallback(plan, dec, src, opts) if open_fb else open_err_res
	}
	defer tape.destroy_records(recs)

	pred_heap: query.Heap
	pred_heap_ready := false
	defer if pred_heap_ready {
		query.heap_destroy(&pred_heap)
	}

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	res: Exec_Result
	matched_count: u64
	tot_nodes: u64
	track_stats := opts.stats != nil

	for {
		if exec_cancelled(opts.cancel) {
			res.err = .Stopped
			return res
		}
		t_parse := stats_tick_now() if track_stats else {}
		n := tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		t_eval := stats_tick_now() if track_stats else {}
		for i in 0 ..< n {
			step, _, _, stop_res := eval_fold_pred_record(plan, dec, src, cw, out_recs[i], &docs[i], opts, &pred_heap, &pred_heap_ready, &t_eval, &res, &tot_nodes)
			switch step {
			case .Stop:
				return stop_res
			case .Matched:
				matched_count += 1
			case .Continue:
			}
		}
		if track_stats {
			opts.stats.eval_ms += stats_tick_ms(t_eval)
		}
	}

	if done, fout := fold_prefix_end(recs, dec, plan, fold, src, opts, res.records, &res); done { return fout }
	finish_emit_total(matched_count, opts, &res)
	if track_stats {
		stats_flush(opts.stats, tot_nodes, res.records, matched_count, res.records - matched_count if res.records >= matched_count else 0)
	}
	return res
}

// ---- Parallel `.Count` / `.Count_If` over JSON `.Lines` / `.Seq`

@(private = "file")
Fold_Chunk_Slot :: struct #align(tape.CACHE_LINE) {
	records:       u64,
	matched:       u64,
	nodes:         u64,
	bad_recs:      [dynamic]tape.Record,
	err:           Exec_Error,
	read_err:      tape.Error,
	need_fallback: bool,
	tainted:       bool,
}

@(private = "file")
Fold_Par_Job :: struct {
	fold:           ^query.Fold_Hint,
	src:            []u8,
	tf:             tape.Framing,
	jspec:          json.Spec,
	ro:             tape.Options,
	dem:            ^tape.Demand,
	use_arena:      bool,
	track_stats:    bool,
	opts:           ^Exec_Options,
	slots:          []Fold_Chunk_Slot,
	alloc_wrap:     hook.Locked_Allocator,
	scratch_wrap:   hook.Locked_Allocator,
	locked_scratch: runtime.Allocator,
	res:            Exec_Result,
	total:          u64,
	tot_nodes:      u64,
	need_fallback:  bool,
	tainted:        bool,
	has_discard:    bool,
	discard_lo:     u64,
}

@(private = "file")
exec_fold_json_parallel :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	fold: ^query.Fold_Hint,
	dem: ^tape.Demand,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool) {
	jspec, is_json := dec.spec.(json.Spec)
	if !is_json {
		return {}, false
	}
	tf, framed := to_tape_framing(dec.framing)
	if !framed || (tf != .Lines && tf != .Seq) {
		return {}, false
	}
	ro := build_tape_opts(opts, allow_parallel = true)
	if _, rok := tape.runner_ready(ro.runner); !rok {
		return {}, false
	}
	if fold.kind == .Count_If {
		cw := fold.pred
		if cw == nil {
			return {}, false
		}
		if !query.conditional_has_fast_pred(cw) &&
		   !can_parallel_eval(opts.workers.init != nil && opts.pred_eval_worker != nil, opts.pred_ctx, opts.pred_eval != nil, opts.eval_ctx_thread_safe) {
			return {}, false
		}
	}

	delim := u8('\n') if tf == .Lines else 0x1e
	release_minus := u64(1) if tf == .Seq else 0
	pipe: Pipeline
	if !pipeline_open(&pipe, src, delim, ro.runner, opts.release_input, opts.release_input_ctx, release_minus) {
		return {}, false
	}

	slots, serr := make([]Fold_Chunk_Slot, pipe.window, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer {
		for &s in slots {
			delete(s.bad_recs)
		}
		delete(slots, opts.allocator)
	}

	use_arena := (ro.budget.memory == 0 || ro.budget.memory >= 16 << 20) && hook.allocator_has_free(opts.allocator)
	track_stats := opts.stats != nil
	job := Fold_Par_Job{
		fold        = fold,
		src         = src,
		tf          = tf,
		jspec       = jspec,
		ro          = ro,
		dem         = dem,
		use_arena   = use_arena,
		track_stats = track_stats,
		opts        = opts,
		slots       = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)
	lalloc := hook.locked_allocator(&job.alloc_wrap)
	for &s in slots {
		s.bad_recs.allocator = lalloc
	}

	fold_pipe_process :: proc(ctx: rawptr, slot_idx, chunk_idx: int, chunk: tape.Record_Chunk, chunk_alloc: runtime.Allocator) -> bool {
		j := (^Fold_Par_Job)(ctx)
		slot := &j.slots[slot_idx]
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		chunk_ro := chunk_read_opts(j.ro, j.locked_scratch, chunk_alloc, j.use_arena)
		lr, base_off, oerr_k, oerr_v := open_json_chunk_records(j.src, chunk, chunk_idx, j.tf, j.jspec, chunk_ro, j.opts)
		if oerr_k != .None {
			slot.err, slot.read_err = oerr_k, oerr_v
			return true
		}
		defer tape.destroy_records(&lr)

		stop_on_bad := !j.opts.skip_bad && j.opts.on_bad_record == nil
		if j.fold.kind == .Count {
			bad_buf: [RECORD_BATCH_SIZE]tape.Record = ---
			bad_slice := bad_buf[:1] if stop_on_bad else bad_buf[:]
			for {
				nbad := json.records_validate(&lr, bad_slice, chunk_alloc)
				for i in 0 ..< nbad {
					r_info := adjust_rec_offset(bad_slice[i], base_off)
					if _, aerr := append(&slot.bad_recs, r_info); aerr != nil {
						slot.err, slot.read_err = .No_Memory, aerr
						return true
					}
					if stop_on_bad {
						return true
					}
				}
				if nbad < len(bad_slice) {
					break
				}
			}
			total_in_chunk := u64(lr.index)
			bad_n := u64(len(slot.bad_recs))
			good := total_in_chunk - bad_n if total_in_chunk >= bad_n else 0
			slot.records = good
			slot.matched = good
		} else {
			cw := j.fold.pred
			pred_heap: query.Heap
			pred_heap_ready := false
			defer if pred_heap_ready {
				query.heap_destroy(&pred_heap)
			}

			chunk_opts := j.opts^
			chunk_opts.allocator = chunk_alloc
			wctx := j.opts.eval_ctx
			has_wctx := false
			defer if has_wctx && j.opts.workers.fini != nil {
				j.opts.workers.fini(j.opts.eval_ctx, chunk_idx, wctx)
			}
			if !query.conditional_has_fast_pred(cw) && j.opts.pred_eval_worker != nil && j.opts.workers.init != nil {
				wctx = j.opts.workers.init(j.opts.eval_ctx, chunk_idx, lalloc)
				if wctx == nil {
					slot.err = .No_Memory
					return true
				}
				has_wctx = true
				chunk_opts.pred_eval = j.opts.pred_eval_worker
				chunk_opts.pred_ctx = wctx
			}

			out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
			docs: [RECORD_BATCH_SIZE]tape.Document = ---
			for {
				n := json.records_scan(&lr, j.dem, out_recs[:], docs[:], {}, chunk_alloc)
				if n == 0 {
					break
				}
				for i in 0 ..< n {
					r_info := adjust_rec_offset(out_recs[i], base_off)
					if r_info.err != nil {
						if _, aerr := append(&slot.bad_recs, r_info); aerr != nil {
							slot.err, slot.read_err = .No_Memory, aerr
							return true
						}
						if stop_on_bad {
							return true
						}
						continue
					}
					raw := record_slice(j.src, r_info)
					meta := make_record_meta(j.opts, slot.records, r_info, raw)
					slot.records += 1
					if j.track_stats {
						slot.nodes += u64(len(docs[i].nodes))
					}
					matched, wrong, perr := eval_predicate_doc(&docs[i], cw, meta, &chunk_opts, &pred_heap, &pred_heap_ready)
					if wrong || perr == .Tainted {
						slot.need_fallback = true
						slot.tainted = perr == .Tainted
						return true
					}
					if perr != .None {
						slot.err = perr
						return true
					}
					if matched {
						slot.matched += 1
					}
				}
			}
		}
		if lr.err != nil {
			err_v := adjust_err_offset(lr.err, base_off)
			slot.err, slot.read_err = tape_err_kind(err_v), err_v
			return true
		}
		return false
	}

	fold_pipe_drain :: proc(ctx: rawptr, slot_idx, _: int, chunk: tape.Record_Chunk) -> (cont: bool, allow_release: bool) {
		j := (^Fold_Par_Job)(ctx)
		slot := &j.slots[slot_idx]
		if slot.err == .No_Memory {
			j.res.err, j.res.read_err = .No_Memory, slot.read_err
			j.has_discard, j.discard_lo = true, 0
			return false, false
		}
		for bad in slot.bad_recs {
			if !handle_bad_record(j.opts, j.src, bad, &j.res) {
				j.has_discard, j.discard_lo = true, bad.lo
				return false, false
			}
		}
		if slot.need_fallback {
			j.need_fallback = true
			j.tainted = slot.tainted
			j.has_discard, j.discard_lo = true, 0
			return false, false
		}
		if slot.err != .None {
			j.res.err, j.res.read_err = slot.err, slot.read_err
			if chunk.hi < u64(len(j.src)) {
				j.has_discard, j.discard_lo = true, chunk.hi
			}
			return false, false
		}
		j.res.records += slot.records
		j.total += slot.matched
		j.tot_nodes += slot.nodes
		clear(&slot.bad_recs)
		slot.records, slot.matched, slot.nodes = 0, 0, 0
		slot.err, slot.read_err = .None, nil
		slot.need_fallback, slot.tainted = false, false
		// Never release mmap pages on `.Count_If`: a later chunk may trigger whole-file fallback.
		return true, j.fold.kind == .Count
	}

	t_run := stats_tick_now() if track_stats else {}
	pipeline_run(&pipe, ro.runner, &job, lalloc, use_arena, fold_pipe_process, fold_pipe_drain)
	if track_stats {
		opts.stats.parse_ms += stats_tick_ms(t_run)
	}
	if job.has_discard {
		notify_worker_fallback(opts, opts.file_index, job.discard_lo)
	}
	if job.need_fallback {
		stats_set_fallback(opts.stats, "partial_scan_tainted" if job.tainted else "predicate_type_mismatch")
		return fold_fallback(plan, dec, src, opts, force_whole = true, reran = job.tainted), true
	}
	if job.res.err != .None {
		return job.res, true
	}
	finish_emit_total(job.total, opts, &job.res)
	if track_stats {
		pruned := (job.res.records - job.total if job.res.records >= job.total else 0) if fold.kind == .Count_If else 0
		stats_flush(opts.stats, job.tot_nodes, job.res.records, job.total, pruned)
	}
	return job.res, true
}

// ---- `.First` / `.Last` / `.Index`

// Clones a scanned record document for deferred emission. Only duplicates `doc.src` when it
// points to a transient per-batch buffer (columnar formats), avoiding quadratic copies of `src`.
@(private = "file")
clone_scanned_record_doc :: proc(doc: ^tape.Document, src: []u8, alloc: runtime.Allocator) -> (tape.Document, runtime.Allocator_Error) {
	tmp := doc^
	tmp.partial = nil
	tmp.flags -= {.Borrowed, .Owns_Src}
	src_lo := uintptr(raw_data(src))
	doc_lo := uintptr(raw_data(doc.src))
	borrows_src := len(doc.src) == 0 || (len(src) > 0 && doc_lo >= src_lo && doc_lo - src_lo <= uintptr(len(src)) && uintptr(len(doc.src)) <= uintptr(len(src)) - (doc_lo - src_lo))
	if !borrows_src {
		tmp.flags += {.Owns_Src}
	}
	return tape.clone_document(&tmp, alloc)
}

@(private = "file")
exec_fold_select :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	fold: ^query.Fold_Hint,
	opts: ^Exec_Options,
) -> Exec_Result {
	is_columnar := .Columnar_Buffered_Write in dec.entry.caps
	is_tabular := .Tabular_Header in dec.entry.caps
	is_sliceable := !is_columnar && !is_tabular && dec.framing != .Members && .Cross_Record_Refs not_in dec.entry.caps && .Container_Records not_in dec.entry.caps
	// `records_scan` does not apply `.First` dedup; non-sliceable formats must fall back.
	if opts.eval_each == nil || (fold.kind == .Index && fold.index < 0) || (opts.read.dups == .First && !is_sliceable) {
		return fold_fallback(plan, dec, src, opts)
	}

	ro := build_tape_opts(opts, allow_parallel = false)
	recs, open_err_res, open_fb, open_ok := open_fold_records(fold, dec, src, ro, opts)
	if !open_ok {
		return fold_fallback(plan, dec, src, opts) if open_fb else open_err_res
	}
	defer tape.destroy_records(recs)

	want_last := fold.kind == .Last
	target_idx := u64(0) if fold.kind == .First else (u64(fold.index) if fold.kind == .Index else max(u64))
	dsv_header_end := dsv_header_end_of(dec, ro, recs)
	use_find := is_sliceable || is_tabular

	dem: tape.Demand
	dem_owned := false
	if !use_find && !is_columnar {
		derr: runtime.Allocator_Error
		dem, dem_owned, derr = prepare_demand(nil, dec.keep_facts, opts.allocator)
		if derr != nil {
			return {err = .No_Memory, read_err = derr}
		}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}
	scan_dem := &dem if (!use_find && !is_columnar) else nil

	res: Exec_Result
	has_selected := false
	selected_rec: tape.Record
	selected_idx: u64
	saved_doc: tape.Document
	defer tape.destroy_document(&saved_doc)

	track_stats := opts.stats != nil
	good_seen: u64
	out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
	docs: [RECORD_BATCH_SIZE]tape.Document = ---

	for {
		want := RECORD_BATCH_SIZE
		if !want_last {
			rem := target_idx - good_seen + 1
			if rem < u64(want) {
				want = int(rem)
			}
		}
		t_parse := stats_tick_now() if track_stats else {}
		n := tape.records_next(recs, out_recs[:want], opts.allocator) if use_find else tape.records_scan(recs, scan_dem, out_recs[:want], docs[:want], {}, opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		pick_i := -1
		pick_idx := u64(0)
		for i in 0 ..< n {
			r_info := out_recs[i]
			if r_info.err != nil {
				if !handle_bad_record(opts, src, r_info, &res) {
					return res
				}
				continue
			}
			if want_last || good_seen == target_idx {
				pick_i = i
				pick_idx = good_seen
			}
			good_seen += 1
			if !want_last && pick_i >= 0 {
				break
			}
		}
		if pick_i >= 0 {
			if !use_find {
				tape.destroy_document(&saved_doc)
				cloned, cerr := clone_scanned_record_doc(&docs[pick_i], src, opts.allocator)
				if cerr != nil {
					return {err = .No_Memory, read_err = cerr}
				}
				saved_doc = cloned
			}
			selected_rec = out_recs[pick_i]
			selected_idx = pick_idx
			has_selected = true
		}
		if !want_last && has_selected {
			break
		}
	}
	if !want_last && has_selected && !opts.stop_early {
		if !validate_fold_tail(recs, dec, src, ro, is_columnar, opts, &res) {
			return res
		}
	}
	total_recs := u64(recs.index)
	if done, fout := fold_prefix_end(recs, dec, plan, fold, src, opts, total_recs, &res); done { return fout }
	res.records = total_recs

	// Clean EOF reached: now build/emit the single selected record (or `nil` -> `null` when empty/out-of-range).
	if !has_selected && fold.absent_on_empty {
		if track_stats {
			stats_add_records(opts.stats, res.records, 0, 0)
		}
		return res
	}
	each_opts := opts^
	each_opts.eval, each_opts.eval_ctx = opts.eval_each, opts.eval_each_ctx
	t_eval := stats_tick_now() if track_stats else {}
	sub: Exec_Result
	if !has_selected {
		sub = eval_or_emit_doc(nil, make_record_meta(&each_opts, 0, {}, nil), &each_opts)
	} else if is_tabular {
		dsv_reb: Dsv_Row_Rebuilder
		defer dsv_row_rebuilder_destroy(&dsv_reb)
		raw := record_slice(src, selected_rec)
		meta := make_record_meta(&each_opts, selected_idx, selected_rec, raw)
		sub = exec_single_dsv_row_reused(&dsv_reb, dec, src, dsv_header_end, selected_rec, raw, meta, &each_opts)
	} else if is_sliceable {
		raw := record_slice(src, selected_rec)
		meta := make_record_meta(&each_opts, selected_idx, selected_rec, raw)
		sub = exec_single_record_whole(dec, raw, meta, &each_opts)
	} else {
		meta := make_record_meta(&each_opts, selected_idx, selected_rec, record_slice(src, selected_rec))
		sub = eval_or_emit_doc(&saved_doc, meta, &each_opts)
	}
	if track_stats {
		opts.stats.eval_ms += stats_tick_ms(t_eval)
		stats_add_records(opts.stats, res.records, 1 if sub.emitted > 0 else 0, 0)
	}
	merge_result(&res, sub)
	return res
}

// ---- `.First_If`

// First element matching `pred`. Stops reading on the first match; when `stop_early` is off, validates all
// trailing records/prefix before emitting. Without a match, validates all input and emits null unless
// `absent_on_empty` skips emission.
@(private = "file")
exec_fold_first_if :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	fold: ^query.Fold_Hint,
	opts: ^Exec_Options,
) -> Exec_Result {
	cw := fold.pred
	if cw == nil || (!query.conditional_has_fast_pred(cw) && opts.pred_eval == nil) || opts.on_bad_record != nil || opts.read.dups == .First {
		return fold_fallback(plan, dec, src, opts)
	}
	fast_pred := query.conditional_has_fast_pred(cw)
	is_columnar := .Columnar_Buffered_Write in dec.entry.caps
	use_partial := fast_pred && cw.pred_demand.mode == .Partial && !is_columnar && dec.framing != .Members &&
		.Cross_Record_Refs not_in dec.entry.caps && .Container_Records not_in dec.entry.caps
	dem: tape.Demand
	dem_owned := false
	derr: runtime.Allocator_Error
	if use_partial {
		dem, dem_owned, derr = prepare_demand(&cw.pred_demand, keep_facts = false, alloc = opts.allocator)
	} else {
		dem, dem_owned, derr = prepare_demand(nil, dec.keep_facts, opts.allocator)
	}
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}

	ro := build_tape_opts(opts, allow_parallel = false)
	recs, open_err_res, open_fb, open_ok := open_fold_records(fold, dec, src, ro, opts)
	if !open_ok {
		return fold_fallback(plan, dec, src, opts) if open_fb else open_err_res
	}
	defer tape.destroy_records(recs)
	dsv_header_end := dsv_header_end_of(dec, ro, recs)
	dsv_reb: Dsv_Row_Rebuilder
	defer dsv_row_rebuilder_destroy(&dsv_reb)

	pred_heap: query.Heap
	pred_heap_ready := false
	defer if pred_heap_ready {
		query.heap_destroy(&pred_heap)
	}

	out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
	docs: [RECORD_BATCH_SIZE]tape.Document = ---
	res: Exec_Result
	track_stats := opts.stats != nil
	want := 1

	for {
		t_parse := stats_tick_now() if track_stats else {}
		n := tape.records_scan(recs, &dem, out_recs[:want], docs[:want], {}, opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		t_eval := stats_tick_now() if track_stats else {}
		found_i := -1
		found_meta: Record_Meta
		found_raw: []u8
		for i in 0 ..< n {
			step, raw, meta, stop_res := eval_fold_pred_record(plan, dec, src, cw, out_recs[i], &docs[i], opts, &pred_heap, &pred_heap_ready, &t_eval, &res)
			switch step {
			case .Stop:
				return stop_res
			case .Matched:
				found_i = i
				found_meta = meta
				found_raw = raw
			case .Continue:
			}
			if found_i >= 0 {
				break
			}
		}
		if track_stats {
			opts.stats.eval_ms += stats_tick_ms(t_eval)
		}
		if found_i >= 0 {
			saved_doc: tape.Document
			has_saved := false
			defer if has_saved {
				tape.destroy_document(&saved_doc)
			}
			if !opts.stop_early {
				if !use_partial {
					cloned, cerr := clone_scanned_record_doc(&docs[found_i], src, opts.allocator)
					if cerr != nil {
						return {err = .No_Memory, read_err = cerr}
					}
					saved_doc = cloned
					has_saved = true
				}
				// Validate any trailing records already scanned in this batch and the rest of the stream.
				for j in found_i + 1 ..< n {
					r2 := out_recs[j]
					if r2.err != nil && !handle_bad_record(opts, src, r2, &res) {
						return res
					}
				}
				if !validate_fold_tail(recs, dec, src, ro, is_columnar, opts, &res) {
					return res
				}
			}
			if fb, herr := check_prefix_records_end(recs, dec, src, fold_root_array_prefix(fold, dec), fold.prefix, opts, res.records, &res); fb {
				return fold_fallback(plan, dec, src, opts)
			} else if herr {
				return res
			}
			each_opts := opts^
			each_opts.eval = opts.eval_each if opts.eval_each != nil else opts.eval
			each_opts.eval_ctx = opts.eval_each_ctx if opts.eval_each != nil else opts.eval_ctx
			t_emit := stats_tick_now() if track_stats else {}
			sub: Exec_Result
			if use_partial {
				msub, ok := rerun_record_whole(dec, src, dsv_header_end, found_raw, found_meta, &each_opts, r_info = out_recs[found_i], dsv_reb = &dsv_reb)
				if !ok {
					return fold_fallback(plan, dec, src, opts, force_whole = true)
				}
				sub = msub
			} else {
				emit_doc := &saved_doc if has_saved else &docs[found_i]
				sub = eval_or_emit_doc(emit_doc, found_meta, &each_opts)
			}
			if track_stats {
				opts.stats.eval_ms += stats_tick_ms(t_emit)
				stats_add_records(opts.stats, res.records, 1 if sub.emitted > 0 else 0, 0)
			}
			merge_result(&res, sub)
			return res
		}
		if want < RECORD_BATCH_SIZE {
			want = min(want * 8, RECORD_BATCH_SIZE)
		}
	}

	if done, fout := fold_prefix_end(recs, dec, plan, fold, src, opts, res.records, &res); done { return fout }
	if fold.absent_on_empty {
		if track_stats {
			stats_add_records(opts.stats, res.records, 0, 0)
		}
		return res
	}

	each_opts := opts^
	each_opts.eval = opts.eval_each if opts.eval_each != nil else opts.eval
	each_opts.eval_ctx = opts.eval_each_ctx if opts.eval_each != nil else opts.eval_ctx
	t_eval := stats_tick_now() if track_stats else {}
	sub: Exec_Result
	if each_opts.eval != nil {
		sub = eval_or_emit_doc(nil, make_record_meta(&each_opts, 0, {}, nil), &each_opts)
	} else if e := emit_fold_value(&each_opts, query.NULL, &sub); e != .None {
		sub.err = e
	}
	if track_stats {
		opts.stats.eval_ms += stats_tick_ms(t_eval)
		stats_add_records(opts.stats, res.records, 1 if sub.emitted > 0 else 0, 0)
	}
	merge_result(&res, sub)
	return res
}

// ---- `.Sum` / `.Avg` / `.Min` / `.Max`

@(private = "file")
Fold_Scalar_Kind :: enum u8 {
	None,
	Number,
	String,
}

@(private = "file")
Fold_Extreme :: struct {
	has:         bool,
	has_raw_num: bool,
	kind:        Fold_Scalar_Kind,
	num:         spell.Number,
	text:        [dynamic]u8,
}

@(private = "file")
fold_extreme_replace_number :: proc(ext: ^Fold_Extreme, num: spell.Number, raw: []u8 = nil) -> runtime.Allocator_Error {
	clear(&ext.text)
	ext.has, ext.kind, ext.num, ext.has_raw_num = true, .Number, num, false
	if len(raw) > 0 {
		if _, err := append(&ext.text, ..raw); err != nil {
			return err
		}
		ext.has_raw_num = true
	}
	return nil
}

@(private = "file")
fold_extreme_replace_text :: proc(ext: ^Fold_Extreme, s: string) -> runtime.Allocator_Error {
	clear(&ext.text)
	ext.has, ext.kind, ext.has_raw_num = true, .String, false
	_, err := append(&ext.text, ..transmute([]u8)s)
	return err
}

@(private = "file")
fold_extreme_wants :: #force_inline proc "contextless" (kind: query.Fold_Kind, cmp: int) -> bool {
	return cmp < 0 if kind == .Min else cmp > 0
}

@(private = "file")
fold_field_demand :: proc(field_path: []tape.Step, keep_facts: bool, alloc: runtime.Allocator) -> (d: tape.Demand, err: runtime.Allocator_Error) {
	paths: [1][]tape.Step = ---
	grains := [1]tape.Grain{.Whole}
	paths[0] = field_path if len(field_path) > 0 else nil
	return tape.demand_of(paths[:], grains[:], nil, keep_facts, alloc)
}

@(private = "file")
emit_fold_bytes :: proc(opts: ^Exec_Options, bytes: []u8, falsy: bool, res: ^Exec_Result) -> Exec_Error {
	if !emit_bytes(opts.emit, bytes) {
		res.err = .Stopped
		return .Stopped
	}
	res.emitted += 1
	res.has_last = true
	res.last_falsy = falsy
	return .None
}

@(private = "file")
emit_fold_value :: proc(opts: ^Exec_Options, v: query.Value, res: ^Exec_Result) -> Exec_Error {
	h: query.Heap
	query.heap_init(&h, opts.allocator)
	defer query.heap_destroy(&h)
	out: [dynamic]u8
	out.allocator = opts.allocator
	defer delete(out)
	if query.write_json(&h, &out, v) != .Ok {
		return .No_Memory
	}
	return emit_fold_bytes(opts, out[:], v.kind == .Null || v.kind == .Absent || v.kind == .False, res)
}

@(private = "file")
emit_fold_extreme :: proc(opts: ^Exec_Options, ext: ^Fold_Extreme, res: ^Exec_Result) -> Exec_Error {
	if !ext.has {
		return emit_fold_value(opts, query.NULL, res)
	}
	if ext.kind == .String {
		return emit_fold_value(opts, query.text_borrowed(string(ext.text[:])), res)
	}
	if ext.has_raw_num {
		return emit_fold_bytes(opts, ext.text[:], false, res)
	}
	#partial switch ext.num.kind {
	case .Int:
		return emit_fold_value(opts, query.int_value(i64(ext.num.bits)), res)
	case .Float:
		return emit_fold_value(opts, query.double_value(transmute(f64)ext.num.bits), res)
	case .Uint:
		if ext.num.bits <= u64(max(i64)) {
			return emit_fold_value(opts, query.int_value(i64(ext.num.bits)), res)
		}
		buf: [32]u8 = ---
		n := spell.put_u64(raw_data(&buf), ext.num.bits)
		return emit_fold_bytes(opts, buf[:n], false, res)
	case .Wide:
	}
	return .Unsupported
}

@(private = "file")
fold_type_fallback :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options, t_eval: time.Tick, tainted := false) -> Exec_Result {
	if opts.stats != nil {
		opts.stats.eval_ms += stats_tick_ms(t_eval)
	}
	stats_set_fallback(opts.stats, "partial_scan_tainted" if tainted else "fold_type_mismatch")
	return fold_fallback(plan, dec, src, opts, force_whole = true, reran = tainted)
}

@(private = "file")
exec_fold_aggregate :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	fold: ^query.Fold_Hint,
	opts: ^Exec_Options,
) -> Exec_Result {
	if opts.on_bad_record != nil || opts.read.dups == .First {
		return fold_fallback(plan, dec, src, opts)
	}
	fold_kind := fold.kind
	is_sum_avg := fold_kind == .Sum || fold_kind == .Avg
	keep_facts := !is_sum_avg && dec.entry.format != nil && (dec.entry.format.facts & {.Tag, .Tag_Number} != {})
	dem, derr := fold_field_demand(fold.field_path, keep_facts, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer tape.destroy_demand(&dem)

	ro := build_tape_opts(opts, allow_parallel = false)
	recs, open_err_res, open_fb, open_ok := open_fold_records(fold, dec, src, ro, opts)
	if !open_ok {
		return fold_fallback(plan, dec, src, opts) if open_fb else open_err_res
	}
	defer tape.destroy_records(recs)

	out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
	docs: [RECORD_BATCH_SIZE]tape.Document = ---
	res: Exec_Result
	acc: query.Num_Accum
	ext: Fold_Extreme
	ext.text.allocator = opts.allocator
	defer delete(ext.text)
	text_buf: [512]u8 = ---
	track_stats := opts.stats != nil
	has_path := len(fold.field_path) > 0
	can_fast_answer := has_path && !dec.entry.groups_dups

	for {
		if exec_cancelled(opts.cancel) {
			res.err = .Stopped
			return res
		}
		t_parse := stats_tick_now() if track_stats else {}
		n := tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		t_eval := stats_tick_now() if track_stats else {}
		for i in 0 ..< n {
			r_info := out_recs[i]
			if r_info.err != nil {
				if track_stats {
					opts.stats.eval_ms += stats_tick_ms(t_eval)
				}
				if !handle_bad_record(opts, src, r_info, &res) {
					return res
				}
				t_eval = stats_tick_now() if track_stats else {}
				continue
			}
			res.records += 1
			node: tape.Node_Index
			pres: tape.Presence
			if has_path {
				if can_fast_answer && docs[i].partial != nil {
					ans_ok: bool
					node, pres, ans_ok = tape.answer({doc = &docs[i]}, 0, 0)
					if !ans_ok {
						pres = .Missing
					}
				} else {
					node, pres, _ = resolve_static_path(&docs[i], fold.field_path, opts.read.dups)
				}
			} else if len(docs[i].nodes) > 0 {
				node, pres = tape.ROOT, .Found
			} else {
				pres = .Missing
			}
			if pres == .Missing {
				continue
			}
			if pres != .Found {
				return fold_type_fallback(plan, dec, src, opts, t_eval, tainted = pres == .Not_Loaded)
			}
			tok := docs[i].nodes[node]
			if tok.kind == .Null {
				continue
			}
			if is_sum_avg {
				if tok.kind != .Number {
					return fold_type_fallback(plan, dec, src, opts, t_eval)
				}
				num, nok := tape.node_number(&docs[i], node)
				if !nok || !query.num_accum_add_spell(&acc, num) {
					return fold_type_fallback(plan, dec, src, opts, t_eval)
				}
				continue
			}
			if tok.kind == .Number {
				if ext.has && ext.kind != .Number {
					return fold_type_fallback(plan, dec, src, opts, t_eval)
				}
				num, nok := tape.node_number(&docs[i], node)
				if !nok || num.kind == .Wide || is_overflowed_int_float(&docs[i], node, num) {
					return fold_type_fallback(plan, dec, src, opts, t_eval)
				}
				if !ext.has || fold_extreme_wants(fold_kind, query.compare_spell_numbers(num, ext.num)) {
					raw: []u8
					if docs[i].format == nil || .Binary not_in docs[i].format.caps || tok.spelling & tape.BINARY_NUM_TEXT != 0 {
						if b := tape.span_bytes(&docs[i], tok.lo, tok.n); tape.is_json_number(b) {
							raw = b
						}
					}
					if aerr := fold_extreme_replace_number(&ext, num, raw); aerr != nil {
						return {err = .No_Memory, read_err = aerr}
					}
				}
			} else if tok.kind == .String || tok.kind == .Plain {
				if (.Dates in docs[i].flags || docs[i].present & {.Tag, .Tag_Number} != {}) && is_date_tagged(&docs[i], node) {
					return fold_type_fallback(plan, dec, src, opts, t_eval)
				}
				if ext.has && ext.kind != .String {
					return fold_type_fallback(plan, dec, src, opts, t_eval)
				}
				if tok.spelling & tape.SPELLING_DECODE == 0 {
					raw_s := tape.span_bytes(&docs[i], tok.lo, tok.n)
					if !ext.has || fold_extreme_wants(fold_kind, query.compare_bytes(raw_s, ext.text[:])) {
						if aerr := fold_extreme_replace_text(&ext, string(raw_s)); aerr != nil {
							return {err = .No_Memory, read_err = aerr}
						}
					}
				} else {
					s, owned, st := tape.decode_text(&docs[i], node, text_buf[:], opts.allocator)
					if st == .Out_Of_Memory {
						delete(owned, opts.allocator)
						return {err = .No_Memory, read_err = runtime.Allocator_Error.Out_Of_Memory}
					}
					if st != .Ok {
						delete(owned, opts.allocator)
						return fold_type_fallback(plan, dec, src, opts, t_eval)
					}
					if !ext.has || fold_extreme_wants(fold_kind, query.compare_bytes(transmute([]u8)s, ext.text[:])) {
						if aerr := fold_extreme_replace_text(&ext, s); aerr != nil {
							delete(owned, opts.allocator)
							return {err = .No_Memory, read_err = aerr}
						}
					}
					delete(owned, opts.allocator)
				}
			} else {
				return fold_type_fallback(plan, dec, src, opts, t_eval)
			}
		}
		if track_stats {
			opts.stats.eval_ms += stats_tick_ms(t_eval)
		}
	}

	if done, fout := fold_prefix_end(recs, dec, plan, fold, src, opts, res.records, &res); done { return fout }

	has_value := acc.count > 0 if is_sum_avg else ext.has
	if !has_value && fold.absent_on_empty {
		if track_stats {
			stats_add_records(opts.stats, res.records, 0, 0)
		}
		return res
	}

	t_emit := stats_tick_now() if track_stats else {}
	emit_err: Exec_Error
	switch fold_kind {
	case .Sum:
		if !acc.is_float && (acc.sum_i < i128(min(i64)) || acc.sum_i > i128(max(i64))) {
			return fold_type_fallback(plan, dec, src, opts, t_emit)
		}
		emit_err = emit_fold_value(opts, query.num_accum_sum(&acc), &res)
	case .Avg:
		if !acc.is_float && acc.count > 0 {
			den := i128(acc.count)
			if acc.sum_i % den == 0 {
				q := acc.sum_i / den
				if q < i128(min(i64)) || q > i128(max(i64)) {
					return fold_type_fallback(plan, dec, src, opts, t_emit)
				}
			}
		}
		emit_err = emit_fold_value(opts, query.num_accum_avg(&acc), &res)
	case .Min, .Max:
		emit_err = emit_fold_extreme(opts, &ext, &res)
	case .None, .Count, .Count_If, .First, .Last, .Index, .First_If:
		emit_err = .Unsupported
	}
	if emit_err != .None {
		res.err = emit_err
		return res
	}
	if track_stats {
		opts.stats.eval_ms += stats_tick_ms(t_emit)
		stats_add_records(opts.stats, res.records, 1 if res.emitted > 0 else 0, 0)
	}
	return res
}

// Reports whether node `at` of `doc` carries date/timestamp typing via native `.Dates` spelling (`date_kind`),
// an explicit date/timestamp `.Tag` (`"datetime"`, `"date-local"`, YAML `!!timestamp`), or a CBOR `.Tag_Number` (`0`, `1004`).
@(private = "file", require_results)
is_date_tagged :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> bool {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return false
	}
	if tape.date_kind(doc, at) != .None {
		return true
	}
	if doc.present & {.Tag, .Tag_Number} == {} {
		return false
	}
	for f in tape.facts_of(doc, at) {
		#partial switch f.kind {
		case .Tag:
			body := string(tape.fact_body(doc, f))
			if tape.date_kind_from_tag(body) != .None || tape.is_yaml_timestamp_tag(body) {
				return true
			}
		case .Tag_Number:
			if doc.format != nil && .Ext_Tags in doc.format.caps {
				continue
			}
			if num, ok := tape.fact_number(doc, f); ok && num.kind == .Int && (num.bits == 0 || num.bits == 1004) {
				return true
			}
		}
	}
	return false
}
