package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Builds and validates a text on the threads of a `tape.Runner`, whichever value holds most of the text. The text is
// cut into chunks, and each chunk is read for its strings, comments and brackets from the two places its first byte is
// most often in: outside strings and comments, and inside a `"` string (`parallel_lex.odin`). Then, in text order, each
// chunk starts in the place the chunk before it ends in, which selects its reading. A chunk whose place is a rarer one
// is read from that place. A chunk's first comma outside strings and comments is a seam, where a walk starts inside the
// containers that the brackets before it leave open. The text between two seams is built by its own walk, and the parts
// are joined (`build.segments_join`) into the document that a single walk would build.
//
// A reading agrees with the single walk over any text that walk accepts. So when the single walk accepts the text up
// to a seam, the walk from that seam continues it exactly, and the first part in text order whose walk does not reach
// the next seam gives the error the single walk would give. A text whose readings cannot be joined, a text that nests
// past `SEAM_LEVELS` and a build that is refused memory are built on one thread, which gives the answer. A build under
// `Budget.memory` counts the blocks its parts take, which hold the facts and the scratch of a duplicate policy as the
// plan counted them, so it may build a text a build on one thread is refused.

// The container levels a part's walk holds in its frame, so a part's walk allocates nothing. A text that nests deeper
// is built on one thread.
@(private)
SEAM_LEVELS :: WALK_LEVELS - 1

// The most open brackets a reading of a stretch records. A stretch that leaves more open makes the plan fail.
@(private)
SEAM_OPENS :: 64

// `validate` on the threads of `opts.runner`.
@(private)
validate_on_threads :: #force_no_inline proc(src: []u8, spec: Spec, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	switch spec {
	case .Json:  return validate_parallel(src, .Json, opts, allocator)
	case .Jsonc: return validate_parallel(src, .Jsonc, opts, allocator)
	case .Json5: return validate_parallel(src, .Json5, opts, allocator)
	}
	return tape.Bad_Option{option = "spec"}
}

@(private = "file")
walk_part_segment :: #force_inline proc(src: []u8, p: ^build.Part, k, n_parts: int, $S: Spec, opts: Options, h: ^$H, regs: ^hook.Regs, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) {
	if k == 0 {
		p.close, p.err, p.tolerated = walk_text(src[:p.to], S, false, opts, h, regs, {}, ctx, on)
	} else {
		r, took := walk_seam(src[:p.to], p.from, p.opens, S, opts.tolerate, tape.read_depth(opts), h, regs, ctx, on)
		p.close, p.err, _ = hook.walk_error(r, &RULES)
		p.tolerated = took
	}
	if k < n_parts - 1 {
		build.part_cut_short(p)
	}
}

@(private = "file")
validate_parallel :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> tape.Error {
	if e := tape.options_refused(&FORMATS[S], opts); e != nil {
		return e
	}
	if !tape.validate_dups(&FORMATS[S], opts) {
		return tape.Bad_Option{"dups"}
	}
	if err, done := validate_parts(src, S, opts, caller); done {
		return err
	}
	one := opts
	one.runner = nil
	return validate_as(src, S, false, one, caller)
}

// Validates `src` in parts on the threads of `opts.runner`, returning `done` false to fall back to one thread.
@(private = "file")
validate_parts :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (err: tape.Error, done: bool) {
	m: hook.Read_Budget
	_, scratch := hook.read_budget(&m, opts, caller)
	parts, opens, planned := plan_parts(src, S, opts, scratch, false)
	defer delete(parts, scratch)
	defer delete(opens, scratch)
	if !planned || len(parts) < 2 {
		return nil, false
	}
	walk :: proc(src: []u8, parts: []build.Part, k: int, opts: Options, _: rawptr) {
		ctx := context
		h: hook.No_Hooks
		regs: hook.Regs
		walk_part_segment(src, &parts[k], k, len(parts), S, opts, &h, &regs, &ctx, hook.no_hook)
	}
	return build.parts_validate(src, parts, opts, nil, walk)
}

// Allocates, cuts, and parallel-lexes `want` chunks of `src[start:]`.
@(private)
lex_chunks :: proc(src: []u8, start, want: int, $S: Spec, runner: ^tape.Runner, allocator: runtime.Allocator, $COUNT: bool) -> (chunks: []Lex_Chunk, ok: bool) {
	if want < 2 {
		return nil, false
	}
	cerr: runtime.Allocator_Error
	chunks, cerr = make([]Lex_Chunk, want, allocator)
	if cerr != nil || raw_data(chunks) == nil {
		return nil, false
	}
	lex_cut(src, start, chunks, S)
	lex :: proc(arg: rawptr, idx: int) {
		j := (^Lex_Job)(arg)
		// Reverse order leaves chunk 0 (single-run `lex_run`) for last so workers finish evenly.
		k := len(j.chunks) - 1 - idx
		c := &j.chunks[k]
		if k > 0 && !j.chunks[k - 1].line {
			c.runs = lex_pair(j.src, c.lo, c.hi, S, COUNT)
		} else {
			c.runs[int(Lex.Out)] = lex_run(j.src, c.lo, c.hi, .Out, S, COUNT)
		}
	}
	lj := Lex_Job{src = src, chunks = chunks}
	tape.fan_each(runner, len(chunks), lex, &lj)
	return chunks, true
}

// Returns the backing `opens` slice solely for `parts[k].opens` so callers `defer delete(opens, scratch)`.
@(private = "file")
plan_parts :: proc(src: []u8, $S: Spec, opts: Options, allocator: runtime.Allocator, $COUNT: bool) -> (parts: []build.Part, opens: []tape.Kind, ok: bool) {
	start := spell.bom_length(src)
	n := len(src) - start
	base_chunks := tape.chunk_count(opts.runner, n)
	FACTOR :: 4 when COUNT else 2
	want := min(min(base_chunks, max(int) / FACTOR) * FACTOR, max(n / max(tape.PARALLEL_FROM / (FACTOR * 2), 1), base_chunks)) if base_chunks >= 2 else base_chunks
	chunks, cut_ok := lex_chunks(src, start, want, S, opts.runner, allocator, COUNT)
	if !cut_ok {
		return nil, nil, false
	}
	defer delete(chunks, allocator)
	return seam_plan(src, chunks, S, COUNT, tape.read_depth(opts), allocator)
}

// `build` on the threads of `opts.runner`.
@(private)
build_on_threads :: #force_no_inline proc(src: []u8, spec: Spec, opts: Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	switch spec {
	case .Json:  return build_parallel(src, .Json, opts, allocator)
	case .Jsonc: return build_parallel(src, .Jsonc, opts, allocator)
	case .Json5: return build_parallel(src, .Json5, opts, allocator)
	}
	return {}, tape.Bad_Option{option = "spec"}
}

@(private = "file")
build_parallel :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	if e := tape.options_refused(&FORMATS[S], opts); e != nil {
		return {}, e
	}
	if doc, err, built := build_parts(src, S, opts, caller); built {
		return doc, err
	}
	one := opts
	one.runner = nil
	return build_as(src, S, false, one, caller)
}

// Builds `src` in parts and returns its document and error, or `built` false for a text built on one thread.
@(private = "file")
build_parts :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (doc: tape.Document, err: tape.Error, built: bool) {
	m: hook.Read_Budget
	allocator, scratch := hook.read_budget(&m, opts, caller)
	parts, opens, planned := plan_parts(src, S, opts, scratch, true)
	defer delete(parts, scratch)
	defer delete(opens, scratch)
	if !planned || len(parts) < 2 {
		return {}, nil, false
	}
	walk :: proc(src: []u8, parts: []build.Part, k: int, s: ^build.Segment, opts: Options, data: rawptr) {
		ctx := context
		on :: build.builder_hook_facts when S != .Json else build.builder_hook
		walk_part_segment(src, &parts[k], k, len(parts), S, opts, &s.b, &s.regs, &ctx, on)
	}
	return build.parts_build(src, &FORMATS[S], &RULES, parts, opts, 1, allocator, caller, walk, nil, nil)
}

@(private)
chunk_reading :: #force_inline proc "contextless" (src: []u8, c: ^Lex_Chunk, state: Lex, $S: Spec, $COUNT: bool, rare: ^Lex_Run) -> ^Lex_Run {
	r := &c.runs[int(state)] if state <= .Double else rare
	if !r.read {
		r^ = lex_run(src, c.lo, c.hi, state, S, COUNT)
	}
	return r
}

// Plans the parts of the text from the chunks' readings, picked in text order. The containers open at each part's
// seam are kept in `opens`. `ok` is false when the readings cannot be joined or the text nests past `SEAM_LEVELS`, counting
// levels up to `limit`.
@(private = "file")
seam_plan :: proc(src: []u8, chunks: []Lex_Chunk, $S: Spec, $COUNT: bool, limit: u64, allocator: runtime.Allocator) -> (parts: []build.Part, opens: []tape.Kind, ok: bool) {
	list: [dynamic]build.Part
	list.allocator = allocator
	held: [dynamic]tape.Kind
	held.allocator = allocator
	open: [dynamic]u8
	open.allocator = allocator
	defer delete(open)
	defer if !ok {
		delete(list)
		delete(held)
	}
	apply :: proc(src: []u8, lo, hi: int, from: Lex, open: ^[dynamic]u8, p: ^Lex_Profile, limit: u64, part: ^build.Part) -> bool {
		levels := min(len(open) + p.peak, int(min(limit, u64(SEAM_LEVELS + 1))))
		if p.pops > len(open) || levels > SEAM_LEVELS || len(open) - p.pops + p.n > SEAM_LEVELS {
			return false
		}
		part.levels = max(part.levels, levels)
		part.comments += p.comments
		part.nodes += p.nodes
		if p.n > SEAM_OPENS {
			return lex_stretch_opens(src, lo, hi, from, S, open, p.pops, p.n)
		}
		resize(open, len(open) - p.pops)
		n_app, err := append(open, ..p.opens[:p.n])
		return err == nil && n_app == p.n
	}
	if n_app, err := append(&list, build.Part{nodes = 1}); err != nil || n_app == 0 {
		return
	}
	state := Lex.Out
	when COUNT {
		tail_open := false
	}
	for &c, k in chunks {
		rare: Lex_Run
		r := chunk_reading(src, &c, state, S, COUNT, &rare)
		pre_hi := r.seam if r.seam >= 0 else c.hi
		when S == .Json {
			if !r.fill_post && r.fill_to > r.fill_from && r.pre.n > 0 && r.pre.n <= SEAM_OPENS {
				lex_fill_opens_run(src, r.fill_from, r.fill_to, r.fill_in, r.fill_odd, &r.pre)
			}
		}
		if !apply(src, c.lo, pre_hi, state, &open, &r.pre, limit, &list[len(list) - 1]) {
			return
		}
		when COUNT {
			list[len(list) - 1].nodes -= int(r.lead_close && tail_open)
			tail_open = r.tail == .Open || r.tail == .Chunk && tail_open
		}
		if r.seam >= 0 {
			if k > 0 {
				if len(open) == 0 {
					return
				}
				list[len(list) - 1].to = r.seam
				part := build.Part{from = r.seam, opens_at = len(held), opens_n = len(open), levels = len(open)}
				if n_app, err := append(&list, part); err != nil || n_app == 0 {
					return
				}
				for ch in open {
					if n_app, err := append(&held, tape.Kind.Object if ch == '{' else .Array); err != nil || n_app == 0 {
						return
					}
				}
			}
			when S == .Json {
				if r.fill_post && r.fill_to > r.fill_from && r.post.n > 0 && r.post.n <= SEAM_OPENS {
					lex_fill_opens_run(src, r.fill_from, r.fill_to, r.fill_in, r.fill_odd, &r.post)
				}
			}
			if !apply(src, r.seam, c.hi, .Out, &open, &r.post, limit, &list[len(list) - 1]) {
				return
			}
		}
		state = r.end
	}
	list[len(list) - 1].to = len(src)
	// Shrunk to their lengths so that the caller's `delete` of the returned slices frees the whole blocks.
	shrink(&list)
	shrink(&held)
	build.parts_opens(list[:], held[:])
	return list[:], held[:], true
}

@(private)
init_open_stack :: #force_inline proc "contextless" (stack: []u32, opens: []tape.Kind) -> u64 #no_bounds_check {
	stack[0] = u32(']') | u32(GAP_OFF) << 8
	for i in 1 ..< len(opens) {
		stack[i] = u32(']') | u32(opens[i - 1] == .Object) << 5 | u32(GAP_OFF) << 8
	}
	return u64(len(opens)) << 1 | u64(opens[len(opens) - 1] == .Object)
}

// Walks `src` from `from`, one past a comma inside the containers of `opens`, outermost first.
@(private)
walk_from_opens :: #force_inline proc "contextless" (src: []u8, from: int, opens: []tape.Kind, $S: Spec, tolerate: tape.Tolerances, limit: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $AFTER: bool, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when !AFTER {
		#assert(.Walk not_in C)
	}
	stack: [WALK_LEVELS]u32 = ---
	w: Walk(S, H, false, C) = ---
	walk_init(&w, src, raw_data(stack[:]), h, regs, allocator, ctx, limit, tolerate, 0)
	w.gaps.misses = u64(from) / GAP_MISS_BYTES
	w.depth = min(w.limit, u64(hook.levels_held(h))) when .Levels in C else min(w.limit, WALK_LEVELS)
	end := raw_data(src)[len(src):]
	r: hook.Walk_Result
	if AFTER && len(opens) == 0 {
		r = walk_tail(&w, hook.walk_result(u64(from), 0), end, on)
	} else {
		d := init_open_stack(stack[:], opens)
		w.gap_lo = GAP_UNLEARNABLE
		when AFTER {
			r = enter_place(PLACE_AFTER, raw_data(src)[from:], end, d, &w, regs.a, regs.b, regs.c, on)
		} else {
			// An object seam uses the dormant tail slot so dynamic parent keys do not miss and trip `stop_gaps`, while child
			// objects share one row that turns live on repeat. An array seam gives each of its objects a row, as the root does.
			m := u64(GAP_START)
			if gaps_rows(m) && d & 1 != 0 {
				m += GAP_MEMBERS - 1
			}
			r = enter_member(raw_data(src)[from:], end, d, indent_start(&w), &w, regs.a, regs.b, regs.c, m, on)
		}
		r = walk_tail(&w, r, end, on)
	}
	if w.owned {
		hook.levels_free(&w)
	}
	return r, w.tolerated
}

// Returns the walk's result and whether it used a rule of `tolerate`. Hook `h`'s registers `regs` hold those
// containers, and `ctx` is the context for the hook's calls. `seam_plan` refuses nesting past `SEAM_LEVELS` and falls
// back to one thread, so a seam walk stays within the frame. A text cut at the end of `src` ends there as `Truncated`.
@(private)
walk_seam :: proc "contextless" (src: []u8, from: int, opens: []tape.Kind, $S: Spec, tolerate: tape.Tolerances, limit: u64, h: ^$H, regs: ^hook.Regs, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
	return walk_from_opens(src, from, opens, S, tolerate, limit, h, regs, {}, ctx, false, on)
}
