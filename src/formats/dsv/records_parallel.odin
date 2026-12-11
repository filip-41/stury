package dsv

import "base:runtime"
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

// Keeps the line end `at` of the record of the text at `base` from `lo`, as the run goes on to its fault or its end.
// A line holding only a CR is no record, so the byte before a record's line end is its own, which a CR of its CR LF is.
@(private)
record_run_add :: #force_inline proc "contextless" (h: ^Record_Run, base: [^]u8, lo, at: int) #no_bounds_check {
	_ = lo
	h.ends[h.n & (RUN_ENDS - 1)] = u64(at - int(base[at - 1] == '\r'))
	h.n += 1
}

// The first byte past the latest record of the run `h` over `src` that ended before the fault of `r`, else `lo`, the
// run's start. The fault's place is found again from there, so no record before it is read twice.
@(private)
record_run_from :: proc "contextless" (h: ^Record_Run, src: []u8, lo: u64, r: hook.Walk_Result) -> u64 #no_bounds_check {
	if u8(r) == 0 || u8(r) >= hook.WALK_MORE {
		return lo
	}
	at := u64(r) >> 16
	for k := h.n; k > 0 && h.n - k < RUN_ENDS; k -= 1 {
		// A record's end is its line's LF or the CR before it, which the text holds.
		if end := h.ends[(k - 1) & (RUN_ENDS - 1)]; end < at {
			return end + 1 + u64(src[end] == '\r')
		}
	}
	return lo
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
	width:     int,
	count:     int,
	fold:      bool,
	held:      []tape.Token,
	head:      []u8,
}

// Captures parallel chunk invariants from `r` by value so `&r` is not captured inside parallel worker jobs.
@(private = "file")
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
@(private = "file")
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

// Whether any record in `recs` has a CSV quote fault that may change quote parity across a parallel chunk seam.
@(private = "file")
has_quote_fault :: proc "contextless" (recs: []tape.Record) -> bool {
	for rec in recs {
		if is_quote_fault(rec.err) {
			return true
		}
	}
	return false
}

// Whether `err` is a CSV quote fault that may change quote parity across a parallel chunk seam.
@(private = "file")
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
			if n, done := build.records_scan_chunks(r, &FORMATS[S], demand, docs, '\n', cap, caller, &sd, dsv_cut_window_for(S), dsv_count_chunk_for(S), run_worker); done {
				dedup_scanned_rows(r, demand, out[:n], docs[:n], S)
				return n
			}
		}
		r.width = saved_width
	}
	got, fb := records_scan_fast(r, demand, out, docs, S, read, caller, {}, false)
	if fb {
		got += build.records_scan(r, demand, out[got:], docs[got:], &FORMATS[S], &RULES, read, caller, nil, node_bound, frame, walk, {}, got > 0)
	}
	dedup_scanned_rows(r, demand, out[:got], docs[:got], S)
	if p := r.opts.pieces; p != nil && r.skip_lo != 0 && r.at != .Done {
		p.keep = min(p.keep, u64(r.skip_lo - 1))
	}
	return got
}

@(private)
header_has_dups :: proc "contextless" (head: []u8, $S: Spec, keys: []tape.Token) -> bool {
	if len(keys) < 2 {
		return false
	}
	f := &FORMATS[S]
	for k, i in keys {
		if k.spelling & tape.SPELLING_PLACED != 0 {
			continue
		}
		for o in keys[:i] {
			if o.spelling & tape.SPELLING_PLACED != 0 {
				continue
			}
			if same_key(f, head, k, o) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
dedup_scanned_rows :: proc "contextless" (r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec) {
	if len(out) == 0 || r.p.no_header || !build.demand_is_whole(demand) {
		return
	}
	resolved := tape.read_dups(&FORMATS[S], r.opts.dups)
	if resolved != .First && resolved != .Last {
		return
	}
	if !header_has_dups(r.head, S, r.held[:min(r.width, len(r.held))]) {
		return
	}
	for i in 0 ..< len(out) {
		if out[i].err == nil {
			dedup_row_doc(&docs[i], S, resolved)
		}
	}
}

@(private = "file")
dedup_row_doc :: proc "contextless" (doc: ^tape.Document, $S: Spec, dups: tape.Duplicates) #no_bounds_check {
	if len(doc.nodes) < 5 {
		return
	}
	root := doc.nodes[0]
	if root.kind != .Object || root.spelling & tape.CONTAINER_PARTIAL != 0 {
		return
	}
	cells := (len(doc.nodes) - 1) / 2
	if cells < 2 || 1 + 2 * cells != len(doc.nodes) {
		return
	}
	f := &FORMATS[S]
	src := doc.src
	kept := 0
	for j in 0 ..< cells {
		k := doc.nodes[1 + 2 * j]
		dropped := false
		if k.spelling & tape.SPELLING_PLACED == 0 {
			lo, hi := 0, j
			if dups == .Last {
				lo, hi = j + 1, cells
			}
			for o in lo ..< hi {
				ot := doc.nodes[1 + 2 * o]
				if ot.spelling & tape.SPELLING_PLACED == 0 && same_key(f, src, k, ot) {
					dropped = true
					break
				}
			}
		}
		if !dropped {
			if kept != j {
				doc.nodes[1 + 2 * kept] = k
				doc.nodes[2 + 2 * kept] = doc.nodes[2 + 2 * j]
			}
			kept += 1
		}
	}
	if kept == cells {
		return
	}
	new_len := 1 + 2 * kept
	doc.nodes[0].n = u32(new_len)
	doc.nodes[0].spelling = (doc.nodes[0].spelling & ~tape.MAX_CHILDREN) | u16(min(kept, int(tape.MAX_CHILDREN)))
	if len(doc.counts) > 0 && doc.counts[0].node == 0 {
		if kept >= int(tape.MAX_CHILDREN) {
			doc.counts[0].count = u32(kept)
		} else {
			doc.counts = nil
		}
	}
	doc.nodes = doc.nodes[:new_len]
}
