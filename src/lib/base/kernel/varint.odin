package kernel

import "base:intrinsics"

// Unsigned LEB128 (uvarint) helpers shared across Layer 1/2 binary formats (`bstury`, `parquet`).

// Encoded byte length of `v` as unsigned LEB128 (1..10).
uvarint_len :: #force_inline proc "contextless" (v: u64) -> int {
	x := v
	n := 1
	for x >= 0x80 {
		x >>= 7
		n += 1
	}
	return n
}

// Writes `val` as unsigned LEB128 starting at `p` (caller guarantees >= 10 bytes room) and returns bytes written.
write_uvarint_raw :: #force_inline proc "contextless" (p: [^]u8, val: u64) -> int #no_bounds_check {
	v := val
	if intrinsics.expect(v < 0x80, true) {
		p[0] = u8(v)
		return 1
	}
	i := 0
	for v >= 0x80 {
		p[i] = u8(v) | 0x80
		v >>= 7
		i += 1
	}
	p[i] = u8(v)
	return i + 1
}

// Writes `val` as unsigned LEB128 at `dst[pos^:]` and advances `pos^`.
put_uvarint_at :: #force_inline proc "contextless" (dst: []u8, pos: ^int, val: u64) #no_bounds_check {
	pos^ += write_uvarint_raw(raw_data(dst)[pos^:], val)
}

// Reads an unsigned LEB128 `u64` from `b[pos^:]`, advancing `pos^` on success.
read_uvarint :: #force_inline proc "contextless" (b: []u8, pos: ^int) -> (val: u64, ok: bool) #no_bounds_check {
	p := pos^
	if intrinsics.expect(p >= len(b), false) {
		return 0, false
	}
	first := b[p]
	if intrinsics.expect(first < 0x80, true) {
		pos^ = p + 1
		return u64(first), true
	}
	return read_uvarint_slow(b, pos)
}

@(private = "file", cold)
read_uvarint_slow :: #force_no_inline proc "contextless" (b: []u8, pos: ^int) -> (val: u64, ok: bool) #no_bounds_check {
	p := pos^
	n := len(b)
	shift := u32(0)
	for i in 0 ..< 10 {
		if p >= n {
			return 0, false
		}
		c := b[p]
		p += 1
		if i == 9 && c > 1 {
			return 0, false // u64 overflow
		}
		val |= u64(c & 0x7F) << shift
		if c < 0x80 {
			pos^ = p
			return val, true
		}
		shift += 7
	}
	return 0, false
}
