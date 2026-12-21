package yaml

import "base:intrinsics"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// YAML lexical number scanners and value parsing: decimal, radix (hex/octal/binary), underscored YAML 1.1 numbers,
// and forced-float coercions for `tape.Format.number`.

@(private = "file")
Dec_Scan :: struct {
	int_start, int_digits, frac_digits, int_raw: int,
	neg, has_plus, has_dot, has_e, has_under, first_zero, ok: bool,
}

@(private = "file")
scan_decimal_impl :: #force_inline proc "contextless" (text: []u8, $UNDER: bool) -> (d: Dec_Scan) #no_bounds_check {
	scan_digits :: #force_inline proc "contextless" (text: []u8, i: ^int, under: ^bool, $U: bool) -> int #no_bounds_check {
		cnt := 0
		for i^ < len(text) {
			c := text[i^]
			if c >= '0' && c <= '9' {
				cnt += 1; i^ += 1
			} else {
				when U {
					if c == '_' { under^ = true; i^ += 1; continue }
				}
				break
			}
		}
		return cnt
	}
	n := len(text)
	if n == 0 { return }
	i := 0
	if text[0] == '+' || text[0] == '-' {
		d.neg, d.has_plus, i = text[0] == '-', text[0] == '+', 1
		if i >= n { return }
	}
	when UNDER {
		if text[i] == '_' { return }
	}
	d.int_start = i
	d.first_zero = text[i] == '0'
	d.int_digits = scan_digits(text, &i, &d.has_under, UNDER)
	d.int_raw = i - d.int_start
	if i < n && text[i] == '.' {
		d.has_dot = true
		i += 1
		when UNDER {
			if i < n && text[i] == '_' && d.int_digits == 0 { return }
		}
		d.frac_digits = scan_digits(text, &i, &d.has_under, UNDER)
	}
	if d.int_digits + d.frac_digits == 0 { return }
	if i < n && (text[i] == 'e' || text[i] == 'E') {
		d.has_e = true
		i += 1
		if i < n && (text[i] == '+' || text[i] == '-') { i += 1 }
		es := i
		for i < n && text[i] >= '0' && text[i] <= '9' { i += 1 }
		if i == es { return }
	}
	if i != n { return }
	when UNDER {
		// In YAML 1.1, integers with leading `0` followed by non-octal digits (`08`, `09`) or `0_` stay strings.
		if !d.has_dot && !d.has_e && d.first_zero && d.int_raw > 1 { return }
	}
	d.ok = true
	return
}

// Single shared scanner for YAML 1.2 Core decimal grammar `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?`.
@(private)
scan_decimal :: #force_inline proc "contextless" (text: []u8) -> Dec_Scan {
	return scan_decimal_impl(text, false)
}

@(private)
all_digits :: proc "contextless" (s: []u8, base: u8) -> bool {
	if len(s) == 0 { return false }
	for b in s { if spell.HEX_NIBBLE[b] >= base { return false } }
	return true
}

@(private)
all_digits_under :: proc "contextless" (s: []u8, base: u8) -> bool #no_bounds_check {
	digits := 0
	for b in s {
		if b == '_' { continue }
		if spell.HEX_NIBBLE[b] >= base { return false }
		digits += 1
	}
	return digits > 0
}

// Scanner for YAML 1.1 decimal integers and floats (supports `_` in mantissa; skips sexagesimal).
@(private)
scan_decimal_11 :: proc "contextless" (text: []u8) -> Dec_Scan {
	return scan_decimal_impl(text, true)
}

@(private = "file", cold)
yaml_decimal :: #force_no_inline proc "contextless" (text: []u8) -> (num: spell.Number, ok: bool) #no_bounds_check {
	rest, neg := strip_sign(text)
	for len(rest) > 1 && rest[0] == '0' && rest[1] >= '0' && rest[1] <= '9' {
		rest = rest[1:]
	}
	n, nok := spell.number_loose(rest, 0, u64(len(rest)))
	if !nok { return }
	if neg {
		switch n.kind {
		case .Int:
			return {0 if n.bits == 0 else u64(0) - n.bits, .Int}, true
		case .Uint:
			if n.bits == u64(1) << 63 { return {n.bits, .Int}, true }
			return {transmute(u64)(-f64(n.bits)), .Float}, true
		case .Float:
			return {n.bits | (u64(1) << 63), .Float}, true
		case .Wide:
			return n, true
		}
	}
	return n, true
}

@(private)
strip_sign :: #force_inline proc "contextless" (s: []u8) -> (rest: []u8, neg: bool) #no_bounds_check {
	if len(s) > 0 && (s[0] == '+' || s[0] == '-') {
		return s[1:], s[0] == '-'
	}
	return s, false
}

@(private)
has_underscore :: #force_inline proc "contextless" (s: []u8) -> bool #no_bounds_check {
	for b in s { if b == '_' { return true } }
	return false
}

@(private)
radix_parts :: proc "contextless" (text: []u8, nk: Number_Spelling, spelling: u16) -> (digits: []u8, base: u64, neg, ok: bool) #no_bounds_check {
	rest, is_neg := strip_sign(text)
	if nk == .Octal || nk == .Quoted_Octal || (nk == .Block_Num && (spelling & BLOCK_NUM_OCTAL != 0)) {
		if len(rest) > 2 && rest[0] == '0' && rest[1] == 'o' { return rest[2:], 8, is_neg, true }
		if len(rest) > 1 && rest[0] == '0' { return rest[1:], 8, is_neg, true }
		return nil, 0, false, false
	}
	if len(rest) > 2 && rest[0] == '0' {
		switch rest[1] {
		case 'x': return rest[2:], 16, is_neg, true
		case 'o': return rest[2:], 8, is_neg, true
		case 'b': return rest[2:], 2, is_neg, true
		}
	}
	return nil, 0, false, false
}

@(private = "file")
strip_underscores :: proc "contextless" (s, dst: []u8) -> ([]u8, bool) #no_bounds_check {
	n := 0
	for b in s {
		if b == '_' { continue }
		if n >= len(dst) { return nil, false }
		dst[n] = b
		n += 1
	}
	return dst[:n], true
}

@(private = "file")
nonfinite_bits :: #force_inline proc "contextless" (neg, inf: bool) -> spell.Number {
	if inf {
		return {0x7ff0_0000_0000_0000 | u64(neg) << 63, .Float}
	}
	return {0x7ff8_0000_0000_0000, .Float}
}

@(private)
number_value :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	nk := Number_Spelling(t.spelling & tape.NUMBER_KIND)
	#partial switch nk {
	case .Plain:
		n, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
		return n
	case .Inf:
		return nonfinite_bits(t.n > 0 && src[t.lo] == '-', true)
	case .Nan, .Quoted_Nan:
		return nonfinite_bits(false, false)
	}
	return number_value_slow(src, t, nk)
}

@(private = "file", cold)
number_value_slow :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, nk: Number_Spelling) -> spell.Number #no_bounds_check {
	if scalar_needs_decode(t) {
		if t.n <= 256 {
			stack: [256]u8 = ---
			s, ok := decode_number_scalar_bytes(src[t.lo:][:t.n], t.spelling, stack[:])
			if !ok { return {kind = .Wide} }
			return number_value_text(transmute([]u8)s, nk, t.spelling)
		}
		return decode_number_big(src, t, nk)
	}
	return number_value_text(src[t.lo:][:t.n], nk, t.spelling)
}

@(private = "file", cold)
decode_number_big :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, nk: Number_Spelling) -> spell.Number #no_bounds_check {
	big: [4300]u8 = ---
	if s, ok := decode_number_scalar_bytes(src[t.lo:][:t.n], t.spelling, big[:]); ok {
		return number_value_text(transmute([]u8)s, nk, t.spelling)
	}
	// Fallback for >4300-byte decoded numbers: strip leading zeros/underscores while streaming.
	State :: struct {
		buf:      []u8,
		n:        int,
		seen_sig: bool,
		seen_dot: bool,
		over:     bool,
		sign:     u8,
	}
	st := State{buf = big[:]}
	ok := stream_number_scalar_bytes(src[t.lo:][:t.n], t.spelling, &st, proc "contextless" (p: rawptr, b: u8) -> bool {
		st := (^State)(p)
		if b == '_' { return true }
		if st.n == 0 && !st.seen_sig && (b == '+' || b == '-') {
			st.sign = b
			return true
		}
		if !st.seen_sig && !st.seen_dot {
			if b == '0' { return true }
			if b == '.' {
				st.seen_dot = true
				if st.sign == '-' { st.buf[st.n] = '-'; st.n += 1 }
				st.buf[st.n] = '0'; st.buf[st.n + 1] = '.'; st.n += 2
				return true
			}
			st.seen_sig = true
			if st.sign == '-' { st.buf[st.n] = '-'; st.n += 1 }
		}
		if st.n >= len(st.buf) { st.over = true; return false }
		st.buf[st.n] = b
		st.n += 1
		return true
	})
	if !ok || st.over { return {kind = .Wide} }
	if st.n == 0 { return {0, .Int} }
	return number_value_text(st.buf[:st.n], nk, t.spelling)
}

@(private = "file", cold)
decimal_underscored :: #force_no_inline proc "contextless" (text: []u8) -> (spell.Number, bool) #no_bounds_check {
	clean_buf: [4300]u8 = ---
	cleaned, ok := strip_underscores(text, clean_buf[:])
	if !ok { return {kind = .Wide}, true }
	num, dok := yaml_decimal(cleaned)
	return num, dok
}

@(private = "file")
number_value_text :: #force_inline proc "contextless" (text: []u8, nk: Number_Spelling, spelling: u16) -> spell.Number #no_bounds_check {
	if digits, base, neg, ok := radix_parts(text, nk, spelling); ok {
		return radix_number_signed(digits, base, neg)
	}
	if w := word_class_sign(text); w != .Text {
		return nonfinite_bits(len(text) > 0 && text[0] == '-', w == .Inf)
	}
	num: spell.Number
	dok: bool
	if has_underscore(text) {
		num, dok = decimal_underscored(text)
	} else {
		num, dok = yaml_decimal(text)
	}
	if !dok { return {} }
	return force_float(num, len(text) > 0 && text[0] == '-') if number_is_forced_float(nk) else num
}

@(private = "file")
force_float :: #force_inline proc "contextless" (n: spell.Number, minus: bool) -> spell.Number {
	switch n.kind {
	case .Int:          return {u64(1) << 63, .Float} if n.bits == 0 && minus else {transmute(u64)f64(i64(n.bits)), .Float}
	case .Uint:         return {transmute(u64)f64(n.bits), .Float}
	case .Float, .Wide: return n
	}
	return n
}

@(private = "file")
radix_number_signed :: proc "contextless" (digits: []u8, base: u64, neg: bool) -> spell.Number #no_bounds_check {
	value, wide: u64
	for b in digits {
		if b == '_' { continue }
		d := u64(spell.HEX_NIBBLE[b])
		if value > (max(u64) - d) / base { wide = 1 }
		value = value * base + d
	}
	if wide != 0 {
		bpd := u64(1 if base == 2 else 3 if base == 8 else 4)
		mant, round, sticky: u64
		got := u64(0)
		total_bits := u64(0)
		started := false
		for b in digits {
			if b == '_' { continue }
			d := u64(spell.HEX_NIBBLE[b])
			if !started {
				if d == 0 { continue }
				started = true
				w := 64 - u64(intrinsics.count_leading_zeros(d))
				mant, got, total_bits = d, w, w
				continue
			}
			total_bits += bpd
			if got + bpd <= 53 {
				mant = (mant << bpd) | d
				got += bpd
			} else if got < 54 {
				need := 53 - got
				rem := bpd - need
				if need > 0 { mant = (mant << need) | (d >> rem) }
				round = (d >> (rem - 1)) & 1
				sticky |= d & ((u64(1) << (rem - 1)) - 1)
				got = 54
			} else {
				sticky |= d
			}
		}
		exp2 := i64(total_bits) - 1
		if round != 0 && (sticky != 0 || mant & 1 != 0) {
			mant += 1
			if mant == u64(1) << 53 { mant >>= 1; exp2 += 1 }
		}
		if exp2 > 1023 { return {0, .Wide} }
		return {(u64(neg) << 63) | (u64(exp2 + 1023) << 52) | (mant & ((u64(1) << 52) - 1)), .Float}
	}
	if neg {
		if value == 0 { return {0, .Int} }
		if value <= u64(1) << 63 { return {u64(0) - value, .Int} }
		return {transmute(u64)(-f64(value)), .Float}
	}
	return {value, .Uint if value > u64(max(i64)) else .Int}
}
