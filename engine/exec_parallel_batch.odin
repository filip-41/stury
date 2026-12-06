package engine

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Per-batch parallel record evaluation (per-record fan-out and slice-partitioned map-reduce merge).
// Preserves strict deterministic output order, cumulative taint guards (`prior_emitted + res.emitted == 0`),
// and exact serial replay on per-slice errors/taints under `workers.merge`.

// Evaluates a batch of records across worker threads (either pre-scanned `docs` or built whole when `docs == nil`).
@(private = "file")
eval_record_batch_par_impl :: proc(
	dec: ^Decision,
	src: []u8,
	out_recs: []tape.Record,
	docs: []tape.Document,
	rec_ro: tape.Options,
	clear_partial: bool,
	base_rec_idx: u64,
	prior_emitted: u64,
	allow_taint_rerun: bool,
	dsv_header_end: u64,
	opts: ^Exec_Options,
) -> Exec_Result {
	n := len(out_recs)
	if n == 0 {
		return {}
	}
	if opts.workers.merge != nil {
		return eval_record_batch_merge_par(dec, src, out_recs, docs, rec_ro, clear_partial, base_rec_idx, prior_emitted, allow_taint_rerun, dsv_header_end, opts)
	}
	slots, serr := make([]Slot_Buffer, n, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}
	}
	defer {
		for &s in slots {
			slot_buffer_destroy(&s)
		}
		delete(slots, opts.allocator)
	}

	Batch_Job :: struct {
		dec:            ^Decision,
		src:            []u8,
		out_recs:       []tape.Record,
		docs:           []tape.Document,
		rec_ro:         tape.Options,
		clear_partial:  bool,
		base_rec_idx:   u64,
		opts:           ^Exec_Options,
		slots:          []Slot_Buffer,
		alloc_wrap:     hook.Locked_Allocator,
		scratch_wrap:   hook.Locked_Allocator,
		locked_scratch: runtime.Allocator,
	}

	build_whole := docs == nil
	job := Batch_Job{
		dec           = dec,
		src           = src,
		out_recs      = out_recs,
		docs          = docs,
		rec_ro        = rec_ro,
		clear_partial = clear_partial,
		base_rec_idx  = base_rec_idx,
		opts          = opts,
		slots         = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	if build_whole {
		job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, rec_ro.scratch)
	}

	worker_fn :: proc(arg: rawptr, k: int) {
		j := (^Batch_Job)(arg)
		r_info := j.out_recs[k]
		if r_info.err != nil {
			return
		}
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		sb := &j.slots[k]
		slot_buffer_init_alloc(sb, lalloc)

		raw := record_slice(j.src, r_info)
		doc_val: tape.Document
		built_doc := false
		if j.docs == nil {
			w_ro := j.rec_ro
			w_ro.runner = nil
			if j.locked_scratch.procedure != nil {
				w_ro.scratch = j.locked_scratch
			}
			d, berr := build(raw, j.dec.spec, w_ro, lalloc)
			if berr != nil {
				sb.err = .No_Memory if is_alloc_err(berr) else .Read_Error
				sb.read_err = berr
				return
			}
			doc_val, built_doc = d, true
		} else {
			doc_val = j.docs[k]
			if j.clear_partial && doc_val.partial != nil {
				doc_val.partial = nil
			}
		}
		defer if built_doc {
			tape.destroy(&doc_val)
		}

		wctx := j.opts.workers.init(j.opts.eval_ctx, k, lalloc) if j.opts.workers.init != nil else j.opts.eval_ctx
		defer if j.opts.workers.fini != nil {
			j.opts.workers.fini(j.opts.eval_ctx, k, wctx)
		}

		meta := make_record_meta(j.opts, j.base_rec_idx + u64(k), r_info, raw)
		ret_err := j.opts.eval(wctx, &doc_val, meta, Emitter{fn = slot_emit_fn, data = sb})
		if sb.err == .None {
			sb.err = ret_err
		}
		if sb.err == .Tainted {
			sb.tainted = true
		}
	}

	tape.fan_each(opts.runner, n, worker_fn, &job)

	dsv_row_buf: [dynamic]u8
	dsv_row_buf.allocator = opts.allocator
	defer delete(dsv_row_buf)

	res: Exec_Result
	for i in 0 ..< n {
		r_info := out_recs[i]
		if r_info.err != nil {
			if !handle_bad_record(opts, src, r_info, &res) {
				return res
			}
			continue
		}
		sb := &slots[i]
		if sb.err == .No_Memory {
			res.err, res.read_err = .No_Memory, sb.read_err
			return res
		}
		if build_whole && sb.err == .Read_Error && sb.read_err != nil {
			bad := r_info
			bad.err = sb.read_err
			if !handle_bad_record(opts, src, bad, &res) {
				return res
			}
			continue
		}
		raw := record_slice(src, r_info)
		res.records += 1
		if !build_whole && sb.tainted {
			if allow_taint_rerun && (prior_emitted + res.emitted) == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
				meta := make_record_meta(opts, base_rec_idx + u64(i), r_info, raw)
				if sub, ok := rerun_record_whole(dec, src, dsv_header_end, raw, &dsv_row_buf, meta, opts); ok {
					merge_result(&res, sub)
					res.reran_whole = true
					if sub.err != .None {
						return res
					}
					continue
				}
			}
			res.err, res.tainted = .Tainted, true
			return res
		}
		if !drain_slot_chunks(sb, opts.emit, &res) {
			return res
		}
		if sb.err != .None {
			res.err, res.read_err, res.write_err = sb.err, sb.read_err, sb.write_err
			return res
		}
	}
	return res
}

@(private)
eval_record_batch_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	out_recs: []tape.Record,
	docs: []tape.Document,
	clear_partial: bool,
	base_rec_idx: u64,
	prior_emitted: u64,
	allow_taint_rerun: bool,
	dsv_header_end: u64,
	opts: ^Exec_Options,
) -> Exec_Result {
	return eval_record_batch_par_impl(dec, src, out_recs, docs, {}, clear_partial, base_rec_idx, prior_emitted, allow_taint_rerun, dsv_header_end, opts)
}

@(private)
eval_record_batch_whole_parallel :: proc(
	dec: ^Decision,
	src: []u8,
	out_recs: []tape.Record,
	rec_ro: tape.Options,
	base_rec_idx: u64,
	opts: ^Exec_Options,
) -> Exec_Result {
	return eval_record_batch_par_impl(dec, src, out_recs, nil, rec_ro, false, base_rec_idx, 0, false, 0, opts)
}

// Slice-partitioned parallel batch execution for reducing queries (`workers.merge != nil`).
// Allocates at most `threads + 1` workers, accumulates per-slice state, and merges in exact slice order;
// any slice hitting a bad record, taint, or error falls back to exact serial execution over that slice.
@(private = "file")
eval_record_batch_merge_par :: proc(
	dec: ^Decision,
	src: []u8,
	out_recs: []tape.Record,
	docs: []tape.Document,
	rec_ro: tape.Options,
	clear_partial: bool,
	base_rec_idx: u64,
	prior_emitted: u64,
	allow_taint_rerun: bool,
	dsv_header_end: u64,
	opts: ^Exec_Options,
) -> Exec_Result {
	n := len(out_recs)
	if n == 0 {
		return {}
	}
	threads := opts.runner.threads if (opts.runner != nil && opts.runner.threads > 0) else 0
	nw := min(n, threads + 1)
	slots, serr := make([]Slot_Buffer, nw, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}
	}
	defer {
		for &s in slots {
			slot_buffer_destroy(&s)
		}
		delete(slots, opts.allocator)
	}

	Slice_Job :: struct {
		dec:            ^Decision,
		src:            []u8,
		out_recs:       []tape.Record,
		docs:           []tape.Document,
		rec_ro:         tape.Options,
		clear_partial:  bool,
		base_rec_idx:   u64,
		nw:             int,
		opts:           ^Exec_Options,
		slots:          []Slot_Buffer,
		alloc_wrap:     hook.Locked_Allocator,
		scratch_wrap:   hook.Locked_Allocator,
		locked_scratch: runtime.Allocator,
	}

	build_whole := docs == nil
	job := Slice_Job{
		dec           = dec,
		src           = src,
		out_recs      = out_recs,
		docs          = docs,
		rec_ro        = rec_ro,
		clear_partial = clear_partial,
		base_rec_idx  = base_rec_idx,
		nw            = nw,
		opts          = opts,
		slots         = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	if build_whole {
		job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, rec_ro.scratch)
	}

	slice_bounds :: #force_inline proc "contextless" (k, nw, n: int) -> (lo, hi: int) {
		lo = int((i64(k) * i64(n)) / i64(nw))
		hi = int((i64(k + 1) * i64(n)) / i64(nw))
		return
	}

	slice_worker :: proc(arg: rawptr, k: int) {
		j := (^Slice_Job)(arg)
		lo, hi := slice_bounds(k, j.nw, len(j.out_recs))
		if lo >= hi {
			return
		}
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		sb := &j.slots[k]
		slot_buffer_init_alloc(sb, lalloc)

		wctx := j.opts.workers.init(j.opts.eval_ctx, k, lalloc) if j.opts.workers.init != nil else j.opts.eval_ctx
		sb.wctx = wctx

		for i in lo ..< hi {
			r_info := j.out_recs[i]
			if r_info.err != nil {
				sb.need_serial = true
				return
			}
			raw := record_slice(j.src, r_info)
			doc_val: tape.Document
			built_doc := false
			if j.docs == nil {
				w_ro := j.rec_ro
				w_ro.runner = nil
				if j.locked_scratch.procedure != nil {
					w_ro.scratch = j.locked_scratch
				}
				d, berr := build(raw, j.dec.spec, w_ro, lalloc)
				if berr != nil {
					sb.need_serial = true
					return
				}
				doc_val, built_doc = d, true
			} else {
				doc_val = j.docs[i]
				if j.clear_partial && doc_val.partial != nil {
					doc_val.partial = nil
				}
			}
			meta := make_record_meta(j.opts, j.base_rec_idx + u64(i), r_info, raw)
			ret_err := j.opts.eval(wctx, &doc_val, meta, Emitter{fn = slot_emit_fn, data = sb})
			if built_doc {
				tape.destroy(&doc_val)
			}
			if ret_err != .None || sb.err != .None {
				sb.need_serial = true
				return
			}
		}
	}

	tape.fan_each(opts.runner, nw, slice_worker, &job)
	defer release_slot_workers(slots, opts)

	dsv_row_buf: [dynamic]u8
	dsv_row_buf.allocator = opts.allocator
	defer delete(dsv_row_buf)

	res: Exec_Result
	for k in 0 ..< nw {
		lo, hi := slice_bounds(k, nw, n)
		if lo >= hi {
			continue
		}
		sb := &slots[k]
		if !sb.need_serial {
			if !drain_slot_chunks(sb, opts.emit, &res) {
				notify_worker_fallback(opts, opts.file_index, out_recs[lo].lo)
				return res
			}
			res.records += u64(hi - lo)
			if merr := merge_slot_worker(sb, k, opts); merr != .None {
				notify_worker_fallback(opts, opts.file_index, out_recs[lo].lo)
				res.err = merr
				return res
			}
			continue
		}

		// Discard failed/tainted slice's worker state and replay `[lo ..< hi)` serially on parent.
		release_slot_worker(sb, k, opts)
		notify_worker_fallback(opts, opts.file_index, out_recs[lo].lo)
		for i in lo ..< hi {
			r_info := out_recs[i]
			if r_info.err != nil {
				if !handle_bad_record(opts, src, r_info, &res) {
					return res
				}
				continue
			}
			raw := record_slice(src, r_info)
			meta := make_record_meta(opts, base_rec_idx + u64(i), r_info, raw)
			if build_whole {
				w_ro := rec_ro
				w_ro.runner = nil
				doc_val, berr := build(raw, dec.spec, w_ro, opts.allocator)
				if berr != nil {
					bad := r_info
					bad.err = berr
					if !handle_bad_record(opts, src, bad, &res) {
						return res
					}
					continue
				}
				res.records += 1
				sub := eval_or_emit_doc(&doc_val, meta, opts)
				tape.destroy(&doc_val)
				merge_result(&res, sub)
				if sub.err != .None {
					return res
				}
				continue
			}
			res.records += 1
			doc_val := docs[i]
			if clear_partial && doc_val.partial != nil {
				doc_val.partial = nil
			}
			sub := eval_or_emit_doc(&doc_val, meta, opts)
			res.emitted += sub.emitted
			if sub.err == .Tainted {
				if allow_taint_rerun && (prior_emitted + res.emitted) == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
					if rsub, ok := rerun_record_whole(dec, src, dsv_header_end, raw, &dsv_row_buf, meta, opts); ok {
						merge_result(&res, rsub)
						res.reran_whole = true
						if rsub.err != .None {
							return res
						}
						continue
					}
				}
				res.err, res.tainted = .Tainted, true
				return res
			}
			if sub.err != .None {
				res.err, res.read_err, res.write_err = sub.err, sub.read_err, sub.write_err
				return res
			}
		}
	}
	return res
}
