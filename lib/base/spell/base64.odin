package spell

// Standard RFC 4648 base64 (`A-Z`, `a-z`, `0-9`, `+`, `/`, `'='` padding) sizing, encoding, and validation.

@(private = "file", rodata)
BASE64_ENCODE: [64]u8 = {
	'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M', 'N', 'O', 'P',
	'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z', 'a', 'b', 'c', 'd', 'e', 'f',
	'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v',
	'w', 'x', 'y', 'z', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', '+', '/',
}

// Returns the standard RFC 4648 base64 byte length for `n` raw bytes, or `(0, false)` when `n < 0` or the encoded
// length would overflow `int`.
@(require_results)
base64_room :: #force_inline proc "contextless" (n: int) -> (int, bool) {
	if n < 0 || u64(n) > u64((max(int) / 4) * 3) {
		return 0, false
	}
	return int(((u64(n) + 2) / 3) * 4), true
}

// Writes the 4 standard base64 bytes for the 3-byte group `(a, b, c)` at `dst` (caller guarantees >= 4 bytes of room).
@(private = "file")
base64_encode_group :: #force_inline proc "contextless" (dst: [^]u8, a, b, c: u8) #no_bounds_check {
	g := u32(a) << 16 | u32(b) << 8 | u32(c)
	dst[0] = BASE64_ENCODE[g >> 18]
	dst[1] = BASE64_ENCODE[(g >> 12) & 63]
	dst[2] = BASE64_ENCODE[(g >> 6) & 63]
	dst[3] = BASE64_ENCODE[g & 63]
}

// Writes the 4 standard base64 bytes for `k` bytes (`1 <= k <= 3`) at `src` into `dst`, padding unused positions
// with `'='`. Caller guarantees `src[:k]` is readable and `dst` has >= 4 bytes of room.
base64_encode_tail :: #force_inline proc "contextless" (dst: [^]u8, src: [^]u8, k: int) #no_bounds_check {
	b1 := src[1] if k > 1 else 0
	b2 := src[2] if k > 2 else 0
	base64_encode_group(dst, src[0], b1, b2)
	if k < 3 {
		dst[3] = '='
		if k < 2 {
			dst[2] = '='
		}
	}
}

// Encodes `src` as standard RFC 4648 base64 with `'='` padding into `dst` and returns `dst[:encoded_len]`.
// Caller guarantees `dst` does not overlap `src` and `len(dst) >= ((len(src) + 2) / 3) * 4`.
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
		base64_encode_group(d[o:], s[i], s[i + 1], s[i + 2])
		o += 4
	}
	if rem := n - i; rem > 0 {
		base64_encode_tail(d[o:], s[i:], rem)
		o += 4
	}
	return dst[:o]
}

// Reports whether `b` is valid standard RFC 4648 base64, skipping ASCII whitespace (`' '`, `'\t'`, `'\n'`, `'\r'`) and
// requiring complete 4-character quanta with at most two trailing `'='` pad bytes in the final quantum.
@(require_results)
base64_valid :: proc "contextless" (b: []u8) -> bool {
	quad, pad := 0, 0
	for c in b {
		switch c {
		case ' ', '\t', '\n', '\r':
			continue
		case '=':
			if pad >= 2 || quad < 2 {
				return false
			}
			pad += 1
			quad = (quad + 1) & 3
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '+', '/':
			if pad != 0 {
				return false
			}
			quad = (quad + 1) & 3
		case:
			return false
		}
	}
	return quad == 0
}
