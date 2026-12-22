package lua

import "base:runtime"
import "core:math"
import "core:math/bits"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Lua 5.4 decimal & hexadecimal numeric literal parsing (`lua_number`) and classification.

@(private, require_results)
is_digit :: #force_inline proc "contextless" (b: u8) -> bool {
	return b >= '0' && b <= '9'
}

@(private, require_results)
is_hex_digit :: #force_inline proc "contextless" (b: u8) -> bool {
	return spell.HEX_NIBBLE[b] < 16
}

// Scans a Lua numeric literal starting at `pos` (pointing to `+`, `-`, `.`, or `0`..`9`).
// Returns `(end, spelling, is_int, ok)`.
// Ensures `spelling & tape.NUMBER_KIND == 0` ONLY when the slice is already strict RFC 8259 JSON.
@(private, require_results)
scan_number :: proc "contextless" (src: []u8, pos: int) -> (end: int, spelling: u16, is_int: bool, ok: bool) #no_bounds_check {
	n := len(src)
	p := pos
	has_sign := false
	has_plus := false
	if p < n && (src[p] == '+' || src[p] == '-') {
		has_sign = true
		has_plus = src[p] == '+'
		p += 1
	}
	if p >= n {
		return pos, 0, false, false
	}

	// Hexadecimal literal: `0[xX]([0-9a-fA-F]+(\.[0-9a-fA-F]*)?|\.[0-9a-fA-F]+)([pP][+-]?[0-9]+)?`.
	if src[p] == '0' && p + 1 < n && (src[p + 1] == 'x' || src[p + 1] == 'X') {
		p += 2
		int_digits := 0
		for p < n && is_hex_digit(src[p]) {
			p += 1
			int_digits += 1
		}
		has_dot := false
		frac_digits := 0
		if p < n && src[p] == '.' {
			has_dot = true
			p += 1
			for p < n && is_hex_digit(src[p]) {
				p += 1
				frac_digits += 1
			}
		}
		if int_digits == 0 && frac_digits == 0 {
			return pos, 0, false, false
		}
		has_exp := false
		if p < n && (src[p] == 'p' || src[p] == 'P') {
			has_exp = true
			p += 1
			if p < n && (src[p] == '+' || src[p] == '-') {
				p += 1
			}
			exp_digits := 0
			for p < n && is_digit(src[p]) {
				p += 1
				exp_digits += 1
			}
			if exp_digits == 0 {
				return pos, 0, false, false
			}
		}
		if p < n && (is_ident_cont(src[p])) {
			return pos, 0, false, false
		}
		is_int = !has_dot && !has_exp
		sp: u16 = tape.NUMBER_HEX
		if has_dot || has_exp {
			sp = tape.NUMBER_TEXT | tape.text_style_bits(.Hex)
		}
		return p, sp, is_int, true
	}

	// Decimal literal: `([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?`.
	int_start := p
	for p < n && is_digit(src[p]) {
		p += 1
	}
	int_digits := p - int_start
	has_dot := false
	frac_digits := 0
	if p < n && src[p] == '.' {
		has_dot = true
		p += 1
		frac_start := p
		for p < n && is_digit(src[p]) {
			p += 1
		}
		frac_digits = p - frac_start
	}
	if int_digits == 0 && frac_digits == 0 {
		return pos, 0, false, false
	}
	has_exp := false
	if p < n && (src[p] == 'e' || src[p] == 'E') {
		has_exp = true
		p += 1
		if p < n && (src[p] == '+' || src[p] == '-') {
			p += 1
		}
		exp_start := p
		for p < n && is_digit(src[p]) {
			p += 1
		}
		if p == exp_start {
			return pos, 0, false, false
		}
	}
	if p < n && is_ident_cont(src[p]) {
		return pos, 0, false, false
	}
	is_int = !has_dot && !has_exp
	leading_zero := int_digits > 1 && src[int_start] == '0'
	is_json := !has_plus && !leading_zero && int_digits > 0 && (!has_dot || frac_digits > 0)
	_ = has_sign
	return p, (0 if is_json else tape.NUMBER_TEXT), is_int, true
}

// Parses a Lua `.Number` token into a `spell.Number`.
@(private, require_results)
lua_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	if !tape.token_in_bounds(src, t) {
		return {}
	}
	raw := src[t.lo:][:t.n]
	if (t.spelling & tape.NUMBER_KIND) == 0 {
		return tape.number_strict(src, t)
	}
	s := string(raw)
	if len(s) == 0 {
		return {}
	}
	neg := false
	p := 0
	if s[0] == '+' || s[0] == '-' {
		neg = s[0] == '-'
		p = 1
	}
	body := s[p:]
	if len(body) >= 2 && body[0] == '0' && (body[1] == 'x' || body[1] == 'X') {
		// Check if hex float (contains '.' or 'p'/'P').
		is_float := false
		for i in 2 ..< len(body) {
			if body[i] == '.' || body[i] == 'p' || body[i] == 'P' {
				is_float = true
				break
			}
		}
		if !is_float {
			val := u64(0)
			overflow := false
			for i in 2 ..< len(body) {
				nib := u64(spell.HEX_NIBBLE[body[i]])
				if val > (max(u64) >> 4) {
					overflow = true
					break
				}
				val = (val << 4) | nib
			}
			if !overflow {
				if neg {
					if val <= u64(max(i64)) + 1 {
						return {bits = u64(-i64(val)), kind = .Int}
					}
				} else {
					if val <= u64(max(i64)) {
						return {bits = val, kind = .Int}
					}
					return {bits = val, kind = .Uint}
				}
			}
		}
		f := parse_hex_float(body[2:])
		if neg {
			f = -f
		}
		return {bits = transmute(u64)f, kind = .Float}
	}

	// Non-JSON decimal (leading '+', leading zeros, '.5', '5.').
	is_float := false
	for i in 0 ..< len(body) {
		if body[i] == '.' || body[i] == 'e' || body[i] == 'E' {
			is_float = true
			break
		}
	}
	if !is_float {
		if neg {
			if v, ok := parse_dec_u64(body); ok && v <= u64(max(i64)) + 1 {
				return {bits = u64(-i64(v)), kind = .Int}
			}
		} else {
			if v, ok := parse_dec_u64(body); ok {
				if v <= u64(max(i64)) {
					return {bits = v, kind = .Int}
				}
				return {bits = v, kind = .Uint}
			}
		}
	}
	context = runtime.default_context()
	if f, ok := strconv.parse_f64(s); ok && !math.is_nan(f) && !math.is_inf(f) {
		return {bits = transmute(u64)f, kind = .Float}
	}
	return {bits = transmute(u64)math.nan_f64(), kind = .Float}
}

@(private = "file", require_results)
parse_dec_u64 :: proc "contextless" (s: string) -> (val: u64, ok: bool) #no_bounds_check {
	for i in 0 ..< len(s) {
		d := u64(s[i] - '0')
		if val > (max(u64) - d) / 10 {
			return 0, false
		}
		val = val * 10 + d
	}
	return val, true
}

// Converts a hexadecimal floating-point body (after `0x`/`0X`) into an IEEE-754 `f64`
// using exact 64-bit significand accumulation + sticky bit to avoid intermediate overflow/underflow.
@(private = "file", require_results)
parse_hex_float :: proc "contextless" (s: string) -> f64 #no_bounds_check {
	sig := u64(0)
	sig_bits := 0
	sticky := false
	frac_nibbles := 0
	in_frac := false
	saw_nonzero := false
	lead_zero_frac := 0
	p := 0
	for p < len(s) {
		b := s[p]
		if b == '.' {
			in_frac = true
			p += 1
			continue
		}
		if b == 'p' || b == 'P' {
			p += 1
			break
		}
		d := u64(spell.HEX_NIBBLE[b])
		if !saw_nonzero && d == 0 {
			if in_frac {
				lead_zero_frac += 1
			}
			p += 1
			continue
		}
		saw_nonzero = true
		if in_frac {
			frac_nibbles += 1
		}
		if sig_bits < 60 {
			sig = (sig << 4) | d
			sig_bits += 4
		} else {
			if d != 0 {
				sticky = true
			}
			if !in_frac {
				// Track extra integer hex digits as exponent +4 each.
				frac_nibbles -= 1
			}
		}
		p += 1
	}
	if !saw_nonzero {
		return 0.0
	}
	exp := 0
	if p < len(s) {
		eneg := false
		if s[p] == '+' || s[p] == '-' {
			eneg = s[p] == '-'
			p += 1
		}
		for p < len(s) && is_digit(s[p]) {
			if exp < 100_000 {
				exp = exp * 10 + int(s[p] - '0')
			}
			p += 1
		}
		if eneg {
			exp = -exp
		}
	}
	bin_exp := exp - 4 * (frac_nibbles + lead_zero_frac)
	lz := int(bits.count_leading_zeros(sig))
	sig <<= u64(lz)
	msb_exp := bin_exp + (63 - lz)
	if msb_exp > 1023 {
		return math.inf_f64(1)
	}
	if msb_exp < -1075 {
		return 0.0
	}
	if msb_exp >= -1022 {
		// Normal binary64: keep 53 bits (MSB at bit 63), round to nearest-even.
		mant := sig >> 11
		half := ((sig >> 10) & 1) != 0
		stick := sticky || (sig & ((u64(1) << 10) - 1)) != 0
		if half && (stick || (mant & 1) != 0) {
			mant += 1
			if mant == (u64(1) << 53) {
				mant >>= 1
				msb_exp += 1
				if msb_exp > 1023 {
					return math.inf_f64(1)
				}
			}
		}
		exp_bits := u64(msb_exp + 1023) << 52
		return transmute(f64)(exp_bits | (mant & ((u64(1) << 52) - 1)))
	}
	// Subnormal binary64 (`-1075 <= msb_exp <= -1023`): target LSB is 2^-1074.
	shift := -1011 - msb_exp
	mant: u64
	half: bool
	stick: bool
	if shift == 64 {
		mant = 0
		half = true
		stick = sticky || (sig & ((u64(1) << 63) - 1)) != 0
	} else {
		mant = sig >> u64(shift)
		half = ((sig >> u64(shift - 1)) & 1) != 0
		stick = sticky || (sig & ((u64(1) << u64(shift - 1)) - 1)) != 0
	}
	if half && (stick || (mant & 1) != 0) {
		mant += 1
	}
	// IEEE-754 encodes both subnormals and min normal (1 << 52 == 0x1p-1022) directly as `mant`.
	return transmute(f64)mant
}
