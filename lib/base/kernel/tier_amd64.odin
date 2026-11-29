#+build amd64
package kernel

import "base:intrinsics"
import "core:simd"
import "core:simd/x86"

// x86-64 execution tiers: `.V2` is the x86-64-v2 floor (SSE4.2, 16-byte registers, used by all walks),
// `.V3` adds AVX2/BMI2/PCLMULQDQ (32-byte registers) for bulk loops. Callers wrap each bulk loop in one
// `#force_no_inline` procedure per tier carrying `FEATURES[T]` and dispatch via `tier()`.
Tier :: enum u8 {
	V2,
	V3,
}

// Target features for `@(enable_target_feature)`. `-slow-unaligned-mem-32` stops LLVM from splitting 32-byte loads.
FEATURES :: [Tier]string {
	.V2 = "ssse3,sse4.1,sse4.2,popcnt",
	.V3 = "avx,avx2,bmi,bmi2,popcnt,pclmul,-slow-unaligned-mem-32",
}

@(private)
VECTOR_BYTES :: [Tier]int {
	.V2 = 16,
	.V3 = 32,
}

@(private = "file")
FORCED :: #config(TIER, -1)
#assert(FORCED >= -1 && FORCED < len(Tier), "-define:TIER names no tier")

// Atomic cache: 0 until probed, then `u8(tier) + 1` (1 = `.V2`, 2 = `.V3`).
@(private = "file")
cached_tier: u8

// Returns the highest supported tier, or `Tier(TIER)` when `-define:TIER` is set.
// Cached atomically after the first CPUID/`xgetbv(0)` probe.
@(require_results)
tier :: #force_inline proc "contextless" () -> Tier {
	when FORCED >= 0 {
		return Tier(FORCED)
	}
	raw := intrinsics.atomic_load_explicit(&cached_tier, .Relaxed)
	if intrinsics.unlikely(raw == 0) {
		raw = detect_tier()
	}
	return Tier(raw - 1)
}

// Probes CPUID and `xgetbv(0)` once for `.V3` support, caches `u8(tier) + 1` in `cached_tier`, and returns it.
@(private = "file", require_results)
detect_tier :: #force_no_inline proc "contextless" () -> u8 {
	// Leaf 1 ECX: PCLMUL (1), SSSE3 (9), SSE4.1 (19), SSE4.2 (20), POPCNT (23), XSAVE (26), OSXSAVE (27), AVX (28).
	// Requiring both XSAVE and OSXSAVE before `xgetbv(0)` avoids trapping on partial hypervisors.
	ECX1_V3 :: u32(1 << 1 | 1 << 9 | 1 << 19 | 1 << 20 | 1 << 23 | 1 << 26 | 1 << 27 | 1 << 28)
	// Leaf 7 EBX: BMI1 (3), AVX2 (5), BMI2 (8).
	EBX7_V3 :: u32(1 << 3 | 1 << 5 | 1 << 8)
	raw := u8(Tier.V2) + 1
	max_id, _, _, _ := intrinsics.x86_cpuid(0, 0)
	if max_id >= 7 {
		_, _, ecx1, _ := intrinsics.x86_cpuid(1, 0)
		if ecx1 & ECX1_V3 == ECX1_V3 {
			xcr0, _ := intrinsics.x86_xgetbv(0)
			if xcr0 & 0x6 == 0x6 {
				_, ebx7, _, _ := intrinsics.x86_cpuid(7, 0)
				if ebx7 & EBX7_V3 == EBX7_V3 {
					raw = u8(Tier.V3) + 1
				}
			}
		}
	}
	intrinsics.atomic_store_explicit(&cached_tier, raw, .Relaxed)
	return raw
}

@(private = "file")
H :: #simd[32]u8

// Shuffles `t` by `i & 15`. Lanes with `i >= 0x80` zero out (`pshufb`/`vpshufb`, relied on by `ws_other`).
// Callers must carry `FEATURES[T]` (or the x86-64-v2 floor for `.V2`).
@(private, require_results)
lookup :: #force_inline proc "contextless" ($T: Tier, t: V, i: #simd[VECTOR_BYTES[T]]u8) -> #simd[VECTOR_BYTES[T]]u8 {
	when T == .V3 {
		return transmute(H)lookup_v3(t, transmute([2]V)i)
	} else {
		return lookup_v2(t, i)
	}
}

// Concrete feature-boundary shims passing 16-byte vectors so non-inlined `-o:none` calls share the same ABI.
@(private = "file", require_results, enable_target_feature = FEATURES[.V2])
lookup_v2 :: proc "contextless" (t, i: V) -> V {
	return transmute(V)x86._mm_shuffle_epi8(transmute(x86.__m128i)t, transmute(x86.__m128i)i)
}

@(private = "file", require_results, enable_target_feature = FEATURES[.V3])
lookup_v3 :: proc "contextless" (t: V, i: [2]V) -> [2]V {
	return transmute([2]V)x86._mm256_shuffle_epi8(transmute(x86.__m256i)[2]V{t, t}, transmute(x86.__m256i)i)
}

// Carry-less multiply by ~0 for `.V3` `prefix_xor`. `"avx,pclmul"` keeps out-of-line builds VEX-encoded.
@(private, require_results, enable_target_feature = "avx,pclmul")
clmul_prefix_xor :: proc "contextless" (x: u64) -> u64 {
	p := x86._mm_clmulepi64_si128(x86.__m128i{i64(x), 0}, x86.__m128i{-1, -1}, 0)
	return u64(simd.extract(p, 0))
}

// Dispatches `scan_op` to the active tier. Inputs under 64 bytes stay inline on the x86-64-v2 floor.
@(private, require_results)
scan :: #force_inline proc "contextless" (src: []u8, c: u8, $OP: Scan_Op) -> int {
	if len(src) < 64 {
		return scan_op(.V2, src, c, OP)
	}
	if tier() == .V3 {
		return scan_v3(src, c, OP)
	}
	return scan_v2(src, c, OP)
}

@(private = "file", enable_target_feature = FEATURES[.V2])
scan_v2 :: #force_no_inline proc "contextless" (src: []u8, c: u8, $OP: Scan_Op) -> int {
	return scan_op(.V2, src, c, OP)
}

@(private = "file", enable_target_feature = FEATURES[.V3])
scan_v3 :: #force_no_inline proc "contextless" (src: []u8, c: u8, $OP: Scan_Op) -> int {
	return scan_op(.V3, src, c, OP)
}

// Returns the index of the first byte in `src` belonging to `t`, or -1.
// Inputs under 64 bytes stay inline on the x86-64-v2 floor.
@(require_results)
index_set :: #force_inline proc "contextless" (src: []u8, t: Byte_Set) -> int {
	if len(src) < 64 {
		return set_loop(.V2, src, t)
	}
	if tier() == .V3 {
		return set_v3(src, t)
	}
	return set_v2(src, t)
}

@(private = "file", enable_target_feature = FEATURES[.V2])
set_v2 :: #force_no_inline proc "contextless" (src: []u8, t: Byte_Set) -> int {
	return set_loop(.V2, src, t)
}

@(private = "file", enable_target_feature = FEATURES[.V3])
set_v3 :: #force_no_inline proc "contextless" (src: []u8, t: Byte_Set) -> int {
	return set_loop(.V3, src, t)
}

// Dispatches `index_bytes_loop` to the active tier. Short spans (< 64 probe positions) stay inline on the x86-64-v2 floor.
@(private, require_results)
scan_bytes :: #force_inline proc "contextless" (haystack, needle: []u8) -> int {
	if len(haystack) - (len(needle) - 1) < 64 {
		return index_bytes_loop(haystack, needle, false)
	}
	if tier() == .V3 {
		return index_bytes_v3(haystack, needle)
	}
	return index_bytes_v2(haystack, needle)
}

@(private = "file", enable_target_feature = FEATURES[.V2])
index_bytes_v2 :: #force_no_inline proc "contextless" (haystack, needle: []u8) -> int {
	return index_bytes_loop(haystack, needle, true)
}

@(private = "file", enable_target_feature = FEATURES[.V3])
index_bytes_v3 :: #force_no_inline proc "contextless" (haystack, needle: []u8) -> int {
	return index_bytes_loop(haystack, needle, true)
}
