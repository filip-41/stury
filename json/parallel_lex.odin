package json

import "base:intrinsics"
import "stury:lib/base/kernel"

// Parallel SIMD chunk lexer for JSON, JSONC, and JSON5: splits input into safe chunks and scans string/comment
// states, bracket profiles, node estimates, and seam commas across 64-byte blocks.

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
	// Deferred `lex_fill_opens` span for strict `.Json` fast scans, materialized lazily in `seam_plan` for the winning
	// reading only.
	fill_from:       int,
	fill_to:         int,
	fill_in:         u64,
	fill_odd:        u64,
	fill_post:       bool,
}

// A chunk and its readings from outside strings and comments and from inside a `"` string, and whether the chunk
// after it starts past a line end.
@(private)
Lex_Chunk :: struct {
	lo, hi: int,
	runs:   [2]Lex_Run, // by `Lex`
	line:   bool,
}

// The number of bytes past a cut in which `lex_cut` looks for a line end, to cut after it instead.
@(private = "file")
CUT_LINE :: 4096

@(private)
Lex_Job :: struct {
	src:    []u8,
	chunks: []Lex_Chunk,
}

// Cuts `src` from `start` into `len(chunks)` chunks of about equal size. A chunk never starts at a byte that follows a
// backslash, `/` or `*`, so no escape or comment marker is split, or at a UTF-8 continuation byte. A chunk starts after
// a line end when one lies within `CUT_LINE` bytes of the cut, because in any text the walk accepts (strict RFC 8259
// forbids unescaped `\n` inside strings, and line comments end at `\n`) that position is outside strings and line
// comments.
@(private)
lex_cut :: proc "contextless" (src: []u8, start: int, chunks: []Lex_Chunk, $S: Spec) {
	has_lines := true
	when S == .Json {
		has_lines = kernel.index_byte(src[start:min(start + 512, len(src))], '\n') >= 0
	}
	lo := start
	for &c, k in chunks {
		hi := len(src) if k == len(chunks) - 1 else max(lo, start + int(u64(len(src) - start) * u64(k + 1) / u64(len(chunks))))
		if has_lines {
			if idx := kernel.index_byte(src[hi:min(hi + CUT_LINE, len(src))], '\n'); idx >= 0 {
				hi, c.line = hi + idx + 1, true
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
@(private)
Lex_Fast :: struct {
	depth, low, peak: int,
	nodes:            int,
	tail_base:        int,
	tail_mark:        int,
	tail_in:          u64,
	tail_odd:         u64,
	last_br_hi:       int,
}

@(private)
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
@(private = "file")
lex_fill_opens :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, from, to: int, in_carry, odd: u64, p: ^Lex_Profile) {
	when ODIN_ARCH == .amd64 {
		when T == .V3 {
			lex_fill_opens_v3(src, from, to, in_carry, odd, p, .V3)
		} else {
			lex_fill_opens_v2(src, from, to, in_carry, odd, p, .V2)
		}
	} else {
		lex_fill_opens_base(src, from, to, in_carry, odd, p)
	}
}

when ODIN_ARCH == .amd64 {
	@(private = "file", enable_target_feature = kernel.FEATURES[.V2])
	lex_fill_opens_v2 :: #force_no_inline proc "contextless" (src: []u8, from, to: int, in_carry, odd: u64, p: ^Lex_Profile, $T: kernel.Tier) {
		lex_fill_opens_impl(T, src, from, to, in_carry, odd, p)
	}
	@(private = "file", enable_target_feature = kernel.FEATURES[.V3])
	lex_fill_opens_v3 :: #force_no_inline proc "contextless" (src: []u8, from, to: int, in_carry, odd: u64, p: ^Lex_Profile, $T: kernel.Tier) {
		lex_fill_opens_impl(T, src, from, to, in_carry, odd, p)
	}
} else {
	@(private = "file", enable_target_feature = STATE_FEATURES)
	lex_fill_opens_base :: #force_no_inline proc "contextless" (src: []u8, from, to: int, in_carry, odd: u64, p: ^Lex_Profile) {
		lex_fill_opens_impl(STATE_TIER, src, from, to, in_carry, odd, p)
	}
}

@(private = "file")
lex_fill_opens_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, from, to: int, in_carry, odd: u64, p: ^Lex_Profile) #no_bounds_check {
	text := src[:to]
	in_c, od := in_carry, odd
	n := 0
	for base := from; base < to; base += 64 {
		b := kernel.load_block(text, base)
		qb := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\')})
		q := qb[0] &~ kernel.escaped(qb[1], &od)
		inside := kernel.prefix_xor(T, q) ~ in_c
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

// Runtime-dispatched `lex_fill_opens` for `seam_plan` to materialize the chosen reading's deferred `opens`.
@(private)
lex_fill_opens_run :: #force_inline proc "contextless" (src: []u8, from, to: int, in_carry, odd: u64, p: ^Lex_Profile) {
	when ODIN_ARCH == .amd64 {
		if kernel.tier() == .V3 {
			lex_fill_opens_v3(src, from, to, in_carry, odd, p, .V3)
			return
		}
		lex_fill_opens_v2(src, from, to, in_carry, odd, p, .V2)
	} else {
		lex_fill_opens_base(src, from, to, in_carry, odd, p)
	}
}

@(private)
lex_fast_flush :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, f: ^Lex_Fast, p: ^Lex_Profile, $MAX_OPENS: int) {
	p.pops = -f.low
	p.n = f.depth - f.low
	p.peak = f.peak
	p.nodes = f.nodes
	if p.n > 0 && p.n <= MAX_OPENS && f.last_br_hi > f.tail_base {
		lex_fill_opens(T, src, f.tail_base, f.last_br_hi, f.tail_in, f.tail_odd, p)
	}
}

// Flushes summary counts from `f` into `run`'s active profile. Short L1-hot tails (`<= 512` bytes) populate `opens`
// immediately on the worker thread; longer tails are deferred to `seam_plan` so discarded readings skip rescanning.
@(private)
lex_fast_finish :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, f: ^Lex_Fast, run: ^Lex_Run) {
	post := run.seam >= 0
	p := &run.post if post else &run.pre
	p.pops = -f.low
	p.n = f.depth - f.low
	p.peak = f.peak
	p.nodes = f.nodes
	if p.n > 0 && p.n <= SEAM_OPENS && f.last_br_hi > f.tail_base {
		if f.last_br_hi - f.tail_base <= 512 {
			lex_fill_opens(T, src, f.tail_base, f.last_br_hi, f.tail_in, f.tail_odd, p)
		} else {
			run.fill_from = f.tail_base
			run.fill_to = f.last_br_hi
			run.fill_in = f.tail_in
			run.fill_odd = f.tail_odd
			run.fill_post = post
		}
	}
}

// The readings of `src[lo:hi]` from outside strings and comments and from inside a `"` string, made in a single pass
// while their blocks hold no comment marker or JSON5 `'`. Both readings find the same quotes, and each reads the
// brackets and commas outside its own strings, which are the other reading's strings.
@(private)
lex_pair :: #force_inline proc "contextless" (src: []u8, lo, hi: int, $S: Spec, $COUNT: bool) -> [2]Lex_Run {
	when ODIN_ARCH == .amd64 {
		if kernel.tier() == .V3 {
			return lex_pair_v3(src, lo, hi, S, COUNT)
		}
		return lex_pair_v2(src, lo, hi, S, COUNT)
	} else {
		return lex_pair_base(src, lo, hi, S, COUNT)
	}
}

when ODIN_ARCH == .amd64 {
	@(private = "file", enable_target_feature = kernel.FEATURES[.V2])
	lex_pair_v2 :: #force_no_inline proc "contextless" (src: []u8, lo, hi: int, $S: Spec, $COUNT: bool) -> [2]Lex_Run {
		return lex_pair_impl(.V2, src, lo, hi, S, COUNT)
	}
	@(private = "file", enable_target_feature = kernel.FEATURES[.V3])
	lex_pair_v3 :: #force_no_inline proc "contextless" (src: []u8, lo, hi: int, $S: Spec, $COUNT: bool) -> [2]Lex_Run {
		return lex_pair_impl(.V3, src, lo, hi, S, COUNT)
	}
} else {
	@(private = "file", enable_target_feature = STATE_FEATURES)
	lex_pair_base :: #force_no_inline proc "contextless" (src: []u8, lo, hi: int, $S: Spec, $COUNT: bool) -> [2]Lex_Run {
		return lex_pair_impl(STATE_TIER, src, lo, hi, S, COUNT)
	}
}

@(private = "file")
lex_pair_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, lo, hi: int, $S: Spec, $COUNT: bool) -> (runs: [2]Lex_Run) #no_bounds_check {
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
			for ; base < hi; base += 64 {
				b := kernel.load_block(text, base)
				prev_odd, prev_in := odd, in_carry
				qb := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\')})
				q := qb[0] &~ kernel.escaped(qb[1], &odd)
				inside := kernel.prefix_xor(T, q) ~ in_carry
				in_carry = u64(i64(inside) >> 63)
				m := lex_brackets(b, true)
				oc := m[0] | m[2]
				prev_oc := (oc << 1) | prev_oc_bit
				prev_oc_bit = oc >> 63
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
							lex_fast_flush(T, src, &fast[idx], &runs[idx].pre, SEAM_OPENS + 64)
							lex_block(&runs[idx], src, lo, base, m, out, 0, 0, .Json, true)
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
							fast[idx].nodes += int(intrinsics.count_ones((m[0] | m[2] | m[3]) & out))
							if empty := prev_oc & m[1] & out; empty != 0 {
								fast[idx].nodes -= int(intrinsics.count_ones(empty))
							}
							lex_fast_brackets(&fast[idx], m[0] & out, m[1] & out, base, hi, prev_in if idx == 0 else ~prev_in, in_carry if idx == 0 else ~in_carry, prev_odd, odd)
						}
					}
					continue
				}
				intro := m[0] | m[2] | m[3]
				fast[0].nodes += int(intrinsics.count_ones(intro &~ inside))
				fast[1].nodes += int(intrinsics.count_ones(intro & inside))
				if empty := prev_oc & m[1]; intrinsics.expect(empty != 0, false) {
					fast[0].nodes -= int(intrinsics.count_ones(empty &~ inside))
					fast[1].nodes -= int(intrinsics.count_ones(empty & inside))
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
		} else {
			// Pre-seam loop: compute commas only until both readings locate their seam.
			for ; base < hi && (runs[0].seam < 0 || runs[1].seam < 0); base += 64 {
				b := kernel.load_block(text, base)
				prev_odd, prev_in := odd, in_carry
				qb := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\')})
				q := qb[0] &~ kernel.escaped(qb[1], &odd)
				inside := kernel.prefix_xor(T, q) ~ in_carry
				in_carry = u64(i64(inside) >> 63)
				m := lex_brackets(b, false)
				if (m[0] | m[1] | m[2]) == 0 {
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
							lex_fast_flush(T, src, &fast[idx], &runs[idx].pre, SEAM_OPENS + 64)
							lex_block(&runs[idx], src, lo, base, m, out, 0, 0, .Json, false)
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
							lex_fast_brackets(&fast[idx], m[0] & out, m[1] & out, base, hi, prev_in if idx == 0 else ~prev_in, in_carry if idx == 0 else ~in_carry, prev_odd, odd)
						}
					}
					continue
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
			// Post-seam bracket-only loop: commas are unused when `!COUNT`.
			for ; base < hi; base += 64 {
				b := kernel.load_block(text, base)
				prev_odd, prev_in := odd, in_carry
				qb := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\')})
				q := qb[0] &~ kernel.escaped(qb[1], &odd)
				inside := kernel.prefix_xor(T, q) ~ in_carry
				in_carry = u64(i64(inside) >> 63)
				m := kernel.pack_n([2]kernel.Block{kernel.either(kernel.eq(b, '['), kernel.eq(b, '{')), kernel.either(kernel.eq(b, ']'), kernel.eq(b, '}'))})
				if br := m[0] | m[1]; br != 0 {
					if br &~ inside != 0 {
						lex_fast_brackets(&fast[0], m[0] &~ inside, m[1] &~ inside, base, hi, prev_in, in_carry, prev_odd, odd)
					}
					if br & inside != 0 {
						lex_fast_brackets(&fast[1], m[0] & inside, m[1] & inside, base, hi, ~prev_in, ~in_carry, prev_odd, odd)
					}
				}
			}
		}
		runs[0].end = .Double if in_carry != 0 else .Out
		runs[1].end = .Out if in_carry != 0 else .Double
		#unroll for idx in 0 ..< 2 {
			lex_fast_finish(T, src, &fast[idx], &runs[idx])
		}
		when !COUNT {
			runs[0].at, runs[1].at = base, base
			return
		}
	} else {
		for ; base < hi; base += 64 {
			b := kernel.load_block(text, base)
			if lex_marks(b, S) != 0 {
				break
			}
			qb := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\')})
			q := qb[0] &~ kernel.escaped(qb[1], &odd)
			inside := kernel.prefix_xor(T, q) ~ in_carry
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
		lex_on_tier(T, &r, src, lo, hi, base, odd, S, COUNT)
	}
	return
}
