package spell

import "base:intrinsics"

// Shared temporal, decimal (128-bit and 256-bit), and UUID formatters for columnar formats.

// Bounds for proleptic Gregorian day numbers that guarantee zero i64 overflow in Howard Hinnant's civil calendar math
// (covers roughly +/- 1 trillion years).
@(private = "file")
MAX_CIVIL_DAYS :: i64(365_242_500_000_000)

// Safe decimal scale bounds to avoid unbounded trailing-zero expansion or silent truncation.
@(private = "file")
MAX_DECIMAL_SCALE :: i32(128)

// Formats a proleptic Gregorian date from `days` since 1970-01-01 as `[-]YYYY...-MM-DD`.
// Years outside 0000..=9999 are formatted with their full decimal digits (no modulo truncation).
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
	need := int(neg) + pad + yn + 6 // "-MM-DD"
	if len(buf) < need {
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

// Formats validated seconds-in-day (`0 <= secs_in_day < 86400`) and fractional sub-second units (`0 <= frac < 10^frac_digits`).
@(private = "file", require_results)
format_time_parts :: proc "contextless" (secs_in_day: i64, frac: i64, frac_digits: int, is_utc: bool, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if secs_in_day < 0 || secs_in_day >= 86400 || frac < 0 || frac_digits < 0 || frac_digits > 9 {
		return 0, false
	}
	if frac_digits == 0 && frac != 0 {
		return 0, false
	}
	digits: [9]u8
	trim := 0
	if frac_digits > 0 && frac != 0 {
		f := frac
		for k := frac_digits - 1; k >= 0; k -= 1 {
			digits[k] = u8('0' + f % 10)
			f /= 10
		}
		if f != 0 {
			return 0, false
		}
		trim = frac_digits
		for trim > 0 && digits[trim - 1] == '0' {
			trim -= 1
		}
	}
	need := 8 + (1 + trim if trim > 0 else 0) + (1 if is_utc else 0)
	if len(buf) < need {
		return 0, false
	}
	h := int(secs_in_day / 3600)
	m := int((secs_in_day / 60) % 60)
	s := int(secs_in_day % 60)
	p := 0
	put_2d(buf, p, h); p += 2
	buf[p] = ':'; p += 1
	put_2d(buf, p, m); p += 2
	buf[p] = ':'; p += 1
	put_2d(buf, p, s); p += 2
	if trim > 0 {
		buf[p] = '.'; p += 1
		copy(buf[p:], digits[:trim]); p += trim
	}
	if is_utc {
		buf[p] = 'Z'; p += 1
	}
	return p, true
}

// Formats a time-of-day value `val` in units of `1 / div` seconds (`div` = 1, 1e3, 1e6, or 1e9).
// Rejects negative values and values >= 86400 seconds instead of silently wrapping.
@(require_results)
format_time_of_day :: proc "contextless" (val: i64, div: i64, frac_digits: int, is_utc: bool, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if div <= 0 || val < 0 {
		return 0, false
	}
	secs := val / div
	if secs >= 86400 {
		return 0, false
	}
	frac := val % div
	return format_time_parts(secs, frac, frac_digits, is_utc, buf)
}

// Formats a signed epoch timestamp `val` in units of `1 / div` seconds (`div` = 1, 1e3, 1e6, or 1e9) as ISO-8601/RFC 3339.
@(require_results)
format_timestamp :: proc "contextless" (val: i64, div: i64, frac_digits: int, is_utc: bool, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if div <= 0 {
		return 0, false
	}
	secs := val / div
	frac := val % div
	if frac < 0 {
		frac += div
		secs -= 1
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
	tn, tok := format_time_parts(rem, frac, frac_digits, is_utc, buf[dn + 1:])
	if !tok {
		return 0, false
	}
	return dn + 1 + tn, true
}

// Formats unsigned decimal digits `dig` (with no leading zeros except `"0"`) using sign `neg` and decimal `scale`.
// When `dig` is `"0"` and `scale <= 0`, always emits `"0"` (never `"000"` or `"-0"`).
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
	case sc <= 0:       need = sign_len + len(dig) - sc
	case len(dig) <= sc: need = sign_len + 2 + sc
	case:               need = sign_len + len(dig) + 1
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

// Formats an unsigned 128-bit magnitude with sign `neg` and decimal `scale` into `buf`.
@(require_results)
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

// Formats a two's-complement 128-bit little-endian integer with decimal `scale` into `buf`.
@(require_results)
format_decimal128_le :: proc "contextless" (raw16: []u8, scale: i32, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if len(raw16) < 16 {
		return 0, false
	}
	lo := u64(intrinsics.unaligned_load((^u64le)(raw_data(raw16))))
	hi := u64(intrinsics.unaligned_load((^u64le)(raw_data(raw16)[8:])))
	val := (u128(hi) << 64) | u128(lo)
	neg := (hi >> 63) != 0
	if neg {
		val = (~val) + 1
	}
	return format_decimal_u128(val, neg, scale, buf)
}

// Formats a two's-complement 256-bit little-endian integer (`[4]u64` limbs) with decimal `scale` into `buf`.
@(require_results)
format_decimal256_le :: proc "contextless" (raw32: []u8, scale: i32, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if len(raw32) < 32 {
		return 0, false
	}
	w: [4]u64
	w[0] = u64(intrinsics.unaligned_load((^u64le)(raw_data(raw32))))
	w[1] = u64(intrinsics.unaligned_load((^u64le)(raw_data(raw32)[8:])))
	w[2] = u64(intrinsics.unaligned_load((^u64le)(raw_data(raw32)[16:])))
	w[3] = u64(intrinsics.unaligned_load((^u64le)(raw_data(raw32)[24:])))
	neg := (w[3] >> 63) != 0
	if neg {
		negate_u256(&w)
	}
	return format_decimal_u256(w, neg, scale, buf)
}

@(private = "file", require_results)
format_decimal_u256 :: proc "contextless" (w_in: [4]u64, neg: bool, scale: i32, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	BASE :: u128(1_000_000_000)
	w := w_in
	if w[2] == 0 && w[3] == 0 {
		return format_decimal_u128((u128(w[1]) << 64) | u128(w[0]), neg, scale, buf)
	}
	digits: [81]u8 = --- // 9 chunks * 9 digits = 81 >= 78 decimal digits of 2^256
	k := len(digits)
	for w[0] != 0 || w[1] != 0 || w[2] != 0 || w[3] != 0 {
		rem := u64(0)
		for j := 3; j >= 0; j -= 1 {
			cur := (u128(rem) << 64) | u128(w[j])
			w[j] = u64(cur / BASE)
			rem = u64(cur % BASE)
		}
		if w[0] == 0 && w[1] == 0 && w[2] == 0 && w[3] == 0 {
			top: [24]u8 = ---
			tn := put_u64(&top[0], rem)
			k -= tn
			copy(digits[k:], top[:tn])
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

// Formats a big-endian two's-complement decimal (1..=32 bytes, e.g. Parquet DECIMAL) with `scale` into `buf`.
@(require_results)
format_decimal_be_bytes :: proc "contextless" (raw: []u8, scale: i32, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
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
	// Sign-extend into 32 big-endian bytes, then load 4 little-endian u64 limbs.
	padded: [32]u8 = ---
	fill := u8(0xFF) if neg else u8(0x00)
	pad_n := 32 - len(raw)
	for i in 0 ..< pad_n {
		padded[i] = fill
	}
	copy(padded[pad_n:], raw)
	w: [4]u64
	for limb in 0 ..< 4 {
		w[limb] = u64(intrinsics.unaligned_load((^u64be)(&padded[(3 - limb) * 8])))
	}
	if neg {
		negate_u256(&w)
	}
	return format_decimal_u256(w, neg, scale, buf)
}

// Formats a 16-byte big-endian RFC 4122 UUID as 36 lowercase hyphenated ASCII bytes.
@(require_results)
format_uuid :: proc "contextless" (raw16: []u8, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if len(raw16) < 16 || len(buf) < 36 {
		return 0, false
	}
	hex := "0123456789abcdef"
	p := 0
	for b, i in raw16[:16] {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			buf[p] = '-'
			p += 1
		}
		buf[p] = hex[b >> 4]
		buf[p + 1] = hex[b & 0x0F]
		p += 2
	}
	return p, true
}
