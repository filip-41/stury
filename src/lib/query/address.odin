package query

import "core:strings"
import "stury:lib/base/spell"

// IP address texts: IPv4 in dotted decimal and IPv6 by RFC 4291 section 2.2, with no zone and no brackets.
// Every `v` below is a string, which the caller checked.

@(private = "file")
Address :: union {
	[4]u8,
	[16]u8,
}

@(private = "file")
parse_address :: proc "contextless" (s: string) -> (a: Address, ok: bool) {
	if ip4, ok4 := spell.parse_ip4(s); ok4 {
		return ip4, true
	}
	if ip6, ok6 := spell.parse_ip6(s); ok6 {
		return ip6, true
	}
	return nil, false
}

@(private = "file", require_results)
address_of :: proc(h: ^Heap, v: Value) -> (a: Address, status: Status) {
	ok: bool
	if a, ok = parse_address(text_of(v)); !ok {
		return nil, fail(h, .Parse, .Address, v, detail = "is not an IP address")
	}
	return a, .Ok
}

// Whether string `v` is an IPv4 or IPv6 address, false for any other value.
ip_valid :: proc(v: Value) -> bool {
	if !is_text(v) {
		return false
	}
	_, ok := parse_address(text_of(v))
	return ok
}

// The class of address `v`: "loopback", "private", "link-local", "multicast", "unspecified" (all zero), or "global",
// which is every other address, the remaining reserved ranges not told apart. An IPv4-mapped IPv6 address is classed
// as its IPv4.
@(require_results)
ip_class :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	a := address_of(h, v) or_return
	return text_borrowed(class_of(a)), .Ok
}

@(private = "file")
unmap_ip4 :: proc "contextless" (b: [16]u8) -> (out: [4]u8, ok: bool) {
	for i in 0 ..< 10 {
		if b[i] != 0 { return {}, false }
	}
	if b[10] != 0xFF || b[11] != 0xFF { return {}, false }
	return {b[12], b[13], b[14], b[15]}, true
}

@(private = "file")
class_of :: proc(a: Address) -> string {
	switch v in a {
	case [4]u8:
		switch {
		case v == {}:
			return "unspecified"
		case v[0] == 127:
			return "loopback"
		case v[0] == 10, v[0] == 172 && v[1] & 0xF0 == 16, v[0] == 192 && v[1] == 168:
			return "private"
		case v[0] == 169 && v[1] == 254:
			return "link-local"
		case v[0] & 0xF0 == 224:
			return "multicast"
		}
	case [16]u8:
		if mapped, ok := unmap_ip4(v); ok {
			return class_of(mapped)
		}
		b := v
		zeros := true
		for c in b[:15] {
			zeros &&= c == 0
		}
		switch {
		case zeros && b[15] == 0:
			return "unspecified"
		case zeros && b[15] == 1:
			return "loopback"
		case b[0] == 0xFF:
			return "multicast"
		case b[0] & 0xFE == 0xFC:
			return "private"
		case b[0] == 0xFE && b[1] & 0xC0 == 0x80:
			return "link-local"
		}
	}
	return "global"
}

@(private = "file")
write_ip4 :: proc "contextless" (dst: []u8, pos: ^int, ip: [4]u8) {
	for oct, i in ip {
		if i > 0 { dst[pos^] = '.'; pos^ += 1 }
		pos^ += spell.put_u64(&dst[pos^], u64(oct))
	}
}

@(private = "file")
write_hex_u16 :: proc "contextless" (dst: []u8, pos: ^int, val: u16) {
	hex := "0123456789abcdef"
	tmp: [4]u8
	n := 0
	x := val
	for {
		tmp[n] = hex[x & 0xF]
		n += 1
		x >>= 4
		if x == 0 { break }
	}
	for i := n - 1; i >= 0; i -= 1 {
		dst[pos^] = tmp[i]
		pos^ += 1
	}
}

// The canonical text of address `v`: dotted decimal, or RFC 5952 for IPv6, which is lowercase hex without leading
// zeros, the longest run of two or more zero groups (the first of equals) written `::`, and an IPv4-mapped address
// with its IPv4 part dotted (section 5).
@(require_results)
ip_canonical :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	a := address_of(h, v) or_return
	// The longest text is an IPv6 address of eight four-digit groups.
	buf: [40]u8
	n := 0
	switch val in a {
	case [4]u8:
		write_ip4(buf[:], &n, val)
	case [16]u8:
		if mapped, ok := unmap_ip4(val); ok {
			copy(buf[:], "::ffff:")
			n = 7
			write_ip4(buf[:], &n, mapped)
		} else {
			words: [8]u16
			for i in 0 ..< 8 {
				words[i] = (u16(val[i * 2]) << 8) | u16(val[i * 2 + 1])
			}
			best_start, best_len := -1, 0
			for i := 0; i < 8; {
				if words[i] != 0 { i += 1; continue }
				j := i + 1
				for j < 8 && words[j] == 0 { j += 1 }
				if j - i >= 2 && j - i > best_len {
					best_start, best_len = i, j - i
				}
				i = j
			}
			for i := 0; i < 8; {
				if i == best_start {
					buf[n] = ':'; buf[n + 1] = ':'
					n += 2
					i += best_len
					continue
				}
				if i > 0 && !(best_start >= 0 && i == best_start + best_len) {
					buf[n] = ':'
					n += 1
				}
				write_hex_u16(buf[:], &n, words[i])
				i += 1
			}
		}
	}
	return text_value(h, string(buf[:n]))
}

// Whether address `v` is in the network `cidr`, `address/length`. An address of the other family is not.
@(require_results)
ip_in_cidr :: proc(h: ^Heap, v, cidr: Value) -> (res: bool, status: Status) {
	bad_cidr :: proc(h: ^Heap, cidr: Value) -> (bool, Status) {
		return false, fail(h, .Parse, .Address, cidr, detail = "is not a CIDR network")
	}
	a := address_of(h, v) or_return
	text_string := text_of(cidr) if is_text(cidr) else ""
	slash := strings.index_byte(text_string, '/')
	if slash <= 0 || slash + 1 >= len(text_string) {
		return bad_cidr(h, cidr)
	}
	net_addr, addr_ok := parse_address(text_string[:slash])
	if !addr_ok {
		return bad_cidr(h, cidr)
	}
	plen_str := text_string[slash + 1:]
	if len(plen_str) > 1 && plen_str[0] == '0' {
		return bad_cidr(h, cidr)
	}
	plen, pok := decimal_below(plen_str, 1000)
	if !pok {
		return bad_cidr(h, cidr)
	}
	switch n in net_addr {
	case [4]u8:
		if plen > 32 {
			return bad_cidr(h, cidr)
		}
		b, same := a.([4]u8)
		nb, bb := n, b
		return same && bytes_match_prefix(nb[:], bb[:], int(plen)), .Ok
	case [16]u8:
		if plen > 128 {
			return bad_cidr(h, cidr)
		}
		b, same := a.([16]u8)
		nb, bb := n, b
		return same && bytes_match_prefix(nb[:], bb[:], int(plen)), .Ok
	}
	return false, .Ok
}

@(private = "file")
bytes_match_prefix :: proc "contextless" (a, b: []u8, bits: int) -> bool {
	full := bits / 8
	for i in 0 ..< full {
		if a[i] != b[i] {
			return false
		}
	}
	rem := uint(bits % 8)
	if rem > 0 {
		mask := u8(0xFF) << (8 - rem)
		if (a[full] & mask) != (b[full] & mask) {
			return false
		}
	}
	return true
}
