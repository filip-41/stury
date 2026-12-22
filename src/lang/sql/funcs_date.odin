package sql

import "core:fmt"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Built-in ISO-8601 date/time SQL functions (`DATE`, `DATE_PART`, `DATE_TRUNC`,
// `DATE_DIFF`, `DATE_ADD`, `DATE_SUB`, `STRFTIME`, `EPOCH_SECONDS`, `TO_TIMESTAMP`), zero OS calls.

// Extracts an explicit trailing `±HH:MM` timezone offset from an ISO-8601 string,
// returning `(offset_seconds, raw_suffix, true)` when present (and `0, "", false` for `Z` or local).
@(private = "file")
extract_iso_tz_offset :: proc "contextless" (s: string) -> (off_sec: i64, suffix: string, has_off: bool) {
	n := len(s)
	if n < 16 || (s[n - 6] != '+' && s[n - 6] != '-') || s[n - 3] != ':' {
		return 0, "", false
	}
	suf := s[n - 6:]
	h1, h2, m1, m2 := suf[1], suf[2], suf[4], suf[5]
	if h1 >= '0' && h1 <= '9' && h2 >= '0' && h2 <= '9' && m1 >= '0' && m1 <= '9' && m2 >= '0' && m2 <= '9' {
		hh := i64(h1 - '0') * 10 + i64(h2 - '0')
		mm := i64(m1 - '0') * 10 + i64(m2 - '0')
		if hh <= 23 && mm <= 59 {
			sec := hh * 3600 + mm * 60
			return -sec if suf[0] == '-' else sec, suf, true
		}
	}
	return 0, "", false
}

@(private)
eval_date_func :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	#partial switch e.func_kind {
	case .Date:
		sv, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, sv)
		if is_sql_null(sv) { return query.NULL, true }
		if query.type_of(sv) != .String {
			return ec_fail(ec, .Failed, "DATE requires an ISO-8601 date/timestamp string")
		}
		raw := query.text_of(sv)
		sec, dok := query.parse_iso8601_utc_sec(raw)
		if !dok || sec < spell.MIN_YEAR0_SEC || sec > spell.MAX_YEAR9999_SEC {
			return ec_fail(ec, .Failed, "invalid ISO-8601 date/timestamp string")
		}
		tz_off, _, has_off := extract_iso_tz_offset(raw)
		local_sec := sec + tz_off if has_off else sec
		buf: [32]u8
		n, fok := spell.put_rfc3339_utc_sec(buf[:], local_sec)
		if !fok || n < 10 {
			return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
		}
		out, st := query.text_value(h, string(buf[:10]))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true

	case .Date_Part, .Date_Trunc:
		pv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, pv)
		sv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, sv)
		if is_sql_null(pv) || is_sql_null(sv) { return query.NULL, true }
		if query.type_of(pv) != .String || query.type_of(sv) != .String {
			return ec_fail(ec, .Failed, "DATE_PART/DATE_TRUNC expects (part, iso8601_text)")
		}
		part := query.text_of(pv)
		raw := query.text_of(sv)
		sec, dok := query.parse_iso8601_utc_sec(raw)
		if !dok || sec < spell.MIN_YEAR0_SEC || sec > spell.MAX_YEAR9999_SEC {
			return ec_fail(ec, .Failed, "invalid ISO-8601 date/timestamp string")
		}
		tz_off, tz_suf, has_off := extract_iso_tz_offset(raw)
		eff_sec := sec + tz_off if has_off else sec
		if e.func_kind == .Date_Part {
			part_sec := sec if ascii_eq_fold(part, "epoch") else eff_sec
			val, pok := query.date_part_sec(part_sec, part)
			if !pok {
				return ec_fail(ec, .Failed, "unsupported DATE_PART unit (supported: year, month, day, dow, doy, hour, minute, second, epoch)")
			}
			return query.int_value(val), true
		}
		trunc_sec, tok := query.date_trunc_sec(eff_sec, part)
		if !tok {
			return ec_fail(ec, .Failed, "unsupported DATE_TRUNC unit (supported: year, month, week, day, hour, minute, second)")
		}
		buf: [40]u8
		n, fok := spell.put_rfc3339_utc_sec(buf[:32], trunc_sec)
		if !fok {
			return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
		}
		if has_off && n > 0 && buf[n - 1] == 'Z' {
			copy(buf[n - 1:], tz_suf)
			n = n - 1 + len(tz_suf)
		}
		out, st := query.text_value(h, string(buf[:n]))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true

	case .Date_Diff:
		uv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, uv)
		av, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, av)
		bv, ok3 := eval_expr(ec, e.list[2])
		if !ok3 { return query.ABSENT, false }
		defer query.release(h, bv)
		if is_sql_null(uv) || is_sql_null(av) || is_sql_null(bv) { return query.NULL, true }
		if query.type_of(uv) != .String || query.type_of(av) != .String || query.type_of(bv) != .String {
			return ec_fail(ec, .Failed, "DATE_DIFF expects (unit, start_iso8601, end_iso8601)")
		}
		raw_a := query.text_of(av)
		raw_b := query.text_of(bv)
		sa, oka := query.parse_iso8601_utc_sec(raw_a)
		sb, okb := query.parse_iso8601_utc_sec(raw_b)
		if !oka || !okb {
			return ec_fail(ec, .Failed, "invalid ISO-8601 date/timestamp string")
		}
		unit := query.text_of(uv)
		diff := sb - sa
		switch {
		case ascii_eq_fold(unit, "second"), ascii_eq_fold(unit, "seconds"):
			return query.int_value(diff), true
		case ascii_eq_fold(unit, "minute"), ascii_eq_fold(unit, "minutes"):
			return query.int_value(diff / 60), true
		case ascii_eq_fold(unit, "hour"), ascii_eq_fold(unit, "hours"):
			return query.int_value(diff / 3600), true
		}
		tza, _, has_tza := extract_iso_tz_offset(raw_a)
		tzb, _, has_tzb := extract_iso_tz_offset(raw_b)
		eff_a := sa + tza if has_tza else sa
		eff_b := sb + tzb if has_tzb else sb
		switch {
		case ascii_eq_fold(unit, "day"), ascii_eq_fold(unit, "days"):
			da, _ := spell.split_utc_days(eff_a)
			db, _ := spell.split_utc_days(eff_b)
			return query.int_value(db - da), true
		case ascii_eq_fold(unit, "week"), ascii_eq_fold(unit, "weeks"):
			da, _ := spell.split_utc_days(eff_a)
			db, _ := spell.split_utc_days(eff_b)
			return query.int_value((db - da) / 7), true
		case ascii_eq_fold(unit, "month"), ascii_eq_fold(unit, "months"):
			ya, _ := query.date_part_sec(eff_a, "year")
			ma, _ := query.date_part_sec(eff_a, "month")
			yb, _ := query.date_part_sec(eff_b, "year")
			mb, _ := query.date_part_sec(eff_b, "month")
			return query.int_value((yb - ya) * 12 + (mb - ma)), true
		case ascii_eq_fold(unit, "year"), ascii_eq_fold(unit, "years"):
			ya, _ := query.date_part_sec(eff_a, "year")
			yb, _ := query.date_part_sec(eff_b, "year")
			return query.int_value(yb - ya), true
		}
		return ec_fail(ec, .Failed, "unsupported DATE_DIFF unit (supported: year, month, week, day, hour, minute, second)")

	case .Date_Add, .Date_Sub:
		lv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, lv)
		if is_sql_null(lv) { return query.NULL, true }
		sign: i64 = 1 if e.func_kind == .Date_Add else -1
		if e.list[1].kind == .Interval {
			iv := e.list[1].interval
			if sign < 0 && iv.amount == min(i64) {
				return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
			}
			return eval_temporal_add_interval(ec, lv, iv.amount * sign, iv.unit)
		}
		rv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, rv)
		if is_sql_null(rv) { return query.NULL, true }
		if query.type_of(rv) == .Number && query.is_integer(rv) {
			days, dok := query.as_i64(rv)
			if !dok || (sign < 0 && days == min(i64)) {
				return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
			}
			return eval_temporal_add_interval(ec, lv, days * sign, .Day)
		}
		return ec_fail(ec, .Failed, "DATE_ADD/DATE_SUB expects (date_or_timestamp, INTERVAL ... | integer_days)")

	case .Strftime:
		av, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, av)
		bv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, bv)
		if is_sql_null(av) || is_sql_null(bv) { return query.NULL, true }
		if query.type_of(av) != .String || query.type_of(bv) != .String {
			return ec_fail(ec, .Failed, "STRFTIME expects (iso8601_text, format_string)")
		}
		// Accept both DuckDB/SQLite `(ts, fmt)` and `(fmt, ts)` if first arg starts with '%' and doesn't parse as ISO-8601.
		ts_s, fmt_s := query.text_of(av), query.text_of(bv)
		sec, dok := query.parse_iso8601_utc_sec(ts_s)
		if !dok {
			if s2, ok2_p := query.parse_iso8601_utc_sec(fmt_s); ok2_p {
				ts_s, fmt_s, sec, dok = fmt_s, ts_s, s2, true
			}
		}
		if !dok || sec < spell.MIN_YEAR0_SEC || sec > spell.MAX_YEAR9999_SEC {
			return ec_fail(ec, .Failed, "invalid ISO-8601 date/timestamp string")
		}
		tz_off, tz_suf, has_off := extract_iso_tz_offset(ts_s)
		local_sec := sec + tz_off if has_off else sec
		days, sod := spell.split_utc_days(local_sec)
		yr, mo, dy := spell.civil_from_days_i64(days)
		hr := sod / 3600
		mi := (sod % 3600) / 60
		sc := sod % 60
		dw := ((days + 4) % 7 + 7) % 7
		dj := days - spell.days_from_civil_i64(yr, 1, 1) + 1
		iso_dw := i64(7) if dw == 0 else dw
		sb: strings.Builder
		strings.builder_init(&sb, query.heap_allocator(h))
		defer strings.builder_destroy(&sb)
		for i := 0; i < len(fmt_s); i += 1 {
			if fmt_s[i] != '%' || i + 1 >= len(fmt_s) {
				strings.write_byte(&sb, fmt_s[i])
				continue
			}
			i += 1
			switch fmt_s[i] {
			case '%': strings.write_byte(&sb, '%')
			case 'Y': fmt.sbprintf(&sb, "%04d", yr)
			case 'm': fmt.sbprintf(&sb, "%02d", mo)
			case 'd': fmt.sbprintf(&sb, "%02d", dy)
			case 'H': fmt.sbprintf(&sb, "%02d", hr)
			case 'M': fmt.sbprintf(&sb, "%02d", mi)
			case 'S': fmt.sbprintf(&sb, "%02d", sc)
			case 'F': fmt.sbprintf(&sb, "%04d-%02d-%02d", yr, mo, dy)
			case 'T': fmt.sbprintf(&sb, "%02d:%02d:%02d", hr, mi, sc)
			case 'w': fmt.sbprintf(&sb, "%d", dw)
			case 'u': fmt.sbprintf(&sb, "%d", iso_dw)
			case 'j': fmt.sbprintf(&sb, "%03d", dj)
			case 's': fmt.sbprintf(&sb, "%d", sec)
			case 'z':
				if has_off {
					strings.write_string(&sb, tz_suf[:3])
					strings.write_string(&sb, tz_suf[4:])
				} else {
					strings.write_string(&sb, "+0000")
				}
			case:
				strings.write_byte(&sb, '%')
				strings.write_byte(&sb, fmt_s[i])
			}
		}
		out, st := query.text_value(h, strings.to_string(sb))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true

	case .Epoch_Seconds:
		sv, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, sv)
		if is_sql_null(sv) { return query.NULL, true }
		if query.type_of(sv) != .String {
			return ec_fail(ec, .Failed, "EPOCH_SECONDS requires an ISO-8601 string")
		}
		sec, dok := query.parse_iso8601_utc_sec(query.text_of(sv))
		if !dok {
			return ec_fail(ec, .Failed, "invalid ISO-8601 date/timestamp string")
		}
		return query.int_value(sec), true

	case .To_Timestamp:
		nv, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, nv)
		if is_sql_null(nv) { return query.NULL, true }
		if query.type_of(nv) != .Number {
			return ec_fail(ec, .Failed, "TO_TIMESTAMP requires a numeric Unix epoch (seconds)")
		}
		sec: i64
		cok: bool
		if query.is_integer(nv) {
			sec, cok = query.as_i64(nv)
		} else {
			sec, cok = f64_to_i64_checked(query.as_f64(nv), round = false)
		}
		if !cok {
			return ec_fail(ec, .Failed, "TO_TIMESTAMP epoch out of range")
		}
		buf: [32]u8
		n, fok := spell.put_rfc3339_utc_sec(buf[:], sec)
		if !fok {
			return ec_fail(ec, .Failed, "TO_TIMESTAMP epoch out of supported ISO-8601 range (0000..9999)")
		}
		out, st := query.text_value(h, string(buf[:n]))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true
	}
	return ec_fail(ec, .Failed, "unexpected function call")
}

@(private)
eval_temporal_add_interval :: proc(ec: ^Eval_Ctx, base: query.Value, amount: i64, unit: Interval_Unit) -> (query.Value, bool) {
	h := ec.h
	if query.type_of(base) != .String {
		return ec_fail(ec, .Failed, "DATE_ADD/DATE_SUB and INTERVAL arithmetic require an ISO-8601 date/timestamp string")
	}
	raw := query.text_of(base)
	sec, dok := query.parse_iso8601_utc_sec(raw)
	if !dok || sec < spell.MIN_YEAR0_SEC || sec > spell.MAX_YEAR9999_SEC {
		return ec_fail(ec, .Failed, "invalid ISO-8601 date/timestamp string")
	}
	in_dk := query.value_date_kind(h, base)
	tz_off, tz_suf, has_off := extract_iso_tz_offset(raw)
	has_z := len(raw) > 10 && (raw[len(raw) - 1] == 'Z' || raw[len(raw) - 1] == 'z')
	is_date_only := len(raw) == 10
	local_sec := sec + tz_off if has_off else sec

	new_local: i64
	switch unit {
	case .Year, .Month:
		days, sod := spell.split_utc_days(local_sec)
		yr, mo, dy := spell.civil_from_days_i64(days)
		months_delta: i64
		if unit == .Year {
			if amount > 10000 || amount < -10000 {
				return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
			}
			months_delta = amount * 12
		} else {
			if amount > 120000 || amount < -120000 {
				return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
			}
			months_delta = amount
		}
		total_m := yr * 12 + (mo - 1) + months_delta
		ny := total_m / 12
		nm := total_m % 12
		if nm < 0 {
			nm += 12
			ny -= 1
		}
		nm += 1
		if ny < 0 || ny > 9999 {
			return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
		}
		max_d := i64(spell.days_in_month(int(ny), int(nm)))
		nd := min(dy, max_d)
		new_local = spell.days_from_civil_i64(ny, nm, nd) * 86400 + sod
	case .Week, .Day, .Hour, .Minute, .Second:
		mult: i64
		switch unit {
		case .Week:   mult = 86400 * 7
		case .Day:    mult = 86400
		case .Hour:   mult = 3600
		case .Minute: mult = 60
		case .Second: mult = 1
		case .Year, .Month: mult = 0
		}
		max_amt := (spell.MAX_YEAR9999_SEC - spell.MIN_YEAR0_SEC) / mult + 2
		if amount > max_amt || amount < -max_amt {
			return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
		}
		new_local = local_sec + amount * mult
	}
	if new_local < spell.MIN_YEAR0_SEC || new_local > spell.MAX_YEAR9999_SEC {
		return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
	}
	buf: [40]u8
	n, fok := spell.put_rfc3339_utc_sec(buf[:32], new_local)
	if !fok || n < 19 {
		return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
	}
	out_s: string
	out_dk: tape.Date_Kind = .None
	if is_date_only && (unit == .Year || unit == .Month || unit == .Week || unit == .Day) {
		out_s = string(buf[:10])
		if in_dk == .Local_Date { out_dk = .Local_Date }
	} else if has_off {
		copy(buf[n - 1:], tz_suf)
		out_s = string(buf[:n - 1 + len(tz_suf)])
		if in_dk == .Datetime { out_dk = .Datetime }
	} else if has_z {
		out_s = string(buf[:n])
		if in_dk == .Datetime { out_dk = .Datetime }
	} else {
		// Strip trailing 'Z' for naive local timestamps.
		out_s = string(buf[:n - 1])
		if in_dk == .Local_Datetime || in_dk == .Local_Date { out_dk = .Local_Datetime }
	}
	out: query.Value
	st: query.Status
	if out_dk != .None {
		out, st = query.date_tagged_value(h, out_s, out_dk)
	} else {
		out, st = query.text_value(h, out_s)
	}
	if st != .Ok { return ec_fail_heap(ec) }
	return out, true
}
