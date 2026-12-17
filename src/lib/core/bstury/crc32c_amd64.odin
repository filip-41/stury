#+build amd64
package bstury

import "base:intrinsics"
import "core:simd/x86"

// x86-64-v2 is stury's floor and always includes SSE4.2 (`crc32`).
@(private, require_results)
crc32c_hw_available :: #force_inline proc "contextless" () -> bool {
	return true
}

@(private = "file", require_results, enable_target_feature = "sse4.2")
crc32c_hw_1 :: proc "contextless" (crc: u32, p: [^]u8, n: int) -> u32 #no_bounds_check {
	c := u64(crc)
	i := 0
	for ; i + 8 <= n; i += 8 {
		c = x86._mm_crc32_u64(c, intrinsics.unaligned_load((^u64)(p[i:])))
	}
	c32 := u32(c)
	for ; i < n; i += 1 {
		c32 = x86._mm_crc32_u8(c32, p[i])
	}
	return c32
}

// 3-way 4x-unrolled SSE4.2 CRC-32C: matches x86 `crc32q` 3-cycle latency / 1-per-cycle throughput.
@(private = "file", enable_target_feature = "sse4.2")
crc32c_hw_3 :: proc "contextless" (p: [^]u8, stripe: int, quads: int) -> (c: [3]u32) #no_bounds_check {
	p0 := p
	p1 := p[stripe:]
	p2 := p[stripe * 2:]
	a0, a1, a2 := u64(0xFFFF_FFFF), u64(0xFFFF_FFFF), u64(0xFFFF_FFFF)
	off := 0
	for _ in 0 ..< quads {
		#unroll for k in 0 ..< 4 {
			a0 = x86._mm_crc32_u64(a0, intrinsics.unaligned_load((^u64)(p0[off + k * 8:])))
			a1 = x86._mm_crc32_u64(a1, intrinsics.unaligned_load((^u64)(p1[off + k * 8:])))
			a2 = x86._mm_crc32_u64(a2, intrinsics.unaligned_load((^u64)(p2[off + k * 8:])))
		}
		off += 32
	}
	return {~u32(a0), ~u32(a1), ~u32(a2)}
}

@(private, require_results)
crc32c_hw :: proc "contextless" (data: []u8) -> u32 #no_bounds_check {
	n := len(data)
	p := raw_data(data)
	if n < 3072 {
		return ~crc32c_hw_1(0xFFFF_FFFF, p, n)
	}
	quads := (n / 3) >> 5
	stripe := quads << 5
	lanes := crc32c_hw_3(p, stripe, quads)
	op := crc32c_shift_matrix(u64(stripe))
	acc := crc32c_combine_with(&op, crc32c_combine_with(&op, lanes[0], lanes[1]), lanes[2])
	done := stripe * 3
	if done < n {
		return ~crc32c_hw_1(~acc, p[done:], n - done)
	}
	return acc
}
