#+build !amd64
// `simd` is used only inside generic `lookup`, which `-vet-unused-imports` does not trace.
#+vet !unused-imports
package kernel

import "core:simd"

// Single execution tier for non-x86 targets (NEON on arm64, SIMD128 on Wasm, scalar elsewhere).
Tier :: enum u8 {
	Base,
}

@(private)
PMULL_FEATURES :: "neon,aes"

FEATURES :: [Tier]string {
	.Base = PMULL_FEATURES when PMULL else "",
}

@(private)
VECTOR_BYTES :: [Tier]int {
	.Base = 16,
}

@(require_results)
tier :: #force_inline proc "contextless" () -> Tier {
	return .Base
}

// Shuffles `t` by `i`, for indices below 16 (arm64 `tbl` and Wasm `i8x16.swizzle` give 0 past 15).
// `NO_SIMD` targets (all but amd64, arm64 and Wasm simd128) index lanes directly rather than
// expanding LLVM's scalarized swizzle.
@(private, require_results)
lookup :: #force_inline proc "contextless" ($T: Tier, t, i: V) -> V {
	when NO_SIMD {
		table := transmute([16]u8)t
		index := transmute([16]u8)i
		r: [16]u8
		#unroll for j in 0 ..< 16 {
			r[j] = table[index[j] & 15]
		}
		return transmute(V)r
	} else {
		return simd.runtime_swizzle(t, i)
	}
}

@(private, require_results)
scan :: #force_inline proc "contextless" (src: []u8, c: u8, $OP: Scan_Op) -> int {
	return scan_op(.Base, src, c, OP)
}

// Returns the index of the first byte in `src` belonging to `t`, or -1.
@(require_results)
index_set :: #force_inline proc "contextless" (src: []u8, t: Byte_Set) -> int {
	return set_loop(.Base, src, t)
}

@(private, require_results)
scan_bytes :: #force_inline proc "contextless" (haystack, needle: []u8) -> int {
	return index_bytes_loop(haystack, needle, true)
}
