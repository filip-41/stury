#+build !amd64
#+vet !unused-imports
package html

import "core:simd"
import "stury:lib/base/kernel"

// Non-x86 16-byte SIMD stop probe for NEON (arm64) and Wasm simd128.

when !kernel.NO_SIMD {
	@(private, require_results)
	stop_mask16 :: #force_inline proc "contextless" (v: #simd[16]u8, table: kernel.Nibble_Table) -> #simd[16]u8 {
		V :: #simd[16]u8
		lo := simd.runtime_swizzle(table.lo, simd.bit_and(v, V(0x0f)))
		hi := simd.runtime_swizzle(table.hi, simd.shr(v, V(4)))
		return simd.lanes_ne(simd.bit_and(lo, hi), V(0))
	}
}
