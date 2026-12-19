package sql

import "core:fmt"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/query"

// Built-in ISO-8601 date/time SQL functions (`DATE`, `DATE_PART`, `DATE_TRUNC`,
// `DATE_DIFF`, `STRFTIME`, `EPOCH_SECONDS`, `TO_TIMESTAMP`), zero OS calls.

// Extracts an explicit trailing `±HH:MM` or `±HHMM` timezone offset from an ISO-8601 string,
// returning `(offset_seconds, raw_suffix, true)` when present (and `0, "", false` for `Z` or local).
@(private = "file")
extract_iso_tz_offset :: proc "contextless" (s: string) -> (off_sec: i64, suffix: string, has_off: bool) {
	n := len(s)
	if n >= 16 && (s[n - 6] == '+' || s[n - 6] == '-') && s[n - 3] == ':' {
		h1, h2 := s[n - 5], s[n - 4]
		m1, m2 := s[n - 2], s[n - 1]
		if h1 >= '0' && h1 <= '9' && h2 >= '0' && h2 <= '9' && m1 >= '0' && m1 <= '9' && m2 >= '0' && m2 <= '9' {
			hh := i64(h1 - '0') * 10 + i64(h2 - '0')
			mm := i64(m1 - '0') * 10 + i64(m2 - '0')
			if hh <= 23 && mm <= 59 {
				sec := hh * 3600 + mm * 60
				if s[n - 6] == '-' { sec = -sec }
				return sec, s[n - 6:], true
			}
		}
	}
	if n >= 15 && (s[n - 5] == '+' || s[n - 5] == '-') {
		h1, h2 := s[n - 4], s[n - 3]
		m1, m2 := s[n - 2], s[n - 1]
		if h1 >= '0' && h1 <= '9' && h2 >= '0' && h2 <= '9' && m1 >= '0' && m1 <= '9' && m2 >= '0' && m2 <= '9' {
			hh := i64(h1 - '0') * 10 + i64(h2 - '0')
			mm := i64(m1 - '0') * 10 + i64(m2 - '0')
			if hh <= 23 && mm <= 59 {
				sec := hh * 3600 + mm * 60
				if s[n - 5] == '-' { sec = -sec }
				return sec, s[n - 5:], true
			}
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
		if e.func_kind == .Date_Part {
			val, pok := query.date_part_sec(sec, part)
			if !pok {
				return ec_fail(ec, .Failed, "unsupported DATE_PART unit (supported: year, month, day, dow, doy, hour, minute, second, epoch)")
			}
			return query.int_value(val), true
		}
		tz_off, tz_suf, has_off := extract_iso_tz_offset(raw)
		eff_sec := sec + tz_off if has_off else sec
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
		sa, oka := query.parse_iso8601_utc_sec(query.text_of(av))
		sb, okb := query.parse_iso8601_utc_sec(query.text_of(bv))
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
		case ascii_eq_fold(unit, "day"), ascii_eq_fold(unit, "days"):
			return query.int_value(diff / 86400), true
		case ascii_eq_fold(unit, "week"), ascii_eq_fold(unit, "weeks"):
			return query.int_value(diff / (86400 * 7)), true
		case ascii_eq_fold(unit, "month"), ascii_eq_fold(unit, "months"):
			ya, _ := query.date_part_sec(sa, "year")
			ma, _ := query.date_part_sec(sa, "month")
			yb, _ := query.date_part_sec(sb, "year")
			mb, _ := query.date_part_sec(sb, "month")
			return query.int_value((yb - ya) * 12 + (mb - ma)), true
		case ascii_eq_fold(unit, "year"), ascii_eq_fold(unit, "years"):
			ya, _ := query.date_part_sec(sa, "year")
			yb, _ := query.date_part_sec(sb, "year")
			return query.int_value(yb - ya), true
		}
		return ec_fail(ec, .Failed, "unsupported DATE_DIFF unit (supported: year, month, week, day, hour, minute, second)")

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
		yr, _ := query.date_part_sec(local_sec, "year")
		mo, _ := query.date_part_sec(local_sec, "month")
		dy, _ := query.date_part_sec(local_sec, "day")
		hr, _ := query.date_part_sec(local_sec, "hour")
		mi, _ := query.date_part_sec(local_sec, "minute")
		sc, _ := query.date_part_sec(local_sec, "second")
		dw, _ := query.date_part_sec(local_sec, "dow")
		dj, _ := query.date_part_sec(local_sec, "doy")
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
			case 'z': strings.write_string(&sb, tz_suf if has_off else "+0000")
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
