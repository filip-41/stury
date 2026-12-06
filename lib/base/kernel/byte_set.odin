// `intrinsics` and `simd` are used only in SIMD helpers skipped when `NO_SIMD` is true.
#+vet !unused-imports
package kernel

import "base:intrinsics"
import "core:simd"

// A set of the 256 byte values, laid out for SIMD scans. A row is the low nibbles present under one high nibble.
// - `buckets == true` (at most 8 distinct non-empty rows): 2 lookups per register (`low[l] & high[h]`).
// - `buckets == false` (any set): on arm64, 256-bit bitmap in `low:high` (byte `b >> 3`, bit `b & 7`);
//   elsewhere 3 lookups per register (`low[h]` holds low nibbles 0..7, `high[h]` 8..15).
Byte_Set :: struct {
	low, high: V,
	buckets:   bool,
}
#assert(size_of(Byte_Set) == 48)

// Builds a `Byte_Set` from a 256-bit bitmap where bit `b % 64` of `members[b / 64]` represents byte `b`.
@(require_results)
byte_set :: proc "contextless" (members: [4]u64) -> (t: Byte_Set) {
	rows: [8]u16
	n := 0
	hi: [16]u8
	for h in 0 ..< 16 {
		row := u16(members[h / 4] >> uint(h % 4 * 16))
		if row == 0 {
			continue
		}
		k := 0
		for k < n && rows[k] != row {
			k += 1
		}
		if k == n {
			if n == 8 {
				when ODIN_ARCH == .arm64 {
					m := transmute([2]V)members
					t.low, t.high = m[0], m[1]
				} else {
					low, high: [16]u8
					for j in 0 ..< 16 {
						r := members[j / 4] >> uint(j % 4 * 16)
						low[j], high[j] = u8(r), u8(r >> 8)
					}
					t.low, t.high = transmute(V)low, transmute(V)high
				}
				return
			}
			rows[n] = row
			n += 1
		}
		hi[h] = 1 << uint(k)
	}
	lo: [16]u8
	for k in 0 ..< n {
		for l in 0 ..< 16 {
			if rows[k] >> uint(l) & 1 != 0 {
				lo[l] |= 1 << uint(k)
			}
		}
	}
	t.low, t.high, t.buckets = transmute(V)lo, transmute(V)hi, true
	return
}

// Scans `src` for the first byte in `t`, hoisting the bucket-vs-general branch outside the loop.
@(private)
set_loop :: #force_inline proc "contextless" ($T: Tier, src: []u8, t: Byte_Set) -> int {
	when NO_SIMD {
		lo := transmute([16]u8)t.low
		hi := transmute([16]u8)t.high
		if t.buckets {
			for b, i in src {
				if lo[b & 0x0f] & hi[b >> 4] != 0 {
					return i
				}
			}
			return -1
		}
		for b, i in src {
			l := b & 0x0f
			row := lo[b >> 4] if l < 8 else hi[b >> 4]
			if row >> (l & 7) & 1 != 0 {
				return i
			}
		}
		return -1
	} else {
		if t.buckets {
			return set_blocks(T, src, t, true)
		}
		return set_blocks(T, src, t, false)
	}
}

when !NO_SIMD {
	when ODIN_ARCH != .arm64 {
		// Lane j holds `1 << (j % 8)`, mapping a low nibble to its bit inside a half-row.
		@(private = "file", rodata)
		NIBBLE_BITS := V{1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128}
	}

	// Returns non-zero in each lane of `w` that belongs to `t`.
	@(private = "file")
	in_set_reg :: #force_inline proc "contextless" (
		$T: Tier,
		w: #simd[VECTOR_BYTES[T]]u8,
		t: Byte_Set,
		$BUCKETS: bool,
	) -> #simd[VECTOR_BYTES[T]]u8 {
		U :: #simd[VECTOR_BYTES[T]]u8
		when BUCKETS {
			return simd.bit_and(lookup(T, t.low, simd.bit_and(w, U(0x0f))), lookup(T, t.high, simd.shr(w, U(4))))
		} else when ODIN_ARCH == .arm64 {
			// `low:high` holds the 256-bit `members` bitmap directly: byte `b >> 3`, bit `b & 7`.
			return simd.bit_and(lookup32(t.low, t.high, simd.shr(w, U(3))), simd.shl_masked(U(1), simd.bit_and(w, U(7))))
		} else {
			low := simd.bit_and(w, U(0x0f))
			high := simd.shr(w, U(4))
			first_half := simd.lanes_lt(low, U(8))
			from_low := simd.bit_and(lookup(T, t.low, high), first_half)
			row := simd.bit_or(from_low, simd.bit_and_not(lookup(T, t.high, high), first_half))
			return simd.bit_and(row, lookup(T, NIBBLE_BITS, low))
		}
	}

	@(private = "file")
	in_set :: #force_inline proc "contextless" (
		$T: Tier,
		b: Block,
		t: Byte_Set,
		$BUCKETS: bool,
	) -> [64 / VECTOR_BYTES[T]]#simd[VECTOR_BYTES[T]]u8 {
		N :: VECTOR_BYTES[T]
		w := transmute([64 / N]#simd[N]u8)b
		m: [64 / N]#simd[N]u8
		#unroll for i in 0 ..< 64 / N {
			m[i] = in_set_reg(T, w[i], t, BUCKETS)
		}
		return m
	}

	@(private = "file")
	set_blocks :: #force_inline proc "contextless" ($T: Tier, src: []u8, t: Byte_Set, $BUCKETS: bool) -> int {
		N :: VECTOR_BYTES[T]
		U :: #simd[N]u8
		full := len(src) &~ 63
		for lo := 0; lo < full; lo += 64 {
			m := in_set(T, load(raw_data(src)[lo:]), t, BUCKETS)
			acc := m[0]
			#unroll for i in 1 ..< 64 / N {
				acc = simd.bit_or(acc, m[i])
			}
			if !all_zero(acc) {
				return lo + int(intrinsics.count_trailing_zeros(member_bits(T, m)))
			}
		}
		left := len(src) & 63
		if 0 < left && left < 16 {
			if v, live, ok := head16(raw_data(src)[full:], left); ok {
				hit := simd.bit_and(simd.lanes_ne(in_set_reg(Tier(0), v, t, BUCKETS), V(0)), live)
				return full + int(first_lane16(hit)) if any_lane16(hit) else -1
			}
		}
		if left > 0 {
			m := in_set(T, load_padded(src, full), t, BUCKETS)
			bits := member_bits(T, m) & (u64(1) << uint(left) - 1) // mask off zero-padding in case 0x00 is in `t`
			if bits != 0 {
				return full + int(intrinsics.count_trailing_zeros(bits))
			}
		}
		return -1
	}

	@(private = "file")
	member_bits :: #force_inline proc "contextless" (
		$T: Tier,
		m: [64 / VECTOR_BYTES[T]]#simd[VECTOR_BYTES[T]]u8,
	) -> u64 {
		N :: VECTOR_BYTES[T]
		U :: #simd[N]u8
		r: [64 / N]U
		#unroll for i in 0 ..< 64 / N {
			r[i] = simd.lanes_ne(m[i], U(0))
		}
		return pack(transmute(Block)r)
	}
}
