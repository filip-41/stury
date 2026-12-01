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
	if ta == .Array && tb == .Array {
		na, nb := query.length_of(m.h, x), query.length_of(m.h, args[0])
		if na >= 64 && nb >= 64 {
			ok := contains_large_arrays(m, x, args[0]) or_return
			return query.bool_value(ok), .Ok
		}
	}
	ok := query.contains(m.h, x, args[0]) or_return
	return query.bool_value(ok), .Ok
}

@(private = "file")
contains_large_arrays :: proc(m: ^Machine, a_val, b_val: query.Value) -> (ok: bool, status: query.Status) {
	h := m.h
	a := query.built(h, a_val) or_return
	defer query.release(h, a)
	b := query.built(h, b_val) or_return
	defer query.release(h, b)
	xs, ys := query.items_of(a), query.items_of(b)
	if len(ys) == 0 {
		return true, .Ok
	}
	if len(xs) == 0 {
		return false, .Ok
	}
	alloc := h.allocator
	has_null, has_false, has_true, has_big_num, has_str := false, false, false, false, false
	dbl_set := make(map[u64]struct{}, 0, alloc)
	defer delete(dbl_set)
	big_int_set := make(map[i64]struct{}, 0, alloc)
	defer delete(big_int_set)
	str_set := make(map[string]struct{}, 0, alloc)
	defer delete(str_set)
	str_items := make([dynamic]string, 0, 0, alloc)
	defer delete(str_items)
	other_items := make([dynamic]query.Value, 0, 0, alloc)
	defer delete(other_items)

	canon_f64 :: #force_inline proc "contextless" (f: f64) -> u64 {
		return 0 if f == 0 else transmute(u64)f
	}

	for el in xs {
		switch query.type_of(el) {
		case .Absent, .Null:
			has_null = true
		case .False:
			has_false = true
		case .True:
			has_true = true
		case .Number:
			if el.kind == .Int {
				if el.i >= -(1 << 53) && el.i <= (1 << 53) {
					dbl_set[canon_f64(f64(el.i))] = {}
				} else {
					big_int_set[el.i] = {}
					has_big_num = true
				}
			} else if el.kind == .Double {
				if !math.is_nan(el.f) {
					dbl_set[canon_f64(el.f)] = {}
				}
			} else if el.kind == .Big {
				has_big_num = true
				append(&other_items, el)
			} else {
				if i, ok_i := query.as_i64(el); ok_i && i >= -(1 << 53) && i <= (1 << 53) {
					dbl_set[canon_f64(f64(i))] = {}
				} else if ok_i {
					big_int_set[i] = {}
					has_big_num = true
				} else {
					f := query.as_f64(el)
					if !math.is_nan(f) {
						dbl_set[canon_f64(f)] = {}
					}
					has_big_num = true
					append(&other_items, el)
				}
			}
		case .String:
			s := query.text_of(el)
			str_set[s] = {}
			append(&str_items, s)
			has_str = true
		case .Bytes, .Array, .Object:
			append(&other_items, el)
		}
	}

	for y in ys {
		if !step_tick(m) {
			return false, .Error
		}
		yt := query.type_of(y)
		switch yt {
		case .Absent, .Null:
			if !has_null {
				return false, .Ok
			}
		case .False:
			if !has_false {
				return false, .Ok
			}
		case .True:
			if !has_true {
				return false, .Ok
			}
		case .Number:
			if y.kind == .Int && (y.i < -(1 << 53) || y.i > (1 << 53)) {
				if y.i in big_int_set {
					continue
				}
				if !has_big_num {
					return false, .Ok
				}
			} else if y.kind == .Int {
				if canon_f64(f64(y.i)) in dbl_set {
					continue
				}
				if !has_big_num {
					return false, .Ok
				}
			} else if y.kind == .Double {
				if math.is_nan(y.f) {
					return false, .Ok
				}
				if canon_f64(y.f) in dbl_set {
					continue
				}
				if !has_big_num {
					return false, .Ok
				}
			}
			// Fallback for .Big / large .Node numbers.
			matched := false
			for ax in xs {
				if query.type_of(ax) == .Number {
					c := query.contains(h, ax, y) or_return
					if c {
						matched = true
						break
					}
				}
			}
			if !matched {
				return false, .Ok
			}
		case .String:
			if !has_str {
				return false, .Ok
			}
			sy := query.text_of(y)
			if sy in str_set {
				continue
			}
			matched := false
			for sx in str_items {
				if strings.contains(sx, sy) {
					matched = true
					break
				}
			}
			if !matched {
				return false, .Ok
			}
		case .Bytes, .Array, .Object:
			matched := false
			for ax in other_items {
				if query.type_of(ax) == yt {
					c := query.contains(h, ax, y) or_return
					if c {
						matched = true
						break
					}
				}
			}
			if !matched {
				return false, .Ok
			}
		}
	}
	return true, .Ok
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
		if query.type_of(c) != .Number {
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
		if keys.kind == .Array && query.length_of(h, x) >= 64 {
			if fast_res, fast_ok, fast_status := group_by_string_keys(h, x, keys, b.takes_input); fast_ok {
				return fast_res, fast_status
			}
		}
		if query.length_of(h, x) >= 2 && keys_have_nan(h, keys) {
			return runs_by_with_nan(h, x, keys, .Group, move = b.takes_input)
		}
		return query.runs_by(h, x, keys, .Group, move = b.takes_input)
	case "_unique_by_impl", "unique":
		ksrc := keys if len(args) > 0 else x
		if query.length_of(h, x) >= 2 && keys_have_nan(h, ksrc) {
			return runs_by_with_nan(h, x, keys, .First, move = b.takes_input)
		}
		return query.runs_by(h, x, keys, .First, move = b.takes_input)
	case "_min_by_impl", "min":
		return query.extreme_by(h, x, keys, false)
	}
	return query.extreme_by(h, x, keys, true)
}

@(private = "file")
keys_have_nan :: proc(h: ^query.Heap, ks: query.Value) -> bool #no_bounds_check {
	if ks.kind != .Array {
		return value_has_nan(h, ks)
	}
	for item in query.items_of(ks) {
		k := item
		if k.kind == .Array {
			ki := query.items_of(k)
			if len(ki) == 1 {
				k = ki[0]
			}
		}
		switch k.kind {
		case .Double:
			if math.is_nan(k.f) {
				return true
			}
		case .Int, .Big, .String, .Bytes, .False, .True, .Null, .Absent:
			continue
		case .Array, .Object, .Node, .Overlay:
			if value_has_nan(h, k) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
value_has_nan :: proc(h: ^query.Heap, root: query.Value) -> bool {
	if root.kind == .Double {
		return math.is_nan(root.f)
	}
	t := query.type_of(root)
	if t == .Number {
		return math.is_nan(query.as_f64(root))
	}
	if t != .Array && t != .Object {
		return false
	}
	limit := query.depth_limit(h)
	stack := make([dynamic]query.Value, 0, 16, h.allocator)
	defer {
		for v in stack {
			query.release(h, v)
		}
		delete(stack)
	}
	append(&stack, query.retain(root))
	for len(stack) > 0 {
		v := pop(&stack)
		vt := query.type_of(v)
		if vt == .Number {
			is_n := math.is_nan(query.as_f64(v))
			query.release(h, v)
			if is_n {
				return true
			}
			continue
		}
		if (vt != .Array && vt != .Object) || len(stack) >= limit {
			query.release(h, v)
			continue
		}
		if v.kind == .Array {
			for el in query.items_of(v) {
				switch el.kind {
				case .Double:
					if math.is_nan(el.f) {
						query.release(h, v)
						return true
					}
				case .Int, .Big, .String, .Bytes, .False, .True, .Null, .Absent:
				case .Array, .Object, .Node, .Overlay:
					append(&stack, query.retain(el))
				}
			}
		} else if v.kind == .Object {
			for e in query.entries_of(v) {
				switch e.value.kind {
				case .Double:
					if math.is_nan(e.value.f) {
						query.release(h, v)
						return true
					}
				case .Int, .Big, .String, .Bytes, .False, .True, .Null, .Absent:
				case .Array, .Object, .Node, .Overlay:
					append(&stack, query.retain(e.value))
				}
			}
		} else {
			c, cs := query.cursor_open(h, v)
			if cs == .Ok {
				for {
					ck, cv, more, ns := query.cursor_next(h, &c)
					if ns != .Ok || !more {
						break
					}
					query.release(h, ck)
					append(&stack, cv)
				}
				query.cursor_close(&c)
			} else {
				query.clear_error(h)
			}
		}
		query.release(h, v)
	}
	return false
}

@(private = "file")
runs_by_with_nan :: proc(h: ^query.Heap, x, keys: query.Value, pick: query.Run_Pick, move: bool) -> (res: query.Value, status: query.Status) {
	xs: query.Value
	if move && x.kind == .Array {
		xs = x
	} else {
		xs, status = query.built(h, x)
		if move {
			query.release(h, x)
		}
		if status != .Ok {
			return query.NULL, status
		}
	}
	defer query.release(h, xs)
	ks: query.Value
	if keys.kind == .Absent {
		ks = query.retain(xs)
	} else {
		ks = query.built(h, keys) or_return
	}
	defer query.release(h, ks)
	items := query.items_of(xs)
	kitems := query.items_of(ks)
	n := len(items)
	if n == 0 {
		return query.make_array(h, 0)
	}
	idx_arr := query.make_array(h, n) or_return
	for i in 0 ..< n {
		if s := query.append_owned(h, &idx_arr, query.int_value(i64(i))); s != .Ok {
			query.release(h, idx_arr)
			return query.NULL, s
		}
	}
	sorted_idx := query.sort_by(h, idx_arr, ks, move = true) or_return
	defer query.release(h, sorted_idx)
	sitems := query.items_of(sorted_idx)
	out := query.make_array(h, 0) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	if pick == .Group {
		for at := 0; at < n; {
			end := at + 1
			for end < n {
				prev_k := kitems[int(sitems[end - 1].i)]
				cur_k := kitems[int(sitems[end].i)]
				eq := jq_equal(h, prev_k, cur_k) or_return
				if !eq {
					break
				}
				end += 1
			}
			run := query.make_array(h, end - at) or_return
			for k in at ..< end {
				if s := query.append_owned(h, &run, query.retain(items[int(sitems[k].i)])); s != .Ok {
					query.release(h, run)
					return query.NULL, s
				}
			}
			query.append_owned(h, &out, run) or_return
			at = end
		}
	} else {
		for at := 0; at < n; at += 1 {
			if at > 0 {
				prev_k := kitems[int(sitems[at - 1].i)]
				cur_k := kitems[int(sitems[at].i)]
				eq := jq_equal(h, prev_k, cur_k) or_return
				if eq {
					continue
				}
			}
			query.append_owned(h, &out, query.retain(items[int(sitems[at].i)])) or_return
		}
	}
	return out, .Ok
}

@(private = "file")
hash_group_key :: #force_inline proc "contextless" (s: string) -> u64 {
	x := u64(0xCBF29CE484222325)
	for c in transmute([]u8)s {
		x = (x ~ u64(c)) * 0x100000001B3
	}
	return x
}

@(private = "file")
sort_group_perm :: proc(groups: []Group_Bucket, perm: []int) #no_bounds_check {
	n := len(perm)
	if n <= 32 {
		for i in 1 ..< n {
			k := perm[i]
			ks := groups[k].key
			j := i
			for j > 0 && groups[perm[j - 1]].key > ks {
				perm[j] = perm[j - 1]
				j -= 1
			}
			perm[j] = k
		}
		return
	}
	sift :: proc(groups: []Group_Bucket, perm: []int, root, end: int) #no_bounds_check {
		r := root
		for child := 2 * r + 1; child < end; child = 2 * r + 1 {
			if child + 1 < end && groups[perm[child]].key < groups[perm[child + 1]].key {
				child += 1
			}
			if groups[perm[r]].key >= groups[perm[child]].key {
				return
			}
			perm[r], perm[child] = perm[child], perm[r]
			r = child
		}
	}
	for start := (n - 2) / 2; start >= 0; start -= 1 {
		sift(groups, perm, start, n)
	}
	for end := n - 1; end > 0; end -= 1 {
		perm[0], perm[end] = perm[end], perm[0]
		sift(groups, perm, 0, end)
	}
}

@(private = "file")
Group_Bucket :: struct {
	key:        string,
	hash:       u64,
	head, tail: i32,
	count:      int,
}

// Fast O(n + G log G) grouping when all keys are flat plain strings with low/medium cardinality.
@(private = "file")
group_by_string_keys :: proc(h: ^query.Heap, x, keys: query.Value, move: bool) -> (res: query.Value, ok: bool, status: query.Status) #no_bounds_check {
	kitems := query.items_of(keys)
	n := len(kitems)
	if n < 64 || (x.kind != .Array && x.kind != .Node && x.kind != .Overlay) {
		return {}, false, .Ok
	}
	alloc := query.heap_allocator(h)
	table := make([]u32, 128, alloc)
	next_idx := make([]i32, n, alloc)
	if table == nil || next_idx == nil {
		delete(table, alloc)
		delete(next_idx, alloc)
		return {}, false, .Ok
	}
	defer {
		delete(table, alloc)
		delete(next_idx, alloc)
	}
	groups := make([dynamic]Group_Bucket, 0, 32, alloc)
	defer delete(groups)

	probe_empty :: #force_inline proc "contextless" (tbl: []u32, hv, mask: u64) -> int #no_bounds_check {
		at := int(hv & mask)
		for tbl[at] != 0 {
			at = (at + 1) & int(mask)
		}
		return at
	}

	max_groups := max(n / 2, 64)
	mask := u64(len(table) - 1)
	for k, i in kitems {
		s, is_str := query.plain_text_of(k)
		if !is_str {
			return {}, false, .Ok
		}
		hv := hash_group_key(s)
		at := int(hv & mask)
		found := -1
		for slot := table[at]; slot != 0; slot = table[at] {
			gi := int(slot - 1)
			if groups[gi].hash == hv && groups[gi].key == s {
				found = gi
				break
			}
			at = (at + 1) & int(mask)
		}
		next_idx[i] = -1
		if found >= 0 {
			g := &groups[found]
			next_idx[g.tail] = i32(i)
			g.tail = i32(i)
			g.count += 1
			continue
		}
		if len(groups) >= max_groups {
			return {}, false, .Ok
		}
		if (len(groups) + 1) * 2 > len(table) {
			new_tbl := make([]u32, len(table) * 2, alloc)
			if new_tbl == nil {
				return {}, false, .Ok
			}
			new_mask := u64(len(new_tbl) - 1)
			for &gb, gidx in groups {
				new_tbl[probe_empty(new_tbl, gb.hash, new_mask)] = u32(gidx + 1)
			}
			delete(table, alloc)
			table, mask = new_tbl, new_mask
			at = probe_empty(table, hv, mask)
		}
		if _, aerr := append(&groups, Group_Bucket{key = s, hash = hv, head = i32(i), tail = i32(i), count = 1}); aerr != nil {
			return {}, false, .Ok
		}
		table[at] = u32(len(groups))
	}

	ng := len(groups)
	perm := make([]int, ng, alloc)
	if perm == nil {
		return {}, false, .Ok
	}
	defer delete(perm, alloc)
	for i in 0 ..< ng {
		perm[i] = i
	}
	sort_group_perm(groups[:], perm)

	xs, xs_owned := x, move
	if x.kind != .Array {
		bs: query.Status
		xs, bs = query.built(h, x)
		if move {
			query.release(h, x)
		}
		xs_owned = true
		if bs != .Ok {
			return query.NULL, true, bs
		}
	}
	defer if xs_owned {
		query.release(h, xs)
	}

	src_items := query.items_of(xs)
	out, os := query.make_array(h, ng)
	if os != .Ok {
		return query.NULL, true, os
	}
	can_move := xs_owned && query.unique(xs)
	for gi, rank in perm {
		g := &groups[gi]
		run, rs := query.make_array(h, g.count)
		if rs != .Ok {
			query.release(h, out)
			return query.NULL, true, rs
		}
		for idx := g.head; idx >= 0; idx = next_idx[idx] {
			el := src_items[idx] if can_move else query.retain(src_items[idx])
			if as := query.append_owned(h, &run, el); as != .Ok {
				if can_move {
					for p := g.head; p != idx; p = next_idx[p] {
						src_items[p] = query.NULL
					}
					for prev_gi in perm[:rank] {
						for p := groups[prev_gi].head; p >= 0; p = next_idx[p] {
							src_items[p] = query.NULL
						}
					}
				}
				query.release(h, run)
				query.release(h, out)
				return query.NULL, true, as
			}
		}
		if as := query.append_owned(h, &out, run); as != .Ok {
			query.release(h, out)
			return query.NULL, true, as
		}
	}
	if can_move {
		for &el in src_items {
			el = query.NULL
		}
	}
	return out, true, .Ok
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
	case "have_literal_numbers", "have_decnum":
		return query.TRUE, .Ok
	case "input_line_number":
		return query.int_value(m.hooks.input_line_number(m.hooks.data) if m.hooks != nil && m.hooks.input_line_number != nil else 0), .Ok
	case "input_filename":
		if m.hooks != nil && m.hooks.input_filename != nil {
			return m.hooks.input_filename(m.hooks.data, m.h)
		}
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
	out := query.make_array(h, len(BUILTINS)) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	for &e in BUILTINS {
		if len(e.name) > 0 && e.name[0] != '_' {
			query.append_owned(h, &out, name_arity(h, e.name, int(e.arity)) or_return) or_return
		}
	}
	for d := m.prog.prelude; d != nil; d = d.a {
		if fn := d.fn; len(fn.name) > 0 && fn.name[0] != '_' {
			query.append_owned(h, &out, name_arity(h, fn.name, len(fn.params)) or_return) or_return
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
	at := query.search_sorted(m.h, x, args[0]) or_return
	return query.int_value(at), .Ok
}
