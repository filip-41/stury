package sql

import "stury:lib/base/spell"
import "stury:lib/query"

// Built-in ISO-8601 UTC date/time SQL functions (`DATE_PART`, `DATE_TRUNC`,
// `EPOCH_SECONDS`, `TO_TIMESTAMP`), zero OS calls.

@(private)
eval_date_func :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	#partial switch e.func_kind {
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
		sec, dok := parse_iso8601_utc_sec(query.text_of(sv))
		if !dok || sec < spell.MIN_YEAR0_SEC || sec > spell.MAX_YEAR9999_SEC {
			return ec_fail(ec, .Failed, "invalid ISO-8601 date/timestamp string")
		}
		shifted := u64(sec - spell.MIN_YEAR0_SEC)
		days0 := u32(shifted / 86400)
		sod := u32(shifted % 86400)
		year, month, day := spell.civil_from_days0(days0)
		hour := sod / 3600
		rem := sod % 3600
		minute := rem / 60
		second := rem % 60
		if e.func_kind == .Date_Part {
			switch {
			case ascii_eq_fold(part, "year"):   return query.int_value(i64(year)), true
			case ascii_eq_fold(part, "month"):  return query.int_value(i64(month)), true
			case ascii_eq_fold(part, "day"):    return query.int_value(i64(day)), true
			case ascii_eq_fold(part, "hour"):   return query.int_value(i64(hour)), true
			case ascii_eq_fold(part, "minute"): return query.int_value(i64(minute)), true
			case ascii_eq_fold(part, "second"): return query.int_value(i64(second)), true
			case ascii_eq_fold(part, "epoch"):  return query.int_value(sec), true
			}
			return ec_fail(ec, .Failed, "unsupported DATE_PART unit (supported: year, month, day, hour, minute, second, epoch)")
		}
		trunc_sec: i64
		switch {
		case ascii_eq_fold(part, "year"):
			trunc_sec = spell.days_from_civil(int(year), 1, 1) * 86400
		case ascii_eq_fold(part, "month"):
			trunc_sec = spell.days_from_civil(int(year), int(month), 1) * 86400
		case ascii_eq_fold(part, "day"):
			trunc_sec = sec - i64(sod)
		case ascii_eq_fold(part, "hour"):
			trunc_sec = sec - i64(sod % 3600)
		case ascii_eq_fold(part, "minute"):
			trunc_sec = sec - i64(second)
		case:
			return ec_fail(ec, .Failed, "unsupported DATE_TRUNC unit (supported: year, month, day, hour, minute)")
		}
		buf: [32]u8
		n, fok := spell.put_rfc3339_utc_sec(buf[:], trunc_sec)
		if !fok {
			return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
		}
		out, st := query.text_value(h, string(buf[:n]))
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
		sec, dok := parse_iso8601_utc_sec(query.text_of(sv))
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
			sec, cok = f64_to_i64_checked(query.as_f64(nv))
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

// Parses `YYYY-MM-DD`, RFC 3339 `YYYY-MM-DD[T| ]HH:MM:SS[.frac][Z|±HH:MM]`, or naive UTC
// `YYYY-MM-DD[T| ]HH:MM:SS[.frac]` using `stury:lib/base/spell` calendar validation.
@(private = "file")
parse_iso8601_utc_sec :: proc "contextless" (s: string) -> (sec: i64, ok: bool) {
	if len(s) == 10 {
		y, mo, d, dok := spell.parse_date_only(s)
		if !dok {
			return 0, false
		}
		return spell.days_from_civil(y, mo, d) * 86400, true
	}
	if u_sec, _, uok := spell.date_time_utc(s); uok {
		return u_sec, true
	}
	// Accept timezone-omitted ISO-8601 timestamps (`YYYY-MM-DD[T| ]HH:MM:SS[.frac]`) as UTC by appending `'Z'`.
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
