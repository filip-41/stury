package spell

import "base:intrinsics"
import "stury:lib/base/kernel"

when ODIN_ENDIAN != .Little {
	#panic("spell: the digit readers require a little-endian target")
}

// Folds the run of decimal digits starting at `base[p:hi]` into `mant` (exact up to 19 total digits).
@(private, require_results)
digit_fold :: #force_inline proc "contextless" (base: [^]u8, p, hi, mant: u64) -> (q, m: u64) #no_bounds_check {
	q, m = p, mant
	for hi - q >= 8 {
		w := kernel.load8(base[q:])
		nd := non_digit_bytes(w)
		if nd != 0 {
			tz := intrinsics.count_trailing_zeros(nd)
			k := tz >> 3
			// `tz = 8*k + 7` (`k` in `0..7`), so `~tz & 0x38 = (7 - k) * 8`. Splitting `+ 8` keeps both shifts `< 64`.
			m = m * POW10_U64[k] + digits8_value((w << (~tz & 0x38)) << 8)
			return q + k, m
		}
		m = m * POW10_U64[8] + digits8_value(w)
		q += 8
	}
	for q < hi && base[q] - '0' < 10 {
		m = m * 10 + u64(base[q] - '0')
		q += 1
	}
	return q, m
}

@(private)
ZEROS8 :: u64(0x3030_3030_3030_3030)
@(private)
SIXES8 :: u64(0x0606_0606_0606_0606)
@(private)
HIGH_NIBBLES8 :: u64(0xF0F0_F0F0_F0F0_F0F0)

// High nibble is non-zero in every byte of `w` (`raw ~ ZEROS8`) that is not a decimal digit.
@(private, require_results)
swar_nondigits :: #force_inline proc "contextless" (w: u64) -> u64 {
	return ((w + SIXES8) | w) & HIGH_NIBBLES8
}

// Sets bit 7 of the lowest non-digit byte in `w` (higher bytes may carry).
@(private, require_results)
non_digit_bytes :: #force_inline proc "contextless" (w: u64) -> u64 {
	return ((w - ZEROS8) | (w + 0x4646_4646_4646_4646)) & kernel.SWAR_HIGH
}

// Minimum `end` for `fold_digits_end_words`, which loads up to 24 bytes back.
@(private)
FOLD_WORDS_FROM :: 24

// Folds `k <= 24` ASCII digits ending at `base[end]` (exact in `u64` for `k <= 19`).
@(private, require_results)
fold_digits_end :: #force_inline proc "contextless" (base: [^]u8, end, k: u64) -> u64 #no_bounds_check {
	if end < FOLD_WORDS_FROM {
		m := u64(0)
		for i in end - k ..< end {
			m = m * 10 + u64(base[i] - '0')
		}
		return m
	}
	return fold_digits_end_words(base, end, k)
}

// Caller ensures `end >= FOLD_WORDS_FROM`, `k <= 24`, and `base[end - k : end]` are ASCII digits.
@(private, require_results)
fold_digits_end_words :: #force_inline proc "contextless" (base: [^]u8, end, k: u64) -> u64 #no_bounds_check {
	if k <= 8 {
		return digits8_nibbles(kernel.load8(base[end - 8:]) & KEEP_DIGITS[k])
	}
	low := digits8_value(kernel.load8(base[end - 8:]))
	if k <= 16 {
		return digits8_nibbles(kernel.load8(base[end - 16:]) & KEEP_DIGITS[k - 8]) * 100_000_000 + low
	}
	mid := digits8_value(kernel.load8(base[end - 16:]))
	return (digits8_nibbles(kernel.load8(base[end - 24:]) & KEEP_DIGITS[k - 16]) * 100_000_000 + mid) * 100_000_000 + low
}

@(private, rodata)
POW10_U64: [20]u64 = {
	1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000,
	10_000_000_000, 100_000_000_000, 1_000_000_000_000, 10_000_000_000_000, 100_000_000_000_000,
	1_000_000_000_000_000, 10_000_000_000_000_000, 100_000_000_000_000_000, 1_000_000_000_000_000_000,
	10_000_000_000_000_000_000,
}

@(private = "file", rodata)
KEEP_DIGITS: [9]u64 = {
	0,
	0x0F << 56,
	0x0F0F << 48,
	0x0F_0F0F << 40,
	0x0F0F_0F0F << 32,
	0x0F_0F0F_0F0F << 24,
	0x0F0F_0F0F_0F0F << 16,
	0x0F_0F0F_0F0F_0F0F << 8,
	0x0F0F_0F0F_0F0F_0F0F,
}

// Value of eight ASCII digits in `w`, low byte most significant.
@(private, require_results)
digits8_value :: #force_inline proc "contextless" (w: u64) -> u64 {
	return digits8_nibbles(w & 0x0F0F_0F0F_0F0F_0F0F)
}

// Value of eight 0..9 digit bytes in `w`, low byte most significant.
@(private, require_results)
digits8_nibbles :: #force_inline proc "contextless" (w: u64) -> u64 {
	v := (w * 2561) >> 8
	v &= 0x00FF_00FF_00FF_00FF
	v = (v * (1 + (100 << 16))) >> 16
	return (v & 0xFFFF) * 10000 + (v >> 32)
}
