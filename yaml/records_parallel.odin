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

@(private)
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

// Finds the next safe column-0 `\n---` document boundary in `src[from:hi]`, returning the byte offset of `---`.
@(private = "file", require_results)
find_yaml_cut :: proc "contextless" (src: []u8, from, hi: u64) -> (u64, bool) #no_bounds_check {
	lim := min(hi, u64(len(src)))
	if from >= lim {
		return 0, false
	}
	i := from
	for i < lim {
		k := kernel.index_byte(src[i:lim], '\n')
		if k < 0 {
			break
		}
		lf := i + u64(k)
		next := lf + 1
		if next + 3 <= lim && src[next] == '-' && marker_slice_at(src, next) == '-' && opens_past(src, lf) {
			return next, true
		}
		i = next
	}
	return 0, false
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
		cut, found := find_yaml_cut(src, cur, n)
		if !found {
			return n
		}
		cur = cut
		samples += 1
	}
	avg := max((cur - pos) / samples, 64)
	est := u64(cap) * avg
	pad := est / 4
	if est >= n - pos - pad {
		return n
	}
	return pos + est + pad
}

// Cuts `src[pos:limit_end]` into parallel chunks on safe `\n---` document boundaries, snapping `win_end < len(src)`
// forward to the next document boundary so no chunk ends mid-document.
@(private, require_results)
cut_yaml_chunks :: proc "contextless" (
	full_src: []u8, pos, win_end: u64, runner: ^tape.Runner, chunks: []tape.Record_Chunk, cap := 0,
) -> (nc: int) #no_bounds_check {
	n := u64(len(full_src))
	if pos >= n {
		return 0
	}
	limit_end := min(win_end, n)
	if limit_end < n {
		if snapped, found := find_yaml_cut(full_src, limit_end, n); found {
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
	if runner != nil && runner.threads > 0 {
		if cap > 0 {
			workers := runner.threads + 1
			want = min(workers, cap / 8, int(rem) / YAML_CHUNK_MIN_BYTES)
		} else {
			CHUNKS_PER_THREAD :: 4
			workers := min(runner.threads, max(int) / CHUNKS_PER_THREAD - 1) + 1
			min_bytes := max(tape.PARALLEL_FROM / 16, 1)
			want = min(workers * CHUNKS_PER_THREAD, int(rem) / min_bytes)
		}
	}
	want = min(want, len(chunks))
	if want < 2 {
		return 0
	}
	step, extra := rem / u64(want), rem % u64(want)
	lo := pos
	for k in 0 ..< want {
		hi := limit_end
		if k < want - 1 {
			target := pos + step * u64(k + 1) + extra * u64(k + 1) / u64(want)
			if target <= lo {
				continue
			}
			if cut, found := find_yaml_cut(full_src, target, limit_end); found {
				hi = cut
			} else {
				hi = limit_end
			}
		}
		if hi > lo {
			chunks[nc] = {lo = lo, hi = hi, end_pos = hi}
			nc += 1
			lo = hi
		}
		if lo >= limit_end {
			break
		}
	}
	return nc
}

// Counts YAML documents in `src[lo:hi]` aligned on document boundaries. Any mismatch caused by malformed syntax or
// non-LF breaks is caught by the worker's `astray` check and retried serially.
@(private, require_results)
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
	ctx:  Chunk_Context,
	pos:  u64,
	seen: u64,
	out:  []tape.Record,
	read: tape.Read_Options,
}

@(private = "file")
yaml_cut_window :: proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int {
	d := (^Yaml_Batch_Head)(data)
	end := win_end
	if d.seen < 16 && end < u64(len(d.ctx.src)) {
		end = max(end, yaml_initial_window(d.ctx.src, d.pos, cap))
	}
	return cut_yaml_chunks(d.ctx.src, d.pos, end, d.ctx.opts.runner, chunks, cap)
}

@(private = "file")
yaml_count_chunk :: proc(data: rawptr, chunk: ^tape.Record_Chunk, _: int) {
	d := (^Yaml_Batch_Head)(data)
	chunk.count = count_yaml_docs(d.ctx.src, chunk.lo, chunk.hi)
}

@(private = "file")
can_parallel_batch :: #force_inline proc "contextless" (r: ^Records, cap: int) -> bool {
	return r.framing == .Concatenated && !r.skip_line && r.opts.runner != nil && r.opts.runner.threads > 0 &&
		r.opts.pieces == nil && r.quarantine == nil && r.at != .Done && cap >= 64 &&
		len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM
}

@(private)
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	n := 0
	if r.framing == .Concatenated && !r.skip_line && r.opts.runner != nil && r.opts.runner.threads > 0 &&
	   r.opts.pieces == nil && r.at != .Done && len(out) > 0 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM &&
	   tape.validate_dups(&FORMATS[S], r.opts) {
		done: bool
		if n, done = records_validate_parallel(r, out, S, LAX, caller); done {
			return n
		}
	}
	return n + records_validate_one(r, out[n:], S, LAX, caller)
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
			k, ok := build.validate_worker_next(w)
			if !ok {
				break
			}
			chunk := &w.chunks[k]
			chunk_records_prepare(&lr, ctx, chunk, &inited, S, w.scratch)
			buf: [1]tape.Record = ---
			got := records_validate_one(&lr, buf[:], S, LAX, w.alloc)
			if got > 0 || lr.err != nil || (lr.pos < chunk.hi && has_more_yaml_content(ctx.src, lr.pos, chunk.hi)) {
				// Any fault or misaligned chunk falls back to serial from `chunk.lo` for exact error parity.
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
records_find_as :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	cap := min(len(out), len(answers))
	if can_parallel_batch(r, cap) && tape.path_dups(&FORMATS[S], r.opts) {
		if n, done := records_find_parallel(r, path, out, answers, cap, S, LAX, read, caller); done {
			return n
		}
	}
	return records_find_one(r, path, out, answers, S, LAX, read, caller)
}

@(private = "file")
records_find_parallel :: #force_no_inline proc(
	r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, cap: int,
	$S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator,
) -> (int, bool) {
	Find_Data :: struct {
		using head: Yaml_Batch_Head,
		path:       []tape.Step,
		answers:    []tape.Span_Answer,
	}
	run_worker :: proc(data: rawptr, w: ^build.Find_Worker) {
		d := (^Find_Data)(data)
		lr: Records = ---
		inited := false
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
			chunk_records_prepare(&lr, d.ctx, chunk, &inited, S, w.scratch)
			got := records_find_one(&lr, d.path, d.out[chunk.offset:][:chunk.limit], d.answers[chunk.offset:][:chunk.limit], S, LAX, d.read, w.alloc)
			if lr.err != nil || got != chunk.limit || (chunk.limit == int(chunk.count) && has_more_yaml_content(d.ctx.src, lr.pos, chunk.hi)) {
				chunk.astray = true
				return
			}
			chunk.done = got
			chunk.end_pos = chunk.hi if chunk.limit == int(chunk.count) else lr.pos
		}
	}
	saved_pos, saved_index, saved_at := r.pos, r.index, r.at
	fd := Find_Data{head = {chunk_context_of(r), r.pos, r.index, out, read}, path = path, answers = answers}
	if n, done := build.records_find_chunks(r, &FORMATS[S], path, '\n', cap, caller, &fd, yaml_cut_window, yaml_count_chunk, run_worker); done {
		return n, true
	}
	r.pos, r.index, r.at = saved_pos, saved_index, saved_at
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
		block := &w.blocks[wid]
		lr: Records = ---
		inited := false
		lent: []tape.Node
		defer if inited {
			block^ = lr.block
		}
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
	saved_pos, saved_index, saved_at := r.pos, r.index, r.at
	sd := Scan_Data{head = {chunk_context_of(r), r.pos, r.index, out, read}, demand = demand, docs = docs}
	if n, done := build.records_scan_chunks(r, &FORMATS[S], demand, docs, '\n', cap, caller, &sd, yaml_cut_window, yaml_count_chunk, run_worker); done {
		return n, true
	}
	r.pos, r.index, r.at = saved_pos, saved_index, saved_at
	return 0, false
}
