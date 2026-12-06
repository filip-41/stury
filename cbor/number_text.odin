package cbor

import "stury:lib/base/spell"
import "stury:lib/core/tape"

// The text of a number node, its exact value in decimal: a bignum's digits converted in limbs of nine, a float's
// shortest text, and a decimal fraction or a bigfloat as digits and an exponent.

// The magnitude of a number being spelled, as limbs of nine decimal digits, least significant first, in a scratch that
// holds `len(limbs)` of them.
@(private = "file")
Digits :: struct {
	limbs: []u32,
	n:     int,
}

@(private = "file")
LIMB :: 1_000_000_000

// The limbs that hold the largest magnitude a number spells: a bignum of `BIGNUM_BYTES_MAX` bytes times five to the
// `EXPONENT_MAX`, under 23,300 digits.
@(private = "file")
LIMBS_MAX :: 2600

// Sets `d` to `d * mul + add`, for `mul` of at most 32 bits and `add` below 2^63. Returns false when the limbs fill
// `d.limbs`.
@(private = "file")
mul_add :: proc "contextless" (d: ^Digits, mul: u64, add: u64) -> bool #no_bounds_check {
	carry := add
	for k in 0 ..< d.n {
		v := u64(d.limbs[k]) * mul + carry
		d.limbs[k], carry = u32(v % LIMB), v / LIMB
	}
	for carry > 0 {
		if d.n == len(d.limbs) {
			return false
		}
		d.limbs[d.n] = u32(carry % LIMB)
		d.n += 1
		carry /= LIMB
	}
	return true
}

// Sets `d` to `v`.
@(private = "file")
digits_set :: proc "contextless" (d: ^Digits, v: u64) -> bool {
	d.n = 0
	return mul_add(d, 1, v)
}

// The decimal digits of `d`, most significant first, after the byte of `buf` that holds the sign, which `negative`
// writes. False when `buf` is too short.
@(private = "file")
digits_text :: proc "contextless" (d: ^Digits, buf: []u8, negative: bool) -> (s: string, ok: bool) #no_bounds_check {
	if d.n == 0 {
		if len(buf) < 2 {
			return
		}
		buf[1] = '0'
		return string(buf[1:2]), true
	}
	top := d.limbs[d.n - 1]
	width := 1
	for v := top; v >= 10; v /= 10 {
		width += 1
	}
	if len(buf) < 1 + width + 9 * (d.n - 1) {
		return
	}
	at := 1
	for k := width - 1; k >= 0; k -= 1 {
		buf[at + k] = '0' + u8(top % 10)
		top /= 10
	}
	at += width
	for l := d.n - 2; l >= 0; l -= 1 {
		v := d.limbs[l]
		for k := 8; k >= 0; k -= 1 {
			buf[at + k] = '0' + u8(v % 10)
			v /= 10
		}
		at += 9
	}
	if negative {
		buf[0] = '-'
		return string(buf[:at]), true
	}
	return string(buf[1:at]), true
}

// The decimal digits of the integer or tag whose head `span` starts with, in `buf`, which holds 21 bytes: a sign and
// the 20 digits of the largest magnitude.
@(private)
integer_text :: proc "contextless" (span: []u8, buf: []u8) -> string {
	major, arg, _ := head_of(span)
	at := len(buf)
	if major == 1 && arg == max(u64) {
		// The one value past `u64`.
		at -= len(MAGNITUDE_2_64)
		copy(buf[at:], MAGNITUDE_2_64)
	} else {
		v := arg + u64(major)
		for {
			at -= 1
			buf[at] = '0' + u8(v % 10)
			v /= 10
			if v == 0 {
				break
			}
		}
	}
	if major == 1 {
		at -= 1
		buf[at] = '-'
	}
	return string(buf[at:])
}

// The magnitude of the integer item whose argument is the largest `u64`, as -2^64.
@(private = "file")
MAGNITUDE_2_64 :: "18446744073709551616"

// The magnitude of the integer item at the start of `item`, or of the bignum tag 2 or 3 it starts with, into `d`, and
// whether the value is negative. False when `d` is too short or a bignum's payload passes `BIGNUM_BYTES_MAX`.
@(private = "file")
mantissa_digits :: proc "contextless" (item: []u8, d: ^Digits) -> (negative, ok: bool) {
	if item[0] >> 5 != 6 {
		m, marg, _ := head_of(item)
		digits_set(d, marg) or_return
		negative = m == 1
	} else {
		_, tag, hl := head_of(item)
		payload_digits(item[hl:], d) or_return
		negative = tag == 3
	}
	if negative && !mul_add(d, 1, 1) {
		return
	}
	return negative, true
}

// The magnitude of the payload of the byte string item that starts `span`, read as a big-endian number, into `d`, four
// bytes to each pass over the limbs. False when `d` is too short or the payload passes `BIGNUM_BYTES_MAX`.
@(private = "file")
payload_digits :: proc "contextless" (span: []u8, d: ^Digits) -> bool {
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
				mul_add(d, 1 << 32, word) or_return
				word, held = 0, 0
			}
		}
	}
	if held > 0 {
		mul_add(d, 1 << (8 * held), word) or_return
	}
	return true
}

// The bytes of the payload of the byte string item that starts `span`, or `BIGNUM_BYTES_MAX + 1` for any more.
@(private = "file")
payload_size :: proc "contextless" (span: []u8) -> int {
	r := string_run(span)
	read := 0
	for chunk in text_next(&r) {
		read += len(chunk)
		if read > BIGNUM_BYTES_MAX {
			return BIGNUM_BYTES_MAX + 1
		}
	}
	return read
}

// The decimal text of number node `t` of `src`, its exact value, into `buf`: an integer's or a bignum's digits with
// their sign, a float's shortest text that reads back as it, and a decimal fraction or a bigfloat as `fraction_text`
// spells it. False when `buf` is shorter than `number_room` gives, which it is for a number past what `number_room`
// spells.
@(private)
number_text :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (s: string, ok: bool) {
	span := src[t.lo:t.lo + u64(t.n)]
	room := number_room(src, t)
	if room == 0 || len(buf) < room {
		return "", false
	}
	switch t.spelling & tape.NUMBER_KIND {
	case NUMBER_FLOAT:
		return float_text(span, buf)
	case NUMBER_BIG, NUMBER_BIG_NEGATIVE:
		limbs: [LIMBS_MAX]u32 = ---
		d := Digits {
			limbs = limbs[:],
		}
		payload_digits(span, &d) or_return
		negative := t.spelling & tape.NUMBER_KIND == NUMBER_BIG_NEGATIVE
		if negative {
			mul_add(&d, 1, 1) or_return
		}
		return digits_text(&d, buf, negative)
	case NUMBER_DECIMAL:
		limbs: [LIMBS_MAX]u32 = ---
		return fraction_text(span, buf, limbs[:], false)
	case NUMBER_BIGFLOAT:
		limbs: [LIMBS_MAX]u32 = ---
		return fraction_text(span, buf, limbs[:], true)
	}
	return integer_text(span, buf), true
}

// Whether the integer or bignum mantissa at `item` is identically zero (bounded by `BIGNUM_BYTES_MAX`).
@(private = "file")
mantissa_is_zero :: proc "contextless" (item: []u8) -> bool {
	if item[0] >> 5 != 6 {
		m, marg, _ := head_of(item)
		return m == 0 && marg == 0
	}
	_, tag, hl := head_of(item)
	if tag != 2 {
		// Tag 3 represents -1 - n <= -1, never zero.
		return false
	}
	r := string_run(item[hl:])
	read := 0
	for chunk in text_next(&r) {
		read += len(chunk)
		if read > BIGNUM_BYTES_MAX {
			return false
		}
		for b in chunk {
			if b != 0 {
				return false
			}
		}
	}
	return true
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
		bytes := payload_size(span)
		if bytes > BIGNUM_BYTES_MAX {
			return 0
		}
		// A magnitude of `k` bytes has fewer than `k * 2.41 + 1` decimal digits, and a sign.
		return bytes * 5 / 2 + 3
	case NUMBER_DECIMAL, NUMBER_BIGFLOAT:
		pos := array_body(span)
		major, earg, ehl := head_of(span[pos:])
		mantissa := span[pos + ehl:]
		bytes := 0
		if mantissa[0] >> 5 == 6 {
			_, _, hl := head_of(mantissa)
			bytes = payload_size(mantissa[hl:])
			if bytes > BIGNUM_BYTES_MAX {
				return 0
			}
		} else {
			bytes = 8
		}
		// The digits of the mantissa and its sign, the `e`, the exponent's sign and its 20 digits at the most.
		room := bytes * 5 / 2 + 3 + 22
		if t.spelling & tape.NUMBER_KIND == NUMBER_DECIMAL {
			return room
		}
		if earg > EXPONENT_MAX {
			return 2 if mantissa_is_zero(mantissa) else 0
		}
		e := int(earg)
		// Times two to the `e` adds fewer than `e * 0.31` digits, times five to the `e` fewer than `e * 0.7`.
		return room + (e * 7 / 10 + 1 if major == 1 else e * 31 / 100 + 1)
	}
	// A sign and the 20 digits of the largest magnitude.
	return 21
}

// The shortest text of the float whose item is `span` that reads back as its value as binary64, whatever its width, in
// jq's layout: plain for a decimal point of 0.0001 to 10^15 past the digits and an exponent of two digits at least
// otherwise, with `.0` on a value that is a whole number. A NaN and an infinity have no text, which is empty.
@(private = "file", cold)
float_text :: proc "contextless" (span: []u8, buf: []u8) -> (string, bool) {
	return spell.float64_text(transmute(f64)float_bits(span), buf)
}

// The text `<digits>e<exponent>` of the decimal fraction whose array is `span`, or with `binary` of the bigfloat, whose
// value `m * 2^e` is spelled `m * 5^-e` times ten to the `e` for a negative `e` and as the integer `m * 2^e` for
// another, into `buf`, with `limbs` for its magnitude. False when `buf` or `limbs` is too short, the mantissa is a
// bignum past `BIGNUM_BYTES_MAX` bytes, or a bigfloat's exponent passes `EXPONENT_MAX`.
@(private)
fraction_text :: proc "contextless" (span: []u8, buf: []u8, limbs: []u32, binary: bool) -> (s: string, ok: bool) {
	pos := array_body(span)
	major, earg, ehl := head_of(span[pos:])
	d := Digits {
		limbs = limbs,
	}
	negative := mantissa_digits(span[pos + ehl:], &d) or_return
	if binary {
		if d.n == 0 {
			return digits_text(&d, buf, false)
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
			mul_add(&d, mul, 0) or_return
		}
		last := u64(1)
		for _ in 0 ..< k {
			last *= 5 if neg_exp else 2
		}
		mul_add(&d, last, 0) or_return
		if !neg_exp {
			return digits_text(&d, buf, negative)
		}
	}
	text := digits_text(&d, buf, negative) or_return
	from := int(uintptr(raw_data(text)) - uintptr(raw_data(buf)))
	used := from + len(text)
	exp_buf: [21]u8
	exp_str := integer_text(span[pos:], exp_buf[:])
	w := 1 + len(exp_str)
	if used + w > len(buf) {
		return "", false
	}
	buf[used] = 'e'
	copy(buf[used + 1:], exp_str)
	return string(buf[from:used + w]), true
}
