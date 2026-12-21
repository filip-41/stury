package spell

import "base:intrinsics"
import "base:runtime"
import "core:strconv"
import "stury:lib/base/kernel"

// Parsed value of a decimal number span.
Number :: struct {
	bits: u64,
	kind: Number_Kind,
}

#assert(size_of(Number) == 16)

Number_Kind :: enum u8 {
	Int,   // fits `i64`; `-0` is 0
	Uint,  // fits `u64` only
	Float, // correctly rounded binary64, keeping the sign of `-0.0` and underflows
	Wide,  // past binary64 range, or > `MAX_NUMBER_DIGITS` digits with a finite order
}

// Cap on digits passed to the slow parser when order does not already settle overflow/underflow.
@(private = "file")
MAX_NUMBER_DIGITS :: 4096
@(private = "file")
FOLDED_DIGITS :: 19
@(private = "file")
OVERFLOW_ORDER :: 310
@(private = "file")
UNDERFLOW_ORDER :: -324
@(private = "file")
SCALE_CLAMP :: 1000
// Large enough that multi-gigabyte digit runs cannot pull a saturated negative exponent back in range.
@(private = "file")
EXP_SATURATED :: i64(1) << 50
@(private = "file")
F64_INF_BITS :: u64(0x7FF) << 52

// Exact powers of ten in binary64, for Clinger's fast path.
@(private, rodata)
POW10_F64 := [23]f64{
	1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10, 1e11,
	1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
}

@(private = "file")
Number_Lex :: struct {
	int_at, int_digits:   u64,
	frac_at, frac_digits: u64,
	exp:                  i64,
	mant:                 u64, // first `FOLDED_DIGITS` digits across integer and fraction
	neg, has_frac:        bool,
	has_exp, ok:          bool,
}

// Parses named non-finite float spellings (`NaN`, `±NaN`, `Inf`, `±Inf`, `Infinity`, `±Infinity`).
@(require_results)
number_nonfinite :: proc "contextless" (s: string) -> (n: Number, ok: bool) {
	switch s {
	case "NaN", "+NaN":                          return {bits = 0x7FF8_0000_0000_0000, kind = .Float}, true
	case "-NaN":                                 return {bits = 0xFFF8_0000_0000_0000, kind = .Float}, true
	case "Inf", "+Inf", "Infinity", "+Infinity": return {bits = 0x7FF0_0000_0000_0000, kind = .Float}, true
	case "-Inf", "-Infinity":                    return {bits = 0xFFF0_0000_0000_0000, kind = .Float}, true
	}
	return {}, false
}

// Parses `src[lo:hi]` under RFC 8259's number grammar.
@(require_results)
number_strict :: proc "contextless" (src: []u8, lo, hi: u64) -> (Number, bool) {
	if num, ok := number_short(src, lo, hi); ok {
		return num, true
	}
	n := lex_decimal(src, lo, hi, false)
	if !n.ok {
		return {}, false
	}
	return number_of_lex(src, lo, hi, n), true
}

// Parses `src[lo:hi]` under JSON5's decimal grammar (allows leading `+` and one-sided `.`,
// still rejects multi-digit leading zeros).
@(require_results)
number_loose :: proc "contextless" (src: []u8, lo, hi: u64) -> (Number, bool) {
	n := lex_decimal(src, lo, hi, true)
	if !n.ok {
		return {}, false
	}
	return number_of_lex(src, lo, hi, n), true
}

// Parses a walk-validated decimal integer of `1..=19` digits.
@(require_results)
number_int :: #force_inline proc "contextless" (src: []u8, lo, hi: u64, digits: int) -> (Number, bool) {
	if lo >= u64(len(src)) {
		return {}, false
	}
	base := raw_data(src)
	p, neg := skip_sign(base, lo)
	if uint(digits - 1) >= 19 || p + u64(digits) != hi || hi > u64(len(src)) {
		return {}, false
	}
	return integer_number(fold_digits_end(base, hi, u64(digits)), neg)
}

// Parses a walk-validated decimal with a point and no exponent, using the walk's digit counts.
@(require_results)
number_fraction :: #force_inline proc "contextless" (src: []u8, lo, hi: u64, int_digits, frac_digits: int) -> Number #no_bounds_check {
	base := raw_data(src)
	total := int_digits + frac_digits
	// `hi >= FOLD_WORDS_FROM + 19` keeps both digit runs ending past `FOLD_WORDS_FROM`.
	if hi <= u64(len(src)) && uint(int_digits - 1) < 19 && uint(frac_digits - 1) < 19 && total <= 19 && hi >= FOLD_WORDS_FROM + 19 {
		point := hi - u64(frac_digits) - 1
		if lo < point && base[point] == '.' {
			whole := fold_digits_end_words(base, point, u64(int_digits))
			frac := fold_digits_end_words(base, hi, u64(frac_digits))
			sig := whole * POW10_U64[frac_digits] + frac
			if total <= 15 {
				v := f64(sig) / POW10_F64[frac_digits]
				return {transmute(u64)(-v if base[lo] == '-' else v), .Float}
			}
			b := #force_inline strconv.fast_float_compute_float(f64, -frac_digits, sig)
			return {b | u64(base[lo] == '-') << 63, .Float}
		}
	}
	return number_decimal(src, lo, hi)
}

// Parses a walk-validated decimal with an exponent, using the walk's digit counts.
@(require_results)
number_exponent :: #force_no_inline proc "contextless" (src: []u8, lo, hi: u64, int_digits, frac_digits: int) -> Number #no_bounds_check {
	if lo >= u64(len(src)) || hi > u64(len(src)) || uint(int_digits) > 19 || uint(frac_digits) > 19 || int_digits + frac_digits > 19 {
		return number_decimal(src, lo, hi)
	}
	base := raw_data(src)
	p, neg := skip_sign(base, lo)
	int_at := p
	if p + u64(int_digits) > hi {
		return number_decimal(src, lo, hi)
	}
	p += u64(int_digits)
	frac_at := p
	if p < hi && base[p] == '.' {
		p += 1
		frac_at = p
		if p + u64(frac_digits) > hi {
			return number_decimal(src, lo, hi)
		}
		p += u64(frac_digits)
	} else if frac_digits != 0 {
		return number_decimal(src, lo, hi)
	}
	if p >= hi || base[p] | 0x20 != 'e' {
		return number_decimal(src, lo, hi)
	}
	exp, end, has_digits := exponent_value(base, p + 1, hi)
	if !has_digits || end != hi {
		return number_decimal(src, lo, hi)
	}
	e := exp - i64(frac_digits)
	whole := fold_digits_end(base, int_at + u64(int_digits), u64(int_digits)) if int_digits > 0 else 0
	frac := fold_digits_end(base, frac_at + u64(frac_digits), u64(frac_digits)) if frac_digits > 0 else 0
	return number_significand(whole * POW10_U64[frac_digits] + frac, e, neg)
}

// Correctly rounded binary64 of `mant * 10^e` with sign `neg`, or `.Wide` on overflow.
@(private = "file", require_results)
number_significand :: #force_inline proc "contextless" (mant: u64, e: i64, neg: bool) -> Number {
	if mant <= 1 << 53 {
		if e >= -22 && e <= 22 {
			f := f64(mant)
			v := f * POW10_F64[e] if e >= 0 else f / POW10_F64[-e]
			return {transmute(u64)(-v if neg else v), .Float}
		}
		if e > 22 && e <= 37 {
			f := f64(mant) * POW10_F64[e - 22]
			if f <= 1e15 {
				v := f * POW10_F64[22]
				return {transmute(u64)(-v if neg else v), .Float}
			}
		}
	}
	if e == 0 {
		v := f64(mant)
		return {transmute(u64)(-v if neg else v), .Float}
	}
	b := #force_inline strconv.fast_float_compute_float(f64, int(clamp(e, -SCALE_CLAMP, SCALE_CLAMP)), mant)
	if b == F64_INF_BITS {
		return {0, .Wide}
	}
	return {b | u64(neg) << 63, .Float}
}

@(private = "file", require_results)
number_decimal :: proc "contextless" (src: []u8, lo, hi: u64) -> Number {
	n := lex_decimal(src, lo, hi, false)
	if !n.ok {
		return {}
	}
	return number_of_lex(src, lo, hi, n)
}

@(private = "file", require_results)
lex_decimal :: proc "contextless" (src: []u8, lo, hi: u64, $LOOSE: bool) -> (n: Number_Lex) #no_bounds_check {
	if lo >= hi || hi > u64(len(src)) {
		return
	}
	base := raw_data(src)
	p := lo
	if base[p] == '-' || LOOSE && base[p] == '+' {
		n.neg = base[p] == '-'
		p += 1
	}
	if p >= hi {
		return
	}
	n.int_at = p
	if base[p] == '0' {
		p += 1
		if p < hi && base[p] - '0' < 10 {
			return
		}
	} else if base[p] - '1' < 9 {
		p, n.mant = digit_fold(base, p, hi, 0)
	} else {
		when !LOOSE {
			return
		}
	}
	n.int_digits = p - n.int_at
	if p < hi && base[p] == '.' {
		n.has_frac = true
		p += 1
		n.frac_at = p
		p, n.mant = digit_fold(base, p, hi, n.mant)
		n.frac_digits = p - n.frac_at
		if n.frac_digits == 0 && !LOOSE {
			return
		}
	}
	if LOOSE && n.int_digits + n.frac_digits == 0 {
		return
	}
	if p < hi && base[p] | 0x20 == 'e' {
		n.has_exp = true
		has_digits: bool
		n.exp, p, has_digits = exponent_value(base, p + 1, hi)
		if !has_digits {
			return
		}
	}
	n.ok = p == hi
	return
}

@(private = "file", require_results)
exponent_value :: #force_inline proc "contextless" (base: [^]u8, p, hi: u64) -> (exp: i64, end: u64, has_digits: bool) {
	end = p
	neg := false
	if end < hi && (base[end] == '+' || base[end] == '-') {
		neg = base[end] == '-'
		end += 1
	}
	digits_at := end
	for end < hi && base[end] - '0' < 10 {
		exp = min(exp * 10 + i64(base[end] - '0'), EXP_SATURATED)
		end += 1
	}
	return -exp if neg else exp, end, end != digits_at
}

@(private = "file", require_results)
number_of_lex :: #force_inline proc "contextless" (src: []u8, lo, hi: u64, n: Number_Lex) -> Number #no_bounds_check {
	digits := n.int_digits + n.frac_digits
	e := n.exp - i64(n.frac_digits)
	if !n.has_frac && !n.has_exp {
		// `mant` is exact up to 19 digits; only a non-negative 20-digit integer can also fit `u64`.
		mag, fits := n.mant, true
		if !n.neg && n.int_digits == 20 {
			p := raw_data(src)[n.int_at:]
			hi16 := digits8_value(kernel.load8(p)) * 100_000_000 + digits8_value(kernel.load8(p[8:]))
			lo4 := digits8_value(u64(intrinsics.unaligned_load((^u32le)(p[16:]))) << 32)
			tens, over := intrinsics.overflow_mul(hi16, 10_000)
			carry: bool
			mag, carry = intrinsics.overflow_add(tens, lo4)
			fits = !over && !carry
		} else if n.int_digits > 19 {
			fits = false
		}
		if fits {
			if num, ok := integer_number(mag, n.neg); ok {
				return num
			}
		}
	}
	if digits <= FOLDED_DIGITS {
		return number_significand(n.mant, e, n.neg)
	}
	return long_number(src, lo, hi, n)
}

@(private = "file", require_results)
skip_sign :: #force_inline proc "contextless" (base: [^]u8, lo: u64) -> (p: u64, neg: bool) {
	neg = base[lo] == '-'
	return lo + u64(neg), neg
}

@(private = "file", require_results)
integer_number :: #force_inline proc "contextless" (mag: u64, neg: bool) -> (Number, bool) {
	if neg {
		if mag <= u64(1) << 63 {
			return {u64(0) - mag, .Int}, true
		}
	} else if mag <= u64(max(i64)) {
		return {mag, .Int}, true
	} else {
		return {mag, .Uint}, true
	}
	return {}, false
}

// Returns the canonical spelling ("NaN", "Infinity", "-Infinity") for non-finite `f`, or "" if finite.
@(require_results)
nonfinite_f64 :: proc "contextless" (f: f64) -> string {
	bits := transmute(u64)f
	if (bits & 0x7FF0_0000_0000_0000) != 0x7FF0_0000_0000_0000 {
		return ""
	}
	if (bits & 0x000F_FFFF_FFFF_FFFF) != 0 {
		return "NaN"
	}
	return "-Infinity" if (bits >> 63) != 0 else "Infinity"
}

// `strconv.parse_f64` does not allocate, so a default context is safe here.
@(private = "file", cold, require_results)
parse_f64_cold :: proc "contextless" (s: string) -> (f64, bool) {
	context = runtime.default_context()
	return strconv.parse_f64(s)
}

@(private = "file", cold, require_results)
long_number :: #force_no_inline proc "contextless" (src: []u8, lo, hi: u64, n: Number_Lex) -> Number {
	order := decimal_order(src, n)
	switch {
	case order <= UNDERFLOW_ORDER:
		return {u64(n.neg) << 63, .Float}
	case order >= OVERFLOW_ORDER, n.int_digits + n.frac_digits > MAX_NUMBER_DIGITS:
		return {0, .Wide}
	}
	v, ok := parse_f64_cold(string(src[lo:hi]))
	if !ok || transmute(u64)v & F64_INF_BITS == F64_INF_BITS {
		return {0, .Wide}
	}
	return {transmute(u64)v, .Float}
}

// Returns `k` such that `|value|` is in `[10^(k-1), 10^k)`, or `UNDERFLOW_ORDER` if all digits are zero.
@(private = "file", require_results)
decimal_order :: proc "contextless" (src: []u8, n: Number_Lex) -> i64 #no_bounds_check {
	for i in 0 ..< n.int_digits {
		if src[n.int_at + i] != '0' {
			return i64(n.int_digits - i) + n.exp
		}
	}
	for i in 0 ..< n.frac_digits {
		if src[n.frac_at + i] != '0' {
			return n.exp - i64(i)
		}
	}
	return UNDERFLOW_ORDER
}

// Strips leading zeros from an integer string and normalizes `-0` to `(false, "0")`.
@(require_results)
decimal_parts :: proc "contextless" (s: string) -> (neg: bool, digits: string) {
	t := s
	if len(t) > 0 && t[0] == '-' {
		neg = true
		t = t[1:]
	}
	for len(t) > 1 && t[0] == '0' {
		t = t[1:]
	}
	if t == "0" {
		neg = false
	}
	return neg, t
}

// Plain decimal integer: optional leading `-` followed by one or more ASCII digits.
@(require_results)
is_plain_int_dec :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	i := 1 if s[0] == '-' else 0
	if i >= len(s) {
		return false
	}
	for c in transmute([]u8)s[i:] {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

// Binary64 rounding of a `.Wide` decimal text, including spans past `MAX_NUMBER_DIGITS`.
@(cold, require_results)
wide_double :: #force_no_inline proc "contextless" (text: []u8) -> f64 {
	if len(text) == 0 {
		return 0
	}
	n := lex_decimal(text, 0, u64(len(text)), true)
	if n.ok {
		sign := u64(n.neg) << 63
		order := decimal_order(text, n)
		switch {
		case order <= UNDERFLOW_ORDER:
			return transmute(f64)sign
		case order >= OVERFLOW_ORDER:
			return transmute(f64)(F64_INF_BITS | sign)
		}
		// Keep up to 768 significant digits plus a sticky digit so `parse_f64` rounds midpoints exactly.
		SIG_MAX :: 768
		buf: [SIG_MAX + 32]u8 = ---
		w := 0
		if n.neg {
			buf[w] = '-'
			w += 1
		}
		started := false
		sig := 0
		sticky := false
		runs := [2][]u8 {
			text[n.int_at : n.int_at + n.int_digits],
			text[n.frac_at : n.frac_at + n.frac_digits],
		}
		for run in runs {
			for c in run {
				if !started {
					if c == '0' {
						continue
					}
					started = true
				}
				if sig < SIG_MAX {
					buf[w] = c
					w += 1
					sig += 1
				} else if c != '0' {
					sticky = true
				}
			}
		}
		if sticky {
			buf[w] = '1'
			w += 1
			sig += 1
		} else {
			for sig > 1 && buf[w - 1] == '0' {
				w -= 1
				sig -= 1
			}
		}
		buf[w] = 'e'
		w += 1
		w += put_i64(&buf[w], order - i64(sig))
		v, ok := parse_f64_cold(string(buf[:w]))
		if ok || transmute(u64)v & F64_INF_BITS == F64_INF_BITS {
			return v
		}
		return transmute(f64)sign
	}
	if v, ok := parse_f64_cold(string(text)); ok || transmute(u64)v & F64_INF_BITS == F64_INF_BITS {
		return v
	}
	return 0
}
