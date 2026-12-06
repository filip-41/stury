// `simd` is unused on `kernel.NO_SIMD` targets, where string scans take byte loops.
#+vet !unused-imports
package json

import "base:intrinsics"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Multi-block SIMD string validation (`string_span`) and exact byte-at-a-time string/escape fallback
// (`string_exact`, `escape_exact`). Short/probed/escaped-block string scans live in `strings.odin`.

// One past the closing quote of the string at `p` and its spelling, or the fault. The CPU's block reader tries first,
// and `string_exact` settles what it refuses. A string the block reader accepts is a JSON5 string of the same span.
@(private, require_results)
string_long :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p, end: [^]u8) -> (q: [^]u8, spelling: u16, kind: tape.Fault_Kind) {
	when NO_SIMD {
		return string_exact_in(w, p, end)
	} else {
		when S == .Json5 {
			if w.refused >= BLOCK_RETIRE {
				w.refused = w.refused + 1 if w.refused < BLOCK_RETIRE + BLOCK_RETRY else BLOCK_RETIRE - 1
				return string_exact_in(w, p, end)
			}
		}
		ok: bool
		q, spelling, ok = string_block(w, p, end, '"')
		if !ok {
			when S == .Json5 {
				w.refused += 1
			}
			return string_exact_in(w, p, end)
		}
		when S == .Json5 {
			if w.refused != 0 {
				w.refused -= 1
			}
		}
		return q, spelling, .None
	}
}

// `Walk.refused` counts the strings the block reader of `string_long` refused, less the strings it read. A JSON or
// JSONC text is refused only at a fault or a tolerated byte, so only a JSON5 walk keeps the count, raised by JSON5's
// own escapes. From `BLOCK_RETIRE` on, `string_long` and `st_string_escaped` leave double-quoted value strings to the
// byte reader (single-quoted JSON5 strings and escaped keys do not consult `w.refused`), and each such string counts
// on, until `BLOCK_RETRY` of them have passed and the next string tries the block reader again.
@(private)
BLOCK_RETIRE :: 16
@(private = "file")
BLOCK_RETRY :: 64

// `string_exact` for the walk `w`, which marks the walk when its tolerances took a byte of the string.
@(private, require_results)
string_exact_in :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p, end: [^]u8) -> (q: [^]u8, spelling: u16, kind: tape.Fault_Kind) {
	q, spelling, kind = string_exact(S == .Json5, p, end, w.tolerate)
	if kind == .Truncated {
		when LAX {
			if piece_more(w) {
				quote := p[0] if S == .Json5 else '"'
				w.piece[0].s.cut = {lo = at(w, p), on = at(w, q), spelling = spelling, part = CUT_STRING, quote = quote}
			}
		}
		return end, 0, .Truncated
	}
	w.tolerated ||= spelling & tape.SPELLING_LAX != 0
	return
}

// The `string_span` of the CPU's tier, for a string closed by `quote`.
@(private, require_results)
string_block :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p, end: [^]u8, $quote: u8) -> ([^]u8, u16, bool) {
	when NO_SIMD {
		return nil, 0, false
	} else when ODIN_ARCH == .amd64 {
		switch w.tier {
		case .V3:
			return string_span_v3(p, end, quote)
		case .V2:
			return string_span_v2(p, end, quote)
		}
		return nil, 0, false
	} else {
		return string_span_base(p, end, quote)
	}
}

when !NO_SIMD {
	// `string_span` has a copy per tier, each out of line with its tier's target features, since the states are built
	// for the floor tier.
	when ODIN_ARCH == .amd64 {
		@(private = "file", require_results, enable_target_feature = kernel.FEATURES[.V2])
		string_span_v2 :: #force_no_inline proc "contextless" (p, end: [^]u8, $quote: u8) -> ([^]u8, u16, bool) {
			return string_span(.V2, p, end, quote)
		}
		@(private = "file", require_results, enable_target_feature = kernel.FEATURES[.V3])
		string_span_v3 :: #force_no_inline proc "contextless" (p, end: [^]u8, $quote: u8) -> ([^]u8, u16, bool) {
			return string_span(.V3, p, end, quote)
		}
	} else {
		@(private = "file", require_results)
		string_span_base :: #force_no_inline proc "contextless" (p, end: [^]u8, $quote: u8) -> ([^]u8, u16, bool) {
			return string_span(.Base, p, end, quote)
		}
	}

	// One past the closing quote `quote` of the string at `p` and its spelling, `SPELLING_DECODE` or `SPELLING_ASCII`,
	// with `ok == true`, or `ok == false` when the block reader cannot vouch for it (a control byte, an escape it does
	// not accept, invalid UTF-8, a non-over-readable `< 64`-byte tail, or the text's end), which `string_exact`
	// settles. Blocks are read back to back from `p + 1`, so the UTF-8 state carries from one to the next. Kept leaf
	// (no calls) by bailing page-boundary `< 64`-byte tails to `string_exact`.
	@(private = "file", require_results)
	string_span :: #force_inline proc "contextless" ($T: kernel.Tier, p, end: [^]u8, $quote: u8) -> (q: [^]u8, spelling: u16, ok: bool) #no_bounds_check {
		bs := p[1:]
		skip: u64
		// Cleared by an escape or a block with a byte past 0x7F. A block with a stop before the last holds an escape.
		spelling = tape.SPELLING_ASCII
		u: kernel.Utf8_State
		// Whether the last block had a byte past 0x7F. An ASCII block after one closes the UTF-8 state.
		high: bool
		for {
			live := u64(intrinsics.ptr_sub(end, bs))
			b: kernel.Block
			if live >= 64 {
				b = kernel.load(bs)
			} else if live > 0 {
				when ODIN_SANITIZER_FLAGS != {} {
					return nil, 0, false
				} else {
					if uintptr(bs) & 4095 > 4096 - 64 {
						return nil, 0, false
					}
					// Safe to over-read 64 bytes within `bs`'s 4 KiB page. Zeroing lanes `live ..< 64` does double
					// duty: zeros are ASCII to the UTF-8 state, and `0x00 < 0x20` guarantees a stop past `live` (since
					// `escape_len` bounds `k + n <= live`), so `k >= live` always terminates before `bs = bs[64:]` can
					// advance past `end`.
					W :: #simd[64]u8
					when ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32 {
						raw := kernel.load(bs)
						i := simd.indices(V)
						lv := V(u8(live))
						b = {
							simd.bit_and(raw[0], simd.lanes_lt(i, lv)),
							simd.bit_and(raw[1], simd.lanes_lt(i + V(16), lv)),
							simd.bit_and(raw[2], simd.lanes_lt(i + V(32), lv)),
							simd.bit_and(raw[3], simd.lanes_lt(i + V(48), lv)),
						}
					} else {
						b = transmute(kernel.Block)simd.bit_and(transmute(W)kernel.load(bs), simd.lanes_lt(simd.indices(W), W(u8(live))))
					}
				}
			} else {
				return nil, 0, false
			}
			sv := kernel.either(kernel.either(kernel.eq(b, quote), kernel.eq(b, '\\')), kernel.below(b, 0x20))
			ascii := kernel.is_ascii(b)
			has_stop: bool
			stop: u64
			when ODIN_ARCH == .amd64 {
				// Pack before the branch so LLVM does not keep a 64-lane predicate live across the CFG edge and scalarize it.
				stop = kernel.pack(sv)
				has_stop = skip != 0 || stop != 0
			} else {
				// A block with no stop is skipped without packing its mask, unless an escape ran into it.
				has_stop = skip != 0 || kernel.any_lane(sv)
			}
			if has_stop {
				when ODIN_ARCH == .amd64 {
					stop &= max(u64) << skip
				} else {
					stop = kernel.pack(sv) & (max(u64) << skip)
				}
				skip = 0
				for stop != 0 {
					k := intrinsics.count_trailing_zeros(stop)
					if k >= live {
						return nil, 0, false
					}
					c := bs[k]
					if c == quote {
						// The string ends in this block, so `utf8_stop` judges its bytes up to the quote and none past it.
						if !kernel.utf8_stop(T, b, ascii, &u, high, k) {
							return nil, 0, false
						}
						if intrinsics.expect(spelling == tape.SPELLING_ASCII && !ascii, false) {
							if ~kernel.pack(kernel.below(b, 0x80)) & (u64(1) << k - 1) != 0 {
								spelling = 0
							}
						}
						return bs[k + 1:], spelling, true
					}
					if c != '\\' {
						return nil, 0, false
					}
					n := escape_len(bs[k:], end)
					if n == 0 {
						return nil, 0, false
					}
					spelling = tape.SPELLING_DECODE
					k += n
					if k >= 64 {
						skip = k - 64
						break
					}
					stop &= max(u64) << k
				}
			} else if !ascii {
				spelling &~= tape.SPELLING_ASCII
			}
			kernel.utf8_next(T, b, ascii, &u, &high)
			bs = bs[64:]
		}
	}
}

// One past the closing quote of the string at `p` and its spelling, or the fault at the first byte that breaks it, read
// one byte at a time. JSON's string closes at `"`, holds no control byte and uses the escapes of `escape_exact`. A JSON5
// string closes at its own quote, `"` or `'`, uses the escapes of `escape5` and holds any byte but CR and LF. With
// `.Invalid_Utf8` in `tol` an ill-formed sequence is passed by its maximal subpart and the string is
// `SPELLING_LAX`, while a sequence the text's end cuts short leaves the string open, `Truncated`. With
// `.Lone_Surrogate` an escape of a surrogate half with no partner is passed and the string is `SPELLING_LAX` as well.
@(private, cold, require_results)
string_exact :: #force_no_inline proc "contextless" ($json5: bool, p, end: [^]u8, tol: tape.Tolerances) -> (q: [^]u8, spelling: u16, kind: tape.Fault_Kind) {
	return string_exact_on(json5, p[0] if json5 else '"', p[1:], end, tol, tape.SPELLING_ASCII)
}

// `string_exact` read on from `q` inside a string closed by `quote`, outside an escape and a UTF-8 sequence, with the
// spelling so far, which is `SPELLING_ASCII` at the string's start. A string the text's end cuts short gives
// `Truncated` and the spelling so far at the place it can be read on from: the escape or sequence the end cuts, or else
// the last character, as a JSON5 escape is judged by the byte after it.
@(private, require_results)
string_exact_on :: #force_inline proc "contextless" ($json5: bool, quote: u8, q, end: [^]u8, tol: tape.Tolerances, spelling: u16) -> ([^]u8, u16, tape.Fault_Kind) #no_bounds_check {
	q, spelling := q, spelling
	last := q
	for {
		if q >= end {
			return last, spelling, .Truncated
		}
		last = q
		c := q[0]
		switch {
		case c == quote:
			return q[1:], spelling, .None
		case c == '\\':
			r: [^]u8
			k: tape.Fault_Kind
			lone: bool
			when json5 {
				r, k, lone = escape5(q, end, tol)
			} else {
				r, k, lone = escape_exact(q, end, tol)
			}
			if k == .Truncated {
				return q, spelling, k
			}
			if k != .None {
				return r, 0, k
			}
			spelling = spelling &~ tape.SPELLING_ASCII | tape.SPELLING_DECODE
			if lone {
				spelling |= tape.SPELLING_LAX
			}
			when json5 {
				spelling |= 0 if spell.ESCAPED[q[1]] != 0 || q[1] == 'u' else SPELLING_JSON5
			}
			q = r
		case (c == '\n' || c == '\r') if json5 else c < 0x20:
			return q, 0, .Bad_Char
		case c < 0x80:
			q = q[1:]
		case:
			spelling &~= tape.SPELLING_ASCII
			r, k := spell.utf8_char(q, end)
			if k == .Bad_Char && .Invalid_Utf8 in tol {
				spelling |= tape.SPELLING_DECODE | tape.SPELLING_LAX
				r, k = spell.utf8_subpart(q, end), .None
			}
			if k == .Truncated {
				return q, spelling, k
			}
			if k != .None {
				return r, 0, k
			}
			q = r
		}
	}
}

// One past the escape at the backslash `e`, or `Bad_Escape` at a bad letter or hex digit or at the backslash of a lone
// surrogate half, or `Truncated` when the text ends first. With `.Lone_Surrogate` in `tol` a lone half is passed, one
// past its four digits, and `lone` says so.
@(private, require_results)
escape_exact :: #force_inline proc "contextless" (e, end: [^]u8, tol: tape.Tolerances) -> (q: [^]u8, kind: tape.Fault_Kind, lone: bool) #no_bounds_check {
	q = e[1:]
	if q >= end {
		return end, .Truncated, false
	}
	if spell.ESCAPED[q[0]] != 0 {
		return q[1:], .None, false
	}
	if q[0] != 'u' {
		return q, .Bad_Escape, false
	}
	unit: u32
	if unit, q, kind = escape_digits(q[1:], end, 4); kind != .None {
		return q, kind, false
	}
	if spell.low_surrogate(unit) {
		if .Lone_Surrogate in tol {
			return q, .None, true
		}
		return e, .Bad_Escape, false
	}
	if spell.high_surrogate(unit) {
		// `\`, `u` and a low half's four digits in turn, each refused at its own byte, so a text cut inside them gives
		// `Truncated` where a wrong byte gives `Bad_Escape`.
		for i in 0 ..< 6 {
			if q[i:] >= end {
				return end, .Truncated, false
			}
			h := spell.HEX_NIBBLE[q[i]]
			ok := q[i] == ('\\' if i == 0 else 'u') if i < 2 else (h == 0xd if i == 2 else (h - 0xc < 4 if i == 3 else h != 0xff))
			if !ok {
				if .Lone_Surrogate in tol {
					return q, .None, true
				}
				return e, .Bad_Escape, false
			}
		}
		q = q[6:]
	}
	return q, .None, false
}

// The value of the `n` hex digits at `q` and one past them, or `Bad_Escape` at the first that is no hex digit, or
// `Truncated` when the text ends first.
@(private, require_results)
escape_digits :: #force_inline proc "contextless" (q, end: [^]u8, $n: int) -> (unit: u32, r: [^]u8, kind: tape.Fault_Kind) #no_bounds_check {
	r = q
	for _ in 0 ..< n {
		if r >= end {
			return unit, end, .Truncated
		}
		h := spell.HEX_NIBBLE[r[0]]
		if h == 0xff {
			return unit, r, .Bad_Escape
		}
		unit = unit << 4 | u32(h)
		r = r[1:]
	}
	return
}
