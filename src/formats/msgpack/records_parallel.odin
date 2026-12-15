package msgpack

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel chunked execution for `.Concatenated` MessagePack record streams over `Options.runner`.
// Uses speculative seam probing verified by exact structural counting / end-offset matching,
// falling back to serial on any `astray` chunk.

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

@(private = "file")
Concat_Chunk_Context :: struct {
	src:       []u8,
	opts:      Options,
	max_bytes: u64,
}

@(private)
can_parallel_concat :: #force_inline proc "contextless" (r: ^Records, cap: int) -> bool {
	return r.framing == .Concatenated && !r.skip_bad && r.opts.budget.memory == 0 && build.can_parallel_records(r, cap)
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
				if intrinsics.expect(ctx.max_bytes != 0 && end - pos > ctx.max_bytes, false) {
					chunk.count = count
					chunk.end_pos = pos
					chunk.fatal = tape.Fault{at = pos, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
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
	cctx := Concat_Chunk_Context{src = r.src, opts = r.opts, max_bytes = r.max_bytes}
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

@(private = "file")
PARALLEL_MIN_WINDOW :: u64(64 * 1024)

// Bounded window planner for `.Concatenated` MessagePack streams (no byte delimiter).
// Samples average item size to avoid O(N^2) full-tail scans on small `limit` batches; falls back to
// serial immediately when the batch's estimated byte span is below `PARALLEL_MIN_WINDOW`.
@(private = "file", require_results)
concat_plan_window :: proc(r: ^tape.Records, limit: int, chunks: []tape.Record_Chunk, data: rawptr) -> (nc, active, total: int, ok: bool) {
	d := (^Concat_Batch_Head)(data)
	src := d.ctx.src
	n := u64(len(src))
	pos := r.pos
	if pos >= n || limit < build.PARALLEL_MIN_RECORDS || r.opts.runner == nil || r.opts.runner.threads <= 0 {
		return 0, 0, 0, false
	}
	avg: u64
	if r.index >= 16 && pos > 0 {
		avg = max(pos / r.index, 1)
	} else {
		p := pos
		samples := u64(0)
		for samples < 16 && p < n {
			next, sok := skip_mp_item(src, p, n)
			if !sok {
				return 0, 0, 0, false
			}
			p = next
			samples += 1
		}
		if samples == 0 {
			return 0, 0, 0, false
		}
		avg = max((p - pos) / samples, 1)
	}
	rem := n - pos
	est := rem if u64(limit) > rem / avg else u64(limit) * avg
	if est < PARALLEL_MIN_WINDOW {
		return 0, 0, 0, false
	}
	pad := est / 8 if r.index >= 64 else est / 3
	target := rem if est >= rem - pad else est + pad
	win_end := n if target >= rem - rem / 4 else pos + target

	nc = cut_concat_chunks(src, pos, win_end, r.opts.runner, d.ctx.opts, chunks)
	if nc < 2 || nc > tape.MAX_RECORD_CHUNKS {
		return 0, 0, 0, false
	}
	Count_Job :: struct {
		data:   rawptr,
		chunks: []tape.Record_Chunk,
		claim:  build.Worker_Cursor,
	}
	cj := Count_Job{data = data, chunks = chunks[:nc]}
	workers := min(r.opts.runner.threads, nc - 1) + 1
	build.fan_workers(r.opts.runner, workers, &cj, proc(j: ^Count_Job, _: int) {
		for {
			k, claimed := build.worker_cursor_next(&j.claim, len(j.chunks))
			if !claimed {
				return
			}
			concat_count_chunk(j.data, &j.chunks[k], k)
		}
	})
	for c in chunks[:nc] {
		if c.astray {
			return 0, 0, 0, false
		}
	}
	non_empty := 0
	active, total, non_empty = build.plan_chunk_slots(chunks[:nc], limit)
	if non_empty < 2 || total < build.PARALLEL_MIN_RECORDS {
		return 0, 0, 0, false
	}
	return nc, active, total, true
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
			lr.records = {src = d.ctx.src[:chunk.hi], opts = d.ctx.opts, framing = .Concatenated, pos = chunk.lo, at = .Open, max_bytes = d.ctx.max_bytes}
			lr.opts.runner, lr.opts.scratch = nil, fw.scratch
			lr.spec, lr.steps = S, tape.read_steps(lr.opts)
			chunk.done = records_find_one(&lr, d.path, d.out[chunk.offset:][:chunk.limit], d.answers[chunk.offset:][:chunk.limit], S, LAX, d.read, fw.alloc)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
	}
	fd := Find_Data{head = {{r.src, r.opts, r.max_bytes}, r.pos, out, read}, path = path, answers = answers}
	return build.records_find_chunks(r, &FORMATS[S], path, 0, cap, caller, &fd, nil, nil, run_worker, concat_plan_window)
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
		block := &sw.blocks[wid].block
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
			lr.records = {src = d.ctx.src[:chunk.hi], opts = d.ctx.opts, framing = .Concatenated, pos = chunk.lo, at = .Open, max_bytes = d.ctx.max_bytes, block = block^}
			lr.opts.runner, lr.opts.scratch = nil, sw.scratch
			lr.spec, lr.steps = S, tape.read_steps(lr.opts)
			chunk.done = records_scan_one(&lr, d.demand, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], S, LAX, d.read, block.backing, sw.batch_alloc, true, &lent)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
			block^ = lr.block
		}
	}
	sd := Scan_Data{head = {{r.src, r.opts, r.max_bytes}, r.pos, out, read}, demand = demand, docs = docs}
	return build.records_scan_chunks(r, &FORMATS[S], demand, docs, 0, cap, caller, &sd, nil, nil, run_worker, concat_plan_window)
}
