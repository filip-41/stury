package engine

import "base:runtime"
import "core:mem"
import "stury:formats/json"
import "stury:lib/base/spell"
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
	slot:               ^Coarse_Chunk_Slot,
	flushed:            int,
	pending_items:      u64,
	pending_recs:       u64,
	coalesce:           bool,
	pending_has_last:   bool,
	pending_last_falsy: bool,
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
push_coarse_event :: proc(slot: ^Coarse_Chunk_Slot, ev: Coarse_Event) -> bool {
	if _, aerr := append(&slot.events, ev); aerr != nil {
		slot.err, slot.read_err = .No_Memory, aerr
		return false
	}
	return true
}

@(private = "file")
flush_rec_pending :: proc(ec: ^Rec_Emit_Ctx) -> bool {
	if len(ec.slot.out_buf) > ec.flushed || ec.pending_items > 0 {
		push_coarse_event(ec.slot, {kind = .Emit_Slice, has_last = ec.pending_has_last, last_falsy = ec.pending_last_falsy, off = ec.flushed, sz = len(ec.slot.out_buf) - ec.flushed, count = ec.pending_items, recs = ec.pending_recs}) or_return
		ec.flushed, ec.pending_items, ec.pending_recs, ec.pending_has_last, ec.pending_last_falsy = len(ec.slot.out_buf), 0, 0, false, false
	} else if ec.pending_recs > 0 {
		push_coarse_event(ec.slot, {kind = .Ack_Recs, recs = ec.pending_recs}) or_return
		ec.pending_recs = 0
	}
	return true
}

@(private = "file")
fail_coarse_chunk :: proc(ec: ^Rec_Emit_Ctx, err: Exec_Error, rerr: tape.Error = nil, tainted := false) -> bool {
	if len(ec.slot.events) > 0 && !flush_rec_pending(ec) {
		return true
	}
	ec.slot.err = err
	if rerr != nil {
		ec.slot.read_err = rerr
	}
	if tainted {
		ec.slot.tainted = true
	}
	return true
}

@(private = "file")
next_seq_pos :: proc "contextless" (src: []u8, pos, hi: u64) -> u64 {
	p := pos
	for p < hi && src[p] != 0x1e {
		p += 1
	}
	return p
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
drain_coarse_slot :: proc(j: ^Coarse_Rec_Job, slot: ^Coarse_Chunk_Slot, c: tape.Record_Chunk) -> (cont: bool) {
	opts := j.opts
	res := &j.res
	has_next := c.hi < u64(len(j.src))
	defer if !cont && !j.has_discard {
		record_discard(j, c.hi, has_next)
	}
	if slot.err == .No_Memory {
		res.err, res.read_err = .No_Memory, slot.read_err
		return false
	}
	if len(slot.events) == 0 {
		res.records += slot.records
		flush_coarse_slot_stats(opts, slot)
		if !emit_coarse_slot_buf(slot, true, opts.emit, res) {
			return false
		}
		if slot.err != .None {
			res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
			return false
		}
		if opts.workers.merge != nil {
			if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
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
			if ev.sz > 0 || ev.count > 0 {
				if !emit_bytes(opts.emit, slot.out_buf[ev.off:][:ev.sz]) {
					res.err = .Stopped
					return false
				}
				res.emitted += ev.count
				if ev.has_last {
					res.has_last = true
					res.last_falsy = ev.last_falsy
				}
			}
		case .Ack_Recs:
			res.records += ev.recs
		case .Bad_Record:
			if !handle_bad_record(opts, j.src, ev.rec, res) {
				record_discard(j, ev.rec.lo)
				return false
			}
		case .Tainted_Rec:
			if !is_cond {
				// Bubble `.Tainted` with `res.emitted == 0` so `exec_records` reruns the full stream whole.
				res.err, res.tainted = .Tainted, true
				return false
			}
			rec_idx := res.records
			res.records += 1
			raw := record_slice(j.src, ev.rec)
			if res.emitted == 0 && (opts.rerun_whole_on_taint || j.dec.rerun_safe) && can_build_single_record(j.dec, raw) {
				if opts.workers.merge != nil {
					if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
						res.err = merr
						return false
					}
				}
				fb_opts := opts^
				fb_opts.allocator = hook.locked_allocator(&j.alloc_wrap)
				fb_opts.fast_json = .None
				sub := exec_single_record_whole(j.dec, raw, make_record_meta(opts, rec_idx, ev.rec, raw), &fb_opts)
				merge_result(res, sub)
				res.reran_whole = true
				if sub.err != .None {
					return false
				}
				tainted_reran, tainted_rec = true, ev.rec
			} else {
				res.err, res.tainted = .Tainted, true
				return false
			}
		}
	}
	flush_coarse_slot_stats(opts, slot)
	if tainted_reran {
		if tainted_rec.hi < c.hi {
			tail_opts := opts^
			tail_opts.allocator = hook.locked_allocator(&j.alloc_wrap)
			tail_opts.runner = nil
			tail_opts.read.runner = nil
			tail_dec := j.dec^
			tail_dec.parallel = false
			tail_pos := next_seq_pos(j.src, tainted_rec.hi, c.hi) if j.tf == .Seq else tainted_rec.hi
			if tail_pos < c.hi {
				// Slice from `tail_pos` so consumed prefixes released via `release_input` are never re-read.
				tail_src := j.src[tail_pos:c.hi]
				sub: Exec_Result
				if j.tf == .Lines && j.jspec != .Json5 && spell.bom_length(tail_src) > 0 {
					sub = {err = .Read_Error, read_err = tape.Fault{at = tail_pos, kind = .Bad_Char}}
				} else {
					sub = exec_conditional_whole(j.plan, &tail_dec, tail_src, &tail_opts)
					if sub.read_err != nil {
						sub.read_err = adjust_err_offset(sub.read_err, tail_pos)
					}
				}
				merge_result(res, sub)
				if sub.err != .None {
					return false
				}
			}
		}
		coarse_chunk_slot_reset(slot)
		return true
	}
	if slot.err != .None {
		res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
		return false
	}
	if opts.workers.merge != nil {
		if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
			res.err = merr
			return false
		}
	}
	coarse_chunk_slot_reset(slot)
	return true
}

@(private = "file")
process_coarse_chunk :: proc(j: ^Coarse_Rec_Job, slot: ^Coarse_Chunk_Slot, c: tape.Record_Chunk, chunk_idx: int, chunk_alloc: runtime.Allocator) -> bool {
	lalloc := hook.locked_allocator(&j.alloc_wrap)
	init_cap := max(int(c.hi - c.lo) / 4, 256) if j.cw != nil else max(int(c.hi - c.lo) * (2 if j.opts.fast_json == .Pretty2 else 1), 256)
	if !reserve_slot_buf(&slot.out_buf, init_cap, &slot.err, &slot.read_err) {
		return true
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
	defer handoff_worker_ctx(&slot.wctx, &slot.wctx_idx, chunk_idx, wctx, has_wctx, j.opts.workers, j.opts.eval_ctx)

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
	track_stats := j.opts.stats != nil
	local_idx := u64(0)
	out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
	docs: [RECORD_BATCH_SIZE]tape.Document = ---
	for {
		if exec_cancelled(j.opts.cancel) {
			slot.err = .Stopped
			return true
		}
		t_parse := stats_tick_now() if track_stats else {}
		n := json.records_scan(&lr, j.dem, out_recs[:], docs[:], {}, chunk_alloc)
		if track_stats {
			slot.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			r_info := adjust_rec_offset(out_recs[i], base_off)
			if r_info.err != nil {
				local_idx += 1
				if !flush_rec_pending(&ec) || !push_coarse_event(slot, {kind = .Bad_Record, rec = r_info}) {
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
			doc_nodes := u64(0)
			if track_stats {
				doc_nodes = u64(len(docs[i].nodes))
				slot.nodes_built += doc_nodes
			}

			if j.cw != nil {
				meta := make_record_meta(j.opts, rec_idx, r_info, raw)
				t_pred := stats_tick_now() if track_stats else {}
				matched, wrong, perr := eval_predicate_doc(&docs[i], j.cw, meta, &chunk_opts, &pred_heap, &pred_heap_ready)
				if track_stats {
					slot.eval_ms += stats_tick_ms(t_pred)
				}
				if perr == .Tainted {
					if track_stats {
						slot.nodes_built -= doc_nodes
					}
					if slot.emitted_items > 0 || (!j.opts.rerun_whole_on_taint && !j.dec.rerun_safe) || j.opts.eval == nil {
						return fail_coarse_chunk(&ec, .Tainted, tainted = true)
					}
					if !flush_rec_pending(&ec) || !push_coarse_event(slot, {kind = .Tainted_Rec, rec = r_info}) {
						return true
					}
					slot.tainted = true
					return false
				}
				if perr != .None {
					return fail_coarse_chunk(&ec, perr)
				}
				if !matched && !wrong {
					local_idx += 1
					slot.records += 1
					if track_stats {
						slot.pruned += 1
					}
					ec.pending_recs += 1
					continue
				}
				if wrong && j.opts.eval == nil {
					return fail_coarse_chunk(&ec, .Failed)
				}
				t_wparse := stats_tick_now() if track_stats else {}
				wdoc, werr := json.build(raw, j.jspec, chunk_ro, chunk_alloc)
				if track_stats {
					slot.parse_ms += stats_tick_ms(t_wparse)
				}
				if werr != nil {
					return fail_coarse_chunk(&ec, tape_err_kind(werr), adjust_err_offset(werr, r_info.lo))
				}
				doc_val, built_whole = wdoc, true
				allow_fast = !wrong && query.conditional_has_fast_pred(j.cw) && j.opts.workers.merge == nil
			}

			if allow_fast && can_fast_json_doc(j.dec, &doc_val, j.opts.fast_json, j.opts) {
				off := len(slot.out_buf)
				t_fast := stats_tick_now() if track_stats else {}
				if append_fast_json_doc(&slot.out_buf, &doc_val, j.opts.fast_json, true) {
					if track_stats {
						slot.eval_ms += stats_tick_ms(t_fast)
						slot.matched += 1
					}
					k := doc_val.nodes[0].kind if len(doc_val.nodes) > 0 else tape.Kind.Null
					falsy := k == .Null || k == .False
					slot.records += 1
					ec.pending_recs += 1
					slot.emitted_items += 1
					ec.pending_items += 1
					slot.has_last, slot.last_falsy = true, falsy
					ec.pending_has_last, ec.pending_last_falsy = true, falsy
					local_idx += 1
					if !ec.coalesce && !flush_rec_pending(&ec) {
						resize(&slot.out_buf, off)
						return true
					}
					continue
				}
			}
			if j.opts.eval == nil {
				return fail_coarse_chunk(&ec, .Unsupported)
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
			ec.pending_has_last = false
			slot.has_last = false
			before_emitted := slot.emitted_items if track_stats else 0
			t_eval := stats_tick_now() if track_stats else {}
			eval_err := j.opts.eval(wctx, &doc_val, make_record_meta(j.opts, rec_idx, r_info, raw), Emitter{fn = rec_emit_fn, data = &ec})
			if track_stats {
				slot.eval_ms += stats_tick_ms(t_eval)
			}
			if slot.err == .No_Memory {
				return true
			}
			if eval_err == .Tainted {
				if track_stats {
					slot.nodes_built -= doc_nodes
				}
				if slot.emitted_items > 0 {
					return fail_coarse_chunk(&ec, .Tainted, tainted = true)
				}
				slot.records -= 1
				ec.pending_recs -= 1
				if !flush_rec_pending(&ec) || !push_coarse_event(slot, {kind = .Tainted_Rec, rec = r_info}) {
					return true
				}
				slot.tainted = true
				return false
			}
			if eval_err != .None {
				return fail_coarse_chunk(&ec, eval_err)
			}
			if track_stats && (slot.emitted_items > before_emitted || j.cw != nil) {
				slot.matched += 1
			}
		}
	}
	if len(slot.events) > 0 && !flush_rec_pending(&ec) {
		return true
	}
	if lr.err != nil {
		err_v := adjust_err_offset(lr.err, base_off)
		slot.err, slot.read_err = tape_err_kind(err_v), err_v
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
	use_arena := (ro.budget.memory == 0 || ro.budget.memory >= 16 << 20) && hook.allocator_has_free(opts.allocator)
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
		slots, serr := coarse_slots_make(pipe.window, opts.allocator, lalloc)
		if serr != nil {
			return {err = .No_Memory, read_err = serr}, true
		}
		defer coarse_slots_destroy(slots, opts.allocator, opts)
		job.slots = slots

		pipe_drain :: proc(ctx: rawptr, slot_idx, _: int, chunk: tape.Record_Chunk) -> (cont: bool, allow_release: bool) {
			j := (^Coarse_Rec_Job)(ctx)
			ok := drain_coarse_slot(j, &j.slots[slot_idx], chunk)
			return ok, j.clear_partial || j.res.emitted > 0
		}
		pipeline_run(&pipe, ro.runner, &job, lalloc, use_arena, pipe_process, pipe_drain)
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
	slots, serr := coarse_slots_make(max_slots, opts.allocator, lalloc)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer coarse_slots_destroy(slots, opts.allocator, opts)
	job.slots = slots

	run_wave_chunk :: proc(arg: rawptr, k: int) {
		j := (^Coarse_Rec_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		if j.use_arena {
			arena: mem.Dynamic_Arena
			ops_build.worker_arena_init(&arena, lalloc)
			defer mem.dynamic_arena_destroy(&arena)
			// Indirect call avoids Odin's conservative stack-escape check on `arena` vs `j`.
			fn := pipe_process
			_ = fn(j, k, j.wave_base + k, j.chunks[k], mem.dynamic_arena_allocator(&arena))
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
