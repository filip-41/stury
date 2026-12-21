package rules

import "base:runtime"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/regex"
import "stury:lib/base/spell"

Error_Kind :: enum u8 {
	None, Wrong_Kind, Not_Allowed, Below_Minimum, Above_Maximum, Not_Multiple,
	Too_Short, Too_Long, No_Match, Pattern_Undecided, Bad_Format,
	Too_Few, Too_Many, Not_Unique, Not_A_Member, Missing_Field,
	No_Arm, Many_Arms, Duplicate_Key, Foreign_Key, Exceeded, Walk, No_Memory, Bad_Option, Unsupported,
}

Failures :: bit_set[Error_Kind; u64]

@(private = "file")
NON_TRIVIAL_FLAGS :: Leaf_Flags{.Has_Enum, .Xsd_Calendar, .Xsd_Decimal, .Xml_Id, .Xml_Idref}

Bound :: struct {
	set, exclusive, whole: bool,
	int:                   i64,
	exact:                 spell.Decimal,
}

// Compiled scalar/container leaf rules. `minimum.exact`, `maximum.exact`, and `multiple_of` hold interior slices
// into cloned strings in `allocator` alongside `pattern` and `enum_keys`; callers supply a plan arena (there is no
// `leaf_destroy`).
// `.Fast` invariant: `!multiple_of.set && flags & NON_TRIVIAL_FLAGS == {} && (!minimum.set || minimum.whole) && (!maximum.set || maximum.whole)`,
// allowing callers to evaluate `i64` bounds without formatting or parsing decimal text.
Leaf_Flag :: enum u8 {
	Integer_Spelled,
	Has_Enum,
	Constant,
	Fast,
	Xsd_Calendar,
	Xsd_Decimal,
	Xml_Id,
	Xml_Idref,
}

Leaf_Flags :: bit_set[Leaf_Flag; u8]

@(require_results)
leaf_id_role :: #force_inline proc "contextless" (l: ^Leaf) -> Xml_Id_Role {
	has_id := .Xml_Id in l.flags
	has_ref := .Xml_Idref in l.flags
	if has_id && has_ref { return .Idrefs }
	if has_id { return .Id }
	if has_ref { return .Idref }
	return .None
}

Leaf :: struct {
	kinds, plain:             Kinds,
	flags:                    Leaf_Flags,
	formats:                  bit_set[String_Format; u32],
	pattern:                  ^regex.Regex,
	min_length, max_length:   u64,
	enum_keys:                []string,
	min_items, max_items:     u64,
	min_members, max_members: u64,
	minimum, maximum:         Bound,
	multiple_of:              Bound,
}

when size_of(int) == 8 {
	#assert(size_of(Bound) == 96)
	#assert(size_of(Leaf) == 368)
	#assert(offset_of(Leaf, flags) < 64)
	#assert(offset_of(Leaf, enum_keys) + size_of(Leaf{}.enum_keys) <= 64)
}

Programs :: map[string]^regex.Regex

// The program of `expression`, compiled once per `programs`. `expression` is stored uncloned as the map key and
// must outlive `programs` (map-insert OOM only drops cache deduplication). With no `automaton`, a caller that
// searches many texts builds it with `regex.build_automaton`.
@(require_results)
program_of :: proc(programs: ^Programs, expression: string, allocator: runtime.Allocator, scratch := context.allocator, automaton := true) -> (re: ^regex.Regex, err: regex.Error) {
	if programs != nil {
		if kept, seen := programs[expression]; seen { return kept, {} }
	}
	allocated: runtime.Allocator_Error
	if re, allocated = new(regex.Regex, allocator); allocated != nil || re == nil {
		return nil, {.Memory, "out of memory"}
	}
	if re^, err = regex.compile(expression, .Ecma, {}, allocator, scratch, automaton = automaton); err.kind != .None {
		free(re, allocator)
		return nil, err
	}
	if programs != nil {
		_, _ = map_insert(programs, expression, re)
	}
	return re, {}
}

@(require_results)
merged :: proc(n: ^Node, edge: Rules) -> (r: Rules, refused: string) {
	r = n.rules
	r_min, e_min, r_max, e_max: spell.Decimal
	ok: bool
	if r.minimum != "" {
		if r_min, ok = spell.decimal_parse(r.minimum); !ok { return {}, "exclusiveMinimum" if r.exclusive_minimum else "minimum" }
	}
	if edge.minimum != "" {
		if e_min, ok = spell.decimal_parse(edge.minimum); !ok { return {}, "exclusiveMinimum" if edge.exclusive_minimum else "minimum" }
	}
	if r.maximum != "" {
		if r_max, ok = spell.decimal_parse(r.maximum); !ok { return {}, "exclusiveMaximum" if r.exclusive_maximum else "maximum" }
	}
	if edge.maximum != "" {
		if e_max, ok = spell.decimal_parse(edge.maximum); !ok { return {}, "exclusiveMaximum" if edge.exclusive_maximum else "maximum" }
	}
	if r.multiple_of != "" && edge.multiple_of != "" {
		r_mul, rok := spell.decimal_parse(r.multiple_of)
		e_mul, eok := spell.decimal_parse(edge.multiple_of)
		if !rok || !eok || spell.decimal_compare(r_mul, e_mul) != 0 {
			return {}, "multipleOf"
		}
	}
	if r.pattern != "" && edge.pattern != "" && r.pattern != edge.pattern { return {}, "pattern" }
	r_fmt := format_of(r.format)
	e_fmt := format_of(edge.format)
	r_assert := r.assert_format && !r.format_foreign && r_fmt != .None
	e_assert := edge.assert_format && !edge.format_foreign && e_fmt != .None
	if r_assert && e_assert && r_fmt != e_fmt { return {}, "format" }
	if r.markup != .Any && edge.markup != .Any && r.markup != edge.markup { return {}, "markup" }
	tighten_dec(&r.minimum, &r.exclusive_minimum, r_min, edge.minimum, edge.exclusive_minimum, e_min, true)
	tighten_dec(&r.maximum, &r.exclusive_maximum, r_max, edge.maximum, edge.exclusive_maximum, e_max, false)
	r.multiple_of = r.multiple_of if r.multiple_of != "" else edge.multiple_of
	r.pattern = r.pattern if r.pattern != "" else edge.pattern
	if e_assert && !r_assert {
		r.format, r.assert_format, r.format_foreign = edge.format, true, false
	} else if edge.format != "" && r.format == "" {
		r.format, r.assert_format, r.format_foreign = edge.format, edge.assert_format, edge.format_foreign
	}
	r.unique ||= edge.unique
	r.read_only ||= edge.read_only
	r.write_only ||= edge.write_only
	r.markup = r.markup if r.markup != .Any else edge.markup
	r.min_length, r.min_items, r.min_members = max(r.min_length, edge.min_length), max(r.min_items, edge.min_items), max(r.min_members, edge.min_members)
	r.max_length, r.max_items, r.max_members = least(r.max_length, edge.max_length), least(r.max_items, edge.max_items), least(r.max_members, edge.max_members)
	return
}

@(private = "file", require_results)
least :: proc "contextless" (a, b: Maybe(u64)) -> Maybe(u64) {
	x, have_a := a.?
	y, have_b := b.?
	return min(x, y) if have_a && have_b else (a if have_a else b)
}

@(private = "file", require_results)
kind_mask :: proc "contextless" (k: Value_Kind) -> Kinds {
	#partial switch k {
	case .Null:         return {.Null}
	case .True, .False: return {.Bool}
	case .Number:       return {.Integer, .Number}
	case .String:       return {.String}
	case .Bytes:        return {.Bytes}
	}
	return {}
}

// `err` is set when an allocation failed, `refused` names the keyword the leaf cannot judge.
@(require_results)
leaf_of :: proc(n: ^Node, edge := Rules{}, allocator := context.allocator, programs: ^Programs = nil, scratch := context.allocator, automaton := true) -> (l: Leaf, refused: string, err: runtime.Allocator_Error) {
	r := n.rules
	if edge != {} {
		clash: string
		r, clash = merged(n, edge)
		if clash != "" { return {}, clash, nil }
	}
	l, refused, err = kept_leaf(r, n.kinds, allocator, programs, scratch, automaton)
	if n.integer_spelled { l.flags += {.Integer_Spelled} }
	if n.xsd_calendar { l.flags += {.Xsd_Calendar} }
	if n.xsd_decimal { l.flags += {.Xsd_Decimal} }
	switch n.xml_id_role {
	case .None:
	case .Id:     l.flags += {.Xml_Id}
	case .Idref:  l.flags += {.Xml_Idref}
	case .Idrefs: l.flags += {.Xml_Id, .Xml_Idref}
	}
	if n.const_of != nil || n.has_enum { l.flags += {.Has_Enum} }
	if n.const_of != nil { l.flags += {.Constant} }
	if l.flags & NON_TRIVIAL_FLAGS != {} { l.flags -= {.Fast} }
	if .Has_Enum not_in l.flags || refused != "" || err != nil { return }
	if n.const_of != nil {
		if ck := value_kind(n.const_of); ck == .Object || ck == .Array { return l, "const", nil }
	}
	if n.has_enum {
		for v in n.enum_of {
			if vk := value_kind(v); vk == .Object || vk == .Array { return l, "enum", nil }
		}
	}
	if n.const_of != nil {
		c := n.const_of
		ck := value_kind(c)
		ckey, cst := operand_key(c, ck, allocator, scratch)
		if cst != .Ok { return l, refusal(cst, "const") }
		if n.has_enum {
			matched, st := operand_in(ckey, ck, n.enum_of, scratch)
			if st != .Ok || !matched {
				delete(ckey, allocator)
				if st != .Ok { return l, refusal(st, "enum") }
				l.flags -= {.Constant}
				l.plain = {}
				return
			}
		}
		keys, kerr := make([]string, 1, allocator)
		if kerr != nil || len(keys) < 1 {
			delete(ckey, allocator)
			return l, "", .Out_Of_Memory
		}
		keys[0] = ckey
		l.enum_keys, l.plain = keys, l.kinds & kind_mask(ck)
		return
	}
	keys, kerr := make([]string, len(n.enum_of), allocator)
	if kerr != nil || len(keys) < len(n.enum_of) { return l, "", .Out_Of_Memory }
	held: Kinds
	for v, i in n.enum_of {
		k := value_kind(v)
		held += kind_mask(k)
		key, st := operand_key(v, k, allocator, scratch)
		if st != .Ok {
			for s in keys[:i] { delete(s, allocator) }
			delete(keys, allocator)
			return l, refusal(st, "enum")
		}
		keys[i] = key
	}
	l.enum_keys, l.plain = keys, l.kinds & held
	enum_sort(l.enum_keys)
	return
}

@(private = "file", require_results)
kept_leaf :: proc(r: Rules, kinds: Kinds, allocator: runtime.Allocator, programs: ^Programs, scratch: runtime.Allocator, automaton: bool) -> (l: Leaf, refused: string, err: runtime.Allocator_Error) {
	parse_bound :: proc(text: string, excl: bool, kw, ex_kw: string, allocator: runtime.Allocator) -> (b: Bound, refused: string, err: runtime.Allocator_Error) {
		if text == "" { return {}, "", nil }
		if !spell.valid_decimal_text(text) { return {}, ex_kw if excl else kw, nil }
		cloned, cerr := strings.clone(text, allocator)
		if cerr != nil || len(cloned) < len(text) { return {}, "", .Out_Of_Memory }
		return bound_of(cloned, excl), "", nil
	}
	l.kinds, l.plain = kinds, kinds
	if l.minimum, refused, err = parse_bound(r.minimum, r.exclusive_minimum, "minimum", "exclusiveMinimum", allocator); refused != "" || err != nil { return }
	if l.maximum, refused, err = parse_bound(r.maximum, r.exclusive_maximum, "maximum", "exclusiveMaximum", allocator); refused != "" || err != nil { return }
	if r.multiple_of != "" {
		check_d, cok := spell.decimal_parse(r.multiple_of)
		if !cok || check_d.head == "" || check_d.neg || !spell.decimal_divisor_judged(check_d) { return l, "multipleOf", nil }
		cloned, cerr := strings.clone(r.multiple_of, allocator)
		if cerr != nil || len(cloned) < len(r.multiple_of) { return l, "", .Out_Of_Memory }
		l.multiple_of = {exact = spell.decimal_parse(cloned), set = true}
		if whole, ok := spell.decimal_i64(l.multiple_of.exact); ok && whole > 0 { l.multiple_of.whole, l.multiple_of.int = true, whole }
	}
	if !l.multiple_of.set && (!l.minimum.set || l.minimum.whole) && (!l.maximum.set || l.maximum.whole) {
		l.flags += {.Fast}
	}
	l.min_length, l.max_length = r.min_length, r.max_length.? or_else max(u64)
	l.min_items, l.max_items = r.min_items, r.max_items.? or_else max(u64)
	l.min_members, l.max_members = r.min_members, r.max_members.? or_else max(u64)
	if r.assert_format && !r.format_foreign { l.formats = {format_of(r.format)} - {.None} }
	if r.pattern != "" {
		rerr: regex.Error
		if l.pattern, rerr = program_of(programs, r.pattern, allocator, scratch, automaton); rerr.kind == .Memory { return l, "", .Out_Of_Memory }
		if rerr.kind != .None { return l, "pattern", nil }
	}
	return
}

@(require_results)
trivial :: proc "contextless" (l: ^Leaf) -> bool {
	return l.kinds == EVERY_KIND &&
		l.flags & NON_TRIVIAL_FLAGS == {} &&
		!l.minimum.set &&
		!l.maximum.set &&
		!l.multiple_of.set &&
		l.pattern == nil &&
		l.formats == {} &&
		l.min_length == 0 &&
		l.max_length == max(u64) &&
		l.min_items == 0 &&
		l.max_items == max(u64) &&
		l.min_members == 0 &&
		l.max_members == max(u64)
}

@(private = "file", require_results)
judge_string_core :: #force_inline proc(l: ^Leaf, text: string, scratch: ^regex.Scratch, steps: u64) -> (fails: Failures, regex_err: regex.Error) {
	if l.min_length > 0 || l.max_length < max(u64) {
		n := u64(kernel.count_chars(transmute([]u8)text))
		if n < l.min_length { fails += {.Too_Short} }
		if n > l.max_length { fails += {.Too_Long} }
	}
	if l.pattern != nil {
		found: bool
		found, regex_err = regex.search(l.pattern, text, 0, nil, scratch, steps)
		if regex_err.kind != .None { fails += {.Pattern_Undecided} } else if !found { fails += {.No_Match} }
	}
	// XSD date/dateTime/dateTimeStamp patterns cannot prove leap years, so check the calendar day too.
	if .Xsd_Calendar in l.flags && .No_Match not_in fails && !spell.is_xsd_calendar_date(text) {
		fails += {.No_Match}
	}
	return
}

@(private = "file", require_results)
judge_string_formats :: #force_no_inline proc(formats: String_Formats, text: string, format_scratch: runtime.Allocator) -> (fails: Failures) {
	for f in formats {
		ok, oom := format_valid(f, text, format_scratch)
		if oom {
			fails += {.No_Memory}
			break
		}
		if !ok {
			fails += {.Bad_Format}
			break
		}
	}
	return
}

@(require_results)
judge_string :: proc(l: ^Leaf, text: string, scratch: ^regex.Scratch, steps: u64 = 0, format_scratch := context.allocator) -> (fails: Failures, regex_err: regex.Error) {
	fails, regex_err = judge_string_core(l, text, scratch, steps)
	if l.formats != {} {
		fails += judge_string_formats(l.formats, text, format_scratch)
	}
	return
}

@(cold, require_results)
judge_string_skip :: #force_no_inline proc(l: ^Leaf, text: string, scratch: ^regex.Scratch, steps: u64, format_scratch: runtime.Allocator, skip_formats: String_Formats) -> (fails: Failures, regex_err: regex.Error) {
	fails, regex_err = judge_string_core(l, text, scratch, steps)
	if rem := l.formats - skip_formats; rem != {} {
		fails += judge_string_formats(rem, text, format_scratch)
	}
	return
}

@(require_results)
judge_bytes :: proc "contextless" (l: ^Leaf, data: []u8) -> (fails: Failures) {
	n := u64(len(data))
	if n < l.min_length { fails += {.Too_Short} }
	if n > l.max_length { fails += {.Too_Long} }
	return
}

// The failures of `l` for a container of kind `want`, before its members are counted. A leaf's `enum` holds only
// scalars, so no container is a member.
@(require_results)
judge_container :: #force_inline proc "contextless" (l: ^Leaf, want: Kind) -> (fails: Failures) {
	if l.kinds == {} { return {.Not_Allowed} }
	if want not_in l.kinds { fails += {.Wrong_Kind} }
	if .Has_Enum in l.flags { fails += {.Not_A_Member} }
	return
}

@(require_results)
judge_count ::#force_inline proc "contextless" (n, low, high: u64) -> (fails: Failures) {
	if n < low { fails += {.Too_Few} }
	if n > high { fails += {.Too_Many} }
	return
}

@(private = "file", rodata)
KIND_NAMES := [Kind]string {
	.Null = "null", .Bool = "boolean", .Integer = "integer", .Number = "number",
	.String = "string", .Bytes = "bytes", .Array = "array", .Object = "object",
}

@(private = "file", require_results)
bound_spec :: proc "contextless" (l: ^Leaf, kind: Error_Kind, members: bool) -> (pfx: string, val: u64, noun: string, signed, ok: bool) {
	#partial switch kind {
	case .Too_Short: return "at least ", l.min_length, " byte" if l.kinds - {.Null} == {.Bytes} else " character", false, true
	case .Too_Long:  return "at most ", l.max_length, " byte" if l.kinds - {.Null} == {.Bytes} else " character", false, true
	case .Too_Few:   return "at least ", l.min_members if members else l.min_items, " member" if members else " element", false, true
	case .Too_Many:  return "at most ", l.max_members if members else l.max_items, " member" if members else " element", false, true
	case .Below_Minimum, .Above_Maximum:
		low := kind == .Below_Minimum
		x := l.minimum if low else l.maximum
		if x.whole {
			pfx = ("greater than " if low else "less than ") if x.exclusive else ("at least " if low else "at most ")
			return pfx, u64(x.int), "", true, true
		}
	}
	return "", 0, "", false, false
}

// Formats the expected operand for a leaf failure, writing integer bounds directly into `buf` without allocating
// when `buf` has enough room (>= 64 bytes). Sets `owned = true` when the result was allocated in `allocator`.
@(require_results)
operand_text_buf :: proc(l: ^Leaf, kind: Error_Kind, members: bool, buf: []u8, allocator: runtime.Allocator) -> (text: string, owned: bool) {
	if pfx, v, noun, signed, ok := bound_spec(l, kind, members); ok {
		if len(buf) >= len(pfx) + max(24, 21 + len(noun) + 1) {
			pos := copy(buf, pfx)
			pos += spell.put_i64(raw_data(buf[pos:]), i64(v)) if signed else spell.put_u64(raw_data(buf[pos:]), v)
			if len(noun) > 0 {
				pos += copy(buf[pos:], noun)
				if v != 1 { buf[pos] = 's'; pos += 1 }
			}
			return string(buf[:pos]), false
		}
	} else if kind != .Wrong_Kind && kind != .Below_Minimum && kind != .Above_Maximum {
		return "", false
	}
	s := operand_text(l, kind, members, allocator)
	return s, len(s) > 0
}

@(require_results)
operand_text :: proc(l: ^Leaf, kind: Error_Kind, members: bool, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	if pfx, v, noun, signed, ok := bound_spec(l, kind, members); ok {
		strings.write_string(&b, pfx)
		if signed { strings.write_i64(&b, i64(v)) } else { strings.write_u64(&b, v) }
		if len(noun) > 0 {
			strings.write_string(&b, noun)
			if v != 1 { strings.write_byte(&b, 's') }
		}
		return strings.to_string(b)
	}
	#partial switch kind {
	case .Wrong_Kind:
		kinds := l.kinds - ({.Integer} if .Number in l.kinds else {})
		k := 0
		for kd in kinds {
			strings.write_string(&b, (" or " if k == card(kinds) - 1 else ", ") if k > 0 else "")
			strings.write_string(&b, KIND_NAMES[kd])
			k += 1
		}
	case .Below_Minimum, .Above_Maximum:
		low := kind == .Below_Minimum
		x := l.minimum if low else l.maximum
		strings.write_string(&b, ("greater than " if low else "less than ") if x.exclusive else ("at least " if low else "at most "))
		write_decimal(&b, x.exact)
	}
	return strings.to_string(b)
}

@(private = "file", require_results)
tighter_dec :: proc "contextless" (dx, dy: spell.Decimal, strict_x, strict_y, lower: bool) -> int {
	order := spell.decimal_compare(dx, dy)
	order = order if lower else -order
	if order != 0 { return order }
	if strict_x != strict_y { return 1 if strict_x else -1 }
	return 0
}

@(private = "file")
tighten_dec :: proc(have: ^string, flag: ^bool, d_have: spell.Decimal, text: string, strict: bool, d_text: spell.Decimal, lower: bool) {
	if text != "" && (have^ == "" || tighter_dec(d_text, d_have, strict, flag^, lower) > 0) { have^, flag^ = text, strict }
}

@(require_results)
tighter :: proc "contextless" (x, y: string, strict_x, strict_y, lower: bool) -> int {
	return tighter_dec(spell.decimal_parse(x), spell.decimal_parse(y), strict_x, strict_y, lower)
}

@(private = "file", require_results)
bound_of :: proc "contextless" (text: string, exclusive: bool) -> (b: Bound) {
	b.set, b.exclusive, b.exact = true, exclusive, spell.decimal_parse(text)
	b.int, b.whole = spell.decimal_i64(b.exact)
	return
}

// Requires validated/normalized decimal `text` (invalid text parses as `0`).
@(require_results)
judge_number :: proc "contextless" (l: ^Leaf, text: string, small: Maybe(i64)) -> (fails: Failures) {
	if !l.minimum.set && !l.maximum.set && !l.multiple_of.set { return }
	if v, is_small := small.?; is_small {
		if (!l.minimum.set || l.minimum.whole) && (!l.maximum.set || l.maximum.whole) && (!l.multiple_of.set || l.multiple_of.whole) {
			if l.minimum.set && (v < l.minimum.int || v == l.minimum.int && l.minimum.exclusive) {
				fails += {.Below_Minimum}
			}
			if l.maximum.set && (v > l.maximum.int || v == l.maximum.int && l.maximum.exclusive) {
				fails += {.Above_Maximum}
			}
			if l.multiple_of.set && v % l.multiple_of.int != 0 {
				fails += {.Not_Multiple}
			}
			return
		}
	}
	return judge_number_decimal(l, text, small)
}

@(private = "file", require_results)
judge_number_decimal :: #force_no_inline proc "contextless" (l: ^Leaf, text: string, small: Maybe(i64)) -> (fails: Failures) {
	v, is_small := small.?
	d := spell.decimal_parse(text)
	if l.minimum.set {
		if order := bound_order(&l.minimum, v, is_small, &d); order < 0 || order == 0 && l.minimum.exclusive {
			fails += {.Below_Minimum}
		}
	}
	if l.maximum.set {
		if order := bound_order(&l.maximum, v, is_small, &d); order > 0 || order == 0 && l.maximum.exclusive {
			fails += {.Above_Maximum}
		}
	}
	if l.multiple_of.set {
		if is_small && l.multiple_of.whole {
			if v % l.multiple_of.int != 0 { fails += {.Not_Multiple} }
		} else if whole, _ := spell.decimal_multiple_of(d, l.multiple_of.exact); !whole {
			fails += {.Not_Multiple}
		}
	}
	return
}

// Formats `"0.00...01"` with `scale` fractional digits into `buf` (requires `1 <= scale <= 38`).
@(require_results)
decimal_step :: proc "contextless" (buf: ^[64]u8, scale: int) -> string {
	buf[0], buf[1] = '0', '.'
	for i in 0 ..< scale - 1 { buf[2 + i] = '0' }
	buf[2 + scale - 1] = '1'
	return string(buf[:2 + scale])
}

// Formats `"-999..."` (`scale == 0`), `"-0.999..."` (`int_digits == 0`), or `"-999.999"` into `buf`.
// Requires `int_digits >= 0`, `scale >= 0`, and `int_digits + scale <= 38`.
@(require_results)
decimal_nines :: proc "contextless" (buf: ^[65]u8, int_digits: int, scale := 0) -> string {
	buf[0] = '-'
	pos := 1
	if scale == 0 {
		for _ in 0 ..< int_digits { buf[pos] = '9'; pos += 1 }
		return string(buf[:pos])
	}
	if int_digits == 0 {
		buf[pos] = '0'; pos += 1
	} else {
		for _ in 0 ..< int_digits { buf[pos] = '9'; pos += 1 }
	}
	buf[pos] = '.'; pos += 1
	for _ in 0 ..< scale { buf[pos] = '9'; pos += 1 }
	return string(buf[:pos])
}

@(private = "file", require_results)
bound_order :: #force_inline proc "contextless" (b: ^Bound, small: i64, is_small: bool, d: ^spell.Decimal) -> int {
	if is_small && b.whole { return -1 if small < b.int else (1 if small > b.int else 0) }
	return spell.decimal_compare(d^, b.exact)
}
