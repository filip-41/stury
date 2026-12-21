// `intrinsics` and `simd` are unused under `NO_SIMD`.
#+vet !unused-imports
package kernel

import "base:intrinsics"
import "core:simd"

// Non-escape bytes right after an odd run of `escape` bits.
// `odd^` must be 0 or 1 and carries an open run across 64-byte blocks.
@(require_results)
escaped :: #force_inline proc "contextless" (escape: u64, odd: ^u64) -> u64 {
	// Borrow across each run flips ODD on every opening escape and the byte it escapes.
	ODD :: u64(0xAAAA_AAAA_AAAA_AAAA)
	prev := odd^
	candidates := escape &~ prev
	opens := ((candidates << 1 | ODD) - candidates) ~ ODD
	odd^ = (opens & escape) >> 63
	return (opens ~ prev) &~ escape
}

// Bit `i` is XOR of bits `0..=i` (marks quoted spans). Callers must carry `FEATURES[T]`.
@(require_results)
prefix_xor :: #force_inline proc "contextless" ($T: Tier, x: u64) -> u64 {
	when T != Tier(0) {
		return clmul_prefix_xor(x)
	} else when PMULL {
		return pmull_prefix_xor(x)
	} else {
		x := x
		x ~= x << 1
		x ~= x << 2
		x ~= x << 4
		x ~= x << 8
		x ~= x << 16
		x ~= x << 32
		return x
	}
}

// Copies clean ASCII bytes `src[:n]` to `p` (caller guarantees `n > 0` and `>= max(n, 16)` writable bytes at `p`).
// Uses 16-byte SIMD chunks when available (with `pad` filling masked tail lanes), falling back to SWAR (`dirty8`,
// little-endian) and byte checks (`dirty_byte`). Returns `n` if clean, or `0` to delegate.
@(require_results)
copy_clean_ascii_inline :: #force_inline proc "contextless" (
	p, src: [^]u8,
	n: int,
	pad: V,
	$dirty16: proc "contextless" (v: V) -> V,
	$dirty8: proc "contextless" (w: u64) -> bool,
	$dirty_byte: proc "contextless" (c: u8) -> bool,
	$EARLY_EXIT: bool,
) -> int #no_bounds_check {
	when !NO_SIMD && ODIN_ENDIAN == .Little {
		if n < 16 {
			v, live, ok := head16(src, n)
			if ok {
				v = simd.select(simd.lanes_ne(live, V(0)), v, pad)
				if !any_lane16(dirty16(v)) {
					store16(p, v)
					return n
				}
				return 0
			}
			if n >= 8 {
				a := intrinsics.unaligned_load((^u64)(src))
				b := intrinsics.unaligned_load((^u64)(src[n - 8:]))
				if !dirty8(a) && !dirty8(b) {
					intrinsics.unaligned_store((^u64)(p), a)
					intrinsics.unaligned_store((^u64)(p[n - 8:]), b)
					return n
				}
				return 0
			}
			for i in 0 ..< n {
				c := src[i]
				if dirty_byte(c) {
					return 0
				}
				p[i] = c
			}
			return n
		}
		if n <= 32 {
			v0 := load16(src)
			v1 := load16(src[n - 16:])
			if !any_lane16(dirty16(v0) | dirty16(v1)) {
				store16(p, v0)
				store16(p[n - 16:], v1)
				return n
			}
			return 0
		}
		when EARLY_EXIT {
			i := 0
			for ; i + 16 < n; i += 16 {
				v := load16(src[i:])
				if any_lane16(dirty16(v)) {
					return 0
				}
				store16(p[i:], v)
			}
			tail := load16(src[n - 16:])
			if any_lane16(dirty16(tail)) {
				return 0
			}
			store16(p[n - 16:], tail)
			return n
		} else {
			dirty := V(0)
			i := 0
			for ; i + 16 < n; i += 16 {
				v := load16(src[i:])
				store16(p[i:], v)
				dirty |= dirty16(v)
			}
			tail := load16(src[n - 16:])
			store16(p[n - 16:], tail)
			dirty |= dirty16(tail)
			return n if !any_lane16(dirty) else 0
		}
	} else {
		i := 0
		when ODIN_ENDIAN == .Little {
			for ; i + 8 <= n; i += 8 {
				w := intrinsics.unaligned_load((^u64)(src[i:]))
				if dirty8(w) {
					return 0
				}
				intrinsics.unaligned_store((^u64)(p[i:]), w)
			}
		}
		for ; i < n; i += 1 {
			c := src[i]
			if dirty_byte(c) {
				return 0
			}
			p[i] = c
		}
		return n
	}
}

// Dummy 16-byte predicate for `clean_prefix` callers compiling under `NO_SIMD`.
no_hits16 :: #force_inline proc "contextless" (v: V) -> bool {
	_ = v
	return false
}

// Longest prefix of `b` with no byte flagged by `table` (`hits16` tests 16 bytes under SIMD, `hits8` tests 8 bytes).
// Invariant: all loads stay within `b[0 ..< len(b)]`.
@(require_results)
clean_prefix :: #force_inline proc "contextless" (
	b: []u8,
	table: ^[256]bool,
	$hits16: proc "contextless" (v: V) -> bool,
	$hits8: proc "contextless" (w: u64) -> bool,
) -> int #no_bounds_check {
	p := raw_data(b)
	i := 0
	when !NO_SIMD {
		for ; i + 16 <= len(b); i += 16 {
			if hits16(load16(p[i:])) {
				break
			}
		}
		if i < len(b) {
			if len(b) >= 16 {
				if i + 16 > len(b) && !hits16(load16(p[len(b) - 16:])) {
					return len(b)
				}
			} else if len(b) >= 8 {
				if !hits8(load8(p)) && !hits8(load8(p[len(b) - 8:])) {
					return len(b)
				}
			}
		}
	} else {
		for ; i + 8 <= len(b); i += 8 {
			if hits8(load8(p[i:])) {
				break
			}
		}
		if i < len(b) && len(b) >= 8 && i + 8 > len(b) && !hits8(load8(p[len(b) - 8:])) {
			return len(b)
		}
	}
	for ; i < len(b); i += 1 {
		if table[p[i]] {
			break
		}
	}
	return i
}

@(require_results)
index_byte :: #force_inline proc "contextless" (src: []u8, c: u8) -> int {
	return scan(src, c, .Forward)
}

@(require_results)
last_index_byte :: #force_inline proc "contextless" (src: []u8, c: u8) -> int {
	return scan(src, c, .Back)
}

// First occurrence of `needle` in `haystack`, -1 if absent, 0 if `needle` is empty.
@(require_results)
index_bytes :: proc "contextless" (haystack, needle: []u8) -> int {
	nlen := len(needle)
	if nlen == 0 {
		return 0
	}
	if nlen > len(haystack) {
		return -1
	}
	if nlen == 1 {
		return index_byte(haystack, raw_data(needle)[0])
	}
	return scan_bytes(haystack, needle)
}

// Precondition: 2 <= len(needle) <= len(haystack).
@(private, require_results)
index_bytes_loop :: #force_inline proc "contextless" (haystack, needle: []u8, $BULK: bool) -> int #no_bounds_check {
	nlen := len(needle)
	hlen := len(haystack)
	nd := raw_data(needle)
	first := nd[0]
	h := raw_data(haystack)
	last_off := nlen - 1
	last := nd[last_off]
	mid_len := nlen - 2
	limit := hlen - last_off
	i := 0
	when NO_SIMD {
		for i < limit {
			rel := index_byte(haystack[i:limit], first)
			if rel < 0 {
				return -1
			}
			pos := i + rel
			if h[pos + last_off] == last && bytes_equal(h[pos + 1:], nd[1:], mid_len) {
				return pos
			}
			i = pos + 1
		}
		return -1
	} else {
		when BULK {
			for ; limit - i >= 64; i += 64 {
				m := transmute(Block)simd.bit_and(
					transmute(W)eq(load(h[i:]), first),
					transmute(W)eq(load(h[i + last_off:]), last),
				)
				if any_lane(m) {
					for bits := pack(m); bits != 0; bits &= bits - 1 {
						pos := i + int(intrinsics.count_trailing_zeros(bits))
						if bytes_equal(h[pos + 1:], nd[1:], mid_len) {
							return pos
						}
					}
				}
			}
		}
		first_v := V(first)
		last_v := V(last)
		for ; limit - i >= 16; i += 16 {
			m := simd.bit_and(simd.lanes_eq(load16(h[i:]), first_v), simd.lanes_eq(load16(h[i + last_off:]), last_v))
			if any_lane16(m) {
				for bits := pack16(m); bits != 0; bits &= bits - 1 {
					pos := i + int(intrinsics.count_trailing_zeros(bits))
					if bytes_equal(h[pos + 1:], nd[1:], mid_len) {
						return pos
					}
				}
			}
		}
		for ; i < limit; i += 1 {
			if h[i] == first && h[i + last_off] == last && bytes_equal(h[i + 1:], nd[1:], mid_len) {
				return i
			}
		}
		return -1
	}
}

@(private = "file", require_results)
bytes_equal :: #force_inline proc "contextless" (a, b: [^]u8, n: int) -> bool {
	k := 0
	for ; n - k >= 8; k += 8 {
		if load8(a[k:]) != load8(b[k:]) {
			return false
		}
	}
	for ; k < n; k += 1 {
		if a[k] != b[k] {
			return false
		}
	}
	return true
}

@(require_results)
count_byte :: proc "contextless" (src: []u8, c: u8) -> int {
	return scan(src, c, .Count)
}

// Non-continuation bytes (UTF-8 code point count for valid UTF-8).
@(require_results)
count_chars :: proc "contextless" (src: []u8) -> int {
	return len(src) - scan(src, 0, .Continuations)
}

// Flushes 8-bit lane accumulators every 255 blocks before they overflow.
@(private = "file")
count_lanes :: #force_inline proc "contextless" ($T: Tier, src: []u8, $CONT: bool, c: u8) -> (n: int) {
	when NO_SIMD {
		for b in src {
			when CONT {
				n += int(b & 0xC0 == 0x80)
			} else {
				n += int(b == c)
			}
		}
		return
	} else {
		N :: VECTOR_BYTES[T]
		U :: #simd[N]u8
		p := raw_data(src)
		at := 0
		for whole := len(src) &~ 63; at < whole; {
			acc: [64 / N]U
			for end := at + min(64 * 255, whole - at); at < end; at += 64 {
				w := transmute([64 / N]U)load(p[at:])
				#unroll for k in 0 ..< 64 / N {
					acc[k] -= hits(w[k], CONT, c)
				}
			}
			when ODIN_ARCH == .amd64 {
				// Separate per-vector reductions let LLVM emit psadbw/vpsadbw.
				#unroll for v in acc {
					n += int(simd.reduce_add_ordered(cast(#simd[N]u16)v))
				}
			} else {
				sum := cast(#simd[N]u16)acc[0]
				#unroll for k in 1 ..< 64 / N {
					sum += cast(#simd[N]u16)acc[k]
				}
				n += int(simd.reduce_add_ordered(sum))
			}
		}
		acc: V
		for ; at + 16 <= len(src); at += 16 {
			acc -= hits(load16(p[at:]), CONT, c)
		}
		if at < len(src) {
			if v, live, ok := head16(p[at:], len(src) - at); ok {
				acc -= simd.bit_and(hits(v, CONT, c), live)
			} else {
				// Mask with 15 so LLVM sees trip count < 16 and skips auto-vectorization.
				for k in 0 ..< ((len(src) - at) & 15) {
					when CONT {
						n += int(p[at + k] & 0xC0 == 0x80)
					} else {
						n += int(p[at + k] == c)
					}
				}
			}
		}
		return n + int(simd.reduce_add_ordered(cast(#simd[16]u16)acc))
	}
}

when !NO_SIMD {
	@(private = "file")
	hits :: #force_inline proc "contextless" (v: #simd[$N]u8, $CONT: bool, c: u8) -> #simd[N]u8 {
		U :: #simd[N]u8
		I :: #simd[N]i8
		when CONT {
			// Signed < -64 (0xC0) matches 0x80..0xBF (10xxxxxx).
			return simd.lanes_lt(transmute(I)v, I(-64))
		} else {
			return simd.lanes_eq(v, U(c))
		}
	}
}

@(require_results)
is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\n' || c == '\r' || c == '\t'
}

@(require_results)
is_markup_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return is_ws(c) || c == '\f'
}

// Kept inline so walk states avoid spills. Needs `FEATURES[Tier(0)]` on amd64.
@(require_results)
skip_ws :: #force_inline proc "contextless" (p, end: [^]u8) -> [^]u8 {
	return skip_ws_tier(Tier(0), p, end)
}

// Needs `FEATURES[T]` on amd64.
@(require_results)
skip_ws_tier :: #force_inline proc "contextless" ($T: Tier, p, end: [^]u8) -> [^]u8 {
	q := p
	when NO_SIMD {
		for q < end && is_ws(q[0]) {
			q = q[1:]
		}
		return q
	} else {
		for _ in 0 ..< 4 {
			if q >= end || !is_ws(q[0]) {
				return q
			}
			q = q[1:]
		}
		for intrinsics.ptr_sub(end, q) >= 64 {
			when ODIN_ARCH == .arm64 {
				ws := ws_mask_arm64(load(q))
				all_ws := simd.bit_and(simd.bit_and(ws[0], ws[1]), simd.bit_and(ws[2], ws[3]))
				if simd.reduce_min(all_ws) == 0 {
					return q[intrinsics.count_trailing_zeros(~pack(ws)):]
				}
			} else {
				other := ws_other(T, load(q))
				if !all_zero(transmute(W)other) {
					when IS_WASM {
						// Per-register so Wasm folds i8x16.ne into i8x16.bitmask.
						z := V(0)
						nz := Block{
							simd.lanes_ne(other[0], z),
							simd.lanes_ne(other[1], z),
							simd.lanes_ne(other[2], z),
							simd.lanes_ne(other[3], z),
						}
						return q[intrinsics.count_trailing_zeros(pack(nz)):]
					} else {
						return q[intrinsics.count_trailing_zeros(pack(transmute(Block)simd.lanes_ne(transmute(W)other, W(0)))):]
					}
				}
			}
			q = q[64:]
		}
		for q < end && is_ws(q[0]) {
			q = q[1:]
		}
		return q
	}
}

when !NO_SIMD {
	when ODIN_ARCH == .arm64 {
		// Indexed by `b - 9`: 0xFF at '\t' (0), '\n' (1), '\r' (4), and ' ' (23 = 16 + 7).
		@(private = "file")
		ws_mask_arm64 :: #force_inline proc "contextless" (b: Block) -> Block {
			WS_LO :: V{0 = 0xFF, 1 = 0xFF, 4 = 0xFF}
			WS_HI :: V{7 = 0xFF}
			nine := V(9)
			return {
				lookup32(WS_LO, WS_HI, b[0] - nine),
				lookup32(WS_LO, WS_HI, b[1] - nine),
				lookup32(WS_LO, WS_HI, b[2] - nine),
				lookup32(WS_LO, WS_HI, b[3] - nine),
			}
		}
	} else {
		@(private = "file", rodata)
		WS_BY_LOW := V{0 = ' ', 9 = '\t', 10 = '\n', 13 = '\r'}

		// Zero in whitespace lanes; each whitespace byte has a distinct low nibble.
		@(private = "file")
		ws_other :: #force_inline proc "contextless" ($T: Tier, b: Block) -> Block {
			N :: VECTOR_BYTES[T]
			U :: #simd[N]u8
			w := transmute([64 / N]U)b
			r: [64 / N]U
			#unroll for i in 0 ..< 64 / N {
				// pshufb/vpshufb ignores bits 4..6 and zeroes >= 0x80 (not whitespace).
				index := w[i] if ODIN_ARCH == .amd64 else simd.bit_and(w[i], U(0x0f))
				r[i] = simd.bit_xor(lookup(T, WS_BY_LOW, index), w[i])
			}
			return transmute(Block)r
		}
	}
}

@(private)
Scan_Op :: enum u8 {
	Forward,
	Back,
	Count,
	Continuations,
	Utf8,
}

@(private)
scan_op :: #force_inline proc "contextless" ($T: Tier, src: []u8, c: u8, $OP: Scan_Op) -> int {
	when OP <= .Back {
		return scan_loop(src, c, OP == .Back)
	} else when OP == .Count {
		return count_lanes(T, src, false, c)
	} else when OP == .Continuations {
		return count_lanes(T, src, true, 0)
	} else when OP == .Utf8 {
		return int(utf8_blocks(T, src))
	} else {
		#panic("unhandled Scan_Op")
	}
}

@(private = "file")
scan_loop :: #force_inline proc "contextless" (src: []u8, c: u8, $BACK: bool) -> int {
	p := raw_data(src)
	i := len(src)
	when NO_SIMD {
		when BACK {
			for i > 0 {
				i -= 1
				if p[i] == c {
					return i
				}
			}
		} else {
			for j := 0; j < i; j += 1 {
				if p[j] == c {
					return j
				}
			}
		}
		return -1
	} else when BACK {
		for i >= 64 {
			i -= 64
			if e := eq(load(p[i:]), c); any_lane(e) {
				return i + 63 - int(intrinsics.count_leading_zeros(pack(e)))
			}
		}
		for i >= 16 {
			i -= 16
			if e := simd.lanes_eq(load16(p[i:]), V(c)); any_lane16(e) {
				return i + int(last_lane16(e))
			}
		}
		if i == 0 {
			return -1
		}
		if v, live, ok := head16(p, i); ok {
			e := simd.bit_and(simd.lanes_eq(v, V(c)), live)
			return int(last_lane16(e)) if any_lane16(e) else -1
		}
		for i > 0 {
			i -= 1
			if p[i] == c {
				return i
			}
		}
		return -1
	} else {
		n := i
		for i = 0; i + 64 <= n; i += 64 {
			if e := eq(load(p[i:]), c); any_lane(e) {
				return i + int(intrinsics.count_trailing_zeros(pack(e)))
			}
		}
		for ; i + 16 <= n; i += 16 {
			if e := simd.lanes_eq(load16(p[i:]), V(c)); any_lane16(e) {
				return i + int(first_lane16(e))
			}
		}
		if i == n {
			return -1
		}
		if v, live, ok := head16(p[i:], n - i); ok {
			e := simd.bit_and(simd.lanes_eq(v, V(c)), live)
			return i + int(first_lane16(e)) if any_lane16(e) else -1
		}
		for ; i < n; i += 1 {
			if p[i] == c {
				return i
			}
		}
		return -1
	}
}
