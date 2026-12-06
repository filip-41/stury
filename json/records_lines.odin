package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Fast paths for non-LAX `.Lines` record validation, find, and scan without memory budget,
// `max_bytes`, or quarantine: keeps `stack` and `Walk` attached across the line loop.

@(private = "file")
Lines_Walk_Ctx :: struct {
	stack:      [^]u32,
	base_depth: u64,
}

// Fast path for non-LAX `.Lines` validation without memory budget, `max_bytes`, or quarantine: keeps `stack` and `Walk`
// attached across the line loop instead of re-attaching and detaching per record.
@(private)
records_validate_lines :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, caller: runtime.Allocator) -> (n: int) {
	if !tape.validate_dups(&FORMATS[S], r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return 0
	}
	if r.at == .Done || len(out) == 0 {
		return 0
	}
	w := (^Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS))(&r.walk)
	stack: [WALK_LEVELS]u32 = ---
	h: hook.No_Hooks
	regs: hook.Regs
	ctx := context
	limit := tape.read_depth(r.opts)
	walk_start(w, r.src, raw_data(stack[:]), &h, &regs, caller, &ctx, limit, r.opts.tolerate, 0)
	base_depth := min(w.limit, WALK_LEVELS)
	w.depth = base_depth
	defer walk_detach(w)

	base := raw_data(r.src)
	src_n := u64(len(r.src))
	for n < len(out) {
		lo, cut, framed := record_frame_delim(r, S, false)
		if !framed {
			break
		}
		w.ind, w.tolerated = INDENT_START, false
		when S == .Json5 {
			w.refused = 0
		}
		res := enter(base[lo:], base[min(src_n, cut + RECORD_AHEAD):], indent_start(w), w, 0, 0, 0, GAP_START, hook.no_hook)
		if w.owned {
			hook.levels_free(w)
			w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
		}
		if !line_read(r.src, res, cut, false) {
			res = validate_line_alone(w, base, lo, cut, raw_data(stack[:]), base_depth)
		}
		if u8(res) != 0 {
			_, err, _ := hook.walk_error(res, &RULES)
			if err != nil {
				out[n] = {lo = lo, hi = cut, err = err}
				n += 1
			}
		}
		r.index += 1
	}
	return n
}

// Re-walks a line that did not read cleanly against the whole text, keeping `w` attached to `stack`.
@(private = "file", cold)
validate_line_alone :: #force_no_inline proc "contextless" (w: ^Walk($S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS), base: [^]u8, lo, cut: u64, stack: [^]u32, base_depth: u64) -> hook.Walk_Result {
	w.ind, w.tolerated = INDENT_START, false
	when S == .Json5 {
		w.refused = 0
	}
	res := enter(base[lo:], base[cut:], indent_start(w), w, 0, 0, 0, GAP_START, hook.no_hook)
	res = walk_tail(w, res, base[cut:], hook.no_hook)
	if w.owned {
		hook.levels_free(w)
		w.stack, w.room, w.depth, w.owned = stack, WALK_LEVELS, base_depth, false
	}
	return res
}

// Shared per-line walk step for `records_find_lines` and `records_scan_lines`.
@(private = "file")
lines_walk_step :: #force_inline proc(jr: ^Records, wc: ^Lines_Walk_Ctx, lo, cut: u64, alone: bool, h: ^$H, regs: ^hook.Regs, ctx: ^runtime.Context, $S: Spec, $C: hook.Capabilities, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> build.Record_Walk {
	jw := (^Walk(S, H, false, C))(&jr.walk)
	jw.hooks, jw.regs = h, regs
	if ctx != nil {
		jw.ctx = ctx
	}
	jw.ind, jw.tolerated, jw.rested, jw.skip_len = INDENT_START, false, false, 0
	jw.depth = wc.base_depth
	when S == .Json5 {
		jw.refused = 0
	}
	h.walk = jw
	base := raw_data(jr.src)
	res: hook.Walk_Result
	if !alone {
		res = enter(base[lo:], base[min(u64(len(jr.src)), cut + RECORD_AHEAD):], indent_start(jw), jw, regs.a, regs.b, regs.c, GAP_START, on)
	} else {
		res = enter(base[lo:], base[cut:], indent_start(jw), jw, regs.a, regs.b, regs.c, GAP_START, on)
		res = walk_tail(jw, res, base[cut:], on)
	}
	h.walk = nil
	if intrinsics.expect(jw.owned, false) {
		hook.levels_free(jw)
		jw.stack, jw.room, jw.depth, jw.owned = wc.stack, WALK_LEVELS, wc.base_depth, false
	}
	return {res = res, hi = cut, again = !alone && !line_read(jr.src, res, cut, false), tolerated = jw.tolerated, ok = true}
}

// Fast path for non-LAX `.Lines` find without memory budget, `max_bytes`, or quarantine: keeps `stack` and `Walk`
// attached across the line loop.
@(private)
records_find_lines :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	w := (^Walk(S, build.Finder, false, build.FINDER_CAPS))(&r.walk)
	stack: [WALK_LEVELS]u32 = ---
	ctx := context
	limit := tape.read_depth(r.opts)
	walk_start(w, r.src, raw_data(stack[:]), nil, nil, caller, &ctx, limit, r.opts.tolerate, 0)
	wctx := Lines_Walk_Ctx{raw_data(stack[:]), min(w.limit, WALK_LEVELS)}
	defer {
		if w.owned {
			hook.levels_free(w)
		}
		walk_detach(w)
	}
	frame :: #force_inline proc "contextless" (br: ^tape.Records) -> (u64, u64, bool) {
		return record_frame_delim(container_of(br, Records, "records"), S, false)
	}
	walk :: #force_inline proc(br: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Finder, regs: ^hook.Regs, user: rawptr) -> build.Record_Walk {
		return lines_walk_step(container_of(br, Records, "records"), (^Lines_Walk_Ctx)(user), lo, cut, alone, h, regs, nil, S, build.FINDER_CAPS, build.finder_hook)
	}
	rewalk :: proc "contextless" (h: ^build.Finder, lo: u64) -> hook.Walk_Result { regs: hook.Regs; return walk_again((^Walk(S, build.Finder, false, build.FINDER_CAPS))(h.walk), h.src, lo, &regs, build.finder_hook) }
	return build.records_find_lines(r, path, out, answers, &FORMATS[S], &RULES, read, caller, &wctx, tape.number_respell, rewalk, frame, walk)
}

// Fast path for non-LAX `.Lines` whole-root `Builder` scan without memory budget, `max_bytes`, quarantine, or
// `stop_early`: keeps `stack`, `Walk`, and `Builder` alive across the line loop, writes nodes directly into the unused
// tail of `r.block.chunk`, and shares one immutable `Partial` block across the batch.
@(private)
records_scan_whole_lines :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, caller: runtime.Allocator, doc_alloc: runtime.Allocator, $KEEP_BLOCK: bool) -> (n: int) #no_bounds_check {
	if refused := build.lines_scan_refused(&FORMATS[S], r.opts, demand); refused != nil {
		r.err, r.at = refused, .Done
		return 0
	}
	limit := min(len(out), len(docs))
	block := tape.record_block_allocator(&r.block) when KEEP_BLOCK else tape.record_block_batch(&r.block, caller)
	if r.at == .Done || limit == 0 {
		return 0
	}
	owner := doc_alloc when KEEP_BLOCK else block
	scratch := r.opts.scratch if r.opts.scratch.procedure != nil else caller
	resolved_dups := tape.read_dups(&FORMATS[S], r.opts.dups)
	on :: build.builder_hook when S == .Json else build.builder_hook_kept

	frames: [build.LINES_FRAME_DEPTH]u64 = ---
	counts_buf: [build.LINES_COUNTS_STACK]tape.Child_Count = ---
	stack: [WALK_LEVELS]u32 = ---
	#assert(align_of(build.Builder) <= align_of(u64))
	b_raw: [size_of(build.Builder) / size_of(u64)]u64 = ---
	b := (^build.Builder)(&b_raw)
	build.lines_builder_init(b, r.src, &FORMATS[S], frames[:], counts_buf[:], block, scratch)
	defer build.lines_builder_cleanup(b)

	w := (^Walk(S, build.Builder, false, build.BUILDER_CAPS))(&r.walk)
	regs: hook.Regs
	max_depth := tape.read_depth(r.opts)
	walk_start(w, r.src, raw_data(stack[:]), b, &regs, scratch, &b.ctx, max_depth, r.opts.tolerate, 0)
	base_depth := min(w.limit, WALK_LEVELS)
	w.depth = base_depth
	defer {
		if w.owned {
			hook.levels_free(w)
		}
		walk_detach(w)
	}

	shared_partial: ^tape.Partial
	base := raw_data(r.src)
	src_n := u64(len(r.src))
	for n < limit {
		lo, cut, framed := record_frame_delim(r, S, false)
		if !framed {
			break
		}
		if intrinsics.expect(shared_partial == nil, false) {
			perr: runtime.Allocator_Error
			shared_partial, perr = tape.partial_block(1, 1, 0, 0, 0, resolved_dups, block)
			if perr != nil {
				r.err, r.at = perr, .Done
				break
			}
			shared_partial.facts = demand.facts
			shared_partial.answers[0] = {0, .Found}
			shared_partial.starts[1] = 1
		}
		most := tape.node_most(node_bound(r.src[lo:cut], min(max_depth, cut - lo)), r.opts)
		aligned_off, inplace, perr := build.lines_builder_prepare(b, &r.block, block, most, frames[:], counts_buf[:])
		if intrinsics.expect(perr != nil, false) {
			r.err, r.at = perr, .Done
			break
		}
		w.rooms = uintptr(b.end)
		w.ind, w.tolerated, w.grow = INDENT_START, false, 0
		w.depth = base_depth
		when S == .Json5 {
			w.refused = 0
		}
		regs = build.builder_regs(b)
		res := enter(base[lo:], base[min(src_n, cut + RECORD_AHEAD):], indent_start(w), w, regs.a, regs.b, regs.c, GAP_START, on)
		if intrinsics.expect(w.owned, false) {
			hook.levels_free(w)
			w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
		}
		if intrinsics.expect(!line_read(r.src, res, cut, false), false) {
			if rerr := build.lines_builder_reset_alone(b, inplace, frames[:], counts_buf[:]); rerr != nil {
				r.err, r.at = rerr, .Done
				break
			}
			res = scan_whole_line_alone(w, b, &regs, base, lo, cut, raw_data(stack[:]), base_depth, on)
		}
		root_close, werr, _ := hook.walk_error(res, &RULES)
		doc, e := build.lines_builder_finish(b, &r.block, regs, root_close, werr, aligned_off, inplace, shared_partial, w.tolerated, owner, frames[:], counts_buf[:])
		r.index += 1
		out[n], docs[n] = {lo = lo, hi = cut, err = e}, doc
		n += 1
	}
	return n
}

// Re-walks a whole-root line alone after the whole-text pass did not read it cleanly, keeping `w` attached to `stack`.
@(private = "file", cold)
scan_whole_line_alone :: #force_no_inline proc "contextless" (w: ^Walk($S, build.Builder, false, build.BUILDER_CAPS), b: ^build.Builder, regs: ^hook.Regs, base: [^]u8, lo, cut: u64, stack: [^]u32, base_depth: u64, $on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	w.rooms = uintptr(b.end)
	w.ind, w.tolerated, w.grow = INDENT_START, false, 0
	w.depth = base_depth
	when S == .Json5 {
		w.refused = 0
	}
	regs^ = build.builder_regs(b)
	res := enter(base[lo:], base[cut:], indent_start(w), w, regs.a, regs.b, regs.c, GAP_START, on)
	res = walk_tail(w, res, base[cut:], on)
	if w.owned {
		hook.levels_free(w)
		w.stack, w.room, w.depth, w.owned = stack, WALK_LEVELS, base_depth, false
	}
	return res
}

// Fast path for selective non-LAX `.Lines` scan without memory budget, `max_bytes`, or quarantine: keeps `stack` and
// `Walk` attached across the line loop.
@(private)
records_scan_lines :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, read: tape.Read_Options, caller: runtime.Allocator, doc_alloc: runtime.Allocator, $KEEP_BLOCK: bool, lent_inout: ^[]tape.Node) -> int {
	w := (^Walk(S, build.Scanner, false, build.SCANNER_CAPS))(&r.walk)
	stack: [WALK_LEVELS]u32 = ---
	scratch := r.opts.scratch if r.opts.scratch.procedure != nil else caller
	limit := tape.read_depth(r.opts)
	walk_start(w, r.src, raw_data(stack[:]), nil, nil, scratch, nil, limit, r.opts.tolerate, 0)
	wctx := Lines_Walk_Ctx{raw_data(stack[:]), min(w.limit, WALK_LEVELS)}
	defer {
		if w.owned {
			hook.levels_free(w)
		}
		walk_detach(w)
	}
	frame :: #force_inline proc "contextless" (br: ^tape.Records) -> (u64, u64, bool) {
		return record_frame_delim(container_of(br, Records, "records"), S, false)
	}
	walk :: #force_inline proc(br: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, user: rawptr) -> build.Record_Walk {
		return lines_walk_step(container_of(br, Records, "records"), (^Lines_Walk_Ctx)(user), lo, cut, alone, h, regs, &h.b.ctx, S, build.SCANNER_CAPS, build.scanner_hook)
	}
	rewalk :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result { return walk_again((^Walk(S, build.Scanner, false, build.SCANNER_CAPS))(h.walk), h.b.doc.src, lo, regs, build.scanner_hook) }
	return build.records_scan_lines(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, &wctx, rewalk, node_bound, frame, walk, doc_alloc, KEEP_BLOCK, lent_inout)
}
