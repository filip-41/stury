#+build amd64
package engine

import "stury:lib/base/kernel"

// x86-64 `.V3` (AVX2 + BMI2 + PCLMUL) kernels for coarse JSON spine scanning.
// Kept out-of-line with `@(enable_target_feature = kernel.FEATURES[.V3])` so `.V2` stays clean of AVX instructions.

when !kernel.NO_SIMD {
	@(private, enable_target_feature = kernel.FEATURES[.V3])
	spine_quote_run_v3 :: #force_no_inline proc "contextless" (src: []u8) -> Spine_Quotes {
		return spine_quote_run_impl(.V3, src)
	}

	@(private, enable_target_feature = kernel.FEATURES[.V3])
	spine_scan_commas_v3 :: #force_no_inline proc "contextless" (src: []u8, entry_quoted: bool, entry_depth: int) -> (int, u64) {
		return spine_scan_commas_impl(.V3, src, entry_quoted, entry_depth)
	}

	@(private, enable_target_feature = kernel.FEATURES[.V3])
	spine_jsonc_scan_v3 :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
		return spine_jsonc_scan_impl(.V3, src, entry)
	}

	@(private, enable_target_feature = kernel.FEATURES[.V3])
	spine_jsonc_commas_v3 :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
		return spine_jsonc_commas_impl(.V3, src, entry, entry_depth)
	}

	@(private, enable_target_feature = kernel.FEATURES[.V3])
	dsv_scan_csv_seam_v3 :: #force_no_inline proc "contextless" (src: []u8, c: ^Dsv_Seam_Chunk, both: bool) {
		dsv_scan_csv_seam_impl(.V3, src, c, both)
	}
}
