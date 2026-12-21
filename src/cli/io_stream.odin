package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "stury:engine"
import "stury:lib/base/spell"

@(private)
has_utf8_bom :: #force_inline proc "contextless" (b: []u8) -> bool {
	return spell.bom_length(b) > 0
}

@(private)
is_empty_after_bom :: proc(src: []u8) -> bool {
	s := src[3:] if has_utf8_bom(src) else src
	return len(bytes.trim_space(s)) == 0
}

// Streaming byte source for a single path or stdin.
// Slices returned by `byte_stream_next_raw_line` view `buf` directly and stay valid until the next
// `byte_stream_next_*` call or `byte_stream_close`, because compaction happens only before scanning/refilling.
@(private)
Byte_Stream :: struct {
	file:              ^os.File,
	close_file:        bool,
	mem_buf:           []u8,
	mem_off:           int,
	buf:               [dynamic]u8,
	off:               int,
	eof:               bool,
	bulk_read:         bool,
	budget_exceeded:   bool,
	transcoded:        bool,
	max_buf:           u64,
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
		buf: [dynamic]u8
		buf.allocator = alloc
		return {file = os.stdin, buf = buf, alloc = alloc}, true
	}
	f, close_f, _, _, fok := open_readable_file(path, false, stderr_w, alloc)
	if !fok { return {}, false }
	buf: [dynamic]u8
	buf.allocator = alloc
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
byte_stream_fill :: proc(bs: ^Byte_Stream, no_flush := false) -> bool {
	if bs.eof || bs.file == nil { return false }
	if !no_flush {
		if bs.before_read_fn != nil {
			bs.before_read_fn(bs.before_read_data)
		}
		if bs.flush_before_read != nil && bs.flush_before_read.cursor > 0 {
			_ = out_stream_flush(bs.flush_before_read)
		}
	}
	byte_stream_compact(bs, force = true)
	old_len := len(bs.buf)
	if bs.max_buf > 0 && u64(old_len) >= bs.max_buf {
		probe: [1]u8
		n, err := os.read(bs.file, probe[:])
		if n > 0 {
			bs.budget_exceeded = true
			bs.eof = true
			return false
		}
		if err != nil && err != io.Error.EOF && err != os.General_Error.Broken_Pipe {
			bs.err = err
		}
		bs.eof = true
		return false
	}
	want := (1 << 20) if bs.bulk_read else (16 * 1024 if cap(bs.buf) == 0 else min(cap(bs.buf) - old_len, 64 * 1024) if cap(bs.buf) - old_len >= 4096 else 64 * 1024)
	if bs.max_buf > 0 {
		rem_lim := bs.max_buf - u64(old_len)
		if rem_lim < u64(want) {
			want = int(rem_lim)
		}
	}
	if rerr := non_zero_reserve(&bs.buf, old_len + want); rerr != nil {
		bs.err = rerr
		bs.eof = true
		return false
	}
	n, err := os.read(bs.file, raw_data(bs.buf)[old_len:old_len + want])
	if n > 0 {
		if n >= 64 * 1024 {
			bs.bulk_read = true
		} else if n >= 16 * 1024 && cap(bs.buf) < 64 * 1024 {
			_ = non_zero_reserve(&bs.buf, old_len + n + 64 * 1024)
		}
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

@(private)
byte_stream_next_frame :: proc(
	bs: ^Byte_Stream,
	kind: engine.Stream_Frame_Kind,
	spec: engine.Spec,
	opts: engine.Frame_Options,
	st: ^engine.Record_Framer,
) -> (span: []u8, fr: engine.Record_Frame, has: bool, err: os.Error) {
	byte_stream_compact(bs)
	for {
		if bs.err != nil || bs.budget_exceeded {
			return nil, fr, false, bs.err
		}
		rem := byte_stream_unread(bs)
		fr = engine.next_record_span(rem, bs.eof, kind, spec, opts, st)
		switch fr.status {
		case .Ready:
			span = rem[fr.lo:fr.hi]
			byte_stream_consume(bs, fr.consume)
			return span, fr, true, nil
		case .Eof:
			if fr.consume > 0 {
				byte_stream_consume(bs, fr.consume)
			}
			return nil, fr, false, bs.err
		case .Need_More:
			if fr.consume > 0 {
				byte_stream_consume(bs, fr.consume)
			}
			if !byte_stream_fill(bs) {
				if bs.err != nil || bs.budget_exceeded {
					return nil, fr, false, bs.err
				}
			}
		}
	}
}

@(private)
STREAM_BATCH_TARGET :: 4 << 20

// Returns the next zero-copy delimiter/row-aligned batch from `bs` (up to `target` capped by
// `bs.max_buf`, or a single longer record) without consuming it; caller calls
// `byte_stream_consume(bs, len(batch))`.
// Interactive pipes break early once a complete record is buffered and no more bytes are ready.
@(private)
byte_stream_next_engine_batch :: proc(
	bs: ^Byte_Stream,
	target: int,
	kind: engine.Stream_Frame_Kind,
	spec: engine.Spec,
	opts: engine.Frame_Options,
) -> (batch: []u8, fr: engine.Record_Frame, has: bool) {
	byte_stream_compact(bs)
	eff_target := int(min(u64(target), bs.max_buf)) if bs.max_buf > 0 else target
	min_target := 2 if kind == .Seq else 1
	if eff_target < min_target { eff_target = min_target }

	st: engine.Record_Framer
	for {
		for !bs.eof {
			rem := byte_stream_unread(bs)
			if len(rem) >= eff_target {
				break
			}
			if len(rem) > 0 && !fd_has_buffered_data(bs.file) {
				probe_st := st
				probe := engine.next_record_batch(rem, false, eff_target, kind, spec, opts, &probe_st)
				if probe.status == .Ready {
					if probe.lo > 0 {
						byte_stream_consume(bs, probe.lo)
					}
					return rem[probe.lo:probe.hi], probe, true
				}
				st = probe_st
				if probe.consume > 0 {
					byte_stream_consume(bs, probe.consume)
				}
				if !byte_stream_fill(bs, no_flush = false) {
					break
				}
				continue
			}
			if !byte_stream_fill(bs, no_flush = len(rem) > 0) {
				break
			}
		}
		if bs.err != nil || bs.budget_exceeded {
			return nil, {}, false
		}
		rem := byte_stream_unread(bs)
		fr = engine.next_record_batch(rem, bs.eof, eff_target, kind, spec, opts, &st)
		switch fr.status {
		case .Ready:
			if fr.lo > 0 {
				byte_stream_consume(bs, fr.lo)
			}
			return rem[fr.lo:fr.hi], fr, true
		case .Eof:
			if fr.consume > 0 {
				byte_stream_consume(bs, fr.consume)
			}
			return nil, fr, false
		case .Need_More:
			if fr.consume > 0 {
				byte_stream_consume(bs, fr.consume)
			}
			if !byte_stream_fill(bs, no_flush = false) {
				if bs.err != nil || bs.budget_exceeded {
					return nil, {}, false
				}
			}
		}
	}
}

// Reads one complete JSON value from a streaming byte source, returning its raw slice in `out`
// and updating `lines_before` (0-based newline count) and `col_before` (0-based column on the current line).
byte_stream_next_json_value :: proc(bs: ^Byte_Stream, out: ^[dynamic]u8, lines_before, col_before: ^i64) -> (has: bool, start_line: i64, start_col: i64, err: os.Error) {
	clear(out)
	st := engine.Record_Framer{line = lines_before^, col = col_before^}
	span, fr, ok, ferr := byte_stream_next_frame(bs, .Json_Values, nil, {}, &st)
	lines_before^ = st.line
	col_before^ = st.col
	if !ok {
		return false, fr.start_line, fr.start_col, ferr
	}
	if _, aerr := append(out, ..span); aerr != nil {
		return false, fr.start_line, fr.start_col, aerr
	}
	return true, fr.start_line, fr.start_col, nil
}

// Reads one complete DSV (CSV/TSV) row including its trailing newline, respecting RFC 4180 quotes for CSV.
@(private)
byte_stream_next_dsv_row :: proc(
	bs: ^Byte_Stream,
	is_csv: bool,
	out: ^[dynamic]u8,
	lines_before: ^i64,
	lazy_quotes := false,
	delim := u8(','),
	comment := u8(0),
) -> (has: bool, start_line: i64, err: os.Error) {
	clear(out)
	st := engine.Record_Framer{line = lines_before^}
	sp := engine.spec_of_id(.Csv) if is_csv else engine.spec_of_id(.Tsv)
	opts := engine.Frame_Options{delim = delim, comment = comment, lazy_quotes = lazy_quotes}
	span, fr, ok, ferr := byte_stream_next_frame(bs, .Dsv_Lines, sp, opts, &st)
	lines_before^ = st.line
	if !ok {
		return false, fr.start_line, ferr
	}
	if _, aerr := append(out, ..span); aerr != nil {
		return false, fr.start_line, aerr
	}
	return true, fr.start_line, nil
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
			if bs.err != nil || bs.budget_exceeded { return false, false, bs.err }
			rem = byte_stream_unread(bs)
			if len(rem) == 0 { return false, false, nil }
			line_out^ = string(rem)
			byte_stream_consume(bs, len(rem))
			return true, false, nil
		}
	}
}

// Reads next LF- or RS-bounded span for streaming NDJSON/`.Seq` in bounded O(record) memory.
byte_stream_next_delim_span :: proc(bs: ^Byte_Stream, delim: u8, span_out: ^[]u8, copy_buf: ^[dynamic]u8) -> (has: bool, had_delim: bool, err: os.Error) {
	kind := engine.Stream_Frame_Kind.Seq if delim == 0x1e else .Lines
	st: engine.Record_Framer
	span, fr, ok, ferr := byte_stream_next_frame(bs, kind, nil, {}, &st)
	if !ok {
		return false, false, ferr
	}
	clear(copy_buf)
	if _, aerr := append(copy_buf, ..span); aerr != nil {
		return false, false, aerr
	}
	span_out^ = copy_buf[:]
	return true, fr.had_delim, nil
}

// Returns the next zero-copy delimiter-aligned batch from `bs` (up to `STREAM_BATCH_TARGET`, or a
// single longer record) without consuming it; caller calls `byte_stream_consume(bs, len(batch))`.
// For `delim == '\n'`, the batch ends immediately after the last LF; for `delim == 0x1e` (RFC 7464),
// the batch ends immediately before the last RS at index > 0 so the next batch starts with RS.
@(private)
byte_stream_next_delim_batch :: proc(bs: ^Byte_Stream, delim: u8) -> (batch: []u8, has: bool) {
	kind := engine.Stream_Frame_Kind.Seq if delim == 0x1e else .Lines
	batch, _, has = byte_stream_next_engine_batch(bs, STREAM_BATCH_TARGET, kind, nil, {})
	return batch, has
}

// Binary formats whose valid payloads can start with gzip (`1F 8B`) or zstd (`28 B5 2F FD`) bytes
// (CBOR / MessagePack) skip magic-byte decompression unless the filename carries a compression suffix.
// Arrow IPC and Parquet headers (`PAR1`, `ARROW1`, IPC continuation/length) never collide with those magics.
@(private)
entry_skips_magic_decomp :: #force_inline proc(e: engine.Format_Entry) -> bool {
	return .Magic_Decomp_Collide in e.caps
}

@(private = "file")
byte_stream_drain :: proc(bs: ^Byte_Stream, disp: string, read_lim: u64, stderr_w: io.Writer) -> (ok: bool, data_err: bool) {
	for {
		if read_lim > 0 && u64(len(byte_stream_unread(bs))) > read_lim {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: budget exceeded (%s): input exceeds memory limit (--max-memory)\n", disp)
			}
			return false, true
		}
		if bs.eof || !byte_stream_fill(bs) {
			break
		}
	}
	if bs.budget_exceeded {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: budget exceeded (%s): input exceeds memory limit (--max-memory)\n", disp)
		}
		return false, true
	}
	return bs.err == nil, false
}

// Walks up to 64 leading Zstd/LZ4 skippable frames (`0x184D2A50..0x184D2A5F`) via `peek_at`,
// then detects the compression container from magic bytes.
@(private)
probe_compression_with :: proc(
	peek_at: proc(ctx: rawptr, off: u64, buf: []u8) -> (slice: []u8, io_err: bool),
	ctx: rawptr,
	allow_weak := false,
) -> (comp: engine.Compression_Kind, io_err: bool) {
	buf: [16]u8
	off := u64(0)
	for _ in 0 ..< 64 {
		hdr, err := peek_at(ctx, off, buf[:])
		if err { return .None, true }
		if len(hdr) == 0 { return .None, false }
		if len(hdr) >= 8 && hdr[1] == 0x2A && hdr[2] == 0x4D && hdr[3] == 0x18 && hdr[0] >= 0x50 && hdr[0] <= 0x5F {
			step := 8 + (u64(hdr[4]) | (u64(hdr[5]) << 8) | (u64(hdr[6]) << 16) | (u64(hdr[7]) << 24))
			if off > max(u64) - step { return .None, false }
			off += step
			continue
		}
		c := engine.detect_compression(hdr, allow_weak = allow_weak)
		return .None if (off > 0 && c != .Zstd && c != .Lz4) else c, false
	}
	hdr, err := peek_at(ctx, off, buf[:])
	if err { return .None, true }
	c := engine.detect_compression(hdr, allow_weak = allow_weak)
	return c if (c == .Zstd || c == .Lz4) else .None, false
}

@(private = "file")
byte_stream_replace_buf :: proc(bs: ^Byte_Stream, data: [dynamic]u8) {
	if bs.close_file && bs.file != nil {
		os.close(bs.file)
		bs.close_file = false
	}
	bs.file = nil
	delete(bs.buf)
	bs.buf = data
	bs.mem_buf = data[:]
	bs.mem_off = 0
	bs.off = 0
	bs.eof = true
	bs.budget_exceeded = false
}

@(private = "file", optimization_mode = "favor_size")
report_bs_read_err :: proc(bs: ^Byte_Stream, disp: string, stderr_w: io.Writer) {
	if bs.err == nil { return }
	if disp == "<stdin>" {
		report_stdin_read_error(bs.flush_before_read, stderr_w, bs.err)
	} else if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", disp, format_os_error(bs.err))
	}
}

@(private)
byte_stream_decompress_if_needed :: proc(
	bs: ^Byte_Stream,
	disp: string,
	max_memory: u64,
	stderr_w: io.Writer,
	path := "",
	opts: ^Options = nil,
	spec_hint: engine.Spec = nil,
) -> (ok: bool, comp_err: bool) {
	path_comp, skip_auto_sniff := auto_sniff_compression_policy(path, false)
	decomp_mode := opts.decompress if opts != nil else Decompress_Mode.Auto
	zstd_dict := opts.zstd_dict if opts != nil else nil
	enc := opts.encoding if opts != nil else engine.Encoding.Auto
	lossy := opts.encoding_lossy if opts != nil else false
	read_lim := opts.budget.memory if opts != nil else max_memory

	// 1. Decompression (supports gzip, zstd including >8B skippable frames, zlib, lz4, bzip2, xz).
	check_comp := decomp_mode != .None && (decomp_mode != .Auto || !skip_auto_sniff)
	if check_comp {
		comp := engine.Compression_Kind.None
		if decomp_mode != .Auto {
			comp = decompress_mode_to_kind(decomp_mode)
		} else {
			Peek_Ctx :: struct { bs: ^Byte_Stream, lim: u64, allow_weak: bool }
			can_start_comp_magic :: proc "contextless" (b0: u8, allow_weak: bool) -> bool {
				switch b0 {
				case 0x1f, 0x28, 0x50..=0x5f, 0x78, 0x04, 'B', 0xfd, 'L':
					return true
				case 0x5d:
					return allow_weak
				}
				return allow_weak && (b0 & 0x0f) == 8
			}
			peek_stream :: proc(raw_ctx: rawptr, off: u64, _: []u8) -> ([]u8, bool) {
				c := (^Peek_Ctx)(raw_ctx)
				if off > u64(max(int)) - 10 || (c.lim > 0 && off >= c.lim) { return nil, false }
				if off == 0 {
					if len(byte_stream_unread(c.bs)) == 0 && !c.bs.eof {
						_ = byte_stream_fill(c.bs)
					}
					if c.bs.err != nil { return nil, true }
					u0 := byte_stream_unread(c.bs)
					if len(u0) == 0 || !can_start_comp_magic(u0[0], c.allow_weak) {
						return u0 if len(u0) > 0 else nil, false
					}
				}
				for need := int(off) + 10; len(byte_stream_unread(c.bs)) < need && !c.bs.eof; {
					if (c.lim > 0 && u64(len(byte_stream_unread(c.bs))) >= c.lim) || !byte_stream_fill(c.bs) { break }
				}
				if c.bs.err != nil { return nil, true }
				u := byte_stream_unread(c.bs)
				return u[int(off):] if len(u) > int(off) else nil, false
			}
			pctx := Peek_Ctx{bs, read_lim, path_comp != .None}
			io_err: bool
			comp, io_err = probe_compression_with(peek_stream, &pctx, allow_weak = path_comp != .None)
			if io_err {
				report_bs_read_err(bs, disp, stderr_w)
				return false, false
			}
			if comp == .None { comp = path_comp }
		}
		if comp != .None {
			#partial switch comp {
			case .Gzip, .Zstd, .Zlib, .Lz4, .Bzip2, .Xz:
			case:
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: %s: compressed input not supported (%s)\n", disp, engine.compression_name(comp))
				}
				return false, true
			}
			if dok, derr := byte_stream_drain(bs, disp, read_lim, stderr_w); !dok {
				return false, derr
			}
			raw := byte_stream_unread(bs)
			no_ratio := opts != nil && opts.budget.expansion > 0
			decomp_buf, ok_dec := decompress_input_dyn(comp, raw, disp, effective_decompress_limit(max_memory, opts), stderr_w, bs.alloc, zstd_dict, no_ratio_cap = no_ratio)
			if !ok_dec {
				return false, true
			}
			byte_stream_replace_buf(bs, decomp_buf)
		}
	}

	// 2. Transcoding (UTF-16/UTF-32 BOM auto-detection, declared XML/HTML encoding, explicit `--encoding`, or `--encoding-lossy`).
	bs.transcoded = false
	if len(byte_stream_unread(bs)) == 0 && !bs.eof {
		_ = byte_stream_fill(bs)
	}
	if u0 := byte_stream_unread(bs); len(u0) > 0 && (u0[0] == 0xef || u0[0] == 0xfe || u0[0] == 0xff || u0[0] == 0x00) {
		for len(byte_stream_unread(bs)) < 4 && !bs.eof {
			if !byte_stream_fill(bs) {
				break
			}
		}
	}
	if bs.err != nil {
		report_bs_read_err(bs, disp, stderr_w)
		return false, false
	}
	rem0 := byte_stream_unread(bs)
	if len(rem0) == 0 {
		return true, false
	}
	eff_spec := spec_hint
	if eff_spec == nil && disp != "" && disp != "<stdin>" {
		if e, _, fok := engine.format_of_path(disp); fok {
			eff_spec = engine.spec_of_id(e.id)
		}
	}
	is_raw := opts != nil && opts.raw_input
	bom_enc, bom_len := engine.detect_bom(rem0)
	decl_enc, has_decl := engine.Encoding.Auto, false
	if bom_len == 0 && enc == .Auto && !lossy && !is_raw {
		want_sniff := 0
		if eff_spec != nil {
			if se, sok := engine.entry_of_spec(eff_spec); sok {
				if se.family == .Xml {
					want_sniff = 256
				} else if se.family == .Html {
					want_sniff = 1024
				}
			}
		} else {
			wi := 0
			for wi < len(rem0) && (rem0[wi] == ' ' || rem0[wi] == '\t' || rem0[wi] == '\r' || rem0[wi] == '\n') {
				wi += 1
			}
			if wi < len(rem0) && rem0[wi] == '<' {
				want_sniff = 1024
			}
		}
		for want_sniff > 0 && len(byte_stream_unread(bs)) < want_sniff && !bs.eof {
			if !byte_stream_fill(bs) {
				break
			}
		}
		if bs.err != nil {
			report_bs_read_err(bs, disp, stderr_w)
			return false, false
		}
		rem0 = byte_stream_unread(bs)
		decl_enc, has_decl = engine.detect_declared_encoding(rem0, eff_spec)
	}
	if !transcode_needed(bom_enc, bom_len, has_decl, decl_enc, enc, lossy, is_raw) {
		return true, false
	}
	if dok, derr := byte_stream_drain(bs, disp, read_lim, stderr_w); !dok {
		return false, derr
	}
	raw := byte_stream_unread(bs)
	topts := engine.Transcode_Options{
		replace_invalid  = lossy,
		max_output_bytes = effective_transcode_limit(max_memory, opts),
	}
	call_enc := engine.Encoding.Utf_8 if (is_raw && enc == .Auto && bom_len == 0) else enc
	out, detected, owned, _, terr := engine.maybe_transcode_to_utf8(raw, nil if is_raw else eff_spec, call_enc, topts, bs.alloc)
	if terr.kind != .None {
		report_transcode_error(disp, enc, detected, terr, stderr_w)
		return false, true
	}
	did_transcode := detected != .Auto && detected != .Utf_8
	bs.transcoded = did_transcode
	if owned {
		dyn: [dynamic]u8
		if len(out) > 0 {
			dyn = transmute([dynamic]u8)runtime.Raw_Dynamic_Array{
				data      = raw_data(out),
				len       = len(out),
				cap       = len(out),
				allocator = bs.alloc,
			}
		} else {
			delete(out, bs.alloc)
		}
		byte_stream_replace_buf(bs, dyn)
	} else if len(out) < len(raw) {
		byte_stream_consume(bs, len(raw) - len(out))
	}
	return true, false
}

// Probes up to `engine.PROBE_MAX_BYTES` of unread bytes from `bs` (after decompression/transcoding)
// without consuming them. Returns immediately on fast JSON starts so interactive JSON pipes never
// block waiting for additional reads.
@(private)
byte_stream_probe_format :: proc(bs: ^Byte_Stream, alloc: runtime.Allocator) -> (e: engine.Format_Entry, fr: engine.Framing, probed: bool, err: os.Error) {
	if len(byte_stream_unread(bs)) == 0 && !bs.eof {
		_ = byte_stream_fill(bs)
	}
	if bs.err != nil {
		return {}, .Single, false, bs.err
	}
	// Ensure we have at least one non-whitespace byte past any leading UTF-8 BOM (up to PROBE_MAX_BYTES).
	for !bs.eof && len(byte_stream_unread(bs)) < engine.PROBE_MAX_BYTES {
		rem := byte_stream_unread(bs)
		start := 3 if has_utf8_bom(rem) else 0
		has_non_ws := false
		for i := start; i < len(rem); i += 1 {
			c := rem[i]
			if c != ' ' && c != '\t' && c != '\n' && c != '\r' {
				has_non_ws = true
				break
			}
		}
		if has_non_ws {
			break
		}
		if !byte_stream_fill(bs) {
			break
		}
	}
	if bs.err != nil {
		return {}, .Single, false, bs.err
	}
	rem := byte_stream_unread(bs)
	if len(rem) == 0 || engine.probe_is_fast_json_start(rem) {
		return {}, .Single, false, nil
	}
	// Non-JSON-looking prefix: fill up to `engine.PROBE_MAX_BYTES` (or EOF) for bounded try-parse,
	// re-checking `probe_is_fast_json_start` after each read so chunked JSON tokens (`t`+`rue\n`,
	// `-`+`42\n`, `[`+`"hello"]\n`) never block waiting for 8 KiB on live pipes.
	for !bs.eof && len(byte_stream_unread(bs)) < engine.PROBE_MAX_BYTES {
		if !byte_stream_fill(bs) {
			break
		}
		if engine.probe_is_fast_json_start(byte_stream_unread(bs)) {
			return {}, .Single, false, nil
		}
	}
	if bs.err != nil {
		return {}, .Single, false, bs.err
	}
	pe, pfr, pok := engine.probe_content_format(byte_stream_unread(bs), alloc)
	return pe, pfr, pok, nil
}

// Drains all remaining unread bytes from `bs` into a caller-owned `[]u8` slice.
@(private)
byte_stream_take_drained :: proc(bs: ^Byte_Stream, disp: string, max_bytes: u64, stderr_w: io.Writer, alloc: runtime.Allocator) -> (data: []u8, ok: bool, data_err: bool) {
	if dok, derr := byte_stream_drain(bs, disp, max_bytes, stderr_w); !dok {
		return nil, false, derr
	}
	rem := byte_stream_unread(bs)
	out, aerr := make([]u8, len(rem), alloc)
	if aerr != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not read %s: out of memory\n", disp)
		}
		return nil, false, true
	}
	copy(out, rem)
	byte_stream_consume(bs, len(rem))
	return out, true, false
}
