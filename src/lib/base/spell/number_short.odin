package spell

import "base:intrinsics"
import "stury:lib/base/kernel"

// SWAR fast paths for short RFC 8259 numbers (<= 16 bytes past sign, no exponent).

// High nibble is non-zero in every byte of `w` (`raw ~ ZEROS8`) that is not a decimal digit.
@(private = "file", require_results)
swar_nondigits :: #force_inline proc "contextless" (w: u64) -> u64 {
	return ((w + SIXES8) | w) & HIGH_NIBBLES8
}

// Verifies that the first non-digit byte in `w` (`raw ~ ZEROS8`) is `'.'` and the rest are digits,
// removes that byte, and shifts lower-index digits up by one byte so digits stay right-aligned.
@(private = "file", require_results)
splice_dot :: #force_inline proc "contextless" (w, nd: u64) -> (spliced, k: u64, ok: bool) {
	k = u64(intrinsics.count_trailing_zeros(nd)) >> 3
	s := 8 * k
	if (w >> s) & 0xFF != u64('.' ~ '0') {
		return 0, 0, false
	}
	z := w &~ (u64(0xFF) << s)
	if swar_nondigits(z) != 0 {
		return 0, 0, false
	}
	low := (u64(1) << s) - 1
	return ((z & low) << 8) | (z &~ low), k, true
}

// Fast path for `number_strict`: <= 16 bytes past `-`, digits with at most one `.`, and >= 8 bytes readable from `p`.
@(require_results)
number_short :: #force_inline proc "contextless" (src: []u8, lo, hi: u64) -> (num: Number, ok: bool) #no_bounds_check {
	base := raw_data(src)
	if lo >= u64(len(src)) {
		return
	}
	neg := base[lo] == '-'
	p := lo + u64(neg)
	m := hi - p
	if m - 1 >= 16 || max(p + 8, hi) > u64(len(src)) {
		return
	}
	if m <= 8 {
		x := (kernel.load8(base[p:]) ~ ZEROS8) << (8 * (8 - m))
		nx := swar_nondigits(x)
		if nx == 0 {
			if m > 1 && base[p] == '0' {
				return
			}
			mag := digits8_nibbles(x)
			return {u64(-i64(mag)) if neg else mag, .Int}, true
		}
		sx, k, dok := splice_dot(x, nx)
		if !dok || k == 8 - m || k == 7 || k > 9 - m && base[p] == '0' {
			return
		}
		v := f64(digits8_nibbles(sx)) / POW10_F64[7 - k]
		return {transmute(u64)(-v if neg else v), .Float}, true
	}
	x := (kernel.load8(base[p:]) ~ ZEROS8) << (8 * (16 - m))
	y := kernel.load8(base[p + m - 8:]) ~ ZEROS8
	nx := swar_nondigits(x)
	ny := swar_nondigits(y)
	if nx | ny == 0 {
		if base[p] == '0' {
			return
		}
		mag := digits8_nibbles(x) * 100_000_000 + digits8_nibbles(y)
		return {u64(-i64(mag)) if neg else mag, .Int}, true
	}
	if nx != 0 && ny != 0 {
		return
	}
	sig, frac: u64
	if nx != 0 {
		sx, k, dok := splice_dot(x, nx)
		if !dok || k == 16 - m || k > 17 - m && base[p] == '0' {
			return
		}
		sig = digits8_nibbles(sx) * 100_000_000 + digits8_nibbles(y)
		frac = 15 - k
	} else {
		sy, k, dok := splice_dot(y, ny)
		if !dok || k == 7 || (m > 9 || k > 0) && base[p] == '0' {
			return
		}
		sig = digits8_nibbles(x) * 10_000_000 + digits8_nibbles(sy)
		frac = 7 - k
	}
	v := f64(sig) / POW10_F64[frac]
	return {transmute(u64)(-v if neg else v), .Float}, true
}

// Fast path for <= 16-digit RFC 8259 integers with >= 8 bytes readable from the first digit.
@(require_results)
integer_short :: #force_inline proc "contextless" (src: []u8, lo, hi: u64) -> (v: i64, ok: bool) #no_bounds_check {
	base := raw_data(src)
	if lo >= u64(len(src)) {
		return
	}
	neg := base[lo] == '-'
	p := lo + u64(neg)
	m := hi - p
	if m - 1 >= 16 || max(p + 8, hi) > u64(len(src)) || m > 1 && base[p] == '0' {
		return
	}
	mag: u64
	if m <= 8 {
		x := (kernel.load8(base[p:]) ~ ZEROS8) << (8 * (8 - m))
		if swar_nondigits(x) != 0 {
			return
		}
		mag = digits8_nibbles(x)
	} else {
		x := (kernel.load8(base[p:]) ~ ZEROS8) << (8 * (16 - m))
		y := kernel.load8(base[p + m - 8:]) ~ ZEROS8
		if (swar_nondigits(x) | swar_nondigits(y)) != 0 {
			return
		}
		mag = digits8_nibbles(x) * 100_000_000 + digits8_nibbles(y)
	}
	return -i64(mag) if neg else i64(mag), true
}

// Branchless fast path for short `f64` values (<= 7 digits before `.`, <= 8 after, 16 readable bytes from `p`).
@(require_results)
float_short :: #force_inline proc "contextless" (src: []u8, lo, hi: u64) -> (v: f64, ok: bool) #no_bounds_check {
	base := raw_data(src)
	if lo >= u64(len(src)) {
		return
	}
	neg := base[lo] == '-'
	p := lo + u64(neg)
	m := hi - p
	if m - 1 >= 16 || p + 16 > u64(len(src)) {
		return
	}
	w := kernel.load8(base[p:])
	dots := w ~ 0x2E2E_2E2E_2E2E_2E2E
	point := u64(intrinsics.count_trailing_zeros((dots - 0x0101_0101_0101_0101) &~ dots & 0x8080_8080_8080_8080)) >> 3
	frac := m - point - 1 if point < m else 0
	point = min(point, m)
	if point == 0 || point == 8 && m > 8 || frac > 8 || point < m && frac == 0 || point > 1 && base[p] == '0' {
		return
	}
	x := (w ~ ZEROS8) << (8 * (8 - point))
	y := (kernel.load8(base[p + point + 1:]) ~ ZEROS8) << (8 * (8 - frac)) if frac > 0 else 0
	if (swar_nondigits(x) | swar_nondigits(y)) != 0 {
		return
	}
	v = f64(digits8_nibbles(x) * POW10_U64[frac] + digits8_nibbles(y)) / POW10_F64[frac]
	return -v if neg else v, true
}
