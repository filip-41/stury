package query

import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// RFC 3339 date-times: `YYYY-MM-DDThh:mm:ss[.fraction](Z|+hh:mm|-hh:mm)` and seconds since the Unix epoch.

// What a time operation's error says in `Error.sub`, with `op` `.Time`.
Time_Fault :: enum u8 {
	None,
	Number, // the input is no number
	Array, // the input is no array
	Datetime, // the array is no broken-down time
	Format, // the format is no string
	Strings, // the input or the format is no string
	Calendar, // the instant has no broken-down time
	Representation, // the broken-down time names no instant
	Unsupported, // the instant two seconds before the epoch, which timegm cannot tell from its error value
	Mismatch, // text `a` does not read as format `b`
	Failure, // the formatted text is empty or too long
	Rfc3339, // `a` is no RFC 3339 date-time
	Years, // the instant is outside the years 0000 to 9999
	Date_Literal, // `a` is not a valid RFC 3339 / TOML date, time, or date-time
}

fail_time :: proc(h: ^Heap, kind: Error_Kind, fault: Time_Fault, a := ABSENT, b := ABSENT) -> Status {
	status := fail(h, kind, .Time, a, b)
	h.err.sub = u8(fault)
	return status
}

@(private = "file")
RFC3339_DAY :: 86400

// Seconds since the epoch of RFC 3339 date-time `text` with any offset, the fraction kept. The `T` and `Z` may be
// lower case, a space for the `T` is not read, and second 60 is read only as the last second of a UTC day.
@(require_results)
from_rfc3339 :: proc(h: ^Heap, text: Value) -> (res: Value, status: Status) {
	if !is_text(text) {
		return NULL, fail_time(h, .Types, .Strings, text)
	}
	s := text_of(text)
	secs, fraction, ok := read_rfc3339(s)
	if !ok {
		return NULL, fail_time(h, .Parse, .Rfc3339, text)
	}
	if fraction == 0 {
		return int_value(secs), .Ok
	}
	return double_value(f64(secs) + fraction), .Ok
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

// Formats `v` (Unix epoch seconds, an ISO-8601 date/date-time string, or a temporal date/datetime value)
// as an RFC 3339 date-time in UTC, years 0000 to 9999. For numbers, any fraction is written in the digits
// of the number's shortest spelling.
@(require_results)
to_rfc3339 :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if type_of(v) == .String {
		s := text_of(v)
		if secs, ok := parse_iso8601_utc_sec(s); ok {
			return to_rfc3339(h, int_value(secs))
		}
		if value_may_have_facts(v) {
			dk := value_date_kind(h, v)
			if dk == .Datetime || dk == .Local_Datetime || dk == .Local_Date {
				if tk, tok := parse_temporal_key(s, dk); tok {
					if tk.nsec == 0 {
						return to_rfc3339(h, int_value(tk.sec))
					}
					return to_rfc3339(h, double_value(f64(tk.sec) + f64(tk.nsec) * 1e-9))
				}
			}
		}
		return NULL, fail_time(h, .Types, .Number, v)
	}
	if !is_number(v) {
		return NULL, fail_time(h, .Types, .Number, v)
	}
	f := as_f64(v)
	if math.is_nan(f) {
		return NULL, fail_time(h, .Types, .Number, v)
	}
	if f < -62167219200 || f >= 253402300800 {
		return NULL, fail_time(h, .Range, .Years, v)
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
	days := math.floor_div(secs, RFC3339_DAY)
	rest := secs - days * RFC3339_DAY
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
	return text_value(h, strings.to_string(out))
}

// Validates `text` as an RFC 3339 / TOML date-time, local date-time, local date, or local time,
// and returns a string value tagged with its corresponding `tape.DATE_NAMES` `.Tag` fact so formats
// with native datetime literals (such as TOML) serialize it as a native unquoted date/time value.
@(require_results)
date_literal_value :: proc(h: ^Heap, text: Value) -> (res: Value, status: Status) {
	if !is_text(text) {
		return NULL, fail_time(h, .Types, .Strings, text)
	}
	s := text_of(text)
	dk := spell.classify_toml_datetime(s, optional_seconds = true)
	if dk == .None {
		return NULL, fail_time(h, .Parse, .Date_Literal, text)
	}
	return date_tagged_value(h, s, tape.Date_Kind(dk))
}
