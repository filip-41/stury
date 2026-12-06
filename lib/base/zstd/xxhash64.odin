package zstd

import "base:intrinsics"

// Freestanding XXH64 implementation (RFC 8878 §3.1.1 Content_Checksum uses low 32 bits with seed 0).

@(private = "file")
XXH64_PRIME1 :: u64(0x9E3779B185EBCA87)
@(private = "file")
XXH64_PRIME2 :: u64(0xC2B2AE3D27D4EB4F)
@(private = "file")
XXH64_PRIME3 :: u64(0x165667B19E3779F9)
@(private = "file")
XXH64_PRIME4 :: u64(0x85EBCA77C2B2AE63)
@(private = "file")
XXH64_PRIME5 :: u64(0x27D4EB2F165667C5)

@(private = "file")
rotl64 :: #force_inline proc "contextless" (x: u64, r: uint) -> u64 {
	return (x << r) | (x >> (64 - r))
}

@(private = "file")
xxh64_round :: #force_inline proc "contextless" (acc, input: u64) -> u64 {
	a := acc + input * XXH64_PRIME2
	a = rotl64(a, 31)
	return a * XXH64_PRIME1
}

@(private = "file")
xxh64_merge_round :: #force_inline proc "contextless" (acc, val: u64) -> u64 {
	v := xxh64_round(0, val)
	a := acc ~ v
	return a * XXH64_PRIME1 + XXH64_PRIME4
}

@(private)
xxh64_checksum32 :: proc "contextless" (data: []u8) -> u32 #no_bounds_check {
	n := len(data)
	p := raw_data(data)
	i := 0
	h: u64

	if n >= 32 {
		p1 := XXH64_PRIME1
		v1 := p1 + XXH64_PRIME2
		v2 := XXH64_PRIME2
		v3 := u64(0)
		v4 := u64(0) - p1
		limit := n - 32
		for i <= limit {
			v1 = xxh64_round(v1, u64(intrinsics.unaligned_load((^u64le)(p[i:]))))
			v2 = xxh64_round(v2, u64(intrinsics.unaligned_load((^u64le)(p[i + 8:]))))
			v3 = xxh64_round(v3, u64(intrinsics.unaligned_load((^u64le)(p[i + 16:]))))
			v4 = xxh64_round(v4, u64(intrinsics.unaligned_load((^u64le)(p[i + 24:]))))
			i += 32
		}
		h = rotl64(v1, 1) + rotl64(v2, 7) + rotl64(v3, 12) + rotl64(v4, 18)
		h = xxh64_merge_round(h, v1)
		h = xxh64_merge_round(h, v2)
		h = xxh64_merge_round(h, v3)
		h = xxh64_merge_round(h, v4)
	} else {
		h = XXH64_PRIME5
	}

	h += u64(n)

	for n - i >= 8 {
		k1 := xxh64_round(0, u64(intrinsics.unaligned_load((^u64le)(p[i:]))))
		h ~= k1
		h = rotl64(h, 27) * XXH64_PRIME1 + XXH64_PRIME4
		i += 8
	}
	if n - i >= 4 {
		k1 := u64(u32(intrinsics.unaligned_load((^u32le)(p[i:])))) * XXH64_PRIME1
		h ~= k1
		h = rotl64(h, 23) * XXH64_PRIME2 + XXH64_PRIME3
		i += 4
	}
	for i < n {
		h ~= u64(p[i]) * XXH64_PRIME5
		h = rotl64(h, 11) * XXH64_PRIME1
		i += 1
	}

	h ~= h >> 33
	h *= XXH64_PRIME2
	h ~= h >> 29
	h *= XXH64_PRIME3
	h ~= h >> 32
	return u32(h)
}
