package kernel

import "base:intrinsics"
import "core:simd"

// Format-neutral SIMD primitives: 64-byte blocks, u64 bitmasks, byte classification, and whole-slice scans.
// Format walks use 16-byte operations on all targets, and bulk loops may dispatch to a wider tier on x86-64.

// 64 bytes or 64 lane masks (0x00 or 0xFF), stored as four 16-byte vectors so blocks cross tier boundaries
// in the same registers.
Block :: [4]#simd[16]u8

@(private)
V :: #simd[16]u8
@(private)
W :: #simd[64]u8
@(private)
IS_WASM :: ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32
// Targets whose scans take byte loops: all but amd64, arm64 and Wasm simd128.
NO_SIMD :: !(ODIN_ARCH == .amd64 || ODIN_ARCH == .arm64 || (IS_WASM && intrinsics.has_target_feature("simd128")))

// Returns 0xFF in each lane of `b` equal to `c`.
@(require_results)
eq :: #force_inline proc "contextless" (b: Block, c: u8) -> Block {
	// Per-register on arm64 (64-lane form hurts walk inlining) and Wasm (folds i8x16.eq into i8x16.bitmask).
	when ODIN_ARCH == .arm64 || IS_WASM {
		k := V(c)
		return {simd.lanes_eq(b[0], k), simd.lanes_eq(b[1], k), simd.lanes_eq(b[2], k), simd.lanes_eq(b[3], k)}
	} else {
		return transmute(Block)simd.lanes_eq(transmute(W)b, W(c))
	}
}

// Returns 0xFF in each lane of `b` strictly below `c`.
@(require_results)
below :: #force_inline proc "contextless" (b: Block, c: u8) -> Block {
	// Per-register on Wasm so i8x16.lt_u folds straight into i8x16.bitmask without i8x16.lt_s.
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
		// OR halves into one 32-byte pmovmskb, as 64-lane extract_msbs emits four masks joined in GPRs.
		h := transmute([2]#simd[32]u8)b
		return transmute(u32)simd.extract_msbs(simd.bit_or(h[0], h[1])) == 0
	} else {
		// Reduce to 16 bytes (LLVM miscompiles 32-lane extract_msbs on Wasm).
		return is_ascii16(simd.bit_or(simd.bit_or(b[0], b[1]), simd.bit_or(b[2], b[3])))
	}
}

// Returns true if any lane of `m` (0x00 or 0xFF) is set.
@(require_results)
any_lane :: #force_inline proc "contextless" (m: Block) -> bool {
	return !is_ascii(m)
}

@(require_results)
any_lane16 :: #force_inline proc "contextless" (m: V) -> bool {
	return !is_ascii16(m)
}

// Sliding mask window: LIVE_LANES[64 - n:] starts with n bytes of 0xFF followed by zeros.
@(private = "file", rodata)
LIVE_LANES := [128]u8{0 ..< 64 = 0xFF, 64 ..< 128 = 0}

// Returns a 16-byte mask with the first `n` lanes set to 0xFF (0 <= n <= 16).
// `#no_bounds_check` relies on `64 - n` staying within `LIVE_LANES`.
@(require_results)
live16 :: #force_inline proc "contextless" (n: int) -> V #no_bounds_check {
	return load16(raw_data(LIVE_LANES[64 - n:]))
}

// Reports whether reading `size` bytes at `p` stays within `p`'s 4 KiB page (always false under sanitizers).
@(private = "file", require_results)
over_read :: #force_inline proc "contextless" (p: [^]u8, $size: uintptr) -> bool where size > 0, size <= 4096 {
	when ODIN_SANITIZER_FLAGS != {} {
		return false
	} else {
		return p != nil && uintptr(p) & 4095 <= 4096 - size
	}
}

// Loads 16 bytes at `src` with a mask for its first `n` lanes (0 < n < 16), or `ok = false` if over-reading
// could cross a page boundary. Lanes past `n` hold whatever follows in memory.
@(require_results)
head16 :: #force_inline proc "contextless" (src: [^]u8, n: int) -> (v, live: V, ok: bool) {
	if !over_read(src, 16) {
		return
	}
	return load16(src), live16(n), true
}

// Loads `src[lo:]` zero-padded to 64 bytes (0 <= lo < len(src), len(src) - lo < 64).
// Uses a masked page-safe over-read when possible, otherwise copies into a zeroed stack buffer.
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

// Loads 64 bytes from `src[lo:]`, zero-padding past `len(src)` (0 <= lo < len(src)).
@(require_results)
load_block :: #force_inline proc "contextless" (src: []u8, lo: int) -> Block {
	// Merge through one 64-lane vector so x86 and Wasm avoid extra register moves/spills.
	w := transmute(W)load(raw_data(src)[lo:]) if len(src) - lo >= 64 else transmute(W)load_padded(src, lo)
	return transmute(Block)w
}

// Loads 16 unaligned bytes from `p` (caller guarantees 16 readable bytes).
@(require_results)
load16 :: #force_inline proc "contextless" (p: [^]u8) -> V {
	return intrinsics.unaligned_load((^V)(p))
}

// Loads 32 unaligned bytes from `p` (caller guarantees 32 readable bytes).
@(require_results)
load32 :: #force_inline proc "contextless" (p: [^]u8) -> #simd[32]u8 {
	return intrinsics.unaligned_load((^#simd[32]u8)(p))
}

// Loads 8 unaligned bytes from `p` as a little-endian u64 (caller guarantees 8 readable bytes).
@(require_results)
load8 :: #force_inline proc "contextless" (p: [^]u8) -> u64 {
	return u64(intrinsics.unaligned_load((^u64le)(p)))
}

// Stores 16 unaligned bytes to `p` (caller guarantees 16 writable bytes).
store16 :: #force_inline proc "contextless" (p: [^]u8, v: V) {
	intrinsics.unaligned_store((^V)(p), v)
}

// Copies `n` non-overlapping bytes from `src` to `dst` (`n >= 0`), using overlapping head/tail loads for <= 32 bytes.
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

// Returns 0xFF in lanes holding control bytes (< 0x20), bytes >= 0x80, and 0x7F when `del` is true.
@(require_results)
control_or_high16 :: #force_inline proc "contextless" (v: V, $del: bool) -> V {
	I :: #simd[16]i8
	when del {
		return simd.lanes_lt(transmute(I)(v + 1), I(0x21))
	} else {
		return simd.lanes_lt(transmute(I)v, I(0x20))
	}
}

// Returns 0xFF in lanes of a 32-byte vector holding control bytes (< 0x20), bytes >= 0x80, and 0x7F when `del` is true.
@(require_results)
control_or_high32 :: #force_inline proc "contextless" (v: #simd[32]u8, $del: bool) -> #simd[32]u8 {
	I :: #simd[32]i8
	when del {
		return simd.lanes_lt(transmute(I)(v + 1), I(0x21))
	} else {
		return simd.lanes_lt(transmute(I)v, I(0x20))
	}
}

// Two 16-byte lookup tables classifying bytes into up to 8 bit-sets via `lo[b & 15] & hi[b >> 4]`.
// Exact as long as all distinct non-empty (set, low-nibble-subset) buckets fit in 8 bits.
Nibble_Table :: struct {
	lo, hi: V,
}
#assert(size_of(Nibble_Table) == 32)

// Classifies each byte of `b` using `t`, one tier-width register at a time.
// On amd64, callers must carry `@(enable_target_feature = FEATURES[T])` so `lookup` inlines as `pshufb`/`vpshufb`.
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

// Returns 0xFF in each lane of `c` sharing at least one bit with `bits`.
@(require_results)
has :: #force_inline proc "contextless" (c: Block, bits: u8) -> Block {
	// 64-lane form lets amd64 `.V3` emit two 32-byte AVX2 ops; per-register on arm64 and Wasm (folds into bitmask).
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
