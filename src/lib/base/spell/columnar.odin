package spell

import "base:intrinsics"

// Temporal and fixed-scale 64/128/256-bit decimal formatters for columnar formats (Arrow, Parquet).

// Proleptic Gregorian day bound (~+/-1e12 years) that keeps `civil_from_days_i64` overflow-free.
@(private = "file")
MAX_CIVIL_DAYS :: i64(365_242_500_000_000)

@(private = "file")
MAX_DECIMAL_SCALE :: i32(128)

// Formats proleptic Gregorian `days` since 1970-01-01 as `[-]YYYY...-MM-DD`.
@(require_results)
format_date_days :: proc "contextless" (days: i64, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if days < -MAX_CIVIL_DAYS || days > MAX_CIVIL_DAYS {
		return 0, false
	}
	if days >= -719528 && days <= 2932896 {
		if len(buf) < 10 {
			return 0, false
		}
		yu, mu, du := civil_from_days0(u32(days + 719528))
		put_2d(buf, 0, int(yu / 100))
		put_2d(buf, 2, int(yu % 100))
		buf[4] = '-'
		put_2d(buf, 5, int(mu))
		buf[7] = '-'
		put_2d(buf, 8, int(du))
		return 10, true
	}
	y, mi, di := civil_from_days_i64(days)
	neg := y < 0
	uy := u64(-y) if neg else u64(y)
	ydig: [24]u8 = ---
	yn := put_u64(&ydig[0], uy)
	pad := max(4 - yn, 0)
	if len(buf) < int(neg) + pad + yn + 6 {
		return 0, false
	}
	p := 0
	if neg { buf[p] = '-'; p += 1 }
	for _ in 0 ..< pad { buf[p] = '0'; p += 1 }
	copy(buf[p:], ydig[:yn]); p += yn
	buf[p] = '-'; p += 1
	put_2d(buf, p, int(mi)); p += 2
	buf[p] = '-'; p += 1
	put_2d(buf, p, int(di)); p += 2
	return p, true
}

// Caller ensures `secs_in_day < 86400`, `0 <= frac_digits <= 9`, and `frac < 10^frac_digits`.
@(private = "file", require_results)
format_time_parts :: proc "contextless" (secs_in_day, frac: u32, frac_digits: int, is_utc: bool, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	trim := 0
	f := frac
	if frac_digits > 0 && f != 0 {
		trim = frac_digits
		for f % 10 == 0 {
			f /= 10
			trim -= 1
		}
	}
	need := 8 + (1 + trim if trim > 0 else 0) + int(is_utc)
	if len(buf) < need {
		return 0, false
	}
	h := secs_in_day / 3600
	rem := secs_in_day % 3600
	put_2d(buf, 0, int(h))
	buf[2] = ':'
	put_2d(buf, 3, int(rem / 60))
	buf[5] = ':'
	put_2d(buf, 6, int(rem % 60))
	p := 8
	if trim > 0 {
		buf[8] = '.'
		for k := trim - 1; k >= 0; k -= 1 {
			buf[9 + k] = u8('0' + f % 10)
			f /= 10
		}
		p = 9 + trim
	}
	if is_utc {
		buf[p] = 'Z'
		p += 1
	}
	return p, true
}

// Formats a time-of-day `val` in units of `10^-frac_digits` seconds (`0 <= frac_digits <= 9`).
// Rejects negative values and values >= 86400 s.
@(require_results)
format_time_of_day :: proc "contextless" (val: i64, frac_digits: int, is_utc: bool, buf: []u8) -> (n: int, ok: bool) {
	if val < 0 || frac_digits < 0 || frac_digits > 9 {
		return 0, false
	}
	secs, frac := val, i64(0)
	if frac_digits > 0 {
		div := i64(POW10_U64[frac_digits])
		secs = val / div
		frac = val % div
	}
	if secs >= 86400 {
		return 0, false
	}
	return format_time_parts(u32(secs), u32(frac), frac_digits, is_utc, buf)
}

// Formats a signed epoch timestamp `val` in units of `10^-frac_digits` seconds (`0 <= frac_digits <= 9`) as ISO-8601.
@(require_results)
format_timestamp :: proc "contextless" (val: i64, frac_digits: int, is_utc: bool, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if frac_digits < 0 || frac_digits > 9 {
		return 0, false
	}
	secs, frac := val, i64(0)
	if frac_digits > 0 {
		div := i64(POW10_U64[frac_digits])
		secs = val / div
		frac = val % div
		if frac < 0 {
			frac += div
			secs -= 1
		}
	}
	days := secs / 86400
	rem := secs % 86400
	if rem < 0 {
		rem += 86400
		days -= 1
	}
	dn, dok := format_date_days(days, buf)
	if !dok || dn >= len(buf) {
		return 0, false
	}
	buf[dn] = 'T'
	tn, tok := format_time_parts(u32(rem), u32(frac), frac_digits, is_utc, buf[dn + 1:])
	if !tok {
		return 0, false
	}
	return dn + 1 + tn, true
}

@(private = "file", require_results)
parse_2d_col :: #force_inline proc "contextless" (a, b: u8) -> (v: int, ok: bool) {
	if a < '0' || a > '9' || b < '0' || b > '9' {
		return 0, false
	}
	return int(a - '0') * 10 + int(b - '0'), true
}

// Parses a leading ISO-8601 date `[-]YYYY...-MM-DD` into proleptic Gregorian days since 1970-01-01.
@(require_results)
parse_date_days_prefix :: proc "contextless" (s: string) -> (days: i64, consumed: int, ok: bool) #no_bounds_check {
	n := len(s)
	p := 0
	neg := false
	if p < n && s[p] == '-' {
		neg = true
		p += 1
	}
	y_start := p
	y_mag := i64(0)
	for p < n && s[p] >= '0' && s[p] <= '9' {
		if y_mag > 99_999_999 {
			return 0, 0, false
		}
		y_mag = y_mag * 10 + i64(s[p] - '0')
		p += 1
	}
	if p - y_start < 4 || p + 6 > n || s[p] != '-' || s[p + 3] != '-' {
		return 0, 0, false
	}
	mo, mok := parse_2d_col(s[p + 1], s[p + 2])
	dy, dok := parse_2d_col(s[p + 4], s[p + 5])
	y := -y_mag if neg else y_mag
	if !mok || !dok || mo < 1 || mo > 12 || dy < 1 || dy > days_in_month(int(y), mo) {
		return 0, 0, false
	}
	return days_from_civil_i64(y, i64(mo), i64(dy)), p + 6, true
}

// Parses an exact ISO-8601 date `[-]YYYY...-MM-DD` into proleptic Gregorian days since 1970-01-01.
@(require_results)
parse_date_days :: proc "contextless" (s: string) -> (days: i64, ok: bool) {
	d, consumed, dok := parse_date_days_prefix(s)
	if !dok || consumed != len(s) {
		return 0, false
	}
	return d, true
}

@(private = "file", require_results)
parse_frac_digits :: proc "contextless" (s: string, p: ^int, want: int) -> (frac: i64, ok: bool) #no_bounds_check {
	start := p^
	f := i64(0)
	for p^ < len(s) && s[p^] >= '0' && s[p^] <= '9' {
		if p^ - start < want {
			f = f * 10 + i64(s[p^] - '0')
		}
		p^ += 1
	}
	nd := p^ - start
	if nd == 0 {
		return 0, false
	}
	for k := nd; k < want; k += 1 {
		f *= 10
	}
	return f, true
}

// Parses an ISO-8601 time-of-day `HH:MM:SS[.frac][Z]` into units of `10^-frac_digits` seconds (`0 <= frac_digits <= 9`).
@(require_results)
parse_time_of_day :: proc "contextless" (s: string, frac_digits: int) -> (val: i64, is_utc: bool, ok: bool) #no_bounds_check {
	if frac_digits < 0 || frac_digits > 9 {
		return 0, false, false
	}
	n := len(s)
	if n < 8 || s[2] != ':' || s[5] != ':' {
		return 0, false, false
	}
	h, hok := parse_2d_col(s[0], s[1])
	mi, miok := parse_2d_col(s[3], s[4])
	sec, sok := parse_2d_col(s[6], s[7])
	if !hok || !miok || !sok || h > 23 || mi > 59 || sec > 59 {
		return 0, false, false
	}
	p := 8
	frac := i64(0)
	if p < n && s[p] == '.' {
		p += 1
		fok: bool
		frac, fok = parse_frac_digits(s, &p, frac_digits)
		if !fok {
			return 0, false, false
		}
	}
	if p < n && (s[p] == 'Z' || s[p] == 'z') {
		is_utc = true
		p += 1
	}
	if p != n {
		return 0, false, false
	}
	scale := i64(POW10_U64[frac_digits])
	return i64(h * 3600 + mi * 60 + sec) * scale + frac, is_utc, true
}

// Parses an ISO-8601 timestamp `YYYY-MM-DD[T|t| ]HH:MM[:SS[.frac]][Z|±HH:MM]` into signed epoch units of
// `10^-frac_digits` seconds (`0 <= frac_digits <= 9`). Reports `has_offset` when a timezone suffix was present.
@(require_results)
parse_timestamp :: proc "contextless" (s: string, frac_digits: int) -> (val: i64, has_offset: bool, ok: bool) #no_bounds_check {
	if frac_digits < 0 || frac_digits > 9 {
		return 0, false, false
	}
	days, p, dok := parse_date_days_prefix(s)
	n := len(s)
	if !dok || p >= n || (s[p] != 'T' && s[p] != 't' && s[p] != ' ') {
		return 0, false, false
	}
	p += 1
	if p + 5 > n || s[p + 2] != ':' {
		return 0, false, false
	}
	h, hok := parse_2d_col(s[p], s[p + 1])
	mi, miok := parse_2d_col(s[p + 3], s[p + 4])
	if !hok || !miok || h > 23 || mi > 59 {
		return 0, false, false
	}
	p += 5
	sec := 0
	frac := i64(0)
	if p < n && s[p] == ':' {
		if p + 3 > n {
			return 0, false, false
		}
		sok: bool
		sec, sok = parse_2d_col(s[p + 1], s[p + 2])
		if !sok || sec > 60 {
			return 0, false, false
		}
		p += 3
		if p < n && s[p] == '.' {
			p += 1
			fok: bool
			frac, fok = parse_frac_digits(s, &p, frac_digits)
			if !fok {
				return 0, false, false
			}
		}
	}
	offset_min := 0
	rem := n - p
	switch {
	case rem == 0:
	case rem == 1 && (s[p] == 'Z' || s[p] == 'z'):
		has_offset = true
	case rem == 6 && (s[p] == '+' || s[p] == '-') && s[p + 3] == ':':
		oh, ohok := parse_2d_col(s[p + 1], s[p + 2])
		om, omok := parse_2d_col(s[p + 4], s[p + 5])
		if !ohok || !omok || oh > 23 || om > 59 {
			return 0, false, false
		}
		offset_min = -(oh * 60 + om) if s[p] == '-' else (oh * 60 + om)
		has_offset = true
	case:
		return 0, false, false
	}
	if sec == 60 {
		utc_min := h * 60 + mi - offset_min
		if !has_offset || (utc_min != 1439 && utc_min != -1) {
			return 0, false, false
		}
	}
	scale := i128(POW10_U64[frac_digits])
	sec128 := i128(days) * 86400 + i128(h * 3600 + mi * 60 + sec) - i128(offset_min) * 60
	val128 := sec128 * scale + i128(frac)
	if val128 < i128(min(i64)) || val128 > i128(max(i64)) {
		return 0, false, false
	}
	return i64(val128), has_offset, true
}

// Formats unsigned digits `dig` (no leading zeros except `"0"`) with sign `neg` and decimal `scale`.
// Zero with `scale <= 0` always formats as `"0"`.
@(private = "file", require_results)
format_decimal_digits :: proc "contextless" (dig: []u8, neg: bool, scale: i32, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if scale < -MAX_DECIMAL_SCALE || scale > MAX_DECIMAL_SCALE || len(dig) == 0 {
		return 0, false
	}
	is_zero := len(dig) == 1 && dig[0] == '0'
	if is_zero && scale <= 0 {
		if len(buf) < 1 { return 0, false }
		buf[0] = '0'
		return 1, true
	}
	sign_len := 1 if (neg && !is_zero) else 0
	sc := int(scale)
	need: int
	switch {
	case sc <= 0:        need = sign_len + len(dig) - sc
	case len(dig) <= sc: need = sign_len + 2 + sc
	case:                need = sign_len + len(dig) + 1
	}
	if len(buf) < need { return 0, false }
	p := 0
	if sign_len == 1 { buf[p] = '-'; p += 1 }
	switch {
	case sc <= 0:
		copy(buf[p:], dig); p += len(dig)
		for _ in 0 ..< -sc { buf[p] = '0'; p += 1 }
	case len(dig) <= sc:
		buf[p] = '0'; buf[p + 1] = '.'; p += 2
		for _ in 0 ..< (sc - len(dig)) { buf[p] = '0'; p += 1 }
		copy(buf[p:], dig); p += len(dig)
	case:
		split := len(dig) - sc
		copy(buf[p:], dig[:split]); p += split
		buf[p] = '.'; p += 1
		copy(buf[p:], dig[split:]); p += sc
	}
	return p, true
}

// Formats a signed 64-bit unscaled integer with decimal `scale` into `buf`.
@(require_results)
format_decimal_i64 :: proc "contextless" (val: i64, scale: i32, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	neg := val < 0
	mag := (~u64(val)) + 1 if neg else u64(val)
	digits: [24]u8 = ---
	dn := put_u64(&digits[0], mag)
	return format_decimal_digits(digits[:dn], neg, scale, buf)
}

@(private = "file", require_results)
format_decimal_u128 :: proc "contextless" (mag_in: u128, neg: bool, scale: i32, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	CHUNK :: u128(1_000_000_000_000_000_000)
	digits: [48]u8 = ---
	if mag_in <= u128(max(u64)) {
		dn := put_u64(&digits[0], u64(mag_in))
		return format_decimal_digits(digits[:dn], neg, scale, buf)
	}
	mag := mag_in
	k := len(digits)
	for mag >= CHUNK {
		q := mag / CHUNK
		rem := u64(mag - q * CHUNK)
		mag = q
		for _ in 0 ..< 18 {
			k -= 1
			digits[k] = u8('0' + u8(rem % 10))
			rem /= 10
		}
	}
	top: [24]u8 = ---
	tn := put_u64(&top[0], u64(mag))
	k -= tn
	copy(digits[k:], top[:tn])
	return format_decimal_digits(digits[k:], neg, scale, buf)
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

@(private = "file", require_results)
format_decimal_u256 :: proc "contextless" (w_in: [4]u64, neg: bool, scale: i32, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	BASE :: u128(1_000_000_000)
	w := w_in
	if w[2] == 0 && w[3] == 0 {
		return format_decimal_u128((u128(w[1]) << 64) | u128(w[0]), neg, scale, buf)
	}
	digits: [81]u8 = --- // 9 chunks * 9 digits >= 78 digits of 2^256
	k := len(digits)
	for w[0] != 0 || w[1] != 0 || w[2] != 0 || w[3] != 0 {
		rem := u64(0)
		for j := 3; j >= 0; j -= 1 {
			cur := (u128(rem) << 64) | u128(w[j])
			w[j] = u64(cur / BASE)
			rem = u64(cur % BASE)
		}
		if w[0] == 0 && w[1] == 0 && w[2] == 0 && w[3] == 0 {
			for rem != 0 {
				k -= 1
				digits[k] = u8('0' + u8(rem % 10))
				rem /= 10
			}
		} else {
			for _ in 0 ..< 9 {
				k -= 1
				digits[k] = u8('0' + u8(rem % 10))
				rem /= 10
			}
		}
	}
	return format_decimal_digits(digits[k:], neg, scale, buf)
}

// Formats a two's-complement decimal integer with `scale` into `buf`.
// Big-endian accepts 1..=32 bytes (Parquet); little-endian accepts exactly 16 or 32 bytes (Arrow).
@(require_results)
format_decimal_bytes :: proc "contextless" (raw: []u8, scale: i32, big_endian: bool, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if !big_endian {
		switch len(raw) {
		case 16:
			lo := u64(intrinsics.unaligned_load((^u64le)(raw_data(raw))))
			hi := u64(intrinsics.unaligned_load((^u64le)(raw_data(raw)[8:])))
			val := (u128(hi) << 64) | u128(lo)
			neg := (hi >> 63) != 0
			if neg { val = (~val) + 1 }
			return format_decimal_u128(val, neg, scale, buf)
		case 32:
			w: [4]u64 = ---
			for limb in 0 ..< 4 {
				w[limb] = u64(intrinsics.unaligned_load((^u64le)(raw_data(raw)[limb * 8:])))
			}
			neg := (w[3] >> 63) != 0
			if neg { negate_u256(&w) }
			return format_decimal_u256(w, neg, scale, buf)
		}
		return 0, false
	}
	if len(raw) == 0 || len(raw) > 32 {
		return 0, false
	}
	neg := (raw[0] & 0x80) != 0
	if len(raw) <= 16 {
		acc := ~u128(0) if neg else u128(0)
		for b in raw {
			acc = (acc << 8) | u128(b)
		}
		mag := (~acc) + 1 if neg else acc
		return format_decimal_u128(mag, neg, scale, buf)
	}
	// Sign-extend to 32 big-endian bytes, then read 4 little-endian u64 limbs.
	padded: [32]u8 = ---
	fill := u8(0xFF) if neg else u8(0x00)
	pad_n := 32 - len(raw)
	for i in 0 ..< pad_n {
		padded[i] = fill
	}
	copy(padded[pad_n:], raw)
	w: [4]u64 = ---
	for limb in 0 ..< 4 {
		w[limb] = u64(intrinsics.unaligned_load((^u64be)(&padded[(3 - limb) * 8])))
	}
	if neg {
		negate_u256(&w)
	}
	return format_decimal_u256(w, neg, scale, buf)
}
