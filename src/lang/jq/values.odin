package jq

import "base:runtime"
import "core:math"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// The value builtins: each takes its input and its arguments' values and gives one value, through the engine's
// operations, with jq's checks and messages.

@(private)
v_not :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	return query.bool_value(!truthy(x)), .Ok
}

@(private)
v_type :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	return query.text_borrowed(type_name(x)), .Ok
}

// jq's `reduce .[] as $x (null; . + $x)`, the sum held once so `+` extends it in place.
@(private)
v_add :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	if t := query.type_of(x); t != .Array && t != .Object {
		return query.NULL, query.fail(h, .Types, .Iterate, x)
	}
	c := query.cursor_open(h, x) or_return
	defer query.cursor_close(&c)
	acc := query.NULL
	for {
		if !step_tick(m) {
			query.release(h, acc)
			return query.NULL, .Error
		}
		key, v, more, s := query.cursor_next(h, &c)
		query.release(h, key)
		if s != .Ok || !more {
			if s != .Ok {
				query.release(h, acc)
			}
			return acc, s
		}
		if acc.kind == .Int && v.kind == .Int {
			if sum, ok := int_binary(.Add, acc.i, v.i); ok {
				acc = sum
				continue
			}
		}
		acc, s = binary_owned(h, .Add, acc, v)
		query.release(h, v)
		if s != .Ok {
			return query.NULL, s
		}
	}
}

@(private)
v_length :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	switch query.type_of(x) {
	case .Absent, .Null:
		return query.int_value(0), .Ok
	case .False, .True:
		return query.NULL, raise_typed(m, x, " has no length")
	case .Number:
		negative := query.compare_numbers(m.h, x, query.int_value(0)) < 0
		if m.h.err.kind != .None {
			return query.NULL, .Error
		}
		if negative {
			return query.num_neg(m.h, x)
		}
		if x.kind != .Int && x.kind != .Big {
			f := query.as_f64(x)
			if f == 0 && math.sign_bit(f) {
				return query.double_value(0.0), .Ok
			}
		}
		return query.retain(x), .Ok
	case .String:
		return query.int_value(i64(query.codepoint_count_of(x))), .Ok
	case .Bytes:
		return query.int_value(i64(len(query.bytes_of(x)))), .Ok
	case .Array, .Object:
		return query.int_value(i64(query.length_of(m.h, x))), .Ok
	}
	return query.NULL, .Ok
}

@(private)
v_utf8bytelength :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(x) {
		return query.NULL, raise_typed(m, x, " only strings have UTF-8 byte length")
	}
	return query.int_value(i64(len(query.text_of(x)))), .Ok
}

@(private)
v_keys :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if t := query.type_of(x); t != .Array && t != .Object {
		return query.NULL, raise_typed(m, x, " has no keys")
	}
	return query.keys_of(m.h, x, b.name == "keys")
}

@(private)
v_has :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	t, k := query.type_of(x), query.type_of(args[0])
	switch {
	case t == .Object && k == .String:
		return query.bool_value(query.has_member(m.h, x, query.text_of(args[0]))), .Ok
	case t == .Array && k == .Number:
		f := query.as_f64(args[0])
		return query.bool_value(f >= 0 && f < f64(query.length_of(m.h, x))), .Ok
	case t == .Null:
		return query.FALSE, .Ok
	}
	return query.NULL, raise_joined(m, "Cannot check whether ", type_name(x), " has a ", type_name(args[0]), " key")
}

@(private)
v_contains :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	ta, tb := query.type_of(x), query.type_of(args[0])
	if (ta == .True && tb == .False) || (ta == .False && tb == .True) {
		return query.NULL, query.fail(m.h, .Types, .Contains, x, args[0])
	}
	ok := query.contains(m.h, x, args[0]) or_return
	return query.bool_value(ok), .Ok
}

@(private)
v_tostring :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	return to_text(m.h, x)
}

@(private)
v_tojson :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	return to_json(m.h, x)
}

@(private)
v_format :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(args[0]) {
		return query.NULL, raise_typed(m, args[0], " is not a valid format")
	}
	return format_value(m, query.text_of(args[0]), x)
}

@(private)
v_tonumber :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	#partial switch query.type_of(x) {
	case .Number:
		return query.retain(x), .Ok
	case .String:
		s := query.text_of(x)
		if number_text(s) || named_number(s) {
			v, ok := query.parse_number(m.h, s, true) or_return
			if ok {
				return v, .Ok
			}
		}
	}
	return query.NULL, raise_typed(m, x, " cannot be parsed as a number")
}

@(private)
named_number :: proc(s: string) -> bool {
	name := s[1:] if len(s) > 0 && (s[0] == '+' || s[0] == '-') else s
	return strings.equal_fold(name, "nan") || strings.equal_fold(name, "inf") || strings.equal_fold(name, "infinity")
}

@(private)
number_text :: proc(s: string) -> bool {
	digits := false
	for c, i in transmute([]u8)s {
		switch c {
		case '0' ..= '9':
			digits = true
		case '+', '-':
			if i > 0 && s[i - 1] != 'e' && s[i - 1] != 'E' {
				return false
			}
		case '.', 'e', 'E':
		case:
			return false
		}
	}
	return digits
}

@(private)
v_fromjson :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(x) {
		return query.NULL, raise_typed(m, x, " only strings can be parsed")
	}
	return read_json(m, query.text_of(x))
}

// The one JSON value of text `s`, copied into a document the value holds.
@(private)
read_json :: proc(m: ^Machine, s: string) -> (query.Value, query.Status) {
	h := m.h
	if m.hooks == nil || m.hooks.parse_json == nil {
		return query.NULL, raise_text(m, "fromjson is not available")
	}
	alloc := query.heap_allocator(h)
	src, serr := make([]u8, len(s), alloc)
	if serr != nil {
		return query.NULL, query.fail(h, .Memory, .None)
	}
	copy(src, s)
	mem_limit := (h.limit - h.used if h.limit > h.used else 1) if h.limit > 0 else u64(0)
	doc, err := m.hooks.parse_json(m.hooks.data, src, {depth = u32(query.depth_limit(h)), memory = mem_limit}, alloc)
	if err != nil {
		defer {
			delete(src, alloc)
			tape.destroy(&doc)
		}
		if b, ok := err.(tape.Exceeded); ok && b.kind == .Memory {
			return query.NULL, query.fail(h, .Memory, .None)
		}
		if _, is_oom := err.(runtime.Allocator_Error); is_oom {
			return query.NULL, query.fail(h, .Memory, .None)
		}
		buf: [256]u8
		return query.NULL, raise_joined(m, tape.error_message(buf[:], err, src), " (while parsing '", s, "')")
	}
	doc.flags += {.Owns_Src}
	return query.document_value(h, doc, true, synthetic = true)
}

@(private)
v_ascii_case :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(x) {
		return query.NULL, raise_text(m, "explode input must be a string")
	}
	return query.ascii_case(m.h, x, b.name == "ascii_upcase")
}

@(private)
v_explode :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(x) {
		return query.NULL, raise_text(m, "explode input must be a string")
	}
	return query.explode(m.h, query.text_of(x))
}

@(private)
v_implode :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	if query.type_of(x) != .Array {
		return query.NULL, raise_text(m, "implode input must be an array")
	}
	a := query.built(h, x) or_return
	defer query.release(h, a)
	alloc := query.heap_allocator(h)
	cps, aerr := make([]i64, len(query.items_of(a)), alloc)
	if aerr != nil {
		return query.NULL, query.fail(h, .Memory, .None)
	}
	defer delete(cps, alloc)
	for c, i in query.items_of(a) {
		if query.type_of(c) != .Number || is_nan_number(c) {
			return query.NULL, raise_typed(m, c, " can't be imploded, unicode codepoint needs to be numeric")
		}
		cp := query.trunc_i64(c)
		cps[i] = 0xFFFD if cp < 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp < 0xE000) else cp
	}
	v, _ := query.implode(h, cps) or_return
	return v, .Ok
}

@(private)
v_trim :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(x) {
		return query.NULL, raise_text(m, "trim input must be a string")
	}
	return query.text_trim(m.h, x, b.name != "rtrim", b.name != "ltrim")
}

@(private)
v_affix :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(x) || !query.is_text(args[0]) {
		return query.NULL, raise_text(m, "startswith() requires string inputs" if b.name == "startswith" else "endswith() requires string inputs")
	}
	s, t := query.text_of(x), query.text_of(args[0])
	if len(t) > len(s) {
		return query.FALSE, .Ok
	}
	return query.bool_value((s[:len(t)] if b.name == "startswith" else s[len(s) - len(t):]) == t), .Ok
}

@(private)
v_split :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(x) || !query.is_text(args[0]) {
		return query.NULL, raise_text(m, "split input and separator must be strings")
	}
	return query.text_split(m.h, x, query.text_of(args[0]))
}

@(private)
v_strindices :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	if !query.is_text(x) {
		return query.NULL, raise_typed(m, x, " cannot be searched, as it is not a string")
	}
	if !query.is_text(args[0]) {
		return query.NULL, raise_typed(m, args[0], " is not a string")
	}
	s, t := query.text_of(x), query.text_of(args[0])
	out := query.make_array(h, 0) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	if len(t) > 0 {
		cp := 0
		for i in 0 ..= len(s) - len(t) {
			if s[i:i + len(t)] == t {
				query.append_owned(h, &out, query.int_value(i64(cp))) or_return
			}
			cp += int(s[i] & 0xC0 != 0x80)
		}
	}
	return out, .Ok
}

@(private)
v_sort :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if query.type_of(x) != .Array {
		s := raise_typed(m, x, " cannot be sorted, as it is not an array")
		query.release(m.h, x)
		return query.NULL, s
	}
	return query.sort_by(m.h, x, move = true)
}

// `_sort_by_impl`, `_group_by_impl`, `_unique_by_impl`, `_min_by_impl`, `_max_by_impl`, and `unique`, `min`, `max`.
@(private)
v_by :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	h := m.h
	keys := args[0] if len(args) > 0 else query.ABSENT
	if query.type_of(x) != .Array {
		s := raise_typed(m, x, " cannot be sorted, as it is not an array")
		if b.takes_input {
			query.release(h, x)
		}
		return query.NULL, s
	}
	if len(args) > 0 && (query.type_of(keys) != .Array || query.length_of(h, keys) != query.length_of(h, x)) {
		if b.takes_input {
			query.release(h, x)
		}
		return query.NULL, raise_text(m, "Sort keys must be an array of the input's length")
	}
	switch b.name {
	case "_sort_by_impl":
		return query.sort_by(h, x, keys, move = b.takes_input)
	case "_group_by_impl":
		return query.runs_by(h, x, keys, .Group, move = b.takes_input, nan_distinct = true)
	case "_unique_by_impl", "unique":
		return query.runs_by(h, x, keys, .First, move = b.takes_input, nan_distinct = true)
	case "_min_by_impl", "min":
		return query.extreme_by(h, x, keys, false)
	}
	return query.extreme_by(h, x, keys, true)
}

@(private)
v_flatten :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	depth := query.as_f64(args[0])
	return query.flatten(m.h, x, int(query.trunc_i64(args[0])) if depth == math.trunc(depth) else -1)
}

@(private)
v_setpath :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	return jq_set_path(m.h, x, args[0], query.retain(args[1]))
}

@(private)
v_delpaths :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	return jq_del_paths(m.h, x, args[0])
}

@(private)
v_constant :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	switch b.name {
	case "infinite":
		return query.double_value(math.inf_f64(1)), .Ok
	case "nan":
		return query.double_value(math.nan_f64()), .Ok
	case "have_literal_numbers":
		return query.FALSE, .Ok
	case "have_decnum":
		return query.FALSE, .Ok
	case "input_line_number":
		return query.int_value(m.hooks.input_line_number(m.hooks.data) if m.hooks != nil && m.hooks.input_line_number != nil else 0), .Ok
	case "input_filename", "$FILENAME":
		if m.hooks != nil && m.hooks.input_filename != nil {
			return m.hooks.input_filename(m.hooks.data, m.h)
		}
	case "$DOCINDEX":
		return query.int_value(m.hooks.doc_index(m.hooks.data) if m.hooks != nil && m.hooks.doc_index != nil else 0), .Ok
	case "$FILEINDEX":
		return query.int_value(m.hooks.file_index(m.hooks.data) if m.hooks != nil && m.hooks.file_index != nil else 0), .Ok
	case "now":
		return query.double_value(m.hooks.now(m.hooks.data) if m.hooks != nil && m.hooks.now != nil else 0), .Ok
	}
	return query.NULL, .Ok
}

// `where`: source location of `.` (or its nearest enclosing document-origin value along active pipes), or `null`.
@(private)
v_where :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	at := x if query.has_doc_origin(x) else m.origin
	file_val := query.ABSENT
	defer query.release(h, file_val)
	file := ""
	place: tape.Place
	ok := false
	if m.hooks != nil && m.hooks.place != nil {
		file, place, ok = m.hooks.place(m.hooks.data, at, h)
	} else {
		place, ok = query.value_place(h, at)
		if ok && m.hooks != nil && m.hooks.input_filename != nil {
			file_val = m.hooks.input_filename(m.hooks.data, h) or_return
			if query.is_text(file_val) {
				file = query.text_of(file_val)
			}
		}
	}
	if !ok {
		return query.NULL, .Ok
	}
	out := query.make_object(h, 2 + int(file != "")) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	if file != "" {
		query.object_put_fresh(h, &out, query.text_borrowed("file"), query.text_value(h, file) or_return) or_return
	}
	if place.line == 0 {
		query.object_put_fresh(h, &out, query.text_borrowed("offset"), query.int_value(i64(place.byte))) or_return
	} else {
		query.object_put_fresh(h, &out, query.text_borrowed("line"), query.int_value(i64(place.line))) or_return
		query.object_put_fresh(h, &out, query.text_borrowed("column"), query.int_value(i64(place.col))) or_return
	}
	return out, .Ok
}

@(private)
v_number_class :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if query.type_of(x) != .Number {
		return query.FALSE, .Ok
	}
	if x.kind == .Big || ((x.kind == .Node || x.kind == .Overlay) && query.is_integer(x) && !has_i64(x)) {
		return query.bool_value(b.name == "isnormal"), .Ok
	}
	f := query.as_f64(x)
	if b.name == "isinfinite" {
		return query.bool_value(math.is_inf(f)), .Ok
	}
	if b.name == "isnan" {
		return query.bool_value(math.is_nan(f)), .Ok
	}
	return query.bool_value(math.classify(f) == .Normal), .Ok
}

@(private = "file")
has_i64 :: #force_inline proc(x: query.Value) -> bool {
	_, ok := query.as_i64(x)
	return ok
}

@(private)
v_frexp :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	if query.type_of(x) != .Number {
		return query.NULL, raise_typed(m, x, " number required")
	}
	a := query.as_f64(x)
	out := query.make_array(h, 2) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	v0, v1: query.Value
	switch b.name {
	case "frexp":
		fr, e := math.frexp(a)
		if a == 0 {
			fr = a
		}
		v0, v1 = query.double_value(fr), query.int_value(i64(e))
	case "modf":
		ip, fr := math.modf(a)
		if a == 0 {
			ip, fr = a, a
		} else if math.is_inf(a) {
			ip, fr = a, math.copy_sign(0, a)
		} else if ip == 0 {
			ip = math.copy_sign(0, a)
		}
		v0, v1 = query.double_value(fr), query.double_value(ip)
	case:
		r, sign := math.lgamma(a)
		v0, v1 = query.double_value(r), query.int_value(i64(sign))
	}
	query.append_owned(h, &out, v0) or_return
	query.append_owned(h, &out, v1) or_return
	return out, .Ok
}

@(private)
v_builtins :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	out := query.make_array(h, len(BUILTINS) + len(PRELUDE_DEFS)) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	for &e in BUILTINS {
		if len(e.name) > 0 && e.name[0] != '_' {
			query.append_owned(h, &out, name_arity(h, e.name, int(e.arity)) or_return) or_return
		}
	}
	for &d in PRELUDE_DEFS {
		if len(d.name) > 0 && d.name[0] != '_' {
			query.append_owned(h, &out, name_arity(h, d.name, int(d.arity)) or_return) or_return
		}
	}
	return out, .Ok
}

@(private)
name_arity :: proc(h: ^query.Heap, name: string, arity: int) -> (res: query.Value, status: query.Status) {
	v, out := query.make_text(h, len(name) + (3 if arity >= 10 else 2)) or_return
	copy(out[:len(name)], name)
	out[len(name)] = '/'
	if arity >= 10 {
		out[len(name) + 1] = u8('0' + arity / 10)
	}
	out[len(name) + (2 if arity >= 10 else 1)] = u8('0' + arity % 10)
	return v, .Ok
}

@(private)
raise_owned_text :: proc(m: ^Machine, text: string) -> query.Status {
	t, s := query.text_value(m.h, text)
	if s != .Ok {
		return s
	}
	defer query.release(m.h, t)
	return raise(m.h, t)
}

@(private)
round_even :: proc(a: f64) -> f64 {
	if math.is_inf(a) || math.is_nan(a) {
		return a
	}
	f := math.floor(a)
	switch d := a - f; {
	case d > 0.5:
		return f + 1
	case d < 0.5:
		return f
	}
	return f if math.floor(f / 2) * 2 == f else f + 1
}

// bsearch: the index of the target in the sorted input, or minus one minus where it would go.
@(private)
v_bsearch :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	at := search_sorted(m.h, x, args[0]) or_return
	return query.int_value(at), .Ok
}
