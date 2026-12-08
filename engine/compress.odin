package engine

import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:compress/lz4"
import "core:io"
import "stury:lib/base/zstd"

// Bounded-memory streaming output compression (`Compress_Writer`) and one-shot `compress_bytes`
// supporting `.None`, `.Gzip` (1 MiB chunked RFC 1952 members), `.Zstd` (with optional `Zstd_Dict`),
// and `.Lz4` (frame format).

@(private = "file")
STREAM_CHUNK_BYTES :: 1024 * 1024 // 1 MiB bounded chunk size for gzip / lz4 streaming

Compress_Error :: enum u8 {
	None,
	Unsupported,
	Invalid_Level,
	Out_Of_Memory,
	Io_Error,
	Failed,
}

Compress_Options :: struct {
	level:     int,        // 0 = codec default; otherwise 1..=9
	checksum:  bool,       // emit content checksum (Zstd XXH64; gzip/lz4 always include checksum)
	zstd_dict: ^Zstd_Dict, // optional Zstandard dictionary for `.Zstd`
}

@(private = "file")
deflate_level_of :: proc "contextless" (level: int) -> deflate.Deflate_Level {
	if level == 0 {
		return .Default
	}
	return deflate.Deflate_Level(clamp(level, 1, 9))
}

@(private = "file")
lz4_level_of :: proc "contextless" (level: int) -> lz4.Level {
	if level == 0 {
		return .Default
	}
	return lz4.Level(clamp(level, 1, 9))
}

@(private = "file")
map_stdlib_compress_err :: proc "contextless" (cerr: compress.Error) -> Compress_Error {
	if _, is_ae := cerr.(runtime.Allocator_Error); is_ae {
		return .Out_Of_Memory
	}
	return .Failed
}

@(private = "file")
validate_compress_opts :: proc "contextless" (comp: Compression_Kind, opts: Compress_Options) -> Compress_Error {
	if opts.level < 0 || opts.level > 9 {
		return .Invalid_Level
	}
	#partial switch comp {
	case .None, .Gzip, .Zstd, .Lz4:
		return .None
	}
	return .Unsupported
}

// One-shot compression of `src` using `comp` into a newly allocated slice.
// Caller frees `out` with `delete(out, allocator)`.
@(require_results)
compress_bytes :: proc(
	comp: Compression_Kind,
	src: []u8,
	opts := Compress_Options{},
	allocator := context.allocator,
) -> (
	out: []u8,
	err: Compress_Error,
) {
	if verr := validate_compress_opts(comp, opts); verr != .None {
		return nil, verr
	}
	#partial switch comp {
	case .None:
		if len(src) == 0 {
			return nil, .None
		}
		buf, aerr := make([]u8, len(src), allocator)
		if aerr != nil {
			return nil, .Out_Of_Memory
		}
		copy(buf, src)
		return buf, .None

	case .Gzip:
		buf := make([dynamic]u8, allocator)
		cerr := deflate.compress_gzip_to_dynamic(&buf, src, deflate_level_of(opts.level), allocator = allocator)
		if cerr != nil {
			delete(buf)
			return nil, map_stdlib_compress_err(cerr)
		}
		shrink(&buf)
		return buf[:], .None

	case .Zstd:
		zopts := zstd.Compress_Options {
			level    = opts.level,
			checksum = opts.checksum,
			dict     = opts.zstd_dict,
		}
		res, zerr := zstd.compress(src, zopts, allocator)
		if zerr != .None {
			return nil, .Out_Of_Memory if zerr == .Out_Of_Memory else .Failed
		}
		return res, .None

	case .Lz4:
		buf := make([dynamic]u8, allocator)
		cerr := lz4.compress_frame_to_dynamic(&buf, src, lz4_level_of(opts.level), allocator = allocator)
		if cerr != nil {
			delete(buf)
			return nil, map_stdlib_compress_err(cerr)
		}
		shrink(&buf)
		return buf[:], .None
	}
	return nil, .Unsupported
}

// Streaming output compressor implementing `io.Writer`.
// Must be finalized with `compress_writer_close` and freed with `compress_writer_destroy`.
Compress_Writer :: struct {
	w:             io.Writer,
	comp:          Compression_Kind,
	opts:          Compress_Options,
	zstd_sw:       zstd.Stream_Writer,
	pending:       [dynamic]u8,
	comp_scratch:  [dynamic]u8,
	emitted_chunk: bool,
	closed:        bool,
	err:           Compress_Error,
	io_err:        io.Error,
	allocator:     runtime.Allocator,
}

@(require_results)
compress_writer_init :: proc(
	cw: ^Compress_Writer,
	w: io.Writer,
	comp: Compression_Kind,
	opts := Compress_Options{},
	allocator := context.allocator,
) -> Compress_Error {
	cw^ = {}
	if verr := validate_compress_opts(comp, opts); verr != .None {
		return verr
	}
	cw.w = w
	cw.comp = comp
	cw.opts = opts
	cw.allocator = allocator
	cw.pending.allocator = allocator
	cw.comp_scratch.allocator = allocator

	if comp == .Zstd {
		zopts := zstd.Compress_Options {
			level    = opts.level,
			checksum = opts.checksum,
			dict     = opts.zstd_dict,
		}
		zerr := zstd.stream_writer_init(&cw.zstd_sw, w, zopts, allocator)
		if zerr != .None {
			cw^ = {}
			cw.err = .Out_Of_Memory if zerr == .Out_Of_Memory else .Failed
			return cw.err
		}
	}
	return .None
}

compress_writer_destroy :: proc(cw: ^Compress_Writer) {
	if cw == nil {
		return
	}
	if cw.comp == .Zstd {
		zstd.stream_writer_destroy(&cw.zstd_sw)
	}
	delete(cw.pending)
	cw.pending = {}
	delete(cw.comp_scratch)
	cw.comp_scratch = {}
}

@(private = "file")
cw_write_all :: proc(cw: ^Compress_Writer, data: []u8) -> Compress_Error {
	rem := data
	for len(rem) > 0 {
		n, werr := io.write(cw.w, rem)
		if werr != nil {
			cw.io_err = werr
			cw.err = .Io_Error
			return .Io_Error
		}
		if n <= 0 {
			cw.io_err = .Short_Write
			cw.err = .Io_Error
			return .Io_Error
		}
		rem = rem[n:]
	}
	return .None
}

@(private = "file")
cw_flush_chunk :: proc(cw: ^Compress_Writer) -> Compress_Error {
	clear(&cw.comp_scratch)
	#partial switch cw.comp {
	case .Gzip:
		cerr := deflate.compress_gzip_to_dynamic(&cw.comp_scratch, cw.pending[:], deflate_level_of(cw.opts.level), allocator = cw.allocator)
		if cerr != nil {
			cw.err = map_stdlib_compress_err(cerr)
			return cw.err
		}
	case .Lz4:
		cerr := lz4.compress_frame_to_dynamic(&cw.comp_scratch, cw.pending[:], lz4_level_of(cw.opts.level), allocator = cw.allocator)
		if cerr != nil {
			cw.err = map_stdlib_compress_err(cerr)
			return cw.err
		}
	case:
		return .Unsupported
	}
	clear(&cw.pending)
	cw.emitted_chunk = true
	return cw_write_all(cw, cw.comp_scratch[:])
}

compress_writer_write :: proc(cw: ^Compress_Writer, data: []u8) -> (written: int, err: io.Error) {
	if cw == nil || cw.closed {
		return 0, .Closed
	}
	if cw.err != .None {
		return 0, cw.io_err if cw.io_err != nil else .Unexpected_EOF
	}
	if len(data) == 0 {
		return 0, nil
	}

	#partial switch cw.comp {
	case .None:
		rem := data
		for len(rem) > 0 {
			n, werr := io.write(cw.w, rem)
			if werr != nil {
				cw.io_err = werr
				cw.err = .Io_Error
				return written, werr
			}
			if n <= 0 {
				cw.io_err = .Short_Write
				cw.err = .Io_Error
				return written, .Short_Write
			}
			written += n
			rem = rem[n:]
		}
		return written, nil

	case .Zstd:
		n, werr := zstd.stream_writer_write(&cw.zstd_sw, data)
		if werr != nil {
			cw.io_err = cw.zstd_sw.io_err
			if cw.zstd_sw.err == .Out_Of_Memory {
				cw.err = .Out_Of_Memory
			} else if cw.zstd_sw.err == .Io_Error || cw.zstd_sw.io_err != nil {
				cw.err = .Io_Error
				if cw.io_err == nil {
					cw.io_err = werr
				}
			} else {
				cw.err = .Failed
			}
		}
		return n, werr

	case .Gzip, .Lz4:
		rem := data
		for len(rem) > 0 {
			space := STREAM_CHUNK_BYTES - len(cw.pending)
			take := min(len(rem), space)
			if _, aerr := append(&cw.pending, ..rem[:take]); aerr != nil {
				cw.err = .Out_Of_Memory
				return written, .Short_Write
			}
			rem = rem[take:]
			written += take
			if len(cw.pending) >= STREAM_CHUNK_BYTES {
				if ferr := cw_flush_chunk(cw); ferr != .None {
					return written, cw.io_err if cw.io_err != nil else .Short_Write
				}
			}
		}
		return written, nil
	}
	return 0, .Unsupported
}

// Finalizes the compressed stream and flushes any buffered bytes to the underlying `io.Writer`.
@(require_results)
compress_writer_close :: proc(cw: ^Compress_Writer) -> Compress_Error {
	if cw == nil {
		return .None
	}
	if cw.closed {
		return cw.err
	}
	cw.closed = true
	if cw.err != .None {
		return cw.err
	}
	#partial switch cw.comp {
	case .None:
		return .None
	case .Zstd:
		zerr := zstd.stream_writer_close(&cw.zstd_sw)
		if zerr != .None {
			cw.io_err = cw.zstd_sw.io_err
			cw.err = .Io_Error if zerr == .Io_Error else (.Out_Of_Memory if zerr == .Out_Of_Memory else .Failed)
			return cw.err
		}
		return .None
	case .Gzip, .Lz4:
		if len(cw.pending) > 0 || !cw.emitted_chunk {
			return cw_flush_chunk(cw)
		}
		return .None
	}
	return .Unsupported
}

@(private = "file")
cw_io_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	_ = offset
	_ = whence
	cw := (^Compress_Writer)(stream_data)
	#partial switch mode {
	case .Write:
		wn, werr := compress_writer_write(cw, p)
		return i64(wn), werr
	case .Close:
		cerr := compress_writer_close(cw)
		if cerr != .None {
			return 0, cw.io_err if cw.io_err != nil else .Short_Write
		}
		return 0, nil
	case .Query:
		return io.query_utility({.Write, .Close})
	}
	return 0, .Empty
}

// Returns an `io.Writer` backed by `cw`. Caller must still call `compress_writer_close` and `compress_writer_destroy`.
compress_writer_io :: proc "contextless" (cw: ^Compress_Writer) -> io.Writer {
	return io.Writer{
		data      = cw,
		procedure = cw_io_proc,
	}
}
