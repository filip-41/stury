package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/binary"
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

records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Cbor, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec, r.steps = spec, tape.read_steps(opts)
	binary.records_init(&r.records, &r.frame, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, records_release)
	return
}

@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(hook.READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Cbor:
		return records_validate_as(r, out, .Cbor, true, allocator) if lax else records_validate_as(r, out, .Cbor, false, allocator)
	case .Preferred:
		return records_validate_as(r, out, .Preferred, true, allocator)
	case .Deterministic:
		return records_validate_as(r, out, .Deterministic, true, allocator)
	case .Length_First:
		return records_validate_as(r, out, .Length_First, true, allocator)
	}
	return 0
}

@(require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(hook.READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Cbor:
		return records_next_as(r, out, .Cbor, true, allocator) if lax else records_next_as(r, out, .Cbor, false, allocator)
	case .Preferred:
		return records_next_as(r, out, .Preferred, true, allocator)
	case .Deterministic:
		return records_next_as(r, out, .Deterministic, true, allocator)
	case .Length_First:
		return records_next_as(r, out, .Length_First, true, allocator)
	}
	return 0
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(hook.READ_STACK)
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Cbor:
		return records_scan_as(r, demand, out, docs, .Cbor, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Cbor, false, read, allocator)
	case .Preferred:
		return records_scan_as(r, demand, out, docs, .Preferred, true, read, allocator)
	case .Deterministic:
		return records_scan_as(r, demand, out, docs, .Deterministic, true, read, allocator)
	case .Length_First:
		return records_scan_as(r, demand, out, docs, .Length_First, true, read, allocator)
	}
	return 0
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
			if build.can_parallel_records(r, len(out), 1) {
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
	base_depth := validate_concat_walk_init(&w, r.src, &h, stack[:], r.opts, caller, &ctx)

	pos := r.pos
	r.err = validate_concat_span(&w, stack[:], base_depth, &regs, &pos, u64(len(r.src)), r.max_bytes, &r.index)
	r.pos, r.at = pos, .Done
	return 0
}

@(private = "file")
records_next_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	cap := len(out)
	if can_parallel_concat(r, cap) && tape.validate_dups(&FORMATS[S], r.opts) {
		if n, done := records_next_parallel(r, out, cap, S, LAX, caller); done {
			return n
		}
	}
	return records_next_one(r, out, S, LAX, caller)
}

@(private)
records_next_one :: #force_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_next(r, out, &FORMATS[S], &RULES, caller, frame, walk)
}

@(private)
is_whole_root_demand :: #force_inline proc "contextless" (demand: ^tape.Demand) -> bool {
	if demand == nil || len(demand.paths) != 1 || len(demand.nodes) != 1 || demand.limited || demand.facts || demand.deep || demand.deep_back {
		return false
	}
	root := &demand.nodes[0]
	return root.n_edges == 0 && root.descend == 0 && root.n_ends == 1 && .Whole in root.flags
}

@(private = "file")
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
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		return record_frame(container_of(r, Records, "records"), S, a)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), S, LAX, lo, h, regs, a, ctx, build.scanner_hook)
	}
	return build.records_scan(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, scanner_rewalk(S, LAX), build.default_node_bound, frame, walk, doc_alloc, keep_block, lent_inout)
}

// Fast path for whole-root `.Concatenated` `records_scan` without memory budget: keeps `stack`, `Walk`, and `Builder`
// alive across the batch, writes nodes directly into the unused tail of `rb.chunk`, and shares one immutable `Partial`
// block across the batch.
@(private = "file")
records_scan_whole_concat :: #force_no_inline proc(r: ^Records, rb: ^tape.Record_Block, out: []tape.Record, docs: []tape.Document, $S: Spec, caller: runtime.Allocator) -> (n: int) #no_bounds_check {
	if refused := tape.options_refused(&FORMATS[S], r.opts); refused != nil {
		r.err, r.at = refused, .Done
		return 0
	}
	if !tape.path_dups(&FORMATS[S], r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return 0
	}
	limit_out := min(len(out), len(docs))
	block := tape.record_block_batch(rb, caller)
	owner := block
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
	dups := tape.read_dups(&FORMATS[S], opts.dups)
	max_depth := tape.read_depth(opts)
	walk_limit := min(max_depth, MAX_LEVELS)

	stack: [WALK_LEVELS]Level(S) = ---
	frames: [build.FRAME_DEPTH]u64 = ---
	counts_buf: [build.COUNTS_STACK]tape.Child_Count = ---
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
				shared_partial, perr = tape.partial_whole(dups, false, block)
				if perr != nil {
					fatal = perr
					break
				}
			}
			most := tape.node_most(build.default_node_bound(src_chunk[pos:src_end], min(max_depth, src_end - pos)), opts)
			aligned_off, inplace, perr := build.lines_builder_prepare(b, rb, block, most, frames[:], counts_buf[:], true)
			if intrinsics.expect(perr != nil, false) {
				fatal = perr
				break
			}
			aligned_ptr := uintptr(raw_data(b.doc.nodes))
			regs := build.builder_regs(b)
			w.rooms = uintptr(b.end)
			w.depth = base_depth
			w.tolerated = false

			res := run(&w, pos, 0, 0, &regs, builder_hook_drop_facts)
			hook.levels_reset(&w, raw_data(stack[:]), WALK_LEVELS, base_depth)
			end := res
			tolerated := w.tolerated
			if intrinsics.expect(u8(res) == hook.WALK_STOPPED, false) {
				end2, took2 := rewalk_item_end(src_chunk, pos, S, opts, max_depth, scratch, &b.ctx)
				end = end2
				tolerated ||= took2
			}
			stayed_inplace := inplace && uintptr(raw_data(b.doc.nodes)) == aligned_ptr
			hi := u64(end) >> 16
			too_wide := u8(end) == 0 && max_bytes != 0 && hi - pos > max_bytes
			if intrinsics.expect(u8(end) != 0 || too_wide, false) {
				if stayed_inplace {
					rb.used = aligned_off
				}
				_, _ = build.lines_builder_finish(b, rb, regs, 0, nil, aligned_off, false, shared_partial, false, owner, frames[:], counts_buf[:])
				if too_wide {
					err_at := pos
					pos = hi
					fatal = tape.Fault{at = err_at, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
				} else {
					_, fatal, _ = hook.walk_error(end, &RULES)
				}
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

@(private = "file")
builder_hook_drop_facts :: #force_inline proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if intrinsics.expect(t.role > .Key, false) {
		return s, .Next
	}
	return build.builder_hook(h, s, t)
}

@(private, cold)
rewalk_item_end :: #force_no_inline proc "contextless" (src: []u8, pos: u64, $S: Spec, opts: Options, max_depth: u64, alloc: runtime.Allocator, ctx: ^runtime.Context) -> (hook.Walk_Result, bool) {
	none: hook.No_Hooks
	none_regs: hook.Regs
	end, took, _ := walk_item(src, pos, S, false, opts, max_depth, 0, &none, &none_regs, alloc, ctx, hook.no_hook)
	return end, took
}
