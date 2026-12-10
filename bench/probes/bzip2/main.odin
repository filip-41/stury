package bzip2_probe

import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:lib/base/bzip2"

// Self-contained probe for `stury:lib/base/bzip2`: one-shot `decompress` and
// reusable-buffer `decompress_into` over concatenated multi-stream bzip2 payloads.

MULTI_STREAM_COPIES :: 12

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
build_multistream :: proc(base: []u8, copies: int) -> []u8 {
	out := make([]u8, len(base) * copies)
	for i in 0 ..< copies {
		copy(out[i * len(base):], base)
	}
	return out
}

Decompress_Case :: struct {
	src:      []u8,
	want_len: int,
}

@(private = "file")
bench_decompress :: proc(c: ^Decompress_Case) -> u64 {
	out, err := bzip2.decompress(c.src, {}, context.allocator)
	if err != .None || len(out) != c.want_len {
		probe_fail("bzip2 probe: decompress failed: err=%v len=%d want=%d", err, len(out), c.want_len)
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_decompress :: proc(c: ^Decompress_Case) -> string {
	out, err := bzip2.decompress(c.src, {}, context.allocator)
	if err != .None {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d hash=%016x", len(out), fnv1a(out))
}

Reuse_Case :: struct {
	src:      []u8,
	want_len: int,
	dst:      [dynamic]u8,
}

@(private = "file")
bench_decompress_into :: proc(c: ^Reuse_Case) -> u64 {
	clear(&c.dst)
	err := bzip2.decompress_into(&c.dst, c.src, {}, context.allocator)
	if err != .None || len(c.dst) != c.want_len {
		probe_fail("bzip2 probe: decompress_into failed: err=%v len=%d want=%d", err, len(c.dst), c.want_len)
	}
	return bytes_checksum(c.dst[:])
}

@(private = "file")
parity_decompress_into :: proc(c: ^Reuse_Case) -> string {
	clear(&c.dst)
	err := bzip2.decompress_into(&c.dst, c.src, {}, context.allocator)
	if err != .None {
		return fmt.tprintf("err=%v", err)
	}
	return fmt.tprintf("bytes=%d hash=%016x", len(c.dst), fnv1a(c.dst[:]))
}

main :: proc() {
	if bench.selected("decompress_ndjson", "decompress_into_ndjson") {
		src := build_multistream(BZ2_NDJSON[:], MULTI_STREAM_COPIES)
		defer delete(src)
		want := BZ2_NDJSON_RAW_LEN * MULTI_STREAM_COPIES
		if bench.selected("decompress_ndjson") {
			c := Decompress_Case{src = src, want_len = want}
			bench.run_with("decompress_ndjson", want, &c, bench_decompress, parity_decompress)
		}
		if bench.selected("decompress_into_ndjson") {
			c := Reuse_Case{src = src, want_len = want}
			defer delete(c.dst)
			bench.run_with("decompress_into_ndjson", want, &c, bench_decompress_into, parity_decompress_into)
		}
	}

	if bench.selected("decompress_csv", "decompress_into_csv") {
		src := build_multistream(BZ2_CSV[:], MULTI_STREAM_COPIES)
		defer delete(src)
		want := BZ2_CSV_RAW_LEN * MULTI_STREAM_COPIES
		if bench.selected("decompress_csv") {
			c := Decompress_Case{src = src, want_len = want}
			bench.run_with("decompress_csv", want, &c, bench_decompress, parity_decompress)
		}
		if bench.selected("decompress_into_csv") {
			c := Reuse_Case{src = src, want_len = want}
			defer delete(c.dst)
			bench.run_with("decompress_into_csv", want, &c, bench_decompress_into, parity_decompress_into)
		}
	}
}
