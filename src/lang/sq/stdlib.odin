package sq

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/peg"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Shared sq stdlib: every builtin dispatches to `src/lib/query` primitives with sq's
// absent/null, exact-integer, Neumaier summation, and view-preserving rules.

// ---------------------------------------------------------------------------
// Common argument helpers
// ---------------------------------------------------------------------------

@(private)
req_present :: proc(ctx: ^Eval_Ctx, v: query.Value, what: string) -> query.Status {
	if v.kind == .Absent {
		return ctx_raise(ctx, "absent is not allowed for ", what)
	}
	return .Ok
}

@(private)
req_text :: proc(ctx: ^Eval_Ctx, v: query.Value, what: string) -> (string, query.Status) {
	if v.kind == .Absent { return "", ctx_raise(ctx, "absent is not allowed for ", what) }
	if query.type_of(v) != .String {
		return "", ctx_raise(ctx, what, " must be a string, got ", type_name_of(ctx, v))
	}
	return query.text_of(v), .Ok
}

@(private)
req_number :: proc(ctx: ^Eval_Ctx, v: query.Value, what: string) -> query.Status {
	if v.kind == .Absent { return ctx_raise(ctx, "absent is not allowed for ", what) }
	if !query.is_number(v) {
		return ctx_raise(ctx, what, " must be a number, got ", type_name_of(ctx, v))
	}
	return .Ok
}

@(private)
req_integer_arg :: proc(ctx: ^Eval_Ctx, v: query.Value, what: string) -> (i64, query.Status) {
	if v.kind == .Absent { return 0, ctx_raise(ctx, "absent is not allowed for ", what) }
	if query.type_of(v) == .Null || !query.is_number(v) || query.is_nan_value(v) || !query.is_integer(v) {
		return 0, ctx_raise(ctx, what, " must be an integer")
	}
	if i, ok := query.as_i64(v); ok { return i, .Ok }
	if query.compare_numbers(ctx.h, v, query.int_value(0)) < 0 { return min(i64), .Ok }
	return max(i64), .Ok
}

@(private = "file")
sq_series_tick :: proc(raw: rawptr) -> bool {
	return ctx_step((^Eval_Ctx)(raw)) == .Ok
}

@(private = "file")
series_tick :: #force_inline proc(ctx: ^Eval_Ctx) -> (query.Series_Tick, rawptr) {
	if ctx.steps != nil && ctx.steps.active {
		return sq_series_tick, ctx
	}
	return nil, nil
}

@(private = "file")
row_id_keys :: proc(ctx: ^Eval_Ctx, v: query.Value, what: string) -> (ids: query.Value, owned: bool, status: query.Status) {
	if st := req_present(ctx, v, what); st != .Ok {
		return query.ABSENT, false, st
	}
	if query.type_of(v) == .String {
		arr := query.make_array(ctx.h, 1) or_return
		if ast := query.append_owned(ctx.h, &arr, query.retain(v)); ast != .Ok {
			query.release(ctx.h, arr)
			return query.ABSENT, false, ast
		}
		return arr, true, .Ok
	}
	if query.type_of(v) != .Array {
		return query.ABSENT, false, ctx_raise(ctx, what, " must be a string or array of strings")
	}
	return v, false, .Ok
}

@(private)
req_array :: proc(ctx: ^Eval_Ctx, v: query.Value, what: string) -> query.Status {
	if v.kind == .Absent { return ctx_raise(ctx, "absent is not allowed for ", what) }
	if query.type_of(v) != .Array {
		return ctx_raise(ctx, what, " requires an array or sequence, got ", type_name_of(ctx, v))
	}
	return .Ok
}

@(private)
aggregate_array_builtin :: proc(ctx: ^Eval_Ctx, arr: query.Value, op: Agg_Op, what: string) -> (res: query.Value, status: query.Status) {
	h := ctx.h
	if st := req_array(ctx, arr, what); st != .Ok { return query.ABSENT, st }
	acc: Alg_State
	alg_acc_init(&acc, op)
	defer if acc.has_value { query.release(h, acc.best); acc.has_value = false }
	c, cst := query.cursor_open(h, arr)
	if cst != .Ok { return query.NULL, cst }
	defer query.cursor_close(&c)
	for {
		if sst := ctx_step(ctx); sst != .Ok { return query.NULL, sst }
		k, x, more, nst := query.cursor_next(h, &c)
		query.release(h, k)
		if nst != .Ok {
			query.release(h, x)
			return query.NULL, nst
		}
		if !more { break }
		ust := alg_acc_update(ctx, &acc, x)
		query.release(h, x)
		if ust != .Ok { return query.NULL, ust }
	}
	return alg_acc_value(ctx, &acc)
}

// ---------------------------------------------------------------------------
// Builtin dispatch
// ---------------------------------------------------------------------------

@(private)
builtin_dispatch :: proc(ctx: ^Eval_Ctx, id: Builtin_Id, args: []query.Value) -> (query.Value, query.Status) {
	h := ctx.h
	#partial switch id {
	case .Trim, .Ltrim, .Rtrim:
		_, st := req_text(ctx, args[0], "trim")
		if st != .Ok { return query.ABSENT, st }
		left := id != .Rtrim
		right := id != .Ltrim
		if len(args) >= 2 {
			cs, cst := req_text(ctx, args[1], "trim characters")
			if cst != .Ok { return query.ABSENT, cst }
			return trim_with_chars(ctx, args[0], cs, left, right)
		}
		return query.text_trim(h, args[0], left, right)
	case .Lower, .Upper:
		s, st := req_text(ctx, args[0], "case conversion")
		if st != .Ok { return query.ABSENT, st }
		_ = s
		return query.ascii_case(h, args[0], id == .Upper)
	case .Split:
		s, st := req_text(ctx, args[0], "split input")
		if st != .Ok { return query.ABSENT, st }
		sep, sst := req_text(ctx, args[1], "split separator")
		if sst != .Ok { return query.ABSENT, sst }
		if step_st := ctx_step(ctx); step_st != .Ok { return query.NULL, step_st }
		max_splits := -1
		if len(args) >= 3 {
			limit, lst := req_integer_arg(ctx, args[2], "split limit")
			if lst != .Ok { return query.NULL, lst }
			max_splits = 0 if limit <= 0 else int(min(limit, i64(max(int))))
		}
		if max_splits == 0 || (len(s) == 0 && len(sep) != 0) {
			arr, ast := query.make_array(h, 1)
			if ast != .Ok { return query.NULL, ast }
			if ap := query.append_owned(h, &arr, query.retain(args[0])); ap != .Ok {
				query.release(h, arr)
				return query.NULL, ap
			}
			return arr, .Ok
		}
		return query.text_split(h, args[0], sep, max_splits)
	case .Str_Join:
		if st := req_array(ctx, args[0], "str_join"); st != .Ok { return query.ABSENT, st }
		sep := ""
		if len(args) >= 2 {
			ss, sst := req_text(ctx, args[1], "str_join separator")
			if sst != .Ok { return query.ABSENT, sst }
			sep = ss
		}
		return str_join_value(ctx, args[0], sep)
	case .Replace:
		if _, st := req_text(ctx, args[0], "replace input"); st != .Ok { return query.ABSENT, st }
		old, ost := req_text(ctx, args[1], "replace old text")
		if ost != .Ok { return query.ABSENT, ost }
		repl, rst := req_text(ctx, args[2], "replace new text")
		if rst != .Ok { return query.ABSENT, rst }
		limit := -1
		if len(args) == 4 {
			count, cst := req_integer_arg(ctx, args[3], "replace count")
			if cst != .Ok { return query.NULL, cst }
			limit = 0 if count <= 0 else int(min(count, i64(max(int))))
		}
		return query.replace_literal(h, args[0], old, repl, limit)
	case .Starts_With, .Ends_With:
		s, st := req_text(ctx, args[0], "prefix/suffix input")
		if st != .Ok { return query.ABSENT, st }
		aff, ast := req_text(ctx, args[1], "prefix/suffix")
		if ast != .Ok { return query.ABSENT, ast }
		if len(aff) > len(s) { return query.FALSE, .Ok }
		ok := s[:len(aff)] == aff if id == .Starts_With else s[len(s) - len(aff):] == aff
		return query.bool_value(ok), .Ok
	case .Substr:
		s, st := req_text(ctx, args[0], "substr input")
		if st != .Ok { return query.ABSENT, st }
		start, sst := req_integer_arg(ctx, args[1], "substr start")
		if sst != .Ok { return query.NULL, sst }
		n := query.codepoint_count_of(args[0])
		n64 := i64(n)
		lo := int(clamp(start, -n64, n64))
		if lo < 0 { lo = n + lo }
		lo = clamp(lo, 0, n)
		hi := n
		if len(args) >= 3 {
			l, lst := req_integer_arg(ctx, args[2], "substr length")
			if lst != .Ok { return query.NULL, lst }
			if l < 0 {
				return query.text_borrowed(""), .Ok
			}
			l_clamped := clamp(l, 0, n64)
			hi = lo + int(min(l_clamped, n64 - i64(lo)))
		}
		_ = s
		return query.text_slice(h, args[0], lo, hi)
	case .Clean_Whitespace:
		if _, st := req_text(ctx, args[0], "clean_whitespace input"); st != .Ok { return query.ABSENT, st }
		return query.clean_whitespace(h, args[0])
	case .Pad_Left, .Pad_Right:
		if _, st := req_text(ctx, args[0], "pad input"); st != .Ok { return query.ABSENT, st }
		width, wst := req_integer_arg(ctx, args[1], "pad width")
		if wst != .Ok { return query.NULL, wst }
		if width < 0 { return query.NULL, ctx_raise(ctx, "pad width must be non-negative") }
		pad := " "
		if len(args) >= 3 {
			ps, pst := req_text(ctx, args[2], "pad fill")
			if pst != .Ok { return query.ABSENT, pst }
			pad = ps
		}
		return query.pad_string(h, args[0], int(min(width, i64(max(int)))), pad, id == .Pad_Left)
	case .To_Snake, .To_Camel, .To_Kebab, .To_Pascal:
		s, st := req_text(ctx, args[0], "case conversion")
		if st != .Ok { return query.ABSENT, st }
		style: query.Case_Style = .Snake
		#partial switch id {
		case .To_Snake:  style = .Snake
		case .To_Camel:  style = .Camel
		case .To_Kebab:  style = .Kebab
		case .To_Pascal: style = .Pascal
		case:
		}
		return query.convert_case(h, s, style)
	case .Graphemes:
		s, st := req_text(ctx, args[0], "graphemes input")
		if st != .Ok { return query.ABSENT, st }
		v, ok := query.grapheme_split(h, s)
		if !ok { return query.NULL, .Error }
		return v, .Ok
	case .Grapheme_Length:
		s, st := req_text(ctx, args[0], "grapheme_length input")
		if st != .Ok { return query.ABSENT, st }
		return query.int_value(i64(query.grapheme_count(s))), .Ok
	case .Grapheme_Slice:
		s, st := req_text(ctx, args[0], "grapheme_slice input")
		if st != .Ok { return query.ABSENT, st }
		lo64, lst := req_integer_arg(ctx, args[1], "grapheme_slice start")
		if lst != .Ok { return query.NULL, lst }
		lo := int(clamp(lo64, i64(min(int)), i64(max(int))))
		hi := max(int)
		if len(args) >= 3 {
			hi64, hst := req_integer_arg(ctx, args[2], "grapheme_slice end")
			if hst != .Ok { return query.NULL, hst }
			hi = int(clamp(hi64, i64(min(int)), i64(max(int))))
		}
		sub := query.grapheme_slice(s, lo, hi)
		if len(sub) == len(s) { return query.retain(args[0]), .Ok }
		return query.text_value(h, sub)
	case .Byte_Length:
		if args[0].kind == .Absent { return query.ABSENT, ctx_raise(ctx, "byte_length requires a string or bytes") }
		t := query.type_of(args[0])
		if t == .String { return query.int_value(i64(len(query.text_of(args[0])))), .Ok }
		if t == .Bytes { return query.int_value(i64(len(query.bytes_of(args[0])))), .Ok }
		return query.NULL, ctx_raise(ctx, "byte_length requires a string or bytes")
	case .Codepoint_Length:
		if _, st := req_text(ctx, args[0], "codepoint_length input"); st != .Ok { return query.ABSENT, st }
		return query.int_value(i64(query.codepoint_count_of(args[0]))), .Ok
	case .Keys:
		if args[0].kind == .Absent { return query.ABSENT, ctx_raise(ctx, "keys requires an object or array") }
		t := query.type_of(args[0])
		if t != .Object && t != .Array {
			return query.NULL, ctx_raise(ctx, "keys requires an object or array")
		}
		return query.keys_of(h, args[0], true)
	case .Values:
		if args[0].kind == .Absent { return query.ABSENT, ctx_raise(ctx, "values requires an object or array") }
		return query.values_of(h, args[0], ctx.steps)
	case .Members:
		if args[0].kind == .Absent { return query.ABSENT, ctx_raise(ctx, "members requires an object") }
		return query.entries_array(h, args[0], ctx.steps)
	case .Has:
		return has_builtin(ctx, args[0], args[1])
	case .Type_Of:
		return query.text_borrowed(type_name_of(ctx, args[0])), .Ok
	case .Present:
		return query.bool_value(args[0].kind != .Absent), .Ok
	case .Entry_Count:
		if args[0].kind == .Absent { return query.ABSENT, ctx_raise(ctx, "entry_count requires an object") }
		if query.type_of(args[0]) != .Object {
			return query.NULL, ctx_raise(ctx, "entry_count requires an object, got ", type_name_of(ctx, args[0]))
		}
		return query.int_value(i64(query.length_of(h, args[0]))), .Ok
	case .Is_Empty:
		return is_empty_value(ctx, args[0])
	case .Nullif:
		eq, est := key_equal(ctx, args[0], args[1])
		if est != .Ok { return query.NULL, est }
		if eq { return query.NULL, .Ok }
		return query.retain(args[0]), .Ok
	case .Distinct, .Union, .Intersect, .Except:
		what := "distinct" if id == .Distinct else "set operation"
		if st := req_array(ctx, args[0], what); st != .Ok { return query.ABSENT, st }
		b := query.ABSENT
		if id != .Distinct {
			if st := req_array(ctx, args[1], what); st != .Ok { return query.ABSENT, st }
			b = args[1]
		}
		op: query.Set_Op = .Distinct if id == .Distinct else (.Union if id == .Union else (.Intersect if id == .Intersect else .Except))
		return query.set_ordered(h, args[0], b, op, SQ_KEY_MODE, ctx.steps)
	case .Sort:
		return sort_builtin(ctx, args)
	case .Reverse:
		if st := req_array(ctx, args[0], "reverse"); st != .Ok { return query.ABSENT, st }
		return query.array_reverse(h, args[0], ctx.steps)
	case .Flatten:
		if st := req_array(ctx, args[0], "flatten"); st != .Ok { return query.ABSENT, st }
		depth := 1
		if len(args) >= 2 {
			d, dst := req_integer_arg(ctx, args[1], "flatten depth")
			if dst != .Ok { return query.NULL, dst }
			depth = int(clamp(d, i64(min(int)), i64(max(int))))
		}
		return query.flatten(h, args[0], depth)
	case .Chunk:
		if st := req_array(ctx, args[0], "chunk input"); st != .Ok { return query.ABSENT, st }
		w, wst := req_integer_arg(ctx, args[1], "chunk width")
		if wst != .Ok { return query.NULL, wst }
		if w < 1 { return query.NULL, ctx_raise(ctx, "chunk width must be positive") }
		return query.chunk(h, args[0], int(min(w, i64(max(int)))))
	case .Deep_Merge:
		if query.type_of(args[0]) != .Object || query.type_of(args[1]) != .Object {
			return query.NULL, query.fail(h, .Types, .Merge, args[0], args[1])
		}
		return query.object_merge(h, args[0], args[1], deep = true)
	case .Flatten_Keys, .Unflatten_Keys:
		sep := "."
		if len(args) >= 2 {
			ss, sst := req_text(ctx, args[1], "flatten_keys separator" if id == .Flatten_Keys else "unflatten_keys separator")
			if sst != .Ok { return query.ABSENT, sst }
			sep = ss
		}
		if id == .Flatten_Keys { return query.flatten_keys(h, args[0], sep) }
		return query.unflatten_keys(h, args[0], sep)
	case .Rename_Keys:
		return query.rename_object(h, args[0], args[1])
	case .Prune_Nulls:
		if st := req_present(ctx, args[0], "prune_nulls"); st != .Ok { return query.ABSENT, st }
		return query.prune_nulls(h, args[0])
	case .Prune:
		if st := req_present(ctx, args[0], "prune"); st != .Ok { return query.ABSENT, st }
		return query.prune(h, args[0])
	case .Dedup:
		if st := req_array(ctx, args[0], "dedup"); st != .Ok { return query.ABSENT, st }
		return query.dedup(h, args[0])
	case .Merge_Patch:
		if st := req_present(ctx, args[0], "merge_patch target"); st != .Ok { return query.ABSENT, st }
		if st := req_present(ctx, args[1], "merge_patch patch"); st != .Ok { return query.ABSENT, st }
		return query.apply_merge_patch(h, args[0], args[1])
	case .Unnest:
		if st := req_present(ctx, args[0], "unnest"); st != .Ok { return query.ABSENT, st }
		field, fst := req_text(ctx, args[1], "unnest field")
		if fst != .Ok { return query.ABSENT, fst }
		return query.unnest(h, args[0], field)
	case .Unsparsify:
		if st := req_array(ctx, args[0], "unsparsify"); st != .Ok { return query.ABSENT, st }
		def_val := query.NULL
		if len(args) >= 2 {
			if st := req_present(ctx, args[1], "unsparsify default"); st != .Ok { return query.ABSENT, st }
			def_val = args[1]
		}
		return query.unsparsify(h, args[0], def_val)
	case .Pivot:
		if st := req_array(ctx, args[0], "pivot"); st != .Ok { return query.ABSENT, st }
		ids, owned, ist := row_id_keys(ctx, args[1], "pivot row_key")
		if ist != .Ok { return query.ABSENT, ist }
		defer if owned { query.release(h, ids) }
		if _, st := req_text(ctx, args[2], "pivot col_key"); st != .Ok { return query.ABSENT, st }
		if _, st := req_text(ctx, args[3], "pivot val_key"); st != .Ok { return query.ABSENT, st }
		return query.pivot(h, args[0], ids, args[2], args[3])
	case .Melt:
		if st := req_array(ctx, args[0], "melt"); st != .Ok { return query.ABSENT, st }
		ids, owned, ist := row_id_keys(ctx, args[1], "melt id_keys")
		if ist != .Ok { return query.ABSENT, ist }
		defer if owned { query.release(h, ids) }
		var_v := query.text_borrowed("variable")
		val_v := query.text_borrowed("value")
		if len(args) >= 3 {
			if _, st := req_text(ctx, args[2], "melt variable name"); st != .Ok { return query.ABSENT, st }
			var_v = args[2]
		}
		if len(args) >= 4 {
			if _, st := req_text(ctx, args[3], "melt value name"); st != .Ok { return query.ABSENT, st }
			val_v = args[3]
		}
		return query.melt(h, args[0], ids, var_v, val_v)
	case .Cumsum, .Cummin, .Cummax, .Deltas, .Pct_Change:
		if st := req_array(ctx, args[0], "series scan"); st != .Ok { return query.ABSENT, st }
		tick, tick_data := series_tick(ctx)
		#partial switch id {
		case .Cumsum:     return query.cumsum(h, args[0], tick, tick_data)
		case .Cummin:     return query.cummin(h, args[0], tick, tick_data)
		case .Cummax:     return query.cummax(h, args[0], tick, tick_data)
		case .Deltas:     return query.deltas(h, args[0], tick, tick_data)
		case .Pct_Change: return query.pct_change(h, args[0], tick, tick_data)
		case:
		}
		return query.NULL, .Ok
	case .Moving_Avg, .Windows:
		what := "moving_avg" if id == .Moving_Avg else "windows"
		if st := req_array(ctx, args[0], what); st != .Ok { return query.ABSENT, st }
		w, wst := req_integer_arg(ctx, args[1], "moving_avg window" if id == .Moving_Avg else "windows size")
		if wst != .Ok { return query.NULL, wst }
		if w < 1 { return query.NULL, ctx_raise(ctx, what, " size must be positive") }
		tick, tick_data := series_tick(ctx)
		width := int(min(w, i64(max(int))))
		if id == .Moving_Avg { return query.moving_avg(h, args[0], width, tick, tick_data) }
		return query.windows(h, args[0], width, tick, tick_data)
	case .Fill_Forward, .Fill_Backward:
		if st := req_array(ctx, args[0], "fill_forward" if id == .Fill_Forward else "fill_backward"); st != .Ok { return query.ABSENT, st }
		return query.fill_missing(h, args[0], backward = id == .Fill_Backward)
	case .Count:
		if st := req_array(ctx, args[0], "count"); st != .Ok { return query.ABSENT, st }
		return query.int_value(i64(query.length_of(h, args[0]))), .Ok
	case .Sum, .Avg:
		return aggregate_array_builtin(ctx, args[0], .Sum if id == .Sum else .Avg, "sum/avg")
	case .Min, .Max:
		return aggregate_array_builtin(ctx, args[0], .Min if id == .Min else .Max, "min/max")
	case .First, .Last:
		return aggregate_array_builtin(ctx, args[0], .First if id == .First else .Last, "first/last")
	case .Collect:
		if st := req_array(ctx, args[0], "array operation"); st != .Ok { return query.NULL, st }
		return query.values_of(h, args[0], ctx.steps)
	case .Any, .All:
		return aggregate_array_builtin(ctx, args[0], .Any if id == .Any else .All, "any/all")
	case .Percentile:
		if st := req_array(ctx, args[0], "percentile"); st != .Ok { return query.ABSENT, st }
		if !query.is_number(args[1]) || query.is_nan_value(args[1]) {
			return query.NULL, ctx_raise(ctx, "percentile quantile p must be in [0, 1]")
		}
		if p := query.as_f64(args[1]); p < 0 || p > 1 {
			return query.NULL, ctx_raise(ctx, "percentile quantile p must be in [0, 1]")
		}
		nums, nst := query.numbers_in(h, args[0], skip_nulls = true)
		if nst != .Ok { return query.NULL, nst }
		defer query.release(h, nums)
		if query.length_of(h, nums) == 0 { return query.NULL, .Ok }
		return query.quantile(h, nums, args[1])
	case .Median, .Variance, .Stddev, .Sample_Variance, .Sample_Stddev, .Iqr, .Mad:
		if st := req_array(ctx, args[0], "statistics"); st != .Ok { return query.ABSENT, st }
		nums, nst := query.numbers_in(h, args[0], skip_nulls = true)
		if nst != .Ok { return query.NULL, nst }
		defer query.release(h, nums)
		#partial switch id {
		case .Median:          return query.median(h, nums)
		case .Variance:        return query.variance(h, nums)
		case .Stddev:          return query.stddev(h, nums)
		case .Sample_Variance: return query.variance(h, nums, sample = true)
		case .Sample_Stddev:   return query.stddev(h, nums, sample = true)
		case .Iqr:             return query.iqr(h, nums)
		case .Mad:             return query.mad(h, nums)
		case:
		}
		return query.NULL, .Ok
	case .Mode:
		if st := req_array(ctx, args[0], "mode"); st != .Ok { return query.ABSENT, st }
		return query.mode(h, args[0])
	case .Corr, .Cov, .Linreg:
		if st := req_array(ctx, args[0], "bivariate statistics"); st != .Ok { return query.ABSENT, st }
		if st := req_array(ctx, args[1], "bivariate statistics"); st != .Ok { return query.ABSENT, st }
		op: query.Bivariate_Op = .Corr if id == .Corr else (.Cov if id == .Cov else .Linreg)
		return query.bivariate(h, args[0], args[1], op, skip_nulls = true)
	case .Zscore, .Minmax_Scale, .Fractions:
		if st := req_array(ctx, args[0], "scaling"); st != .Ok { return query.ABSENT, st }
		nums, nst := query.numbers_in(h, args[0], skip_nulls = true)
		if nst != .Ok { return query.NULL, nst }
		defer query.release(h, nums)
		op: query.Scale_Op = .Zscore if id == .Zscore else (.Minmax if id == .Minmax_Scale else .Fractions)
		return query.scale_array(h, nums, op)
	case .Frequency:
		if st := req_array(ctx, args[0], "frequency"); st != .Ok { return query.ABSENT, st }
		return query.frequency(h, args[0], query.JSON_ORDER)
	case .Histogram:
		if st := req_array(ctx, args[0], "histogram"); st != .Ok { return query.ABSENT, st }
		bins, bst := req_integer_arg(ctx, args[1], "histogram bins")
		if bst != .Ok { return query.NULL, bst }
		if bins < 1 { return query.NULL, ctx_raise(ctx, "histogram bins must be positive") }
		nums, nst := query.numbers_in(h, args[0], skip_nulls = true)
		if nst != .Ok { return query.NULL, nst }
		defer query.release(h, nums)
		return query.histogram(h, nums, int(min(bins, i64(max(int)))))
	case .Ewma:
		if st := req_array(ctx, args[0], "ewma"); st != .Ok { return query.ABSENT, st }
		nums, nst := query.numbers_in(h, args[0], skip_nulls = true)
		if nst != .Ok { return query.NULL, nst }
		defer query.release(h, nums)
		return query.ewma(h, nums, args[1])
	case .Summary:
		if st := req_array(ctx, args[0], "summary"); st != .Ok { return query.ABSENT, st }
		if query.length_of(h, args[0]) == 0 { return query.NULL, .Ok }
		return query.summary(h, args[0])
	case .Abs, .Floor, .Ceil, .Round, .Trunc, .Sqrt, .Pow, .Clamp, .Log, .Log10, .Log2, .Exp, .Sin, .Cos, .Tan:
		return math_builtin(ctx, id, args)
	case .To_String, .To_Int, .To_Float, .To_Number, .To_Bool, .To_Bytes, .To_Date, .To_Time, .To_Datetime:
		return conversion_strict(ctx, id, args[0])
	case .Try_String, .Try_Int, .Try_Float, .Try_Number, .Try_Bool, .Try_Bytes, .Try_Date, .Try_Time, .Try_Datetime:
		return conversion_try(ctx, id, args[0])
	case .To_Rfc3339:
		return query.to_rfc3339(h, args[0])
	case .From_Rfc3339:
		if _, st := req_text(ctx, args[0], "from_rfc3339 input"); st != .Ok { return query.ABSENT, st }
		return query.from_rfc3339(h, args[0])
	case .Date_Trunc, .Date_Part:
		if _, st := req_text(ctx, args[0], "date_trunc timestamp" if id == .Date_Trunc else "date_part timestamp"); st != .Ok { return query.ABSENT, st }
		unit, ust := req_text(ctx, args[1], "date_trunc unit" if id == .Date_Trunc else "date_part unit")
		if ust != .Ok { return query.ABSENT, ust }
		if id == .Date_Trunc { return query.date_trunc_utc(h, args[0], unit) }
		return query.date_part_utc(h, args[0], unit)
	case .Parse_Duration:
		if _, st := req_text(ctx, args[0], "parse_duration input"); st != .Ok { return query.ABSENT, st }
		return query.parse_duration(h, query.text_of(args[0]))
	case .Format_Duration:
		return query.format_duration(h, args[0])
	case .Md5, .Sha1, .Sha256, .Sha512:
		kind: query.Digest = .Md5 if id == .Md5 else (.Sha1 if id == .Sha1 else (.Sha256 if id == .Sha256 else .Sha512))
		return query.digest_value(h, args[0], kind)
	case .Crc32:
		s, st := input_text_or_bytes(ctx, args[0], "crc32")
		if st != .Ok { return query.NULL, st }
		return query.int_value(i64(query.crc32(s))), .Ok
	case .Hmac_Sha256, .Hmac_Sha512:
		return query.hmac_value(h, args[0], args[1], .Sha256 if id == .Hmac_Sha256 else .Sha512)
	case .Hex_Encode:
		s, st := input_text_or_bytes(ctx, args[0], "hex_encode")
		if st != .Ok { return query.ABSENT, st }
		return query.encode_hex(h, s)
	case .Hex_Decode:
		s, st := req_text(ctx, args[0], "hex_decode input")
		if st != .Ok { return query.ABSENT, st }
		v, ok, dst := query.decode_hex(h, s)
		if dst != .Ok { return query.NULL, dst }
		if !ok { return query.NULL, ctx_raise(ctx, "hex_decode: input is not valid hex") }
		return v, .Ok
	case .Base64_Encode, .Base64url_Encode:
		s, st := input_text_or_bytes(ctx, args[0], "base64 encode")
		if st != .Ok { return query.ABSENT, st }
		if id == .Base64_Encode { return query.encode_base(h, s, .Base64, true) }
		return query.encode_base(h, s, .Base64_Url, false)
	case .Base64_Decode, .Base64url_Decode:
		is_url := id == .Base64url_Decode
		s, st := req_text(ctx, args[0], "base64url_decode input" if is_url else "base64_decode input")
		if st != .Ok { return query.ABSENT, st }
		v, fault, dst := query.decode_base(h, s, .Base64_Url if is_url else .Base64)
		if dst != .Ok { return query.NULL, dst }
		if fault != .None { return query.NULL, ctx_raise(ctx, "base64url_decode: invalid base64 data" if is_url else "base64_decode: invalid base64 data") }
		return v, .Ok
	case .Base32_Encode, .Base58_Encode:
		is_58 := id == .Base58_Encode
		s, st := input_text_or_bytes(ctx, args[0], "base58_encode" if is_58 else "base32_encode")
		if st != .Ok { return query.ABSENT, st }
		if is_58 { return query.encode_base(h, s, .Base58, false) }
		return query.encode_base(h, s, .Base32, true)
	case .Base32_Decode, .Base58_Decode:
		is_58 := id == .Base58_Decode
		s, st := req_text(ctx, args[0], "base58_decode input" if is_58 else "base32_decode input")
		if st != .Ok { return query.ABSENT, st }
		v, fault, dst := query.decode_base(h, s, .Base58 if is_58 else .Base32)
		if dst != .Ok { return query.NULL, dst }
		if fault != .None { return query.NULL, ctx_raise(ctx, "base58_decode: invalid base58 data" if is_58 else "base32_decode: invalid base32 data") }
		return v, .Ok
	case .Uuid_V7:
		if len(args) >= 1 {
			ms, mst := req_integer_arg(ctx, args[0], "uuid_v7 timestamp")
			if mst != .Ok { return query.NULL, mst }
			v, ok, ust := query.uuid_v7(h, ctx.opts.host, ms, has_ms = true)
			if ust != .Ok { return query.NULL, ust }
			if !ok { return query.NULL, ctx_raise(ctx, "uuid_v7 requires host random hook") }
			return v, .Ok
		}
		v, ok, ust := query.uuid_v7(h, ctx.opts.host)
		if ust != .Ok { return query.NULL, ust }
		if !ok { return query.NULL, ctx_raise(ctx, "uuid_v7 requires host random and clock hooks") }
		return v, .Ok
	case .Uri_Encode:
		s, st := req_text(ctx, args[0], "uri_encode input")
		if st != .Ok { return query.ABSENT, st }
		return query.uri_encode(h, s)
	case .Uri_Decode:
		s, st := req_text(ctx, args[0], "uri_decode input")
		if st != .Ok { return query.ABSENT, st }
		v, ok, dst := query.uri_decode(h, s)
		if dst != .Ok { return query.NULL, dst }
		if !ok { return query.NULL, ctx_raise(ctx, "uri_decode: invalid percent-encoding") }
		return v, .Ok
	case .Html_Escape:
		s, st := req_text(ctx, args[0], "html_escape input")
		if st != .Ok { return query.ABSENT, st }
		return query.html_escape(h, s)
	case .Parse_Url:
		if _, st := req_text(ctx, args[0], "parse_url input"); st != .Ok { return query.ABSENT, st }
		return query.parse_url(h, args[0])
	case .Parse_Query_String:
		if _, st := req_text(ctx, args[0], "parse_query_string input"); st != .Ok { return query.ABSENT, st }
		return query.parse_query_string(h, args[0])
	case .Parse_Logfmt:
		if _, st := req_text(ctx, args[0], "parse_logfmt input"); st != .Ok { return query.ABSENT, st }
		return query.parse_logfmt(h, args[0])
	case .Numfmt:
		return query.number_format(h, args[0], args[1])
	case .Ip_Valid:
		return query.bool_value(query.ip_valid(args[0])), .Ok
	case .Ip_Class:
		if _, st := req_text(ctx, args[0], "ip_class input"); st != .Ok { return query.ABSENT, st }
		return query.ip_class(h, args[0])
	case .Ip_Canonical:
		if _, st := req_text(ctx, args[0], "ip_canonical input"); st != .Ok { return query.ABSENT, st }
		return query.ip_canonical(h, args[0])
	case .Ip_In_Cidr:
		if _, st := req_text(ctx, args[0], "ip_in_cidr address"); st != .Ok { return query.ABSENT, st }
		if _, st := req_text(ctx, args[1], "ip_in_cidr network"); st != .Ok { return query.ABSENT, st }
		in_net, ist := query.ip_in_cidr(h, args[0], args[1])
		if ist != .Ok { return query.NULL, ist }
		return query.bool_value(in_net), .Ok
	case .Infer_Type:
		return query.infer_type(h, args[0])
	case .Matches:
		return matches_builtin(ctx, args[0], args[1])
	case .Regex_Match, .Regex_Capture:
		return regex_first_builtin(ctx, args, id == .Regex_Match)
	case .Regex_Replace:
		return regex_replace_builtin(ctx, args, false)
	case .Regex_Replace_All:
		return regex_replace_builtin(ctx, args, true)
	case .Raw:
		return raw_builtin(ctx, args[0])
	case .Text:
		return text_builtin(ctx, args[0])
	case .Facts:
		return query.fact_entries(h, args[0], ctx.steps)
	case .Fact:
		name, st := req_text(ctx, args[1], "fact name")
		if st != .Ok { return query.ABSENT, st }
		if len(name) > 0 && name[0] == '@' { name = name[1:] }
		return sq_fact_read(ctx, args[0], name, false)
	case .Attr:
		name, st := req_text(ctx, args[1], "attribute name")
		if st != .Ok { return query.ABSENT, st }
		return sq_fact_read(ctx, args[0], name, true)
	case .Copy_Facts:
		if st := ctx_step(ctx); st != .Ok { return query.NULL, st }
		return query.fact_copy_all(h, args[0], args[1])
	case .Loc:
		x := args[0] if len(args) >= 1 else ctx.opts.input
		return loc_builtin(ctx, x)
	case .Source_Format:
		x := args[0] if len(args) >= 1 else ctx.opts.input
		return source_format_builtin(ctx, x)
	case .Plain:
		if args[0].kind == .Absent { return query.ABSENT, .Ok }
		return query.built_deep(h, args[0])
	case .Decode:
		return codec_builtin(ctx, args, true, false)
	case .Try_Decode:
		return codec_builtin(ctx, args, true, true)
	case .Encode:
		return codec_builtin(ctx, args, false, false)
	case .Parse:
		return parse_builtin(ctx, args, false)
	case .Try_Parse:
		return parse_builtin(ctx, args, true)
	case .Host_Input, .Host_Inputs, .Host_Args, .Host_Sources:
		return query.NULL, ctx_raise(ctx, "host bindings are not callable")
	case .Zip, .Search, .Css, .Xpath, .Jsonpath:
		return query.NULL, ctx_raise(ctx, "sequence builtin used as a single value")
	}
	return query.NULL, ctx_raise(ctx, "unknown builtin")
}

// ---------------------------------------------------------------------------
// String helpers
// ---------------------------------------------------------------------------

@(private)
trim_with_chars :: proc(ctx: ^Eval_Ctx, v: query.Value, chars: string, left, right: bool) -> (query.Value, query.Status) {
	if step_st := ctx_step(ctx); step_st != .Ok { return query.NULL, step_st }
	s := query.text_of(v)
	res := s
	if left { res = strings.trim_left(res, chars) }
	if right { res = strings.trim_right(res, chars) }
	if len(res) == len(s) { return query.retain(v), .Ok }
	return query.text_value(ctx.h, res)
}

@(private)
input_text_or_bytes :: proc(ctx: ^Eval_Ctx, v: query.Value, what: string) -> (string, query.Status) {
	if v.kind == .Absent { return "", ctx_raise(ctx, "absent is not allowed for ", what) }
	t := query.type_of(v)
	if t == .String { return query.text_of(v), .Ok }
	if t == .Bytes { return string(query.bytes_of(v)), .Ok }
	return "", ctx_raise(ctx, what, " requires a string or bytes")
}

@(private)
str_join_value :: proc(ctx: ^Eval_Ctx, arr: query.Value, sep: string) -> (query.Value, query.Status) {
	h := ctx.h
	alloc := query.heap_allocator(h)
	out, oerr := make([dynamic]u8, 0, 32, alloc)
	if oerr != nil { return query.NULL, query.fail_memory(h) }
	defer delete(out)
	c, cst := query.cursor_open(h, arr)
	if cst != .Ok { return query.NULL, cst }
	defer query.cursor_close(&c)
	first := true
	for {
		if sst := ctx_step(ctx); sst != .Ok { return query.NULL, sst }
		k, x, more, nst := query.cursor_next(h, &c)
		query.release(h, k)
		if nst != .Ok { query.release(h, x); return query.NULL, nst }
		if !more { break }
		t := query.type_of(x)
		if t == .Null || x.kind == .Absent {
			query.release(h, x)
			continue
		}
		if t == .Array || t == .Object {
			query.release(h, x)
			return query.NULL, ctx_raise(ctx, "str_join cannot join a container value")
		}
		if !first { if !append_text_raw(&out, sep) { query.release(h, x); return query.NULL, query.fail_memory(h) } }
		first = false
		ok, ts := scalar_text_to_buffer(ctx, &out, x)
		query.release(h, x)
		if ts != .Ok { return query.NULL, ts }
		if !ok { return query.NULL, ctx_raise(ctx, "str_join element cannot be converted to text") }
	}
	return query.text_value(h, string(out[:]))
}

// ---------------------------------------------------------------------------
// Collections / objects
// ---------------------------------------------------------------------------

@(private)
has_builtin :: proc(ctx: ^Eval_Ctx, base, key: query.Value) -> (query.Value, query.Status) {
	h := ctx.h
	if base.kind == .Absent { return query.FALSE, .Ok }
	bt := query.type_of(base)
	if bt == .Null { return query.FALSE, .Ok }
	if bt == .Object {
		if query.type_of(key) != .String { return query.FALSE, .Ok }
		return query.bool_value(query.has_member(h, base, query.text_of(key))), .Ok
	}
	if bt == .Array {
		if !query.is_number(key) || query.is_nan_value(key) { return query.FALSE, .Ok }
		i, ok := access_integer(ctx, key)
		return query.bool_value(ok && i >= 0 && i < query.length_of(h, base)), .Ok
	}
	return query.FALSE, ctx_raise(ctx, "has requires an object")
}

@(private)
is_empty_value :: proc(ctx: ^Eval_Ctx, v: query.Value) -> (query.Value, query.Status) {
	h := ctx.h
	if v.kind == .Absent { return query.TRUE, .Ok }
	#partial switch query.type_of(v) {
	case .Null: return query.TRUE, .Ok
	case .Array: return query.bool_value(query.length_of(h, v) == 0), .Ok
	case .Object: return query.bool_value(query.length_of(h, v) == 0), .Ok
	case .String: return query.bool_value(len(query.text_of(v)) == 0), .Ok
	case .Bytes: return query.bool_value(len(query.bytes_of(v)) == 0), .Ok
	case:
	}
	return query.FALSE, .Ok
}

@(private)
sort_builtin :: proc(ctx: ^Eval_Ctx, args: []query.Value) -> (query.Value, query.Status) {
	h := ctx.h
	if st := req_array(ctx, args[0], "sort"); st != .Ok { return query.ABSENT, st }
	desc := false
	if len(args) >= 2 {
		a := args[1]
		if query.type_of(a) == .String {
			s := query.text_of(a)
			if strings.equal_fold(s, "desc") || strings.equal_fold(s, "descending") { desc = true }
			else if strings.equal_fold(s, "asc") || strings.equal_fold(s, "ascending") { desc = false }
			else { return query.NULL, ctx_raise(ctx, "sort order must be 'asc' or 'desc'") }
		} else if a.kind == .Absent {
			return query.NULL, ctx_raise(ctx, "sort order cannot be absent")
		} else if t := query.type_of(a); t == .True {
			desc = true
		} else if t == .False {
			desc = false
		} else {
			return query.NULL, ctx_raise(ctx, "sort order must be a boolean or 'asc'/'desc'")
		}
	}
	out, ost := query.values_of(h, args[0], ctx.steps)
	if ost != .Ok { return query.NULL, ost }
	items := query.items_of(out)
	if len(items) < 2 { return out, .Ok }
	n_nullish := 0
	for x in items {
		if is_nullish(x) { n_nullish += 1 }
	}
	if n_nullish == 0 {
		if sst := query.sort_values(h, items, nil, SQ_VALUE_COLL, desc, nil, ctx.steps); sst != .Ok {
			query.release(h, out)
			return query.NULL, sst
		}
		return out, .Ok
	}
	// sq `sort` always places nullish values last (`.Absent` before `.Null`), in both asc and desc.
	alloc := query.heap_allocator(h)
	buf, berr := make([]query.Value, len(items), alloc)
	if berr != nil { query.release(h, out); return query.NULL, query.fail_memory(h) }
	defer delete(buf, alloc)
	n_non, n_abs := 0, 0
	for x in items {
		if !is_nullish(x) { buf[n_non] = x; n_non += 1 }
		else if x.kind == .Absent { n_abs += 1 }
	}
	abs_i, null_i := n_non, n_non + n_abs
	for x in items {
		if x.kind == .Absent { buf[abs_i] = x; abs_i += 1 }
		else if query.type_of(x) == .Null { buf[null_i] = x; null_i += 1 }
	}
	copy(items, buf)
	if sst := query.sort_values(h, items[:n_non], nil, SQ_VALUE_COLL, desc, nil, ctx.steps); sst != .Ok {
		query.release(h, out)
		return query.NULL, sst
	}
	return out, .Ok
}

// ---------------------------------------------------------------------------
// Math
// ---------------------------------------------------------------------------

@(private)
math_builtin :: proc(ctx: ^Eval_Ctx, id: Builtin_Id, args: []query.Value) -> (query.Value, query.Status) {
	h := ctx.h
	#partial switch id {
	case .Clamp:
		if st := req_number(ctx, args[0], "clamp value"); st != .Ok { return query.NULL, st }
		if st := req_number(ctx, args[1], "clamp lower bound"); st != .Ok { return query.NULL, st }
		if st := req_number(ctx, args[2], "clamp upper bound"); st != .Ok { return query.NULL, st }
		return query.num_clamp(h, args[0], args[1], args[2])
	case .Pow:
		if st := req_number(ctx, args[0], "pow base"); st != .Ok { return query.NULL, st }
		if st := req_number(ctx, args[1], "pow exponent"); st != .Ok { return query.NULL, st }
		return query.double_value(math.pow(query.as_f64(args[0]), query.as_f64(args[1]))), .Ok
	case .Round:
		if st := req_number(ctx, args[0], "round input"); st != .Ok { return query.NULL, st }
		digits: i64 = 0
		if len(args) >= 2 {
			d, dst := req_integer_arg(ctx, args[1], "round digits")
			if dst != .Ok { return query.NULL, dst }
			digits = d
		}
		return query.num_round(args[0], digits), .Ok
	case .Abs:
		if st := req_number(ctx, args[0], "abs"); st != .Ok { return query.NULL, st }
		return query.num_abs(h, args[0])
	case .Floor, .Ceil, .Trunc:
		if st := req_number(ctx, args[0], "rounding"); st != .Ok { return query.NULL, st }
		if query.is_integer(args[0]) && !query.is_nan_value(args[0]) { return query.retain(args[0]), .Ok }
		a := query.as_f64(args[0])
		r: f64
		#partial switch id {
		case .Floor: r = math.floor(a)
		case .Ceil:  r = math.ceil(a)
		case .Trunc: r = math.trunc(a)
		case:
		}
		return query.double_value(r), .Ok
	case .Sqrt, .Log, .Log10, .Log2, .Exp, .Sin, .Cos, .Tan:
		if st := req_number(ctx, args[0], "math function"); st != .Ok { return query.NULL, st }
		a := query.as_f64(args[0])
		r: f64
		#partial switch id {
		case .Sqrt:  r = math.sqrt(a)
		case .Log:   r = math.ln(a)
		case .Log10: r = math.log10(a)
		case .Log2:  r = math.log2(a)
		case .Exp:   r = math.exp(a)
		case .Sin:   r = math.sin(a)
		case .Cos:   r = math.cos(a)
		case .Tan:   r = math.tan(a)
		case:
		}
		return query.double_value(r), .Ok
	case:
	}
	return query.NULL, ctx_raise(ctx, "unknown math builtin")
}

// ---------------------------------------------------------------------------
// Conversions and temporal
// ---------------------------------------------------------------------------

@(private)
trim_ascii_ws :: proc(s: string) -> string {
	lo, hi := 0, len(s)
	for lo < hi && (s[lo] == ' ' || s[lo] == '\t' || s[lo] == '\r' || s[lo] == '\n' || s[lo] == '\f' || s[lo] == '\v') { lo += 1 }
	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t' || s[hi - 1] == '\r' || s[hi - 1] == '\n' || s[hi - 1] == '\f' || s[hi - 1] == '\v') { hi -= 1 }
	return s[lo:hi]
}

@(private = "file")
parse_number_text :: proc(ctx: ^Eval_Ctx, raw, label: string) -> (query.Value, query.Status) {
	s := trim_ascii_ws(raw)
	if is_named_nonfinite(s) { return query.NULL, ctx_raise(ctx, label, ": non-finite text is not accepted") }
	parse_s := s[1:] if len(s) > 1 && s[0] == '+' && s[1] != '+' && s[1] != '-' else s
	nv, ok, nst := query.parse_number(ctx.h, parse_s, false)
	if nst != .Ok { return query.NULL, nst }
	if !ok { return query.NULL, ctx_raise(ctx, label, ": invalid number text") }
	return nv, .Ok
}

@(private)
is_named_nonfinite :: proc(s: string) -> bool {
	return strings.equal_fold(s, "nan") || strings.equal_fold(s, "inf") ||
		strings.equal_fold(s, "infinity") || strings.equal_fold(s, "+inf") ||
		strings.equal_fold(s, "-inf") || strings.equal_fold(s, "+infinity") ||
		strings.equal_fold(s, "-infinity")
}

@(private)
conv_id_for_try :: proc(id: Builtin_Id) -> Builtin_Id {
	#partial switch id {
	case .Try_String:   return .To_String
	case .Try_Int:      return .To_Int
	case .Try_Float:    return .To_Float
	case .Try_Number:   return .To_Number
	case .Try_Bool:     return .To_Bool
	case .Try_Bytes:    return .To_Bytes
	case .Try_Date:     return .To_Date
	case .Try_Time:     return .To_Time
	case .Try_Datetime: return .To_Datetime
	case:
	}
	return .Invalid
}

@(private)
conversion_try :: proc(ctx: ^Eval_Ctx, id: Builtin_Id, v: query.Value) -> (query.Value, query.Status) {
	if v.kind == .Absent { return query.ABSENT, .Ok }
	res, st := conversion_strict(ctx, conv_id_for_try(id), v)
	if st == .Ok { return res, .Ok }
	if ctx.h.tainted { return query.ABSENT, .Error }
	kind := ctx.h.err.kind
	if kind == .Memory || kind == .Budget || kind == .Depth {
		return query.ABSENT, .Error
	}
	query.clear_error(ctx.h)
	return query.ABSENT, .Ok
}

@(private)
conversion_strict :: proc(ctx: ^Eval_Ctx, id: Builtin_Id, v: query.Value) -> (query.Value, query.Status) {
	h := ctx.h
	if v.kind == .Absent {
		return query.ABSENT, ctx_raise(ctx, "absent cannot be converted")
	}
	if is_pattern_marker(v) {
		return query.NULL, ctx_raise(ctx, "pattern values cannot be converted to string" if id == .To_String else "pattern values cannot be converted")
	}
	#partial switch id {
	case .To_String:
		t := query.type_of(v)
		if t == .String { return query.retain(v), .Ok }
		alloc := query.heap_allocator(h)
		out, oerr := make([dynamic]u8, 0, 32 if (t == .Array || t == .Object) else 24, alloc)
		if oerr != nil { return query.NULL, query.fail_memory(h) }
		defer delete(out)
		if t == .Array || t == .Object {
			if wst := query.write_json(h, &out, v, {}); wst != .Ok { return query.NULL, wst }
		} else {
			ok, ts := scalar_text_to_buffer(ctx, &out, v)
			if ts != .Ok { return query.NULL, ts }
			if !ok { return query.NULL, ctx_raise(ctx, "value cannot be converted to string") }
		}
		return query.text_value(h, string(out[:]))
	case .To_Int:
		if query.is_number(v) {
			if query.is_nan_value(v) {
				return query.NULL, ctx_raise(ctx, "to_int: NaN cannot be converted")
			}
			if _, exact := query.as_exact_i64(v); exact { return query.retain(v), .Ok }
			if i, ok := query.as_i64(v); ok { return query.int_value(i), .Ok }
			if v.kind == .Big || query.is_integer(v) {
				return query.NULL, ctx_raise(ctx, "to_int: number out of range")
			}
			f := query.as_f64(v)
			if math.is_inf(f, 0) { return query.NULL, ctx_raise(ctx, "to_int: infinity cannot be converted") }
			t := math.trunc(f)
			if t >= -9223372036854775808.0 && t < 9223372036854775808.0 {
				return query.int_value(i64(t)), .Ok
			}
			return query.NULL, ctx_raise(ctx, "to_int: number out of range")
		}
		if query.type_of(v) == .String {
			s := trim_ascii_ws(query.text_of(v))
			parse_s := s[1:] if len(s) > 1 && s[0] == '+' && s[1] != '-' else s
			if !spell.is_plain_int_dec(parse_s) {
				return query.NULL, ctx_raise(ctx, "to_int: invalid integer text '", s, "'")
			}
			nv, ok, nst := query.parse_number(h, parse_s, false)
			if nst != .Ok { return query.NULL, nst }
			if !ok { return query.NULL, ctx_raise(ctx, "to_int: invalid integer text") }
			return nv, .Ok
		}
		return query.NULL, ctx_raise(ctx, "to_int: cannot convert ", type_name_of(ctx, v))
	case .To_Float:
		if query.is_number(v) {
			if query.type_of(v) == .Number && (v.kind == .Double || v.kind == .Node || v.kind == .Overlay) && !query.is_integer(v) {
				return query.retain(v), .Ok
			}
			return query.double_value(query.as_f64(v)), .Ok
		}
		if query.type_of(v) == .String {
			nv, nst := parse_number_text(ctx, query.text_of(v), "to_float")
			if nst != .Ok { return query.NULL, nst }
			f := query.as_f64(nv)
			query.release(h, nv)
			return query.double_value(f), .Ok
		}
		return query.NULL, ctx_raise(ctx, "to_float: cannot convert ", type_name_of(ctx, v))
	case .To_Number:
		if query.is_number(v) { return query.retain(v), .Ok }
		if query.type_of(v) == .String {
			return parse_number_text(ctx, query.text_of(v), "to_number")
		}
		return query.NULL, ctx_raise(ctx, "to_number: cannot convert ", type_name_of(ctx, v))
	case .To_Bool:
		t := query.type_of(v)
		if t == .True || t == .False { return query.retain(v), .Ok }
		if t == .Number {
			f := query.as_f64(v)
			if math.is_nan(f) || math.is_inf(f, 0) {
				return query.NULL, ctx_raise(ctx, "to_bool: non-finite number cannot be converted")
			}
			return query.bool_value(f != 0), .Ok
		}
		if t == .String {
			s := trim_ascii_ws(query.text_of(v))
			if strings.equal_fold(s, "true") { return query.TRUE, .Ok }
			if strings.equal_fold(s, "false") { return query.FALSE, .Ok }
			return query.NULL, ctx_raise(ctx, "to_bool: invalid boolean text")
		}
		return query.NULL, ctx_raise(ctx, "to_bool: cannot convert ", type_name_of(ctx, v))
	case .To_Bytes:
		t := query.type_of(v)
		if t == .Bytes { return query.retain(v), .Ok }
		if t == .String { return query.bytes_value(h, transmute([]u8)query.text_of(v)) }
		return query.NULL, ctx_raise(ctx, "to_bytes: cannot convert ", type_name_of(ctx, v))
	case .To_Date, .To_Time, .To_Datetime:
		matches_temporal :: proc "contextless" (id: Builtin_Id, dk: tape.Date_Kind) -> bool {
			#partial switch id {
			case .To_Date:     return dk == .Local_Date
			case .To_Time:     return dk == .Local_Time
			case .To_Datetime: return dk == .Datetime || dk == .Local_Datetime
			}
			return false
		}
		if matches_temporal(id, query.value_date_kind(h, v)) { return query.retain(v), .Ok }
		if query.type_of(v) != .String {
			return query.NULL, ctx_raise(ctx, "temporal conversion requires a string")
		}
		raise_temporal_invalid :: proc(ctx: ^Eval_Ctx, id: Builtin_Id, raw: string, suffix: string) -> query.Status {
			fn_name := "to_date" if id == .To_Date else ("to_time" if id == .To_Time else "to_datetime")
			kind_name := "date" if id == .To_Date else ("time" if id == .To_Time else "datetime")
			MAX_PREVIEW :: 64
			if len(raw) > MAX_PREVIEW {
				cut := MAX_PREVIEW
				for cut > 0 && (raw[cut] & 0xC0) == 0x80 { cut -= 1 }
				return ctx_raise(ctx, fn_name, ": invalid ", kind_name, " '", raw[:cut], "...'", suffix)
			}
			return ctx_raise(ctx, fn_name, ": invalid ", kind_name, " '", raw, "'", suffix)
		}
		tv, tst := query.date_literal_value(h, v)
		if tst != .Ok {
			if h.err.kind == .Parse {
				query.clear_error(h)
				return query.NULL, raise_temporal_invalid(ctx, id, query.text_of(v), " (parse error)")
			}
			return query.NULL, tst
		}
		if !matches_temporal(id, query.value_date_kind(h, tv)) {
			query.release(h, tv)
			return query.NULL, raise_temporal_invalid(ctx, id, query.text_of(v), " (wrong temporal kind)")
		}
		return tv, .Ok
	case:
	}
	return query.NULL, ctx_raise(ctx, "unknown conversion")
}

// ---------------------------------------------------------------------------
// Regex builtins
// ---------------------------------------------------------------------------

@(private)
flags_arg :: proc(ctx: ^Eval_Ctx, args: []query.Value, idx: int) -> (string, query.Status) {
	if idx >= len(args) { return "", .Ok }
	a := args[idx]
	if a.kind == .Absent || query.type_of(a) == .Null { return "", .Ok }
	if query.type_of(a) != .String {
		return "", ctx_raise(ctx, "regex flags must be a string")
	}
	return query.text_of(a), .Ok
}

@(private)
found_width_for :: proc(re: ^query.Regex) -> int {
	return max(2, 2 * len(re.names))
}

@(private)
get_regex_checked :: proc(ctx: ^Eval_Ctx, pat: query.Value, flags: string) -> (re: ^query.Regex, capture_types: []Capture_Type, status: query.Status) {
	if st := req_present(ctx, pat, "regex pattern"); st != .Ok { return nil, nil, st }
	// `query.Regex` is an alias of `regex.Regex`; the helper returns that type.
	return get_regex_for_call(ctx, pat, flags)
}

@(private)
captures_object :: proc(
	ctx: ^Eval_Ctx,
	re: ^query.Regex,
	s: string,
	found: []int,
	capture_types: []Capture_Type = nil,
) -> (res: query.Value, status: query.Status) {
	h := ctx.h
	names := re.names
	obj, ost := query.make_object(h, max(len(names) - 1, 0))
	if ost != .Ok { return query.NULL, ost }
	defer if status != .Ok { query.release(h, obj) }
	for g in 1 ..< len(names) {
		if names[g] == "" || g != query.regex_find_capture_group(names, names[g], found) { continue }
		val: query.Value = query.NULL
		if found[2 * g] >= 0 {
			lo, hi := found[2 * g], found[2 * g + 1]
			if lo >= 0 && hi >= lo && hi <= len(s) {
				tv, ok, tst := coerce_capture_value(h, s[lo:hi], capture_type_at(capture_types, g))
				if tst != .Ok { return query.NULL, tst }
				if ok { val = tv }
			}
		}
		kv, kst := query.text_value(h, names[g])
		if kst != .Ok { query.release(h, val); return query.NULL, kst }
		if ps := query.object_put(h, &obj, kv, val); ps != .Ok { return query.NULL, ps }
	}
	return obj, .Ok
}

@(private)
match_offset_len :: proc(s: string, lo_b, hi_b: int) -> (off, length: int) {
	w: query.Code_Walk
	off = query.code_points_before(&w, s, lo_b)
	hi_cp := query.code_points_before(&w, s, hi_b)
	return off, hi_cp - off
}

@(private)
build_match_record :: proc(
	ctx: ^Eval_Ctx,
	re: ^query.Regex,
	s: string,
	found: []int,
	capture_types: []Capture_Type = nil,
) -> (res: query.Value, status: query.Status) {
	h := ctx.h
	lo_b, hi_b := found[0], found[1]
	off, length := match_offset_len(s, lo_b, hi_b)
	obj, ost := query.make_object(h, 5)
	if ost != .Ok { return query.NULL, ost }
	defer if status != .Ok { query.release(h, obj) }
	sval, sst := query.text_value(h, s[lo_b:hi_b])
	if sst != .Ok { return query.NULL, sst }
	put :: proc(h: ^query.Heap, o: ^query.Value, k: string, v: query.Value) -> query.Status {
		return query.object_put_fresh(h, o, query.text_borrowed(k), v)
	}
	if ps := put(h, &obj, "value", query.retain(sval)); ps != .Ok { query.release(h, sval); return query.NULL, ps }
	if ps := put(h, &obj, "string", sval); ps != .Ok { return query.NULL, ps }
	if ps := put(h, &obj, "offset", query.int_value(i64(off))); ps != .Ok { return query.NULL, ps }
	if ps := put(h, &obj, "length", query.int_value(i64(length))); ps != .Ok { return query.NULL, ps }
	caps, cst := captures_object(ctx, re, s, found, capture_types)
	if cst != .Ok { return query.NULL, cst }
	if ps := put(h, &obj, "captures", caps); ps != .Ok { return query.NULL, ps }
	return obj, .Ok
}

@(private)
matches_builtin :: proc(ctx: ^Eval_Ctx, subject, pattern: query.Value) -> (query.Value, query.Status) {
	if pattern.kind == .Absent { return query.NULL, ctx_raise(ctx, "matches pattern cannot be absent") }
	ok, st := match_pattern_value(ctx, pattern, subject, nil)
	if st != .Ok { return query.NULL, st }
	return query.bool_value(ok), .Ok
}

@(private)
regex_first_builtin :: proc(ctx: ^Eval_Ctx, args: []query.Value, full_record: bool) -> (query.Value, query.Status) {
	h := ctx.h
	subj, st := req_text(ctx, args[0], "regex subject")
	if st != .Ok { return query.NULL, st }
	flags, fst := flags_arg(ctx, args, 2)
	if fst != .Ok { return query.NULL, fst }
	re, capture_types, rst := get_regex_checked(ctx, args[1], flags)
	if rst != .Ok { return query.NULL, rst }
	found_stack: [64]int
	found, found_heap, ast := alloc_regex_found(h, found_width_for(re), found_stack[:])
	if ast != .Ok { return query.NULL, ast }
	defer if found_heap != nil { delete(found_heap, query.heap_allocator(h)) }
	hit, sst := regex_search_typed(ctx, re, subj, 0, found, capture_types)
	if sst != .Ok { return query.NULL, sst }
	if !hit { return query.NULL, .Ok }
	if full_record { return build_match_record(ctx, re, subj, found, capture_types) }
	return captures_object(ctx, re, subj, found, capture_types)
}

@(private)
regex_replace_builtin :: proc(ctx: ^Eval_Ctx, args: []query.Value, all: bool) -> (query.Value, query.Status) {
	h := ctx.h
	s, st := req_text(ctx, args[0], "regex_replace subject")
	if st != .Ok { return query.NULL, st }
	repl, rst := req_text(ctx, args[2], "regex_replace replacement")
	if rst != .Ok { return query.NULL, rst }
	flags, fst := flags_arg(ctx, args, 3)
	if fst != .Ok { return query.NULL, fst }
	re, capture_types, gst := get_regex_checked(ctx, args[1], flags)
	if gst != .Ok { return query.NULL, gst }
	if len(capture_types) == 0 {
		sc, scst := ctx_scratch(ctx)
		if scst != .Ok { return query.NULL, scst }
		res, matched, rrst := query.regex_replace_template(h, re, sc, s, repl, all, ctx.steps)
		if rrst != .Ok { return query.NULL, rrst }
		if !matched { return query.retain(args[0]), .Ok }
		return res, .Ok
	}
	alloc := query.heap_allocator(h)
	out: [dynamic]u8
	defer delete(out)
	found_stack: [64]int
	found, found_heap, ast := alloc_regex_found(h, found_width_for(re), found_stack[:])
	if ast != .Ok { return query.NULL, ast }
	defer if found_heap != nil { delete(found_heap, alloc) }
	cursor, at := 0, 0
	matched := false
	for at <= len(s) {
		if sst := ctx_step(ctx); sst != .Ok { return query.NULL, sst }
		hit, hst := regex_search_typed(ctx, re, s, at, found, capture_types)
		if hst != .Ok { return query.NULL, hst }
		if !hit { break }
		lo, hi := found[0], found[1]
		if lo < cursor { break }
		if !matched {
			out.allocator = alloc
			if rerr := reserve(&out, len(s) + 16); rerr != nil { return query.NULL, query.fail_memory(h) }
			matched = true
		}
		if !append_text_raw(&out, s[cursor:lo]) { return query.NULL, query.fail_memory(h) }
		if est := query.regex_expand_template(h, &out, repl, s, re.names, found); est != .Ok { return query.NULL, est }
		cursor = hi
		if !all { break }
		if hi == lo {
			if hi < len(s) {
				_, rw := utf8.decode_rune_in_string(s[hi:])
				if rw <= 0 { rw = 1 }
				if !append_text_raw(&out, s[hi:hi + rw]) { return query.NULL, query.fail_memory(h) }
				cursor = hi + rw
				at = cursor
			} else {
				break
			}
		} else {
			at = hi
		}
	}
	if !matched { return query.retain(args[0]), .Ok }
	if !append_text_raw(&out, s[cursor:]) { return query.NULL, query.fail_memory(h) }
	return query.text_value(h, string(out[:]))
}

// ---------------------------------------------------------------------------
// Facts and views
// ---------------------------------------------------------------------------

@(private)
loc_builtin :: proc(ctx: ^Eval_Ctx, x: query.Value) -> (res: query.Value, status: query.Status) {
	place, ok := query.value_place(ctx.h, x)
	if !ok { return query.ABSENT, .Ok }
	format_name := ""
	doc, _, dok := query.value_origin_doc(x)
	if dok && doc != nil && doc.format != nil {
		format_name = doc.format.name
	}
	return loc_object(ctx, int(place.byte), int(place.line), int(place.col), format_name, resolve_doc_file(ctx, doc if dok else nil))
}

@(private)
source_format_builtin :: proc(ctx: ^Eval_Ctx, x: query.Value) -> (query.Value, query.Status) {
	h := ctx.h
	doc, _, ok := query.value_origin_doc(x)
	if !ok || doc == nil || doc.format == nil || len(doc.format.name) == 0 {
		return query.ABSENT, .Ok
	}
	obj, ost := query.make_object(h, 1)
	if ost != .Ok { return query.NULL, ost }
	fv, fst := query.text_value(h, doc.format.name)
	if fst != .Ok { query.release(h, obj); return query.NULL, fst }
	if ps := query.object_put_fresh(h, &obj, query.text_borrowed("format"), fv); ps != .Ok {
		query.release(h, obj)
		return query.NULL, ps
	}
	return obj, .Ok
}


// ---------------------------------------------------------------------------
// Codecs (host-injected)
// ---------------------------------------------------------------------------

@(private)
codec_builtin :: proc(ctx: ^Eval_Ctx, args: []query.Value, is_decode: bool, is_try := false) -> (query.Value, query.Status) {
	h := ctx.h
	fmt_name, fst := req_text(ctx, args[1], "format name")
	if fst != .Ok { return query.NULL, fst }
	host := ctx.opts.host
	mem_limit := (h.limit - h.used if h.limit > h.used else 1) if h.limit > 0 else u64(0)
	budget := tape.Budget{depth = u32(query.depth_limit(h)), memory = mem_limit}
	if is_decode {
		if host == nil || host.decode == nil {
			fn_name := "try_decode" if is_try else "decode"
			return query.NULL, ctx_raise(ctx, fn_name, " is not available without a host codec")
		}
		if args[0].kind == .Absent { return query.ABSENT, .Ok }
		v, st := host.decode(host.data, h, fmt_name, args[0], budget)
		if st == .Ok || !is_try {
			return v, st
		}
		if h.err.kind == .Budget || h.err.kind == .Depth || h.err.kind == .Memory {
			return query.ABSENT, st
		}
		if h.err.kind == .Parse || (h.err.op == .Format && (h.err.sub == u8(query.Codec_Fault.Parse) || h.err.sub == u8(query.Codec_Fault.Bad_Input))) {
			query.clear_error(h)
			return query.ABSENT, .Ok
		}
		return query.ABSENT, st
	}
	if host == nil || host.encode == nil {
		return query.NULL, ctx_raise(ctx, "encode is not available without a host codec")
	}
	return host.encode(host.data, h, fmt_name, args[0], budget)
}

// ---------------------------------------------------------------------------
// PEG parsing (`parse` / `try_parse`)
// ---------------------------------------------------------------------------

@(private)
parse_builtin :: proc(ctx: ^Eval_Ctx, args: []query.Value, is_try: bool) -> (query.Value, query.Status) {
	h := ctx.h
	fn_name := "try_parse" if is_try else "parse"
	kind, idx, ok := pattern_marker_decode(args[1])
	if !ok || kind != .Peg {
		return query.ABSENT, ctx_raise(ctx, fn_name, " requires a PEG grammar as second argument, got ", type_name_of(ctx, args[1]))
	}
	pp, ppst := get_compiled_peg(ctx, idx)
	if ppst != .Ok { return query.ABSENT, ppst }

	rule_id := pp.entry_rule
	partial := false
	if len(args) >= 3 && args[2].kind != .Absent && query.type_of(args[2]) != .Null {
		opt_val := args[2]
		if query.type_of(opt_val) != .Object {
			return query.ABSENT, ctx_raise(ctx, fn_name, " options must be an object, got ", type_name_of(ctx, opt_val))
		}
		c, cst := query.cursor_open(h, opt_val)
		if cst != .Ok { return query.ABSENT, cst }
		defer query.cursor_close(&c)
		for {
			if sst := ctx_step(ctx); sst != .Ok { return query.ABSENT, sst }
			k, v, more, nst := query.cursor_next(h, &c)
			defer { query.release(h, k); query.release(h, v) }
			if nst != .Ok { return query.ABSENT, nst }
			if !more { break }
			key := query.text_of(k) if query.type_of(k) == .String else ""
			switch key {
			case "rule":
				if query.type_of(v) != .String {
					return query.ABSENT, ctx_raise(ctx, fn_name, " option 'rule' must be a string")
				}
				rname := query.text_of(v)
				if rname == "%skip" {
					return query.ABSENT, ctx_raise(ctx, "cannot use '%skip' as a parse entry rule")
				}
				rid, found := peg.find_rule(pp, rname)
				if !found {
					return query.ABSENT, ctx_raise(ctx, "unknown PEG rule '", rname, "'")
				}
				rule_id = rid
			case "partial":
				vt := query.type_of(v)
				if vt != .True && vt != .False {
					return query.ABSENT, ctx_raise(ctx, fn_name, " option 'partial' must be a boolean")
				}
				partial = (vt == .True)
			case:
				return query.ABSENT, ctx_raise(ctx, "unknown ", fn_name, " option '", key, "'")
			}
		}
	}

	text: string
	if is_try {
		if args[0].kind == .Absent || query.type_of(args[0]) != .String {
			return query.ABSENT, .Ok
		}
		text = query.text_of(args[0])
	} else {
		t, tst := req_text(ctx, args[0], "parse input")
		if tst != .Ok { return query.ABSENT, tst }
		text = t
	}

	sc, scst := ensure_peg_scratch(ctx)
	if scst != .Ok { return query.ABSENT, scst }
	origin, spans, has_source := peg_provenance_for_value(ctx, args[0])
	defer if spans != nil { delete(spans, query.heap_allocator(h)) }
	val, res, st := query.peg_parse_to_document(
		h, pp, sc, text, rule_id,
		partial = partial, start = 0,
		budget = ctx.steps, max_nodes = ctx.opts.max_nodes, origin = origin, synthetic = !has_source, origin_spans = spans,
	)
	if st != .Ok { return query.ABSENT, st }
	if res.status == .Ok {
		return val, .Ok
	}
	if is_try {
		return query.ABSENT, .Ok
	}
	if !(ctx.prog.uses_provenance || ctx.opts.need_provenance) {
		origin, spans, _ = peg_provenance_for_value(ctx, args[0], force = true)
	}
	line, col: int
	if len(spans) > 0 {
		pl := tape.origin_map_place(spans, transmute([]u8)text, u64(res.furthest_pos))
		line, col = int(pl.line), int(pl.col)
	} else {
		line, col = line_col_of(text, res.furthest_pos)
		if orig, has_orig := origin.?; has_orig {
			if line == 1 {
				col += int(orig.col)
			}
			line += int(orig.line)
		}
	}
	rule_name := pp.rules[res.furthest_rule].name if int(res.furthest_rule) < len(pp.rules) else ""
	loc_buf: [64]u8
	loc_str := fmt.bprintf(loc_buf[:], "PEG parse failed at line %d, col %d", line, col)
	if len(rule_name) > 0 {
		return query.ABSENT, ctx_raise(ctx, loc_str, " (rule '", rule_name, "')")
	}
	return query.ABSENT, ctx_raise(ctx, loc_str)
}

// ---------------------------------------------------------------------------
// Sequence builtins: zip, search, css, xpath, jsonpath
// ---------------------------------------------------------------------------

@(private)
eval_arg_collected :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	if expr_is_seq_runtime(ctx, e) { return collect_seq_value(ctx, e) }
	return eval_value_expr(ctx, e)
}

@(private)
eval_seq_builtin_call :: proc(ctx: ^Eval_Ctx, e: ^Expr, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	h := ctx.h
	#partial switch e.call_builtin {
	case .Zip:
		nargs := len(e.args)
		if nargs < 1 { return false, ctx_raise(ctx, "zip requires at least one argument") }
		alloc := query.heap_allocator(h)
		arrs, aerr := make([]query.Value, nargs, alloc)
		if aerr != nil { return false, query.fail_memory(h) }
		cleanup_arrs :: proc(ctx: ^Eval_Ctx, arrs: []query.Value, n: int) {
			for i in 0 ..< n { query.release(ctx.h, arrs[i]) }
			delete(arrs, query.heap_allocator(ctx.h))
		}
		bound := 0
		for arg, i in e.args {
			v, vst := eval_arg_collected(ctx, arg)
			if vst != .Ok { cleanup_arrs(ctx, arrs, bound); return false, vst }
			if v.kind == .Absent || query.type_of(v) != .Array {
				t := type_name_of(ctx, v)
				query.release(h, v)
				cleanup_arrs(ctx, arrs, bound)
				return false, ctx_raise(ctx, "zip requires array or sequence arguments, got ", t)
			}
			bv, bst := query.built(h, v)
			query.release(h, v)
			if bst != .Ok { cleanup_arrs(ctx, arrs, bound); return false, bst }
			arrs[i] = bv
			bound += 1
		}
		defer cleanup_arrs(ctx, arrs, bound)
		n := len(query.items_of(arrs[0]))
		for i in 1 ..< bound {
			if len(query.items_of(arrs[i])) != n {
				return false, ctx_raise(ctx, "zip requires all inputs to have equal length")
			}
		}
		for i in 0 ..< n {
			if sst := ctx_step(ctx); sst != .Ok { return false, sst }
			tup, tst := query.make_array(h, bound)
			if tst != .Ok { return false, tst }
			for k in 0 ..< bound {
				elem := query.retain(query.items_of(arrs[k])[i])
				if ast := query.append_owned(h, &tup, elem); ast != .Ok { query.release(h, tup); return false, ast }
			}
			keep, sst := sink(user, tup)
			query.release(h, tup)
			if sst != .Ok { return false, sst }
			if !keep { return false, .Ok }
		}
		return true, .Ok
	case .Search:
		return eval_search_sequence(ctx, e, sink, user)
	case .Css, .Xpath, .Jsonpath:
		// Host-injected selector hook: evaluate arguments for errors, then dispatch.
		for arg in e.args {
			v, vst := eval_arg_collected(ctx, arg)
			if vst != .Ok { return false, vst }
			query.release(h, v)
		}
		return false, ctx_raise(ctx, "selector builtin is not available without a host selector provider")
	case:
	}
	return false, ctx_raise(ctx, "unknown sequence builtin")
}
