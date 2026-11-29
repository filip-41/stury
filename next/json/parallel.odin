package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/typed"

// Builds a text on the threads of a `tape.Runner`, whichever value holds most of the text. The text is cut into
// chunks, and each chunk is read for its strings, comments and brackets from the two places its first byte is most
// often in: outside strings and comments, and inside a `"` string. Then, in text order, each chunk starts in the place
// the chunk before it ends in, which selects its reading. A chunk whose place is a rarer one is read from that place.
// A chunk's first comma outside strings and comments is a seam, where a walk starts inside the containers that the
// brackets before it leave open. The text between two seams is built by its own walk, and the parts are joined
// (`build.segments_join`) into the document that a single walk would build.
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

// The places a byte of the text can lie in during a reading.
@(private)
Lex :: enum u8 {
	Out, // outside strings and comments
	Double, // in a `"` string
	Single, // in a JSON5 `'` string
	Line, // in a `//` comment
	Block, // in a `/* */` comment
}

// The effect of a stretch of a text on the containers open at its start: `pops` of them close, then the `n` brackets in
// `opens` stay open, innermost last. `peak` is the most levels open above its start at once, `comments` the comments
// that start in it, and `nodes` the nodes that follow its open brackets, commas and colons, or more where the reading
// cannot tell that a close bracket follows one of them.
@(private)
Lex_Profile :: struct {
	pops, n, peak, comments, nodes: int,
	opens:                          [SEAM_OPENS]u8,
}

// A chunk read from a place. Holds the place at its end, its seam (one past its first comma outside strings and
// comments that no comment touches, -1 for none), and the profiles of its bytes before the seam and from it. While the
// chunk is read, `end` is the place reached, `at` the first byte not yet read, `comment_end` one past the last
// comment's last byte, `comment_from` the first byte of the comment it is in, and `comment_bytes` the comments' bytes
// in the block read last.
@(private)
Lex_Run :: struct {
	pre, post:       Lex_Profile,
	seam:            int,
	at, comment_end: int,
	comment_from:    int,
	comment_bytes:   u64,
	end:             Lex,
	read:            bool,
	// Set when a close bracket comes before any byte of the chunk other than white space and comments. Such a
	// bracket follows no node when the chunks before it end in an open bracket or a comma. `tail` is what this chunk
	// ends in.
	lead_close:      bool,
	tail:            Lex_Before,
}

// A chunk and its readings from outside strings and comments and from inside a `"` string, and whether the chunk
// after it starts past a line end.
@(private)
Lex_Chunk :: struct {
	lo, hi: int,
	runs:   [2]Lex_Run, // by `Lex`
	line:   bool,
}

// The number of bytes past a cut in which a spec with comments looks for a line end, to cut after it instead.
@(private)
CUT_LINE :: 4096

@(private)
Lex_Job :: struct {
	src:    []u8,
	chunks: []Lex_Chunk,
}

// `validate` on the threads of `opts.runner`.
@(private)
validate_on_threads :: #force_no_inline proc(src: []u8, spec: Spec, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	switch spec {
	case .Json:  return validate_parallel(src, .Json, opts, allocator)
	case .Jsonc: return validate_parallel(src, .Jsonc, opts, allocator)
	case .Json5: return validate_parallel(src, .Json5, opts, allocator)
	}
	panic("json: spec out of range")
}

@(private)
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

@(private)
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
@(private)
validate_parts :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (err: tape.Error, done: bool) {
	m: hook.Read_Budget
	allocator := hook.read_budget(&m, opts, caller)
	parts, opens, planned := plan_parts(src, S, opts, allocator, false)
	defer delete(parts, allocator)
	defer delete(opens, allocator)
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

// Plans the seam-delimited parts of `src` for parallel `build` or `validate`.
@(private)
plan_parts :: proc(src: []u8, $S: Spec, opts: Options, allocator: runtime.Allocator, $COUNT: bool) -> (parts: []build.Part, opens: []tape.Kind, ok: bool) {
	start := spell.bom_length(src)
	n := len(src) - start
	base_chunks := tape.chunk_count(opts.runner, n)
	want := min(min(base_chunks, max(int) / 4) * 4, max(n / max(tape.PARALLEL_FROM / 8, 1), base_chunks)) if base_chunks >= 2 else base_chunks
	chunks, cut_ok := lex_chunks(src, start, want, S, opts.runner, allocator, COUNT)
	if !cut_ok {
		return nil, nil, false
	}
	defer delete(chunks, allocator)
	return seam_plan(src, chunks, S, tape.read_depth(opts), allocator)
}

// `build` on the threads of `opts.runner`.
@(private)
build_on_threads :: #force_no_inline proc(src: []u8, spec: Spec, opts: Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	switch spec {
	case .Json:  return build_parallel(src, .Json, opts, allocator)
	case .Jsonc: return build_parallel(src, .Jsonc, opts, allocator)
	case .Json5: return build_parallel(src, .Json5, opts, allocator)
	}
	panic("json: spec out of range")
}

@(private)
build_parallel :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	if doc, err, built := build_parts(src, S, opts, caller); built {
		return doc, err
	}
	one := opts
	one.runner = nil
	if one.budget.steps != 0 {
		return build_as(src, S, true, one, caller)
	}
	return build_as(src, S, false, one, caller)
}

// Builds `src` in parts and returns its document and error, or `built` false for a text built on one thread.
@(private)
build_parts :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (doc: tape.Document, err: tape.Error, built: bool) {
	m: hook.Read_Budget
	allocator := hook.read_budget(&m, opts, caller)
	parts, opens, planned := plan_parts(src, S, opts, allocator, true)
	defer delete(parts, allocator)
	defer delete(opens, allocator)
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

// Cuts `src` from `start` into `len(chunks)` chunks of about equal size. A chunk never starts at a byte that follows a
// backslash, `/` or `*`, so no escape or comment marker is split, or at a UTF-8 continuation byte. In a spec with
// comments a chunk starts after a line end when one lies within `CUT_LINE` bytes of the cut, because in a text the
// walk accepts that position is outside strings and line comments.
@(private)
lex_cut :: proc "contextless" (src: []u8, start: int, chunks: []Lex_Chunk, $S: Spec) {
	lo := start
	for &c, k in chunks {
		hi := len(src) if k == len(chunks) - 1 else max(lo, start + (len(src) - start) * (k + 1) / len(chunks))
		when S != .Json {
			for i in hi ..< min(hi + CUT_LINE, len(src)) {
				if src[i] == '\n' {
					hi, c.line = i + 1, true
					break
				}
			}
		}
		for !c.line && hi < len(src) && hi > lo && (src[hi - 1] == '\\' || src[hi - 1] == '/' || src[hi - 1] == '*' || src[hi] & 0xC0 == 0x80) {
			hi += 1
		}
		c.lo, c.hi = lo, hi
		lo = hi
	}
}

// The reading of `src[lo:hi]` from place `from`.
@(private)
lex_run :: proc "contextless" (src: []u8, lo, hi: int, from: Lex, $S: Spec, $COUNT: bool) -> (run: Lex_Run) {
	run = {seam = -1, end = from, read = true, at = lo, comment_end = -1, comment_from = lo}
	lex_on(&run, src, lo, hi, lo, 0, S, COUNT)
	return
}

// Running bracket summary for one strict-JSON reading in `lex_pair`: net `depth` (`n - pops`), minimum `low` (`-pops`),
// upper bound `peak`, and the latest offset `tail_base` (with string/escape carry `tail_in`/`tail_odd`) at or before the
// last minimum, so `lex_fill_opens` reconstructs the surviving `opens` from `[tail_base:last_br_hi]` alone.
@(private = "file")
Lex_Fast :: struct {
	depth, low, peak: int,
	nodes:            int,
	tail_base:        int,
	tail_mark:        int,
	tail_in:          u64,
	tail_odd:         u64,
	last_br_hi:       int,
}

@(private = "file")
lex_fast_brackets :: #force_inline proc "contextless" (f: ^Lex_Fast, opens, closes: u64, base, hi: int, prev_in, next_in, prev_odd, next_odd: u64) {
	n_open := int(intrinsics.count_ones(opens))
	n_close := int(intrinsics.count_ones(closes))
	if cand := f.depth + n_open; cand > f.peak {
		if intrinsics.expect(cand > SEAM_LEVELS, false) {
			d := f.depth
			for bits := opens | closes; bits != 0; bits &= bits - 1 {
				d += 1 if opens & (bits & -bits) != 0 else -1
				f.peak = max(f.peak, d)
			}
		} else {
			f.peak = cand
		}
	}
	if intrinsics.expect(f.depth - n_close < f.low || (base >= f.tail_mark && f.depth - n_close <= f.low), false) {
		bmin := f.depth
		for c := closes; c != 0; c &= c - 1 {
			through := ((c & -c) << 1) - 1
			bmin = min(bmin, f.depth + int(intrinsics.count_ones(opens & through)) - int(intrinsics.count_ones(closes & through)))
		}
		if bmin <= f.low {
			f.low = bmin
			f.tail_base = base
			f.tail_mark = max(f.tail_mark, base + 4096)
			f.tail_in = prev_in
			f.tail_odd = prev_odd
		}
	}
	f.depth += n_open - n_close
	if intrinsics.expect(f.depth == f.low && (opens | closes) != 0, false) {
		f.tail_base = min(base + 64, hi)
		f.tail_in = next_in
		f.tail_odd = next_odd
	}
	if opens | closes != 0 {
		f.last_br_hi = min(base + 64, hi)
	}
}

// Populates `p.opens[:min(p.n, SEAM_OPENS)]` by scanning `[from:to]` from `(in_carry, odd)`.
// Invariant: `from` lies at or before the last position in the stretch where depth reached its minimum `low`.
@(private = "file", enable_target_feature = STATE_FEATURES)
lex_fill_opens :: proc "contextless" (src: []u8, from, to: int, in_carry, odd: u64, p: ^Lex_Profile) #no_bounds_check {
	text := src[:to]
	in_c, od := in_carry, odd
	n := 0
	for base := from; base < to; base += 64 {
		b := kernel.load_block(text, base)
		qb := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\')})
		q := qb[0] &~ kernel.escaped(qb[1], &od)
		inside := kernel.prefix_xor(STATE_TIER, q) ~ in_c
		in_c = u64(i64(inside) >> 63)
		out := ~inside
		m := kernel.pack_n([2]kernel.Block{kernel.either(kernel.eq(b, '['), kernel.eq(b, '{')), kernel.either(kernel.eq(b, ']'), kernel.eq(b, '}'))})
		opens, closes := m[0] & out, m[1] & out
		for bits := opens | closes; bits != 0; bits &= bits - 1 {
			bit := bits & -bits
			if opens & bit != 0 {
				if n < SEAM_OPENS {
					p.opens[n] = src[base + int(intrinsics.count_trailing_zeros(bits))]
				}
				n += 1
			} else if n > 0 {
				n -= 1
			}
		}
	}
}

@(private = "file")
lex_fast_flush :: #force_inline proc "contextless" (src: []u8, f: ^Lex_Fast, p: ^Lex_Profile, $MAX_OPENS: int) {
	p.pops = -f.low
	p.n = f.depth - f.low
	p.peak = f.peak
	p.nodes = f.nodes
	if p.n > 0 && p.n <= MAX_OPENS && f.last_br_hi > f.tail_base {
		lex_fill_opens(src, f.tail_base, f.last_br_hi, f.tail_in, f.tail_odd, p)
	}
}

// The readings of `src[lo:hi]` from outside strings and comments and from inside a `"` string, made in a single pass
// while their blocks hold no comment marker or JSON5 `'`. Both readings find the same quotes, and each reads the
// brackets and commas outside its own strings, which are the other reading's strings.
@(private, enable_target_feature = STATE_FEATURES)
lex_pair :: proc "contextless" (src: []u8, lo, hi: int, $S: Spec, $COUNT: bool) -> (runs: [2]Lex_Run) #no_bounds_check {
	runs[0] = {seam = -1, end = .Out, read = true, comment_end = -1}
	runs[1] = {seam = -1, end = .Double, read = true, comment_end = -1}
	text := src[:hi]
	odd, in_carry: u64
	base := lo
	when S == .Json {
		when COUNT {
			if first := kernel.skip_ws(raw_data(src)[lo:], raw_data(src)[hi:]); first < raw_data(src)[hi:] && (first[0] == ']' || first[0] == '}') {
				runs[0].lead_close = true
			}
		}
		mark := max(lo, hi - 16384)
		fast := [2]Lex_Fast{
			{tail_base = lo, tail_mark = mark, tail_in = 0},
			{tail_base = lo, tail_mark = mark, tail_in = max(u64)},
		}
		when COUNT {
			prev_oc_bit: u64
		}
		for ; base < hi; base += 64 {
			b := kernel.load_block(text, base)
			prev_odd, prev_in := odd, in_carry
			qb := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\')})
			q := qb[0] &~ kernel.escaped(qb[1], &odd)
			inside := kernel.prefix_xor(STATE_TIER, q) ~ in_carry
			in_carry = u64(i64(inside) >> 63)
			m := lex_brackets(b, COUNT)
			when COUNT {
				oc := m[0] | m[2]
				prev_oc := (oc << 1) | prev_oc_bit
				prev_oc_bit = oc >> 63
			}
			if (m[0] | m[1] | m[2] | m[3]) == 0 {
				continue
			}
			need0 := runs[0].seam < 0 && (m[2] &~ inside) != 0
			need1 := runs[1].seam < 0 && (m[2] & inside) != 0
			if intrinsics.expect(need0 || need1, false) {
				#unroll for idx in 0 ..< 2 {
					out := ~inside if idx == 0 else inside
					need := need0 if idx == 0 else need1
					if need {
						// A close bracket before the seam comma can drop `pre.n` by up to 64 into `SEAM_OPENS`.
						lex_fast_flush(src, &fast[idx], &runs[idx].pre, SEAM_OPENS + 64)
						lex_block(&runs[idx], src, lo, base, m, out, 0, 0, .Json, COUNT)
						p := &runs[idx].post
						fast[idx] = {
							depth      = p.n - p.pops,
							low        = -p.pops,
							peak       = p.peak,
							nodes      = p.nodes,
							tail_base  = runs[idx].seam,
							tail_mark  = max(runs[idx].seam, hi - 16384),
							last_br_hi = min(base + 64, hi),
						}
					} else {
						when COUNT {
							fast[idx].nodes += int(intrinsics.count_ones((m[0] | m[2] | m[3]) & out))
							if empty := prev_oc & m[1] & out; empty != 0 {
								fast[idx].nodes -= int(intrinsics.count_ones(empty))
							}
						}
						lex_fast_brackets(&fast[idx], m[0] & out, m[1] & out, base, hi, prev_in if idx == 0 else ~prev_in, in_carry if idx == 0 else ~in_carry, prev_odd, odd)
					}
				}
				continue
			}
			when COUNT {
				intro := m[0] | m[2] | m[3]
				fast[0].nodes += int(intrinsics.count_ones(intro &~ inside))
				fast[1].nodes += int(intrinsics.count_ones(intro & inside))
				if empty := prev_oc & m[1]; intrinsics.expect(empty != 0, false) {
					fast[0].nodes -= int(intrinsics.count_ones(empty &~ inside))
					fast[1].nodes -= int(intrinsics.count_ones(empty & inside))
				}
			}
			if br := m[0] | m[1]; br != 0 {
				if br &~ inside != 0 {
					lex_fast_brackets(&fast[0], m[0] &~ inside, m[1] &~ inside, base, hi, prev_in, in_carry, prev_odd, odd)
				}
				if br & inside != 0 {
					lex_fast_brackets(&fast[1], m[0] & inside, m[1] & inside, base, hi, ~prev_in, ~in_carry, prev_odd, odd)
				}
			}
		}
		runs[0].end = .Double if in_carry != 0 else .Out
		runs[1].end = .Out if in_carry != 0 else .Double
		#unroll for idx in 0 ..< 2 {
			lex_fast_flush(src, &fast[idx], &runs[idx].post if runs[idx].seam >= 0 else &runs[idx].pre, SEAM_OPENS)
		}
	} else {
		for ; base < hi; base += 64 {
			b := kernel.load_block(text, base)
			if lex_marks(b, S) != 0 {
				break
			}
			qb := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\')})
			q := qb[0] &~ kernel.escaped(qb[1], &odd)
			inside := kernel.prefix_xor(STATE_TIER, q) ~ in_carry
			in_carry = u64(i64(inside) >> 63)
			m := lex_brackets(b, COUNT)
			lex_block(&runs[0], src, lo, base, m, ~inside, 0, 0, S, COUNT)
			lex_block(&runs[1], src, lo, base, m, inside, 0, 0, S, COUNT)
		}
		runs[0].end = .Double if in_carry != 0 else .Out
		runs[1].end = .Out if in_carry != 0 else .Double
	}
	for &r in runs {
		r.at = base
		lex_on(&r, src, lo, hi, base, odd, S, COUNT)
	}
	return
}

// The comment markers, and in JSON5 the `'`, of block `b`.
@(private)
lex_marks :: #force_inline proc "contextless" (b: kernel.Block, $S: Spec) -> u64 {
	when S == .Json5 {
		return kernel.pack(kernel.either(kernel.eq(b, '/'), kernel.eq(b, '\'')))
	} else when S == .Jsonc {
		return kernel.pack(kernel.eq(b, '/'))
	} else {
		return 0
	}
}

// The open brackets, close brackets, commas and (when `COUNT`) colons of block `b`.
@(private)
lex_brackets :: #force_inline proc "contextless" (b: kernel.Block, $COUNT: bool) -> [4]u64 {
	when COUNT {
		return kernel.pack_n([4]kernel.Block{kernel.either(kernel.eq(b, '['), kernel.eq(b, '{')), kernel.either(kernel.eq(b, ']'), kernel.eq(b, '}')), kernel.eq(b, ','), kernel.eq(b, ':')})
	} else {
		m := kernel.pack_n([3]kernel.Block{kernel.either(kernel.eq(b, '['), kernel.eq(b, '{')), kernel.either(kernel.eq(b, ']'), kernel.eq(b, '}')), kernel.eq(b, ',')})
		return {m[0], m[1], m[2], 0}
	}
}

// Reads the brackets, commas and colons `m` of the block at `base` that lie in `outside`, outside the strings and
// comments of `run`, of which `comments` holds the comments' bytes and `starts` their first bytes. Each node but the
// root follows an open bracket, a comma or a colon, and each of those is followed by a node unless a close bracket
// comes next. The seam's comma counts in the profile after it, whose part holds that node.
@(private)
lex_block :: #force_inline proc "contextless" (run: ^Lex_Run, src: []u8, lo, base: int, m: [4]u64, outside, comments, starts: u64, $S: Spec, $COUNT: bool) #no_bounds_check {
	opens, closes := m[0] & outside, m[1] & outside
	has_seam := run.seam >= 0
	commas := u64(0) if has_seam else m[2] & outside
	after := max(u64) if has_seam else 0
	if bits := opens | closes | commas; bits != 0 {
		p := &run.post if has_seam else &run.pre
		n, pops, peak := p.n, p.pops, p.peak
		for ; bits != 0; bits &= bits - 1 {
			k := base + int(intrinsics.count_trailing_zeros(bits))
			bit := bits & -bits
			switch {
			case opens & bit != 0:
				if n < SEAM_OPENS {
					p.opens[n] = src[k]
				}
				n += 1
				peak = max(peak, n - pops)
			case closes & bit != 0:
				if n > 0 {
					n -= 1
				} else {
					pops += 1
				}
				when COUNT {
					when S == .Json {
						if intrinsics.expect(k > lo, true) {
							c := src[k - 1]
							if intrinsics.expect(c > ' ', true) {
								if (c & ~u8(0x20)) == '[' || c == ',' {
									p.nodes -= 1
								}
								break
							}
						}
					}
					switch lex_follows_open(src, lo, base, k, run, comments, S) {
					case .Open:
						p.nodes -= 1
					case .Chunk:
						run.lead_close = true
					case .Unknown, .Other:
					}
				}
			case !has_seam && seam_at(src, lo, base, k, run, comments, S):
				p.n, p.pops, p.peak = n, pops, peak
				run.seam = k + 1
				has_seam = true
				after = -bit
				p = &run.post
				n, pops, peak = p.n, p.pops, p.peak
			}
		}
		p.n, p.pops, p.peak = n, pops, peak
	}
	when COUNT {
		if intro := (m[0] | m[2] | m[3]) & outside; intro != 0 {
			if intrinsics.expect(after == max(u64), true) {
				run.post.nodes += int(intrinsics.count_ones(intro))
			} else {
				run.pre.nodes += int(intrinsics.count_ones(intro &~ after))
				run.post.nodes += int(intrinsics.count_ones(intro & after))
			}
		}
		when S != .Json {
			if starts != 0 {
				run.pre.comments += int(intrinsics.count_ones(starts &~ after))
				run.post.comments += int(intrinsics.count_ones(starts & after))
			}
		}
	}
}

// Advances `run` across the 64-byte block at `base` of `src[:hi]` and returns its bracket masks, outside mask,
// comment bytes, and comment starts.
@(private)
lex_step_block :: #force_inline proc "contextless" (run: ^Lex_Run, src: []u8, hi, base: int, odd: ^u64, $S: Spec, $COUNT: bool) -> (m: [4]u64, outside, comments, starts: u64) #no_bounds_check {
	b := kernel.load_block(src[:hi], base)
	qb := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\')})
	escaped := kernel.escaped(qb[1], odd) if intrinsics.expect(qb[1] != 0 || odd^ != 0, false) else 0
	q := qb[0] &~ escaped
	m = lex_brackets(b, COUNT)
	if run.end <= .Double && run.at <= base {
		inside := kernel.prefix_xor(STATE_TIER, q) ~ (max(u64) if run.end == .Double else 0)
		if lex_marks(b, S) &~ inside == 0 {
			run.end = .Double if inside >> 63 != 0 else .Out
			return m, ~inside, 0, 0
		}
	}
	strings: u64
	strings, comments, starts = lex_comments(run, src, hi, base, b, q, escaped, S)
	return m, ~(strings | comments), comments, starts
}

// Reads on from the block at `base` to `hi`, in the place `run.end`, from byte `run.at`, with `odd` set when the byte
// before `base` escapes the one at it. A block that starts outside comments and holds no comment marker or JSON5 `'`
// outside its `"` strings is read whole from its masks. Any other block's strings and comments are read from its
// quotes, comment markers and line ends only, and its brackets then from masks too.
@(private, enable_target_feature = STATE_FEATURES)
lex_on :: proc "contextless" (run: ^Lex_Run, src: []u8, lo, hi, base: int, odd: u64, $S: Spec, $COUNT: bool) #no_bounds_check {
	odd := odd
	base := base
	for ; base < hi; base += 64 {
		m, outside, comments, starts := lex_step_block(run, src, hi, base, &odd, S, COUNT)
		lex_block(run, src, lo, base, m, outside, comments, starts, S, COUNT)
		when S != .Json {
			run.comment_bytes = comments
		}
	}
	switch run.end {
	case .Out:
		run.tail = lex_follows_open(src, lo, base, hi, run, 0, S)
	case .Line, .Block:
		run.tail = lex_follows_open(src, lo, base, run.comment_from, run, 0, S)
	case .Double, .Single:
		run.tail = .Other
	}
}

// The bytes of the block at `base` in strings and in comments, and the comments' first bytes, read from the place
// `run.end` from byte `run.at` with masks: the strings of its quotes `q` up to the first comment marker outside them,
// then that comment up to its end, and so on. `run.comment_end` records where the last comment ended. `escaped` marks
// the bytes a backslash escapes, which matter only for a quote, since no comment ends at a byte that a backslash in it
// could escape. A block with a JSON5 `'` string is read by `lex_events`.
@(private)
lex_comments :: #force_inline proc "contextless" (run: ^Lex_Run, src: []u8, hi, base: int, b: kernel.Block, q, escaped: u64, $S: Spec) -> (strings, comments, starts: u64) #no_bounds_check {
	marks := kernel.pack_n([3]kernel.Block{kernel.eq(b, '/'), kernel.eq(b, '*'), kernel.either(kernel.eq(b, '\n'), kernel.eq(b, '\r'))})
	slash, star, lines := marks[0], marks[1], marks[2]
	// The byte past the block, which a marker at the block's last byte pairs with.
	next := src[base + 64] if base + 64 < hi else 0
	opens := slash & ((slash | star) >> 1 | u64(next == '/' || next == '*') << 63)
	closes := star & (slash >> 1 | u64(next == '/') << 63)
	when S == .Json5 {
		singles := kernel.pack(kernel.eq(b, '\'')) &~ escaped
		lines |= kernel.pack(kernel.eq(b, 0xe2))
	}
	pos, from := 0, 0
	if run.at > base {
		pos = run.at - base
		if run.end == .Out {
			comments = 1
		}
	}
	for pos < 64 {
		above := max(u64) << uint(pos)
		switch run.end {
		case .Line:
			ends := lines & above
			when S == .Json5 {
				for ends != 0 && !line_end(raw_data(src)[base + int(intrinsics.count_trailing_zeros(ends)):], raw_data(src)[len(src):], S) {
					ends &= ends - 1
				}
			}
			if ends == 0 {
				comments |= max(u64) << uint(from)
				return
			}
			e := int(intrinsics.count_trailing_zeros(ends))
			comments |= lex_span(from, e)
			run.end, run.comment_end, pos = .Out, base + e, e + 1
		case .Block:
			ends := closes & above
			if ends == 0 {
				comments |= max(u64) << uint(from)
				return
			}
			e := int(intrinsics.count_trailing_zeros(ends))
			comments |= lex_span(from, e + 1)
			run.end, run.comment_end, run.at, pos = .Out, base + e + 2, base + e + 2, e + 2
		case .Single:
			when S == .Json5 {
				s, c, t := lex_events(run, src, hi, base, b, q, singles, pos, from, S)
				return strings | s, comments | c, starts | t
			}
		case .Out, .Double:
			inside := kernel.prefix_xor(STATE_TIER, q & above) ~ (above if run.end == .Double else 0)
			first := opens &~ inside & above
			when S == .Json5 {
				first |= singles &~ inside & above
			}
			if first == 0 {
				strings |= inside & above
				run.end = .Double if inside >> 63 != 0 else .Out
				return
			}
			j := int(intrinsics.count_trailing_zeros(first))
			strings |= inside & above & ~(max(u64) << uint(j))
			when S == .Json5 {
				if singles >> uint(j) & 1 != 0 {
					run.end = .Out
					s, c, t := lex_events(run, src, hi, base, b, q, singles, j, j, S)
					return strings | s, comments | c, starts | t
				}
			}
			run.end = .Line if src[base + j + 1] == '/' else .Block
			run.at, run.comment_from = base + j + 2, base + j
			starts |= 1 << uint(j)
			from, pos = j, j + 2
		}
	}
	if run.end == .Line || run.end == .Block {
		comments |= max(u64) << uint(from)
	}
	return
}

// Continues `lex_comments` from byte `pos` of the block, in the place `run.end` since byte `from`, reading event by
// event. Used for a JSON5 block with a `'` string. `singles` holds its unescaped `'`.
@(private)
lex_events :: proc "contextless" (run: ^Lex_Run, src: []u8, hi, base: int, b: kernel.Block, q, singles: u64, pos, from: int, $S: Spec) -> (strings, comments, starts: u64) #no_bounds_check {
	end := raw_data(src)[len(src):]
	marks := kernel.pack_n([4]kernel.Block{kernel.eq(b, '/'), kernel.eq(b, '*'), kernel.either(kernel.eq(b, '\n'), kernel.eq(b, '\r')), kernel.eq(b, 0xe2)})
	events := (q | singles | marks[0] | marks[1] | marks[2] | marks[3]) & (max(u64) << uint(pos))
	from := from
	for ; events != 0; events &= events - 1 {
		bit := int(intrinsics.count_trailing_zeros(events))
		k := base + bit
		c := src[k]
		switch run.end {
		case .Out:
			switch c {
			case '"':
				run.end, from = .Double, bit
			case '\'':
				run.end, from = .Single, bit
			case '/':
				if k + 1 < hi && (src[k + 1] == '/' || src[k + 1] == '*') {
					run.end = .Line if src[k + 1] == '/' else .Block
					from, run.at, run.comment_from = bit, k + 2, k
					starts |= 1 << uint(bit)
					events &= ~(2 << uint(bit))
				}
			}
		case .Double, .Single:
			if c == ('"' if run.end == .Double else '\'') {
				strings |= lex_span(from, bit)
				run.end = .Out
			}
		case .Line:
			if line_end(raw_data(src)[k:], end, S) {
				comments |= lex_span(from, bit)
				run.end, run.comment_end = .Out, k
			}
		case .Block:
			if c == '*' && k + 1 < hi && src[k + 1] == '/' {
				comments |= lex_span(from, bit + 1)
				run.end, run.comment_end, run.at = .Out, k + 2, k + 2
				events &= ~(2 << uint(bit))
			}
		}
	}
	switch run.end {
	case .Double, .Single:
		strings |= max(u64) << uint(from)
	case .Line, .Block:
		comments |= max(u64) << uint(from)
	case .Out:
	}
	return
}

// A mask of the bits `lo` to `hi`, both included. `hi` may be 64.
@(private)
lex_span :: #force_inline proc "contextless" (lo, hi: int) -> u64 {
	return (max(u64) << uint(lo)) & ~(max(u64) << uint(hi + 1)) if hi < 63 else max(u64) << uint(lo)
}

@(private)
lex_open :: #force_inline proc "contextless" (p: ^Lex_Profile, c: u8) {
	if p.n < SEAM_OPENS {
		p.opens[p.n] = c
	}
	p.n += 1
	p.peak = max(p.peak, p.n - p.pops)
}

@(private)
lex_close :: #force_inline proc "contextless" (p: ^Lex_Profile) {
	if p.n > 0 {
		p.n -= 1
	} else {
		p.pops += 1
	}
}

// Whether the byte at `y` lies in a comment, or may. `comments` is the comment mask of the block at `base` that `run`
// is reading. A `y` in that block is judged by `comments`, a `y` in the block before it by `run.comment_bytes`, and an
// earlier `y` by `run.comment_end`.
@(private)
lex_in_comment :: #force_inline proc "contextless" (y, base: int, run: ^Lex_Run, comments: u64) -> bool {
	switch {
	case y >= base:
		return comments >> uint(y - base) & 1 != 0
	case y >= base - 64:
		return run.comment_bytes >> uint(y - base + 64) & 1 != 0
	}
	return y < run.comment_end
}

// What the last byte before a position is to a chunk's reading, past white space and comments.
@(private)
Lex_Before :: enum u8 {
	Unknown, // a byte that may lie in a comment the reading has passed
	Chunk, // the search reached the chunk's start
	Open, // an open bracket or a comma, which a close bracket at `k` follows with no node between
	Other,
}

// Classifies the last byte before `k`, past white space and comments, for the reading `run` of a chunk from `lo`, in
// the block at `base` whose comment bytes are `comments`.
@(private)
lex_follows_open :: #force_inline proc "contextless" (src: []u8, lo, base, k: int, run: ^Lex_Run, comments: u64, $S: Spec) -> Lex_Before #no_bounds_check {
	for y := k - 1; y >= lo; y -= 1 {
		c := src[y]
		if kernel.is_ws(c) || S == .Json5 && (c == 0x0b || c == 0x0c) {
			continue
		}
		when S == .Json {
			return .Open if (c & ~u8(0x20)) == '[' || c == ',' else .Other
		} else {
			if !lex_in_comment(y, base, run, comments) {
				return .Open if (c & ~u8(0x20)) == '[' || c == ',' else .Other
			}
			if y < base - 64 {
				return .Unknown
			}
		}
	}
	return .Chunk
}

// Whether cutting the text after the comma at `k`, outside strings and comments, leaves the walks reading it as a
// single walk does. A comment before the comma, with only white space between, would take its role from the token
// after the cut, so that comma is no seam. A comment that starts after the comma takes the same role either way.
@(private)
seam_at :: #force_inline proc "contextless" (src: []u8, lo, base, k: int, run: ^Lex_Run, comments: u64, $S: Spec) -> bool #no_bounds_check {
	when S == .Json {
		return true
	} else {
		y := k - 1
		for y >= lo && (kernel.is_ws(src[y]) || S == .Json5 && (src[y] == 0x0b || src[y] == 0x0c || src[y] >= 0x80)) {
			y -= 1
		}
		return y >= lo && !lex_in_comment(y, base, run, comments)
	}
}

// Plans the parts of the text from the chunks' readings, picked in text order. The containers open at each part's
// seam are kept in `opens`. `ok` is false when the readings cannot be joined or the text nests past `SEAM_LEVELS`, counting
// levels up to `limit`.
@(private)
chunk_reading :: #force_inline proc "contextless" (src: []u8, c: ^Lex_Chunk, state: Lex, $S: Spec, rare: ^Lex_Run) -> ^Lex_Run {
	r := &c.runs[int(state)] if state <= .Double else rare
	if !r.read {
		r^ = lex_run(src, c.lo, c.hi, state, S, true)
	}
	return r
}

@(private)
seam_plan :: proc(src: []u8, chunks: []Lex_Chunk, $S: Spec, limit: u64, allocator: runtime.Allocator) -> (parts: []build.Part, opens: []tape.Kind, ok: bool) {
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
		levels := min(len(open) + p.peak, int(limit))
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
		_, err := append(open, ..p.opens[:p.n])
		return err == nil
	}
	if _, err := append(&list, build.Part{nodes = 1}); err != nil {
		return
	}
	state := Lex.Out
	tail_open := false
	for &c, k in chunks {
		rare: Lex_Run
		r := chunk_reading(src, &c, state, S, &rare)
		pre_hi := r.seam if r.seam >= 0 else c.hi
		if !apply(src, c.lo, pre_hi, state, &open, &r.pre, limit, &list[len(list) - 1]) {
			return
		}
		list[len(list) - 1].nodes -= int(r.lead_close && tail_open)
		tail_open = r.tail == .Open || r.tail == .Chunk && tail_open
		if r.seam >= 0 {
			if k > 0 {
				if len(open) == 0 {
					return
				}
				list[len(list) - 1].to = r.seam
				part := build.Part{from = r.seam, opens_at = len(held), opens_n = len(open), levels = len(open)}
				if _, err := append(&list, part); err != nil {
					return
				}
				for c in open {
					if _, err := append(&held, tape.Kind.Object if c == '{' else .Array); err != nil {
						return
					}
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

// Reconstructs the `want_n` net open brackets left at the end of `src[lo:hi]` from place `from` after `pops` closes,
// when a stretch opens more than `SEAM_OPENS` brackets without exceeding `SEAM_LEVELS`.
@(private, cold, enable_target_feature = STATE_FEATURES)
lex_stretch_opens :: proc(src: []u8, lo, hi: int, from: Lex, $S: Spec, open: ^[dynamic]u8, pops, want_n: int) -> bool #no_bounds_check {
	local: [dynamic]u8
	local.allocator = open.allocator
	defer delete(local)
	if err := non_zero_reserve(&local, want_n); err != nil || cap(local) < want_n {
		return false
	}
	run := Lex_Run{seam = -1, end = from, read = true, at = lo, comment_end = -1, comment_from = lo}
	odd: u64
	for base := lo; base < hi; base += 64 {
		m, outside, comments, _ := lex_step_block(&run, src, hi, base, &odd, S, false)
		run.comment_bytes = comments
		opens, closes := m[0] & outside, m[1] & outside
		for bits := opens | closes; bits != 0; bits &= bits - 1 {
			k := base + int(intrinsics.count_trailing_zeros(bits))
			if opens & (bits & -bits) != 0 {
				if _, err := append(&local, src[k]); err != nil {
					return false
				}
			} else if len(local) > 0 {
				pop(&local)
			}
		}
	}
	if len(local) != want_n {
		return false
	}
	resize(open, len(open) - pops)
	_, err := append(open, ..local[:])
	return err == nil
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
// Returns the walk's result and whether it used a rule of `tolerate`. Hook `h`'s registers `regs` hold those
// containers, and `ctx` is the context for the hook's calls. The levels stay in the walk's frame and the hook's,
// because no part nests past either, so a deeper text is refused memory. A text cut at the end of `src` ends there as
// `Truncated`.
@(private)
walk_seam :: proc "contextless" (src: []u8, from: int, opens: []tape.Kind, $S: Spec, tolerate: tape.Tolerances, limit: u64, h: ^$H, regs: ^hook.Regs, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	#assert(.Walk not_in C)
	stack: [WALK_LEVELS]u32 = ---
	w: Walk(S, H, false, C) = ---
	walk_init(&w, src, raw_data(stack[:]), h, regs, {}, ctx, limit, tolerate, 0)
	w.depth = min(w.limit, u64(hook.levels_held(h))) when .Levels in C else min(w.limit, WALK_LEVELS)
	d := init_open_stack(stack[:], opens)
	w.gap_lo = GAP_UNLEARNABLE
	// An object seam uses the dormant tail slot so dynamic parent keys do not miss and trip `stop_gaps`, while child
	// objects share one row that turns live on repeat. An array seam gives each of its objects a row, as the root does.
	m := u64(GAP_START)
	if gaps_rows(m) && d & 1 != 0 {
		m += GAP_MEMBERS - 1
	}
	end := raw_data(src)[len(src):]
	r := enter_member(raw_data(src)[from:], end, d, indent_start(&w), &w, regs^, m, on)
	r = walk_tail(&w, r, end, on)
	return r, w.tolerated
}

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
@(private)
walk_json_suffix :: proc "contextless" (src: []u8, from: int, opens: []tape.Kind, $S: Spec, opts: Options, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (u64, tape.Error, bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	stack: [WALK_LEVELS]u32 = ---
	w: Walk(S, H, false, C) = ---
	walk_init(&w, src, raw_data(stack[:]), h, regs, allocator, ctx, tape.read_depth(opts), opts.tolerate, 0)
	w.depth = min(w.limit, u64(hook.levels_held(h))) when .Levels in C else min(w.limit, WALK_LEVELS)
	end := raw_data(src)[len(src):]
	r: hook.Walk_Result
	if len(opens) == 0 {
		r = walk_tail(&w, hook.walk_result(u64(from), 0), end, on)
	} else {
		d := init_open_stack(stack[:], opens)
		w.gap_lo = GAP_UNLEARNABLE
		r = enter_place(PLACE_AFTER, raw_data(src)[from:], end, d, &w, regs^, on)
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
@(private)
split_json_list :: proc(src: []u8, open: int, $S: Spec, opts: Options, parts: []typed.Parallel_Part, scratch: runtime.Allocator) -> (n_parts, list_close: int, ok: bool) {
	want := min(tape.chunk_count(opts.runner, len(src) - open), len(parts))
	chunks, cut_ok := lex_chunks(src, open, want, S, opts.runner, scratch, false)
	if !cut_ok {
		return 0, 0, false
	}
	defer delete(chunks, scratch)
	// Chain lex state and relative bracket depth (0 = inside target array) in text order until the array closes.
	Chunk_Seam :: struct {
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
		r := chunk_reading(src, &c, state, S, &rare)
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
@(private, enable_target_feature = STATE_FEATURES)
scan_depth0_seam :: proc "contextless" (src: []u8, lo, hi: int, from_state: Lex, from_depth: int, want_seam, want_close: bool, $S: Spec) -> (seam, close: int) #no_bounds_check {
	seam, close = -1, -1
	run := Lex_Run{seam = -1, end = from_state, read = true, at = lo, comment_end = -1, comment_from = lo}
	odd: u64
	depth := from_depth
	for base := lo; base < hi; base += 64 {
		m, outside, comments, _ := lex_step_block(&run, src, hi, base, &odd, S, false)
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
