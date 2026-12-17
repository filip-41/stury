package cbor

import "stury:lib/base/spell"
import "stury:lib/core/tape"

// The text of a number node, its exact value in decimal: a bignum's digits converted in limbs of nine, a float's
// shortest text, and a decimal fraction or a bigfloat as digits and an exponent.

// The limbs that hold the largest magnitude a number spells: a bignum of `BIGNUM_BYTES_MAX` bytes times five to the
// `EXPONENT_MAX`, under 23,300 digits.
@(private = "file")
LIMBS_MAX :: 2600

// The decimal digits of the integer or tag whose head `span` starts with, in `buf`, which holds 21 bytes: a sign and
// the 20 digits of the largest magnitude.
@(private)
integer_text :: proc "contextless" (span: []u8, buf: []u8) -> string {
	major, arg, _ := head_of(span)
	at := 0
	if major == 1 {
		buf[0] = '-'
		at = 1
	}
	if major == 1 && arg == max(u64) {
		// The one value past `u64`.
		n := copy(buf[at:], MAGNITUDE_2_64)
		return string(buf[:at + n])
	}
	// `spell.put_u64` writes up to 24 bytes; stage through a stack buffer since callers pass 21-byte buffers.
	tmp: [24]u8 = ---
	n := spell.put_u64(&tmp[0], arg + u64(at))
	copy(buf[at:], tmp[:n])
	return string(buf[:at + n])
}

// The magnitude of the integer item whose argument is the largest `u64`, as -2^64.
@(private = "file")
MAGNITUDE_2_64 :: "18446744073709551616"

// The magnitude of the integer item at the start of `item`, or of the bignum tag 2 or 3 it starts with, into `d`, and
// whether the value is negative. False when `d` is too short or a bignum's payload passes `BIGNUM_BYTES_MAX`.
@(private = "file")
mantissa_digits :: proc "contextless" (item: []u8, d: ^spell.Dec_Limbs) -> (negative, ok: bool) {
	if item[0] >> 5 != 6 {
		m, marg, _ := head_of(item)
		d.n = 0
		spell.dec_limbs_mul_add(d, 1, marg) or_return
		negative = m == 1
	} else {
		_, tag, hl := head_of(item)
		payload_digits(item[hl:], d) or_return
		negative = tag == 3
	}
	if negative && !spell.dec_limbs_mul_add(d, 1, 1) {
		return
	}
	return negative, true
}

// The magnitude of the payload of the byte string item that starts `span`, read as a big-endian number, into `d`, four
// bytes to each pass over the limbs. False when `d` is too short or the payload passes `BIGNUM_BYTES_MAX`.
@(private = "file")
payload_digits :: proc "contextless" (span: []u8, d: ^spell.Dec_Limbs) -> bool {
	r := string_run(span)
	read := 0
	word: u64
	held: u64
	d.n = 0
	for chunk in text_next(&r) {
		read += len(chunk)
		if read > BIGNUM_BYTES_MAX {
			return false
		}
		for b in chunk {
			word = word << 8 | u64(b)
			held += 1
			if held == 4 {
				spell.dec_limbs_mul_add(d, 1 << 32, word) or_return
				word, held = 0, 0
			}
		}
	}
	if held > 0 {
		spell.dec_limbs_mul_add(d, 1 << (8 * held), word) or_return
	}
	return true
}

// Byte count of the byte-string payload at `span` (or `BIGNUM_BYTES_MAX + 1` if exceeded) and whether all bytes are zero.
@(private = "file")
payload_info :: proc "contextless" (span: []u8) -> (bytes: int, zero: bool) {
	r := string_run(span)
	zero = true
	for chunk in text_next(&r) {
		bytes += len(chunk)
		if bytes > BIGNUM_BYTES_MAX {
			return BIGNUM_BYTES_MAX + 1, false
		}
		if zero {
			for b in chunk {
				if b != 0 {
					zero = false
					break
				}
			}
		}
	}
	return bytes, zero
}

// The decimal text of number node `t` of `src`, its exact value, into `buf`: an integer's or a bignum's digits with
// their sign, a float's shortest text that reads back as it, and a decimal fraction or a bigfloat as `fraction_text`
// spells it. False when `buf` is too short or the number is past what `number_room` spells.
@(private)
number_text :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (s: string, ok: bool) {
	span := src[t.lo:t.lo + u64(t.n)]
	switch t.spelling & tape.NUMBER_KIND {
	case NUMBER_FLOAT:
		if len(buf) < 40 {
			return "", false
		}
		return spell.float64_text(transmute(f64)float_bits(span), buf)
	case NUMBER_BIG, NUMBER_BIG_NEGATIVE:
		limbs: [LIMBS_MAX]u32 = ---
		d := spell.Dec_Limbs{limbs = limbs[:]}
		payload_digits(span, &d) or_return
		negative := t.spelling & tape.NUMBER_KIND == NUMBER_BIG_NEGATIVE
		if negative {
			spell.dec_limbs_mul_add(&d, 1, 1) or_return
		}
		return spell.dec_limbs_text(&d, buf, negative)
	case NUMBER_DECIMAL:
		limbs: [LIMBS_MAX]u32 = ---
		return fraction_text(span, buf, limbs[:], false)
	case NUMBER_BIGFLOAT:
		limbs: [LIMBS_MAX]u32 = ---
		return fraction_text(span, buf, limbs[:], true)
	}
	if len(buf) < 21 {
		return "", false
	}
	return integer_text(span, buf), true
}

// The bytes that always hold `number_text` of number node `t` of `src`, and 0 for a number whose text is past what
// `number_text` spells: a bignum, or a decimal fraction's or bigfloat's mantissa, of more than `BIGNUM_BYTES_MAX`
// payload bytes, or a non-zero bigfloat's exponent past `EXPONENT_MAX`.
@(private)
number_room :: proc "contextless" (src: []u8, t: tape.Node) -> int {
	span := src[t.lo:t.lo + u64(t.n)]
	switch t.spelling & tape.NUMBER_KIND {
	case NUMBER_FLOAT:
		// The longest text of a binary64 in jq's layout is 35 bytes (`-12345678901234567000000000000000.0`).
		return 40
	case NUMBER_BIG, NUMBER_BIG_NEGATIVE:
		bytes, _ := payload_info(span)
		if bytes > BIGNUM_BYTES_MAX {
			return 0
		}
		// A magnitude of `k` bytes has fewer than `k * 2.41 + 1` decimal digits, and a sign.
		return bytes * 5 / 2 + 3
	case NUMBER_DECIMAL, NUMBER_BIGFLOAT:
		_, mantissa, major, earg := fraction_parts(span)
		bytes := 8
		mzero := false
		if mantissa[0] >> 5 == 6 {
			_, tag, hl := head_of(mantissa)
			pz: bool
			bytes, pz = payload_info(mantissa[hl:])
			if bytes > BIGNUM_BYTES_MAX {
				return 0
			}
			// Tag 3 represents -1 - n <= -1, never zero.
			mzero = tag == 2 && pz
		} else {
			mm, marg, _ := head_of(mantissa)
			mzero = mm == 0 && marg == 0
		}
		// The digits of the mantissa and its sign, the `e`, the exponent's sign and its 20 digits at the most.
		room := bytes * 5 / 2 + 3 + 22
		if t.spelling & tape.NUMBER_KIND == NUMBER_DECIMAL {
			return room
		}
		if earg > EXPONENT_MAX {
			return 2 if mzero else 0
		}
		e := int(earg)
		// Times two to the `e` adds fewer than `e * 0.31` digits, times five to the `e` fewer than `e * 0.7`.
		return room + (e * 7 / 10 + 1 if major == 1 else e * 31 / 100 + 1)
	}
	// A sign and the 20 digits of the largest magnitude.
	return 21
}

// The text `<digits>e<exponent>` of the decimal fraction whose array is `span`, or with `binary` of the bigfloat, whose
// value `m * 2^e` is spelled `m * 5^-e` times ten to the `e` for a negative `e` and as the integer `m * 2^e` for
// another, into `buf`, with `limbs` for its magnitude. False when `buf` or `limbs` is too short, the mantissa is a
// bignum past `BIGNUM_BYTES_MAX` bytes, or a bigfloat's exponent passes `EXPONENT_MAX`.
@(private)
fraction_text :: proc "contextless" (span: []u8, buf: []u8, limbs: []u32, binary: bool) -> (s: string, ok: bool) {
	exp_span, mantissa, major, earg := fraction_parts(span)
	d := spell.Dec_Limbs{limbs = limbs}
	negative := mantissa_digits(mantissa, &d) or_return
	if binary {
		if d.n == 0 {
			return spell.dec_limbs_text(&d, buf, false)
		}
		if earg > EXPONENT_MAX {
			return
		}
		neg_exp := major == 1
		// The largest powers of two and five below 2^32.
		mul, step := u64(1 << 31), i64(31)
		if neg_exp {
			mul, step = 1220703125, 13
		}
		k := i64(earg) + (1 if neg_exp else 0)
		for ; k >= step; k -= step {
			spell.dec_limbs_mul_add(&d, mul, 0) or_return
		}
		last := u64(1)
		for _ in 0 ..< k {
			last *= 5 if neg_exp else 2
		}
		spell.dec_limbs_mul_add(&d, last, 0) or_return
		if !neg_exp {
			return spell.dec_limbs_text(&d, buf, negative)
		}
	}
	text := spell.dec_limbs_text(&d, buf, negative) or_return
	used := len(text)
	exp_buf: [21]u8
	exp_str := integer_text(exp_span, exp_buf[:])
	w := 1 + len(exp_str)
	if used + w > len(buf) {
		return "", false
	}
	buf[used] = 'e'
	copy(buf[used + 1:], exp_str)
	return string(buf[:used + w]), true
}
