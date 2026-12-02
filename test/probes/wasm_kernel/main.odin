package wasm_kernel_probe

import "base:intrinsics"
import k "stury:lib/base/kernel"

// Freestanding WebAssembly runtime probe exercising `lib/base/kernel` under both `NO_SIMD` (scalar) and `simd128`.
// Returns 0 on pass or a non-zero step code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	if rc := check_utf8(); rc != 0 {
		return rc
	}
	if rc := check_scans(); rc != 0 {
		return rc
	}
	if rc := check_byte_set(); rc != 0 {
		return rc
	}
	if rc := check_blocks_and_compress(); rc != 0 {
		return rc
	}
	if rc := check_copy_short(); rc != 0 {
		return rc
	}
	return 0
}

@(private = "file")
check_utf8 :: proc "contextless" () -> i32 {
	if !k.utf8_valid(nil) {
		return 10
	}
	// > 64 bytes ASCII + multi-byte 2/3/4-byte UTF-8 crossing a 64-byte block boundary.
	valid: [96]u8
	for &b in valid {
		b = 'a'
	}
	// 2-byte U+00E9 across 63..64, 3-byte U+20AC at 70..72, 4-byte U+1F600 at 80..83.
	valid[63], valid[64] = 0xC3, 0xA9
	valid[70], valid[71], valid[72] = 0xE2, 0x82, 0xAC
	valid[80], valid[81], valid[82], valid[83] = 0xF0, 0x9F, 0x98, 0x80
	if !k.utf8_valid(valid[:]) {
		return 11
	}
	if k.count_chars(valid[:]) != 96 - 6 {
		return 12
	}

	// Invalid sequences: overlong, surrogate, out-of-range, lone continuation, truncated at EOF.
	bad1 := [2]u8{0xC0, 0x80}
	bad2 := [3]u8{0xE0, 0x80, 0x80}
	bad3 := [3]u8{0xED, 0xA0, 0x80}
	bad4 := [4]u8{0xF4, 0x90, 0x80, 0x80}
	bad5 := [1]u8{0x80}
	bad6 := [2]u8{0xE2, 0x82}
	if k.utf8_valid(bad1[:]) || k.utf8_valid(bad2[:]) || k.utf8_valid(bad3[:]) ||
	   k.utf8_valid(bad4[:]) || k.utf8_valid(bad5[:]) || k.utf8_valid(bad6[:]) {
		return 13
	}

	// Truncated 2-byte lead right at block end followed by ASCII.
	valid[64] = 'x'
	if k.utf8_valid(valid[:]) {
		return 14
	}
	return 0
}

@(private = "file")
check_scans :: proc "contextless" () -> i32 {
	buf: [140]u8
	for &b in buf {
		b = ' '
	}
	buf[5] = 'x'
	buf[70] = 'x'
	buf[133] = 'y'
	if k.index_byte(buf[:], 'x') != 5 {
		return 20
	}
	if k.last_index_byte(buf[:], 'x') != 70 {
		return 21
	}
	if k.index_byte(buf[:], 'z') != -1 || k.last_index_byte(buf[:], 'z') != -1 {
		return 22
	}
	if k.count_byte(buf[:], 'x') != 2 || k.count_byte(buf[:], 'y') != 1 {
		return 23
	}

	// `skip_ws` across > 64 bytes of mixed whitespace.
	ws: [96]u8
	pat := [4]u8{' ', '\t', '\n', '\r'}
	for &b, i in ws {
		b = pat[i & 3]
	}
	ws[83] = 'Q'
	p := raw_data(ws[:])
	if intrinsics.ptr_sub(k.skip_ws(p, p[len(ws):]), p) != 83 {
		return 24
	}
	if !k.is_ws('\t') || k.is_ws('\f') || !k.is_markup_ws('\f') {
		return 25
	}

	// `escaped` + `prefix_xor` carry across blocks.
	odd: u64 = 0
	esc := k.escaped(u64(0b1110), &odd) // 3 backslashes at bits 1..3 -> bit 4 escaped
	if esc != u64(1 << 4) || odd != 0 {
		return 26
	}
	if k.prefix_xor(.Base, u64(0b10010)) != u64(0b01110) {
		return 27
	}
	return 0
}

@(private = "file")
check_byte_set :: proc "contextless" () -> i32 {
	// Bucket form (<= 8 distinct rows): {'a', 'z', 0x00}.
	m_bucket: [4]u64
	m_bucket[0] |= 1 << 0
	m_bucket['a' / 64] |= 1 << ('a' % 64)
	m_bucket['z' / 64] |= 1 << ('z' % 64)
	bs_bucket := k.byte_set(m_bucket)
	if !bs_bucket.buckets {
		return 30
	}

	// General 3-lookup form (10 distinct non-empty high-nibble rows).
	m_gen: [4]u64
	for r in 0 ..< 10 {
		b := u8(r * 16 + r)
		m_gen[b / 64] |= u64(1) << uint(b % 64)
	}
	bs_gen := k.byte_set(m_gen)
	if bs_gen.buckets {
		return 31
	}

	hay: [80]u8
	for &b in hay {
		b = '!'
	}
	hay[73] = 'z'
	if k.index_set(hay[:], bs_bucket) != 73 {
		return 32
	}
	hay[73] = '!'
	hay[77] = 0x00
	if k.index_set(hay[:], bs_bucket) != 77 {
		return 33
	}
	hay[77] = '!'
	if k.index_set(hay[:], bs_bucket) != -1 {
		return 34
	}
	hay[69] = 9 * 16 + 9
	if k.index_set(hay[:], bs_gen) != 69 {
		return 35
	}
	return 0
}

@(private = "file")
check_blocks_and_compress :: proc "contextless" () -> i32 {
	src: [64]u8
	for &b, i in src {
		b = u8('A' + (i % 26))
	}
	blk := k.load(raw_data(src[:]))
	if !k.is_ascii(blk) || !k.is_ascii16(blk[0]) {
		return 40
	}
	if !k.all_zero(k.eq(blk, '!')[0]) || k.all_zero(k.eq(blk, 'A')[0]) {
		return 41
	}
	eq_a := k.eq(blk, 'A')
	if !k.any_lane(eq_a) || k.pack(eq_a) != (u64(1) | u64(1) << 26 | u64(1) << 52) {
		return 42
	}

	src[63] = 0x80
	blk_hi := k.load(raw_data(src[:]))
	if k.is_ascii(blk_hi) || k.is_ascii16(blk_hi[3]) {
		return 43
	}

	// `compress` alternating even lanes.
	out: [64]u8
	keep := u64(0x5555_5555_5555_5555)
	n := k.compress(blk, keep, raw_data(out[:]))
	if n != 32 {
		return 44
	}
	for i in 0 ..< 32 {
		if out[i] != u8('A' + ((i * 2) % 26)) {
			return 45
		}
	}
	return 0
}

@(private = "file")
check_copy_short :: proc "contextless" () -> i32 {
	k.copy_short(nil, nil, 0)
	src: [64]u8
	dst: [80]u8
	for &b, i in src {
		b = u8(i * 19 + 7)
	}
	for n in 0 ..= 48 {
		for &b in dst {
			b = 0xAA
		}
		k.copy_short(raw_data(dst[5:]), raw_data(src[1:]), n)
		for i in 0 ..< 5 {
			if dst[i] != 0xAA {
				return 50
			}
		}
		for i in 0 ..< n {
			if dst[5 + i] != src[1 + i] {
				return 51
			}
		}
		for i in 5 + n ..< len(dst) {
			if dst[i] != 0xAA {
				return 52
			}
		}
	}
	return 0
}
