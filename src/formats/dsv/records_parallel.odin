package dsv

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel chunked execution and batched validate-run engine for delimited record streams (`records_validate`,
// `records_find`, `records_scan`).

// The line ends a run of records keeps, more than the records of the two blocks a fault is found past its byte within.
@(private = "file")
RUN_ENDS :: 256

// The records a validate's walk of a run of them has read, `n` of them, and the line ends of the last `RUN_ENDS`, that
// of record `k` at `ends[k % RUN_ENDS]`, so that those a fault found late in the pass are judged again alone.
@(private)
Record_Run :: struct {
	ends:     ^[RUN_ENDS]u64,
	n:        int,
	protocol: hook.Protocol({}, hook.Unused, hook.Unused, hook.Unused),
}

// Keeps the line end `at` of the record of the text at `base`, as the run goes on to its fault or its end.
// A line holding only a CR is no record, so the byte before a record's line end is its own, which a CR of its CR LF is.
@(private)
record_run_add :: #force_inline proc "contextless" (h: ^Record_Run, base: [^]u8, at: int) #no_bounds_check {
	h.ends[h.n & (RUN_ENDS - 1)] = u64(at - int(base[at - 1] == '\r'))
	h.n += 1
}

@(private = "file")
record_run_hook :: proc "contextless" (h: ^Record_Run, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return s, .Next
}

// Judges the next records of `r` in one walk that keeps each record's span, into `out`, and returns how many. The walk
// stops once it holds `len(out)`, and the records end with the text. A walk that faults keeps the records before the
// one it faulted in, which the caller judges alone, so that its fault and its end are the ones a record's own walk
// gives. A record holds one container, so no step budget stops its walk, and a walk that counts cells judges no header
// and infers no kind, so it runs the instance of the default options for those. In a text in pieces `window_end` says
// the walk read the window to its end: its pass is kept in the read's state, and the next window's walk reads on from
// the block it stopped before, so no byte is read twice.
@(private = "file")
records_run :: proc(r: ^Records, $S: Spec) -> (window_end: bool) {
	// The line ends are read only where the run wrote them, so they are left unset, which an array local is.
	ends: [RUN_ENDS]u64 = ---
	h := Record_Run{ends = &ends}
	p := r.p
	p.limit += 1
	p.no_header, p.infer = false, false
	regs: hook.Regs
	pieces := r.opts.pieces
	if pieces == nil {
		w: Pass(S, Record_Run, false, {})
		records_run_start(&w, r, &h)
		res := run(&w, r.src, r.pos, p, &regs, record_run_hook)
		records_ran(r, &w, &h, res)
		return false
	}
	W :: Pass(S, Record_Run, true, {})
	s, lists, err := piece_open_state(pieces)
	if err == nil && s.memo == nil {
		_, err = piece_memo_alloc(s, W, lists)
	}
	if err != nil {
		r.err, r.at = err, .Done
		return false
	}
	w := (^W)(s.memo)
	if !r.carried {
		w^ = {}
		records_run_start(w, r, (^Record_Run)(nil))
		w.piece[0] = s
	}
	w.n, w.h, w.keys = len(r.src), &h, r.held
	defer w.h = nil
	s.started, s.more = r.carried, !pieces.last
	res := run(w, r.src, r.pos, p, &regs, record_run_hook)
	records_ran(r, w, &h, res)
	r.carried = u8(res) == hook.WALK_MORE
	if r.carried {
		// The record the window's end cut is framed from its first byte if the next window finds it faults.
		r.pos = u64(w.rec_lo)
	}
	r.frame = {i = int(r.pos)}
	return r.carried
}

// Starts the pass `w` of the run of records of `r` at `pos`, inside the root array of a text of records.
@(private = "file")
records_run_start :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), r: ^Records, h: ^H) {
	pass_start(w, len(r.src), h, r.p, 0)
	w.width, w.opened, w.unclosed, w.keys = r.width, true, true, r.held
}

// Takes the `n` records the run's pass `w` kept in `out`, which ended with `res`, as `records_run` says, and returns
// how many the run read.
@(private = "file")
records_ran :: proc(r: ^Records, w: ^Pass($S, $H, $LAX, $C), h: ^Record_Run, res: hook.Walk_Result) #no_bounds_check {
	n, kept := h.n, h.n
	if u8(res) != 0 && u8(res) < hook.WALK_MORE {
		// A record whose line end may be at or past the fault is left to the record's own walk. The pass finds a
		// fault at most two blocks past its byte, which hold fewer than `RUN_ENDS` records.
		fault := u64(res) >> 16
		for n > 0 && kept - n < RUN_ENDS && h.ends[(n - 1) & (RUN_ENDS - 1)] + 1 >= fault {
			n -= 1
		}
	}
	r.index += u64(n)
	if n > 0 {
		// Past the last record's LF, which follows its CR when it has one.
		end := h.ends[(n - 1) & (RUN_ENDS - 1)]
		r.pos = end + 1 + u64(r.src[end] == '\r')
	}
	if u8(res) == 0 {
		// The text's last record, which no LF ends, unless its last line is a comment line.
		if w.rec_lo < len(r.src) && w.in_comment == 0 {
			r.index += 1
			n += 1
		}
		r.pos, r.at = u64(len(r.src)), .Done
	}
	if r.width == 0 && n > 0 {
		r.width = w.width
	}
}

// Sets the pieces of the records `r` of a text in pieces for the next window once a batch ends, as
// `tape.records_window_end` does, keeping from the record the window's end cut and the bytes before the block the
// run's pass reads next, where a UTF-8 sequence that runs into it may begin.
@(private = "file")
records_run_window_end :: proc "contextless" (r: ^Records) {
	tape.records_window_end(r)
	if p := r.opts.pieces; p != nil && r.carried {
		pos := (^Piece)(p.state).pos
		p.keep = min(p.keep, pos - min(pos, 3))
	}
}

// Per-call metadata copied by value for parallel worker chunks so `&r` never escapes across `fan_workers`.
@(private = "file")
Chunk_Context :: struct {
	src:       []u8,
	opts:      Options,
	framing:   tape.Framing,
	max_bytes: u64,
	p:         Pass_Options,
	width:           int,
	count:           int,
	has_dup_headers: bool,
	fold:            bool,
	held:            []tape.Token,
	head:            []u8,
}

// Captures parallel chunk invariants from `r` by value so `&r` is not captured inside parallel worker jobs.
@(private = "file")
chunk_context_of :: #force_inline proc "contextless" (r: ^Records) -> Chunk_Context {
	return {
		src             = r.src,
		opts            = r.opts,
		framing         = r.framing,
		max_bytes       = r.max_bytes,
		p               = r.p,
		width           = r.width,
		count           = r.count,
		has_dup_headers = r.has_dup_headers,
		fold            = r.fold,
		held            = r.held,
		head            = r.head,
	}
}

// Initializes caller-owned unzeroed `lr` (`Records = ---`) on its first parallel chunk or retargets it to `chunk` on
// subsequent chunks, preserving `lr.block`. Returns `true` when `lr` was freshly initialized.
@(private = "file")
chunk_records_prepare :: #force_inline proc "contextless" (lr: ^Records, ctx: Chunk_Context, chunk: ^tape.Record_Chunk, inited: ^bool, $S: Spec, scratch: runtime.Allocator) -> bool {
	if !inited^ {
		lr.records = {src = ctx.src[:chunk.hi], opts = ctx.opts, framing = ctx.framing, pos = chunk.lo, at = .Open, max_bytes = ctx.max_bytes}
		lr.opts.runner, lr.opts.scratch = nil, scratch
		lr.spec, lr.p, lr.width, lr.count = S, ctx.p, ctx.width, ctx.count
		lr.has_dup_headers, lr.fold, lr.clip, lr.comment_lo, lr.skip_lo = ctx.has_dup_headers, ctx.fold, 0, 0, 0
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

@(private = "file")
can_parallel_records :: #force_inline proc "contextless" (r: ^Records, cap, min_cap: int, check_steps := false) -> bool {
	return (!check_steps || r.opts.budget.steps == 0) && !r.open && build.can_parallel_records(r, cap, min_cap)
}

@(private = "file")
Dsv_Batch_Head :: struct {
	ctx:    Chunk_Context,
	pos:    u64,
	out:    []tape.Record,
	read:   tape.Read_Options,
	caller: runtime.Allocator,
}

@(private = "file")
dsv_cut_window_for :: proc($S: Spec) -> proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int {
	return proc(data: rawptr, win_end: u64, cap: int, chunks: []tape.Record_Chunk) -> int {
		d := (^Dsv_Batch_Head)(data)
		return plan_dsv_records_chunks(d.ctx.src[:win_end], d.pos, S, d.ctx.p, d.ctx.opts.runner, chunks, d.caller, cap, win_end < u64(len(d.ctx.src)))
	}
}

@(private = "file")
dsv_count_chunk_for :: proc($S: Spec) -> proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int) {
	return proc(data: rawptr, chunk: ^tape.Record_Chunk, k: int) {
		d := (^Dsv_Batch_Head)(data)
		chunk.count = count_dsv_records(d.ctx.src, chunk.lo, chunk.hi, S, d.ctx.p)
	}
}

// Whether any record in `recs` is a CSV fault that may change quote parity across a parallel chunk seam.
@(private = "file")
has_quote_fault :: proc "contextless" (src: []u8, recs: []tape.Record) -> bool {
	for rec in recs {
		if is_quote_fault(src, rec) {
			return true
		}
	}
	return false
}

// Whether `rec` is a CSV fault that may leave quote parity out of sync across a parallel chunk seam:
// either a quote fault directly, or an earlier fault (e.g. invalid UTF-8) on a record containing `"`
// whose masked bare/unclosed quote diverges from `plan_dsv_records_chunks`'s XOR quote scan.
@(private = "file")
is_quote_fault :: proc "contextless" (src: []u8, rec: tape.Record) -> bool {
	f, ok := rec.err.(tape.Fault)
	if !ok {
		return false
	}
	d := Detail(f.detail)
	if f.kind == .Truncated || d == .Open_Quote || d == .Bare_Quote || d == .After_Quote {
		return true
	}
	return rec.lo < rec.hi && rec.hi <= u64(len(src)) && kernel.index_byte(src[rec.lo:rec.hi], '"') >= 0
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
	if r.at == .Start && r.opts.pieces != nil || u64(len(r.src)) > u64(max(u32)) || r.max_bytes != 0 || r.quarantine != nil {
		return build.records_validate(r, out, &FORMATS[S], &RULES, caller, frame, walk)
	}
	n: int
	if can_parallel_records(r, len(out), 1, true) {
		if r.width == 0 {
			n += build.records_validate(r, out[n:n + 1], &FORMATS[S], &RULES, caller, frame, walk, true)
		}
		if n < len(out) && r.at != .Done && r.width > 0 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM {
			Validate_Job :: struct {
				ctx:         Chunk_Context,
				caller:      runtime.Allocator,
				split_quote: [tape.MAX_RECORD_CHUNKS]bool,
			}
			chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
			nc := tape.cut_delim_chunks(r.src, r.pos, '\n', r.opts.runner, chunks[:]) when S == .Csv else plan_dsv_records_chunks(r.src, r.pos, S, r.p, r.opts.runner, chunks[:], caller)
			if nc >= 2 {
				reset_cursor :: proc "contextless" (lr: ^Records, pos: u64) {
					lr.pos, lr.index, lr.err, lr.at, lr.open, lr.carried = pos, 0, nil, .Open, false, false
				}
				validate_step :: proc(lr: ^Records, full_src: []u8, check_quote: bool, alloc: runtime.Allocator) -> (rec: tape.Record, read: u64, got: int, quote_fault, open_quote, done: bool) {
					if records_run(lr, S) || lr.at == .Done {
						return {}, 0, 0, false, false, true
					}
					read = lr.index
					buf: [1]tape.Record = ---
					got = build.records_validate(lr, buf[:], &FORMATS[S], &RULES, alloc, frame, walk, true)
					if lr.index == read {
						return {}, read, got, false, false, true
					}
					if got == 1 {
						rec = buf[0]
						when S == .Csv {
							if check_quote && is_quote_fault(full_src, rec) {
								f, ok_f := rec.err.(tape.Fault)
								open_quote = ok_f && f.kind == .Truncated && Detail(f.detail) == .Open_Quote
								quote_fault = true
							}
						}
					}
					return
				}
				run_worker :: proc(data: rawptr, w: ^build.Validate_Worker) {
					vj := (^Validate_Job)(data)
					ctx := vj.ctx
					lr: Records = ---
					inited := false
					for {
						k, ok := build.worker_cursor_next(&w.claim, len(w.chunks))
						if !ok {
							break
						}
						chunk := &w.chunks[k]
						if chunk.lo >= chunk.hi {
							chunk.count = 0
							chunk.end_pos = chunk.lo
							continue
						}
						chunk_records_prepare(&lr, ctx, chunk, &inited, S, w.scratch)
						bad_out := &w.bads[k].entries
						when S == .Csv {
							astray := false
							split := false
						}
						for len(bad_out) < w.max_bad && lr.at != .Done {
							rec, read, got, quote_fault, open_quote, done := validate_step(&lr, ctx.src, true, w.alloc)
							if done {
								break
							}
							if got == 1 {
								when S == .Csv {
									if quote_fault {
										if open_quote && chunk.hi < u64(len(ctx.src)) {
											vj.split_quote[k] = true
											chunk.count = read
											chunk.end_pos = rec.lo
											split = true
											break
										}
										chunk.astray = true
										astray = true
										break
									}
								} else {
									_, _, _ = read, quote_fault, open_quote
								}
								if _, err := append(bad_out, build.Bad_Entry{rec = rec, index_after = lr.index, pos_after = lr.pos}); err != nil {
									chunk.fatal = err
									break
								}
							}
						}
						when S == .Csv {
							if astray || split {
								continue
							}
						}
						chunk.count = lr.index
						chunk.end_pos = lr.pos
						if chunk.fatal == nil {
							chunk.fatal = lr.err
						}
					}
				}
				repair_csv_split :: proc(r: ^tape.Records, out: []tape.Record, chunks: []tape.Record_Chunk, k: int, n: ^int, data: rawptr) -> (next_k: int, handled, stopped: bool) {
					when S != .Csv {
						return k + 1, true, false
					} else {
						vj := (^Validate_Job)(data)
						if !vj.split_quote[k] {
							return k + 1, true, false
						}
						dr := container_of(r, Records, "records")
						full_src := dr.src
						nc := len(chunks)
						advance_target :: proc "contextless" (src: []u8, pos: u64, p: Pass_Options, chunks: []tape.Record_Chunk, from_k: int) -> (target_hi: u64, next_k, cur_k: int, ok: bool) {
							seam := u64(find_csv_seam_from(src, int(pos), false, p))
							if seam < chunks[from_k].hi || seam > u64(len(src)) {
								return 0, 0, 0, false
							}
							m := from_k + 1
							for m < len(chunks) && seam >= chunks[m].hi {
								m += 1
							}
							if m >= len(chunks) {
								return u64(len(src)), len(chunks), len(chunks) - 1, true
							}
							if seam == chunks[m].lo {
								return seam, m, m - 1, true
							}
							return chunks[m].hi, m + 1, m, true
						}
						target_hi, nxt, cur_k, ok := advance_target(full_src, dr.pos, dr.p, chunks, k)
						if !ok {
							return k, false, false
						}
						next_k = nxt
						if next_k >= nc && target_hi == u64(len(full_src)) && target_hi - dr.pos > tape.PARALLEL_RECORDS_FROM {
							return next_k, false, false
						}

						lr := dr^
						lr.src = full_src[:target_hi]
						lr.opts.runner = nil
						reset_cursor(&lr, dr.pos)
						lr.block = {}
						for n^ < len(out) && lr.at != .Done {
							rec, read, got, quote_fault, open_quote, done := validate_step(&lr, full_src, target_hi < u64(len(full_src)), vj.caller)
							if done {
								break
							}
							if got == 1 {
								if quote_fault {
									if open_quote {
										dr.index += read
										dr.pos = rec.lo
										new_hi, new_next, new_cur, adv_ok := advance_target(full_src, dr.pos, dr.p, chunks, cur_k)
										if !adv_ok || new_hi <= target_hi {
											return next_k, false, false
										}
										target_hi = new_hi
										next_k = new_next
										cur_k = new_cur
										lr.src = full_src[:target_hi]
										reset_cursor(&lr, dr.pos)
										continue
									}
									dr.index += read
									dr.pos = rec.lo
									return next_k, false, false
								}
								dr.index += read
								dr.pos = rec.lo
								dr.src = full_src[:target_hi]
								dr.at = .Open
								dr.open = false
								dr.carried = false
								got_r := build.records_validate(dr, out[n^:n^ + 1], &FORMATS[S], &RULES, vj.caller, frame, walk, true)
								dr.src = full_src
								if target_hi < u64(len(full_src)) && dr.err == nil && dr.at == .Done {
									dr.at = .Open
								}
								n^ += got_r
								if n^ == len(out) || dr.err != nil || dr.at == .Done {
									return next_k, true, true
								}
								reset_cursor(&lr, dr.pos)
							}
						}
						dr.index += lr.index
						dr.pos = lr.pos
						if lr.err != nil {
							return next_k, false, false
						}
						if next_k >= nc {
							dr.at = .Done
							return nc, true, true
						}
						return next_k, true, false
					}
				}
				vj := Validate_Job{ctx = chunk_context_of(r), caller = caller}
				repair: build.Repair_Split_Proc
				when S == .Csv {
					repair = repair_csv_split
				}
				got, done := build.records_validate_chunks(r, out[n:], chunks[:nc], caller, &vj, run_worker, repair)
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
records_next_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walked_by(container_of(r, Records, "records"), S, lo, cut, alone, h, regs, a, ctx, hook.no_hook)
	}
	if !records_hold(r, S, caller, false) {
		return 0
	}
	defer records_release(r, caller)
	cap := len(out)
	n: int
	if can_parallel_records(r, cap, 64) {
		if r.width == 0 {
			n += build.records_next(r, out[:1], &FORMATS[S], &RULES, caller, frame, walk)
		}
		if cap - n >= 64 && r.at != .Done && r.width > 0 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM {
			run_worker :: proc(data: rawptr, w: ^build.Next_Worker) {
				d := (^Dsv_Batch_Head)(data)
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
					got := build.records_next(&lr, d.out[chunk.offset:][:chunk.limit], &FORMATS[S], &RULES, w.alloc, frame, walk)
					when S == .Csv {
						if has_quote_fault(d.ctx.src, d.out[chunk.offset:][:got]) {
							chunk.astray = true
							return
						}
					}
					chunk.done, chunk.end_pos, chunk.fatal = got, lr.pos, lr.err
				}
			}
			hd := Dsv_Batch_Head{ctx = chunk_context_of(r), pos = r.pos, out = out[n:], caller = caller}
			got, done := build.records_next_chunks(r, &FORMATS[S], '\n', cap - n, caller, &hd, dsv_cut_window_for(S), dsv_count_chunk_for(S), run_worker)
			n += got
			if done {
				return n
			}
		}
	}
	return n + build.records_next(r, out[n:], &FORMATS[S], &RULES, caller, frame, walk)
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
					got, fb := records_scan_fast(&lr, d.demand, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], S, d.read, block.backing, w.batch_alloc, true)
					if fb {
						got += build.records_scan(&lr, d.demand, d.out[chunk.offset + got:][:chunk.limit - got], d.docs[chunk.offset + got:][:chunk.limit - got], &FORMATS[S], &RULES, d.read, block.backing, nil, node_bound, frame, walk, w.batch_alloc, true, &lent)
					}
					if k == 0 && d.saved_width == 0 && got > 0 && d.out[chunk.offset].err != nil {
						chunk.astray = true
						return
					}
					when S == .Csv {
						if has_quote_fault(d.ctx.src, d.out[chunk.offset:][:got]) {
							chunk.astray = true
							return
						}
					}
					chunk.done, chunk.end_pos, chunk.fatal = got, lr.pos, lr.err
				}
			}
			sd := Scan_Data{head = {ctx = chunk_context_of(r), pos = r.pos, out = out, read = read, caller = caller}, demand = demand, docs = docs, saved_width = saved_width}
			if n, done := build.records_scan_chunks(r, &FORMATS[S], demand, docs, '\n', cap, caller, &sd, dsv_cut_window_for(S), dsv_count_chunk_for(S), run_worker); done {
				if !dedup_scanned_rows(r, demand, out[:n], docs[:n], S, caller) {
					return 0
				}
				return n
			}
		}
		r.width = saved_width
	}
	got, fb := records_scan_fast(r, demand, out, docs, S, read, caller, {}, false)
	if fb {
		got += build.records_scan(r, demand, out[got:], docs[got:], &FORMATS[S], &RULES, read, caller, nil, node_bound, frame, walk, {}, got > 0)
	}
	if !dedup_scanned_rows(r, demand, out[:got], docs[:got], S, caller) {
		return 0
	}
	if p := r.opts.pieces; p != nil && r.skip_lo != 0 && r.at != .Done {
		p.keep = min(p.keep, u64(r.skip_lo - 1))
	}
	return got
}
