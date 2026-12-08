package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Streamlined `.Lines` whole-root `Builder` and `records_find`/`records_scan` batch loops.

// Stack buffer sizes for format-level `.Lines` whole-root `Builder` loops.
LINES_FRAME_DEPTH  :: FRAME_DEPTH
LINES_COUNTS_STACK :: COUNTS_STACK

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

@(private = "file")
lines_builder_attach_counts :: #force_inline proc "contextless" (b: ^Builder, counts_buf: []tape.Child_Count) {
	b.counts = {}
	b.counts.allocator = b.scratch
	rc := (^runtime.Raw_Dynamic_Array)(&b.counts)
	rc.data = raw_data(counts_buf)
	rc.cap = len(counts_buf)
}

@(private = "file")
lines_builder_set_inplace :: #force_inline proc "contextless" (b: ^Builder, ptr: uintptr, most_cap: int) {
	b.doc.nodes = ([^]tape.Node)(ptr)[:most_cap]
	b.end = u64(ptr) + u64(most_cap * size_of(tape.Node))
	b.most = u32(most_cap)
	b.flags = {.Borrowed, .Lent, .Counts_Borrowed}
	b.err, b.full, b.closed = nil, 0, tape.NO_NODE
	b.doc.counts, b.doc.facts, b.doc.partial, b.doc.ext, b.doc.present, b.doc.flags = nil, nil, nil, nil, {}, {}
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
	lines_builder_attach_counts(b, counts_buf)
}

// Points `b` at the unused aligned tail of `rb.chunk` when it fits `most` nodes, avoiding per-record allocation and copy.
// Falls back to refilling `rb` or growing via `block` when the chunk tail is too small or exceeds stack `counts_buf`.
@(require_results)
lines_builder_prepare :: #force_inline proc(b: ^Builder, rb: ^tape.Record_Block, block: runtime.Allocator, most: int, frames: []u64, counts_buf: []tape.Child_Count) -> (aligned_off: int, inplace: bool, err: runtime.Allocator_Error) #no_bounds_check {
	most_cap := clamp(most, 1, MAX_NODES)
	if rb.chunk != nil && intrinsics.expect(most_cap <= LINES_COUNTS_COVER, true) {
		base_ptr := uintptr(raw_data(rb.chunk))
		mask := uintptr(align_of(tape.Node) - 1)
		aligned_ptr := (base_ptr + uintptr(rb.used) + mask) &~ mask
		aligned_off = int(aligned_ptr - base_ptr)
		avail := (len(rb.chunk) - aligned_off) / size_of(tape.Node) if aligned_off <= len(rb.chunk) else 0
		if intrinsics.expect(avail >= most_cap, true) {
			lines_builder_set_inplace(b, aligned_ptr, most_cap)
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
			lines_builder_set_inplace(b, uintptr(raw_data(raw)), most_cap)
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
	lines_builder_attach_counts(b, counts_buf)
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
	lines_builder_attach_counts(b, counts_buf)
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
