package msgpack

import "base:intrinsics"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Text rendering for MessagePack binary number nodes (`node_text`) and MessagePack Timestamp `ext -1` payloads.

@(private)
TIMESTAMP_TEXT_ROOM :: 48

// Decimal digits of the MessagePack integer starting `span`, in `buf` (requires >= 24 bytes).
@(private)
integer_text :: proc "contextless" (span: []u8, buf: []u8) -> string {
	n := integer_value(span)
	k := spell.put_u64(raw_data(buf), n.bits) if n.kind == .Uint else spell.put_i64(raw_data(buf), i64(n.bits))
	return string(buf[:k])
}

// Returns `("", false)` for non-finite floats (NaN/±Inf).
@(private)
number_text :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (string, bool) {
	span := src[t.lo:t.lo + u64(t.n)]
	room := number_room(t)
	if len(buf) < room {
		return "", false
	}
	if t.spelling & tape.NUMBER_KIND == NUMBER_FLOAT {
		return spell.float64_text(transmute(f64)float_bits(span), buf)
	}
	return integer_text(span, buf), true
}

// Returns 40 for floats (matching CBOR; jq's longest binary64 text is 35 B) and 24 for integers.
@(private)
number_room :: proc "contextless" (t: tape.Node) -> int {
	if t.spelling & tape.NUMBER_KIND == NUMBER_FLOAT {
		return 40
	}
	return 24
}

@(private)
timestamp_decode :: #force_inline proc "contextless" (payload: []u8) -> (sec: i64, nsec: u32, ok: bool) #no_bounds_check {
	switch len(payload) {
	case 4:
		s := intrinsics.unaligned_load((^u32be)(raw_data(payload)))
		return i64(u32(s)), 0, true
	case 8:
		data := u64(intrinsics.unaligned_load((^u64be)(raw_data(payload))))
		ns := u32(data >> 34)
		if ns > 999_999_999 {
			return 0, 0, false
		}
		return i64(data & 0x3_FFFF_FFFF), ns, true
	case 12:
		ns := u32(intrinsics.unaligned_load((^u32be)(raw_data(payload))))
		if ns > 999_999_999 {
			return 0, 0, false
		}
		s := i64(intrinsics.unaligned_load((^i64be)(raw_data(payload)[4:])))
		return s, ns, true
	}
	return 0, 0, false
}

// Formats a valid MessagePack Timestamp payload in UTC RFC 3339 (or extended ISO-8601 outside years 0..9999) into `buf`.
@(private)
timestamp_text :: proc "contextless" (payload: []u8, buf: []u8) -> (string, bool) #no_bounds_check {
	if len(buf) < TIMESTAMP_TEXT_ROOM {
		return "", false
	}
	sec, nsec, ok := timestamp_decode(payload)
	if !ok {
		return "", false
	}
	if n, ok2 := spell.put_rfc3339_utc_sec(buf, sec, nsec); ok2 {
		return string(buf[:n]), true
	}
	days := sec / 86400
	rem := sec % 86400
	if rem < 0 {
		days -= 1
		rem += 86400
	}
	w := 0
	if sec > 0 {
		buf[0] = '+'
		w = 1
	}
	dn, dok := spell.format_date_days(days, buf[w:])
	if !dok { return "", false }
	w += dn
	buf[w] = 'T'
	w += 1
	tn, tok := spell.format_time_of_day(rem * 1_000_000_000 + i64(nsec), 9, true, buf[w:])
	if !tok { return "", false }
	return string(buf[:w + tn]), true
}
