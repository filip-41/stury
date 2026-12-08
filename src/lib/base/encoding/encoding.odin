package encoding

import "base:intrinsics"
import "base:runtime"
import "core:unicode/utf8"

// Non-UTF-8 input transcoding to UTF-8 with BOM detection, zero-copy UTF-8/ASCII fast paths,
// strict byte-offset error reporting, optional U+FFFD replacement, and output size limits.

Encoding :: enum u8 {
	Auto,
	Utf_8,
	Utf_16,
	Utf_16_Le,
	Utf_16_Be,
	Utf_32,
	Utf_32_Le,
	Utf_32_Be,
	Latin1,
	Windows_1252,
}

Error_Kind :: enum u8 {
	None,
	Invalid_Sequence,
	Truncated_Sequence,
	Output_Limit_Exceeded,
	Out_Of_Memory,
}

Error :: struct {
	kind:   Error_Kind,
	offset: int, // byte offset in `src` where the error occurred
}

Options :: struct {
	max_output_bytes: u64,  // maximum UTF-8 output bytes allowed (0 = unlimited)
	replace_invalid:  bool, // emit U+FFFD instead of returning `.Invalid_Sequence` / `.Truncated_Sequence`
	keep_bom:         bool, // preserve a leading BOM instead of stripping it
}

@(private = "file", rodata)
WIN1252_C1 := [32]rune {
	0x20AC, 0x0000, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, // 0x80..0x87
	0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x0000, 0x017D, 0x0000, // 0x88..0x8F
	0x0000, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, // 0x90..0x97
	0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x0000, 0x017E, 0x0178, // 0x98..0x9F
}

@(private = "file", rodata)
UTF8_REPLACEMENT := [3]u8{0xEF, 0xBF, 0xBD}

@(private = "file")
Name_Alias :: struct {
	norm: string,
	enc:  Encoding,
}

@(private = "file", rodata)
NAME_ALIASES := [?]Name_Alias {
	{"auto",        .Auto},
	{"utf8",        .Utf_8},
	{"utf16",       .Utf_16},
	{"utf16le",     .Utf_16_Le},
	{"utf16be",     .Utf_16_Be},
	{"utf32",       .Utf_32},
	{"utf32le",     .Utf_32_Le},
	{"utf32be",     .Utf_32_Be},
	{"latin1",      .Latin1},
	{"iso88591",    .Latin1},
	{"l1",          .Latin1},
	{"windows1252", .Windows_1252},
	{"cp1252",      .Windows_1252},
	{"win1252",     .Windows_1252},
	{"ansi",        .Windows_1252},
}

// Canonical name of an `Encoding`.
@(require_results)
encoding_name :: proc "contextless" (enc: Encoding) -> string {
	switch enc {
	case .Auto:         return "auto"
	case .Utf_8:        return "utf-8"
	case .Utf_16:       return "utf-16"
	case .Utf_16_Le:    return "utf-16le"
	case .Utf_16_Be:    return "utf-16be"
	case .Utf_32:       return "utf-32"
	case .Utf_32_Le:    return "utf-32le"
	case .Utf_32_Be:    return "utf-32be"
	case .Latin1:       return "latin1"
	case .Windows_1252: return "windows-1252"
	}
	return "unknown"
}

// Parses an encoding name or alias (ASCII case-insensitive, ignoring `-`, `_`, and whitespace).
@(require_results)
parse_encoding :: proc "contextless" (name: string) -> (enc: Encoding, ok: bool) {
	if len(name) == 0 {
		return .Auto, false
	}
	buf: [32]u8
	n := 0
	for i in 0 ..< len(name) {
		c := name[i]
		if c == '-' || c == '_' || c == ' ' || c == '\t' {
			continue
		}
		if n >= len(buf) {
			return .Auto, false
		}
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		buf[n] = c
		n += 1
	}
	if n == 0 {
		return .Auto, false
	}
	key := string(buf[:n])
	for a in NAME_ALIASES {
		if a.norm == key {
			return a.enc, true
		}
	}
	return .Auto, false
}

// Detects a leading Byte Order Mark with exact precedence:
// UTF-32 BE/LE (4 bytes) before UTF-8 (3 bytes) and UTF-16 BE/LE (2 bytes).
@(require_results)
detect_bom :: proc "contextless" (src: []u8) -> (enc: Encoding, bom_len: int) {
	if len(src) >= 4 {
		if src[0] == 0x00 && src[1] == 0x00 && src[2] == 0xFE && src[3] == 0xFF {
			return .Utf_32_Be, 4
		}
		if src[0] == 0xFF && src[1] == 0xFE && src[2] == 0x00 && src[3] == 0x00 {
			return .Utf_32_Le, 4
		}
	}
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		return .Utf_8, 3
	}
	if len(src) >= 2 {
		if src[0] == 0xFE && src[1] == 0xFF {
			return .Utf_16_Be, 2
		}
		if src[0] == 0xFF && src[1] == 0xFE {
			return .Utf_16_Le, 2
		}
	}
	return .Auto, 0
}

@(private = "file")
is_all_ascii :: proc "contextless" (src: []u8) -> bool #no_bounds_check {
	i := 0
	n := len(src)
	p := raw_data(src)
	for n - i >= 8 {
		w := intrinsics.unaligned_load((^u64)(p[i:]))
		if (w & 0x8080808080808080) != 0 {
			return false
		}
		i += 8
	}
	for i < n {
		if (src[i] & 0x80) != 0 {
			return false
		}
		i += 1
	}
	return true
}

// Validates a UTF-8 byte sequence starting at `pos`; returns length consumed (1..=4) if valid,
// or (subpart_len, kind) if invalid/truncated (maximal subpart per Unicode / WHATWG §8.1.1).
@(private = "file")
utf8_step :: proc "contextless" (src: []u8, pos: int) -> (step: int, kind: Error_Kind) #no_bounds_check {
	b0 := src[pos]
	if b0 < 0x80 {
		return 1, .None
	}
	rem := len(src) - pos
	if b0 < 0xC2 || b0 > 0xF4 {
		return 1, .Invalid_Sequence
	}
	if b0 < 0xE0 {
		if rem < 2 {
			return rem, .Truncated_Sequence
		}
		if (src[pos + 1] & 0xC0) != 0x80 {
			return 1, .Invalid_Sequence
		}
		return 2, .None
	}
	if b0 < 0xF0 {
		if rem < 2 {
			return 1, .Truncated_Sequence
		}
		b1 := src[pos + 1]
		lo := u8(0xA0) if b0 == 0xE0 else u8(0x80)
		hi := u8(0x9F) if b0 == 0xED else u8(0xBF)
		if b1 < lo || b1 > hi {
			return 1, .Invalid_Sequence
		}
		if rem < 3 {
			return 2, .Truncated_Sequence
		}
		if (src[pos + 2] & 0xC0) != 0x80 {
			return 2, .Invalid_Sequence
		}
		return 3, .None
	}
	// 4-byte sequence: 0xF0..0xF4
	if rem < 2 {
		return 1, .Truncated_Sequence
	}
	b1 := src[pos + 1]
	lo := u8(0x90) if b0 == 0xF0 else u8(0x80)
	hi := u8(0x8F) if b0 == 0xF4 else u8(0xBF)
	if b1 < lo || b1 > hi {
		return 1, .Invalid_Sequence
	}
	if rem < 3 {
		return 2, .Truncated_Sequence
	}
	if (src[pos + 2] & 0xC0) != 0x80 {
		return 2, .Invalid_Sequence
	}
	if rem < 4 {
		return 3, .Truncated_Sequence
	}
	if (src[pos + 3] & 0xC0) != 0x80 {
		return 3, .Invalid_Sequence
	}
	return 4, .None
}

@(private = "file")
append_bytes_checked :: proc(dst: ^[dynamic]u8, data: []u8, max_out: u64, offset: int) -> Error {
	if max_out > 0 && (u64(len(data)) > max_out || u64(len(dst^)) > max_out - u64(len(data))) {
		return Error{kind = .Output_Limit_Exceeded, offset = offset}
	}
	old_len := len(dst^)
	if _, aerr := append(dst, ..data); aerr != nil || len(dst^) != old_len + len(data) {
		return Error{kind = .Out_Of_Memory, offset = offset}
	}
	return {}
}

@(private = "file")
append_replacement_checked :: proc(dst: ^[dynamic]u8, max_out: u64, offset: int) -> Error {
	rep := UTF8_REPLACEMENT
	return append_bytes_checked(dst, rep[:], max_out, offset)
}

@(private = "file")
append_rune_checked :: proc(dst: ^[dynamic]u8, r: rune, max_out: u64, offset: int) -> Error {
	enc, n := utf8.encode_rune(r)
	return append_bytes_checked(dst, enc[:n], max_out, offset)
}

@(private = "file")
make_transcode_buf :: proc(est_in: int, max_out: u64, err_offset: int, allocator: runtime.Allocator) -> (dst: [dynamic]u8, err: Error) {
	est := est_in
	if max_out > 0 && u64(est) > max_out {
		est = int(min(max_out, u64(max(int))))
	}
	merr: runtime.Allocator_Error
	dst, merr = make([dynamic]u8, 0, est, allocator)
	if merr != nil || (est > 0 && cap(dst) < est) {
		delete(dst)
		return nil, Error{kind = .Out_Of_Memory, offset = err_offset}
	}
	return dst, {}
}

@(private = "file")
transcode_utf8 :: proc(src: []u8, start: int, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) {
	body := src[start:]
	// Fast path: 8-byte SWAR ASCII skip + UTF-8 scan; if all valid, return zero-copy slice.
	pos := 0
	first_bad := -1
	first_kind := Error_Kind.None
	body_ptr := raw_data(body)
	body_len := len(body)
	for pos < body_len {
		for body_len - pos >= 8 {
			w := intrinsics.unaligned_load((^u64)(body_ptr[pos:]))
			if (w & 0x8080808080808080) != 0 {
				break
			}
			pos += 8
		}
		if pos >= body_len {
			break
		}
		if body[pos] < 0x80 {
			pos += 1
			continue
		}
		step, kind := utf8_step(body, pos)
		if kind != .None {
			first_bad = pos
			first_kind = kind
			break
		}
		pos += step
	}

	if first_bad < 0 {
		if opts.max_output_bytes > 0 && u64(len(body)) > opts.max_output_bytes {
			return nil, false, Error{kind = .Output_Limit_Exceeded, offset = start + int(opts.max_output_bytes)}
		}
		return body, false, {}
	}
	if !opts.replace_invalid {
		return nil, false, Error{kind = first_kind, offset = start + first_bad}
	}

	est := len(body) + 16 if len(body) <= max(int) - 16 else max(int)
	dst, berr := make_transcode_buf(est, opts.max_output_bytes, start, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }
	if first_bad > 0 {
		if e := append_bytes_checked(&dst, body[:first_bad], opts.max_output_bytes, start); e.kind != .None {
			return nil, false, e
		}
	}
	p := first_bad
	for p < len(body) {
		if body[p] < 0x80 {
			run_start := p
			for p < len(body) && body[p] < 0x80 {
				p += 1
			}
			if e := append_bytes_checked(&dst, body[run_start:p], opts.max_output_bytes, start + run_start); e.kind != .None {
				return nil, false, e
			}
			continue
		}
		step, kind := utf8_step(body, p)
		if kind == .None {
			if e := append_bytes_checked(&dst, body[p:p + step], opts.max_output_bytes, start + p); e.kind != .None {
				return nil, false, e
			}
		} else {
			if e := append_replacement_checked(&dst, opts.max_output_bytes, start + p); e.kind != .None {
				return nil, false, e
			}
		}
		p += step
	}
	shrink(&dst)
	return dst[:], true, {}
}

// Precondition: `pos + 2 <= len(src)`.
@(private = "file")
read_u16 :: #force_inline proc "contextless" (src: []u8, pos: int, big_endian: bool) -> u16 #no_bounds_check {
	if big_endian {
		return (u16(src[pos]) << 8) | u16(src[pos + 1])
	}
	return u16(src[pos]) | (u16(src[pos + 1]) << 8)
}

// Precondition: `pos + 4 <= len(src)`.
@(private = "file")
read_u32 :: #force_inline proc "contextless" (src: []u8, pos: int, big_endian: bool) -> u32 #no_bounds_check {
	if big_endian {
		return (u32(src[pos]) << 24) | (u32(src[pos + 1]) << 16) | (u32(src[pos + 2]) << 8) | u32(src[pos + 3])
	}
	return u32(src[pos]) | (u32(src[pos + 1]) << 8) | (u32(src[pos + 2]) << 16) | (u32(src[pos + 3]) << 24)
}

@(private = "file")
transcode_utf16 :: proc(src: []u8, start: int, big_endian: bool, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) {
	dst, berr := make_transcode_buf((len(src) - start) / 2, opts.max_output_bytes, start, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }

	pos := start
	for pos + 2 <= len(src) {
		u := read_u16(src, pos, big_endian)
		if u < 0xD800 || u > 0xDFFF {
			if e := append_rune_checked(&dst, rune(u), opts.max_output_bytes, pos); e.kind != .None {
				return nil, false, e
			}
			pos += 2
			continue
		}
		if u <= 0xDBFF {
			// High surrogate: requires trailing low surrogate.
			if pos + 4 > len(src) {
				if !opts.replace_invalid {
					return nil, false, Error{kind = .Truncated_Sequence, offset = pos}
				}
				if e := append_replacement_checked(&dst, opts.max_output_bytes, pos); e.kind != .None {
					return nil, false, e
				}
				pos += 2
				continue
			}
			lo := read_u16(src, pos + 2, big_endian)
			if lo < 0xDC00 || lo > 0xDFFF {
				if !opts.replace_invalid {
					return nil, false, Error{kind = .Invalid_Sequence, offset = pos}
				}
				if e := append_replacement_checked(&dst, opts.max_output_bytes, pos); e.kind != .None {
					return nil, false, e
				}
				pos += 2
				continue
			}
			cp := rune(0x10000) + (rune(u - 0xD800) << 10) + rune(lo - 0xDC00)
			if e := append_rune_checked(&dst, cp, opts.max_output_bytes, pos); e.kind != .None {
				return nil, false, e
			}
			pos += 4
			continue
		}
		// Lone low surrogate (0xDC00..0xDFFF).
		if !opts.replace_invalid {
			return nil, false, Error{kind = .Invalid_Sequence, offset = pos}
		}
		if e := append_replacement_checked(&dst, opts.max_output_bytes, pos); e.kind != .None {
			return nil, false, e
		}
		pos += 2
	}

	if pos < len(src) {
		if !opts.replace_invalid {
			return nil, false, Error{kind = .Truncated_Sequence, offset = pos}
		}
		if e := append_replacement_checked(&dst, opts.max_output_bytes, pos); e.kind != .None {
			return nil, false, e
		}
	}

	shrink(&dst)
	return dst[:], true, {}
}

@(private = "file")
transcode_utf32 :: proc(src: []u8, start: int, big_endian: bool, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) {
	dst, berr := make_transcode_buf((len(src) - start) / 4, opts.max_output_bytes, start, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }

	pos := start
	for pos + 4 <= len(src) {
		cp := read_u32(src, pos, big_endian)
		if cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
			if !opts.replace_invalid {
				return nil, false, Error{kind = .Invalid_Sequence, offset = pos}
			}
			if e := append_replacement_checked(&dst, opts.max_output_bytes, pos); e.kind != .None {
				return nil, false, e
			}
		} else {
			if e := append_rune_checked(&dst, rune(cp), opts.max_output_bytes, pos); e.kind != .None {
				return nil, false, e
			}
		}
		pos += 4
	}

	if pos < len(src) {
		if !opts.replace_invalid {
			return nil, false, Error{kind = .Truncated_Sequence, offset = pos}
		}
		if e := append_replacement_checked(&dst, opts.max_output_bytes, pos); e.kind != .None {
			return nil, false, e
		}
	}

	shrink(&dst)
	return dst[:], true, {}
}

@(private = "file")
transcode_single_byte :: proc(src: []u8, win1252: bool, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) {
	if is_all_ascii(src) {
		if opts.max_output_bytes > 0 && u64(len(src)) > opts.max_output_bytes {
			return nil, false, Error{kind = .Output_Limit_Exceeded, offset = int(opts.max_output_bytes)}
		}
		return src, false, {}
	}
	dst, berr := make_transcode_buf(len(src), opts.max_output_bytes, 0, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }

	for b, i in src {
		if b < 0x80 {
			if opts.max_output_bytes > 0 && u64(len(dst)) >= opts.max_output_bytes {
				return nil, false, Error{kind = .Output_Limit_Exceeded, offset = i}
			}
			old_len := len(dst)
			if _, aerr := append(&dst, b); aerr != nil || len(dst) != old_len + 1 {
				return nil, false, Error{kind = .Out_Of_Memory, offset = i}
			}
			continue
		}
		r: rune
		if win1252 && b < 0xA0 {
			r = WIN1252_C1[b - 0x80]
			if r == 0 {
				if !opts.replace_invalid {
					return nil, false, Error{kind = .Invalid_Sequence, offset = i}
				}
				if e := append_replacement_checked(&dst, opts.max_output_bytes, i); e.kind != .None {
					return nil, false, e
				}
				continue
			}
		} else {
			r = rune(b)
		}
		if e := append_rune_checked(&dst, r, opts.max_output_bytes, i); e.kind != .None {
			return nil, false, e
		}
	}
	shrink(&dst)
	return dst[:], true, {}
}

// Transcodes `src` from `enc` to valid UTF-8.
// Uses a zero-copy fast path (`owned == false`) when `src` is already valid UTF-8 or pure ASCII.
// When `owned` is true, caller frees `out` with `delete(out, allocator)`.
@(require_results)
transcode_to_utf8 :: proc(
	src: []u8,
	enc: Encoding = .Auto,
	opts := Options{},
	allocator := context.allocator,
) -> (
	out: []u8,
	detected: Encoding,
	owned: bool,
	err: Error,
) {
	eff := enc
	start := 0

	switch enc {
	case .Auto:
		bom_enc, bom_len := detect_bom(src)
		if bom_len > 0 {
			eff = bom_enc
			if !opts.keep_bom {
				start = bom_len
			}
		} else {
			eff = .Utf_8
		}
	case .Utf_8:
		if !opts.keep_bom && len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
			start = 3
		}
	case .Utf_16:
		if len(src) >= 2 && src[0] == 0xFE && src[1] == 0xFF {
			eff = .Utf_16_Be
			if !opts.keep_bom {
				start = 2
			}
		} else if len(src) >= 2 && src[0] == 0xFF && src[1] == 0xFE {
			eff = .Utf_16_Le
			if !opts.keep_bom {
				start = 2
			}
		} else {
			eff = .Utf_16_Be
		}
	case .Utf_16_Le:
		if !opts.keep_bom && len(src) >= 2 && src[0] == 0xFF && src[1] == 0xFE {
			start = 2
		}
	case .Utf_16_Be:
		if !opts.keep_bom && len(src) >= 2 && src[0] == 0xFE && src[1] == 0xFF {
			start = 2
		}
	case .Utf_32:
		if len(src) >= 4 && src[0] == 0x00 && src[1] == 0x00 && src[2] == 0xFE && src[3] == 0xFF {
			eff = .Utf_32_Be
			if !opts.keep_bom {
				start = 4
			}
		} else if len(src) >= 4 && src[0] == 0xFF && src[1] == 0xFE && src[2] == 0x00 && src[3] == 0x00 {
			eff = .Utf_32_Le
			if !opts.keep_bom {
				start = 4
			}
		} else {
			eff = .Utf_32_Be
		}
	case .Utf_32_Le:
		if !opts.keep_bom && len(src) >= 4 && src[0] == 0xFF && src[1] == 0xFE && src[2] == 0x00 && src[3] == 0x00 {
			start = 4
		}
	case .Utf_32_Be:
		if !opts.keep_bom && len(src) >= 4 && src[0] == 0x00 && src[1] == 0x00 && src[2] == 0xFE && src[3] == 0xFF {
			start = 4
		}
	case .Latin1, .Windows_1252:
	}

	detected = eff
	switch eff {
	case .Auto, .Utf_8:
		out, owned, err = transcode_utf8(src, start, opts, allocator)
	case .Utf_16, .Utf_16_Be:
		out, owned, err = transcode_utf16(src, start, true, opts, allocator)
	case .Utf_16_Le:
		out, owned, err = transcode_utf16(src, start, false, opts, allocator)
	case .Utf_32, .Utf_32_Be:
		out, owned, err = transcode_utf32(src, start, true, opts, allocator)
	case .Utf_32_Le:
		out, owned, err = transcode_utf32(src, start, false, opts, allocator)
	case .Latin1:
		out, owned, err = transcode_single_byte(src, false, opts, allocator)
	case .Windows_1252:
		out, owned, err = transcode_single_byte(src, true, opts, allocator)
	}
	return
}
