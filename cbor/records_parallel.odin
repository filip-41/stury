package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel speculative execution for `.Concatenated` CBOR sequences (RFC 8742) across `Options.runner`.
// Guarantees identical records, errors, order, `Records.index`, `Records.pos`, and `Budget` behavior to serial runs.

@(private = "file")
CONCAT_VALIDATE_CHUNKS_PER_WORKER :: 6

// Runs `task(job, k)` for `k in 0 ..< count` across `runner`'s threads and the calling thread.
@(private)
concat_fan_job :: #force_inline proc(runner: ^tape.Runner, count: int, job: rawptr, $task: proc(j: rawptr, k: int)) {
	tape.fan_each(runner, count, task, job)
}

// Validates a `.Concatenated` CBOR sequence in one speculative parallel pass across `r.opts.runner`, reconciling chunk
// boundaries in source order to preserve exact earliest-fault, `max_bytes`, `r.index`, and `r.pos` semantics.
@(private)
records_validate_parallel :: #force_no_inline proc(r: ^Records, $S: Spec, caller: runtime.Allocator) -> bool {
	n := u64(len(r.src))
	pos := r.pos
	rem := n - pos
	workers := min(r.opts.runner.threads, max(int) / CONCAT_VALIDATE_CHUNKS_PER_WORKER - 1) + 1
	min_bytes := max(tape.PARALLEL_RECORDS_FROM / 16, 1)
	nc := min(workers * CONCAT_VALIDATE_CHUNKS_PER_WORKER, int(rem) / min_bytes, tape.MAX_RECORD_CHUNKS)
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
		limit := min(tape.read_depth(j.opts), MAX_LEVELS)
		walk_init(&w, j.src, &h, raw_data(stack[:]), limit, WALK_LEVELS, j.opts)
		w.allocator, w.ctx = j.alloc, &ctx
		base_depth := min(w.limit, WALK_LEVELS)
		w.depth = base_depth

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
			fatal: tape.Error
			for cur < stop {
				w.tolerated = false
				res := run(&w, cur, 0, 0, &regs, hook.no_hook)
				if intrinsics.expect(w.owned, false) {
					hook.levels_free(&w)
					w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
				}
				if intrinsics.expect(u8(res) != 0, false) {
					_, fatal, _ = hook.walk_error(res, &RULES)
					break
				}
				hi := u64(res) >> 16
				if intrinsics.expect(j.max_bytes != 0 && hi - cur > j.max_bytes, false) {
					fatal = tape.Fault{at = cur, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
					break
				}
				cur = hi
				count += 1
			}
			j.chunks[k] = {lo = start, end_pos = cur, count = count, fatal = fatal}
		}
	})

	// Reconcile chunks in order; lazily initialize a main-thread Walk only if a gap or misguess needs serial repair.
	repair_stack: [WALK_LEVELS]Level(S) = ---
	repair_h: hook.No_Hooks
	repair_regs: hook.Regs
	repair_ctx := context
	repair_w: Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
	repair_ready := false
	repair_limit := min(tape.read_depth(r.opts), MAX_LEVELS)
	repair_base_depth := min(repair_limit, WALK_LEVELS)

	validate_gap :: #force_inline proc(
		r: ^Records, cur: ^u64, target: u64, total: ^u64,
		w: ^Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS),
		stack: ^[WALK_LEVELS]Level(S), h: ^hook.No_Hooks, regs: ^hook.Regs,
		ctx: ^runtime.Context, caller: runtime.Allocator,
		limit, base_depth: u64, ready: ^bool,
	) -> bool {
		if !ready^ {
			walk_init(w, r.src, h, raw_data(stack[:]), limit, WALK_LEVELS, r.opts)
			w.allocator, w.ctx, w.depth = caller, ctx, base_depth
			ready^ = true
		}
		for cur^ < target {
			w.tolerated = false
			res := run(w, cur^, 0, 0, regs, hook.no_hook)
			if intrinsics.expect(w.owned, false) {
				hook.levels_free(w)
				w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
			}
			if intrinsics.expect(u8(res) != 0, false) {
				_, r.err, _ = hook.walk_error(res, &RULES)
				r.index += total^
				r.pos, r.at = cur^, .Done
				return false
			}
			hi := u64(res) >> 16
			if intrinsics.expect(r.max_bytes != 0 && hi - cur^ > r.max_bytes, false) {
				r.err = tape.Fault{at = cur^, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
				r.index += total^
				r.pos, r.at = cur^, .Done
				return false
			}
			cur^ = hi
			total^ += 1
		}
		return true
	}

	cur := pos
	total := u64(0)
	for k in 0 ..< nc {
		c := &chunks[k]
		stop := pos + rem * u64(k + 1) / u64(nc) if k + 1 < nc else n
		if !c.astray && cur <= c.lo {
			if cur < c.lo {
				if !validate_gap(r, &cur, c.lo, &total, &repair_w, &repair_stack, &repair_h, &repair_regs, &repair_ctx, caller, repair_limit, repair_base_depth, &repair_ready) {
					return true
				}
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
		if cur < stop {
			if !validate_gap(r, &cur, stop, &total, &repair_w, &repair_stack, &repair_h, &repair_regs, &repair_ctx, caller, repair_limit, repair_base_depth, &repair_ready) {
				return true
			}
		}
	}
	r.index += total
	r.pos, r.at = cur, .Done
	return true
}

// Per-call metadata copied by value for parallel `.Concatenated` find/scan chunks.
@(private = "file")
Concat_Chunk_Ctx :: struct {
	src:       []u8,
	opts:      Options,
	max_bytes: u64,
}

@(private)
can_parallel_concat :: #force_inline proc "contextless" (r: ^Records, cap: int) -> bool {
	return r.framing == .Concatenated && build.can_parallel_records(r, cap)
}

@(private = "file")
concat_prepare_local :: #force_inline proc "contextless" (lr: ^Records, ctx: Concat_Chunk_Ctx, chunk: ^tape.Record_Chunk, $S: Spec, scratch: runtime.Allocator) {
	lr.records = {
		src       = ctx.src[:chunk.hi],
		opts      = ctx.opts,
		framing   = .Concatenated,
		pos       = chunk.lo,
		at        = .Open,
		max_bytes = ctx.max_bytes,
	}
	lr.opts.runner = nil
	lr.opts.scratch = scratch
	lr.spec = S
	lr.steps = tape.read_steps(lr.opts)
	lr.took = false
	lr.frame = {}
	lr.next = {}
}

@(private)
records_find_parallel :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	Find_Data :: struct {
		ctx:     Concat_Chunk_Ctx,
		path:    []tape.Step,
		out:     []tape.Record,
		answers: []tape.Span_Answer,
		read:    tape.Read_Options,
	}
	run_worker :: proc(data: rawptr, fw: ^build.Find_Worker) {
		d := (^Find_Data)(data)
		lr: Records = ---
		for {
			k, ok := build.find_worker_next(fw)
			if !ok {
				return
			}
			chunk := &fw.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			concat_prepare_local(&lr, d.ctx, chunk, S, fw.scratch)
			chunk.done = records_find_one(&lr, d.path, d.out[chunk.offset:][:chunk.limit], d.answers[chunk.offset:][:chunk.limit], S, LAX, d.read, fw.alloc)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
	}
	fd := Find_Data{
		ctx     = {src = r.src, opts = r.opts, max_bytes = r.max_bytes},
		path    = path,
		out     = out,
		answers = answers,
		read    = read,
	}
	return build.records_find_chunks(r, &FORMATS[S], path, 0, cap, caller, &fd, nil, nil, run_worker, concat_plan_window_for(S))
}

@(private)
records_scan_parallel :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	whole_fast := false
	when !LAX {
		whole_fast = r.opts.budget.memory == 0 && is_whole_root_demand(demand)
	}
	Scan_Data :: struct {
		ctx:        Concat_Chunk_Ctx,
		demand:     ^tape.Demand,
		out:        []tape.Record,
		docs:       []tape.Document,
		read:       tape.Read_Options,
		whole_fast: bool,
	}
	run_worker :: proc(data: rawptr, sw: ^build.Scan_Worker, wid: int) {
		d := (^Scan_Data)(data)
		block := &sw.blocks[wid]
		if d.whole_fast {
			when !LAX {
				opts := d.ctx.opts
				opts.runner = nil
				opts.scratch = sw.scratch
				scratch := sw.scratch if sw.scratch.procedure != nil else block.backing
				blk_alloc := tape.record_block_allocator(block)
				records_scan_whole_chunks(
					d.ctx.src, opts, d.ctx.max_bytes, block, blk_alloc, sw.batch_alloc, scratch,
					sw.chunks, &sw.claim.cursor, d.out, d.docs, S,
				)
				return
			}
		}
		lr: Records = ---
		inited := false
		lent: []tape.Node
		for {
			k, ok := build.scan_worker_next(sw)
			if !ok {
				break
			}
			chunk := &sw.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			saved_block := lr.block if inited else block^
			concat_prepare_local(&lr, d.ctx, chunk, S, sw.scratch)
			lr.block = saved_block
			inited = true
			chunk.done = records_scan_one(&lr, d.demand, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], S, LAX, d.read, block.backing, sw.batch_alloc, true, &lent)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
		if inited {
			block^ = lr.block
		}
	}
	sd := Scan_Data{
		ctx        = {src = r.src, opts = r.opts, max_bytes = r.max_bytes},
		demand     = demand,
		out        = out,
		docs       = docs,
		read       = read,
		whole_fast = whole_fast,
	}
	return build.records_scan_chunks(r, &FORMATS[S], demand, docs, 0, cap, caller, &sd, nil, nil, run_worker, concat_plan_window_for(S), whole_fast)
}
