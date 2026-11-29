package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Parallel batch runner for independent-record framings (`.Lines`, `.Seq`, DSV rows) over `Options.runner`.
// Guarantees identical records, errors, order, `Records.index`, `Records.pos`, and `Budget` behavior to serial runs,
// falling back to serial on `pieces != nil`, `runner == nil`, `at == .Done`, `quarantine != nil` (for find/scan),
// short inputs, or quote-parity drift (`astray`).

// Minimum records and output slots required to engage parallel find/scan fanout.
@(private = "file")
PARALLEL_MIN_RECORDS :: 64

// A bad record captured by a parallel validate chunk, with exact cursor state right after it for partial-batch resume.
Bad_Entry :: struct {
	rec:         tape.Record,
	index_after: u64,
	pos_after:   u64,
}

@(private = "file")
Chunk_Job :: struct($Fn: typeid) {
	data:    rawptr,
	chunks:  []tape.Record_Chunk,
	alloc:   runtime.Allocator,
	scratch: runtime.Allocator,
	bads:    [][dynamic]Bad_Entry,
	blocks:  []tape.Record_Block,
	max_bad: int,
	fn:      Fn,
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

// Validates `chunks` in parallel and merges bad records into `out` in source order. Returns `(n, done)` where `done`
// false means a chunk went `astray` or parallel preconditions were not met and the caller should finish serially from
// the updated `r.pos`.
@(require_results)
records_validate_chunks :: proc(r: ^tape.Records, out: []tape.Record, chunks: []tape.Record_Chunk, caller: runtime.Allocator, data: rawptr, run_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int, max_bad: int, bad_out: ^[dynamic]Bad_Entry, alloc, scratch: runtime.Allocator)) -> (n: int, done: bool) {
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
	bads: [tape.MAX_RECORD_CHUNKS][dynamic]Bad_Entry = ---
	for k in 0 ..< nc {
		bads[k] = {}
		bads[k].allocator = bad_alloc
	}
	defer {
		for k in 0 ..< nc {
			delete(bads[k])
		}
	}
	Job :: Chunk_Job(proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int, max_bad: int, bad_out: ^[dynamic]Bad_Entry, alloc, scratch: runtime.Allocator))
	job := Job{data = data, chunks = chunks, alloc = alloc, scratch = scratch, bads = bads[:nc], max_bad = len(out), fn = run_chunk}
	fan_job(r.opts.runner, nc, &job, proc(j: ^Job, k: int) {
		j.fn(j.data, &j.chunks[k], k, j.max_bad, &j.bads[k], j.alloc, j.scratch)
	})
	for &c, k in chunks {
		if c.astray {
			r.pos = c.lo
			r.at = .Open
			return n, false
		}
		b := bads[k][:]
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
		r.pos = c.end_pos
		if c.fatal != nil {
			records_stop(r, c.fatal)
			return n, true
		}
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
			if win_end < n {
				win_end = n
				continue
			}
			return 0, 0, 0, false
		}
		active, total, ok = plan_parallel_chunks(r, chunks[:nc], limit, data, count_chunk)
		last_hi := chunks[nc - 1].hi
		if total < limit && last_hi < n {
			if attempt == 0 && total > 0 {
				span := last_hi - r.pos
				rem := n - r.pos
				est := rem if span > rem / u64(limit) * u64(total) else span * u64(limit) / u64(total)
				next_span := rem if est >= rem - est / 2 else est + est / 2
				cand := min(r.pos + next_span, n)
				if cand <= win_end || cand >= n - rem / 4 {
					win_end = n
				} else if i := kernel.index_byte(r.src[cand:], delim); i >= 0 {
					win_end = cand + u64(i) + 1
				} else {
					win_end = n
				}
			} else {
				win_end = n
			}
			continue
		}
		if !ok && attempt == 0 && chunks[0].count >= u64(limit) && chunks[0].hi < win_end && chunks[0].hi - chunks[0].lo >= u64(max(tape.PARALLEL_RECORDS_FROM / 8, 2)) {
			win_end = chunks[0].hi
			continue
		}
		return nc, active, total, ok
	}
	return 0, 0, 0, false
}

// Runs `records_find` across a bounded window of `r.src[r.pos:]` in parallel, writing directly into `out` and
// `answers`. Returns `(n, done)` where `done` false means a chunk went `astray` or parallel preconditions were not met
// and the caller should finish the remaining slots serially from `r.pos`.
@(require_results)
records_find_chunks :: proc(r: ^tape.Records, format: ^tape.Format, path: []tape.Step, delim: u8, limit: int, caller: runtime.Allocator, data: rawptr, cut_window: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int, count_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int), run_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int, alloc, scratch: runtime.Allocator)) -> (n: int, done: bool) {
	if _, refused := find_path(format, r.opts, path); refused != nil {
		return 0, false
	}
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc, active, _, ok := plan_bounded_chunks(r, delim, limit, chunks[:], data, cut_window, count_chunk)
	if !ok {
		return 0, false
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, caller)
	locked_scratch: hook.Locked_Allocator
	Job :: Chunk_Job(proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int, alloc, scratch: runtime.Allocator))
	rj := Job{data = data, chunks = chunks[:active], alloc = hook.locked_allocator(&locked), scratch = locked_scratch_of(r, &locked, &locked_scratch), fn = run_chunk}
	fan_job(r.opts.runner, active, &rj, proc(j: ^Job, k: int) {
		j.fn(j.data, &j.chunks[k], k, j.alloc, j.scratch)
	})
	return settle_chunk_slots(r, chunks[:active], active == nc && chunks[nc - 1].hi >= u64(len(r.src)))
}

@(private = "file")
SCAN_SLAB_OVERHEAD :: (SCAN_NODES * size_of(tape.Node) + 256) &~ 63

// Ensures `b.chunk` holds a single caller-thread slab large enough to carve across `active` parallel scan chunks,
// reusing `b.chunk` across batches whenever it already fits.
@(private = "file", require_results)
prepare_scan_slab :: proc(b: ^tape.Record_Block, demand: ^tape.Demand, active, total: int, backing: runtime.Allocator) -> []u8 {
	per_rec := 112 + 56 * max(len(demand.paths), 1)
	over := active * SCAN_SLAB_OVERHEAD
	if total <= 0 || total > (max(int) - over - 64) / per_rec {
		return b.chunk
	}
	est := total * per_rec + over
	prev := b.want + b.want / 8 if b.want <= max(int) - b.want / 8 - 64 else max(int) - 64
	want := (max(est, prev) + 63) &~ 63
	if len(b.chunk) >= want {
		return b.chunk
	}
	data, err := runtime.mem_alloc_non_zeroed(want, 64, backing)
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

// Carves 64-byte-aligned disjoint slices of `slab` into `blocks` proportionally to each chunk's `limit`.
@(private = "file")
carve_scan_slab :: proc "contextless" (slab: []u8, chunks: []tape.Record_Chunk, blocks: []tape.Record_Block, total: int) {
	non_empty := 0
	for c in chunks {
		non_empty += int(c.limit > 0)
	}
	slab_len := len(slab) &~ 63
	if non_empty == 0 || total <= 0 || slab_len < non_empty * SCAN_SLAB_OVERHEAD {
		return
	}
	extra := slab_len - non_empty * SCAN_SLAB_OVERHEAD
	cursor := 0
	rem_recs := total
	for c, k in chunks {
		if c.limit <= 0 {
			continue
		}
		extra_k := extra if c.limit >= rem_recs else (int(u64(extra) * u64(c.limit) / u64(rem_recs)) &~ 63)
		share := SCAN_SLAB_OVERHEAD + extra_k
		blocks[k].chunk = slab[cursor : cursor + share]
		blocks[k].borrowed = true
		cursor += share
		extra -= extra_k
		rem_recs -= c.limit
	}
}

// Runs `records_scan` across a bounded window of `r.src[r.pos:]` in parallel, carving `r.block.chunk` across workers
// on the calling thread and adopting any overflow chunks into `r.block.outgrown` before returning.
// When `done == false` (`astray`), callers MUST restore `r.pos`/`r.index`/`r.at` and rerun the entire batch serially
// from slot 0—never keep `docs[:n]` across a serial `records_scan` call, because serial `records_scan` calls
// `tape.record_block_batch` which frees the adopted chunks `docs[:n]` point into.
@(require_results)
records_scan_chunks :: proc(r: ^tape.Records, format: ^tape.Format, demand: ^tape.Demand, docs: []tape.Document, delim: u8, limit: int, caller: runtime.Allocator, data: rawptr, cut_window: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int, count_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int), run_chunk: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int, block: ^tape.Record_Block, batch_alloc, scratch: runtime.Allocator)) -> (n: int, done: bool) {
	if scan_refused(format, r.opts, demand) != nil {
		return 0, false
	}
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc, active, total, ok := plan_bounded_chunks(r, delim, limit, chunks[:], data, cut_window, count_chunk)
	if !ok {
		return 0, false
	}
	batch_alloc := tape.record_block_batch(&r.block, caller)
	block_backing := r.block.backing
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, block_backing)
	backing := hook.locked_allocator(&locked)
	locked_scratch: hook.Locked_Allocator
	slab := prepare_scan_slab(&r.block, demand, active, total, block_backing)
	blocks: [tape.MAX_RECORD_CHUNKS]tape.Record_Block = ---
	for k in 0 ..< active {
		blocks[k] = {bump = {last = -1}, backing = backing}
		blocks[k].outgrown.allocator = backing
	}
	carve_scan_slab(slab, chunks[:active], blocks[:active], total)
	Job :: Chunk_Job(proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int, block: ^tape.Record_Block, batch_alloc, scratch: runtime.Allocator))
	rj := Job{data = data, chunks = chunks[:active], blocks = blocks[:active], alloc = batch_alloc, scratch = locked_scratch_of(r, &locked, &locked_scratch), fn = run_chunk}
	fan_job(r.opts.runner, active, &rj, proc(j: ^Job, k: int) {
		j.fn(j.data, &j.chunks[k], k, &j.blocks[k], j.alloc, j.scratch)
	})
	// Pre-reserve `r.block.outgrown` for any overflow chunks outside `slab` so an OOM never frees live Document memory.
	need_chunks := 0
	for &b in blocks[:active] {
		need_chunks += int(b.chunk != nil && !b.borrowed) + len(b.outgrown)
	}
	want_chunks := len(r.block.outgrown) + need_chunks
	if need_chunks > 0 {
		if err := try_reserve(&r.block.outgrown, want_chunks, zero = true); err != nil {
			for &b in blocks[:active] {
				if b.chunk != nil && !b.borrowed {
					runtime.mem_free_with_size(raw_data(b.chunk), len(b.chunk), block_backing)
				}
				for c in b.outgrown {
					runtime.mem_free_with_size(raw_data(c), len(c), block_backing)
				}
				delete(b.outgrown)
			}
			for i in 0 ..< min(total, len(docs)) {
				docs[i] = {}
			}
			records_stop(r, err)
			return 0, true
		}
		// Adopt overflow chunks into `r.block.outgrown` and record total bytes used so the next batch sizes one slab.
		for &b in blocks[:active] {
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
	}
	return settle_chunk_slots(r, chunks[:active], active == nc && chunks[nc - 1].hi >= u64(len(r.src)))
}

// Assigns `offset` and `limit` per chunk from `count`, stopping once `limit` slots are filled.
@(private = "file", require_results)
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
