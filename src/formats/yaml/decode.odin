package yaml

import "core:encoding/base64"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// YAML scalar decoding, `!!binary` base64 payload decoding/key normalization, and decode buffer sizing (`decode_room`).

@(private)
Decoded :: struct {
	buf: []u8,
	n:   int,
}

@(private)
decoded_emit :: proc "contextless" (state: rawptr, b: u8) -> bool #no_bounds_check {
	o := (^Decoded)(state)
	if o.n < len(o.buf) {
		o.buf[o.n] = b
		o.n += 1
		return true
	}
	return false
}

@(private)
decode_scalar_bytes :: proc "contextless" (span: []u8, spelling: u16, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	o := Decoded{buf = buf}
	ok = stream_scalar_bytes(span, spelling, &o, decoded_emit)
	return string(buf[:o.n]), ok
}

@(private)
decode_number_scalar_bytes :: proc "contextless" (span: []u8, spelling: u16, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	o := Decoded{buf = buf}
	ok = stream_number_scalar_bytes(span, spelling, &o, decoded_emit)
	return string(buf[:o.n]), ok
}

@(private)
scalar_needs_decode :: #force_inline proc "contextless" (t: tape.Token) -> bool {
	if t.kind == .Number {
		nk := Number_Spelling(t.spelling & tape.NUMBER_KIND)
		return number_is_quoted(nk) || number_is_block(nk)
	}
	return t.spelling & tape.SPELLING_DECODE != 0
}

@(private = "file")
skip_empty_lines :: proc "contextless" (s: []u8, at_in: int) -> (at, empties: int) #no_bounds_check {
	at = at_in
	for {
		for at < len(s) && (s[at] == ' ' || s[at] == '\t') { at += 1 }
		if at < len(s) && (s[at] == '\n' || s[at] == '\r') {
			at = skip_break(s, at)
			empties += 1
			continue
		}
		return
	}
}

@(private = "file")
skip_break :: #force_inline proc "contextless" (s: []u8, i: int) -> int #no_bounds_check {
	return i + 2 if s[i] == '\r' && i + 1 < len(s) && s[i + 1] == '\n' else i + 1
}

@(private)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	switch t.kind {
	case .Null:   return copy_literal("null", buf)
	case .False:  return copy_literal("false", buf)
	case .True:   return copy_literal("true", buf)
	case .Number: return canonical_number_to(src, t, buf)
	case .Bytes:  return decode_binary_to(src, t, buf, t.role == .Key)
	case .String, .Plain:
		if t.spelling & tape.SPELLING_DECODE == 0 { return copy_literal(string(src[t.lo:][:t.n]), buf) }
		return decode_scalar_bytes(src[t.lo:][:t.n], t.spelling, buf)
	case .Array, .Object, .End:
	}
	return "", false
}

@(private)
copy_literal :: #force_inline proc "contextless" (lit: string, buf: []u8) -> (string, bool) {
	if len(buf) < len(lit) { return "", false }
	return string(buf[:copy(buf, lit)]), true
}

@(private = "file")
clamp_room :: #force_inline proc "contextless" (v: u64) -> int {
	return int(min(v, u64(max(int))))
}

@(private)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	switch t.kind {
	case .Null, .True: return 4
	case .False:       return 5
	case .Number:
		nk := Number_Spelling(t.spelling & tape.NUMBER_KIND)
		if nk == .Inf || nk == .Nan || nk == .Quoted_Inf || nk == .Quoted_Nan { return 5 }
		if nk == .Hex || nk == .Octal || nk == .Binary || nk == .Quoted_Hex || nk == .Quoted_Octal || nk == .Block_Num {
			return clamp_room(max(u64(40), u64(t.n) * 5 / 4 + 4))
		}
		return clamp_room(max(u64(40), u64(t.n) + 8))
	case .Bytes:
		return clamp_room(u64(t.n))
	case .String, .Plain:
		if t.spelling & tape.SPELLING_DECODE == 0 { return 0 }
		// `SPELLING_LAX` in YAML marks only `\L`/`\P` (2 -> 3 UTF-8 bytes).
		return clamp_room(u64(t.n) + u64(t.n) / 2) if t.spelling & tape.SPELLING_LAX != 0 else clamp_room(u64(t.n))
	case .Array, .Object, .End:
	}
	return 0
}

@(private = "file")
decode_binary_to :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, normalize: bool) -> (string, bool) #no_bounds_check {
	span := src[t.lo:][:t.n]
	if normalize {
		o := Decoded{buf = buf}
		if !stream_binary_bytes(span, t.spelling, &o, decoded_emit) { return "", false }
		return string(buf[:o.n]), true
	}
	b64 := Binary_Writer{buf = buf}
	if !stream_binary_bytes(span, t.spelling, &b64, binary_stream_cb) { return "", false }
	return string(buf[:b64.n]), true
}

@(private)
stream_binary_bytes :: proc "contextless" (span: []u8, spelling: u16, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool #no_bounds_check {
	r := scalar_reader_init(span, spelling, skip_ws = true)
	for chunk in scalar_reader_next(&r) {
		for b in chunk { if !emit(state, b) { return false } }
	}
	return true
}

@(private = "file")
Binary_Writer :: struct {
	buf:  []u8,
	n:    int,
	quad: [4]u8,
	qlen: int,
}

@(private = "file")
binary_stream_cb :: proc "contextless" (state: rawptr, b: u8) -> bool { return binary_put((^Binary_Writer)(state), b) }

@(private = "file")
binary_put :: proc "contextless" (w: ^Binary_Writer, b: u8) -> bool #no_bounds_check {
	w.quad[w.qlen] = b
	w.qlen += 1
	if w.qlen < 4 { return true }
	v0, v1 := u8(max(base64.DEC_TABLE[w.quad[0]], 0)), u8(max(base64.DEC_TABLE[w.quad[1]], 0))
	if w.n >= len(w.buf) { return false }
	w.buf[w.n] = (v0 << 2) | (v1 >> 4); w.n += 1
	if w.quad[2] != '=' {
		v2 := u8(max(base64.DEC_TABLE[w.quad[2]], 0))
		if w.n >= len(w.buf) { return false }
		w.buf[w.n] = ((v1 & 0xF) << 4) | (v2 >> 2); w.n += 1
		if w.quad[3] != '=' {
			if w.n >= len(w.buf) { return false }
			w.buf[w.n] = ((v2 & 0x3) << 6) | u8(max(base64.DEC_TABLE[w.quad[3]], 0)); w.n += 1
		}
	}
	w.qlen = 0
	return true
}

@(private, rodata)
SCALAR_NL_RUN := [16]u8{'\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n'}
@(private, rodata)
SCALAR_SPACE := [1]u8{' '}
@(private, rodata)
SCALAR_APOS := [1]u8{'\''}

@(private)
Scalar_Reader :: struct {
	s:         []u8,
	pend:      []u8,
	i:         int,
	ws_lo:     int, // flow: pending ws start (-1 if none); block: content indent `ci`
	ws_hi:     int, // flow: pending ws end; block: pending empty lines
	emit_n:    int,
	b_line_lo: int,
	b_line_hi: int,
	rune_buf:  [4]u8,
	mode:      u8, // 0 raw, 1 flow plain, 2 flow single, 3 flow double, 4 block
	emit_b:    u8,
	skip_ws:   bool,
	b_folded:  bool,
	b_keep:    bool,
	b_strip:   bool,
	b_first:   bool,
	b_prev_sp: bool,
	b_fin:     bool,
}

@(private)
scalar_reader_init :: proc "contextless" (s: []u8, spelling: u16, skip_ws := false) -> Scalar_Reader #no_bounds_check {
	st := tape.text_style(spelling)
	if !is_block_scalar_style(st) {
		mode: u8 = 2 if st == .Single else (3 if st == .Double else 1)
		return Scalar_Reader{s = s, ws_lo = -1, mode = mode, skip_ws = skip_ws}
	}
	r := Scalar_Reader{s = s, mode = 4, skip_ws = skip_ws, b_first = true}
	if len(s) == 0 { r.b_fin = true; return r }
	r.b_folded = s[0] == '>'
	i := 1
	for i < len(s) && s[i] != '\n' && s[i] != '\r' && s[i] != ' ' && s[i] != '\t' {
		r.b_keep ||= s[i] == '+'
		r.b_strip ||= s[i] == '-'
		i += 1
	}
	for i < len(s) && s[i] != '\n' && s[i] != '\r' { i += 1 }
	if i >= len(s) { r.i = len(s); r.b_fin = true; return r }
	i = skip_break(s, i)
	ci := block_explicit_indent(spelling)
	if ci < 0 {
		ci = max(int)
		for j := i; j < len(s); {
			m := j
			for m < len(s) && s[m] == ' ' { m += 1 }
			if m < len(s) && s[m] != '\n' && s[m] != '\r' { ci = m - j; break }
			for m < len(s) && s[m] != '\n' && s[m] != '\r' { m += 1 }
			j = skip_break(s, m) if m < len(s) else m
		}
	}
	r.i = i
	r.ws_lo = ci
	return r
}

@(private)
scalar_reader_token :: proc "contextless" (src: []u8, t: tape.Token) -> Scalar_Reader #no_bounds_check {
	if !tape.text_decodes(t) { return Scalar_Reader{s = src[t.lo:][:t.n]} }
	#partial switch t.kind {
	case .Bytes:          return scalar_reader_init(src[t.lo:][:t.n], t.spelling, skip_ws = true)
	case .String, .Plain: return scalar_reader_init(src[t.lo:][:t.n], t.spelling)
	case .Null:           return Scalar_Reader{s = transmute([]u8)string("null")}
	case .False:          return Scalar_Reader{s = transmute([]u8)string("false")}
	case .True:           return Scalar_Reader{s = transmute([]u8)string("true")}
	}
	return {}
}

@(private = "file")
scalar_reader_repeat :: #force_inline proc "contextless" (r: ^Scalar_Reader) -> []u8 {
	if r.emit_b == ' ' { r.emit_n -= 1; return SCALAR_SPACE[:] }
	k := min(r.emit_n, len(SCALAR_NL_RUN))
	r.emit_n -= k
	return SCALAR_NL_RUN[:k]
}

@(private = "file")
scalar_reader_chunk :: proc "contextless" (r: ^Scalar_Reader) -> ([]u8, bool) #no_bounds_check {
	if r.emit_n > 0 { return scalar_reader_repeat(r), true }
	if r.mode == 0 {
		if len(r.s) == 0 { return nil, false }
		out := r.s
		r.s = nil
		return out, true
	}
	s := r.s
	if r.mode == 4 {
		if r.b_line_lo < r.b_line_hi {
			out := s[r.b_line_lo:r.b_line_hi]
			r.b_line_lo = r.b_line_hi
			return out, true
		}
		ci := r.ws_lo
		for r.i < len(s) {
			j := r.i
			m := j
			for m < len(s) && s[m] == ' ' { m += 1 }
			e := m
			for e < len(s) && s[e] != '\n' && s[e] != '\r' { e += 1 }
			empty := m == e && m - j <= ci
			r.i = skip_break(s, e) if e < len(s) else e
			if empty { r.ws_hi += 1; continue }
			lo := min(j + ci, e)
			spaced := lo < e && (s[lo] == ' ' || s[lo] == '\t')
			empties := r.ws_hi
			sep_n, sep_b := 0, u8('\n')
			if r.b_first {
				sep_n = empties
			} else if !r.b_folded || r.b_prev_sp || spaced {
				sep_n = empties + 1
			} else if empties == 0 {
				sep_n, sep_b = 1, ' '
			} else {
				sep_n = empties
			}
			r.b_first, r.b_prev_sp, r.ws_hi = false, spaced, 0
			if sep_n > 0 {
				r.b_line_lo, r.b_line_hi = lo, e
				r.emit_n, r.emit_b = sep_n, sep_b
				return scalar_reader_repeat(r), true
			}
			if lo < e { return s[lo:e], true }
		}
		if !r.b_fin {
			r.b_fin = true
			if r.b_first {
				if r.b_keep && r.ws_hi > 0 {
					r.emit_n, r.emit_b = r.ws_hi, '\n'
					return scalar_reader_repeat(r), true
				}
			} else if !r.b_strip {
				r.emit_n, r.emit_b = 1 + (r.ws_hi if r.b_keep else 0), '\n'
				return scalar_reader_repeat(r), true
			}
		}
		return nil, false
	}
	// Flow scalar modes: 1 plain, 2 single, 3 double.
	for r.i < len(s) {
		c := s[r.i]
		if c == '\n' || c == '\r' {
			r.ws_lo = -1
			empties: int
			r.i, empties = skip_empty_lines(s, skip_break(s, r.i))
			if empties == 0 { return SCALAR_SPACE[:], true }
			r.emit_n, r.emit_b = empties, '\n'
			return scalar_reader_repeat(r), true
		}
		if c == ' ' || c == '\t' {
			if r.ws_lo < 0 { r.ws_lo = r.i }
			r.i += 1
			r.ws_hi = r.i
			continue
		}
		if r.ws_lo >= 0 {
			out := s[r.ws_lo:r.ws_hi]
			r.ws_lo = -1
			return out, true
		}
		if r.mode == 3 && c == '\\' {
			r.i += 1
			if r.i >= len(s) { return nil, false }
			e := s[r.i]
			if e == '\n' || e == '\r' {
				empties: int
				r.i, empties = skip_empty_lines(s, skip_break(s, r.i))
				if empties > 0 {
					r.emit_n, r.emit_b = empties, '\n'
					return scalar_reader_repeat(r), true
				}
				continue
			}
			r.i += 1
			cp := u32(0)
			if cp1 := YAML_ESCAPE_CP1[e]; cp1 != 0 {
				cp = u32(cp1 - 1)
			} else if e == 'x' || e == 'u' || e == 'U' {
				digits := 2 if e == 'x' else 4 if e == 'u' else 8
				cp, _, _ = spell.hex_run(s, r.i, digits)
				r.i += digits
			} else {
				continue
			}
			enc, n := utf8.encode_rune(rune(cp))
			r.rune_buf = enc
			return r.rune_buf[:n], true
		}
		if r.mode == 2 && c == '\'' {
			r.i += 2
			return SCALAR_APOS[:], true
		}
		start := r.i
		r.i += 1
		for r.i < len(s) {
			b := s[r.i]
			if b == '\n' || b == '\r' || b == ' ' || b == '\t' || (r.mode == 3 && b == '\\') || (r.mode == 2 && b == '\'') {
				break
			}
			r.i += 1
		}
		return s[start:r.i], true
	}
	if r.ws_lo >= 0 {
		out := s[r.ws_lo:r.ws_hi]
		r.ws_lo = -1
		return out, true
	}
	return nil, false
}

@(private)
scalar_reader_next :: proc "contextless" (r: ^Scalar_Reader) -> ([]u8, bool) #no_bounds_check {
	if !r.skip_ws { return scalar_reader_chunk(r) }
	for {
		if len(r.pend) == 0 {
			ch, ok := scalar_reader_chunk(r)
			if !ok { return nil, false }
			r.pend = ch
		}
		i := 0
		for i < len(r.pend) && kernel.is_ws(r.pend[i]) { i += 1 }
		if i == len(r.pend) { r.pend = nil; continue }
		j := i + 1
		for j < len(r.pend) && !kernel.is_ws(r.pend[j]) { j += 1 }
		out := r.pend[i:j]
		r.pend = r.pend[j:]
		return out, true
	}
}

@(private)
stream_scalar_bytes :: proc "contextless" (span: []u8, spelling: u16, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool #no_bounds_check {
	r := scalar_reader_init(span, spelling)
	for chunk in scalar_reader_next(&r) {
		for b in chunk { if !emit(state, b) { return false } }
	}
	return true
}

@(private)
stream_number_scalar_bytes :: proc "contextless" (span: []u8, spelling: u16, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool {
	r := scalar_reader_init(span, spelling)
	if !number_is_block(Number_Spelling(spelling & tape.NUMBER_KIND)) {
		r.mode = 2 if tape.text_style(spelling) == .Single else 3
	}
	for chunk in scalar_reader_next(&r) {
		for b in chunk { if !emit(state, b) { return false } }
	}
	return true
}
