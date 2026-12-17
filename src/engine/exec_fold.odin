package engine

import "base:runtime"
import "stury:formats/json"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// `.Fold`: structural fold over a framed record stream or single-document array prefix
// (`Count`, `Count_If`, `First`, `Last`, `Index`) without building intermediate collections.
// Every mode strictly validates the full input before emitting any output byte.

@(private)
exec_fold :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	if plan == nil || dec.keep_origins || dups_needs_build(dec.entry, opts.read.dups) ||
	   (plan.hints.fold.source == .Array_Prefix && opts.read.budget.nodes != 0) {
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
	switch fold.source {
	case .Array_Prefix:
		tf = .Elements
		path = fold.prefix
	case .Records:
		framed: bool
		tf, framed = to_tape_framing(dec.framing)
		if !framed {
			return nil, {}, true, false
		}
	}
	r, open_err_res, open_ok := open_framed_records(src, dec.spec, tf, ro, path, opts)
	if !open_ok {
		if open_err_res.err == .No_Memory {
			return nil, open_err_res, false, false
		}
		if fold.source == .Array_Prefix {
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

// ---- `.Count`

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
	if fold.source == .Records && dec.framing == .Elements && !opts.skip_bad && opts.read.budget == {} && opts.read.pieces == nil {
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

	if fold.source == .Records && dec.parallel && opts.read.pieces == nil {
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
	if fb, herr := check_prefix_records_end(recs, dec, src, fold.source == .Array_Prefix, fold.prefix, opts, total_recs, &res); fb {
		return fold_fallback(plan, dec, src, opts)
	} else if herr {
		return res
	}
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

	if fold.source == .Records && dec.parallel && opts.read.pieces == nil {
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
			raw := record_slice(src, r_info)
			meta := make_record_meta(opts, res.records, r_info, raw)
			res.records += 1
			if track_stats {
				tot_nodes += u64(len(docs[i].nodes))
			}
			matched, wrong, perr := eval_predicate_doc(&docs[i], cw, meta, opts, &pred_heap, &pred_heap_ready)
			if wrong || perr == .Tainted {
				if track_stats {
					opts.stats.eval_ms += stats_tick_ms(t_eval)
				}
				stats_set_fallback(opts.stats, "partial_scan_tainted" if perr == .Tainted else "predicate_type_mismatch")
				return fold_fallback(plan, dec, src, opts, force_whole = true, reran = perr == .Tainted)
			}
			if perr != .None {
				if track_stats {
					opts.stats.eval_ms += stats_tick_ms(t_eval)
				}
				res.err = perr
				return res
			}
			if matched {
				matched_count += 1
			}
		}
		if track_stats {
			opts.stats.eval_ms += stats_tick_ms(t_eval)
		}
	}

	if fb, herr := check_prefix_records_end(recs, dec, src, fold.source == .Array_Prefix, fold.prefix, opts, res.records, &res); fb {
		return fold_fallback(plan, dec, src, opts)
	} else if herr {
		return res
	}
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
	if ro.runner == nil || ro.runner.threads <= 0 {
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

	use_arena := ro.budget.memory == 0 && hook.allocator_has_free(opts.allocator)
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
	is_sliceable := !is_columnar && !is_tabular && dec.framing != .Members && dec.entry.family != .Yaml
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
	answers: [RECORD_BATCH_SIZE]tape.Span_Answer = ---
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
		n := tape.records_find(recs, nil, out_recs[:want], answers[:want], {}, opts.allocator) if use_find else tape.records_scan(recs, scan_dem, out_recs[:want], docs[:want], {}, opts.allocator)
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
	if !want_last && has_selected {
		// Strictly validate every trailing record before emitting the selected record.
		if is_columnar {
			t_parse := stats_tick_now() if track_stats else {}
			verr := validate(src, dec.spec, ro, opts.allocator)
			if track_stats {
				opts.stats.parse_ms += stats_tick_ms(t_parse)
			}
			if verr != nil {
				res.err, res.read_err = tape_err_kind(verr), verr
				return res
			}
		} else if !validate_remaining_records(recs, src, opts, &res) {
			return res
		}
	}
	total_recs := u64(recs.index)
	if fb, herr := check_prefix_records_end(recs, dec, src, fold.source == .Array_Prefix, fold.prefix, opts, total_recs, &res); fb {
		return fold_fallback(plan, dec, src, opts)
	} else if herr {
		return res
	}
	res.records = total_recs

	// Clean EOF reached: now build/emit the single selected record (or `nil` -> `null` when empty/out-of-range).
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
