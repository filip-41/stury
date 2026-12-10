// `simd` is unused when `kernel.NO_SIMD` is true.
#+vet !unused-imports
package config

import "base:intrinsics"
import "core:simd"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared SIMD/SWAR text-scanning, UTF-8 validation, escape decoding,
// and streaming allocation-free key comparison/hashing primitives for line-oriented config formats.

// Controls which backslash escapes `decode_escape` / `decode_quoted_into` recognize.
Escape_Mode :: enum u8 {
	Ini,    // \\ \" \n \r \t \0 \b \f \' \; \# \xHH \uHHHH (with surrogate pairs) \UHHHHHHHH
	Dotenv, // \\ \" \n \r \t \f \b \v \0 \$ \' \/ \uHHHH (with surrogate pairs) + literal \X
}

V16       :: #simd[16]u8
SWAR_HIGH :: u64(0x8080_8080_8080_8080)
SWAR_ONES :: u64(0x0101_0101_0101_0101)

swar_has_byte :: #force_inline proc "contextless" (w: u64, c: u8) -> bool {
	x := w ~ (u64(c) * SWAR_ONES)
	return ((x - SWAR_ONES) &~ x & SWAR_HIGH) != 0
}

swar_has_less :: #force_inline proc "contextless" (w: u64, limit: u8) -> bool {
	return ((w - u64(limit) * SWAR_ONES) &~ w & SWAR_HIGH) != 0
}

@(private = "file", rodata)
LINE_ASCII_STOP: [256]bool = {
	'\n'          = true,
	'\r'          = true,
	0x80 ..= 0xFF = true,
}

@(private = "file", rodata)
QUOTED_ASCII_STOP: [256]bool = {
	0x00 ..< 0x20 = true,
	'"'           = true,
	'\\'          = true,
	0x7F ..= 0xFF = true,
}

@(private = "file")
line_hits16 :: #force_inline proc "contextless" (v: V16) -> bool {
	when !kernel.NO_SIMD {
		hi := simd.lanes_ge(v, V16(0x80))
		nl := simd.lanes_eq(v, V16('\n'))
		cr := simd.lanes_eq(v, V16('\r'))
		return kernel.any_lane16(simd.bit_or(simd.bit_or(hi, nl), cr))
	} else {
		_ = v
		return false
	}
}

@(private = "file")
line_hits8 :: #force_inline proc "contextless" (w: u64) -> bool {
	return (w & SWAR_HIGH) != 0 || swar_has_byte(w, '\n') || swar_has_byte(w, '\r')
}

@(private = "file")
quoted_hits16 :: #force_inline proc "contextless" (v: V16) -> bool {
	when !kernel.NO_SIMD {
		hi := simd.lanes_ge(v, V16(0x80))
		ctrl := simd.lanes_lt(v, V16(0x20))
		del := simd.lanes_eq(v, V16(0x7F))
		q := simd.lanes_eq(v, V16('"'))
		bs := simd.lanes_eq(v, V16('\\'))
		m := simd.bit_or(simd.bit_or(hi, ctrl), simd.bit_or(q, bs))
		return kernel.any_lane16(simd.bit_or(m, del))
	} else {
		_ = v
		return false
	}
}

@(private = "file")
quoted_hits8 :: #force_inline proc "contextless" (w: u64) -> bool {
	return (w & SWAR_HIGH) != 0 || swar_has_less(w, 0x20) || swar_has_byte(w, '"') || swar_has_byte(w, '\\') || swar_has_byte(w, 0x7F)
}

// Whether `b` is horizontal ASCII whitespace (`' '` or `'\t'`).
@(require_results)
is_hws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t'
}

// Skips horizontal ASCII whitespace (`' '` / `'\t'`) starting at `pos` up to `end`.
@(require_results)
skip_hws :: #force_inline proc "contextless" (src: []u8, pos, end: int) -> int #no_bounds_check {
	p := pos
	for p < end && is_hws(src[p]) {
		p += 1
	}
	return p
}

// Trims trailing horizontal ASCII whitespace (`' '` / `'\t'`) from `src[lo:hi]`.
@(require_results)
trim_right_hws :: #force_inline proc "contextless" (src: []u8, lo, hi: int) -> int #no_bounds_check {
	e := hi
	for e > lo && is_hws(src[e - 1]) {
		e -= 1
	}
	return e
}

// Steps past one line break (`\n`, `\r\n`, or bare `\r`) at `pos`, returning the new offset.
@(require_results)
step_eol :: #force_inline proc "contextless" (src: []u8, pos: int) -> int #no_bounds_check {
	if pos >= len(src) {
		return pos
	}
	if src[pos] == '\r' {
		return pos + 2 if (pos + 1 < len(src) && src[pos + 1] == '\n') else pos + 1
	}
	if src[pos] == '\n' {
		return pos + 1
	}
	return pos
}

// Returns the length of the leading clean ASCII run before `\n`, `\r`, or any byte >= 0x80.
@(require_results)
clean_line_ascii :: #force_inline proc "contextless" (b: []u8) -> int {
	return kernel.clean_prefix(b, &LINE_ASCII_STOP, line_hits16, line_hits8)
}

// Returns the length of the leading clean ASCII run before `"`, `\`, `< 0x20`, `0x7F`, or `>= 0x80`.
@(require_results)
clean_quoted_ascii :: #force_inline proc "contextless" (b: []u8) -> int {
	return kernel.clean_prefix(b, &QUOTED_ASCII_STOP, quoted_hits16, quoted_hits8)
}

// Scans from `pos` to the first `\n`, `\r`, or `len(src)` while validating UTF-8 unless `allow_invalid_utf8` is true.
@(require_results)
scan_comment_line :: #force_inline proc "contextless" (src: []u8, pos: int, allow_invalid_utf8: bool) -> (end: int, bad_at: int, truncated: bool, ok: bool) #no_bounds_check {
	p := pos
	base := raw_data(src)
	end_ptr := base[len(src):]
	for p < len(src) {
		p += clean_line_ascii(src[p:])
		if p >= len(src) || src[p] == '\n' || src[p] == '\r' {
			return p, 0, false, true
		}
		if allow_invalid_utf8 {
			p += 1
			continue
		}
		q, step := kernel.utf8_step(base[p:], end_ptr)
		switch step {
		case .Ok:
			p = intrinsics.ptr_sub(q, base)
		case .Truncated:
			return p, p, true, false
		case .Ill:
			return p, p, false, false
		}
	}
	return p, 0, false, true
}

// Parses 8 hex digits at `h` (caller ensures 8 readable bytes) into a valid Unicode scalar.
@(require_results)
hex8_scalar :: #force_inline proc "contextless" (h: [^]u8) -> (r: rune, ok: bool) #no_bounds_check {
	hi, ok1 := spell.hex4(h)
	lo, ok2 := spell.hex4(h[4:])
	if !ok1 || !ok2 {
		return 0, false
	}
	cp := (hi << 16) | lo
	if cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
		return 0, false
	}
	return rune(cp), true
}

// Parses 2 hex digits at `h` (caller ensures 2 readable bytes).
@(require_results)
hex2 :: #force_inline proc "contextless" (h: [^]u8) -> (v: u8, ok: bool) #no_bounds_check {
	a := spell.HEX_NIBBLE[h[0]]
	b := spell.HEX_NIBBLE[h[1]]
	return (a << 4) | b, (a | b) & 0xF0 == 0
}

// Decodes one escape sequence starting at `\` (`e`), with `room` bytes left, under `mode`.
// Returns `(r, consumed)` with `consumed == 0` on an invalid escape.
@(require_results)
decode_escape :: #force_inline proc "contextless" (e: [^]u8, room: int, mode: Escape_Mode) -> (r: rune, n: int) #no_bounds_check {
	if room < 2 {
		return 0, 0
	}
	switch e[1] {
	case '"':  return '"', 2
	case '\\': return '\\', 2
	case 'n':  return '\n', 2
	case 'r':  return '\r', 2
	case 't':  return '\t', 2
	case 'u':
		return spell.string_escape(e, room)
	}
	switch mode {
	case .Ini:
		switch e[1] {
		case '0':  return 0, 2
		case 'b':  return '\b', 2
		case 'f':  return '\f', 2
		case '\'': return '\'', 2
		case ';':  return ';', 2
		case '#':  return '#', 2
		case 'x':
			if room < 4 { return 0, 0 }
			v, ok := hex2(e[2:])
			return rune(v), 4 if ok else 0
		case 'U':
			if room < 10 { return 0, 0 }
			cp, ok := hex8_scalar(e[2:])
			return cp, 10 if ok else 0
		}
	case .Dotenv:
		switch e[1] {
		case '0':  return 0, 2
		case 'b':  return '\b', 2
		case 'f':  return '\f', 2
		case 'v':  return '\v', 2
		case '$':  return '$', 2
		case '\'': return '\'', 2
		case '/':  return '/', 2
		}
		if e[1] < 0x80 {
			return rune(e[1]), 2
		}
		return 0, 0
	}
	return 0, 0
}

// Decodes a double-quoted payload `raw` (quotes already stripped) into `buf` under `mode`, without allocating.
@(require_results)
decode_quoted_into :: proc "contextless" (raw: []u8, buf: []u8, mode: Escape_Mode) -> (s: string, ok: bool) #no_bounds_check {
	i, w := 0, 0
	base := raw_data(raw)
	n := len(raw)
	for i < n {
		c := raw[i]
		if c == '\\' {
			r, step := decode_escape(base[i:], n - i, mode)
			if step == 0 {
				if mode == .Dotenv && i + 1 < n {
					q, st := kernel.utf8_step(base[i + 1:], base[n:])
					if st == .Ok {
						clen := intrinsics.ptr_sub(q, base[i + 1:])
						if w + clen > len(buf) { return "", false }
						intrinsics.mem_copy_non_overlapping(&buf[w], base[i + 1:], clen)
						w += clen
						i += 1 + clen
						continue
					}
				}
				return "", false
			}
			enc, enc_n := utf8.encode_rune(r)
			if w + enc_n > len(buf) {
				return "", false
			}
			for j in 0 ..< enc_n {
				buf[w + j] = enc[j]
			}
			w += enc_n
			i += step
			continue
		}
		start := i
		i += 1
		for i < n && raw[i] != '\\' {
			i += 1
		}
		seg_len := i - start
		if w + seg_len > len(buf) {
			return "", false
		}
		intrinsics.mem_copy_non_overlapping(&buf[w], base[start:], seg_len)
		w += seg_len
	}
	return string(buf[:w]), true
}

// Streaming piece reader over a double-quoted token's decoded bytes (no stack cap, zero heap allocation).
// Tokens without `tape.SPELLING_DECODE` stream raw bytes untouched so plain `tape.Name` lookups never unescape.
Quoted_Stream :: struct {
	raw:      []u8,
	pos:      int,
	mode:     Escape_Mode,
	raw_only: bool,
	utf:      [4]u8,
}

quoted_stream_init :: #force_inline proc "contextless" (src: []u8, t: tape.Token, mode: Escape_Mode) -> Quoted_Stream {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {mode = mode, raw_only = true}
	}
	return {
		raw      = src[t.lo:][:t.n],
		pos      = 0,
		mode     = mode,
		raw_only = (t.spelling & tape.SPELLING_DECODE) == 0,
	}
}

@(require_results)
quoted_stream_next :: proc "contextless" (r: ^Quoted_Stream) -> (piece: []u8, ok: bool) #no_bounds_check {
	raw := r.raw
	n := len(raw)
	if r.pos >= n {
		return nil, false
	}
	i := r.pos
	if r.raw_only {
		r.pos = n
		return raw[i:n], true
	}
	if raw[i] == '\\' {
		ch, step := decode_escape(raw_data(raw)[i:], n - i, r.mode)
		if step == 0 {
			if r.mode == .Dotenv && i + 1 < n {
				q, st := kernel.utf8_step(raw_data(raw)[i + 1:], raw_data(raw)[n:])
				if st == .Ok {
					clen := intrinsics.ptr_sub(q, raw_data(raw)[i + 1:])
					r.pos = i + 1 + clen
					return raw[i + 1 : i + 1 + clen], true
				}
			}
			r.pos = n
			return nil, false
		}
		enc, enc_n := utf8.encode_rune(ch)
		r.utf = enc
		r.pos = i + step
		return r.utf[:enc_n], true
	}
	start := i
	i += 1
	for i < n && raw[i] != '\\' {
		i += 1
	}
	r.pos = i
	return raw[start:i], true
}

// Allocation-free, unbounded-length `Format.same_text` for tokens decoded by `Quoted_Stream` under `$M`.
@(require_results)
stream_quoted_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token, $M: Escape_Mode) -> bool {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo || o.lo > u64(len(other)) || u64(o.n) > u64(len(other)) - o.lo {
		return false
	}
	init :: #force_inline proc "contextless" (s: []u8, tok: tape.Token) -> Quoted_Stream {
		return quoted_stream_init(s, tok, M)
	}
	return tape.stream_same_text(src, t, other, o, init, quoted_stream_next)
}

// Allocation-free, unbounded-length `Format.key_hash` for tokens decoded by `Quoted_Stream` under `$M`.
@(require_results)
stream_quoted_key_hash :: proc "contextless" (src: []u8, t: tape.Token, $M: Escape_Mode) -> u32 {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return 0
	}
	init :: #force_inline proc "contextless" (s: []u8, tok: tape.Token) -> Quoted_Stream {
		return quoted_stream_init(s, tok, M)
	}
	return tape.stream_key_hash(src, t, init, quoted_stream_next)
}
