package kernel

import "base:intrinsics"
import "core:simd"

when ODIN_ENDIAN != .Little {
	#panic("kernel requires little-endian")
}

// Four 16-byte vectors so blocks cross x86 tier boundaries in the same registers.
Block :: [4]#simd[16]u8

@(private)
V :: #simd[16]u8
@(private)
W :: #simd[64]u8
@(private)
IS_WASM :: ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32
// Scalar fallback targets (everything except amd64, arm64, and Wasm simd128).
NO_SIMD :: !(ODIN_ARCH == .amd64 || ODIN_ARCH == .arm64 || (IS_WASM && intrinsics.has_target_feature("simd128")))
// Carry-less multiply on the floor tier: always on Apple Silicon, or arm64 with `+aes`.
@(private)
PMULL :: ODIN_ARCH == .arm64 && (ODIN_OS == .Darwin || intrinsics.has_target_feature("aes"))

@(require_results)
eq :: #force_inline proc "contextless" (b: Block, c: u8) -> Block {
	// Per-register on arm64 (64-lane form hurts walk inlining) and Wasm (folds into i8x16.bitmask).
	when ODIN_ARCH == .arm64 || IS_WASM {
		k := V(c)
		return {simd.lanes_eq(b[0], k), simd.lanes_eq(b[1], k), simd.lanes_eq(b[2], k), simd.lanes_eq(b[3], k)}
	} else {
		return transmute(Block)simd.lanes_eq(transmute(W)b, W(c))
	}
}

@(require_results)
below :: #force_inline proc "contextless" (b: Block, c: u8) -> Block {
	// Per-register on Wasm so i8x16.lt_u folds straight into i8x16.bitmask.
	when IS_WASM {
		k := V(c)
		return {simd.lanes_lt(b[0], k), simd.lanes_lt(b[1], k), simd.lanes_lt(b[2], k), simd.lanes_lt(b[3], k)}
	} else {
		return transmute(Block)simd.lanes_lt(transmute(W)b, W(c))
	}
}

@(require_results)
either :: #force_inline proc "contextless" (a, b: Block) -> Block {
	return transmute(Block)simd.bit_or(transmute(W)a, transmute(W)b)
}

@(require_results)
is_ascii :: #force_inline proc "contextless" (b: Block) -> bool {
	when ODIN_ARCH == .amd64 {
		// OR halves into one 32-byte pmovmskb; 64-lane extract_msbs splits into four masks.
		h := transmute([2]#simd[32]u8)b
		return transmute(u32)simd.extract_msbs(simd.bit_or(h[0], h[1])) == 0
	} else {
		// Reduce to 16 bytes; LLVM miscompiles 32-lane extract_msbs on Wasm.
		return is_ascii16(simd.bit_or(simd.bit_or(b[0], b[1]), simd.bit_or(b[2], b[3])))
	}
}

// Checks bit 7 (>= 0x80) of every lane; low bits are ignored.
@(require_results)
any_lane :: #force_inline proc "contextless" (m: Block) -> bool {
	return !is_ascii(m)
}

// Checks bit 7 (>= 0x80) of every lane; low bits are ignored.
@(require_results)
any_lane16 :: #force_inline proc "contextless" (m: V) -> bool {
	return !is_ascii16(m)
}

// LIVE_LANES[64 - n:] starts with n bytes of 0xFF followed by zeros.
@(private = "file", rodata)
LIVE_LANES := [128]u8{0 ..< 64 = 0xFF, 64 ..< 128 = 0}

// First `n` lanes 0xFF, rest 0 (0 <= n <= 16).
@(require_results)
live16 :: #force_inline proc "contextless" (n: int) -> V #no_bounds_check {
	return load16(raw_data(LIVE_LANES[64 - n:]))
}

// True when ASan is active either natively (`-sanitize:address`) or via IR-level fuzzing (`-define:STURY_ASAN=true`).
ASAN :: .Address in ODIN_SANITIZER_FLAGS || #config(STURY_ASAN, false)
SANITIZED :: ODIN_SANITIZER_FLAGS != {} || #config(STURY_ASAN, false)

// Stays inside `p`'s 4 KiB page; off under sanitizers.
@(private = "file", require_results)
over_read :: #force_inline proc "contextless" (p: [^]u8, $size: uintptr) -> bool where size > 0, size <= 4096 {
	when SANITIZED {
		return false
	} else {
		return p != nil && uintptr(p) & 4095 <= 4096 - size
	}
}

// Page-safe 16-byte over-read for 0 < n < 16; lanes past `n` are garbage and masked by `live`.
@(require_results)
head16 :: #force_inline proc "contextless" (src: [^]u8, n: int) -> (v, live: V, ok: bool) {
	if !over_read(src, 16) {
		return
	}
	return load16(src), live16(n), true
}

// Zero-padded 64-byte tail load (0 <= lo < len(src), len(src) - lo < 64).
@(require_results)
load_padded :: #force_inline proc "contextless" (src: []u8, lo: int) -> Block #no_bounds_check {
	n := len(src) - lo
	p := raw_data(src)[lo:]
	if over_read(p, 64) {
		return transmute(Block)simd.bit_and(transmute(W)load(p), transmute(W)load(raw_data(LIVE_LANES[64 - n:])))
	}
	buf: [64]u8
	intrinsics.mem_copy_non_overlapping(&buf, p, n)
	return load(raw_data(buf[:]))
}

// 64 bytes from `src[lo:]`, zero-padded past end (0 <= lo < len(src)).
@(require_results)
load_block :: #force_inline proc "contextless" (src: []u8, lo: int) -> Block {
	// Merge as one 64-lane vector to avoid extra register moves on x86 and Wasm.
	w := transmute(W)load(raw_data(src)[lo:]) if len(src) - lo >= 64 else transmute(W)load_padded(src, lo)
	return transmute(Block)w
}

// Unaligned loads/stores; callers guarantee the bytes at `p` are readable/writable.

SWAR_ONES :: u64(0x0101_0101_0101_0101)
SWAR_HIGH :: u64(0x8080_8080_8080_8080)

// Non-zero when any byte in `w` is 0x00 (bitwise-OR-able across checks).
@(require_results)
swar_has_zero :: #force_inline proc "contextless" (w: u64) -> u64 {
	return (w - SWAR_ONES) &~ w & SWAR_HIGH
}

@(require_results)
swar_has_byte :: #force_inline proc "contextless" (w: u64, c: u8) -> bool {
	return swar_has_zero(w ~ (SWAR_ONES * u64(c))) != 0
}

// True when any byte in `w` is strictly less than `limit` (`limit <= 128`).
@(require_results)
swar_has_less :: #force_inline proc "contextless" (w: u64, limit: u8) -> bool {
	return (w - (SWAR_ONES * u64(limit))) &~ w & SWAR_HIGH != 0
}

@(require_results)
load16 :: #force_inline proc "contextless" (p: [^]u8) -> V {
	return intrinsics.unaligned_load((^V)(p))
}

@(require_results)
load32 :: #force_inline proc "contextless" (p: [^]u8) -> #simd[32]u8 {
	return intrinsics.unaligned_load((^#simd[32]u8)(p))
}

@(require_results)
load8 :: #force_inline proc "contextless" (p: [^]u8) -> u64 {
	return u64(intrinsics.unaligned_load((^u64le)(p)))
}

// Loads `n` (`0 < n < 16`) bytes within `src[:n]` and pads remaining lanes with bytes of `PAD` (0 = zero-pad). Little-endian only.
@(require_results)
short_block16 :: #force_inline proc "contextless" (src: [^]u8, n: int, $PAD: u64) -> V #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("kernel.short_block16 requires little-endian")
	}
	low, high := PAD, PAD
	switch {
	case n > 8:
		low = load8(src)
		last := load8(src[n - 8:]) >> (8 * u64(16 - n))
		when PAD != 0 { high = last | PAD << (8 * u64(n - 8)) } else { high = last }
	case n == 8:
		low = load8(src)
	case n >= 4:
		v := u64(intrinsics.unaligned_load((^u32le)(src))) | u64(intrinsics.unaligned_load((^u32le)(src[n - 4:]))) << (8 * u64(n - 4))
		when PAD != 0 { low = v | PAD << (8 * u64(n)) } else { low = v }
	case n > 0:
		mid := n / 2
		v := u64(src[0]) | u64(src[mid]) << (8 * u64(mid)) | u64(src[n - 1]) << (8 * u64(n - 1))
		when PAD != 0 { low = v | PAD << (8 * u64(n)) } else { low = v }
	}
	return transmute(V)[2]u64{low, high}
}

store16 :: #force_inline proc "contextless" (p: [^]u8, v: V) {
	intrinsics.unaligned_store((^V)(p), v)
}

// Non-overlapping copy using overlapping head/tail loads for <= 32 bytes.
copy_short :: #force_inline proc "contextless" (dst, src: [^]u8, n: int) {
	switch {
	case n > 32:
		intrinsics.mem_copy_non_overlapping(dst, src, n)
	case n >= 16:
		when !NO_SIMD {
			a := load16(src)
			b := load16(src[n - 16:])
			store16(dst, a)
			store16(dst[n - 16:], b)
		} else {
			a := intrinsics.unaligned_load((^u64)(src))
			b := intrinsics.unaligned_load((^u64)(src[8:]))
			c := intrinsics.unaligned_load((^u64)(src[n - 16:]))
			d := intrinsics.unaligned_load((^u64)(src[n - 8:]))
			intrinsics.unaligned_store((^u64)(dst), a)
			intrinsics.unaligned_store((^u64)(dst[8:]), b)
			intrinsics.unaligned_store((^u64)(dst[n - 16:]), c)
			intrinsics.unaligned_store((^u64)(dst[n - 8:]), d)
		}
	case n >= 8:
		a := intrinsics.unaligned_load((^u64)(src))
		b := intrinsics.unaligned_load((^u64)(src[n - 8:]))
		intrinsics.unaligned_store((^u64)(dst), a)
		intrinsics.unaligned_store((^u64)(dst[n - 8:]), b)
	case n >= 4:
		a := intrinsics.unaligned_load((^u32)(src))
		b := intrinsics.unaligned_load((^u32)(src[n - 4:]))
		intrinsics.unaligned_store((^u32)(dst), a)
		intrinsics.unaligned_store((^u32)(dst[n - 4:]), b)
	case n >= 2:
		a := intrinsics.unaligned_load((^u16)(src))
		b := src[n - 1]
		intrinsics.unaligned_store((^u16)(dst), a)
		dst[n - 1] = b
	case n > 0:
		dst[0] = src[0]
	}
}

// 0xFF where lane < 0x20, >= 0x80, or 0x7F when `del` is true.
@(require_results)
control_or_high :: #force_inline proc "contextless" (v: #simd[$N]u8, $del: bool) -> #simd[N]u8 {
	I :: #simd[N]i8
	when del {
		return simd.lanes_lt(transmute(I)(v + 1), I(0x21))
	} else {
		return simd.lanes_lt(transmute(I)v, I(0x20))
	}
}

// Classifies bytes into up to 8 bit-sets via `lo[b & 15] & hi[b >> 4]`.
Nibble_Table :: struct {
	lo, hi: V,
}
#assert(size_of(Nibble_Table) == 32)

// On amd64, callers need `@(enable_target_feature = FEATURES[T])` so `lookup` inlines.
@(require_results)
classes :: #force_inline proc "contextless" ($T: Tier, b: Block, t: Nibble_Table) -> Block {
	N :: VECTOR_BYTES[T]
	U :: #simd[N]u8
	w := transmute([64 / N]U)b
	c: [64 / N]U
	#unroll for i in 0 ..< 64 / N {
		c[i] = simd.bit_and(lookup(T, t.lo, simd.bit_and(w[i], U(0x0f))), lookup(T, t.hi, simd.shr(w[i], U(4))))
	}
	return transmute(Block)c
}

@(require_results)
has :: #force_inline proc "contextless" (c: Block, bits: u8) -> Block {
	// 64-lane form lets amd64 .V3 emit two 32-byte ops; per-register on arm64/Wasm folds into bitmask.
	when ODIN_ARCH == .amd64 {
		return transmute(Block)simd.lanes_ne(simd.bit_and(transmute(W)c, W(bits)), W(0))
	} else {
		b, z := V(bits), V(0)
		return {
			simd.lanes_ne(simd.bit_and(c[0], b), z),
			simd.lanes_ne(simd.bit_and(c[1], b), z),
			simd.lanes_ne(simd.bit_and(c[2], b), z),
			simd.lanes_ne(simd.bit_and(c[3], b), z),
		}
	}
}
