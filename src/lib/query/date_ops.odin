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
temporal_digits2 :: proc "contextless" (a, b: u8) -> (int, bool) {
	da := u32(a) - '0'
	db := u32(b) - '0'
	return int(da * 10 + db), da < 10 && db < 10
}

@(private = "file")
parse_local_time_key :: proc "contextless" (s: string) -> (sec: i64, nsec: u32, ok: bool) {
	if len(s) < 5 || s[2] != ':' {
		return 0, 0, false
	}
	h, hok := temporal_digits2(s[0], s[1])
	mi, mok := temporal_digits2(s[3], s[4])
	if !hok || !mok || h > 23 || mi > 59 {
		return 0, 0, false
	}
	if len(s) == 5 {
		return i64(h * 3600 + mi * 60), 0, true
	}
	if len(s) < 8 || s[5] != ':' {
		return 0, 0, false
	}
	se, sok := temporal_digits2(s[6], s[7])
	if !sok || se > 59 {
		return 0, 0, false
	}
	if len(s) > 8 {
		if s[8] != '.' || len(s) == 9 {
			return 0, 0, false
		}
		digits := 0
		for i := 9; i < len(s); i += 1 {
			c := s[i]
			if c < '0' || c > '9' {
				return 0, 0, false
			}
			if digits < 9 {
				nsec = nsec * 10 + u32(c - '0')
				digits += 1
			}
		}
		for digits < 9 {
			nsec *= 10
			digits += 1
		}
	}
	return i64(h * 3600 + mi * 60 + se), nsec, true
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
		if !spell.is_full_date(date_s) {
			return {}, false
		}
		time_sec, nsec, tok := parse_local_time_key(s[11:])
		if !tok {
			return {}, false
		}
		buf: [20]u8
		copy(buf[:10], date_s)
		copy(buf[10:], "T00:00:00Z")
		day_sec, _, dok := spell.date_time_utc(string(buf[:]))
		if !dok {
			return {}, false
		}
		return Temporal_Key{kind = .Local_Datetime, sec = day_sec + time_sec, nsec = nsec}, true
	case .Local_Date:
		if !spell.is_full_date(s) {
			return {}, false
		}
		buf: [20]u8
		copy(buf[:10], s)
		copy(buf[10:], "T00:00:00Z")
		sec, _, tok := spell.date_time_utc(string(buf[:]))
		if !tok {
			return {}, false
		}
		return Temporal_Key{kind = .Local_Date, sec = sec, nsec = 0}, true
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

@(require_results)
temporal_equal :: proc "contextless" (a, b: Temporal_Key) -> bool {
	cmp, ok := temporal_compare(a, b)
	return ok && cmp == 0
}

// Stable domain-separated hash of a canonical temporal key; equal instants hash identically.
@(require_results)
temporal_hash :: proc "contextless" (k: Temporal_Key) -> u64 {
	h := spell.mix64(u64(k.kind) ~ 0x9E3779B97F4A7C15)
	h = spell.mix64(h ~ u64(k.sec))
	h = spell.mix64(h ~ u64(k.nsec))
	return h
}

// Parses `YYYY-MM-DD`, RFC 3339 `YYYY-MM-DD[T| ]HH:MM:SS[.frac][Z|±HH:MM]`, or naive UTC
// `YYYY-MM-DD[T| ]HH:MM:SS[.frac]` into Unix epoch seconds.
parse_iso8601_utc_sec :: proc "contextless" (s: string) -> (sec: i64, ok: bool) {
	if len(s) == 10 {
		buf: [20]u8
		copy(buf[:10], s)
		copy(buf[10:], "T00:00:00Z")
		if u_sec, _, uok := spell.date_time_utc(string(buf[:])); uok {
			return u_sec, true
		}
		return 0, false
	}
	if u_sec, _, uok := spell.date_time_utc(s); uok {
		return u_sec, true
	}
	if len(s) >= 19 && len(s) < 39 {
		last := s[len(s) - 1]
		if last >= '0' && last <= '9' {
			buf: [40]u8
			copy(buf[:len(s)], s)
			buf[len(s)] = 'Z'
			if u_sec, _, uok := spell.date_time_utc(string(buf[:len(s) + 1])); uok {
				return u_sec, true
			}
		}
	}
	return 0, false
}

@(private = "file")
extract_utc_sec :: proc(h: ^Heap, v: Value, op_name: string) -> (sec: i64, ok: bool, status: Status) {
	t := type_of(v)
	if t == .String {
		s, dok := parse_iso8601_utc_sec(text_of(v))
		if !dok || s < spell.MIN_YEAR0_SEC || s > spell.MAX_YEAR9999_SEC {
			return 0, false, raise_text(h, op_name, ": invalid ISO-8601/RFC 3339 timestamp")
		}
		return s, true, .Ok
	}
	if t == .Number {
		if iv, exact := as_exact_i64(v); exact {
			if iv < spell.MIN_YEAR0_SEC || iv > spell.MAX_YEAR9999_SEC {
				return 0, false, raise_text(h, op_name, ": timestamp out of supported range (0000..9999)")
			}
			return iv, true, .Ok
		}
		fv := as_f64(v)
		if math.is_nan(fv) || math.is_inf(fv, 0) {
			return 0, false, raise_text(h, op_name, ": timestamp must be finite")
		}
		fl := math.floor(fv)
		if fl < f64(spell.MIN_YEAR0_SEC) || fl > f64(spell.MAX_YEAR9999_SEC) {
			return 0, false, raise_text(h, op_name, ": timestamp out of supported range (0000..9999)")
		}
		return i64(fl), true, .Ok
	}
	return 0, false, raise_text(h, op_name, ": expected ISO-8601 string or numeric Unix epoch")
}

// Truncates UTC epoch seconds `sec` to `unit` (`year`, `month`, `week`, `day`, `hour`, `minute`, `second`).
// Returns `ok = false` for an unsupported unit.
date_trunc_sec :: proc "contextless" (sec: i64, unit: string) -> (trunc_sec: i64, ok: bool) {
	days := sec / 86400
	sod := sec % 86400
	if sod < 0 {
		sod += 86400
		days -= 1
	}
	year, month, _ := spell.civil_from_days_i64(days)
	second := sod % 60
	switch {
	case spell.ascii_eq_fold(unit, "year"):
		return spell.days_from_civil_i64(year, 1, 1) * 86400, true
	case spell.ascii_eq_fold(unit, "month"):
		return spell.days_from_civil_i64(year, month, 1) * 86400, true
	case spell.ascii_eq_fold(unit, "week"):
		// 1970-01-01 was Thursday (ISO weekday index 3 where Mon=0..Sun=6).
		wday := (days + 3) % 7
		if wday < 0 {
			wday += 7
		}
		return (days - wday) * 86400, true
	case spell.ascii_eq_fold(unit, "day"):
		return days * 86400, true
	case spell.ascii_eq_fold(unit, "hour"):
		return sec - sod % 3600, true
	case spell.ascii_eq_fold(unit, "minute"):
		return sec - second, true
	case spell.ascii_eq_fold(unit, "second"):
		return sec, true
	}
	return 0, false
}

// Extracts an integer calendar part from UTC epoch seconds `sec` (`year`, `month`, `day`, `dow`, `doy`,
// `hour`, `minute`, `second`, `epoch`). Returns `ok = false` for an unsupported unit.
date_part_sec :: proc "contextless" (sec: i64, unit: string) -> (val: i64, ok: bool) {
	days := sec / 86400
	sod := sec % 86400
	if sod < 0 {
		sod += 86400
		days -= 1
	}
	year, month, day := spell.civil_from_days_i64(days)
	hour := sod / 3600
	rem := sod % 3600
	minute := rem / 60
	second := rem % 60
	switch {
	case spell.ascii_eq_fold(unit, "year"):   return year, true
	case spell.ascii_eq_fold(unit, "month"):  return month, true
	case spell.ascii_eq_fold(unit, "day"):    return day, true
	case spell.ascii_eq_fold(unit, "dow"):
		// 1970-01-01 was Thursday (4 where Sun=0..Sat=6).
		dow := (days + 4) % 7
		if dow < 0 { dow += 7 }
		return dow, true
	case spell.ascii_eq_fold(unit, "doy"):
		jan1 := spell.days_from_civil_i64(year, 1, 1)
		return days - jan1 + 1, true
	case spell.ascii_eq_fold(unit, "hour"):   return hour, true
	case spell.ascii_eq_fold(unit, "minute"): return minute, true
	case spell.ascii_eq_fold(unit, "second"): return second, true
	case spell.ascii_eq_fold(unit, "epoch"):  return sec, true
	}
	return 0, false
}

// Truncates a UTC timestamp (RFC 3339/ISO-8601 string or Unix epoch seconds) to `unit`:
// `"year"`, `"month"`, `"week"` (ISO Monday), `"day"`, `"hour"`, `"minute"`, `"second"`.
// Returns a UTC RFC 3339 string.
@(require_results)
date_trunc_utc :: proc(h: ^Heap, v: Value, unit: string) -> (res: Value, status: Status) {
	sec, ok, st := extract_utc_sec(h, v, "date_trunc")
	if !ok {
		return NULL, st
	}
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
	sec, ok, st := extract_utc_sec(h, v, "date_part")
	if !ok {
		return NULL, st
	}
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
	// Trim ASCII whitespace.
	lo, hi := 0, len(raw)
	for lo < hi && (raw[lo] == ' ' || raw[lo] == '\t' || raw[lo] == '\r' || raw[lo] == '\n') { lo += 1 }
	for hi > lo && (raw[hi - 1] == ' ' || raw[hi - 1] == '\t' || raw[hi - 1] == '\r' || raw[hi - 1] == '\n') { hi -= 1 }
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
	total_i := i64(0)
	exact := true
	terms := 0
	for i < len(s) {
		for i < len(s) && s[i] == ' ' { i += 1 }
		if i >= len(s) { break }
		num_lo := i
		has_dot := false
		for i < len(s) && ((s[i] >= '0' && s[i] <= '9') || (s[i] == '.' && !has_dot)) {
			if s[i] == '.' { has_dot = true }
			i += 1
		}
		if i == num_lo || (i == num_lo + 1 && has_dot) {
			return NULL, raise_text(h, "parse_duration: invalid duration '", raw, "'")
		}
		num_str := s[num_lo:i]
		unit_lo := i
		for i < len(s) && !((s[i] >= '0' && s[i] <= '9') || s[i] == '.' || s[i] == ' ') {
			i += 1
		}
		unit := s[unit_lo:i]
		scale_i: i64 = 0
		scale_f: f64 = 0
		is_subsec := false
		switch unit {
		case "w":  scale_i = 7 * 86400; scale_f = 7 * 86400
		case "d":  scale_i = 86400;     scale_f = 86400
		case "h":  scale_i = 3600;      scale_f = 3600
		case "m":  scale_i = 60;        scale_f = 60
		case "s":  scale_i = 1;         scale_f = 1
		case "ms": scale_f = 1e-3;      is_subsec = true
		case "us", "µs": scale_f = 1e-6; is_subsec = true
		case "ns": scale_f = 1e-9;      is_subsec = true
		case:
			return NULL, raise_text(h, "parse_duration: unknown unit '", unit, "' in '", raw, "'")
		}

		fv, fok := strconv.parse_f64(num_str)
		if !fok || math.is_nan(fv) || math.is_inf(fv, 0) {
			return NULL, raise_text(h, "parse_duration: invalid number in '", raw, "'")
		}
		scaled := fv * scale_f
		if math.is_inf(scaled, 0) || math.is_inf(total_f + scaled, 0) {
			return NULL, raise_text(h, "parse_duration: duration overflows finite range in '", raw, "'")
		}
		total_f += scaled
		if exact && !has_dot && !is_subsec {
			if iv, iok := strconv.parse_i64_of_base(num_str, 10); iok && iv >= 0 && iv <= max(i64) / scale_i {
				part := iv * scale_i
				if total_i <= max(i64) - part {
					total_i += part
				} else {
					exact = false
				}
			} else {
				exact = false
			}
		} else {
			exact = false
		}
		terms += 1
	}
	if terms == 0 {
		return NULL, raise_text(h, "parse_duration: invalid duration '", raw, "'")
	}
	if exact {
		return int_value(-total_i if neg else total_i), .Ok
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
	if fv == 0 {
		return text_value(h, "0s")
	}
	neg := fv < 0
	total_ms := u64(math.round(abs(fv) * 1000.0))
	if total_ms == 0 {
		return text_value(h, "0s")
	}
	n := emit_parts(buf[:], neg, total_ms / 1000, total_ms % 1000)
	return text_value(h, string(buf[:n]))
}
