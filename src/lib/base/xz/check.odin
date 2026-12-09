#+private
package xz

import "base:intrinsics"

// Self-contained reflected CRC32 (IEEE 802.3), CRC64-XZ (ECMA-182), and SHA-256.
// Avoids `core:hash` (its amd64 SIMD path emits AVX/VPCLMULQDQ past stury's x86-64-v2 floor)
// and `core:crypto/sha2` (imports `core:sys/info`, failing `freestanding_amd64_sysv`).
// Small inputs (<256 B: headers/footers) run directly on the 16-entry nibble table; larger blocks
// expand a slicing-by-4 table on the stack from the nibble table for 4 bytes/step throughput.

@(rodata)
CRC32_NIBBLE := [16]u32 {
	0x00000000, 0x1db71064, 0x3b6e20c8, 0x26d930ac, 0x76dc4190, 0x6b6b51f4, 0x4db26158, 0x5005713c,
	0xedb88320, 0xf00f9344, 0xd6d6a3e8, 0xcb61b38c, 0x9b64c2b0, 0x86d3d2d4, 0xa00ae278, 0xbdbdf21c,
}

@(rodata)
CRC64_XZ_NIBBLE := [16]u64 {
	0x0000000000000000, 0x7d9ba13851336649, 0xfb374270a266cc92, 0x86ace348f355aadb,
	0x64b62bcaebc387a1, 0x192d8af2baf0e1e8, 0x9f8169ba49a54b33, 0xe21ac88218962d7a,
	0xc96c5795d7870f42, 0xb4f7f6ad86b4690b, 0x325b15e575e1c3d0, 0x4fc0b4dd24d2a599,
	0xadda7c5f3c4488e3, 0xd041dd676d77eeaa, 0x56ed3e2f9e224471, 0x2b769f17cf112238,
}

@(require_results)
xz_crc :: proc "contextless" ($T: typeid, nibble: ^[16]T, data: []u8) -> T #no_bounds_check {
	c := ~T(0)
	if len(data) < 256 {
		for b in data {
			c = (c >> 4) ~ nibble[(c ~ T(b)) & 0xF]
			c = (c >> 4) ~ nibble[(c ~ T(b >> 4)) & 0xF]
		}
		return ~c
	}
	t: [4][256]T = ---
	for i in 0 ..< 256 {
		v := T(i)
		v = (v >> 4) ~ nibble[v & 0xF]
		t[0][i] = (v >> 4) ~ nibble[v & 0xF]
	}
	for i in 0 ..< 256 {
		v := t[0][i]
		v = (v >> 8) ~ t[0][v & 0xFF]; t[1][i] = v
		v = (v >> 8) ~ t[0][v & 0xFF]; t[2][i] = v
		t[3][i] = (v >> 8) ~ t[0][v & 0xFF]
	}
	i := 0
	for len(data) - i >= 4 {
		w := u32(c) ~ u32(intrinsics.unaligned_load((^u32le)(raw_data(data)[i:])))
		s := t[3][w & 0xFF] ~ t[2][(w >> 8) & 0xFF] ~ t[1][(w >> 16) & 0xFF] ~ t[0][w >> 24]
		when T == u64 {
			c = (c >> 32) ~ s
		} else {
			c = s
		}
		i += 4
	}
	for ; i < len(data); i += 1 {
		c = (c >> 8) ~ t[0][(c ~ T(data[i])) & 0xFF]
	}
	return ~c
}

@(require_results)
xz_crc32 :: #force_inline proc "contextless" (data: []u8) -> u32 { return xz_crc(u32, &CRC32_NIBBLE, data) }

@(require_results)
xz_crc64 :: #force_inline proc "contextless" (data: []u8) -> u64 { return xz_crc(u64, &CRC64_XZ_NIBBLE, data) }

@(rodata)
SHA256_K := [64]u32 {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

rotr32 :: #force_inline proc "contextless" (x: u32, r: uint) -> u32 {
	return (x >> r) | (x << (32 - r))
}

sha256_block :: proc "contextless" (h: ^[8]u32, blk: ^[64]u8) #no_bounds_check {
	w: [64]u32 = ---
	for i in 0 ..< 16 {
		w[i] = u32(intrinsics.unaligned_load((^u32be)(&blk[i * 4])))
	}
	for i in 16 ..< 64 {
		s0 := rotr32(w[i - 15], 7) ~ rotr32(w[i - 15], 18) ~ (w[i - 15] >> 3)
		s1 := rotr32(w[i - 2], 17) ~ rotr32(w[i - 2], 19) ~ (w[i - 2] >> 10)
		w[i] = w[i - 16] + s0 + w[i - 7] + s1
	}

	a, b, c, d, e, f, g, hh := h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]
	for i in 0 ..< 64 {
		S1 := rotr32(e, 6) ~ rotr32(e, 11) ~ rotr32(e, 25)
		ch := (e & f) ~ ((~e) & g)
		t1 := hh + S1 + ch + SHA256_K[i] + w[i]
		S0 := rotr32(a, 2) ~ rotr32(a, 13) ~ rotr32(a, 22)
		maj := (a & b) ~ (a & c) ~ (b & c)
		t2 := S0 + maj

		hh = g
		g = f
		f = e
		e = d + t1
		d = c
		c = b
		b = a
		a = t1 + t2
	}
	h[0] += a
	h[1] += b
	h[2] += c
	h[3] += d
	h[4] += e
	h[5] += f
	h[6] += g
	h[7] += hh
}

xz_sha256 :: proc "contextless" (data: []u8) -> [32]u8 #no_bounds_check {
	h := [8]u32 {
		0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
		0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
	}
	pos := 0
	for len(data) - pos >= 64 {
		sha256_block(&h, (^[64]u8)(raw_data(data)[pos:]))
		pos += 64
	}
	tail: [64]u8
	rem := len(data) - pos
	if rem > 0 {
		intrinsics.mem_copy_non_overlapping(raw_data(tail[:]), raw_data(data)[pos:], rem)
	}
	tail[rem] = 0x80
	if rem >= 56 {
		sha256_block(&h, &tail)
		tail = {}
	}
	intrinsics.unaligned_store((^u64be)(&tail[56]), u64be(u64(len(data)) * 8))
	sha256_block(&h, &tail)

	out: [32]u8
	for i in 0 ..< 8 {
		intrinsics.unaligned_store((^u32be)(&out[i * 4]), u32be(h[i]))
	}
	return out
}
