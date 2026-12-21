package spell

// Zero-dependency RFC 2673 / RFC 4291 IPv4 and IPv6 parsers shared by query and schema validation.

// Parses an RFC 2673 §3.2 dotted-quad IPv4 address (`7..=15` bytes, no leading zeros).
@(require_results)
parse_ip4 :: proc "contextless" (s: string) -> (out: [4]u8, ok: bool) {
	if len(s) < 7 || len(s) > 15 { return {}, false }
	i := 0
	for part in 0 ..< 4 {
		if part > 0 {
			if i >= len(s) || s[i] != '.' { return {}, false }
			i += 1
		}
		start := i
		val := 0
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			val = val * 10 + int(s[i] - '0')
			i += 1
			if i - start > 3 || val > 255 { return {}, false }
		}
		if i == start || (i - start > 1 && s[start] == '0') { return {}, false }
		out[part] = u8(val)
	}
	if i != len(s) { return {}, false }
	return out, true
}

// Parses an RFC 4291 §2.2 IPv6 address (`2..=45` bytes, no zone IDs, brackets, or ports).
@(require_results)
parse_ip6 :: proc "contextless" (s: string) -> (out: [16]u8, ok: bool) {
	if len(s) < 2 || len(s) > 45 { return {}, false }
	words: [8]u16
	groups, gap_at, i := 0, -1, 0
	if s[0] == ':' {
		if s[1] != ':' { return {}, false }
		gap_at = 0
		i = 2
		if i == len(s) { return {}, true }
	}
	for i < len(s) {
		if groups == 8 { return {}, false }
		start := i
		val := u16(0)
		for i < len(s) && HEX_NIBBLE[s[i]] < 16 {
			if i - start >= 4 { return {}, false }
			val = (val << 4) | u16(HEX_NIBBLE[s[i]])
			i += 1
		}
		if i < len(s) && s[i] == '.' {
			if groups > 6 { return {}, false }
			ip4, ip4_ok := parse_ip4(s[start:])
			if !ip4_ok { return {}, false }
			words[groups] = (u16(ip4[0]) << 8) | u16(ip4[1])
			words[groups + 1] = (u16(ip4[2]) << 8) | u16(ip4[3])
			groups += 2
			break
		}
		if i == start { return {}, false }
		words[groups] = val
		groups += 1
		if i == len(s) { break }
		if s[i] != ':' { return {}, false }
		i += 1
		if i == len(s) { return {}, false }
		if s[i] == ':' {
			if gap_at >= 0 { return {}, false }
			gap_at = groups
			i += 1
			if i == len(s) { break }
		}
	}
	if gap_at >= 0 {
		if groups > 7 { return {}, false }
		zeros := 8 - groups
		for j in 0 ..< gap_at {
			out[j * 2] = u8(words[j] >> 8)
			out[j * 2 + 1] = u8(words[j])
		}
		for j in gap_at ..< groups {
			dst := j + zeros
			out[dst * 2] = u8(words[j] >> 8)
			out[dst * 2 + 1] = u8(words[j])
		}
	} else {
		if groups != 8 { return {}, false }
		for j in 0 ..< 8 {
			out[j * 2] = u8(words[j] >> 8)
			out[j * 2 + 1] = u8(words[j])
		}
	}
	return out, true
}
