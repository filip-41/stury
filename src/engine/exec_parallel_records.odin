package engine

import "base:runtime"
import "core:mem"
import "stury:formats/json"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"
import "stury:lib/query"

// Coarse chunk-level parallel record execution for JSON/JSONC/JSON5 `.Lines` / `.Seq` streams,
// using a pipelined sliding-window scheduler (and counted waves when `need_record_index` is set).

@(private = "file")
Count_Rec_Job :: struct {
	src:    []u8,
	tf:     tape.Framing,
	spec:   json.Spec,
	chunks: []tape.Record_Chunk,
	counts: []u64,
}

@(private = "file")
Rec_Emit_Ctx :: struct {
	slot:          ^Coarse_Chunk_Slot,
	flushed:       int,
	pending_items: u64,
	pending_recs:  u64,
	coalesce:      bool,
}

@(private = "file")
Coarse_Rec_Job :: struct {
	plan:           ^query.Plan,
	dec:            ^Decision,
	src:            []u8,
	tf:             tape.Framing,
	jspec:          json.Spec,
	ro:             tape.Options,
	dem:            ^tape.Demand,
	cw:             ^query.Conditional_Whole,
	clear_partial:  bool,
	use_arena:      bool,
	opts:           ^Exec_Options,
	chunks:         []tape.Record_Chunk,
	slots:          []Coarse_Chunk_Slot,
	wave_base:      int,
	alloc_wrap:     hook.Locked_Allocator,
	scratch_wrap:   hook.Locked_Allocator,
	locked_scratch: runtime.Allocator,
	res:            Exec_Result,
	has_discard:    bool,
	discard_lo:     u64,
}

@(private = "file")
flush_rec_pending :: proc(ec: ^Rec_Emit_Ctx) -> bool {
	if len(ec.slot.out_buf) > ec.flushed {
		if _, aerr := append(&ec.slot.events, Coarse_Event{kind = .Emit_Slice, off = ec.flushed, sz = len(ec.slot.out_buf) - ec.flushed, count = ec.pending_items, recs = ec.pending_recs}); aerr != nil {
			ec.slot.err, ec.slot.read_err = .No_Memory, aerr
			return false
		}
		ec.flushed, ec.pending_items, ec.pending_recs = len(ec.slot.out_buf), 0, 0
	} else if ec.pending_recs > 0 {
		if _, aerr := append(&ec.slot.events, Coarse_Event{kind = .Ack_Recs, recs = ec.pending_recs}); aerr != nil {
			ec.slot.err, ec.slot.read_err = .No_Memory, aerr
			return false
		}
		ec.pending_recs = 0
	}
	return true
}

@(private = "file")
rec_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
	ec := (^Rec_Emit_Ctx)(data)
	off := len(ec.slot.out_buf)
	if _, aerr := append(&ec.slot.out_buf, ..bytes); aerr != nil {
		ec.slot.err, ec.slot.read_err = .No_Memory, aerr
		return false
	}
	ec.slot.emitted_items += 1
	ec.pending_items += 1
	if !ec.coalesce && !flush_rec_pending(ec) {
		resize(&ec.slot.out_buf, off)
		return false
	}
	return true
}

@(private = "file")
compute_wave_base_indices :: proc(src: []u8, tf: tape.Framing, spec: json.Spec, wave_chunks: []tape.Record_Chunk, runner: ^tape.Runner, start_records: u64, base_indices: []u64) {
	cjob := Count_Rec_Job{src = src, tf = tf, spec = spec, chunks = wave_chunks, counts = base_indices[:len(wave_chunks)]}
	tape.fan_each(runner, len(wave_chunks), proc(arg: rawptr, k: int) {
		cj := (^Count_Rec_Job)(arg)
		switch cj.spec {
		case .Json:  cj.counts[k] = json.count_delim_records(cj.src, cj.chunks[k].lo, cj.chunks[k].hi, cj.tf, .Json)
		case .Jsonc: cj.counts[k] = json.count_delim_records(cj.src, cj.chunks[k].lo, cj.chunks[k].hi, cj.tf, .Jsonc)
		case .Json5: cj.counts[k] = json.count_delim_records(cj.src, cj.chunks[k].lo, cj.chunks[k].hi, cj.tf, .Json5)
		}
	}, &cjob)
	running_idx := start_records
	for k in 0 ..< len(wave_chunks) {
		cnt := base_indices[k]
		base_indices[k] = running_idx
		running_idx += cnt
	}
}

@(private = "file")
record_discard :: #force_inline proc "contextless" (j: ^Coarse_Rec_Job, lo: u64, cond := true) {
	if cond {
		j.has_discard = true
		j.discard_lo = lo
	}
}

@(private = "file")
drain_coarse_slot :: proc(j: ^Coarse_Rec_Job, slot: ^Coarse_Chunk_Slot, c: tape.Record_Chunk) -> bool {
	opts := j.opts
	res := &j.res
	has_next := c.hi < u64(len(j.src))
	if slot.err == .No_Memory {
		record_discard(j, c.hi, has_next)
		res.err, res.read_err = .No_Memory, slot.read_err
		return false
	}
	if len(slot.events) == 0 {
		res.records += slot.records
		if len(slot.out_buf) > 0 {
			if !emit_bytes(opts.emit, slot.out_buf[:]) {
				record_discard(j, c.hi, has_next)
				res.err = .Stopped
				return false
			}
			res.emitted += slot.emitted_items
		}
		if slot.err != .None {
			record_discard(j, c.hi, has_next)
			res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
			return false
		}
		if opts.workers.merge != nil {
			if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
				record_discard(j, c.hi, has_next)
				res.err = merr
				return false
			}
		}
		coarse_chunk_slot_reset(slot)
		return true
	}

	tainted_reran := false
	tainted_rec: tape.Record
	is_cond := j.cw != nil
	for ev in slot.events {
		switch ev.kind {
		case .Emit_Slice:
			res.records += ev.recs
			if ev.sz > 0 {
				if !emit_bytes(opts.emit, slot.out_buf[ev.off:][:ev.sz]) {
					record_discard(j, c.hi, has_next)
					res.err = .Stopped
					return false
				}
				res.emitted += ev.count
			}
		case .Ack_Recs:
			res.records += ev.recs
		case .Bad_Record:
			if !handle_bad_record(opts, j.src, ev.rec, res) {
				record_discard(j, ev.rec.lo)
				return false
			}
		case .Tainted_Rec:
			if opts.workers.merge != nil {
				if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
					record_discard(j, c.hi, has_next)
					res.err = merr
					return false
				}
			}
			rec_idx := res.records
			res.records += 1
			raw := record_slice(j.src, ev.rec)
			if res.emitted == 0 && (opts.rerun_whole_on_taint || j.dec.rerun_safe) && can_build_single_record(j.dec, raw) {
				fb_opts := opts^
				if is_cond {
					fb_opts.fast_json = .None
				}
				sub := exec_single_record_whole(j.dec, raw, make_record_meta(opts, rec_idx, ev.rec, raw), &fb_opts)
				merge_result(res, sub)
				res.reran_whole = true
				if sub.err != .None {
					record_discard(j, c.hi, has_next)
					return false
				}
				tainted_reran, tainted_rec = true, ev.rec
			} else {
				record_discard(j, c.hi, has_next)
				res.err, res.tainted = .Tainted, true
				return false
			}
		}
	}
	if tainted_reran {
		if tainted_rec.hi < c.hi {
			if is_cond {
				tail_opts := opts^
				tail_opts.runner = nil
				tail_opts.read.runner = nil
				tail_dec := j.dec^
				tail_dec.parallel = false
				tail_pos := tainted_rec.hi
				if j.tf == .Seq {
					for tail_pos < c.hi && j.src[tail_pos] != 0x1e {
						tail_pos += 1
					}
				}
				if tail_pos < c.hi {
					// Slice from `tail_pos` so consumed prefixes released via `release_input` are never re-read.
					tail_src := j.src[tail_pos:c.hi]
					sub: Exec_Result
					if j.tf == .Lines && j.jspec != .Json5 && len(tail_src) >= 3 && tail_src[0] == 0xEF && tail_src[1] == 0xBB && tail_src[2] == 0xBF {
						sub = {err = .Read_Error, read_err = tape.Fault{at = tail_pos, kind = .Bad_Char}}
					} else {
						sub = exec_conditional_whole(j.plan, &tail_dec, tail_src, &tail_opts, start_pos = 0)
						if sub.read_err != nil {
							sub.read_err = adjust_err_offset(sub.read_err, tail_pos)
						}
					}
					merge_result(res, sub)
					if sub.err != .None {
						record_discard(j, c.hi, has_next)
						return false
					}
				}
			} else if !finish_records_serial_tail(j.dec, j.src, c, tainted_rec.hi, j.tf, j.ro, j.dem, j.clear_partial, opts, res) {
				record_discard(j, c.hi, has_next)
				return false
			}
		}
		coarse_chunk_slot_reset(slot)
		return true
	}
	if slot.err != .None {
		record_discard(j, c.hi, has_next)
		res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
		return false
	}
	if opts.workers.merge != nil {
		if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
			record_discard(j, c.hi, has_next)
			res.err = merr
			return false
		}
	}
	coarse_chunk_slot_reset(slot)
	return true
}

@(private = "file")
finish_records_serial_tail :: proc(dec: ^Decision, src: []u8, c: tape.Record_Chunk, start_pos: u64, tf: tape.Framing, ro: tape.Options, dem: ^tape.Demand, clear_partial: bool, opts: ^Exec_Options, res: ^Exec_Result) -> bool {
	tail_ro := ro
	tail_ro.runner = nil
	base_off := u64(0)
	chunk_src := src[:c.hi]
	if start_pos > 0 {
		if tf == .Seq {
			p := start_pos
			for p < c.hi && src[p] != 0x1e {
				p += 1
			}
			if p >= c.hi {
				return true
			}
			base_off = p
			chunk_src = src[base_off:c.hi]
		} else if tf == .Lines {
			base_off = start_pos
			chunk_src = src[base_off:c.hi]
		}
	}
	recs, open_err_res, open_ok := open_framed_records(chunk_src, dec.spec, tf, tail_ro, nil, opts)
	if !open_ok {
		if open_err_res.read_err != nil {
			open_err_res.read_err = adjust_err_offset(open_err_res.read_err, base_off)
		}
		merge_result(res, open_err_res)
		return false
	}
	defer tape.destroy_records(recs)
	if tf == .Lines && start_pos > 0 && recs.pos > 0 {
		recs.pos = 0
	}
	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	for {
		n := tape.records_scan(recs, dem, out_recs[:], docs[:], {}, opts.allocator)
		if n == 0 {
			break
		}
		if !eval_serial_batch(dec, src, out_recs[:n], docs[:n], clear_partial, base_off, 0, false, nil, nil, opts, res) {
			return false
		}
	}
	if recs.err != nil {
		err_v := adjust_err_offset(recs.err, base_off)
		res.err = .No_Memory if is_alloc_err(err_v) else .Read_Error
		res.read_err = err_v
		return false
	}
	return true
}

@(private = "file")
process_coarse_chunk :: proc(j: ^Coarse_Rec_Job, slot: ^Coarse_Chunk_Slot, c: tape.Record_Chunk, chunk_idx: int, chunk_alloc: runtime.Allocator) -> bool {
	lalloc := hook.locked_allocator(&j.alloc_wrap)
	init_cap := max(int(c.hi - c.lo) / 4, 256) if j.cw != nil else max(int(c.hi - c.lo) * (2 if j.opts.fast_json == .Pretty2 else 1), 256)
	if cap(slot.out_buf) < init_cap {
		if rerr := non_zero_reserve(&slot.out_buf, init_cap); rerr != nil {
			slot.err, slot.read_err = .No_Memory, rerr
			return true
		}
	}

	chunk_ro := chunk_read_opts(j.ro, j.locked_scratch, chunk_alloc, j.use_arena)
	lr, base_off, oerr_k, oerr_v := open_json_chunk_records(j.src, c, chunk_idx, j.tf, j.jspec, chunk_ro, j.opts)
	if oerr_k != .None {
		slot.err, slot.read_err = oerr_k, oerr_v
		return true
	}
	defer tape.destroy_records(&lr)

	pred_heap: query.Heap
	pred_heap_ready := false
	defer if pred_heap_ready {
		query.heap_destroy(&pred_heap)
	}

	wctx := j.opts.eval_ctx
	has_wctx := false
	defer if has_wctx {
		if j.opts.workers.merge != nil {
			slot.wctx = wctx
			slot.wctx_idx = chunk_idx
		} else if j.opts.workers.fini != nil {
			j.opts.workers.fini(j.opts.eval_ctx, chunk_idx, wctx)
		}
	}

	chunk_opts := j.opts^
	chunk_opts.allocator = chunk_alloc
	// Acquire a chunk-scoped worker once when evaluating complex predicates so workers never
	// contend on the session worker pool mutex per record.
	if j.cw != nil && !query.conditional_has_fast_pred(j.cw) && j.opts.pred_eval_worker != nil && j.opts.workers.init != nil {
		wctx = j.opts.workers.init(j.opts.eval_ctx, chunk_idx, lalloc)
		has_wctx = true
		chunk_opts.pred_eval = j.opts.pred_eval_worker
		chunk_opts.pred_ctx = wctx
	}

	ec := Rec_Emit_Ctx{slot = slot, coalesce = j.opts.coalesce_emit}
	local_idx := u64(0)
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
				local_idx += 1
				if !flush_rec_pending(&ec) {
					return slot.err != .None
				}
				if _, aerr := append(&slot.events, Coarse_Event{kind = .Bad_Record, rec = r_info}); aerr != nil {
					slot.err, slot.read_err = .No_Memory, aerr
					return true
				}
				continue
			}
			raw := record_slice(j.src, r_info)
			rec_idx := slot.base_idx + local_idx
			doc_val := docs[i]
			built_whole := false
			defer if built_whole {
				tape.destroy(&doc_val)
			}
			allow_fast := true

			if j.cw != nil {
				meta := make_record_meta(j.opts, rec_idx, r_info, raw)
				matched, wrong, perr := eval_predicate_doc(&docs[i], j.cw, meta, &chunk_opts, &pred_heap, &pred_heap_ready)
				if perr == .Tainted {
					if slot.emitted_items > 0 || (!j.opts.rerun_whole_on_taint && !j.dec.rerun_safe) || j.opts.eval == nil {
						if len(slot.events) > 0 && !flush_rec_pending(&ec) {
							return slot.err != .None
						}
						slot.err, slot.tainted = .Tainted, true
						return true
					}
					if !flush_rec_pending(&ec) {
						return slot.err != .None
					}
					if _, aerr := append(&slot.events, Coarse_Event{kind = .Tainted_Rec, rec = r_info, rec_idx = rec_idx}); aerr != nil {
						slot.err, slot.read_err = .No_Memory, aerr
						return true
					}
					slot.tainted = true
					return false
				}
				if perr != .None {
					if len(slot.events) > 0 && !flush_rec_pending(&ec) {
						return slot.err != .None
					}
					slot.err = perr
					return true
				}
				if !matched && !wrong {
					local_idx += 1
					slot.records += 1
					ec.pending_recs += 1
					continue
				}
				if wrong && j.opts.eval == nil {
					if len(slot.events) > 0 && !flush_rec_pending(&ec) {
						return slot.err != .None
					}
					slot.err = .Failed
					return true
				}
				wdoc, werr := json.build(raw, j.jspec, chunk_ro, chunk_alloc)
				if werr != nil {
					if len(slot.events) > 0 && !flush_rec_pending(&ec) {
						return slot.err != .None
					}
					slot.err = .No_Memory if is_alloc_err(werr) else .Read_Error
					slot.read_err = werr
					return true
				}
				doc_val, built_whole = wdoc, true
				allow_fast = !wrong && query.conditional_has_fast_pred(j.cw) && j.opts.workers.merge == nil
			}

			if allow_fast && can_fast_json_doc(j.dec, &doc_val, j.opts.fast_json, j.opts) {
				off := len(slot.out_buf)
				if append_fast_json_doc(&slot.out_buf, &doc_val, j.opts.fast_json, true) {
					slot.records += 1
					ec.pending_recs += 1
					slot.emitted_items += 1
					ec.pending_items += 1
					local_idx += 1
					if !ec.coalesce && !flush_rec_pending(&ec) {
						resize(&slot.out_buf, off)
						return slot.err != .None
					}
					continue
				}
			}
			if j.opts.eval == nil {
				if len(slot.events) > 0 && !flush_rec_pending(&ec) {
					return slot.err != .None
				}
				slot.err = .Unsupported
				return true
			}
			if !has_wctx && j.opts.workers.init != nil {
				wctx = j.opts.workers.init(j.opts.eval_ctx, chunk_idx, lalloc)
				has_wctx = true
			}
			if j.clear_partial && doc_val.partial != nil {
				doc_val.partial = nil
			}
			local_idx += 1
			slot.records += 1
			ec.pending_recs += 1
			eval_err := j.opts.eval(wctx, &doc_val, make_record_meta(j.opts, rec_idx, r_info, raw), Emitter{fn = rec_emit_fn, data = &ec})
			if slot.err == .No_Memory {
				return true
			}
			if eval_err == .Tainted {
				if slot.emitted_items > 0 {
					if len(slot.events) > 0 && !flush_rec_pending(&ec) {
						return slot.err != .None
					}
					slot.err, slot.tainted = .Tainted, true
					return true
				}
				slot.records -= 1
				ec.pending_recs -= 1
				if !flush_rec_pending(&ec) {
					return slot.err != .None
				}
				if _, aerr := append(&slot.events, Coarse_Event{kind = .Tainted_Rec, rec = r_info, rec_idx = rec_idx}); aerr != nil {
					slot.err, slot.read_err = .No_Memory, aerr
					return true
				}
				slot.tainted = true
				return false
			}
			if eval_err != .None {
				if len(slot.events) > 0 && !flush_rec_pending(&ec) {
					return slot.err != .None
				}
				slot.err = eval_err
				return true
			}
		}
	}
	if len(slot.events) > 0 && !flush_rec_pending(&ec) {
		return slot.err != .None
	}
	if lr.err != nil {
		err_v := adjust_err_offset(lr.err, base_off)
		slot.err = .No_Memory if is_alloc_err(err_v) else .Read_Error
		slot.read_err = err_v
	}
	return slot.err != .None
}

// Coarse chunk-level `.Records_Parallel` execution for strict JSON `.Lines` / `.Seq`.
@(private)
exec_records_coarse_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	tf: tape.Framing,
	ro: tape.Options,
	dem: ^tape.Demand,
	clear_partial: bool,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool) {
	return exec_json_coarse_wave(nil, dec, src, tf, ro, dem, nil, clear_partial, opts)
}

// Coarse chunk-level parallel `.Conditional_Whole` execution for strict JSON `.Lines` / `.Seq`:
// scans only predicate demand per chunk, building and emitting whole matching records in source order.
@(private)
exec_json_conditional_parallel :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	tf: tape.Framing,
	ro: tape.Options,
	dem: ^tape.Demand,
	cw: ^query.Conditional_Whole,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool) {
	if !can_parallel_eval(opts.workers.init != nil, opts.eval_ctx, opts.eval != nil, opts.eval_ctx_thread_safe) {
		return {}, false
	}
	if !query.conditional_has_fast_pred(cw) && !can_parallel_eval(opts.workers.init != nil && opts.pred_eval_worker != nil, opts.pred_ctx, opts.pred_eval != nil, opts.eval_ctx_thread_safe) {
		return {}, false
	}
	return exec_json_coarse_wave(plan, dec, src, tf, ro, dem, cw, false, opts)
}

@(private = "file")
exec_json_coarse_wave :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	tf: tape.Framing,
	ro: tape.Options,
	dem: ^tape.Demand,
	cw: ^query.Conditional_Whole,
	clear_partial: bool,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool) {
	jspec, is_json := dec.spec.(json.Spec)
	if !is_json {
		return {}, false
	}
	delim := u8('\n') if tf == .Lines else 0x1e
	use_arena := ro.budget.memory == 0 && hook.allocator_has_free(opts.allocator)
	release_minus := u64(1) if tf == .Seq else 0

	job := Coarse_Rec_Job{
		plan          = plan,
		dec           = dec,
		src           = src,
		tf            = tf,
		jspec         = jspec,
		ro            = ro,
		dem           = dem,
		cw            = cw,
		clear_partial = clear_partial,
		use_arena     = use_arena,
		opts          = opts,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)
	lalloc := hook.locked_allocator(&job.alloc_wrap)

	pipe_process :: proc(ctx: rawptr, slot_idx, chunk_idx: int, chunk: tape.Record_Chunk, chunk_alloc: runtime.Allocator) -> bool {
		j := (^Coarse_Rec_Job)(ctx)
		return process_coarse_chunk(j, &j.slots[slot_idx], chunk, chunk_idx, chunk_alloc)
	}

	if !opts.need_record_index {
		pipe: Pipeline
		if !pipeline_open(&pipe, src, delim, ro.runner, opts.release_input, opts.release_input_ctx, release_minus) {
			return {}, false
		}
		slots, serr := make([]Coarse_Chunk_Slot, pipe.window, opts.allocator)
		if serr != nil {
			return {err = .No_Memory, read_err = serr}, true
		}
		for &s in slots {
			s.out_buf.allocator = lalloc
			s.events.allocator = lalloc
		}
		defer {
			release_coarse_slot_workers(slots, opts)
			for &s in slots {
				coarse_chunk_slot_destroy(&s)
			}
			delete(slots, opts.allocator)
		}
		job.slots = slots

		pipe_drain :: proc(ctx: rawptr, slot_idx, _: int, chunk: tape.Record_Chunk) -> (cont: bool, allow_release: bool) {
			j := (^Coarse_Rec_Job)(ctx)
			return drain_coarse_slot(j, &j.slots[slot_idx], chunk), true
		}
		pipeline_run(&pipe, ro.runner, &job, lalloc, use_arena, pipe_process, pipe_drain)
		// All helpers have joined; release any unmerged worker contexts before discarding tail outcomes.
		release_coarse_slot_workers(slots, opts)
		if job.has_discard {
			notify_worker_fallback(opts, opts.file_index, job.discard_lo)
		}
		return job.res, true
	}

	// `need_record_index` requires per-chunk starting record indices before workers evaluate records.
	job.use_arena = use_arena && cw != nil
	wave, pok := delim_wave_open(src, delim, COARSE_WAVE_BYTES, ro.runner)
	if !pok {
		return {}, false
	}
	max_slots := wave.first_nc if wave.win_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
	slots, serr := make([]Coarse_Chunk_Slot, max_slots, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	for &s in slots {
		s.out_buf.allocator = lalloc
		s.events.allocator = lalloc
	}
	defer {
		release_coarse_slot_workers(slots, opts)
		for &s in slots {
			coarse_chunk_slot_destroy(&s)
		}
		delete(slots, opts.allocator)
	}
	job.slots = slots

	run_wave_chunk :: proc(arg: rawptr, k: int) {
		j := (^Coarse_Rec_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		if j.use_arena {
			arena: mem.Dynamic_Arena
			ops_build.worker_arena_init(&arena, lalloc)
			defer mem.dynamic_arena_destroy(&arena)
			call :: #force_inline proc(fn: proc(rawptr, int, int, tape.Record_Chunk, runtime.Allocator) -> bool, ctx: rawptr, slot_idx, chunk_idx: int, chunk: tape.Record_Chunk, alloc: runtime.Allocator) {
				_ = fn(ctx, slot_idx, chunk_idx, chunk, alloc)
			}
			call(pipe_process, j, k, j.wave_base + k, j.chunks[k], mem.dynamic_arena_allocator(&arena))
			return
		}
		_ = process_coarse_chunk(j, &j.slots[k], j.chunks[k], j.wave_base + k, lalloc)
	}

	base_indices: [tape.MAX_RECORD_CHUNKS]u64
	for wave_chunks, _, wave_chunk_base in delim_wave_next(&wave) {
		wave_n := len(wave_chunks)
		compute_wave_base_indices(src, tf, jspec, wave_chunks, ro.runner, job.res.records, base_indices[:])
		for k in 0 ..< wave_n {
			coarse_chunk_slot_reset(&slots[k], base_indices[k])
		}
		job.chunks, job.wave_base = wave_chunks, wave_chunk_base
		tape.fan_each(ro.runner, wave_n, run_wave_chunk, &job)
		ok := true
		for k in 0 ..< wave_n {
			if !drain_coarse_slot(&job, &slots[k], wave_chunks[k]) {
				ok = false
				break
			}
		}
		release_coarse_slot_workers(slots[:wave_n], opts)
		if !ok {
			if job.has_discard {
				notify_worker_fallback(opts, opts.file_index, job.discard_lo)
			}
			return job.res, true
		}
	}
	return job.res, true
}
