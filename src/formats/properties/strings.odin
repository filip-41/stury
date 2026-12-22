package properties

import "base:intrinsics"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"

// Allocation-free streaming decoding, equality, hashing, and escaping helpers for Java `.properties`.

// Whitespace skipped on logical lines, continuation lines, and around key/value delimiters (`' '`, `'\t'`, `'\f'`).
@(private, require_results)
is_prop_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\f'
}

// Key/value terminator byte (`' '`, `'\t'`, `'\f'`, `'='`, `':'`).
@(private, require_results)
is_prop_delim :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == '=' || b == ':' || is_prop_ws(b)
}

@(private = "file", require_results)
is_eol :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == '\n' || b == '\r'
}

// Decodes a single non-continuation escape starting at `base[0] == '\\'` with `room` bytes remaining.
// Handles `\t`, `\n`, `\r`, `\f`, `\\`, `\uXXXX` (including UTF-16 surrogate pairs), and `\<other>` -> `<other>`.
@(private, require_results)
decode_prop_escape :: #force_inline proc "contextless" (base: [^]u8, room: int) -> (r: rune, step: int, ok: bool) #no_bounds_check {
	if room < 2 {
		return 0, 0, false
	}
	switch base[1] {
	case 't':  return '\t', 2, true
	case 'n':  return '\n', 2, true
	case 'r':  return '\r', 2, true
	case 'f':  return '\f', 2, true
	case '\\': return '\\', 2, true
	case 'u':
		ch, n := spell.string_escape(base, room)
		if n == 0 {
			return 0, 0, false
		}
		return ch, n, true
	}
	return rune(base[1]), 2, true
}

// Reports whether an incomplete `\u` escape at EOF is truncated rather than syntactically malformed.
@(private, require_results)
is_truncated_u_escape :: proc "contextless" (base: [^]u8, room: int) -> bool #no_bounds_check {
	if room < 6 {
		for k in 2 ..< room {
			if spell.HEX_NIBBLE[base[k]] >= 16 {
				return false
			}
		}
		return true
	}
	if room < 12 {
		unit, ok := spell.hex4(base[2:])
		if !ok || !spell.high_surrogate(unit) || (room > 6 && base[6] != '\\') || (room > 7 && base[7] != 'u') {
			return false
		}
		if room > 8 && spell.HEX_NIBBLE[base[8]] != 0xD {
			return false
		}
		if room > 9 {
			d1 := spell.HEX_NIBBLE[base[9]]
			if d1 < 0xC || d1 >= 16 {
				return false
			}
		}
		for k in 10 ..< room {
			if spell.HEX_NIBBLE[base[k]] >= 16 {
				return false
			}
		}
		return true
	}
	return false
}

// Streaming piece reader over a Java `.properties` key or value token (zero allocation, unbounded length).
@(private)
Prop_Stream :: struct {
	raw:    []u8,
	pos:    int,
	decode: bool,
	lax:    bool,
	bad:    bool,
	utf:    [4]u8,
}

@(private)
prop_stream_init :: #force_inline proc "contextless" (src: []u8, t: tape.Token) -> Prop_Stream {
	if !tape.token_in_bounds(src, t) {
		return {}
	}
	return {
		raw    = src[t.lo:][:t.n],
		decode = (t.spelling & tape.SPELLING_DECODE) != 0,
		lax    = (t.spelling & tape.SPELLING_LAX) != 0,
	}
}

@(private, require_results)
prop_stream_next :: proc "contextless" (r: ^Prop_Stream) -> (piece: []u8, ok: bool) #no_bounds_check {
	raw := r.raw
	n := len(raw)
	i := r.pos
	if i >= n {
		return nil, false
	}
	if !r.decode && !r.lax {
		r.pos = n
		return raw[i:n], true
	}
	base := raw_data(raw)
	end_p := base[n:]
	for i < n {
		c := raw[i]
		if r.decode && c == '\\' {
			// Trailing lone backslash at EOF is ignored consistently with `validate` and `build`.
			if i + 1 >= n {
				r.pos = n
				return nil, false
			}
			// Line continuation: `\` + EOL + leading `' '`/`'\t'`/`'\f'` on next line.
			if is_eol(raw[i + 1]) {
				p := config.step_eol(raw, i + 1)
				for p < n && is_prop_ws(raw[p]) {
					p += 1
				}
				i = p
				r.pos = i
				continue
			}
			next_b := raw[i + 1]
			if next_b == 'u' {
				ch, step := spell.string_escape(base[i:], n - i)
				if step == 0 {
					r.bad = true
					r.pos = n
					return nil, false
				}
				enc, enc_n := utf8.encode_rune(ch)
				r.utf = enc
				r.pos = i + step
				return r.utf[:enc_n], true
			}
			if next_b < 0x80 {
				ch, step, _ := decode_prop_escape(base[i:], n - i)
				r.utf[0] = u8(ch)
				r.pos = i + step
				return r.utf[:1], true
			}
			// Escaped non-ASCII UTF-8 sequence: drop backslash and emit the character (or U+FFFD if lax).
			q, st := kernel.utf8_step(base[i + 1:], end_p)
			if st == .Ok {
				clen := intrinsics.ptr_sub(q, base[i + 1:])
				r.pos = i + 1 + clen
				return raw[i + 1 : i + 1 + clen], true
			}
			if r.lax {
				r.pos = intrinsics.ptr_sub(q, base)
				return spell.REPLACEMENT[:], true
			}
			r.bad = true
			r.pos = n
			return nil, false
		}
		if r.lax && c >= 0x80 {
			q, st := kernel.utf8_step(base[i:], end_p)
			if st == .Ok {
				clen := intrinsics.ptr_sub(q, base[i:])
				r.pos = i + clen
				return raw[i : i + clen], true
			}
			r.pos = intrinsics.ptr_sub(q, base)
			return spell.REPLACEMENT[:], true
		}
		start := i
		i += 1
		for i < n && (!r.decode || raw[i] != '\\') && (!r.lax || raw[i] < 0x80) {
			i += 1
		}
		r.pos = i
		return raw[start:i], true
	}
	r.pos = n
	return nil, false
}

// Decodes scalar token `t` from `src` into `buf` without allocating.
@(private, require_results)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if !tape.token_in_bounds(src, t) {
		return "", false
	}
	if t.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 {
		return string(src[t.lo:][:t.n]), true
	}
	r := prop_stream_init(src, t)
	s, ok = tape.stream_text_decoded(&r, buf, prop_stream_next)
	if !ok || r.bad {
		return "", false
	}
	return s, true
}

@(private, require_results)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if !tape.token_in_bounds(src, t) || !tape.token_in_bounds(other, o) {
		return false
	}
	if (t.spelling | o.spelling) & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 {
		return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	return tape.stream_same_text(src, t, other, o, prop_stream_init, prop_stream_next)
}

@(private, require_results)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if !tape.token_in_bounds(src, t) {
		return tape.text_hash(nil, seed)
	}
	if t.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 {
		return tape.text_hash(src[t.lo:][:t.n], seed)
	}
	return tape.stream_key_hash(src, t, prop_stream_init, prop_stream_next, seed)
}
