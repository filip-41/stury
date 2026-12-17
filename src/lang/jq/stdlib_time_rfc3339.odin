package jq

import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// RFC 3339 date-times: `YYYY-MM-DDThh:mm:ss[.fraction](Z|+hh:mm|-hh:mm)` and seconds since the Unix epoch.

// Seconds since the epoch of RFC 3339 date-time `text` with any offset, the fraction kept. The `T` and `Z` may be
// lower case, a space for the `T` is not read, and second 60 is read only as the last second of a UTC day.
rfc3339_seconds :: proc(h: ^query.Heap, text: query.Value) -> (res: query.Value, status: query.Status) {
	if !query.is_text(text) {
		return query.NULL, fail_time(h, .Types, .Strings, text)
	}
	s := query.text_of(text)
	secs, fraction, ok := read_rfc3339(s)
	if !ok {
		return query.NULL, fail_time(h, .Parse, .Rfc3339, text)
	}
	if fraction == 0 {
		return query.int_value(secs), .Ok
	}
	return query.double_value(f64(secs) + fraction), .Ok
}

@(private = "file")
read_rfc3339 :: proc(s: string) -> (secs: i64, fraction: f64, ok: bool) {
	if len(s) < 20 || s[10] == ' ' {
		return
	}
	secs, _, ok = spell.date_time_utc(s)
	if !ok {
		return
	}
	if s[19] == '.' {
		end := len(s) - (1 if s[len(s) - 1] == 'Z' || s[len(s) - 1] == 'z' else 6)
		fraction, _ = strconv.parse_f64(s[19:end])
	}
	return secs, fraction, true
}

// Number `v`, seconds since the epoch, as an RFC 3339 date-time in UTC, years 0000 to 9999: the fraction is written
// only when there is one, in the digits of the number's shortest spelling.
rfc3339_text :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	if !query.is_number(v) {
		return query.NULL, fail_time(h, .Types, .Number, v)
	}
	f := query.as_f64(v)
	if math.is_nan(f) {
		return query.NULL, fail_time(h, .Types, .Number, v)
	}
	if f < -62167219200 || f >= 253402300800 {
		return query.NULL, fail_time(h, .Range, .Years, v)
	}
	spelled: [400]u8
	text := strconv.write_float(spelled[:], abs(f), 'f', -1, 64, {})
	whole, fraction := text, ""
	for b, i in transmute([]u8)text {
		if b == '.' {
			whole, fraction = text[:i], text[i + 1:]
			break
		}
	}
	for len(fraction) > 0 && fraction[len(fraction) - 1] == '0' {
		fraction = fraction[:len(fraction) - 1]
	}
	secs, _ := strconv.parse_i64(whole)
	complement: [400]u8
	if f < 0 {
		// Floor: the fraction is what the negative number lacks to the next whole second.
		secs = -secs
		if fraction != "" {
			secs -= 1
			for c, i in transmute([]u8)fraction {
				complement[i] = '0' + (9 if i < len(fraction) - 1 else 10) - (c - '0')
			}
			fraction = string(complement[:len(fraction)])
		}
	}
	days := math.floor_div(secs, DAY)
	rest := secs - days * DAY
	y, m, d := spell.civil_from_days_i64(days)
	// 19 bytes of date and time, the fraction at most as long as `spelled`, and the `Z`.
	room: [24 + len(spelled)]u8
	out := strings.builder_from_bytes(room[:])
	put :: proc(out: ^strings.Builder, n: i64, width: int) {
		buf: [24]u8
		text := strconv.write_int(buf[:], n, 10)
		for _ in len(text) ..< width {
			strings.write_byte(out, '0')
		}
		strings.write_string(out, text)
	}
	put(&out, y, 4)
	strings.write_byte(&out, '-')
	put(&out, m, 2)
	strings.write_byte(&out, '-')
	put(&out, d, 2)
	strings.write_byte(&out, 'T')
	put(&out, rest / 3600, 2)
	strings.write_byte(&out, ':')
	put(&out, rest % 3600 / 60, 2)
	strings.write_byte(&out, ':')
	put(&out, rest % 60, 2)
	if fraction != "" {
		strings.write_byte(&out, '.')
		strings.write_string(&out, fraction)
	}
	strings.write_byte(&out, 'Z')
	return query.text_value(h, strings.to_string(out))
}

// Validates `text` as an RFC 3339 / TOML date-time, local date-time, local date, or local time,
// and returns a string value tagged with its corresponding `tape.DATE_NAMES` `.Tag` fact so formats
// with native datetime literals (such as TOML) serialize it as a native unquoted date/time value.
@(private)
date_literal_value :: proc(h: ^query.Heap, text: query.Value) -> (res: query.Value, status: query.Status) {
	if !query.is_text(text) {
		return query.NULL, fail_time(h, .Types, .Strings, text)
	}
	s := query.text_of(text)
	dk := spell.classify_toml_datetime(s, optional_seconds = true)
	if dk == .None {
		return query.NULL, fail_time(h, .Parse, .Date_Literal, text)
	}
	sv := query.text_value(h, s) or_return
	ov_v := query.overlay_wrap_value(h, sv) or_return
	return query.fact_write(h, ov_v, .Tag, "", false, query.text_borrowed(tape.DATE_NAMES[tape.Date_Kind(dk)]))
}
