#+build arm64
package kernel

import "base:intrinsics"
import "core:simd"
import "core:simd/arm"

// Caller guarantees 64 readable bytes at `p`.
@(require_results)
load :: #force_inline proc "contextless" (p: [^]u8) -> Block {
	return {
		load16(p),
		load16(p[16:]),
		load16(p[32:]),
		load16(p[48:]),
	}
}

// `m` lanes must be 0x00 or 0xFF.
@(require_results)
pack :: #force_inline proc "contextless" (m: Block) -> u64 {
	s := fold(m)
	return (transmute([2]u64)addp(s, s))[0]
}

// Packs 2..4 mask blocks, sharing the final addp across pairs.
@(require_results)
pack_n :: #force_inline proc "contextless" (m: [$N]Block) -> (r: [N]u64) where 2 <= N, N <= 4 {
	ab := transmute([2]u64)addp(fold(m[0]), fold(m[1]))
	r[0], r[1] = ab[0], ab[1]
	when N == 3 {
		r[2] = pack(m[2])
	} else when N == 4 {
		cd := transmute([2]u64)addp(fold(m[2]), fold(m[3]))
		r[2], r[3] = cd[0], cd[1]
	}
	return
}

@(private = "file")
BIT_WEIGHTS :: V{1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128}

// `min` instead of `and` keeps LLVM from folding weights into `has` and breaking `cmtst`.
@(private = "file")
fold :: #force_inline proc "contextless" (m: Block) -> V {
	return addp(
		addp(simd.min(m[0], BIT_WEIGHTS), simd.min(m[1], BIT_WEIGHTS)),
		addp(simd.min(m[2], BIT_WEIGHTS), simd.min(m[3], BIT_WEIGHTS)),
	)
}

@(require_results)
all_zero :: #force_inline proc "contextless" (v: #simd[$N]u8) -> bool {
	return simd.reduce_max(v) == 0
}

@(require_results)
is_ascii16 :: #force_inline proc "contextless" (v: V) -> bool {
	return simd.reduce_max(v) < 0x80
}

// 4 bits per lane via shrn; requires 0x00/0xFF masks (0x80 alone gives wrong bits).
@(private = "file")
narrow16 :: #force_inline proc "contextless" (m: V) -> u64 {
	return transmute(u64)cast(#simd[8]u8)simd.shr(transmute(#simd[8]u16)m, 4)
}

// First set lane in 0x00/0xFF mask `m`, or 16 if none.
@(require_results)
first_lane16 :: #force_inline proc "contextless" (m: V) -> u64 {
	return u64(intrinsics.count_trailing_zeros(narrow16(m))) >> 2
}

// Last set lane in 0x00/0xFF mask `m`; caller guarantees at least one lane is set.
@(private, require_results)
last_lane16 :: #force_inline proc "contextless" (m: V) -> u64 {
	return (63 - u64(intrinsics.count_leading_zeros(narrow16(m)))) >> 2
}

@(private, require_results)
pack16 :: #force_inline proc "contextless" (m: V) -> u16 {
	v := simd.min(m, BIT_WEIGHTS)
	a := addp(v, v)
	b := addp(a, a)
	return (transmute([8]u16)addp(b, b))[0]
}

// Opaque addp: `simd.pairwise_add` lets LLVM rewrite the last round into xtn/uzp2/add.
@(private = "file", default_calling_convention = "none")
foreign _ {
	@(link_name = "llvm.aarch64.neon.addp.v16i8")
	addp :: proc(a, b: V) -> V ---
}

// Only called when `PMULL` is true. Non-#force_inline so Odin accepts the feature boundary;
// callers carrying `FEATURES[.Base]` inline `pmull` at `-o:speed`.
@(private, require_results, enable_target_feature = PMULL_FEATURES)
pmull_prefix_xor :: proc "contextless" (x: u64) -> u64 {
	return u64(arm.vmull_p64(x, ~u64(0)))
}

// 32-byte table shuffle (`lo:hi`); indices >= 32 give 0.
@(private, require_results, enable_target_feature = "neon")
lookup32 :: proc "contextless" (lo, hi, index: V) -> V {
	return arm.vqtbl2q_u8({lo, hi}, index)
}
