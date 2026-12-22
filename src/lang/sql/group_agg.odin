package sql

import "core:math"
import "core:strconv"
import "core:strings"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/query"

@(private, rodata)
POW10_I128 := [19]i128{
	1,
	10,
	100,
	1_000,
	10_000,
	100_000,
	1_000_000,
	10_000_000,
	100_000_000,
	1_000_000_000,
	10_000_000_000,
	100_000_000_000,
	1_000_000_000_000,
	10_000_000_000_000,
	100_000_000_000_000,
	1_000_000_000_000_000,
	10_000_000_000_000_000,
	100_000_000_000_000_000,
	1_000_000_000_000_000_000,
}

@(private)
parse_plain_decimal_i128 :: proc "contextless" (s: string) -> (val: i128, scale: i8, ok: bool) {
	if len(s) == 0 {
		return 0, 0, false
	}
	i := 0
	neg := false
	if s[i] == '-' {
		neg = true
		i += 1
	} else if s[i] == '+' {
		i += 1
	}
	if i >= len(s) {
		return 0, 0, false
	}
	saw_digit := false
	saw_dot := false
	frac_digits := 0
	mag := u128(0)
	max_mag := u128(max(i128)) + (1 if neg else 0)
	for i < len(s) {
		c := s[i]
		i += 1
		if c == '.' {
			if saw_dot {
				return 0, 0, false
			}
			saw_dot = true
			continue
		}
		if c < '0' || c > '9' {
			return 0, 0, false
		}
		saw_digit = true
		if saw_dot {
			frac_digits += 1
			if frac_digits > 18 {
				return 0, 0, false
			}
		}
		d := u128(c - '0')
		if mag > (max_mag - d) / 10 {
			return 0, 0, false
		}
		mag = mag * 10 + d
	}
	if !saw_digit {
		return 0, 0, false
	}
	if neg {
		if mag == u128(max(i128)) + 1 {
			val = min(i128)
		} else {
			val = -i128(mag)
		}
	} else {
		val = i128(mag)
	}
	return val, i8(frac_digits), true
}

@(private)
i128_mul_checked :: proc "contextless" (a, b: i128) -> (i128, bool) {
	if a == 0 || b == 0 { return 0, true }
	if a == min(i128) && b == -1 { return 0, false }
	if b == min(i128) && a == -1 { return 0, false }
	res := a * b
	if res / b != a { return 0, false }
	return res, true
}

@(private)
dec_i128_add :: proc "contextless" (a: i128, sa: i8, b: i128, sb: i8) -> (res: i128, sr: i8, ok: bool) {
	if sa < 0 || sa > 18 || sb < 0 || sb > 18 {
		return 0, 0, false
	}
	sr = max(sa, sb)
	aa := a
	if sa < sr {
		aa, ok = i128_mul_checked(a, POW10_I128[sr - sa])
		if !ok { return 0, 0, false }
	}
	bb := b
	if sb < sr {
		bb, ok = i128_mul_checked(b, POW10_I128[sr - sb])
		if !ok { return 0, 0, false }
	}
	if (bb > 0 && aa > max(i128) - bb) || (bb < 0 && aa < min(i128) - bb) {
		return 0, 0, false
	}
	return aa + bb, sr, true
}

@(private = "file")
node_plain_decimal_i128 :: proc "contextless" (v: query.Value) -> (val: i128, scale: i8, ok: bool) {
	if v.kind != .Node || v.p == nil {
		return 0, 0, false
	}
	d := (^query.Doc_Block)(v.p)
	doc := &d.doc
	at := tape.Node_Index(v.n)
	if u64(at) >= u64(len(doc.nodes)) {
		return 0, 0, false
	}
	t := doc.nodes[at]
	if t.kind != .Number {
		return 0, 0, false
	}
	is_bin_text := (t.spelling & tape.BINARY_NUM_TEXT) != 0 && (t.spelling & tape.NUMBER_KIND) == tape.BIN_NUM_TEXT
	if !is_bin_text {
		if doc.format != nil && .Binary in doc.format.caps {
			return 0, 0, false
		}
		if (t.spelling & tape.NUMBER_KIND) != 0 {
			return 0, 0, false
		}
	}
	raw := string(tape.span_bytes(doc, t.lo, t.n))
	return parse_plain_decimal_i128(raw)
}

@(private = "file")
dec_i128_to_query_value :: proc(h: ^query.Heap, v: i128, scale: i8) -> (query.Value, query.Status) {
	if scale <= 0 {
		return i128_to_query_value(h, v)
	}
	buf: [64]u8 = ---
	neg := v < 0
	mag := u128(-(v + 1)) + 1 if neg else u128(v)
	digits: [48]u8 = ---
	ds := strconv.write_u128(digits[:], mag, 10)
	s_i := int(scale)
	pos := 0
	if neg {
		buf[pos] = '-'
		pos += 1
	}
	if len(ds) <= s_i {
		buf[pos] = '0'
		pos += 1
		buf[pos] = '.'
		pos += 1
		for _ in len(ds) ..< s_i {
			buf[pos] = '0'
			pos += 1
		}
		copy(buf[pos:], ds)
		pos += len(ds)
	} else {
		int_len := len(ds) - s_i
		copy(buf[pos:], ds[:int_len])
		pos += int_len
		buf[pos] = '.'
		pos += 1
		copy(buf[pos:], ds[int_len:])
		pos += s_i
	}
	// Strip trailing fractional zeros (and the dot if none remain).
	for pos > 0 && buf[pos - 1] == '0' {
		pos -= 1
	}
	if pos > 0 && buf[pos - 1] == '.' {
		pos -= 1
	}
	s := string(buf[:pos])
	out, ok, st := query.parse_number(h, s)
	if st != .Ok {
		return query.ABSENT, st
	}
	if !ok {
		return query.double_value(f64(v) / f64(POW10_I128[scale])), .Ok
	}
	return out, .Ok
}

@(private)
i128_to_query_value :: proc(h: ^query.Heap, v: i128) -> (query.Value, query.Status) {
	if v >= i128(min(i64)) && v <= i128(max(i64)) {
		return query.int_value(i64(v)), .Ok
	}
	buf: [64]u8 = ---
	s: string
	if v < 0 {
		buf[0] = '-'
		mag := u128(-(v + 1)) + 1
		rest := strconv.write_u128(buf[1:], mag, 10)
		s = string(buf[:1 + len(rest)])
	} else {
		s = strconv.write_u128(buf[:], u128(v), 10)
	}
	out, ok, st := query.parse_number(h, s)
	if st != .Ok {
		return query.ABSENT, st
	}
	if !ok {
		return query.double_value(f64(v)), .Ok
	}
	return out, .Ok
}

@(private)
MAX_SAFE_F64_INT :: i64(1) << 53

@(private)
ensure_median_state :: #force_no_inline proc(h: ^query.Heap, acc: ^Agg_Acc) -> (^Median_State, bool) {
	if acc.med != nil {
		return acc.med, true
	}
	ms, err := new(Median_State, query.heap_allocator(h))
	if err != nil {
		return nil, false
	}
	acc.med = ms
	return ms, true
}

@(private)
spill_median_to_exact :: #force_no_inline proc(h: ^query.Heap, acc: ^Agg_Acc) -> bool {
	ms, ok := ensure_median_state(h, acc)
	if !ok {
		return false
	}
	if ms.use_exact {
		return true
	}
	alloc := query.heap_allocator(h)
	if ms.exact.allocator.procedure == nil {
		ms.exact.allocator = alloc
	}
	if rerr := reserve(&ms.exact, len(ms.f64s) + 4); rerr != nil {
		return false
	}
	for x in ms.f64s {
		v := query.int_value(i64(x)) if (!ms.not_int && !math.is_nan(x) && !math.is_inf(x, 0) && math.trunc(x) == x) else query.double_value(x)
		if _, aerr := append(&ms.exact, v); aerr != nil {
			return false
		}
	}
	delete(ms.f64s)
	ms.f64s = {}
	ms.use_exact = true
	return true
}

@(private = "file")
f64_midpoint :: #force_inline proc "contextless" (a, b: f64) -> f64 {
	if math.is_nan(a) || math.is_nan(b) || math.is_inf(a, 0) || math.is_inf(b, 0) {
		return (a + b) * 0.5
	}
	if a == 0 && b == 0 {
		return a + b
	}
	if (a < 0) != (b < 0) {
		return (a + b) * 0.5
	}
	if abs(a) > 1e300 || abs(b) > 1e300 {
		return a * 0.5 + b * 0.5
	}
	return a + (b - a) * 0.5
}

// 3-way Dutch-flag introselect over finite/Inf (non-NaN) floats with step-budget checks.
@(private = "file")
select_nth_f64_non_nan :: proc(ec: ^Eval_Ctx, xs: []f64, k: int) -> (val: f64, ok: bool) {
	cmp :: #force_inline proc(a, b: f64, _: rawptr) -> int {
		return -1 if a < b else (1 if a > b else 0)
	}
	tick :: proc(raw: rawptr) -> bool {
		return tick_step((^Eval_Ctx)(raw))
	}
	if !base_sort.introselect_by(xs, k, ec, cmp, tick) {
		return 0, false
	}
	return xs[k], true
}

@(private = "file")
select_nth_val :: proc(ec: ^Eval_Ctx, h: ^query.Heap, xs: []query.Value, k: int) -> bool {
	Val_Select_Ctx :: struct {
		ec: ^Eval_Ctx,
		h:  ^query.Heap,
	}
	ctx := Val_Select_Ctx{ec = ec, h = h}
	cmp :: #force_inline proc(a, b: query.Value, raw: rawptr) -> int {
		return query.compare_numbers((^Val_Select_Ctx)(raw).h, a, b)
	}
	tick :: proc(raw: rawptr) -> bool {
		return tick_step((^Val_Select_Ctx)(raw).ec)
	}
	return base_sort.introselect_by(xs, k, &ctx, cmp, tick)
}

// Per-group aggregate accumulator updates (`update_agg_acc`), finalization
// (`finalize_agg_acc`), and `HAVING` / `SELECT` / `ORDER BY` group emission.

@(private)
update_agg_acc :: proc(run: ^Run, acc: ^Agg_Acc, v, delim_val: query.Value) -> query.Run_End {
	h := run.h
	if acc.spec.kind == .Count_Star {
		acc.count += 1
		return .Done
	}
	if acc.spec.kind == .Array_Agg {
		av := query.NULL if v.kind == .Absent else v
		if acc.spec.is_distinct {
			_, added, st := query.value_set_add(&acc.distinct_set, av, detach = true)
			if st != .Ok { return map_heap_end(h) }
			if !added { return .Done }
		}
		if !acc.has_val {
			arr, ast := query.make_array(h, 4)
			if ast != .Ok { return map_heap_end(h) }
			acc.arr_val = arr
			acc.has_val = true
		}
		if query.append_owned(h, &acc.arr_val, query.retain(av)) != .Ok {
			return map_heap_end(h)
		}
		return .Done
	}
	if is_sql_null(v) {
		return .Done
	}
	if acc.spec.is_distinct {
		_, added, st := query.value_set_add(&acc.distinct_set, v, detach = true)
		if st != .Ok {
			return map_heap_end(h)
		}
		if !added {
			return .Done
		}
	}
	switch acc.spec.kind {
	case .Count_Star, .Count:
		acc.count += 1
	case .Sum, .Avg:
		acc.count += 1
		acc.has_val = true
		if acc.sum_is_dbl {
			acc.sum_dbl += query.as_f64(v)
			return .Done
		}
		if acc.sum_is_big {
			if query.is_integer(v) {
				next, nst := query.num_add(h, acc.sum_big, v)
				if nst != .Ok {
					return map_heap_end(h)
				}
				query.release(h, acc.sum_big)
				acc.sum_big = next
				return .Done
			}
			acc.sum_dbl = query.as_f64(acc.sum_big) + query.as_f64(v)
			query.release(h, acc.sum_big)
			acc.sum_big = {}
			acc.sum_is_big = false
			acc.sum_is_dbl = true
			return .Done
		}
		if acc.sum_is_dec {
			if dv, ds, dok := node_plain_decimal_i128(v); dok {
				if next, ns, ok := dec_i128_add(acc.sum_int, acc.sum_dec_scale, dv, ds); ok {
					acc.sum_int = next
					acc.sum_dec_scale = ns
					return .Done
				}
			} else if iv, exact := query.as_exact_i64(v); exact {
				if next, ns, ok := dec_i128_add(acc.sum_int, acc.sum_dec_scale, i128(iv), 0); ok {
					acc.sum_int = next
					acc.sum_dec_scale = ns
					return .Done
				}
			}
			acc.sum_dbl = agg_sum_as_f64(acc) + query.as_f64(v)
			acc.sum_is_dec = false
			acc.sum_is_dbl = true
			return .Done
		}
		if iv, exact := query.as_exact_i64(v); exact {
			iv128 := i128(iv)
			overflow := (iv128 > 0 && acc.sum_int > max(i128) - iv128) || (iv128 < 0 && acc.sum_int < min(i128) - iv128)
			if !overflow {
				acc.sum_int += iv128
				return .Done
			}
		}
		if query.is_integer(v) {
			base_v, bst := i128_to_query_value(h, acc.sum_int)
			if bst != .Ok {
				return map_heap_end(h)
			}
			next, nst := query.num_add(h, base_v, v)
			query.release(h, base_v)
			if nst != .Ok {
				return map_heap_end(h)
			}
			acc.sum_big = next
			acc.sum_is_big = true
			return .Done
		}
		if dv, ds, dok := node_plain_decimal_i128(v); dok {
			if next, ns, ok := dec_i128_add(acc.sum_int, 0, dv, ds); ok {
				acc.sum_int = next
				acc.sum_dec_scale = ns
				acc.sum_is_dec = true
				return .Done
			}
		}
		acc.sum_dbl = f64(acc.sum_int) + query.as_f64(v)
		acc.sum_is_dbl = true
	case .Min, .Max:
		if !acc.has_val {
			dv, dst := detach_maybe_borrowed(h, v)
			if dst != .Ok {
				return map_heap_end(h)
			}
			acc.ext_val = dv
			acc.has_val = true
			return .Done
		}
		c, valid, cst := sql_compare_non_null(h, v, acc.ext_val)
		if cst != .Ok {
			return map_heap_end(h)
		}
		if !valid {
			if query.type_of(v) != .Number || query.type_of(acc.ext_val) != .Number {
				run.err_msg = "MIN/MAX cannot compare mixed types"
				return .Failed
			}
			// Both values are `.Number` (NaN comparison): fall back to `query.JSON_ORDER` total order
			// so NaN remains input-order-independent.
			jc, jst := query.compare(h, v, acc.ext_val, query.JSON_ORDER)
			if jst != .Ok {
				return map_heap_end(h)
			}
			c = jc
		}
		replace := (c < 0) if acc.spec.kind == .Min else (c > 0)
		if replace {
			dv, dst := detach_maybe_borrowed(h, v)
			if dst != .Ok {
				return map_heap_end(h)
			}
			query.release(h, acc.ext_val)
			acc.ext_val = dv
		}
	case .Array_Agg:
	case .String_Agg:
		if !acc.str_init {
			sb, serr := strings.builder_make(0, 32, query.heap_allocator(h))
			if serr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			acc.str_buf = sb
			acc.str_init = true
		}
		if acc.has_val && !is_sql_null(delim_val) {
			if _, werr := strings.write_string(&acc.str_buf, query.text_of(delim_val)); werr != .None {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		if _, werr := strings.write_string(&acc.str_buf, query.text_of(v)); werr != .None {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		acc.has_val = true
	case .Median:
		return agg_feed_median(run, acc, v)
	case .Quantile:
		if acc.med == nil || !acc.med.has_q_p {
			ms, mok := ensure_median_state(h, acc)
			if !mok {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			ms.q_p = query.as_f64(delim_val) if delim_val.kind == .Double else 0.5
			ms.has_q_p = true
		}
		return agg_feed_median(run, acc, v)
	case .Stddev_Samp, .Stddev_Pop, .Var_Samp, .Var_Pop:
		x := query.as_f64(v)
		acc.count += 1
		acc.has_val = true
		delta := x - acc.w_mean
		acc.w_mean += delta / f64(acc.count)
		acc.w_m2 += delta * (x - acc.w_mean)
	}
	return .Done
}

@(private = "file")
agg_feed_median :: #force_no_inline proc(run: ^Run, acc: ^Agg_Acc, v: query.Value) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	ms, mok := ensure_median_state(h, acc)
	if !mok {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	// Single-parse fast path: handle already-unboxed `.Int` and `.Double` directly;
	// call `query.number_of` once for `.Node`/`.Overlay`/`.Big`.
	nv := v
	owned_nv := false
	if v.kind != .Int && v.kind != .Double {
		parsed, nst := query.number_of(h, v)
		if nst != .Ok {
			return map_heap_end(h)
		}
		nv = parsed
		owned_nv = true
	}
	if nv.kind == .Double {
		ms.not_int = true
		if math.is_nan(nv.f) {
			ms.has_nan = true
		}
	}
	if !ms.use_exact {
		if nv.kind == .Int && nv.i >= -MAX_SAFE_F64_INT && nv.i <= MAX_SAFE_F64_INT {
			if ms.f64s.allocator.procedure == nil {
				ms.f64s.allocator = alloc
			}
			if _, aerr := append(&ms.f64s, f64(nv.i)); aerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			acc.has_val = true
			return .Done
		}
		if nv.kind == .Double {
			if ms.f64s.allocator.procedure == nil {
				ms.f64s.allocator = alloc
			}
			if _, aerr := append(&ms.f64s, nv.f); aerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			acc.has_val = true
			return .Done
		}
		if !spill_median_to_exact(h, acc) {
			if owned_nv { query.release(h, nv) }
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}
	if ms.exact.allocator.procedure == nil {
		ms.exact.allocator = alloc
	}
	if !owned_nv {
		nv = query.retain(nv)
	}
	if _, aerr := append(&ms.exact, nv); aerr != nil {
		query.release(h, nv)
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	acc.has_val = true
	return .Done
}

@(private)
agg_sum_as_f64 :: proc(acc: ^Agg_Acc) -> f64 {
	if acc.sum_is_dbl { return acc.sum_dbl }
	if acc.sum_is_big { return query.as_f64(acc.sum_big) }
	if acc.sum_is_dec && acc.sum_dec_scale > 0 && acc.sum_dec_scale <= 18 {
		return f64(acc.sum_int) / f64(POW10_I128[acc.sum_dec_scale])
	}
	return f64(acc.sum_int)
}

@(private)
finalize_agg_acc :: proc(run: ^Run, acc: ^Agg_Acc) -> (val: query.Value, end: query.Run_End) {
	h := run.h
	switch acc.spec.kind {
	case .Count_Star, .Count:
		return query.int_value(acc.count), .Done
	case .Sum:
		if !acc.has_val {
			return query.NULL, .Done
		}
		if acc.sum_is_dbl {
			return query.double_value(acc.sum_dbl), .Done
		}
		if acc.sum_is_big {
			return query.retain(acc.sum_big), .Done
		}
		if acc.sum_is_dec {
			sv, sst := dec_i128_to_query_value(h, acc.sum_int, acc.sum_dec_scale)
			if sst != .Ok {
				return query.ABSENT, map_heap_end(h)
			}
			return sv, .Done
		}
		sv, sst := i128_to_query_value(h, acc.sum_int)
		if sst != .Ok {
			return query.ABSENT, map_heap_end(h)
		}
		return sv, .Done
	case .Avg:
		if !acc.has_val || acc.count == 0 {
			return query.NULL, .Done
		}
		return query.double_value(agg_sum_as_f64(acc) / f64(acc.count)), .Done
	case .Min, .Max:
		if !acc.has_val {
			return query.NULL, .Done
		}
		return query.retain(acc.ext_val), .Done
	case .Array_Agg:
		if !acc.has_val {
			return query.NULL, .Done
		}
		return query.retain(acc.arr_val), .Done
	case .String_Agg:
		if !acc.has_val {
			return query.NULL, .Done
		}
		tv, st := query.text_value(h, strings.to_string(acc.str_buf))
		if acc.str_init {
			strings.builder_destroy(&acc.str_buf)
			acc.str_init = false
		}
		if st != .Ok {
			return query.ABSENT, map_heap_end(h)
		}
		return tv, .Done
	case .Median:
		return finalize_median_acc(run, acc)
	case .Quantile:
		return finalize_quantile_acc(run, acc)
	case .Var_Pop:
		if !acc.has_val || acc.count < 1 { return query.NULL, .Done }
		return query.double_value(acc.w_m2 / f64(acc.count)), .Done
	case .Stddev_Pop:
		if !acc.has_val || acc.count < 1 { return query.NULL, .Done }
		return query.double_value(math.sqrt(acc.w_m2 / f64(acc.count))), .Done
	case .Var_Samp:
		if !acc.has_val || acc.count < 2 { return query.NULL, .Done }
		return query.double_value(acc.w_m2 / f64(acc.count - 1)), .Done
	case .Stddev_Samp:
		if !acc.has_val || acc.count < 2 { return query.NULL, .Done }
		return query.double_value(math.sqrt(acc.w_m2 / f64(acc.count - 1))), .Done
	}
	return query.NULL, .Done
}

@(private = "file")
finalize_quantile_acc :: #force_no_inline proc(run: ^Run, acc: ^Agg_Acc) -> (val: query.Value, end: query.Run_End) {
	h := run.h
	ms := acc.med
	if !acc.has_val || ms == nil {
		return query.NULL, .Done
	}
	p := ms.q_p if ms.has_q_p else 0.5
	if !ms.use_exact {
		xs := ms.f64s[:]
		n := len(xs)
		if n == 0 { return query.NULL, .Done }
		p_num, p_den, exact_dec := query.quantile_decimal_ratio(p)
		exact_dec &&= u64(n - 1) <= max(u64) / p_den
		lo, hi: int
		rem: u64
		at: f64
		if exact_dec {
			prod := u64(n - 1) * p_num
			lo = int(prod / p_den)
			rem = prod % p_den
			hi = lo if rem == 0 else lo + 1
		} else {
			at = f64(n - 1) * p
			lo, hi = int(math.floor(at)), int(math.ceil(at))
		}
		a, aok := select_nth_f64_non_nan(&run.ec, xs, lo)
		if !aok { return query.ABSENT, run.ec.end }
		if lo == hi { return query.double_value(a), .Done }
		b := xs[lo + 1]
		for x, bi in xs[lo + 2:] {
			if (bi & 1023) == 1023 && !tick_step(&run.ec) { return query.ABSENT, run.ec.end }
			if x < b { b = x }
		}
		return query.double_value(query.quantile_lerp_f64(a, b, rem, p_den, exact_dec, at - f64(lo))), .Done
	}
	n := len(ms.exact)
	if n == 0 { return query.NULL, .Done }
	arr, ast := query.make_array(h, n)
	if ast != .Ok { return query.ABSENT, map_heap_end(h) }
	defer query.release(h, arr)
	for v in ms.exact {
		if query.append_owned(h, &arr, query.retain(v)) != .Ok { return query.ABSENT, map_heap_end(h) }
	}
	qv, qst := query.quantile(h, arr, query.double_value(p))
	if qst != .Ok { return query.ABSENT, map_heap_end(h) }
	return qv, .Done
}

@(private = "file")
finalize_median_acc :: #force_no_inline proc(run: ^Run, acc: ^Agg_Acc) -> (val: query.Value, end: query.Run_End) {
	h := run.h
	ms := acc.med
	if !acc.has_val || ms == nil {
		return query.NULL, .Done
	}
	if !ms.use_exact {
		xs := ms.f64s[:]
		n := len(xs)
		if n == 0 {
			return query.NULL, .Done
		}
		// Partition any NaNs to the front once so inner introselect uses branchless `<`/`>`.
		nan_n := 0
		if ms.has_nan {
			for i in 0 ..< n {
				if math.is_nan(xs[i]) {
					xs[nan_n], xs[i] = xs[i], xs[nan_n]
					nan_n += 1
				}
			}
		}
		lo := (n - 1) / 2
		if lo < nan_n {
			return query.double_value(math.nan_f64()), .Done
		}
		fin := xs[nan_n:]
		fin_lo := lo - nan_n
		a, aok := select_nth_f64_non_nan(&run.ec, fin, fin_lo)
		if !aok {
			return query.ABSENT, run.ec.end
		}
		if n & 1 == 1 {
			if !ms.not_int {
				return query.int_value(i64(a)), .Done
			}
			return query.double_value(a), .Done
		}
		b := fin[fin_lo + 1]
		for x, bi in fin[fin_lo + 2:] {
			if (bi & 1023) == 1023 && !tick_step(&run.ec) {
				return query.ABSENT, run.ec.end
			}
			if x < b {
				b = x
			}
		}
		if !ms.not_int {
			// Both operands are exact integers in [-2^53, 2^53], so `i64(a) + i64(b)` cannot overflow.
			sum := i64(a) + i64(b)
			if (sum & 1) == 0 {
				return query.int_value(sum / 2), .Done
			}
			return query.double_value(f64(sum) * 0.5), .Done
		}
		return query.double_value(f64_midpoint(a, b)), .Done
	}
	n := len(ms.exact)
	if n == 0 {
		return query.NULL, .Done
	}
	lo := (n - 1) / 2
	if !select_nth_val(&run.ec, h, ms.exact[:], lo) {
		return query.ABSENT, run.ec.end
	}
	a := ms.exact[lo]
	if n & 1 == 1 {
		if ms.not_int && a.kind == .Int && a.i >= -MAX_SAFE_F64_INT && a.i <= MAX_SAFE_F64_INT {
			return query.double_value(f64(a.i)), .Done
		}
		return query.retain(a), .Done
	}
	b := ms.exact[lo + 1]
	for x, bi in ms.exact[lo + 2:] {
		if (bi & 1023) == 1023 && !tick_step(&run.ec) {
			return query.ABSENT, run.ec.end
		}
		if query.compare_numbers(h, x, b) < 0 {
			b = x
		}
	}
	if a.kind == .Double || b.kind == .Double {
		return query.double_value(f64_midpoint(query.as_f64(a), query.as_f64(b))), .Done
	}
	sum_v, sst := query.num_add(h, a, b)
	if sst != .Ok {
		return query.ABSENT, map_heap_end(h)
	}
	defer query.release(h, sum_v)
	mid_v, dst := query.num_div(h, sum_v, query.int_value(2))
	if dst != .Ok {
		return query.ABSENT, map_heap_end(h)
	}
	if ms.not_int && mid_v.kind == .Int && mid_v.i >= -MAX_SAFE_F64_INT && mid_v.i <= MAX_SAFE_F64_INT {
		return query.double_value(f64(mid_v.i)), .Done
	}
	return mid_v, .Done
}

@(private)
finalize_groups_and_emit :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	gt: ^Group_Table,
	emit: query.Emit_Proc,
	data: rawptr,
) -> query.Run_End {
	h := run.h
	// SQL rule: ungrouped aggregate or `HAVING` without `GROUP BY` on 0 rows evaluates 1 implicit group.
	if len(s.group_by) == 0 && (len(s.aggregates) > 0 || s.having != nil) && len(gt.entries) == 0 {
		empty_entry, eend := make_group_entry(h, s, 0, nil, nil)
		if eend != .Done {
			if eend == .Exceeded {
				run.err_msg = "memory budget exceeded"
			}
			return eend
		}
		if _, aerr := append(&gt.entries, empty_entry); aerr != nil {
			destroy_one_group_entry(h, &empty_entry)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}

	if s.has_windows {
		alloc := query.heap_allocator(h)
		win_inputs, wi_err := make([dynamic]Win_Row_Input, 0, len(gt.entries), alloc)
		if wi_err != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		defer {
			for wi in win_inputs {
				for av in wi.agg_vals { query.release(h, av) }
				delete(wi.agg_vals, alloc)
			}
			delete(win_inputs)
		}
		for &entry in gt.entries {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			aggs_copy: []query.Value
			if len(entry.aggs) > 0 {
				ac, aerr := make([]query.Value, len(entry.aggs), alloc)
				if aerr != nil {
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
				aggs_copy = ac
			}
			for &acc, ai in entry.aggs {
				av, aend := finalize_agg_acc(run, &acc)
				if aend != .Done {
					for j in 0 ..< ai { query.release(h, aggs_copy[j]) }
					delete(aggs_copy, alloc)
					return aend
				}
				aggs_copy[ai] = av
			}
			if s.having != nil {
				sel_vals := run.select_scratch
				for i in 0 ..< len(sel_vals) { sel_vals[i] = query.ABSENT }
				defer for i in 0 ..< len(sel_vals) {
					query.release(h, sel_vals[i])
					sel_vals[i] = query.ABSENT
				}
				run.ec.rows = entry.sample_rows
				run.ec.agg_vals = aggs_copy
				run.ec.select_vals = sel_vals
				run.ec.select_stmt = s
				tb, hok := eval_predicate(&run.ec, s.having)
				run.ec.select_stmt = nil
				if !hok {
					for av in aggs_copy { query.release(h, av) }
					delete(aggs_copy, alloc)
					return run.ec.end
				}
				if tb != .True {
					for av in aggs_copy { query.release(h, av) }
					delete(aggs_copy, alloc)
					continue
				}
			}
			if _, aerr := append(&win_inputs, Win_Row_Input{tuple = entry.sample_rows, agg_vals = aggs_copy}); aerr != nil {
				for av in aggs_copy { query.release(h, av) }
				delete(aggs_copy, alloc)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		return emit_windowed_rows(run, s, win_inputs[:], emit, data)
	}

	need_buffer := s.is_distinct || len(s.order_by) > 0
	out_buf: [dynamic]Output_Row
	out_buf.allocator = query.heap_allocator(h)
	defer {
		for &r in out_buf {
			query.release(h, r.val)
			for k in r.keys { query.release(h, k) }
			delete(r.keys, query.heap_allocator(h))
		}
		delete(out_buf)
	}

	emitted_idx := i64(0)
	matched_idx := i64(0)

	for &entry in gt.entries {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		for &acc, ai in entry.aggs {
			av, aend := finalize_agg_acc(run, &acc)
			if aend != .Done {
				for j in 0 ..< ai { query.release(h, run.agg_scratch[j]) }
				return aend
			}
			run.agg_scratch[ai] = av
		}
		defer for ai in 0 ..< len(entry.aggs) {
			query.release(h, run.agg_scratch[ai])
			run.agg_scratch[ai] = query.ABSENT
		}

		sel_vals := run.select_scratch
		for i in 0 ..< len(sel_vals) {
			sel_vals[i] = query.ABSENT
		}
		defer for i in 0 ..< len(sel_vals) {
			query.release(h, sel_vals[i])
			sel_vals[i] = query.ABSENT
		}

		// Evaluate HAVING BEFORE SELECT; `eval_path` lazily evaluates and memoizes referenced SELECT aliases on demand.
		if s.having != nil {
			run.ec.rows = entry.sample_rows
			run.ec.agg_vals = run.agg_scratch[:len(entry.aggs)]
			run.ec.select_vals = sel_vals
			run.ec.select_stmt = s
			tb, hok := eval_predicate(&run.ec, s.having)
			run.ec.select_stmt = nil
			if !hok {
				return run.ec.end
			}
			if tb != .True {
				continue
			}
		}

		out_val, bok := build_select_row(run, s, entry.sample_rows, run.agg_scratch[:len(entry.aggs)], sel_vals)
		if !bok {
			return run.ec.end
		}

		if !need_buffer {
			if s.has_limit && run.eff_limit == 0 {
				query.release(h, out_val)
				return .Done
			}
			cur_m := matched_idx
			matched_idx += 1
			if s.has_offset && cur_m < run.eff_offset {
				query.release(h, out_val)
				continue
			}
			if end := emit_checked(run, out_val, emit, data); end != .Done {
				return end
			}
			emitted_idx += 1
			if s.has_limit && emitted_idx >= run.eff_limit {
				return .Done
			}
			continue
		}

		keys, kok := eval_order_keys(run, s, entry.sample_rows, run.agg_scratch[:len(entry.aggs)], sel_vals)
		if !kok {
			query.release(h, out_val)
			return run.ec.end
		}
		if _, aerr := append(&out_buf, Output_Row{val = out_val, keys = keys, orig_idx = len(out_buf)}); aerr != nil {
			query.release(h, out_val)
			for k in keys { query.release(h, k) }
			delete(keys, query.heap_allocator(h))
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
	}

	if !need_buffer {
		return .Done
	}
	return finalize_output_rows(run, s, &out_buf, emit, data)
}
