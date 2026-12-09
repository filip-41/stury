package engine

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:sync"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Shared coarse chunk slot buffers, worker merge/release helpers, and delimiter-aligned streaming
// wave planner (`Delim_Wave`) used across parallel JSON, spine, DSV, and CLI check paths.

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
	wctx:              rawptr,
	wctx_idx:          int,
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
	reset_buf_capped(&s.out_buf)
	clear(&s.offs)
	clear(&s.lens)
	clear(&s.events)
	s.wctx = nil
	s.wctx_idx = 0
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
release_coarse_slot_workers :: proc(slots: []Coarse_Chunk_Slot, opts: ^Exec_Options) {
	if opts == nil || opts.workers.fini == nil {
		for &s in slots {
			s.wctx = nil
		}
		return
	}
	for &s in slots {
		if s.wctx != nil {
			wctx, widx := s.wctx, s.wctx_idx
			s.wctx = nil
			opts.workers.fini(opts.eval_ctx, widx, wctx)
		}
	}
}

@(private)
merge_coarse_slot_worker :: proc(slot: ^Coarse_Chunk_Slot, opts: ^Exec_Options) -> Exec_Error {
	if slot.wctx == nil {
		return .None
	}
	wctx, widx := slot.wctx, slot.wctx_idx
	slot.wctx = nil
	merr := opts.workers.merge(opts.eval_ctx, widx, wctx) if opts.workers.merge != nil else Exec_Error.None
	if opts.workers.fini != nil {
		opts.workers.fini(opts.eval_ctx, widx, wctx)
	}
	return merr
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

// Target byte budget per parallel streaming wave. Each wave cuts full per-thread chunk parallelism
// and flushes ordered results to the sink before the next wave begins, keeping peak memory bounded.
@(private)
COARSE_WAVE_BYTES :: 4 << 20

// Advances `pos` by approximately `wave_bytes` to the next `delim` boundary, merging any short tail
// (< wave_bytes / 2) into the current wave so every wave retains full chunk parallelism.
@(private)
next_delim_wave :: proc "contextless" (src: []u8, pos: u64, delim: u8, wave_bytes: u64) -> u64 {
	n := u64(len(src))
	if wave_bytes == 0 || n <= pos || wave_bytes >= n - pos || n - pos - wave_bytes <= wave_bytes / 2 {
		return n
	}
	target := pos + wave_bytes
	if i := kernel.index_byte(src[target:], delim); i >= 0 {
		return target + u64(i) + 1
	}
	return n
}

Delim_Wave :: struct {
	chunks:     [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk,
	src:        []u8,
	runner:     ^tape.Runner,
	wave_bytes: u64,
	win_lo:     u64,
	win_hi:     u64,
	first_nc:   int,
	wave_idx:   int,
	chunk_base: int,
	max_chunks: int,
	delim:      u8,
}

// Plans the first delimiter-aligned parallel wave over `src` (past any leading UTF-8 BOM).
// Returns `ok = false` when fewer than 2 parallel chunks exist.
delim_wave_open :: proc(src: []u8, delim: u8, wave_bytes: u64, runner: ^tape.Runner, max_chunks := tape.MAX_RECORD_CHUNKS) -> (w: Delim_Wave, ok: bool) {
	if runner == nil || runner.threads <= 0 {
		return {}, false
	}
	bom := u64(spell.bom_length(src))
	if bom >= u64(len(src)) {
		return {}, false
	}
	cap_n := clamp(max_chunks, 0, tape.MAX_RECORD_CHUNKS)
	if cap_n < 2 {
		return {}, false
	}
	first_hi := next_delim_wave(src, bom, delim, wave_bytes)
	nc := tape.cut_delim_chunks(src[:first_hi], bom, delim, runner, w.chunks[:cap_n])
	if nc < 2 {
		return {}, false
	}
	w.src, w.runner, w.wave_bytes, w.win_lo, w.win_hi, w.first_nc, w.max_chunks, w.delim = src, runner, wave_bytes, bom, first_hi, nc, cap_n, delim
	return w, true
}

// Advances `w` to the next delimiter-aligned wave of chunks (`ok = false` when `w.src` is exhausted).
delim_wave_next :: proc(w: ^Delim_Wave) -> (wave_chunks: []tape.Record_Chunk, wave_idx, chunk_base: int, ok: bool) {
	if w.win_lo >= u64(len(w.src)) {
		return nil, 0, 0, false
	}
	wave_idx, chunk_base = w.wave_idx, w.chunk_base
	wave_n := w.first_nc
	if wave_idx > 0 {
		cap_n := clamp(w.max_chunks, 0, tape.MAX_RECORD_CHUNKS)
		w.win_hi = next_delim_wave(w.src, w.win_lo, w.delim, w.wave_bytes)
		wave_n = tape.cut_delim_chunks(w.src[:w.win_hi], w.win_lo, w.delim, w.runner, w.chunks[:cap_n]) if cap_n >= 2 else 0
		if wave_n < 2 {
			w.chunks[0] = {lo = w.win_lo, hi = w.win_hi, end_pos = w.win_hi}
			wave_n = 1
		}
	}
	w.win_lo = w.win_hi
	w.chunk_base += wave_n
	w.wave_idx += 1
	return w.chunks[:wave_n], wave_idx, chunk_base, true
}

// ---- Pipelined sliding-window parallel scheduler & per-worker arena helpers

@(private)
PIPELINE_CHUNK_BYTES :: u64(1 << 20)
@(private)
PIPELINE_MAX_WINDOW :: 64
@(private)
PIPELINE_MIN_WINDOW :: 8
@(private)
PIPELINE_RETAIN_CAP :: 4 << 20
@(private)
RELEASE_INPUT_STEP :: u64(8 << 20)

@(private)
WORKER_ARENA_BLOCK_SIZE :: 256 * 1024
@(private)
WORKER_ARENA_OUT_BAND :: 64 * 1024
@(private)
WORKER_ARENA_MAX_RETAIN :: 4

@(private)
reset_buf_capped :: #force_inline proc(buf: ^[dynamic]u8, cap_limit := PIPELINE_RETAIN_CAP) {
	if cap(buf^) > cap_limit {
		a := buf.allocator
		delete(buf^)
		buf^ = {}
		buf.allocator = a
	} else {
		clear(buf)
	}
}

@(private)
worker_arena_init :: #force_inline proc(a: ^mem.Dynamic_Arena, backing: runtime.Allocator) {
	mem.dynamic_arena_init(a, backing, backing, WORKER_ARENA_BLOCK_SIZE, WORKER_ARENA_OUT_BAND, 16)
}

// Resets `a` between chunks while keeping up to `WORKER_ARENA_MAX_RETAIN` warm blocks per worker.
@(private)
worker_arena_reset :: proc(a: ^mem.Dynamic_Arena) {
	mem.dynamic_arena_reset(a)
	for len(a.unused_blocks) > WORKER_ARENA_MAX_RETAIN {
		blk := pop(&a.unused_blocks)
		free(blk, a.block_allocator)
	}
}

@(private = "file")
PIPE_SLOT_FREE :: sync.Futex(0)
@(private = "file")
PIPE_SLOT_BUSY :: sync.Futex(1)
@(private = "file")
PIPE_SLOT_BUSY_WAIT :: sync.Futex(2)
@(private = "file")
PIPE_SLOT_READY :: sync.Futex(3)

@(private = "file")
PIPE_CACHE_LINE :: 128 when ODIN_ARCH == .arm64 else 64

@(private)
Pipe_Slot :: struct #align(PIPE_CACHE_LINE) {
	state:     sync.Futex,
	chunk_idx: int,
	lo, hi:    u64,
}

@(private)
Pipeline :: struct {
	src:           []u8,
	delim:         u8,
	bom:           u64,
	chunk_bytes:   u64,
	first_hi:      u64,
	window:        int,
	est_chunks:    int,
	release_fn:    proc(ctx: rawptr, upto: u64),
	release_ctx:   rawptr,
	release_minus: u64,
	last_released: u64,
	claim_lock:    sync.Mutex,
	cursor:        u64,
	next_idx:      int,
	eof:           bool,
	_pad_coord:    [PIPE_CACHE_LINE]u8,
	drained:       int,
	stop:          u32,
	wait_gen:      sync.Futex,
	waiters:       int,
	slots:         [PIPELINE_MAX_WINDOW]Pipe_Slot,
}

@(private = "file")
next_delim_cut :: proc "contextless" (src: []u8, pos, bom: u64, delim: u8, chunk_bytes: u64) -> u64 {
	n := u64(len(src))
	if pos >= n || chunk_bytes >= n - pos {
		return n
	}
	if pos > bom && n - pos - chunk_bytes < chunk_bytes / 4 {
		return n
	}
	target := pos + chunk_bytes
	if i := kernel.index_byte(src[target:], delim); i >= 0 {
		return target + u64(i) + 1
	}
	return n
}

// Plans a pipelined sliding-window parallel run over `src` cut at `delim`.
// Returns `false` when fewer than 2 chunks or no parallel helper threads are available.
@(private)
pipeline_open :: proc(
	p: ^Pipeline,
	src: []u8,
	delim: u8,
	runner: ^tape.Runner,
	release_fn: proc(ctx: rawptr, upto: u64) = nil,
	release_ctx: rawptr = nil,
	release_minus: u64 = 0,
) -> bool {
	if runner == nil || runner.start == nil || runner.finish == nil {
		return false
	}
	threads := intrinsics.atomic_load_explicit(&runner.threads, .Relaxed)
	if threads <= 0 {
		return false
	}
	bom := u64(spell.bom_length(src))
	n := u64(len(src))
	if bom >= n {
		return false
	}
	rem := n - bom
	min_bytes := u64(max(tape.PARALLEL_FROM / 16, 1))
	if rem < min_bytes * 2 {
		return false
	}
	total_threads := threads + 1
	chunk_bytes: u64
	if rem > u64(total_threads) * PIPELINE_CHUNK_BYTES {
		chunk_bytes = PIPELINE_CHUNK_BYTES
	} else {
		want := min(clamp(total_threads * 2, 2, PIPELINE_MAX_WINDOW), int(rem / min_bytes))
		chunk_bytes = max(rem / u64(max(want, 2)), 1)
	}
	first_hi := next_delim_cut(src, bom, bom, delim, chunk_bytes)
	if first_hi >= n {
		return false
	}
	est_chunks := max(int((rem + chunk_bytes - 1) / chunk_bytes), 2)
	max_win := clamp(total_threads * 4, PIPELINE_MIN_WINDOW, PIPELINE_MAX_WINDOW)
	window := clamp(est_chunks, 2, max_win)
	p^ = {
		src           = src,
		delim         = delim,
		bom           = bom,
		chunk_bytes   = chunk_bytes,
		first_hi      = first_hi,
		window        = window,
		est_chunks    = est_chunks,
		release_fn    = release_fn,
		release_ctx   = release_ctx,
		release_minus = release_minus,
		cursor        = bom,
	}
	return true
}

@(private = "file")
pipeline_stop :: proc(p: ^Pipeline) {
	intrinsics.atomic_store_explicit(&p.stop, 1, .Seq_Cst)
	intrinsics.atomic_add_explicit(&p.wait_gen, 1, .Seq_Cst)
	if intrinsics.atomic_load_explicit(&p.waiters, .Seq_Cst) > 0 {
		sync.futex_broadcast(&p.wait_gen)
	}
}

@(private = "file")
pipeline_advance_drained :: proc(p: ^Pipeline, new_dr: int) {
	intrinsics.atomic_store_explicit(&p.drained, new_dr, .Seq_Cst)
	intrinsics.atomic_add_explicit(&p.wait_gen, 1, .Seq_Cst)
	if intrinsics.atomic_load_explicit(&p.waiters, .Seq_Cst) > 0 {
		sync.futex_broadcast(&p.wait_gen)
	}
}

@(private = "file")
pipeline_publish :: proc(p: ^Pipeline, s: int) {
	prev := intrinsics.atomic_exchange_explicit(&p.slots[s].state, PIPE_SLOT_READY, .Release)
	if prev == PIPE_SLOT_BUSY_WAIT {
		sync.futex_signal(&p.slots[s].state)
	}
}

@(private = "file")
pipeline_wait_slot :: proc(p: ^Pipeline, s: int) {
	state := &p.slots[s].state
	for _ in 0 ..< 64 {
		if intrinsics.atomic_load_explicit(state, .Acquire) == PIPE_SLOT_READY {
			return
		}
		intrinsics.cpu_relax()
	}
	if _, swapped := intrinsics.atomic_compare_exchange_strong_explicit(state, PIPE_SLOT_BUSY, PIPE_SLOT_BUSY_WAIT, .Acquire, .Acquire); swapped {
		for intrinsics.atomic_load_explicit(state, .Acquire) == PIPE_SLOT_BUSY_WAIT {
			sync.futex_wait(state, u32(PIPE_SLOT_BUSY_WAIT))
		}
	}
}

@(private = "file")
pipeline_claim :: proc(p: ^Pipeline, is_coordinator: bool) -> (slot_idx, chunk_idx: int, chunk: tape.Record_Chunk, ok, finished: bool) {
	for {
		if !is_coordinator && intrinsics.atomic_load_explicit(&p.stop, .Acquire) != 0 {
			return 0, 0, {}, false, true
		}
		sync.mutex_lock(&p.claim_lock)
		dr := intrinsics.atomic_load_explicit(&p.drained, .Acquire)
		if p.eof || intrinsics.atomic_load_explicit(&p.stop, .Acquire) != 0 {
			done := dr >= p.next_idx
			sync.mutex_unlock(&p.claim_lock)
			return 0, 0, {}, false, done
		}
		idx := p.next_idx
		if idx - dr >= p.window {
			sync.mutex_unlock(&p.claim_lock)
			if is_coordinator {
				return 0, 0, {}, false, false
			}
			gen := intrinsics.atomic_load_explicit(&p.wait_gen, .Seq_Cst)
			intrinsics.atomic_add_explicit(&p.waiters, 1, .Seq_Cst)
			if intrinsics.atomic_load_explicit(&p.stop, .Seq_Cst) == 0 &&
			   idx - intrinsics.atomic_load_explicit(&p.drained, .Seq_Cst) >= p.window &&
			   intrinsics.atomic_load_explicit(&p.wait_gen, .Seq_Cst) == gen {
				sync.futex_wait(&p.wait_gen, u32(gen))
			}
			intrinsics.atomic_sub_explicit(&p.waiters, 1, .Release)
			continue
		}
		lo := p.cursor
		hi := p.first_hi if idx == 0 else next_delim_cut(p.src, lo, p.bom, p.delim, p.chunk_bytes)
		p.cursor = hi
		p.next_idx = idx + 1
		if hi >= u64(len(p.src)) {
			p.eof = true
		}
		s := idx % p.window
		p.slots[s].chunk_idx = idx
		p.slots[s].lo = lo
		p.slots[s].hi = hi
		intrinsics.atomic_store_explicit(&p.slots[s].state, PIPE_SLOT_BUSY, .Release)
		sync.mutex_unlock(&p.claim_lock)
		return s, idx, {lo = lo, hi = hi, end_pos = hi}, true, false
	}
}

// Runs a pipelined sliding-window parallel execution using `runner` (one `start`/`finish`, no extra OS threads).
// Helpers continuously claim chunks inside `[drained, drained + window)` using a per-thread `Dynamic_Arena`;
// the calling thread drains completed slots in strict input order (helping process chunks whenever the next
// slot is not ready yet) and invokes `p.release_fn` every `>= RELEASE_INPUT_STEP` bytes drained.
@(private)
pipeline_run :: proc(
	p: ^Pipeline,
	runner: ^tape.Runner,
	ctx: rawptr,
	lalloc: runtime.Allocator,
	use_arena: bool,
	$process: proc(ctx: rawptr, slot_idx, chunk_idx: int, chunk: tape.Record_Chunk, chunk_alloc: runtime.Allocator) -> (fatal: bool),
	$drain: proc(ctx: rawptr, slot_idx, chunk_idx: int, chunk: tape.Record_Chunk) -> (cont: bool, allow_release: bool),
) {
	Pipe_Run_Ctx :: struct {
		p:         ^Pipeline,
		ctx:       rawptr,
		lalloc:    runtime.Allocator,
		use_arena: bool,
	}
	rc := Pipe_Run_Ctx{p = p, ctx = ctx, lalloc = lalloc, use_arena = use_arena}

	helper_fn :: proc(arg: rawptr) {
		r := (^Pipe_Run_Ctx)(arg)
		arena: mem.Dynamic_Arena
		if r.use_arena {
			worker_arena_init(&arena, r.lalloc)
		}
		defer if r.use_arena {
			mem.dynamic_arena_destroy(&arena)
		}
		chunk_alloc := mem.dynamic_arena_allocator(&arena) if r.use_arena else r.lalloc
		for {
			slot_idx, chunk_idx, chunk, ok, _ := pipeline_claim(r.p, is_coordinator = false)
			if !ok {
				return
			}
			fatal := process(r.ctx, slot_idx, chunk_idx, chunk, chunk_alloc)
			if r.use_arena {
				worker_arena_reset(&arena)
			}
			pipeline_publish(r.p, slot_idx)
			if fatal {
				pipeline_stop(r.p)
				return
			}
		}
	}

	threads := intrinsics.atomic_load_explicit(&runner.threads, .Relaxed)
	n_helpers := min(threads, max(p.est_chunks - 1, 1))
	runner.start(runner.data, n_helpers, helper_fn, &rc)

	coord_arena: mem.Dynamic_Arena
	if use_arena {
		worker_arena_init(&coord_arena, lalloc)
	}
	defer if use_arena {
		mem.dynamic_arena_destroy(&coord_arena)
	}
	coord_alloc := mem.dynamic_arena_allocator(&coord_arena) if use_arena else lalloc

	for {
		dr := intrinsics.atomic_load_explicit(&p.drained, .Relaxed)
		s := dr % p.window
		if intrinsics.atomic_load_explicit(&p.slots[s].state, .Acquire) == PIPE_SLOT_READY {
			c := tape.Record_Chunk{lo = p.slots[s].lo, hi = p.slots[s].hi, end_pos = p.slots[s].hi}
			cidx := p.slots[s].chunk_idx
			cont, allow_rel := drain(ctx, s, cidx, c)
			if !cont {
				break
			}
			intrinsics.atomic_store_explicit(&p.slots[s].state, PIPE_SLOT_FREE, .Release)
			pipeline_advance_drained(p, dr + 1)
			if allow_rel && p.release_fn != nil && c.hi > p.release_minus {
				safe_upto := c.hi - p.release_minus
				if safe_upto >= p.last_released + RELEASE_INPUT_STEP {
					p.release_fn(p.release_ctx, safe_upto)
					p.last_released = safe_upto
				}
			}
			continue
		}
		claim_s, claim_idx, claim_c, ok, finished := pipeline_claim(p, is_coordinator = true)
		if ok {
			fatal := process(ctx, claim_s, claim_idx, claim_c, coord_alloc)
			if use_arena {
				worker_arena_reset(&coord_arena)
			}
			pipeline_publish(p, claim_s)
			if fatal {
				pipeline_stop(p)
			}
			continue
		}
		if finished {
			break
		}
		pipeline_wait_slot(p, s)
	}
	pipeline_stop(p)
	runner.finish(runner.data)
}
