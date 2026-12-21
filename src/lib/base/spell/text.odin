package spell

import "base:intrinsics"
import "stury:lib/base/kernel"

// UTF-8 bytes of U+FFFD.
@(rodata)
REPLACEMENT := [3]u8{0xEF, 0xBF, 0xBD}

// Copies one non-ASCII UTF-8 character from `p` to `out`, or writes U+FFFD for the maximal ill-formed subpart.
// Caller ensures `p < end`, `p[0] >= 0x80`, and `out` has room for 4 bytes.
@(require_results)
utf8_lax :: #force_inline proc "contextless" (p, end, out: [^]u8) -> (n: int, q: [^]u8) {
	step: kernel.Utf8_Step
	if q, step = kernel.utf8_step(p, end); step != .Ok {
		out[0], out[1], out[2] = REPLACEMENT[0], REPLACEMENT[1], REPLACEMENT[2]
		return 3, q
	}
	n = intrinsics.ptr_sub(q, p)
	out[0] = p[0]
	out[1] = p[1]
	if n >= 3 {
		out[2] = p[2]
		if n == 4 {
			out[3] = p[3]
		}
	}
	return
}

// Whether `a` and `b` match up to ASCII letter case (`'A'..'Z'` vs `'a'..'z'`).
@(require_results)
ascii_eq_fold :: #force_inline proc "contextless" (a, b: string) -> bool #no_bounds_check {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x != y && !(x | 0x20 == y | 0x20 && (x | 0x20) - 'a' < 26) {
			return false
		}
	}
	return true
}

// UTF-8 bytes of the leading BOM (U+FEFF).
UTF8_BOM :: [3]u8{0xEF, 0xBB, 0xBF}

// Length of a leading UTF-8 BOM (3 or 0).
@(require_results)
bom_length :: #force_inline proc "contextless" (src: []u8) -> int {
	return 3 if len(src) >= 3 && src[0] == UTF8_BOM[0] && src[1] == UTF8_BOM[1] && src[2] == UTF8_BOM[2] else 0
}

// End of the run of ASCII decimal digits at `p` (`p <= end`).
@(require_results)
digit_end :: #force_inline proc "contextless" (p, end: [^]u8) -> [^]u8 {
	q := p
	for intrinsics.ptr_sub(end, q) >= 8 {
		w := kernel.load8(q)
		m := non_digit_bytes(w)
		if m != 0 {
			return q[intrinsics.count_trailing_zeros(m) >> 3:]
		}
		q = q[8:]
	}
	for q < end && q[0] - '0' < 10 {
		q = q[1:]
	}
	return q
}

// End of the run of ASCII hex digits at `p` (`p <= end`).
@(require_results)
hex_digit_end :: #force_inline proc "contextless" (p, end: [^]u8) -> [^]u8 {
	q := p
	for q < end && HEX_NIBBLE[q[0]] != 0xff {
		q = q[1:]
	}
	return q
}

@(require_results)
is_continuation :: #force_inline proc "contextless" (b: byte) -> bool {
	return b & 0xC0 == 0x80
}

// Expected UTF-8 byte length from lead byte `b` (1 for ASCII, continuations, or 0xF8..0xFF).
@(require_results)
lead_width :: #force_inline proc "contextless" (b: byte) -> int {
	switch {
	case b < 0xC0:
		return 1
	case b < 0xE0:
		return 2
	case b < 0xF0:
		return 3
	case b < 0xF8:
		return 4
	}
	return 1
}

// Byte index of the start of the UTF-8 character containing byte `i` (clamped to `[0, len(s)]`, bounded to 3
// continuation bytes back so invalid runs stay O(1)).
@(require_results)
char_start :: #force_no_inline proc "contextless" (s: string, i: int) -> int {
	if i <= 0 {
		return 0
	}
	if i >= len(s) {
		return len(s)
	}
	i := i
	lo := max(0, i - 3)
	for i > lo && is_continuation(s[i]) {
		i -= 1
	}
	return i
}

@(private = "file")
ASCII_RUN_MAX :: 128

// Fast ASCII check for short spans (`n <= 128`, `q + n <= len(src)`).
// Returning false is not an error; callers fall through to `text_scan`.
@(require_results)
ascii_16 :: #force_inline proc "contextless" (src: []u8, q, n: u64) -> bool #no_bounds_check {
	when kernel.NO_SIMD {
		return n <= ASCII_RUN_MAX && kernel.ascii_prefix(src[q:q + n]) == int(n)
	} else {
		if n > 16 {
			if n > ASCII_RUN_MAX {
				return false
			}
			p := raw_data(src)[q:]
			v := kernel.load16(p) | kernel.load16(p[n - 16:])
			for k := u64(16); k + 16 < n; k += 16 {
				v |= kernel.load16(p[k:])
			}
			return kernel.is_ascii16(v)
		}
		if q + 16 > u64(len(src)) {
			return false
		}
		v := kernel.load16(raw_data(src)[q:])
		return kernel.is_ascii16(v & kernel.live16(int(n)))
	}
}

// Validates `src[q:q+n]` as UTF-8. Returns offset from `q` of the first bad byte (or -1)
// and whether ill-formed bytes were tolerated when `tolerate` is true.
@(require_results)
text_scan :: #force_no_inline proc "contextless" (src: []u8, q, n: u64, tolerate: bool) -> (bad: int, lax: bool) #no_bounds_check {
	text := src[q:q + n]
	if kernel.utf8_valid(text) {
		return -1, false
	}
	if tolerate {
		return -1, true
	}
	p := raw_data(text)
	end := p[len(text):]
	j := 0
	for j < len(text) {
		if text[j] < 0x80 {
			j += 1
			continue
		}
		r, step := kernel.utf8_step(p[j:], end)
		if step != .Ok {
			return j, false
		}
		j = int(intrinsics.ptr_sub(r, p))
	}
	return -1, false
}
