#+build arm64
package kernel

import "base:intrinsics"
import "core:simd"
import "core:simd/arm"

when ODIN_ENDIAN != .Little {
	#panic("kernel arm64 block ops require little-endian")
}

// Loads 64 unaligned bytes from `p` (caller guarantees 64 readable bytes).
load :: #force_inline proc "contextless" (p: [^]u8) -> Block {
	return {
		load16(p),
		load16(p[16:]),
		load16(p[32:]),
		load16(p[48:]),
	}
}

// Packs 64 lane masks (0x00 or 0xFF) into a u64 bitmask via three rounds of NEON pairwise adds.
pack :: #force_inline proc "contextless" (m: Block) -> u64 {
	s := fold(m)
	return (transmute([2]u64)addp(s, s))[0]
}

// Packs 2..4 lane-mask blocks, sharing the final pairwise add across pairs.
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

// First two rounds of `pack`. `min` applies the bit weights without letting LLVM merge them into `has`
// (which with `and` breaks `cmtst` into `and` + `cmeq` + `bic`).
@(private = "file")
fold :: #force_inline proc "contextless" (m: Block) -> V {
	return addp(
		addp(simd.min(m[0], BIT_WEIGHTS), simd.min(m[1], BIT_WEIGHTS)),
		addp(simd.min(m[2], BIT_WEIGHTS), simd.min(m[3], BIT_WEIGHTS)),
	)
}

all_zero :: #force_inline proc "contextless" (v: #simd[$N]u8) -> bool {
	return simd.reduce_max(v) == 0
}

is_ascii16 :: #force_inline proc "contextless" (v: V) -> bool {
	return simd.reduce_max(v) < 0x80
}

// Narrows 16 lane masks (0x00 or 0xFF) to 4 bits per lane in a u64. Top-bit-only 0x80 masks are invalid.
@(private = "file")
narrow16 :: #force_inline proc "contextless" (m: V) -> u64 {
	return transmute(u64)cast(#simd[8]u8)simd.shr(transmute(#simd[8]u16)m, 4)
}

// Returns the index of the first set lane in `m` (0x00 or 0xFF), or 16 if none.
first_lane16 :: #force_inline proc "contextless" (m: V) -> u64 {
	return u64(intrinsics.count_trailing_zeros(narrow16(m))) >> 2
}

// Returns the index of the last set lane in `m` (0x00 or 0xFF), which needs at least one set lane.
@(private)
last_lane16 :: #force_inline proc "contextless" (m: V) -> u64 {
	return (63 - u64(intrinsics.count_leading_zeros(narrow16(m)))) >> 2
}

// Packs 16 lane masks (0x00 or 0xFF) into a u16 bitmask via three rounds of NEON pairwise adds.
@(private)
pack16 :: #force_inline proc "contextless" (m: V) -> u16 {
	v := simd.min(m, BIT_WEIGHTS)
	a := addp(v, v)
	b := addp(a, a)
	return (transmute([8]u16)addp(b, b))[0]
}

// NEON intrinsics without direct `core:simd` equivalents:
// - `tbl2`: 32-byte table lookup (used by `lookup32` for `byte_set` and `skip_ws`).
// - `addp`: opaque pairwise add (`simd.pairwise_add` lets LLVM rewrite `pack`'s last round into xtn/uzp2/add, slowing `index_byte`).
@(private = "file", default_calling_convention = "none")
foreign _ {
	@(link_name = "llvm.aarch64.neon.tbl2.v16i8")
	tbl2 :: proc(a, b: #simd[16]i8, index: V) -> #simd[16]i8 ---
	@(link_name = "llvm.aarch64.neon.addp.v16i8")
	addp :: proc(a, b: V) -> V ---
}

// True when carry-less multiply (`pmull`) is available on the floor tier (always on Apple Silicon, or with `+aes`).
@(private)
PMULL :: ODIN_OS == .Darwin || intrinsics.has_target_feature("aes")

// Carry-less multiply by ~0 for `prefix_xor`, only valid when `PMULL` is true.
@(private, enable_target_feature = PMULL_FEATURES)
pmull_prefix_xor :: proc "contextless" (x: u64) -> u64 {
	return u64(arm.vmull_p64(x, ~u64(0)))
}

// Shuffles the 32-byte table `lo:hi` by `index`, giving 0 past 31.
@(private, require_results)
lookup32 :: #force_inline proc "contextless" (lo, hi, index: V) -> V {
	return transmute(V)tbl2(transmute(#simd[16]i8)lo, transmute(#simd[16]i8)hi, index)
}
