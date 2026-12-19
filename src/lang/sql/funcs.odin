package sql

import "core:math"
import "stury:lib/query"

// Built-in SQL scalar function dispatch: null/conditional, math, and JSON functions.

@(private)
eval_scalar_call :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	switch e.func_kind {
	case .Coalesce, .Ifnull:
		for arg in e.list {
			v, ok := eval_expr(ec, arg)
			if !ok { return query.ABSENT, false }
			if !is_sql_null(v) {
				return v, true
			}
			query.release(h, v)
		}
		return query.NULL, true

	case .Nullif:
		a, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		if is_sql_null(a) {
			query.release(h, a)
			return query.NULL, true
		}
		b, ok2 := eval_expr(ec, e.list[1])
		if !ok2 {
			query.release(h, a)
			return query.ABSENT, false
		}
		defer query.release(h, b)
		if !is_sql_null(b) {
			eq, est := sql_equal(h, a, b)
			if est != .Ok {
				query.release(h, a)
				return ec_fail_heap(ec)
			}
			if eq {
				query.release(h, a)
				return query.NULL, true
			}
		}
		return a, true

	case .Greatest, .Least:
		best := query.ABSENT
		has_best := false
		for arg in e.list {
			av, ok := eval_expr(ec, arg)
			if !ok {
				if has_best { query.release(h, best) }
				return query.ABSENT, false
			}
			if is_sql_null(av) {
				query.release(h, av)
				continue
			}
			if !has_best {
				best = av
				has_best = true
				continue
			}
			c, valid, cst := sql_compare_non_null(h, av, best)
			if cst != .Ok {
				query.release(h, av)
				query.release(h, best)
				return ec_fail_heap(ec)
			}
			if !valid {
				query.release(h, av)
				query.release(h, best)
				return ec_fail(ec, .Failed, "GREATEST/LEAST operands are not comparable")
			}
			if (c > 0 && e.func_kind == .Greatest) || (c < 0 && e.func_kind == .Least) {
				query.release(h, best)
				best = av
			} else {
				query.release(h, av)
			}
		}
		return best if has_best else query.NULL, true

	case .Lower, .Upper, .Length, .Substr, .Trim, .Ltrim, .Rtrim, .Concat, .Concat_Ws,
	     .Replace, .Split_Part, .Starts_With, .Ends_With, .Contains, .Left_Str, .Right_Str, .Instr:
		return eval_string_func(ec, e)

	case .Abs:
		v, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, v)
		if is_sql_null(v) { return query.NULL, true }
		if query.type_of(v) != .Number {
			return ec_fail(ec, .Failed, "ABS requires a numeric operand")
		}
		if query.is_nan_value(v) {
			return query.double_value(math.nan_f64()), true
		}
		if query.compare_numbers(h, v, query.int_value(0)) < 0 {
			neg, st := query.num_neg(h, v)
			if st != .Ok { return ec_fail_heap(ec) }
			return neg, true
		}
		if v.kind != .Int && v.kind != .Big {
			f := query.as_f64(v)
			if f == 0 && (transmute(u64)f >> 63) != 0 {
				return query.double_value(0.0), true
			}
		}
		return query.retain(v), true

	case .Round:
		v, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, v)
		dv := query.ABSENT
		has_d := len(e.list) >= 2
		if has_d {
			ok2: bool
			dv, ok2 = eval_expr(ec, e.list[1])
			if !ok2 { return query.ABSENT, false }
		}
		defer if has_d { query.release(h, dv) }
		if is_sql_null(v) || (has_d && is_sql_null(dv)) {
			return query.NULL, true
		}
		if query.type_of(v) != .Number {
			return ec_fail(ec, .Failed, "ROUND requires a numeric operand")
		}
		digits := i64(0)
		if has_d {
			if query.type_of(dv) != .Number {
				return ec_fail(ec, .Failed, "ROUND digits must be numeric")
			}
			digits = query.trunc_i64(dv)
		}
		if !has_d || digits == 0 {
			if iv, exact := query.as_exact_i64(v); exact {
				return query.int_value(iv), true
			}
		}
		f := query.as_f64(v)
		if math.is_nan(f) || math.is_inf(f, 0) {
			return query.double_value(f), true
		}
		if !has_d || digits == 0 {
			r := math.round(f)
			if r >= f64(min(i64)) && r < 9223372036854775808.0 {
				return query.int_value(i64(r)), true
			}
			return query.double_value(r), true
		}
		pow := math.pow10_f64(f64(clamp(digits, -300, 300)))
		return query.double_value(math.round(f * pow) / pow), true

	case .Floor, .Ceil:
		v, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, v)
		if is_sql_null(v) { return query.NULL, true }
		if query.type_of(v) != .Number {
			return ec_fail(ec, .Failed, "FLOOR/CEIL requires a numeric operand")
		}
		if iv, iok := query.as_exact_i64(v); iok {
			return query.int_value(iv), true
		}
		f := query.as_f64(v)
		r := math.floor(f) if e.func_kind == .Floor else math.ceil(f)
		if !math.is_nan(r) && !math.is_inf(r, 0) && r >= f64(min(i64)) && r < 9223372036854775808.0 {
			return query.int_value(i64(r)), true
		}
		return query.double_value(r), true

	case .Mod:
		av, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, av)
		bv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, bv)
		if is_sql_null(av) || is_sql_null(bv) { return query.NULL, true }
		if query.type_of(av) != .Number || query.type_of(bv) != .Number {
			return ec_fail(ec, .Failed, "MOD requires numeric operands")
		}
		out, st := query.num_rem(h, av, bv, truncate = false)
		if st != .Ok {
			return ec_fail_heap(ec)
		}
		return out, true

	case .Power:
		av, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, av)
		bv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, bv)
		if is_sql_null(av) || is_sql_null(bv) { return query.NULL, true }
		if query.type_of(av) != .Number || query.type_of(bv) != .Number {
			return ec_fail(ec, .Failed, "POWER requires numeric operands")
		}
		return query.double_value(math.pow(query.as_f64(av), query.as_f64(bv))), true

	case .Sqrt, .Ln, .Log10, .Sign:
		v, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, v)
		if is_sql_null(v) { return query.NULL, true }
		if query.type_of(v) != .Number {
			return ec_fail(ec, .Failed, "math function requires a numeric operand")
		}
		f := query.as_f64(v)
		#partial switch e.func_kind {
		case .Sqrt:
			if f < 0 { return ec_fail(ec, .Failed, "SQRT of negative number") }
			return query.double_value(math.sqrt(f)), true
		case .Ln:
			if f <= 0 { return ec_fail(ec, .Failed, "LN requires a positive number") }
			return query.double_value(math.ln(f)), true
		case .Log10:
			if f <= 0 { return ec_fail(ec, .Failed, "LOG10 requires a positive number") }
			return query.double_value(math.log10(f)), true
		case .Sign:
			if math.is_nan(f) { return query.double_value(f), true }
			if f > 0 { return query.int_value(1), true }
			if f < 0 { return query.int_value(-1), true }
			return query.int_value(0), true
		}

	case .Typeof:
		v, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, v)
		label := "null"
		switch query.type_of(v) {
		case .Absent, .Null: label = "null"
		case .False, .True:  label = "boolean"
		case .Number:
			#partial switch v.kind {
			case .Int, .Big:
				label = "integer"
			case .Double:
				label = "float"
			case:
				nv, nst := query.number_of(h, v)
				if nst != .Ok {
					return ec_fail_heap(ec)
				}
				label = "integer" if (nv.kind == .Int || nv.kind == .Big) else "float"
				query.release(h, nv)
			}
		case .String:        label = "text"
		case .Bytes:         label = "bytes"
		case .Array:         label = "array"
		case .Object:        label = "object"
		}
		return query.text_borrowed(label), true

	case .Json_Keys:
		v, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, v)
		if is_sql_null(v) { return query.NULL, true }
		if query.type_of(v) != .Object {
			return ec_fail(ec, .Failed, "JSON_KEYS requires an object operand")
		}
		n := query.length_of(h, v)
		if h.tainted { ec.end = .Tainted; return query.ABSENT, false }
		arr, ast := query.make_array(h, n)
		if ast != .Ok { return ec_fail_heap(ec) }
		cur, cst := query.cursor_open(h, v)
		if cst != .Ok { query.release(h, arr); return ec_fail_heap(ec) }
		defer query.cursor_close(&cur)
		for {
			if !tick_step(ec) { query.release(h, arr); return query.ABSENT, false }
			k, val, more, mst := query.cursor_next(h, &cur)
			query.release(h, val)
			if mst != .Ok {
				query.release(h, k)
				query.release(h, arr)
				return ec_fail_heap(ec)
			}
			if !more {
				query.release(h, k)
				break
			}
			// `query.append_owned` consumes `k` even on error (no extra release).
			if pst := query.append_owned(h, &arr, k); pst != .Ok {
				query.release(h, arr)
				return ec_fail_heap(ec)
			}
		}
		return arr, true

	case .Array_Contains:
		av, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, av)
		nv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, nv)
		if is_sql_null(av) || is_sql_null(nv) { return query.NULL, true }
		if query.type_of(av) != .Array {
			return ec_fail(ec, .Failed, "ARRAY_CONTAINS requires an array as first argument")
		}
		cur, cst := query.cursor_open(h, av)
		if cst != .Ok { return ec_fail_heap(ec) }
		defer query.cursor_close(&cur)
		for {
			if !tick_step(ec) { return query.ABSENT, false }
			k, elem, more, mst := query.cursor_next(h, &cur)
			query.release(h, k)
			if mst != .Ok { query.release(h, elem); return ec_fail_heap(ec) }
			if !more { break }
			if !is_sql_null(elem) {
				eq, est := sql_equal(h, elem, nv)
				query.release(h, elem)
				if est != .Ok { return ec_fail_heap(ec) }
				if eq { return query.TRUE, true }
			} else {
				query.release(h, elem)
			}
		}
		return query.FALSE, true

	case .Date, .Date_Part, .Date_Trunc, .Date_Diff, .Strftime, .Epoch_Seconds, .To_Timestamp:
		return eval_date_func(ec, e)

	case .Unknown, .Count, .Sum, .Avg, .Min, .Max, .Array_Agg, .String_Agg, .Median,
	     .Stddev_Samp, .Stddev_Pop, .Var_Samp, .Var_Pop, .Quantile,
	     .Row_Number, .Rank, .Dense_Rank, .Percent_Rank, .Cume_Dist, .Ntile, .Lag, .Lead, .First_Value, .Last_Value, .Nth_Value:
		return ec_fail(ec, .Failed, "unexpected function call")
	}
	return query.NULL, true
}
