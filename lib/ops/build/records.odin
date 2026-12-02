package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The batch reads of a text's records over a format's framing and walk, each record judged as a read of its bytes
// alone judges them, in place in the text. A format gives `$frame`, which finds the next record, and per hook a
// `$walk` of one record, both procs of its own that reach the walk it keeps in its records past the `tape.Records`.

// What a format's walk of one record gives: the walk's result, the record's end, whether the record must be walked
// again alone (`again`), as the walk in the whole text read it as no walk of its bytes alone would, whether the walk
// took a rule of `Options.tolerate`, and false in `ok` once the records have ended, or in a text in pieces once the
// window ends inside the record, which the next window reads again.
Record_Walk :: struct {
	res:       hook.Walk_Result,
	hi:        u64,
	again:     bool,
	tolerated: bool,
	ok:        bool,
}

// A format's framing: the next record's first byte and the end its walk may read to, or false once the records have
// ended, with `err` set by the format when a fault ends them, judging what it passes with memory from `allocator`, the
// record's. Its `$walk` walks the record from `lo` to `cut` for the read's hook, first in the walk of the whole text,
// or with `alone` as a text of its bytes alone, which gives only `res` and `tolerated`.
@(private)
Record_Frame :: #type proc(r: ^tape.Records, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool)

// The `Too_Wide` fault for a record or unread streaming window exceeding `Records.max_bytes`, placed at `at`.
@(private = "file", require_results)
record_too_long :: #force_inline proc "contextless" (at: u64) -> tape.Fault {
	return {at = at, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
}

// Takes `size` bytes aligned to power-of-two `alignment` from the active chunk of `b`, falling back to `block`
// (`tape.record_block_batch`) to allocate a larger chunk when full.
@(private = "file", require_results)
record_block_take :: #force_inline proc(b: ^tape.Record_Block, block: runtime.Allocator, size, alignment: int) -> ([]u8, runtime.Allocator_Error) #no_bounds_check {
	if size <= 0 {
		return nil, nil
	}
	if out := tape.bump_take_fast(b, size, alignment); out != nil {
		return out[:size], nil
	}
	return runtime.mem_alloc_non_zeroed(size, alignment, block)
}

// Handles a framing or walk failure: resolves budget errors, checks streaming window width, and skips/quarantines bad
// records when configured. When `KEEP_Q` is true (`records_validate`), skipped bad records are still emitted to `out`.
@(private = "file", cold, require_results)
records_gap :: proc(r: ^tape.Records, m: ^hook.Memory_Budget, out: []tape.Record, vals: []$V, n: int, empty: V, $KEEP_Q: bool) -> (int, bool) {
	r.err = hook.memory_budget_error(m, r.err)
	if r.err == nil && r.max_bytes != 0 && r.opts.pieces != nil && r.at != .Done {
		keep := r.pos if r.at != .Start else 0
		if u64(len(r.src)) > keep && u64(len(r.src)) - keep > r.max_bytes {
			records_stop(r, record_too_long(keep))
			return n, false
		}
	}
	if r.err == nil || (!r.skip_bad && r.quarantine == nil) {
		return n, false
	}
	skipped_rec, ok := tape.records_skip(r)
	if !ok || reject_wide(r, skipped_rec.lo, skipped_rec.hi) || !quarantine_add(r, skipped_rec) {
		return n, false
	}
	r.index += 1
	if KEEP_Q || r.quarantine == nil {
		out[n] = {lo = skipped_rec.lo, hi = skipped_rec.hi, err = skipped_rec.err}
		when !KEEP_Q {
			vals[n] = empty
		}
		return n + 1, true
	}
	return n, true
}

// Stops `r` with `record_too_long(lo)` and returns true when `[lo, hi)` exceeds `r.max_bytes`.
@(private = "file")
reject_wide :: #force_inline proc "contextless" (r: ^tape.Records, lo, hi: u64) -> bool {
	if r.max_bytes != 0 && hi > lo && hi - lo > r.max_bytes {
		records_stop(r, record_too_long(lo))
		return true
	}
	return false
}

// Finalizes a completed record for `records_find`/`records_scan`, quarantining faulting records when configured or
// writing `(rec, val)` to `(out[n], vals[n])`. Increments `r.index` only after quarantine succeeds; returns false on
// quarantine OOM.
@(private = "file", require_results)
records_emit_value :: #force_inline proc(r: ^tape.Records, lo, hi: u64, err: tape.Error, out: []tape.Record, vals: []$V, n: int, val: V) -> (int, bool) {
	rec := tape.Record{lo = lo, hi = hi, err = err, key = r.key}
	if rec.err != nil && r.quarantine != nil {
		if !quarantine_record(r, rec) {
			return n, false
		}
		r.index += 1
		return n, true
	}
	r.index += 1
	out[n], vals[n] = rec, val
	return n + 1, true
}

// Preserves the full allocated capacity of a lent node room across `builder_again` / `builder_end` length trims,
// adopting any grown room via `b.end`.
@(private = "file", require_results)
lent_keep :: #force_inline proc "contextless" (lent: []tape.Node, b: ^Builder) -> []tape.Node {
	p := raw_data(b.doc.nodes)
	if len(lent) == 0 || p == nil {
		return lent
	}
	n := max(len(b.doc.nodes), int((uintptr(b.end) - uintptr(p)) / size_of(tape.Node)) if b.end > u64(uintptr(p)) else 0)
	return p[:n] if n > len(lent) else lent
}

// Tears down an abandoned `Scanner` pass without finalizing partial lists and preserves any lent node room.
@(private = "file", cold, require_results)
scanner_discard :: proc(h: ^Scanner, regs: hook.Regs, lent: []tape.Node) -> []tape.Node {
	// Dummy non-nil error forces teardown without finalizing partial lists.
	_, _ = scanner_end(h, regs, 0, runtime.Allocator_Error.Out_Of_Memory)
	return lent_keep(lent, &h.b)
}

// Reads the next records of `r`, judges each, and keeps in `out` those that do not read. With `one` it reads one
// record.
@(require_results)
records_validate :: proc(r: ^tape.Records, out: []tape.Record, format: ^tape.Format, rules: ^tape.Rules, caller: runtime.Allocator, $frame: Record_Frame, $walk: proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk, one := false) -> (n: int) {
	defer tape.records_window_end(r)
	if !tape.validate_dups(format, r.opts) {
		records_stop(r, tape.Bad_Option{"dups"})
		return
	}
	delimited := r.framing == .Lines || r.framing == .Seq
	m: hook.Read_Budget
	ctx := context
	h: hook.No_Hooks
	regs: hook.Regs
	for n < len(out) {
		allocator := hook.read_budget(&m, r.opts, caller)
		lo, cut, framed := frame(r, allocator)
		if !framed {
			if next_n, skipped := records_gap(r, &m.main, out, []struct{}{}, n, {}, true); skipped {
				n = next_n
				if !one {
					continue
				}
			}
			break
		}
		// Pre-walk check applies only when framing already located the delimiter (CSV fold sets `cut == len(r.src)`
		// and reports the line end in `w.hi`, checked post-walk).
		if delimited && cut < u64(len(r.src)) && reject_wide(r, lo, cut) {
			break
		}
		w := walk(r, lo, cut, false, &h, &regs, allocator, &ctx)
		if !w.ok {
			if next_n, skipped := records_gap(r, &m.main, out, []struct{}{}, n, {}, true); skipped {
				n = next_n
				if !one {
					continue
				}
			}
			break
		}
		if reject_wide(r, lo, w.hi) {
			break
		}
		if w.again {
			allocator = hook.read_budget(&m, r.opts, caller)
			w.res = walk(r, lo, cut, true, &h, &regs, allocator, &ctx).res
		}
		_, err, _ := hook.walk_error(w.res, rules)
		rec := tape.Record{lo = lo, hi = w.hi, err = hook.memory_budget_error(&m.main, err), key = r.key}
		if rec.err != nil {
			if !quarantine_record(r, rec) {
				break
			}
			out[n] = rec
			n += 1
		}
		r.index += 1
		if one {
			break
		}
	}
	return
}

// Reads the next records of `r` into `out` and for each stores the first value `path` reaches in `answers` (or
// `.Missing` with no span for a faulting record). Returns how many slots it filled.
@(require_results)
records_find :: proc(r: ^tape.Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, format: ^tape.Format, rules: ^tape.Rules, read: tape.Read_Options, caller: runtime.Allocator, respell: proc "contextless" (src: []u8, lo, hi: u64) -> u16, rewalk: proc "contextless" (h: ^Finder, lo: u64) -> hook.Walk_Result, $frame: Record_Frame, $walk: proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^Finder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk) -> (n: int) {
	defer tape.records_window_end(r)
	steps, refused := find_path(format, r.opts, path)
	if refused != nil {
		records_stop(r, refused)
		return
	}
	// Under a framing other than `.Lines` and `.Seq` each record is read to its end, as the next starts there.
	delimited := r.framing == .Lines || r.framing == .Seq
	read := read
	read.stop_early &&= delimited
	limit := min(len(out), len(answers))
	m: hook.Read_Budget
	ctx := context
	room: Find_Room = ---
	f: Finder
	defer finder_end(&f)
	for n < limit {
		allocator := hook.read_budget(&m, r.opts, caller)
		lo, cut, framed := frame(r, allocator)
		if !framed {
			if next_n, skipped := records_gap(r, &m.main, out, answers, n, tape.Span_Answer{outcome = .Missing}, false); skipped {
				n = next_n
				continue
			}
			break
		}
		if delimited && cut < u64(len(r.src)) && reject_wide(r, lo, cut) {
			break
		}
		if err := find_begin(&f, r.src, format, steps, r.opts.dups, read, respell, rewalk, &room, allocator); err != nil {
			records_stop(r, hook.memory_budget_error(&m.main, err))
			break
		}
		regs: hook.Regs
		w := walk(r, lo, cut, false, &f, &regs, allocator, &ctx)
		if !w.ok {
			if next_n, skipped := records_gap(r, &m.main, out, answers, n, tape.Span_Answer{outcome = .Missing}, false); skipped {
				n = next_n
				continue
			}
			break
		}
		if reject_wide(r, lo, w.hi) {
			break
		}
		if w.again {
			allocator = hook.read_budget(&m, r.opts, caller)
			if err := find_begin(&f, r.src, format, steps, r.opts.dups, read, respell, rewalk, &room, allocator, true); err != nil {
				records_stop(r, hook.memory_budget_error(&m.main, err))
				break
			}
			regs = {}
			a := walk(r, lo, cut, true, &f, &regs, allocator, &ctx)
			w.res, w.tolerated = a.res, a.tolerated
		}
		_, werr, _ := hook.walk_error(w.res, rules)
		answer, err := finder_result(&f, werr, w.tolerated)
		if err != nil {
			answer = {outcome = .Missing}
		}
		if next_n, ok := records_emit_value(r, lo, w.hi, hook.memory_budget_error(&m.main, err), out, answers, n, answer); ok {
			n = next_n
		} else {
			break
		}
	}
	return
}

// Reads the next records of `r` into `out` and for each builds its `demand` partial document into `docs` (allocated in
// `r.block`, valid until the next batch or `tape.destroy_records`). When `doc_alloc` is set (e.g. a parallel batch's
// shared parent block allocator), completed documents record it as their `Document.allocator`. When `keep_block` is
// true, `r.block` continues bumping without resetting prior chunks, and `lent_inout` preserves the reusable node room
// across chunks on the same worker. Returns how many slots it filled.
@(require_results)
records_scan :: proc(r: ^tape.Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, format: ^tape.Format, rules: ^tape.Rules, read: tape.Read_Options, caller: runtime.Allocator, rewalk: Rewalk, $bound: proc "contextless" (src: []u8, depth: u64) -> u64, $frame: Record_Frame, $walk: proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk, doc_alloc := runtime.Allocator{}, keep_block := false, lent_inout: ^[]tape.Node = nil) -> (n: int) {
	defer tape.records_window_end(r)
	if refused := scan_refused(format, r.opts, demand); refused != nil {
		records_stop(r, refused)
		return
	}
	delimited := r.framing == .Lines || r.framing == .Seq
	read := read
	read.stop_early &&= delimited
	limit := min(len(out), len(docs))
	// The documents of the batch are in the records' block, which the last batch's documents leave.
	block := tape.record_block_allocator(&r.block) if keep_block else tape.record_block_batch(&r.block, caller)
	owner := doc_alloc if doc_alloc.procedure != nil else block
	m: hook.Read_Budget
	frames: [FRAME_DEPTH]u64 = ---
	room: Scan_Room = ---
	h: Scanner
	// Each record is built in one node room the batch lends, and its nodes are copied out to their own block. A memory
	// budget counts each record's own room instead.
	lent := lent_inout^ if lent_inout != nil else nil
	defer if lent_inout != nil {
		lent_inout^ = lent
	}
	has_mem_budget := r.opts.budget.memory != 0
	max_depth := tape.read_depth(r.opts)
	pieces := r.opts.pieces != nil
	for n < limit {
		allocator := hook.read_budget(&m, r.opts, block)
		scratch := hook.scratch(r.opts, allocator, &m.scratch)
		budget := &m.main if has_mem_budget else nil
		lo, cut, framed := frame(r, allocator)
		if !framed {
			if next_n, skipped := records_gap(r, &m.main, out, docs, n, tape.Document{}, false); skipped {
				n = next_n
				continue
			}
			break
		}
		if delimited && cut < u64(len(r.src)) && reject_wide(r, lo, cut) {
			break
		}
		most := tape.node_most(bound(r.src[lo:cut], min(max_depth, cut - lo)), r.opts)
		if !has_mem_budget && lent == nil {
			raw, err := record_block_take(&r.block, block, SCAN_NODES * size_of(tape.Node), align_of(tape.Node))
			if err != nil {
				records_stop(r, err)
				break
			}
			lent = ([^]tape.Node)(raw_data(raw))[:SCAN_NODES]
		}
		if err := scanner_restart(&h, r.src, format, demand, r.opts.dups, read, rewalk, SCAN_NODES, most, frames[:], &room, allocator, lent, budget, scratch); err != nil {
			records_stop(r, hook.memory_budget_error(&m.main, err))
			break
		}
		regs := builder_regs(&h.b)
		w := walk(r, lo, cut, false, &h, &regs, allocator, &h.b.ctx)
		if !w.ok {
			lent = scanner_discard(&h, regs, lent)
			if next_n, skipped := records_gap(r, &m.main, out, docs, n, tape.Document{}, false); skipped {
				n = next_n
				continue
			}
			break
		}
		if reject_wide(r, lo, w.hi) {
			lent = scanner_discard(&h, regs, lent)
			break
		}
		if w.again {
			lent = scanner_discard(&h, regs, lent)
			allocator = hook.read_budget(&m, r.opts, block)
			scratch = hook.scratch(r.opts, allocator, &m.scratch)
			if err := scanner_restart(&h, r.src, format, demand, r.opts.dups, read, rewalk, SCAN_NODES, most, frames[:], &room, allocator, lent, budget, scratch); err != nil {
				records_stop(r, hook.memory_budget_error(&m.main, err))
				break
			}
			regs = builder_regs(&h.b)
			a := walk(r, lo, cut, true, &h, &regs, allocator, &h.b.ctx)
			w.res, w.tolerated = a.res, a.tolerated
		}
		root_close, werr, _ := hook.walk_error(w.res, rules)
		if werr == nil && h.b.err == nil && h.b.full == 0 && pieces {
			// A window's bytes may go once the batch ends, so the document holds the bytes it reads.
			if e := scanner_hold(&h, regs, r.src); e != nil {
				werr = e
			}
		}
		doc, e := scanner_end(&h, regs, root_close, werr)
		if lent != nil {
			lent = lent_keep(lent, &h.b)
			if e == nil {
				e = record_nodes_own(&r.block, block, &doc)
			}
		}
		e = read_end(&doc, e, &m.main, w.tolerated, owner)
		if next_n, ok := records_emit_value(r, lo, w.hi, e, out, docs, n, doc); ok {
			n = next_n
		} else {
			break
		}
	}
	return
}

// Appends `bad` to `r.quarantine` when set. On OOM stops `r` with the allocator error and returns false.
@(private = "file", cold)
quarantine_add :: proc(r: ^tape.Records, bad: tape.Bad_Record) -> bool {
	if r.quarantine == nil {
		return true
	}
	if err := try_append(r.quarantine, bad); err != nil {
		records_stop(r, err)
		return false
	}
	return true
}

// Appends `rec` (with its authored slice inside the active window) to `r.quarantine` when set.
@(private, cold)
quarantine_record :: proc(r: ^tape.Records, rec: tape.Record) -> bool {
	if r.quarantine == nil {
		return true
	}
	min_lo := r.opts.pieces.from if r.opts.pieces != nil else 0
	text: []u8
	if rec.lo >= min_lo && rec.lo <= rec.hi && rec.hi <= u64(len(r.src)) {
		text = r.src[rec.lo:rec.hi]
	}
	return quarantine_add(r, {lo = rec.lo, hi = rec.hi, err = rec.err, text = text})
}

// Readies `f` for the next record: started when it is not, or when `fresh` or its levels are allocated, otherwise reset
// with its room kept.
@(private = "file", require_results)
find_begin :: #force_inline proc(f: ^Finder, src: []u8, format: ^tape.Format, path: []tape.Step, dups: tape.Duplicates, read: tape.Read_Options, respell: proc "contextless" (src: []u8, lo, hi: u64) -> u16, rewalk: proc "contextless" (h: ^Finder, lo: u64) -> hook.Walk_Result, room: ^Find_Room, allocator: runtime.Allocator, fresh := false) -> runtime.Allocator_Error {
	if f.format == nil || f.block != nil || fresh {
		finder_end(f)
		f^ = {}
		return finder_start(f, src, format, path, dups, read, respell, rewalk, room, allocator)
	}
	finder_reset(f, room)
	return nil
}

// Ends the records with `err`, which no record holds.
@(private, cold)
records_stop :: proc "contextless" (r: ^tape.Records, err: tape.Error) {
	r.err, r.at = err, .Done
}

// Moves the nodes of `doc`, built in a lent room, to a block of their own.
@(private = "file", require_results)
record_nodes_own :: proc(b: ^tape.Record_Block, block: runtime.Allocator, doc: ^tape.Document) -> tape.Error {
	raw, err := record_block_take(b, block, len(doc.nodes) * size_of(tape.Node), align_of(tape.Node))
	if err != nil {
		tape.destroy(doc)
		return err
	}
	nodes := ([^]tape.Node)(raw_data(raw))[:len(doc.nodes)]
	copy(nodes, doc.nodes)
	doc.nodes = nodes
	return nil
}

// Stack buffer sizes for format-level `.Lines` whole-root `Builder` loops.
LINES_FRAME_DEPTH  :: FRAME_DEPTH
LINES_COUNTS_STACK :: COUNTS_STACK

@(private = "file")
LINES_MAX_NODES :: int(min(u64(tape.NO_NODE) - 1, u64(max(int) / size_of(tape.Node))))
@(private = "file")
LINES_COUNTS_COVER :: LINES_COUNTS_STACK * int(tape.MAX_CHILDREN)

// Reports whether `demand` is a single unlimited whole-root path `{{}}` that a plain `Builder` can satisfy directly.
@(require_results)
demand_is_whole :: #force_inline proc "contextless" (demand: ^tape.Demand) -> bool {
	return demand != nil && len(demand.nodes) == 1 && len(demand.paths) == 1 && .Whole in demand.nodes[0].flags && !demand.limited
}

// Exposes `scan_refused` for format-level `.Lines` fast loops.
@(require_results)
lines_scan_refused :: #force_inline proc "contextless" (format: ^tape.Format, opts: tape.Options, demand: ^tape.Demand) -> tape.Error {
	return scan_refused(format, opts, demand)
}

// Initializes `b` once for a `.Lines` whole-root batch building nodes into `r.block` with transient allocations in `scratch`.
lines_builder_init :: #force_inline proc(b: ^Builder, src: []u8, format: ^tape.Format, frames: []u64, counts_buf: []tape.Child_Count, block, scratch: runtime.Allocator) {
	b.ctx = context
	b.doc = {src = src, format = format, allocator = block}
	b.scratch = scratch
	b.first = 0
	b.stack, b.end, b.closed, b.err = frames, 0, tape.NO_NODE, nil
	b.flags = {.Borrowed, .Lent, .Counts_Borrowed}
	b.facts, b.most, b.full, b.stubs, b.unstored, b.budget = nil, 0, 0, 0, 0, nil
	b.reserved_bytes, b.committed_bytes = 0, 0
	b.counts = {}
	b.counts.allocator = scratch
	rc := (^runtime.Raw_Dynamic_Array)(&b.counts)
	rc.data = raw_data(counts_buf)
	rc.cap = len(counts_buf)
}

// Points `b` at the unused aligned tail of `rb.chunk` when it fits `most` nodes, avoiding per-record allocation and copy.
// Falls back to refilling `rb` or growing via `block` when the chunk tail is too small or exceeds stack `counts_buf`.
@(require_results)
lines_builder_prepare :: #force_inline proc(b: ^Builder, rb: ^tape.Record_Block, block: runtime.Allocator, most: int, frames: []u64, counts_buf: []tape.Child_Count) -> (aligned_off: int, inplace: bool, err: runtime.Allocator_Error) #no_bounds_check {
	most_cap := clamp(most, 1, LINES_MAX_NODES)
	if rb.chunk != nil && intrinsics.expect(most_cap <= LINES_COUNTS_COVER, true) {
		base_ptr := uintptr(raw_data(rb.chunk))
		mask := uintptr(align_of(tape.Node) - 1)
		aligned_ptr := (base_ptr + uintptr(rb.used) + mask) &~ mask
		aligned_off = int(aligned_ptr - base_ptr)
		avail := (len(rb.chunk) - aligned_off) / size_of(tape.Node) if aligned_off <= len(rb.chunk) else 0
		if intrinsics.expect(avail >= most_cap, true) {
			b.doc.nodes = ([^]tape.Node)(aligned_ptr)[:most_cap]
			b.end = u64(aligned_ptr) + u64(most_cap * size_of(tape.Node))
			b.most = u32(most_cap)
			b.flags = {.Borrowed, .Lent, .Counts_Borrowed}
			b.err, b.full, b.closed = nil, 0, tape.NO_NODE
			b.doc.counts, b.doc.facts, b.doc.partial, b.doc.ext, b.doc.present, b.doc.flags = nil, nil, nil, nil, {}, {}
			return aligned_off, true, nil
		}
	}
	return lines_builder_prepare_slow(b, rb, block, most_cap, frames, counts_buf)
}

@(private = "file", cold, require_results)
lines_builder_prepare_slow :: #force_no_inline proc(b: ^Builder, rb: ^tape.Record_Block, block: runtime.Allocator, most_cap: int, frames: []u64, counts_buf: []tape.Child_Count) -> (aligned_off: int, inplace: bool, err: runtime.Allocator_Error) #no_bounds_check {
	if most_cap <= LINES_COUNTS_COVER && most_cap <= max(len(rb.chunk) / size_of(tape.Node), 4096) {
		raw, aerr := runtime.mem_alloc_non_zeroed(most_cap * size_of(tape.Node), align_of(tape.Node), block)
		if aerr != nil || len(raw) < most_cap * size_of(tape.Node) {
			return 0, false, aerr if aerr != nil else .Out_Of_Memory
		}
		if raw_data(raw) == raw_data(rb.chunk) {
			rb.used, rb.last = 0, -1
			b.doc.nodes = ([^]tape.Node)(raw_data(raw))[:most_cap]
			b.end = u64(uintptr(raw_data(raw))) + u64(most_cap * size_of(tape.Node))
			b.most = u32(most_cap)
			b.flags = {.Borrowed, .Lent, .Counts_Borrowed}
			b.err, b.full, b.closed = nil, 0, tape.NO_NODE
			b.doc.counts, b.doc.facts, b.doc.partial, b.doc.ext, b.doc.present, b.doc.flags = nil, nil, nil, nil, {}, {}
			return 0, true, nil
		}
	}
	builder_again(b, b.doc.src, b.doc.format, clamp(most_cap / 8, 64, most_cap), most_cap, frames, nil, nil, 0, counts_buf)
	return 0, false, b.err
}

// Resets `b` before re-walking a line alone after the whole-text pass did not read it cleanly.
@(cold)
lines_builder_reset_alone :: #force_no_inline proc(b: ^Builder, inplace: bool, frames: []u64, counts_buf: []tape.Child_Count) -> runtime.Allocator_Error {
	if .Borrowed not_in b.flags {
		delete(b.stack, builder_scratch(b))
		b.stack = frames
		b.flags += {.Borrowed}
	}
	if .Counts_Borrowed not_in b.flags && cap(b.counts) > 0 {
		delete(b.counts)
	}
	b.counts = {}
	b.counts.allocator = b.scratch
	rc := (^runtime.Raw_Dynamic_Array)(&b.counts)
	rc.data = raw_data(counts_buf)
	rc.cap = len(counts_buf)
	b.flags += {.Counts_Borrowed}
	if inplace {
		b.err, b.full, b.closed = nil, 0, tape.NO_NODE
		b.doc.counts, b.doc.facts, b.doc.partial, b.doc.ext, b.doc.present, b.doc.flags = nil, nil, nil, nil, {}, {}
		return nil
	}
	most_cap := int(b.most)
	builder_again(b, b.doc.src, b.doc.format, clamp(most_cap / 8, 64, most_cap), most_cap, frames, nil, nil, 0, counts_buf)
	return b.err
}

// Commits the built nodes in `rb` on the clean in-place fast path and attaches `shared_partial`, or falls back to
// `builder_end` on errors, saturated container counts, stack overflow, or non-in-place builds.
@(require_results)
lines_builder_finish :: #force_inline proc(b: ^Builder, rb: ^tape.Record_Block, regs: hook.Regs, root_close: u64, err: tape.Error, aligned_off: int, inplace: bool, shared_partial: ^tape.Partial, tolerated: bool, owner: runtime.Allocator, frames: []u64, counts_buf: []tape.Child_Count) -> (doc: tape.Document, e: tape.Error) #no_bounds_check {
	if intrinsics.expect(inplace && err == nil && b.full == 0 && b.err == nil && .Borrowed in b.flags && len(b.counts) == 0 && .Counts_Borrowed in b.flags, true) {
		count := int(builder_cursor(b, regs))
		rb.used = aligned_off + count * size_of(tape.Node)
		rb.last = aligned_off
		doc = b.doc
		doc.nodes = b.doc.nodes[:count]
		doc.partial = shared_partial
		doc.root_close = root_close
		doc.allocator = owner
		if intrinsics.expect(tolerated, false) {
			doc.flags += {.Tolerated}
		}
		return doc, nil
	}
	return lines_builder_finish_slow(b, rb, regs, root_close, err, aligned_off, inplace, shared_partial, tolerated, owner, frames, counts_buf)
}

@(private = "file", cold, require_results)
lines_builder_finish_slow :: #force_no_inline proc(b: ^Builder, rb: ^tape.Record_Block, regs: hook.Regs, root_close: u64, err: tape.Error, aligned_off: int, inplace: bool, shared_partial: ^tape.Partial, tolerated: bool, owner: runtime.Allocator, frames: []u64, counts_buf: []tape.Child_Count) -> (doc: tape.Document, e: tape.Error) #no_bounds_check {
	src, format, alloc := b.doc.src, b.doc.format, b.doc.allocator
	if inplace && err == nil && b.full == 0 && b.err == nil {
		count := int(builder_cursor(b, regs))
		rb.used = aligned_off + count * size_of(tape.Node)
		rb.last = aligned_off
	}
	doc, e = builder_end(b, regs, root_close, err)
	// Restore batch-constant `b.doc` header and borrowed buffers (which `builder_end` clears on error via `tape.destroy`).
	b.doc = {src = src, format = format, allocator = alloc}
	b.stack = frames
	b.counts = {}
	b.counts.allocator = b.scratch
	rc := (^runtime.Raw_Dynamic_Array)(&b.counts)
	rc.data = raw_data(counts_buf)
	rc.cap = len(counts_buf)
	b.flags = {.Borrowed, .Lent, .Counts_Borrowed}
	if e == nil {
		doc.partial = shared_partial
		if tolerated {
			doc.flags += {.Tolerated}
		}
		doc.allocator = owner
	} else {
		doc = {}
	}
	return doc, e
}

// Releases any heap-grown stack or counts buffers left on `b` on early exit.
lines_builder_cleanup :: #force_inline proc(b: ^Builder) {
	if intrinsics.expect(.Borrowed not_in b.flags, false) {
		delete(b.stack, builder_scratch(b))
		b.flags += {.Borrowed}
	}
	if intrinsics.expect(.Counts_Borrowed not_in b.flags && cap(b.counts) > 0, false) {
		delete(b.counts)
		b.counts = {}
		b.flags += {.Counts_Borrowed}
	}
}

// Streamlined `.Lines` batch loop for `records_find` without memory budget, `max_bytes`, `pieces`, or `quarantine`,
// letting the format keep its walk and stack attached across the entire batch via `user`.
@(require_results)
records_find_lines :: proc(r: ^tape.Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, format: ^tape.Format, rules: ^tape.Rules, read: tape.Read_Options, caller: runtime.Allocator, user: rawptr, respell: proc "contextless" (src: []u8, lo, hi: u64) -> u16, rewalk: proc "contextless" (h: ^Finder, lo: u64) -> hook.Walk_Result, $frame: proc "contextless" (r: ^tape.Records) -> (u64, u64, bool), $walk: proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^Finder, regs: ^hook.Regs, user: rawptr) -> Record_Walk) -> (n: int) #no_bounds_check {
	steps, refused := find_path(format, r.opts, path)
	if refused != nil {
		records_stop(r, refused)
		return 0
	}
	limit := min(len(out), len(answers))
	if r.at == .Done || limit == 0 {
		return 0
	}
	room: Find_Room = ---
	f: Finder
	defer finder_end(&f)
	for n < limit {
		lo, cut, framed := frame(r)
		if !framed {
			break
		}
		if err := find_begin(&f, r.src, format, steps, r.opts.dups, read, respell, rewalk, &room, caller); err != nil {
			records_stop(r, err)
			break
		}
		regs: hook.Regs
		w := walk(r, lo, cut, false, &f, &regs, user)
		if w.again {
			if err := find_begin(&f, r.src, format, steps, r.opts.dups, read, respell, rewalk, &room, caller, true); err != nil {
				records_stop(r, err)
				break
			}
			regs = {}
			a := walk(r, lo, cut, true, &f, &regs, user)
			w.res, w.tolerated = a.res, a.tolerated
		}
		_, werr, _ := hook.walk_error(w.res, rules)
		answer, err := finder_result(&f, werr, w.tolerated)
		if err != nil {
			answer = {outcome = .Missing}
		}
		r.index += 1
		out[n], answers[n] = {lo = lo, hi = cut, err = err}, answer
		n += 1
	}
	return n
}

// Streamlined `.Lines` batch loop for selective `records_scan` without memory budget, `max_bytes`, `pieces`, or
// `quarantine`, letting the format keep its walk and stack attached across the entire batch via `user`.
@(require_results)
records_scan_lines :: proc(r: ^tape.Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, format: ^tape.Format, rules: ^tape.Rules, read: tape.Read_Options, caller: runtime.Allocator, user: rawptr, rewalk: Rewalk, $bound: proc "contextless" (src: []u8, depth: u64) -> u64, $frame: proc "contextless" (r: ^tape.Records) -> (u64, u64, bool), $walk: proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^Scanner, regs: ^hook.Regs, user: rawptr) -> Record_Walk, doc_alloc: runtime.Allocator, $KEEP_BLOCK: bool, lent_inout: ^[]tape.Node = nil) -> (n: int) #no_bounds_check {
	if refused := scan_refused(format, r.opts, demand); refused != nil {
		records_stop(r, refused)
		return 0
	}
	limit := min(len(out), len(docs))
	block := tape.record_block_allocator(&r.block) when KEEP_BLOCK else tape.record_block_batch(&r.block, caller)
	if r.at == .Done || limit == 0 {
		return 0
	}
	owner := doc_alloc when KEEP_BLOCK else block
	scratch := r.opts.scratch if r.opts.scratch.procedure != nil else block
	frames: [FRAME_DEPTH]u64 = ---
	room: Scan_Room = ---
	h: Scanner
	lent := lent_inout^ if lent_inout != nil else nil
	defer if lent_inout != nil {
		lent_inout^ = lent
	}
	max_depth := tape.read_depth(r.opts)
	for n < limit {
		lo, cut, framed := frame(r)
		if !framed {
			break
		}
		most := tape.node_most(bound(r.src[lo:cut], min(max_depth, cut - lo)), r.opts)
		if lent == nil {
			raw, err := record_block_take(&r.block, block, SCAN_NODES * size_of(tape.Node), align_of(tape.Node))
			if err != nil {
				records_stop(r, err)
				break
			}
			lent = ([^]tape.Node)(raw_data(raw))[:SCAN_NODES]
		}
		if err := scanner_restart(&h, r.src, format, demand, r.opts.dups, read, rewalk, SCAN_NODES, most, frames[:], &room, block, lent, nil, scratch); err != nil {
			records_stop(r, err)
			break
		}
		regs := builder_regs(&h.b)
		w := walk(r, lo, cut, false, &h, &regs, user)
		if w.again {
			lent = scanner_discard(&h, regs, lent)
			if err := scanner_restart(&h, r.src, format, demand, r.opts.dups, read, rewalk, SCAN_NODES, most, frames[:], &room, block, lent, nil, scratch); err != nil {
				records_stop(r, err)
				break
			}
			regs = builder_regs(&h.b)
			a := walk(r, lo, cut, true, &h, &regs, user)
			w.res, w.tolerated = a.res, a.tolerated
		}
		root_close, werr, _ := hook.walk_error(w.res, rules)
		doc, e := scanner_end(&h, regs, root_close, werr)
		lent = lent_keep(lent, &h.b)
		if e == nil {
			e = record_nodes_own(&r.block, block, &doc)
		}
		if e != nil {
			doc = {}
		} else {
			if w.tolerated {
				doc.flags += {.Tolerated}
			}
			doc.allocator = owner
		}
		r.index += 1
		out[n], docs[n] = {lo = lo, hi = cut, err = e}, doc
		n += 1
	}
	return n
}
