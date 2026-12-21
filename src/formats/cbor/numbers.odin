package cbor

import "base:intrinsics"
import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// The values of CBOR's number tokens: integers, floats widened to binary64, bignums, decimal fractions and bigfloats,
// and a tag's number, each read as `spell.Number` reads a decimal of its value: an integer when `i64` or `u64` holds
// it, else a binary64 when it holds the value exactly, else `Wide`, whose digits `node_text` gives. So a bignum or an
// integer past `u64`, a decimal fraction and a bigfloat read as a float only when it is one exactly.

// The most payload bytes of a bignum, or of the mantissa of a decimal fraction or a bigfloat, whose text a number node
// gives, and the largest exponent of a bigfloat whose text it gives. A number past either has no text, and `text_room`
// says so by giving 0. They bound the work a hostile item asks for, as the digits of a bignum take time quadratic in
// its size.
@(private)
BIGNUM_BYTES_MAX :: 8192
@(private)
EXPONENT_MAX :: 5000

@(private = "file")
wide_signed :: #force_inline proc "contextless" (neg: bool) -> spell.Number {
	return {u64(neg) << 63, .Wide}
}

@(private = "file")
fraction_negative :: proc "contextless" (span: []u8) -> bool {
	_, mantissa, _, _ := fraction_parts(span)
	if mantissa[0] >> 5 == 6 {
		_, tag, _ := head_of(mantissa)
		return tag == 3
	}
	return mantissa[0] >> 5 == 1
}

// The value of number node `t` of `src`. A tag fact's is its tag number.
@(private)
number_value :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	span := src[t.lo:t.lo + u64(t.n)]
	if t.role == .Tag_Number {
		_, arg, _ := head_of(span)
		return {arg, .Int if arg <= u64(max(i64)) else .Uint}
	}
	switch t.spelling & tape.NUMBER_KIND {
	case NUMBER_FLOAT:
		return {float_bits(span), .Float}
	case NUMBER_BIG, NUMBER_BIG_NEGATIVE:
		return bignum(span, t.spelling & tape.NUMBER_KIND == NUMBER_BIG_NEGATIVE)
	case NUMBER_DECIMAL:
		if !decimal_exact(span) {
			return wide_signed(fraction_negative(span))
		}
		// A decimal fraction whose text is longer than this reads as `Wide`.
		stack: [192]u8
		limbs: [24]u32 = ---
		text, ok := fraction_text(span, stack[:], limbs[:], false)
		if !ok {
			return wide_signed(fraction_negative(span))
		}
		n, valid := spell.number_strict(transmute([]u8)text, 0, u64(len(text)))
		return n if valid else wide_signed(fraction_negative(span))
	case NUMBER_BIGFLOAT:
		return bigfloat(span)
	}
	return integer(span)
}

// `number_value` for a typed/model read's hook: decodes integers (positive and negative) and floats (`f16`/`f32`/`f64`)
// directly from their known span length `t.n` (`1/2/3/5/9`) and delegates tags and folded numbers to `number_value`.
@(private)
number_in_place :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	if intrinsics.expect(t.role != .Tag_Number, true) {
		span := src[t.lo:t.lo + u64(t.n)]
		nk := t.spelling & tape.NUMBER_KIND
		if nk == NUMBER_INT {
			return integer(span)
		}
		if nk == NUMBER_FLOAT {
			return {float_bits(span), .Float}
		}
	}
	return number_value(src, t)
}

// The head of the item at the start of `span`.
@(private)
head_of :: #force_inline proc "contextless" (span: []u8) -> (major: u8, arg: u64, hl: u64) {
	major = span[0] >> 5
	arg, hl, _ = read_head(span, 0, span[0] & 31)
	return
}

@(private = "file", cold)
negative_wide :: #force_no_inline proc "contextless" (arg: u64) -> spell.Number {
	// `arg + 1` overflows for the largest argument, whose value is -2^64.
	if arg == max(u64) {
		return {transmute(u64)f64(-18446744073709551616.0), .Float}
	}
	return {transmute(u64)(-f64(arg + 1)), .Float} if holds_exactly(u128(arg) + 1) else wide_signed(true)
}

@(private = "file")
integer :: #force_inline proc "contextless" (span: []u8) -> spell.Number #no_bounds_check {
	major, arg := cbor_int_head(raw_data(span), u32(len(span)))
	if major != 0 {
		if intrinsics.expect(arg <= u64(max(i64)), true) {
			return {u64(-1 - i64(arg)), .Int}
		}
		return negative_wide(arg)
	}
	return {arg, .Int if arg <= u64(max(i64)) else .Uint}
}

// Whether binary64 holds the integer `m` exactly: its bits from the highest set to the lowest set fit its 53.
@(private = "file")
holds_exactly :: #force_inline proc "contextless" (m: u128) -> bool {
	return m == 0 || 128 - intrinsics.count_leading_zeros(m) - intrinsics.count_trailing_zeros(m) <= 53
}

@(private)
float_bits :: #force_inline proc "contextless" (span: []u8) -> u64 #no_bounds_check {
	sp := raw_data(span)
	switch len(span) {
	case 3:
		return transmute(u64)f64(transmute(f16)u16(intrinsics.unaligned_load((^u16be)(sp[1:]))))
	case 5:
		return transmute(u64)f64(transmute(f32)u32(intrinsics.unaligned_load((^u32be)(sp[1:]))))
	case:
		return u64(intrinsics.unaligned_load((^u64be)(sp[1:])))
	}
}

// The value of the bignum whose byte string `span` is, `-1 - n` for a negative one of payload `n`.
@(private = "file")
bignum :: proc "contextless" (span: []u8, negative: bool) -> spell.Number {
	// A magnitude of more significant bytes than this is past binary64's range.
	MOST :: 129
	// `digits[1:n]` is the magnitude, with a byte before it for the carry of the one a negative bignum adds.
	digits: [MOST + 2]u8
	n := 1
	r := string_run(span)
	for chunk in text_next(&r) {
		for b in chunk {
			if n == 1 && b == 0 {
				continue
			}
			if n > MOST {
				return wide_signed(negative)
			}
			digits[n] = b
			n += 1
		}
	}
	from := 1
	if negative {
		k := n - 1
		for ; k >= 1 && digits[k] == 0xff; k -= 1 {
			digits[k] = 0
		}
		digits[k] += 1
		from = min(k, 1)
	}
	mag := digits[from:n]
	if len(mag) <= 8 {
		m: u64
		for b in mag {
			m = m << 8 | u64(b)
		}
		if !negative {
			return {m, .Int if m <= u64(max(i64)) else .Uint}
		}
		if m - 1 <= u64(max(i64)) {
			return {u64(-i64(m - 1) - 1), .Int}
		}
	}
	// The top 64 bits, with their lowest set for any bit past them, round to binary64 as the whole magnitude does.
	top: u64
	for b in mag[:min(8, len(mag))] {
		top = top << 8 | u64(b)
	}
	sticky := false
	for b in mag[min(8, len(mag)):] {
		sticky ||= b != 0
	}
	if sticky || !holds_exactly(u128(top)) {
		return wide_signed(negative)
	}
	f := math.ldexp(f64(top), 8 * max(len(mag) - 8, 0))
	if math.is_inf(f) {
		return wide_signed(negative)
	}
	return {transmute(u64)(-f if negative else f), .Float}
}

// Splits a tag 4/5 fraction array into its exponent head `(emajor, earg)` and exponent/mantissa slices.
@(private)
fraction_parts :: #force_inline proc "contextless" (span: []u8) -> (exp_span, mantissa: []u8, emajor: u8, earg: u64) {
	pos := array_body(span)
	exp_span = span[pos:]
	ehl: u64
	emajor, earg, ehl = head_of(exp_span)
	mantissa = exp_span[ehl:]
	return
}

// The value of a bigfloat, when its mantissa is an integer binary64 holds and its exponent is in range.
@(private = "file")
bigfloat :: proc "contextless" (span: []u8) -> spell.Number {
	_, mantissa, emajor, earg := fraction_parts(span)
	mmajor, marg, _ := head_of(mantissa)
	if earg > EXPONENT_MAX || mmajor > 1 || marg >= 1 << 53 {
		return wide_signed(fraction_negative(span))
	}
	exp := int(earg) if emajor == 0 else -1 - int(earg)
	m := f64(marg) if mmajor == 0 else -1 - f64(marg)
	f := math.ldexp(m, exp)
	// A value past binary64's range, or that rounds to zero or into the subnormals, binary64 holds inexactly.
	if m != 0 && (math.is_inf(f) || abs(f) < 0h0010_0000_0000_0000) {
		return wide_signed(fraction_negative(span))
	}
	return {transmute(u64)f, .Float}
}

// Whether binary64 holds the decimal fraction whose array is `span` exactly: a mantissa and an exponent that a few
// digits spell, `m * 10^e` for an `e` in `-27..=22`, whose integer or whose quotient by `5^-e` has 53 bits.
// A longer one, and a bignum mantissa, read as `Wide` though binary64 may hold them.
@(private = "file")
decimal_exact :: proc "contextless" (span: []u8) -> bool {
	_, mantissa, emajor, earg := fraction_parts(span)
	if mantissa[0] >> 5 > 1 {
		return false
	}
	mmajor, marg, _ := head_of(mantissa)
	m := u128(marg) + u128(mmajor)
	if m == 0 {
		return true
	}
	m >>= intrinsics.count_trailing_zeros(m)
	if emajor == 0 {
		if earg > 22 || m >= u128(1) << 53 {
			return false
		}
		for _ in 0 ..< earg {
			m *= 5
		}
		return m < u128(1) << 53
	}
	// The exponent is -1 - earg (`5^28 > 2^64 >= m`, so `earg > 26` can never divide `m`).
	if earg > 26 {
		return false
	}
	for _ in 0 ..= earg {
		if m % 5 != 0 {
			return false
		}
		m /= 5
	}
	return m < u128(1) << 53
}

// The offset of the first item of the array `span` starts with.
@(private)
array_body :: #force_inline proc "contextless" (span: []u8) -> u64 {
	if span[0] & 31 == 31 {
		return 1
	}
	_, _, hl := head_of(span)
	return hl
}
