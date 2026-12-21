package json

import "base:intrinsics"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// The value of the number node `t` of the JSON text `src`.
@(private)
number_value :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	lo, hi := t.lo, t.lo + u64(t.n)
	int_digits, frac_digits := tape.number_digits(t.spelling)
	// Bits 9 and up hold the fraction digits and the exponent bit, so 0 there and in the kind is a plain integer.
	if t.spelling & (tape.NUMBER_KIND | ~u16(0x1FF)) == 0 {
		if num, ok := spell.number_int(src, lo, hi, int_digits); ok {
			return num
		}
		return number_long(src, lo, hi)
	}
	if t.spelling & tape.NUMBER_KIND != 0 {
		return number5_value(src, lo, hi, t.spelling)
	}
	if t.spelling & tape.NUMBER_EXP != 0 {
		return spell.number_exponent(src, lo, hi, int_digits, frac_digits)
	}
	return spell.number_fraction(src, lo, hi, int_digits, frac_digits)
}

// The value of an integer past 19 digits or below `i64`'s minimum.
@(private = "file", cold)
number_long :: #force_no_inline proc "contextless" (src: []u8, lo, hi: u64) -> spell.Number {
	num, _ := spell.number_strict(src, lo, hi)
	return num
}

// Decodes the text of string node `t` of the JSON text `src`, which holds an escape or a tolerated byte, into `buf`.
// False when `buf` is shorter than `decode_room` gives.
@(private)
text_decoded :: #force_inline proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if intrinsics.expect(t.kind == .Number, false) {
		return number5_text(src, t, buf)
	}
	// An escape decodes to no more bytes than it spells, so a buffer as long as the span holds the text.
	if u64(t.n) > u64(len(buf)) {
		return "", false
	}
	if t.spelling & (SPELLING_JSON5 | tape.SPELLING_LAX) != 0 {
		if t.spelling & tape.SPELLING_LAX != 0 {
			return text_lax(src, t, buf)
		}
		return string(buf[:decode5(buf, src, t.lo, t.lo + u64(t.n))]), true
	}
	if t.n >= 64 {
		return decode_blocks(src, t, buf)
	}
	if t.n >= 16 {
		return decode_vec16(src, t, buf)
	}
	return string(buf[:decode_bytes(buf, 0, src, t.lo, t.lo + u64(t.n), false, false)]), true
}

// Decodes the text of a `SPELLING_LAX` string node, reading each maximal subpart of an ill-formed sequence as U+FFFD.
@(private = "file", cold)
text_lax :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (s: string, ok: bool) {
	if r := decode_room(src, t, nil); r < 0 || r > len(buf) {
		return "", false
	}
	lo, hi := t.lo, t.lo + u64(t.n)
	if t.spelling & SPELLING_JSON5 != 0 {
		return string(buf[:decode_bytes(buf, 0, src, lo, hi, true, true)]), true
	}
	return string(buf[:decode_bytes(buf, 0, src, lo, hi, false, true)]), true
}

// Decodes `src[p:end]` into `dst` from `dst[w]` one byte at a time and returns the end offset in `dst`. Reads JSON5
// escapes when `json5` and each maximal subpart of an ill-formed sequence as U+FFFD when `lax`.
@(private)
decode_bytes :: #force_inline proc "contextless" (dst: []u8, w: int, src: []u8, p, end: u64, $json5, $lax: bool) -> int #no_bounds_check {
	base := raw_data(src)
	out := raw_data(dst)
	p, w := p, w
	for p < end {
		c := base[p]
		when lax {
			if c >= 0x80 {
				w, p = decode_lax_char(base, p, end, out, w)
				continue
			}
		}
		if c != '\\' {
			out[w] = c
			w += 1
			p += 1
			continue
		}
		when json5 {
			w, p = decode5_escape(base, p, end, out, w)
		} else {
			w, p = decode_escape(base, p, end, out, w)
		}
	}
	return w
}

// Copies the character whose lead `base[p]` is past ASCII to `out[w:]`, or writes U+FFFD for the maximal subpart of an
// ill-formed sequence, and returns the ends in `out` and in `base`. `out` has room for three bytes per byte of `base`
// read.
@(private = "file", cold)
decode_lax_char :: #force_no_inline proc "contextless" (base: [^]u8, p, end: u64, out: [^]u8, w: int) -> (int, u64) #no_bounds_check {
	n, q := spell.utf8_lax(base[p:], base[end:], out[w:])
	return w + n, u64(intrinsics.ptr_sub(q, base))
}

// Decodes the escape at `base[p]` into `out[w:]` and returns the ends in `out` and in `base`. A backslash that ends
// the text spells itself.
@(private = "file")
decode_escape :: #force_inline proc "contextless" (base: [^]u8, p, end: u64, out: [^]u8, w: int) -> (int, u64) #no_bounds_check {
	if p + 1 >= end {
		out[w] = '\\'
		return w + 1, p + 1
	}
	if eb := spell.ESCAPED[base[p + 1]]; eb != 0 {
		out[w] = eb
		return w + 1, p + 2
	}
	return decode_unicode_into(base, p, end, out, w)
}

// Decodes a 16..63-byte JSON string into `buf`, scanning 16 bytes at a time for `\`.
// Requires `len(buf) >= int(t.n)` and `t.lo + u64(t.n) <= u64(len(src))`.
// Every JSON escape writes no more bytes than it reads, so `w <= int(p - t.lo)` and whenever
// `p + 16 <= end` at least 16 bytes remain at `out[w:]`.
@(private = "file")
decode_vec16 :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (string, bool) #no_bounds_check {
	base := raw_data(src)
	out := raw_data(buf)
	end := t.lo + u64(t.n)
	p := t.lo
	w := 0
	slash := V('\\')
	for p + 16 <= end {
		v := kernel.load16(base[p:])
		kernel.store16(out[w:], v)
		k := kernel.first_lane16(simd.lanes_eq(v, slash))
		if k == 16 {
			p += 16
			w += 16
			continue
		}
		w, p = decode_escape(base, p + k, end, out, w + int(k))
		// Drain consecutive escapes and short 0..3 byte literal runs inline to avoid overlapping 16-byte
		// load/store-forwarding stalls on dense escape runs.
		drain: for p < end {
			lim := min(p + 4, end)
			for j := p; j < lim; j += 1 {
				if base[j] == '\\' {
					for p < j {
						out[w] = base[p]
						w += 1
						p += 1
					}
					w, p = decode_escape(base, p, end, out, w)
					continue drain
				}
			}
			break
		}
	}
	if p < end {
		w = decode_bytes(buf, w, src, p, end, false, false)
	}
	return string(buf[:w]), true
}

// Decodes the text of a long string node into `buf` 64 bytes at a time. A block with no escape is stored whole. A
// block with escapes copies the run before each escape and decodes the escape, loading the block once.
@(private = "file")
decode_blocks :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (string, bool) #no_bounds_check {
	base := raw_data(src)
	out := raw_data(buf)
	limit := u64(len(src))
	end := t.lo + u64(t.n)
	p := t.lo
	w := 0
	for p < end {
		if p + 64 > limit {
			w = decode_bytes(buf, w, src, p, end, false, false)
			break
		}
		b := kernel.load(base[p:])
		m := kernel.pack(kernel.eq(b, '\\'))
		rem := end - p
		if m == 0 {
			if rem < 64 {
				kernel.copy_short(out[w:], base[p:], int(rem))
				w += int(rem)
				break
			}
			#unroll for k in 0 ..< 4 {
				kernel.store16(out[w + k * 16:], b[k])
			}
			p += 64
			w += 64
			continue
		}
		cur := u64(0)
		crossed := false
		for m != 0 {
			k := u64(intrinsics.count_trailing_zeros(m))
			if k >= rem {
				break
			}
			if k > cur {
				kernel.copy_short(out[w:], base[p + cur:], int(k - cur))
				w += int(k - cur)
			}
			next: u64
			w, next = decode_escape(base, p + k, end, out, w)
			cur = next - p
			if cur >= 64 {
				// The escape runs past this block, so the next block starts after it.
				crossed = true
				break
			}
			m &= max(u64) << cur
		}
		if crossed {
			p += cur
			continue
		}
		take := min(u64(64), rem)
		if cur < take {
			kernel.copy_short(out[w:], base[p + cur:], int(take - cur))
			w += int(take - cur)
		}
		p += take
	}
	return string(buf[:w]), true
}

// Decodes the `\u` escape at `base[p]` into `out[w:]` and returns the ends in `out` and in `base`. The escape's hex
// digits must be valid, as a walk checks them.
@(private)
decode_unicode_into :: #force_inline proc "contextless" (base: [^]u8, p, end: u64, out: [^]u8, w: int) -> (int, u64) #no_bounds_check {
	if p + 6 > end || base[p + 1] != 'u' {
		out[w] = '\\'
		return w + 1, p + 1
	}
	unit := spell.hex4_value(base[p + 2:])
	if unit < 0x80 {
		out[w] = u8(unit)
		return w + 1, p + 6
	}
	if unit < 0x800 {
		out[w] = 0xC0 | u8(unit >> 6)
		out[w + 1] = 0x80 | u8(unit & 0x3F)
		return w + 2, p + 6
	}
	if unit - 0xD800 >= 0x800 {
		out[w] = 0xE0 | u8(unit >> 12)
		out[w + 1] = 0x80 | u8(unit >> 6 & 0x3F)
		out[w + 2] = 0x80 | u8(unit & 0x3F)
		return w + 3, p + 6
	}
	if unit < 0xDC00 && p + 12 <= end && base[p + 6] == '\\' && base[p + 7] == 'u' {
		low := spell.hex4_value(base[p + 8:])
		if spell.low_surrogate(low) {
			cp := u32(spell.surrogate_pair(unit, low))
			u := (0xF0 | (cp >> 18)) |
				(0x80 | (cp >> 12 & 0x3F)) << 8 |
				(0x80 | (cp >> 6 & 0x3F)) << 16 |
				(0x80 | (cp & 0x3F)) << 24
			intrinsics.unaligned_store((^u32le)(out[w:]), u32le(u))
			return w + 4, p + 12
		}
	}
	return decode_lone_surrogate(out, w, p)
}

// `decode_unicode_into` for a lone surrogate half, written as U+FFFD.
@(private = "file", cold)
decode_lone_surrogate :: #force_no_inline proc "contextless" (out: [^]u8, w: int, p: u64) -> (int, u64) #no_bounds_check {
	// A walk passes a lone surrogate half only under `.Lone_Surrogate`, which marks the string `SPELLING_LAX`.
	out[w], out[w + 1], out[w + 2] = spell.REPLACEMENT[0], spell.REPLACEMENT[1], spell.REPLACEMENT[2]
	return w + 3, p + 6
}

// Length of the unescaped plain prefix starting at `k.p` (requires `k.at == k.n`).
@(private = "file")
plain_run_len :: #force_inline proc "contextless" (k: ^Key_Reader) -> u64 #no_bounds_check {
	rem := k.end - k.p
	if rem == 0 || !k.decode {
		return rem
	}
	if !k.lax {
		idx := kernel.index_byte(k.base[k.p:k.end], '\\')
		return rem if idx < 0 else u64(idx)
	}
	for q := k.p; q < k.end; q += 1 {
		c := k.base[q]
		if c == '\\' || c >= 0x80 {
			return q - k.p
		}
	}
	return rem
}

// Whether string `t` of `src` and string `o` of `other` read as the same text, comparing plain runs
// directly and decoding escapes as needed.
@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool #no_bounds_check {
	return tape.stream_same_text(src, t, other, o, key_reader, key_piece)
}

// `tape.text_hash` of the text that string `t` of `src` reads as, decoding escapes as needed.
// Walk tokens stay inside `src`: `t.lo + u64(t.n) <= len(src)`.
@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 #no_bounds_check {
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return tape.text_hash(src[t.lo:][:t.n], seed)
	}
	return key_hash_decoded(src, t, seed)
}

// `key_hash` of a key that decodes an escape, out of line so a plain key's hash takes no frame.
@(private = "file", cold)
key_hash_decoded :: #force_no_inline proc "contextless" (src: []u8, t: tape.Token, seed: u64) -> u32 #no_bounds_check {
	buf: [256]u8 = ---
	if (t.spelling & tape.SPELLING_LAX == 0 && t.n <= len(buf)) || t.n <= len(buf) / 3 {
		if s, ok := text_decoded(src, t, buf[:], nil); ok {
			return tape.text_hash(transmute([]u8)s, seed)
		}
	}
	return tape.stream_key_hash(src, t, key_reader, key_piece, seed)
}

// The read position in the bytes a key token reads as, for `key_piece`.
@(private = "file")
Key_Reader :: struct {
	base:   [^]u8,
	p, end: u64,
	json5:  bool,
	decode: bool,
	lax:    bool,
	one:    [4]u8, // the bytes of the escape or character last decoded, at most four
}

@(private = "file")
key_reader :: #force_inline proc "contextless" (src: []u8, t: tape.Token) -> Key_Reader {
	return {base = raw_data(src), p = t.lo, end = t.lo + u64(t.n), json5 = t.spelling & SPELLING_JSON5 != 0, decode = t.spelling & tape.SPELLING_DECODE != 0, lax = t.spelling & tape.SPELLING_LAX != 0}
}

// Next plain run or decoded escape/char piece of key `k`, false past its end.
@(private = "file")
key_piece :: proc "contextless" (k: ^Key_Reader) -> ([]u8, bool) #no_bounds_check {
	for k.p < k.end {
		if run := plain_run_len(k); run > 0 {
			s := k.base[k.p:][:run]
			k.p += run
			return s, true
		}
		c := k.base[k.p]
		n: int
		if c != '\\' {
			n, k.p = decode_lax_char(k.base, k.p, k.end, raw_data(k.one[:]), 0)
		} else if k.json5 {
			n, k.p = decode5_escape(k.base, k.p, k.end, raw_data(k.one[:]), 0)
		} else {
			n, k.p = decode_escape(k.base, k.p, k.end, raw_data(k.one[:]), 0)
		}
		if n > 0 {
			return k.one[:n], true
		}
	}
	return nil, false
}
