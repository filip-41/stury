package spell

import "base:intrinsics"
import "base:runtime"

// Single-letter JSON escape table, indexed by the byte after `\`; 0 for `u` and invalid escapes.
@(rodata)
ESCAPED: [256]u8 = {
	'"'  = '"',
	'\\' = '\\',
	'/'  = '/',
	'b'  = '\b',
	'f'  = '\f',
	'n'  = '\n',
	'r'  = '\r',
	't'  = '\t',
}

// Hex digit value, or 0xFF for non-hex bytes.
@(rodata)
HEX_NIBBLE: [256]u8 = {
	0 ..< '0' = 0xFF, ':' ..< 'A' = 0xFF, 'G' ..< 'a' = 0xFF, 'g' ..= 0xFF = 0xFF,
	'0' = 0, '1' = 1, '2' = 2, '3' = 3, '4' = 4, '5' = 5, '6' = 6, '7' = 7, '8' = 8, '9' = 9,
	'A' = 10, 'B' = 11, 'C' = 12, 'D' = 13, 'E' = 14, 'F' = 15,
	'a' = 10, 'b' = 11, 'c' = 12, 'd' = 13, 'e' = 14, 'f' = 15,
}

// Parses two hex digits `(a, b)` into one byte. `val` is unspecified when `!ok`.
@(require_results)
hex_byte :: #force_inline proc "contextless" (a, b: u8) -> (val: u8, ok: bool) {
	hi, lo := HEX_NIBBLE[a], HEX_NIBBLE[b]
	return hi << 4 | lo, (hi | lo) & 0xf0 == 0
}

// Parses four hex digits at `h` (caller ensures 4 readable bytes). `unit` is unspecified when `!ok`.
@(require_results)
hex4 :: #force_inline proc "contextless" (h: [^]u8) -> (unit: u32, ok: bool) #no_bounds_check {
	a := HEX_NIBBLE[h[0]]
	b := HEX_NIBBLE[h[1]]
	c := HEX_NIBBLE[h[2]]
	d := HEX_NIBBLE[h[3]]
	return u32(a) << 12 | u32(b) << 8 | u32(c) << 4 | u32(d), (a | b | c | d) & 0xf0 == 0
}

// Value of four validated hex digits at `h` (caller ensures all four are hex and readable).
@(require_results)
hex4_value :: #force_inline proc "contextless" (h: [^]u8) -> u32 {
	w := u32(intrinsics.unaligned_load((^u32be)(h)))
	v := (w & 0x0F0F_0F0F) + ((w >> 6) & 0x0101_0101) * 9
	p := (v | (v >> 4)) & 0x00FF_00FF
	return ((p >> 8) | p) & 0xFFFF
}

// Parses `count` hexadecimal digits at `s[lo:]`, returning the value, failing byte index `at`, and `ok`.
@(require_results)
hex_run :: #force_inline proc "contextless" (s: []u8, lo, count: int) -> (r: u32, at: int, ok: bool) #no_bounds_check {
	if lo < 0 || count < 0 || lo > len(s) || count > len(s) - lo {
		return 0, lo, false
	}
	for k in lo ..< lo + count {
		d := HEX_NIBBLE[s[k]]
		if d > 15 {
			return 0, k, false
		}
		r = (r << 4) | u32(d)
	}
	return r, lo + count, true
}

// Decodes a JSON escape starting at `\` (`e`), with `room` bytes left. Returns `n = 0` on error.
@(require_results)
string_escape :: #force_inline proc "contextless" (e: [^]u8, room: int) -> (r: rune, n: int) #no_bounds_check {
	if room < 2 {
		return 0, 0
	}
	if b := ESCAPED[e[1]]; b != 0 {
		return rune(b), 2
	}
	if e[1] != 'u' || room < 6 {
		return 0, 0
	}
	unit, ok := hex4(e[2:])
	if !ok {
		return 0, 0
	}
	if unit - 0xD800 >= 0x800 {
		return rune(unit), 6
	}
	if unit >= 0xDC00 || room < 12 || intrinsics.unaligned_load((^u16le)(e[6:])) != u16le('\\') | u16le('u') << 8 {
		return 0, 0
	}
	low, low_ok := hex4(e[8:])
	if !low_ok || !low_surrogate(low) {
		return 0, 0
	}
	return surrogate_pair(unit, low), 12
}

@(require_results)
surrogate_pair :: #force_inline proc "contextless" (high, low: u32) -> rune {
	return 0x10000 + rune(high - 0xD800) << 10 + rune(low - 0xDC00)
}

@(require_results)
high_surrogate :: #force_inline proc "contextless" (unit: u32) -> bool {
	return unit - 0xD800 < 0x400
}

@(require_results)
low_surrogate :: #force_inline proc "contextless" (unit: u32) -> bool {
	return unit - 0xDC00 < 0x400
}

@(rodata)
HEX_LOWER := "0123456789abcdef"
@(rodata)
HEX_UPPER := "0123456789ABCDEF"

// Appends an escaped string (JSON/TOML basic string or query normalized-path literal) to `out`,
// wrapped in `quote` when `emit_quotes` is true.
append_quoted_escaped :: proc(out: ^[dynamic]u8, s: string, quote: u8, escape_del := true, emit_quotes := true) -> runtime.Allocator_Error {
	extra := 2 if emit_quotes else 0
	if len(s) > max(int) - len(out) - extra {
		return .Out_Of_Memory
	}
	non_zero_reserve(out, len(out) + len(s) + extra) or_return
	if emit_quotes { append(out, quote) or_return }
	bytes := transmute([]u8)s
	run := 0
	for c, i in bytes {
		if c >= 0x20 && c != quote && c != '\\' && !(escape_del && c == 0x7F) {
			continue
		}
		esc: string
		switch c {
		case '\\': esc = `\\`
		case '\b': esc = `\b`
		case '\f': esc = `\f`
		case '\n': esc = `\n`
		case '\r': esc = `\r`
		case '\t': esc = `\t`
		}
		if i > run {
			append(out, ..bytes[run:i]) or_return
		}
		if len(esc) > 0 {
			append(out, esc) or_return
		} else if c == quote {
			append(out, '\\', quote) or_return
		} else {
			append(out, `\u00`) or_return
			append(out, HEX_LOWER[c >> 4], HEX_LOWER[c & 0xF]) or_return
		}
		run = i + 1
	}
	if run < len(bytes) {
		append(out, ..bytes[run:]) or_return
	}
	if emit_quotes { append(out, quote) or_return }
	return nil
}
