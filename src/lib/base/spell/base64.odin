package spell

// RFC 4648 standard base64 sizing, encoding, and validation.

@(private = "file", rodata)
BASE64_ENCODE: [64]u8 = {
	'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M', 'N', 'O', 'P',
	'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z', 'a', 'b', 'c', 'd', 'e', 'f',
	'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v',
	'w', 'x', 'y', 'z', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', '+', '/',
}

// Encoded byte length for `n` raw bytes, or `(0, false)` if `n < 0` or the result overflows `int`.
@(require_results)
base64_room :: #force_inline proc "contextless" (n: int) -> (int, bool) {
	if n < 0 || n > (max(int) / 4) * 3 {
		return 0, false
	}
	return ((n + 2) / 3) * 4, true
}

// Encodes `src` into non-overlapping `dst` (caller ensures `len(dst) >= ((len(src) + 2) / 3) * 4`).
@(require_results)
base64_encode :: proc "contextless" (dst: []u8, src: []u8) -> []u8 #no_bounds_check {
	n := len(src)
	if n == 0 {
		return dst[:0]
	}
	s := raw_data(src)
	d := raw_data(dst)
	i, o := 0, 0
	limit := n - 2
	for ; i < limit; i += 3 {
		g := u32(s[i]) << 16 | u32(s[i + 1]) << 8 | u32(s[i + 2])
		d[o] = BASE64_ENCODE[g >> 18]
		d[o + 1] = BASE64_ENCODE[(g >> 12) & 63]
		d[o + 2] = BASE64_ENCODE[(g >> 6) & 63]
		d[o + 3] = BASE64_ENCODE[g & 63]
		o += 4
	}
	if rem := n - i; rem > 0 {
		a := u32(s[i])
		b := u32(s[i + 1]) if rem == 2 else 0
		d[o] = BASE64_ENCODE[a >> 2]
		d[o + 1] = BASE64_ENCODE[((a & 3) << 4) | (b >> 4)]
		d[o + 2] = BASE64_ENCODE[(b & 15) << 2] if rem == 2 else '='
		d[o + 3] = '='
		o += 4
	}
	return dst[:o]
}

// Valid standard base64, ignoring ASCII whitespace (`' '`, `'\t'`, `'\n'`, `'\r'`).
@(require_results)
base64_valid :: proc "contextless" (b: []u8) -> bool {
	quad := 0
	padded := false
	for c in b {
		switch c {
		case ' ', '\t', '\n', '\r':
			continue
		case '=':
			if quad < 2 {
				return false
			}
			padded = true
			quad = (quad + 1) & 3
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '+', '/':
			if padded {
				return false
			}
			quad = (quad + 1) & 3
		case:
			return false
		}
	}
	return quad == 0
}
