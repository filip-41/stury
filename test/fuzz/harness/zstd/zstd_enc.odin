package fuzz_zstd

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:unicode/utf8"
import fc "fuzz:harness/common"
import "stury:lib/base/encoding"
import "stury:lib/base/zstd"

// Engine-free minimal-counter harness: Pure-Odin RFC 8878 Zstandard + character encoding.

@(private = "file")
check_zstd_roundtrip :: proc(src, comp: []u8, dict: ^zstd.Dictionary, label: string, alloc: runtime.Allocator) {
	ropts := zstd.Options{max_output_size = u64(len(src)) + 64, max_window_size = 4 * 1024 * 1024, dict = dict}
	dec, derr := zstd.decompress(comp, ropts, alloc)
	if derr != .None {
		if derr == .Out_Of_Memory {
			return
		}
		fc.fuzz_abort("%s round-trip decompress failed: %v (len=%d)", label, derr, len(src))
	}
	defer delete(dec, alloc)
	if !bytes.equal(src, dec) {
		fc.fuzz_abort("%s round-trip data corruption (in=%d, out=%d)", label, len(src), len(dec))
	}
}

@(export)
stury_fuzz_zstd :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "zstd", run_zstd)
}

@(private = "file")
run_zstd :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	mode := flags & 0x03
	max_out := u64(256 * 1024)
	if (flags & 0x80) != 0 {
		// Allows testing max_output_size == 0 with enforce_output_limit == true.
		max_out = u64(int(flags & 0x1F) * 128)
	}
	dopts := zstd.Options{
		max_output_size      = max_out,
		max_window_size      = 1024 * 1024,
		max_ratio            = 64 if (flags & 0x40) != 0 else 0,
		enforce_output_limit = true,
	}

	switch mode {
	case 0:
		src := fc.cursor_rest(cur)
		if len(src) > 16384 {
			return
		}
		out1, err1 := zstd.decompress(src, dopts, alloc)
		defer if err1 == .None {
			delete(out1, alloc)
		}
		if err1 == .None && u64(len(out1)) > max_out {
			fc.fuzz_abort("zstd.decompress exceeded max_output_size (%d > %d)", len(out1), max_out)
		}
		// Skip reusable decoder allocation on trivial magic misses most of the time.
		if err1 == .Bad_Magic && (flags & 0x04) == 0 {
			return
		}

		dec, ierr := zstd.decoder_init(alloc)
		if ierr != .None {
			return
		}
		defer zstd.decoder_destroy(&dec)
		buf := make([dynamic]u8, alloc)
		defer delete(buf)
		err2 := zstd.decoder_decompress_into(&dec, &buf, src, dopts)
		if err1 == .None && err2 == .None {
			if !bytes.equal(out1, buf[:]) {
				fc.fuzz_abort("zstd: one-shot vs reusable decoder output mismatch")
			}
		} else if (err1 == .None) != (err2 == .None) && err1 != .Out_Of_Memory && err2 != .Out_Of_Memory {
			fc.fuzz_abort("zstd: one-shot err=%v vs reusable err=%v mismatch", err1, err2)
		}

	case 1:
		src := fc.cursor_rest(cur)
		if len(src) > 16384 {
			return
		}
		max_lvl := 9 if len(src) <= 4096 else 5
		copts := zstd.Compress_Options{
			level      = 1 + int(int(flags >> 2) % max_lvl),
			checksum   = (flags & 0x20) != 0,
			window_log = u8(10 + ((flags >> 3) & 0x07)),
		}
		comp, cerr := zstd.compress(src, copts, alloc)
		if cerr != .None {
			if cerr == .Out_Of_Memory {
				return
			}
			fc.fuzz_abort("zstd.compress failed unexpectedly: %v", cerr)
		}
		defer delete(comp, alloc)
		check_zstd_roundtrip(src, comp, nil, "zstd", alloc)

	case 2:
		// Binary-safe 2-byte length prefix so formatted dicts with 0x00 bytes are never truncated.
		dict_bytes, payload := fc.cursor_split_len(cur)
		if len(dict_bytes) > 16384 || len(payload) > 16384 {
			return
		}
		dict, perr := zstd.dict_parse(dict_bytes, alloc)
		if perr != .None {
			return
		}
		defer zstd.dict_destroy(dict)

		dopts_d := dopts
		dopts_d.dict = dict
		if raw_dec, derr := zstd.decompress(payload, dopts_d, alloc); derr == .None {
			if u64(len(raw_dec)) > max_out {
				delete(raw_dec, alloc)
				fc.fuzz_abort("zstd dict decompress exceeded max_output_size")
			}
			delete(raw_dec, alloc)
		}

		copts := zstd.Compress_Options{
			level    = 1 + int((flags >> 2) % 5),
			checksum = (flags & 0x20) != 0,
			dict     = dict,
		}
		comp, cerr := zstd.compress(payload, copts, alloc)
		if cerr != .None {
			if cerr == .Out_Of_Memory {
				return
			}
			fc.fuzz_abort("zstd dict compress failed: %v", cerr)
		}
		defer delete(comp, alloc)
		check_zstd_roundtrip(payload, comp, dict, "zstd dict", alloc)

	case 3:
		chunk_step, ok := fc.cursor_u8(cur)
		if !ok {
			return
		}
		src := fc.cursor_rest(cur)
		if len(src) > 16384 {
			return
		}
		sink: bytes.Buffer
		bytes.buffer_init_allocator(&sink, 0, 0, alloc)
		defer bytes.buffer_destroy(&sink)

		sw: zstd.Stream_Writer
		copts := zstd.Compress_Options{
			level      = 1 + int((flags >> 2) % 5),
			checksum   = (flags & 0x20) != 0,
			window_log = 12,
		}
		if ierr := zstd.stream_writer_init(&sw, bytes.buffer_to_stream(&sink), copts, alloc); ierr != .None {
			return
		}
		defer zstd.stream_writer_destroy(&sw)

		step := max(1 + int(chunk_step), len(src) / 128)
		for pos := 0; pos < len(src); pos += step {
			end := min(pos + step, len(src))
			if _, werr := zstd.stream_writer_write(&sw, src[pos:end]); werr != nil {
				if sw.err == .Out_Of_Memory {
					return
				}
				fc.fuzz_abort("zstd stream_writer_write failed unexpectedly: io=%v, err=%v", werr, sw.err)
			}
		}
		if cerr := zstd.stream_writer_close(&sw); cerr != .None {
			if cerr == .Out_Of_Memory {
				return
			}
			fc.fuzz_abort("zstd stream_writer_close failed: %v", cerr)
		}
		check_zstd_roundtrip(src, bytes.buffer_to_bytes(&sink), nil, "zstd stream", alloc)
	}
}

@(export)
stury_fuzz_encoding :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "encoding", run_encoding)
}

@(private = "file")
run_encoding :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 2 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	flags2, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	if len(src) > 16384 {
		return
	}

	encs := [10]encoding.Encoding{
		.Auto, .Utf_8, .Utf_16, .Utf_16_Le, .Utf_16_Be,
		.Utf_32, .Utf_32_Le, .Utf_32_Be, .Latin1, .Windows_1252,
	}
	enc := encs[flags % 10]
	max_out := u64(128 * 1024)
	if (flags & 0x80) != 0 {
		max_out = u64(int(flags2 & 0x0F) * 16)
	}
	opts := encoding.Options{
		max_output_bytes = max_out,
		replace_invalid  = (flags & 0x10) != 0,
		keep_bom         = (flags & 0x20) != 0,
	}

	out, _, owned, err := encoding.transcode_to_utf8(src, enc, opts, alloc)
	defer if owned {
		delete(out, alloc)
	}
	if err.kind != .None {
		return
	}
	if max_out > 0 && u64(len(out)) > max_out {
		fc.fuzz_abort("encoding(%v): output exceeded max_output_bytes (%d > %d)", enc, len(out), max_out)
	}
	if !utf8.valid_string(string(out)) {
		fc.fuzz_abort("encoding(%v): transcode_to_utf8 returned invalid UTF-8", enc)
	}

	if len(out) <= 8192 {
		rt_encs := [4]encoding.Encoding{.Utf_16_Le, .Utf_16_Be, .Utf_32_Le, .Utf_32_Be}
		rt := rt_encs[(flags2 >> 4) & 0x03]
		with_bom := (flags2 & 0x40) != 0
		encoded, eerr := encoding.transcode_from_utf8(out, rt, with_bom, alloc)
		if eerr.kind != .None {
			if eerr.kind == .Out_Of_Memory {
				return
			}
			fc.fuzz_abort("encoding(%v): transcode_from_utf8 failed on valid UTF-8: %v", rt, eerr)
		}
		defer delete(encoded, alloc)
		back, _, b_owned, berr := encoding.transcode_to_utf8(encoded, rt, encoding.Options{keep_bom = false}, alloc)
		if berr.kind != .None {
			if berr.kind == .Out_Of_Memory {
				return
			}
			fc.fuzz_abort("encoding(%v): round-trip decode failed: %v", rt, berr)
		}
		defer if b_owned {
			delete(back, alloc)
		}
		want := out
		if !with_bom && len(want) >= 3 && want[0] == 0xEF && want[1] == 0xBB && want[2] == 0xBF {
			want = want[3:]
		}
		if !bytes.equal(want, back) {
			fc.fuzz_abort("encoding(%v): UTF-8 round-trip mismatch (want=%d, got=%d)", rt, len(want), len(back))
		}
	}
}
