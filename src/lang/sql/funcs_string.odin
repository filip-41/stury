package sql

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/query"

// Built-in SQL string scalar functions (`LOWER`/`UPPER`, `LENGTH`, `SUBSTR`, `TRIM`,
// `CONCAT`/`CONCAT_WS`, `REPLACE`, `SPLIT_PART`, `STARTS_WITH`/`ENDS_WITH`/`CONTAINS`,
// `LEFT`/`RIGHT`, `INSTR`).

@(private)
eval_string_func :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	#partial switch e.func_kind {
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
		lo_r, hi_r: int
		if n >= 0 {
			keep := int(min(n, total))
			if e.func_kind == .Left_Str {
				lo_r = 0
				hi_r = keep
			} else {
				hi_r = int(total)
				lo_r = int(total) - keep
			}
		} else {
			// Negative length: drop `|n|` runes from the opposite end
			// (LEFT keeps all but the last, RIGHT keeps all but the first).
			drop := int(total)
			if n >= -total {
				drop = int(-n)
			}
			if e.func_kind == .Left_Str {
				lo_r = 0
				hi_r = int(total) - drop
			} else {
				lo_r = drop
				hi_r = int(total)
			}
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
	}
	return ec_fail(ec, .Failed, "unexpected function call")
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
