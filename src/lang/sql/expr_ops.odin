package sql

import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// SQL expression operators: `IN`, `BETWEEN`, `LIKE`/`ILIKE`, `CASE`, `CAST`/`TRY_CAST`, and `value_to_text`.

// SQL 3-valued `x [NOT] IN (e1, e2, ...)`.
@(private)
eval_in_list :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	if len(e.list) == 0 {
		return query.bool_value(e.negated), true
	}
	lv, ok1 := eval_expr(ec, e.a)
	if !ok1 {
		return query.ABSENT, false
	}
	defer query.release(h, lv)
	if is_sql_null(lv) {
		return query.NULL, true
	}
	saw_null := false
	for item in e.list {
		rv, ok2 := eval_expr(ec, item)
		if !ok2 {
			return query.ABSENT, false
		}
		if is_sql_null(rv) {
			query.release(h, rv)
			saw_null = true
			continue
		}
		eq, est := sql_equal(h, lv, rv, &ec.saw_str_num_cmp)
		query.release(h, rv)
		if est != .Ok {
			return ec_fail_heap(ec)
		}
		if eq {
			return query.bool_value(!e.negated), true
		}
	}
	if saw_null {
		return query.NULL, true
	}
	return query.bool_value(e.negated), true
}

// SQL 3-valued `x [NOT] BETWEEN lo AND hi`.
@(private)
eval_between :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	xv, ok1 := eval_expr(ec, e.a)
	if !ok1 { return query.ABSENT, false }
	defer query.release(h, xv)
	lov, ok2 := eval_expr(ec, e.b)
	if !ok2 { return query.ABSENT, false }
	defer query.release(h, lov)
	hiv, ok3 := eval_expr(ec, e.c)
	if !ok3 { return query.ABSENT, false }
	defer query.release(h, hiv)

	ge_lo := Tri_Bool.Unknown
	if !is_sql_null(xv) && !is_sql_null(lov) {
		c, valid, cst := sql_compare_non_null(h, xv, lov, &ec.saw_str_num_cmp)
		if cst != .Ok { return ec_fail_heap(ec) }
		if valid { ge_lo = .True if c >= 0 else .False }
	}
	le_hi := Tri_Bool.Unknown
	if !is_sql_null(xv) && !is_sql_null(hiv) {
		c, valid, cst := sql_compare_non_null(h, xv, hiv, &ec.saw_str_num_cmp)
		if cst != .Ok { return ec_fail_heap(ec) }
		if valid { le_hi = .True if c <= 0 else .False }
	}
	res: Tri_Bool
	if ge_lo == .False || le_hi == .False {
		res = .False
	} else if ge_lo == .True && le_hi == .True {
		res = .True
	} else {
		res = .Unknown
	}
	if e.negated {
		res = tri_not(res)
	}
	return tri_to_value(res), true
}

@(private)
eval_like :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	sv, ok1 := eval_expr(ec, e.a)
	if !ok1 { return query.ABSENT, false }
	defer query.release(h, sv)
	pv, ok2 := eval_expr(ec, e.b)
	if !ok2 { return query.ABSENT, false }
	defer query.release(h, pv)
	if is_sql_null(sv) || is_sql_null(pv) {
		return query.NULL, true
	}
	if query.type_of(sv) != .String || query.type_of(pv) != .String {
		return ec_fail(ec, .Failed, "LIKE/ILIKE requires string operands")
	}
	matched, mok := match_sql_like(ec, query.text_of(sv), query.text_of(pv), e.case_insensitive, e.escape)
	if !mok {
		return query.ABSENT, false
	}
	return query.bool_value(!matched if e.negated else matched), true
}

// Non-exponential iterative two-pointer SQL LIKE/ILIKE matcher over UTF-8 runes, with periodic step/cancel checks.
@(private = "file")
match_sql_like :: proc(ec: ^Eval_Ctx, text, pat: string, ci: bool, esc: u8) -> (matched: bool, ok: bool) {
	ti, pi := 0, 0
	star_pi, star_ti := -1, -1
	esc_r := rune(esc)
	iters := u32(0)

	for ti < len(text) {
		iters += 1
		if iters & 63 == 0 && ec != nil && !tick_step(ec) {
			return false, false
		}
		if pi < len(pat) {
			pr, psize := utf8.decode_rune_in_string(pat[pi:])
			if esc != 0 && pr == esc_r {
				if pi + psize < len(pat) {
					lit_r, lsize := utf8.decode_rune_in_string(pat[pi + psize:])
					tr, tsize := utf8.decode_rune_in_string(text[ti:])
					if runes_match(tr, lit_r, ci) {
						ti += tsize
						pi += psize + lsize
						continue
					}
				} else {
					// Dangling escape byte at end of pattern matches literally (never acts as a wildcard).
					tr, tsize := utf8.decode_rune_in_string(text[ti:])
					if runes_match(tr, pr, ci) {
						ti += tsize
						pi += psize
						continue
					}
				}
			} else if pr == '%' {
				star_pi = pi
				star_ti = ti
				pi += psize
				continue
			} else if pr == '_' {
				_, tsize := utf8.decode_rune_in_string(text[ti:])
				ti += tsize
				pi += psize
				continue
			} else {
				tr, tsize := utf8.decode_rune_in_string(text[ti:])
				if runes_match(tr, pr, ci) {
					ti += tsize
					pi += psize
					continue
				}
			}
		}
		if star_pi >= 0 {
			_, tsize := utf8.decode_rune_in_string(text[star_ti:])
			star_ti += tsize
			ti = star_ti
			pi = star_pi + 1
			continue
		}
		return false, true
	}

	for pi < len(pat) {
		pr, psize := utf8.decode_rune_in_string(pat[pi:])
		if pr != '%' || esc == '%' {
			return false, true
		}
		pi += psize
	}
	return true, true
}

@(private = "file")
runes_match :: #force_inline proc(a, b: rune, ci: bool) -> bool {
	if a == b {
		return true
	}
	if !ci {
		return false
	}
	return unicode.to_lower(a) == unicode.to_lower(b)
}

@(private)
eval_case :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	if e.a == nil {
		for w in e.whens {
			tb, ok := eval_predicate(ec, w.cond)
			if !ok { return query.ABSENT, false }
			if tb == .True {
				return eval_expr(ec, w.then)
			}
		}
	} else {
		op_v, ok := eval_expr(ec, e.a)
		if !ok { return query.ABSENT, false }
		defer query.release(h, op_v)
		if !is_sql_null(op_v) {
			for w in e.whens {
				cv, cok := eval_expr(ec, w.cond)
				if !cok { return query.ABSENT, false }
				if is_sql_null(cv) {
					query.release(h, cv)
					continue
				}
				eq, est := sql_equal(h, op_v, cv, &ec.saw_str_num_cmp)
				query.release(h, cv)
				if est != .Ok { return ec_fail_heap(ec) }
				if eq {
					return eval_expr(ec, w.then)
				}
			}
		}
	}
	if e.b != nil {
		return eval_expr(ec, e.b)
	}
	return query.NULL, true
}

@(private)
value_to_text :: proc(ec: ^Eval_Ctx, v: query.Value) -> (query.Value, bool) {
	h := ec.h
	switch query.type_of(v) {
	case .Absent, .Null:
		return query.NULL, true
	case .String:
		return query.retain(v), true
	case .True:
		return query.text_borrowed("true"), true
	case .False:
		return query.text_borrowed("false"), true
	case .Number:
		if iv, ok := query.as_exact_i64(v); ok {
			buf: [32]u8
			out, st := query.text_value(h, strconv.write_int(buf[:], iv, 10))
			if st != .Ok { return ec_fail_heap(ec) }
			return out, true
		}
		buf := make([dynamic]u8, 0, 32, query.heap_allocator(h))
		defer delete(buf)
		if query.write_json(h, &buf, v) != .Ok {
			return ec_fail_heap(ec)
		}
		out, st := query.text_value(h, string(buf[:]))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true
	case .Bytes, .Array, .Object:
		buf := make([dynamic]u8, 0, 64, query.heap_allocator(h))
		defer delete(buf)
		if query.write_json(h, &buf, v) != .Ok {
			return ec_fail_heap(ec)
		}
		out, st := query.text_value(h, string(buf[:]))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true
	}
	return query.NULL, true
}

@(private)
f64_to_i64_checked :: proc "contextless" (f: f64, round := true) -> (i64, bool) {
	if math.is_nan(f) || math.is_inf(f, 0) {
		return 0, false
	}
	t := math.round(f) if round else math.trunc(f)
	if t < -9223372036854775808.0 || t >= 9223372036854775808.0 {
		return 0, false
	}
	return i64(t), true
}

@(private)
eval_cast :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	v, ok := eval_expr(ec, e.a)
	if !ok { return query.ABSENT, false }
	defer query.release(h, v)
	if is_sql_null(v) {
		return query.NULL, true
	}
	vt := query.type_of(v)
	switch e.cast_type {
	case .Int:
		switch vt {
		case .Number:
			if iv, exact := query.as_i64(v); exact {
				return query.int_value(iv), true
			}
			// Reject wide `.Big` integers directly without silently rounding through `f64`.
			if v.kind == .Big {
				if e.try_cast { return query.NULL, true }
				return ec_fail(ec, .Failed, "cannot CAST out-of-range integer to INT")
			}
			if v.kind == .Node || v.kind == .Overlay {
				num, nst := query.number_of(h, v)
				if nst != .Ok { return ec_fail_heap(ec) }
				is_big := num.kind == .Big
				query.release(h, num)
				if is_big {
					if e.try_cast { return query.NULL, true }
					return ec_fail(ec, .Failed, "cannot CAST out-of-range integer to INT")
				}
			}
			if iv, cok := f64_to_i64_checked(query.as_f64(v)); cok {
				return query.int_value(iv), true
			}
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST NaN/Inf or out-of-range number to INT")
		case .True:  return query.int_value(1), true
		case .False: return query.int_value(0), true
		case .String:
			s := strings.trim_space(query.text_of(v))
			if iv, iok := strconv.parse_i64_of_base(s, 10); iok {
				return query.int_value(iv), true
			}
			// Only fall back to float parsing when the string has decimal/exponent syntax (so out-of-range
			// integer strings like "-9223372036854775809" do not silently round through f64).
			if strings.contains_any(s, ".eE") {
				if fv, fok := strconv.parse_f64(s); fok {
					if iv, cok := f64_to_i64_checked(fv); cok {
						return query.int_value(iv), true
					}
				}
			}
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "invalid integer string in CAST(... AS INT)")
		case .Absent, .Null, .Bytes, .Array, .Object:
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST value to INT")
		}
	case .Float:
		fv: f64
		switch vt {
		case .Number:
			fv = query.as_f64(v)
		case .True:  fv = 1.0
		case .False: fv = 0.0
		case .String:
			s := strings.trim_space(query.text_of(v))
			fok: bool
			if fv, fok = strconv.parse_f64(s); !fok {
				if e.try_cast { return query.NULL, true }
				return ec_fail(ec, .Failed, "invalid float string in CAST(... AS FLOAT)")
			}
		case .Absent, .Null, .Bytes, .Array, .Object:
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST value to FLOAT")
		}
		if e.cast_has_scale && e.cast_scale >= 0 && e.cast_scale <= 18 && !math.is_nan(fv) && !math.is_inf(fv, 0) {
			if e.cast_scale == 0 {
				fv = math.round(fv)
			} else {
				factor := f64(POW10_I128[e.cast_scale])
				fv = math.round(fv * factor) / factor
			}
			if fv == 0 {
				fv = 0
			}
		}
		return query.double_value(fv), true
	case .Text:
		return value_to_text(ec, v)
	case .Bool:
		switch vt {
		case .True:  return query.TRUE, true
		case .False: return query.FALSE, true
		case .Number:
			if iv, iok := query.as_i64(v); iok {
				return query.bool_value(iv != 0), true
			}
			f := query.as_f64(v)
			if math.is_nan(f) {
				if e.try_cast { return query.NULL, true }
				return ec_fail(ec, .Failed, "cannot CAST NaN to BOOL")
			}
			return query.bool_value(f != 0), true
		case .String:
			s := strings.trim_space(query.text_of(v))
			if ascii_eq_fold(s, "true") || ascii_eq_fold(s, "t") || ascii_eq_fold(s, "yes") || s == "1" {
				return query.TRUE, true
			}
			if ascii_eq_fold(s, "false") || ascii_eq_fold(s, "f") || ascii_eq_fold(s, "no") || s == "0" {
				return query.FALSE, true
			}
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "invalid boolean string in CAST(... AS BOOL)")
		case .Absent, .Null, .Bytes, .Array, .Object:
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST value to BOOL")
		}
	case .Date:
		if vt != .String {
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST value to DATE")
		}
		s := strings.trim_space(query.text_of(v))
		days, consumed, dok := spell.parse_date_days_prefix(s)
		if !dok || (consumed < len(s) && s[consumed] != 'T' && s[consumed] != 't' && s[consumed] != ' ') {
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "invalid date string in CAST(... AS DATE)")
		}
		if consumed < len(s) {
			if _, _, tsok := spell.parse_timestamp(s, 6); !tsok {
				if e.try_cast { return query.NULL, true }
				return ec_fail(ec, .Failed, "invalid date string in CAST(... AS DATE)")
			}
		}
		dbuf: [32]u8
		dn, fok := spell.format_date_days(days, dbuf[:])
		if !fok {
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "out-of-range date in CAST(... AS DATE)")
		}
		dv, dst := query.date_tagged_value(h, string(dbuf[:dn]), .Local_Date)
		if dst != .Ok { return ec_fail_heap(ec) }
		return dv, true
	case .Time:
		if vt != .String {
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST value to TIME")
		}
		s := strings.trim_space(query.text_of(v))
		tv, _, tok := spell.parse_time_of_day(s, 6)
		if !tok {
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "invalid time string in CAST(... AS TIME)")
		}
		tbuf: [32]u8
		tn, fok := spell.format_time_of_day(tv, 6, false, tbuf[:])
		if !fok {
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "invalid time in CAST(... AS TIME)")
		}
		dv, dst := query.date_tagged_value(h, string(tbuf[:tn]), .Local_Time)
		if dst != .Ok { return ec_fail_heap(ec) }
		return dv, true
	case .Timestamp, .Timestamp_Tz:
		if vt != .String {
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST value to TIMESTAMP")
		}
		s := strings.trim_space(query.text_of(v))
		ts, has_off, tok := spell.parse_timestamp(s, 6)
		if !tok {
			// Also accept bare YYYY-MM-DD promoted to midnight timestamp.
			if days, dok := spell.parse_date_days(s); dok {
				MAX_DAY :: max(i64) / 86_400_000_000
				MIN_DAY :: min(i64) / 86_400_000_000
				if days < MIN_DAY || days > MAX_DAY {
					if e.try_cast { return query.NULL, true }
					return ec_fail(ec, .Failed, "out-of-range date in CAST(... AS TIMESTAMP)")
				}
				ts = days * 86_400_000_000
				has_off = e.cast_type == .Timestamp_Tz
				tok = true
			}
		}
		if !tok {
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "invalid timestamp string in CAST(... AS TIMESTAMP)")
		}
		is_utc := e.cast_type == .Timestamp_Tz || has_off
		tsbuf: [64]u8
		tsn, fok := spell.format_timestamp(ts, 6, is_utc, tsbuf[:])
		if !fok {
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "out-of-range timestamp in CAST(... AS TIMESTAMP)")
		}
		dk := tape.Date_Kind.Datetime if is_utc else .Local_Datetime
		dv, dst := query.date_tagged_value(h, string(tsbuf[:tsn]), dk)
		if dst != .Ok { return ec_fail_heap(ec) }
		return dv, true
	}
	return query.NULL, true
}

@(private)
kleene_eval :: #force_inline proc(ec: ^Eval_Ctx, a, b: ^Expr, short_val, pass_val: Tri_Bool) -> (res: Tri_Bool, ok: bool) {
	la := eval_predicate(ec, a) or_return
	if la == short_val { return short_val, true }
	lb := eval_predicate(ec, b) or_return
	if lb == short_val { return short_val, true }
	return (pass_val if (la == pass_val && lb == pass_val) else .Unknown), true
}

@(private)
cmp_matched :: #force_inline proc "contextless" (op: Binary_Op, cmp: int) -> bool {
	#partial switch op {
	case .Lt: return cmp < 0
	case .Le: return cmp <= 0
	case .Gt: return cmp > 0
	case .Ge: return cmp >= 0
	}
	return false
}

@(private)
eval_binary :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	// 3-valued short-circuiting AND / OR:
	// - `FALSE AND x` -> `FALSE` (even if `x` is NULL)
	// - `TRUE OR x`   -> `TRUE`  (even if `x` is NULL)
	if e.binary_op == .And || e.binary_op == .Or {
		sv: Tri_Bool = .False if e.binary_op == .And else .True
		pv: Tri_Bool = .True if e.binary_op == .And else .False
		tb, ok := kleene_eval(ec, e.a, e.b, sv, pv)
		if !ok { return query.ABSENT, false }
		return (query.NULL if tb == .Unknown else query.bool_value(tb == .True)), true
	}

	if e.binary_op == .Add || e.binary_op == .Sub {
		if e.b.kind == .Interval {
			lv, ok1 := eval_expr(ec, e.a)
			if !ok1 { return query.ABSENT, false }
			defer query.release(h, lv)
			if is_sql_null(lv) { return query.NULL, true }
			sign: i64 = 1 if e.binary_op == .Add else -1
			if sign < 0 && e.b.interval.amount == min(i64) {
				return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
			}
			return eval_temporal_add_interval(ec, lv, e.b.interval.amount * sign, e.b.interval.unit)
		}
		if e.a.kind == .Interval {
			if e.binary_op != .Add {
				return ec_fail(ec, .Failed, "INTERVAL cannot be the left operand of '-'")
			}
			rv, ok2 := eval_expr(ec, e.b)
			if !ok2 { return query.ABSENT, false }
			defer query.release(h, rv)
			if is_sql_null(rv) { return query.NULL, true }
			return eval_temporal_add_interval(ec, rv, e.a.interval.amount, e.a.interval.unit)
		}
	}

	lv, ok1 := eval_expr(ec, e.a)
	if !ok1 {
		return query.ABSENT, false
	}
	defer query.release(h, lv)
	rv, ok2 := eval_expr(ec, e.b)
	if !ok2 {
		return query.ABSENT, false
	}
	defer query.release(h, rv)

	// SQL NULL propagation: NULL <op> anything -> NULL.
	if is_sql_null(lv) || is_sql_null(rv) {
		return query.NULL, true
	}

	switch e.binary_op {
	case .Add, .Sub, .Mul, .Div, .Mod:
		if e.binary_op == .Add || e.binary_op == .Sub {
			lt, rt := query.type_of(lv), query.type_of(rv)
			if lt == .String || rt == .String {
				ldk := query.value_date_kind(h, lv) if lt == .String else .None
				rdk := query.value_date_kind(h, rv) if rt == .String else .None
				if ldk == .Local_Date && rt == .Number && query.is_integer(rv) {
					days, dok := query.as_i64(rv)
					sign: i64 = 1 if e.binary_op == .Add else -1
					if !dok || (sign < 0 && days == min(i64)) {
						return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
					}
					return eval_temporal_add_interval(ec, lv, days * sign, .Day)
				}
				if e.binary_op == .Add && rdk == .Local_Date && lt == .Number && query.is_integer(lv) {
					days, dok := query.as_i64(lv)
					if !dok {
						return ec_fail(ec, .Failed, "timestamp out of supported ISO-8601 range (0000..9999)")
					}
					return eval_temporal_add_interval(ec, rv, days, .Day)
				}
				if e.binary_op == .Sub && ldk != .None && rdk != .None {
					if ldk == .Local_Date && rdk == .Local_Date {
						da, oka := spell.parse_date_days(query.text_of(lv))
						db, okb := spell.parse_date_days(query.text_of(rv))
						if oka && okb {
							return query.int_value(da - db), true
						}
					}
					if (ldk == .Datetime || ldk == .Local_Datetime) && (rdk == .Datetime || rdk == .Local_Datetime) {
						sa, oka := query.parse_iso8601_utc_sec(query.text_of(lv))
						sb, okb := query.parse_iso8601_utc_sec(query.text_of(rv))
						if oka && okb {
							return query.int_value(sa - sb), true
						}
					}
				}
			}
		}
		if query.type_of(lv) != .Number || query.type_of(rv) != .Number {
			return ec_fail(ec, .Failed, "arithmetic operator requires numeric operands")
		}
		if e.binary_op == .Div {
			q := query.as_f64(rv)
			if q == 0 {
				_ = query.fail(h, .Zero_Divisor, .Divide, lv, rv)
				return ec_fail_heap(ec)
			}
			p := query.as_f64(lv)
			if math.is_inf(p, 0) && math.is_inf(q, 0) && lv.kind != .Double && rv.kind != .Double {
				dv, dst := query.num_div(h, lv, rv)
				if dst != .Ok {
					return ec_fail_heap(ec)
				}
				res := query.double_value(query.as_f64(dv))
				query.release(h, dv)
				return res, true
			}
			return query.double_value(p / q), true
		}
		out: query.Value
		st: query.Status
		#partial switch e.binary_op {
		case .Add: out, st = query.num_add(h, lv, rv)
		case .Sub: out, st = query.num_sub(h, lv, rv)
		case .Mul: out, st = query.num_mul(h, lv, rv)
		case .Mod: out, st = query.num_rem(h, lv, rv, truncate = false)
		}
		if st != .Ok {
			return ec_fail_heap(ec)
		}
		return out, true

	case .Concat:
		ls, lok := value_to_text(ec, lv)
		if !lok {
			return query.ABSENT, false
		}
		defer query.release(h, ls)
		rs, rok := value_to_text(ec, rv)
		if !rok {
			return query.ABSENT, false
		}
		defer query.release(h, rs)
		a_txt, b_txt := query.text_of(ls), query.text_of(rs)
		buf, berr := make([]u8, len(a_txt) + len(b_txt), query.heap_allocator(h))
		if berr != nil {
			return ec_fail(ec, .Exceeded, "memory budget exceeded")
		}
		defer delete(buf, query.heap_allocator(h))
		copy(buf[:len(a_txt)], a_txt)
		copy(buf[len(a_txt):], b_txt)
		out, st := query.text_value(h, string(buf))
		if st != .Ok {
			return ec_fail_heap(ec)
		}
		return out, true

	case .Eq, .Ne:
		if ec.has_str_param && (e.a.kind == .Param || e.b.kind == .Param) {
			note_param_str_num_cmp(ec, e.a, e.b, lv, rv)
		}
		eq, est := sql_equal(h, lv, rv, &ec.saw_str_num_cmp)
		if est != .Ok {
			return ec_fail_heap(ec)
		}
		return query.bool_value(eq if e.binary_op == .Eq else !eq), true

	case .Lt, .Le, .Gt, .Ge:
		if ec.has_str_param && (e.a.kind == .Param || e.b.kind == .Param) {
			note_param_str_num_cmp(ec, e.a, e.b, lv, rv)
		}
		cmp, valid, cst := sql_compare_non_null(h, lv, rv, &ec.saw_str_num_cmp)
		if cst != .Ok {
			return ec_fail_heap(ec)
		}
		if !valid {
			return query.NULL, true
		}
		return query.bool_value(cmp_matched(e.binary_op, cmp)), true

	case .And, .Or:
	}
	return query.NULL, true
}
