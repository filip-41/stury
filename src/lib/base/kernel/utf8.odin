package kernel

import "base:intrinsics"
import "core:simd"

// Streaming UTF-8 state across 64-byte blocks. Zero-init, step with `utf8_next`, discard after `utf8_stop`.
// Sized to the widest tier register on the target (32 B on amd64 .V3, 16 B elsewhere).
@(private = "file")
STATE_BYTES :: 32 when ODIN_ARCH == .amd64 else 16
@(private = "file")
S :: #simd[STATE_BYTES]u8

Utf8_State :: struct {
	prev: S, // last non-ASCII block (or zero after ASCII); only the last tier register is read
	err:  S, // accumulated error lanes; only the first tier register is written
	lead: S, // `leads` of `prev`'s last tier register
}
#assert(size_of(Utf8_State) == 3 * STATE_BYTES)

@(private = "file")
put_register :: #force_inline proc "contextless" (f: ^S, $I: int, r: #simd[$N]u8) {
	a := transmute([STATE_BYTES / N]#simd[N]u8)f^
	a[I] = r
	f^ = transmute(S)a
}

@(private = "file")
utf8_head :: #force_inline proc "contextless" ($T: Tier, b: Block, s: ^Utf8_State, last: u64) {
	N :: VECTOR_BYTES[T]
	U :: #simd[N]u8
	w := transmute([64 / N]U)b
	prev := (transmute([STATE_BYTES / N]U)s.prev)[STATE_BYTES / N - 1]
	lead := (transmute([STATE_BYTES / N]U)s.lead)[STATE_BYTES / N - 1]
	err := (transmute([STATE_BYTES / N]U)s.err)[0]
	#unroll for i in 0 ..< 64 / N {
		if u64(i * N) <= last {
			p1 := before(prev, w[i], 1)
			cur := leads(w[i], p1)
			found := errors(T, p1, w[i], before(lead, cur, 2))
			if live := last - u64(i * N) + 1; live < u64(N) {
				found = simd.bit_and(found, simd.lanes_lt(simd.indices(U), U(u8(live))))
			}
			err = simd.bit_or(err, found)
			prev, lead = w[i], cur
		}
	}
	put_register(&s.err, 0, err)
	put_register(&s.lead, STATE_BYTES / N - 1, lead)
}

@(private = "file")
utf8_ascii_block :: #force_inline proc "contextless" ($T: Tier, s: ^Utf8_State) {
	N :: VECTOR_BYTES[T]
	U :: #simd[N]u8
	put_register(&s.err, 0, simd.bit_or((transmute([STATE_BYTES / N]U)s.err)[0], open_sequence((transmute([STATE_BYTES / N]U)s.prev)[STATE_BYTES / N - 1])))
	put_register(&s.prev, STATE_BYTES / N - 1, U(0))
	put_register(&s.lead, STATE_BYTES / N - 1, U(0))
}

// Feeds block `b` (`ascii = is_ascii(b)`); returns false on ASCII-after-ASCII skip. Needs `FEATURES[T]` on amd64.
utf8_next :: #force_inline proc "contextless" ($T: Tier, b: Block, ascii: bool, s: ^Utf8_State, high: ^bool) -> bool {
	if !ascii {
		utf8_head(T, b, s, 63)
		N :: VECTOR_BYTES[T]
		put_register(&s.prev, STATE_BYTES / N - 1, (transmute([64 / N]#simd[N]u8)b)[64 / N - 1])
	} else if high^ {
		utf8_ascii_block(T, s)
	} else {
		return false
	}
	high^ = !ascii
	return true
}

// Validates bytes `0..=last` (0 <= last < 64) and checks `utf8_clean`.
// `b[last]` must be ASCII so a truncated sequence right before it is caught; do not reuse `s`. Needs `FEATURES[T]`.
@(require_results)
utf8_stop :: #force_inline proc "contextless" ($T: Tier, b: Block, ascii: bool, s: ^Utf8_State, high: bool, last: u64) -> bool {
	if !ascii {
		utf8_head(T, b, s, last)
	} else if high {
		utf8_ascii_block(T, s)
	}
	return utf8_clean(T, s^)
}

// True if no error has been seen yet (ignores an open sequence at the end of the last block). Needs `FEATURES[T]`.
@(require_results)
utf8_clean :: #force_inline proc "contextless" ($T: Tier, s: Utf8_State) -> bool {
	N :: VECTOR_BYTES[T]
	return all_zero((transmute([STATE_BYTES / N]#simd[N]u8)s.err)[0])
}

// Final EOF check: no errors and no open sequence left in `s`.
@(require_results)
utf8_ok :: proc "contextless" (s: Utf8_State) -> bool {
	when ODIN_ARCH == .amd64 {
		#assert(len(Tier) == 2 && VECTOR_BYTES[.V2] <= 32 && VECTOR_BYTES[.V3] <= 32)
	} else {
		#assert(len(Tier) == 1 && VECTOR_BYTES[.Base] <= 16)
	}
	err := transmute([STATE_BYTES / 16]V)s.err
	prev := transmute([STATE_BYTES / 16]V)s.prev
	bad := simd.bit_or(err[0], open_sequence(prev[STATE_BYTES / 16 - 1]))
	when ODIN_ARCH == .amd64 {
		bad = simd.bit_or(bad, err[1])
	}
	return all_zero(bad)
}

when !NO_SIMD {
	// Caller guarantees `!is_ascii16(v)`.
	@(private = "file", require_results)
	first_non_ascii16 :: #force_inline proc "contextless" (v: V) -> u64 {
		when ODIN_ARCH == .arm64 {
			I :: #simd[16]i8
			return first_lane16(simd.lanes_lt(transmute(I)v, I(0)))
		} else {
			return u64(intrinsics.count_trailing_zeros(u32(transmute(u16)simd.extract_msbs(v))))
		}
	}
}

// Index of the first byte >= 0x80, or `len(b)` if all ASCII.
@(require_results)
ascii_prefix :: #force_inline proc "contextless" (b: []u8) -> int {
	p := raw_data(b)
	n := len(b)
	i := 0
	when !NO_SIMD {
		if n >= 16 {
			for ; n - i >= 64; i += 64 {
				if !is_ascii(load(p[i:])) {
					break
				}
			}
			for ; n - i >= 16; i += 16 {
				v := load16(p[i:])
				if !is_ascii16(v) {
					return i + int(first_non_ascii16(v))
				}
			}
			if i < n {
				v := load16(p[n - 16:])
				if !is_ascii16(v) {
					return n - 16 + int(first_non_ascii16(v))
				}
			}
			return n
		}
	}
	for ; n - i >= 8; i += 8 {
		if m := load8(p[i:]) & SWAR_HIGH; m != 0 {
			return i + int(intrinsics.count_trailing_zeros(m) >> 3)
		}
	}
	for ; i < n; i += 1 {
		if p[i] >= 0x80 {
			return i
		}
	}
	return n
}

@(private = "file", cold, require_results, enable_target_feature = FEATURES[Tier(0)])
utf8_valid_cold :: #force_no_inline proc "contextless" (b: []u8) -> bool {
	return scan(b, 0, .Utf8) != 0
}

// Fast ASCII prefix check, falling back out of line from the first byte >= 0x80.
// Optional second result `ascii` is true when all bytes are < 0x80.
@(require_results)
utf8_valid :: proc "contextless" (text: []u8) -> (ok, ascii: bool) #optional_ok #no_bounds_check {
	i := ascii_prefix(text)
	if i == len(text) {
		return true, true
	}
	return utf8_valid_cold(text[i:]), false
}

Utf8_Step :: enum u8 {
	Ok,
	Truncated, // input ends inside a valid prefix
	Ill,       // maximal ill-formed subpart
}

// Steps over one UTF-8 character or maximal ill-formed subpart (`p < end`, `p[0] >= 0x80`).
@(require_results)
utf8_step :: #force_inline proc "contextless" (p, end: [^]u8) -> (q: [^]u8, step: Utf8_Step) {
	c := p[0]
	if c < 0xc2 || c > 0xf4 {
		return p[1:], .Ill
	}
	need := 2 if c < 0xe0 else 3 if c < 0xf0 else 4
	for i in 1 ..< need {
		if p[i:] >= end {
			return end, .Truncated
		}
		b := p[i]
		bad := b & 0xc0 != 0x80
		if i == 1 {
			bad ||= c == 0xe0 && b < 0xa0 || c == 0xed && b > 0x9f || c == 0xf0 && b < 0x90 || c == 0xf4 && b > 0x8f
		}
		if bad {
			return p[i:], .Ill
		}
	}
	return p[need:], .Ok
}

// Scans `[lo, hi)` of `base` (each sequence read up to `end`) for the first ill-formed or truncated UTF-8 sequence.
// Returns `(-1, .Ok)` when all bytes starting in `[lo, hi)` are well-formed.
@(require_results)
utf8_first_bad :: #force_inline proc "contextless" (base: [^]u8, lo, hi, end: int) -> (at: int, step: Utf8_Step) #no_bounds_check {
	i := lo
	for i < hi {
		i += ascii_prefix(base[i:hi])
		if i >= hi {
			return -1, .Ok
		}
		q, s := utf8_step(base[i:], base[end:])
		if s != .Ok {
			return i, s
		}
		i = intrinsics.ptr_sub(q, base)
	}
	return -1, .Ok
}

when NO_SIMD {
	// Scalar RFC 3629 check; avoids 16-lane shuffle blowup without hardware SIMD.
	@(private = "file")
	utf8_valid_scalar :: proc "contextless" (text: []u8) -> bool #no_bounds_check {
		p := raw_data(text)
		end := p[len(text):]
		for i := 0; i < len(text); {
			i += ascii_prefix(text[i:])
			if i >= len(text) {
				return true
			}
			q, step := utf8_step(p[i:], end)
			if step != .Ok {
				return false
			}
			i = intrinsics.ptr_sub(q, p)
		}
		return true
	}
}

@(private)
utf8_blocks :: #force_inline proc "contextless" ($T: Tier, text: []u8) -> bool {
	when NO_SIMD {
		return utf8_valid_scalar(text)
	} else {
		N :: VECTOR_BYTES[T]
		U :: #simd[N]u8
		u: Utf8_State
		high: bool
		p := raw_data(text)
		whole := len(text) &~ 63
		j := 0
		// Overlapping loads beat cross-vector shifts on 16-byte tiers; .V3 (32B) uses shifts.
		when N == 16 {
			if whole > 0 {
				b := load(p)
				utf8_next(T, b, is_ascii(b), &u, &high)
				err := (transmute([STATE_BYTES / N]U)u.err)[0]
				for j = 64; j < whole; j += 64 {
					b = load(p[j:])
					if is_ascii(b) {
						if high {
							err = simd.bit_or(err, open_sequence(load16(p[j - N:])))
						}
						high = false
						continue
					}
					#unroll for i in 0 ..< 64 / N {
						q := p[j + i * N - 3:]
						must := leads(load16(q[1:]), load16(q))
						err = simd.bit_or(err, errors(T, load16(q[2:]), load16(q[3:]), must))
					}
					high = true
				}
				put_register(&u.err, 0, err)
				u.prev, u.lead = {}, {}
				if high {
					put_register(&u.prev, STATE_BYTES / N - 1, load16(p[j - N:]))
					put_register(&u.lead, STATE_BYTES / N - 1, leads(load16(p[j - N:]), load16(p[j - N - 1:])))
				}
			}
		} else {
			for ; j < whole; j += 64 {
				b := load(p[j:])
				utf8_next(T, b, is_ascii(b), &u, &high)
			}
		}
		if j < len(text) {
			b := load_padded(text, j)
			utf8_next(T, b, is_ascii(b), &u, &high)
		}
		return utf8_ok(u)
	}
}

// 16-byte UTF-8 check after `prev` (zero for first window); non-zero lanes mean error.
// Follow the last window with an ASCII vector to catch trailing opens. Needs `FEATURES[.V2]` on amd64.
@(require_results)
utf8_window :: #force_inline proc "contextless" (prev, v: V) -> V {
	return errors(Tier(0), before(prev, v, 1), v, leads(before(prev, v, 2), before(prev, v, 3)))
}

// 32-byte UTF-8 check from a sequence boundary; trailing zero lanes catch truncated opens. Needs `FEATURES[T]`.
@(require_results)
utf8_window32 :: #force_inline proc "contextless" ($T: Tier, v: #simd[32]u8) -> #simd[32]u8 where VECTOR_BYTES[T] == 32 {
	H :: #simd[32]u8
	z := H(0)
	return errors(T, before(z, v, 1), v, leads(before(z, v, 2), before(z, v, 3)))
}

@(private = "file", rodata)
BEFORE_HIGH := V{2, 2, 2, 2, 2, 2, 2, 2, 128, 128, 128, 128, 33, 1, 21, 73}
@(private = "file", rodata)
BEFORE_LOW := V{231, 163, 131, 131, 139, 203, 203, 203, 203, 203, 203, 203, 203, 219, 203, 203}
@(private = "file", rodata)
OWN_HIGH := V{1, 1, 1, 1, 1, 1, 1, 1, 230, 174, 186, 186, 1, 1, 1, 1}

// Keiser-Lemire 3-table check: valid continuations cancel `must`'s 0x80 bit via XOR; any bit left is an error.
@(private = "file")
errors :: #force_inline proc "contextless" ($T: Tier, p1, v, must: #simd[$N]u8) -> #simd[N]u8 {
	U :: #simd[N]u8
	pairs := simd.bit_and(
		simd.bit_and(lookup(T, BEFORE_HIGH, simd.shr(p1, U(4))), lookup(T, BEFORE_LOW, simd.bit_and(p1, U(0x0f)))),
		lookup(T, OWN_HIGH, simd.shr(v, U(4))),
	)
	return simd.bit_xor(simd.bit_and(must, U(0x80)), pairs)
}

// Bit 7 marks 3/4-byte leads in `v` or 4-byte leads in `p1`.
@(private = "file")
leads :: #force_inline proc "contextless" (v, p1: #simd[$N]u8) -> #simd[N]u8 {
	U :: #simd[N]u8
	return simd.bit_or(simd.saturating_sub(v, U(0xe0 - 0x80)), simd.saturating_sub(p1, U(0xf0 - 0x80)))
}

// Right-shift `prev:v` by `K` bytes (`ext` at 16 lanes, rotated select at 32).
@(private = "file")
before :: #force_inline proc "contextless" (prev, v: #simd[$N]u8, $K: int) -> #simd[N]u8 where 0 < K, K < N {
	when N == 16 {
		return simd.shuffle(
			prev, v,
			16 - K, 17 - K, 18 - K, 19 - K, 20 - K, 21 - K, 22 - K, 23 - K, 24 - K, 25 - K, 26 - K, 27 - K, 28 - K, 29 - K, 30 - K, 31 - K,
		)
	} else {
		U :: #simd[N]u8
		return simd.select(simd.lanes_lt(simd.indices(U), U(K)), simd.lanes_rotate_right(prev, K), simd.lanes_rotate_right(v, K))
	}
}

// Incomplete leads at end of `prev` (4-byte in last 3, 3-byte in last 2, 2-byte in last 1).
@(private = "file")
open_sequence :: #force_inline proc "contextless" (prev: #simd[$N]u8) -> #simd[N]u8 {
	U :: #simd[N]u8
	i := simd.indices(U)
	limit := simd.select(simd.lanes_eq(i, U(N - 3)), U(0xef), U(255))
	limit = simd.select(simd.lanes_eq(i, U(N - 2)), U(0xdf), limit)
	limit = simd.select(simd.lanes_eq(i, U(N - 1)), U(0xbf), limit)
	return simd.saturating_sub(prev, limit)
}
