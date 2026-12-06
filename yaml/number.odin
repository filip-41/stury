package yaml

import "stury:lib/base/spell"
import "stury:lib/core/tape"

// YAML lexical number scanners and value parsing: decimal, radix (hex/octal/binary), underscored YAML 1.1 numbers,
// and forced-float coercions for `tape.Format.number`.

@(private)
Dec_Scan :: struct {
	int_start, int_digits, frac_digits: int,
	neg, has_plus, has_dot, has_e, ok:  bool,
}

// Single shared scanner for YAML 1.2 Core decimal grammar `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?`.
@(private)
scan_decimal :: #force_inline proc "contextless" (text: []u8) -> (d: Dec_Scan) #no_bounds_check {
	n := len(text)
	if n == 0 { return }
	i := 0
	if text[0] == '+' || text[0] == '-' {
		d.neg, d.has_plus, i = text[0] == '-', text[0] == '+', 1
		if i >= n { return }
	}
	d.int_start = i
	for i < n && text[i] >= '0' && text[i] <= '9' { i += 1 }
	d.int_digits = i - d.int_start
	if i < n && text[i] == '.' {
		d.has_dot = true
		i += 1
		fs := i
		for i < n && text[i] >= '0' && text[i] <= '9' { i += 1 }
		d.frac_digits = i - fs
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
	d.ok = i == n
	return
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

@(private)
Dec11_Scan :: struct {
	int_digits, frac_digits, int_raw: int,
	has_plus, has_dot, has_e, has_under, first_zero, ok: bool,
}

// Scanner for YAML 1.1 decimal integers and floats (supports `_` in mantissa; skips sexagesimal).
@(private)
scan_decimal_11 :: proc "contextless" (text: []u8) -> (d: Dec11_Scan) #no_bounds_check {
	scan_digits :: #force_inline proc "contextless" (text: []u8, i: ^int, under: ^bool) -> int #no_bounds_check {
		cnt := 0
		for i^ < len(text) {
			c := text[i^]
			if c >= '0' && c <= '9' { cnt += 1; i^ += 1 } else if c == '_' { under^ = true; i^ += 1 } else { break }
		}
		return cnt
	}
	n := len(text)
	if n == 0 { return }
	i := 0
	if text[0] == '+' || text[0] == '-' {
		d.has_plus, i = text[0] == '+', 1
		if i >= n { return }
	}
	if text[i] == '_' { return }
	int_start := i
	d.first_zero = text[i] == '0'
	d.int_digits = scan_digits(text, &i, &d.has_under)
	d.int_raw = i - int_start
	if i < n && text[i] == '.' {
		d.has_dot = true
		i += 1
		if i < n && text[i] == '_' && d.int_digits == 0 { return }
		d.frac_digits = scan_digits(text, &i, &d.has_under)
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
	// In YAML 1.1, integers with leading `0` followed by non-octal digits (`08`, `09`) or `0_` stay strings.
	if !d.has_dot && !d.has_e && d.first_zero && d.int_raw > 1 { return }
	d.ok = true
	return
}

@(private, cold)
yaml_decimal :: #force_no_inline proc "contextless" (text: []u8) -> (num: spell.Number, integer, ok: bool) #no_bounds_check {
	d := scan_decimal(text)
	if !d.ok { return }
	n := len(text)
	norm: [4224]u8 = ---
	if !d.has_dot && !d.has_e {
		k := d.int_start
		for k < n && text[k] == '0' { k += 1 }
		if k == n { return {0, .Int}, true, true }
		sig := n - k
		if sig <= 19 {
			val: u64
			for c in text[k:n] { val = val * 10 + u64(c - '0') }
			if !d.neg && val <= u64(max(i64)) { return {val, .Int}, true, true }
			if d.neg && val <= u64(1) << 63 { return {u64(0) - val, .Int}, true, true }
		}
		if sig > 4096 { return {0, .Wide}, true, true }
		m := 0
		if d.neg { norm[0] = '-'; m = 1 }
		copy(norm[m:], text[k:n]); m += sig
		snum, _ := spell.number_strict(norm[:m], 0, u64(m))
		return snum, true, true
	}
	k := d.int_start
	int_end := d.int_start + d.int_digits
	for k < int_end && text[k] == '0' { k += 1 }
	clean_int := int_end - k
	rest_start := int_end + int(d.has_dot) + d.frac_digits
	if 1 + max(clean_int, 1) + 1 + max(d.frac_digits, 1) + (n - rest_start) > 4200 { return {0, .Wide}, false, true }
	m := 0
	if d.neg { norm[m] = '-'; m += 1 }
	if clean_int == 0 { norm[m] = '0'; m += 1 } else { copy(norm[m:], text[k:int_end]); m += clean_int }
	if d.has_dot {
		norm[m] = '.'; m += 1
		if d.frac_digits == 0 { norm[m] = '0'; m += 1 } else { copy(norm[m:], text[int_end + 1:rest_start]); m += d.frac_digits }
	}
	if rest_start < n { copy(norm[m:], text[rest_start:n]); m += n - rest_start }
	snum, _ := spell.number_strict(norm[:m], 0, u64(m))
	if snum.kind == .Int || snum.kind == .Uint {
		f := f64(i64(snum.bits)) if snum.kind == .Int else f64(snum.bits)
		if d.neg && f == 0 { f = -0.0 }
		return {transmute(u64)f, .Float}, false, true
	}
	return snum, false, true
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

@(private)
number_value :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	nk := Number_Spelling(t.spelling & tape.NUMBER_KIND)
	#partial switch nk {
	case .Plain:
		n, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
		return n
	case .Inf:
		return {0x7ff0_0000_0000_0000 | u64(t.n > 0 && src[t.lo] == '-') << 63, .Float}
	case .Nan, .Quoted_Nan:
		return {0x7ff8_0000_0000_0001, .Float}
	}
	return number_value_slow(src, t, nk)
}

@(private = "file", cold)
number_value_slow :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, nk: Number_Spelling) -> spell.Number #no_bounds_check {
	if scalar_needs_decode(t) {
		if t.n <= 256 {
			stack: [256]u8 = ---
			s, ok := decode_number_scalar_bytes(src, t, stack[:])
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
	s, ok := decode_number_scalar_bytes(src, t, big[:])
	if !ok { return {kind = .Wide} }
	return number_value_text(transmute([]u8)s, nk, t.spelling)
}

@(private = "file", cold)
decimal_underscored :: #force_no_inline proc "contextless" (text: []u8) -> (spell.Number, bool) #no_bounds_check {
	clean_buf: [4300]u8 = ---
	cleaned, ok := strip_underscores(text, clean_buf[:])
	if !ok { return {kind = .Wide}, true }
	num, _, dok := yaml_decimal(cleaned)
	return num, dok
}

@(private = "file")
number_value_text :: #force_inline proc "contextless" (text: []u8, nk: Number_Spelling, spelling: u16) -> spell.Number #no_bounds_check {
	if digits, base, neg, ok := radix_parts(text, nk, spelling); ok {
		r := radix_number_signed(digits, base, neg)
		return force_float(r, neg) if number_is_forced_float(nk) else r
	}
	if w := word_class_sign(text); w != .Text {
		if w == .Inf {
			return {0x7ff0_0000_0000_0000 | u64(len(text) > 0 && text[0] == '-') << 63, .Float}
		}
		return {0x7ff8_0000_0000_0001, .Float}
	}
	num: spell.Number
	dok: bool
	if has_underscore(text) {
		num, dok = decimal_underscored(text)
	} else {
		num, _, dok = yaml_decimal(text)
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
	approx: f64
	for b in digits {
		if b == '_' { continue }
		d := u64(spell.HEX_NIBBLE[b])
		approx = approx * f64(base) + f64(d)
		if value > (max(u64) - d) / base { wide = 1 }
		value = value * base + d
	}
	if wide != 0 {
		if transmute(u64)approx == 0x7ff0_0000_0000_0000 { return {0, .Wide} }
		if neg { approx = -approx }
		return {transmute(u64)approx, .Float}
	}
	if neg {
		if value == 0 { return {0, .Int} }
		if value <= u64(1) << 63 { return {u64(0) - value, .Int} }
		return {transmute(u64)(-approx), .Float}
	}
	return {value, .Uint if value > u64(max(i64)) else .Int}
}
