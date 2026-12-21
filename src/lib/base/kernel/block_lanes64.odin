#+build !arm64
package kernel

import "base:intrinsics"
import "core:simd"

// Caller guarantees 64 readable bytes at `p`.
@(require_results)
load :: #force_inline proc "contextless" (p: [^]u8) -> Block {
	// Load before transmuting; Odin otherwise folds the transmute into an aligned load.
	v := intrinsics.unaligned_load((^W)(p))
	return transmute(Block)v
}

// `m` lanes must be 0x00 or 0xFF.
@(require_results)
pack :: #force_inline proc "contextless" (m: Block) -> u64 {
	// Wasm LLVM cannot widen a 64-lane compare into one i64 bitmask.
	when IS_WASM {
		return u64(pack16(m[0])) | u64(pack16(m[1])) << 16 | u64(pack16(m[2])) << 32 | u64(pack16(m[3])) << 48
	} else {
		return transmute(u64)simd.extract_msbs(transmute(W)m)
	}
}

@(require_results)
pack_n :: #force_inline proc "contextless" (m: [$N]Block) -> (r: [N]u64) where 2 <= N, N <= 4 {
	#unroll for i in 0 ..< N {
		r[i] = pack(m[i])
	}
	return
}

@(require_results)
all_zero :: #force_inline proc "contextless" (v: #simd[$N]u8) -> bool {
	when IS_WASM && !NO_SIMD && N >= 16 && N % 16 == 0 {
		// Lowers to v128.any_true; reduce_or emits a shuffle tree on Wasm.
		parts := transmute([N / 16]V)v
		r := parts[0]
		when N / 16 > 1 {
			#unroll for i in 1 ..< N / 16 {
				r = simd.bit_or(r, parts[i])
			}
		}
		return pack16(simd.lanes_ne(r, V(0))) == 0
	} else {
		// Lowers to ptest on x86-64.
		return simd.reduce_or(v) == 0
	}
}

@(require_results)
is_ascii16 :: #force_inline proc "contextless" (v: V) -> bool {
	when NO_SIMD {
		return simd.reduce_or(v) & 0x80 == 0
	} else {
		return pack16(v) == 0
	}
}

// First set lane in 0x00/0xFF mask `m`, or 16 if none.
@(require_results)
first_lane16 :: #force_inline proc "contextless" (m: V) -> u64 {
	// Bit 16 sentinel makes ctz return 16 when all lanes are 0.
	return u64(intrinsics.count_trailing_zeros(u32(pack16(m)) | 0x1_0000))
}

// Last set lane in 0x00/0xFF mask `m`; caller guarantees at least one lane is set.
@(private, require_results)
last_lane16 :: #force_inline proc "contextless" (m: V) -> u64 {
	return 31 - u64(intrinsics.count_leading_zeros(u32(pack16(m))))
}

// Reads only bit 7 of each lane.
@(private, require_results)
pack16 :: #force_inline proc "contextless" (m: V) -> u16 {
	return transmute(u16)simd.extract_msbs(m)
}
