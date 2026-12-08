// `intrinsics` and `simd` are unused under `NO_SIMD`.
#+vet !unused-imports
package kernel

import "base:intrinsics"
import "core:simd"

// 256-byte membership table. Zero value is the empty set.
// On arm64 and `NO_SIMD`, `low:high` holds the raw 256-bit bitmap (`buckets == false`).
// Elsewhere: `buckets == true` (<= 8 distinct non-empty high-nibble rows) uses `low[l] & high[h]`;
// `buckets == false` stores low nibbles 0..7 in `low[h]` and 8..15 in `high[h]`.
Byte_Set :: struct {
	low, high: V,
	buckets:   bool,
}
#assert(size_of(Byte_Set) == 48)

// `members[b / 64]` bit `b % 64` selects byte `b`.
@(require_results)
byte_set :: proc "contextless" (members: [4]u64) -> (t: Byte_Set) {
	when ODIN_ARCH == .arm64 || NO_SIMD {
		m := transmute([2]V)members
		t.low, t.high = m[0], m[1]
		return
	} else {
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
					low, high: [16]u8
					for j in 0 ..< 16 {
						r := members[j / 4] >> uint(j % 4 * 16)
						low[j], high[j] = u8(r), u8(r >> 8)
					}
					t.low, t.high = transmute(V)low, transmute(V)high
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
}

// Hoists the `t.buckets` branch outside the scan loop; callers carry `FEATURES[T]`.
@(private)
set_loop :: #force_inline proc "contextless" ($T: Tier, src: []u8, t: Byte_Set) -> int {
	when NO_SIMD {
		m := [2]V{t.low, t.high}
		bits := transmute([32]u8)m
		for b, i in src {
			if bits[b >> 3] >> (b & 7) & 1 != 0 {
				return i
			}
		}
		return -1
	} else when ODIN_ARCH == .arm64 {
		return set_blocks(T, src, t, false)
	} else {
		if t.buckets {
			return set_blocks(T, src, t, true)
		}
		return set_blocks(T, src, t, false)
	}
}

when !NO_SIMD {
	when ODIN_ARCH != .arm64 {
		@(private = "file", rodata)
		NIBBLE_BITS := V{1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128}
	}

	// Non-zero in lanes present in `t`.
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
			bits := member_bits(T, m) & (u64(1) << uint(left) - 1) // mask zero-padding in case 0x00 is in `t`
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
