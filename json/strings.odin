// `simd` is unused on `kernel.NO_SIMD` targets, where string scans take byte loops.
#+vet !unused-imports
package json

import "base:intrinsics"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Fast short, probed, and single/multi-block ASCII/escaped string scanners.
// Multi-block UTF-8 validation (`string_span`) and exact byte fallback (`string_exact`) live in `strings_long.odin`.

@(private)
V :: #simd[16]u8

@(private)
NO_SIMD :: kernel.NO_SIMD

// Whether the token from `p` to `q` is longer than `Token.n` holds.
@(private, require_results)
too_wide :: #force_inline proc "contextless" (p, q: [^]u8) -> bool {
	return u64(intrinsics.ptr_sub(q, p)) > u64(max(u32))
}

when !NO_SIMD {
	// The lanes of `v` holding the closing quote `quote`, `\`, a control byte or a byte past 0x7F.
	@(private = "file", require_results)
	string_stops :: #force_inline proc "contextless" (v: V, $quote: u8) -> V {
		return simd.bit_or(simd.bit_or(simd.lanes_eq(v, V(quote)), simd.lanes_eq(v, V('\\'))), kernel.control_or_high16(v, false))
	}

	@(private = "file", require_results)
	string_stops32 :: #force_inline proc "contextless" (v: #simd[32]u8, $quote: u8) -> #simd[32]u8 {
		H :: #simd[32]u8
		return simd.bit_or(simd.bit_or(simd.lanes_eq(v, H(quote)), simd.lanes_eq(v, H('\\'))), kernel.control_or_high32(v, false))
	}

	@(private = "file", require_results)
	string_stops_block :: #force_inline proc "contextless" ($T: kernel.Tier, b: kernel.Block, $quote: u8) -> kernel.Block {
		when ODIN_ARCH == .amd64 && T != STATE_TIER {
			h := transmute([2]#simd[32]u8)b
			return transmute(kernel.Block)[2]#simd[32]u8{string_stops32(h[0], quote), string_stops32(h[1], quote)}
		} else {
			return {string_stops(b[0], quote), string_stops(b[1], quote), string_stops(b[2], quote), string_stops(b[3], quote)}
		}
	}

	@(private = "file", require_results)
	control_or_high_block :: #force_inline proc "contextless" ($T: kernel.Tier, b: kernel.Block) -> kernel.Block {
		when ODIN_ARCH == .amd64 && T != STATE_TIER {
			h := transmute([2]#simd[32]u8)b
			return transmute(kernel.Block)[2]#simd[32]u8{kernel.control_or_high32(h[0], false), kernel.control_or_high32(h[1], false)}
		} else {
			return {
				kernel.control_or_high16(b[0], false),
				kernel.control_or_high16(b[1], false),
				kernel.control_or_high16(b[2], false),
				kernel.control_or_high16(b[3], false),
			}
		}
	}
}

// One past the closing quote of the string at `p`, which closes at `quote`, when it closes within 32 bytes as
// printable ASCII (`ok == true`). Otherwise `escaped` tells whether a backslash came first, with `stop` at it, or else
// `stop` is at the control or non-ASCII byte, or nil when no stop appeared within 32 bytes.
@(private, require_results)
string_short :: #force_inline proc "contextless" ($T: kernel.Tier, p, end: [^]u8, $quote: u8) -> (q, stop: [^]u8, ok, escaped: bool) #no_bounds_check {
	if intrinsics.ptr_sub(end, p) <= 32 {
		return nil, nil, false, false
	}
	when NO_SIMD {
		for k in 1 ..= 32 {
			c := p[k]
			when quote == '"' {
				if STOP[c] != 0 {
					if c == '"' {
						return p[k + 1:], nil, true, false
					}
					return nil, p[k:], false, c == '\\'
				}
			} else {
				if c == quote || c == '\\' || c < 0x20 || c >= 0x80 {
					if c == quote {
						return p[k + 1:], nil, true, false
					}
					return nil, p[k:], false, c == '\\'
				}
			}
		}
		return nil, nil, false, false
	} else when ODIN_ARCH == .amd64 && T != STATE_TIER {
		bits := transmute(u32)simd.extract_msbs(string_stops32(kernel.load32(p[1:]), quote))
		if bits == 0 {
			return nil, nil, false, false
		}
		k := u64(intrinsics.count_trailing_zeros(bits))
		if p[1 + k] != quote {
			return nil, p[1 + k:], false, p[1 + k] == '\\'
		}
		return p[2 + k:], nil, true, false
	} else {
		k := kernel.first_lane16(string_stops(kernel.load16(p[1:]), quote))
		if k == 16 {
			k = 16 + kernel.first_lane16(string_stops(kernel.load16(p[17:]), quote))
			if k == 32 {
				return nil, nil, false, false
			}
		}
		if p[1 + k] != quote {
			return nil, p[1 + k:], false, p[1 + k] == '\\'
		}
		return p[2 + k:], nil, true, false
	}
}

// One past the closing quote of the string at `p` when it closes within 32 bytes with no backslash or control byte
// and its bytes are UTF-8 (`ok == true`). The text must hold more than 32 bytes from `p`. The bytes from the quote on
// are zeroed before the UTF-8 check, so a sequence the quote cuts fails on the zeros after it: for `k < 16`, lane 15
// of `w0` is zero so one `utf8_window` catches any sequence truncated at `k - 1` (including `k = 13..15`); for
// `16 <= k < 32`, `w1` holds zeros from `k - 16` on.
@(private, require_results)
string_utf8 :: #force_inline proc "contextless" ($T: kernel.Tier, p: [^]u8) -> (q: [^]u8, ok: bool) #no_bounds_check {
	when NO_SIMD {
		return nil, false
	} else when ODIN_ARCH == .amd64 && T != STATE_TIER {
		H :: #simd[32]u8
		v := kernel.load32(p[1:])
		sv := simd.bit_or(simd.bit_or(simd.lanes_eq(v, H('"')), simd.lanes_eq(v, H('\\'))), simd.lanes_lt(v, H(0x20)))
		bits := transmute(u32)simd.extract_msbs(sv)
		if bits == 0 {
			return nil, false
		}
		k := u64(intrinsics.count_trailing_zeros(bits))
		if p[1 + k] != '"' {
			return nil, false
		}
		w := simd.bit_and(v, simd.lanes_lt(simd.indices(H), H(u8(k))))
		if !kernel.all_zero(kernel.utf8_window32(T, w)) {
			return nil, false
		}
		return p[2 + k:], true
	} else {
		stops :: #force_inline proc "contextless" (v: V) -> V {
			return simd.bit_or(simd.bit_or(simd.lanes_eq(v, V('"')), simd.lanes_eq(v, V('\\'))), simd.lanes_lt(v, V(0x20)))
		}
		v0 := kernel.load16(p[1:])
		k := kernel.first_lane16(stops(v0))
		i := simd.indices(V)
		if k < 16 {
			if p[1 + k] != '"' {
				return nil, false
			}
			w0 := simd.bit_and(v0, simd.lanes_lt(i, V(u8(k))))
			if !kernel.all_zero(kernel.utf8_window(V{}, w0)) {
				return nil, false
			}
			return p[2 + k:], true
		}
		v1 := kernel.load16(p[17:])
		k = 16 + kernel.first_lane16(stops(v1))
		if k == 32 || p[1 + k] != '"' {
			return nil, false
		}
		w1 := simd.bit_and(v1, simd.lanes_lt(i, V(u8(k - 16))))
		err := simd.bit_or(kernel.utf8_window(V{}, v0), kernel.utf8_window(v0, w1))
		if !kernel.all_zero(err) {
			return nil, false
		}
		return p[2 + k:], true
	}
}

// The longest key `string_probe` reads.
@(private)
PROBE_MAX :: 32
#assert(PROBE_MAX >= 32)

// One past the closing quote of the key at `p` when it closes within `PROBE_MAX` bytes as printable ASCII
// (`ok == true`). Otherwise `escaped` and `stop` match `string_short`. Reads byte by byte on 16-byte tiers (where a
// vector mask waits on reduction), and uses a single 32-byte AVX2 probe on amd64 `.V3` (eliminating length-dependent
// branch mispredictions and shrinking `st_key_v3` / `st_member_run_v3` for x86's 32 KB L1I).
@(private, require_results)
string_probe :: #force_inline proc "contextless" ($T: kernel.Tier, p, end: [^]u8) -> (q, stop: [^]u8, ok, escaped: bool) #no_bounds_check {
	when ODIN_ARCH == .amd64 && T != STATE_TIER {
		return string_short(T, p, end, '"')
	} else {
		if intrinsics.ptr_sub(end, p) <= PROBE_MAX {
			return nil, nil, false, false
		}
		probe_offset :: #force_inline proc "contextless" (p: [^]u8) -> int #no_bounds_check {
			#unroll for k in 1 ..= PROBE_MAX {
				if intrinsics.expect(STOP[p[k]] != 0, false) {
					return k
				}
			}
			return 0
		}
		k := probe_offset(p)
		if k == 0 {
			return nil, nil, false, false
		}
		if p[k] == '"' {
			return p[k + 1:], nil, true, false
		}
		return nil, p[k:], false, p[k] == '\\'
	}
}

// One past the closing quote of the key read on from the backslash at `bs`, within `PROBE_MAX` bytes (`ok == true`),
// otherwise `ok == false` and `at` is the byte `string_escaped` reads on from. Reads byte by byte, as a key is short
// and `string_escaped` reads a whole block. When the quote is found here, `credit` is the bytes its escapes save.
@(private, require_results)
key_escaped_head :: #force_inline proc "contextless" (bs, end: [^]u8) -> (q, at: [^]u8, credit: u32, ok: bool) #no_bounds_check {
	if intrinsics.ptr_sub(end, bs) <= PROBE_MAX {
		return nil, bs, 0, false
	}
	e := bs
	stop := bs[PROBE_MAX - 12:]
	for intrinsics.ptr_sub(stop, e) > 0 {
		c := e[0]
		if STOP[c] == 0 {
			e = e[1:]
			continue
		}
		if c == '"' {
			return e[1:], nil, credit, true
		}
		if c != '\\' {
			break
		}
		n, add := escape_credit(e, end)
		if n == 0 {
			break
		}
		credit += add
		e = e[n:]
	}
	return nil, e, 0, false
}

// One past the closing quote of the string at `p`, which closes at `quote`, when it is plain ASCII, read 64 bytes a
// step while 64 remain (`ok == true`), otherwise `escaped == true` with `escape` at the backslash, or both false.
@(private, require_results)
string_lean :: #force_inline proc "contextless" ($T: kernel.Tier, p, end: [^]u8, $quote: u8) -> (q, escape: [^]u8, ok, escaped: bool) #no_bounds_check {
	bs := p[1:]
	when NO_SIMD {
		for bs < end {
			c := bs[0]
			when quote == '"' {
				if STOP[c] != 0 {
					if c == '"' {
						return bs[1:], nil, true, false
					}
					if c == '\\' {
						return nil, bs, false, true
					}
					return nil, nil, false, false
				}
			} else {
				if c == quote || c == '\\' || c < 0x20 || c >= 0x80 {
					if c == quote {
						return bs[1:], nil, true, false
					}
					if c == '\\' {
						return nil, bs, false, true
					}
					return nil, nil, false, false
				}
			}
			bs = bs[1:]
		}
		return nil, nil, false, false
	} else {
		for intrinsics.ptr_sub(end, bs) >= 64 {
			sv := string_stops_block(T, kernel.load(bs), quote)
			if !kernel.any_lane(sv) {
				bs = bs[64:]
				continue
			}
			k := intrinsics.count_trailing_zeros(kernel.pack(sv))
			if bs[k] == quote {
				return bs[k + 1:], nil, true, false
			}
			if bs[k] == '\\' {
				return nil, bs[k:], false, true
			}
			return nil, nil, false, false
		}
		return nil, nil, false, false
	}
}

// One past the closing quote `quote` of the string read on from `bs`, while its bytes are ASCII and each escape is one
// `escape_len` accepts within a block (`ok == true`). No escape may run into the first block.
@(private, require_results)
string_escaped :: #force_inline proc "contextless" ($T: kernel.Tier, bs, end: [^]u8, $quote: u8) -> (q: [^]u8, ok: bool) #no_bounds_check {
	q, ok, _ = string_escaped_scan(T, bs, end, quote, false)
	return
}

// Like `string_escaped`, with `first_slash` signaling that `bs[0] == '\\'` and every byte before `bs` is printable
// ASCII: the first block skips the empty-block `any_lane` probe and sets `utf8_tail = true` (with `ok == false`) when
// the first block closes with valid escapes and failed only on `ctl` (so `st_string_escaped_utf8` can validate UTF-8
// without rescanning from the opening quote).
@(private, require_results)
string_escaped_scan :: #force_inline proc "contextless" ($T: kernel.Tier, bs, end: [^]u8, $quote: u8, first_slash: bool) -> (q: [^]u8, ok, utf8_tail: bool) #no_bounds_check {
	when NO_SIMD {
		return nil, false, false
	} else {
		start := bs
		bs := bs
		// 1 when an odd run of backslashes ends the previous block, escaping the first byte of this one.
		odd: u64
		if !first_slash {
			for intrinsics.ptr_sub(end, bs) >= 64 && !kernel.any_lane(string_stops_block(T, kernel.load(bs), quote)) {
				bs = bs[64:]
			}
		}
		for intrinsics.ptr_sub(end, bs) >= 64 {
			b := kernel.load(bs)
			// `ctl` holds both control bytes (< 0x20) and non-ASCII bytes (>= 0x80), so non-ASCII bytes after the closing
			// quote are masked out instead of rejecting the whole block.
			m := kernel.pack_n([3]kernel.Block{kernel.eq(b, quote), kernel.eq(b, '\\'), control_or_high_block(T, b)})
			quotes, slash, ctl := m[0], m[1], m[2]
			escaped := kernel.escaped(slash, &odd)
			c := kernel.classes(T, b, ESCAPE_CLASSES)
			n := kernel.pack_n([4]kernel.Block{kernel.has(c, ESC_LETTER | ESC_U), kernel.has(c, ESC_U), kernel.has(c, ESC_HEX), kernel.has(c, ESC_D)})
			letter, u, hex, d := n[0], n[1], n[2], n[3]
			u &= escaped
			digits := u << 1 | u << 2 | u << 3 | u << 4
			// A surrogate half's `\u` has `d` then a digit of 8 to B (high half) or C to F (low half), and a high half's
			// `\u` is six lanes before its low half's. Every `\u` digit is checked against `hex` in `bad`, so among valid
			// hex digits `(b | 0x20) >= '8'` selects 8..F and `(b | 0x20) > 'b'` selects C..F with no table load.
			half := u & (d >> 1)
			bl: kernel.Block
			when ODIN_ARCH == .amd64 && T != STATE_TIER {
				W :: #simd[64]u8
				bl = transmute(kernel.Block)simd.bit_or(transmute(W)b, W(0x20))
			} else {
				bl = kernel.Block{
					simd.bit_or(b[0], V(0x20)),
					simd.bit_or(b[1], V(0x20)),
					simd.bit_or(b[2], V(0x20)),
					simd.bit_or(b[3], V(0x20)),
				}
			}
			h2 := kernel.pack_n([2]kernel.Block{kernel.below(bl, '8'), kernel.below(bl, 'c')})
			surr_ge8, surr_low := ~h2[0], ~h2[1]
			high := half & ((surr_ge8 &~ surr_low) >> 2)
			low := half & (surr_low >> 2)
			// A `\u` escape whose digits run past the block returns false, for the byte reader to settle.
			esc_bad := escaped &~ letter | digits &~ hex | high &~ (low >> 6) | low &~ (high << 6) | u >> 60 << 60
			bad := esc_bad | ctl
			real := quotes &~ escaped &~ digits
			if real == 0 {
				if intrinsics.expect(bad != 0, false) {
					// A valid `\uXXXX` starting at lanes 59..62 (`u` in 60..63) or surrogate pair starting at lanes
					// 53..58 (`high` in 54..59) straddles the 64-byte block boundary: validate it inline and advance
					// past it so the loop continues without falling back to a byte-0 rescan.
					if boundary := (u & (u64(0xF) << 60)) | (high & (u64(0x3F) << 54)); boundary != 0 {
						cut := intrinsics.count_trailing_zeros(boundary) - 1
						if bad & ((u64(1) << cut) - 1) == 0 {
							if esc_n := escape_len(bs[cut:], end); esc_n != 0 {
								bs = bs[cut + esc_n:]
								odd = 0
								continue
							}
						}
					}
					return nil, false, false
				}
				bs = bs[64:]
				if odd == 0 {
					for intrinsics.ptr_sub(end, bs) >= 64 && !kernel.any_lane(string_stops_block(T, kernel.load(bs), quote)) {
						bs = bs[64:]
					}
				}
				continue
			}
			k := intrinsics.count_trailing_zeros(real)
			mask := u64(1) << k - 1
			if intrinsics.expect(bad & mask != 0, false) {
				return nil, false, first_slash && bs == start && esc_bad & mask == 0
			}
			return bs[k + 1:], true, false
		}
		return nil, false, false
	}
}

when !NO_SIMD {
	// Validates the single-block UTF-8 escaped tail from `bs` (where `end - bs >= 64`, every byte before `bs` is
	// printable ASCII, and `string_escaped` already proved every escape before the closing quote is valid and every
	// `\u` has 4 hex digits, so `quotes &~ escaped` finds the exact same closing quote index `k`).
	@(private, require_results)
	string_escaped_utf8 :: #force_inline proc "contextless" ($T: kernel.Tier, bs: [^]u8) -> (q: [^]u8, ok: bool) #no_bounds_check {
		b := kernel.load(bs)
		m := kernel.pack_n([3]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, '\\'), kernel.below(b, 0x20)})
		odd: u64
		escaped := kernel.escaped(m[1], &odd)
		k := intrinsics.count_trailing_zeros(m[0] &~ escaped)
		if m[2] & (u64(1) << k - 1) != 0 {
			return nil, false
		}
		u: kernel.Utf8_State
		if !kernel.utf8_stop(T, b, false, &u, false, k) {
			return nil, false
		}
		return bs[k + 1:], true
	}
}

when !NO_SIMD {
	// Bits of `ESCAPE_CLASSES`, the byte classes `string_escaped` tells escapes apart by.
	@(private = "file")
	ESC_LETTER :: 0x0f
	@(private = "file")
	ESC_U :: 0x10
	@(private = "file")
	ESC_HEX :: 0x60
	@(private = "file")
	ESC_D :: 0x80

	@(private = "file", rodata)
	ESCAPE_CLASSES := kernel.Nibble_Table {
		lo = {0x20, 0x60, 0x6d, 0x60, 0xe8, 0x70, 0x64, 0x20, 0x20, 0x20, 0x00, 0x00, 0x02, 0x00, 0x04, 0x01},
		hi = {0x00, 0x00, 0x01, 0x20, 0xc0, 0x02, 0xc4, 0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00},
	}
}

// The length of the escape at the backslash `e` that the block reader accepts, a one-letter escape, a `\u` escape
// outside the surrogates or a surrogate pair, and 0 for any other.
@(private, require_results)
escape_len :: #force_inline proc "contextless" (e, end: [^]u8) -> u64 {
	_, n := spell.string_escape(e, intrinsics.ptr_sub(end, e))
	return u64(n)
}

// As `escape_len`, with the credit the escape saves: its source bytes less the bytes its code point decodes to. Only
// a short escaped key asks for it, so no other string pays for the code point's length.
@(private = "file", require_results)
escape_credit :: #force_inline proc "contextless" (e, end: [^]u8) -> (n: u64, credit: u32) {
	r, m := spell.string_escape(e, intrinsics.ptr_sub(end, e))
	if m == 0 {
		return 0, 0
	}
	return u64(m), u32(m) - rune_len(r)
}

// The number of UTF-8 bytes the code point `r` (`0 <= r <= 0x10FFFF`) encodes to.
@(private = "file", require_results)
rune_len :: #force_inline proc "contextless" (r: rune) -> u32 {
	return 1 + u32(r >= 0x80) + u32(r >= 0x800) + u32(r >= 0x10000)
}

// The bytes that end a run of plain string bytes, 1 for `"`, `\`, control bytes and bytes past 0x7F.
@(private = "file", rodata)
STOP := [256]u8 {
	0 ..< 0x20 = 1,
	'"' = 1,
	'\\' = 1,
	0x80 ..= 0xff = 1,
}
