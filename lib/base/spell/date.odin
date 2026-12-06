package spell

import "base:intrinsics"
import "stury:lib/base/kernel"

// RFC 3339 date and time parsing, validation, and UTC formatting.

@(private = "file")
SECOND_NS :: i64(1_000_000_000)
@(private = "file")
MIN_UTC_SEC :: i64(-9_223_372_037) // floor(min(i64) / 1e9), 1677-09-21T00:12:43Z
@(private = "file")
MIN_UTC_FRAC :: i64(145_224_192) // min(i64) - MIN_UTC_SEC * 1e9
@(private = "file")
MAX_UTC_SEC :: i64(9_223_372_036) // floor(max(i64) / 1e9), 2262-04-11T23:47:16Z
@(private = "file")
MAX_UTC_FRAC :: i64(854_775_807) // max(i64) - MAX_UTC_SEC * 1e9
MIN_YEAR0_SEC :: i64(-62_167_219_200) // 0000-01-01T00:00:00Z
MAX_YEAR9999_SEC :: i64(253_402_300_799) // 9999-12-31T23:59:59Z
@(private = "file")
RFC3339_UTC_MAX :: 30 // `YYYY-MM-DDTHH:MM:SS.nnnnnnnnnZ`

@(private = "file", rodata)
MONTH_DAYS := [12]u8{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}

// Parsed components of an RFC 3339 date-time (with optional TOML 1.1 omitted seconds).
@(private = "file")
Date_Time :: struct {
	year, month, day:     int,
	hour, minute, second: int,
	offset:               int, // minutes east of UTC, in [-1439, 1439]
	frac:                 i64, // nanoseconds in [0, 999_999_999]
}

// Whether `s` is an RFC 3339 `date-time`: a `full-date`, `T` or `t`, and a `full-time`. A leap second is the last second
// of a minute that is 23:59 in UTC.
@(require_results)
is_date_time :: proc "contextless" (s: string) -> bool {
	_, ok := parse_date_time(s, false, false, false)
	return ok
}

// Parses an RFC 3339 `full-date` (`YYYY-MM-DD`), validating calendar month lengths and leap years.
@(require_results)
parse_date_only :: proc "contextless" (s: string) -> (year, month, day: int, ok: bool) {
	if len(s) != 10 {
		return 0, 0, 0, false
	}
	return parse_full_date(s)
}

// Whether `s` is an RFC 3339 `full-date`.
@(require_results)
is_full_date :: proc "contextless" (s: string) -> bool {
	if len(s) != 10 {
		return false
	}
	_, _, _, ok := parse_full_date(s)
	return ok
}

// Whether `s` is an RFC 3339 `full-time`: `HH:MM:SS`, an optional fraction of one or more digits, and a `Z`/`z` or
// `±HH:MM` offset. A leap second is the last second of a minute that is 23:59 in UTC.
@(require_results)
is_full_time :: proc "contextless" (s: string) -> bool {
	_, _, _, _, _, ok := parse_full_time(s, false, false)
	return ok
}

// The UTC seconds since the Unix epoch and nanoseconds (`0..=999_999_999`) of the RFC 3339 date-time `text`, covering
// all years `0000..=9999`. A space is also accepted for `T`, `:SS` is optional when `optional_seconds` is true (with no
// fraction allowed when seconds are omitted), fractional seconds beyond 9 digits are truncated, and a leap second maps
// to the next second.
@(require_results)
date_time_utc :: proc "contextless" (text: string, optional_seconds := false) -> (sec: i64, nsec: u32, ok: bool) {
	dt, valid := parse_date_time(text, true, optional_seconds, true)
	if !valid {
		return 0, 0, false
	}
	days := days_from_civil(dt.year, dt.month, dt.day)
	return days * 86400 + i64(dt.hour * 3600 + dt.minute * 60 + dt.second - dt.offset * 60), u32(dt.frac), true
}

// Same parsing rules as `date_time_utc`, returning UTC nanoseconds since the Unix epoch.
// `spelled` is false for invalid syntax or calendar dates, and `in_range` is false outside `[min(i64), max(i64)]`.
@(require_results)
date_time_nsec :: proc "contextless" (text: string, optional_seconds := false) -> (nsec: i64, spelled, in_range: bool) {
	utc_sec, frac_u32, ok := date_time_utc(text, optional_seconds)
	if !ok {
		return 0, false, false
	}
	frac := i64(frac_u32)
	if utc_sec < MIN_UTC_SEC || utc_sec > MAX_UTC_SEC {
		return 0, true, false
	}
	if utc_sec == MIN_UTC_SEC {
		if frac < MIN_UTC_FRAC {
			return 0, true, false
		}
		return min(i64) + (frac - MIN_UTC_FRAC), true, true
	}
	if utc_sec == MAX_UTC_SEC && frac > MAX_UTC_FRAC {
		return 0, true, false
	}
	return utc_sec * SECOND_NS + frac, true, true
}

// Formats UTC seconds since the Unix epoch (`sec`) and sub-second nanoseconds (`frac` in `0..=999_999_999`) as an
// RFC 3339 UTC timestamp (`YYYY-MM-DDTHH:MM:SS[.frac]Z`) into `dst`, omitting `.frac` when `frac == 0` and trimming
// trailing fractional zeros otherwise. Returns `(0, false)` if `len(dst) < 30`, `frac >= 1_000_000_000`, or the UTC
// year falls outside `0000..=9999`.
@(require_results)
put_rfc3339_utc_sec :: proc "contextless" (dst: []u8, sec: i64, frac: u32 = 0) -> (n: int, ok: bool) #no_bounds_check {
	if len(dst) < RFC3339_UTC_MAX || sec < MIN_YEAR0_SEC || sec > MAX_YEAR9999_SEC || frac >= u32(SECOND_NS) {
		return 0, false
	}
	shifted := u64(sec - MIN_YEAR0_SEC)
	days0 := u32(shifted / 86400)
	sod := u32(shifted % 86400)
	year, month, day := civil_from_days0(days0)
	hour := sod / 3600
	rem := sod % 3600
	minute := rem / 60
	second := rem % 60
	put_2d(dst, 0, int(year / 100))
	put_2d(dst, 2, int(year % 100))
	dst[4] = '-'
	put_2d(dst, 5, int(month))
	dst[7] = '-'
	put_2d(dst, 8, int(day))
	dst[10] = 'T'
	put_2d(dst, 11, int(hour))
	dst[13] = ':'
	put_2d(dst, 14, int(minute))
	dst[16] = ':'
	put_2d(dst, 17, int(second))
	o := 19
	if frac != 0 {
		dst[19] = '.'
		f := frac
		digits := 9
		for f % 10 == 0 {
			f /= 10
			digits -= 1
		}
		for k := digits - 1; k >= 0; k -= 1 {
			dst[20 + k] = '0' + u8(f % 10)
			f /= 10
		}
		o = 20 + digits
	}
	dst[o] = 'Z'
	return o + 1, true
}

// Formats UTC nanoseconds since the Unix epoch (`nsec`, matching `time.Time._nsec`) as an RFC 3339 UTC timestamp into
// `dst`, omitting fractional seconds when zero and trimming trailing fractional zeros otherwise. Returns `(0, false)`
// if `len(dst) < 30`.
@(require_results)
put_rfc3339_utc :: proc "contextless" (dst: []u8, nsec: i64) -> (n: int, ok: bool) {
	sec := nsec / SECOND_NS
	rem := nsec % SECOND_NS
	if rem < 0 {
		sec -= 1
		rem += SECOND_NS
	}
	return put_rfc3339_utc_sec(dst, sec, u32(rem))
}

// Converts an epoch-seconds `Number` into UTC seconds and nanoseconds (`0..=999_999_999`).
// Floating-point values are accepted only in `[lo, hi)` (defaulting to the RFC 3339 `0000..=9999` window).
@(require_results)
epoch_to_sec_nsec :: proc "contextless" (n: Number, lo := f64(MIN_YEAR0_SEC - 1), hi := f64(MAX_YEAR9999_SEC + 1)) -> (sec: i64, nsec: u32, ok: bool) {
	#partial switch n.kind {
	case .Int:
		return i64(n.bits), 0, true
	case .Uint:
		if n.bits <= u64(max(i64)) {
			return i64(n.bits), 0, true
		}
		return 0, 0, false
	case .Float:
		f := transmute(f64)n.bits
		if !(f >= lo && f < hi) {
			return 0, 0, false
		}
		s := i64(f)
		if f < f64(s) {
			s -= 1
		}
		x := (f - f64(s)) * 1e9
		ns := i64(x)
		if x - f64(ns) >= 0.5 {
			ns += 1
		}
		if ns >= SECOND_NS {
			s += 1
			ns -= SECOND_NS
		} else if ns < 0 {
			s -= 1
			ns += SECOND_NS
		}
		return s, u32(ns), true
	}
	return 0, 0, false
}

// Converts an epoch-seconds `Number` into signed UTC nanoseconds since the Unix epoch.
// Returns `false` for non-finite values or values outside `[min(i64), max(i64)]`.
@(require_results)
epoch_to_nsec :: proc "contextless" (n: Number) -> (nsec: i64, ok: bool) {
	#partial switch n.kind {
	case .Int:
		v, past := intrinsics.overflow_mul(i64(n.bits), SECOND_NS)
		return v, !past
	case .Uint:
		if n.bits > u64(max(i64)) {
			return 0, false
		}
		v, past := intrinsics.overflow_mul(i64(n.bits), SECOND_NS)
		return v, !past
	case .Float:
		// Written so NaN fails it, and judged on the product, which may round up to 2^63, the float of `max(i64)`.
		v := transmute(f64)n.bits * 1e9
		if !(abs(v) < f64(max(i64))) {
			return 0, false
		}
		return i64(v), true
	}
	return 0, false
}

// Parses an RFC 3339 `full-date` from `s[:10]`. Caller proves `len(s) >= 10`.
@(private = "file", require_results)
parse_full_date :: #force_inline proc "contextless" (s: string) -> (y, m, d: int, ok: bool) #no_bounds_check {
	p := raw_data(s)
	w := kernel.load8(p)
	if (w & 0xFF00_00FF_0000_0000) != 0x2D00_002D_0000_0000 {
		return 0, 0, 0, false
	}
	x := (w ~ ZEROS8) & 0x00FF_FF00_FFFF_FFFF
	dd := u64(intrinsics.unaligned_load((^u16le)(p[8:]))) ~ 0x3030
	if (((x + SIXES8) | x) | ((dd + 0x0606) | dd)) & HIGH_NIBBLES8 != 0 {
		return 0, 0, 0, false
	}
	y4 := u32(x)
	y2 := ((y4 * 2561) >> 8) & 0x00FF_00FF
	yv := int((y2 & 0xFF) * 100 + (y2 >> 16))
	mv := int(((x >> 40) & 0xFF) * 10 + ((x >> 48) & 0xFF))
	dv := int((dd & 0xFF) * 10 + (dd >> 8))
	if mv < 1 || mv > 12 || dv < 1 || dv > days_in_month(yv, mv) {
		return 0, 0, 0, false
	}
	return yv, mv, dv, true
}

// Parses an RFC 3339 `full-time`: `HH:MM:SS` (or `HH:MM` when `optional_seconds`), an optional fraction of one or more
// digits (only when seconds are present), and a `Z`/`z` or `±HH:MM` offset. A leap second `60` is accepted only at
// UTC 23:59.
@(private = "file", require_results)
parse_full_time :: #force_inline proc "contextless" (s: string, optional_seconds: bool, $COMPUTE_FRAC: bool) -> (h, mi, sec, offset: int, frac: i64, ok: bool) #no_bounds_check {
	min_len := 6 if optional_seconds else 9
	if len(s) < min_len {
		return 0, 0, 0, 0, 0, false
	}
	p := raw_data(s)
	pos: int
	if !optional_seconds || (len(s) >= 9 && p[5] == ':') {
		w := kernel.load8(p)
		if (w & 0x0000_FF00_00FF_0000) != 0x0000_3A00_003A_0000 {
			return 0, 0, 0, 0, 0, false
		}
		x := (w ~ ZEROS8) & 0xFFFF_00FF_FF00_FFFF
		if ((x + SIXES8) | x) & HIGH_NIBBLES8 != 0 {
			return 0, 0, 0, 0, 0, false
		}
		h = int((x & 0xFF) * 10 + ((x >> 8) & 0xFF))
		mi = int(((x >> 24) & 0xFF) * 10 + ((x >> 32) & 0xFF))
		sec = int(((x >> 48) & 0xFF) * 10 + (x >> 56))
		if h > 23 || mi > 59 || sec > 60 {
			return 0, 0, 0, 0, 0, false
		}
		pos = 8
		if p[8] == '.' {
			pos = 9
			start := pos
			if pos + 8 <= len(s) {
				fx := kernel.load8(p[pos:]) ~ ZEROS8
				if ((fx + SIXES8) | fx) & HIGH_NIBBLES8 == 0 {
					when COMPUTE_FRAC {
						frac = i64(digits8_nibbles(fx))
					}
					pos += 8
				}
			}
			for pos < len(s) && u32(p[pos]) - '0' < 10 {
				when COMPUTE_FRAC {
					if pos - start < 9 {
						frac = frac * 10 + i64(p[pos] - '0')
					}
				}
				pos += 1
			}
			ndigits := pos - start
			if ndigits == 0 {
				return 0, 0, 0, 0, 0, false
			}
			when COMPUTE_FRAC {
				if ndigits < 9 {
					// `ndigits` is in `1..=8`, so `9 - ndigits` is in `1..=8 < len(POW10_U64)`.
					frac *= i64(POW10_U64[9 - ndigits])
				}
			}
		}
	} else {
		if p[2] != ':' || p[5] == ':' {
			return 0, 0, 0, 0, 0, false
		}
		h_ok, mi_ok: bool
		h, h_ok = digits2(p[0], p[1])
		mi, mi_ok = digits2(p[3], p[4])
		if !h_ok || !mi_ok || h > 23 || mi > 59 {
			return 0, 0, 0, 0, 0, false
		}
		pos = 5
	}
	rem := len(s) - pos
	switch {
	case rem == 1 && (p[pos] == 'Z' || p[pos] == 'z'):
	case rem == 6 && (p[pos] == '+' || p[pos] == '-') && p[pos + 3] == ':':
		d0 := u32(p[pos + 1] ~ '0')
		d1 := u32(p[pos + 2] ~ '0')
		d2 := u32(p[pos + 4] ~ '0')
		d3 := u32(p[pos + 5] ~ '0')
		if (((d0 + 6) | d0 | (d1 + 6) | d1 | (d2 + 6) | d2 | (d3 + 6) | d3) & ~u32(15)) != 0 {
			return 0, 0, 0, 0, 0, false
		}
		oh := int(d0 * 10 + d1)
		om := int(d2 * 10 + d3)
		if oh > 23 || om > 59 {
			return 0, 0, 0, 0, 0, false
		}
		offset = oh * 60 + om
		if p[pos] == '-' {
			offset = -offset
		}
	case:
		return 0, 0, 0, 0, 0, false
	}
	if sec == 60 {
		// `h*60 + mi` is in `[0, 1439]` and `offset` in `[-1439, 1439]`, so `utc` is in `[-1439, 2878]`.
		// The only values congruent to `1439 (mod 1440)` in that interval are `1439` and `-1`.
		utc := h * 60 + mi - offset
		if utc != 1439 && utc != -1 {
			return 0, 0, 0, 0, 0, false
		}
	}
	return h, mi, sec, offset, frac, true
}

// Parses an RFC 3339 `date-time`: `full-date`, `T`/`t` (or `' '` when `ALLOW_SPACE`), and `full-time`.
@(private = "file", require_results)
parse_date_time :: #force_inline proc "contextless" (s: string, $ALLOW_SPACE: bool, optional_seconds: bool, $COMPUTE_FRAC: bool) -> (dt: Date_Time, ok: bool) #no_bounds_check {
	min_len := 17 if optional_seconds else 20
	if len(s) < min_len {
		return {}, false
	}
	sep := s[10]
	when ALLOW_SPACE {
		if sep != 'T' && sep != 't' && sep != ' ' {
			return {}, false
		}
	} else {
		if sep != 'T' && sep != 't' {
			return {}, false
		}
	}
	y, mo, d, date_ok := parse_full_date(s)
	if !date_ok {
		return {}, false
	}
	h, mi, sec, offset, frac, time_ok := parse_full_time(s[11:], optional_seconds, COMPUTE_FRAC)
	if !time_ok {
		return {}, false
	}
	return {year = y, month = mo, day = d, hour = h, minute = mi, second = sec, offset = offset, frac = frac}, true
}

// Days in proleptic Gregorian month `m` of `y`. Caller proves `m` is in `1..=12`.
@(require_results)
days_in_month :: #force_inline proc "contextless" (y, m: int) -> int #no_bounds_check {
	if m == 2 {
		return 29 if y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) else 28
	}
	return int(MONTH_DAYS[m - 1])
}

// Validates and optionally normalizes a YAML 1.1 timestamp (`YYYY-MM-DD` or
// `YYYY-M[M]-D[D](T|t|[ \t]+)H[H]:MM:SS(.frac)?([ \t]*(Z|z|[+-]H[H](:MM)?))?`) into canonical RFC 3339
// (`YYYY-MM-DD`, `YYYY-MM-DDTHH:MM:SS[.frac]`, or `YYYY-MM-DDTHH:MM:SS[.frac](Z|±HH:MM)`).
// When `dst` is nil, validates without writing and returns `n = 0`.
@(require_results)
normalize_yaml_timestamp :: proc "contextless" (dst: []u8, s: string) -> (n: int, has_time, has_offset, ok: bool) #no_bounds_check {
	parse_uint :: proc "contextless" (s: string, at: ^int, lo, hi: int) -> (val, cnt: int, ok: bool) #no_bounds_check {
		for at^ < len(s) && cnt < hi && s[at^] >= '0' && s[at^] <= '9' {
			val = val * 10 + int(s[at^] - '0')
			at^ += 1
			cnt += 1
		}
		return val, cnt, cnt >= lo
	}
	at_byte :: proc "contextless" (s: string, at: ^int, b: u8) -> bool #no_bounds_check {
		if at^ < len(s) && s[at^] == b { at^ += 1; return true }
		return false
	}
	at := 0
	year, _, yok := parse_uint(s, &at, 4, 4)
	if !yok || !at_byte(s, &at, '-') { return }
	month, mn, mok := parse_uint(s, &at, 1, 2)
	if !mok || month < 1 || month > 12 || !at_byte(s, &at, '-') { return }
	day, dn, dok := parse_uint(s, &at, 1, 2)
	if !dok || day < 1 || day > days_in_month(year, month) { return }
	if at == len(s) {
		if mn != 2 || dn != 2 { return }
		if dst == nil { return 0, false, false, true }
		if len(dst) < 10 { return }
		copy(dst[:10], s[:10])
		return 10, false, false, true
	}
	if !at_byte(s, &at, 'T') && !at_byte(s, &at, 't') {
		ws := at
		for at < len(s) && (s[at] == ' ' || s[at] == '\t') { at += 1 }
		if at == ws { return }
	}
	hour, _, hok := parse_uint(s, &at, 1, 2)
	if !hok || hour > 23 || !at_byte(s, &at, ':') { return }
	minute, _, miok := parse_uint(s, &at, 2, 2)
	if !miok || minute > 59 || !at_byte(s, &at, ':') { return }
	second, _, sok := parse_uint(s, &at, 2, 2)
	if !sok || second > 60 { return }
	frac_lo, frac_hi := 0, 0
	if at_byte(s, &at, '.') {
		frac_lo = at - 1
		for at < len(s) && s[at] >= '0' && s[at] <= '9' { at += 1 }
		if at == frac_lo + 1 { return }
		frac_hi = at
	}
	found_offset, is_z, neg := false, false, false
	oh, om := 0, 0
	if at == len(s) {
		if second > 59 { return }
	} else {
		for at < len(s) && (s[at] == ' ' || s[at] == '\t') { at += 1 }
		if at >= len(s) { return }
		found_offset = true
		if at_byte(s, &at, 'Z') || at_byte(s, &at, 'z') {
			is_z = true
		} else {
			if at_byte(s, &at, '-') {
				neg = true
			} else if !at_byte(s, &at, '+') {
				return
			}
			ohok: bool
			oh, _, ohok = parse_uint(s, &at, 1, 2)
			if !ohok || oh > 23 { return }
			if at_byte(s, &at, ':') {
				omok: bool
				om, _, omok = parse_uint(s, &at, 2, 2)
				if !omok || om > 59 { return }
			}
		}
		if at != len(s) { return }
		if second == 60 {
			offset := -(oh * 60 + om) if neg else (oh * 60 + om)
			utc := hour * 60 + minute - offset
			if utc != 1439 && utc != -1 { return }
		}
	}
	if dst == nil { return 0, true, found_offset, true }
	frac_n := frac_hi - frac_lo
	zone_n := 0 if !found_offset else (1 if is_z else 6)
	need := 19 + frac_n + zone_n
	if len(dst) < need { return }
	dst[0] = s[0]; dst[1] = s[1]; dst[2] = s[2]; dst[3] = s[3]
	dst[4] = '-'; put_2d(dst, 5, month)
	dst[7] = '-'; put_2d(dst, 8, day)
	dst[10] = 'T'
	put_2d(dst, 11, hour); dst[13] = ':'
	put_2d(dst, 14, minute); dst[16] = ':'
	put_2d(dst, 17, second)
	o := 19
	if frac_n > 0 {
		copy(dst[o:o + frac_n], s[frac_lo:frac_hi])
		o += frac_n
	}
	if found_offset {
		if is_z {
			dst[o] = 'Z'
			o += 1
		} else {
			dst[o] = '-' if neg else '+'
			put_2d(dst, o + 1, oh)
			dst[o + 3] = ':'
			put_2d(dst, o + 4, om)
			o += 6
		}
	}
	return o, true, found_offset, true
}

// Writes two decimal digits (`00..=99`) of `v` at `dst[at:at+2]`. Caller guarantees `at + 2 <= len(dst)` and `0 <= v < 100`.
@(private)
put_2d :: #force_inline proc "contextless" (dst: []u8, at: int, v: int) #no_bounds_check {
	dst[at] = '0' + u8(v / 10)
	dst[at + 1] = '0' + u8(v % 10)
}

// Two ASCII digits as `0..=99`, false if either byte is not a digit.
@(private = "file", require_results)
digits2 :: #force_inline proc "contextless" (a, b: u8) -> (int, bool) {
	da := u32(a) - '0'
	db := u32(b) - '0'
	return int(da * 10 + db), da < 10 && db < 10
}

// Days since 1970-01-01 in the proleptic Gregorian calendar (Howard Hinnant's `days_from_civil`), shifted by +400
// years so `year` in `0..=9999` stays strictly positive for unsigned division.
@(require_results)
days_from_civil :: #force_inline proc "contextless" (year, month, day: int) -> i64 {
	y := u32(year) + (399 if month <= 2 else 400)
	era := y / 400
	yoe := y - era * 400
	mp := u32(month - 3) if month > 2 else u32(month + 9)
	doy := (153 * mp + 2) / 5 + u32(day) - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return i64(era * 146097 + doe) - 865565
}

// Proleptic Gregorian `(year, month, day)` from `days0` days since `0000-01-01` (Howard Hinnant's `civil_from_days`,
// shifted by +400 years so `year` in `0..=9999` stays strictly positive for unsigned division).
@(require_results)
civil_from_days0 :: #force_inline proc "contextless" (days0: u32) -> (year, month, day: u32) {
	z := days0 + 146037
	era := z / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := mp + 3 if mp < 10 else mp - 9
	return y - (399 if m <= 2 else 400), m, d
}

// Days since 1970-01-01 in the proleptic Gregorian calendar for signed `i64` years (`m` in `1..=12`).
@(require_results)
days_from_civil_i64 :: proc "contextless" (y, m, d: i64) -> i64 {
	yy := y - 1 if m <= 2 else y
	era := (yy if yy >= 0 else yy - 399) / 400
	yoe := yy - era * 400
	doy := (153 * (m - 3 if m > 2 else m + 9) + 2) / 5 + d - 1
	return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
}

// Proleptic Gregorian `(year, month 1..=12, day)` from signed `days` since 1970-01-01.
@(require_results)
civil_from_days_i64 :: proc "contextless" (days: i64) -> (y, m, d: i64) {
	z := days + 719468
	era := (z if z >= 0 else z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	m = mp + 3 if mp < 10 else mp - 9
	return yoe + era * 400 + (1 if m <= 2 else 0), m, doy - (153 * mp + 2) / 5 + 1
}
