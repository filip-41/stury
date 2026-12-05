package zstd_probe

import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:lib/base/zstd"

// Benchmark probe for `stury:lib/base/zstd`: one-shot and reusable-decoder multi-MB
// decompression over realistic JSON logs, CSV tables, and repetitive structural XML,
// plus reusable-decoder small-frame decompression (Parquet/Arrow page workload).

MULTI_FRAME_COPIES :: 16
SMALL_FRAME_COUNT :: 256

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
bytes_checksum :: proc "contextless" (b: []u8) -> u64 #no_bounds_check {
	if len(b) == 0 {
		return 1
	}
	return u64(len(b)) * 31 + u64(b[0]) * 17 + u64(b[len(b) / 2]) * 7 + u64(b[len(b) - 1]) + 1
}

@(private = "file")
fnv1a :: proc "contextless" (b: []u8) -> u64 #no_bounds_check {
	h := u64(14695981039346656037)
	for c in b {
		h = (h ~ u64(c)) * 1099511628211
	}
	return h
}

@(private = "file")
build_multiframe :: proc(base: []u8, copies: int) -> []u8 {
	out := make([]u8, len(base) * copies)
	for i in 0 ..< copies {
		copy(out[i * len(base):], base)
	}
	return out
}

// ---------------------------------------------------------------------------
// Group 1: Multi-MB One-Shot & Reusable Decoder Decompression
// ---------------------------------------------------------------------------

Decompress_Case :: struct {
	src:      []u8,
	want_len: int,
}

@(private = "file")
bench_decompress :: proc(c: ^Decompress_Case) -> u64 {
	out, err := zstd.decompress(c.src, {}, context.allocator)
	if err != .None || len(out) != c.want_len {
		probe_fail("zstd probe: decompress failed: err=%v len=%d want=%d", err, len(out), c.want_len)
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_decompress :: proc(c: ^Decompress_Case) -> string {
	out, err := zstd.decompress(c.src, {}, context.allocator)
	if err != .None {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d hash=%016x", len(out), fnv1a(out))
}

Reuse_Case :: struct {
	src:      []u8,
	want_len: int,
	dec:      zstd.Decoder,
	dst:      [dynamic]u8,
}

@(private = "file")
bench_decompress_reuse :: proc(c: ^Reuse_Case) -> u64 {
	clear(&c.dst)
	err := zstd.decoder_decompress_into(&c.dec, &c.dst, c.src)
	if err != .None || len(c.dst) != c.want_len {
		probe_fail("zstd probe: decoder_decompress_into failed: err=%v len=%d want=%d", err, len(c.dst), c.want_len)
	}
	return bytes_checksum(c.dst[:])
}

@(private = "file")
parity_decompress_reuse :: proc(c: ^Reuse_Case) -> string {
	clear(&c.dst)
	err := zstd.decoder_decompress_into(&c.dec, &c.dst, c.src)
	if err != .None {
		return fmt.tprintf("err=%v", err)
	}
	return fmt.tprintf("bytes=%d hash=%016x", len(c.dst), fnv1a(c.dst[:]))
}

// ---------------------------------------------------------------------------
// Group 2: Small-Frame Batch Decompression (Reusable Decoder)
// ---------------------------------------------------------------------------

Small_Frame :: struct {
	src:      []u8,
	want_len: int,
}

Small_Frames_Case :: struct {
	frames: [4]Small_Frame,
	count:  int,
	dec:    zstd.Decoder,
	dst:    [dynamic]u8,
}

@(private = "file")
bench_small_frames :: proc(c: ^Small_Frames_Case) -> u64 {
	acc := u64(1)
	for i in 0 ..< c.count {
		f := c.frames[i & 3]
		err := zstd.decoder_decompress_exact(&c.dec, f.src, f.want_len, &c.dst)
		if err != .None {
			probe_fail("zstd probe: small frame %d failed: %v", i, err)
		}
		acc = acc * 31 + bytes_checksum(c.dst[:])
	}
	return acc
}

@(private = "file")
parity_small_frames :: proc(c: ^Small_Frames_Case) -> string {
	total := 0
	h := u64(14695981039346656037)
	for i in 0 ..< c.count {
		f := c.frames[i & 3]
		err := zstd.decoder_decompress_exact(&c.dec, f.src, f.want_len, &c.dst)
		if err != .None {
			return fmt.tprintf("err=%v at=%d", err, i)
		}
		total += len(c.dst)
		h = (h ~ fnv1a(c.dst[:])) * 1099511628211
	}
	return fmt.tprintf("frames=%d bytes=%d hash=%016x", c.count, total, h)
}

// ---------------------------------------------------------------------------
// Entry Point
// ---------------------------------------------------------------------------

main :: proc() {
	if bench.selected("decompress_logs", "decompress_logs_reuse") {
		base := ZSTD_LOGS_BASE
		src := build_multiframe(base[:], MULTI_FRAME_COPIES)
		defer delete(src)
		want_len := ZSTD_LOGS_BASE_RAW_LEN * MULTI_FRAME_COPIES

		if bench.selected("decompress_logs") {
			c := Decompress_Case{src = src, want_len = want_len}
			bench.run_with("decompress_logs", want_len, &c, bench_decompress, parity_decompress)
		}
		if bench.selected("decompress_logs_reuse") {
			dec, derr := zstd.decoder_init(context.allocator)
			if derr != .None {
				probe_fail("zstd probe: decoder_init failed: %v", derr)
			}
			dst := make([dynamic]u8, 0, want_len)
			c := Reuse_Case{src = src, want_len = want_len, dec = dec, dst = dst}
			defer zstd.decoder_destroy(&c.dec)
			defer delete(c.dst)
			bench.run_with("decompress_logs_reuse", want_len, &c, bench_decompress_reuse, parity_decompress_reuse)
		}
	}

	if bench.selected("decompress_table") {
		base := ZSTD_TABLE_BASE
		src := build_multiframe(base[:], MULTI_FRAME_COPIES)
		defer delete(src)
		want_len := ZSTD_TABLE_BASE_RAW_LEN * MULTI_FRAME_COPIES
		c := Decompress_Case{src = src, want_len = want_len}
		bench.run_with("decompress_table", want_len, &c, bench_decompress, parity_decompress)
	}

	if bench.selected("decompress_structural") {
		base := ZSTD_STRUCT_BASE
		src := build_multiframe(base[:], MULTI_FRAME_COPIES)
		defer delete(src)
		want_len := ZSTD_STRUCT_BASE_RAW_LEN * MULTI_FRAME_COPIES
		c := Decompress_Case{src = src, want_len = want_len}
		bench.run_with("decompress_structural", want_len, &c, bench_decompress, parity_decompress)
	}

	if bench.selected("decompress_small_frames") {
		s0, s1, s2, s3 := ZSTD_SMALL_0, ZSTD_SMALL_1, ZSTD_SMALL_2, ZSTD_SMALL_3
		dec, derr := zstd.decoder_init(context.allocator)
		if derr != .None {
			probe_fail("zstd probe: decoder_init failed: %v", derr)
		}
		dst := make([dynamic]u8, 0, 8192)
		c := Small_Frames_Case{
			frames = {
				{src = s0[:], want_len = ZSTD_SMALL_0_RAW_LEN},
				{src = s1[:], want_len = ZSTD_SMALL_1_RAW_LEN},
				{src = s2[:], want_len = ZSTD_SMALL_2_RAW_LEN},
				{src = s3[:], want_len = ZSTD_SMALL_3_RAW_LEN},
			},
			count = SMALL_FRAME_COUNT,
			dec = dec,
			dst = dst,
		}
		defer zstd.decoder_destroy(&c.dec)
		defer delete(c.dst)
		total_raw := (ZSTD_SMALL_0_RAW_LEN + ZSTD_SMALL_1_RAW_LEN + ZSTD_SMALL_2_RAW_LEN + ZSTD_SMALL_3_RAW_LEN) * (SMALL_FRAME_COUNT / 4)
		bench.run_with("decompress_small_frames", total_raw, &c, bench_small_frames, parity_small_frames)
	}
}
