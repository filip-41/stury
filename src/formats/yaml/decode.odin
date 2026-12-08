package yaml

import "core:unicode/utf8"
import "stury:lib/core/tape"

// YAML scalar decoding, `!!binary` base64 payload decoding/key normalization, and decode buffer sizing (`decode_room`).

@(private)
Decoded :: struct {
	buf:  []u8,
	n:    int,
	over: bool,
}

@(private)
decoded_emit :: proc "contextless" (state: rawptr, b: u8) -> bool #no_bounds_check {
	o := (^Decoded)(state)
	if o.n < len(o.buf) {
		o.buf[o.n] = b
		o.n += 1
		return true
	}
	o.over = true
	return false
}

@(private)
decode_scalar_bytes :: proc "contextless" (span: []u8, spelling: u16, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	o := Decoded{buf = buf}
	_ = stream_scalar_bytes(span, spelling, &o, decoded_emit)
	return string(buf[:o.n]), !o.over
}

@(private)
decode_number_scalar_bytes :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	o := Decoded{buf = buf}
	_ = stream_number_scalar_bytes(src[t.lo:][:t.n], t.spelling, &o, decoded_emit)
	return string(buf[:o.n]), !o.over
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

@(private)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	switch t.kind {
	case .Null, .True: return 4
	case .False:       return 5
	case .Number:
		nk := Number_Spelling(t.spelling & tape.NUMBER_KIND)
		if nk == .Inf || nk == .Nan || nk == .Quoted_Inf || nk == .Quoted_Nan { return 5 }
		if nk == .Hex || nk == .Octal || nk == .Binary || nk == .Quoted_Hex || nk == .Quoted_Octal || nk == .Block_Num {
			return max(40, int(t.n) * 5 / 4 + 4)
		}
		return max(40, int(t.n) + 8)
	case .Bytes:
		return int(t.n)
	case .String, .Plain:
		if t.spelling & tape.SPELLING_DECODE == 0 { return 0 }
		return 3 * int(t.n) if t.spelling & tape.SPELLING_LAX != 0 else int(t.n)
	case .Array, .Object, .End:
	}
	return 0
}

@(private = "file")
decode_binary_to :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, normalize: bool) -> (string, bool) #no_bounds_check {
	span := src[t.lo:][:t.n]
	b64 := Binary_Writer{buf = buf, normalize = normalize}
	if text_style_of(t.spelling) == .Plain && t.spelling & tape.SPELLING_DECODE == 0 {
		for b in span { if !binary_put(&b64, b) { return "", false } }
		return string(buf[:b64.n]), true
	}
	if !stream_scalar_bytes(span, t.spelling, &b64, binary_stream_cb) { return "", false }
	return string(buf[:b64.n]), true
}

@(private = "file")
Binary_Writer :: struct {
	buf:       []u8,
	n:         int,
	quad:      [4]u8,
	qlen:      int,
	normalize: bool,
}

@(private = "file")
binary_stream_cb :: proc "contextless" (state: rawptr, b: u8) -> bool { return binary_put((^Binary_Writer)(state), b) }

@(private = "file")
binary_put :: proc "contextless" (w: ^Binary_Writer, b: u8) -> bool #no_bounds_check {
	if b == ' ' || b == '\t' || b == '\n' || b == '\r' { return true }
	if w.normalize {
		if w.n >= len(w.buf) { return false }
		w.buf[w.n] = b; w.n += 1
		return true
	}
	w.quad[w.qlen] = b
	w.qlen += 1
	if w.qlen < 4 { return true }
	v0, v1 := b64_val(w.quad[0]), b64_val(w.quad[1])
	if w.n >= len(w.buf) { return false }
	w.buf[w.n] = (v0 << 2) | (v1 >> 4); w.n += 1
	if w.quad[2] != '=' {
		v2 := b64_val(w.quad[2])
		if w.n >= len(w.buf) { return false }
		w.buf[w.n] = ((v1 & 0xF) << 4) | (v2 >> 2); w.n += 1
		if w.quad[3] != '=' {
			if w.n >= len(w.buf) { return false }
			w.buf[w.n] = ((v2 & 0x3) << 6) | b64_val(w.quad[3]); w.n += 1
		}
	}
	w.qlen = 0
	return true
}

@(private = "file")
b64_val :: #force_inline proc "contextless" (c: u8) -> u8 {
	switch c {
	case 'A' ..= 'Z': return c - 'A'
	case 'a' ..= 'z': return c - 'a' + 26
	case '0' ..= '9': return c - '0' + 52
	case '+':         return 62
	case '/':         return 63
	}
	return 0
}

@(private)
stream_scalar_bytes :: proc "contextless" (span: []u8, spelling: u16, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool #no_bounds_check {
	st := text_style_of(spelling)
	return stream_block_bytes(span, spelling, state, emit) if is_block_scalar_style(st) else stream_flow_bytes(span, st, state, emit)
}

@(private = "file")
flush_ws :: #force_inline proc "contextless" (s: []u8, ws_lo, ws_hi: ^int, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool #no_bounds_check {
	for k in ws_lo^ ..< ws_hi^ { if !emit(state, s[k]) { return false } }
	ws_lo^, ws_hi^ = 0, 0
	return true
}

@(private = "file")
emit_rune :: proc "contextless" (cp: u32, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool {
	r, n := utf8.encode_rune(rune(cp))
	for k in 0 ..< n { if !emit(state, r[k]) { return false } }
	return true
}

@(private = "file")
emit_repeat :: #force_inline proc "contextless" (n: int, b: u8, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool {
	for _ in 0 ..< n { if !emit(state, b) { return false } }
	return true
}

@(private = "file")
stream_flow_bytes :: proc "contextless" (s: []u8, style: tape.Style, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool #no_bounds_check {
	ws_lo, ws_hi, i := 0, 0, 0
	for i < len(s) {
		c := s[i]
		switch {
		case c == '\n' || c == '\r':
			ws_lo, ws_hi = 0, 0
			empties: int
			i, empties = skip_empty_lines(s, skip_break(s, i))
			if empties == 0 {
				if !emit(state, ' ') { return false }
			} else if !emit_repeat(empties, '\n', state, emit) {
				return false
			}
		case style == .Double && c == '\\':
			if !flush_ws(s, &ws_lo, &ws_hi, state, emit) { return false }
			i += 1
			if i >= len(s) { return true }
			e := s[i]
			if e == '\n' || e == '\r' {
				empties: int
				i, empties = skip_empty_lines(s, skip_break(s, i))
				if !emit_repeat(empties, '\n', state, emit) { return false }
				continue
			}
			i += 1
			switch e {
			case '0':      if !emit(state, 0) { return false }
			case 'a':      if !emit(state, 7) { return false }
			case 'b':      if !emit(state, 8) { return false }
			case 't', '\t': if !emit(state, '\t') { return false }
			case 'n':      if !emit(state, '\n') { return false }
			case 'v':      if !emit(state, 11) { return false }
			case 'f':      if !emit(state, 12) { return false }
			case 'r':      if !emit(state, '\r') { return false }
			case 'e':      if !emit(state, 27) { return false }
			case ' ', '"', '/', '\\': if !emit(state, e) { return false }
			case 'N':      if !emit_rune(0x85, state, emit) { return false }
			case '_':      if !emit_rune(0xa0, state, emit) { return false }
			case 'L':      if !emit_rune(0x2028, state, emit) { return false }
			case 'P':      if !emit_rune(0x2029, state, emit) { return false }
			case 'x', 'u', 'U':
				digits := 2 if e == 'x' else 4 if e == 'u' else 8
				cp, _ := yaml_hex_run(s, i, digits)
				i += digits
				if !emit_rune(cp, state, emit) { return false }
			}
		case style == .Single && c == '\'':
			if !flush_ws(s, &ws_lo, &ws_hi, state, emit) || !emit(state, '\'') { return false }
			i += 2
		case c == ' ' || c == '\t':
			if ws_hi == ws_lo { ws_lo = i }
			ws_hi = i + 1
			i += 1
		case:
			if !flush_ws(s, &ws_lo, &ws_hi, state, emit) || !emit(state, c) { return false }
			i += 1
		}
	}
	return flush_ws(s, &ws_lo, &ws_hi, state, emit)
}

@(private = "file")
stream_block_bytes :: proc "contextless" (s: []u8, spelling: u16, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool #no_bounds_check {
	if len(s) == 0 { return true }
	folded := s[0] == '>'
	keep, strip := false, false
	i := 1
	for i < len(s) && s[i] != '\n' && s[i] != '\r' && s[i] != ' ' && s[i] != '\t' {
		keep ||= s[i] == '+'
		strip ||= s[i] == '-'
		i += 1
	}
	for i < len(s) && s[i] != '\n' && s[i] != '\r' { i += 1 }
	if i >= len(s) { return true }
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
	last := -1
	for pass in 0 ..< 2 {
		first, prev_spaced := true, false
		empties := 0
		for j := i; j < len(s); {
			m := j
			for m < len(s) && s[m] == ' ' { m += 1 }
			e := m
			for e < len(s) && s[e] != '\n' && s[e] != '\r' { e += 1 }
			empty := m == e && m - j <= ci
			if pass == 0 {
				if !empty { last = j }
			} else if empty {
				if last >= 0 && j < last { empties += 1 } else if keep { if !emit(state, '\n') { return false } }
			} else {
				lo := min(j + ci, e)
				spaced := lo < e && (s[lo] == ' ' || s[lo] == '\t')
				if first {
					if !emit_repeat(empties, '\n', state, emit) { return false }
				} else if !folded || prev_spaced || spaced {
					if !emit_repeat(empties + 1, '\n', state, emit) { return false }
				} else if empties == 0 {
					if !emit(state, ' ') { return false }
				} else {
					if !emit_repeat(empties, '\n', state, emit) { return false }
				}
				for b in s[lo:e] { if !emit(state, b) { return false } }
				first, prev_spaced, empties = false, spaced, 0
				if j == last && !strip { if !emit(state, '\n') { return false } }
			}
			j = skip_break(s, e) if e < len(s) else e
		}
	}
	return true
}

@(private)
stream_number_scalar_bytes :: proc "contextless" (span: []u8, spelling: u16, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool {
	if number_is_block(Number_Spelling(spelling & tape.NUMBER_KIND)) { return stream_block_bytes(span, spelling, state, emit) }
	return stream_flow_bytes(span, .Single if text_style_of(spelling) == .Single else .Double, state, emit)
}
