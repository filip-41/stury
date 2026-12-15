package build

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Parallel batch runner for independent-record framings (`.Lines`, `.Seq`, DSV rows) over `Options.runner`.
// Guarantees identical records, errors, order, `Records.index`, `Records.pos`, and `Budget` behavior to serial runs,
// falling back to serial on `pieces != nil`, `runner == nil`, `at == .Done`, `quarantine != nil` (for find/scan),
// short inputs, or quote-parity drift (`astray`).

// Minimum records and output slots required to engage parallel find/scan fanout.
PARALLEL_MIN_RECORDS :: 64

// Reports whether `r` meets the common preconditions for parallel record execution over `cap` output slots.
@(require_results)
can_parallel_records :: #force_inline proc "contextless" (r: ^tape.Records, cap: int, min_cap := PARALLEL_MIN_RECORDS, allow_quarantine := false) -> bool {
	return r.opts.runner != nil && r.opts.runner.threads > 0 && r.opts.pieces == nil &&
		(allow_quarantine || r.quarantine == nil) && r.at != .Done &&
		cap >= min_cap && r.pos <= u64(len(r.src)) && u64(len(r.src)) - r.pos >= u64(tape.PARALLEL_RECORDS_FROM)
}

@(private = "file")
CACHE_LINE :: tape.CACHE_LINE
@(private = "file")
CACHE_MASK :: CACHE_LINE - 1

// A bad record captured by a parallel validate chunk, with exact cursor state right after it for partial-batch resume.
Bad_Entry :: struct {
	rec:         tape.Record,
	index_after: u64,
	pos_after:   u64,
}

// Cache-line-isolated atomic claim cursor embedded in parallel worker states.
Worker_Cursor :: struct {
	_cursor_pad: [CACHE_LINE]u8,
	cursor:      uint,
	_tail_pad:   [CACHE_LINE - size_of(uint)]u8,
}

// Atomically claims the next index below `limit` from `c`, returning `ok = false` once exhausted.
@(require_results)
worker_cursor_next :: #force_inline proc "contextless" (c: ^Worker_Cursor, limit: int) -> (int, bool) {
	k := int(intrinsics.atomic_add(&c.cursor, 1))
	return k, k < limit
}

// Cache-line-isolated per-chunk bad-record accumulator for parallel validate workers.
Bad_Slot :: struct #align(CACHE_LINE) {
	entries: [dynamic]Bad_Entry,
}

// Shared state handed to each parallel validate worker to claim and validate chunks in a loop.
Validate_Worker :: struct {
	chunks:  []tape.Record_Chunk,
	bads:    []Bad_Slot,
	max_bad: int,
	alloc:   runtime.Allocator,
	scratch: runtime.Allocator,
	claim:   Worker_Cursor,
}

// Shared state handed to each parallel find worker to claim and search chunks in a loop.
Find_Worker :: struct {
	chunks:  []tape.Record_Chunk,
	alloc:   runtime.Allocator,
	scratch: runtime.Allocator,
	claim:   Worker_Cursor,
}

// Shared state handed to each parallel scan worker to claim and scan chunks into its own `Worker_Record_Block`.
Scan_Worker :: struct {
	chunks:      []tape.Record_Chunk,
	blocks:      []tape.Worker_Record_Block,
	batch_alloc: runtime.Allocator,
	scratch:     runtime.Allocator,
	claim:       Worker_Cursor,
}

// Claims the next chunk index from `w`, returning `ok = false` once all chunks are claimed.
@(require_results)
validate_worker_next :: #force_inline proc "contextless" (w: ^Validate_Worker) -> (int, bool) { return worker_cursor_next(&w.claim, len(w.chunks)) }
@(require_results)
find_worker_next :: #force_inline proc "contextless" (w: ^Find_Worker) -> (int, bool) { return worker_cursor_next(&w.claim, len(w.chunks)) }
@(require_results)
scan_worker_next :: #force_inline proc "contextless" (w: ^Scan_Worker) -> (int, bool) { return worker_cursor_next(&w.claim, len(w.chunks)) }

@(private = "file")
Chunk_Job :: struct($Fn: typeid) {
	data:   rawptr,
	chunks: []tape.Record_Chunk,
	fn:     Fn,
}

WORKER_ARENA_BLOCK_SIZE :: 256 * 1024
WORKER_ARENA_OUT_BAND :: 64 * 1024
WORKER_ARENA_MAX_RETAIN :: 4
WORKER_BUF_RETAIN_CAP :: 4 << 20

// Clears `buf` while releasing buffers that grew beyond `cap_bytes` back to their allocator.
reset_buf_capped :: #force_inline proc(buf: ^[dynamic]$T, cap_bytes := WORKER_BUF_RETAIN_CAP) {
	if cap(buf^) * size_of(T) > cap_bytes {
		a := buf.allocator
		delete(buf^)
		buf^ = {}
		buf.allocator = a
	} else {
		clear(buf)
	}
}

worker_arena_init :: #force_inline proc(a: ^mem.Dynamic_Arena, backing: runtime.Allocator) {
	mem.dynamic_arena_init(a, backing, backing, WORKER_ARENA_BLOCK_SIZE, WORKER_ARENA_OUT_BAND, 16)
}

// Resets `a` between tasks while retaining up to `WORKER_ARENA_MAX_RETAIN` warm blocks per worker.
worker_arena_reset :: proc(a: ^mem.Dynamic_Arena) {
	mem.dynamic_arena_reset(a)
	for len(a.unused_blocks) > WORKER_ARENA_MAX_RETAIN {
		blk := pop(&a.unused_blocks)
		free(blk, a.block_allocator)
	}
}

// Runs `worker(job, wid)` once per participating thread (up to `max_workers`, each receiving a unique `wid` in
// `0 ..< max_workers`). Specializing on `$worker` gives `host.Pool` a distinct trampoline address per workload.
fan_workers :: #force_inline proc(runner: ^tape.Runner, max_workers: int, job: ^$J, $worker: proc(j: ^J, wid: int)) {
	threads := intrinsics.atomic_load_explicit(&runner.threads, .Relaxed) if runner != nil else 0
	if max_workers <= 1 || threads <= 0 || runner.start == nil || runner.finish == nil {
		worker(job, 0)
		return
	}
	Wrap :: struct {
		job:   ^J,
		limit: int,
		claim: Worker_Cursor,
	}
	run :: proc(arg: rawptr) {
		w := (^Wrap)(arg)
		if wid, ok := worker_cursor_next(&w.claim, w.limit); ok {
			worker(w.job, wid)
		}
	}
	w := Wrap{job = job, limit = max_workers}
	runner.start(runner.data, min(threads, max_workers - 1), run, &w)
	run(&w)
	runner.finish(runner.data)
}

// Wraps `r.opts.scratch` in `l` when set, reusing `alloc_wrap` when both share the same backing so parallel
// workers never guard one allocator with two mutexes.
@(private = "file", require_results)
locked_scratch_of :: proc "contextless" (r: ^tape.Records, alloc_wrap, l: ^hook.Locked_Allocator) -> runtime.Allocator {
	if r.opts.scratch.procedure == nil {
		return {}
	}
	if hook.same_backing(nil, r.opts.scratch, alloc_wrap.backing) {
		return hook.locked_allocator(alloc_wrap)
	}
	hook.locked_allocator_init(l, r.opts.scratch)
	return hook.locked_allocator(l)
}

// Optional coordinator callback invoked after chunk `k` finishes cleanly to repair any split-boundary state
// in place and return the next chunk index to consume (`handled = false` falls back serially from updated `r.pos`).
Repair_Split_Proc :: #type proc(r: ^tape.Records, out: []tape.Record, chunks: []tape.Record_Chunk, k: int, n: ^int, data: rawptr) -> (next_k: int, handled, stopped: bool)

// Validates `chunks` in parallel and merges bad records into `out` in source order. Returns `(n, done)` where `done`
// false means a chunk went `astray` or parallel preconditions were not met and the caller should finish serially from
// the updated `r.pos`.
@(require_results)
records_validate_chunks :: proc(r: ^tape.Records, out: []tape.Record, chunks: []tape.Record_Chunk, caller: runtime.Allocator, data: rawptr, run_worker: proc(data: rawptr, w: ^Validate_Worker), repair_split: Repair_Split_Proc = nil) -> (n: int, done: bool) {
	nc := len(chunks)
	if nc < 2 || nc > tape.MAX_RECORD_CHUNKS || len(out) == 0 || r.at == .Done || r.opts.pieces != nil || r.opts.runner == nil {
		return 0, false
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, caller)
	alloc := hook.locked_allocator(&locked)
	locked_scratch: hook.Locked_Allocator
	scratch := locked_scratch_of(r, &locked, &locked_scratch)
	bad_alloc := scratch
	if bad_alloc.procedure == nil {
		when ODIN_DEFAULT_TO_NIL_ALLOCATOR || ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
			bad_alloc = alloc
		} else {
			// Unset `Options.scratch` uses the default heap so parallel validate makes no allocations on `caller`.
			heap := runtime.Allocator{runtime.default_allocator_proc, nil}
			if hook.same_backing(nil, heap, locked.backing) {
				bad_alloc = alloc
			} else {
				hook.locked_allocator_init(&locked_scratch, heap)
				bad_alloc = hook.locked_allocator(&locked_scratch)
			}
		}
	}
	bads: [tape.MAX_RECORD_CHUNKS]Bad_Slot = ---
	for k in 0 ..< nc {
		bads[k] = {}
		bads[k].entries.allocator = bad_alloc
	}
	defer {
		for k in 0 ..< nc {
			delete(bads[k].entries)
		}
	}
	vw := Validate_Worker{
		chunks  = chunks,
		bads    = bads[:nc],
		max_bad = len(out),
		alloc   = alloc,
		scratch = scratch,
	}
	Job :: struct {
		data: rawptr,
		vw:   ^Validate_Worker,
		fn:   proc(data: rawptr, w: ^Validate_Worker),
	}
	job := Job{data = data, vw = &vw, fn = run_worker}
	workers := min(r.opts.runner.threads, nc - 1) + 1
	fan_workers(r.opts.runner, workers, &job, proc(j: ^Job, _: int) {
		j.fn(j.data, j.vw)
	})
	for k := 0; k < nc; {
		c := &chunks[k]
		if c.astray {
			r.pos = c.lo
			r.at = .Open
			return n, false
		}
		b := bads[k].entries[:]
		take := min(len(b), len(out) - n)
		base_index := r.index
		for entry in b[:take] {
			if !quarantine_record(r, entry.rec) {
				return n, true
			}
			out[n] = entry.rec
			n += 1
			r.index = base_index + entry.index_after
			r.pos = entry.pos_after
		}
		if n == len(out) {
			r.at = .Done if r.pos >= u64(len(r.src)) else .Open
			return n, true
		}
		r.index = base_index + c.count
		if c.lo < c.hi {
			r.pos = c.end_pos
		}
		if c.fatal != nil {
			records_stop(r, c.fatal)
			return n, true
		}
		if repair_split != nil {
			next_k, handled, stopped := repair_split(r, out, chunks, k, &n, data)
			if !handled {
				r.at = .Open
				return n, false
			}
			if stopped || n == len(out) || r.at == .Done {
				if n == len(out) && !stopped {
					r.at = .Done if r.pos >= u64(len(r.src)) else .Open
				}
				return n, true
			}
			k = next_k
			continue
		}
		k += 1
	}
	r.pos = u64(len(r.src))
	r.at = .Done
	return n, true
}

// Counts records per chunk in parallel and assigns output slots up to `limit`, returning false if below parallel floor
// or if parallel preconditions are not met.
@(private = "file", require_results)
plan_parallel_chunks :: proc(r: ^tape.Records, chunks: []tape.Record_Chunk, limit: int, data: rawptr, count_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int)) -> (active, total: int, ok: bool) {
	nc := len(chunks)
	if nc < 2 || nc > tape.MAX_RECORD_CHUNKS || limit < PARALLEL_MIN_RECORDS || r.at == .Done || r.opts.pieces != nil || r.quarantine != nil || r.opts.runner == nil {
		return 0, 0, false
	}
	Job :: Chunk_Job(proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int))
	cj := Job{data = data, chunks = chunks, fn = count_chunk}
	fan_job(r.opts.runner, nc, &cj, proc(j: ^Job, k: int) {
		j.fn(j.data, &j.chunks[k], k)
	})
	non_empty: int
	active, total, non_empty = plan_chunk_slots(chunks, limit)
	return active, total, non_empty >= 2 && total >= PARALLEL_MIN_RECORDS
}

// Estimates an end offset in `src[pos:]` covering `cap` delimited records (+25% initially, +6.25% once 64 records have
// set the running average) so small batches do not cut and count the entire remaining input. Snaps forward past `delim`
// (or returns `len(src)`).
@(private = "file", require_results)
delim_window_end :: proc "contextless" (src: []u8, pos: u64, delim: u8, cap: int, seen: u64) -> u64 #no_bounds_check {
	n := u64(len(src))
	if pos >= n || cap <= 0 {
		return n
	}
	rem := n - pos
	if u64(cap) >= rem / 2 {
		return n
	}
	avg: u64
	if seen >= 16 && pos > 0 {
		avg = max(pos / seen, 1)
	} else {
		limit := min(n, pos + 128 * 1024)
		base := raw_data(src)
		end := base[limit:]
		p := pos
		samples: u64
		for p < limit && samples < 16 {
			q := kernel.skip_ws(base[p:], end)
			p = u64(intrinsics.ptr_sub(q, base))
			if p >= limit {
				break
			}
			if delim == 0x1e && src[p] == 0x1e {
				p += 1
				continue
			}
			samples += 1
			i := kernel.index_byte(src[p:limit], delim)
			if i < 0 {
				p = limit
				break
			}
			p = p + u64(i) + 1
		}
		if samples == 0 {
			return n
		}
		avg = max((p - pos) / samples, 1)
	}
	if u64(cap) > rem / avg {
		return n
	}
	est := u64(cap) * avg
	pad := est / 16 if seen >= 64 else est / 4
	target := rem if est >= rem - pad else est + pad
	if target >= rem - rem / 4 {
		return n
	}
	hi := pos + target
	if i := kernel.index_byte(src[hi:], delim); i >= 0 {
		return hi + u64(i) + 1
	}
	return n
}

// Cuts a bounded window of `r.src[r.pos:]` covering ~`limit` records and plans parallel slots. Retries if the window
// underestimated (< `limit` records before EOF) or badly overestimated (chunk 0 alone fills `limit`), so small batches
// stay parallel without scanning the entire remaining input.
@(private = "file", require_results)
plan_bounded_chunks :: proc(r: ^tape.Records, delim: u8, limit: int, chunks: []tape.Record_Chunk, data: rawptr, cut_window: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int, count_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int)) -> (nc, active, total: int, ok: bool) {
	if limit < PARALLEL_MIN_RECORDS || r.at == .Done || r.opts.pieces != nil || r.quarantine != nil || r.opts.runner == nil {
		return 0, 0, 0, false
	}
	n := u64(len(r.src))
	win_end := delim_window_end(r.src, r.pos, delim, limit, r.index)
	for attempt in 0 ..< 3 {
		nc = cut_window(data, win_end, limit, chunks)
		if nc < 2 || nc > tape.MAX_RECORD_CHUNKS {
			// Window is too small to split into >= 2 chunks; stay serial for this batch instead of scanning
			// the entire remaining input (which goes quadratic on short-row inputs like CSV/NDJSON).
			return 0, 0, 0, false
		}
		active, total, ok = plan_parallel_chunks(r, chunks[:nc], limit, data, count_chunk)
		last_hi := chunks[nc - 1].hi
		if total < limit && last_hi < n {
			if attempt == 0 && total > 0 {
				span := last_hi - r.pos
				rem := n - r.pos
				est := rem if span > rem / u64(limit) * u64(total) || span > max(u64) / u64(limit) else span * u64(limit) / u64(total)
				next_span := rem if est >= rem - est / 2 else est + est / 2
				cand := min(r.pos + next_span, n)
				if cand <= win_end || cand >= n - rem / 4 {
					win_end = n
				} else if i := kernel.index_byte(r.src[cand:], delim); i >= 0 {
					win_end = cand + u64(i) + 1
				} else {
					win_end = n
				}
				continue
			}
			// Do not escalate to scanning the entire remaining file on a small bounded batch.
			return nc, active, total, ok
		}
		if !ok && attempt == 0 && chunks[0].count >= u64(limit) && chunks[0].hi < win_end && chunks[0].hi - chunks[0].lo >= u64(max(tape.PARALLEL_RECORDS_FROM / 8, 2)) {
			win_end = chunks[0].hi
			continue
		}
		return nc, active, total, ok
	}
	return 0, 0, 0, false
}

// Custom window planner callback for framings without a byte delimiter (e.g., `.Concatenated` CBOR).
// Populates `chunks[:nc]` with record-aligned `[lo, hi)`, `count`, `offset`, and `limit` covering up to `limit`
// records from `r.src[r.pos:]`, returning `(nc, active, total, ok)`.
Plan_Window :: #type proc(r: ^tape.Records, limit: int, chunks: []tape.Record_Chunk, data: rawptr) -> (nc, active, total: int, ok: bool)

@(private = "file", require_results)
plan_chunks :: proc(r: ^tape.Records, delim: u8, limit: int, chunks: []tape.Record_Chunk, data: rawptr, cut_window: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int, count_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int), plan_window: Plan_Window) -> (nc, active, total: int, ok: bool) {
	if plan_window != nil {
		if limit < PARALLEL_MIN_RECORDS || r.at == .Done || r.opts.pieces != nil || r.quarantine != nil || r.opts.runner == nil || r.opts.runner.threads <= 0 {
			return 0, 0, 0, false
		}
		nc, active, total, ok = plan_window(r, limit, chunks, data)
		if !ok || nc < 2 || nc > tape.MAX_RECORD_CHUNKS || active <= 0 || active > nc {
			return 0, 0, 0, false
		}
		return nc, active, total, true
	}
	if cut_window == nil || count_chunk == nil {
		return 0, 0, 0, false
	}
	return plan_bounded_chunks(r, delim, limit, chunks, data, cut_window, count_chunk)
}

// Runs `records_find` across a bounded window of `r.src[r.pos:]` in parallel, writing directly into `out` and
// `answers`. Returns `(n, done)` where `done` false means a chunk went `astray` or parallel preconditions were not met
// and the caller should finish the remaining slots serially from `r.pos`.
@(require_results)
records_find_chunks :: proc(r: ^tape.Records, format: ^tape.Format, path: []tape.Step, delim: u8, limit: int, caller: runtime.Allocator, data: rawptr, cut_window: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int, count_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int), run_worker: proc(data: rawptr, w: ^Find_Worker), plan_window: Plan_Window = nil) -> (n: int, done: bool) {
	if _, refused := find_path(format, r.opts, path); refused != nil {
		return 0, false
	}
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc, active, _, ok := plan_chunks(r, delim, limit, chunks[:], data, cut_window, count_chunk, plan_window)
	if !ok {
		return 0, false
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, caller)
	locked_scratch: hook.Locked_Allocator
	fw := Find_Worker{
		chunks  = chunks[:active],
		alloc   = hook.locked_allocator(&locked),
		scratch = locked_scratch_of(r, &locked, &locked_scratch),
	}
	Job :: struct {
		data: rawptr,
		fw:   ^Find_Worker,
		fn:   proc(data: rawptr, w: ^Find_Worker),
	}
	rj := Job{data = data, fw = &fw, fn = run_worker}
	saved_pos, saved_index, saved_at := r.pos, r.index, r.at
	workers := min(r.opts.runner.threads, active - 1) + 1
	fan_workers(r.opts.runner, workers, &rj, proc(j: ^Job, _: int) {
		j.fn(j.data, j.fw)
	})
	n, done = settle_chunk_slots(r, chunks[:active], active == nc && chunks[nc - 1].hi >= u64(len(r.src)))
	if !done {
		r.pos, r.index, r.at = saved_pos, saved_index, saved_at
		return 0, false
	}
	return n, true
}

@(private = "file")
SCAN_SLAB_OVERHEAD :: (SCAN_NODES * size_of(tape.Node) + 256 + CACHE_MASK) &~ CACHE_MASK

// Ensures `b.chunk` holds a single caller-thread slab large enough to carve across `workers` parallel scan workers,
// reusing `b.chunk` across batches whenever it already fits.
@(private = "file", require_results)
prepare_scan_slab :: proc(b: ^tape.Record_Block, demand: ^tape.Demand, workers, total: int, win_bytes: u64, backing: runtime.Allocator, whole_fast := false) -> []u8 {
	n_paths := max(len(demand.paths), 1)
	if workers <= 0 || total <= 0 || n_paths > (max(int) - 112) / 56 || workers > (max(int) - CACHE_LINE) / SCAN_SLAB_OVERHEAD {
		return b.chunk
	}
	per_rec := 112 + 56 * n_paths
	over := workers * SCAN_SLAB_OVERHEAD
	if total > (max(int) - over - CACHE_LINE) / per_rec {
		return b.chunk
	}
	body := total * per_rec
	max_body := u64(max(int) - over - CACHE_LINE)
	if whole_fast {
		// Whole-root binary nodes with dynamic work stealing need headroom per worker so no worker overflows into `Locked_Allocator`.
		whole_u := win_bytes * 2 + u64(total) * 64
		body = max(body, int(min(whole_u, max_body)))
	} else if len(demand.nodes) > 0 && .Whole in demand.nodes[0].flags {
		whole_u := win_bytes + win_bytes / 2
		body = max(body, int(min(whole_u, max_body)))
	}
	est := body + over
	prev := b.want + b.want / 8 if b.want <= max(int) - b.want / 8 - CACHE_LINE else max(int) - CACHE_LINE
	want := (max(est, prev) + CACHE_MASK) &~ CACHE_MASK
	if len(b.chunk) >= want && (uintptr(raw_data(b.chunk)) & uintptr(CACHE_MASK)) == 0 {
		return b.chunk
	}
	data, err := runtime.mem_alloc_non_zeroed(want, CACHE_LINE, backing)
	if err != nil || len(data) < want {
		if data != nil {
			runtime.mem_free_with_size(raw_data(data), len(data), backing)
		}
		return b.chunk
	}
	if b.chunk != nil {
		runtime.mem_free_with_size(raw_data(b.chunk), len(b.chunk), backing)
	}
	b.chunk, b.want = data, 0
	return b.chunk
}

// Carves cache-line-aligned disjoint slices of `slab` evenly across per-worker `blocks`.
@(private = "file")
carve_scan_slab :: proc "contextless" (slab: []u8, blocks: []tape.Worker_Record_Block) {
	w := len(blocks)
	if w <= 0 || len(slab) == 0 {
		return
	}
	base := uintptr(raw_data(slab))
	start := int(((base + uintptr(CACHE_MASK)) &~ uintptr(CACHE_MASK)) - base)
	if start >= len(slab) {
		return
	}
	slab_len := (len(slab) - start) &~ CACHE_MASK
	if slab_len < w * SCAN_SLAB_OVERHEAD {
		return
	}
	extra := slab_len - w * SCAN_SLAB_OVERHEAD
	each := (extra / w) &~ CACHE_MASK
	cursor := start
	for &b, i in blocks {
		share := SCAN_SLAB_OVERHEAD + (extra if i == w - 1 else each)
		b.chunk = slab[cursor : cursor + share]
		b.borrowed = true
		cursor += share
		extra -= each
	}
}

// Runs `records_scan` across a bounded window of `r.src[r.pos:]` in parallel, carving `r.block.chunk` across workers
// on the calling thread and adopting any overflow chunks into `r.block.outgrown` before returning.
// When `done == false` (`astray`), worker overflow chunks are freed, `docs` slots are zeroed, and `r.pos`/`r.index`/`r.at`
// are restored so the caller can rerun the entire batch serially from slot 0.
@(require_results)
records_scan_chunks :: proc(r: ^tape.Records, format: ^tape.Format, demand: ^tape.Demand, docs: []tape.Document, delim: u8, limit: int, caller: runtime.Allocator, data: rawptr, cut_window: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int, count_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int), run_worker: proc(data: rawptr, w: ^Scan_Worker, wid: int), plan_window: Plan_Window = nil, whole_fast := false) -> (n: int, done: bool) {
	if scan_refused(format, r.opts, demand) != nil {
		return 0, false
	}
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc, active, total, ok := plan_chunks(r, delim, limit, chunks[:], data, cut_window, count_chunk, plan_window)
	if !ok {
		return 0, false
	}
	saved_pos, saved_index, saved_at := r.pos, r.index, r.at
	batch_alloc := tape.record_block_batch(&r.block, caller)
	block_backing := r.block.backing
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, block_backing)
	backing := hook.locked_allocator(&locked)
	locked_scratch: hook.Locked_Allocator
	workers := min(r.opts.runner.threads, active - 1) + 1
	slab := prepare_scan_slab(&r.block, demand, workers, total, chunks[active - 1].hi - chunks[0].lo, block_backing, whole_fast)
	blocks: [tape.MAX_RECORD_CHUNKS]tape.Worker_Record_Block = ---
	for w in 0 ..< workers {
		blocks[w] = {block = {bump = {last = -1}, backing = backing}}
		blocks[w].outgrown.allocator = backing
	}
	carve_scan_slab(slab, blocks[:workers])
	sw := Scan_Worker{
		chunks      = chunks[:active],
		blocks      = blocks[:workers],
		batch_alloc = batch_alloc,
		scratch     = locked_scratch_of(r, &locked, &locked_scratch),
	}
	Job :: struct {
		data: rawptr,
		sw:   ^Scan_Worker,
		fn:   proc(data: rawptr, w: ^Scan_Worker, wid: int),
	}
	rj := Job{data = data, sw = &sw, fn = run_worker}
	fan_workers(r.opts.runner, workers, &rj, proc(j: ^Job, wid: int) {
		j.fn(j.data, j.sw, wid)
	})
	discard_workers :: proc(blocks: []tape.Worker_Record_Block, docs: []tape.Document, count: int, backing: runtime.Allocator) {
		for &b in blocks {
			if b.chunk != nil && !b.borrowed {
				runtime.mem_free_with_size(raw_data(b.chunk), len(b.chunk), backing)
			}
			for c in b.outgrown {
				runtime.mem_free_with_size(raw_data(c), len(c), backing)
			}
			delete(b.outgrown)
		}
		for i in 0 ..< min(count, len(docs)) {
			docs[i] = {}
		}
	}
	n, done = settle_chunk_slots(r, chunks[:active], active == nc && chunks[nc - 1].hi >= u64(len(r.src)))
	if !done {
		discard_workers(blocks[:workers], docs, total, block_backing)
		r.pos, r.index, r.at = saved_pos, saved_index, saved_at
		return 0, false
	}
	// Pre-reserve `r.block.outgrown` for any overflow chunks outside `slab` so an OOM never frees live Document memory.
	need_chunks := 0
	for &b in blocks[:workers] {
		need_chunks += int(b.chunk != nil && !b.borrowed) + len(b.outgrown)
	}
	want_chunks := len(r.block.outgrown) + need_chunks
	if need_chunks > 0 {
		if err := try_reserve(&r.block.outgrown, want_chunks, zero = true); err != nil {
			discard_workers(blocks[:workers], docs, total, block_backing)
			r.pos, r.index = saved_pos, saved_index
			records_stop(r, err)
			return 0, true
		}
		// Adopt overflow chunks into `r.block.outgrown` and record total bytes used so the next batch sizes one slab.
		for &b in blocks[:workers] {
			if b.chunk != nil && !b.borrowed {
				append(&r.block.outgrown, b.chunk)
			}
			for c in b.outgrown {
				append(&r.block.outgrown, c)
			}
			r.block.spent = max(int) if b.used > max(int) - r.block.spent else r.block.spent + b.used
			r.block.spent = max(int) if b.spent > max(int) - r.block.spent else r.block.spent + b.spent
			delete(b.outgrown)
		}
		if len(slab) > r.block.spent {
			r.block.spent = len(slab)
		}
	}
	return n, true
}

// Assigns `offset` and `limit` per chunk from `count`, stopping once `limit` slots are filled.
@(require_results)
plan_chunk_slots :: proc "contextless" (chunks: []tape.Record_Chunk, limit: int) -> (active, total, non_empty: int) {
	for &c, k in chunks {
		if total >= limit {
			break
		}
		take := int(min(c.count, u64(limit - total)))
		c.offset = total
		c.limit = take
		total += take
		non_empty += int(take > 0)
		active = k + 1
	}
	return
}

// Finalizes `r.index`, `r.pos`, and `r.at` after a parallel find/scan batch.
@(private = "file", require_results)
settle_chunk_slots :: proc "contextless" (r: ^tape.Records, chunks: []tape.Record_Chunk, reached_end: bool) -> (n: int, done: bool) {
	for c in chunks {
		if c.astray {
			r.pos = c.lo
			r.at = .Open
			return n, false
		}
		n += c.done
		r.index += u64(c.done)
		r.pos = c.hi if c.limit == 0 else c.end_pos
		if c.fatal != nil {
			records_stop(r, c.fatal)
			return n, true
		}
		if c.done < c.limit {
			// Stopped early inside this chunk.
			r.at = .Done if reached_end && r.pos >= u64(len(r.src)) else .Open
			return n, true
		}
	}
	if reached_end && r.pos >= u64(len(r.src)) {
		r.pos = u64(len(r.src))
		r.at = .Done
	} else {
		r.at = .Open
	}
	return n, true
}
