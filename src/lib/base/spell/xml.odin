package spell

import "base:intrinsics"
import "stury:lib/base/kernel"

// Shared XML 1.0 / 1.1 character, control-byte, noncharacter, and predefined/numeric entity reference validation.

// Outcome of parsing a standalone XML character or basic entity reference.
Xml_Char_Ref_Status :: enum u8 {
	Ok,
	Truncated, // reached `end` before the closing `;`
	Syntax,    // missing digits, non-digit before `;`, missing `;`, or non-predefined name
	Illegal,   // parsed code point is not a legal XML `Char`
}

// Whether `cp` is an XML `Char`: under XML 1.0 tab, LF, CR, U+0020..=U+D7FF, U+E000..=U+FFFD, U+10000..=U+10FFFF;
// under XML 1.1 any U+0001..=U+D7FF, U+E000..=U+FFFD, U+10000..=U+10FFFF (excluding U+0000 and noncharacters).
@(require_results)
xml_char_legal :: #force_inline proc "contextless" (cp: u32, xml_11 := false) -> bool {
	if xml_11 {
		return 0x1 <= cp && cp <= 0xd7ff || 0xe000 <= cp && cp <= 0xfffd || 0x1_0000 <= cp && cp <= 0x10_ffff
	}
	return cp == 0x9 || cp == 0xa || cp == 0xd || 0x20 <= cp && cp <= 0xd7ff || 0xe000 <= cp && cp <= 0xfffd || 0x1_0000 <= cp && cp <= 0x10_ffff
}

// Whether ASCII byte `c` (< 0x80) is an illegal literal XML control character: `< 0x20` other than tab/LF/CR
// (and additionally `0x7F` under XML 1.1).
@(require_results)
xml_is_illegal_ctrl :: #force_inline proc "contextless" (c: u8, xml_11 := false) -> bool {
	return (c < 0x20 && c != '\t' && c != '\n' && c != '\r') || (xml_11 && c == 0x7f)
}

// Whether the UTF-8 sequence at `p`, where `p[0]` is 0xEF, is U+FFFE (`EF BF BE`) or U+FFFF (`EF BF BF`),
// the two noncharacters XML's `Char` production excludes that UTF-8 allows. Bytes past `end` are not read.
@(require_results)
xml_non_char :: #force_inline proc "contextless" (p, end: [^]u8) -> bool #no_bounds_check {
	return intrinsics.ptr_sub(end, p) >= 3 && p[1] == 0xbf && (p[2] == 0xbe || p[2] == 0xbf)
}

// Scans `b` for illegal XML 1.0 control bytes (< 0x20 except tab/LF/CR) and UTF-8 U+FFFE/U+FFFF.
// Returns `(bad_pos, has_high)` where `bad_pos >= 0` is the first illegal byte offset, or `-1` if valid.
@(require_results)
xml_scan_ctrl_and_high :: #force_inline proc "contextless" (b: []u8) -> (bad_pos: int, has_high: bool) #no_bounds_check {
	n := len(b)
	if n == 0 {
		return -1, false
	}
	p := raw_data(b)
	end := p[n:]
	i := 0
	when !kernel.NO_SIMD {
		for i + 16 <= n {
			if kernel.all_zero(kernel.control_or_high(kernel.load16(p[i:]), false)) {
				i += 16
				continue
			}
			chunk_end := i + 16
			for j := i; j < chunk_end; j += 1 {
				c := p[j]
				if c < 0x20 {
					if c != '\t' && c != '\n' && c != '\r' { return j, has_high }
				} else if c >= 0x80 {
					has_high = true
					if c == 0xef && xml_non_char(p[j:], end) {
						return j, has_high
					}
				}
			}
			i = chunk_end
		}
	}
	for ; i < n; i += 1 {
		c := p[i]
		if c < 0x20 {
			if c != '\t' && c != '\n' && c != '\r' { return i, has_high }
		} else if c >= 0x80 {
			has_high = true
			if c == 0xef && xml_non_char(p[i:], end) {
				return i, has_high
			}
		}
	}
	return -1, has_high
}

// The character a predefined XML entity (`lt`, `gt`, `amp`, `apos`, `quot`) stands for, by name without `&`/`;`.
@(require_results)
xml_predefined_entity :: #force_inline proc "contextless" (name: []u8) -> (r: rune, ok: bool) {
	switch string(name) {
	case "lt":   return '<', true
	case "gt":   return '>', true
	case "amp":  return '&', true
	case "apos": return '\'', true
	case "quot": return '"', true
	}
	return 0, false
}

// Matches one of the five predefined XML entity references (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`) at `p`
// (where `p[0]` is `&` and `p <= end`). Returns byte length `n` (`4..=6`) and decoded byte `ch`, or `(0, 0)`.
@(require_results)
xml_predefined_ref :: #force_inline proc "contextless" (p, end: [^]u8) -> (n: int, ch: u8) #no_bounds_check {
	room := intrinsics.ptr_sub(end, p)
	if room >= 4 {
		switch p[1] {
		case 'a':
			if room >= 5 && p[2] == 'm' && p[3] == 'p' && p[4] == ';' {
				return 5, '&'
			}
			if room >= 6 && p[2] == 'p' && p[3] == 'o' && p[4] == 's' && p[5] == ';' {
				return 6, '\''
			}
		case 'l':
			if p[2] == 't' && p[3] == ';' {
				return 4, '<'
			}
		case 'g':
			if p[2] == 't' && p[3] == ';' {
				return 4, '>'
			}
		case 'q':
			if room >= 6 && p[2] == 'u' && p[3] == 'o' && p[4] == 't' && p[5] == ';' {
				return 6, '"'
			}
		}
	}
	return 0, 0
}

// Parses and validates a numeric XML character reference starting at `p` (where `p[0] == '&'`, `p[1] == '#'`,
// and `p + 2 <= end`). Returns byte length `n` (including `&` and `;`), decoded rune `r`, and status.
// XML 1.0 §4.1 requires lowercase `x` for hexadecimal references (`&#x...;`).
@(require_results)
xml_char_ref :: #force_inline proc "contextless" (p, end: [^]u8, xml_11 := false) -> (n: int, r: rune, status: Xml_Char_Ref_Status) #no_bounds_check {
	q := p[2:]
	base := u32(10)
	if q < end && q[0] == 'x' {
		base = 16
		q = q[1:]
	}
	digits := q
	cp: u32
	for q < end {
		d := u32(HEX_NIBBLE[q[0]])
		if d >= base {
			break
		}
		cp = min(cp * base + d, 0x11_0000)
		q = q[1:]
	}
	if q >= end {
		return 0, 0, .Truncated
	}
	if q == digits || q[0] != ';' {
		return 0, 0, .Syntax
	}
	if !xml_char_legal(cp, xml_11) {
		return 0, 0, .Illegal
	}
	return intrinsics.ptr_sub(q, p) + 1, rune(cp), .Ok
}

// Parses and validates a standalone XML reference (one of the five predefined entities or a numeric character
// reference) starting at `p` (where `p[0] == '&'` and `p <= end`).
// On `.Ok`, returns total byte length `n` (including `&` and `;`) and decoded rune `r`.
@(require_results)
xml_basic_ref :: #force_inline proc "contextless" (p, end: [^]u8, xml_11 := false) -> (n: int, r: rune, status: Xml_Char_Ref_Status) #no_bounds_check {
	if pn, ch := xml_predefined_ref(p, end); pn > 0 {
		return pn, rune(ch), .Ok
	}
	if intrinsics.ptr_sub(end, p) < 2 {
		return 0, 0, .Truncated
	}
	if p[1] == '#' {
		return xml_char_ref(p, end, xml_11)
	}
	return 0, 0, .Syntax
}

// Validates every `&...;` reference in `raw` as a standalone XML entity (predefined or numeric `CharRef`).
// Returns the byte offset of the first invalid `&`, or `-1` if all references are valid.
@(require_results)
xml_validate_basic_entities :: proc "contextless" (raw: []u8, xml_11 := false) -> int #no_bounds_check {
	if len(raw) == 0 {
		return -1
	}
	p := raw_data(raw)
	end := p[len(raw):]
	i := 0
	for i < len(raw) {
		if raw[i] != '&' {
			i += 1
			continue
		}
		rn, _, st := xml_basic_ref(p[i:], end, xml_11)
		if st != .Ok {
			return i
		}
		i += rn
	}
	return -1
}
