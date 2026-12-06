package css

// CSS `An+B` microsyntax parser, exact arbitrary-precision reduction over valid element positions `[1, max(u32)]`,
// and runtime `An+B` matching for `:nth-child`, `:nth-last-child`, `:nth-of-type`, and `:nth-last-of-type`.

@(private = "file")
MAX_FAST_NTH_DIGITS :: 15
@(private = "file")
NTH_LIMB_BASE :: u64(1_000_000_000)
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
// allowed around the sign of `B` and nowhere inside `An`.
@(private)
parse_nth :: proc(p: ^Parser) -> (a, b: i64, ok: bool) {
	rest := p.src[p.at:]
	if len(rest) >= 3 && fold_equal(rest[:3], "odd") && !name_continues_at(p, 3) {
		p.at += 3
		return 2, 1, true
	}
	if len(rest) >= 4 && fold_equal(rest[:4], "even") && !name_continues_at(p, 4) {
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
	a_neg := neg1 && len(a_digits) > 0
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
		b_neg = neg2 && len(b_digits) > 0
	} else {
		p.at = save
	}
	if len(a_digits) <= MAX_FAST_NTH_DIGITS && len(b_digits) <= MAX_FAST_NTH_DIGITS {
		av := i64(parse_u64_digits(a_digits))
		bv := i64(parse_u64_digits(b_digits))
		return -av if a_neg else av, -bv if b_neg else bv, true
	}
	return reduce_large_nth(p, a_neg, a_digits, b_neg, b_digits)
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

// Reduces an `An+B` whose `|A|` or `|B|` exceeds `10^15` to an exact equivalent `(a, b)` over valid element
// positions `p in [1, max(u32)]`, avoiding independent coefficient saturation on cancelling formulas.
@(private = "file", cold)
reduce_large_nth :: proc(p: ^Parser, a_neg: bool, a_digits: string, b_neg: bool, b_digits: string) -> (a, b: i64, ok: bool) {
	if len(a_digits) == 0 {
		return 0, 0, true
	}
	// Same signs (or `B == 0`): at most `n = 0` (`p = B`) can lie in `[1, max(u32)]`.
	if len(b_digits) == 0 || a_neg == b_neg {
		if !a_neg && !b_neg && len(b_digits) > 0 && len(b_digits) <= 10 {
			if bv := parse_u64_digits(b_digits); bv <= NTH_MAX_POS {
				return 0, i64(bv), true
			}
		}
		return 0, 0, true
	}
	// Opposite signs with `|A| <= 10^15` (`|B| >= 10^15 >> max(u32)`): reduce `|B| mod |A|` in `u128`.
	if len(a_digits) <= MAX_FAST_NTH_DIGITS {
		abs_a := parse_u64_digits(a_digits)
		r := u128(0)
		for i in 0 ..< len(b_digits) {
			r = (r * 10 + u128(b_digits[i] - '0')) % u128(abs_a)
		}
		rem := u64(r)
		b_eff := (abs_a - rem if rem > 0 else abs_a) if !a_neg else (rem if rem > 0 else abs_a)
		if b_eff > NTH_MAX_POS {
			return 0, 0, true
		}
		return i64(abs_a), i64(b_eff), true
	}
	// Opposite signs with `|A| >= 10^15 >> max(u32)`: at most one `n >= 0` can hit `[1, max(u32)]`.
	n := (len(a_digits) + 8) / 9
	m := (len(b_digits) + 8) / 9
	u_cap := max(m, n) + 1
	total_limbs := 2 * n + u_cap
	stack_buf: [128]u32 = ---
	heap_buf: []u32
	defer delete(heap_buf, p.sel.text.allocator)
	buf: []u32
	if total_limbs <= len(stack_buf) {
		buf = stack_buf[:total_limbs]
	} else {
		var_buf, aerr := make([]u32, total_limbs, p.sel.text.allocator)
		if aerr != nil {
			return 0, 0, no_memory(p)
		}
		heap_buf = var_buf
		buf = heap_buf
	}
	a_limbs := buf[:n]
	v_norm := buf[n : 2 * n]
	u_norm := buf[2 * n : total_limbs]
	limbs_from_digits(a_limbs, a_digits)
	limbs_from_digits(u_norm[:m], b_digits)
	for i in m ..< u_cap {
		u_norm[i] = 0
	}
	if m > n || (m == n && big_cmp(u_norm[:n], a_limbs) >= 0) {
		big_mod_knuth(u_norm[:m + 1], a_limbs, v_norm)
	}
	rem := u_norm[:n]
	is_zero := true
	for x in rem {
		if x != 0 {
			is_zero = false
			break
		}
	}
	if is_zero {
		return 0, 0, true
	}
	hit_limbs := rem
	if !a_neg {
		// `A > 0, B < 0`: unique candidate in `[1, max(u32)]` is `|A| - rem`.
		borrow := u64(0)
		for i in 0 ..< n {
			ai := u64(a_limbs[i])
			ri := u64(rem[i]) + borrow
			if ai >= ri {
				a_limbs[i] = u32(ai - ri)
				borrow = 0
			} else {
				a_limbs[i] = u32(ai + NTH_LIMB_BASE - ri)
				borrow = 1
			}
		}
		hit_limbs = a_limbs
	}
	for i in 2 ..< n {
		if hit_limbs[i] != 0 {
			return 0, 0, true
		}
	}
	hit := u64(hit_limbs[0]) + (u64(hit_limbs[1]) * NTH_LIMB_BASE if n > 1 else 0)
	if hit >= 1 && hit <= NTH_MAX_POS {
		return 0, i64(hit), true
	}
	return 0, 0, true
}

@(private = "file")
limbs_from_digits :: proc "contextless" (out: []u32, digits: string) {
	pos := len(digits)
	for i in 0 ..< len(out) {
		lo := max(0, pos - 9)
		v := u32(0)
		for k in lo ..< pos {
			v = v * 10 + u32(digits[k] - '0')
		}
		out[i] = v
		pos = lo
	}
}

@(private = "file")
big_cmp :: proc "contextless" (a, b: []u32) -> int {
	for i := len(a) - 1; i >= 0; i -= 1 {
		if a[i] != b[i] {
			return 1 if a[i] > b[i] else -1
		}
	}
	return 0
}

// Replaces `u[:len(v)]` with `u[:len(u)-1] mod v` in base `10^9` using Knuth Algorithm D (`len(v) >= 2`).
@(private = "file")
big_mod_knuth :: proc "contextless" (u: []u32, v, vn: []u32) {
	n := len(v)
	m := len(u) - 1
	f := NTH_LIMB_BASE / (u64(v[n - 1]) + 1)
	carry := u64(0)
	for i in 0 ..< n {
		prod := u64(v[i]) * f + carry
		vn[i] = u32(prod % NTH_LIMB_BASE)
		carry = prod / NTH_LIMB_BASE
	}
	carry = 0
	for i in 0 ..< m {
		prod := u64(u[i]) * f + carry
		u[i] = u32(prod % NTH_LIMB_BASE)
		carry = prod / NTH_LIMB_BASE
	}
	u[m] = u32(carry)
	den := u64(vn[n - 1])
	for j := m - n; j >= 0; j -= 1 {
		num := u64(u[j + n]) * NTH_LIMB_BASE + u64(u[j + n - 1])
		q_hat := num / den
		r_hat := num % den
		for q_hat >= NTH_LIMB_BASE || q_hat * u64(vn[n - 2]) > r_hat * NTH_LIMB_BASE + u64(u[j + n - 2]) {
			q_hat -= 1
			r_hat += den
			if r_hat >= NTH_LIMB_BASE {
				break
			}
		}
		if q_hat == 0 {
			continue
		}
		sub_carry := u64(0)
		for i in 0 ..< n {
			prod := q_hat * u64(vn[i]) + sub_carry
			lo := prod % NTH_LIMB_BASE
			sub_carry = prod / NTH_LIMB_BASE
			if u64(u[j + i]) >= lo {
				u[j + i] = u32(u64(u[j + i]) - lo)
			} else {
				u[j + i] = u32(u64(u[j + i]) + NTH_LIMB_BASE - lo)
				sub_carry += 1
			}
		}
		if u64(u[j + n]) >= sub_carry {
			u[j + n] = u32(u64(u[j + n]) - sub_carry)
		} else {
			add_carry := u64(0)
			for i in 0 ..< n {
				sum := u64(u[j + i]) + u64(vn[i]) + add_carry
				if sum >= NTH_LIMB_BASE {
					u[j + i] = u32(sum - NTH_LIMB_BASE)
					add_carry = 1
				} else {
					u[j + i] = u32(sum)
					add_carry = 0
				}
			}
			u[j + n] = 0
		}
	}
	rem_c := u64(0)
	for i := n - 1; i >= 0; i -= 1 {
		cur := rem_c * NTH_LIMB_BASE + u64(u[i])
		u[i] = u32(cur / f)
		rem_c = cur % f
	}
}
