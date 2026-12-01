package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "stury:engine"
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
	recs, rerr := engine.records_open(src, sp, tf, ro, nil, alloc)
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
		f, ferr = os.open(path)
		if ferr != nil {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not open %s: %s\n", path, os.error_string(ferr))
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

// Streaming byte source for a single path or stdin.
// Slices returned by `byte_stream_next_raw_line` view `buf` directly and stay valid until the next
// `byte_stream_next_*` call or `byte_stream_close`, because compaction happens only before scanning/refilling.
Byte_Stream :: struct {
	file:       ^os.File,
	close_file: bool,
	mem_buf:    []u8,
	mem_off:    int,
	buf:        [dynamic]u8,
	off:        int,
	eof:        bool,
	err:        os.Error,
	alloc:      runtime.Allocator,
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

@(private = "file")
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

@(private = "file")
byte_stream_consume :: proc(bs: ^Byte_Stream, n: int) {
	if bs.file == nil {
		bs.mem_off += n
		return
	}
	bs.off += n
}

@(private = "file")
byte_stream_fill :: proc(bs: ^Byte_Stream) -> bool {
	if bs.eof || bs.file == nil { return false }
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

byte_stream_next_raw_line :: proc(bs: ^Byte_Stream, line_out: ^string) -> (has: bool, had_nl: bool, err: os.Error) {
	byte_stream_compact(bs)
	scan_pos := 0
	for {
		rem := byte_stream_unread(bs)
		if rel := bytes.index_byte(rem[scan_pos:], '\n'); rel >= 0 {
			i := scan_pos + rel
			line_out^ = string(rem[:i - 1 if (i > 0 && rem[i - 1] == '\r') else i])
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

@(private = "file")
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

// Reads `path` (or stdin for `"-"`) into an `Input_View`. Regular files >= `MMAP_MIN_BYTES` are
// memory-mapped read-only when `allow_mmap` is true, falling back cleanly to heap reads for stdin,
// pipes, small/empty files, `--in-place` targets, or non-mappable descriptors.
read_input_view :: proc(path: string, stdin_override: Maybe([]u8), stderr_w: io.Writer, alloc: runtime.Allocator, allow_mmap := true) -> (view: Input_View, ok: bool) {
	if path == "-" {
		if sb, has := stdin_override.?; has {
			return {data = sb, backing = .Borrowed, alloc = alloc}, true
		}
	}
	f, close_f, size_hint, is_regular, fok := open_readable_file(path, true, stderr_w, alloc)
	if !fok { return {}, false }
	defer if close_f { os.close(f) }

	if allow_mmap && close_f && is_regular && size_hint >= MMAP_MIN_BYTES {
		if mapped, mh, mok := map_readonly_file(f, size_hint); mok {
			return {data = mapped, backing = .Mapped, map_handle = mh, alloc = alloc}, true
		}
	}
	b, rok := read_open_file_heap(f, path, size_hint, stderr_w, alloc)
	if !rok { return {}, false }
	return {data = b, backing = .Heap, alloc = alloc}, true
}

read_input_bytes :: proc(path: string, stdin_override: Maybe([]u8), stderr_w: io.Writer, alloc: runtime.Allocator) -> (data: []u8, owned: bool, ok: bool) {
	if path == "-" {
		if sb, has := stdin_override.?; has { return sb, false, true }
	}
	b, rok := read_path_or_stdin(path, true, stderr_w, alloc)
	return b, rok, rok
}
