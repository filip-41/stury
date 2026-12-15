package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Parallel typed unmarshal for root or nested spine arrays in JSON, JSONC, and JSON5.
@(private)
unmarshal_parallel :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, $S: Spec, $REFUSE: bool, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> bool {
	H :: typed.Refusing_Reader when REFUSE else typed.Text_Reader
	on_prefix :: #force_inline proc "contextless" (h: ^typed.Probe_Reader(H), s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
		return typed.probe_hook(h, s, t, number_value)
	}
	on_inner :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
		when REFUSE { return typed.refusing_hook(h, s, t, number_value) } else { return typed.text_hook(h, s, t, number_value) }
	}
	walk_prefix :: proc(src: []u8, opts: Options, h: ^typed.Probe_Reader(H), regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) { return walk_text(src, S, false, opts, h, regs, a, ctx, on_prefix) }
	Split_Info :: struct {
		n_parts: int,
		opts:    Options,
	}
	split_list :: proc(src: []u8, found: typed.Parallel_List, opts: Options, parts: []typed.Parallel_Part, scratch: runtime.Allocator, data: rawptr) -> (n_parts, list_close: int, ok: bool) {
		n_parts, list_close, ok = split_json_list(src, int(found.open), S, opts, parts, scratch)
		if ok { (^Split_Info)(data).n_parts = n_parts }
		return
	}
	walk_part :: proc(k: int, p: typed.Parallel_Part, found: typed.Parallel_List, h: ^H, regs: ^hook.Regs, data: rawptr) -> typed.Part_Result {
		info := (^Split_Info)(data)
		limit := tape.read_depth(info.opts)
		if u64(found.depth) > limit {
			return {astray = true}
		}
		opens := [1]tape.Kind{.Array}
		r, _ := walk_seam(h.base[:p.to], p.from, opens[:], S, info.opts.tolerate, limit - u64(found.depth - 1), h, regs, &h.ctx, on_inner)
		_, err, _ := hook.walk_error(r, &RULES)
		if k < info.n_parts - 1 {
			if f, is_fault := err.(tape.Fault); is_fault && f.kind == .Truncated && f.at == u64(p.to) {
				err = nil
			} else if err == nil {
				return {astray = true}
			}
		} else if err == nil && (u64(r) >> 16 != u64(p.to) || h.sp != 1) {
			return {astray = true}
		}
		return {err = err}
	}
	walk_suffix :: proc(src: []u8, list_close: int, opens: []tape.Kind, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, data: rawptr) -> (u64, tape.Error, bool) { return walk_json_suffix(src, list_close + 1, opens, S, opts, h, regs, a, ctx, on_inner) }
	info := Split_Info{opts = opts}
	return typed.read_parallel_spine(src, target, T, &FORMATS[S], &RULES, TAG, opts, read, allocator, SEAM_LEVELS, H, walk_prefix, split_list, walk_part, walk_suffix, &info)
}

// Walks the suffix of `src` starting at `from` (1 byte past the closing `]` of the parallel list), inside the still-open
// parent containers `opens`, through `walk_tail`.
@(private = "file")
walk_json_suffix :: proc "contextless" (src: []u8, from: int, opens: []tape.Kind, $S: Spec, opts: Options, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (u64, tape.Error, bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	stack: [WALK_LEVELS]u32 = ---
	w: Walk(S, H, false, C) = ---
	walk_init(&w, src, raw_data(stack[:]), h, regs, allocator, ctx, tape.read_depth(opts), opts.tolerate, 0)
	w.gaps.misses = u64(from) / GAP_MISS_BYTES
	w.depth = min(w.limit, u64(hook.levels_held(h))) when .Levels in C else min(w.limit, WALK_LEVELS)
	end := raw_data(src)[len(src):]
	r: hook.Walk_Result
	if len(opens) == 0 {
		r = walk_tail(&w, hook.walk_result(u64(from), 0), end, on)
	} else {
		d := init_open_stack(stack[:], opens)
		w.gap_lo = GAP_UNLEARNABLE
		r = enter_place(PLACE_AFTER, raw_data(src)[from:], end, d, &w, regs.a, regs.b, regs.c, on)
		r = walk_tail(&w, r, end, on)
	}
	if w.owned {
		hook.levels_free(&w)
	}
	at, err, _ := hook.walk_error(r, &RULES)
	return at, err, w.tolerated
}

// Splits the JSON array whose `[` was at `open - 1` into `n_parts` element-aligned chunks and locates its matching `]`
// (`list_close`). Uses the parallel lex pass to chain string/comment states and bracket depth across chunks, then finds
// each chunk's first depth-0 comma in parallel.
@(private = "file")
split_json_list :: proc(src: []u8, open: int, $S: Spec, opts: Options, parts: []typed.Parallel_Part, scratch: runtime.Allocator) -> (n_parts, list_close: int, ok: bool) {
	want := min(tape.chunk_count(opts.runner, len(src) - open), len(parts), typed.MAX_PARALLEL_PARTS)
	chunks, cut_ok := lex_chunks(src, open, want, S, opts.runner, scratch, false)
	if !cut_ok {
		return 0, 0, false
	}
	defer delete(chunks, scratch)
	// Chain lex state and relative bracket depth (0 = inside target array) in text order until the array closes.
	Chunk_Seam :: struct #align(tape.CACHE_LINE) {
		start_state: Lex,
		start_depth: int,
		find_close:  bool,
		seam:        int,
		close:       int,
	}
	seams: [typed.MAX_PARALLEL_PARTS]Chunk_Seam
	state := Lex.Out
	rel_depth := 0
	last_chunk := -1
	for &c, k in chunks {
		seams[k] = {start_state = state, start_depth = rel_depth, seam = -1, close = -1}
		rare: Lex_Run
		r := chunk_reading(src, &c, state, S, false, &rare)
		if r.pre.pops > rel_depth || r.seam >= 0 && r.post.pops > rel_depth - r.pre.pops + r.pre.n {
			seams[k].find_close, last_chunk = true, k
			break
		}
		rel_depth = rel_depth - r.pre.pops + r.pre.n
		if r.seam >= 0 {
			rel_depth = rel_depth - r.post.pops + r.post.n
		}
		state = r.end
	}
	if last_chunk < 0 {
		return 0, 0, false
	}
	Seam_Job :: struct {
		src:    []u8,
		chunks: []Lex_Chunk,
		seams:  []Chunk_Seam,
	}
	find_task :: proc(arg: rawptr, k: int) {
		j := (^Seam_Job)(arg)
		c := &j.chunks[k]
		s := &j.seams[k]
		if k == 0 && !s.find_close {
			return
		}
		s.seam, s.close = scan_depth0_seam(j.src, c.lo, c.hi, s.start_state, s.start_depth, k > 0, s.find_close, S)
	}
	sj := Seam_Job{src = src, chunks = chunks[:last_chunk + 1], seams = seams[:last_chunk + 1]}
	tape.fan_each(opts.runner, last_chunk + 1, find_task, &sj)
	list_close = seams[last_chunk].close
	if list_close < open || src[list_close] != ']' {
		return 0, 0, false
	}
	cur := open
	for k in 1 ..= last_chunk {
		at := seams[k].seam
		if at > cur && at <= list_close {
			parts[n_parts] = {from = cur, to = at}
			n_parts += 1
			cur = at
		}
	}
	parts[n_parts] = {from = cur, to = list_close + 1}
	n_parts += 1
	return n_parts, list_close, n_parts >= 2
}

// Scans `src[lo:hi]` from `(from_state, from_depth)` for the first depth-0 comma (when `want_seam`) and/or the
// matching closing bracket where depth drops from 0 to -1 (when `want_close`).
@(private = "file")
scan_depth0_seam :: proc "contextless" (src: []u8, lo, hi: int, from_state: Lex, from_depth: int, want_seam, want_close: bool, $S: Spec) -> (seam, close: int) {
	when ODIN_ARCH == .amd64 {
		if kernel.tier() == .V3 {
			return scan_depth0_seam_v3(src, lo, hi, from_state, from_depth, want_seam, want_close, S)
		}
		return scan_depth0_seam_v2(src, lo, hi, from_state, from_depth, want_seam, want_close, S)
	} else {
		return scan_depth0_seam_base(src, lo, hi, from_state, from_depth, want_seam, want_close, S)
	}
}

when ODIN_ARCH == .amd64 {
	@(private = "file", enable_target_feature = kernel.FEATURES[.V2])
	scan_depth0_seam_v2 :: #force_no_inline proc "contextless" (src: []u8, lo, hi: int, from_state: Lex, from_depth: int, want_seam, want_close: bool, $S: Spec) -> (int, int) {
		return scan_depth0_seam_impl(.V2, src, lo, hi, from_state, from_depth, want_seam, want_close, S)
	}
	@(private = "file", enable_target_feature = kernel.FEATURES[.V3])
	scan_depth0_seam_v3 :: #force_no_inline proc "contextless" (src: []u8, lo, hi: int, from_state: Lex, from_depth: int, want_seam, want_close: bool, $S: Spec) -> (int, int) {
		return scan_depth0_seam_impl(.V3, src, lo, hi, from_state, from_depth, want_seam, want_close, S)
	}
} else {
	@(private = "file", enable_target_feature = STATE_FEATURES)
	scan_depth0_seam_base :: #force_no_inline proc "contextless" (src: []u8, lo, hi: int, from_state: Lex, from_depth: int, want_seam, want_close: bool, $S: Spec) -> (int, int) {
		return scan_depth0_seam_impl(STATE_TIER, src, lo, hi, from_state, from_depth, want_seam, want_close, S)
	}
}

@(private = "file")
scan_depth0_seam_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, lo, hi: int, from_state: Lex, from_depth: int, want_seam, want_close: bool, $S: Spec) -> (seam, close: int) #no_bounds_check {
	seam, close = -1, -1
	run := Lex_Run{seam = -1, end = from_state, read = true, at = lo, comment_end = -1, comment_from = lo}
	odd: u64
	depth := from_depth
	for base := lo; base < hi; base += 64 {
		m, outside, comments, _ := lex_step_block(T, &run, src, hi, base, &odd, S, false)
		opens, closes := m[0] & outside, m[1] & outside
		commas := m[2] & outside if want_seam && seam < 0 else 0
		for bits := opens | closes | commas; bits != 0; bits &= bits - 1 {
			k := base + int(intrinsics.count_trailing_zeros(bits))
			bit := bits & -bits
			if opens & bit != 0 {
				depth += 1
			} else if closes & bit != 0 {
				depth -= 1
				if depth < 0 {
					close = k
					return
				}
			} else if depth == 0 && seam < 0 && seam_at(src, lo, base, k, &run, comments, S) {
				seam = k + 1
				if !want_close {
					return
				}
			}
		}
		run.comment_bytes = comments
	}
	return
}
