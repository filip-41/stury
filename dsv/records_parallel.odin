package dsv

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel chunked execution for delimited record streams (`records_validate`, `records_find`, `records_scan`).

// Per-call metadata copied by value for parallel worker chunks so `&r` never escapes across `fan_workers`.
@(private)
Chunk_Context :: struct {
	src:       []u8,
	opts:      Options,
	framing:   tape.Framing,
	max_bytes: u64,
	p:         Pass_Options,
	width:     int,
	count:     int,
	fold:      bool,
	held:      []tape.Token,
	head:      []u8,
}

// Captures parallel chunk invariants from `r` by value so `&r` is not captured inside parallel worker jobs.
@(private)
chunk_context_of :: #force_inline proc "contextless" (r: ^Records) -> Chunk_Context {
	return {
		src       = r.src,
		opts      = r.opts,
		framing   = r.framing,
		max_bytes = r.max_bytes,
		p         = r.p,
		width     = r.width,
		count     = r.count,
		fold      = r.fold,
		held      = r.held,
		head      = r.head,
	}
}

// Initializes caller-owned unzeroed `lr` (`Records = ---`) on its first parallel chunk or retargets it to `chunk` on
// subsequent chunks, preserving `lr.block`. Returns `true` when `lr` was freshly initialized.
@(private)
chunk_records_prepare :: #force_inline proc "contextless" (lr: ^Records, ctx: Chunk_Context, chunk: ^tape.Record_Chunk, inited: ^bool, $S: Spec, scratch: runtime.Allocator) -> bool {
	if !inited^ {
		lr.records = {src = ctx.src[:chunk.hi], opts = ctx.opts, framing = ctx.framing, pos = chunk.lo, at = .Open, max_bytes = ctx.max_bytes}
		lr.opts.runner, lr.opts.scratch = nil, scratch
		lr.spec, lr.p, lr.width, lr.count = S, ctx.p, ctx.width, ctx.count
		lr.refuse, lr.fold, lr.clip, lr.comment_lo, lr.skip_lo = false, ctx.fold, 0, 0, 0
		lr.held, lr.head, lr.head_lo = ctx.held, ctx.head, 0
		lr.frame, lr.scan = {}, {}
		lr.open, lr.started, lr.carried = false, false, false
		inited^ = true
		return true
	}
	lr.src, lr.pos, lr.index, lr.err, lr.at = ctx.src[:chunk.hi], chunk.lo, 0, nil, .Open
	lr.width, lr.clip, lr.comment_lo, lr.skip_lo = ctx.width, 0, 0, 0
	lr.open, lr.carried = false, false
	return false
}

@(private)
can_parallel_records :: #force_inline proc "contextless" (r: ^Records, cap, min_cap: int, check_steps := false) -> bool {
	return r.opts.runner != nil && r.opts.runner.threads > 0 && r.opts.pieces == nil && r.quarantine == nil &&
		(!check_steps || r.opts.budget.steps == 0) && !r.open && r.at != .Done &&
		cap >= min_cap && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM
}

@(private)
Dsv_Batch_Head :: struct {
	ctx:    Chunk_Context,
	pos:    u64,
	out:    []tape.Record,
	read:   tape.Read_Options,
	caller: runtime.Allocator,
}

@(private)
dsv_cut_window_for :: proc($S: Spec) -> proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int {
	return proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int {
		d := (^Dsv_Batch_Head)(data)
		return plan_dsv_records_chunks(d.ctx.src[:win_end], d.pos, S, d.ctx.p, d.ctx.opts.runner, chunks, d.caller, cap, win_end < u64(len(d.ctx.src)))
	}
}

@(private)
dsv_count_chunk_for :: proc($S: Spec) -> proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int) {
	return proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int) {
		d := (^Dsv_Batch_Head)(data)
		chunk.count = count_dsv_records(d.ctx.src, chunk.lo, chunk.hi, S, d.ctx.p)
	}
}

// Whether any record in `recs` has a CSV quote fault that may change quote parity across a parallel chunk seam.
@(private)
has_quote_fault :: proc "contextless" (recs: []tape.Record) -> bool {
	for rec in recs {
		if is_quote_fault(rec.err) {
			return true
		}
	}
	return false
}

// Whether `err` is a CSV quote fault that may change quote parity across a parallel chunk seam.
@(private)
is_quote_fault :: proc "contextless" (err: tape.Error) -> bool {
	f, ok := err.(tape.Fault)
	if !ok {
		return false
	}
	d := Detail(f.detail)
	return f.kind == .Truncated || d == .Open_Quote || d == .Bare_Quote || d == .After_Quote
}

@(private)
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walked_by(container_of(r, Records, "records"), S, lo, cut, alone, h, regs, a, ctx, hook.no_hook)
	}
	if !records_hold(r, S, caller) {
		return 0
	}
	defer records_release(r, caller)
	// The run's walk counts cells, which it does only in a text that fits `Token.n`.
	// In pieces the run starts once a window has held the header.
	if r.at == .Start && r.opts.pieces != nil || u64(len(r.src)) > u64(max(u32)) || !tape.validate_dups(nil, r.opts) || r.max_bytes != 0 || r.quarantine != nil {
		return build.records_validate(r, out, &FORMATS[S], &RULES, caller, frame, walk)
	}
	n: int
	if can_parallel_records(r, len(out), 1, true) {
		if r.width == 0 {
			n += build.records_validate(r, out[n:n + 1], &FORMATS[S], &RULES, caller, frame, walk, true)
		}
		if n < len(out) && r.at != .Done && r.width > 0 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM {
			chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
			if nc := plan_dsv_records_chunks(r.src, r.pos, S, r.p, r.opts.runner, chunks[:], caller); nc >= 2 {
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
						bad_out := &w.bads[k]
						astray := false
						for len(bad_out) < w.max_bad && lr.at != .Done {
							if records_run(&lr, S) || lr.at == .Done {
								break
							}
							read := lr.index
							buf: [1]tape.Record = ---
							got := build.records_validate(&lr, buf[:], &FORMATS[S], &RULES, w.alloc, frame, walk, true)
							if lr.index == read {
								break
							}
							if got == 1 {
								when S == .Csv {
									if is_quote_fault(buf[0].err) {
										chunk.astray = true
										astray = true
										break
									}
								}
								if _, err := append(bad_out, build.Bad_Entry{rec = buf[0], index_after = lr.index, pos_after = lr.pos}); err != nil {
									chunk.fatal = err
									break
								}
							}
						}
						if astray {
							return
						}
						chunk.count = lr.index
						chunk.end_pos = lr.pos
						if chunk.fatal == nil {
							chunk.fatal = lr.err
						}
					}
				}
				ctx := chunk_context_of(r)
				got, done := build.records_validate_chunks(r, out[n:], chunks[:nc], caller, &ctx, run_worker)
				n += got
				if done {
					return n
				}
			}
		}
	}
	for n < len(out) && r.at != .Done {
		if !r.open {
			if records_run(r, S) || r.at == .Done {
				break
			}
		}
		// The record the run faulted in, judged alone, or the one whose framing the last window left open.
		read := r.index
		n += build.records_validate(r, out[n:n + 1], &FORMATS[S], &RULES, caller, frame, walk, true)
		if r.index == read {
			break
		}
	}
	records_run_window_end(r)
	return n
}

@(private)
records_find_as :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walked_by(container_of(r, Records, "records"), S, lo, cut, alone, h, regs, a, ctx, build.finder_hook)
	}
	if !records_hold(r, S, caller, true) {
		return 0
	}
	defer records_release(r, caller)
	cap := min(len(out), len(answers))
	n: int
	if can_parallel_records(r, cap, 64) {
		if r.width == 0 {
			n += build.records_find(r, path, out[:1], answers[:1], &FORMATS[S], &RULES, read, caller, tape.number_respell, nil, frame, walk)
		}
		if cap - n >= 64 && r.at != .Done && r.width > 0 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM {
			Find_Data :: struct {
				using head: Dsv_Batch_Head,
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
					got, fb := records_find_fast(&lr, d.path, d.out[chunk.offset:][:chunk.limit], d.answers[chunk.offset:][:chunk.limit], S, d.read, w.alloc)
					if fb {
						got += build.records_find(&lr, d.path, d.out[chunk.offset + got:][:chunk.limit - got], d.answers[chunk.offset + got:][:chunk.limit - got], &FORMATS[S], &RULES, d.read, w.alloc, tape.number_respell, nil, frame, walk)
					}
					when S == .Csv {
						if has_quote_fault(d.out[chunk.offset:][:got]) {
							chunk.astray = true
							return
						}
					}
					chunk.done, chunk.end_pos, chunk.fatal = got, lr.pos, lr.err
				}
			}
			fd := Find_Data{head = {ctx = chunk_context_of(r), pos = r.pos, out = out[n:], read = read, caller = caller}, path = path, answers = answers[n:]}
			got, done := build.records_find_chunks(r, &FORMATS[S], path, '\n', cap - n, caller, &fd, dsv_cut_window_for(S), dsv_count_chunk_for(S), run_worker)
			n += got
			if done {
				return n
			}
		}
	}
	fast_n, fb := records_find_fast(r, path, out[n:], answers[n:], S, read, caller)
	n += fast_n
	if !fb {
		return n
	}
	return n + build.records_find(r, path, out[n:], answers[n:], &FORMATS[S], &RULES, read, caller, tape.number_respell, nil, frame, walk)
}

@(private)
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walked_by(container_of(r, Records, "records"), S, lo, cut, alone, h, regs, a, ctx, build.scanner_columns_hook)
	}
	if !records_hold(r, S, caller, true) {
		return 0
	}
	defer records_release(r, caller)
	cap := min(len(out), len(docs))
	if can_parallel_records(r, cap, 64) {
		saved_width := r.width
		if r.width == 0 {
			if first := record_start(r.src, int(r.pos), r.p.comment); first < len(r.src) {
				r.width = scan_record_clipped(r.src, first, 0, S, r.p.delim).cells
			}
		}
		if r.width > 0 {
			Scan_Data :: struct {
				using head:  Dsv_Batch_Head,
				demand:      ^tape.Demand,
				docs:        []tape.Document,
				saved_width: int,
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
					got, fb := records_scan_fast(&lr, d.demand, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], S, d.read, block.backing, w.batch_alloc, true)
					if fb {
						got += build.records_scan(&lr, d.demand, d.out[chunk.offset + got:][:chunk.limit - got], d.docs[chunk.offset + got:][:chunk.limit - got], &FORMATS[S], &RULES, d.read, block.backing, nil, node_bound, frame, walk, w.batch_alloc, true, &lent)
					}
					if k == 0 && d.saved_width == 0 && got > 0 && d.out[chunk.offset].err != nil {
						chunk.astray = true
						return
					}
					when S == .Csv {
						if has_quote_fault(d.out[chunk.offset:][:got]) {
							chunk.astray = true
							return
						}
					}
					chunk.done, chunk.end_pos, chunk.fatal = got, lr.pos, lr.err
				}
			}
			sd := Scan_Data{head = {ctx = chunk_context_of(r), pos = r.pos, out = out, read = read, caller = caller}, demand = demand, docs = docs, saved_width = saved_width}
			saved_pos, saved_index, saved_at := r.pos, r.index, r.at
			if n, done := build.records_scan_chunks(r, &FORMATS[S], demand, docs, '\n', cap, caller, &sd, dsv_cut_window_for(S), dsv_count_chunk_for(S), run_worker); done {
				return n
			}
			r.pos, r.index, r.at = saved_pos, saved_index, saved_at
		}
		r.width = saved_width
	}
	got, fb := records_scan_fast(r, demand, out, docs, S, read, caller, {}, false)
	if fb {
		got += build.records_scan(r, demand, out[got:], docs[got:], &FORMATS[S], &RULES, read, caller, nil, node_bound, frame, walk, {}, got > 0)
	}
	if p := r.opts.pieces; p != nil && r.skip_lo != 0 && r.at != .Done {
		p.keep = min(p.keep, u64(r.skip_lo - 1))
	}
	return got
}
