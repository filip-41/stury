package msgpack

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel chunked execution for `.Concatenated` MessagePack record streams over `Options.runner`.
// Uses speculative seam probing verified by exact structural counting / end-offset matching,
// falling back to serial cleanly on any `astray` chunk.

@(private = "file")
SYNC_SEARCH_MAX :: 8192
@(private = "file")
SYNC_PROBE_ITEMS :: 4
@(private = "file")
SYNC_MIN_CHUNK :: 4096

@(private = "file")
is_map_lead :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 0x80 && b <= 0x8f) || b == 0xde || b == 0xdf
}

@(private = "file")
is_arr_lead :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 0x90 && b <= 0x9f) || b == 0xdc || b == 0xdd
}

@(private)
Concat_Chunk_Context :: struct {
	src:  []u8,
	opts: Options,
}

@(private)
can_parallel_concat :: #force_inline proc "contextless" (r: ^Records, cap: int) -> bool {
	return r.framing == .Concatenated && r.opts.runner != nil && r.opts.runner.threads > 0 && r.opts.pieces == nil && r.quarantine == nil && !r.skip_bad && r.opts.budget.memory == 0 && r.max_bytes == 0 && r.at != .Done && cap >= 64 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM
}

// Verifies `SYNC_PROBE_ITEMS` consecutive valid MessagePack items starting at `p` (matching `want_map`/`want_arr`).
@(private = "file")
sync_probe :: proc "contextless" (src: []u8, p, lim: u64, opts: Options, want_map, want_arr: bool) -> bool #no_bounds_check {
	stack: [64]Level = ---
	h: hook.No_Hooks
	regs: hook.Regs
	w: Walk(.Msgpack, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
	walk_init(&w, src[:lim], &h, raw_data(stack[:]), 64, 64, opts)
	w.depth = 64

	pos := p
	for step in 0 ..< SYNC_PROBE_ITEMS {
		if pos >= lim {
			return step >= 2
		}
		b := src[pos]
		if want_map && !is_map_lead(b) {
			return false
		}
		if want_arr && !is_arr_lead(b) {
			return false
		}
		res := run(&w, pos, 0, 0, &regs, hook.no_hook)
		if u8(res) != 0 {
			return false
		}
		pos = u64(res) >> 16
	}
	return true
}

// Searches forward from `from` up to `min(lim, from + SYNC_SEARCH_MAX)` for a likely record boundary.
@(private = "file")
find_concat_seam :: proc "contextless" (src: []u8, from, lim: u64, opts: Options, want_map, want_arr: bool) -> (u64, bool) #no_bounds_check {
	stop := min(lim, from + SYNC_SEARCH_MAX)
	for p := from; p < stop; p += 1 {
		b := src[p]
		if want_map && !is_map_lead(b) {
			continue
		}
		if want_arr && !is_arr_lead(b) {
			continue
		}
		if sync_probe(src, p, lim, opts, want_map, want_arr) {
			return p, true
		}
	}
	return 0, false
}

// Cuts `src[pos:end]` into speculative record-aligned chunks. Snaps `win_end` to a synced boundary when `< len(src)`.
@(private = "file")
cut_concat_chunks :: proc "contextless" (src: []u8, pos, win_end: u64, runner: ^tape.Runner, opts: Options, chunks: []tape.Record_Chunk) -> int #no_bounds_check {
	n := u64(len(src))
	if pos >= n || runner == nil || runner.threads <= 0 || len(chunks) < 2 {
		return 0
	}
	lead := src[pos]
	want_map := is_map_lead(lead)
	want_arr := is_arr_lead(lead)
	end := min(win_end, n)
	if end < n {
		if n - end <= SYNC_SEARCH_MAX {
			end = n
		} else if snapped, ok := find_concat_seam(src, end, n, opts, want_map, want_arr); ok {
			end = snapped
		} else {
			end = n
		}
	}
	if end <= pos {
		return 0
	}
	rem := end - pos
	want_nc := min(max(runner.threads + 1, 2) * 2, len(chunks))
	max_by_size := int(rem / SYNC_MIN_CHUNK)
	nc := min(want_nc, max_by_size)
	if nc < 2 {
		return 0
	}
	out_n := 0
	prev := pos
	for k in 1 ..< nc {
		target := pos + (rem * u64(k)) / u64(nc)
		search_from := max(target, prev + 1)
		if search_from >= end {
			break
		}
		if seam, ok := find_concat_seam(src, search_from, end, opts, want_map, want_arr); ok && seam > prev && seam < end {
			chunks[out_n] = {lo = prev, hi = seam}
			out_n += 1
			prev = seam
		}
	}
	if out_n == 0 {
		return 0
	}
	chunks[out_n] = {lo = prev, hi = end}
	return out_n + 1
}

@(private)
records_validate_parallel :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> (int, bool) {
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := cut_concat_chunks(r.src, r.pos, u64(len(r.src)), r.opts.runner, r.opts, chunks[:])
	if nc < 2 {
		return 0, false
	}
	run_worker :: proc(data: rawptr, vw: ^build.Validate_Worker) {
		ctx := (^Concat_Chunk_Context)(data)^
		stack: [WALK_LEVELS]Level = ---
		h: hook.No_Hooks
		regs: hook.Regs
		rctx := context
		w: Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)
		limit := min(tape.read_depth(ctx.opts), MAX_LEVELS)
		when LAX {
			steps := tape.read_steps(ctx.opts)
		}
		base_depth := min(limit, WALK_LEVELS)
		opts := ctx.opts
		opts.runner, opts.scratch = nil, vw.scratch
		walk_init(&w, ctx.src, &h, raw_data(stack[:]), limit, WALK_LEVELS, opts)
		w.allocator, w.ctx, w.depth = vw.alloc, &rctx, base_depth

		for {
			k, ok := build.validate_worker_next(vw)
			if !ok {
				break
			}
			chunk := &vw.chunks[k]
			pos := chunk.lo
			count := u64(0)
			for pos < chunk.hi {
				w.tolerated, w.has_ext = false, false
				when LAX {
					w.steps[0] = steps
				}
				res := run(&w, pos, 0, 0, &regs, hook.no_hook)
				when LAX {
					res = hook.steps_result(res, w.steps[0])
				}
				if intrinsics.expect(w.owned, false) {
					hook.levels_free(&w)
					w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
				}
				if intrinsics.expect(u8(res) != 0, false) {
					_, err, _ := hook.walk_error(res, &RULES)
					chunk.count = count
					chunk.end_pos = pos
					chunk.fatal = err
					break
				}
				end := u64(res) >> 16
				if intrinsics.expect(end > chunk.hi, false) {
					chunk.astray = true
					break
				}
				pos = end
				count += 1
			}
			if !chunk.astray && chunk.fatal == nil {
				chunk.count = count
				chunk.end_pos = pos
			}
		}
	}
	cctx := Concat_Chunk_Context{src = r.src, opts = r.opts}
	return build.records_validate_chunks(r, out, chunks[:nc], caller, &cctx, run_worker)
}

@(private = "file")
Concat_Batch_Head :: struct {
	ctx:  Concat_Chunk_Context,
	pos:  u64,
	out:  []tape.Record,
	read: tape.Read_Options,
}

@(private = "file")
concat_cut_window :: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int {
	_ = cap
	d := (^Concat_Batch_Head)(data)
	return cut_concat_chunks(d.ctx.src, d.pos, win_end, d.ctx.opts.runner, d.ctx.opts, chunks)
}

@(private = "file")
concat_count_chunk :: proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int) #no_bounds_check {
	_ = k
	d := (^Concat_Batch_Head)(data)
	src := d.ctx.src
	src_n := u64(len(src))
	pos := chunk.lo
	count := u64(0)
	for pos < chunk.hi {
		next, ok := skip_mp_item(src, pos, src_n)
		if !ok || next > chunk.hi {
			chunk.astray = true
			chunk.count = 0
			return
		}
		pos = next
		count += 1
	}
	chunk.count = count
}

@(private)
records_find_parallel :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	Find_Data :: struct {
		using head: Concat_Batch_Head,
		path:       []tape.Step,
		answers:    []tape.Span_Answer,
	}
	run_worker :: proc(data: rawptr, fw: ^build.Find_Worker) {
		d := (^Find_Data)(data)
		for {
			k, ok := build.find_worker_next(fw)
			if !ok {
				break
			}
			chunk := &fw.chunks[k]
			if chunk.astray || chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			lr: Records
			lr.records = {src = d.ctx.src[:chunk.hi], opts = d.ctx.opts, framing = .Concatenated, pos = chunk.lo, at = .Open}
			lr.opts.runner, lr.opts.scratch = nil, fw.scratch
			lr.spec, lr.steps = S, tape.read_steps(lr.opts)
			chunk.done = records_find_one(&lr, d.path, d.out[chunk.offset:][:chunk.limit], d.answers[chunk.offset:][:chunk.limit], S, LAX, d.read, fw.alloc)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
	}
	saved_pos, saved_index, saved_at := r.pos, r.index, r.at
	fd := Find_Data{head = {{r.src, r.opts}, r.pos, out, read}, path = path, answers = answers}
	if n, done := build.records_find_chunks(r, &FORMATS[S], path, 0, cap, caller, &fd, concat_cut_window, concat_count_chunk, run_worker); done {
		return n, true
	}
	r.pos, r.index, r.at = saved_pos, saved_index, saved_at
	return 0, false
}

@(private)
records_scan_parallel :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	Scan_Data :: struct {
		using head: Concat_Batch_Head,
		demand:     ^tape.Demand,
		docs:       []tape.Document,
	}
	run_worker :: proc(data: rawptr, sw: ^build.Scan_Worker, wid: int) {
		d := (^Scan_Data)(data)
		block := &sw.blocks[wid]
		lent: []tape.Node
		for {
			k, ok := build.scan_worker_next(sw)
			if !ok {
				break
			}
			chunk := &sw.chunks[k]
			if chunk.astray || chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			lr: Records
			lr.records = {src = d.ctx.src[:chunk.hi], opts = d.ctx.opts, framing = .Concatenated, pos = chunk.lo, at = .Open, block = block^}
			lr.opts.runner, lr.opts.scratch = nil, sw.scratch
			lr.spec, lr.steps = S, tape.read_steps(lr.opts)
			chunk.done = records_scan_one(&lr, d.demand, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], S, LAX, d.read, block.backing, sw.batch_alloc, true, &lent)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
			block^ = lr.block
		}
	}
	saved_pos, saved_index, saved_at := r.pos, r.index, r.at
	sd := Scan_Data{head = {{r.src, r.opts}, r.pos, out, read}, demand = demand, docs = docs}
	if n, done := build.records_scan_chunks(r, &FORMATS[S], demand, docs, 0, cap, caller, &sd, concat_cut_window, concat_count_chunk, run_worker); done {
		return n, true
	}
	for i in 0 ..< cap {
		docs[i] = {}
	}
	r.pos, r.index, r.at = saved_pos, saved_index, saved_at
	return 0, false
}
