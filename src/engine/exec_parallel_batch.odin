package engine

import "base:runtime"
import "core:mem"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Slice-partitioned per-batch parallel record evaluation (both streaming and map-reduce merge).
// Allocates at most `threads + 1` worker slots per batch, preserving deterministic output order,
// cumulative taint guards (`prior_emitted + res.emitted == 0`), and exact serial replay on per-slice
// errors, bad records, or taints.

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
	return eval_record_batch_slice_par(dec, src, out_recs, docs, {}, clear_partial, base_rec_idx, prior_emitted, allow_taint_rerun, dsv_header_end, opts)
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
	return eval_record_batch_slice_par(dec, src, out_recs, nil, rec_ro, false, base_rec_idx, 0, false, 0, opts)
}

@(private = "file")
eval_record_batch_slice_par :: proc(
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

	Batch_Slot_Stats :: struct #align(tape.CACHE_LINE) {
		nodes_built: u64,
		matched:     u64,
	}
	slot_stats: []Batch_Slot_Stats
	if opts.stats != nil {
		sserr: runtime.Allocator_Error
		slot_stats, sserr = make([]Batch_Slot_Stats, nw, opts.allocator)
		if sserr != nil {
			return {err = .No_Memory, read_err = sserr}
		}
	}
	defer if slot_stats != nil {
		delete(slot_stats, opts.allocator)
	}

	Slice_Job :: struct {
		dec:            ^Decision,
		src:            []u8,
		out_recs:       []tape.Record,
		docs:           []tape.Document,
		rec_ro:         tape.Options,
		clear_partial:  bool,
		build_use_arena: bool,
		base_rec_idx:   u64,
		nw:             int,
		opts:           ^Exec_Options,
		slots:          []Slot_Buffer,
		slot_stats:     []Batch_Slot_Stats,
		alloc_wrap:     hook.Locked_Allocator,
		scratch_wrap:   hook.Locked_Allocator,
		locked_scratch: runtime.Allocator,
	}

	build_whole := docs == nil
	use_arena := build_whole && rec_ro.budget.memory == 0 && hook.allocator_has_free(opts.allocator)
	job := Slice_Job{
		dec             = dec,
		src             = src,
		out_recs        = out_recs,
		docs            = docs,
		rec_ro          = rec_ro,
		clear_partial   = clear_partial,
		build_use_arena = use_arena,
		base_rec_idx    = base_rec_idx,
		nw              = nw,
		opts            = opts,
		slots           = slots,
		slot_stats      = slot_stats,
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

		wctx := j.opts.eval_ctx
		if j.opts.workers.init != nil {
			wctx = j.opts.workers.init(j.opts.eval_ctx, k, lalloc)
			sb.wctx = wctx
		}

		track_stats := len(j.slot_stats) > 0
		local_nodes, local_matched: u64
		defer if track_stats {
			j.slot_stats[k] = {nodes_built = local_nodes, matched = local_matched}
		}

		arena: mem.Dynamic_Arena
		if j.build_use_arena {
			ops_build.worker_arena_init(&arena, lalloc)
		}
		defer if j.build_use_arena {
			mem.dynamic_arena_destroy(&arena)
		}
		doc_alloc := mem.dynamic_arena_allocator(&arena) if j.build_use_arena else lalloc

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
				w_ro := chunk_read_opts(j.rec_ro, j.locked_scratch, doc_alloc, j.build_use_arena)
				d, berr := build(raw, j.dec.spec, w_ro, doc_alloc)
				if berr != nil {
					if is_alloc_err(berr) {
						sb.err, sb.read_err = .No_Memory, berr
					} else {
						sb.need_serial = true
					}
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
			before_offs := len(sb.offs) if track_stats else 0
			if track_stats {
				local_nodes += u64(len(doc_val.nodes))
			}
			ret_err := j.opts.eval(wctx, &doc_val, meta, Emitter{fn = slot_emit_fn, data = sb})
			if built_doc {
				tape.destroy(&doc_val)
				if j.build_use_arena {
					ops_build.worker_arena_reset(&arena)
				}
			}
			sb.res.records += 1
			if track_stats && len(sb.offs) > before_offs {
				local_matched += 1
			}
			if sb.err == .No_Memory || ret_err == .No_Memory {
				sb.err = .No_Memory
				return
			}
			if ret_err == .Stopped || sb.err == .Stopped {
				sb.err = .Stopped
				return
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
	track_stats := opts.stats != nil
	tot_nodes, tot_scanned, tot_matched: u64
	defer if track_stats {
		stats_flush(opts.stats, tot_nodes, tot_scanned, tot_matched, 0)
	}
	for k in 0 ..< nw {
		lo, hi := slice_bounds(k, nw, n)
		if lo >= hi {
			continue
		}
		sb := &slots[k]
		if sb.err == .No_Memory {
			res.err, res.read_err = .No_Memory, sb.read_err
			return res
		}
		if !sb.need_serial {
			if !drain_slot_chunks(sb, opts.emit, &res) {
				notify_worker_fallback(opts, opts.file_index, out_recs[lo].lo)
				return res
			}
			res.records += sb.res.records
			if track_stats {
				tot_nodes += slot_stats[k].nodes_built
				tot_scanned += sb.res.records
				tot_matched += slot_stats[k].matched
			}
			if merr := merge_slot_worker(sb, k, opts); merr != .None {
				notify_worker_fallback(opts, opts.file_index, out_recs[lo].lo)
				res.err = merr
				return res
			}
			if sb.err == .Stopped {
				if k + 1 < nw {
					next_lo, _ := slice_bounds(k + 1, nw, n)
					if next_lo < n {
						notify_worker_fallback(opts, opts.file_index, out_recs[next_lo].lo)
					}
				}
				res.err = .Stopped
				return res
			}
			continue
		}

		// Discard failed/tainted slice's worker state when merging and replay `[lo ..< hi)` serially on parent.
		// When `workers.merge == nil` and `workers.init != nil`, `opts.eval_ctx` may be a parent template only,
		// so reuse the slot's initialized `sb.wctx` for serial replay before `defer release_slot_workers`.
		replay_opts := opts^
		if opts.workers.merge != nil {
			release_slot_worker(sb, k, opts)
		} else if sb.wctx != nil {
			replay_opts.eval_ctx = sb.wctx
		}
		notify_worker_fallback(opts, opts.file_index, out_recs[lo].lo)
		for i in lo ..< hi {
			r_info := out_recs[i]
			if r_info.err != nil {
				if !handle_bad_record(&replay_opts, src, r_info, &res) {
					return res
				}
				continue
			}
			raw := record_slice(src, r_info)
			meta := make_record_meta(&replay_opts, base_rec_idx + u64(i), r_info, raw)
			if build_whole {
				w_ro := rec_ro
				w_ro.runner = nil
				doc_val, berr := build(raw, dec.spec, w_ro, opts.allocator)
				if berr != nil {
					bad := r_info
					bad.err = adjust_err_offset(berr, r_info.lo)
					if !handle_bad_record(&replay_opts, src, bad, &res) {
						return res
					}
					continue
				}
				res.records += 1
				if track_stats {
					tot_nodes += u64(len(doc_val.nodes))
				}
				sub := eval_or_emit_doc(&doc_val, meta, &replay_opts)
				if track_stats {
					tot_scanned += 1
					if sub.emitted > 0 { tot_matched += 1 }
				}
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
			if track_stats {
				tot_nodes += u64(len(doc_val.nodes))
			}
			sub := eval_or_emit_doc(&doc_val, meta, &replay_opts)
			if track_stats {
				tot_scanned += 1
				if sub.emitted > 0 { tot_matched += 1 }
			}
			res.emitted += sub.emitted
			if sub.err == .Tainted {
				if allow_taint_rerun && (prior_emitted + res.emitted) == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
					if !clear_partial {
						res.err, res.tainted = .Tainted, true
						return res
					}
					if rsub, ok := rerun_record_whole(dec, src, dsv_header_end, raw, &dsv_row_buf, meta, &replay_opts); ok {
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
