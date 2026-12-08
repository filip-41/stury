package tape_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(test)
chunk_count_and_parallel_thresholds :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Threshold invariants: non-negative and PARALLEL_RECORDS_FROM == min(PARALLEL_FROM, 1 << 17).
	testing.expect(t, tape.PARALLEL_FROM >= 0)
	testing.expect(t, tape.PARALLEL_RECORDS_FROM >= 0)
	testing.expect_value(t, tape.PARALLEL_RECORDS_FROM, min(tape.PARALLEL_FROM, 1 << 17))

	// Nil runner, <= 0 threads, and <= 0 bytes all return 0.
	testing.expect_value(t, tape.chunk_count(nil, 1 << 24), 0)
	r0 := tape.Runner{threads = 0}
	testing.expect_value(t, tape.chunk_count(&r0, 1 << 24), 0)
	rneg := tape.Runner{threads = -3}
	testing.expect_value(t, tape.chunk_count(&rneg, 1 << 24), 0)
	rmin := tape.Runner{threads = min(int)}
	testing.expect_value(t, tape.chunk_count(&rmin, 1 << 24), 0)
	r4 := tape.Runner{threads = 4}
	testing.expect_value(t, tape.chunk_count(&r4, 0), 0)
	testing.expect_value(t, tape.chunk_count(&r4, -100), 0)

	// Huge thread count must not overflow signed `int` (on 64-bit or wasm32).
	unit := max(tape.PARALLEL_FROM / 16, 1)
	rhuge := tape.Runner{threads = max(int)}
	testing.expect_value(t, tape.chunk_count(&rhuge, unit * 10), 10)
	rhalf := tape.Runner{threads = max(int) / 2}
	testing.expect_value(t, tape.chunk_count(&rhalf, unit * 7), 7)

	// Normal cap: min((threads + 1) * 4, n / max(PARALLEL_FROM / 16, 1)).
	testing.expect_value(t, tape.chunk_count(&r4, unit * 3), 3)
	testing.expect_value(t, tape.chunk_count(&r4, unit * 100), 20)
}

@(test)
cut_delim_chunks_boundaries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	unit := max(tape.PARALLEL_FROM / 16, 1)
	r := tape.Runner{threads = 3}
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk

	// Empty input, pos >= len(src), len(chunks) < 2, nil/0-thread runner all return 0.
	testing.expect_value(t, tape.cut_delim_chunks(nil, 0, '\n', &r, chunks[:]), 0)
	testing.expect_value(t, tape.cut_delim_chunks([]u8{}, 0, '\n', &r, chunks[:]), 0)
	small := transmute([]u8)string("a\nb\nc\n")
	testing.expect_value(t, tape.cut_delim_chunks(small, u64(len(small)), '\n', &r, chunks[:]), 0)
	testing.expect_value(t, tape.cut_delim_chunks(small, u64(len(small) + 5), '\n', &r, chunks[:]), 0)
	testing.expect_value(t, tape.cut_delim_chunks(small, 0, '\n', &r, chunks[:0]), 0)
	testing.expect_value(t, tape.cut_delim_chunks(small, 0, '\n', &r, chunks[:1]), 0)
	testing.expect_value(t, tape.cut_delim_chunks(small, 0, '\n', nil, chunks[:]), 0)
	r0 := tape.Runner{threads = 0}
	testing.expect_value(t, tape.cut_delim_chunks(small, 0, '\n', &r0, chunks[:]), 0)

	// Single chunk when input has no delimiter or only a single trailing delimiter.
	no_delim := make([]u8, max(unit * 4, 256), context.allocator)
	defer delete(no_delim, context.allocator)
	for &b in no_delim {
		b = 'a'
	}
	nc_none := tape.cut_delim_chunks(no_delim, 0, '\n', &r, chunks[:])
	testing.expect(t, nc_none <= 1)
	no_delim[len(no_delim) - 1] = '\n'
	nc_trail := tape.cut_delim_chunks(no_delim, 0, '\n', &r, chunks[:])
	testing.expect(t, nc_trail <= 1)

	// Delimiter at start and end, with non-zero start offset (e.g. BOM).
	verify_chunks :: proc(t: ^testing.T, src: []u8, pos: u64, delim: u8, cs: []tape.Record_Chunk) {
		testing.expect(t, len(cs) >= 2)
		testing.expect_value(t, cs[0].lo, pos)
		for c, k in cs {
			testing.expect(t, c.lo < c.hi)
			testing.expect_value(t, c.end_pos, c.hi)
			if k > 0 {
				testing.expect_value(t, c.lo, cs[k - 1].hi)
				testing.expect_value(t, src[c.lo - 1], delim)
			}
		}
		testing.expect_value(t, cs[len(cs) - 1].hi, u64(len(src)))
	}

	lines_buf := make([dynamic]u8, context.allocator)
	defer delete(lines_buf)
	append(&lines_buf, "\xef\xbb\xbf\n") // UTF-8 BOM + leading LF
	target_len := max(unit * 6, 512)
	for len(lines_buf) < target_len {
		append(&lines_buf, "{\"id\":1}\n")
	}
	nc_lines := tape.cut_delim_chunks(lines_buf[:], 3, '\n', &r, chunks[:])
	verify_chunks(t, lines_buf[:], 3, '\n', chunks[:nc_lines])

	// CRLF lines: cutting at '\n' must never split a '\r\n' pair.
	crlf_buf := make([dynamic]u8, context.allocator)
	defer delete(crlf_buf)
	for len(crlf_buf) < target_len {
		append(&crlf_buf, "a,b,c\r\n")
	}
	nc_crlf := tape.cut_delim_chunks(crlf_buf[:], 0, '\n', &r, chunks[:])
	verify_chunks(t, crlf_buf[:], 0, '\n', chunks[:nc_crlf])
	for c in chunks[:nc_crlf] {
		testing.expect_value(t, crlf_buf[c.hi - 2], u8('\r'))
		testing.expect_value(t, crlf_buf[c.hi - 1], u8('\n'))
	}

	// RFC 7464 RS (0x1E) framing: every chunk past the first starts immediately after 0x1E.
	seq_buf := make([dynamic]u8, context.allocator)
	defer delete(seq_buf)
	for len(seq_buf) < target_len {
		append(&seq_buf, "\x1e{\"v\":42}\n")
	}
	nc_seq := tape.cut_delim_chunks(seq_buf[:], 0, 0x1e, &r, chunks[:])
	verify_chunks(t, seq_buf[:], 0, 0x1e, chunks[:nc_seq])

	// Caller slice larger than MAX_RECORD_CHUNKS is bounded safely by len(chunks) and stays contiguous.
	wide_cap :: tape.MAX_RECORD_CHUNKS + 24
	wide_chunks := make([]tape.Record_Chunk, wide_cap, context.allocator)
	defer delete(wide_chunks, context.allocator)
	wide_src := make([]u8, max(unit * (wide_cap + 4), wide_cap * 8), context.allocator)
	defer delete(wide_src, context.allocator)
	for i in 0 ..< len(wide_src) {
		wide_src[i] = '\n' if (i & 3) == 3 else 'x'
	}
	rmany := tape.Runner{threads = 64}
	nc_wide := tape.cut_delim_chunks(wide_src, 0, '\n', &rmany, wide_chunks)
	testing.expect(t, nc_wide > tape.MAX_RECORD_CHUNKS && nc_wide <= wide_cap)
	verify_chunks(t, wide_src, 0, '\n', wide_chunks[:nc_wide])
}

@(test)
records_window_end_and_path_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// records_window_end: nil Records and nil Pieces are safe no-ops.
	tape.records_window_end(nil)
	no_pieces := tape.Records{src = []u8{'a', 'b'}, pos = 1, at = .Open}
	tape.records_window_end(&no_pieces)

	// Start retains from 0; Open retains from pos; Done clears `more`.
	p := tape.Pieces{}
	r := tape.Records{src = []u8{'a', 'b', 'c', 'd'}, pos = 2, at = .Start, opts = {pieces = &p}}
	tape.records_window_end(&r)
	testing.expect(t, p.more && p.at == 4 && p.keep == 0)

	r.at = .Open
	tape.records_window_end(&r)
	testing.expect(t, p.more && p.at == 4 && p.keep == 2)

	r.at = .Done
	tape.records_window_end(&r)
	testing.expect(t, !p.more && p.at == 4 && p.keep == 2)

	// records_path_refused: framing, step variants, and duplicate policies.
	plain_fmt := tape.Format{name = "plain", dups = .Last}
	ahead_fmt := tape.Format{name = "ahead", dups = .Last, caps = {.Names_Ahead}}

	testing.expect_value(t, tape.records_path_refused(&plain_fmt, .Lines, nil, {dups = .All}), nil)
	ok_path := [2]tape.Step{tape.Name("items"), tape.Index(0)}
	testing.expect_value(t, tape.records_path_refused(&plain_fmt, .Elements, ok_path[:], {}), nil)
	testing.expect_value(t, tape.records_path_refused(&plain_fmt, .Members, ok_path[:], {dups = .First}), nil)
	testing.expect_value(t, tape.records_path_refused(&plain_fmt, .Lines, ok_path[:], {}), tape.Error(tape.Bad_Option{"path"}))
	testing.expect_value(t, tape.records_path_refused(&plain_fmt, .Seq, ok_path[:], {}), tape.Error(tape.Bad_Option{"path"}))
	testing.expect_value(t, tape.records_path_refused(&plain_fmt, .Concatenated, ok_path[:], {}), tape.Error(tape.Bad_Option{"path"}))

	bad_steps := [4]tape.Step{tape.Index(-1), tape.All{}, tape.Slice{lo = 0}, tape.Descend{}}
	for s in bad_steps {
		one := [1]tape.Step{s}
		testing.expect_value(t, tape.records_path_refused(&plain_fmt, .Elements, one[:], {}), tape.Error(tape.Bad_Option{"path"}))
	}

	testing.expect_value(t, tape.records_path_refused(&plain_fmt, .Elements, ok_path[:], {dups = .All}), tape.Error(tape.Bad_Option{"dups"}))
	testing.expect_value(t, tape.records_path_refused(&plain_fmt, .Elements, ok_path[:], {dups = .Refuse}), tape.Error(tape.Bad_Option{"dups"}))
	testing.expect_value(t, tape.records_path_refused(nil, .Elements, ok_path[:], {dups = .Refuse}), tape.Error(tape.Bad_Option{"dups"}))
	testing.expect_value(t, tape.records_path_refused(&ahead_fmt, .Elements, ok_path[:], {dups = .Refuse}), nil)
}

@(test)
record_block_and_bump_allocator_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// nil_allocator returns Out_Of_Memory cleanly instead of panicking.
	nil_rec := tape.Records{}
	defer tape.destroy_records(&nil_rec)
	nil_alloc := tape.record_block_batch(&nil_rec.block, mem.nil_allocator())
	_, nerr := runtime.mem_alloc(32, 8, nil_alloc)
	testing.expect_value(t, nerr, runtime.Allocator_Error.Out_Of_Memory)
	_, terr := runtime.mem_alloc_non_zeroed(32, 8, nil_alloc)
	testing.expect_value(t, terr, runtime.Allocator_Error.Out_Of_Memory)

	// Batch lifecycle, alignment > 64, size <= 0, small zeroing, resize, and outgrown coalescing.
	rec := tape.Records{}
	defer tape.destroy_records(&rec)
	alloc := tape.record_block_batch(&rec.block, context.allocator)

	// size <= 0 returns (nil, nil) without allocating.
	z0, z0err := runtime.mem_alloc_non_zeroed(0, 8, alloc)
	testing.expect(t, z0 == nil && z0err == nil)
	zn, znerr := runtime.mem_alloc_non_zeroed(-16, 8, alloc)
	testing.expect(t, zn == nil && znerr == nil)

	// Alignment > 64 (128-byte aligned allocation on fresh grow and in-chunk).
	a128, err128 := runtime.mem_alloc_non_zeroed(64, 128, alloc)
	testing.expect(t, err128 == nil && len(a128) == 64 && (uintptr(raw_data(a128)) & 127) == 0)
	b1, err1 := runtime.mem_alloc_non_zeroed(1, 1, alloc)
	testing.expect(t, err1 == nil && len(b1) == 1)
	b128, err2 := runtime.mem_alloc_non_zeroed(32, 128, alloc)
	testing.expect(t, err2 == nil && len(b128) == 32 && (uintptr(raw_data(b128)) & 127) == 0)

	// Small zeroing (1..256 B) overwrites dirty chunk memory cleanly.
	for sz in ([]int{1, 2, 3, 4, 7, 8, 15, 16, 31, 32, 63, 64, 127, 128, 255, 256}) {
		// Pre-dirty the next region of the chunk when room exists.
		if rec.block.used + sz <= len(rec.block.chunk) {
			for i in rec.block.used ..< rec.block.used + sz {
				rec.block.chunk[i] = 0xAA
			}
		}
		buf, aerr := runtime.mem_alloc(sz, 1, alloc)
		testing.expect(t, aerr == nil && len(buf) == sz)
		for b in buf {
			testing.expect_value(t, b, u8(0))
		}
	}

	// Non-zeroed alloc + in-place last-allocation resize (grow + shrink) + non-last realloc.
	r1, rerr := runtime.mem_alloc_non_zeroed(16, 8, alloc)
	testing.expect(t, rerr == nil && len(r1) == 16)
	for i in 0 ..< 16 {
		r1[i] = u8(i + 1)
	}
	r2, gerr := runtime.mem_resize(raw_data(r1), 16, 32, 8, alloc)
	testing.expect(t, gerr == nil && len(r2) == 32 && raw_data(r2) == raw_data(r1))
	for i in 0 ..< 16 {
		testing.expect_value(t, r2[i], u8(i + 1))
	}
	for i in 16 ..< 32 {
		testing.expect_value(t, r2[i], u8(0))
	}

	// Allocate another block so r2 is no longer `last`, then grow r2 (must copy into fresh space).
	_, _ = runtime.mem_alloc_non_zeroed(16, 8, alloc)
	r3, cerr := runtime.mem_resize(raw_data(r2), 32, 64, 8, alloc)
	testing.expect(t, cerr == nil && len(r3) == 64 && raw_data(r3) != raw_data(r2))
	for i in 0 ..< 16 {
		testing.expect_value(t, r3[i], u8(i + 1))
	}
	for i in 32 ..< 64 {
		testing.expect_value(t, r3[i], u8(0))
	}

	// Outgrow the initial 64 KiB chunk, then reset batch to verify deferred coalescing.
	big, berr := runtime.mem_alloc_non_zeroed(80 * 1024, 16, alloc)
	testing.expect(t, berr == nil && len(big) == 80 * 1024)
	testing.expect(t, len(rec.block.outgrown) >= 1)

	alloc2 := tape.record_block_batch(&rec.block, context.allocator)
	testing.expect(t, rec.block.chunk == nil && rec.block.want >= 80 * 1024)
	small2, serr2 := runtime.mem_alloc(32, 8, alloc2)
	testing.expect(t, serr2 == nil && len(small2) == 32 && len(rec.block.chunk) >= 80 * 1024)

	// Query_Features reports supported modes cleanly.
	features: runtime.Allocator_Mode_Set
	_, qerr := alloc2.procedure(alloc2.data, .Query_Features, 0, 0, &features, 0)
	testing.expect(t, qerr == nil && .Alloc in features && .Alloc_Non_Zeroed in features && .Resize in features)
}
