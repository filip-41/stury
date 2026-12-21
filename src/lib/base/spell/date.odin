package spell

import "base:intrinsics"
import "stury:lib/base/kernel"

// RFC 3339 date/time parsing, validation, UTC formatting, and YAML 1.1 timestamp normalization.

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

@(private = "file")
Date_Time :: struct {
	year, month, day:     int,
	hour, minute, second: int,
	offset:               int, // minutes east of UTC, in [-1439, 1439]
	frac:                 i64, // nanoseconds in [0, 999_999_999]
}

// Valid RFC 3339 `date-time` (`T`/`t` separator; leap second allowed only at UTC 23:59).
@(require_results)
is_date_time :: proc "contextless" (s: string) -> bool {
	_, ok := parse_date_time(s, false, false, false)
	return ok
}

// Valid RFC 3339 `full-date` (`YYYY-MM-DD`).
@(require_results)
is_full_date :: proc "contextless" (s: string) -> bool {
	if len(s) != 10 {
		return false
	}
	_, _, _, ok := parse_full_date(s)
	return ok
}

// Valid RFC 3339 `full-time` (`HH:MM:SS[.frac](Z|z|±HH:MM)`).
@(require_results)
is_full_time :: proc "contextless" (s: string) -> bool {
	_, _, _, _, _, ok := parse_full_time(s, false, false)
	return ok
}

// Kind of a TOML / RFC 3339 date, time, or date-time literal.
Toml_Date_Kind :: enum u8 {
	None,
	Datetime,
	Local_Datetime,
	Local_Date,
	Local_Time,
}

// Scans a TOML / RFC 3339 date-time prefix starting at `at`. On success returns `err_at == -1`;
// on failure `err_at` is the byte offset of the invalid field and `kind` is `.None`.
@(require_results)
scan_toml_datetime_prefix :: proc "contextless" (s: string, at: int, optional_seconds := true) -> (end: int, kind: Toml_Date_Kind, err_at: int) #no_bounds_check {
	n := len(s)
	if at + 2 < n && s[at + 2] == ':' {
		if e, _, _, _, ok := parse_clock_hm_s(s, at, optional_seconds, 0); ok {
			return e, .Local_Time, -1
		}
		return toml_time_err_at(s, at, optional_seconds)
	}
	if at + 10 > n {
		return toml_date_err_at(s, at)
	}
	if _, _, _, dok := parse_full_date(s[at:]); !dok {
		return toml_date_err_at(s, at)
	}
	k := at + 10
	if k >= n {
		return k, .Local_Date, -1
	}
	sep := s[k]
	if !(sep == 'T' || sep == 't' || (sep == ' ' && k + 1 < n && s[k + 1] - '0' < 10)) {
		return k, .Local_Date, -1
	}
	e, mins, sec, _, tok := parse_clock_hm_s(s, k + 1, optional_seconds, 0)
	if !tok {
		return toml_time_err_at(s, k + 1, optional_seconds)
	}
	if e < n && (s[e] == 'Z' || s[e] == 'z' || s[e] == '+' || s[e] == '-') {
		tz_len := 1 if (s[e] == 'Z' || s[e] == 'z') else 6
		if e + tz_len > n {
			return toml_offset_err_at(s, e)
		}
		off, _, ook := parse_tz_offset(s[:e + tz_len], e)
		if !ook {
			return toml_offset_err_at(s, e)
		}
		if sec == 60 && !valid_leap_second(mins, off) {
			return k + 7, .None, k + 7
		}
		return e + tz_len, .Datetime, -1
	}
	return e, .Local_Datetime, -1
}

@(private = "file", cold)
toml_hhmm_err_at :: proc "contextless" (s: string, at: int) -> (end: int, kind: Toml_Date_Kind, err_at: int) #no_bounds_check {
	n := len(s)
	if at + 2 > n { return at, .None, at }
	if h, ok := digits2(s[at], s[at + 1]); !ok || h > 23 { return at, .None, at }
	if at + 2 >= n || s[at + 2] != ':' { return at + 2, .None, at + 2 }
	if at + 5 > n { return at + 3, .None, at + 3 }
	if mi, ok := digits2(s[at + 3], s[at + 4]); !ok || mi > 59 { return at + 3, .None, at + 3 }
	return at + 5, .None, -1
}

@(private = "file", cold)
toml_time_err_at :: proc "contextless" (s: string, at: int, optional_seconds: bool) -> (end: int, kind: Toml_Date_Kind, err_at: int) #no_bounds_check {
	k, _, err := toml_hhmm_err_at(s, at)
	if err >= 0 { return k, .None, err }
	n := len(s)
	if k < n && s[k] == ':' {
		if k + 3 > n { return k + 1, .None, k + 1 }
		if sec, ok := digits2(s[k + 1], s[k + 2]); !ok || sec > 60 { return k + 1, .None, k + 1 }
		return k + 4, .None, k + 4
	}
	if !optional_seconds { return k, .None, k }
	return k, .None, -1
}

@(private = "file", cold)
toml_offset_err_at :: proc "contextless" (s: string, at: int) -> (end: int, kind: Toml_Date_Kind, err_at: int) #no_bounds_check {
	k, _, err := toml_hhmm_err_at(s, at + 1)
	if err >= 0 { return k, .None, err }
	return k, .None, -1
}

@(private = "file", cold)
toml_date_err_at :: proc "contextless" (s: string, at: int) -> (end: int, kind: Toml_Date_Kind, err_at: int) #no_bounds_check {
	n := len(s)
	if at + 4 > n { return at, .None, at }
	yh, ok1 := digits2(s[at], s[at + 1])
	yl, ok2 := digits2(s[at + 2], s[at + 3])
	if !ok1 || !ok2 { return at, .None, at }
	if at + 5 >= n || s[at + 4] != '-' { return at + 5, .None, at + 5 }
	if at + 7 > n { return at + 5, .None, at + 5 }
	mo, mok := digits2(s[at + 5], s[at + 6])
	if !mok || mo < 1 || mo > 12 { return at + 5, .None, at + 5 }
	if at + 7 >= n || s[at + 7] != '-' { return at + 7, .None, at + 7 }
	if at + 10 > n { return at + 8, .None, at + 8 }
	day, dok := digits2(s[at + 8], s[at + 9])
	if !dok || day < 1 || day > days_in_month(yh * 100 + yl, mo) { return at + 8, .None, at + 8 }
	return at + 10, .None, -1
}

// Classifies `s` as one of the four TOML / RFC 3339 date-time forms (offset date-time, local date-time,
// local date, or local time), or `.None` if `s` is not a valid literal. When `optional_seconds` is true
// (TOML 1.1), `:SS` may be omitted on times.
@(require_results)
classify_toml_datetime :: proc "contextless" (s: string, optional_seconds := true) -> Toml_Date_Kind #no_bounds_check {
	end, kind, err_at := scan_toml_datetime_prefix(s, 0, optional_seconds)
	return kind if err_at < 0 && end == len(s) else .None
}

// Parses RFC 3339 date-time (also allowing `' '` for `T`, and omitted `:SS` when `optional_seconds`)
// into UTC epoch seconds and nanoseconds (`0..=999_999_999`). Sub-nanosecond digits truncate;
// a leap second maps to the next second.
@(require_results)
date_time_utc :: proc "contextless" (text: string, optional_seconds := false) -> (sec: i64, nsec: u32, ok: bool) {
	dt, valid := parse_date_time(text, true, optional_seconds, true)
	if !valid {
		return 0, 0, false
	}
	days := days_from_civil(dt.year, dt.month, dt.day)
	return days * 86400 + i64(dt.hour * 3600 + dt.minute * 60 + dt.second - dt.offset * 60), u32(dt.frac), true
}

// Same rules as `date_time_utc`, returning signed epoch nanoseconds (`in_range` false outside `i64`).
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

// Formats UTC `(sec, frac)` as `YYYY-MM-DDTHH:MM:SS[.frac]Z`, trimming trailing fractional zeros.
// Needs `len(dst) >= 30`, `frac < 1e9`, and year in `0000..=9999`.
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
	put_iso_datetime(dst, int(year), int(month), int(day), int(hour), int(rem / 60), int(rem % 60))
	o := 19
	if f, digits := frac_trim(frac, 9); digits > 0 {
		put_frac(dst, 19, f, digits)
		o = 20 + digits
	}
	dst[o] = 'Z'
	return o + 1, true
}

// Formats signed UTC epoch nanoseconds as RFC 3339 UTC into `dst` (`len(dst) >= 30`).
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

// Converts epoch-seconds `Number` to `(sec, nsec)` (`0..=999_999_999`).
// Floats must fall in `[lo, hi)` (defaults to years `0000..=9999`); `.Int`/`.Uint` are not range-checked.
@(require_results)
epoch_to_sec_nsec :: proc "contextless" (n: Number, lo := f64(MIN_YEAR0_SEC), hi := f64(MAX_YEAR9999_SEC + 1)) -> (sec: i64, nsec: u32, ok: bool) {
	switch n.kind {
	case .Int, .Uint:
		if n.kind == .Uint && n.bits > u64(max(i64)) {
			return 0, 0, false
		}
		return i64(n.bits), 0, true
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
		}
		return s, u32(ns), true
	case .Wide:
		return 0, 0, false
	}
	return 0, 0, false
}

// Converts epoch-seconds `Number` to signed UTC epoch nanoseconds (false if non-finite or outside `i64`).
@(require_results)
epoch_to_nsec :: proc "contextless" (n: Number) -> (nsec: i64, ok: bool) {
	switch n.kind {
	case .Int, .Uint:
		if n.kind == .Uint && n.bits > u64(max(i64)) {
			return 0, false
		}
		v, past := intrinsics.overflow_mul(i64(n.bits), SECOND_NS)
		return v, !past
	case .Float:
		// Check on the scaled product so NaN fails and values rounding to `2^63` (`f64(max(i64))`) are rejected.
		v := transmute(f64)n.bits * 1e9
		if !(abs(v) < f64(max(i64))) {
			return 0, false
		}
		return i64(v), true
	case .Wide:
		return 0, false
	}
	return 0, false
}

// Caller ensures `len(s) >= 10`.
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
		oh, oh_ok := digits2(p[pos + 1], p[pos + 2])
		om, om_ok := digits2(p[pos + 4], p[pos + 5])
		if !oh_ok || !om_ok || oh > 23 || om > 59 {
			return 0, 0, 0, 0, 0, false
		}
		offset = oh * 60 + om
		if p[pos] == '-' {
			offset = -offset
		}
	case:
		return 0, 0, 0, 0, 0, false
	}
	if sec == 60 && !valid_leap_second(h * 60 + mi, offset) {
		return 0, 0, 0, 0, 0, false
	}
	return h, mi, sec, offset, frac, true
}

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

// Reports whether `y` is a proleptic Gregorian leap year.
@(require_results)
is_leap_year :: #force_inline proc "contextless" (y: i64) -> bool {
	return y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
}

// Days in proleptic Gregorian month `m` (caller ensures `1 <= m <= 12`) of `y`.
@(require_results)
days_in_month :: #force_inline proc "contextless" (y, m: int) -> int #no_bounds_check {
	if m == 2 {
		return 29 if is_leap_year(i64(y)) else 28
	}
	return int(MONTH_DAYS[m - 1])
}

// Validates the calendar date at the front of an XSD `date`/`dateTime`/`dateTimeStamp` lexical value:
// `-?YYYY-MM-DD` with any year length. Time and timezone suffixes are left to the XSD pattern.
// Rejects impossible days (e.g. `2025-02-29`, `1900-02-29`, `2026-04-31`), accepting negative years.
@(require_results)
is_xsd_calendar_date :: proc "contextless" (s: string) -> bool {
	i := 0
	if len(s) > 0 && s[0] == '-' { i = 1 }
	year_start := i
	year_mod := 0 // Only leap-year divisibility (4, 100, 400) matters, so keep the year modulo 400.
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		year_mod = (year_mod * 10 + int(s[i] - '0')) % 400
		i += 1
	}
	if i - year_start < 4 || i + 6 > len(s) || s[i] != '-' || s[i + 3] != '-' { return false }
	m, mok := digits2(s[i + 1], s[i + 2])
	d, dok := digits2(s[i + 4], s[i + 5])
	return mok && dok && m >= 1 && m <= 12 && d >= 1 && d <= days_in_month(year_mod, m)
}

// Validates a YAML 1.1 timestamp and, when `dst != nil`, writes it in canonical RFC 3339 form.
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
			if !valid_leap_second(hour * 60 + minute, offset) { return }
		}
	}
	if dst == nil { return 0, true, found_offset, true }
	frac_n := frac_hi - frac_lo
	zone_n := 0 if !found_offset else (1 if is_z else 6)
	if len(dst) < 19 + frac_n + zone_n { return }
	put_iso_datetime(dst, year, month, day, hour, minute, second)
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

// Writes `YYYY-MM-DD` into `dst[:10]`. Caller ensures `len(dst) >= 10` and `0 <= year <= 9999`.
@(private)
put_iso_date :: #force_inline proc "contextless" (dst: []u8, year, month, day: int) #no_bounds_check {
	put_2d(dst, 0, year / 100)
	put_2d(dst, 2, year % 100)
	dst[4] = '-'
	put_2d(dst, 5, month)
	dst[7] = '-'
	put_2d(dst, 8, day)
}

// Writes `YYYY-MM-DDTHH:MM:SS` into `dst[:19]`. Caller ensures `len(dst) >= 19` and `0 <= year <= 9999`.
@(private = "file")
put_iso_datetime :: #force_inline proc "contextless" (dst: []u8, year, month, day, hour, minute, second: int) #no_bounds_check {
	put_iso_date(dst, year, month, day)
	dst[10] = 'T'
	put_2d(dst, 11, hour)
	dst[13] = ':'
	put_2d(dst, 14, minute)
	dst[16] = ':'
	put_2d(dst, 17, second)
}

@(private, require_results)
frac_trim :: #force_inline proc "contextless" (frac: u32, max_digits: int) -> (f: u32, digits: int) {
	if max_digits <= 0 || frac == 0 { return 0, 0 }
	f, digits = frac, max_digits
	for f % 10 == 0 {
		f /= 10
		digits -= 1
	}
	return
}

@(private)
put_frac :: #force_inline proc "contextless" (dst: []u8, at: int, f_in: u32, digits: int) #no_bounds_check {
	dst[at] = '.'
	f := f_in
	for k := digits - 1; k >= 0; k -= 1 {
		dst[at + 1 + k] = '0' + u8(f % 10)
		f /= 10
	}
}

@(private, require_results)
parse_clock_hm_s :: proc "contextless" (s: string, at: int, optional_seconds: bool, frac_want: int) -> (end, mins, sec: int, frac: i64, ok: bool) #no_bounds_check {
	n := len(s)
	if at + 5 > n || s[at + 2] != ':' { return }
	h, hok := digits2(s[at], s[at + 1])
	mi, mok := digits2(s[at + 3], s[at + 4])
	if !hok || !mok || h > 23 || mi > 59 { return }
	p := at + 5
	if p < n && s[p] == ':' {
		if p + 3 > n { return }
		sok: bool
		sec, sok = digits2(s[p + 1], s[p + 2])
		if !sok || sec > 60 { return }
		p += 3
		if p < n && s[p] == '.' {
			p += 1
			start := p
			for p < n && s[p] - '0' < 10 {
				if p - start < frac_want {
					frac = frac * 10 + i64(s[p] - '0')
				}
				p += 1
			}
			nd := p - start
			if nd == 0 { return }
			for k := nd; k < frac_want; k += 1 { frac *= 10 }
		}
	} else if !optional_seconds {
		return
	}
	return p, h * 60 + mi, sec, frac, true
}

@(private, require_results)
parse_tz_offset :: #force_inline proc "contextless" (s: string, at: int) -> (offset_min, end: int, ok: bool) #no_bounds_check {
	n := len(s)
	rem := n - at
	if rem == 1 && (s[at] == 'Z' || s[at] == 'z') { return 0, n, true }
	if rem == 6 && (s[at] == '+' || s[at] == '-') && s[at + 3] == ':' {
		oh, ohok := digits2(s[at + 1], s[at + 2])
		om, omok := digits2(s[at + 4], s[at + 5])
		if !ohok || !omok || oh > 23 || om > 59 { return }
		off := oh * 60 + om
		return -off if s[at] == '-' else off, n, true
	}
	return
}

// `mins` (`h*60 + mi`) in `[0, 1439]` and `offset` in `[-1439, 1439]` puts `utc` in `[-1439, 2878]`;
// only `1439` and `-1` are congruent to `1439 (mod 1440)` (UTC 23:59).
@(require_results)
valid_leap_second :: #force_inline proc "contextless" (mins, offset: int) -> bool {
	utc := mins - offset
	return utc == 1439 || utc == -1
}

// Writes `00..=99` at `dst[at:at+2]`. Caller ensures `at + 2 <= len(dst)` and `0 <= v < 100`.
@(private)
put_2d :: #force_inline proc "contextless" (dst: []u8, at: int, v: int) #no_bounds_check {
	dst[at] = '0' + u8(v / 10)
	dst[at + 1] = '0' + u8(v % 10)
}

@(require_results)
digits2 :: #force_inline proc "contextless" (a, b: u8) -> (int, bool) {
	da := u32(a) - '0'
	db := u32(b) - '0'
	return int(da * 10 + db), da < 10 && db < 10
}

// Howard Hinnant's `days_from_civil` shifted by +400 years so `0..=9999` uses unsigned division.
@(private = "file", require_results)
days_from_civil :: #force_inline proc "contextless" (year, month, day: int) -> i64 {
	y := u32(year) + (399 if month <= 2 else 400)
	era := y / 400
	yoe := y - era * 400
	mp := u32(month - 3) if month > 2 else u32(month + 9)
	doy := (153 * mp + 2) / 5 + u32(day) - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return i64(era * 146097 + doe) - 865565
}

// Howard Hinnant's `civil_from_days` from `days0` since `0000-01-01`, shifted by +400 years for `0..=9999`.
@(private, require_results)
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

// Proleptic Gregorian days since 1970-01-01 for signed `i64` years (`m` in `1..=12`).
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
