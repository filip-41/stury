package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// The records of a text read in one walk, whose gap table goes on from each record to the next, so that a record is
// read with the gaps the records before it taught. Each record is judged as a read of its bytes alone judges them, in
// place in the text.

// The records of a text of a JSON spec, which `records_open` makes and each call of `records_validate`,
// `records_find` or `records_scan` reads in batches, as `tape.Records` says.
Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	// What the walk learned, kept from record to record. A walk of any spec and hook is laid out as this one, or as its
	// front when it has no `LAX`.
	walk:          Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS),
	frame:         build.Frame(build.Frame_Level),
	// In a text in pieces, the first byte of the window the gaps were last checked against, and under `.Lines`/`.Seq`
	// where the framing stopped at the last window's end: `open` once the record at `pos` has begun, its delimiter
	// looked for up to `seen`.
	window:        u64,
	seen:          u64,
	open:          bool,
	// Under `.Seq`, `seq_rs` is set once a 0x1E record separator has been passed, and `seq_unframed` marks a record
	// framed before the first 0x1E. Under `.Concatenated` in pieces, `skip_line` skips to the next LF after a fault.
	seq_rs:        bool,
	seq_unframed:  bool,
	skip_line:     bool,
	// The reads of the spec and `LAX` the records were opened with, which `records_open` picks, so that a caller of one
	// spec links the walks of that spec alone.
	validate_as:   Records_Validate,
	find_as:       Records_Find,
	scan_as:       Records_Scan,
}

// The batch reads one spec and `LAX` give, each an instance of `records_validate_as` and its kin, which `records_open`
// picks.
@(private)
Records_Validate :: #type proc(r: ^Records, out: []tape.Record, allocator: runtime.Allocator) -> int
@(private)
Records_Find :: #type proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read: tape.Read_Options, allocator: runtime.Allocator) -> int
@(private)
Records_Scan :: #type proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read: tape.Read_Options, allocator: runtime.Allocator) -> int

// The three batch reads of one spec and `LAX`, which `records_open` picks.
@(private)
Records_Reads :: struct {
	validate: Records_Validate,
	find:     Records_Find,
	scan:     Records_Scan,
}

#assert(size_of(Walk(.Json5, build.Scanner, false, build.SCANNER_CAPS)) <= size_of(Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS)))
#assert(offset_of(Walk(.Json5, build.Scanner, false, build.SCANNER_CAPS), gaps) == offset_of(Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS), gaps))
#assert(size_of(Walk(.Json5, build.Builder, false, build.BUILDER_CAPS)) <= size_of(Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS)))
#assert(offset_of(Walk(.Json5, build.Builder, false, build.BUILDER_CAPS), gaps) == offset_of(Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS), gaps))
#assert(size_of(Walk(.Json5, build.Finder, false, build.FINDER_CAPS)) <= size_of(Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS)))
#assert(offset_of(Walk(.Json5, build.Finder, false, build.FINDER_CAPS), gaps) == offset_of(Walk(.Json, hook.No_Hooks, true, hook.NO_HOOKS_CAPS), gaps))

// A record's walk reads at most this far past its line, so a value that runs on past its line is refused after a
// bounded read, while every block the walk reads within the line has its bytes ahead.
@(private)
RECORD_AHEAD :: 256

// Opens the records of `src`, a text of `spec` framed as `framing`, each read under `opts`. Under `.Elements` and
// `.Members` the records are those of the container `path` reaches, the root for none, as `tape.Records` says: the
// framing passes the members and elements before it, judging each, and those after it. A path of more than seven steps,
// and in a text in pieces a value off the path that a window cuts more than seven levels deep, take memory from the
// context's allocator, which `tape.destroy_records` frees. The budget's limits hold for each
// record, but `Budget.steps` under `.Elements` and `.Members`, which counts the containers of the whole text. Options
// of another format family, and a `path` the framing or the policy for repeated keys does not take, end the records
// with `tape.Bad_Option` before any is read, as `tape.records_path_refused` says. A text in pieces opens with its
// first window, as `tape.Records` says.
records_open :: #force_inline proc(src: []u8, framing := tape.Framing.Lines, spec := Spec.Json, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	if spec > max(Spec) {
		panic("json: spec out of range")
	}
	r.src, r.framing, r.spec, r.opts, r.pos, r.path = src, framing, spec, opts, u64(spell.bom_length(src)), path
	if opts.pieces != nil {
		// The byte order mark is judged once the first record is framed, when the window may hold it.
		r.src, r.pos = tape.piece_src(src, opts.pieces.from), 0
	}
	if e := tape.options_refused(&FORMATS[spec], opts); e != nil {
		r.err, r.at = e, .Done
	} else if e = tape.records_path_refused(&FORMATS[spec], framing, path, opts); e != nil {
		r.err, r.at = e, .Done
	} else if framing == .Elements || framing == .Members {
		if fe := build.frame_init(&r.frame, path); fe != nil {
			r.err, r.at = fe, .Done
		}
	}
	r.release = records_release
	if framing == .Concatenated {
		r.skip = records_skip_proc
	}
	walk_init(&r.walk, src, nil, (^hook.No_Hooks)(nil), nil, {}, nil, tape.read_depth(opts), opts.tolerate, opts.budget.steps)
	lax := tape.read_lax(opts)
	chosen: Records_Reads
	switch spec {
	case .Json:  chosen = records_reads_of(.Json, true) if lax else records_reads_of(.Json, false)
	case .Jsonc: chosen = records_reads_of(.Jsonc, true) if lax else records_reads_of(.Jsonc, false)
	case .Json5: chosen = records_reads_of(.Json5, true) if lax else records_reads_of(.Json5, false)
	}
	r.validate_as, r.find_as, r.scan_as = chosen.validate, chosen.find, chosen.scan
	return
}

@(private)
records_reads_of :: #force_inline proc "contextless" ($S: Spec, $LAX: bool) -> Records_Reads {
	return {
		validate = proc(r: ^Records, out: []tape.Record, allocator: runtime.Allocator) -> int {
			return records_validate_as(r, out, S, LAX, allocator)
		},
		find = proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read: tape.Read_Options, allocator: runtime.Allocator) -> int {
			return records_find_as(r, path, out, answers, S, LAX, read, allocator)
		},
		scan = proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read: tape.Read_Options, allocator: runtime.Allocator) -> int {
			return records_scan_as(r, demand, out, docs, S, LAX, read, allocator)
		},
	}
}

// Reads the next records of `r` and judges each, as `validate` judges its bytes alone, keeping in `out` those that do
// not read. Returns how many it filled, and fewer than `len(out)` once the records have ended, when `err` says why, nil
// at the text's end. Only a record nesting past `WALK_LEVELS` allocates, for its open levels. Needs `READ_STACK` bytes
// of stack and faults on a thread with less.
@(require_results)
records_validate :: #force_inline proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(READ_STACK)
	return r.validate_as(r, out, allocator)
}

// Reads the next records of `r` into `out`, and for each the first value `path` reaches in it into the same place of
// `answers`, as `find` reads its bytes alone, with every offset from the text's first byte. Returns how many it filled,
// at most the shorter of the two slices, and fewer once the records have ended. Under `.Elements` and `.Members` the
// walk reads each value to its end whatever `read.stop_early` says, as the next starts there. Allocates as `find` does.
// Needs `READ_STACK` bytes of stack and faults on a thread with less.
@(require_results)
records_find :: #force_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(READ_STACK)
	return r.find_as(r, path, out, answers, read, allocator)
}

// Reads the next records of `r` into `out`, and for each the document of its nodes the paths of `demand` reach into the
// same place of `docs`, as `scan` reads its bytes alone. Returns how many it filled, at most the shorter of the two
// slices, and fewer once the records have ended. Each document's nodes point into the text, and the documents are in the
// records' block, valid until the next call or `tape.destroy_records`, as `tape.Record_Block` says, so the memory the
// records hold is bounded by the slices a call is given. Under `.Elements` and `.Members` the walk reads each value to
// its end whatever `read.stop_early` says, as the next starts there. Needs `READ_STACK` bytes of stack and faults on a
// thread with less.
@(require_results)
records_scan :: #force_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	hook.probe_stack(READ_STACK)
	return r.scan_as(r, demand, out, docs, read, allocator)
}

@(private)
records_validate_one :: #force_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	when !LAX {
		if r.framing == .Lines && r.opts.pieces == nil && r.opts.budget.memory == 0 && r.max_bytes == 0 && r.quarantine == nil {
			return records_validate_lines(r, out, S, caller)
		}
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) { return record_frame_of(r, S, LAX, hook.No_Hooks, a) }
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk { return record_walked(container_of(r, Records, "records"), S, LAX, lo, cut, alone, h, regs, a, ctx, hook.no_hook) }
	return build.records_validate(r, out, &FORMATS[S], &RULES, caller, frame, walk, false)
}

// Fast path for non-LAX `.Lines` validation without memory budget, `max_bytes`, or quarantine: keeps `stack` and `Walk`
// attached across the line loop instead of re-attaching and detaching per record.
@(private = "file")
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

@(private = "file")
Lines_Walk_Ctx :: struct {
	stack:      [^]u32,
	base_depth: u64,
}

@(private)
records_find_one :: #force_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	when !LAX {
		if r.framing == .Lines && r.opts.pieces == nil && r.opts.budget.memory == 0 && r.max_bytes == 0 && r.quarantine == nil {
			return records_find_lines(r, path, out, answers, S, read, caller)
		}
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) { return record_frame_of(r, S, LAX, build.Finder, a) }
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk { return record_walked(container_of(r, Records, "records"), S, LAX, lo, cut, alone, h, regs, a, ctx, build.finder_hook) }
	rewalk :: proc "contextless" (h: ^build.Finder, lo: u64) -> hook.Walk_Result { regs: hook.Regs; return walk_again((^Walk(S, build.Finder, LAX, build.FINDER_CAPS))(h.walk), h.src, lo, &regs, build.finder_hook) }
	return build.records_find(r, path, out, answers, &FORMATS[S], &RULES, read, caller, tape.number_respell, rewalk, frame, walk)
}

// Fast path for non-LAX `.Lines` find without memory budget, `max_bytes`, or quarantine: keeps `stack` and `Walk`
// attached across the line loop.
@(private = "file")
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
		jr := container_of(br, Records, "records")
		wc := (^Lines_Walk_Ctx)(user)
		jw := (^Walk(S, build.Finder, false, build.FINDER_CAPS))(&jr.walk)
		jw.hooks, jw.regs = h, regs
		jw.ind, jw.tolerated, jw.rested, jw.skip_len = INDENT_START, false, false, 0
		jw.depth = wc.base_depth
		when S == .Json5 {
			jw.refused = 0
		}
		h.walk = jw
		base := raw_data(jr.src)
		res: hook.Walk_Result
		if !alone {
			res = enter(base[lo:], base[min(u64(len(jr.src)), cut + RECORD_AHEAD):], indent_start(jw), jw, regs.a, regs.b, regs.c, GAP_START, build.finder_hook)
		} else {
			res = enter(base[lo:], base[cut:], indent_start(jw), jw, regs.a, regs.b, regs.c, GAP_START, build.finder_hook)
			res = walk_tail(jw, res, base[cut:], build.finder_hook)
		}
		h.walk = nil
		if intrinsics.expect(jw.owned, false) {
			hook.levels_free(jw)
			jw.stack, jw.room, jw.depth, jw.owned = wc.stack, WALK_LEVELS, wc.base_depth, false
		}
		return {res = res, hi = cut, again = !alone && !line_read(jr.src, res, cut, false), tolerated = jw.tolerated, ok = true}
	}
	rewalk :: proc "contextless" (h: ^build.Finder, lo: u64) -> hook.Walk_Result { regs: hook.Regs; return walk_again((^Walk(S, build.Finder, false, build.FINDER_CAPS))(h.walk), h.src, lo, &regs, build.finder_hook) }
	return build.records_find_lines(r, path, out, answers, &FORMATS[S], &RULES, read, caller, &wctx, tape.number_respell, rewalk, frame, walk)
}

@(private)
records_scan_one :: #force_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator, doc_alloc: runtime.Allocator, $KEEP_BLOCK: bool, lent_inout: ^[]tape.Node = nil) -> int {
	when !LAX {
		if r.framing == .Lines && r.opts.pieces == nil && r.opts.budget.memory == 0 && r.max_bytes == 0 && r.quarantine == nil {
			if !read.stop_early && build.demand_is_whole(demand) && (S == .Json || !demand.facts) {
				return records_scan_whole_lines(r, demand, out, docs, S, caller, doc_alloc, KEEP_BLOCK)
			}
			return records_scan_lines(r, demand, out, docs, S, read, caller, doc_alloc, KEEP_BLOCK, lent_inout)
		}
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) { return record_frame_of(r, S, LAX, build.Scanner, a) }
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk { return record_walked(container_of(r, Records, "records"), S, LAX, lo, cut, alone, h, regs, a, ctx, build.scanner_hook) }
	rewalk :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result { return walk_again((^Walk(S, build.Scanner, LAX, build.SCANNER_CAPS))(h.walk), h.b.doc.src, lo, regs, build.scanner_hook) }
	return build.records_scan(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, rewalk, node_bound, frame, walk, doc_alloc, KEEP_BLOCK, lent_inout)
}

// Fast path for non-LAX `.Lines` whole-root `Builder` scan without memory budget, `max_bytes`, quarantine, or
// `stop_early`: keeps `stack`, `Walk`, and `Builder` alive across the line loop, writes nodes directly into the unused
// tail of `r.block.chunk`, and shares one immutable `Partial` block across the batch.
@(private = "file")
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
@(private = "file")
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
		jr := container_of(br, Records, "records")
		wc := (^Lines_Walk_Ctx)(user)
		jw := (^Walk(S, build.Scanner, false, build.SCANNER_CAPS))(&jr.walk)
		jw.hooks, jw.regs, jw.ctx = h, regs, &h.b.ctx
		jw.ind, jw.tolerated, jw.rested, jw.skip_len = INDENT_START, false, false, 0
		jw.depth = wc.base_depth
		when S == .Json5 {
			jw.refused = 0
		}
		h.walk = jw
		base := raw_data(jr.src)
		res: hook.Walk_Result
		if !alone {
			res = enter(base[lo:], base[min(u64(len(jr.src)), cut + RECORD_AHEAD):], indent_start(jw), jw, regs.a, regs.b, regs.c, GAP_START, build.scanner_hook)
		} else {
			res = enter(base[lo:], base[cut:], indent_start(jw), jw, regs.a, regs.b, regs.c, GAP_START, build.scanner_hook)
			res = walk_tail(jw, res, base[cut:], build.scanner_hook)
		}
		h.walk = nil
		if intrinsics.expect(jw.owned, false) {
			hook.levels_free(jw)
			jw.stack, jw.room, jw.depth, jw.owned = wc.stack, WALK_LEVELS, wc.base_depth, false
		}
		return {res = res, hi = cut, again = !alone && !line_read(jr.src, res, cut, false), tolerated = jw.tolerated, ok = true}
	}
	rewalk :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result { return walk_again((^Walk(S, build.Scanner, false, build.SCANNER_CAPS))(h.walk), h.b.doc.src, lo, regs, build.scanner_hook) }
	return build.records_scan_lines(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, &wctx, rewalk, node_bound, frame, walk, doc_alloc, KEEP_BLOCK, lent_inout)
}

// Frees the levels of the records `r` at a long path.
@(private)
records_release :: proc(r: ^tape.Records) {
	build.frame_free(&container_of(r, Records, "records").frame)
}

// Walks the record from `lo` to `cut` for hook `h`, first in the walk of the whole text, or with `alone` as a text of
// its bytes alone.
@(private)
record_walked :: #force_inline proc(r: ^Records, $S: Spec, $LAX: bool, lo, cut: u64, alone: bool, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (walked: build.Record_Walk) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	w := (^Walk(S, H, LAX, C))(&r.walk)
	if alone {
		walked.res, walked.hi, walked.ok = record_alone(r, w, lo, cut, h, regs, allocator, ctx, on), cut, true
	} else {
		walked.res, walked.hi, walked.again, walked.ok = record_first(r, w, lo, cut, h, regs, allocator, ctx, on)
	}
	if r.framing == .Seq && !r.seq_unframed && !walked.again && (u8(walked.res) == 0 || u8(walked.res) == hook.WALK_STOPPED) && seq_cut_number(r.src[lo:cut], S) {
		walked.res = hook.walk_result(cut, u8(tape.Fault_Kind.Bad_Number), u8(Detail.Cut_Number))
	}
	walked.tolerated = w.tolerated
	return
}

// Walks the record that `record_frame` framed from `lo` to `cut` for hook `h` from registers `regs`, and returns the
// walk's result, the record's end, and under `.Lines`/`.Seq` whether the record must be walked again alone, which the
// walk in the whole text reads as no walk of its span would. False once the records have ended, as under `.Elements`
// and `.Concatenated` a fault ends them, and in a text in pieces when the window ends inside the record.
@(private)
record_first :: #force_inline proc(r: ^Records, w: ^Walk($S, $H, $LAX, $C), lo, cut: u64, h: ^H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (res: hook.Walk_Result, hi: u64, alone, ok: bool) {
	base := raw_data(r.src)
	n := u64(len(r.src))
	if r.framing == .Lines || r.framing == .Seq {
		if r.framing == .Seq && r.seq_unframed {
			return hook.walk_result(lo, u8(tape.Fault_Kind.Bad_Char), u8(Detail.Unframed)), cut, false, true
		}
		res = record_walk(r, w, lo, base[min(n, cut + RECORD_AHEAD):], tape.read_depth(r.opts), h, regs, allocator, ctx, false, on)
		return res, cut, !line_read(r.src, res, cut, r.framing == .Seq), true
	}
	when LAX {
		left := w.steps[0]
	}
	depth := tape.read_depth(r.opts) if r.framing == .Concatenated else tape.read_depth(r.opts) - 1 - u64(len(r.path))
	res = record_walk(r, w, lo, base[n:], depth, h, regs, allocator, ctx, false, on)
	end := res
	if u8(res) == hook.WALK_STOPPED {
		// The hook refused the value, which leaves the walk short of its end, so a walk with no hook finds it.
		// The refusal is the record's error, as it is for a line.
		when LAX {
			w.steps[0] = left
		}
		plain := (^Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS))(w)
		none: hook.No_Hooks
		none_regs: hook.Regs
		end = record_walk(r, plain, lo, base[n:], depth, &none, &none_regs, allocator, ctx, false, hook.no_hook)
	}
	if r.framing == .Concatenated && u8(end) == 0 && !(window_more(r) && u64(end) >> 16 == n) {
		if concat_runs_on(r.src, lo, u64(end) >> 16, S) {
			end = hook.walk_result(u64(end) >> 16, u8(tape.Fault_Kind.Bad_Char), u8(Detail.Trailing))
		}
	}
	if u8(end) != 0 || window_more(r) && u64(end) >> 16 == n {
		when LAX {
			w.steps[0] = left
		}
		_ = walk_refused(r, end, S)
		return
	}
	hi = u64(end) >> 16
	r.pos, r.at = hi, .After
	return res, hi, false, true
}

// Walks the record from `lo` to `cut` as a text of those bytes alone, and returns the walk's result.
@(private, cold)
record_alone :: #force_no_inline proc(r: ^Records, w: ^Walk($S, $H, $LAX, $C), lo, cut: u64, h: ^H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	return record_walk(r, w, lo, raw_data(r.src)[cut:], tape.read_depth(r.opts), h, regs, allocator, ctx, true, on)
}

// Whether the walk in the whole text with result `res` read the record that ends at `cut` as a walk of its bytes alone
// reads them: its value ended, or the hook stopped the walk, within them, and only white space follows the value.
@(private)
line_read :: #force_inline proc "contextless" (src: []u8, res: hook.Walk_Result, cut: u64, allow_lf: bool) -> bool #no_bounds_check {
	hi := u64(res) >> 16
	if hi > cut {
		return false
	}
	switch u8(res) {
	case 0:
		for c in src[hi:cut] {
			if c != ' ' && c != '\t' && c != '\r' && (!allow_lf || c != '\n') {
				return false
			}
		}
		return true
	case hook.WALK_STOPPED:
		return true
	}
	return false
}

// Whether a `.Seq` record's span `text` is a top-level number with no white space after it, which RFC 7464 refuses as
// possibly truncated (`Detail.Cut_Number`). Under JSON5 this also covers hex literals, `Infinity`, and `NaN`.
@(private)
seq_cut_number :: #force_inline proc "contextless" (text: []u8, $S: Spec) -> bool {
	if len(text) == 0 {
		return false
	}
	when S == .Json5 {
		s := string(text)
		if s == "Infinity" || s == "+Infinity" || s == "-Infinity" || s == "NaN" || s == "+NaN" || s == "-NaN" {
			return true
		}
	}
	for c in text {
		switch c {
		case '0' ..= '9', '-', '+', '.', 'e', 'E':
		case 'a' ..= 'f', 'A' ..= 'F', 'x', 'X':
			when S != .Json5 {
				return false
			}
		case:
			return false
		}
	}
	return true
}

// Whether a scalar value under `.Concatenated` from `lo` to `hi` runs on into a byte that cannot follow a concatenated
// value (e.g. `1x`, `1,2`, `truefalse`), matching jq's concatenated JSON stream rules.
@(private)
concat_runs_on :: #force_inline proc "contextless" (src: []u8, lo, hi: u64, $S: Spec) -> bool #no_bounds_check {
	if hi >= u64(len(src)) {
		return false
	}
	switch src[lo] {
	case '[', '{', '"', '\'':
		return false
	}
	switch src[hi] {
	case ',', ':', ']', '}':
		return true
	case '/':
		return S == .Json
	case ' ', '\t', '\r', '\n', 0x1e, '[', '{', '"', '\'':
		return false
	}
	when S == .Json5 {
		if ws5_len(raw_data(src)[hi:], raw_data(src)[len(src):]) > 0 {
			return false
		}
	}
	return true
}

// Skips past a faulting `.Concatenated` record, resuming at the next LF after the fault (or at the fault's own line
// when the fault is its line's first non-whitespace byte).
@(private)
records_skip_proc :: proc(base_r: ^tape.Records) -> (bad: tape.Bad_Record, ok: bool) #no_bounds_check {
	r := container_of(base_r, Records, "records")
	if r.framing != .Concatenated {
		return
	}
	f, is_fault := r.err.(tape.Fault)
	if !is_fault || f.rules == &tape.RECORDS_RULES || f.kind == .Too_Wide {
		return
	}
	src := r.src
	n := u64(len(src))
	from := min(f.at, n)
	lo := min(r.pos, from)
	// Find the first non-ws byte of the record to check if `from` starts a fresh line.
	first := lo
	for first < n && kernel.is_ws(src[first]) {
		first += 1
	}
	next: u64
	ls := from
	for ls > first && (src[ls - 1] == ' ' || src[ls - 1] == '\t' || src[ls - 1] == '\r') {
		ls -= 1
	}
	if ls > first && src[ls - 1] == '\n' {
		next = ls
	} else if from < n {
		if i := kernel.index_byte(src[from:], '\n'); i >= 0 {
			next = from + u64(i) + 1
		}
	}
	if next == 0 {
		next = n
		if window_more(r) {
			r.skip_line = true
		}
	}
	for lo < next && kernel.is_ws(src[lo]) {
		lo += 1
	}
	hi := next
	for hi > lo && kernel.is_ws(src[hi - 1]) {
		hi -= 1
	}
	bad = {lo = lo, hi = hi, err = r.err, text = src[lo:hi]}
	r.err, r.pos, r.at = nil, next, .Open if next < n || window_more(r) else .Done
	return bad, true
}

// Walks the value at `lo` to `end` for hook `h` from registers `regs`, in the walk of `r` with its gap table, within
// `limit` levels. With `TAIL` what follows the value up to `end` is judged as a text's tail.
@(private)
record_walk :: #force_inline proc "contextless" (r: ^Records, w: ^Walk($S, $H, $LAX, $C), lo: u64, end: [^]u8, limit: u64, h: ^H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $TAIL: bool, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	stack: [WALK_LEVELS]u32 = ---
	when LAX {
		left := w.steps[0]
	}
	walk_start(w, r.src, raw_data(stack[:]), h, regs, allocator, ctx, limit, r.opts.tolerate, r.opts.budget.steps)
	when LAX {
		w.piece[0] = nil
		if r.framing == .Elements || r.framing == .Members {
			w.steps[0] = left
		}
	}
	w.depth = hook.held_depth(h, regs, min(w.limit, WALK_LEVELS))
	when .Walk in C {
		h.walk = w
	}
	res := enter(raw_data(r.src)[lo:], end, indent_start(w), w, regs.a, regs.b, regs.c, GAP_START, on)
	when TAIL {
		res = walk_tail(w, res, end, on)
	}
	when .Walk in C {
		h.walk = nil
	}
	when LAX {
		res = hook.steps_result(res, w.steps[0])
	}
	if w.owned {
		hook.levels_free(w)
	}
	// The records keep the walk past the call, and none of the caller's frame.
	walk_detach(w)
	return res
}
