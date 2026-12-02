package engine

import "base:intrinsics"
import "base:runtime"
import "stury:json"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Coarse chunk-level parallel record execution for strict JSON `.Lines` / `.Seq` streams,
// with wave-bounded streaming output and optional pass-1 record-index counting.

@(private)
Coarse_Event_Kind :: enum u8 {
	Emit_Slice,
	Ack_Recs,
	Bad_Record,
	Tainted_Rec,
}

@(private)
Coarse_Event :: struct {
	kind:    Coarse_Event_Kind,
	off, sz: int,
	count:   u64,
	recs:    u64,
	rec_idx: u64,
	rec:     tape.Record,
}

@(private)
Coarse_Chunk_Slot :: struct {
	base_idx:          u64,
	out_buf:           [dynamic]u8,
	offs, lens:        [dynamic]int,
	events:            [dynamic]Coarse_Event,
	records:           u64,
	emitted_items:     u64,
	item_count:        u64,
	err:               Exec_Error,
	read_err:          tape.Error,
	write_err:         write.Error,
	tainted:           bool,
	read_err_fallback: bool,
}

@(private)
coarse_chunk_slot_destroy :: proc(s: ^Coarse_Chunk_Slot) {
	delete(s.out_buf)
	delete(s.offs)
	delete(s.lens)
	delete(s.events)
}

@(private)
slot_push_slice :: proc(slot: ^Coarse_Chunk_Slot, off, sz: int) -> bool {
	if _, a1 := append(&slot.offs, off); a1 != nil {
		slot.err, slot.read_err = .No_Memory, a1
		return false
	}
	if _, a2 := append(&slot.lens, sz); a2 != nil {
		pop(&slot.offs)
		slot.err, slot.read_err = .No_Memory, a2
		return false
	}
	return true
}

@(private)
coarse_chunk_slot_reset :: proc(s: ^Coarse_Chunk_Slot, base_idx := u64(0)) {
	s.base_idx = base_idx
	clear(&s.out_buf)
	clear(&s.offs)
	clear(&s.lens)
	clear(&s.events)
	s.records = 0
	s.emitted_items = 0
	s.item_count = 0
	s.err = .None
	s.read_err = nil
	s.write_err = nil
	s.tainted = false
	s.read_err_fallback = false
}

@(private)
emit_coarse_slot_buf :: proc(slot: ^Coarse_Chunk_Slot, coalesce: bool, emit: Emitter, res: ^Exec_Result) -> bool {
	if coalesce {
		if len(slot.out_buf) > 0 {
			if !emit_bytes(emit, slot.out_buf[:]) {
				res.err = .Stopped
				return false
			}
			res.emitted += slot.emitted_items
		}
		return true
	}
	for m in 0 ..< len(slot.offs) {
		if !emit_bytes(emit, slot.out_buf[slot.offs[m]:][:slot.lens[m]]) {
			res.err = .Stopped
			return false
		}
		res.emitted += 1
	}
	return true
}

@(private)
stack_or_heap_slice :: #force_inline proc(stack: []$T, n: int, alloc: runtime.Allocator) -> (s: []T, heap: []T, err: runtime.Allocator_Error) {
	if n <= len(stack) {
		return stack[:n], nil, nil
	}
	heap, err = make([]T, n, alloc)
	return heap, heap, err
}

@(private)
next_delim_wave_chunks :: proc(src: []u8, win_lo: u64, delim: u8, runner: ^tape.Runner, chunks: []tape.Record_Chunk) -> (win_hi: u64, wave_n: int) {
	win_hi = next_delim_wave(src, win_lo, delim, COARSE_WAVE_BYTES)
	wave_n = tape.cut_delim_chunks(src[:win_hi], win_lo, delim, runner, chunks)
	if wave_n < 2 {
		chunks[0] = {lo = win_lo, hi = win_hi, end_pos = win_hi}
		wave_n = 1
	}
	return
}

@(private = "file")
count_json_records_chunk :: proc "contextless" (src: []u8, lo, hi: u64, tf: tape.Framing) -> (count: u64) #no_bounds_check {
	base := raw_data(src)
	end := base[hi:]
	delim := u8('\n') if tf == .Lines else 0x1e
	for pos := lo; pos < hi; {
		p := u64(intrinsics.ptr_sub(kernel.skip_ws(base[pos:], end), base))
		if p >= hi {
			break
		}
		if tf == .Seq && src[p] == 0x1e {
			pos = p + 1
			continue
		}
		count += 1
		if i := kernel.index_byte(src[p:hi], delim); i >= 0 {
			pos = p + u64(i) + 1
		} else {
			break
		}
	}
	return
}

// Target byte budget per parallel streaming wave. Each wave cuts full per-thread chunk parallelism
// and flushes ordered results to the sink before the next wave begins, keeping peak memory bounded.
@(private)
COARSE_WAVE_BYTES :: 4 << 20

// Advances `pos` by approximately `wave_bytes` to the next `delim` boundary, merging any short tail
// (< wave_bytes / 2) into the current wave so every wave retains full chunk parallelism.
@(private)
next_delim_wave :: proc "contextless" (src: []u8, pos: u64, delim: u8, wave_bytes: u64) -> u64 {
	n := u64(len(src))
	if wave_bytes == 0 || n <= pos || n - pos <= wave_bytes + wave_bytes / 2 {
		return n
	}
	target := pos + wave_bytes
	if i := kernel.index_byte(src[target:], delim); i >= 0 {
		return target + u64(i) + 1
	}
	return n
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
	jspec, is_json := dec.spec.(json.Spec)
	if !is_json || jspec != .Json {
		return {}, false
	}
	delim := u8('\n') if tf == .Lines else 0x1e
	bom_len := u64(spell.bom_length(src))
	first_hi := next_delim_wave(src, bom_len, delim, COARSE_WAVE_BYTES)
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := tape.cut_delim_chunks(src[:first_hi], bom_len, delim, ro.runner, chunks[:])
	if nc < 2 {
		return {}, false
	}

	max_slots := nc if first_hi == u64(len(src)) else tape.MAX_RECORD_CHUNKS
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

	Count_Rec_Job :: struct {
		src:    []u8,
		tf:     tape.Framing,
		chunks: []tape.Record_Chunk,
		counts: []u64,
	}

	Coarse_Rec_Job :: struct {
		dec:            ^Decision,
		src:            []u8,
		tf:             tape.Framing,
		jspec:          json.Spec,
		ro:             tape.Options,
		dem:            ^tape.Demand,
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
		clear_partial = clear_partial,
		opts          = opts,
		slots         = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)

	Rec_Emit_Ctx :: struct {
		slot:          ^Coarse_Chunk_Slot,
		flushed:       int,
		pending_items: u64,
		pending_recs:  u64,
		coalesce:      bool,
	}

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
		init_cap := max(int(c.hi - c.lo) * (2 if j.opts.fast_json == .Pretty2 else 1), 256)
		if cap(slot.out_buf) < init_cap {
			if rerr := reserve(&slot.out_buf, init_cap); rerr != nil {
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

		wctx := j.opts.eval_ctx
		has_wctx := false
		defer if has_wctx && j.opts.workers.fini != nil {
			j.opts.workers.fini(j.opts.eval_ctx, chunk_idx, wctx)
		}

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
				if can_fast_json_doc(j.dec, &docs[i], j.opts.fast_json, j.opts) {
					off := len(slot.out_buf)
					if append_fast_json_doc(&slot.out_buf, &docs[i], j.opts.fast_json, true) {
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
				if !has_wctx {
					if j.opts.workers.init != nil {
						wctx = j.opts.workers.init(j.opts.eval_ctx, chunk_idx, lalloc)
					}
					has_wctx = true
				}
				doc_val := docs[i]
				if j.clear_partial && doc_val.partial != nil {
					doc_val.partial = nil
				}
				rec_idx := slot.base_idx + local_idx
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

	finish_serial_tail :: proc(dec: ^Decision, src: []u8, c: tape.Record_Chunk, start_pos: u64, tf: tape.Framing, ro: tape.Options, dem: ^tape.Demand, clear_partial: bool, opts: ^Exec_Options, res: ^Exec_Result) -> bool {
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

	base_indices: [tape.MAX_RECORD_CHUNKS]u64
	win_lo := bom_len
	win_hi := first_hi
	wave_idx := 0
	wave_chunk_base := 0
	for win_lo < u64(len(src)) {
		wave_n := nc
		if wave_idx > 0 {
			win_hi, wave_n = next_delim_wave_chunks(src, win_lo, delim, ro.runner, chunks[:])
		}
		if opts.need_record_index {
			cjob := Count_Rec_Job{src = src, tf = tf, chunks = chunks[:wave_n], counts = base_indices[:wave_n]}
			tape.fan_each(ro.runner, wave_n, proc(arg: rawptr, k: int) {
				j := (^Count_Rec_Job)(arg)
				j.counts[k] = count_json_records_chunk(j.src, j.chunks[k].lo, j.chunks[k].hi, j.tf)
			}, &cjob)
			running_idx := res.records
			for k in 0 ..< wave_n {
				cnt := base_indices[k]
				base_indices[k] = running_idx
				running_idx += cnt
			}
		}
		for k in 0 ..< wave_n {
			coarse_chunk_slot_reset(&slots[k], base_indices[k] if opts.need_record_index else 0)
		}
		job.chunks = chunks[:wave_n]
		job.wave_base = wave_chunk_base
		tape.fan_each(ro.runner, wave_n, run_chunk, &job)

		for k in 0 ..< wave_n {
			slot := &slots[k]
			if slot.err == .No_Memory {
				res.err, res.read_err = .No_Memory, slot.read_err
				return res, true
			}
			if len(slot.events) == 0 {
				res.records += slot.records
				if len(slot.out_buf) > 0 {
					if !emit_bytes(opts.emit, slot.out_buf[:]) {
						res.err = .Stopped
						return res, true
					}
					res.emitted += slot.emitted_items
				}
				if slot.err != .None {
					res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
					return res, true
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
							res.err = .Stopped
							return res, true
						}
						res.emitted += ev.count
					}
				case .Ack_Recs:
					res.records += ev.recs
				case .Bad_Record:
					if !handle_bad_record(opts, src, ev.rec, &res) {
						return res, true
					}
				case .Tainted_Rec:
					rec_idx := res.records
					res.records += 1
					raw := record_slice(src, ev.rec)
					if res.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) && can_build_single_record(dec, raw) {
						sub := exec_single_record_whole(dec, raw, make_record_meta(opts, rec_idx, ev.rec, raw), opts)
						merge_result(&res, sub)
						res.reran_whole = true
						if sub.err != .None {
							return res, true
						}
						tainted_reran, tainted_rec = true, ev.rec
					} else {
						res.err, res.tainted = .Tainted, true
						return res, true
					}
				}
			}
			if tainted_reran {
				if tainted_rec.hi < chunks[k].hi && !finish_serial_tail(dec, src, chunks[k], tainted_rec.hi, tf, ro, dem, clear_partial, opts, &res) {
					return res, true
				}
				continue
			}
			if slot.err != .None {
				res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
				return res, true
			}
		}
		win_lo = win_hi
		wave_chunk_base += wave_n
		wave_idx += 1
	}
	return res, true
}
