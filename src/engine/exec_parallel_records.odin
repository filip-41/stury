package engine

import "base:runtime"
import "stury:formats/json"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// Coarse chunk-level parallel record execution for strict JSON `.Lines` / `.Seq` streams,
// with wave-bounded streaming output and optional pass-1 record-index counting.

@(private = "file")
Count_Rec_Job :: struct {
	src:    []u8,
	tf:     tape.Framing,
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
compute_wave_base_indices :: proc(src: []u8, tf: tape.Framing, wave_chunks: []tape.Record_Chunk, runner: ^tape.Runner, start_records: u64, base_indices: []u64) {
	cjob := Count_Rec_Job{src = src, tf = tf, chunks = wave_chunks, counts = base_indices[:len(wave_chunks)]}
	tape.fan_each(runner, len(wave_chunks), proc(arg: rawptr, k: int) {
		cj := (^Count_Rec_Job)(arg)
		cj.counts[k] = json.count_delim_records(cj.src, cj.chunks[k].lo, cj.chunks[k].hi, cj.tf, .Json)
	}, &cjob)
	running_idx := start_records
	for k in 0 ..< len(wave_chunks) {
		cnt := base_indices[k]
		base_indices[k] = running_idx
		running_idx += cnt
	}
}

@(private = "file")
drain_coarse_wave_slots :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	tf: tape.Framing,
	ro: tape.Options,
	dem: ^tape.Demand,
	clear_partial: bool,
	is_cond: bool,
	wave_chunks: []tape.Record_Chunk,
	slots: []Coarse_Chunk_Slot,
	opts: ^Exec_Options,
	res: ^Exec_Result,
) -> bool {
	wave_n := len(wave_chunks)
	for k in 0 ..< wave_n {
		slot := &slots[k]
		if slot.err == .No_Memory {
			if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
			res.err, res.read_err = .No_Memory, slot.read_err
			return false
		}
		if len(slot.events) == 0 {
			res.records += slot.records
			if len(slot.out_buf) > 0 {
				if !emit_bytes(opts.emit, slot.out_buf[:]) {
					if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
					res.err = .Stopped
					return false
				}
				res.emitted += slot.emitted_items
			}
			if slot.err != .None {
				if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
				res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
				return false
			}
			if opts.workers.merge != nil {
				if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
					if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
					res.err = merr
					return false
				}
			}
			continue
		}
		tainted_reran := false
		tainted_rec: tape.Record
		for ev in slot.events {
			switch ev.kind {
			case .Emit_Slice:
				res.records += ev.recs
				if ev.sz > 0 {
					if !emit_bytes(opts.emit, slot.out_buf[ev.off:][:ev.sz]) {
						if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
						res.err = .Stopped
						return false
					}
					res.emitted += ev.count
				}
			case .Ack_Recs:
				res.records += ev.recs
			case .Bad_Record:
				if !handle_bad_record(opts, src, ev.rec, res) {
					notify_worker_fallback(opts, opts.file_index, ev.rec.lo)
					return false
				}
			case .Tainted_Rec:
				if opts.workers.merge != nil {
					if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
						if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
						res.err = merr
						return false
					}
				}
				rec_idx := res.records
				res.records += 1
				raw := record_slice(src, ev.rec)
				if res.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) && can_build_single_record(dec, raw) {
					fb_opts := opts^
					if is_cond {
						fb_opts.fast_json = .None
					}
					sub := exec_single_record_whole(dec, raw, make_record_meta(opts, rec_idx, ev.rec, raw), &fb_opts)
					merge_result(res, sub)
					res.reran_whole = true
					if sub.err != .None {
						if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
						return false
					}
					tainted_reran, tainted_rec = true, ev.rec
				} else {
					if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
					res.err, res.tainted = .Tainted, true
					return false
				}
			}
		}
		if tainted_reran {
			if tainted_rec.hi < wave_chunks[k].hi {
				if is_cond {
					tail_opts := opts^
					tail_opts.runner = nil
					tail_opts.read.runner = nil
					tail_dec := dec^
					tail_dec.parallel = false
					tail_pos := tainted_rec.hi
					if tf == .Seq {
						for tail_pos < wave_chunks[k].hi && src[tail_pos] != 0x1e {
							tail_pos += 1
						}
					}
					if tail_pos < wave_chunks[k].hi {
						sub := exec_conditional_whole(plan, &tail_dec, src[:wave_chunks[k].hi], &tail_opts, start_pos = tail_pos)
						merge_result(res, sub)
						if sub.err != .None {
							if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
							return false
						}
					}
				} else if !finish_records_serial_tail(dec, src, wave_chunks[k], tainted_rec.hi, tf, ro, dem, clear_partial, opts, res) {
					if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
					return false
				}
			}
			continue
		}
		if slot.err != .None {
			if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
			res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
			return false
		}
		if opts.workers.merge != nil {
			if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
				if k + 1 < wave_n { notify_worker_fallback(opts, opts.file_index, wave_chunks[k + 1].lo) }
				res.err = merr
				return false
			}
		}
	}
	return true
}

@(private = "file")
finish_records_serial_tail :: proc(dec: ^Decision, src: []u8, c: tape.Record_Chunk, start_pos: u64, tf: tape.Framing, ro: tape.Options, dem: ^tape.Demand, clear_partial: bool, opts: ^Exec_Options, res: ^Exec_Result) -> bool {
	tail_ro := ro
	tail_ro.runner = nil
	base_off := u64(0)
	chunk_src := src[:c.hi]
	if tf == .Seq && start_pos > 0 {
		p := start_pos
		for p < c.hi && src[p] != 0x1e {
			p += 1
		}
		if p >= c.hi {
			return true
		}
		base_off = p
		chunk_src = src[base_off:c.hi]
	}
	recs, open_err_res, open_ok := open_framed_records(chunk_src, dec.spec, tf, tail_ro, nil, opts)
	if !open_ok {
		merge_result(res, open_err_res)
		return false
	}
	defer tape.destroy_records(recs)
	if tf == .Lines && start_pos > recs.pos {
		recs.pos, recs.at = start_pos, .Open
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
	if cw.cmp.op == .None && !can_parallel_eval(false, opts.pred_ctx, opts.pred_eval != nil, opts.eval_ctx_thread_safe) {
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
	if !is_json || jspec != .Json {
		return {}, false
	}
	delim := u8('\n') if tf == .Lines else 0x1e
	wave, pok := delim_wave_open(src, delim, COARSE_WAVE_BYTES, ro.runner)
	if !pok {
		return {}, false
	}

	max_slots := wave.first_nc if wave.win_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
	slots, serr := make([]Coarse_Chunk_Slot, max_slots, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer {
		for &s in slots {
			coarse_chunk_slot_destroy(&s)
		}
		delete(slots, opts.allocator)
	}

	Coarse_Rec_Job :: struct {
		dec:            ^Decision,
		src:            []u8,
		tf:             tape.Framing,
		jspec:          json.Spec,
		ro:             tape.Options,
		dem:            ^tape.Demand,
		cw:             ^query.Conditional_Whole,
		clear_partial:  bool,
		opts:           ^Exec_Options,
		chunks:         []tape.Record_Chunk,
		slots:          []Coarse_Chunk_Slot,
		wave_base:      int,
		alloc_wrap:     hook.Locked_Allocator,
		scratch_wrap:   hook.Locked_Allocator,
		locked_scratch: runtime.Allocator,
	}

	job := Coarse_Rec_Job{
		dec           = dec,
		src           = src,
		tf            = tf,
		jspec         = jspec,
		ro            = ro,
		dem           = dem,
		cw            = cw,
		clear_partial = clear_partial,
		opts          = opts,
		slots         = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)

	run_chunk :: proc(arg: rawptr, k: int) {
		j := (^Coarse_Rec_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		chunk_idx := j.wave_base + k
		slot := &j.slots[k]
		c := j.chunks[k]
		if slot.out_buf.allocator.procedure == nil {
			slot.out_buf.allocator = lalloc
		}
		if slot.events.allocator.procedure == nil {
			slot.events.allocator = lalloc
		}
		init_cap := max(int(c.hi - c.lo) / 4, 256) if j.cw != nil else max(int(c.hi - c.lo) * (2 if j.opts.fast_json == .Pretty2 else 1), 256)
		if cap(slot.out_buf) < init_cap {
			if rerr := non_zero_reserve(&slot.out_buf, init_cap); rerr != nil {
				slot.err, slot.read_err = .No_Memory, rerr
				return
			}
		}

		chunk_ro := j.ro
		chunk_ro.runner = nil
		if j.locked_scratch.procedure != nil {
			chunk_ro.scratch = j.locked_scratch
		}
		lr, base_off, oerr_k, oerr_v := open_json_chunk_records(j.src, c, chunk_idx, j.tf, j.jspec, chunk_ro, j.opts)
		if oerr_k != .None {
			slot.err, slot.read_err = oerr_k, oerr_v
			return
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
		chunk_opts.allocator = lalloc
		ec := Rec_Emit_Ctx{slot = slot, coalesce = j.opts.coalesce_emit}
		local_idx := u64(0)
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		for {
			n := json.records_scan(&lr, j.dem, out_recs[:], docs[:], {}, lalloc)
			if n == 0 {
				break
			}
			for i in 0 ..< n {
				r_info := adjust_rec_offset(out_recs[i], base_off)
				if r_info.err != nil {
					local_idx += 1
					if !flush_rec_pending(&ec) {
						return
					}
					if _, aerr := append(&slot.events, Coarse_Event{kind = .Bad_Record, rec = r_info}); aerr != nil {
						slot.err, slot.read_err = .No_Memory, aerr
						return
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
								return
							}
							slot.err, slot.tainted = .Tainted, true
							return
						}
						if !flush_rec_pending(&ec) {
							return
						}
						if _, aerr := append(&slot.events, Coarse_Event{kind = .Tainted_Rec, rec = r_info, rec_idx = rec_idx}); aerr != nil {
							slot.err, slot.read_err = .No_Memory, aerr
							return
						}
						slot.tainted = true
						return
					}
					if perr != .None {
						if len(slot.events) > 0 && !flush_rec_pending(&ec) {
							return
						}
						slot.err = perr
						return
					}
					if !matched && !wrong {
						local_idx += 1
						slot.records += 1
						ec.pending_recs += 1
						continue
					}
					if wrong && j.opts.eval == nil {
						if len(slot.events) > 0 && !flush_rec_pending(&ec) {
							return
						}
						slot.err = .Failed
						return
					}
					wdoc, werr := json.build(raw, j.jspec, chunk_ro, lalloc)
					if werr != nil {
						if len(slot.events) > 0 && !flush_rec_pending(&ec) {
							return
						}
						slot.err = .No_Memory if is_alloc_err(werr) else .Read_Error
						slot.read_err = werr
						return
					}
					doc_val, built_whole = wdoc, true
					allow_fast = !wrong && j.cw.cmp.op != .None && j.opts.workers.merge == nil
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
							return
						}
						continue
					}
				}
				if j.opts.eval == nil {
					if len(slot.events) > 0 && !flush_rec_pending(&ec) {
						return
					}
					slot.err = .Unsupported
					return
				}
				if !has_wctx {
					if j.opts.workers.init != nil {
						wctx = j.opts.workers.init(j.opts.eval_ctx, chunk_idx, lalloc)
					}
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
					return
				}
				if eval_err == .Tainted {
					if slot.emitted_items > 0 {
						if len(slot.events) > 0 && !flush_rec_pending(&ec) {
							return
						}
						slot.err, slot.tainted = .Tainted, true
						return
					}
					slot.records -= 1
					ec.pending_recs -= 1
					if !flush_rec_pending(&ec) {
						return
					}
					if _, aerr := append(&slot.events, Coarse_Event{kind = .Tainted_Rec, rec = r_info, rec_idx = rec_idx}); aerr != nil {
						slot.err, slot.read_err = .No_Memory, aerr
						return
					}
					slot.tainted = true
					return
				}
				if eval_err != .None {
					if len(slot.events) > 0 && !flush_rec_pending(&ec) {
						return
					}
					slot.err = eval_err
					return
				}
			}
		}
		if len(slot.events) > 0 && !flush_rec_pending(&ec) {
			return
		}
		if lr.err != nil {
			err_v := adjust_err_offset(lr.err, base_off)
			slot.err = .No_Memory if is_alloc_err(err_v) else .Read_Error
			slot.read_err = err_v
		}
	}

	base_indices: [tape.MAX_RECORD_CHUNKS]u64
	for wave_chunks, _, wave_chunk_base in delim_wave_next(&wave) {
		wave_n := len(wave_chunks)
		if opts.need_record_index {
			compute_wave_base_indices(src, tf, wave_chunks, ro.runner, res.records, base_indices[:])
		}
		for k in 0 ..< wave_n {
			coarse_chunk_slot_reset(&slots[k], base_indices[k] if opts.need_record_index else 0)
		}
		job.chunks, job.wave_base = wave_chunks, wave_chunk_base
		tape.fan_each(ro.runner, wave_n, run_chunk, &job)
		defer release_coarse_slot_workers(slots[:wave_n], opts)

		if !drain_coarse_wave_slots(plan, dec, src, tf, ro, dem, clear_partial, cw != nil, wave_chunks, slots[:wave_n], opts, &res) {
			return res, true
		}
	}
	return res, true
}
