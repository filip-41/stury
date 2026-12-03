#+build !arm64
package kernel

import "base:intrinsics"
import "core:simd"

when ODIN_ENDIAN != .Little {
	#panic("kernel block ops require little-endian")
}

// Carry-less multiply is only available on the floor tier on arm64.
@(private)
PMULL :: false

// Loads 64 unaligned bytes from `p` (caller guarantees 64 readable bytes).
load :: #force_inline proc "contextless" (p: [^]u8) -> Block {
	// Load into `v` before transmuting: Odin otherwise folds the transmute into an aligned load.
	v := intrinsics.unaligned_load((^W)(p))
	return transmute(Block)v
}

// Packs 64 lane masks (0x00 or 0xFF) into a u64 bitmask.
pack :: #force_inline proc "contextless" (m: Block) -> u64 {
	// Wasm's LLVM backend cannot widen a 64-lane compare into one i64 bitmask, so pack each 16-byte register separately.
	when IS_WASM {
		return u64(transmute(u16)simd.extract_msbs(m[0])) | u64(transmute(u16)simd.extract_msbs(m[1])) << 16 |
			u64(transmute(u16)simd.extract_msbs(m[2])) << 32 | u64(transmute(u16)simd.extract_msbs(m[3])) << 48
	} else {
		return transmute(u64)simd.extract_msbs(transmute(W)m)
	}
}

// Packs 2..4 lane-mask blocks into u64 bitmasks.
pack_n :: #force_inline proc "contextless" (m: [$N]Block) -> (r: [N]u64) where 2 <= N, N <= 4 {
	#unroll for i in 0 ..< N {
		r[i] = pack(m[i])
	}
	return
}

all_zero :: #force_inline proc "contextless" (v: #simd[$N]u8) -> bool {
	when IS_WASM && !NO_SIMD && N >= 16 && N % 16 == 0 {
		// Lowers to v128.any_true on Wasm SIMD128 (reduce_or emits a shuffle tree).
		when N == 16 {
			r := v
		} else {
			parts := transmute([N / 16]V)v
			r := parts[0]
			#unroll for i in 1 ..< N / 16 {
				r = simd.bit_or(r, parts[i])
			}
		}
		return transmute(u16)simd.extract_msbs(simd.lanes_ne(r, V(0))) == 0
	} else {
		// Lowers to ptest on x86-64 and an OR tree on scalar targets.
		return simd.reduce_or(v) == 0
	}
}

is_ascii16 :: #force_inline proc "contextless" (v: V) -> bool {
	when NO_SIMD {
		return simd.reduce_or(v) & 0x80 == 0
	} else {
		return transmute(u16)simd.extract_msbs(v) == 0
	}
}

// Returns the index of the first set lane in `m` (0x00 or 0xFF), or 16 if none.
first_lane16 :: #force_inline proc "contextless" (m: V) -> u64 {
	// Bit 16 acts as a sentinel so count_trailing_zeros returns 16 when all lanes are zero.
	return u64(intrinsics.count_trailing_zeros(u32(transmute(u16)simd.extract_msbs(m)) | 0x1_0000))
}

// Returns the index of the first set lane in 32-byte mask `m` (0x00 or 0xFF), or 32 if none.
first_lane32 :: #force_inline proc "contextless" (m: #simd[32]u8) -> u64 {
	return u64(intrinsics.count_trailing_zeros(transmute(u32)simd.extract_msbs(m)))
}

// Returns the index of the last set lane in `m` (0x00 or 0xFF), which needs at least one set lane.
@(private)
last_lane16 :: #force_inline proc "contextless" (m: V) -> u64 {
	return 31 - u64(intrinsics.count_leading_zeros(u32(transmute(u16)simd.extract_msbs(m))))
}

// Packs 16 lane masks (0x00 or 0xFF) into a u16 bitmask.
@(private)
pack16 :: #force_inline proc "contextless" (m: V) -> u16 {
	return transmute(u16)simd.extract_msbs(m)
}
