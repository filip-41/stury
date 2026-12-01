package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel chunked execution and SIMD record counting for delimited JSON record streams (`.Lines` and `.Seq`).

// Per-call metadata copied by value for parallel worker chunks so `&r` never escapes across `fan_each`.
@(private)
Chunk_Context :: struct {
	src:       []u8,
	opts:      Options,
	framing:   tape.Framing,
	max_bytes: u64,
	seq_rs:    bool,
}

// Captures parallel chunk invariants from `r` by value so `&r` is not captured inside `fan_each` jobs.
@(private)
chunk_context_of :: #force_inline proc "contextless" (r: ^Records) -> Chunk_Context {
	return {src = r.src, opts = r.opts, framing = r.framing, max_bytes = r.max_bytes, seq_rs = r.seq_rs}
}

// Initializes caller-owned unzeroed `lr` (`Records = ---`) for parallel chunk `chunk`, with locked `scratch` and serial
// runner, avoiding zeroing/copying the `Walk.gaps` array per worker chunk.
@(private)
chunk_records_init :: #force_inline proc(lr: ^Records, ctx: Chunk_Context, chunk: ^tape.Record_Chunk, k: int, $S: Spec, $LAX: bool, scratch: runtime.Allocator) {
	lr.records = {src = ctx.src[:chunk.hi], opts = ctx.opts, framing = ctx.framing, pos = chunk.lo, at = .Open, max_bytes = ctx.max_bytes}
	lr.opts.runner, lr.opts.scratch = nil, scratch
	lr.spec, lr.frame, lr.window, lr.seen, lr.open = S, {}, 0, 0, false
	lr.seq_rs, lr.seq_unframed, lr.skip_line = ctx.seq_rs || k > 0, false, false
	lr.validate_as, lr.find_as, lr.scan_as = nil, nil, nil
	walk_init(&lr.walk, lr.src, nil, (^hook.No_Hooks)(nil), nil, {}, nil, tape.read_depth(lr.opts), lr.opts.tolerate, lr.opts.budget.steps)
	lr.walk.gaps.misses = chunk.lo / GAP_MISS_BYTES
}

// Retargets an initialized worker `lr` to `chunk`, preserving `lr.walk.gaps` (including retired rows) and `lr.block`,
// while advancing `gaps.misses` across the skipped byte gap between `prev_pos` and `chunk.lo`.
@(private)
chunk_records_reuse :: #force_inline proc "contextless" (lr: ^Records, ctx: Chunk_Context, chunk: ^tape.Record_Chunk, k: int, prev_pos: u64) {
	lr.src, lr.pos, lr.index, lr.err, lr.at = ctx.src[:chunk.hi], chunk.lo, 0, nil, .Open
	lr.window, lr.seen, lr.open = 0, 0, false
	lr.seq_rs, lr.seq_unframed, lr.skip_line = ctx.seq_rs || k > 0, false, false
	prev_base := prev_pos / GAP_MISS_BYTES
	next_base := chunk.lo / GAP_MISS_BYTES
	if next_base > prev_base {
		lr.walk.gaps.misses += next_base - prev_base
	}
}

@(private)
sync_seq_rs :: #force_inline proc "contextless" (r: ^Records) {
	if r.framing == .Seq && r.pos > 0 && r.src[r.pos - 1] == 0x1e {
		r.seq_rs = true
	}
}

@(private)
cut_json_chunks :: proc "contextless" (r: ^Records, chunks: []tape.Record_Chunk) -> int {
	return tape.cut_delim_chunks(r.src, r.pos, '\n' if r.framing == .Lines else 0x1e, r.opts.runner, chunks)
}

@(private)
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	n := 0
	if (r.framing == .Lines || r.framing == .Seq) && r.opts.runner != nil && r.opts.runner.threads > 0 && r.opts.pieces == nil && r.at != .Done && len(out) > 0 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM && tape.validate_dups(&FORMATS[S], r.opts) {
		done: bool
		if n, done = records_validate_parallel(r, out, S, LAX, caller); done {
			return n
		}
	}
	return n + records_validate_one(r, out[n:], S, LAX, caller)
}

@(private)
records_validate_parallel :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> (int, bool) {
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := cut_json_chunks(r, chunks[:])
	if nc < 2 {
		return 0, false
	}
	run_worker :: proc(data: rawptr, w: ^build.Validate_Worker) {
		ctx := (^Chunk_Context)(data)^
		lr: Records = ---
		inited := false
		prev_pos: u64
		for {
			k, ok := build.validate_worker_next(w)
			if !ok {
				break
			}
			chunk := &w.chunks[k]
			if !inited {
				chunk_records_init(&lr, ctx, chunk, k, S, LAX, w.scratch)
				inited = true
			} else {
				chunk_records_reuse(&lr, ctx, chunk, k, prev_pos)
			}
			bad_out := &w.bads[k]
			for len(bad_out) < w.max_bad && lr.at != .Done {
				buf: [1]tape.Record = ---
				if records_validate_one(&lr, buf[:], S, LAX, w.alloc) == 0 {
					break
				}
				if _, err := append(bad_out, build.Bad_Entry{rec = buf[0], index_after = lr.index, pos_after = lr.pos}); err != nil {
					chunk.fatal = err
					break
				}
			}
			prev_pos = lr.pos
			chunk.count, chunk.end_pos = lr.index, lr.pos
			if chunk.fatal == nil {
				chunk.fatal = lr.err
			}
		}
	}
	ctx := chunk_context_of(r)
	n, done := build.records_validate_chunks(r, out, chunks[:nc], caller, &ctx, run_worker)
	sync_seq_rs(r)
	return n, done
}

@(private)
Delim_Batch_Head :: struct {
	ctx:  Chunk_Context,
	pos:  u64,
	out:  []tape.Record,
	read: tape.Read_Options,
}

@(private)
delim_cut_window :: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int {
	d := (^Delim_Batch_Head)(data)
	delim := u8('\n') if d.ctx.framing == .Lines else 0x1e
	return tape.cut_delim_chunks(d.ctx.src[:win_end], d.pos, delim, d.ctx.opts.runner, chunks, cap)
}

@(private)
delim_count_chunk_for :: #force_inline proc "contextless" ($S: Spec) -> proc(rawptr, ^tape.Record_Chunk, int) {
	return proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int) {
		d := (^Delim_Batch_Head)(data)
		chunk.count = count_delim_records(d.ctx.src, chunk.lo, chunk.hi, d.ctx.framing, S)
	}
}

@(private)
can_parallel_batch :: #force_inline proc "contextless" (r: ^Records, cap: int) -> bool {
	return (r.framing == .Lines || r.framing == .Seq) && r.opts.runner != nil && r.opts.runner.threads > 0 && r.opts.pieces == nil && r.quarantine == nil && r.at != .Done && cap >= 64 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM
}

@(private)
records_find_as :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	cap := min(len(out), len(answers))
	if can_parallel_batch(r, cap) && tape.path_dups(&FORMATS[S], r.opts) {
		if n, done := records_find_parallel(r, path, out, answers, cap, S, LAX, read, caller); done {
			return n
		}
	}
	return records_find_one(r, path, out, answers, S, LAX, read, caller)
}

@(private)
records_find_parallel :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	Find_Data :: struct {
		using head: Delim_Batch_Head,
		path:       []tape.Step,
		answers:    []tape.Span_Answer,
	}
	run_worker :: proc(data: rawptr, w: ^build.Find_Worker) {
		d := (^Find_Data)(data)
		lr: Records = ---
		inited := false
		prev_pos: u64
		for {
			k, ok := build.find_worker_next(w)
			if !ok {
				break
			}
			chunk := &w.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			if !inited {
				chunk_records_init(&lr, d.ctx, chunk, k, S, LAX, w.scratch)
				inited = true
			} else {
				chunk_records_reuse(&lr, d.ctx, chunk, k, prev_pos)
			}
			chunk.done = records_find_one(&lr, d.path, d.out[chunk.offset:][:chunk.limit], d.answers[chunk.offset:][:chunk.limit], S, LAX, d.read, w.alloc)
			prev_pos = lr.pos
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
	}
	delim := u8('\n') if r.framing == .Lines else 0x1e
	fd := Find_Data{head = {chunk_context_of(r), r.pos, out, read}, path = path, answers = answers}
	if n, done := build.records_find_chunks(r, &FORMATS[S], path, delim, cap, caller, &fd, delim_cut_window, delim_count_chunk_for(S), run_worker); done {
		sync_seq_rs(r)
		return n, true
	}
	return 0, false
}

@(private)
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	cap := min(len(out), len(docs))
	if can_parallel_batch(r, cap) {
		if n, done := records_scan_parallel(r, demand, out, docs, cap, S, LAX, read, caller); done {
			return n
		}
	}
	return records_scan_one(r, demand, out, docs, S, LAX, read, caller)
}

@(private)
records_scan_parallel :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	Scan_Data :: struct {
		using head: Delim_Batch_Head,
		demand:     ^tape.Demand,
		docs:       []tape.Document,
	}
	run_worker :: proc(data: rawptr, w: ^build.Scan_Worker, wid: int) {
		d := (^Scan_Data)(data)
		block := &w.blocks[wid]
		lr: Records = ---
		inited := false
		prev_pos: u64
		lent: []tape.Node
		for {
			k, ok := build.scan_worker_next(w)
			if !ok {
				break
			}
			chunk := &w.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			if !inited {
				chunk_records_init(&lr, d.ctx, chunk, k, S, LAX, w.scratch)
				lr.block = block^
				inited = true
			} else {
				chunk_records_reuse(&lr, d.ctx, chunk, k, prev_pos)
			}
			chunk.done = records_scan_one(&lr, d.demand, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], S, LAX, d.read, block.backing, w.batch_alloc, true, &lent)
			prev_pos = lr.pos
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
		if inited {
			block^ = lr.block
		}
	}
	delim := u8('\n') if r.framing == .Lines else 0x1e
	sd := Scan_Data{head = {chunk_context_of(r), r.pos, out, read}, demand = demand, docs = docs}
	if n, done := build.records_scan_chunks(r, &FORMATS[S], demand, docs, delim, cap, caller, &sd, delim_cut_window, delim_count_chunk_for(S), run_worker); done {
		sync_seq_rs(r)
		return n, true
	}
	return 0, false
}

// Counts non-empty `.Lines` records in `src[lo:hi]` with 64-byte SIMD blocks, matching `record_frame_delim` exactly.
@(private)
count_lines_records :: proc "contextless" (src: []u8, lo, hi: u64) -> u64 {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if kernel.tier() == .V3 {
			return count_lines_records_v3(src, lo, hi, .V3)
		}
		return count_lines_records_v2(src, lo, hi, .V2)
	} else {
		return count_lines_records_loop(src, lo, hi)
	}
}

when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
	@(private, enable_target_feature = kernel.FEATURES[.V2])
	count_lines_records_v2 :: #force_no_inline proc "contextless" (src: []u8, lo, hi: u64, $T: kernel.Tier) -> u64 {
		return count_lines_records_loop(src, lo, hi)
	}
	@(private, enable_target_feature = kernel.FEATURES[.V3])
	count_lines_records_v3 :: #force_no_inline proc "contextless" (src: []u8, lo, hi: u64, $T: kernel.Tier) -> u64 {
		return count_lines_records_loop(src, lo, hi)
	}
}

@(private = "file")
count_lines_records_loop :: #force_inline proc "contextless" (src: []u8, lo, hi: u64) -> (count: u64) #no_bounds_check {
	if lo >= hi {
		return 0
	}
	base := raw_data(src)
	end := base[hi:]
	pos := u64(intrinsics.ptr_sub(kernel.skip_ws(base[lo:], end), base))
	if pos >= hi {
		return 0
	}
	when !kernel.NO_SIMD {
		block_loop: for pos + 64 <= hi {
			b := kernel.load(base[pos:])
			m := kernel.eq(b, '\n')
			if kernel.any_lane(m) {
				bits := kernel.pack(m)
				ws := kernel.pack(kernel.below(b, ' ' + 1))
				if intrinsics.expect((bits << 1) & ws == 0 && (bits >> 63 == 0 || (pos + 64 < hi && base[pos + 64] > ' ')), true) {
					count += u64(intrinsics.count_ones(bits))
					pos += 64
					continue
				}
				for bits != 0 {
					bit := u64(intrinsics.count_trailing_zeros(bits))
					bits &= bits - 1
					after := pos + bit + 1
					count += 1
					if after >= hi {
						return count
					}
					if base[after] > ' ' {
						continue
					}
					q := kernel.skip_ws(base[after:], end)
					pos = u64(intrinsics.ptr_sub(q, base))
					if pos >= hi {
						return count
					}
					continue block_loop
				}
			}
			pos += 64
		}
		if pos >= hi {
			return count + 1
		}
	}
	for pos < hi {
		count += 1
		i := kernel.index_byte(src[pos:hi], '\n')
		if i < 0 {
			return count
		}
		q := kernel.skip_ws(base[pos + u64(i) + 1:], end)
		pos = u64(intrinsics.ptr_sub(q, base))
	}
	return count
}

// Counts non-empty records in `src[lo:hi]` under `.Lines` or `.Seq`, matching `record_frame` exactly.
@(private)
count_delim_records :: proc "contextless" (src: []u8, lo, hi: u64, framing: tape.Framing, $S: Spec) -> (count: u64) #no_bounds_check {
	if framing == .Lines {
		return count_lines_records(src, lo, hi)
	}
	base := raw_data(src)
	end := base[hi:]
	for pos := lo; pos < hi; {
		w := skip_white_spec(base[pos:], end, S)
		p := u64(intrinsics.ptr_sub(w, base))
		if p >= hi {
			break
		}
		if src[p] == 0x1e {
			pos = p + 1
			continue
		}
		count += 1
		i := kernel.index_byte(src[p:hi], 0x1e)
		if i < 0 {
			break
		}
		pos = p + u64(i) + 1
	}
	return
}
