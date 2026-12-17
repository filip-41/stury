package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel speculative execution for `.Concatenated` CBOR sequences (RFC 8742) across `Options.runner`.
// Matches serial records, errors, order, `Records.index`, `Records.pos`, and `Budget` behavior.

@(private = "file")
CONCAT_VALIDATE_CHUNKS_PER_WORKER :: 6

// Validates a `.Concatenated` CBOR sequence in one speculative parallel pass across `r.opts.runner`, reconciling chunk
// boundaries in source order to preserve exact earliest-fault, `max_bytes`, `r.index`, and `r.pos` semantics.
@(private)
records_validate_parallel :: #force_no_inline proc(r: ^Records, $S: Spec, caller: runtime.Allocator) -> bool {
	n := u64(len(r.src))
	pos := r.pos
	rem := n - pos
	workers := min(r.opts.runner.threads, max(int) / CONCAT_VALIDATE_CHUNKS_PER_WORKER - 1) + 1
	min_bytes := max(tape.PARALLEL_RECORDS_FROM / 16, 1)
	nc := min(workers * CONCAT_VALIDATE_CHUNKS_PER_WORKER, int(min(rem / u64(min_bytes), u64(tape.MAX_RECORD_CHUNKS))))
	if nc < 2 {
		return false
	}

	hint := sample_concat_hint(r.src, pos, S)

	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, caller)
	alloc := hook.locked_allocator(&locked)

	Chunk :: struct {
		lo, end_pos: u64,
		count:       u64,
		fatal:       tape.Error,
		astray:      bool,
	}
	chunks: [tape.MAX_RECORD_CHUNKS]Chunk = ---

	Job :: struct {
		src:       []u8,
		pos:       u64,
		rem:       u64,
		nc:        int,
		hint:      Concat_Hint,
		opts:      Options,
		max_bytes: u64,
		alloc:     runtime.Allocator,
		chunks:    []Chunk,
		claim:     build.Worker_Cursor,
	}
	job := Job{
		src       = r.src,
		pos       = pos,
		rem       = rem,
		nc        = nc,
		hint      = hint,
		opts      = r.opts,
		max_bytes = r.max_bytes,
		alloc     = alloc,
		chunks    = chunks[:nc],
	}
	build.fan_workers(r.opts.runner, min(workers, nc), &job, proc(j: ^Job, _: int) {
		stack: [WALK_LEVELS]Level(S) = ---
		h: hook.No_Hooks
		regs: hook.Regs
		ctx := context
		w: Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
		base_depth := validate_concat_walk_init(&w, j.src, &h, stack[:], j.opts, j.alloc, &ctx)

		for {
			k, ok := build.worker_cursor_next(&j.claim, j.nc)
			if !ok {
				return
			}
			cut := j.pos + j.rem * u64(k) / u64(j.nc)
			stop := j.pos + j.rem * u64(k + 1) / u64(j.nc) if k + 1 < j.nc else u64(len(j.src))
			start := cut
			if k > 0 {
				start = guess_top_start(j.src, cut, stop, j.hint, S)
				if start == 0 {
					j.chunks[k] = {astray = true}
					continue
				}
			}
			cur := start
			count := u64(0)
			fatal := validate_concat_span(&w, stack[:], base_depth, &regs, &cur, stop, j.max_bytes, &count)
			j.chunks[k] = {lo = start, end_pos = cur, count = count, fatal = fatal}
		}
	})

	// Reconcile chunks in order; lazily initialize a main-thread Walk only if a gap or misguess needs serial repair.
	repair_stack: [WALK_LEVELS]Level(S) = ---
	repair_h: hook.No_Hooks
	repair_regs: hook.Regs
	repair_ctx := context
	repair_w: Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
	repair_base_depth := u64(0)
	repair_ready := false
	repair_to :: #force_inline proc(
		r: ^Records, target: u64, cur, total: ^u64,
		w: ^Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS),
		stack: []Level(S), h: ^hook.No_Hooks, regs: ^hook.Regs,
		ctx: ^runtime.Context, caller: runtime.Allocator,
		base_depth: ^u64, ready: ^bool,
	) -> bool {
		if !ready^ {
			base_depth^ = validate_concat_walk_init(w, r.src, h, stack, r.opts, caller, ctx)
			ready^ = true
		}
		if fatal := validate_concat_span(w, stack, base_depth^, regs, cur, target, r.max_bytes, total); fatal != nil {
			r.index += total^
			r.pos, r.err, r.at = cur^, fatal, .Done
			return false
		}
		return true
	}

	cur := pos
	total := u64(0)
	for k in 0 ..< nc {
		c := &chunks[k]
		stop := pos + rem * u64(k + 1) / u64(nc) if k + 1 < nc else n
		if !c.astray && cur <= c.lo {
			if cur < c.lo && !repair_to(r, c.lo, &cur, &total, &repair_w, repair_stack[:], &repair_h, &repair_regs, &repair_ctx, caller, &repair_base_depth, &repair_ready) {
				return true
			}
			if cur == c.lo {
				total += c.count
				cur = c.end_pos
				if c.fatal != nil {
					r.index += total
					r.pos, r.err, r.at = cur, c.fatal, .Done
					return true
				}
				continue
			}
		}
		if cur < stop && !repair_to(r, stop, &cur, &total, &repair_w, repair_stack[:], &repair_h, &repair_regs, &repair_ctx, caller, &repair_base_depth, &repair_ready) {
			return true
		}
	}
	r.index += total
	r.pos, r.at = cur, .Done
	return true
}

@(private)
validate_concat_walk_init :: #force_inline proc(
	w: ^Walk($S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS),
	src: []u8,
	h: ^hook.No_Hooks,
	stack: []Level(S),
	opts: Options,
	alloc: runtime.Allocator,
	ctx: ^runtime.Context,
) -> (base_depth: u64) {
	limit := min(tape.read_depth(opts), MAX_LEVELS)
	walk_init(w, src, h, raw_data(stack), limit, WALK_LEVELS, opts)
	w.allocator, w.ctx = alloc, ctx
	base_depth = min(w.limit, WALK_LEVELS)
	w.depth = base_depth
	return
}

@(private)
validate_concat_span :: #force_inline proc(
	w: ^Walk($S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS),
	stack: []Level(S),
	base_depth: u64,
	regs: ^hook.Regs,
	cur: ^u64,
	stop, max_bytes: u64,
	count: ^u64,
) -> (fatal: tape.Error) {
	for cur^ < stop {
		w.tolerated = false
		res := run(w, cur^, 0, 0, regs, hook.no_hook)
		if intrinsics.expect(w.owned, false) {
			hook.levels_free(w)
			w.stack, w.room, w.depth, w.owned = raw_data(stack), WALK_LEVELS, base_depth, false
		}
		if intrinsics.expect(u8(res) != 0, false) {
			_, fatal, _ = hook.walk_error(res, &RULES)
			return fatal
		}
		hi := u64(res) >> 16
		if intrinsics.expect(max_bytes != 0 && hi - cur^ > max_bytes, false) {
			return tape.Fault{at = cur^, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
		}
		cur^ = hi
		count^ += 1
	}
	return nil
}

// Parallel concat gate for `find` and `scan` (both enforce `budget.memory` per record; `validate` checks `budget.memory == 0` in `records.odin`).
@(private)
can_parallel_concat :: #force_inline proc "contextless" (r: ^Records, cap: int) -> bool {
	return r.framing == .Concatenated && build.can_parallel_records(r, cap)
}

@(private)
records_find_parallel :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	find_one :: #force_inline proc(lr: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read: tape.Read_Options, alloc: runtime.Allocator) -> int {
		return records_find_one(lr, path, out, answers, S, LAX, read, alloc)
	}
	return binary.records_find_concat_parallel(r, &FORMATS[S], path, out, answers, cap, S, read, caller, concat_plan_window_for(S), find_one)
}

@(private)
records_scan_parallel :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	scan_one :: #force_inline proc(lr: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read: tape.Read_Options, backing, batch_alloc: runtime.Allocator, lent: ^[]tape.Node) -> int {
		return records_scan_one(lr, demand, out, docs, S, LAX, read, backing, batch_alloc, true, lent)
	}
	when !LAX {
		whole_fast := r.opts.budget.memory == 0 && is_whole_root_demand(demand)
		whole_fn :: proc(src: []u8, opts: Options, max_bytes: u64, block: ^tape.Record_Block, blk_alloc, batch_alloc, scratch: runtime.Allocator, chunks: []tape.Record_Chunk, cursor: ^uint, out: []tape.Record, docs: []tape.Document) {
			records_scan_whole_chunks(src, opts, max_bytes, block, blk_alloc, batch_alloc, scratch, chunks, cursor, out, docs, S)
		}
		return binary.records_scan_concat_parallel(r, &FORMATS[S], demand, out, docs, cap, S, read, caller, concat_plan_window_for(S), whole_fast, scan_one, whole_fn)
	} else {
		return binary.records_scan_concat_parallel(r, &FORMATS[S], demand, out, docs, cap, S, read, caller, concat_plan_window_for(S), false, scan_one)
	}
}
