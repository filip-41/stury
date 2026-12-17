#+build arm64
package bstury

import "base:intrinsics"
import "core:simd"
import "core:simd/arm"

@(private, require_results)
crc32c_hw_available :: #force_inline proc "contextless" () -> bool {
	return ODIN_OS == .Darwin || intrinsics.has_target_feature("crc")
}

@(private = "file", require_results)
crc32c_pmull_available :: #force_inline proc "contextless" () -> bool {
	return ODIN_OS == .Darwin || (intrinsics.has_target_feature("crc") && intrinsics.has_target_feature("aes"))
}

// Single-lane hardware CRC-32C over raw state (`~crc`).
@(private = "file", require_results, enable_target_feature = "crc")
crc32c_hw_1 :: proc "contextless" (crc: u32, p: [^]u8, n: int) -> u32 #no_bounds_check {
	c := crc
	i := 0
	for ; i + 8 <= n; i += 8 {
		c = arm.__crc32cd(c, intrinsics.unaligned_load((^u64)(p[i:])))
	}
	for ; i < n; i += 1 {
		c = arm.__crc32cb(c, p[i])
	}
	return c
}

// 4-way 128-bit NEON `pmull` folding (64 B/iter sequential stream), reduced at the end by 8x `crc32cd`.
// Folding constants for Castagnoli reflected polynomial 0x82F63B78 at 512-bit (64 B) stride:
//   K_512_LO = reflect(x^543 mod P) = 0x740EEF02
//   K_512_HI = reflect(x^479 mod P) = 0x9E4ADDF8
@(private = "file", require_results, enable_target_feature = "crc,aes,neon")
crc32c_pmull_4 :: proc "contextless" (p: [^]u8, n: int) -> u32 #no_bounds_check {
	K_LO :: u64(0x740E_EF02)
	K_HI :: u64(0x9E4A_DDF8)
	V2 :: #simd[2]u64

	v0 := intrinsics.unaligned_load((^V2)(p)) ~ V2{0xFFFF_FFFF, 0}
	v1 := intrinsics.unaligned_load((^V2)(p[16:]))
	v2 := intrinsics.unaligned_load((^V2)(p[32:]))
	v3 := intrinsics.unaligned_load((^V2)(p[48:]))

	off := 64
	for off + 64 <= n {
		q := p[off:]
		n0 := intrinsics.unaligned_load((^V2)(q))
		n1 := intrinsics.unaligned_load((^V2)(q[16:]))
		n2 := intrinsics.unaligned_load((^V2)(q[32:]))
		n3 := intrinsics.unaligned_load((^V2)(q[48:]))

		v0 = n0 ~ transmute(V2)arm.vmull_p64(simd.extract(v0, 0), K_LO) ~ transmute(V2)arm.vmull_p64(simd.extract(v0, 1), K_HI)
		v1 = n1 ~ transmute(V2)arm.vmull_p64(simd.extract(v1, 0), K_LO) ~ transmute(V2)arm.vmull_p64(simd.extract(v1, 1), K_HI)
		v2 = n2 ~ transmute(V2)arm.vmull_p64(simd.extract(v2, 0), K_LO) ~ transmute(V2)arm.vmull_p64(simd.extract(v2, 1), K_HI)
		v3 = n3 ~ transmute(V2)arm.vmull_p64(simd.extract(v3, 0), K_LO) ~ transmute(V2)arm.vmull_p64(simd.extract(v3, 1), K_HI)
		off += 64
	}

	c := u32(0)
	c = arm.__crc32cd(c, simd.extract(v0, 0))
	c = arm.__crc32cd(c, simd.extract(v0, 1))
	c = arm.__crc32cd(c, simd.extract(v1, 0))
	c = arm.__crc32cd(c, simd.extract(v1, 1))
	c = arm.__crc32cd(c, simd.extract(v2, 0))
	c = arm.__crc32cd(c, simd.extract(v2, 1))
	c = arm.__crc32cd(c, simd.extract(v3, 0))
	c = arm.__crc32cd(c, simd.extract(v3, 1))
	if off < n {
		c = crc32c_hw_1(c, p[off:], n - off)
	}
	return ~c
}

// 6-way 2x-unrolled fallback when `crc` is present without `aes`/`pmull`.
@(private = "file", enable_target_feature = "crc")
crc32c_hw_6 :: proc "contextless" (p: [^]u8, stripe: int, pairs: int) -> (c: [6]u32) #no_bounds_check {
	p0 := p
	p1 := p[stripe:]
	p2 := p[stripe * 2:]
	p3 := p[stripe * 3:]
	p4 := p[stripe * 4:]
	p5 := p[stripe * 5:]
	a0, a1, a2 := u32(0xFFFF_FFFF), u32(0xFFFF_FFFF), u32(0xFFFF_FFFF)
	a3, a4, a5 := u32(0xFFFF_FFFF), u32(0xFFFF_FFFF), u32(0xFFFF_FFFF)
	off := 0
	for _ in 0 ..< pairs {
		a0 = arm.__crc32cd(a0, intrinsics.unaligned_load((^u64)(p0[off:])))
		a1 = arm.__crc32cd(a1, intrinsics.unaligned_load((^u64)(p1[off:])))
		a2 = arm.__crc32cd(a2, intrinsics.unaligned_load((^u64)(p2[off:])))
		a3 = arm.__crc32cd(a3, intrinsics.unaligned_load((^u64)(p3[off:])))
		a4 = arm.__crc32cd(a4, intrinsics.unaligned_load((^u64)(p4[off:])))
		a5 = arm.__crc32cd(a5, intrinsics.unaligned_load((^u64)(p5[off:])))

		a0 = arm.__crc32cd(a0, intrinsics.unaligned_load((^u64)(p0[off + 8:])))
		a1 = arm.__crc32cd(a1, intrinsics.unaligned_load((^u64)(p1[off + 8:])))
		a2 = arm.__crc32cd(a2, intrinsics.unaligned_load((^u64)(p2[off + 8:])))
		a3 = arm.__crc32cd(a3, intrinsics.unaligned_load((^u64)(p3[off + 8:])))
		a4 = arm.__crc32cd(a4, intrinsics.unaligned_load((^u64)(p4[off + 8:])))
		a5 = arm.__crc32cd(a5, intrinsics.unaligned_load((^u64)(p5[off + 8:])))
		off += 16
	}
	return {~a0, ~a1, ~a2, ~a3, ~a4, ~a5}
}

@(private, require_results)
crc32c_hw :: proc "contextless" (data: []u8) -> u32 #no_bounds_check {
	n := len(data)
	p := raw_data(data)
	if n >= 128 && crc32c_pmull_available() {
		return crc32c_pmull_4(p, n)
	}
	if n < 6144 {
		return ~crc32c_hw_1(0xFFFF_FFFF, p, n)
	}
	pairs := (n / 6) >> 4
	stripe := pairs << 4
	lanes := crc32c_hw_6(p, stripe, pairs)
	op := crc32c_shift_matrix(u64(stripe))
	acc := lanes[0]
	acc = crc32c_combine_with(&op, acc, lanes[1])
	acc = crc32c_combine_with(&op, acc, lanes[2])
	acc = crc32c_combine_with(&op, acc, lanes[3])
	acc = crc32c_combine_with(&op, acc, lanes[4])
	acc = crc32c_combine_with(&op, acc, lanes[5])
	done := stripe * 6
	if done < n {
		return ~crc32c_hw_1(~acc, p[done:], n - done)
	}
	return acc
}
