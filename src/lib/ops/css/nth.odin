package css

import "stury:lib/base/spell"

// CSS `An+B` microsyntax parser, exact `u128` reduction for `|A| <= 10^15`, and runtime `An+B` matching for
// `:nth-child`, `:nth-last-child`, `:nth-of-type`, and `:nth-last-of-type`.

@(private = "file")
MAX_FAST_NTH_DIGITS :: 15
@(private = "file")
MAX_NTH_B_DIGITS :: 512
@(private = "file")
NTH_MAX_POS :: u64(max(u32))

// Whether `p = a*n + b` for some `n >= 0`, with `p >= 1`.
@(private)
nth :: proc "contextless" (a, b, p: i64) -> bool {
	if p <= 0 {
		return false
	}
	if a == 0 {
		return p == b
	}
	return (p - b) % a == 0 && (p - b) / a >= 0
}

// The `An+B` of an `:nth-*` argument: `odd`, `even`, an integer, or `An` with an optional signed `B`, white space
// allowed around the sign of `B` and nowhere inside `An`. Formulas with `|A| > 10^15` (or `|B| > 10^512`) are
// reduced to `(0, 0)` (matching nothing).
@(private)
parse_nth :: proc(p: ^Parser) -> (a, b: i64, ok: bool) {
	rest := p.src[p.at:]
	if len(rest) >= 3 && spell.ascii_eq_fold(rest[:3], "odd") && !name_continues_at(p, 3) {
		p.at += 3
		return 2, 1, true
	}
	if len(rest) >= 4 && spell.ascii_eq_fold(rest[:4], "even") && !name_continues_at(p, 4) {
		p.at += 4
		return 2, 0, true
	}
	neg1 := false
	if peek(p) == '+' || peek(p) == '-' {
		neg1 = peek(p) == '-'
		p.at += 1
	}
	d1, has_d1 := scan_digits(p)
	if peek(p) | 0x20 != 'n' {
		if !has_d1 {
			return 0, 0, refuse(p, p.at, .Syntax)
		}
		if len(d1) <= MAX_FAST_NTH_DIGITS {
			v := i64(parse_u64_digits(d1))
			return 0, -v if neg1 else v, true
		}
		return 0, 0, true
	}
	a_digits := d1 if has_d1 else "1"
	a_neg := neg1
	p.at += 1
	save := p.at
	skip_spaces(p)
	b_digits := ""
	b_neg := false
	if peek(p) == '+' || peek(p) == '-' {
		neg2 := peek(p) == '-'
		p.at += 1
		skip_spaces(p)
		d2, has_d2 := scan_digits(p)
		if !has_d2 {
			return 0, 0, refuse(p, p.at, .Syntax)
		}
		b_digits = d2
		b_neg = neg2
	} else {
		p.at = save
	}
	if len(a_digits) <= MAX_FAST_NTH_DIGITS && len(b_digits) <= MAX_FAST_NTH_DIGITS {
		av := i64(parse_u64_digits(a_digits))
		bv := i64(parse_u64_digits(b_digits))
		return -av if a_neg else av, -bv if b_neg else bv, true
	}
	a, b = reduce_large_nth(a_neg, a_digits, b_neg, b_digits)
	return a, b, true
}

// Scans decimal digits at the reader, returning the slice with leading `'0'`s stripped and whether any digit appeared.
@(private = "file")
scan_digits :: proc "contextless" (p: ^Parser) -> (digits: string, any: bool) {
	lo := p.at
	for p.at < len(p.src) && p.src[p.at] - '0' < 10 {
		p.at += 1
	}
	if p.at == lo {
		return "", false
	}
	nz := lo
	for nz < p.at && p.src[nz] == '0' {
		nz += 1
	}
	return p.src[nz:p.at], true
}

@(private = "file")
parse_u64_digits :: proc "contextless" (digits: string) -> u64 {
	v := u64(0)
	for i in 0 ..< len(digits) {
		v = v * 10 + u64(digits[i] - '0')
	}
	return v
}

// Reduces an `An+B` whose `|A| <= 10^15` and `|B| > 10^15` (capped at `MAX_NTH_B_DIGITS`) via streaming `u128` mod;
// rejects `|A| > 10^15` (or `|B| > MAX_NTH_B_DIGITS`) as non-matching `(0, 0)` with zero heap allocation.
@(private = "file", cold)
reduce_large_nth :: proc "contextless" (a_neg: bool, a_digits: string, b_neg: bool, b_digits: string) -> (a, b: i64) {
	if len(a_digits) == 0 || len(a_digits) > MAX_FAST_NTH_DIGITS || len(b_digits) > MAX_NTH_B_DIGITS {
		return 0, 0
	}
	// Same signs (or `B == 0`): at most `n = 0` (`p = B`) can lie in `[1, max(u32)]`.
	if len(b_digits) == 0 || a_neg == b_neg {
		if !a_neg && !b_neg && len(b_digits) > 0 && len(b_digits) <= 10 {
			if bv := parse_u64_digits(b_digits); bv <= NTH_MAX_POS {
				return 0, i64(bv)
			}
		}
		return 0, 0
	}
	// Opposite signs with `|A| <= 10^15`: reduce `|B| mod |A|` in `u128`.
	abs_a := parse_u64_digits(a_digits)
	r := u128(0)
	for i in 0 ..< len(b_digits) {
		r = (r * 10 + u128(b_digits[i] - '0')) % u128(abs_a)
	}
	rem := u64(r)
	b_eff := (abs_a - rem if rem > 0 else abs_a) if !a_neg else (rem if rem > 0 else abs_a)
	if b_eff > NTH_MAX_POS {
		return 0, 0
	}
	return i64(abs_a), i64(b_eff)
}
