package jq

import "core:net"
import "core:strings"
import "stury:lib/query"

// IP address texts: IPv4 in dotted decimal and IPv6 by RFC 4291 section 2.2, with no zone and no brackets, read and
// written by `core:net`. Every `v` below is a string, which the caller checked.

// Whether `s` may go to `core:net` as an address with nothing but its digits: that package reads `a.b.c.d:port` and
// `[a]:port` as an address with a port, an IPv4 address of fewer than four parts, and one with an empty part at its
// end. A leading zero in a part it refuses itself.
@(private = "file")
bare_address :: proc(s: string) -> bool {
	colons := strings.count(s, ":")
	if len(s) == 0 || colons == 1 || strings.contains_any(s, "[]%") {
		return false
	}
	if s[len(s) - 1] == '.' || s[len(s) - 1] == ':' && !strings.has_suffix(s, "::") || s[0] == ':' && !strings.has_prefix(s, "::") {
		return false
	}
	dotted := s[strings.last_index_byte(s, ':') + 1:]
	if colons > 0 && !strings.contains_rune(dotted, '.') {
		return true
	}
	return strings.count(dotted, ".") == 3 && !strings.has_prefix(dotted, ".") && !strings.has_suffix(dotted, ".") &&
		!strings.contains(dotted, "..")
}

@(private = "file")
parse_address :: proc(s: string) -> (a: net.Address, ok: bool) {
	if !bare_address(s) {
		return nil, false
	}
	// `core:net` takes at most six colons before a dotted tail, which a leading `::` and five groups pass. That `::`
	// stands for one zero group there, so the address reads the same with it written `0:`. Reject `:::` and a second
	// `::`, which stripping one leading `:` would otherwise turn into a valid address.
	if strings.has_prefix(s, "::") && len(s) > 2 && s[2] != ':' && !strings.contains(s[2:], "::") && strings.count(s, ":") == 7 && strings.contains_rune(s, '.') {
		buf: [64]u8
		if len(s) >= len(buf) {
			return nil, false
		}
		buf[0] = '0'
		n := copy(buf[1:], s[1:])
		a = net.parse_address(string(buf[:n + 1]))
		return a, a != nil
	}
	a = net.parse_address(s)
	return a, a != nil
}

@(private = "file", require_results)
address_of :: proc(h: ^query.Heap, v: query.Value) -> (a: net.Address, status: query.Status) {
	ok: bool
	if a, ok = parse_address(query.text_of(v)); !ok {
		return nil, query.fail(h, .Parse, .Address, v, detail = "is not an IP address")
	}
	return a, .Ok
}

// Whether string `v` is an IPv4 or IPv6 address, false for any other value.
ip_valid :: proc(v: query.Value) -> bool {
	if !query.is_text(v) {
		return false
	}
	_, ok := parse_address(query.text_of(v))
	return ok
}

// The class of address `v`: "loopback", "private", "link-local", "multicast", "unspecified" (all zero), or "global",
// which is every other address, the remaining reserved ranges not told apart. An IPv4-mapped IPv6 address is classed
// as its IPv4.
@(require_results)
ip_class :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	a := address_of(h, v) or_return
	return query.text_borrowed(class_of(a)), .Ok
}

@(private = "file")
class_of :: proc(a: net.Address) -> string {
	switch v in a {
	case net.IP4_Address:
		switch {
		case v == net.IP4_Address{}:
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
	case net.IP6_Address:
		if mapped, ok := net.unmap_ip4(v); ok {
			return class_of(mapped)
		}
		b := transmute([16]u8)v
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

// The canonical text of address `v`: dotted decimal, or RFC 5952 for IPv6, which is lowercase hex without leading
// zeros, the longest run of two or more zero groups (the first of equals) written `::`, and an IPv4-mapped address
// with its IPv4 part dotted (section 5).
@(require_results)
ip_canonical :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	a := address_of(h, v) or_return
	// The longest text is an IPv6 address of eight four-digit groups.
	buf: [40]u8
	b := strings.builder_from_bytes(buf[:])
	return query.text_value(h, net.address_to_string_builder(a, &b))
}

// Whether address `v` is in the network `cidr`, `address/length`. An address of the other family is not.
@(require_results)
ip_in_cidr :: proc(h: ^query.Heap, v, cidr: query.Value) -> (res: bool, status: query.Status) {
	bad_cidr :: proc(h: ^query.Heap, cidr: query.Value) -> (bool, query.Status) {
		return false, query.fail(h, .Parse, .Address, cidr, detail = "is not a CIDR network")
	}
	a := address_of(h, v) or_return
	text := query.text_of(cidr) if query.is_text(cidr) else ""
	slash := strings.index_byte(text, '/')
	if slash <= 0 || slash + 1 >= len(text) {
		return bad_cidr(h, cidr)
	}
	net_addr, addr_ok := parse_address(text[:slash])
	if !addr_ok {
		return bad_cidr(h, cidr)
	}
	plen_str := text[slash + 1:]
	if len(plen_str) > 3 || (len(plen_str) > 1 && plen_str[0] == '0') {
		return bad_cidr(h, cidr)
	}
	plen, pok := decimal_below(plen_str, 1000)
	if !pok {
		return bad_cidr(h, cidr)
	}
	switch n in net_addr {
	case net.IP4_Address:
		if plen > 32 {
			return bad_cidr(h, cidr)
		}
		b, same := a.(net.IP4_Address)
		nb, bb := n, b
		return same && bytes_match_prefix(nb[:], bb[:], int(plen)), .Ok
	case net.IP6_Address:
		if plen > 128 {
			return bad_cidr(h, cidr)
		}
		b, same := a.(net.IP6_Address)
		nb, bb := transmute([16]u8)n, transmute([16]u8)b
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
