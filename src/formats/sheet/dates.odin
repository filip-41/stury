package sheet

import "stury:lib/base/spell"
import "stury:lib/core/tape"

// ISO-8601 date/time shape parsing shared by the XLSX/ODS readers (native `.Dates` tagging) and
// writers (Excel serials / ODF date & time values). All helpers are allocation-free and contextless.

@(private = "file")
iso_digits :: #force_inline proc "contextless" (text: string, lo, hi: int) -> (val: i64, ok: bool) #no_bounds_check {
	ok = true
	for i in lo ..< hi {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		val = val * 10 + i64(c - '0')
	}
	return val, ok
}

// Whether `(y, m, d)` is a real calendar date (month 1..12, day within the month, leap-aware).
// The fictitious Excel leap day 1900-02-29 is accepted so it serializes to serial 60 as before;
// every other impossible date (2026-02-31, 2026-02-29, 2026-04-31, ...) is rejected so callers
// keep the text as a plain string instead of silently normalizing it to a different date.
@(private = "file")
iso_date_valid :: #force_inline proc "contextless" (y, m, d: i64) -> bool #no_bounds_check {
	if y == 1900 && m == 2 && d == 29 {
		return true // fictitious Lotus/Excel leap day (serial 60)
	}
	return m >= 1 && m <= 12 && d >= 1 && d <= i64(spell.days_in_month(int(y), int(m)))
}

// Parses a leading `YYYY-MM-DD` date component; validates real calendar days (see `iso_date_valid`).
@(private)
parse_iso_date_parts :: proc "contextless" (text: string) -> (y, m, d: i64, ok: bool) #no_bounds_check {
	if len(text) < 10 || text[4] != '-' || text[7] != '-' {
		return 0, 0, 0, false
	}
	yv, ok1 := iso_digits(text, 0, 4)
	mv, ok2 := iso_digits(text, 5, 7)
	dv, ok3 := iso_digits(text, 8, 10)
	if !ok1 || !ok2 || !ok3 || !iso_date_valid(yv, mv, dv) {
		return 0, 0, 0, false
	}
	return yv, mv, dv, true
}

// Parses `HH:MM:SS[.frac]` starting at `lo`; returns the fraction digit span (empty when absent).
// Requires two-digit hours and time-of-day ranges (`h < 24`, `m, s < 60`).
@(private)
parse_iso_time_parts :: proc "contextless" (text: string, lo: int) -> (hh, mm, ss: i64, frac_lo, frac_hi: int, ok: bool) #no_bounds_check {
	n := len(text)
	if lo < 0 || n - lo < 8 || text[lo + 2] != ':' || text[lo + 5] != ':' {
		return 0, 0, 0, 0, 0, false
	}
	hv, ok1 := iso_digits(text, lo, lo + 2)
	mv, ok2 := iso_digits(text, lo + 3, lo + 5)
	sv, ok3 := iso_digits(text, lo + 6, lo + 8)
	if !ok1 || !ok2 || !ok3 || hv > 23 || mv > 59 || sv > 59 {
		return 0, 0, 0, 0, 0, false
	}
	frac_lo, frac_hi = lo + 8, lo + 8
	if frac_hi < n && text[frac_hi] == '.' {
		frac_lo = frac_hi + 1
		frac_hi = frac_lo
		for frac_hi < n && text[frac_hi] >= '0' && text[frac_hi] <= '9' {
			frac_hi += 1
		}
		if frac_hi == frac_lo {
			return 0, 0, 0, 0, 0, false
		}
	}
	return hv, mv, sv, frac_lo, frac_hi, true
}

// Parses an ISO-8601 numeric timezone offset: `±HH`, `±HHMM`, or `±HH:MM` (`00..23`, `00..59`).
@(private = "file")
parse_iso_offset_secs :: proc "contextless" (rest: string) -> (offset_secs: i64, ok: bool) #no_bounds_check {
	if len(rest) < 3 || (rest[0] != '+' && rest[0] != '-') {
		return 0, false
	}
	oh, ok1 := iso_digits(rest, 1, 3)
	om := i64(0)
	ok2 := true
	switch len(rest) {
	case 3:
		// `±HH`
	case 5:
		// `±HHMM`
		om, ok2 = iso_digits(rest, 3, 5)
	case 6:
		// `±HH:MM`
		if rest[3] != ':' {
			return 0, false
		}
		om, ok2 = iso_digits(rest, 4, 6)
	case:
		return 0, false
	}
	if !ok1 || !ok2 || oh > 23 || om > 59 {
		return 0, false
	}
	secs := oh * 3600 + om * 60
	if rest[0] == '-' {
		secs = -secs
	}
	return secs, true
}

@(private = "file")
iso_frac_value :: proc "contextless" (text: string, lo, hi: int) -> f64 #no_bounds_check {
	end := min(hi, lo + 18)
	v := f64(0)
	scale := f64(1)
	for i in lo ..< end {
		v = v * 10 + f64(text[i] - '0')
		scale *= 10
	}
	return v / scale if end > lo else 0
}

@(private = "file")
Iso_Zone :: enum u8 {
	None,
	Utc,
	Offset,
}

@(private = "file")
Iso_Datetime :: struct {
	kind:        tape.Date_Kind,
	y, mo, d:    i64,
	hh, mm, ss:  i64,
	frac_lo:     int,
	frac_hi:     int,
	zone:        Iso_Zone,
	offset_secs: i64,
	offset_sign: u8,
}

@(private = "file")
parse_iso_datetime :: proc "contextless" (text: string) -> (dt: Iso_Datetime, ok: bool) #no_bounds_check {
	y, mo, d, dok := parse_iso_date_parts(text)
	if !dok {
		return {}, false
	}
	dt.y, dt.mo, dt.d = y, mo, d
	if len(text) == 10 {
		dt.kind = .Local_Date
		return dt, true
	}
	if len(text) <= 10 || (text[10] != 'T' && text[10] != 't' && text[10] != ' ') {
		return {}, false
	}
	hh, mm, ss, flo, fhi, tok := parse_iso_time_parts(text, 11)
	if !tok {
		return {}, false
	}
	dt.hh, dt.mm, dt.ss = hh, mm, ss
	dt.frac_lo, dt.frac_hi = flo, fhi
	rest := text[fhi:]
	if len(rest) == 0 {
		dt.kind = .Local_Datetime
		return dt, true
	}
	if rest == "Z" || rest == "z" {
		dt.kind = .Datetime
		dt.zone = .Utc
		return dt, true
	}
	if os, ook := parse_iso_offset_secs(rest); ook {
		dt.kind = .Datetime
		dt.zone = .Offset
		dt.offset_secs = os
		dt.offset_sign = rest[0]
		return dt, true
	}
	return {}, false
}

// Classifies an ISO-8601 date or date-time text (the shape XLSX `t="d"` cells and ODS
// `office:date-value` attributes carry) as a native tape date kind, `.None` for any other shape.
@(private)
iso_date_kind_of :: proc "contextless" (text: string) -> tape.Date_Kind #no_bounds_check {
	dt, ok := parse_iso_datetime(text)
	return dt.kind if ok else .None
}

// Reports whether `text` is a plain `HH:MM:SS[.frac]` time of day.
@(private)
is_iso_time_of_day :: proc "contextless" (text: string) -> bool #no_bounds_check {
	_, _, _, _, fhi, ok := parse_iso_time_parts(text, 0)
	return ok && fhi == len(text)
}

// Days from the Excel 1900 epoch (1899-12-31) to a civil date, with the Lotus 1-2-3 leap-day
// offset applied from 1900-03-01 on (serial 60 is the fictitious 1900-02-29).
@(private)
excel_1900_day_serial :: proc "contextless" (y, m, d: i64) -> i64 #no_bounds_check {
	days := spell.days_from_civil_i64(y, m, d) - spell.days_from_civil_i64(1899, 12, 31)
	if y > 1900 || (y == 1900 && (m > 3 || (m == 3 && d >= 1))) {
		days += 1
	}
	return days
}

// Days from the Excel 1904 epoch (1904-01-01 = serial 0) to a civil date.
@(private)
excel_1904_day_serial :: proc "contextless" (y, m, d: i64) -> i64 #no_bounds_check {
	return spell.days_from_civil_i64(y, m, d) - spell.days_from_civil_i64(1904, 1, 1)
}

// Converts an ISO date/time text of the given native kind to an Excel serial (1900 or 1904 epoch).
// `.Datetime` values with a numeric zone offset are normalized to UTC civil day + time before
// applying the epoch offset (and Lotus 1-2-3 leap-day shift in 1900 mode).
@(private)
excel_serial_from_iso :: proc "contextless" (text: string, dk: tape.Date_Kind, date_1904 := false) -> (serial: f64, ok: bool) #no_bounds_check {
	switch dk {
	case .Local_Date:
		dt, pok := parse_iso_datetime(text)
		if !pok || dt.kind != .Local_Date {
			return 0, false
		}
		if date_1904 {
			if dt.y == 1900 && dt.mo == 2 && dt.d == 29 {
				return 0, false
			}
			return f64(excel_1904_day_serial(dt.y, dt.mo, dt.d)), true
		}
		return f64(excel_1900_day_serial(dt.y, dt.mo, dt.d)), true
	case .Local_Time:
		hh, mm, ss, flo, fhi, tok := parse_iso_time_parts(text, 0)
		if !tok || fhi != len(text) {
			return 0, false
		}
		secs := f64(hh * 3600 + mm * 60 + ss) + iso_frac_value(text, flo, fhi)
		return secs / 86400.0, true
	case .Local_Datetime, .Datetime:
		dt, pok := parse_iso_datetime(text)
		if !pok || dt.kind == .Local_Date || (dk == .Local_Datetime && dt.kind == .Datetime) {
			return 0, false
		}
		if date_1904 && dt.y == 1900 && dt.mo == 2 && dt.d == 29 {
			return 0, false
		}
		utc_secs := dt.hh * 3600 + dt.mm * 60 + dt.ss - dt.offset_secs
		day_delta := i64(0)
		if utc_secs < 0 {
			utc_secs += 86400
			day_delta = -1
		} else if utc_secs >= 86400 {
			utc_secs -= 86400
			day_delta = 1
		}
		serial_day: i64
		if date_1904 {
			epoch_days := spell.days_from_civil_i64(1904, 1, 1)
			utc_days := spell.days_from_civil_i64(dt.y, dt.mo, dt.d) + day_delta
			serial_day = utc_days - epoch_days
		} else if dt.y == 1900 && dt.mo == 2 && dt.d == 29 {
			serial_day = 60 + day_delta
		} else if day_delta == 0 {
			serial_day = excel_1900_day_serial(dt.y, dt.mo, dt.d)
		} else {
			uy, um, ud := spell.civil_from_days_i64(spell.days_from_civil_i64(dt.y, dt.mo, dt.d) + day_delta)
			serial_day = excel_1900_day_serial(uy, um, ud)
		}
		secs := f64(utc_secs) + iso_frac_value(text, dt.frac_lo, dt.frac_hi)
		return f64(serial_day) + secs / 86400.0, true
	case .None:
		return 0, false
	}
	return 0, false
}

// Normalizes an ISO-8601 datetime (`Local_Datetime` or `Datetime`) into an ODF `office:date-value`
// (`xsd:dateTime`) string in `buf`: uppercase `'T'` separator, uppercase `'Z'` or `±HH:MM` offset.
@(private)
ods_date_value_from_iso :: proc "contextless" (text: string, dk: tape.Date_Kind, buf: ^[64]u8) -> (string, bool) #no_bounds_check {
	if dk != .Local_Datetime && dk != .Datetime {
		return "", false
	}
	dt, pok := parse_iso_datetime(text)
	if !pok || dt.kind != dk {
		return "", false
	}
	zone_len := 1 if dt.zone == .Utc else (6 if dt.zone == .Offset else 0)
	if dt.frac_hi + zone_len > len(buf^) {
		return "", false
	}
	copy(buf[:dt.frac_hi], text[:dt.frac_hi])
	buf[10] = 'T'
	k := dt.frac_hi
	switch dt.zone {
	case .None:
	case .Utc:
		buf[k] = 'Z'
		k += 1
	case .Offset:
		abs_os := -dt.offset_secs if dt.offset_secs < 0 else dt.offset_secs
		off_h := abs_os / 3600
		off_m := (abs_os % 3600) / 60
		buf[k] = dt.offset_sign
		buf[k + 1] = '0' + u8(off_h / 10)
		buf[k + 2] = '0' + u8(off_h % 10)
		buf[k + 3] = ':'
		buf[k + 4] = '0' + u8(off_m / 10)
		buf[k + 5] = '0' + u8(off_m % 10)
		k += 6
	}
	return string(buf[:k]), true
}

// Formats an `HH:MM:SS[.frac]` time of day as an ODF duration `PT#H#M#S[.frac]` for
// `office:time-value` attributes.
@(private = "file")
ods_time_value_from_iso :: proc "contextless" (text: string, buf: ^[64]u8) -> (string, bool) #no_bounds_check {
	hh, mm, ss, flo, fhi, ok := parse_iso_time_parts(text, 0)
	if !ok || fhi != len(text) {
		return "", false
	}
	for fhi > flo && text[fhi - 1] == '0' {
		fhi -= 1
	}
	k := 0
	buf[k] = 'P'; k += 1
	buf[k] = 'T'; k += 1
	buf[k] = '0' + u8(hh / 10); buf[k + 1] = '0' + u8(hh % 10); k += 2
	buf[k] = 'H'; k += 1
	buf[k] = '0' + u8(mm / 10); buf[k + 1] = '0' + u8(mm % 10); k += 2
	buf[k] = 'M'; k += 1
	buf[k] = '0' + u8(ss / 10); buf[k + 1] = '0' + u8(ss % 10); k += 2
	if fhi > flo {
		if k + 1 + (fhi - flo) + 1 > len(buf^) {
			return "", false
		}
		buf[k] = '.'; k += 1
		copy(buf[k:], text[flo:fhi])
		k += fhi - flo
	}
	buf[k] = 'S'; k += 1
	return string(buf[:k]), true
}

// Converts an ISO-8601 string and `Date_Kind` into ODF `office:value-type` ("date" or "time")
// and its corresponding `office:date-value` / `office:time-value` attribute spelling.
@(private)
ods_date_attr_from_iso :: #force_inline proc "contextless" (
	s: string,
	dk: tape.Date_Kind,
	buf: ^[64]u8,
) -> (vtype: string, val_attr: string, ok: bool) {
	#partial switch dk {
	case .Local_Date:
		if _, _, _, dok := parse_iso_date_parts(s); dok && len(s) == 10 {
			return "date", s, true
		}
	case .Local_Datetime, .Datetime:
		if dv, dok := ods_date_value_from_iso(s, dk, buf); dok {
			return "date", dv, true
		}
	case .Local_Time:
		if tv, tok := ods_time_value_from_iso(s, buf); tok {
			return "time", tv, true
		}
	}
	return "", "", false
}

// Normalizes an ODF ISO-8601 duration `PT[H]H[M]M[S[.frac]]S` to `HH:MM:SS` (time of day, `tod`)
// or, for elapsed durations of 24h or more, to a cumulative `H:MM:SS` text that is not a time of
// day. Trailing fractional zeros are trimmed. Returns `false` for negative, day-bearing, or
// non-duration values so callers fall back to raw.
@(private, require_results)
ods_format_time_value :: proc "contextless" (raw: string, buf: ^[64]u8) -> (text: string, tod: bool, ok: bool) #no_bounds_check {
	n := len(raw)
	if n < 4 || raw[0] != 'P' || raw[1] != 'T' {
		return "", false, false
	}
	p := 2
	h, mi, sec := 0, 0, 0
	seen_h, seen_m, seen_s := false, false, false
	has_any := false
	frac_lo, frac_hi := 0, 0

	for p < n {
		d_start := p
		val := 0
		for p < n && raw[p] >= '0' && raw[p] <= '9' {
			if val > 999 {
				return "", false, false
			}
			val = val * 10 + int(raw[p] - '0')
			p += 1
		}
		if val > 999 || p == d_start || p >= n {
			return "", false, false
		}
		if raw[p] == '.' {
			if seen_s {
				return "", false, false
			}
			p += 1
			frac_lo = p
			for p < n && raw[p] >= '0' && raw[p] <= '9' {
				p += 1
			}
			frac_hi = p
			if frac_hi == frac_lo || p >= n || raw[p] != 'S' || p + 1 != n {
				return "", false, false
			}
			sec = val
			seen_s = true
			has_any = true
			p += 1
			break
		}
		switch raw[p] {
		case 'H':
			if seen_h || seen_m || seen_s { return "", false, false }
			h = val
			seen_h = true
			has_any = true
		case 'M':
			if seen_m || seen_s { return "", false, false }
			mi = val
			seen_m = true
			has_any = true
		case 'S':
			if seen_s { return "", false, false }
			sec = val
			seen_s = true
			has_any = true
		case:
			return "", false, false
		}
		p += 1
	}

	if !has_any || p != n || h < 0 || mi < 0 || mi > 59 || sec < 0 || sec > 59 {
		return "", false, false
	}
	for frac_hi > frac_lo && raw[frac_hi - 1] == '0' {
		frac_hi -= 1
	}
	frac_len := frac_hi - frac_lo
	tod = h <= 23
	// Hours are zero-padded to two digits for a time of day, unpadded for an elapsed duration.
	// `buf` is 64 bytes (well above `spell.put_i64`'s 24-byte write room) and `h <= 999`.
	k := 0
	if tod {
		buf[0] = '0' + u8(h / 10)
		buf[1] = '0' + u8(h % 10)
		k = 2
	} else {
		k = spell.put_i64(raw_data(buf[:]), i64(h))
	}
	if k + 6 + (1 + frac_len if frac_len > 0 else 0) > len(buf^) {
		return "", false, false
	}
	buf[k] = ':'
	buf[k + 1] = '0' + u8(mi / 10)
	buf[k + 2] = '0' + u8(mi % 10)
	buf[k + 3] = ':'
	buf[k + 4] = '0' + u8(sec / 10)
	buf[k + 5] = '0' + u8(sec % 10)
	k += 6
	if frac_len > 0 {
		buf[k] = '.'
		copy(buf[k + 1:], raw[frac_lo:frac_hi])
		k += 1 + frac_len
	}
	return string(buf[:k]), tod, true
}
