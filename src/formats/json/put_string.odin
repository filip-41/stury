package json

import "base:intrinsics"
import "core:simd"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/ops/write"

// Unified JSON string escaping and quoting for `write`, `tokens`, `marshal`, and `dump`.
// Uses 16-byte SIMD fast paths on little-endian SIMD targets and falls back to SWAR-8 / scalar loops elsewhere.

@(private)
JSON_V :: #simd[16]u8

@(private)
JSON_PAD :: JSON_V(0x61)

@(private)
JSON_PAD_WORD :: u64(0x6161616161616161)

@(private)
JSON_MID_MAX :: write.ROOM_MAX - 18

@(private)
JSON_SEGMENT :: 512

// The high bit of each of eight bytes, set for bytes past 0x7F.
@(private)
ASCII_BYTES :: u64(0x8080808080808080)

@(private, rodata)
HEX_DIGITS := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'}

// Branchless JSON escape table: low bytes hold the escaped ASCII sequence, high byte holds its length (1, 2, or 6).
@(private, rodata)
JSON_ESC_SEQ := [256]u64le{
	0x060030303030755c, 0x060031303030755c, 0x060032303030755c, 0x060033303030755c, 0x060034303030755c, 0x060035303030755c, 0x060036303030755c, 0x060037303030755c,
	0x020000000000625c, 0x020000000000745c, 0x0200000000006e5c, 0x060062303030755c, 0x020000000000665c, 0x020000000000725c, 0x060065303030755c, 0x060066303030755c,
	0x060030313030755c, 0x060031313030755c, 0x060032313030755c, 0x060033313030755c, 0x060034313030755c, 0x060035313030755c, 0x060036313030755c, 0x060037313030755c,
	0x060038313030755c, 0x060039313030755c, 0x060061313030755c, 0x060062313030755c, 0x060063313030755c, 0x060064313030755c, 0x060065313030755c, 0x060066313030755c,
	0x0100000000000020, 0x0100000000000021, 0x020000000000225c, 0x0100000000000023, 0x0100000000000024, 0x0100000000000025, 0x0100000000000026, 0x0100000000000027,
	0x0100000000000028, 0x0100000000000029, 0x010000000000002a, 0x010000000000002b, 0x010000000000002c, 0x010000000000002d, 0x010000000000002e, 0x010000000000002f,
	0x0100000000000030, 0x0100000000000031, 0x0100000000000032, 0x0100000000000033, 0x0100000000000034, 0x0100000000000035, 0x0100000000000036, 0x0100000000000037,
	0x0100000000000038, 0x0100000000000039, 0x010000000000003a, 0x010000000000003b, 0x010000000000003c, 0x010000000000003d, 0x010000000000003e, 0x010000000000003f,
	0x0100000000000040, 0x0100000000000041, 0x0100000000000042, 0x0100000000000043, 0x0100000000000044, 0x0100000000000045, 0x0100000000000046, 0x0100000000000047,
	0x0100000000000048, 0x0100000000000049, 0x010000000000004a, 0x010000000000004b, 0x010000000000004c, 0x010000000000004d, 0x010000000000004e, 0x010000000000004f,
	0x0100000000000050, 0x0100000000000051, 0x0100000000000052, 0x0100000000000053, 0x0100000000000054, 0x0100000000000055, 0x0100000000000056, 0x0100000000000057,
	0x0100000000000058, 0x0100000000000059, 0x010000000000005a, 0x010000000000005b, 0x0200000000005c5c, 0x010000000000005d, 0x010000000000005e, 0x010000000000005f,
	0x0100000000000060, 0x0100000000000061, 0x0100000000000062, 0x0100000000000063, 0x0100000000000064, 0x0100000000000065, 0x0100000000000066, 0x0100000000000067,
	0x0100000000000068, 0x0100000000000069, 0x010000000000006a, 0x010000000000006b, 0x010000000000006c, 0x010000000000006d, 0x010000000000006e, 0x010000000000006f,
	0x0100000000000070, 0x0100000000000071, 0x0100000000000072, 0x0100000000000073, 0x0100000000000074, 0x0100000000000075, 0x0100000000000076, 0x0100000000000077,
	0x0100000000000078, 0x0100000000000079, 0x010000000000007a, 0x010000000000007b, 0x010000000000007c, 0x010000000000007d, 0x010000000000007e, 0x060066373030755c,
	0x0100000000000080, 0x0100000000000081, 0x0100000000000082, 0x0100000000000083, 0x0100000000000084, 0x0100000000000085, 0x0100000000000086, 0x0100000000000087,
	0x0100000000000088, 0x0100000000000089, 0x010000000000008a, 0x010000000000008b, 0x010000000000008c, 0x010000000000008d, 0x010000000000008e, 0x010000000000008f,
	0x0100000000000090, 0x0100000000000091, 0x0100000000000092, 0x0100000000000093, 0x0100000000000094, 0x0100000000000095, 0x0100000000000096, 0x0100000000000097,
	0x0100000000000098, 0x0100000000000099, 0x010000000000009a, 0x010000000000009b, 0x010000000000009c, 0x010000000000009d, 0x010000000000009e, 0x010000000000009f,
	0x01000000000000a0, 0x01000000000000a1, 0x01000000000000a2, 0x01000000000000a3, 0x01000000000000a4, 0x01000000000000a5, 0x01000000000000a6, 0x01000000000000a7,
	0x01000000000000a8, 0x01000000000000a9, 0x01000000000000aa, 0x01000000000000ab, 0x01000000000000ac, 0x01000000000000ad, 0x01000000000000ae, 0x01000000000000af,
	0x01000000000000b0, 0x01000000000000b1, 0x01000000000000b2, 0x01000000000000b3, 0x01000000000000b4, 0x01000000000000b5, 0x01000000000000b6, 0x01000000000000b7,
	0x01000000000000b8, 0x01000000000000b9, 0x01000000000000ba, 0x01000000000000bb, 0x01000000000000bc, 0x01000000000000bd, 0x01000000000000be, 0x01000000000000bf,
	0x01000000000000c0, 0x01000000000000c1, 0x01000000000000c2, 0x01000000000000c3, 0x01000000000000c4, 0x01000000000000c5, 0x01000000000000c6, 0x01000000000000c7,
	0x01000000000000c8, 0x01000000000000c9, 0x01000000000000ca, 0x01000000000000cb, 0x01000000000000cc, 0x01000000000000cd, 0x01000000000000ce, 0x01000000000000cf,
	0x01000000000000d0, 0x01000000000000d1, 0x01000000000000d2, 0x01000000000000d3, 0x01000000000000d4, 0x01000000000000d5, 0x01000000000000d6, 0x01000000000000d7,
	0x01000000000000d8, 0x01000000000000d9, 0x01000000000000da, 0x01000000000000db, 0x01000000000000dc, 0x01000000000000dd, 0x01000000000000de, 0x01000000000000df,
	0x01000000000000e0, 0x01000000000000e1, 0x01000000000000e2, 0x01000000000000e3, 0x01000000000000e4, 0x01000000000000e5, 0x01000000000000e6, 0x01000000000000e7,
	0x01000000000000e8, 0x01000000000000e9, 0x01000000000000ea, 0x01000000000000eb, 0x01000000000000ec, 0x01000000000000ed, 0x01000000000000ee, 0x01000000000000ef,
	0x01000000000000f0, 0x01000000000000f1, 0x01000000000000f2, 0x01000000000000f3, 0x01000000000000f4, 0x01000000000000f5, 0x01000000000000f6, 0x01000000000000f7,
	0x01000000000000f8, 0x01000000000000f9, 0x01000000000000fa, 0x01000000000000fb, 0x01000000000000fc, 0x01000000000000fd, 0x01000000000000fe, 0x01000000000000ff,
}

// Whether byte `c` requires escaping inside a JSON string.
@(private)
needs_escape :: #force_inline proc "contextless" (c: u8, $ESCAPE_DEL: bool) -> bool {
	when ESCAPE_DEL {
		return c < 0x20 || c == '"' || c == '\\' || c == 0x7f
	} else {
		return c < 0x20 || c == '"' || c == '\\'
	}
}

// Writes the `\u` escapes of code point `r`, past ASCII, at `p`: a surrogate pair past U+FFFF. Returns their length.
@(private)
rune_units :: #force_inline proc "contextless" (p: [^]u8, r: rune) -> int #no_bounds_check {
	if r >= 0x10000 {
		c := u32(r) - 0x10000
		return u_escape(p, 0xD800 + c >> 10) + u_escape(p[6:], 0xDC00 + c & 0x3FF)
	}
	return u_escape(p, u32(r))
}

// Writes `\u` and the four lowercase hex digits of `unit` at `p` and returns 6.
@(private)
u_escape :: #force_inline proc "contextless" (p: [^]u8, unit: u32) -> int #no_bounds_check {
	p[0], p[1] = '\\', 'u'
	p[2], p[3], p[4], p[5] = HEX_DIGITS[unit >> 12 & 15], HEX_DIGITS[unit >> 8 & 15], HEX_DIGITS[unit >> 4 & 15], HEX_DIGITS[unit & 15]
	return 6
}

// Writes byte `c` with its shortest JSON escape at `p` (needs >= 8 writable bytes) and returns its length.
@(private)
escape_into :: #force_inline proc "contextless" (p: [^]u8, c: u8) -> int #no_bounds_check {
	seq := JSON_ESC_SEQ[c]
	intrinsics.unaligned_store((^u64le)(p), seq)
	return int(seq >> 56)
}

// The first offset from `i` of a byte of `s` that a JSON string cannot hold as itself, a quote, a backslash or a control
// byte, and with `past_ascii` set to `ASCII_BYTES` a byte past 0x7F too, else `len(s)`.
@(private)
escape_from :: #force_inline proc "contextless" (s: []u8, i: int, past_ascii: u64, $ESCAPE_DEL: bool) -> int #no_bounds_check {
	i := i
	// Eight bytes at a time while none needs an escape. A byte past 0x7F never flags unless `past_ascii` says so, and the
	// lowest flagged byte is a byte below 0x20, a quote or a backslash, as a borrow only flags bytes above a true one.
	for i + 8 <= len(s) {
		v := u64(intrinsics.unaligned_load((^u64le)(raw_data(s[i:]))))
		ONES :: u64(0x0101010101010101)
		quote := v ~ (ONES * '"')
		slash := v ~ (ONES * '\\')
		low := (v - ONES * 0x20) | (quote - ONES) | (slash - ONES)
		when ESCAPE_DEL {
			del := v ~ (ONES * 0x7f)
			low |= (del - ONES)
		}
		hit := low & ~v & ASCII_BYTES | v & past_ascii
		if hit != 0 {
			i += int(intrinsics.count_trailing_zeros(hit) >> 3)
			break
		}
		i += 8
	}
	for i < len(s) && !needs_escape(s[i], ESCAPE_DEL) && (s[i] < 0x80 || past_ascii == 0) {
		i += 1
	}
	return i
}

// Nibble-lookup tables for JSON escape classification on arm64 (`tbl` avoids a 4th compare for 0x7f).
// Bit 0: control (< 0x20, plus >= 0x80 in `JSON_DIRTY_HI`), bit 1: '"', bit 2: '\\', bit 3: 0x7f.
@(private)
JSON_ESC_LO :: JSON_V{
	0x01, 0x01, 0x03, 0x01, 0x01, 0x01, 0x01, 0x01,
	0x01, 0x01, 0x01, 0x01, 0x05, 0x01, 0x01, 0x09,
}

@(private)
JSON_ESC_HI :: JSON_V{
	0x01, 0x01, 0x02, 0x00, 0x00, 0x04, 0x00, 0x08,
	0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
}

@(private)
JSON_DIRTY_HI :: JSON_V{
	0x01, 0x01, 0x02, 0x00, 0x00, 0x04, 0x00, 0x08,
	0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
}

// Whether any lane in `v` (masked by `live`, 0xFF/0x00 per lane) needs escaping (`< 0x20`, `"`, `\`, `0x7f`) or is non-ASCII (`>= 0x80`).
// On arm64, `v - 0x20` maps clean printable ASCII (`0x20..0x7e`) to `0x00..0x5e` and maps `< 0x20` and `>= 0x7f` to `>= 0x5f`,
// avoiding an extra `+ 1` vector op before `umaxv`.
@(private)
json_dirty16_masked :: #force_inline proc "contextless" (v, live: JSON_V) -> bool {
	when ODIN_ARCH == .arm64 {
		m := ((v - JSON_V(0x20)) | simd.lanes_eq(v, JSON_V('"')) | simd.lanes_eq(v, JSON_V('\\'))) & live
		return simd.reduce_max(m) >= 0x5f
	} else {
		m := (kernel.control_or_high(v, true) | simd.lanes_eq(v, JSON_V('"')) | simd.lanes_eq(v, JSON_V('\\'))) & live
		return kernel.any_lane16(m)
	}
}

// Whether any lane in `v` needs escaping (`< 0x20`, `"`, `\`, `0x7f`) or is non-ASCII (`>= 0x80`).
@(private)
json_dirty16 :: #force_inline proc "contextless" (v: JSON_V) -> bool {
	when ODIN_ARCH == .arm64 {
		hit := simd.runtime_swizzle(JSON_ESC_LO, v & JSON_V(0x0f)) & simd.runtime_swizzle(JSON_DIRTY_HI, simd.shr(v, JSON_V(4)))
		return !kernel.all_zero(hit)
	} else {
		return kernel.any_lane16(kernel.control_or_high(v, true) | simd.lanes_eq(v, JSON_V('"')) | simd.lanes_eq(v, JSON_V('\\')))
	}
}

// Writes `s` at `p` (needs >= 64 writable bytes) when clean ASCII <= 32 B; returns bytes written or 0 to delegate.
@(private)
fast_put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
	when NO_SIMD || ODIN_ENDIAN != .Little {
		return 0
	} else {
		n := len(s)
		if n == 0 {
			p[0], p[1] = '"', '"'
			return 2
		}
		src := raw_data(s)
		if n < 16 {
			v, live, ok := kernel.head16(src, n)
			if !ok {
				v, live = json_short_block(src, n), JSON_V(0xFF)
			}
			if !json_dirty16_masked(v, live) {
				p[0] = '"'
				kernel.store16(p[1:], v)
				p[1 + n] = '"'
				return n + 2
			}
		} else if n <= 32 {
			v0 := kernel.load16(src)
			v1 := kernel.load16(src[n - 16:])
			when ODIN_ARCH == .arm64 {
				eq := (simd.lanes_eq(v0, JSON_V('"')) | simd.lanes_eq(v0, JSON_V('\\'))) |
					(simd.lanes_eq(v1, JSON_V('"')) | simd.lanes_eq(v1, JSON_V('\\')))
				clean := simd.reduce_max(simd.max(v0 - JSON_V(0x20), v1 - JSON_V(0x20)) | eq) < 0x5f
			} else {
				d0 := kernel.control_or_high(v0, true) | simd.lanes_eq(v0, JSON_V('"')) | simd.lanes_eq(v0, JSON_V('\\'))
				d1 := kernel.control_or_high(v1, true) | simd.lanes_eq(v1, JSON_V('"')) | simd.lanes_eq(v1, JSON_V('\\'))
				clean := !kernel.any_lane16(d0 | d1)
			}
			if clean {
				p[0] = '"'
				kernel.store16(p[1:], v0)
				kernel.store16(p[1 + n - 16:], v1)
				p[1 + n] = '"'
				return n + 2
			}
		}
		return 0
	}
}

// Writes valid UTF-8 `s` per RFC 8785 §3.2.2.2 (shortest escapes, raw U+007F and non-ASCII UTF-8); false on invalid UTF-8.
@(private, require_results)
put_string_jcs :: proc(out: ^write.Out, s: string) -> bool {
	if out.err != nil {
		return true
	}
	if p := write.room(out, 64); p != nil {
		if wrote := fast_put_string_inline(p, s); wrote > 0 {
			out.cursor += wrote
			return true
		}
	} else {
		return true
	}
	return put_string_slow(out, s, 0, false, true, false)
}

// Writes valid UTF-8 `s` as a JSON string, escaping non-ASCII code points under `ascii`.
@(private)
put_string :: #force_inline proc(out: ^write.Out, ascii: bool, s: string) {
	if out.err != nil {
		return
	}
	if p := write.room(out, 64); p != nil {
		if wrote := fast_put_string_inline(p, s); wrote > 0 {
			out.cursor += wrote
			return
		}
	} else {
		return
	}
	if ascii {
		_ = put_string_long_fast(out, s, true, false)
	} else {
		_ = put_string_long_fast(out, s, false, false)
	}
}

// Copies clean ASCII `s` (`len(s) >= 16`) with quotes into `p` (needs >= `len(s) + 18` writable bytes).
// Returns `(true, len(s))` on full copy, or `(false, prefix)` with `s[:prefix]` already copied at `p[1:]`.
@(private, require_results)
put_clean_ascii_mid :: #force_inline proc "contextless" (p: [^]u8, s: string) -> (clean: bool, prefix: int) #no_bounds_check {
	n := len(s)
	src := raw_data(s)
	if src[0] >= 0x80 {
		return false, 0
	}
	i := 0
	for ; i + 16 < n; i += 16 {
		v := kernel.load16(src[i:])
		if json_dirty16(v) {
			return false, i
		}
		kernel.store16(p[1 + i:], v)
	}
	v := kernel.load16(src[n - 16:])
	if json_dirty16(v) {
		return false, i
	}
	kernel.store16(p[1 + n - 16:], v)
	p[0], p[1 + n] = '"', '"'
	return true, n
}

// Writes strings via 16-byte SIMD copies while pure ASCII; falls back to `put_string_mixed` (UTF-8)
// or `put_string_slow` (ASCII / scalar WASM / big-endian), reusing any clean prefix already copied.
@(private)
put_string_long_fast :: #force_no_inline proc(out: ^write.Out, s: string, $ASCII, $VALIDATE_UTF8: bool) -> bool #no_bounds_check {
	i := 0
	when !NO_SIMD {
		n := len(s)
		if n >= 16 && n <= JSON_MID_MAX && raw_data(s)[0] < 0x80 {
			p := write.room(out, n + 18)
			if intrinsics.expect(p == nil, false) {
				return true
			}
			clean: bool
			if clean, i = put_clean_ascii_mid(p, s); clean {
				out.cursor += n + 2
				return true
			}
		}
	}
	when !ASCII && !NO_SIMD && ODIN_ENDIAN == .Little {
		return put_string_mixed(out, s, i, VALIDATE_UTF8)
	} else {
		return put_string_slow(out, s, i, ASCII, VALIDATE_UTF8, true)
	}
}

when !NO_SIMD && ODIN_ENDIAN == .Little {
	// Writes escaped and/or non-ASCII strings in 16-byte SIMD blocks using `JSON_ESC_SEQ`.
	// When `VALIDATE_UTF8` is true, validates UTF-8 inline via `kernel.utf8_window` on already-loaded vectors.
	@(private, enable_target_feature = STATE_FEATURES)
	put_string_mixed :: #force_no_inline proc(out: ^write.Out, s: string, i0: int, $VALIDATE_UTF8: bool) -> bool #no_bounds_check {
		n := len(s)
		src := raw_data(s)
		if i0 > 0 {
			// Caller (`put_string_long_fast`) already reserved `n + 18` bytes and copied `src[:i0]` at `out.buf[out.cursor + 1:]`.
			out.buf[out.cursor] = '"'
			out.cursor += 1 + i0
		}
		when VALIDATE_UTF8 {
			prev, bad: JSON_V
			high := false
		}
		for i := i0; i < n; {
			if out.err != nil {
				return true
			}
			end := min(i + JSON_SEGMENT, n)
			base := write.room(out, 6 * (end - i + 16) + 18)
			if intrinsics.expect(base == nil, false) {
				return true
			}
			o := 0
			if i == 0 {
				base[0] = '"'
				o = 1
			}
			for i < end {
				left := n - i
				v := kernel.load16(src[i:]) if left >= 16 else json_short_block(src[i:], left)
				take := min(left, 16)
				when VALIDATE_UTF8 {
					h := !kernel.is_ascii16(v)
					if h || high {
						bad |= kernel.utf8_window(prev, v)
					}
					prev, high = v, h
				}
				when ODIN_ARCH == .arm64 {
					esc := simd.runtime_swizzle(JSON_ESC_LO, v & JSON_V(0x0f)) & simd.runtime_swizzle(JSON_ESC_HI, simd.shr(v, JSON_V(4)))
					has_esc := !kernel.all_zero(esc)
				} else {
					esc := simd.lanes_lt(v, JSON_V(0x20)) | simd.lanes_eq(v, JSON_V('"')) | simd.lanes_eq(v, JSON_V('\\')) | simd.lanes_eq(v, JSON_V(0x7f))
					has_esc := kernel.any_lane16(esc)
				}
				if has_esc {
					o = json_put_esc16(base[o:], v) + o - (16 - take)
				} else {
					kernel.store16(base[o:], v)
					o += take
				}
				i += take
			}
			if end == n {
				when VALIDATE_UTF8 {
					if high {
						bad |= kernel.utf8_window(prev, JSON_PAD)
					}
					if !kernel.all_zero(bad) {
						return false
					}
				}
				base[o] = '"'
				o += 1
			}
			out.cursor += o
		}
		return true
	}

	// Loads `n` (`0 < n < 16`) bytes from `src` within `[0, n)` and pads remaining lanes with `'a'`.
	@(private)
	json_short_block :: #force_inline proc "contextless" (src: [^]u8, n: int) -> JSON_V #no_bounds_check {
		low, high := JSON_PAD_WORD, JSON_PAD_WORD
		switch {
		case n > 8:
			low = u64(intrinsics.unaligned_load((^u64le)(src)))
			last := u64(intrinsics.unaligned_load((^u64le)(src[n - 8:])))
			high = last >> (8 * u64(16 - n)) | JSON_PAD_WORD << (8 * u64(n - 8))
		case n == 8:
			low = u64(intrinsics.unaligned_load((^u64le)(src)))
		case n >= 4:
			first := u64(intrinsics.unaligned_load((^u32le)(src)))
			last := u64(intrinsics.unaligned_load((^u32le)(src[n - 4:])))
			low = first | last << (8 * u64(n - 4)) | JSON_PAD_WORD << (8 * u64(n))
		case n > 0:
			mid := n / 2
			low = u64(src[0]) | u64(src[mid]) << (8 * u64(mid)) | u64(src[n - 1]) << (8 * u64(n - 1)) | JSON_PAD_WORD << (8 * u64(n))
		}
		return transmute(JSON_V)[2]u64{low, high}
	}

	@(private)
	json_put_esc16 :: #force_inline proc "contextless" (dst: [^]u8, v: JSON_V) -> int #no_bounds_check {
		pos := 0
		blk := transmute([16]u8)v
		for c in blk {
			seq := JSON_ESC_SEQ[c]
			intrinsics.unaligned_store((^u64le)(dst[pos:]), seq)
			pos += int(seq >> 56)
		}
		return pos
	}
}

// Validates UTF-8 of `s[i0:]` (when `VALIDATE_UTF8`) and writes the string, reusing the clean ASCII prefix `s[:i0]`
// already copied past `out.cursor` when `i0 > 0`.
@(private, cold)
put_string_slow :: #force_no_inline proc(out: ^write.Out, s: string, i0: int, $ASCII: bool, $VALIDATE_UTF8: bool, $ESCAPE_DEL: bool) -> bool #no_bounds_check {
	when VALIDATE_UTF8 {
		if !kernel.utf8_valid((transmute([]u8)s)[i0:]) {
			return false
		}
	}
	if i0 > 0 {
		p := write.room(out, 1)
		if p == nil {
			return true
		}
		p[0] = '"'
		out.cursor += 1 + i0
	} else {
		write.put_byte(out, '"')
	}
	when ASCII {
		put_ascii_body(out, s[i0:])
	} else {
		put_escaped_body_scalar(out, (transmute([]u8)s)[i0:], ESCAPE_DEL)
	}
	write.put_byte(out, '"')
	return true
}

@(private)
put_escaped_body_scalar :: proc(out: ^write.Out, b: []u8, $ESCAPE_DEL: bool) #no_bounds_check {
	run, i := 0, 0
	for out.err == nil {
		i = escape_from(b, i, 0, ESCAPE_DEL)
		if i >= len(b) {
			break
		}
		write.put(out, b[run:i])
		p := write.room(out, 8)
		if p == nil {
			return
		}
		out.cursor += escape_into(p, b[i])
		i += 1
		run = i
	}
	write.put(out, b[run:])
}

@(private)
put_ascii_body :: proc(out: ^write.Out, s: string) #no_bounds_check {
	b := transmute([]u8)s
	run, i := 0, 0
	for out.err == nil {
		i = escape_from(b, i, ASCII_BYTES, true)
		if i >= len(b) {
			break
		}
		write.put(out, b[run:i])
		p := write.room(out, 12)
		if p == nil {
			return
		}
		if b[i] < 0x80 {
			out.cursor += escape_into(p, b[i])
			i += 1
		} else {
			r, size := utf8.decode_rune(b[i:])
			out.cursor += rune_units(p, r)
			i += size
		}
		run = i
	}
	write.put(out, b[run:])
}

// Writes `s` (valid UTF-8) with each character past ASCII as a `\u` escape and all ASCII bytes as written.
// When `UNESCAPE_LS` is true (JSON/JSON5 string spans), strips an odd preceding backslash and skips escaped U+2028/U+2029.
@(private)
put_ascii_span :: proc(out: ^write.Out, s: []u8, $UNESCAPE_LS: bool) #no_bounds_check {
	run, i := 0, 0
	for i < len(s) && out.err == nil {
		for i + 8 <= len(s) && u64(intrinsics.unaligned_load((^u64le)(raw_data(s[i:])))) & ASCII_BYTES == 0 {
			i += 8
		}
		for i < len(s) && s[i] < 0x80 {
			i += 1
		}
		if i >= len(s) {
			break
		}
		end := i
		when UNESCAPE_LS {
			back := 0
			for end - back > run && s[end - back - 1] == '\\' {
				back += 1
			}
			if back & 1 == 1 {
				end -= 1
				if is_line_separator(s[i:]) {
					i += 3
				}
			}
		}
		write.put(out, s[run:end])
		for i < len(s) && s[i] >= 0x80 {
			p := write.room(out, 12)
			if p == nil {
				return
			}
			r, size := utf8.decode_rune(s[i:])
			out.cursor += rune_units(p, r)
			i += size
		}
		run = i
	}
	write.put(out, s[run:])
}
