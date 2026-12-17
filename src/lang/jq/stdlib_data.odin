package jq

import "core:math"
import "stury:lib/core/tape"
import "stury:lib/query"

// Thin jq Value_Fn bindings for data reshaping, profiling, text, duration, and multi-format codec builtins
// (core implementations live in `stury:lib/query` and `stury:engine` for reuse across frontends).

// Parses an exact integer argument `>= min_val` that fits in `int`. Does not raise on failure.
@(private)
parse_int_arg :: proc(v: query.Value, min_val: int) -> (int, bool) {
	if !query.is_number(v) {
		return 0, false
	}
	if iv, exact := query.as_exact_i64(v); exact {
		if iv < i64(min_val) || iv > i64(max(int)) {
			return 0, false
		}
		return int(iv), true
	}
	fv := query.as_f64(v)
	if math.is_nan(fv) || math.is_inf(fv, 0) || fv < f64(min_val) || math.trunc(fv) != fv || fv > f64(max(int) / 2) {
		return 0, false
	}
	return int(fv), true
}

@(private)
v_codec :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	h := m.h
	if !query.is_text(args[0]) {
		return query.NULL, raise_typed(m, args[0], " format name must be a string")
	}
	fmt_name := query.text_of(args[0])
	if m.hooks == nil {
		return query.NULL, raise_joined(m, b.name, " is not available")
	}
	mem_limit := (h.limit - h.used if h.limit > h.used else 1) if h.limit > 0 else u64(0)
	budget := tape.Budget{depth = u32(query.depth_limit(h)), memory = mem_limit}
	if b.name == "decode" {
		if m.hooks.decode == nil {
			return query.NULL, raise_text(m, "decode is not available")
		}
		return m.hooks.decode(m.hooks.data, h, fmt_name, x, budget)
	}
	if m.hooks.encode == nil {
		return query.NULL, raise_text(m, "encode is not available")
	}
	return m.hooks.encode(m.hooks.data, h, fmt_name, x, budget)
}

@(private)
v_data_reshape :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	h := m.h
	switch b.name {
	case "flatten_keys":
		sep := "."
		if len(args) == 1 {
			if !query.is_text(args[0]) {
				return query.NULL, raise_text(m, "flatten_keys separator must be a string")
			}
			sep = query.text_of(args[0])
		}
		return query.flatten_keys(h, x, sep)
	case "unflatten_keys":
		sep := "."
		if len(args) == 1 {
			if !query.is_text(args[0]) {
				return query.NULL, raise_text(m, "unflatten_keys separator must be a string")
			}
			sep = query.text_of(args[0])
		}
		return query.unflatten_keys(h, x, sep)
	case "unsparsify":
		def_val := args[0] if len(args) == 1 else query.NULL
		return query.unsparsify(h, x, def_val)
	case "unnest":
		if !query.is_text(args[0]) {
			return query.NULL, raise_text(m, "unnest field name must be a string")
		}
		return query.unnest(h, x, query.text_of(args[0]))
	case "rename":
		return query.rename_object(h, x, args[0])
	case "fill_backward":
		return query.fill_missing(h, x, backward = true)
	case "prune":
		return query.prune(h, x)
	case "dedup":
		return query.dedup(h, x)
	case "_dedup_by_impl":
		return query.dedup(h, x, args[0])
	case "chunk":
		w, ok := parse_int_arg(args[0], 1)
		if !ok {
			return query.NULL, raise_text(m, "chunk: size must be a positive integer")
		}
		return query.chunk(h, x, w)
	}
	return query.NULL, .Ok
}

@(private)
v_data_stats :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	h := m.h
	switch b.name {
	case "summary":
		return query.summary(h, x)
	case "histogram":
		bins, ok := parse_int_arg(args[0], 1)
		if !ok {
			return query.NULL, raise_text(m, "histogram: size must be a positive integer")
		}
		return query.histogram(h, x, bins)
	case "_bivariate_impl":
		op_s := query.text_of(args[0])
		op: query.Bivariate_Op = .Corr
		switch op_s {
		case "corr":   op = .Corr
		case "cov":    op = .Cov
		case "linreg": op = .Linreg
		}
		return query.bivariate(h, args[1], args[2], op)
	case "fractions":
		return query.scale_array(h, x, .Fractions)
	case "zscore":
		return query.scale_array(h, x, .Zscore)
	case "minmax_scale":
		return query.scale_array(h, x, .Minmax)
	case "mad":
		return query.mad(h, x)
	case "mode":
		return query.mode(h, x)
	}
	return query.NULL, .Ok
}

@(private)
v_data_num :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	h := m.h
	switch b.name {
	case "round":
		if query.type_of(x) != .Number {
			return query.NULL, raise_typed(m, x, " number required")
		}
		if query.type_of(args[0]) != .Number {
			return query.NULL, raise_text(m, "round: digits must be an integer")
		}
		dig: i64
		if iv, exact := query.as_exact_i64(args[0]); exact {
			dig = iv
		} else {
			df := query.as_f64(args[0])
			if math.is_nan(df) || math.is_inf(df, 0) || math.trunc(df) != df {
				return query.NULL, raise_text(m, "round: digits must be an integer")
			}
			dig = i64(clamp(df, -310, 310))
		}
		if dig >= 0 && query.is_integer(x) {
			return query.retain(x), .Ok
		}
		a := query.as_f64(x)
		if math.is_nan(a) || math.is_inf(a, 0) {
			return query.double_value(a), .Ok
		}
		if dig == 0 {
			r := math.round(a)
			if r == 0 { return query.int_value(0), .Ok }
			if r >= -9007199254740992 && r <= 9007199254740992 {
				return query.int_value(i64(r)), .Ok
			}
			return query.double_value(r), .Ok
		}
		if dig > 0 {
			if dig > 300 {
				return query.double_value(a), .Ok
			}
			scale := math.pow10_f64(f64(dig))
			scaled := a * scale
			if math.is_inf(scaled, 0) || abs(scaled) >= 4503599627370496.0 {
				return query.double_value(a), .Ok
			}
			r := math.round(scaled) / scale
			return query.double_value(0 if r == 0 else r), .Ok
		}
		if dig < -308 {
			return query.int_value(0), .Ok
		}
		scale := math.pow10_f64(f64(-dig))
		r := math.round(a / scale) * scale
		if r == 0 { return query.int_value(0), .Ok }
		if !math.is_inf(r, 0) && r >= -9007199254740992 && r <= 9007199254740992 {
			return query.int_value(i64(r)), .Ok
		}
		return query.double_value(r), .Ok

	case "clamp":
		if query.type_of(x) != .Number {
			return query.NULL, raise_typed(m, x, " number required")
		}
		lo, hi := args[0], args[1]
		if query.type_of(lo) != .Number || query.type_of(hi) != .Number {
			return query.NULL, raise_text(m, "clamp: bounds must be numbers")
		}
		if math.is_nan(query.as_f64(lo)) || math.is_nan(query.as_f64(hi)) {
			return query.NULL, raise_text(m, "clamp: bounds must not be NaN")
		}
		cmp_lh := query.compare_numbers(h, lo, hi)
		if h.err.kind != .None {
			return query.NULL, .Error
		}
		if cmp_lh > 0 {
			return query.NULL, raise_text(m, "clamp: lower bound must not exceed upper bound")
		}
		if math.is_nan(query.as_f64(x)) {
			return query.double_value(math.nan_f64()), .Ok
		}
		cmp_xl := query.compare_numbers(h, x, lo)
		if h.err.kind != .None {
			return query.NULL, .Error
		}
		if cmp_xl < 0 {
			return query.retain(lo), .Ok
		}
		cmp_xh := query.compare_numbers(h, x, hi)
		if h.err.kind != .None {
			return query.NULL, .Error
		}
		if cmp_xh > 0 {
			return query.retain(hi), .Ok
		}
		return query.retain(x), .Ok
	}
	return query.NULL, .Ok
}

@(private)
v_data_text :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	h := m.h
	switch b.name {
	case "infer_type":
		return query.infer_type(h, x)
	case "replace":
		if !query.is_text(x) || !query.is_text(args[0]) || !query.is_text(args[1]) {
			return query.NULL, raise_text(m, "replace: input, old, and new must be strings")
		}
		return query.replace_literal(h, x, query.text_of(args[0]), query.text_of(args[1]))
	case "clean_whitespace":
		if !query.is_text(x) {
			return query.NULL, raise_typed(m, x, " string required")
		}
		return query.clean_whitespace(h, x)
	case "to_snake", "to_camel", "to_kebab", "to_pascal":
		if !query.is_text(x) {
			return query.NULL, raise_typed(m, x, " string required")
		}
		style: query.Case_Style = .Snake
		switch b.name {
		case "to_snake":  style = .Snake
		case "to_camel":  style = .Camel
		case "to_kebab":  style = .Kebab
		case "to_pascal": style = .Pascal
		}
		return query.convert_case(h, query.text_of(x), style)
	case "pad_left", "pad_right":
		if !query.is_text(x) {
			return query.NULL, raise_typed(m, x, " string required")
		}
		w, ok := parse_int_arg(args[0], 0)
		if !ok {
			return query.NULL, raise_text(m, "pad: width must be a non-negative integer")
		}
		if !query.is_text(args[1]) {
			return query.NULL, raise_text(m, "pad: fill character must be a string")
		}
		return query.pad_string(h, x, w, query.text_of(args[1]), b.name == "pad_left")
	}
	return query.NULL, .Ok
}

@(private)
v_data_time :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	h := m.h
	switch b.name {
	case "date_trunc":
		if !query.is_text(args[0]) {
			return query.NULL, raise_text(m, "date_trunc: unit must be a string")
		}
		return query.date_trunc_utc(h, x, query.text_of(args[0]))
	case "date_part":
		if !query.is_text(args[0]) {
			return query.NULL, raise_text(m, "date_part: unit must be a string")
		}
		return query.date_part_utc(h, x, query.text_of(args[0]))
	case "parse_duration":
		if !query.is_text(x) {
			return query.NULL, raise_typed(m, x, " string required")
		}
		return query.parse_duration(h, query.text_of(x))
	case "format_duration":
		return query.format_duration(h, x)
	}
	return query.NULL, .Ok
}

@(private)
v_patch :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if b.name == "merge_patch" {
		return query.apply_merge_patch(m.h, x, args[0])
	}
	return query.apply_patch(m.h, x, args[0])
}
