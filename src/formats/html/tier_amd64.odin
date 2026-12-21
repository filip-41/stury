#+build amd64
package html

import "stury:lib/base/kernel"

// x86-64 `.V3` AVX2 64-byte bulk scan for the HTML5 tokenizer.

when !kernel.NO_SIMD {
	@(private, require_results, enable_target_feature = kernel.FEATURES[.V3])
	stop_at_v3 :: #force_no_inline proc "contextless" (p, end: [^]u8, table: kernel.Nibble_Table) -> [^]u8 #no_bounds_check {
		return stop_loop(p, end, table, .V3)
	}
}
