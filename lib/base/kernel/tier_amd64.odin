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

// Individual x86-64 ISA capabilities queried via `caps()`.
Cap :: enum u8 {
	Ssse3,
	Sse41,
	Sse42,
	Popcnt,
	Pclmul,
	Avx,
	Avx2,
	Bmi1,
	Bmi2,
	Avx512f,
	Avx512bw,
	Avx512vl,
	Avx512_Vbmi2,
	Vpclmul,
}

Caps :: bit_set[Cap; u32]
#assert(size_of(Caps) == 4)
#assert(len(Cap) <= 30)

@(private = "file")
TIER_CAPS :: [Tier]Caps {
	.V2 = {.Ssse3, .Sse41, .Sse42, .Popcnt},
	.V3 = {.Ssse3, .Sse41, .Sse42, .Popcnt, .Pclmul, .Avx, .Avx2, .Bmi1, .Bmi2},
}

// Bit 31 marks an initialized cache (0 = unset), and bit 30 caches `tier() == .V3`.
@(private = "file")
CAPS_CACHED :: u32(1 << 31)
@(private = "file")
CAPS_V3 :: u32(1 << 30)

@(private = "file")
FORCED :: #config(TIER, -1)
#assert(FORCED >= -1 && FORCED < len(Tier), "-define:TIER names no tier")

// Atomic cache: 0 until probed, then `CAPS_CACHED | CAPS_V3 (if V3) | Caps bits`.
@(private = "file")
cached_caps: u32

// Returns the highest supported tier, or `Tier(TIER)` when `-define:TIER` is set.
// Cached atomically after the first CPUID/`xgetbv(0)` probe.
@(require_results)
tier :: #force_inline proc "contextless" () -> Tier {
	when FORCED >= 0 {
		return Tier(FORCED)
	}
	raw := intrinsics.atomic_load_explicit(&cached_caps, .Relaxed)
	if intrinsics.unlikely(raw == 0) {
		raw = detect_caps()
	}
	return .V3 if raw & CAPS_V3 != 0 else .V2
}

// Returns supported CPU and OS capabilities, or `TIER_CAPS[TIER]` when `-define:TIER` is set.
// Cached atomically after the first CPUID/`xgetbv(0)` probe.
@(require_results)
caps :: #force_inline proc "contextless" () -> Caps {
	when FORCED >= 0 {
		return TIER_CAPS[Tier(FORCED)]
	}
	raw := intrinsics.atomic_load_explicit(&cached_caps, .Relaxed)
	if intrinsics.unlikely(raw == 0) {
		raw = detect_caps()
	}
	return transmute(Caps)(raw &~ (CAPS_CACHED | CAPS_V3))
}

@(private = "file", require_results)
cap_if :: #force_inline proc "contextless" (reg: u32, $BIT: uint, c: Cap) -> Caps {
	return {c} if reg & (1 << BIT) != 0 else {}
}

// Probes CPUID and `xgetbv(0)` once, stores the result in `cached_caps`, and returns it.
@(private = "file", require_results)
detect_caps :: #force_no_inline proc "contextless" () -> u32 {
	detected: Caps
	max_id, _, _, _ := intrinsics.x86_cpuid(0, 0)
	if max_id >= 1 {
		_, _, ecx1, _ := intrinsics.x86_cpuid(1, 0)
		detected += cap_if(ecx1, 1, .Pclmul) + cap_if(ecx1, 9, .Ssse3) + cap_if(ecx1, 19, .Sse41) + cap_if(ecx1, 20, .Sse42) + cap_if(ecx1, 23, .Popcnt)
		// Require both XSAVE (26) and OSXSAVE (27) before `xgetbv(0)` to avoid trapping on partial hypervisors.
		XSAVE_OSXSAVE :: u32(1 << 26 | 1 << 27)
		ymm_os, zmm_os := false, false
		if ecx1 & XSAVE_OSXSAVE == XSAVE_OSXSAVE {
			xcr0, _ := intrinsics.x86_xgetbv(0)
			ymm_os = (xcr0 & 0x6) == 0x6
			zmm_os = (xcr0 & 0xE6) == 0xE6
		}
		if ymm_os {
			detected += cap_if(ecx1, 28, .Avx)
		}
		if max_id >= 7 {
			_, ebx7, ecx7, _ := intrinsics.x86_cpuid(7, 0)
			detected += cap_if(ebx7, 3, .Bmi1) + cap_if(ebx7, 8, .Bmi2)
			if .Avx in detected {
				detected += cap_if(ebx7, 5, .Avx2) + cap_if(ecx7, 10, .Vpclmul)
				if zmm_os && ebx7 & (1 << 16) != 0 {
					detected += {.Avx512f} + cap_if(ebx7, 30, .Avx512bw) + cap_if(ebx7, 31, .Avx512vl) + cap_if(ecx7, 6, .Avx512_Vbmi2)
				}
			}
		}
	}
	raw := transmute(u32)detected | CAPS_CACHED | (CAPS_V3 if TIER_CAPS[.V3] <= detected else 0)
	intrinsics.atomic_store_explicit(&cached_caps, raw, .Relaxed)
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
