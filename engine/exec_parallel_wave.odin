package engine

import "base:runtime"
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
	clear(&s.out_buf)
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
