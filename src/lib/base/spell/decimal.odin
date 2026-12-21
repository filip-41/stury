package spell

import "base:intrinsics"
import "base:runtime"

// Exact arbitrary-exponent decimal parsing, comparison, divisibility, and hashing.

// Non-zero value: (-1)^neg * 0.<head><tail> * 10^(point + ±wide), with leading/trailing zeros stripped.
// Zero has `head == ""`, `tail == ""`, `neg == false`, `wide == ""`.
Decimal :: struct {
	point:            i128,
	head, tail, wide: string,
	neg, wide_neg:    bool,
}

when size_of(int) == 8 {
	#assert(size_of(Decimal) == 80)
} else when size_of(int) == 4 {
	#assert(size_of(Decimal) == 48)
}

Decimal_Normalize_Status :: enum u8 {
	Ok,
	Invalid,
	Out_Of_Memory,
}

// Keeps `|low_a - low_b - k ± LOW_SCALE| <= 2e36 + 2e30 << max(i128)` in `sum_order`.
@(private = "file") EXPONENT_DIGITS     :: 30
@(private = "file") LOW_DIGITS          :: 36
@(private = "file") LOW_SCALE           :: i128(1e36)
@(private = "file") LONG_DIVISOR_DIGITS :: 200
// `(10^9 - 1)^2 < 10^18 < max(u64)` and `(10^19 - 1)^2 < 10^38 < max(u128)`.
@(private = "file") MULTIPLE_DIGITS_U64 :: 9
@(private = "file") MULTIPLE_DIGITS     :: 19
// Any divisor Y < 10^200 without trailing zeros has v_2(Y) <= 664 and v_5(Y) <= 286,
// so Y | X * 10^S iff Y | X * 10^700 for all S >= 700.
@(private = "file") MULTIPLE_SHIFT      :: 700

DECIMAL_HASH_SEED   :: u64(0x9E3779B97F4A7C15)
@(private = "file") DECIMAL_HASH_TAG    :: u64(3)

@(private = "file", require_results)
scan_digits :: #force_inline proc "contextless" (s: string, p: ^int, underscores: ^int, $ALLOW_US: bool) -> (digits: int, ok: bool) #no_bounds_check {
	when !ALLOW_US {
		start := p^
		for p^ < len(s) && s[p^] - '0' < 10 { p^ += 1 }
		return p^ - start, true
	} else {
		for p^ < len(s) {
			c := s[p^]
			if c - '0' < 10 {
				digits += 1
				p^ += 1
			} else if c == '_' {
				if digits == 0 || p^ + 1 >= len(s) || s[p^ + 1] - '0' >= 10 {
					return 0, false
				}
				underscores^ += 1
				p^ += 1
			} else {
				break
			}
		}
		return digits, true
	}
}

@(private = "file", require_results)
scan_decimal_text :: #force_inline proc "contextless" (s: string, $ALLOW_US: bool) -> (int_lo, int_hi, frac_lo, frac_hi, exp_lo, exp_hi: int, neg, exp_neg, has_dot, has_exp: bool, underscores: int, ok: bool) #no_bounds_check {
	n := len(s)
	if n == 0 { return }
	p := 0
	if s[0] == '-' || s[0] == '+' {
		neg = s[0] == '-'
		p = 1
		if p >= n { return }
	}
	int_lo = p
	int_d, iok := scan_digits(s, &p, &underscores, ALLOW_US)
	if !iok { return }
	int_hi = p
	frac_lo, frac_hi = p, p
	frac_d := 0
	if p < n && s[p] == '.' {
		has_dot = true
		p += 1
		frac_lo = p
		fok: bool
		frac_d, fok = scan_digits(s, &p, &underscores, ALLOW_US)
		if !fok { return }
		frac_hi = p
	}
	if int_d == 0 && frac_d == 0 { return }
	if p < n && (s[p] == 'e' || s[p] == 'E') {
		has_exp = true
		p += 1
		if p < n && (s[p] == '+' || s[p] == '-') {
			exp_neg = s[p] == '-'
			p += 1
		}
		exp_lo = p
		exp_d, eok := scan_digits(s, &p, &underscores, ALLOW_US)
		if !eok || exp_d == 0 { return }
		exp_hi = p
	}
	ok = p == n
	return
}

@(require_results)
valid_decimal_text :: proc "contextless" (s: string) -> bool {
	_, _, _, _, _, _, _, _, _, _, _, ok := scan_decimal_text(s, false)
	return ok
}

// Normalizes non-JSON decimal spellings (leading `+`, leading/trailing `.`, `_` between digits).
// Validates before allocating, so invalid inputs never return `.Out_Of_Memory`.
@(require_results)
normalize_decimal_text :: proc(s: string, buf: []u8, allocator: runtime.Allocator) -> (out: string, owned: bool, status: Decimal_Normalize_Status) {
	int_lo, int_hi, frac_lo, frac_hi, _, _, keep_sign, _, has_dot, has_exp, underscores, valid := scan_decimal_text(s, true)
	if !valid { return "", false, .Invalid }
	start := int_lo
	prepend_zero := has_dot && int_hi == int_lo
	end := len(s)
	if has_dot && frac_hi == frac_lo && !has_exp {
		end -= 1
	}
	need := int(keep_sign) + int(prepend_zero) + (end - start) - underscores
	dst, heap := buf, false
	if need > len(buf) {
		if allocator.procedure == nil {
			return "", false, .Out_Of_Memory
		}
		raw, err := make([]u8, need, allocator)
		if err != nil || len(raw) < need { return "", false, .Out_Of_Memory }
		dst, heap = raw, true
	}
	n := 0
	if keep_sign { dst[n] = '-'; n += 1 }
	if prepend_zero { dst[n] = '0'; n += 1 }
	for i in start ..< end {
		if c := s[i]; c != '_' { dst[n] = c; n += 1 }
	}
	return string(dst[:n]), heap, .Ok
}

// Validates and parses decimal text into `Decimal` (slices borrow `text`).
@(require_results)
decimal_parse :: proc "contextless" (text: string) -> (d: Decimal, ok: bool) #optional_ok #no_bounds_check {
	int_lo, int_hi, frac_lo, frac_hi, exp_lo, exp_hi, neg, exp_neg, _, _, _, valid := scan_decimal_text(text, false)
	if !valid { return {}, false }

	whole := text[int_lo:int_hi]
	fraction := text[frac_lo:frac_hi]
	exp_digits := trim_left_zero(text[exp_lo:exp_hi]) if exp_hi > exp_lo else ""
	head, tail := trim_left_zero(whole), fraction
	skipped := len(whole) - len(head)
	if head == "" {
		significant := trim_left_zero(tail)
		skipped += len(tail) - len(significant)
		head, tail = trim_right_zero(significant), ""
	} else {
		tail = trim_right_zero(tail)
		if tail == "" { head = trim_right_zero(head) }
	}
	d.head, d.tail = head, tail
	d.neg = neg && head != ""
	if head != "" {
		point := i128(len(whole) - skipped)
		if len(exp_digits) > EXPONENT_DIGITS {
			d.point, d.wide, d.wide_neg = point, exp_digits, exp_neg
		} else {
			e := digits_value(exp_digits)
			d.point = point - e if exp_neg else point + e
		}
	}
	return d, true
}

@(require_results)
decimal_compare :: proc "contextless" (x, y: Decimal) -> int {
	if x.neg != y.neg { return -1 if x.neg else 1 }
	order := int(x.head != "") - int(y.head != "")
	if x.head != "" && y.head != "" {
		order = point_order(x, y)
		if order == 0 { order = digits_order(x, y) }
	}
	return -order if x.neg else order
}

@(private = "file", require_results)
decimal_mag :: #force_inline proc "contextless" ($T: typeid, d: Decimal, $MAX_POINT: i128) -> (m: T, ok: bool) {
	digits := len(d.head) + len(d.tail)
	if d.wide != "" || d.point < i128(digits) || d.point > MAX_POINT { return 0, false }
	for s in ([2]string{d.head, d.tail}) {
		for c in transmute([]u8)s { m = m * 10 + T(c - '0') }
	}
	for _ in digits ..< int(d.point) { m *= 10 }
	return m, true
}

@(require_results)
decimal_i64 :: proc "contextless" (d: Decimal) -> (v: i64, ok: bool) {
	if d.head == "" { return 0, true }
	m := decimal_mag(u64, d, 19) or_return
	if m > u64(max(i64)) + (1 if d.neg else 0) { return 0, false }
	if d.neg { return min(i64) if m == u64(max(i64)) + 1 else -i64(m), true }
	return i64(m), true
}

@(require_results)
decimal_u64 :: proc "contextless" (d: Decimal) -> (v: u64, ok: bool) {
	if d.head == "" { return 0, true }
	if d.neg { return 0, false }
	m := decimal_mag(u128, d, 20) or_return
	if m > u128(max(u64)) { return 0, false }
	return u64(m), true
}

@(require_results)
decimal_integral :: proc "contextless" (d: Decimal) -> bool {
	if d.wide != "" { return !d.wide_neg }
	return d.head == "" || d.point >= i128(len(d.head) + len(d.tail))
}

@(require_results)
decimal_divisor_judged :: proc "contextless" (y: Decimal) -> bool {
	return y.wide == "" && len(y.head) + len(y.tail) <= LONG_DIVISOR_DIGITS
}

@(private = "file", require_results)
mod_multiple_of :: #force_inline proc "contextless" ($T: typeid, x, y: Decimal, nx, ny, shift: int) -> bool {
	MAX_DIRECT :: 19 when T == u64 else 38
	divisor := T(0)
	for i in 0 ..< ny { divisor = divisor * 10 + T(digit_at(y, i) - '0') }
	remainder := T(0)
	if nx <= MAX_DIRECT {
		val := T(0)
		for i in 0 ..< nx { val = val * 10 + T(digit_at(x, i) - '0') }
		remainder = val % divisor
	} else {
		for i in 0 ..< nx { remainder = (remainder * 10 + T(digit_at(x, i) - '0')) % divisor }
	}
	if remainder == 0 { return true }
	if shift == 0 { return false }
	power, square := T(1) % divisor, T(10) % divisor
	for k := shift; k > 0; k >>= 1 {
		if k & 1 != 0 { power = power * square % divisor }
		square = square * square % divisor
	}
	return remainder * power % divisor == 0
}

// Tests whether `y` divides `x` (`0 | x` iff `x == 0`; JSON Schema rejects `multipleOf <= 0` separately).
@(require_results)
decimal_multiple_of :: proc "contextless" (x, y: Decimal) -> (multiple, exact: bool) {
	nx, ny := len(x.head) + len(x.tail), len(y.head) + len(y.tail)
	switch {
	case y.head == "":               return x.head == "", true
	case x.head == "":               return true, true
	case !decimal_divisor_judged(y): return false, false
	}
	gap := i128(ny - nx)
	if point_order(x, y, gap) < 0 { return false, true }
	shift := MULTIPLE_SHIFT
	if point_order(x, y, gap - MULTIPLE_SHIFT) < 0 {
		if len(x.wide) > LOW_DIGITS { return false, false }
		e := digits_value(x.wide)
		diff := x.point + gap - y.point + (-e if x.wide_neg else e)
		if diff < 0 { return false, true }
		shift = int(min(diff, i128(MULTIPLE_SHIFT)))
	}
	if ny <= MULTIPLE_DIGITS_U64 { return mod_multiple_of(u64, x, y, nx, ny, shift), true }
	if ny <= MULTIPLE_DIGITS { return mod_multiple_of(u128, x, y, nx, ny, shift), true }
	return long_multiple_of(x, y, shift)
}

// Hash consistent with `decimal_compare`: uses `i128` effective exponent when `|E| < LOW_SCALE`,
// and `(sign, base-10 digits)` above that.
@(require_results)
hash_decimal :: proc "contextless" (d: Decimal) -> u64 {
	if d.head == "" { return hash_mix(DECIMAL_HASH_SEED, DECIMAL_HASH_TAG) }
	h := hash_mix(DECIMAL_HASH_SEED, DECIMAL_HASH_TAG | (u64(d.neg) << 8))
	for c in transmute([]u8)d.head { h = hash_byte(h, c) }
	for c in transmute([]u8)d.tail { h = hash_byte(h, c) }
	h = hash_mix(h, u64(len(d.head) + len(d.tail)))
	if d.wide == "" {
		return hash_mix(hash_mix(h, u64(d.point)), u64(d.point >> 64))
	}
	if len(d.wide) <= 37 {
		e := digits_value(d.wide)
		eff := d.point - e if d.wide_neg else d.point + e
		if -LOW_SCALE < eff && eff < LOW_SCALE {
			return hash_mix(hash_mix(h, u64(eff)), u64(eff >> 64))
		}
		buf: [40]u8 = ---
		rem := u128(abs(eff))
		at := len(buf)
		for rem > 0 {
			at -= 1
			buf[at] = u8('0' + rem % 10)
			rem /= 10
		}
		eh := hash_mix(h, u64(eff < 0) | 2)
		for c in buf[at:] { eh = hash_byte(eh, c) }
		return hash_mix(eh, u64(len(buf) - at))
	}
	return hash_decimal_wide(h, d)
}

@(private = "file", cold, require_results)
hash_decimal_wide :: #force_no_inline proc "contextless" (h: u64, d: Decimal) -> u64 {
	high, low := split_low(d.wide)
	delta := -d.point if d.wide_neg else d.point
	sum_low := low + delta
	carry := 0
	if sum_low >= LOW_SCALE {
		sum_low -= LOW_SCALE
		carry = 1
	} else if sum_low < 0 {
		sum_low += LOW_SCALE
		carry = -1
	}
	low_buf: [LOW_DIGITS]u8 = ---
	rem := u128(sum_low)
	for i := LOW_DIGITS - 1; i >= 0; i -= 1 {
		low_buf[i] = u8('0' + rem % 10)
		rem /= 10
	}
	eh := hash_mix(h, u64(d.wide_neg) | 2)
	total := LOW_DIGITS
	switch carry {
	case 0:
		for c in transmute([]u8)high { eh = hash_byte(eh, c) }
		total += len(high)
	case 1:
		r := len(high) - 1
		for r >= 0 && high[r] == '9' { r -= 1 }
		if r < 0 {
			eh = hash_byte(eh, '1')
			for _ in 0 ..< len(high) { eh = hash_byte(eh, '0') }
			total += len(high) + 1
		} else {
			for c in transmute([]u8)high[:r] { eh = hash_byte(eh, c) }
			eh = hash_byte(eh, high[r] + 1)
			for _ in r + 1 ..< len(high) { eh = hash_byte(eh, '0') }
			total += len(high)
		}
	case -1:
		r := len(high) - 1
		for r >= 0 && high[r] == '0' { r -= 1 }
		if r == 0 && high[0] == '1' {
			for _ in 1 ..< len(high) { eh = hash_byte(eh, '9') }
			total += len(high) - 1
		} else {
			for c in transmute([]u8)high[:r] { eh = hash_byte(eh, c) }
			eh = hash_byte(eh, high[r] - 1)
			for _ in r + 1 ..< len(high) { eh = hash_byte(eh, '9') }
			total += len(high)
		}
	}
	for c in low_buf { eh = hash_byte(eh, c) }
	return hash_mix(eh, u64(total))
}

@(require_results)
hash_mix :: #force_inline proc "contextless" (h, x: u64) -> u64 {
	v := (h ~ x) * 0xBF58476D1CE4E5B9
	return v ~ (v >> 31)
}

@(require_results)
hash_byte :: #force_inline proc "contextless" (h: u64, c: u8) -> u64 {
	return (h ~ u64(c)) * 0x100000001B3
}

@(private = "file")
trim_left_zero :: proc "contextless" (s: string) -> string {
	i := 0
	for i < len(s) && s[i] == '0' { i += 1 }
	return s[i:]
}

@(private = "file")
trim_right_zero :: proc "contextless" (s: string) -> string {
	n := len(s)
	for n > 0 && s[n - 1] == '0' { n -= 1 }
	return s[:n]
}

@(private = "file")
digits_value :: proc "contextless" (digits: string) -> (n: i128) {
	for c in transmute([]u8)digits { n = n * 10 + i128(c - '0') }
	return
}

@(private = "file")
digits_order :: proc "contextless" (x, y: Decimal) -> int {
	nx, ny := len(x.head) + len(x.tail), len(y.head) + len(y.tail)
	for i in 0 ..< min(nx, ny) {
		if cx, cy := digit_at(x, i), digit_at(y, i); cx != cy { return -1 if cx < cy else 1 }
	}
	return -1 if nx < ny else (1 if nx > ny else 0)
}

@(private = "file")
digit_at :: proc "contextless" (d: Decimal, i: int) -> u8 {
	return d.head[i] if i < len(d.head) else d.tail[i - len(d.head)]
}

@(private = "file")
point_order :: proc "contextless" (x, y: Decimal, k: i128 = 0) -> int {
	if x.wide == "" && y.wide == "" { return sign_of(x.point + k - y.point) }
	return point_order_wide(x, y, k)
}

@(private = "file", cold)
point_order_wide :: #force_no_inline proc "contextless" (x, y: Decimal, k: i128) -> int {
	if x.wide == "" {
		t := y.point - k - x.point
		return sum_order(y.wide, -t, "") if y.wide_neg else -sum_order(y.wide, t, "")
	}
	if y.wide != "" && x.wide_neg != y.wide_neg { return -1 if x.wide_neg else 1 }
	t := x.point + k - y.point
	return -sum_order(x.wide, -t, y.wide) if x.wide_neg else sum_order(x.wide, t, y.wide)
}

@(private = "file")
sum_order :: proc "contextless" (a: string, ta: i128, b: string) -> int {
	high_a, low_a := split_low(a)
	high_b, low_b := split_low(b)
	switch high := compare_digits(high_a, high_b); {
	case high == 0: return sign_of(low_a - low_b + ta)
	case high < 0:  return sign_of(low_a - low_b + ta - LOW_SCALE) if next_digits(high_a, high_b) else -1
	case:           return sign_of(low_a - low_b + ta + LOW_SCALE) if next_digits(high_b, high_a) else 1
	}
}

@(private = "file")
split_low :: proc "contextless" (digits: string) -> (high: string, low: i128) {
	cut := max(len(digits) - LOW_DIGITS, 0)
	return digits[:cut], digits_value(digits[cut:])
}

@(private = "file")
compare_digits :: proc "contextless" (a, b: string) -> int {
	if len(a) != len(b) { return -1 if len(a) < len(b) else 1 }
	return -1 if a < b else (1 if a > b else 0)
}

@(private = "file")
next_digits :: proc "contextless" (a, b: string) -> bool {
	i := len(a) - 1
	for i >= 0 && a[i] == '9' { i -= 1 }
	if i < 0 { return len(b) == len(a) + 1 && b[0] == '1' && trim_left_zero(b[1:]) == "" }
	return len(b) == len(a) && a[:i] == b[:i] && b[i] == a[i] + 1 && trim_left_zero(b[i + 1:]) == ""
}

@(private = "file")
sign_of :: proc "contextless" (n: i128) -> int { return -1 if n < 0 else (1 if n > 0 else 0) }

@(private = "file", cold)
long_multiple_of :: #force_no_inline proc "contextless" (x, y: Decimal, shift: int) -> (multiple, exact: bool) {
	width := len(y.head) + len(y.tail) + 1
	divisor: [LONG_DIVISOR_DIGITS + 1]u8 = ---
	divisor[0] = 0
	remainder: [LONG_DIVISOR_DIGITS + 1]u8 = ---
	for i in 0 ..< width { remainder[i] = 0 }
	for i in 1 ..< width { divisor[i] = digit_at(y, i - 1) - '0' }
	for i in 0 ..< len(x.head) + len(x.tail) { long_step(remainder[:width], divisor[:width], digit_at(x, i) - '0') }
	for _ in 0 ..< shift { long_step(remainder[:width], divisor[:width], 0) }
	for digit in remainder[:width] { if digit != 0 { return false, true } }
	return true, true
}

@(private = "file")
long_step :: proc "contextless" (remainder, divisor: []u8, digit: u8) {
	copy(remainder, remainder[1:])
	remainder[len(remainder) - 1] = digit
	for string(remainder) >= string(divisor) {
		borrow: i8
		for i := len(remainder) - 1; i >= 0; i -= 1 {
			d := i8(remainder[i]) - i8(divisor[i]) - borrow
			borrow = 0
			if d < 0 { d += 10; borrow = 1 }
			remainder[i] = u8(d)
		}
	}
}

// Base-10^9 decimal limb accumulator (least-significant limb first) for cold multi-word integer spelling.
Dec_Limbs :: struct {
	limbs: []u32,
	n:     int,
}

@(private = "file")
DEC_LIMB_BASE :: u64(1_000_000_000)

// Sets `d` to `d * mul + add` (`mul <= 1 << 32`, `add < 1 << 63`). Returns false if `d.limbs` overflows.
@(require_results)
dec_limbs_mul_add :: proc "contextless" (d: ^Dec_Limbs, mul: u64, add: u64) -> bool #no_bounds_check {
	carry := add
	for k in 0 ..< d.n {
		v := u64(d.limbs[k]) * mul + carry
		d.limbs[k], carry = u32(v % DEC_LIMB_BASE), v / DEC_LIMB_BASE
	}
	for carry > 0 {
		if d.n == len(d.limbs) {
			return false
		}
		d.limbs[d.n] = u32(carry % DEC_LIMB_BASE)
		d.n += 1
		carry /= DEC_LIMB_BASE
	}
	return true
}

// Formats `d` into `buf` as base-10 ASCII with optional leading `'-'` (omitted for zero). False if `buf` is too short.
@(require_results)
dec_limbs_text :: proc "contextless" (d: ^Dec_Limbs, buf: []u8, negative: bool) -> (s: string, ok: bool) #no_bounds_check {
	if d.n == 0 {
		if len(buf) < 1 {
			return
		}
		buf[0] = '0'
		return string(buf[:1]), true
	}
	top := d.limbs[d.n - 1]
	width := 1
	for v := top; v >= 10; v /= 10 {
		width += 1
	}
	sign := 1 if negative else 0
	need := sign + width + 9 * (d.n - 1)
	if len(buf) < need {
		return
	}
	if negative {
		buf[0] = '-'
	}
	at := sign
	for k := width - 1; k >= 0; k -= 1 {
		buf[at + k] = '0' + u8(top % 10)
		top /= 10
	}
	at += width
	for l := d.n - 2; l >= 0; l -= 1 {
		v := d.limbs[l]
		for k := 8; k >= 0; k -= 1 {
			buf[at + k] = '0' + u8(v % 10)
			v /= 10
		}
		at += 9
	}
	return string(buf[:at]), true
}

// Streams base-10 ASCII digits of `limbs` (least-significant limb first) through `emit`.
dec_limbs_emit :: proc "contextless" (limbs: []u32, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool #no_bounds_check {
	n := len(limbs)
	for n > 0 && limbs[n - 1] == 0 { n -= 1 }
	if n == 0 {
		return emit(state, '0')
	}
	dec: [9]u8 = ---
	w := 0
	for v := limbs[n - 1]; v > 0; v /= 10 {
		dec[w] = '0' + u8(v % 10)
		w += 1
	}
	for k := w - 1; k >= 0; k -= 1 {
		if !emit(state, dec[k]) { return false }
	}
	for l := n - 2; l >= 0; l -= 1 {
		v := limbs[l]
		for k := 8; k >= 0; k -= 1 {
			dec[k] = '0' + u8(v % 10)
			v /= 10
		}
		for k in 0 ..< 9 {
			if !emit(state, dec[k]) { return false }
		}
	}
	return true
}

@(private = "file", require_results)
mul10_add_u256 :: #force_inline proc "contextless" (w: ^[4]u64, add: u64) -> bool {
	carry := u128(add)
	for i in 0 ..< 4 {
		cur := u128(w[i]) * 10 + carry
		w[i] = u64(cur)
		carry = cur >> 64
	}
	return carry == 0
}

// Parses decimal text `s` into an unsigned 256-bit unscaled magnitude `w` scaled by `10^scale`.
@(require_results)
parse_decimal_unscaled_u256 :: proc "contextless" (s: string, scale: i32, prec: i32) -> (w: [4]u64, neg: bool, ok: bool) {
	d, dok := decimal_parse(s)
	if !dok {
		return {}, false, false
	}
	if d.head == "" {
		return {}, false, true
	}
	if d.wide != "" {
		return {}, false, false
	}
	num_digits := len(d.head) + len(d.tail)
	shift := d.point + i128(scale) - i128(num_digits)
	if shift < 0 || shift > 78 {
		return {}, false, false
	}
	total_digits := num_digits + int(shift)
	if total_digits > 78 || (prec > 0 && total_digits > int(prec)) {
		return {}, false, false
	}
	for c in transmute([]u8)d.head {
		if !mul10_add_u256(&w, u64(c - '0')) {
			return {}, false, false
		}
	}
	for c in transmute([]u8)d.tail {
		if !mul10_add_u256(&w, u64(c - '0')) {
			return {}, false, false
		}
	}
	for _ in 0 ..< int(shift) {
		if !mul10_add_u256(&w, 0) {
			return {}, false, false
		}
	}
	return w, d.neg, true
}

@(private = "file")
negate_u256 :: #force_inline proc "contextless" (w: ^[4]u64) {
	carry := u64(1)
	for i in 0 ..< 4 {
		inv := ~w[i]
		sum := inv + carry
		carry = 1 if sum < inv else 0
		w[i] = sum
	}
}

// Encodes signed 256-bit magnitude `(w_in, neg)` as big-endian two's complement into `out`.
@(require_results)
encode_decimal_twos_comp_be :: proc "contextless" (w_in: [4]u64, neg: bool, out: ^[32]u8) -> bool #no_bounds_check {
	w := w_in
	if !neg {
		if (w[3] >> 63) != 0 {
			return false
		}
	} else {
		is_min256 := w[0] == 0 && w[1] == 0 && w[2] == 0 && w[3] == (u64(1) << 63)
		if (w[3] >> 63) != 0 && !is_min256 {
			return false
		}
		negate_u256(&w)
	}
	for limb in 0 ..< 4 {
		intrinsics.unaligned_store((^u64be)(&out[(3 - limb) * 8]), u64be(w[limb]))
	}
	return true
}

// Encodes signed 128-bit or 256-bit magnitude `(w_in, neg)` as little-endian two's complement into `out`.
@(require_results)
encode_decimal_twos_comp_le :: proc "contextless" (w_in: [4]u64, neg: bool, bits: i32, out: ^[32]u8) -> bool #no_bounds_check {
	w := w_in
	if bits == 128 {
		if (w[2] | w[3]) != 0 {
			return false
		}
		if !neg {
			if (w[1] >> 63) != 0 {
				return false
			}
		} else {
			is_min128 := w[0] == 0 && w[1] == (u64(1) << 63)
			if (w[1] >> 63) != 0 && !is_min128 {
				return false
			}
			negate_u256(&w)
		}
		intrinsics.unaligned_store((^u64le)(&out[0]), u64le(w[0]))
		intrinsics.unaligned_store((^u64le)(&out[8]), u64le(w[1]))
		return true
	}
	if bits != 256 {
		return false
	}
	if !neg {
		if (w[3] >> 63) != 0 {
			return false
		}
	} else {
		is_min256 := w[0] == 0 && w[1] == 0 && w[2] == 0 && w[3] == (u64(1) << 63)
		if (w[3] >> 63) != 0 && !is_min256 {
			return false
		}
		negate_u256(&w)
	}
	for limb in 0 ..< 4 {
		intrinsics.unaligned_store((^u64le)(&out[limb * 8]), u64le(w[limb]))
	}
	return true
}
