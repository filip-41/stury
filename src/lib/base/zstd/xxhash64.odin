#+private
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

// Processes one 32-byte stripe across all four lanes. Precondition: `p` has at least 32 readable bytes.
@(private = "file")
xxh64_stripe :: #force_inline proc "contextless" (v1, v2, v3, v4: u64, p: [^]u8) -> (u64, u64, u64, u64) #no_bounds_check {
	return xxh64_round(v1, u64(intrinsics.unaligned_load((^u64le)(p[0:])))),
		xxh64_round(v2, u64(intrinsics.unaligned_load((^u64le)(p[8:])))),
		xxh64_round(v3, u64(intrinsics.unaligned_load((^u64le)(p[16:])))),
		xxh64_round(v4, u64(intrinsics.unaligned_load((^u64le)(p[24:]))))
}

@(private = "file")
xxh64_merge :: #force_inline proc "contextless" (v1, v2, v3, v4: u64) -> u64 {
	h := rotl64(v1, 1) + rotl64(v2, 7) + rotl64(v3, 12) + rotl64(v4, 18)
	h = (h ~ xxh64_round(0, v1)) * XXH64_PRIME1 + XXH64_PRIME4
	h = (h ~ xxh64_round(0, v2)) * XXH64_PRIME1 + XXH64_PRIME4
	h = (h ~ xxh64_round(0, v3)) * XXH64_PRIME1 + XXH64_PRIME4
	h = (h ~ xxh64_round(0, v4)) * XXH64_PRIME1 + XXH64_PRIME4
	return h
}

// Mixes the remaining `0..31` tail bytes and avalanches to the 32-bit digest.
// Precondition: `p` has at least `n >= 0` readable bytes (`p == nil` permitted only when `n == 0`).
@(private = "file")
xxh64_finalize :: #force_inline proc "contextless" (h_in: u64, p: [^]u8, n: int) -> u32 #no_bounds_check {
	h := h_in
	i := 0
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

@(private = "file")
xxh64_seed :: #force_inline proc "contextless" () -> (u64, u64, u64, u64) {
	p1 := XXH64_PRIME1
	return p1 + XXH64_PRIME2, XXH64_PRIME2, 0, u64(0) - p1
}

@(require_results)
xxh64_checksum32 :: proc "contextless" (data: []u8) -> u32 #no_bounds_check {
	n := len(data)
	p := raw_data(data)
	i := 0
	h: u64

	if n >= 32 {
		v1, v2, v3, v4 := xxh64_seed()
		for rem := n; rem >= 32; rem -= 32 {
			v1, v2, v3, v4 = xxh64_stripe(v1, v2, v3, v4, p[i:])
			i += 32
		}
		h = xxh64_merge(v1, v2, v3, v4)
	} else {
		h = XXH64_PRIME5
	}

	return xxh64_finalize(h + u64(n), p[i:], n - i)
}

XXH64_State :: struct {
	total_len:      u64,
	v1, v2, v3, v4: u64,
	mem:            [32]u8,
	mem_len:        int, // invariant: 0 <= mem_len < 32
}

xxh64_init :: proc "contextless" (s: ^XXH64_State) {
	s.total_len = 0
	s.v1, s.v2, s.v3, s.v4 = xxh64_seed()
	s.mem_len = 0
}

xxh64_update :: proc "contextless" (s: ^XXH64_State, data: []u8) #no_bounds_check {
	n := len(data)
	if n == 0 {
		return
	}
	s.total_len += u64(n)
	p := raw_data(data)
	i := 0

	if n < 32 - s.mem_len {
		intrinsics.mem_copy_non_overlapping(raw_data(s.mem[:])[s.mem_len:], p, n)
		s.mem_len += n
		return
	}

	if s.mem_len > 0 {
		fill := 32 - s.mem_len
		intrinsics.mem_copy_non_overlapping(raw_data(s.mem[:])[s.mem_len:], p, fill)
		s.v1, s.v2, s.v3, s.v4 = xxh64_stripe(s.v1, s.v2, s.v3, s.v4, raw_data(s.mem[:]))
		i += fill
		s.mem_len = 0
	}

	if rem := n - i; rem >= 32 {
		v1, v2, v3, v4 := s.v1, s.v2, s.v3, s.v4
		for ; rem >= 32; rem -= 32 {
			v1, v2, v3, v4 = xxh64_stripe(v1, v2, v3, v4, p[i:])
			i += 32
		}
		s.v1, s.v2, s.v3, s.v4 = v1, v2, v3, v4
	}

	if i < n {
		rem := n - i
		intrinsics.mem_copy_non_overlapping(raw_data(s.mem[:]), p[i:], rem)
		s.mem_len = rem
	}
}

@(require_results)
xxh64_digest32 :: proc "contextless" (s: ^XXH64_State) -> u32 {
	h := xxh64_merge(s.v1, s.v2, s.v3, s.v4) if s.total_len >= 32 else XXH64_PRIME5
	return xxh64_finalize(h + s.total_len, raw_data(s.mem[:]), s.mem_len)
}
