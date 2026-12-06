package json

import "base:intrinsics"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// JSON5 scalar decoding and respelling: hex/loose decimal/non-finite number values,
// RFC 8259 decimal respelling for cross-format writes, and JSON5 string escape decoding.

// Maximum hex digits fitting in `u64`, and maximum hex digits respelled to decimal (bounds quadratic limb conversion).
@(private = "file")
MAX_HEX_DIGITS_U64 :: 16
@(private = "file")
MAX_HEX_DIGITS :: 4096

// Start of significant hex digits in `b` (past optional sign, `0x`, and leading zeros, retaining one digit if all zero), or -1.
@(private = "file")
hex5_digits_start :: proc "contextless" (b: []u8) -> int #no_bounds_check {
	if len(b) == 0 {
		return -1
	}
	prefix := 3 if b[0] == '+' || b[0] == '-' else 2
	if len(b) <= prefix || b[prefix - 2] != '0' || b[prefix - 1] | 0x20 != 'x' {
		return -1
	}
	at := prefix
	for at + 1 < len(b) && b[at] == '0' {
		at += 1
	}
	return at
}

// Buffer bytes required by `number5_text` to respell JSON5 number `t` as RFC 8259 decimal, or 0 if unspellable.
@(private)
number5_room :: proc "contextless" (src: []u8, t: tape.Node) -> int #no_bounds_check {
	#partial switch Number_Spelling(t.spelling & tape.NUMBER_KIND) {
	case .Json:
		return int(t.n)
	case .Decimal:
		return int(t.n) + 2 if int(t.n) <= max(int) - 2 else 0
	case .Hex:
		b := src[t.lo:][:t.n]
		at := hex5_digits_start(b)
		if at < 0 {
			return 0
		}
		digits := len(b) - at
		if digits <= MAX_HEX_DIGITS_U64 {
			return 24
		}
		if digits <= MAX_HEX_DIGITS {
			return digits * 5 / 4 + 4
		}
	}
	return 0
}

// Respells JSON5 number `t` (`+1`, `.5`, `5.`, `0x1F`, wide hex) into `buf` as an RFC 8259 number; false if unspellable.
@(private, cold)
number5_text :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (string, bool) #no_bounds_check {
	b := src[t.lo:][:t.n]
	#partial switch Number_Spelling(t.spelling & tape.NUMBER_KIND) {
	case .Json:
		return string(b), true
	case .Decimal:
		if len(b) == 0 || len(b) > max(int) - 2 || len(buf) < len(b) + 2 {
			return "", false
		}
		return string(buf[:respell_decimal5(buf, b)]), true
	case .Hex:
		at := hex5_digits_start(b)
		if at < 0 {
			return "", false
		}
		digits := len(b) - at
		if digits <= MAX_HEX_DIGITS_U64 {
			if len(buf) < 24 {
				return "", false
			}
			return hex5_u64_text(buf, b, at), true
		}
		if digits <= MAX_HEX_DIGITS && len(buf) >= digits * 5 / 4 + 4 {
			return string(buf[:decimal_of_hex5(buf, b, at)]), true
		}
	}
	return "", false
}

// Writes JSON5 decimal `b` (`+1`, `.5`, `5.`, `+.5e3`) as RFC 8259 decimal at `dst`. Invariant: `len(dst) >= len(b) + 2`.
@(private = "file")
respell_decimal5 :: proc "contextless" (dst, b: []u8) -> int #no_bounds_check {
	n, i := 0, 0
	if b[0] == '+' || b[0] == '-' {
		if b[0] == '-' {
			dst[0] = '-'
			n = 1
		}
		i = 1
	}
	if i < len(b) && b[i] == '.' {
		dst[n] = '0'
		n += 1
	}
	for ; i < len(b); i += 1 {
		dst[n] = b[i]
		n += 1
		if b[i] == '.' && (i + 1 == len(b) || b[i + 1] - '0' >= 10) {
			dst[n] = '0'
			n += 1
		}
	}
	return n
}

// Formats hex integer `b[at:]` (<= 16 digits) into `dst`. Invariant: `len(dst) >= 24`, `at < len(b)`.
@(private = "file")
hex5_u64_text :: proc "contextless" (dst, b: []u8, at: int) -> string #no_bounds_check {
	v: u64
	for c in b[at:] {
		v = v << 4 | u64(spell.HEX_NIBBLE[c])
	}
	if b[0] == '-' && v != 0 {
		dst[0] = '-'
		return string(dst[:1 + spell.put_u64(&dst[1], v)])
	}
	return string(dst[:spell.put_u64(&dst[0], v)])
}

// Converts hex integer `b[at:]` (<= `MAX_HEX_DIGITS`) to decimal limbs in `dst`. Invariant: `len(dst) >= (len(b) - at) * 5 / 4 + 4`.
@(private = "file")
decimal_of_hex5 :: proc "contextless" (dst, b: []u8, at: int) -> int #no_bounds_check {
	LIMB :: 1_000_000_000
	limbs: [MAX_HEX_DIGITS / 7 + 2]u32 = ---
	held := 1
	limbs[0] = 0
	for i := at; i < len(b); i += 1 {
		carry := u64(spell.HEX_NIBBLE[b[i]])
		for k in 0 ..< held {
			v := u64(limbs[k]) * 16 + carry
			limbs[k], carry = u32(v % LIMB), v / LIMB
		}
		if carry != 0 {
			limbs[held] = u32(carry)
			held += 1
		}
	}
	n := 0
	if b[0] == '-' && (held > 1 || limbs[0] != 0) {
		dst[0] = '-'
		n = 1
	}
	for k := held - 1; k >= 0; k -= 1 {
		digits: [9]u8 = ---
		v := limbs[k]
		d := len(digits)
		for {
			d -= 1
			digits[d] = '0' + u8(v % 10)
			v /= 10
			if v == 0 && (k == held - 1 || d == 0) {
				break
			}
		}
		n += copy(dst[n:], digits[d:])
	}
	return n
}

// The value of a JSON5 number outside JSON's grammar: a loose decimal, hex, `Infinity` or `NaN`.
@(private, cold)
number5_value :: #force_no_inline proc "contextless" (src: []u8, lo, hi: u64, spelling: u16) -> spell.Number #no_bounds_check {
	k := Number_Spelling(spelling & tape.NUMBER_KIND)
	neg := src[lo] == '-'
	p := lo + u64(src[lo] == '-' || src[lo] == '+')
	#partial switch k {
	case .Infinity:
		return {0x7ff0_0000_0000_0000 | u64(neg) << 63, .Float}
	case .Nan:
		// A quiet NaN with the sign it is written with.
		return {0x7ff8_0000_0000_0000 | u64(neg) << 63, .Float}
	case .Hex:
		return number_hex(src[p + 2:hi], neg)
	}
	num, _ := spell.number_loose(src, lo, hi)
	return num
}

// The value of the hex digits `digits`, negated when `neg`: an integer while one holds it, else the correctly rounded
// binary64, `Wide` past its range.
// Caller guarantees every byte of `digits` is an ASCII hex digit (`0-9`, `a-f`, `A-F`), so `spell.HEX_NIBBLE[b] < 16`.
@(private = "file", require_results)
number_hex :: proc "contextless" (digits: []u8, neg: bool) -> spell.Number #no_bounds_check {
	i := 0
	for i < len(digits) && digits[i] == '0' {
		i += 1
	}
	mant: u64
	n := 0
	for ; i < len(digits) && n < 16; i += 1 {
		mant = mant << 4 | u64(spell.HEX_NIBBLE[digits[i]])
		n += 1
	}
	if i == len(digits) {
		if !neg {
			return {mant, .Int if mant <= u64(max(i64)) else .Uint}
		}
		if mant <= u64(1) << 63 {
			return {u64(0) - mant, .Int}
		}
	}
	// The digits past the first sixteen scale the value and only break a tie in its rounding. Past 240 of them the
	// value is at least `2^1024`.
	rest := len(digits) - i
	if rest > 240 {
		return {0, .Wide}
	}
	sticky := false
	for ; i < len(digits); i += 1 {
		sticky ||= digits[i] != '0'
	}
	lz := intrinsics.count_leading_zeros(mant)
	mant <<= lz
	top, low := mant >> 11, mant & 0x7FF
	if low > 0x400 || low == 0x400 && (sticky || top & 1 != 0) {
		top += 1
	}
	exp := 63 + 4 * rest - int(lz)
	if top == 1 << 53 {
		exp += 1
	}
	if exp > 1023 {
		return {0, .Wide}
	}
	return {u64(neg) << 63 | u64(exp + 1023) << 52 | (top & ((1 << 52) - 1)), .Float}
}

// Decodes the JSON5 text `src[p:end]` into `dst` from `dst[0]` and returns the end offset in `dst`.
@(private, cold)
decode5 :: #force_no_inline proc "contextless" (dst: []u8, src: []u8, p, end: u64) -> int {
	return decode_bytes(dst, 0, src, p, end, true, false)
}

// `decode_escape` for JSON5. It adds `\v`, `\0`, `\x` with two hex digits, a backslash before a line end (which
// spells nothing), and a backslash before any other character (which spells that character).
@(private)
decode5_escape :: proc "contextless" (base: [^]u8, p, end: u64, out: [^]u8, w: int) -> (int, u64) #no_bounds_check {
	if p + 1 >= end {
		out[w] = '\\'
		return w + 1, p + 1
	}
	e := base[p + 1]
	switch {
	case spell.ESCAPED[e] != 0:
		out[w] = spell.ESCAPED[e]
		return w + 1, p + 2
	case e == 'u':
		return decode_unicode_into(base, p, end, out, w)
	case e == 'x' && p + 4 <= end:
		unit := u32(spell.HEX_NIBBLE[base[p + 2]]) << 4 | u32(spell.HEX_NIBBLE[base[p + 3]])
		if unit < 0x80 {
			out[w] = u8(unit)
			return w + 1, p + 4
		}
		out[w], out[w + 1] = 0xC0 | u8(unit >> 6), 0x80 | u8(unit & 0x3F)
		return w + 2, p + 4
	case e == 'v':
		out[w] = 0x0B
		return w + 1, p + 2
	case e == '0':
		out[w] = 0
		return w + 1, p + 2
	case e == '\n':
		return w, p + 2
	case e == '\r':
		return w, p + 3 if p + 2 < end && base[p + 2] == '\n' else p + 2
	case e == 0xE2 && p + 3 < end && base[p + 2] == 0x80 && base[p + 3] | 1 == 0xA9:
		return w, p + 4
	}
	// The escaped character itself. A character past ASCII is read from its lead on, as a lax read judges it whole.
	if e >= 0x80 {
		return w, p + 1
	}
	out[w] = e
	return w + 1, p + 2
}
