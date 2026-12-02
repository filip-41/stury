#+build amd64
package html

import "base:intrinsics"
import "core:simd"
import "core:simd/x86"
import "stury:lib/base/kernel"

// x86-64 `.V2` 16-byte stop probe and `.V3` AVX2 64-byte bulk scan for the HTML5 tokenizer.

when !kernel.NO_SIMD {
	@(private, require_results, enable_target_feature = STATE_FEATURES)
	stop_mask16 :: #force_inline proc "contextless" (v: #simd[16]u8, table: kernel.Nibble_Table) -> #simd[16]u8 {
		V :: #simd[16]u8
		lo := transmute(V)x86._mm_shuffle_epi8(transmute(x86.__m128i)table.lo, transmute(x86.__m128i)simd.bit_and(v, V(0x0f)))
		hi := transmute(V)x86._mm_shuffle_epi8(transmute(x86.__m128i)table.hi, transmute(x86.__m128i)simd.shr(v, V(4)))
		return simd.lanes_ne(simd.bit_and(lo, hi), V(0))
	}

	@(private, require_results, enable_target_feature = kernel.FEATURES[.V3])
	stop_at_v3 :: #force_no_inline proc "contextless" (p, end: [^]u8, table: kernel.Nibble_Table) -> [^]u8 #no_bounds_check {
		q := p
		for {
			live := int(intrinsics.ptr_sub(end, q))
			if live >= 64 {
				m := kernel.pack(kernel.has(kernel.classes(.V3, kernel.load(q), table), 0xFF))
				if m != 0 {
					return q[intrinsics.count_trailing_zeros(m):]
				}
				q = q[64:]
				continue
			}
			if live <= 0 {
				return end
			}
			b := kernel.load_padded(q[:live], 0)
			m := kernel.pack(kernel.has(kernel.classes(.V3, b, table), 0xFF)) & (u64(1) << uint(live) - 1)
			return q[intrinsics.count_trailing_zeros(m):] if m != 0 else end
		}
	}
}
