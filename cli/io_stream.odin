package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "stury:engine"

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
	old_len := len(bs.buf)
	if rerr := non_zero_reserve(&bs.buf, old_len + 65536); rerr != nil {
		bs.err = rerr
		bs.eof = true
		return false
	}
	n, err := os.read(bs.file, raw_data(bs.buf)[old_len:old_len + 65536])
	if n > 0 {
		non_zero_resize(&bs.buf, old_len + n)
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
				if has_rs && scan_pos <= 1 {
					collapsed := false
					for len(rem) > 1 && rem[1] == delim {
						byte_stream_consume(bs, 1)
						rem = byte_stream_unread(bs)
						collapsed = true
					}
					if collapsed { scan_pos = 0 }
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

// Binary formats whose valid payloads can start with gzip (`1F 8B`) or zstd (`28 B5 2F FD`) bytes
// (CBOR / MessagePack) skip magic-byte decompression unless the filename carries a compression suffix.
// Arrow IPC and Parquet headers (`PAR1`, `ARROW1`, IPC continuation/length) never collide with those magics.
@(private)
entry_skips_magic_decomp :: #force_inline proc(e: engine.Format_Entry) -> bool {
	return .Magic_Decomp_Collide in e.caps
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
			fmt.wprintf(stderr_w, "stury: error: %s: compressed input not supported (%s)\n", disp, engine.compression_name(comp))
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
