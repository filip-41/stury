package encoding

import "base:intrinsics"
import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Input character-encoding detection (BOM precedence) and transcoding to UTF-8,
// with zero-copy UTF-8/ASCII fast paths, byte-offset errors, optional U+FFFD repair,
// and output size limits.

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

// Strict Microsoft CP1252 mapping for 0x80..0x9F; zero entries (0x81, 0x8D, 0x8F, 0x90, 0x9D)
// are undefined and rejected unless `replace_invalid` is set (no WHATWG C1 passthrough).
@(private = "file", rodata)
WIN1252_C1 := [32]u16 {
	0x20AC, 0x0000, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, // 0x80..0x87
	0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x0000, 0x017D, 0x0000, // 0x88..0x8F
	0x0000, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, // 0x90..0x97
	0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x0000, 0x017E, 0x0178, // 0x98..0x9F
}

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

// Parses an encoding name or alias (ASCII case-insensitive, ignoring `-`, `_`, and ASCII whitespace).
@(require_results)
parse_encoding :: proc "contextless" (name: string) -> (enc: Encoding, ok: bool) {
	if len(name) == 0 {
		return .Auto, false
	}
	buf: [32]u8
	n := 0
	for i in 0 ..< len(name) {
		c := name[i]
		if c == '-' || c == '_' || c == ' ' || c == '\t' || c == '\r' || c == '\n' {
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

// Precondition: `len(src) - pos >= 2`.
@(private = "file", require_results)
read_u16 :: #force_inline proc "contextless" ($BE: bool, src: []u8, pos: int) -> u16 #no_bounds_check {
	p := raw_data(src)[pos:]
	when BE {
		return u16(intrinsics.unaligned_load((^u16be)(p)))
	} else {
		return u16(intrinsics.unaligned_load((^u16le)(p)))
	}
}

// Precondition: `len(src) - pos >= 4`.
@(private = "file", require_results)
read_u32 :: #force_inline proc "contextless" ($BE: bool, src: []u8, pos: int) -> u32 #no_bounds_check {
	p := raw_data(src)[pos:]
	when BE {
		return u32(intrinsics.unaligned_load((^u32be)(p)))
	} else {
		return u32(intrinsics.unaligned_load((^u32le)(p)))
	}
}

@(private = "file", require_results)
utf32_bom :: proc "contextless" (src: []u8) -> Encoding {
	if len(src) >= 4 {
		switch read_u32(true, src, 0) {
		case 0x0000FEFF: return .Utf_32_Be
		case 0xFFFE0000: return .Utf_32_Le
		}
	}
	return .Auto
}

@(private = "file", require_results)
utf16_bom :: proc "contextless" (src: []u8) -> Encoding {
	if len(src) >= 2 {
		switch read_u16(true, src, 0) {
		case 0xFEFF: return .Utf_16_Be
		case 0xFFFE: return .Utf_16_Le
		}
	}
	return .Auto
}

// Detects a leading Byte Order Mark with exact precedence:
// UTF-32 BE/LE (4 bytes) before UTF-8 (3 bytes) and UTF-16 BE/LE (2 bytes).
@(require_results)
detect_bom :: proc "contextless" (src: []u8) -> (enc: Encoding, bom_len: int) {
	if u32_enc := utf32_bom(src); u32_enc != .Auto { return u32_enc, 4 }
	if spell.bom_length(src) > 0                   { return .Utf_8, 3 }
	if u16_enc := utf16_bom(src); u16_enc != .Auto { return u16_enc, 2 }
	return .Auto, 0
}

// Resolves `enc` against any matching leading BOM in `src`, returning the effective encoding and BOM byte length.
@(require_results)
resolve_bom :: proc "contextless" (src: []u8, enc: Encoding) -> (eff: Encoding, bom_len: int) {
	eff = enc
	switch enc {
	case .Auto:
		if bom_enc, blen := detect_bom(src); blen > 0 {
			return bom_enc, blen
		}
		return .Utf_8, 0
	case .Utf_8:
		return .Utf_8, spell.bom_length(src)
	case .Utf_16:
		// Explicit UTF-16 avoids `detect_bom` so `FF FE 00 00` strips only the 2-byte UTF-16LE BOM
		// and preserves the leading U+0000 instead of matching a 4-byte UTF-32LE BOM.
		if bom := utf16_bom(src); bom != .Auto {
			return bom, 2
		}
		return .Utf_16_Be, 0
	case .Utf_16_Le, .Utf_16_Be:
		return enc, 2 if utf16_bom(src) == enc else 0
	case .Utf_32:
		if bom := utf32_bom(src); bom != .Auto {
			return bom, 4
		}
		return .Utf_32_Be, 0
	case .Utf_32_Le, .Utf_32_Be:
		return enc, 4 if utf32_bom(src) == enc else 0
	case .Latin1, .Windows_1252:
		return enc, 0
	}
	return eff, 0
}

@(private = "file", require_results)
append_bytes_checked :: proc(dst: ^[dynamic]u8, data: []u8, max_out: u64, offset: int) -> Error {
	if max_out > 0 && (u64(len(data)) > max_out || u64(len(dst^)) > max_out - u64(len(data))) {
		return Error{kind = .Output_Limit_Exceeded, offset = offset}
	}
	old_len := len(dst^)
	if _, aerr := append(dst, ..data); aerr != nil || len(dst^) - old_len != len(data) {
		return Error{kind = .Out_Of_Memory, offset = offset}
	}
	return {}
}

// Appends a 1:1 input slice starting at `offset` in `src`, reporting the exact byte crossing `max_out`.
@(private = "file", require_results)
append_span_checked :: proc(dst: ^[dynamic]u8, data: []u8, max_out: u64, offset: int) -> Error {
	if max_out > 0 {
		if rem := max_out - u64(len(dst^)); u64(len(data)) > rem {
			return Error{kind = .Output_Limit_Exceeded, offset = offset + int(rem)}
		}
	}
	return append_bytes_checked(dst, data, 0, offset)
}

@(private = "file", require_results)
append_replacement_checked :: proc(dst: ^[dynamic]u8, max_out: u64, offset: int) -> Error {
	rep := spell.REPLACEMENT
	return append_bytes_checked(dst, rep[:], max_out, offset)
}

@(private = "file", require_results)
reject_or_replace :: proc(dst: ^[dynamic]u8, opts: Options, kind: Error_Kind, offset: int) -> Error {
	if !opts.replace_invalid {
		return Error{kind = kind, offset = offset}
	}
	return append_replacement_checked(dst, opts.max_output_bytes, offset)
}

@(private = "file", require_results)
append_rune_checked :: proc(dst: ^[dynamic]u8, r: rune, max_out: u64, offset: int) -> Error {
	enc, n := utf8.encode_rune(r)
	return append_bytes_checked(dst, enc[:n], max_out, offset)
}

@(private = "file", require_results)
make_transcode_buf :: proc(est_in: int, max_out: u64, err_offset: int, allocator: runtime.Allocator) -> (dst: [dynamic]u8, err: Error) {
	est := est_in
	if max_out > 0 && u64(est) > max_out {
		est = int(max_out)
	}
	merr: runtime.Allocator_Error
	dst, merr = make([dynamic]u8, 0, est, allocator)
	if merr != nil || (est > 0 && cap(dst) < est) {
		delete(dst)
		return nil, Error{kind = .Out_Of_Memory, offset = err_offset}
	}
	return dst, {}
}

@(private = "file", require_results)
transcode_utf8 :: proc(src: []u8, start: int, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) {
	body := src[start:]
	// Fast path: SIMD UTF-8 validation; if all valid, return a zero-copy slice.
	if kernel.utf8_valid(body) {
		if opts.max_output_bytes > 0 && u64(len(body)) > opts.max_output_bytes {
			return nil, false, Error{kind = .Output_Limit_Exceeded, offset = start + int(opts.max_output_bytes)}
		}
		return body, false, {}
	}

	bp := raw_data(body)
	bend := bp[len(body):]
	first_bad := 0
	first_kind := Error_Kind.Invalid_Sequence
	for first_bad < len(body) {
		first_bad += kernel.ascii_prefix(body[first_bad:])
		if first_bad >= len(body) {
			break
		}
		q, step := kernel.utf8_step(bp[first_bad:], bend)
		if step != .Ok {
			first_kind = .Truncated_Sequence if step == .Truncated else .Invalid_Sequence
			break
		}
		first_bad = intrinsics.ptr_sub(q, bp)
	}
	if !opts.replace_invalid {
		return nil, false, Error{kind = first_kind, offset = start + first_bad}
	}

	est := len(body) + 16 if len(body) <= max(int) - 16 else max(int)
	dst, berr := make_transcode_buf(est, opts.max_output_bytes, start, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }
	if first_bad > 0 {
		if e := append_span_checked(&dst, body[:first_bad], opts.max_output_bytes, start); e.kind != .None {
			return nil, false, e
		}
	}
	p := first_bad
	for p < len(body) {
		if body[p] < 0x80 {
			ascii := kernel.ascii_prefix(body[p:])
			if e := append_span_checked(&dst, body[p:p + ascii], opts.max_output_bytes, start + p); e.kind != .None {
				return nil, false, e
			}
			p += ascii
			continue
		}
		q, step := kernel.utf8_step(bp[p:], bend)
		next := intrinsics.ptr_sub(q, bp)
		e := append_bytes_checked(&dst, body[p:next], opts.max_output_bytes, start + p) if step == .Ok else append_replacement_checked(&dst, opts.max_output_bytes, start + p)
		if e.kind != .None {
			return nil, false, e
		}
		p = next
	}
	shrink(&dst)
	return dst[:], true, {}
}

@(private = "file", require_results)
transcode_utf16 :: proc($BE: bool, src: []u8, start: int, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) {
	dst, berr := make_transcode_buf((len(src) - start) / 2, opts.max_output_bytes, start, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }

	pos := start
	for len(src) - pos >= 2 {
		u := u32(read_u16(BE, src, pos))
		if u - 0xD800 >= 0x800 {
			if e := append_rune_checked(&dst, rune(u), opts.max_output_bytes, pos); e.kind != .None {
				return nil, false, e
			}
			pos += 2
			continue
		}
		bad_kind := Error_Kind.Invalid_Sequence
		if spell.high_surrogate(u) {
			if len(src) - pos < 4 {
				bad_kind = .Truncated_Sequence
			} else if lo := u32(read_u16(BE, src, pos + 2)); spell.low_surrogate(lo) {
				if e := append_rune_checked(&dst, spell.surrogate_pair(u, lo), opts.max_output_bytes, pos); e.kind != .None {
					return nil, false, e
				}
				pos += 4
				continue
			}
		}
		if e := reject_or_replace(&dst, opts, bad_kind, pos); e.kind != .None {
			return nil, false, e
		}
		pos += 2
	}

	if pos < len(src) {
		if e := reject_or_replace(&dst, opts, .Truncated_Sequence, pos); e.kind != .None {
			return nil, false, e
		}
	}

	shrink(&dst)
	return dst[:], true, {}
}

@(private = "file", require_results)
transcode_utf32 :: proc($BE: bool, src: []u8, start: int, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) {
	dst, berr := make_transcode_buf((len(src) - start) / 4, opts.max_output_bytes, start, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }

	pos := start
	for len(src) - pos >= 4 {
		cp := read_u32(BE, src, pos)
		e := reject_or_replace(&dst, opts, .Invalid_Sequence, pos) if (cp > 0x10FFFF || cp - 0xD800 < 0x800) else append_rune_checked(&dst, rune(cp), opts.max_output_bytes, pos)
		if e.kind != .None {
			return nil, false, e
		}
		pos += 4
	}

	if pos < len(src) {
		if e := reject_or_replace(&dst, opts, .Truncated_Sequence, pos); e.kind != .None {
			return nil, false, e
		}
	}

	shrink(&dst)
	return dst[:], true, {}
}

@(private = "file", require_results)
transcode_single_byte :: proc(src: []u8, win1252: bool, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) {
	first := kernel.ascii_prefix(src)
	if first == len(src) {
		if opts.max_output_bytes > 0 && u64(len(src)) > opts.max_output_bytes {
			return nil, false, Error{kind = .Output_Limit_Exceeded, offset = int(opts.max_output_bytes)}
		}
		return src, false, {}
	}
	dst, berr := make_transcode_buf(len(src), opts.max_output_bytes, 0, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }

	if first > 0 {
		if e := append_span_checked(&dst, src[:first], opts.max_output_bytes, 0); e.kind != .None {
			return nil, false, e
		}
	}
	for i := first; i < len(src); {
		b := src[i]
		if b < 0x80 {
			ascii := kernel.ascii_prefix(src[i:])
			if e := append_span_checked(&dst, src[i:i + ascii], opts.max_output_bytes, i); e.kind != .None {
				return nil, false, e
			}
			i += ascii
			continue
		}
		r := rune(WIN1252_C1[b - 0x80]) if win1252 && b < 0xA0 else rune(b)
		e := reject_or_replace(&dst, opts, .Invalid_Sequence, i) if r == 0 else append_rune_checked(&dst, r, opts.max_output_bytes, i)
		if e.kind != .None {
			return nil, false, e
		}
		i += 1
	}
	shrink(&dst)
	return dst[:], true, {}
}

// Transcodes `src` from `enc` to valid UTF-8.
// Uses a zero-copy fast path (`owned == false`) for empty/BOM-only input, valid UTF-8, and pure ASCII.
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
	eff, start := resolve_bom(src, enc)
	if opts.keep_bom { start = 0 }

	detected = eff
	if start == len(src) {
		return src[start:], detected, false, {}
	}

	switch eff {
	case .Auto, .Utf_8:
		out, owned, err = transcode_utf8(src, start, opts, allocator)
	case .Utf_16, .Utf_16_Be:
		out, owned, err = transcode_utf16(true, src, start, opts, allocator)
	case .Utf_16_Le:
		out, owned, err = transcode_utf16(false, src, start, opts, allocator)
	case .Utf_32, .Utf_32_Be:
		out, owned, err = transcode_utf32(true, src, start, opts, allocator)
	case .Utf_32_Le:
		out, owned, err = transcode_utf32(false, src, start, opts, allocator)
	case .Latin1:
		out, owned, err = transcode_single_byte(src, false, opts, allocator)
	case .Windows_1252:
		out, owned, err = transcode_single_byte(src, true, opts, allocator)
	}
	return
}

@(private = "file", require_results)
append_u16 :: proc(dst: ^[dynamic]u8, $BE: bool, v: u16, offset: int) -> Error {
	b: [2]u8
	when BE {
		b[0], b[1] = u8(v >> 8), u8(v)
	} else {
		b[0], b[1] = u8(v), u8(v >> 8)
	}
	return append_bytes_checked(dst, b[:], 0, offset)
}

@(private = "file", require_results)
append_u32 :: proc(dst: ^[dynamic]u8, $BE: bool, v: u32, offset: int) -> Error {
	b: [4]u8
	when BE {
		b[0], b[1], b[2], b[3] = u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)
	} else {
		b[0], b[1], b[2], b[3] = u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)
	}
	return append_bytes_checked(dst, b[:], 0, offset)
}

@(private = "file", require_results)
encode_utf16 :: proc($BE: bool, src: []u8, with_bom: bool, allocator: runtime.Allocator) -> (out: []u8, err: Error) {
	est := len(src) * 2 + (2 if with_bom else 0)
	dst, berr := make_transcode_buf(est, 0, 0, allocator)
	if berr.kind != .None { return nil, berr }
	defer if err.kind != .None { delete(dst) }
	if with_bom {
		if e := append_u16(&dst, BE, 0xFEFF, 0); e.kind != .None { return nil, e }
	}
	for pos := 0; pos < len(src); {
		r, n := utf8.decode_rune(src[pos:])
		if r == utf8.RUNE_ERROR && n == 1 {
			return nil, Error{kind = .Invalid_Sequence, offset = pos}
		}
		cp := u32(r)
		if cp <= 0xFFFF {
			if e := append_u16(&dst, BE, u16(cp), pos); e.kind != .None { return nil, e }
		} else {
			adj := cp - 0x10000
			hi := u16(0xD800 | (adj >> 10))
			lo := u16(0xDC00 | (adj & 0x3FF))
			if e := append_u16(&dst, BE, hi, pos); e.kind != .None { return nil, e }
			if e := append_u16(&dst, BE, lo, pos); e.kind != .None { return nil, e }
		}
		pos += n
	}
	shrink(&dst)
	return dst[:], {}
}

@(private = "file", require_results)
encode_utf32 :: proc($BE: bool, src: []u8, with_bom: bool, allocator: runtime.Allocator) -> (out: []u8, err: Error) {
	est := len(src) * 4 + (4 if with_bom else 0)
	dst, berr := make_transcode_buf(est, 0, 0, allocator)
	if berr.kind != .None { return nil, berr }
	defer if err.kind != .None { delete(dst) }
	if with_bom {
		if e := append_u32(&dst, BE, 0x0000FEFF, 0); e.kind != .None { return nil, e }
	}
	for pos := 0; pos < len(src); {
		r, n := utf8.decode_rune(src[pos:])
		if r == utf8.RUNE_ERROR && n == 1 {
			return nil, Error{kind = .Invalid_Sequence, offset = pos}
		}
		if e := append_u32(&dst, BE, u32(r), pos); e.kind != .None { return nil, e }
		pos += n
	}
	shrink(&dst)
	return dst[:], {}
}

@(private = "file", require_results)
encode_single_byte :: proc(src: []u8, win1252: bool, allocator: runtime.Allocator) -> (out: []u8, err: Error) {
	dst, berr := make_transcode_buf(len(src), 0, 0, allocator)
	if berr.kind != .None { return nil, berr }
	defer if err.kind != .None { delete(dst) }
	for pos := 0; pos < len(src); {
		if src[pos] < 0x80 {
			ascii := kernel.ascii_prefix(src[pos:])
			if e := append_span_checked(&dst, src[pos:pos + ascii], 0, pos); e.kind != .None { return nil, e }
			pos += ascii
			continue
		}
		r, n := utf8.decode_rune(src[pos:])
		if r == utf8.RUNE_ERROR && n == 1 {
			return nil, Error{kind = .Invalid_Sequence, offset = pos}
		}
		b: u8
		ok := false
		if !win1252 {
			if u32(r) <= 0xFF {
				b, ok = u8(r), true
			}
		} else if u32(r) >= 0xA0 && u32(r) <= 0xFF {
			b, ok = u8(r), true
		} else if u32(r) <= 0xFFFF {
			for mapped, idx in WIN1252_C1 {
				if mapped != 0 && u32(mapped) == u32(r) {
					b, ok = u8(0x80 + idx), true
					break
				}
			}
		}
		if !ok {
			return nil, Error{kind = .Invalid_Sequence, offset = pos}
		}
		one := [1]u8{b}
		if e := append_bytes_checked(&dst, one[:], 0, pos); e.kind != .None { return nil, e }
		pos += n
	}
	shrink(&dst)
	return dst[:], {}
}

// Transcodes valid UTF-8 `src` into `enc`, optionally prepending a BOM for UTF-8/UTF-16/UTF-32.
// Caller frees `out` with `delete(out, allocator)`.
@(require_results)
transcode_from_utf8 :: proc(
	src: []u8,
	enc: Encoding,
	with_bom := false,
	allocator := context.allocator,
) -> (
	out: []u8,
	err: Error,
) {
	switch enc {
	case .Auto, .Utf_8:
		add_bom := with_bom && spell.bom_length(src) == 0
		dst, berr := make_transcode_buf(len(src) + (3 if add_bom else 0), 0, 0, allocator)
		if berr.kind != .None { return nil, berr }
		defer if err.kind != .None { delete(dst) }
		if add_bom {
			bom := [3]u8{0xEF, 0xBB, 0xBF}
			if e := append_bytes_checked(&dst, bom[:], 0, 0); e.kind != .None { return nil, e }
		}
		if len(src) > 0 {
			if e := append_bytes_checked(&dst, src, 0, 0); e.kind != .None { return nil, e }
		}
		return dst[:], {}
	case .Utf_16, .Utf_16_Be:
		return encode_utf16(true, src, with_bom, allocator)
	case .Utf_16_Le:
		return encode_utf16(false, src, with_bom, allocator)
	case .Utf_32, .Utf_32_Be:
		return encode_utf32(true, src, with_bom, allocator)
	case .Utf_32_Le:
		return encode_utf32(false, src, with_bom, allocator)
	case .Latin1:
		return encode_single_byte(src, false, allocator)
	case .Windows_1252:
		return encode_single_byte(src, true, allocator)
	}
	return nil, Error{kind = .Invalid_Sequence, offset = 0}
}
