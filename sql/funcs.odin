package sql

import "core:math"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/query"

// Built-in SQL scalar functions: null/conditional, string, math, JSON, and ISO-8601 UTC date/time.
// Date parsing, calendar validation, and RFC 3339 formatting delegate to `stury:lib/base/spell`.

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

	case .Lower, .Upper:
		v, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, v)
		if is_sql_null(v) { return query.NULL, true }
		if query.type_of(v) != .String {
			return ec_fail(ec, .Failed, "LOWER/UPPER requires a string operand")
		}
		txt := query.text_of(v)
		is_upper := e.func_kind == .Upper
		all_ascii := true
		for b in transmute([]u8)txt {
			if b >= 0x80 {
				all_ascii = false
				break
			}
		}
		if all_ascii {
			out, st := query.ascii_case(h, v, is_upper)
			if st != .Ok { return ec_fail_heap(ec) }
			return out, true
		}
		sb, berr := strings.builder_make(0, len(txt), query.heap_allocator(h))
		if berr != nil {
			return ec_fail(ec, .Exceeded, "memory budget exceeded")
		}
		defer strings.builder_destroy(&sb)
		for r in txt {
			mr := unicode.to_upper(r) if is_upper else unicode.to_lower(r)
			if _, werr := strings.write_rune(&sb, mr); werr != .None {
				return ec_fail(ec, .Exceeded, "memory budget exceeded")
			}
		}
		out, st := query.text_value(h, strings.to_string(sb))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true

	case .Length:
		v, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, v)
		if is_sql_null(v) { return query.NULL, true }
		switch query.type_of(v) {
		case .String:
			return query.int_value(i64(utf8.rune_count_in_string(query.text_of(v)))), true
		case .Bytes:
			return query.int_value(i64(len(query.bytes_of(v)))), true
		case .Array, .Object:
			n := query.length_of(h, v)
			if h.tainted { ec.end = .Tainted; return query.ABSENT, false }
			return query.int_value(i64(n)), true
		case .Absent, .Null, .False, .True, .Number:
			return ec_fail(ec, .Failed, "LENGTH requires string, bytes, array, or object")
		}

	case .Substr:
		sv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, sv)
		pos_v, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, pos_v)
		len_v := query.ABSENT
		has_len := len(e.list) >= 3
		if has_len {
			ok3: bool
			len_v, ok3 = eval_expr(ec, e.list[2])
			if !ok3 { return query.ABSENT, false }
		}
		defer if has_len { query.release(h, len_v) }
		if is_sql_null(sv) || is_sql_null(pos_v) || (has_len && is_sql_null(len_v)) {
			return query.NULL, true
		}
		if query.type_of(sv) != .String || query.type_of(pos_v) != .Number || (has_len && query.type_of(len_v) != .Number) {
			return ec_fail(ec, .Failed, "SUBSTR expects (text, int [, int])")
		}
		txt := query.text_of(sv)
		total := i64(utf8.rune_count_in_string(txt))
		start_1 := query.trunc_i64(pos_v)
		// SQL 1-based start (0 starts 1 before first char, negative counts from end).
		start_0: i64
		if start_1 > 0 {
			start_0 = start_1 - 1
		} else if start_1 < 0 {
			// Guard `total + start_1` against signed underflow near `min(i64)`.
			start_0 = total + start_1 if start_1 >= min(i64) + total else min(i64)
		} else {
			start_0 = -1
		}
		if !has_len {
			if start_0 < 0 {
				start_0 = 0
			}
			if start_0 >= total {
				return query.text_borrowed(""), true
			}
			lo_b, hi_b := rune_byte_range(txt, int(start_0), int(total))
			out, st := query.text_value(h, txt[lo_b:hi_b])
			if st != .Ok { return ec_fail_heap(ec) }
			return out, true
		}
		take := query.trunc_i64(len_v)
		if take <= 0 {
			return query.text_borrowed(""), true
		}
		if start_0 < 0 {
			// Safe because `take > 0` guarantees `-take` cannot overflow `i64`.
			if start_0 <= -take {
				return query.text_borrowed(""), true
			}
			take += start_0
			start_0 = 0
		}
		if take <= 0 || start_0 >= total {
			return query.text_borrowed(""), true
		}
		avail := total - start_0
		end_0 := start_0 + min(take, avail)
		lo_b, hi_b := rune_byte_range(txt, int(start_0), int(end_0))
		out, st := query.text_value(h, txt[lo_b:hi_b])
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true

	case .Trim, .Ltrim, .Rtrim:
		sv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, sv)
		chars_v := query.ABSENT
		has_chars := len(e.list) >= 2
		if has_chars {
			ok2: bool
			chars_v, ok2 = eval_expr(ec, e.list[1])
			if !ok2 { return query.ABSENT, false }
		}
		defer if has_chars { query.release(h, chars_v) }
		if is_sql_null(sv) || (has_chars && is_sql_null(chars_v)) {
			return query.NULL, true
		}
		if query.type_of(sv) != .String || (has_chars && query.type_of(chars_v) != .String) {
			return ec_fail(ec, .Failed, "TRIM requires string operands")
		}
		left := e.func_kind == .Trim || e.func_kind == .Ltrim
		right := e.func_kind == .Trim || e.func_kind == .Rtrim
		if !has_chars {
			out, st := query.text_trim(h, sv, left, right)
			if st != .Ok { return ec_fail_heap(ec) }
			return out, true
		}
		txt := query.text_of(sv)
		cutset := query.text_of(chars_v)
		trimmed := txt
		if left {
			trimmed = strings.trim_left(trimmed, cutset)
		}
		if right {
			trimmed = strings.trim_right(trimmed, cutset)
		}
		out, st := query.text_value(h, trimmed)
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true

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
		digits := i64(0)
		has_d := len(e.list) >= 2
		if has_d {
			dv, ok2 := eval_expr(ec, e.list[1])
			if !ok2 { return query.ABSENT, false }
			defer query.release(h, dv)
			if is_sql_null(dv) { return query.NULL, true }
			if query.type_of(dv) != .Number {
				return ec_fail(ec, .Failed, "ROUND digits must be numeric")
			}
			digits = query.trunc_i64(dv)
		}
		if is_sql_null(v) { return query.NULL, true }
		if query.type_of(v) != .Number {
			return ec_fail(ec, .Failed, "ROUND requires a numeric operand")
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

	case .Concat:
		sb, berr := strings.builder_make(0, 32, query.heap_allocator(h))
		if berr != nil {
			return ec_fail(ec, .Exceeded, "memory budget exceeded")
		}
		defer strings.builder_destroy(&sb)
		for arg in e.list {
			av, ok := eval_expr(ec, arg)
			if !ok { return query.ABSENT, false }
			if is_sql_null(av) {
				query.release(h, av)
				continue
			}
			tv, tok := value_to_text(ec, av)
			query.release(h, av)
			if !tok { return query.ABSENT, false }
			_, werr := strings.write_string(&sb, query.text_of(tv))
			query.release(h, tv)
			if werr != .None {
				return ec_fail(ec, .Exceeded, "memory budget exceeded")
			}
		}
		out, st := query.text_value(h, strings.to_string(sb))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true

	case .Typeof:
		v, ok := eval_expr(ec, e.list[0])
		if !ok { return query.ABSENT, false }
		defer query.release(h, v)
		label := "null"
		switch query.type_of(v) {
		case .Absent, .Null: label = "null"
		case .False, .True:  label = "boolean"
		case .Number:        label = "integer" if query.is_integer(v) else "float"
		case .String:        label = "text"
		case .Bytes:         label = "bytes"
		case .Array:         label = "array"
		case .Object:        label = "object"
		}
		return query.text_borrowed(label), true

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

	case .Concat_Ws:
		sep_v, sok := eval_expr(ec, e.list[0])
		if !sok { return query.ABSENT, false }
		defer query.release(h, sep_v)
		if is_sql_null(sep_v) { return query.NULL, true }
		sep_t, stok := value_to_text(ec, sep_v)
		if !stok { return query.ABSENT, false }
		defer query.release(h, sep_t)
		sep := query.text_of(sep_t)
		sb, berr := strings.builder_make(0, 32, query.heap_allocator(h))
		if berr != nil {
			return ec_fail(ec, .Exceeded, "memory budget exceeded")
		}
		defer strings.builder_destroy(&sb)
		first := true
		for arg in e.list[1:] {
			av, ok := eval_expr(ec, arg)
			if !ok { return query.ABSENT, false }
			if is_sql_null(av) {
				query.release(h, av)
				continue
			}
			tv, tok := value_to_text(ec, av)
			query.release(h, av)
			if !tok { return query.ABSENT, false }
			if !first {
				if _, werr := strings.write_string(&sb, sep); werr != .None {
					query.release(h, tv)
					return ec_fail(ec, .Exceeded, "memory budget exceeded")
				}
			}
			first = false
			_, werr := strings.write_string(&sb, query.text_of(tv))
			query.release(h, tv)
			if werr != .None {
				return ec_fail(ec, .Exceeded, "memory budget exceeded")
			}
		}
		out, st := query.text_value(h, strings.to_string(sb))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true

	case .Replace:
		sv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, sv)
		ov, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, ov)
		nv, ok3 := eval_expr(ec, e.list[2])
		if !ok3 { return query.ABSENT, false }
		defer query.release(h, nv)
		if is_sql_null(sv) || is_sql_null(ov) || is_sql_null(nv) { return query.NULL, true }
		if query.type_of(sv) != .String || query.type_of(ov) != .String || query.type_of(nv) != .String {
			return ec_fail(ec, .Failed, "REPLACE requires string operands")
		}
		src_s, old_s, new_s := query.text_of(sv), query.text_of(ov), query.text_of(nv)
		if old_s == "" {
			return query.retain(sv), true
		}
		return eval_replace_checked(ec, sv, src_s, old_s, new_s)

	case .Split_Part:
		sv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, sv)
		dv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, dv)
		iv, ok3 := eval_expr(ec, e.list[2])
		if !ok3 { return query.ABSENT, false }
		defer query.release(h, iv)
		if is_sql_null(sv) || is_sql_null(dv) || is_sql_null(iv) { return query.NULL, true }
		if query.type_of(sv) != .String || query.type_of(dv) != .String || query.type_of(iv) != .Number {
			return ec_fail(ec, .Failed, "SPLIT_PART expects (text, text, int)")
		}
		idx := query.trunc_i64(iv)
		if idx <= 0 {
			return ec_fail(ec, .Failed, "SPLIT_PART field position must be >= 1")
		}
		src_s, delim := query.text_of(sv), query.text_of(dv)
		if delim == "" {
			return (query.retain(sv) if idx == 1 else query.text_borrowed("")), true
		}
		cur := src_s
		part := i64(1)
		for {
			if !tick_step(ec) { return query.ABSENT, false }
			pos := strings.index(cur, delim)
			if pos < 0 {
				if part == idx {
					out, st := query.text_value(h, cur)
					if st != .Ok { return ec_fail_heap(ec) }
					return out, true
				}
				return query.text_borrowed(""), true
			}
			if part == idx {
				out, st := query.text_value(h, cur[:pos])
				if st != .Ok { return ec_fail_heap(ec) }
				return out, true
			}
			cur = cur[pos + len(delim):]
			part += 1
		}

	case .Starts_With, .Ends_With, .Contains:
		sv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, sv)
		pv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, pv)
		if is_sql_null(sv) || is_sql_null(pv) { return query.NULL, true }
		if query.type_of(sv) != .String || query.type_of(pv) != .String {
			return ec_fail(ec, .Failed, "STARTS_WITH/ENDS_WITH/CONTAINS require string operands")
		}
		a_s, b_s := query.text_of(sv), query.text_of(pv)
		hit := strings.has_prefix(a_s, b_s) if e.func_kind == .Starts_With else (strings.has_suffix(a_s, b_s) if e.func_kind == .Ends_With else strings.contains(a_s, b_s))
		return query.bool_value(hit), true

	case .Left_Str, .Right_Str:
		sv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, sv)
		nv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, nv)
		if is_sql_null(sv) || is_sql_null(nv) { return query.NULL, true }
		if query.type_of(sv) != .String || query.type_of(nv) != .Number {
			return ec_fail(ec, .Failed, "LEFT/RIGHT expects (text, int)")
		}
		txt := query.text_of(sv)
		total := i64(utf8.rune_count_in_string(txt))
		n := query.trunc_i64(nv)
		if n <= 0 {
			return query.text_borrowed(""), true
		}
		lo_r, hi_r: int
		if e.func_kind == .Left_Str {
			lo_r = 0
			hi_r = int(min(n, total))
		} else {
			hi_r = int(total)
			lo_r = int(total - min(n, total))
		}
		lo_b, hi_b := rune_byte_range(txt, lo_r, hi_r)
		out, st := query.text_value(h, txt[lo_b:hi_b])
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true

	case .Instr:
		sv, ok1 := eval_expr(ec, e.list[0])
		if !ok1 { return query.ABSENT, false }
		defer query.release(h, sv)
		subv, ok2 := eval_expr(ec, e.list[1])
		if !ok2 { return query.ABSENT, false }
		defer query.release(h, subv)
		if is_sql_null(sv) || is_sql_null(subv) { return query.NULL, true }
		if query.type_of(sv) != .String || query.type_of(subv) != .String {
			return ec_fail(ec, .Failed, "INSTR/STRPOS requires string operands")
		}
		hay, ndl := query.text_of(sv), query.text_of(subv)
		pos := strings.index(hay, ndl)
		if pos < 0 {
			return query.int_value(0), true
		}
		return query.int_value(i64(utf8.rune_count_in_string(hay[:pos])) + 1), true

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

	case .Unknown, .Count, .Sum, .Avg, .Min, .Max, .Array_Agg, .String_Agg:
		return ec_fail(ec, .Failed, "unexpected function call")
	}
	return query.NULL, true
}

// Memory-budget-checked, overflow-safe `REPLACE(src, old, new)` using `strings.Builder`.
@(private = "file")
eval_replace_checked :: proc(ec: ^Eval_Ctx, orig_val: query.Value, src_s, old_s, new_s: string) -> (query.Value, bool) {
	first := strings.index(src_s, old_s)
	if first < 0 {
		return query.retain(orig_val), true
	}
	h := ec.h
	sb, berr := strings.builder_make(0, len(src_s), query.heap_allocator(h))
	if berr != nil {
		return ec_fail(ec, .Exceeded, "memory budget exceeded")
	}
	defer strings.builder_destroy(&sb)

	rem := src_s
	pos := first
	for pos >= 0 {
		if !tick_step(ec) {
			return query.ABSENT, false
		}
		if pos > 0 {
			if _, werr := strings.write_string(&sb, rem[:pos]); werr != .None {
				return ec_fail(ec, .Exceeded, "memory budget exceeded")
			}
		}
		if len(new_s) > 0 {
			// Guard against integer overflow in builder length on 32-bit/Wasm targets.
			if len(new_s) > max(int) - strings.builder_len(sb) {
				return ec_fail(ec, .Exceeded, "memory budget exceeded")
			}
			if _, werr := strings.write_string(&sb, new_s); werr != .None {
				return ec_fail(ec, .Exceeded, "memory budget exceeded")
			}
		}
		rem = rem[pos + len(old_s):]
		pos = strings.index(rem, old_s)
	}
	if len(rem) > 0 {
		if _, werr := strings.write_string(&sb, rem); werr != .None {
			return ec_fail(ec, .Exceeded, "memory budget exceeded")
		}
	}
	out, st := query.text_value(h, strings.to_string(sb))
	if st != .Ok {
		return ec_fail_heap(ec)
	}
	return out, true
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

@(private = "file")
rune_byte_range :: proc(s: string, lo_r, hi_r: int) -> (lo_b, hi_b: int) {
	idx := 0
	lo_b = len(s)
	hi_b = len(s)
	for _, off in s {
		if idx == lo_r {
			lo_b = off
		}
		if idx == hi_r {
			hi_b = off
			return lo_b, hi_b
		}
		idx += 1
	}
	if idx == lo_r {
		lo_b = len(s)
	}
	return lo_b, len(s)
}
