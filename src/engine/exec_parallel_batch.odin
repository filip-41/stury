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
	opts: ^Exec_Options,
	docs: []tape.Document = nil,
	rec_ro := tape.Options{},
	clear_partial := false,
	base_rec_idx := u64(0),
) -> Exec_Result {
	n := len(out_recs)
	threads := opts.runner.threads if (opts.runner != nil && opts.runner.threads > 0) else 0
	nw := min(n, threads + 1)
	slots, serr := coarse_slots_make(nw, opts.allocator, {})
	if serr != nil {
		return {err = .No_Memory, read_err = serr}
	}
	defer coarse_slots_destroy(slots, opts.allocator, opts)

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
		slots:          []Coarse_Chunk_Slot,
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
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		sb := &j.slots[k]
		coarse_chunk_slot_init_alloc(sb, lalloc)

		wctx := j.opts.eval_ctx
		if j.opts.workers.init != nil {
			wctx = j.opts.workers.init(j.opts.eval_ctx, k, lalloc)
			sb.wctx = wctx
			sb.wctx_idx = k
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
			ec := Coarse_Emit_Ctx{slot = sb, coalesce = false}
			ret_err := j.opts.eval(wctx, &doc_val, meta, Emitter{fn = coarse_emit_fn, data = &ec})
			if built_doc {
				tape.destroy(&doc_val)
				if j.build_use_arena {
					ops_build.worker_arena_reset(&arena)
				}
			}
			sb.records += 1
			if track_stats && len(sb.offs) > before_offs {
				local_matched += 1
			}
			if sb.err == .No_Memory || ret_err == .No_Memory {
				sb.err = .No_Memory
				return
			}
			if ret_err == .Stopped {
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

	res: Exec_Result
	track_stats := opts.stats != nil
	tot_nodes, tot_scanned, tot_matched: u64
	defer if track_stats {
		stats_flush(opts.stats, tot_nodes, tot_scanned, tot_matched, 0)
	}
	for k in 0 ..< nw {
		lo, hi := slice_bounds(k, nw, n)
		sb := &slots[k]
		if sb.err == .No_Memory {
			res.err, res.read_err = .No_Memory, sb.read_err
			return res
		}
		if !sb.need_serial {
			if !emit_coarse_slot_buf(sb, false, opts.emit, &res) {
				notify_worker_fallback(opts, opts.file_index, out_recs[lo].lo)
				return res
			}
			res.records += sb.records
			if track_stats {
				tot_nodes += slot_stats[k].nodes_built
				tot_scanned += sb.records
				tot_matched += slot_stats[k].matched
			}
			if opts.workers.merge != nil {
				if merr := merge_coarse_slot_worker(sb, opts); merr != .None {
					notify_worker_fallback(opts, opts.file_index, out_recs[lo].lo)
					res.err = merr
					return res
				}
			}
			if sb.err == .Stopped {
				if k + 1 < nw {
					next_lo, _ := slice_bounds(k + 1, nw, n)
					notify_worker_fallback(opts, opts.file_index, out_recs[next_lo].lo)
				}
				res.err = .Stopped
				return res
			}
			continue
		}

		// Discard failed/tainted slice's worker state when merging and replay `[lo ..< hi)` serially on parent.
		// When `workers.merge == nil` and `workers.init != nil`, `opts.eval_ctx` may be a parent template only,
		// so reuse the slot's initialized `sb.wctx` for serial replay before `defer release_coarse_slot_workers`.
		replay_opts := opts^
		if opts.workers.merge != nil {
			release_wctx(&sb.wctx, sb.wctx_idx, opts)
		} else if sb.wctx != nil {
			replay_opts.eval_ctx = sb.wctx
		}
		notify_worker_fallback(opts, opts.file_index, out_recs[lo].lo)
		if build_whole {
			w_ro := rec_ro
			w_ro.runner = nil
			if !eval_serial_whole_batch(dec, src, out_recs[lo:hi], w_ro, &replay_opts, &res, rec_idx_bias = base_rec_idx) {
				return res
			}
		} else if !eval_serial_batch(dec, src, out_recs[lo:hi], docs[lo:hi], clear_partial, false, nil, &replay_opts, &res, rec_idx_bias = base_rec_idx) {
			return res
		}
	}
	return res
}
