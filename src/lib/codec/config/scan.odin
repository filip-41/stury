// `simd` is unused when `kernel.NO_SIMD` is true.
#+vet !unused-imports
package config

import "base:intrinsics"
import "core:simd"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared SIMD/SWAR text-scanning, UTF-8 validation, escape decoding, HCL template skipping,
// and streaming allocation-free key comparison/hashing primitives for line-oriented config formats.

// Controls which backslash escapes and template markers `decode_escape` / `decode_quoted_into` recognize.
Escape_Mode :: enum u8 {
	Ini,    // \\ \" \n \r \t \0 \b \f \' \; \# \xHH \uHHHH (with surrogate pairs) \UHHHHHHHH
	Hcl,    // \\ \" \n \r \t \uHHHH (with surrogate pairs) \UHHHHHHHH + $${ -> ${ and %%{ -> %{
	Dotenv, // \\ \" \n \r \t \f \b \v \0 \$ \' \/ \uHHHH (with surrogate pairs) + literal \X
}

@(private = "file")
V16 :: #simd[16]u8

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

@(private = "file", rodata)
HCL_QUOTED_ASCII_STOP: [256]bool = {
	0x00 ..< 0x20 = true,
	'"'           = true,
	'\\'          = true,
	'$'           = true,
	'%'           = true,
	0x7F ..= 0xFF = true,
}

@(private = "file")
line_hits16 :: #force_inline proc "contextless" (v: V16) -> bool {
	hi := simd.lanes_ge(v, V16(0x80))
	nl := simd.lanes_eq(v, V16('\n'))
	cr := simd.lanes_eq(v, V16('\r'))
	return kernel.any_lane16(simd.bit_or(simd.bit_or(hi, nl), cr))
}

@(private = "file")
line_hits8 :: #force_inline proc "contextless" (w: u64) -> bool {
	return (w & kernel.SWAR_HIGH) != 0 || kernel.swar_has_byte(w, '\n') || kernel.swar_has_byte(w, '\r')
}

@(private = "file")
quoted_hits16 :: #force_inline proc "contextless" (v: V16) -> bool {
	m := kernel.control_or_high(v, true)
	return kernel.any_lane16(simd.bit_or(m, simd.bit_or(simd.lanes_eq(v, V16('"')), simd.lanes_eq(v, V16('\\')))))
}

@(private = "file")
quoted_hits8 :: #force_inline proc "contextless" (w: u64) -> bool {
	return (w & kernel.SWAR_HIGH) != 0 || kernel.swar_has_less(w, 0x20) || kernel.swar_has_byte(w, '"') || kernel.swar_has_byte(w, '\\') || kernel.swar_has_byte(w, 0x7F)
}

@(private = "file")
hcl_quoted_hits16 :: #force_inline proc "contextless" (v: V16) -> bool {
	m1 := simd.bit_or(kernel.control_or_high(v, true), simd.bit_or(simd.lanes_eq(v, V16('"')), simd.lanes_eq(v, V16('\\'))))
	m2 := simd.bit_or(simd.lanes_eq(v, V16('$')), simd.lanes_eq(v, V16('%')))
	return kernel.any_lane16(simd.bit_or(m1, m2))
}

@(private = "file")
hcl_quoted_hits8 :: #force_inline proc "contextless" (w: u64) -> bool {
	return (w & kernel.SWAR_HIGH) != 0 || kernel.swar_has_less(w, 0x20) || kernel.swar_has_byte(w, '"') || kernel.swar_has_byte(w, '\\') || kernel.swar_has_byte(w, '$') || kernel.swar_has_byte(w, '%') || kernel.swar_has_byte(w, 0x7F)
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
	when !kernel.NO_SIMD {
		return kernel.clean_prefix(b, &LINE_ASCII_STOP, line_hits16, line_hits8)
	} else {
		return kernel.clean_prefix(b, &LINE_ASCII_STOP, kernel.no_hits16, line_hits8)
	}
}

// Returns the length of the leading clean ASCII run before `"`, `\`, `< 0x20`, `0x7F`, or `>= 0x80`.
@(require_results)
clean_quoted_ascii :: #force_inline proc "contextless" (b: []u8) -> int {
	when !kernel.NO_SIMD {
		return kernel.clean_prefix(b, &QUOTED_ASCII_STOP, quoted_hits16, quoted_hits8)
	} else {
		return kernel.clean_prefix(b, &QUOTED_ASCII_STOP, kernel.no_hits16, quoted_hits8)
	}
}

// Returns the length of the leading clean ASCII run before `"`, `\`, `$`, `%`, `< 0x20`, `0x7F`, or `>= 0x80`.
@(require_results)
clean_hcl_quoted_ascii :: #force_inline proc "contextless" (b: []u8) -> int {
	when !kernel.NO_SIMD {
		return kernel.clean_prefix(b, &HCL_QUOTED_ASCII_STOP, hcl_quoted_hits16, hcl_quoted_hits8)
	} else {
		return kernel.clean_prefix(b, &HCL_QUOTED_ASCII_STOP, kernel.no_hits16, hcl_quoted_hits8)
	}
}

// Validates UTF-8 across `src[lo:hi]` using 64-byte SIMD `kernel.ascii_prefix` skipping.
@(require_results)
validate_utf8_range :: proc "contextless" (src: []u8, lo, hi: int) -> (bad_at: int, truncated: bool, ok: bool) #no_bounds_check {
	p := lo
	base := raw_data(src)
	end_ptr := base[hi:]
	for p < hi {
		p += kernel.ascii_prefix(src[p:hi])
		if p >= hi {
			return hi, false, true
		}
		q, step := kernel.utf8_step(base[p:], end_ptr)
		switch step {
		case .Ok:
			p = intrinsics.ptr_sub(q, base)
		case .Truncated:
			return p, true, false
		case .Ill:
			return p, false, false
		}
	}
	return hi, false, true
}

// Scans from `pos` to the first `\n`, `\r`, or `len(src)` while validating UTF-8 unless `allow_invalid_utf8` is true.
@(require_results)
scan_comment_line :: #force_inline proc "contextless" (src: []u8, pos: int, allow_invalid_utf8: bool) -> (end: int, bad_at: int, truncated: bool, tolerated: bool, ok: bool) #no_bounds_check {
	p := pos
	base := raw_data(src)
	end_ptr := base[len(src):]
	for p < len(src) {
		p += clean_line_ascii(src[p:])
		if p >= len(src) || src[p] == '\n' || src[p] == '\r' {
			return p, 0, false, tolerated, true
		}
		q, step := kernel.utf8_step(base[p:], end_ptr)
		if step == .Ok {
			p = intrinsics.ptr_sub(q, base)
			continue
		}
		if allow_invalid_utf8 {
			tolerated = true
			p = intrinsics.ptr_sub(q, base)
			continue
		}
		return p, p, step == .Truncated, false, false
	}
	return p, 0, false, tolerated, true
}

// Parses 8 hex digits at `h` (caller ensures 8 readable bytes) into a valid Unicode scalar.
@(private = "file", require_results)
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
@(private = "file", require_results)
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
	case .Hcl:
		if e[1] == 'U' {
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

@(private = "file")
TEMPLATE_STACK_CAP :: 4096

// Packed bitset state for iterative HCL `${...}` / `%{...}` template scanning (4,096 nesting levels):
// bit = 0 inside `${...}`/`%{...}`/`{...}` braces, 1 inside `"..."` string.
@(private)
Hcl_Template_State :: struct {
	stack: [TEMPLATE_STACK_CAP / 64]u64,
	sp:    int,
	i:     int,
}

// Advances `st` across `raw` starting at `st.i`. When `$STOP_STR_NON_ASCII` is true, pauses and returns
// `(pos, true, true)` at any non-ASCII byte inside a nested `"..."` string literal so the caller can escape
// it and resume; otherwise runs to the matching `}` and returns `(end, false, st.sp == 0)`.
@(private, require_results)
step_hcl_template_span :: #force_inline proc "contextless" (
	raw: []u8,
	st: ^Hcl_Template_State,
	$STOP_STR_NON_ASCII: bool,
) -> (pos: int, paused: bool, ok: bool) #no_bounds_check {
	n := len(raw)
	for st.i < n && st.sp > 0 {
		top := st.sp - 1
		in_str := (st.stack[top >> 6] & (u64(1) << uint(top & 63))) != 0
		if in_str {
			c := raw[st.i]
			when STOP_STR_NON_ASCII {
				if c >= 0x80 {
					return st.i, true, true
				}
			}
			if c == '\\' {
				when STOP_STR_NON_ASCII {
					if st.i + 1 < n && raw[st.i + 1] >= 0x80 {
						st.i += 1
						continue
					}
				}
				st.i += 2 if st.i + 1 < n else 1
				continue
			}
			if c == '"' {
				st.sp -= 1
				st.i += 1
				continue
			}
			if (c == '$' || c == '%') && st.i + 2 < n && raw[st.i + 1] == c && raw[st.i + 2] == '{' {
				st.i += 3
				continue
			}
			if (c == '$' || c == '%') && st.i + 1 < n && raw[st.i + 1] == '{' {
				if st.sp >= TEMPLATE_STACK_CAP {
					return n, false, false
				}
				st.stack[st.sp >> 6] &~= u64(1) << uint(st.sp & 63)
				st.sp += 1
				st.i += 2
				continue
			}
			st.i += 1
			continue
		}
		// Inside template expression braces.
		c := raw[st.i]
		switch c {
		case '"':
			if st.sp >= TEMPLATE_STACK_CAP {
				return n, false, false
			}
			st.stack[st.sp >> 6] |= u64(1) << uint(st.sp & 63)
			st.sp += 1
			st.i += 1
		case '{':
			if st.sp >= TEMPLATE_STACK_CAP {
				return n, false, false
			}
			st.stack[st.sp >> 6] &~= u64(1) << uint(st.sp & 63)
			st.sp += 1
			st.i += 1
		case '}':
			st.sp -= 1
			st.i += 1
		case '#':
			st.i += 1
			for st.i < n && raw[st.i] != '\n' {
				st.i += 1
			}
		case '/':
			if st.i + 1 < n && raw[st.i + 1] == '/' {
				st.i += 2
				for st.i < n && raw[st.i] != '\n' {
					st.i += 1
				}
			} else if st.i + 1 < n && raw[st.i + 1] == '*' {
				st.i += 2
				for st.i + 1 < n && !(raw[st.i] == '*' && raw[st.i + 1] == '/') {
					st.i += 1
				}
				if st.i + 1 >= n {
					return n, false, false
				}
				st.i += 2
			} else {
				st.i += 1
			}
		case '<':
			if st.i + 1 < n && raw[st.i + 1] == '<' {
				next_i, _ := skip_hcl_heredoc(raw, st.i, true)
				st.i = next_i
			} else {
				st.i += 1
			}
		case:
			st.i += 1
		}
	}
	return st.i, false, st.sp == 0
}

// Iteratively skips a balanced HCL `${...}` or `%{...}` template starting at `start` (pointing at `$` or `%`).
// Handles nested double-quoted strings containing nested `${...}`/`%{...}`, `$${`/`%%{` escapes,
// `#`/`//`/`/* */` comments, and nested heredocs `<<EOF` / `<<-EOF` without recursion or allocation.
// Returns `(end, true)` with `end` immediately after the matching `}` when balanced, or `(len(raw), false)` / `(start, false)` if unbalanced.
@(require_results)
skip_hcl_template_span :: proc "contextless" (raw: []u8, start: int) -> (end: int, ok: bool) #no_bounds_check {
	n := len(raw)
	if start + 1 >= n || (raw[start] != '$' && raw[start] != '%') || raw[start + 1] != '{' {
		return start, false
	}
	st := Hcl_Template_State{sp = 1, i = start + 2}
	end, _, ok = step_hcl_template_span(raw, &st, false)
	return end, ok
}

// Skips an HCL `<<EOF` / `<<-EOF` heredoc starting at `start` (pointing at `<<`).
// When `skip_eol` is true, returns the offset past the closing marker's newline; otherwise returns the end of the marker.
// Returns `ok = false` when `start` is not a valid heredoc introducer or EOF is reached before the closing marker.
@(require_results)
skip_hcl_heredoc :: proc "contextless" (raw: []u8, start: int, skip_eol: bool) -> (end: int, ok: bool) #no_bounds_check {
	n := len(raw)
	p := start + 2
	indented := false
	if p < n && raw[p] == '-' {
		indented = true
		p += 1
	}
	m_lo := p
	if m_lo >= n || !((raw[m_lo] >= 'A' && raw[m_lo] <= 'Z') || (raw[m_lo] >= 'a' && raw[m_lo] <= 'z') || raw[m_lo] == '_' || raw[m_lo] >= 0x80) {
		return start + 2, false
	}
	for p < n && ((raw[p] >= 'A' && raw[p] <= 'Z') || (raw[p] >= 'a' && raw[p] <= 'z') || (raw[p] >= '0' && raw[p] <= '9') || raw[p] == '_' || raw[p] == '-' || raw[p] >= 0x80) {
		p += 1
	}
	marker := string(raw[m_lo:p])
	if p < n && raw[p] == '\r' && p + 1 < n && raw[p + 1] == '\n' {
		p += 2
	} else if p < n && raw[p] == '\n' {
		p += 1
	} else {
		return p, false
	}
	for p < n {
		line_lo := p
		for p < n && raw[p] != '\n' {
			p += 1
		}
		line_hi := p - 1 if (p > line_lo && raw[p - 1] == '\r') else p
		if p < n && raw[p] == '\n' {
			p += 1
		}
		chk := line_lo
		if indented {
			for chk < line_hi && is_hws(raw[chk]) {
				chk += 1
			}
		}
		if string(raw[chk:line_hi]) == marker {
			return p if skip_eol else line_hi, true
		}
	}
	return n, false
}

// Decodes a double-quoted payload `raw` (quotes already stripped) into `buf` under `mode`, without allocating.
// For `.Hcl`, also unescapes `$${` -> `${` and `%%{` -> `%{` in literal template text (leaving balanced `${...}` / `%{...}` intact).
// Returns `("", false)` on invalid escape, buffer overflow, or unbalanced HCL template.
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
						if clen > len(buf) - w { return "", false }
						intrinsics.mem_copy_non_overlapping(&buf[w], base[i + 1:], clen)
						w += clen
						i += 1 + clen
						continue
					}
				}
				return "", false
			}
			enc, enc_n := utf8.encode_rune(r)
			if enc_n > len(buf) - w {
				return "", false
			}
			for j in 0 ..< enc_n {
				buf[w + j] = enc[j]
			}
			w += enc_n
			i += step
			continue
		}
		if mode == .Hcl && (c == '$' || c == '%') && i + 2 < n && raw[i + 1] == c && raw[i + 2] == '{' {
			if 2 > len(buf) - w {
				return "", false
			}
			buf[w] = c
			buf[w + 1] = '{'
			w += 2
			i += 3
			continue
		}
		if mode == .Hcl && (c == '$' || c == '%') && i + 1 < n && raw[i + 1] == '{' {
			end, tok := skip_hcl_template_span(raw, i)
			if !tok {
				return "", false
			}
			seg_len := end - i
			if seg_len > len(buf) - w {
				return "", false
			}
			intrinsics.mem_copy_non_overlapping(&buf[w], base[i:], seg_len)
			w += seg_len
			i = end
			continue
		}
		start := i
		i += 1
		for i < n && raw[i] != '\\' && !(mode == .Hcl && (raw[i] == '$' || raw[i] == '%')) {
			i += 1
		}
		seg_len := i - start
		if seg_len > len(buf) - w {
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
	bad:      bool,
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
	c := raw[i]
	if c == '\\' {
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
			r.bad = true
			r.pos = n
			return nil, false
		}
		enc, enc_n := utf8.encode_rune(ch)
		r.utf = enc
		r.pos = i + step
		return r.utf[:enc_n], true
	}
	if r.mode == .Hcl && (c == '$' || c == '%') && i + 2 < n && raw[i + 1] == c && raw[i + 2] == '{' {
		r.utf[0] = c
		r.utf[1] = '{'
		r.pos = i + 3
		return r.utf[:2], true
	}
	if r.mode == .Hcl && (c == '$' || c == '%') && i + 1 < n && raw[i + 1] == '{' {
		end, tok := skip_hcl_template_span(raw, i)
		if !tok {
			r.bad = true
			r.pos = n
			return nil, false
		}
		r.pos = end
		return raw[i:end], true
	}
	start := i
	i += 1
	for i < n && raw[i] != '\\' && !(r.mode == .Hcl && (raw[i] == '$' || raw[i] == '%')) {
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
stream_quoted_key_hash :: proc "contextless" (src: []u8, t: tape.Token, $M: Escape_Mode, seed: u64 = 0) -> u32 {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return 0
	}
	init :: #force_inline proc "contextless" (s: []u8, tok: tape.Token) -> Quoted_Stream {
		return quoted_stream_init(s, tok, M)
	}
	return tape.stream_key_hash(src, t, init, quoted_stream_next, seed)
}

@(private = "file", rodata)
FILE_HEADER_PREFIXES := [?]string{
	"yaml-language-server:",
	"$schema",
	"@schema",
	"json-schema",
	"taplo:",
	"yamllint",
	"-*-",
	"vim:",
	"vi:",
	"ex:",
	"coding:",
	"encoding:",
	"spdx-license-identifier:",
	"copyright",
	"do not edit",
	"code generated",
	"@generated",
}

// Reports whether a raw top-of-file `#...` comment is a file-level header/directive
// (shebang, schema pragma, editor modeline, license/generated notice) rather than a
// leading comment on the first key or section.
is_file_header_comment :: proc "contextless" (raw: []u8) -> bool #no_bounds_check {
	if len(raw) < 2 || raw[0] != '#' {
		return false
	}
	if raw[1] == '!' || raw[1] == ':' {
		return true
	}
	i := 1
	for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t') {
		i += 1
	}
	rest := raw[i:]
	if len(rest) == 0 {
		return false
	}
	for p in FILE_HEADER_PREFIXES {
		if len(rest) >= len(p) && spell.ascii_eq_fold(string(rest[:len(p)]), p) {
			return true
		}
	}
	return false
}
