package toml

import "stury:lib/base/spell"
import "stury:lib/core/tape"

// The numbers of a TOML text. The number kinds in a number token's `tape.NUMBER_KIND` bits: a decimal that is also a
// JSON number, a decimal written with a plus sign or underscores, a hex, octal or binary integer (aligned with
// `tape.NUMBER_HEX`/`NUMBER_OCTAL`/`NUMBER_BINARY`), and the two words. The digit counts above them are set for the
// decimals only.
@(private)
Number_Spelling :: enum u16 {
	Plain   = 0,
	Decimal = 1,
	Hex     = 2,
	Octal   = 3,
	Binary  = 4,
	Inf     = 5,
	Nan     = 6,
}

#assert(u16(Number_Spelling.Hex) == tape.NUMBER_HEX)
#assert(u16(Number_Spelling.Octal) == tape.NUMBER_OCTAL)
#assert(u16(Number_Spelling.Binary) == tape.NUMBER_BINARY)
#assert(u16(max(Number_Spelling)) <= tape.NUMBER_KIND && u16(max(Number_Spelling)) & tape.NUMBER_TEXT == 0)

@(private, rodata)
TERM_BYTES := [256]u8 {
	' '  = 1,
	'\t' = 1,
	'\n' = 1,
	'\r' = 1,
	'#'  = 1,
	','  = 1,
	']'  = 1,
	'}'  = 1,
}

// Whether `b` ends a value: white space, a line end, a comment, a separator or a close.
@(private)
terminator :: #force_inline proc "contextless" (b: u8) -> bool {
	return TERM_BYTES[b] != 0
}

// The end of the run of bytes that is no terminator from `i`.
@(private)
run_end :: #force_inline proc "contextless" (src: []u8, i: int) -> int #no_bounds_check {
	k := i
	for k < len(src) && !terminator(src[k]) {
		k += 1
	}
	return k
}

@(private)
digit_in_base :: #force_inline proc "contextless" (b: u8, base: u64) -> (v: u64, ok: bool) {
	d := u64(spell.HEX_NIBBLE[b])
	return d, d < base
}

// A digit group at `i`: digits with a single underscore between two of them. Returns the byte past the group and the
// number of digits, `value` accumulating them in `base` and `over` set when it passes `u64`. A group that opens with a
// non-digit holds none, and an underscore that is not between digits ends the group before it.
@(private)
digit_group :: proc "contextless" (src: []u8, i, end: int, base: u64, value: ^u64, over: ^bool) -> (next, count: int, underscore: bool) #no_bounds_check {
	k := i
	for k < end {
		b := src[k]
		if b == '_' {
			before, after := false, false
			if k > i {
				_, before = digit_in_base(src[k - 1], base)
			}
			if k + 1 < end {
				_, after = digit_in_base(src[k + 1], base)
			}
			if !before || !after {
				break
			}
			underscore = true
			k += 1
			continue
		}
		d, ok := digit_in_base(b, base)
		if !ok {
			break
		}
		x := u128(value^) * u128(base) + u128(d)
		if x >> 64 != 0 {
			over^ = true
		}
		value^ = u64(x)
		count += 1
		k += 1
	}
	return k, count, underscore
}

// Judges a number or date-time starting at `i` (sign, digit, `i`, or `n`). Scans digits once before dispatching
// to `scan_datetime` only when `!neg` and digits stop on `'-'` at 4 digits or `':'` at 2 digits (including leading-zero
// dates/times such as `0001-01-01` or `07:32:00`). Guarantees `end == len(src) || terminator(src[end])` for numbers.
@(private)
scan_num_or_dt :: #force_inline proc "contextless" (src: []u8, i: int, v11: bool) -> (end: int, kind: tape.Kind, spelling: u16, is_dt: bool, v: Verdict) #no_bounds_check {
	n := len(src)
	k := i
	neg := src[k] == '-'
	if neg {
		k += 1
		if k >= n {
			e, sp, vv := scan_number_slow(src, i)
			return e, .Number, sp, false, vv
		}
	}
	b := src[k]
	if b < '0' || b > '9' {
		e, sp, vv := scan_number_slow(src, i)
		return e, .Number, sp, false, vv
	}
	int_digits: int
	if b == '0' {
		k += 1
		int_digits = 1
		if k == n || terminator(src[k]) {
			form := Number_Spelling.Decimal if neg else .Plain
			return k, .Number, tape.number_spelling(u16(form), 1, 0), false, 0
		}
		if !neg && src[k] >= '0' && src[k] <= '9' && datetime_starts(src, i) {
			de, dk, dv := scan_datetime(src, i, v11)
			return de, .String, tape.date_bits(dk), true, dv
		}
	} else {
		k += 1
		int_digits = 1
		for k < n {
			c := src[k]
			if c < '0' || c > '9' {
				break
			}
			int_digits += 1
			if int_digits > 18 {
				e, sp, vv := scan_number_slow(src, i)
				return e, .Number, sp, false, vv
			}
			k += 1
		}
		if k == n || terminator(src[k]) {
			return k, .Number, tape.number_spelling(u16(Number_Spelling.Plain), u64(int_digits), 0), false, 0
		}
		if !neg && ((int_digits == 4 && src[k] == '-') || (int_digits == 2 && src[k] == ':')) {
			de, dk, dv := scan_datetime(src, i, v11)
			return de, .String, tape.date_bits(dk), true, dv
		}
	}
	frac_digits := 0
	exp := false
	if k < n && src[k] == '.' {
		k += 1
		fstart := k
		for k < n && src[k] >= '0' && src[k] <= '9' {
			k += 1
		}
		frac_digits = k - fstart
		if frac_digits == 0 {
			e, sp, vv := scan_number_slow(src, i)
			return e, .Number, sp, false, vv
		}
	}
	if k < n && (src[k] == 'e' || src[k] == 'E') {
		exp = true
		k += 1
		if k < n && (src[k] == '+' || src[k] == '-') {
			k += 1
		}
		estart := k
		for k < n && src[k] >= '0' && src[k] <= '9' {
			k += 1
		}
		if k == estart {
			e, sp, vv := scan_number_slow(src, i)
			return e, .Number, sp, false, vv
		}
	}
	if (frac_digits > 0 || exp) && (k == n || terminator(src[k])) {
		spelling = tape.number_spelling(u16(Number_Spelling.Plain), u64(int_digits), u64(frac_digits))
		if exp {
			spelling |= tape.NUMBER_EXP
		}
		return k, .Number, spelling, false, 0
	}
	e, sp, vv := scan_number_slow(src, i)
	return e, .Number, sp, false, vv
}

// Judges the number at `i`, a sign or a digit or the start of `inf` or `nan`. Returns the byte past it and its
// spelling. Common base-10 integers and floats (no `+`, no `_`, <= 18 integer digits) finish in one pass; prefixed
// bases, underscores, `+`, `inf`/`nan`, 19+ digit integers, and faults fall back to `scan_number_slow`.
@(private)
scan_number :: proc "contextless" (src: []u8, i: int) -> (end: int, spelling: u16, v: Verdict) #no_bounds_check {
	n := len(src)
	k := i
	neg := src[k] == '-'
	if neg {
		k += 1
		if k >= n {
			return scan_number_slow(src, i)
		}
	}
	b := src[k]
	if b < '0' || b > '9' {
		return scan_number_slow(src, i)
	}
	int_digits: int
	if b == '0' {
		k += 1
		int_digits = 1
		if k == n || terminator(src[k]) {
			form := Number_Spelling.Decimal if neg else .Plain
			return k, tape.number_spelling(u16(form), 1, 0), 0
		}
	} else {
		k += 1
		int_digits = 1
		for k < n {
			c := src[k]
			if c < '0' || c > '9' {
				break
			}
			int_digits += 1
			if int_digits > 18 {
				return scan_number_slow(src, i)
			}
			k += 1
		}
		if k == n || terminator(src[k]) {
			return k, tape.number_spelling(u16(Number_Spelling.Plain), u64(int_digits), 0), 0
		}
	}
	frac_digits := 0
	exp := false
	if k < n && src[k] == '.' {
		k += 1
		fstart := k
		for k < n && src[k] >= '0' && src[k] <= '9' {
			k += 1
		}
		frac_digits = k - fstart
		if frac_digits == 0 {
			return scan_number_slow(src, i)
		}
	}
	if k < n && (src[k] == 'e' || src[k] == 'E') {
		exp = true
		k += 1
		if k < n && (src[k] == '+' || src[k] == '-') {
			k += 1
		}
		estart := k
		for k < n && src[k] >= '0' && src[k] <= '9' {
			k += 1
		}
		if k == estart {
			return scan_number_slow(src, i)
		}
	}
	if (frac_digits > 0 || exp) && (k == n || terminator(src[k])) {
		spelling = tape.number_spelling(u16(Number_Spelling.Plain), u64(int_digits), u64(frac_digits))
		if exp {
			spelling |= tape.NUMBER_EXP
		}
		return k, spelling, 0
	}
	return scan_number_slow(src, i)
}

@(private, cold)
scan_number_slow :: #force_no_inline proc "contextless" (src: []u8, i: int) -> (end: int, spelling: u16, v: Verdict) #no_bounds_check {
	e := run_end(src, i)
	k := i
	plus, neg := false, false
	if src[k] == '+' || src[k] == '-' {
		plus, neg = src[k] == '+', src[k] == '-'
		k += 1
	}
	if k >= e {
		return k, 0, bad(k, .Bad_Number, .None)
	}
	if src[k] == 'i' || src[k] == 'n' {
		switch string(src[k:e]) {
		case "inf":
			return e, u16(Number_Spelling.Inf), 0
		case "nan":
			return e, u16(Number_Spelling.Nan), 0
		}
		return k, 0, bad(k, .Bad_Number, .None)
	}
	value: u64
	over: bool
	if src[k] == '0' && !plus && !neg && k + 1 < e && (src[k + 1] == 'x' || src[k + 1] == 'o' || src[k + 1] == 'b') {
		base := u64(16) if src[k + 1] == 'x' else 8 if src[k + 1] == 'o' else 2
		form := Number_Spelling.Hex if base == 16 else .Octal if base == 8 else .Binary
		next, count, _ := digit_group(src, k + 2, e, base, &value, &over)
		if count == 0 {
			return k + 2, 0, bad(k + 2, .Bad_Number, .None)
		}
		if next != e {
			return next, 0, bad(next, .Bad_Number, .Bad_Underscore if src[next] == '_' else .None)
		}
		if over || value > u64(max(i64)) {
			return e, 0, bad(i, .Bad_Number, .Out_Of_Range)
		}
		return e, u16(form), 0
	}
	if _, digit_next := digit(src[:e], k + 1); src[k] == '0' && (digit_next || k + 1 < e && src[k + 1] == '_') {
		return k + 1, 0, bad(k + 1, .Bad_Number, .Leading_Zero)
	}
	underscore: bool
	int_digits, frac_digits, count: int
	k, int_digits, underscore = digit_group(src, k, e, 10, &value, &over)
	if int_digits == 0 {
		return k, 0, bad(k, .Bad_Number, .None)
	}
	is_float, exp := false, false
	scratch: u64
	scratch_over: bool
	if k < e && src[k] == '.' {
		is_float = true
		us: bool
		k, frac_digits, us = digit_group(src, k + 1, e, 10, &scratch, &scratch_over)
		underscore ||= us
		if frac_digits == 0 {
			return k, 0, bad(k, .Bad_Number, .None)
		}
	}
	if k < e && (src[k] == 'e' || src[k] == 'E') {
		is_float, exp = true, true
		k += 1
		if k < e && (src[k] == '+' || src[k] == '-') {
			k += 1
		}
		us: bool
		k, count, us = digit_group(src, k, e, 10, &scratch, &scratch_over)
		underscore ||= us
		if count == 0 {
			return k, 0, bad(k, .Bad_Number, .None)
		}
	}
	if k != e {
		return k, 0, bad(k, .Bad_Number, .Bad_Underscore if src[k] == '_' else .None)
	}
	if !is_float && (over || value > (u64(1) << 63 if neg else u64(max(i64)))) {
		return e, 0, bad(i, .Bad_Number, .Out_Of_Range)
	}
	// An integer zero written with a sign is 0, which a plain JSON number is not when it is `-0`.
	form := Number_Spelling.Decimal if plus || underscore || neg && !is_float && value == 0 else .Plain
	spelling = tape.number_spelling(u16(form), u64(int_digits), u64(frac_digits))
	if exp {
		spelling |= tape.NUMBER_EXP
	}
	return e, spelling, 0
}

// The spelling of the number whose bytes run from `lo` to `hi`, which a walk judged.
@(private)
respell :: proc "contextless" (src: []u8, lo, hi: u64) -> u16 {
	_, spelling, _ := scan_number(src[:hi], int(lo))
	return spelling
}

// The value of number node `t` of `src`: a JSON number for a decimal, the digits' value for a hex, octal or binary
// integer, and a `Float` of infinity or NaN for the two words. A float past binary64's range reads as `Wide`, as in
// every format, and not as the infinity it rounds to, which the text does not write: a reader that wants the exact
// value reads it from the text.
@(private)
number_value :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	lo, hi := t.lo, t.lo + u64(t.n)
	switch Number_Spelling(t.spelling & tape.NUMBER_KIND) {
	case .Plain:
		num, _ := spell.number_strict(src, lo, hi)
		return num
	case .Decimal:
		return decimal_value(src[lo:hi])
	case .Hex, .Octal, .Binary:
		return prefixed_value(src[lo + 2:hi], t.spelling & tape.NUMBER_KIND)
	case .Inf:
		return {0x7ff0_0000_0000_0000 | u64(src[lo] == '-') << 63, .Float}
	case .Nan:
		return {0x7ff8_0000_0000_0001, .Float}
	}
	return {}
}

// The number a decimal spells with a plus sign or underscores: the JSON number of its digits. A text too long for the
// frame's buffer reads as `Wide`, as a decimal of more than `spell`'s digit bound does.
@(private)
decimal_value :: proc "contextless" (text: []u8) -> spell.Number {
	stack: [DECIMAL_ROOM]u8 = ---
	k := 0
	for b, i in text {
		if b == '_' || b == '+' && i == 0 {
			continue
		}
		if k == len(stack) {
			return {kind = .Wide}
		}
		stack[k] = b
		k += 1
	}
	num, _ := spell.number_strict(stack[:k], 0, u64(k))
	return num
}

// The bytes of a decimal's digits and signs that `decimal_value` reads in its frame: the 4096 digits past which
// `spell` reads a number as `Wide`, and room for the signs, the point and the exponent's digits.
@(private)
DECIMAL_ROOM :: 4096 + 128

// The integer a hex, octal or binary run of digits spells, which the walk judged to fit 63 bits.
@(private)
prefixed_value :: proc "contextless" (digits: []u8, form: u16) -> spell.Number {
	base := u64(16) if form == u16(Number_Spelling.Hex) else 8 if form == u16(Number_Spelling.Octal) else 2
	value: u64
	for b in digits {
		if b != '_' {
			d, _ := digit_in_base(b, base)
			value = value * base + d
		}
	}
	return {value, .Int}
}
