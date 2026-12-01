package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Record-stream reads over CBOR sequences (RFC 8742 `.Concatenated`), array elements (`.Elements`), and map members (`.Members`).

Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	steps:         u64,
	took:          bool,
	frame:         build.Frame(Path_Level),
	next:          Path_Level,
}

@(private)
Path_Level :: struct {
	using level: build.Frame_Level,
	left:        u64,
	tagged:      u64,
	key:         [2]u64,
	base:        u64,
	head, need:  u64,
}

records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Cbor, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	if spec > max(Spec) {
		panic("cbor: spec out of range")
	}
	r.spec, r.steps = spec, tape.read_steps(opts)
	build.binary_records_init(&r.records, &r.frame, src, framing, &FORMATS[spec], opts, path, records_release)
	return
}

@(private)
records_release :: proc(r: ^tape.Records) {
	build.frame_free(&container_of(r, Records, "records").frame)
}

@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Cbor:
		return records_validate_as(r, out, .Cbor, true, allocator) if lax else records_validate_as(r, out, .Cbor, false, allocator)
	case .Preferred:
		return records_validate_as(r, out, .Preferred, true, allocator) if lax else records_validate_as(r, out, .Preferred, false, allocator)
	case .Deterministic:
		return records_validate_as(r, out, .Deterministic, true, allocator) if lax else records_validate_as(r, out, .Deterministic, false, allocator)
	case .Length_First:
		return records_validate_as(r, out, .Length_First, true, allocator) if lax else records_validate_as(r, out, .Length_First, false, allocator)
	}
	panic("cbor: spec out of range")
}

@(require_results)
records_find :: proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Cbor:
		return records_find_as(r, path, out, answers, .Cbor, true, read, allocator) if lax else records_find_as(r, path, out, answers, .Cbor, false, read, allocator)
	case .Preferred:
		return records_find_as(r, path, out, answers, .Preferred, true, read, allocator) if lax else records_find_as(r, path, out, answers, .Preferred, false, read, allocator)
	case .Deterministic:
		return records_find_as(r, path, out, answers, .Deterministic, true, read, allocator) if lax else records_find_as(r, path, out, answers, .Deterministic, false, read, allocator)
	case .Length_First:
		return records_find_as(r, path, out, answers, .Length_First, true, read, allocator) if lax else records_find_as(r, path, out, answers, .Length_First, false, read, allocator)
	}
	panic("cbor: spec out of range")
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Cbor:
		return records_scan_as(r, demand, out, docs, .Cbor, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Cbor, false, read, allocator)
	case .Preferred:
		return records_scan_as(r, demand, out, docs, .Preferred, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Preferred, false, read, allocator)
	case .Deterministic:
		return records_scan_as(r, demand, out, docs, .Deterministic, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Deterministic, false, read, allocator)
	case .Length_First:
		return records_scan_as(r, demand, out, docs, .Length_First, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Length_First, false, read, allocator)
	}
	panic("cbor: spec out of range")
}

@(private)
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	when !LAX {
		if r.framing == .Concatenated && r.opts.pieces == nil && r.opts.budget.memory == 0 && r.quarantine == nil {
			if !tape.validate_dups(&FORMATS[S], r.opts) {
				r.err, r.at = tape.Bad_Option{"dups"}, .Done
				return 0
			}
			if r.at == .Done || len(out) == 0 {
				return 0
			}
			if r.opts.runner != nil && r.opts.runner.threads > 0 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM {
				if records_validate_parallel(r, S, caller) {
					return 0
				}
			}
			return records_validate_concat(r, S, caller)
		}
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate(r, out, &FORMATS[S], &RULES, caller, frame, walk)
}

// Fast path for non-LAX `.Concatenated` validation without memory budget: reuses one `Walk` and level stack across
// the entire sequence instead of re-initializing per record.
@(private = "file")
records_validate_concat :: #force_no_inline proc(r: ^Records, $S: Spec, caller: runtime.Allocator) -> int {
	stack: [WALK_LEVELS]Level(S) = ---
	h: hook.No_Hooks
	regs: hook.Regs
	ctx := context
	w: Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
	limit := min(tape.read_depth(r.opts), MAX_LEVELS)
	walk_init(&w, r.src, &h, raw_data(stack[:]), limit, WALK_LEVELS, r.opts)
	w.allocator, w.ctx = caller, &ctx
	base_depth := min(w.limit, WALK_LEVELS)
	w.depth = base_depth

	n := u64(len(r.src))
	pos := r.pos
	max_bytes := r.max_bytes
	for pos < n {
		w.tolerated = false
		res := run(&w, pos, 0, 0, &regs, hook.no_hook)
		if intrinsics.expect(w.owned, false) {
			hook.levels_free(&w)
			w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
		}
		if intrinsics.expect(u8(res) != 0, false) {
			_, r.err, _ = hook.walk_error(res, &RULES)
			r.pos, r.at = pos, .Done
			return 0
		}
		hi := u64(res) >> 16
		if intrinsics.expect(max_bytes != 0 && hi - pos > max_bytes, false) {
			r.err = tape.Fault{at = pos, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
			r.pos, r.at = pos, .Done
			return 0
		}
		pos = hi
		r.index += 1
	}
	r.pos, r.at = pos, .Done
	return 0
}

@(private)
records_find_as :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	cap := min(len(out), len(answers))
	if can_parallel_concat(r, cap) && tape.path_dups(&FORMATS[S], r.opts) {
		if n, done := records_find_parallel(r, path, out, answers, cap, S, LAX, read, caller); done {
			return n
		}
	}
	return records_find_one(r, path, out, answers, S, LAX, read, caller)
}

@(private)
records_find_one :: #force_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	rewalk :: proc "contextless" (h: ^build.Finder, lo: u64) -> hook.Walk_Result {
		regs: hook.Regs
		return walk_again((^Walk(S, build.Finder, LAX, build.FINDER_CAPS))(h.walk), h.src, lo, &regs, build.finder_hook)
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, build.finder_hook)
	}
	return build.records_find(r, path, out, answers, &FORMATS[S], &RULES, read, caller, respell, rewalk, frame, walk)
}

@(private)
is_whole_root_demand :: #force_inline proc "contextless" (demand: ^tape.Demand) -> bool {
	if demand == nil || len(demand.paths) != 1 || len(demand.nodes) != 1 || demand.limited || demand.facts || demand.deep || demand.deep_back {
		return false
	}
	root := &demand.nodes[0]
	return root.n_edges == 0 && root.descend == 0 && root.n_ends == 1 && .Whole in root.flags
}

@(private)
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	cap := min(len(out), len(docs))
	if can_parallel_concat(r, cap) {
		if n, done := records_scan_parallel(r, demand, out, docs, cap, S, LAX, read, caller); done {
			return n
		}
	}
	when !LAX {
		if r.framing == .Concatenated && r.opts.pieces == nil && r.opts.budget.memory == 0 && r.quarantine == nil && is_whole_root_demand(demand) {
			return records_scan_whole_concat(r, &r.block, out, docs, S, caller)
		}
	}
	return records_scan_one(r, demand, out, docs, S, LAX, read, caller)
}

@(private)
records_scan_one :: #force_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator, doc_alloc := runtime.Allocator{}, keep_block := false, lent_inout: ^[]tape.Node = nil) -> int {
	rewalk :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result {
		return walk_again((^Walk(S, build.Scanner, LAX, build.SCANNER_CAPS))(h.walk), h.b.doc.src, lo, regs, build.scanner_hook)
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, build.scanner_hook)
	}
	return build.records_scan(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, rewalk, node_bound, frame, walk, doc_alloc, keep_block, lent_inout)
}

// Fast path for whole-root `.Concatenated` `records_scan` without memory budget: keeps `stack`, `Walk`, and `Builder`
// alive across the batch, writes nodes directly into the unused tail of `rb.chunk`, and shares one immutable `Partial`
// block across the batch.
@(private)
records_scan_whole_concat :: #force_no_inline proc(r: ^Records, rb: ^tape.Record_Block, out: []tape.Record, docs: []tape.Document, $S: Spec, caller: runtime.Allocator, doc_alloc := runtime.Allocator{}, keep_block := false) -> (n: int) #no_bounds_check {
	if refused := tape.options_refused(&FORMATS[S], r.opts); refused != nil {
		r.err, r.at = refused, .Done
		return 0
	}
	if !tape.path_dups(&FORMATS[S], r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return 0
	}
	limit_out := min(len(out), len(docs))
	block := tape.record_block_allocator(rb) if keep_block else tape.record_block_batch(rb, caller)
	owner := doc_alloc if doc_alloc.procedure != nil else block
	if r.at == .Done || limit_out == 0 {
		return 0
	}
	scratch := r.opts.scratch if r.opts.scratch.procedure != nil else caller
	chunks := [1]tape.Record_Chunk{{lo = r.pos, hi = u64(len(r.src)), limit = limit_out}}
	records_scan_whole_chunks(r.src, r.opts, r.max_bytes, rb, block, owner, scratch, chunks[:], nil, out, docs, S)
	c := chunks[0]
	r.index += u64(c.done)
	r.pos = c.end_pos
	r.err = c.fatal
	if r.err != nil || r.pos >= u64(len(r.src)) {
		r.at = .Done
	} else {
		r.at = .After
	}
	return c.done
}

// Walks one or more `.Concatenated` chunks (claiming dynamically via `cursor` when non-nil) into `out`/`docs`, keeping
// `stack`, `frames`, `counts_buf`, `Builder`, `Walk`, and `shared_partial` alive across all chunks processed by this thread.
@(private)
records_scan_whole_chunks :: #force_no_inline proc(
	src: []u8, opts: Options, max_bytes: u64,
	rb: ^tape.Record_Block, block, owner, scratch: runtime.Allocator,
	chunks: []tape.Record_Chunk, cursor: ^uint,
	out: []tape.Record, docs: []tape.Document, $S: Spec,
) #no_bounds_check {
	counts_cover :: build.LINES_COUNTS_STACK * int(tape.MAX_CHILDREN)
	dups := tape.read_dups(&FORMATS[S], opts.dups)
	max_depth := tape.read_depth(opts)
	walk_limit := min(max_depth, MAX_LEVELS)

	stack: [WALK_LEVELS]Level(S) = ---
	frames: [build.LINES_FRAME_DEPTH]u64 = ---
	counts_buf: [build.LINES_COUNTS_STACK]tape.Child_Count = ---
	#assert(align_of(build.Builder) <= align_of(u64))
	b_raw: [size_of(build.Builder) / size_of(u64)]u64 = ---
	b := (^build.Builder)(&b_raw)
	build.lines_builder_init(b, src, &FORMATS[S], frames[:], counts_buf[:], block, scratch)
	defer build.lines_builder_cleanup(b)

	w: Walk(S, build.Builder, false, build.BUILDER_CAPS)
	walk_init(&w, src, b, raw_data(stack[:]), walk_limit, WALK_LEVELS, opts)
	w.allocator = scratch
	w.ctx = &b.ctx
	base_depth := min(w.limit, WALK_LEVELS)
	shared_partial: ^tape.Partial

	next_k := 0
	for {
		k := int(intrinsics.atomic_add(cursor, 1)) if cursor != nil else next_k
		next_k += 1
		if k >= len(chunks) {
			return
		}
		chunk := &chunks[k]
		if chunk.limit == 0 {
			chunk.end_pos = chunk.lo
			continue
		}
		src_chunk := src[:chunk.hi]
		b.doc.src = src_chunk
		w.src = src_chunk
		c_out := out[chunk.offset:][:chunk.limit]
		c_docs := docs[chunk.offset:][:chunk.limit]
		pos := chunk.lo
		src_end := chunk.hi
		n := 0
		fatal: tape.Error
		for n < chunk.limit {
			if pos >= src_end {
				break
			}
			if intrinsics.expect(shared_partial == nil, false) {
				perr: runtime.Allocator_Error
				shared_partial, perr = tape.partial_block(1, 1, 0, 0, 0, dups, block)
				if perr != nil {
					fatal = perr
					break
				}
				shared_partial.answers[0] = {tape.ROOT, .Found}
				shared_partial.starts[1] = 1
			}
			most := tape.node_most(node_bound(src_chunk[pos:src_end], min(max_depth, src_end - pos)), opts)
			want_min := clamp(most, 1, 64)
			aligned_off := 0
			aligned_ptr := uintptr(0)
			inplace := false
			if rb.chunk != nil {
				base_ptr := uintptr(raw_data(rb.chunk))
				mask := uintptr(align_of(tape.Node) - 1)
				aligned_ptr = (base_ptr + uintptr(rb.used) + mask) &~ mask
				aligned_off = int(aligned_ptr - base_ptr)
				avail := (len(rb.chunk) - aligned_off) / size_of(tape.Node) if aligned_off <= len(rb.chunk) else 0
				if intrinsics.expect(avail >= want_min, true) {
					room_nodes := min(avail, most, counts_cover)
					rb.last = aligned_off
					rb.used = aligned_off + room_nodes * size_of(tape.Node)
					b.doc.nodes = ([^]tape.Node)(aligned_ptr)[:room_nodes]
					b.end = u64(aligned_ptr) + u64(room_nodes * size_of(tape.Node))
					b.most = u32(most)
					b.flags = {.Borrowed, .Lent, .Counts_Borrowed}
					b.err, b.full, b.closed = nil, 0, tape.NO_NODE
					b.doc.counts, b.doc.facts, b.doc.partial, b.doc.ext, b.doc.present, b.doc.flags = nil, nil, nil, nil, {}, {}
					inplace = true
				}
			}
			if intrinsics.expect(!inplace, false) {
				raw, aerr := runtime.mem_alloc_non_zeroed(want_min * size_of(tape.Node), align_of(tape.Node), block)
				if aerr != nil || len(raw) < want_min * size_of(tape.Node) {
					fatal = aerr if aerr != nil else runtime.Allocator_Error.Out_Of_Memory
					break
				}
				if raw_data(raw) == raw_data(rb.chunk) {
					avail := len(rb.chunk) / size_of(tape.Node)
					room_nodes := min(avail, most, counts_cover)
					aligned_off = 0
					aligned_ptr = uintptr(raw_data(rb.chunk))
					rb.last = 0
					rb.used = room_nodes * size_of(tape.Node)
					b.doc.nodes = ([^]tape.Node)(aligned_ptr)[:room_nodes]
					b.end = u64(aligned_ptr) + u64(room_nodes * size_of(tape.Node))
					b.most = u32(most)
					b.flags = {.Borrowed, .Lent, .Counts_Borrowed}
					b.err, b.full, b.closed = nil, 0, tape.NO_NODE
					b.doc.counts, b.doc.facts, b.doc.partial, b.doc.ext, b.doc.present, b.doc.flags = nil, nil, nil, nil, {}, {}
					inplace = true
				} else {
					aligned_ptr = uintptr(raw_data(raw))
					b.doc.nodes = ([^]tape.Node)(aligned_ptr)[:want_min]
					b.end = u64(aligned_ptr) + u64(want_min * size_of(tape.Node))
					b.most = u32(most)
					b.flags = {.Borrowed, .Lent, .Counts_Borrowed}
					b.err, b.full, b.closed = nil, 0, tape.NO_NODE
					b.doc.counts, b.doc.facts, b.doc.partial, b.doc.ext, b.doc.present, b.doc.flags = nil, nil, nil, nil, {}, {}
				}
			}
			regs := build.builder_regs(b)
			w.rooms = uintptr(b.end)
			w.depth = base_depth
			w.tolerated = false

			res := run(&w, pos, 0, 0, &regs, build.builder_hook)
			if intrinsics.expect(w.owned, false) {
				hook.levels_free(&w)
				w.stack, w.room, w.owned = raw_data(stack[:]), WALK_LEVELS, false
			}
			end := res
			tolerated := w.tolerated
			if intrinsics.expect(u8(res) == hook.WALK_STOPPED, false) {
				none: hook.No_Hooks
				none_regs: hook.Regs
				end2, took2, _ := walk_item(src_chunk, pos, S, false, opts, max_depth, 0, &none, &none_regs, scratch, &b.ctx, hook.no_hook)
				end = end2
				tolerated ||= took2
			}
			stayed_inplace := inplace && uintptr(raw_data(b.doc.nodes)) == aligned_ptr
			if intrinsics.expect(u8(end) != 0, false) {
				if stayed_inplace {
					rb.used = aligned_off
				}
				_, _ = build.lines_builder_finish(b, rb, regs, 0, runtime.Allocator_Error.Out_Of_Memory, aligned_off, false, shared_partial, false, owner, frames[:], counts_buf[:])
				_, fatal, _ = hook.walk_error(end, &RULES)
				break
			}
			hi := u64(end) >> 16
			if intrinsics.expect(max_bytes != 0 && hi - pos > max_bytes, false) {
				if stayed_inplace {
					rb.used = aligned_off
				}
				_, _ = build.lines_builder_finish(b, rb, regs, 0, runtime.Allocator_Error.Out_Of_Memory, aligned_off, false, shared_partial, false, owner, frames[:], counts_buf[:])
				fatal = tape.Fault{at = pos, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
				break
			}
			root_close, werr, _ := hook.walk_error(res, &RULES)
			doc, e := build.lines_builder_finish(b, rb, regs, root_close, werr, aligned_off, stayed_inplace, shared_partial, tolerated, owner, frames[:], counts_buf[:])
			if intrinsics.expect(!stayed_inplace && e == nil, false) {
				if rb.last >= 0 && rb.chunk != nil && uintptr(raw_data(doc.nodes)) == uintptr(raw_data(rb.chunk)) + uintptr(rb.last) {
					rb.used = rb.last + len(doc.nodes) * size_of(tape.Node)
				}
			} else if intrinsics.expect(e != nil && stayed_inplace, false) {
				rb.used = aligned_off
			}
			c_out[n] = {lo = pos, hi = hi, err = e}
			c_docs[n] = doc
			n += 1
			pos = hi
		}
		chunk.done, chunk.end_pos, chunk.fatal = n, pos, fatal
	}
}

@(private)
record_frame :: #force_inline proc(r: ^Records, $S: Spec, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	get_rules :: #force_inline proc "contextless" () -> ^tape.Rules { return &RULES }
	open :: proc(r: ^Records, outer, lv: ^Path_Level, object: bool, depth: u64) -> build.Frame_Step {
		return frame_open(r, outer, lv, object, depth, S)
	}
	child :: #force_inline proc(r: ^Records, lv: ^Path_Level, object: bool) -> (u64, build.Frame_Step) {
		return frame_child(r, lv, object, S)
	}
	walk_fn :: proc(src: []u8, lo: u64, lax: bool, opts: Options, limit, steps: u64, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64) {
		if lax { return walk_item(src, lo, S, true, opts, limit, steps, h, regs, a, ctx, hook.no_hook) }
		return walk_item(src, lo, S, false, opts, limit, steps, h, regs, a, ctx, hook.no_hook)
	}
	return build.binary_record_frame(r, &FORMATS[S], allocator, get_rules, u8(Detail.No_Item), u8(Detail.Count_Too_Large), u8(Detail.Trailing), open, child, walk_fn)
}

@(private)
frame_open :: proc "contextless" (r: ^Records, outer, lv: ^Path_Level, object: bool, depth: u64, $S: Spec) -> build.Frame_Step {
	n := u64(len(r.src))
	at := r.pos
	tags: u64
	for at < n && r.src[at] >> 5 == 6 {
		tags += 1
		if r.src[at] & 31 > 27 {
			return .Other
		}
		tag, hl, read := read_head(r.src, at, r.src[at] & 31)
		if !read || tag >= 2 && tag <= 5 || S != .Cbor && !shortest(r.src[at] & 31, tag) || at + hl < n && tag_content_fault(r.src, at + hl, tag) != NO_FAULT {
			return .Other
		}
		at += hl
	}
	if at >= n || depth + 1 + outer.tagged + tags > tape.read_depth(r.opts) || r.steps <= 1 {
		return .Other
	}
	b := r.src[at]
	major := u8(5 if object else 4)
	if b >> 5 != major || b & 31 > 27 && (b & 31 != 31 || S != .Cbor) {
		return .Other
	}
	if b & 31 == 31 {
		lv.left, at = INDEF_COUNT, at + 1
	} else {
		arg, hl, read := read_head(r.src, at, b & 31)
		if !read || S != .Cbor && !shortest(b & 31, arg) {
			return .Other
		}
		if arg > (n - at - hl) >> (major - 4) {
			if !lv.passing || !build.binary_window_more(&r.records) {
				return .Other
			}
			lv.head, lv.need = at, max(u64) if arg > (max(u64) - at - hl) >> (major - 4) else at + hl + (arg << (major - 4))
		}
		lv.left, at = arg, at + hl
	}
	lv.tagged, lv.base = outer.tagged + tags, outer.key[1] if r.opts.pieces != nil else 0
	lv.key = {lv.base, lv.base}
	r.steps -= 1
	r.pos = at
	return .Done
}

@(private)
frame_child :: #force_inline proc(r: ^Records, lv: ^Path_Level, object: bool, $S: Spec) -> (u64, build.Frame_Step) {
	n := u64(len(r.src))
	if lv.left == 0 {
		return r.pos, .End
	}
	if lv.left == INDEF_COUNT {
		if r.pos >= n {
			return 0, item_refused(r, fault(n, .Truncated))
		}
		if r.src[r.pos] == 0xff {
			return r.pos + 1, .End
		}
	}
	next := Path_Level{left = lv.left, key = lv.key}
	at := r.pos
	if object {
		s: build.Frame_Step
		if at, s = frame_key(r, &next, S); s != .Done {
			return 0, s
		}
	}
	if next.left != INDEF_COUNT {
		next.left -= 1
	}
	if !lv.passing && lv == build.frame_level(&r.frame, len(r.path)) {
		r.next = next
	} else {
		level_take(r, lv, &next, S)
	}
	return at, .Done
}

@(private)
level_take :: #force_inline proc(r: ^Records, lv: ^Path_Level, next: ^Path_Level, $S: Spec) {
	lv.left, lv.key = next.left, next.key
	when S >= .Deterministic {
		if held := held_bytes(r) if r.opts.pieces != nil else nil; held != nil && lv.key[0] != lv.base {
			copy(held[lv.base:], held[lv.key[0]:lv.key[1]])
			lv.key = {lv.base, lv.base + lv.key[1] - lv.key[0]}
		}
	}
}

@(private, cold)
item_refused :: proc "contextless" (r: ^Records, res: hook.Walk_Result) -> build.Frame_Step {
	return build.binary_item_refused(&r.records, &r.frame, res, &RULES, u8(Detail.Count_Too_Large))
}

@(private)
held_bytes :: proc(r: ^Records) -> ^[dynamic]u8 {
	p := r.opts.pieces
	s, err := hook.piece_state(p, hook.Piece_State)
	if err != nil {
		return nil
	}
	if s.names.allocator.procedure == nil {
		s.names.allocator = p.allocator
	}
	return &s.names
}

@(private)
key_hold :: proc(r: ^Records, lv: ^Path_Level, lo, hi: u64, $S: Spec) -> hook.Walk_Result {
	held := held_bytes(r)
	if held == nil || resize(held, int(lv.key[1])) != nil {
		return hook.walk_result(lo, hook.WALK_NO_MEMORY)
	}
	if _, err := append(held, ..r.src[lo:hi]); err != nil {
		return hook.walk_result(lo, hook.WALK_NO_MEMORY)
	}
	key := [2]u64{lv.key[1], lv.key[1] + hi - lo}
	if lv.key[1] > lv.key[0] && !key_before(held[:], lv.key, key, S) {
		return hook.Walk_Result(lo << 16 | u64(key_fault(held[:], lv.key, key[0], key[1], r.opts.dups == .Refuse)) & 0xffff)
	}
	lv.key = key
	return 0
}

@(private)
frame_key :: proc(r: ^Records, lv: ^Path_Level, $S: Spec) -> (u64, build.Frame_Step) {
	h: build.Binary_Member_Key
	regs: hook.Regs
	levels: [2]Level(S)
	w: Walk(S, build.Binary_Member_Key, false, hook.NO_HOOKS_CAPS)
	walk_init(&w, r.src, &h, raw_data(levels[:]), 2, 2, r.opts)
	w.depth = 2
	res := run(&w, r.pos, 1, FLAG_OBJECT | 2, &regs, build.binary_member_key_hook)
	if u8(res) != hook.WALK_STOPPED {
		return 0, item_refused(r, res if u8(res) != 0 else fault(u64(res) >> 16, .Truncated))
	}
	end := u64(res) >> 16
	when S >= .Deterministic {
		if r.opts.pieces != nil {
			if e := key_hold(r, lv, r.pos, end, S); e != 0 {
				return 0, item_refused(r, e)
			}
		} else if !keys_ordered(r.src, &lv.key, r.pos, end, S) {
			return 0, item_refused(r, key_fault(r.src, lv.key, r.pos, end, r.opts.dups == .Refuse))
		}
	}
	r.key, r.took = h.key, w.tolerated
	return end, .Done
}

@(private)
record_walk :: #force_inline proc(r: ^Records, $S: Spec, $LAX: bool, lo: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> build.Record_Walk {
	when !LAX {
		if r.framing == .Concatenated && r.opts.pieces == nil {
			C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
			limit := tape.read_depth(r.opts)
			stack: [WALK_LEVELS]Level(S) = ---
			w: Walk(S, H, false, C)
			walk_init(&w, r.src, h, raw_data(stack[:]), min(limit, MAX_LEVELS), WALK_LEVELS, r.opts)
			w.allocator, w.ctx = allocator, ctx
			w.depth = hook.held_depth(h, regs, min(w.limit, WALK_LEVELS))
			when .Rooms in C {
				w.rooms = hook.rooms_end(h)
			}
			when .Walk in C {
				h.walk = &w
			}
			res := run(&w, lo, 0, 0, regs, on)
			when .Walk in C {
				h.walk = nil
			}
			if intrinsics.expect(w.owned, false) {
				hook.levels_free(&w)
			}
			walked := build.Record_Walk{res = res, tolerated = w.tolerated}
			end := res
			if intrinsics.expect(u8(res) == hook.WALK_STOPPED, false) {
				none: hook.No_Hooks
				none_regs: hook.Regs
				end2, took2, _ := walk_item(r.src, lo, S, false, r.opts, limit, 0, &none, &none_regs, allocator, ctx, hook.no_hook)
				end = end2
				walked.tolerated ||= took2
			}
			if intrinsics.expect(u8(end) != 0, false) {
				_ = build.binary_item_refused(&r.records, &r.frame, end, &RULES, u8(Detail.Count_Too_Large))
				return walked
			}
			walked.hi, walked.ok = u64(end) >> 16, true
			r.pos, r.at = walked.hi, .After
			return walked
		}
	}
	return record_walk_slow(r, S, LAX, lo, h, regs, allocator, ctx, on)
}

@(private = "file")
record_walk_slow :: #force_no_inline proc(r: ^Records, $S: Spec, $LAX: bool, lo: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> build.Record_Walk {
	tagged := u64(0) if r.framing == .Concatenated else build.frame_level(&r.frame, len(r.path)).tagged
	walk_h :: proc "contextless" (src: []u8, lo: u64, opts: Options, limit, steps: u64, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64) {
		return walk_item(src, lo, S, LAX, opts, limit, steps, h, regs, a, ctx, on)
	}
	walk_none :: proc "contextless" (src: []u8, lo: u64, opts: Options, limit, steps: u64, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool, u64) {
		return walk_item(src, lo, S, LAX, opts, limit, steps, h, regs, a, ctx, hook.no_hook)
	}
	take :: proc(r: ^Records) {
		level_take(r, build.frame_level(&r.frame, len(r.path)), &r.next, S)
	}
	return build.binary_record_walk(r, lo, tagged, h, regs, allocator, ctx, &RULES, u8(Detail.Count_Too_Large), walk_h, walk_none, take)
}
