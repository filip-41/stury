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
}

// Strict Microsoft CP1252 mapping for 0x80..0x9F; zero entries (0x81, 0x8D, 0x8F, 0x90, 0x9D)
// are undefined and rejected unless `replace_invalid` is set (no WHATWG C1 passthrough).
@(rodata)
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

// Precondition: `len(src) - pos >= size_of(T)`.
@(private = "file", require_results)
read_unit :: #force_inline proc "contextless" ($T: typeid, $BE: bool, src: []u8, pos: int) -> T #no_bounds_check {
	p := raw_data(src)[pos:]
	when T == u16 {
		when BE { return u16(intrinsics.unaligned_load((^u16be)(p))) }
		else    { return u16(intrinsics.unaligned_load((^u16le)(p))) }
	} else {
		when BE { return u32(intrinsics.unaligned_load((^u32be)(p))) }
		else    { return u32(intrinsics.unaligned_load((^u32le)(p))) }
	}
}

// Detects a leading Byte Order Mark with exact precedence:
// UTF-32 BE/LE (4 bytes) before UTF-8 (3 bytes) and UTF-16 BE/LE (2 bytes).
@(require_results)
detect_bom :: proc "contextless" (src: []u8) -> (enc: Encoding, bom_len: int) {
	if len(src) >= 4 {
		switch read_unit(u32, true, src, 0) {
		case 0x0000FEFF: return .Utf_32_Be, 4
		case 0xFFFE0000: return .Utf_32_Le, 4
		}
	}
	if spell.bom_length(src) > 0 { return .Utf_8, 3 }
	if len(src) >= 2 {
		switch read_unit(u16, true, src, 0) {
		case 0xFEFF: return .Utf_16_Be, 2
		case 0xFFFE: return .Utf_16_Le, 2
		}
	}
	return .Auto, 0
}

// Resolves `enc` against any matching leading BOM in `src`, returning the effective encoding and BOM byte length.
@(private = "file", require_results)
resolve_bom :: proc "contextless" (src: []u8, enc: Encoding) -> (eff: Encoding, bom_len: int) {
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
		if len(src) >= 2 {
			switch read_unit(u16, true, src, 0) {
			case 0xFEFF: return .Utf_16_Be, 2
			case 0xFFFE: return .Utf_16_Le, 2
			}
		}
		return .Utf_16_Be, 0
	case .Utf_16_Le, .Utf_16_Be:
		if len(src) >= 2 {
			want := u16(0xFEFF) if enc == .Utf_16_Be else u16(0xFFFE)
			if read_unit(u16, true, src, 0) == want { return enc, 2 }
		}
		return enc, 0
	case .Utf_32:
		if len(src) >= 4 {
			switch read_unit(u32, true, src, 0) {
			case 0x0000FEFF: return .Utf_32_Be, 4
			case 0xFFFE0000: return .Utf_32_Le, 4
			}
		}
		return .Utf_32_Be, 0
	case .Utf_32_Le, .Utf_32_Be:
		if len(src) >= 4 {
			want := u32(0x0000FEFF) if enc == .Utf_32_Be else u32(0xFFFE0000)
			if read_unit(u32, true, src, 0) == want { return enc, 4 }
		}
		return enc, 0
	case .Latin1, .Windows_1252:
		return enc, 0
	}
	return enc, 0
}

@(private = "file", require_results)
cap_est :: #force_inline proc "contextless" (n, mul, add: int) -> int {
	hi := (max(int) - add) / mul
	return n * mul + add if n <= hi else max(int)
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
grow_room :: proc(dst: ^[dynamic]u8, cap_n: ^int, w, need: int, offset: int) -> (p: [^]u8, err: Error) {
	if need > max(int) - w {
		return nil, Error{kind = .Out_Of_Memory, offset = offset}
	}
	target := w + need
	grown := cap_n^ * 2 if cap_n^ <= max(int) / 2 else max(int)
	new_cap := max(grown, target)
	if rerr := reserve(dst, new_cap); rerr != nil || cap(dst^) < target {
		return nil, Error{kind = .Out_Of_Memory, offset = offset}
	}
	cap_n^ = cap(dst^)
	return raw_data(dst^), {}
}

@(private = "file", require_results)
ensure_room :: #force_inline proc(dst: ^[dynamic]u8, out_p: ^[^]u8, cap_n: ^int, w, need: int, max_out: u64, offset: int) -> Error {
	if max_out > 0 && (u64(need) > max_out || u64(w) > max_out - u64(need)) {
		return Error{kind = .Output_Limit_Exceeded, offset = offset}
	}
	if intrinsics.expect(w + need > cap_n^, false) {
		p, err := grow_room(dst, cap_n, w, need, offset)
		if err.kind != .None { return err }
		out_p^ = p
	}
	return {}
}

@(private = "file")
finish_buf :: #force_inline proc(dst: ^[dynamic]u8, w: int) -> []u8 {
	(^runtime.Raw_Dynamic_Array)(dst).len = w
	shrink(dst)
	return dst[:]
}

@(private = "file", require_results)
put_span :: #force_inline proc(dst: ^[dynamic]u8, out_p: ^[^]u8, cap_n, w: ^int, data: []u8, max_out: u64, offset: int) -> Error #no_bounds_check {
	if max_out > 0 {
		if rem := max_out - u64(w^); u64(len(data)) > rem {
			return Error{kind = .Output_Limit_Exceeded, offset = offset + int(rem)}
		}
	}
	if len(data) == 0 { return {} }
	if e := ensure_room(dst, out_p, cap_n, w^, len(data), 0, offset); e.kind != .None { return e }
	intrinsics.mem_copy_non_overlapping(out_p^[w^:], raw_data(data), len(data))
	w^ += len(data)
	return {}
}

@(private = "file", require_results)
put_replacement :: #force_inline proc(dst: ^[dynamic]u8, out_p: ^[^]u8, cap_n, w: ^int, max_out: u64, offset: int) -> Error #no_bounds_check {
	if e := ensure_room(dst, out_p, cap_n, w^, 3, max_out, offset); e.kind != .None { return e }
	p := out_p^[w^:]
	p[0], p[1], p[2] = spell.REPLACEMENT[0], spell.REPLACEMENT[1], spell.REPLACEMENT[2]
	w^ += 3
	return {}
}

@(private = "file", require_results)
reject_or_put_replacement :: #force_inline proc(dst: ^[dynamic]u8, out_p: ^[^]u8, cap_n, w: ^int, opts: Options, kind: Error_Kind, offset: int) -> Error {
	if !opts.replace_invalid { return Error{kind = kind, offset = offset} }
	return put_replacement(dst, out_p, cap_n, w, opts.max_output_bytes, offset)
}

@(private = "file", require_results)
put_rune :: #force_inline proc(dst: ^[dynamic]u8, out_p: ^[^]u8, cap_n, w: ^int, u: u32, max_out: u64, offset: int) -> Error #no_bounds_check {
	if u < 0x80 {
		if e := ensure_room(dst, out_p, cap_n, w^, 1, max_out, offset); e.kind != .None { return e }
		out_p^[w^] = u8(u)
		w^ += 1
		return {}
	}
	if u <= 0x7FF {
		if e := ensure_room(dst, out_p, cap_n, w^, 2, max_out, offset); e.kind != .None { return e }
		p := out_p^[w^:]
		p[0] = u8(0xC0 | (u >> 6))
		p[1] = u8(0x80 | (u & 0x3F))
		w^ += 2
		return {}
	}
	if u <= 0xFFFF {
		if e := ensure_room(dst, out_p, cap_n, w^, 3, max_out, offset); e.kind != .None { return e }
		p := out_p^[w^:]
		p[0] = u8(0xE0 | (u >> 12))
		p[1] = u8(0x80 | ((u >> 6) & 0x3F))
		p[2] = u8(0x80 | (u & 0x3F))
		w^ += 3
		return {}
	}
	if e := ensure_room(dst, out_p, cap_n, w^, 4, max_out, offset); e.kind != .None { return e }
	p := out_p^[w^:]
	p[0] = u8(0xF0 | (u >> 18))
	p[1] = u8(0x80 | ((u >> 12) & 0x3F))
	p[2] = u8(0x80 | ((u >> 6) & 0x3F))
	p[3] = u8(0x80 | (u & 0x3F))
	w^ += 4
	return {}
}

@(private = "file", require_results)
first_invalid_utf8 :: proc "contextless" (body: []u8) -> (offset: int, kind: Error_Kind) {
	bp := raw_data(body)
	bend := bp[len(body):]
	kind = .Invalid_Sequence
	for offset < len(body) {
		offset += kernel.ascii_prefix(body[offset:])
		if offset >= len(body) {
			break
		}
		q, step := kernel.utf8_step(bp[offset:], bend)
		if step != .Ok {
			kind = .Truncated_Sequence if step == .Truncated else .Invalid_Sequence
			break
		}
		offset = intrinsics.ptr_sub(q, bp)
	}
	return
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

	first_bad, first_kind := first_invalid_utf8(body)
	if !opts.replace_invalid {
		return nil, false, Error{kind = first_kind, offset = start + first_bad}
	}

	est := cap_est(len(body), 1, 16)
	dst, berr := make_transcode_buf(est, opts.max_output_bytes, start, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }

	out_p := raw_data(dst)
	cap_n := cap(dst)
	w := 0
	if first_bad > 0 {
		if e := put_span(&dst, &out_p, &cap_n, &w, body[:first_bad], opts.max_output_bytes, start); e.kind != .None {
			return nil, false, e
		}
	}
	bp := raw_data(body)
	bend := bp[len(body):]
	for p := first_bad; p < len(body); {
		if body[p] < 0x80 {
			ascii := kernel.ascii_prefix(body[p:])
			if e := put_span(&dst, &out_p, &cap_n, &w, body[p:p + ascii], opts.max_output_bytes, start + p); e.kind != .None {
				return nil, false, e
			}
			p += ascii
			continue
		}
		q, step := kernel.utf8_step(bp[p:], bend)
		next := intrinsics.ptr_sub(q, bp)
		e := put_span(&dst, &out_p, &cap_n, &w, body[p:next], opts.max_output_bytes, start + p) if step == .Ok else put_replacement(&dst, &out_p, &cap_n, &w, opts.max_output_bytes, start + p)
		if e.kind != .None {
			return nil, false, e
		}
		p = next
	}
	return finish_buf(&dst, w), true, {}
}

@(private = "file", require_results)
transcode_utf16 :: proc($BE: bool, src: []u8, start: int, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) #no_bounds_check {
	dst, berr := make_transcode_buf((len(src) - start) / 2, opts.max_output_bytes, start, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }

	out_p := raw_data(dst)
	cap_n := cap(dst)
	w := 0
	pos := start
	for len(src) - pos >= 2 {
		u := u32(read_unit(u16, BE, src, pos))
		if u < 0x80 {
			if e := ensure_room(&dst, &out_p, &cap_n, w, 1, opts.max_output_bytes, pos); e.kind != .None {
				return nil, false, e
			}
			out_p[w] = u8(u)
			w += 1
			pos += 2
			continue
		}
		if u - 0xD800 >= 0x800 {
			if e := put_rune(&dst, &out_p, &cap_n, &w, u, opts.max_output_bytes, pos); e.kind != .None {
				return nil, false, e
			}
			pos += 2
			continue
		}
		bad_kind := Error_Kind.Invalid_Sequence
		if spell.high_surrogate(u) {
			if len(src) - pos < 4 {
				bad_kind = .Truncated_Sequence
			} else if lo := u32(read_unit(u16, BE, src, pos + 2)); spell.low_surrogate(lo) {
				if e := put_rune(&dst, &out_p, &cap_n, &w, u32(spell.surrogate_pair(u, lo)), opts.max_output_bytes, pos); e.kind != .None {
					return nil, false, e
				}
				pos += 4
				continue
			}
		}
		if e := reject_or_put_replacement(&dst, &out_p, &cap_n, &w, opts, bad_kind, pos); e.kind != .None {
			return nil, false, e
		}
		pos += 2
	}
	if pos < len(src) {
		if e := reject_or_put_replacement(&dst, &out_p, &cap_n, &w, opts, .Truncated_Sequence, pos); e.kind != .None {
			return nil, false, e
		}
	}
	return finish_buf(&dst, w), true, {}
}

@(private = "file", require_results)
transcode_utf32 :: proc($BE: bool, src: []u8, start: int, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) #no_bounds_check {
	dst, berr := make_transcode_buf((len(src) - start) / 4, opts.max_output_bytes, start, allocator)
	if berr.kind != .None { return nil, false, berr }
	defer if err.kind != .None { delete(dst) }

	out_p := raw_data(dst)
	cap_n := cap(dst)
	w := 0
	pos := start
	for len(src) - pos >= 4 {
		cp := read_unit(u32, BE, src, pos)
		if cp < 0x80 {
			if e := ensure_room(&dst, &out_p, &cap_n, w, 1, opts.max_output_bytes, pos); e.kind != .None {
				return nil, false, e
			}
			out_p[w] = u8(cp)
			w += 1
		} else {
			e := reject_or_put_replacement(&dst, &out_p, &cap_n, &w, opts, .Invalid_Sequence, pos) if (cp > 0x10FFFF || cp - 0xD800 < 0x800) else put_rune(&dst, &out_p, &cap_n, &w, cp, opts.max_output_bytes, pos)
			if e.kind != .None {
				return nil, false, e
			}
		}
		pos += 4
	}
	if pos < len(src) {
		if e := reject_or_put_replacement(&dst, &out_p, &cap_n, &w, opts, .Truncated_Sequence, pos); e.kind != .None {
			return nil, false, e
		}
	}
	return finish_buf(&dst, w), true, {}
}

@(private = "file", require_results)
transcode_single_byte :: proc(src: []u8, win1252: bool, opts: Options, allocator: runtime.Allocator) -> (out: []u8, owned: bool, err: Error) #no_bounds_check {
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

	out_p := raw_data(dst)
	cap_n := cap(dst)
	w := 0
	if first > 0 {
		if e := put_span(&dst, &out_p, &cap_n, &w, src[:first], opts.max_output_bytes, 0); e.kind != .None {
			return nil, false, e
		}
	}
	for i := first; i < len(src); {
		b := src[i]
		if b < 0x80 {
			ascii := kernel.ascii_prefix(src[i:])
			if e := put_span(&dst, &out_p, &cap_n, &w, src[i:i + ascii], opts.max_output_bytes, i); e.kind != .None {
				return nil, false, e
			}
			i += ascii
			continue
		}
		r := u32(WIN1252_C1[b - 0x80]) if win1252 && b < 0xA0 else u32(b)
		if r == 0 {
			if e := reject_or_put_replacement(&dst, &out_p, &cap_n, &w, opts, .Invalid_Sequence, i); e.kind != .None {
				return nil, false, e
			}
		} else if r <= 0xFF {
			if e := ensure_room(&dst, &out_p, &cap_n, w, 2, opts.max_output_bytes, i); e.kind != .None {
				return nil, false, e
			}
			out_p[w] = u8(0xC0 | (r >> 6))
			out_p[w + 1] = u8(0x80 | (r & 0x3F))
			w += 2
		} else if e := put_rune(&dst, &out_p, &cap_n, &w, r, opts.max_output_bytes, i); e.kind != .None {
			return nil, false, e
		}
		i += 1
	}
	return finish_buf(&dst, w), true, {}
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
	had_bom: bool,
	err: Error,
) {
	eff, start := resolve_bom(src, enc)
	detected = eff
	had_bom = start > 0
	if start == len(src) {
		return src[start:], detected, false, had_bom, {}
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

@(private = "file")
write_u16 :: #force_inline proc "contextless" ($BE: bool, p: [^]u8, v: u16) #no_bounds_check {
	when BE { p[0], p[1] = u8(v >> 8), u8(v) }
	else    { p[0], p[1] = u8(v), u8(v >> 8) }
}

@(private = "file")
write_u32 :: #force_inline proc "contextless" ($BE: bool, p: [^]u8, v: u32) #no_bounds_check {
	when BE { p[0], p[1], p[2], p[3] = u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v) }
	else    { p[0], p[1], p[2], p[3] = u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24) }
}

@(private = "file", require_results)
encode_utf :: proc($BE, $UTF32: bool, src: []u8, with_bom: bool, allocator: runtime.Allocator) -> (out: []u8, err: Error) #no_bounds_check {
	UNIT :: 4 when UTF32 else 2
	pos := spell.bom_length(src) if with_bom else 0
	est := cap_est(len(src) - pos, UNIT, UNIT if with_bom else 0)
	dst, berr := make_transcode_buf(est, 0, 0, allocator)
	if berr.kind != .None { return nil, berr }
	defer if err.kind != .None { delete(dst) }

	out_p := raw_data(dst)
	cap_n := cap(dst)
	w := 0
	if with_bom {
		if e := ensure_room(&dst, &out_p, &cap_n, w, UNIT, 0, 0); e.kind != .None { return nil, e }
		when UTF32 { write_u32(BE, out_p, 0x0000FEFF) }
		else       { write_u16(BE, out_p, 0xFEFF) }
		w = UNIT
	}
	for pos < len(src) {
		b := src[pos]
		if b < 0x80 {
			if e := ensure_room(&dst, &out_p, &cap_n, w, UNIT, 0, pos); e.kind != .None { return nil, e }
			when UTF32 {
				when BE { out_p[w], out_p[w + 1], out_p[w + 2], out_p[w + 3] = 0, 0, 0, b }
				else    { out_p[w], out_p[w + 1], out_p[w + 2], out_p[w + 3] = b, 0, 0, 0 }
			} else {
				// Explicit byte stores avoid ARM64 per-unit `rev16` on UTF-16BE ASCII.
				when BE { out_p[w], out_p[w + 1] = 0, b }
				else    { out_p[w], out_p[w + 1] = b, 0 }
			}
			w += UNIT
			pos += 1
			continue
		}
		r, n := utf8.decode_rune(src[pos:])
		if r == utf8.RUNE_ERROR && n == 1 {
			return nil, Error{kind = .Invalid_Sequence, offset = pos}
		}
		cp := u32(r)
		when UTF32 {
			if e := ensure_room(&dst, &out_p, &cap_n, w, 4, 0, pos); e.kind != .None { return nil, e }
			write_u32(BE, out_p[w:], cp)
			w += 4
		} else {
			if cp <= 0xFFFF {
				if e := ensure_room(&dst, &out_p, &cap_n, w, 2, 0, pos); e.kind != .None { return nil, e }
				write_u16(BE, out_p[w:], u16(cp))
				w += 2
			} else {
				if e := ensure_room(&dst, &out_p, &cap_n, w, 4, 0, pos); e.kind != .None { return nil, e }
				adj := cp - 0x10000
				write_u16(BE, out_p[w:], u16(0xD800 | (adj >> 10)))
				write_u16(BE, out_p[w + 2:], u16(0xDC00 | (adj & 0x3FF)))
				w += 4
			}
		}
		pos += n
	}
	return finish_buf(&dst, w), {}
}

@(private = "file", require_results)
win1252_from_rune :: proc "contextless" (r: rune) -> (u8, bool) {
	switch r {
	case 0x20AC: return 0x80, true
	case 0x201A: return 0x82, true
	case 0x0192: return 0x83, true
	case 0x201E: return 0x84, true
	case 0x2026: return 0x85, true
	case 0x2020: return 0x86, true
	case 0x2021: return 0x87, true
	case 0x02C6: return 0x88, true
	case 0x2030: return 0x89, true
	case 0x0160: return 0x8A, true
	case 0x2039: return 0x8B, true
	case 0x0152: return 0x8C, true
	case 0x017D: return 0x8E, true
	case 0x2018: return 0x91, true
	case 0x2019: return 0x92, true
	case 0x201C: return 0x93, true
	case 0x201D: return 0x94, true
	case 0x2022: return 0x95, true
	case 0x2013: return 0x96, true
	case 0x2014: return 0x97, true
	case 0x02DC: return 0x98, true
	case 0x2122: return 0x99, true
	case 0x0161: return 0x9A, true
	case 0x203A: return 0x9B, true
	case 0x0153: return 0x9C, true
	case 0x017E: return 0x9E, true
	case 0x0178: return 0x9F, true
	}
	return 0, false
}

@(private = "file", require_results)
encode_single_byte :: proc(src: []u8, win1252: bool, allocator: runtime.Allocator) -> (out: []u8, err: Error) #no_bounds_check {
	dst, berr := make_transcode_buf(len(src), 0, 0, allocator)
	if berr.kind != .None { return nil, berr }
	defer if err.kind != .None { delete(dst) }
	out_p := raw_data(dst)
	w := 0
	for pos := 0; pos < len(src); {
		if src[pos] < 0x80 {
			ascii := kernel.ascii_prefix(src[pos:])
			intrinsics.mem_copy_non_overlapping(out_p[w:], raw_data(src)[pos:], ascii)
			w += ascii
			pos += ascii
			continue
		}
		r, n := utf8.decode_rune(src[pos:])
		if r == utf8.RUNE_ERROR && n == 1 {
			return nil, Error{kind = .Invalid_Sequence, offset = pos}
		}
		b: u8
		ok := false
		if (!win1252 && u32(r) <= 0xFF) || (win1252 && u32(r) >= 0xA0 && u32(r) <= 0xFF) {
			b, ok = u8(r), true
		} else if win1252 {
			b, ok = win1252_from_rune(r)
		}
		if !ok {
			return nil, Error{kind = .Invalid_Sequence, offset = pos}
		}
		out_p[w] = b
		w += 1
		pos += n
	}
	return finish_buf(&dst, w), {}
}

// Transcodes UTF-8 `src` into `enc` (returns `.Invalid_Sequence` on invalid UTF-8).
// When `with_bom` is set on UTF-8/UTF-16/UTF-32, ensures exactly one leading BOM (a leading UTF-8 BOM in `src` is not doubled).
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
		if !kernel.utf8_valid(src) {
			off, _ := first_invalid_utf8(src)
			return nil, Error{kind = .Invalid_Sequence, offset = off}
		}
		add_bom := with_bom && spell.bom_length(src) == 0
		dst, berr := make_transcode_buf(cap_est(len(src), 1, 3 if add_bom else 0), 0, 0, allocator)
		if berr.kind != .None { return nil, berr }
		defer if err.kind != .None { delete(dst) }
		out_p := raw_data(dst)
		cap_n := cap(dst)
		w := 0
		if add_bom {
			if e := ensure_room(&dst, &out_p, &cap_n, w, 3, 0, 0); e.kind != .None { return nil, e }
			out_p[0], out_p[1], out_p[2] = spell.UTF8_BOM[0], spell.UTF8_BOM[1], spell.UTF8_BOM[2]
			w = 3
		}
		if len(src) > 0 {
			if e := ensure_room(&dst, &out_p, &cap_n, w, len(src), 0, 0); e.kind != .None { return nil, e }
			intrinsics.mem_copy_non_overlapping(out_p[w:], raw_data(src), len(src))
			w += len(src)
		}
		return finish_buf(&dst, w), {}
	case .Utf_16, .Utf_16_Be:
		return encode_utf(true, false, src, with_bom, allocator)
	case .Utf_16_Le:
		return encode_utf(false, false, src, with_bom, allocator)
	case .Utf_32, .Utf_32_Be:
		return encode_utf(true, true, src, with_bom, allocator)
	case .Utf_32_Le:
		return encode_utf(false, true, src, with_bom, allocator)
	case .Latin1:
		return encode_single_byte(src, false, allocator)
	case .Windows_1252:
		return encode_single_byte(src, true, allocator)
	}
	return nil, Error{kind = .Invalid_Sequence, offset = 0}
}
