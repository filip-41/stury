package yaml

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel chunked execution for multi-document `.Concatenated` YAML streams over `Options.runner`.
// Cuts chunks only at column-0 `\n---` document boundaries (never separating directives from their `---`) and marks
// any chunk with faults or count/alignment drift as `astray` so `build.records_*_chunks` falls back to serial.

@(private = "file")
YAML_CHUNK_MIN_BYTES :: 1024

@(private = "file")
Chunk_Context :: struct {
	src:       []u8,
	opts:      Options,
	max_bytes: u64,
}

@(private = "file")
chunk_context_of :: #force_inline proc "contextless" (r: ^Records) -> Chunk_Context {
	return {src = r.src, opts = r.opts, max_bytes = r.max_bytes}
}

@(private = "file")
chunk_records_prepare :: #force_inline proc "contextless" (
	lr: ^Records, ctx: Chunk_Context, chunk: ^tape.Record_Chunk, inited: ^bool, $S: Spec, scratch: runtime.Allocator,
) -> bool {
	if !inited^ {
		lr^ = {}
		lr.records = {src = ctx.src[:chunk.hi], opts = ctx.opts, framing = .Concatenated, pos = chunk.lo, at = .Open, max_bytes = ctx.max_bytes}
		lr.opts.runner, lr.opts.scratch = nil, scratch
		lr.spec = S
		lr.skip = yaml_records_skip
		inited^ = true
		return true
	}
	lr.src, lr.pos, lr.index, lr.err, lr.at = ctx.src[:chunk.hi], chunk.lo, 0, nil, .Open
	lr.skip_line = false
	return false
}

// Estimates a byte window covering ~`cap` YAML documents starting at `pos` when `delim_window_end` sampled lines.
@(private = "file", require_results)
yaml_initial_window :: proc "contextless" (src: []u8, pos: u64, cap: int) -> u64 #no_bounds_check {
	n := u64(len(src))
	if pos >= n || cap <= 0 {
		return n
	}
	cur := pos
	samples: u64
	for samples < 4 {
		cut, found := next_yaml_cut(src, 0, cur, n, false)
		if !found {
			return n
		}
		cur = cut
		samples += 1
	}
	avg := max((cur - pos) / samples, 64)
	end, _ := build.window_end(pos, n, 0, avg, cap)
	return end
}

// Cuts `src[pos:limit_end]` into parallel chunks on safe `\n---` document boundaries, snapping `win_end < len(src)`
// forward to the next document boundary so no chunk ends mid-document.
@(private = "file", require_results)
cut_yaml_chunks :: proc "contextless" (
	full_src: []u8, pos, win_end: u64, runner: ^tape.Runner, chunks: []tape.Record_Chunk, cap := 0,
) -> (nc: int) #no_bounds_check {
	n := u64(len(full_src))
	if pos >= n {
		return 0
	}
	limit_end := min(win_end, n)
	if limit_end < n {
		if snapped, found := next_yaml_cut(full_src, 0, limit_end, n, false); found {
			limit_end = snapped
		} else {
			limit_end = n
		}
	}
	if limit_end <= pos {
		return 0
	}
	rem := limit_end - pos
	want: int
	if cap > 0 {
		want = min(tape.chunk_want(runner, rem, 1, 16 * YAML_CHUNK_MIN_BYTES), cap / 8)
	} else {
		want = tape.chunk_want(runner, rem, 4, tape.PARALLEL_FROM)
	}
	snap_yaml :: proc "contextless" (s: []u8, target, lim: u64, _: struct{}) -> (u64, bool) {
		return next_yaml_cut(s, 0, target, lim, false)
	}
	return tape.cut_chunks_with(full_src, pos, limit_end, chunks, want, struct{}{}, snap_yaml)
}

// Counts YAML documents in `src[lo:hi]` aligned on document boundaries. Any mismatch caused by malformed syntax or
// non-LF breaks is caught by the worker's `astray` check and retried serially.
@(private = "file", require_results)
count_yaml_docs :: proc "contextless" (src: []u8, lo, hi: u64) -> (count: u64) #no_bounds_check {
	lim := min(hi, u64(len(src)))
	i := lo
	in_doc := false
	for i < lim {
		k := kernel.index_byte(src[i:lim], '\n')
		end := i + u64(k) if k >= 0 else lim
		ls := i
		if ls + 3 <= end && src[ls] == 0xef && src[ls + 1] == 0xbb && src[ls + 2] == 0xbf {
			ls += 3
		}
		if ls < end {
			b0 := src[ls]
			if b0 == '-' && marker_slice_at(src, ls) == '-' {
				count += 1
				in_doc = true
			} else if b0 == '.' && marker_slice_at(src, ls) == '.' {
				in_doc = false
			} else if b0 == '%' {
				in_doc = false
			} else if !in_doc {
				j := ls
				for j < end && (src[j] == ' ' || src[j] == '\t' || src[j] == '\r') {
					j += 1
				}
				if j < end && src[j] != '#' {
					count += 1
					in_doc = true
				}
			}
		}
		i = end + 1 if k >= 0 else lim
	}
	return count
}

// Whether `src[lo:hi]` contains any non-comment, non-blank, non-`...` content (detecting under-counted documents).
@(private = "file", require_results)
has_more_yaml_content :: proc "contextless" (src: []u8, lo, hi: u64) -> bool #no_bounds_check {
	lim := min(hi, u64(len(src)))
	i := lo
	for i < lim {
		k := kernel.index_byte(src[i:lim], '\n')
		end := i + u64(k) if k >= 0 else lim
		ls := i
		if ls + 3 <= end && src[ls] == 0xef && src[ls + 1] == 0xbb && src[ls + 2] == 0xbf {
			ls += 3
		}
		if ls < end {
			if src[ls] == '.' && marker_slice_at(src, ls) == '.' {
				// Bare `...` end marker carries no document.
			} else {
				j := ls
				for j < end && (src[j] == ' ' || src[j] == '\t' || src[j] == '\r') {
					j += 1
				}
				if j < end && src[j] != '#' {
					return true
				}
			}
		}
		i = end + 1 if k >= 0 else lim
	}
	return false
}

@(private = "file")
Yaml_Batch_Head :: struct {
	ctx:            Chunk_Context,
	pos:            u64,
	out:            []tape.Record,
	read:           tape.Read_Options,
	initial_window: bool,
}

@(private = "file")
yaml_cut_window :: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int {
	d := (^Yaml_Batch_Head)(data)
	end := win_end
	if d.initial_window && end < u64(len(d.ctx.src)) {
		end = max(end, yaml_initial_window(d.ctx.src, d.pos, cap))
	}
	return cut_yaml_chunks(d.ctx.src, d.pos, end, d.ctx.opts.runner, chunks, cap)
}

@(private = "file")
yaml_count_chunk :: proc(data: rawptr, chunk: ^tape.Record_Chunk, _: int) {
	d := (^Yaml_Batch_Head)(data)
	chunk.count = count_yaml_docs(d.ctx.src, chunk.lo, chunk.hi)
}

@(private)
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	if r.framing == .Concatenated && !r.skip_line && build.can_parallel_records(r, len(out), 1, allow_quarantine = true) && tape.validate_dups(&FORMATS[S], r.opts) {
		if n, done := records_validate_parallel(r, out, S, LAX, caller); done {
			return n
		}
	}
	return records_validate_one(r, out, S, LAX, caller)
}

@(private = "file")
records_validate_parallel :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> (int, bool) {
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := cut_yaml_chunks(r.src, r.pos, u64(len(r.src)), r.opts.runner, chunks[:])
	if nc < 2 {
		return 0, false
	}
	run_worker :: proc(data: rawptr, w: ^build.Validate_Worker) {
		ctx := (^Chunk_Context)(data)^
		lr: Records = ---
		inited := false
		for {
			k, ok := build.worker_cursor_next(&w.claim, len(w.chunks))
			if !ok {
				break
			}
			chunk := &w.chunks[k]
			chunk_records_prepare(&lr, ctx, chunk, &inited, S, w.scratch)
			buf: [1]tape.Record = ---
			got := records_validate_one(&lr, buf[:], S, LAX, w.alloc)
			if got > 0 || lr.err != nil || (lr.pos < chunk.hi && has_more_yaml_content(ctx.src, lr.pos, chunk.hi)) {
				// Any fault or misaligned chunk falls back to serial from `chunk.lo` so errors match the serial walk.
				chunk.astray = true
				return
			}
			chunk.count = lr.index
			chunk.end_pos = chunk.hi
		}
	}
	ctx := chunk_context_of(r)
	return build.records_validate_chunks(r, out, chunks[:nc], caller, &ctx, run_worker)
}

@(private)
records_next_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	cap := len(out)
	if r.framing == .Concatenated && !r.skip_line && build.can_parallel_records(r, cap) && tape.validate_dups(&FORMATS[S], r.opts) {
		if n, done := records_next_parallel(r, out, cap, S, LAX, caller); done {
			return n
		}
	}
	return records_next_one(r, out, S, LAX, caller)
}

@(private = "file")
records_next_parallel :: #force_no_inline proc(
	r: ^Records, out: []tape.Record, cap: int,
	$S: Spec, $LAX: bool, caller: runtime.Allocator,
) -> (int, bool) {
	run_worker :: proc(data: rawptr, w: ^build.Next_Worker) {
		d := (^Yaml_Batch_Head)(data)
		lr: Records = ---
		inited := false
		for {
			k, ok := build.worker_cursor_next(&w.claim, len(w.chunks))
			if !ok {
				break
			}
			chunk := &w.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			chunk_records_prepare(&lr, d.ctx, chunk, &inited, S, w.scratch)
			got := records_next_one(&lr, d.out[chunk.offset:][:chunk.limit], S, LAX, w.alloc)
			if lr.err != nil || got != chunk.limit || (chunk.limit == int(chunk.count) && has_more_yaml_content(d.ctx.src, lr.pos, chunk.hi)) {
				chunk.astray = true
				return
			}
			chunk.done = got
			chunk.end_pos = chunk.hi if chunk.limit == int(chunk.count) else lr.pos
		}
	}
	hd := Yaml_Batch_Head{ctx = chunk_context_of(r), pos = r.pos, out = out, initial_window = r.index < 16}
	return build.records_next_chunks(r, &FORMATS[S], '\n', cap, caller, &hd, yaml_cut_window, yaml_count_chunk, run_worker, skip_delim_est = hd.initial_window)
}

@(private)
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	cap := min(len(out), len(docs))
	if r.framing == .Concatenated && !r.skip_line && build.can_parallel_records(r, cap) {
		if n, done := records_scan_parallel(r, demand, out, docs, cap, S, LAX, read, caller); done {
			return n
		}
	}
	return records_scan_one(r, demand, out, docs, S, LAX, read, caller)
}

@(private = "file")
records_scan_parallel :: #force_no_inline proc(
	r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, cap: int,
	$S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator,
) -> (int, bool) {
	Scan_Data :: struct {
		using head: Yaml_Batch_Head,
		demand:     ^tape.Demand,
		docs:       []tape.Document,
	}
	run_worker :: proc(data: rawptr, w: ^build.Scan_Worker, wid: int) {
		d := (^Scan_Data)(data)
		block := &w.blocks[wid].block
		lr: Records = ---
		inited := false
		lent: []tape.Node
		defer if inited {
			block^ = lr.block
		}
		for {
			k, ok := build.worker_cursor_next(&w.claim, len(w.chunks))
			if !ok {
				break
			}
			chunk := &w.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			if chunk_records_prepare(&lr, d.ctx, chunk, &inited, S, w.scratch) {
				lr.block = block^
			}
			got := records_scan_one(&lr, d.demand, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], S, LAX, d.read, block.backing, w.batch_alloc, true, &lent)
			if lr.err != nil || got != chunk.limit || (chunk.limit == int(chunk.count) && has_more_yaml_content(d.ctx.src, lr.pos, chunk.hi)) {
				chunk.astray = true
				return
			}
			chunk.done = got
			chunk.end_pos = chunk.hi if chunk.limit == int(chunk.count) else lr.pos
		}
	}
	sd := Scan_Data{head = {ctx = chunk_context_of(r), pos = r.pos, out = out, read = read, initial_window = r.index < 16}, demand = demand, docs = docs}
	return build.records_scan_chunks(r, &FORMATS[S], demand, docs, '\n', cap, caller, &sd, yaml_cut_window, yaml_count_chunk, run_worker, skip_delim_est = sd.initial_window)
}
