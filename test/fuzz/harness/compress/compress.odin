package fuzz_compress

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:slice"
import fc "fuzz:harness/common"
import "stury:engine"
import "stury:lib/base/bzip2"

// Multi-codec decompression/compression (`bzip2`, `gzip`, `zlib`, `lz4`, `xz`, `zstd`),
// `engine.maybe_decompress`, and `engine.detect_format`.
@(export)
stury_fuzz_compress :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "compress", run_compress)
}

@(private = "file")
run_compress :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 2 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	flags2, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	if len(src) > 32768 {
		return
	}

	if (flags2 & 0x03) == 0 {
		_, _, _ = engine.detect_format(src)
	}

	max_out := u64(256 * 1024)
	if (flags & 0x80) != 0 {
		max_out = u64(int(flags2 & 0x1F) * 256)
	}
	dopts := engine.Decompress_Options{
		max_output = max_out,
		max_window = 1024 * 1024,
		max_ratio  = 64 if (flags & 0x40) != 0 else 0,
		force      = (flags & 0x20) != 0,
	}

	mode := flags & 0x07
	switch mode {
	case 0:
		bopts := bzip2.Options{
			max_output_size      = max_out,
			max_ratio            = dopts.max_ratio,
			enforce_output_limit = true,
		}
		if out, err := bzip2.decompress(src, bopts, alloc); err == .None {
			if u64(len(out)) > max_out {
				delete(out, alloc)
				fc.fuzz_abort("bzip2.decompress exceeded max_output_size (%d > %d)", len(out), max_out)
			}
			delete(out, alloc)
		}

	case 1, 2, 3, 4, 5:
		if (flags2 & 0x01) == 0 {
			kinds := [5]engine.Compression_Kind{.Gzip, .Zlib, .Lz4, .Xz, .Bzip2}
			kind := kinds[mode - 1]
			buf := make([dynamic]u8, alloc)
			defer delete(buf)
			if derr := engine.decompress_into(&buf, kind, src, dopts, alloc); derr == .None {
				if max_out > 0 && u64(len(buf)) > max_out {
					fc.fuzz_abort("engine.decompress_into(%v) exceeded max_output (%d > %d)", kind, len(buf), max_out)
				}
			}
		} else {
			if out, _, owned, merr := engine.maybe_decompress(src, nil, dopts, alloc); merr == .None && owned {
				if max_out > 0 && u64(len(out)) > max_out {
					delete(out, alloc)
					fc.fuzz_abort("engine.maybe_decompress exceeded max_output")
				}
				delete(out, alloc)
			}
		}

	case 6, 7:
		if len(src) > 16384 {
			return
		}
		ckinds := [3]engine.Compression_Kind{.Gzip, .Zstd, .Lz4}
		ckind := ckinds[(flags >> 3) % 3]
		copts := engine.Compress_Options{
			level    = int((flags2 >> 5) % 4),
			checksum = (flags2 & 0x10) != 0,
		}

		comp: []u8
		if mode == 6 {
			cerr: engine.Compress_Error
			comp, cerr = engine.compress_bytes(ckind, src, copts, alloc)
			if cerr != .None {
				if cerr == .Out_Of_Memory {
					return
				}
				fc.fuzz_abort("engine.compress_bytes(%v) failed: %v", ckind, cerr)
			}
		} else {
			sink: bytes.Buffer
			bytes.buffer_init_allocator(&sink, 0, 0, alloc)
			defer bytes.buffer_destroy(&sink)
			cw: engine.Compress_Writer
			if ierr := engine.compress_writer_init(&cw, bytes.buffer_to_stream(&sink), ckind, copts, alloc); ierr != .None {
				return
			}
			defer engine.compress_writer_destroy(&cw)
			step := max(1 + int(flags2 & 0x3F), len(src) / 128)
			for pos := 0; pos < len(src); pos += step {
				end := min(pos + step, len(src))
				if _, werr := engine.compress_writer_write(&cw, src[pos:end]); werr != nil {
					if cw.err == .Out_Of_Memory {
						return
					}
					fc.fuzz_abort("engine.compress_writer_write(%v) failed: io=%v, err=%v", ckind, werr, cw.err)
				}
			}
			if cerr := engine.compress_writer_close(&cw); cerr != .None {
				if cerr == .Out_Of_Memory {
					return
				}
				fc.fuzz_abort("engine.compress_writer_close(%v) failed: %v", ckind, cerr)
			}
			copied, aerr := slice.clone(bytes.buffer_to_bytes(&sink), alloc)
			if aerr != nil {
				return
			}
			comp = copied
		}
		defer delete(comp, alloc)

		dec := make([dynamic]u8, alloc)
		defer delete(dec)
		ropts := engine.Decompress_Options{max_output = u64(len(src)) + 64, max_window = 4 * 1024 * 1024, force = true}
		if derr := engine.decompress_into(&dec, ckind, comp, ropts, alloc); derr != .None {
			if derr == .Out_Of_Memory {
				return
			}
			fc.fuzz_abort("engine compress->decompress(%v) failed: %v", ckind, derr)
		}
		if !bytes.equal(src, dec[:]) {
			fc.fuzz_abort("engine compress->decompress(%v) data corruption", ckind)
		}
	}
}
