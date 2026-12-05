package cli

import "base:runtime"
import "core:bytes"
import "core:compress"
import "core:compress/deflate"
import "core:fmt"
import "core:io"
import "core:os"
import "stury:engine"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

MMAP_MIN_BYTES :: 16 * 1024

Input_Backing :: enum u8 {
	Borrowed,
	Heap,
	Mapped,
}

Input_View :: struct {
	data:       []u8,
	backing:    Input_Backing,
	compressed: engine.Compression_Kind,
	data_err:   bool,
	map_handle: rawptr,
	alloc:      runtime.Allocator,
}

input_view_release :: proc(v: ^Input_View) {
	if v == nil { return }
	switch v.backing {
	case .Borrowed:
	case .Heap:
		delete(v.data, v.alloc)
	case .Mapped:
		unmap_readonly_file(v.data, v.map_handle)
	}
	v^ = {}
}

// Persistent record-iterator wrapping `tape.records_find` cleanly across a buffer slice.
Rec_Loop :: struct {
	recs:     ^tape.Records,
	src:      []u8,
	sp:       engine.Spec,
	display:  string,
	stderr_w: io.Writer,
	buf:      [64]tape.Record,
	ans:      [64]tape.Span_Answer,
	n, i:     int,
	open_err: tape.Error,
	tail_err: tape.Error,
	alloc:    runtime.Allocator,
}

rec_loop_open :: proc(src: []u8, sp: engine.Spec, fr: engine.Framing, ro: tape.Options, skip_bad: bool, display: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> (Rec_Loop, bool) {
	tf, _ := engine.to_tape_framing(fr)
	open_ro := ro
	if e, ok := engine.entry_of_spec(sp); ok && e.format != nil && !tape.path_dups(e.format, open_ro) {
		open_ro.dups = .Default
	}
	recs, rerr := engine.records_open(src, sp, tf, open_ro, nil, alloc)
	if rerr != nil {
		if stderr_w.procedure != nil {
			_ = print_tape_error(stderr_w, display, rerr, src, sp)
		}
		return {open_err = rerr}, false
	}
	recs.skip_bad = skip_bad
	return {recs = recs, src = src, sp = sp, display = display, stderr_w = stderr_w, alloc = alloc}, true
}

rec_loop_next :: proc(it: ^Rec_Loop) -> (rec: []u8, rinfo: tape.Record, err: tape.Error, has: bool) {
	if it.recs == nil { return nil, {}, nil, false }
	if it.i >= it.n {
		it.i = 0
		it.n = tape.records_find(it.recs, nil, it.buf[:], it.ans[:], {}, it.alloc)
		if it.n == 0 {
			it.tail_err = it.recs.err
			if it.tail_err != nil && it.stderr_w.procedure != nil {
				_ = print_tape_error(it.stderr_w, it.display, it.tail_err, it.src, it.sp)
			}
			return nil, {}, nil, false
		}
	}
	r := it.buf[it.i]
	it.i += 1
	return it.src[r.lo:r.hi], r, r.err, true
}

rec_loop_close :: proc(it: ^Rec_Loop) {
	if it.recs != nil {
		tape.destroy_records(it.recs)
		it.recs = nil
	}
}

@(private = "file")
open_readable_file :: proc(path: string, allow_stdin: bool, stderr_w: io.Writer, alloc: runtime.Allocator) -> (f: ^os.File, close_f: bool, size_hint: int, is_regular: bool, ok: bool) {
	if allow_stdin && path == "-" {
		f = os.stdin
	} else {
		ferr: os.Error
		f, ferr = open_input_path(path, alloc)
		if ferr != nil {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not open %s: %s\n", path, format_os_error(ferr))
			}
			return nil, false, 0, false, false
		}
		close_f = true
	}
	if fi, serr := os.fstat(f, alloc); serr == nil {
		defer os.file_info_delete(fi, alloc)
		if fi.type == .Directory {
			if close_f { os.close(f) }
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s: Is a directory\n", path)
			}
			return nil, false, 0, false, false
		}
		if fi.type == .Regular {
			is_regular = true
			if fi.size > 0 && fi.size <= i64(max(int)) {
				size_hint = int(fi.size)
			}
		}
	}
	return f, close_f, size_hint, is_regular, true
}

@(private)
stdin_is_regular :: proc(alloc: runtime.Allocator) -> bool {
	if fi, serr := os.fstat(os.stdin, alloc); serr == nil {
		is_reg := fi.type == .Regular
		os.file_info_delete(fi, alloc)
		return is_reg
	}
	return false
}

@(private)
has_utf8_bom :: #force_inline proc "contextless" (b: []u8) -> bool {
	return len(b) >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF
}

// Streaming byte source for a single path or stdin.
// Slices returned by `byte_stream_next_raw_line` view `buf` directly and stay valid until the next
// `byte_stream_next_*` call or `byte_stream_close`, because compaction happens only before scanning/refilling.
Byte_Stream :: struct {
	file:              ^os.File,
	close_file:        bool,
	mem_buf:           []u8,
	mem_off:           int,
	buf:               [dynamic]u8,
	off:               int,
	eof:               bool,
	err:               os.Error,
	flush_before_read: ^Out_Stream,
	before_read_fn:    proc(rawptr),
	before_read_data:  rawptr,
	alloc:             runtime.Allocator,
}

byte_stream_open :: proc(path: string, stdin_override: Maybe([]u8), stderr_w: io.Writer, alloc: runtime.Allocator) -> (bs: Byte_Stream, ok: bool) {
	if path == "-" {
		if data, has_mem := stdin_override.?; has_mem {
			return {mem_buf = data, eof = true, alloc = alloc}, true
		}
		buf, berr := make([dynamic]u8, 0, 64 * 1024, alloc)
		if berr != nil {
			if stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
			}
			return {}, false
		}
		return {file = os.stdin, buf = buf, alloc = alloc}, true
	}
	f, close_f, _, _, fok := open_readable_file(path, false, stderr_w, alloc)
	if !fok { return {}, false }
	buf, berr := make([dynamic]u8, 0, 64 * 1024, alloc)
	if berr != nil {
		if close_f { os.close(f) }
		if stderr_w.procedure != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
		}
		return {}, false
	}
	return {file = f, close_file = close_f, buf = buf, alloc = alloc}, true
}

byte_stream_close :: proc(bs: ^Byte_Stream) {
	if bs.close_file && bs.file != nil {
		os.close(bs.file)
		bs.file, bs.close_file = nil, false
	}
	delete(bs.buf)
	bs.buf = nil
}

@(private)
byte_stream_unread :: proc(bs: ^Byte_Stream) -> []u8 {
	return bs.mem_buf[bs.mem_off:] if bs.file == nil else bs.buf[bs.off:]
}

@(private = "file")
byte_stream_compact :: proc(bs: ^Byte_Stream, force := false) {
	if bs.file == nil || bs.off == 0 {
		return
	}
	if bs.off == len(bs.buf) {
		clear(&bs.buf)
		bs.off = 0
		return
	}
	if force || bs.off >= 32 * 1024 {
		rem := len(bs.buf) - bs.off
		copy(bs.buf[:rem], bs.buf[bs.off:])
		resize(&bs.buf, rem)
		bs.off = 0
	}
}

@(private)
byte_stream_consume :: proc(bs: ^Byte_Stream, n: int) {
	if bs.file == nil {
		bs.mem_off += n
		return
	}
	bs.off += n
}

@(private)
byte_stream_fill :: proc(bs: ^Byte_Stream) -> bool {
	if bs.eof || bs.file == nil { return false }
	if bs.before_read_fn != nil {
		bs.before_read_fn(bs.before_read_data)
	}
	if bs.flush_before_read != nil && bs.flush_before_read.cursor > 0 {
		_ = out_stream_flush(bs.flush_before_read)
	}
	byte_stream_compact(bs, force = true)
	chunk: [65536]u8 = ---
	n, err := os.read(bs.file, chunk[:])
	if n > 0 {
		if _, aerr := append(&bs.buf, ..chunk[:n]); aerr != nil {
			bs.err = aerr
			bs.eof = true
			return false
		}
		return true
	}
	if err != nil && err != io.Error.EOF && err != os.General_Error.Broken_Pipe {
		bs.err = err
	}
	bs.eof = true
	return false
}

@(private)
byte_stream_strip_leading_bom :: proc(bs: ^Byte_Stream) -> os.Error {
	for len(byte_stream_unread(bs)) < 3 && !bs.eof {
		rem := byte_stream_unread(bs)
		if len(rem) >= 1 && rem[0] != 0xEF { return nil }
		if len(rem) >= 2 && rem[1] != 0xBB { return nil }
		if !byte_stream_fill(bs) {
			break
		}
	}
	if bs.err != nil {
		return bs.err
	}
	if rem := byte_stream_unread(bs); has_utf8_bom(rem) {
		byte_stream_consume(bs, 3)
	}
	return nil
}

// Reads one complete JSON value from a streaming byte source, returning its raw slice in `out`
// and updating `lines_before` (0-based newline count) and `col_before` (0-based column on the current line).
byte_stream_next_json_value :: proc(bs: ^Byte_Stream, out: ^[dynamic]u8, lines_before: ^i64, col_before: ^i64 = nil) -> (has: bool, start_line: i64, start_col: i64, err: os.Error) {
	byte_stream_compact(bs)
	clear(out)
	// Skip leading JSON whitespace.
	for {
		rem := byte_stream_unread(bs)
		ws := 0
		for ws < len(rem) {
			c := rem[ws]
			if c == ' ' || c == '\t' || c == '\r' {
				if col_before != nil { col_before^ += 1 }
				ws += 1
			} else if c == '\n' {
				lines_before^ += 1
				if col_before != nil { col_before^ = 0 }
				ws += 1
			} else {
				break
			}
		}
		if ws > 0 {
			byte_stream_consume(bs, ws)
			rem = byte_stream_unread(bs)
		}
		if len(rem) > 0 {
			break
		}
		if !byte_stream_fill(bs) {
			return false, lines_before^, col_before^ if col_before != nil else 0, bs.err
		}
	}

	start_line = lines_before^
	start_col = col_before^ if col_before != nil else 0
	first := byte_stream_unread(bs)[0]
	is_json_delim :: proc "contextless" (c: u8) -> bool {
		return c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
			c == '{' || c == '}' || c == '[' || c == ']' || c == ':' || c == ',' || c == '"'
	}

	scan_pos := 0
	if first == '{' || first == '[' {
		depth := 0
		in_str := false
		esc := false
		for {
			rem := byte_stream_unread(bs)
			for scan_pos < len(rem) {
				c := rem[scan_pos]
				scan_pos += 1
				if c == '\n' {
					lines_before^ += 1
					if col_before != nil { col_before^ = 0 }
				} else if col_before != nil {
					col_before^ += 1
				}
				if in_str {
					if esc {
						esc = false
					} else if c == '\\' {
						esc = true
					} else if c == '"' {
						in_str = false
					}
				} else {
					switch c {
					case '"':
						in_str = true
					case '{', '[':
						depth += 1
					case '}', ']':
						depth -= 1
						if depth == 0 {
							if _, aerr := append(out, ..rem[:scan_pos]); aerr != nil {
								return false, start_line, start_col, aerr
							}
							byte_stream_consume(bs, scan_pos)
							return true, start_line, start_col, nil
						}
					}
				}
			}
			if !byte_stream_fill(bs) {
				if bs.err != nil { return false, start_line, start_col, bs.err }
				rem = byte_stream_unread(bs)
				if _, aerr := append(out, ..rem); aerr != nil {
					return false, start_line, start_col, aerr
				}
				byte_stream_consume(bs, len(rem))
				return true, start_line, start_col, nil
			}
		}
	} else if first == '"' {
		scan_pos = 1
		if col_before != nil { col_before^ += 1 }
		esc := false
		for {
			rem := byte_stream_unread(bs)
			for scan_pos < len(rem) {
				c := rem[scan_pos]
				scan_pos += 1
				if c == '\n' {
					lines_before^ += 1
					if col_before != nil { col_before^ = 0 }
				} else if col_before != nil {
					col_before^ += 1
				}
				if esc {
					esc = false
				} else if c == '\\' {
					esc = true
				} else if c == '"' {
					if _, aerr := append(out, ..rem[:scan_pos]); aerr != nil {
						return false, start_line, start_col, aerr
					}
					byte_stream_consume(bs, scan_pos)
					return true, start_line, start_col, nil
				}
			}
			if !byte_stream_fill(bs) {
				if bs.err != nil { return false, start_line, start_col, bs.err }
				rem = byte_stream_unread(bs)
				if _, aerr := append(out, ..rem); aerr != nil {
					return false, start_line, start_col, aerr
				}
				byte_stream_consume(bs, len(rem))
				return true, start_line, start_col, nil
			}
		}
	} else if first == '}' || first == ']' || first == ':' || first == ',' {
		if _, aerr := append(out, first); aerr != nil {
			return false, start_line, start_col, aerr
		}
		if col_before != nil { col_before^ += 1 }
		byte_stream_consume(bs, 1)
		return true, start_line, start_col, nil
	} else {
		// Primitive token (number, true, false, null, or invalid token): wait for delimiter or EOF.
		scan_pos = 1
		for {
			rem := byte_stream_unread(bs)
			for scan_pos < len(rem) {
				c := rem[scan_pos]
				if is_json_delim(c) {
					if _, aerr := append(out, ..rem[:scan_pos]); aerr != nil {
						return false, start_line, start_col, aerr
					}
					if col_before != nil { col_before^ += i64(scan_pos) }
					byte_stream_consume(bs, scan_pos)
					return true, start_line, start_col, nil
				}
				scan_pos += 1
			}
			if !byte_stream_fill(bs) {
				if bs.err != nil { return false, start_line, start_col, bs.err }
				rem = byte_stream_unread(bs)
				if _, aerr := append(out, ..rem); aerr != nil {
					return false, start_line, start_col, aerr
				}
				if col_before != nil { col_before^ += i64(len(rem)) }
				byte_stream_consume(bs, len(rem))
				return true, start_line, start_col, nil
			}
		}
	}
}

// Reads one complete DSV (CSV/TSV) row including its trailing newline, respecting RFC 4180 quotes for CSV.
@(private)
byte_stream_next_dsv_row :: proc(bs: ^Byte_Stream, is_csv: bool, out: ^[dynamic]u8, lines_before: ^i64) -> (has: bool, start_line: i64, err: os.Error) {
	byte_stream_compact(bs)
	clear(out)
	for len(byte_stream_unread(bs)) == 0 {
		if !byte_stream_fill(bs) {
			return false, lines_before^, bs.err
		}
	}
	start_line = lines_before^
	scan_pos := 0
	in_quote := false
	for {
		rem := byte_stream_unread(bs)
		for scan_pos < len(rem) {
			c := rem[scan_pos]
			scan_pos += 1
			if is_csv && c == '"' {
				in_quote = !in_quote
			} else if c == '\n' {
				lines_before^ += 1
				if !in_quote {
					if _, aerr := append(out, ..rem[:scan_pos]); aerr != nil {
						return false, start_line, aerr
					}
					byte_stream_consume(bs, scan_pos)
					return true, start_line, nil
				}
			}
		}
		if !byte_stream_fill(bs) {
			if bs.err != nil { return false, start_line, bs.err }
			rem = byte_stream_unread(bs)
			if len(rem) == 0 { return false, start_line, nil }
			if _, aerr := append(out, ..rem); aerr != nil {
				return false, start_line, aerr
			}
			byte_stream_consume(bs, len(rem))
			return true, start_line, nil
		}
	}
}

byte_stream_next_raw_line :: proc(bs: ^Byte_Stream, line_out: ^string) -> (has: bool, had_nl: bool, err: os.Error) {
	byte_stream_compact(bs)
	scan_pos := 0
	for {
		rem := byte_stream_unread(bs)
		if rel := bytes.index_byte(rem[scan_pos:], '\n'); rel >= 0 {
			i := scan_pos + rel
			when ODIN_OS == .Windows {
				line_out^ = string(rem[:i - 1 if (i > 0 && rem[i - 1] == '\r') else i])
			} else {
				line_out^ = string(rem[:i])
			}
			byte_stream_consume(bs, i + 1)
			return true, true, nil
		}
		scan_pos = len(rem)
		if !byte_stream_fill(bs) {
			if bs.err != nil { return false, false, bs.err }
			rem = byte_stream_unread(bs)
			if len(rem) == 0 { return false, false, nil }
			line_out^ = string(rem)
			byte_stream_consume(bs, len(rem))
			return true, false, nil
		}
	}
}

// Reads next LF- or RS-bounded span for streaming NDJSON/`.Seq` in bounded O(record) memory.
byte_stream_next_delim_span :: proc(bs: ^Byte_Stream, delim: u8, span_out: ^[]u8, copy_buf: ^[dynamic]u8, skip_blank_leading := false) -> (has: bool, had_delim: bool, err: os.Error) {
	byte_stream_compact(bs)
	take_span :: proc(bs: ^Byte_Stream, copy_buf: ^[dynamic]u8, span_out: ^[]u8, data: []u8, consume: int) -> bool {
		clear(copy_buf)
		if _, aerr := append(copy_buf, ..data); aerr != nil {
			return false
		}
		span_out^ = copy_buf[:]
		byte_stream_consume(bs, consume)
		return true
	}
	scan_pos := 0
	for {
		rem := byte_stream_unread(bs)
		if skip_blank_leading && scan_pos == 0 {
			ws := 0
			for ws < len(rem) && (rem[ws] == ' ' || rem[ws] == '\t' || rem[ws] == '\r' || rem[ws] == '\n') { ws += 1 }
			if ws > 0 { byte_stream_consume(bs, ws); rem = byte_stream_unread(bs) }
		}
		if len(rem) > 0 {
			if delim == '\n' {
				if rel := bytes.index_byte(rem[scan_pos:], '\n'); rel >= 0 {
					i := scan_pos + rel
					if !take_span(bs, copy_buf, span_out, rem[:i - 1 if (i > 0 && rem[i - 1] == '\r') else i], i + 1) {
						return false, false, runtime.Allocator_Error.Out_Of_Memory
					}
					return true, true, nil
				}
				if bs.eof {
					if !take_span(bs, copy_buf, span_out, rem, len(rem)) {
						return false, false, runtime.Allocator_Error.Out_Of_Memory
					}
					return true, false, nil
				}
				scan_pos = len(rem)
			} else {
				has_rs := rem[0] == delim
				if has_rs && scan_pos == 0 {
					for len(rem) > 1 && rem[1] == delim {
						byte_stream_consume(bs, 1)
						rem = byte_stream_unread(bs)
					}
				}
				start := 1 if has_rs else 0
				from := max(start, scan_pos)
				if from < len(rem) {
					if rel := bytes.index_byte(rem[from:], delim); rel >= 0 {
						i := from + rel
						if !take_span(bs, copy_buf, span_out, rem[start:i], i) {
							return false, false, runtime.Allocator_Error.Out_Of_Memory
						}
						return true, has_rs, nil
					}
				}
				if bs.eof {
					if has_rs && len(rem) == 1 {
						byte_stream_consume(bs, 1)
						return false, false, nil
					}
					if !take_span(bs, copy_buf, span_out, rem[start:], len(rem)) {
						return false, false, runtime.Allocator_Error.Out_Of_Memory
					}
					return true, has_rs, nil
				}
				scan_pos = len(rem)
			}
		}
		if !byte_stream_fill(bs) {
			if bs.err != nil { return false, false, bs.err }
			if len(byte_stream_unread(bs)) == 0 { return false, false, nil }
		}
	}
}

@(private)
read_open_file_heap :: proc(f: ^os.File, path: string, size_hint: int, stderr_w: io.Writer, alloc: runtime.Allocator) -> ([]u8, bool) {
	cap_hint := min(size_hint, 1 << 30) if size_hint > 0 else 4096
	buf, berr := make([dynamic]u8, 0, cap_hint, alloc)
	if berr != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not read %s: out of memory\n", path)
		}
		return nil, false
	}
	chunk: [65536]u8 = ---
	for {
		n, err := os.read(f, chunk[:])
		if n > 0 {
			if _, aerr := append(&buf, ..chunk[:n]); aerr != nil {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: Could not read %s: out of memory\n", path)
				}
				delete(buf)
				return nil, false
			}
		}
		if err != nil {
			if err == io.Error.EOF || err == os.General_Error.Broken_Pipe { break }
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", path, os.error_string(err))
			}
			delete(buf)
			return nil, false
		}
		if n == 0 { break }
	}
	return buf[:], true
}

read_path_or_stdin :: proc(path: string, allow_stdin: bool, stderr_w: io.Writer, alloc: runtime.Allocator) -> ([]u8, bool) {
	f, close_f, size_hint, _, ok := open_readable_file(path, allow_stdin, stderr_w, alloc)
	if !ok { return nil, false }
	defer if close_f { os.close(f) }
	return read_open_file_heap(f, path, size_hint, stderr_w, alloc)
}

@(private = "file")
compression_label :: proc "contextless" (k: engine.Compression_Kind) -> string {
	switch k {
	case .None:   return "none"
	case .Gzip:   return "gzip"
	case .Zstd:   return "zstd"
	case .Zlib:   return "zlib"
	case .Bzip2:  return "bzip2"
	case .Xz:     return "xz"
	case .Lz4:    return "lz4"
	case .Brotli: return "brotli"
	case .Lzma:   return "lzma"
	case .Lzip:   return "lzip"
	}
	return "unknown"
}

@(private = "file")
decompress_gzip_dyn :: proc(src: []u8, disp: string, max_memory: u64, stderr_w: io.Writer, alloc: runtime.Allocator) -> (buf: [dynamic]u8, ok: bool) {
	buf = make([dynamic]u8, alloc)
	copts: compress.Options
	if max_memory > 0 {
		lim := int(min(max_memory, u64(max(int))))
		copts.max_output_size = lim
		copts.max_memory = lim
	}
	derr := deflate.decompress_gzip_from_bytes(&buf, src, options = copts, allocator = alloc)
	if derr != nil {
		delete(buf)
		if stderr_w.procedure != nil {
			if ge, is_ge := derr.(compress.General_Error); is_ge && (ge == .Output_Too_Short || ge == .Memory_Limit_Exceeded) {
				fmt.wprintf(stderr_w, "stury: error: %s: compressed input exceeds memory limit\n", disp)
			} else if _, is_ae := derr.(runtime.Allocator_Error); is_ae {
				fmt.wprintf(stderr_w, "stury: error: %s: out of memory decompressing gzip input\n", disp)
			} else {
				fmt.wprintf(stderr_w, "stury: error: %s: invalid gzip input (%v)\n", disp, derr)
			}
		}
		return nil, false
	}
	return buf, true
}

@(private = "file")
decompress_gzip_slice :: proc(src: []u8, disp: string, max_memory: u64, stderr_w: io.Writer, alloc: runtime.Allocator) -> (out: []u8, ok: bool) {
	buf, dok := decompress_gzip_dyn(src, disp, max_memory, stderr_w, alloc)
	if !dok {
		return nil, false
	}
	shrink(&buf)
	return buf[:], true
}

@(private = "file")
decompress_zstd_dyn :: proc(src: []u8, disp: string, max_memory: u64, stderr_w: io.Writer, alloc: runtime.Allocator) -> (buf: [dynamic]u8, ok: bool) {
	buf = make([dynamic]u8, alloc)
	zopts := zstd.Options{
		max_output_size = max_memory,
		max_window_size = zstd.DEFAULT_MAX_WINDOW_SIZE,
	}
	zerr := zstd.decompress_into(&buf, src, zopts, alloc)
	if zerr != .None {
		delete(buf)
		if stderr_w.procedure != nil {
			if zerr == .Output_Limit_Exceeded || zerr == .Window_Too_Large {
				fmt.wprintf(stderr_w, "stury: error: %s: compressed input exceeds memory limit\n", disp)
			} else if zerr == .Out_Of_Memory {
				fmt.wprintf(stderr_w, "stury: error: %s: out of memory decompressing zstd input\n", disp)
			} else {
				fmt.wprintf(stderr_w, "stury: error: %s: invalid zstd input (%v)\n", disp, zerr)
			}
		}
		return nil, false
	}
	return buf, true
}

@(private = "file")
decompress_zstd_slice :: proc(src: []u8, disp: string, max_memory: u64, stderr_w: io.Writer, alloc: runtime.Allocator) -> (out: []u8, ok: bool) {
	buf, dok := decompress_zstd_dyn(src, disp, max_memory, stderr_w, alloc)
	if !dok {
		return nil, false
	}
	shrink(&buf)
	return buf[:], true
}

@(private = "file")
decompress_input_dyn :: proc(comp: engine.Compression_Kind, src: []u8, disp: string, max_memory: u64, stderr_w: io.Writer, alloc: runtime.Allocator) -> (buf: [dynamic]u8, ok: bool) {
	if comp == .Zstd {
		return decompress_zstd_dyn(src, disp, max_memory, stderr_w, alloc)
	}
	return decompress_gzip_dyn(src, disp, max_memory, stderr_w, alloc)
}

@(private = "file")
decompress_input_slice :: proc(comp: engine.Compression_Kind, src: []u8, disp: string, max_memory: u64, stderr_w: io.Writer, alloc: runtime.Allocator) -> (out: []u8, ok: bool) {
	if comp == .Zstd {
		return decompress_zstd_slice(src, disp, max_memory, stderr_w, alloc)
	}
	return decompress_gzip_slice(src, disp, max_memory, stderr_w, alloc)
}

// Binary formats whose valid payloads can start with gzip (`1F 8B`) or zstd (`28 B5 2F FD`) bytes
// (CBOR / MessagePack) skip magic-byte decompression unless the filename carries a compression suffix.
// Arrow IPC and Parquet headers (`PAR1`, `ARROW1`, IPC continuation/length) never collide with those magics.
@(private)
entry_skips_magic_decomp :: #force_inline proc(e: engine.Format_Entry) -> bool {
	return e.binary && e.family != .Arrow && e.family != .Parquet
}

@(private)
byte_stream_decompress_if_needed :: proc(bs: ^Byte_Stream, disp: string, max_memory: u64, stderr_w: io.Writer, is_binary := false, path := "") -> (ok: bool, comp_err: bool) {
	_, path_comp := engine.strip_compression_suffix(path)
	if is_binary && path_comp == .None {
		return true, false
	}
	for len(byte_stream_unread(bs)) < 8 && !bs.eof {
		if !byte_stream_fill(bs) {
			break
		}
	}
	if bs.err != nil {
		return false, false
	}
	comp := engine.detect_compression(byte_stream_unread(bs))
	if comp == .None {
		return true, false
	}
	if comp != .Gzip && comp != .Zstd {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: %s: compressed input not supported (%s)\n", disp, compression_label(comp))
		}
		return false, true
	}
	for !bs.eof {
		if max_memory > 0 && u64(len(byte_stream_unread(bs))) > max_memory {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s: compressed input exceeds memory limit\n", disp)
			}
			return false, true
		}
		if !byte_stream_fill(bs) {
			break
		}
	}
	if bs.err != nil {
		return false, false
	}
	raw := byte_stream_unread(bs)
	decomp_buf, dok := decompress_input_dyn(comp, raw, disp, max_memory, stderr_w, bs.alloc)
	if !dok {
		return false, true
	}
	if bs.close_file && bs.file != nil {
		os.close(bs.file)
		bs.close_file = false
	}
	bs.file = nil
	delete(bs.buf)
	bs.buf = decomp_buf
	bs.mem_buf = decomp_buf[:]
	bs.mem_off = 0
	bs.off = 0
	bs.eof = true
	return true, false
}

// Reads `path` (or stdin for `"-"`) into an `Input_View`. Regular files >= `MMAP_MIN_BYTES` are
// memory-mapped read-only when `allow_mmap` is true, falling back cleanly to heap reads for stdin,
// pipes, small/empty files, `--in-place` targets, compressed files, or non-mappable descriptors.
read_input_view :: proc(
	path: string,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	allow_mmap := true,
	max_memory: u64 = 0,
	allow_compressed := true,
	is_binary := false,
) -> (view: Input_View, ok: bool) {
	_, path_comp := engine.strip_compression_suffix(path)
	check_comp := allow_compressed && !(is_binary && path_comp == .None)
	finish_view :: proc(v: ^Input_View, path: string, max_memory: u64, check_comp: bool, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
		if !check_comp || len(v.data) == 0 {
			return true
		}
		comp := engine.detect_compression(v.data)
		if comp == .None {
			return true
		}
		disp := "<stdin>" if path == "-" else path
		if comp != .Gzip && comp != .Zstd {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s: compressed input not supported (%s)\n", disp, compression_label(comp))
			}
			input_view_release(v)
			v.data_err = true
			return false
		}
		decomp, dok := decompress_input_slice(comp, v.data, disp, max_memory, stderr_w, alloc)
		input_view_release(v)
		if !dok {
			v.data_err = true
			return false
		}
		v^ = {data = decomp, backing = .Heap, compressed = comp, alloc = alloc}
		return true
	}

	if path == "-" {
		if sb, has := stdin_override.?; has {
			view = {data = sb, backing = .Borrowed, alloc = alloc}
			if !finish_view(&view, path, max_memory, check_comp, stderr_w, alloc) {
				return view, false
			}
			return view, true
		}
	}
	f, close_f, size_hint, is_regular, fok := open_readable_file(path, true, stderr_w, alloc)
	if !fok { return {}, false }
	defer if close_f { os.close(f) }

	if allow_mmap && path_comp == .None && close_f && is_regular && size_hint >= MMAP_MIN_BYTES {
		if mapped, mh, mok := map_readonly_file(f, size_hint); mok {
			view = {data = mapped, backing = .Mapped, map_handle = mh, alloc = alloc}
			if !finish_view(&view, path, max_memory, check_comp, stderr_w, alloc) {
				return view, false
			}
			return view, true
		}
	}
	b, rok := read_open_file_heap(f, path, size_hint, stderr_w, alloc)
	if !rok { return {}, false }
	view = {data = b, backing = .Heap, alloc = alloc}
	if !finish_view(&view, path, max_memory, check_comp, stderr_w, alloc) {
		return view, false
	}
	return view, true
}
