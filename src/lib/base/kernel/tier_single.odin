#+build !amd64
// `simd` is unused when `NO_SIMD` is true, where `lookup` indexes lanes directly.
#+vet !unused-imports
package kernel

import "core:simd"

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

// 16-byte shuffle of `t` by `i`: `0..15` yields `t[i]`, `16..127` is platform-dependent (arm64/Wasm/`NO_SIMD`
// zero; x86 `pshufb` wraps `i & 15`), and `128..255` zeroes on every target.
// Under `NO_SIMD`, direct array indexing avoids LLVM's scalarized swizzle expansion.
@(require_results)
lookup16 :: #force_inline proc "contextless" ($T: Tier, t, i: V) -> V {
	when NO_SIMD {
		table := transmute([16]u8)t
		index := transmute([16]u8)i
		r: [16]u8
		#unroll for j in 0 ..< 16 {
			r[j] = table[index[j]] if index[j] < 16 else 0
		}
		return transmute(V)r
	} else {
		return simd.runtime_swizzle(t, i)
	}
}

@(private, require_results)
lookup :: #force_inline proc "contextless" ($T: Tier, t, i: V) -> V {
	return lookup16(T, t, i)
}

@(private, require_results)
scan :: #force_inline proc "contextless" (src: []u8, c: u8, $OP: Scan_Op) -> int {
	return scan_op(.Base, src, c, OP)
}

@(require_results)
index_set :: proc "contextless" (src: []u8, t: Byte_Set) -> int {
	return set_loop(.Base, src, t)
}

@(private, require_results)
scan_bytes :: #force_inline proc "contextless" (haystack, needle: []u8) -> int {
	return index_bytes_loop(haystack, needle, true)
}
