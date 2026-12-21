package query

import "core:math"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared UTC date/time bucketing (`date_trunc`, `date_part`), canonical temporal keys, and duration
// parsing/formatting (`parse_duration`, `format_duration`), zero OS calls and freestanding-WASM clean.

// A canonical temporal value shared by `<`, `==`, ordering, grouping, and join hashing.
// Offset date-times normalize to UTC `(sec, nsec)`; local kinds keep their civil `(sec, nsec)`.
Temporal_Key :: struct {
	kind: tape.Date_Kind,
	sec:  i64,
	nsec: u32,
}

@(private = "file")
parse_local_time_key :: proc "contextless" (s: string) -> (sec: i64, nsec: u32, ok: bool) {
	if len(s) == 5 && s[2] == ':' {
		h, hok := spell.digits2(s[0], s[1])
		mi, mok := spell.digits2(s[3], s[4])
		if !hok || !mok || h > 23 || mi > 59 { return 0, 0, false }
		return i64(h * 3600 + mi * 60), 0, true
	}
	if len(s) < 8 || s[len(s) - 1] == 'Z' || s[len(s) - 1] == 'z' {
		return 0, 0, false
	}
	val, _, tok := spell.parse_time_of_day(s, 9, allow_leap = true)
	if !tok { return 0, 0, false }
	return val / 1_000_000_000, u32(val % 1_000_000_000), true
}

// Parses temporal text `s` into its canonical key for `dk`: RFC 3339 offset date-times normalize to UTC,
// while `.Local_Datetime`, `.Local_Date`, and `.Local_Time` keep civil seconds and nanoseconds.
@(require_results)
parse_temporal_key :: proc "contextless" (s: string, dk: tape.Date_Kind) -> (key: Temporal_Key, ok: bool) {
	switch dk {
	case .None:
		return {}, false
	case .Datetime:
		sec, nsec, tok := spell.date_time_utc(s, optional_seconds = true)
		if !tok {
			return {}, false
		}
		return Temporal_Key{kind = .Datetime, sec = sec, nsec = nsec}, true
	case .Local_Datetime:
		if len(s) < 16 {
			return {}, false
		}
		sep := s[10]
		if sep != 'T' && sep != 't' && sep != ' ' {
			return {}, false
		}
		date_s := s[:10]
		if date_s[0] == '-' {
			return {}, false
		}
		time_sec, nsec, tok := parse_local_time_key(s[11:])
		if !tok {
			return {}, false
		}
		d, dok := spell.parse_date_days(date_s)
		if !dok {
			return {}, false
		}
		return Temporal_Key{kind = .Local_Datetime, sec = d * 86400 + time_sec, nsec = nsec}, true
	case .Local_Date:
		if len(s) != 10 {
			return {}, false
		}
		d, dok := spell.parse_date_days(s)
		if !dok {
			return {}, false
		}
		return Temporal_Key{kind = .Local_Date, sec = d * 86400, nsec = 0}, true
	case .Local_Time:
		sec, nsec, tok := parse_local_time_key(s)
		if !tok {
			return {}, false
		}
		return Temporal_Key{kind = .Local_Time, sec = sec, nsec = nsec}, true
	}
	return {}, false
}

// Orders canonical temporal keys of the same kind. Cross-kind comparison returns `ok = false`.
@(require_results)
temporal_compare :: proc "contextless" (a, b: Temporal_Key) -> (cmp: int, ok: bool) {
	if a.kind == .None || a.kind != b.kind {
		return 0, false
	}
	if a.sec != b.sec {
		return int(a.sec > b.sec) - int(a.sec < b.sec), true
	}
	if a.nsec != b.nsec {
		return int(a.nsec > b.nsec) - int(a.nsec < b.nsec), true
	}
	return 0, true
}

// Stable domain-separated hash of a canonical temporal key; equal instants hash identically.
@(private, require_results)
temporal_hash :: proc "contextless" (k: Temporal_Key) -> u64 {
	h := spell.mix64(u64(k.kind) ~ 0x9E3779B97F4A7C15)
	h = spell.mix64(h ~ u64(k.sec))
	h = spell.mix64(h ~ u64(k.nsec))
	return h
}

// Parses `YYYY-MM-DD`, RFC 3339 `YYYY-MM-DD[T| ]HH:MM[:SS[.frac]][Z|±HH:MM]`, or naive UTC
// `YYYY-MM-DD[T| ]HH:MM[:SS[.frac]]` into Unix epoch seconds and nanoseconds (`0..=999_999_999`).
@(private)
parse_iso8601_utc_sec_nsec :: proc "contextless" (s: string) -> (sec: i64, nsec: u32, ok: bool) {
	if len(s) == 10 {
		if d, dok := spell.parse_date_days(s); dok {
			return d * 86400, 0, true
		}
		return 0, 0, false
	}
	if u_sec, u_nsec, uok := spell.date_time_utc(s, optional_seconds = true); uok {
		return u_sec, u_nsec, true
	}
	if len(s) >= 16 && s[4] == '-' && s[7] == '-' && (s[10] == 'T' || s[10] == 't' || s[10] == ' ') && s[13] == ':' {
		if ts, has_off, tok := spell.parse_timestamp(s, 9); tok && !has_off {
			sec = ts / 1_000_000_000
			rem := ts % 1_000_000_000
			if rem < 0 {
				rem += 1_000_000_000
				sec -= 1
			}
			return sec, u32(rem), true
		}
		if ts, has_off, tok := spell.parse_timestamp(s, 0); tok && !has_off {
			return ts, 0, true
		}
	}
	return 0, 0, false
}

// Parses `YYYY-MM-DD`, RFC 3339 `YYYY-MM-DD[T| ]HH:MM[:SS[.frac]][Z|±HH:MM]`, or naive UTC
// `YYYY-MM-DD[T| ]HH:MM[:SS[.frac]]` into Unix epoch seconds.
parse_iso8601_utc_sec :: proc "contextless" (s: string) -> (sec: i64, ok: bool) {
	sec, _, ok = parse_iso8601_utc_sec_nsec(s)
	return
}

@(private = "file")
extract_utc_sec :: proc(h: ^Heap, v: Value, op_name: string) -> (sec: i64, status: Status) {
	t := type_of(v)
	if t == .String {
		dok: bool
		sec, dok = parse_iso8601_utc_sec(text_of(v))
		if !dok {
			return 0, raise_text(h, op_name, ": invalid ISO-8601/RFC 3339 timestamp")
		}
	} else if t == .Number {
		if iv, exact := as_exact_i64(v); exact {
			sec = iv
		} else {
			fv := as_f64(v)
			if math.is_nan(fv) || math.is_inf(fv, 0) {
				return 0, raise_text(h, op_name, ": timestamp must be finite")
			}
			fl := math.floor(fv)
			if fl < f64(spell.MIN_YEAR0_SEC) || fl > f64(spell.MAX_YEAR9999_SEC) {
				return 0, raise_text(h, op_name, ": timestamp out of supported range (0000..9999)")
			}
			return i64(fl), .Ok
		}
	} else {
		return 0, raise_text(h, op_name, ": expected ISO-8601 string or numeric Unix epoch")
	}
	if sec < spell.MIN_YEAR0_SEC || sec > spell.MAX_YEAR9999_SEC {
		msg := ": invalid ISO-8601/RFC 3339 timestamp" if t == .String else ": timestamp out of supported range (0000..9999)"
		return 0, raise_text(h, op_name, msg)
	}
	return sec, .Ok
}

// Truncates UTC epoch seconds `sec` to `unit` (`year`, `month`, `week`, `day`, `hour`, `minute`, `second`).
// Returns `ok = false` for an unsupported unit.
date_trunc_sec :: proc "contextless" (sec: i64, unit: string) -> (trunc_sec: i64, ok: bool) {
	days, sod := spell.split_utc_days(sec)
	switch {
	case spell.ascii_eq_fold(unit, "year"):
		year, _, _ := spell.civil_from_days_i64(days)
		return spell.days_from_civil_i64(year, 1, 1) * 86400, true
	case spell.ascii_eq_fold(unit, "month"):
		year, month, _ := spell.civil_from_days_i64(days)
		return spell.days_from_civil_i64(year, month, 1) * 86400, true
	case spell.ascii_eq_fold(unit, "week"):
		// 1970-01-01 was Thursday (ISO weekday index 3 where Mon=0..Sun=6).
		wday := ((days + 3) % 7 + 7) % 7
		return (days - wday) * 86400, true
	case spell.ascii_eq_fold(unit, "day"):
		return days * 86400, true
	case spell.ascii_eq_fold(unit, "hour"):
		return sec - sod % 3600, true
	case spell.ascii_eq_fold(unit, "minute"):
		return sec - sod % 60, true
	case spell.ascii_eq_fold(unit, "second"):
		return sec, true
	}
	return 0, false
}

// Extracts an integer calendar part from UTC epoch seconds `sec` (`year`, `month`, `day`, `dow`, `doy`,
// `hour`, `minute`, `second`, `epoch`). Returns `ok = false` for an unsupported unit.
date_part_sec :: proc "contextless" (sec: i64, unit: string) -> (val: i64, ok: bool) {
	days, sod := spell.split_utc_days(sec)
	switch {
	case spell.ascii_eq_fold(unit, "year"):
		year, _, _ := spell.civil_from_days_i64(days)
		return year, true
	case spell.ascii_eq_fold(unit, "month"):
		_, month, _ := spell.civil_from_days_i64(days)
		return month, true
	case spell.ascii_eq_fold(unit, "day"):
		_, _, day := spell.civil_from_days_i64(days)
		return day, true
	case spell.ascii_eq_fold(unit, "dow"):
		// 1970-01-01 was Thursday (4 where Sun=0..Sat=6).
		return ((days + 4) % 7 + 7) % 7, true
	case spell.ascii_eq_fold(unit, "doy"):
		year, _, _ := spell.civil_from_days_i64(days)
		jan1 := spell.days_from_civil_i64(year, 1, 1)
		return days - jan1 + 1, true
	case spell.ascii_eq_fold(unit, "hour"):   return sod / 3600, true
	case spell.ascii_eq_fold(unit, "minute"): return (sod % 3600) / 60, true
	case spell.ascii_eq_fold(unit, "second"): return sod % 60, true
	case spell.ascii_eq_fold(unit, "epoch"):  return sec, true
	}
	return 0, false
}

// Truncates a UTC timestamp (RFC 3339/ISO-8601 string or Unix epoch seconds) to `unit`:
// `"year"`, `"month"`, `"week"` (ISO Monday), `"day"`, `"hour"`, `"minute"`, `"second"`.
// Returns a UTC RFC 3339 string.
@(require_results)
date_trunc_utc :: proc(h: ^Heap, v: Value, unit: string) -> (res: Value, status: Status) {
	sec := extract_utc_sec(h, v, "date_trunc") or_return
	trunc_sec, tok := date_trunc_sec(sec, unit)
	if !tok {
		return NULL, raise_text(h, "date_trunc: unsupported unit '", unit, "' (supported: year, month, week, day, hour, minute, second)")
	}
	buf: [32]u8
	n, fok := spell.put_rfc3339_utc_sec(buf[:], trunc_sec)
	if !fok {
		return NULL, raise_text(h, "date_trunc: timestamp out of supported ISO-8601 range (0000..9999)")
	}
	return text_value(h, string(buf[:n]))
}

// Extracts an integer calendar part from a UTC timestamp (string or epoch seconds):
// `"year"`, `"month"` (1..12), `"day"` (1..31), `"dow"` (0=Sun..6=Sat), `"doy"` (1..366),
// `"hour"`, `"minute"`, `"second"`, `"epoch"`.
@(require_results)
date_part_utc :: proc(h: ^Heap, v: Value, unit: string) -> (res: Value, status: Status) {
	sec := extract_utc_sec(h, v, "date_part") or_return
	val, pok := date_part_sec(sec, unit)
	if !pok {
		return NULL, raise_text(h, "date_part: unsupported unit '", unit, "' (supported: year, month, day, dow, doy, hour, minute, second, epoch)")
	}
	return int_value(val), .Ok
}

// Parses a compact duration string like `"1h30m"`, `"2d4h15s"`, `"-5m"`, `"500ms"`, `"1.5h"`
// into seconds (exact `.Int` when whole, `.Double` when fractional).
@(require_results)
parse_duration :: proc(h: ^Heap, raw: string) -> (res: Value, status: Status) {
	is_ascii_ws :: #force_inline proc "contextless" (b: u8) -> bool {
		return b == ' ' || b == '\t' || b == '\r' || b == '\n'
	}
	lo, hi := 0, len(raw)
	for lo < hi && is_ascii_ws(raw[lo]) { lo += 1 }
	for hi > lo && is_ascii_ws(raw[hi - 1]) { hi -= 1 }
	s := raw[lo:hi]
	if len(s) == 0 {
		return NULL, raise_text(h, "parse_duration: empty duration string")
	}
	neg := false
	i := 0
	if s[i] == '-' || s[i] == '+' {
		neg = s[i] == '-'
		i += 1
	}
	if i >= len(s) {
		return NULL, raise_text(h, "parse_duration: invalid duration '", raw, "'")
	}
	if s[i:] == "0" {
		return int_value(0), .Ok
	}

	total_f := f64(0)
	total_ns := i128(0)
	exact_ns := true
	terms := 0
	for i < len(s) {
		for i < len(s) && is_ascii_ws(s[i]) { i += 1 }
		if i >= len(s) { break }
		num_lo := i
		dot := -1
		for i < len(s) && ((s[i] >= '0' && s[i] <= '9') || (s[i] == '.' && dot < 0)) {
			if s[i] == '.' { dot = i - num_lo }
			i += 1
		}
		num_str := s[num_lo:i]
		if len(num_str) == 0 || num_str[len(num_str) - 1] == '.' {
			return NULL, raise_text(h, "parse_duration: invalid duration '", raw, "'")
		}
		unit_lo := i
		for i < len(s) && !((s[i] >= '0' && s[i] <= '9') || s[i] == '.' || is_ascii_ws(s[i])) {
			i += 1
		}
		unit := s[unit_lo:i]
		unit_ns: i64
		switch unit {
		case "w":        unit_ns = 7 * 86400 * 1_000_000_000
		case "d":        unit_ns = 86400 * 1_000_000_000
		case "h":        unit_ns = 3600 * 1_000_000_000
		case "m":        unit_ns = 60 * 1_000_000_000
		case "s":        unit_ns = 1_000_000_000
		case "ms":       unit_ns = 1_000_000
		case "us", "µs": unit_ns = 1_000
		case "ns":       unit_ns = 1
		case:
			return NULL, raise_text(h, "parse_duration: unknown unit '", unit, "' in '", raw, "'")
		}

		fv, fok := strconv.parse_f64(num_str)
		if !fok || math.is_nan(fv) || math.is_inf(fv, 0) {
			return NULL, raise_text(h, "parse_duration: invalid number in '", raw, "'")
		}
		scaled := fv * (f64(unit_ns) / 1e9)
		if math.is_inf(scaled, 0) || math.is_inf(total_f + scaled, 0) {
			return NULL, raise_text(h, "parse_duration: duration overflows finite range in '", raw, "'")
		}
		total_f += scaled
		if exact_ns {
			whole_str := num_str if dot < 0 else num_str[:dot]
			frac_str := "" if dot < 0 else num_str[dot + 1:]
			for len(frac_str) > 0 && frac_str[len(frac_str) - 1] == '0' {
				frac_str = frac_str[:len(frac_str) - 1]
			}
			part_ns := i128(0)
			u_ns := i128(unit_ns)
			if len(whole_str) > 0 {
				w := i128(0)
				limit_w := max(i128) / u_ns
				for b in transmute([]u8)whole_str {
					d := i128(b - '0')
					if w > (limit_w - d) / 10 {
						exact_ns = false
						break
					}
					w = w * 10 + d
				}
				part_ns = w * u_ns
			}
			if exact_ns && len(frac_str) > 0 {
				step := u_ns
				for b in transmute([]u8)frac_str {
					if step % 10 != 0 {
						exact_ns = false
						break
					}
					step /= 10
					add := i128(b - '0') * step
					if part_ns > max(i128) - add {
						exact_ns = false
						break
					}
					part_ns += add
				}
			}
			if exact_ns {
				if total_ns <= max(i128) - part_ns {
					total_ns += part_ns
				} else {
					exact_ns = false
				}
			}
		}
		terms += 1
	}
	if terms == 0 {
		return NULL, raise_text(h, "parse_duration: invalid duration '", raw, "'")
	}
	if exact_ns {
		if neg { total_ns = -total_ns }
		if total_ns % 1_000_000_000 == 0 {
			secs := total_ns / 1_000_000_000
			if secs >= i128(min(i64)) && secs <= i128(max(i64)) {
				return int_value(i64(secs)), .Ok
			}
		}
		return double_value(f64(total_ns) / 1e9), .Ok
	}
	if neg {
		total_f = -total_f
	}
	if !math.is_nan(total_f) && !math.is_inf(total_f, 0) && math.trunc(total_f) == total_f && total_f >= -9007199254740992 && total_f <= 9007199254740992 {
		return int_value(i64(total_f)), .Ok
	}
	return double_value(total_f), .Ok
}

// Formats a numeric duration in seconds into a compact human string (e.g. `5400` -> `"1h30m"`, `0` -> `"0s"`).
@(require_results)
format_duration :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if !is_number(v) {
		return NULL, raise_text(h, "format_duration: expected numeric seconds")
	}
	emit_parts :: proc(buf: []u8, neg: bool, mag_sec: u64, ms: u64) -> int {
		n := 0
		if neg {
			buf[n] = '-'
			n += 1
		}
		put_part :: proc(b: []u8, pos: ^int, val: u64, unit: string) {
			if val == 0 { return }
			s := strconv.write_uint(b[pos^:], val, 10)
			pos^ += len(s)
			copy(b[pos^:], unit)
			pos^ += len(unit)
		}
		mag := mag_sec
		days := mag / 86400; mag %= 86400
		hours := mag / 3600; mag %= 3600
		mins := mag / 60; secs := mag % 60
		put_part(buf, &n, days, "d")
		put_part(buf, &n, hours, "h")
		put_part(buf, &n, mins, "m")
		put_part(buf, &n, secs, "s")
		put_part(buf, &n, ms, "ms")
		return n
	}

	buf: [64]u8
	if iv, exact := as_exact_i64(v); exact {
		if iv == 0 {
			return text_value(h, "0s")
		}
		neg := iv < 0
		mag: u64 = u64(-(iv + 1)) + 1 if neg else u64(iv)
		n := emit_parts(buf[:], neg, mag, 0)
		return text_value(h, string(buf[:n]))
	}

	fv := as_f64(v)
	if math.is_nan(fv) || math.is_inf(fv, 0) {
		return NULL, raise_text(h, "format_duration: duration must be finite")
	}
	if abs(fv) > 9.0e15 {
		return NULL, raise_text(h, "format_duration: duration out of supported range")
	}
	neg := fv < 0
	total_ms := u64(math.round(abs(fv) * 1000.0))
	if total_ms == 0 {
		return text_value(h, "0s")
	}
	n := emit_parts(buf[:], neg, total_ms / 1000, total_ms % 1000)
	return text_value(h, string(buf[:n]))
}
