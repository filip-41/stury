package dsv

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/typed"

// Builds a long delimited text on the threads of a `tape.Runner`. The text is cut into chunks, each starting one past
// an LF. That LF ends a line or, in CSV, lies inside a quoted cell that goes on. A chunk is read in one pass from both
// places: the prefix XOR of its quotes is the same for both, and only the side of it that lies inside quotes differs.
// Each reading carries the pass's block state (the open quoted cell, the separator or closing quote before a block, an
// open comment line) and finds the chunk's seam, one past the LF that ends the first record whose line starts in the
// chunk. Then, in text order, each chunk starts in the place the chunk before it ends in, which selects its reading.
// A walk from a seam starts inside the root's array between two records, with no comment line held, and is given the
// width of the first record, as a single walk is at that point. The text between two seams is walked into a segment of
// its own. The segments are joined (`build.parts_build`) into the document a single walk builds, and the header is
// stored in its table as a single walk stores it.
//
// A reading agrees with the pass over any text the pass accepts, so the first part in text order whose walk faults
// gives the fault a single walk gives. A part whose walk ends other than between two records, or a text with no seam
// past its header, is built on one thread. A build under `Budget.memory` counts the blocks its parts take. If a block
// is refused, the text is built on one thread and the refusal of that build is the answer. The parts may fit a budget a
// single build is refused, as they size their rooms by the plan.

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
Chunk :: struct {
	lo, hi: int,
	runs:   [Place]Reading,
}

@(private)
Chunk_Job :: struct {
	src:    []u8,
	chunks: []Chunk,
	p:      Pass_Options,
}

// Shared by every part's walk: the pass options, the width of the first record, and the header's keys, which the first
// part's walk fills. A part past the first gives each cell a key of no bytes, which the table hook drops. `widest`
// holds the most cells a record of each part had.
@(private)
Part_Data :: struct {
	p:      Pass_Options,
	width:  int,
	keys:   []tape.Token,
	blank:  []tape.Token,
	widest: []int,
}

// The containers open at a seam: the root's array.
@(private, rodata)
SEAM_OPENS := [1]tape.Kind{.Array}

// `validate` on the threads of `opts.runner`, else on the calling thread.
@(private)
validate_parallel :: #force_no_inline proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> tape.Error {
	err, done := validate_parts(src, S, opts, caller)
	if done {
		return err
	}
	one := opts
	one.runner = nil
	return validate_walk(src, S, false, one, caller)
}

@(private)
part_astray :: #force_inline proc "contextless" (end: bool, r: hook.Walk_Result, held, rec_lo, part_end: int) -> bool {
	return !end && (u8(r) == u8(tape.Fault_Kind.Truncated) || u8(r) == 0 && (held != 0 || rec_lo != part_end))
}

@(private)
first_record_head :: proc "contextless" (src: []u8, $S: Spec, p: Pass_Options) -> (start: int, head: Record_Scan, ok: bool) {
	start = int(text_start(src, 0))
	first := record_start(src, start, p.comment)
	if first >= len(src) {
		return 0, {}, false
	}
	return start, scan_record(src, first, 0, S, p.delim), true
}

// Validates `src` in parts on the threads of `opts.runner`, returning `done` false to fall back to one thread.
@(private)
validate_parts :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (err: tape.Error, done: bool) {
	if e := tape.options_refused(&FORMATS[S], opts); e != nil {
		return e, true
	}
	if !tape.validate_dups(&FORMATS[S], opts) {
		return tape.Bad_Option{"dups"}, true
	}
	m: hook.Read_Budget
	allocator := hook.read_budget(&m, opts, caller)
	p := options_resolved(S, opts)
	start, head, ok := first_record_head(src, S, p)
	if !ok {
		return nil, false
	}
	parts, planned := plan_dsv_parts(src, start, head.line_end + 1, head.cells + 1 if !p.no_header else 0, S, p, opts.runner, allocator)
	defer delete(parts, allocator)
	if !planned || len(parts) < 2 {
		return nil, false
	}
	Ctx :: struct {
		p:     Pass_Options,
		width: int,
	}
	walk :: proc(src: []u8, parts: []build.Part, k: int, _: Options, data: rawptr) {
		c := (^Ctx)(data)
		part := &parts[k]
		w: Pass(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
		none: hook.No_Hooks
		regs: hook.Regs
		pass_start(&w, part.to, &none, c.p, 0)
		w.p = c.p
		if k == 0 {
			w.in_header = !c.p.no_header
		} else {
			w.opened, w.width = true, c.width
		}
		end := k == len(parts) - 1
		w.unclosed = !end
		r := run(&w, src[:part.to], u64(part.from), c.p, &regs, hook.no_hook)
		part.astray = part_astray(end, r, w.held, w.rec_lo, part.to)
		part.close, part.err, _ = hook.walk_error(r, &RULES)
	}
	ctx := Ctx{p = p, width = head.cells}
	return build.parts_validate(src, parts, opts, &ctx, walk)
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

// Plans record-boundary parts of `src` from `start`, with all seams past `head_end`. For non-CSV specs every LF ends
// a record so no quote-tracking chunk scan is needed; CSV scans chunks in parallel from both quote states.
@(private)
plan_dsv_parts :: proc(src: []u8, start, head_end, header: int, $S: Spec, p: Pass_Options, runner: ^tape.Runner, allocator: runtime.Allocator) -> (parts: []build.Part, ok: bool) {
	want := dsv_chunk_count(runner, len(src) - start, 12)
	if want < 2 {
		return nil, false
	}
	chunks_buf: [tape.MAX_RECORD_CHUNKS]Chunk = ---
	chunks: []Chunk
	heap := false
	if want <= len(chunks_buf) {
		chunks = chunks_buf[:want]
	} else {
		cerr: runtime.Allocator_Error
		chunks, cerr = make([]Chunk, want, allocator)
		if cerr != nil || raw_data(chunks) == nil {
			return nil, false
		}
		heap = true
	}
	defer if heap {
		delete(chunks, allocator)
	}
	when S == .Csv {
		scan_csv_chunks_into(src, start, S, p, runner, chunks, false)
		parts = seam_plan(src, chunks, head_end, header, allocator)
		return parts, len(parts) >= 2
	} else {
		cut_chunks(src, start, chunks)
		list, lerr := make([dynamic]build.Part, 0, len(chunks) + 1, allocator)
		if lerr != nil {
			return nil, false
		}
		if _, err := append(&list, build.Part{from = 0, levels = 2}); err != nil {
			delete(list)
			return nil, false
		}
		for c, k in chunks {
			if k > 0 && c.lo > head_end && c.lo > list[len(list) - 1].from && c.lo < len(src) {
				list[len(list) - 1].to = c.lo
				if _, err := append(&list, build.Part{from = c.lo, opens = SEAM_OPENS[:], levels = 2}); err != nil {
					delete(list)
					return nil, false
				}
			}
		}
		list[len(list) - 1].to = len(src)
		shrink(&list)
		return list[:], len(list) >= 2
	}
}

// Plans record-boundary chunks over `src[lo:]` on `runner` without splitting multi-line quoted CSV cells.
// Returns the number of chunks written into `chunks` (< 2 means caller should process serially).
// When `partial` is true (`src` is a prefix window of a larger input) and CSV ends inside a quoted cell,
// omits the trailing open chunk so the next wave resumes cleanly from the last verified seam.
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
			want = dsv_chunk_count(runner, rem, 12)
		}
		want = min(want, len(chunks))
		if want < 2 {
			return 0
		}
		chunks_buf: [tape.MAX_RECORD_CHUNKS]Chunk = ---
		raw: []Chunk
		heap := false
		if want <= len(chunks_buf) {
			raw = chunks_buf[:want]
		} else {
			cerr: runtime.Allocator_Error
			raw, cerr = make([]Chunk, want, allocator)
			if cerr != nil || raw_data(raw) == nil {
				return 0
			}
			heap = true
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

// `build` on the threads of `opts.runner`, else on the calling thread.
@(private)
build_parallel :: #force_no_inline proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	doc, err, built := build_parts(src, S, opts, caller)
	if built {
		return doc, err
	}
	one := opts
	one.runner = nil
	return build_as(src, S, one, caller)
}

// Builds `src` in parts and returns its document and error, or `built` false for a text built on one thread.
@(private)
build_parts :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (doc: tape.Document, err: tape.Error, built: bool) {
	m: hook.Read_Budget
	allocator := hook.read_budget(&m, opts, caller)
	p := options_resolved(S, opts)
	start, head, ok := first_record_head(src, S, p)
	if !ok {
		return {}, nil, false
	}
	want := dsv_chunk_count(opts.runner, len(src) - start, 10)
	if want < 2 {
		return {}, nil, false
	}
	chunks_buf: [tape.MAX_RECORD_CHUNKS]Chunk = ---
	chunks: []Chunk
	heap := false
	if want <= len(chunks_buf) {
		chunks = chunks_buf[:want]
	} else {
		cerr: runtime.Allocator_Error
		chunks, cerr = make([]Chunk, want, allocator)
		if cerr != nil || raw_data(chunks) == nil {
			return {}, nil, false
		}
		heap = true
	}
	defer if heap {
		delete(chunks, allocator)
	}
	scan_csv_chunks_into(src, start, S, p, opts.runner, chunks, true)
	parts := seam_plan(src, chunks, head.line_end + 1 if !p.no_header else 0, head.cells + 1 if !p.no_header else 0, allocator)
	defer delete(parts, allocator)
	if len(parts) < 2 {
		return {}, nil, false
	}
	count := 0 if p.no_header else head.cells
	keys, kerr := make([]tape.Token, 2 * count, allocator)
	if kerr != nil || count > 0 && raw_data(keys) == nil {
		return {}, nil, false
	}
	defer delete(keys, allocator)
	widest, werr := make([]int, len(parts), allocator)
	if werr != nil || raw_data(widest) == nil {
		return {}, nil, false
	}
	defer delete(widest, allocator)
	data := Part_Data{p = p, width = head.cells, keys = keys[:count], blank = keys[count:], widest = widest}
	walk :: proc(src: []u8, parts: []build.Part, k: int, s: ^build.Segment, opts: Options, data: rawptr) {
		d := (^Part_Data)(data)
		p := &parts[k]
		r: hook.Walk_Result
		from := 0 if k == 0 else p.from
		pkeys := d.keys if k == 0 else d.blank
		width := 0 if k == 0 else d.width
		r, d.widest[k], p.tolerated, p.astray = walk_part(src[:p.to], S, d.p, &s.b, &s.regs, from, pkeys, width, k == len(parts) - 1)
		p.close, p.err, _ = hook.walk_error(r, &RULES)
	}
	finish :: proc(doc: ^tape.Document, segs: []build.Segment, opts: Options, data: rawptr) -> tape.Error {
		d := (^Part_Data)(data)
		wide := 0
		for w in d.widest {
			wide = max(wide, w)
		}
		return attach_and_finish_table(doc, d.keys, wide, opts)
	}
	doc, err, built = build.parts_build(src, &FORMATS[S], &RULES, parts, opts, 0, allocator, caller, walk, finish, &data)
	err = repeat_first(err, src, S, p, data.keys, opts, allocator)
	return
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
@(private)
read_chunk :: #force_inline proc "contextless" (src: []u8, c: ^Chunk, $S: Spec, p: Pass_Options, both: bool, $COUNT: bool) {
	when ODIN_ARCH == .amd64 {
		if kernel.tier() == .V3 {
			read_chunk_v3(src, c, S, p, both, COUNT)
			return
		}
	}
	read_chunk_floor(src, c, S, p, both, COUNT)
}

@(private, enable_target_feature = PASS_FLOOR_FEATURES)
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

@(private)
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
@(private)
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

// Plans the parts of the text from the chunks' readings, taking in text order the reading that each chunk's place
// selects, from the first chunk's start at a line. A part ends at a seam past `head_end`, so the first part holds the
// header and a record past it, which tells the comment lines before the header apart from the root's foot. The
// header's line makes no row and counts as `header` nodes.
@(private)
seam_plan :: proc(src: []u8, chunks: []Chunk, head_end, header: int, allocator: runtime.Allocator) -> []build.Part {
	parts, perr := make([dynamic]build.Part, 0, len(chunks) + 1, allocator)
	if perr != nil {
		return nil
	}
	// The root node, and two levels per part, the root's and a record's. A part that plans more nodes than it stores
	// has every part after it moved down when they are joined.
	if _, err := append(&parts, build.Part{nodes = 1 - header, levels = 2}); err != nil {
		delete(parts)
		return nil
	}
	place := Place.Line
	for &c, k in chunks {
		r := &c.runs[place]
		part := &parts[len(parts) - 1]
		part.nodes += r.pre.nodes
		part.comments += r.pre.comments
		if k > 0 && r.seam > head_end {
			part.to = r.seam
			if _, err := append(&parts, build.Part{from = r.seam, opens = SEAM_OPENS[:], levels = 2}); err != nil {
				delete(parts)
				return nil
			}
			part = &parts[len(parts) - 1]
		}
		part.nodes += r.post.nodes
		part.comments += r.post.comments
		place = .Quoted if r.in_quote != 0 else .Line
	}
	// The last record may end at the text's end with no LF.
	last := &parts[len(parts) - 1]
	last.to = len(src)
	last.nodes += 2
	// Shrunk to its length so that the caller's `delete` of the slice frees the whole block.
	shrink(&parts)
	return parts[:]
}

// Walks the part of a text `src` from `from`, a seam or the text's start, to its end, for the builder `h` from its
// registers `regs`. A part past the first starts inside the root's array with `width` the records' width. Each cell's
// key comes from `keys`, which the first part fills with the header's keys. A part before the last, which does not
// `end` the text, gives no `End` of the root. Returns the walk's result, the most cells a record had, whether the walk
// used a tolerance, and whether a part before the last ended other than between two records with no comment line
// held, which a seam the plan misread gives.
@(private)
walk_part :: proc "contextless" (src: []u8, $S: Spec, p: Pass_Options, h: ^build.Builder, regs: ^hook.Regs, from: int, keys: []tape.Token, width: int, end: bool) -> (r: hook.Walk_Result, widest: int, tolerated, astray: bool) {
	w: Pass(S, build.Rows_Builder, false, build.BUILDER_CAPS + {.Unkeyed})
	pass_start(&w, len(src), build.rows_of(h), p, 0)
	w.p, w.keys, w.width, w.in_header = p, keys, width, !p.no_header && from == 0
	w.opened, w.unclosed = from > 0, !end
	r = run(&w, src, u64(from), p, regs, build.builder_hook_rows)
	return r, w.widest, w.tolerated, part_astray(end, r, w.held, w.rec_lo, len(src))
}

// Parallel typed unmarshal of a delimited text into a slice or dynamic array of rows.
@(private)
unmarshal_parallel :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, $S: Spec, read: Unmarshal_Options, opts: Options, caller: runtime.Allocator) -> bool {
	if !typed.parallel_list_ready(target, T, &FORMATS[S], TAG, opts, read, caller) {
		return false
	}
	p := options_resolved(S, opts)
	start, head, ok := first_record_head(src, S, p)
	if !ok {
		return false
	}
	mb: hook.Memory_Budget
	scratch := hook.scratch(opts, caller, &mb)
	frame: [FRAME_KEYS]tape.Token = ---
	keys: []tape.Token
	data_start := u64(start)
	if !p.no_header {
		ctx := context
		kerr: tape.Error
		if keys, kerr = header_keys(head.cells, frame[:], scratch, &ctx); kerr != nil {
			return false
		}
		hi := min(head.line_end + 1, len(src))
		if walk_header(src[:hi], S, p, keys) != nil {
			if len(keys) > len(frame) {
				delete(keys, scratch)
			}
			return false
		}
		data_start = u64(hi)
	}
	defer if len(keys) > len(frame) {
		delete(keys, scratch)
	}
	raw_chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk
	nc := plan_dsv_records_chunks(src, data_start, S, p, opts.runner, raw_chunks[:], scratch)
	if nc < 2 || mb.refused {
		return false
	}
	parts: [typed.MAX_PARALLEL_PARTS]typed.Parallel_Part
	for k in 0 ..< nc {
		parts[k] = {from = int(raw_chunks[k].lo), to = int(raw_chunks[k].hi)}
	}
	Typed_Data :: struct {
		src:     []u8,
		p:       Pass_Options,
		keys:    []tape.Token,
		width:   int,
		n_parts: int,
	}
	walk_part_typed :: proc(k: int, part: typed.Parallel_Part, hk: ^typed.Cells_Reader, regs: ^hook.Regs, data: rawptr) -> typed.Part_Result {
		d := (^Typed_Data)(data)
		C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(typed.Cells_Reader, hook.PROTOCOL_FIELD), 0)
		w: Pass(S, typed.Cells_Reader, false, C)
		pass_start(&w, part.to, hk, d.p, 0)
		w.p, w.keys, w.width = d.p, d.keys, d.width
		w.in_header, w.opened, w.unclosed = false, true, k != d.n_parts - 1
		cells: [hook.COLUMN_BITS]tape.Token = ---
		hk.replay.fixed, hk.replay.cells = .Ragged not_in d.p.tolerate, cells[:]
		r: hook.Walk_Result
		if hk.alike && len(w.keys) >= MASKED_WIDTH {
			r = run((^Pass(S, typed.Cells_Reader, false, C + MASK_COLUMNS))(&w), d.src[:part.to], u64(part.from), d.p, regs, cells_reader_hook)
		} else {
			r = run(&w, d.src[:part.to], u64(part.from), d.p, regs, cells_reader_hook)
		}
		hk.replay.cells = nil
		_, err, _ := hook.walk_error(r, &RULES)
		return {err = err, astray = part_astray(k == d.n_parts - 1, r, w.held, w.rec_lo, part.to)}
	}
	td := Typed_Data{src = src, p = p, keys = keys, width = head.cells, n_parts = nc}
	return typed.read_parallel_list(src, target, T, &FORMATS[S], &RULES, TAG, opts, read, caller, parts[:nc], typed.Cells_Reader, walk_part_typed, &td, mb.held)
}
