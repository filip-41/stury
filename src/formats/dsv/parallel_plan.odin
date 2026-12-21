package dsv

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Parallel chunk cutting, dual-state CSV quote scanning, seam planning, and SIMD record counting.

// The places the first byte of a chunk, one past an LF, can lie in.
@(private)
Place :: enum u8 {
	Line, // at a line's first byte
	Quoted, // inside a quoted CSV cell
}

// Counts for the bytes of a chunk before or from its seam: at least the nodes their records make, and their comment
// lines.
@(private)
Tally :: struct {
	nodes, comments: int,
}

// A chunk read from a place. `seam` is one past the LF that ends the chunk's first record line, -1 for none. While the
// chunk is read, `in_quote`, `start`, `close` and `line` are the masks the pass carries from one block to the next,
// `comment` says that a comment line is open, and `line_lo` is the first byte of the line being read. It is -1 for a
// line that started before the chunk inside a quoted cell, which makes it a record.
@(private)
Reading :: struct {
	pre, post:                    Tally,
	seam:                         int,
	line_lo:                      int,
	in_quote, start, close, line: u64,
	comment:                      bool,
}

@(private)
Chunk :: struct #align(tape.CACHE_LINE) {
	lo, hi: int,
	runs:   [Place]Reading,
}

@(private = "file")
Chunk_Job :: struct {
	src:    []u8,
	chunks: []Chunk,
	p:      Pass_Options,
}

// Uses `buf[:want]` when `want` fits, else allocates `want` chunks from `allocator`.
@(private)
alloc_chunks :: proc(want: int, buf: []Chunk, allocator: runtime.Allocator) -> (chunks: []Chunk, heap, ok: bool) {
	if want <= len(buf) {
		return buf[:want], false, true
	}
	cerr: runtime.Allocator_Error
	chunks, cerr = make([]Chunk, want, allocator)
	if cerr != nil || raw_data(chunks) == nil {
		return nil, false, false
	}
	return chunks, true, true
}

// Returns the parallel chunk count for an `n`-byte DSV span at `mult` chunks per worker (< 2 stays single-threaded).
@(private)
dsv_chunk_count :: proc "contextless" (runner: ^tape.Runner, n, mult: int) -> int {
	base := tape.chunk_count(runner, n)
	if base < 2 {
		return base
	}
	workers := min(runner.threads, max(int) / mult - 1) + 1
	min_bytes := max(tape.PARALLEL_FROM / 16, 1)
	return min(workers * mult, max(n / min_bytes, base))
}

// Cuts and scans `chunks` of `src` from `start` under `S` on `runner`.
@(private)
scan_csv_chunks_into :: proc(src: []u8, start: int, $S: Spec, p: Pass_Options, runner: ^tape.Runner, chunks: []Chunk, $COUNT: bool) {
	cut_chunks(src, start, chunks)
	read :: proc(arg: rawptr, idx: int) {
		j := (^Chunk_Job)(arg)
		// Reverse order runs dual-state chunks before chunk 0 so workers finish evenly.
		k := len(j.chunks) - 1 - idx
		read_chunk(j.src, &j.chunks[k], S, j.p, S == .Csv && k > 0, COUNT)
	}
	cj := Chunk_Job{src = src, chunks = chunks, p = p}
	tape.fan_each(runner, len(chunks), read, &cj)
}

// Plans record-boundary chunks over `src[lo:]` on `runner` without splitting multi-line quoted CSV cells.
// Returns the number of chunks written into `chunks` (< 2 means caller should process serially).
// When `partial` is true (`src` is a prefix window of a larger input) and CSV ends inside a quoted cell,
// omits the trailing open chunk so the next pass resumes from the last verified seam.
@(require_results)
plan_chunks :: proc(src: []u8, lo: u64, spec: Spec, runner: ^tape.Runner, chunks: []tape.Record_Chunk, partial := false, opts := Options{}, allocator := context.allocator) -> int {
	if spec > max(Spec) || runner == nil || runner.threads <= 0 || lo >= u64(len(src)) || len(chunks) < 2 {
		return 0
	}
	switch spec {
	case .Csv:   return plan_dsv_records_chunks(src, lo, .Csv, options_resolved(.Csv, opts), runner, chunks, allocator, 0, partial)
	case .Tsv:   return plan_dsv_records_chunks(src, lo, .Tsv, options_resolved(.Tsv, opts), runner, chunks, allocator, 0, partial)
	case .Plain: return plan_dsv_records_chunks(src, lo, .Plain, options_resolved(.Plain, opts), runner, chunks, allocator, 0, partial)
	}
	return 0
}

// Plans record-boundary chunks for parallel `records_*` starting from `pos` (past the header). When `partial` is true
// (`src` is a prefix window of a larger input) and CSV ends inside a quoted cell, stops at the last verified seam so
// the trailing chunk never splits a multi-line quoted cell.
@(private)
plan_dsv_records_chunks :: proc(src: []u8, pos: u64, $S: Spec, p: Pass_Options, runner: ^tape.Runner, chunks: []tape.Record_Chunk, allocator: runtime.Allocator, cap := 0, partial := false) -> int {
	when S != .Csv {
		return tape.cut_delim_chunks(src, pos, '\n', runner, chunks, cap)
	} else {
		rem := len(src) - int(pos)
		want: int
		if cap > 0 {
			want = tape.record_chunk_count(runner, rem, cap)
		} else {
			want = dsv_chunk_count(runner, rem, tape.VALIDATE_CHUNKS_PER_THREAD)
		}
		want = min(want, len(chunks))
		if want < 2 {
			return 0
		}
		chunks_buf: [tape.MAX_RECORD_CHUNKS]Chunk = ---
		raw, heap, alloc_ok := alloc_chunks(want, chunks_buf[:], allocator)
		if !alloc_ok {
			return 0
		}
		defer if heap {
			delete(raw, allocator)
		}
		scan_csv_chunks_into(src, int(pos), S, p, runner, raw, false)
		nc := 0
		lo := pos
		place := Place.Line
		for &c, k in raw {
			r := &c.runs[place]
			if k > 0 && r.seam > int(lo) && r.seam < len(src) && nc + 1 < len(chunks) {
				chunks[nc] = {lo = lo, hi = u64(r.seam), end_pos = u64(r.seam)}
				nc += 1
				lo = u64(r.seam)
			}
			place = .Quoted if r.in_quote != 0 else .Line
		}
		if lo < u64(len(src)) && nc < len(chunks) && (!partial || place == .Line) {
			chunks[nc] = {lo = lo, hi = u64(len(src)), end_pos = u64(len(src))}
			nc += 1
		}
		return nc
	}
}

// Counts records in `src[lo:hi]` for parallel DSV find/scan slot planning, using a 64-byte SIMD fast path for
// unquoted non-comment blocks and falling back to `frame_line` on quotes, comments, or tail bytes.
@(private)
count_dsv_records :: proc "contextless" (src: []u8, lo, hi: u64, $S: Spec, p: Pass_Options) -> (count: u64) #no_bounds_check {
	if lo >= hi {
		return 0
	}
	end := int(hi)
	sub := src[:end]
	pos := record_start(sub, int(lo), p.comment)
	if pos >= end {
		return 0
	}
	when !kernel.NO_SIMD {
		if p.comment == 0 {
			base := raw_data(src)
			line_start := pos
			block_loop: for pos + 64 <= end {
				blk := kernel.load(base[pos:])
				when S == .Csv {
					if kernel.any_lane(kernel.eq(blk, '"')) {
						count += 1
						line_end, _ := frame_line(sub, line_start, S, p.delim)
						pos = record_start(sub, min(line_end + 1, end), 0)
						if pos >= end {
							return count
						}
						line_start = pos
						continue
					}
				}
				m := kernel.eq(blk, '\n')
				if kernel.any_lane(m) {
					bits := kernel.pack(m)
					cr_blk := kernel.eq(blk, '\r')
					no_blank := (bits & (bits << 1)) == 0
					if no_blank && kernel.any_lane(cr_blk) {
						cr := kernel.pack(cr_blk)
						no_blank = (bits & (cr << 1) & (bits << 2)) == 0
					}
					if intrinsics.expect(no_blank, true) {
						count += u64(intrinsics.count_ones(bits))
						after := pos + 64 - int(intrinsics.count_leading_zeros(bits))
						if after >= end {
							return count
						}
						if base[after] != '\n' && base[after] != '\r' {
							line_start = after
							pos += 64
							continue
						}
						pos = record_start(sub, after, 0)
						if pos >= end {
							return count
						}
						line_start = pos
						continue
					}
					for bits != 0 {
						bit := int(intrinsics.count_trailing_zeros(bits))
						bits &= bits - 1
						after := pos + bit + 1
						count += 1
						if after >= end {
							return count
						}
						if base[after] != '\n' && base[after] != '\r' {
							line_start = after
							continue
						}
						pos = record_start(sub, after, 0)
						if pos >= end {
							return count
						}
						line_start = pos
						continue block_loop
					}
				}
				pos += 64
			}
			if pos >= end {
				return count + 1
			}
			pos = line_start
		}
	}
	for pos < end {
		count += 1
		line_end, _ := frame_line(sub, pos, S, p.delim)
		pos = record_start(sub, min(line_end + 1, end), p.comment)
	}
	return count
}

// Cuts `src` from `start` into `len(chunks)` chunks of about equal size, each but the first starting one past an LF.
// A chunk whose stretch holds no LF is empty, and the next chunk starts at the same byte.
@(private)
cut_chunks :: proc "contextless" (src: []u8, start: int, chunks: []Chunk) #no_bounds_check {
	lo := start
	n := len(src) - start
	for &c, k in chunks {
		hi := len(src)
		if k < len(chunks) - 1 {
			at := start + int(u64(n) * u64(k + 1) / u64(len(chunks)))
			next := start + int(u64(n) * u64(k + 2) / u64(len(chunks)))
			hi = lo
			from := max(at - 1, lo)
			if from < next {
				if i := kernel.index_byte(src[from:next], '\n'); i >= 0 {
					hi = from + i + 1
				}
			}
		}
		c.lo, c.hi = lo, hi
		lo = hi
	}
}

// The state of a reading of a chunk that starts at `lo` in place `from`, before it reads a block.
@(private)
reading_from :: #force_inline proc "contextless" (lo: int, from: Place) -> Reading {
	return {seam = -1, line_lo = lo if from == .Line else -1, in_quote = max(u64) if from == .Quoted else 0, start = 1, line = 1}
}

// Reads chunk `c` of `src`, a text of `S` under `p`, from the start of a line and, with `both`, from inside a quoted
// cell, loading each block once for both readings. The reading is compiled for the tier the CPU runs, so that the
// quote masks are one carry-less multiply where the tier has it.
@(private = "file")
read_chunk :: #force_inline proc "contextless" (src: []u8, c: ^Chunk, $S: Spec, p: Pass_Options, both: bool, $COUNT: bool) {
	when ODIN_ARCH == .amd64 {
		if kernel.tier() == .V3 {
			read_chunk_v3(src, c, S, p, both, COUNT)
			return
		}
	}
	read_chunk_floor(src, c, S, p, both, COUNT)
}

@(private = "file", enable_target_feature = PASS_FLOOR_FEATURES)
read_chunk_floor :: #force_no_inline proc "contextless" (src: []u8, c: ^Chunk, $S: Spec, p: Pass_Options, both: bool, $COUNT: bool) {
	read_chunk_in(src, c, S, p, both, COUNT, PASS_FLOOR)
}

@(private = "file")
xor_block :: #force_inline proc "contextless" (a, b: kernel.Block) -> kernel.Block {
	when ODIN_ARCH == .arm64 || ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32 {
		return {simd.bit_xor(a[0], b[0]), simd.bit_xor(a[1], b[1]), simd.bit_xor(a[2], b[2]), simd.bit_xor(a[3], b[3])}
	} else {
		W :: #simd[64]u8
		return transmute(kernel.Block)simd.bit_xor(transmute(W)a, transmute(W)b)
	}
}

@(private = "file")
read_chunk_in :: #force_inline proc "contextless" (src: []u8, c: ^Chunk, $S: Spec, p: Pass_Options, both: bool, $COUNT: bool, $T: kernel.Tier) #no_bounds_check {
	c.runs[.Line] = reading_from(c.lo, .Line)
	c.runs[.Quoted] = reading_from(c.lo, .Quoted)
	text := src[:c.hi]
	bare := S == .Csv && .Bare_Quote in p.tolerate
	if intrinsics.expect(p.comment != 0 || bare, false) {
		for base := c.lo; base < c.hi; base += 64 {
			b := kernel.load_block(text, base)
			m := kernel.pack_n([4]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, p.delim), kernel.eq(b, '\n'), kernel.eq(b, p.comment)})
			q := m[0] if S == .Csv else 0
			marks := m[3] if p.comment != 0 else 0
			read_block(&c.runs[.Line], src, base, q, m[1], m[2], marks, bare, T)
			if both {
				read_block(&c.runs[.Quoted], src, base, q, m[1], m[2], marks, bare, T)
			}
		}
		return
	}
	r0 := c.runs[.Line]
	r1 := c.runs[.Quoted]
	for base := c.lo; base < c.hi; base += 64 {
		when !COUNT && S == .Csv {
			if r0.seam >= 0 && (!both || r1.seam >= 0) {
				raw := raw_data(src)
				pos := base
				p0, p1: kernel.Block
				for ; pos + 256 <= c.hi; pos += 256 {
					q0 := kernel.eq(kernel.load(raw[pos:]), '"')
					q1 := kernel.eq(kernel.load(raw[pos + 64:]), '"')
					q2 := kernel.eq(kernel.load(raw[pos + 128:]), '"')
					q3 := kernel.eq(kernel.load(raw[pos + 192:]), '"')
					p0 = xor_block(p0, xor_block(q0, q2))
					p1 = xor_block(p1, xor_block(q1, q3))
				}
				p0 = xor_block(p0, p1)
				for ; pos < c.hi; pos += 64 {
					p0 = xor_block(p0, kernel.eq(kernel.load_block(text, pos), '"'))
				}
				flip := u64(0) - (intrinsics.count_ones(kernel.pack(p0)) & 1)
				r0.in_quote ~= flip
				if both {
					r1.in_quote ~= flip
				}
				break
			}
		}
		b := kernel.load_block(text, base)
		q, d, nl: u64
		when S == .Csv {
			when COUNT {
				m := kernel.pack_n([3]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, p.delim), kernel.eq(b, '\n')})
				q, d, nl = m[0], m[1], m[2]
			} else {
				m := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\n')})
				q, nl = m[0], m[1]
			}
		} else {
			when COUNT {
				m := kernel.pack_n([2]kernel.Block{kernel.eq(b, p.delim), kernel.eq(b, '\n')})
				d, nl = m[0], m[1]
			} else {
				nl = kernel.pack(kernel.eq(b, '\n'))
			}
		}
		if intrinsics.expect(q == 0, true) {
			if r0.in_quote == 0 {
				read_plain_block(&r0, src, base, d, nl, COUNT)
			} else {
				r0.line = nl >> 63
			}
			if both {
				if r1.in_quote == 0 {
					read_plain_block(&r1, src, base, d, nl, COUNT)
				} else {
					r1.line = nl >> 63
				}
			}
		} else {
			px := kernel.prefix_xor(T, q)
			read_quoted_block(&r0, src, base, px, d, nl, COUNT)
			if both {
				read_quoted_block(&r1, src, base, px, d, nl, COUNT)
			}
		}
	}
	c.runs[.Line] = r0
	c.runs[.Quoted] = r1
}

@(private)
read_plain_block :: #force_inline proc "contextless" (r: ^Reading, src: []u8, base: int, d, nl: u64, $COUNT: bool) #no_bounds_check {
	line := r.line
	r.line = nl >> 63
	if intrinsics.expect(r.seam >= 0, true) {
		when COUNT {
			records := nl &~ ((nl << 1) | line)
			r.post.nodes += int(intrinsics.count_ones(d) + 2 * intrinsics.count_ones(records))
		}
		return
	}
	records := nl &~ ((nl << 1) | line)
	tally_fast(r, src, base, nl, records, d, COUNT)
}

@(private)
read_quoted_block :: #force_inline proc "contextless" (r: ^Reading, src: []u8, base: int, px, d, nl: u64, $COUNT: bool) #no_bounds_check {
	outside := ~(px ~ r.in_quote)
	r.in_quote = u64(0) - (~outside >> 63)
	line := r.line
	r.line = nl >> 63
	lfs := nl & outside
	if intrinsics.expect(r.seam >= 0, true) {
		when COUNT {
			records := lfs &~ ((nl << 1) | line)
			r.post.nodes += int(intrinsics.count_ones(d & outside) + 2 * intrinsics.count_ones(records))
		}
		return
	}
	records := lfs &~ ((nl << 1) | line)
	tally_fast(r, src, base, lfs, records, d & outside, COUNT)
}

@(private = "file")
tally_fast :: #force_inline proc "contextless" (r: ^Reading, src: []u8, base: int, lfs, records, ds: u64, $COUNT: bool) #no_bounds_check {
	before := max(u64)
	for m := lfs; m != 0; m &= m - 1 {
		k := uint(intrinsics.count_trailing_zeros(m))
		at := base + int(k)
		lo := r.line_lo
		r.line_lo = at + 1
		if lo < 0 || at > lo && !(at == lo + 1 && src[lo] == '\r') {
			r.seam = at + 1
			before = (u64(2) << k) - 1
			break
		}
	}
	when COUNT {
		r.pre.nodes += int(intrinsics.count_ones(ds & before) + 2 * intrinsics.count_ones(records & before))
		r.post.nodes += int(intrinsics.count_ones(ds &~ before) + 2 * intrinsics.count_ones(records &~ before))
	}
}

// Reads the block at `base` for reading `r`, from the masks of its quotes `q`, delimiters `d`, LFs `nl` and comment
// bytes `marks`, as the pass reads them: a comment line's bytes are text, and with `bare` a quote that opens a run
// anywhere but at a cell's first byte is a bare quote, which is text.
@(private)
read_block :: #force_inline proc "contextless" (r: ^Reading, src: []u8, base: int, q, d, nl, marks: u64, bare: bool, $T: kernel.Tier) #no_bounds_check {
	q, d := q, d
	comments, ends, starts: u64
	if marks != 0 || r.comment {
		if r.comment {
			run, lf := comment_span(nl, 0, true)
			comments, ends = run, lf
			q &= ~run
			d &= ~run
		}
		for left := ((nl << 1) | r.line) & marks; left != 0; {
			s := left & -left
			left &~= s
			if bare {
				for {
					_, _, _, b := quote_masks(T, q, d | nl, r.in_quote, r.start, r.close)
					if b &= s - 1; b == 0 {
						break
					}
					q &~= b & -b
				}
			}
			if s & (kernel.prefix_xor(T, q) ~ r.in_quote) != 0 {
				continue
			}
			run, lf := comment_span(nl, s, false)
			comments |= run
			ends |= lf
			starts |= s
			q &= ~run
			d &= ~run
		}
		r.comment = comments >> 63 != 0
	}
	if bare {
		for {
			_, _, _, b := quote_masks(T, q, d | nl, r.in_quote, r.start, r.close)
			if b == 0 {
				break
			}
			q &~= b & -b
		}
	}
	outside := ~(kernel.prefix_xor(T, q) ~ r.in_quote)
	lfs := nl & outside
	r.in_quote = u64(0) - (~outside >> 63)
	r.start = ((d | nl) & outside) >> 63
	r.close = (q & outside) >> 63
	line := r.line
	r.line = nl >> 63
	// An LF at a line's first byte ends an empty line, no record.
	tally(r, src, base, lfs, lfs &~ ends &~ ((nl << 1) | line), d & outside, ends, starts)
}

// Counts into `r` the nodes and comment lines of the block at `base`, those before the seam into `pre` and those from
// it into `post`, and finds the seam while the reading has none. The masks are `lfs`, the LFs outside quoted cells,
// `records`, those of them that end a line neither empty nor a comment, `ds`, the delimiters outside quoted cells and
// comment lines, `starts`, the comment lines that start in the block, and `ends`, the LFs that end one. A record makes
// a node and one per cell, and its cells end at its delimiters and its LF, so twice its LFs and once its delimiters
// are its nodes. The count is exact for a text with no line holding only a CR.
@(private = "file")
tally :: #force_inline proc "contextless" (r: ^Reading, src: []u8, base: int, lfs, records, ds, ends, starts: u64) #no_bounds_check {
	before := u64(0)
	if r.seam < 0 {
		before = max(u64)
		for m := lfs; m != 0; m &= m - 1 {
			k := uint(intrinsics.count_trailing_zeros(m))
			at := base + int(k)
			lo := r.line_lo
			r.line_lo = at + 1
			// An empty line, a line holding only a CR, and a comment line are no records.
			if lo < 0 || at > lo && !(at == lo + 1 && src[lo] == '\r') && (ends >> k) & 1 == 0 {
				r.seam = at + 1
				before = (u64(2) << k) - 1
				break
			}
		}
	}
	r.pre.nodes += int(intrinsics.count_ones(ds & before) + 2 * intrinsics.count_ones(records & before))
	r.pre.comments += int(intrinsics.count_ones(starts & before))
	r.post.nodes += int(intrinsics.count_ones(ds &~ before) + 2 * intrinsics.count_ones(records &~ before))
	r.post.comments += int(intrinsics.count_ones(starts &~ before))
}

// Finds the first clean unquoted CSV record seam strictly past `pos` (given `in_quote` at `pos` right after an LF),
// handling comments, `.Bare_Quote`, `CRLF`, and custom delimiters. Returns `len(src)` if EOF is reached first.
@(private, enable_target_feature = PASS_FLOOR_FEATURES)
find_csv_seam_from :: #force_no_inline proc "contextless" (src: []u8, pos: int, in_quote: bool, p: Pass_Options) -> int #no_bounds_check {
	r := reading_from(pos, .Quoted if in_quote else .Line)
	n := len(src)
	bare := .Bare_Quote in p.tolerate
	for base := pos; base < n; base += 64 {
		b := kernel.load_block(src, base)
		if p.comment != 0 || bare {
			m := kernel.pack_n([4]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, p.delim), kernel.eq(b, '\n'), kernel.eq(b, p.comment)})
			marks := m[3] if p.comment != 0 else 0
			read_block(&r, src, base, m[0], m[1], m[2], marks, bare, PASS_FLOOR)
		} else {
			m := kernel.pack_n([2]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\n')})
			q, nl := m[0], m[1]
			if intrinsics.expect(q == 0, true) {
				if r.in_quote == 0 {
					read_plain_block(&r, src, base, 0, nl, false)
				} else {
					r.line = nl >> 63
				}
			} else {
				px := kernel.prefix_xor(PASS_FLOOR, q)
				read_quoted_block(&r, src, base, px, 0, nl, false)
			}
		}
		if r.seam >= 0 {
			return r.seam
		}
	}
	return n
}
