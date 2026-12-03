// Struct tag parsing (the `stury` key, a format's own key and the model rules) and compile-time satisfiability checks.
package model

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

@(private)
Value_Kind :: enum u8 { Text, Integer, Float, List, Map }
@(private)
Value_Kinds :: bit_set[Value_Kind; u8]
// What a tag's rules apply to: the kinds a value may take, the fixed count of an array, the `[min, max]` text of an
// integer type's range, and whether the value can be null.
@(private)
Subject :: struct { kinds: Value_Kinds, length: Maybe(u64), limits: Maybe([2]string), nilable: bool }
@(private)
Member_Rule :: struct { rules: rules.Rules, optional, not_null, secret: bool, access: Access, validators: [dynamic]string, refused: string }
// A member's tag under a format's key: `name,flag,flag` as `lib/ops/typed` reads it, a backslash in the name making the
// byte after it literal, or `-` to leave the member out. `refused` is the first flag no load or dump reads.
@(private)
Format_Tag :: struct { name, refused: string, has_name, skip, omit_empty, omit_unset, required, unknown, secret: bool }

// The tag key every format reads where a member has no tag under the format's own, as `lib/ops/typed` reads it.
@(private)
SHARED_TAG :: "stury"

// `secret` spelled exactly may stand first under the shared key, where it names no member, and `\secret` names one.
// A name with an escape is unescaped into `scratch`. When a format's own key supplied the tag, the shared key is still
// scanned for a `secret` flag, since a member is secret for every format.
@(private)
parse_format_tag :: proc(raw_tag, tag_key: string, scratch: runtime.Allocator) -> (ft: Format_Tag, err: runtime.Allocator_Error) {
	val, found := typed.tag_lookup(raw_tag, tag_key)
	from_stury := tag_key == SHARED_TAG
	if !found && !from_stury { val, found = typed.tag_lookup(raw_tag, SHARED_TAG); from_stury = found }
	if found && val == "-" { ft.skip = true; return }
	i, escaped := 0, false
	for ; i < len(val) && val[i] != ','; i += 1 { if val[i] == '\\' && i + 1 < len(val) { escaped = true; i += 1 } }
	if from_stury && val[:i] == "secret" { ft.secret = true } else if escaped {
		b := strings.builder_make(0, i, scratch) or_return
		for k := 0; k < i; k += 1 { if val[k] == '\\' && k + 1 < i { k += 1 }; strings.write_byte(&b, val[k]) or_return }
		ft.name, ft.has_name = strings.to_string(b), true
	} else if i > 0 { ft.name, ft.has_name = val[:i], true }
	for rest := val[min(i + 1, len(val)):]; len(rest) > 0; {
		part := next_flag(&rest)
		switch part {
		case "":
		case "omitempty": ft.omit_empty = true
		case "omitunset": ft.omit_unset = true
		case "required":  ft.required = true
		case "unknown":   ft.unknown = true
		case "secret":    ft.secret = true
		case:             if ft.refused == "" { ft.refused = part }
		}
	}
	if !from_stury && !ft.secret {
		if sval, sfound := typed.tag_lookup(raw_tag, SHARED_TAG); sfound {
			for rest := sval; len(rest) > 0; { if next_flag(&rest) == "secret" { ft.secret = true; break } }
		}
	}
	return
}

// The next comma-separated flag of `rest`, trimmed, which `rest` no longer holds.
@(private)
next_flag :: proc(rest: ^string) -> string {
	comma := strings.index_byte(rest^, ',')
	part := strings.trim_space(rest[:comma] if comma >= 0 else rest^)
	rest^ = rest[comma + 1:] if comma >= 0 else ""
	return part
}

// The types `kinds_along` is inside of, so a type that holds itself through pointers and unions ends the walk.
@(private)
Kind_Path :: struct { ids: [16]typeid, len: int }

@(private)
value_kinds :: proc(ti: ^runtime.Type_Info, reg: ^Registry) -> Value_Kinds {
	path: Kind_Path
	return kinds_along(ti, reg, &path)
}

// A type met again on the path adds nothing to its own kinds, and a path past the array is cut, no real type nests so deep.
@(private)
kinds_along :: proc(ti: ^runtime.Type_Info, reg: ^Registry, path: ^Kind_Path) -> (k: Value_Kinds) {
	if ti == nil || path.len == len(path.ids) { return {} }
	for id in path.ids[:path.len] { if id == ti.id { return {} } }
	path.ids[path.len] = ti.id; path.len += 1
	defer path.len -= 1
	id := carried(reg, ti.id)
	if c, is_carrier := carrier_of(id); is_carrier { return c.subject }
	if id != ti.id { return kinds_along(type_info_of(id), reg, path) }
	if is_number_text_type(ti) { return {.Float} }
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_String:  k = {.Text}
	case ^runtime.Type_Info_Integer: k = {.Integer}
	case ^runtime.Type_Info_Float:   k = {.Float}
	case ^runtime.Type_Info_Slice:   k = {.Text} if runtime.type_info_base(ti).id == []u8 else {.List}
	case ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Array, ^runtime.Type_Info_Enumerated_Array, ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array, ^runtime.Type_Info_Bit_Set: k = {.List}
	case ^runtime.Type_Info_Map:     k = {.Map}
	case ^runtime.Type_Info_Pointer: k = kinds_along(v.elem, reg, path)
	case ^runtime.Type_Info_Union:   for arm in v.variants { k += kinds_along(arm, reg, path) }
	}
	return
}

@(private)
subject_of :: proc(ti: ^runtime.Type_Info, reg: ^Registry) -> (s: Subject) {
	if ti == nil { return }
	s.kinds = value_kinds(ti, reg)
	s.nilable = held_type(ti) != nil || is_number_text_type(ti)
	if str, is_str := runtime.type_info_base(ti).variant.(^runtime.Type_Info_String); is_str && str.is_cstring { s.nilable = true }
	base := held_base(ti)
	#partial switch v in runtime.type_info_base(base).variant {
	case ^runtime.Type_Info_Array:            s.length = u64(v.count)
	case ^runtime.Type_Info_Enumerated_Array: if !v.is_sparse { s.length = u64(v.count) }
	case ^runtime.Type_Info_Integer:          if base.size <= 8 { s.limits = LIMITS[intrinsics.count_trailing_zeros(base.size) + (0 if v.signed else 4)] }
	}
	return
}

// `subject_of` indexes `LIMITS` by log2 of the size, the unsigned sizes four on, and `describe` by `Type_Kind`.
#assert(len(LIMITS) == 8 && int(Type_Kind.U64) - int(Type_Kind.I8) == 7 && int(Type_Kind.U8) - int(Type_Kind.I8) == 4)
// Reads the comma-separated items of a model tag into `r`, `r.refused` naming the first item that cannot hold. With
// `swallows`, a `pattern=` that holds a later valid item is refused too, since its comma is as likely a rule separator as
// part of the regex.
@(private)
read_tag :: proc(tag: string, subject: Subject, member: bool, r: ^Member_Rule, scratch: runtime.Allocator, swallows := false) -> bool {
	for rest := tag; len(rest) > 0; {
		item := rest
		if pattern, is_pattern := keyed(strings.trim_left_space(rest), "pattern"); !is_pattern {
			comma := strings.index_byte(rest, ',')
			item, rest = rest[:comma] if comma >= 0 else rest, rest[comma + 1:] if comma >= 0 else ""
		} else {
			rest = ""
			if swallows && holds_item(pattern, scratch) { r.refused = strings.trim_space(item); return false }
		}
		item = strings.trim_space(item)
		if len(item) > 0 && !read_item(item, subject, member, r, scratch) { r.refused = item; return false }
	}
	return true
}

// Whether a comma-separated piece after the first in `pattern` reads as a rule item of its own.
@(private)
holds_item :: proc(pattern: string, scratch: runtime.Allocator) -> bool {
	any_value := Subject{kinds = {.Text, .Integer, .Float, .List, .Map}, nilable = true}
	rest := pattern
	for comma := strings.index_byte(rest, ','); comma >= 0; comma = strings.index_byte(rest, ',') {
		rest = rest[comma + 1:]
		next := strings.index_byte(rest, ',')
		item := strings.trim_space(rest[:next] if next >= 0 else rest)
		tmp: Member_Rule
		if len(item) > 0 && read_item(item, any_value, true, &tmp, scratch) { return true }
	}
	return false
}

@(private)
keyed :: proc(item, key: string) -> (value: string, ok: bool) {
	if !strings.has_prefix(item, key) { return }
	rest := strings.trim_left_space(item[len(key):])
	if !strings.has_prefix(rest, "=") { return }
	return strings.trim_space(rest[1:]), true
}

@(private)
valid_validator_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 { return false }
	for c in transmute([]u8)name {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.' || c == ':' || c == '/') { return false }
	}
	return true
}

@(private)
read_item :: proc(item: string, subject: Subject, member: bool, r: ^Member_Rule, scratch: runtime.Allocator) -> bool {
	kinds := subject.kinds
	switch {
	case item == "optional" && member: r.optional = true; return true
	case item == "not_null" && member: r.not_null = true; return subject.nilable
	case item == "secret" && member:   r.secret = true; return true
	case (item == "read_only" || item == "write_only") && member:
		role := Access.Read_Only if item == "read_only" else .Write_Only
		if r.access != .Read_Write && r.access != role { return false }
		r.access = role; return true
	}
	vname, is_v := keyed(item, "validate")
	if !is_v { vname, is_v = keyed(item, "validator") }
	if is_v {
		if !valid_validator_name(vname) { return false }
		if r.validators.allocator.procedure == nil { r.validators.allocator = scratch }
		for existing in r.validators { if existing == vname { return true } }
		_, err := append(&r.validators, vname); return err == nil
	}
	one: rules.Rules
	format, is_format := keyed(item, "format")
	pattern, is_pattern := keyed(item, "pattern")
	divisor, is_divisor := keyed(item, "multiple_of")
	switch {
	case item == "unique": one.unique = true; if .List not_in kinds { return false }
	case is_format:        one.format, one.assert_format = format, true; if .Text not_in kinds || rules.format_of(format) == .None { return false }
	case is_pattern:       one.pattern = pattern; if .Text not_in kinds || len(pattern) == 0 || regex.refusal(pattern, .Ecma, {}, scratch, scratch).kind != .None { return false }
	case is_divisor:       one.multiple_of = divisor; d := rules.decimal_of(divisor); if !number_fits(divisor, kinds) || d.neg || d.head == "" { return false }
	case strings.has_prefix(item, "len"): if kinds & {.Text, .List, .Map} == {} || !read_counts(strings.trim_space(item[3:]), kinds, &one) { return false }
	case:                  if !read_bounds(item, kinds, &one) { return false }
	}
	base_node := rules.Node{rules = r.rules}
	merged_rules, clash := rules.merged(&base_node, one)
	if clash != "" || unsatisfiable(merged_rules, subject) { return false }
	r.rules = merged_rules
	return true
}

@(private)
unsatisfiable :: proc(r: rules.Rules, subject: Subject) -> bool {
	past :: proc(low, high: string, exclusive: bool) -> bool { order := rules.decimal_compare(rules.decimal_of(low), rules.decimal_of(high)); return order > 0 || (order == 0 && exclusive) }
	if r.minimum != "" && r.maximum != "" && past(r.minimum, r.maximum, r.exclusive_minimum || r.exclusive_maximum) { return true }
	if limits, bounded := subject.limits.?; bounded {
		if (r.minimum != "" && past(r.minimum, limits[1], r.exclusive_minimum)) || (r.maximum != "" && past(limits[0], r.maximum, r.exclusive_maximum)) { return true }
	}
	for c in ([?]struct { low: u64, high: Maybe(u64) }{{r.min_length, r.max_length}, {r.min_items, r.max_items}, {r.min_members, r.max_members}}) {
		if high, bounded := c.high.?; bounded && c.low > high { return true }
	}
	n, fixed := subject.length.?
	return fixed && (r.min_items > n || (r.max_items.? or_else n) < n)
}

@(private)
read_bounds :: proc(item: string, kinds: Value_Kinds, r: ^rules.Rules) -> bool {
	if low, high, upto, ranged := range_of(item); ranged { r.minimum, r.maximum, r.exclusive_maximum = low, high, upto; return number_fits(low, kinds) && number_fits(high, kinds) }
	if len(item) == 0 { return false }
	op := item[:2] if strings.has_prefix(item, ">=") || strings.has_prefix(item, "<=") else item[:1]
	value := strings.trim_space(item[len(op):])
	switch op {
	case ">=", ">": r.minimum, r.exclusive_minimum = value, op == ">"
	case "<=", "<": r.maximum, r.exclusive_maximum = value, op == "<"
	case: return false
	}
	return number_fits(value, kinds)
}

@(private)
read_counts :: proc(text: string, kinds: Value_Kinds, r: ^rules.Rules) -> bool {
	low, high: Maybe(u64)
	if a, b, upto, ranged := range_of(text[1:] if strings.has_prefix(text, "=") else ""); ranged {
		lo, lo_ok := count_of(a); hi, hi_ok := count_of(b)
		if !lo_ok || !hi_ok || (upto && hi == 0) { return false }
		low, high = lo, hi - 1 if upto else hi
	} else {
		op := text[:2] if strings.has_prefix(text, ">=") || strings.has_prefix(text, "<=") else text[:min(len(text), 1)]
		n, ok := count_of(strings.trim_space(text[len(op):]))
		switch {
		case !ok:                                     return false
		case op == "=":                               low, high = n, n
		case op == ">=" || (op == ">" && n < max(u64)): low = n + 1 if op == ">" else n
		case op == "<=" || (op == "<" && n > 0):      high = n - 1 if op == "<" else n
		case:                                         return false
		}
	}
	for at in ([?]struct { kind: Value_Kind, lo: ^u64, hi: ^Maybe(u64) }{{.Text, &r.min_length, &r.max_length}, {.List, &r.min_items, &r.max_items}, {.Map, &r.min_members, &r.max_members}}) {
		if at.kind in kinds { at.lo^ = low.? or_else 0; at.hi^ = high }
	}
	return true
}

@(private)
range_of :: proc(text: string) -> (low, high: string, upto, ok: bool) {
	at := strings.index(text, "..")
	if at < 0 || at + 2 >= len(text) || (text[at + 2] != '=' && text[at + 2] != '<') { return }
	return strings.trim_space(text[:at]), strings.trim_space(text[at + 3:]), text[at + 2] == '<', true
}

@(private)
count_of :: proc(text: string) -> (n: u64, ok: bool) {
	ok = len(text) > 0 && (text[0] != '0' || len(text) == 1)
	for c in transmute([]u8)text {
		ok &&= c >= '0' && c <= '9' && n <= (max(u64) - u64(c - '0')) / 10
		n = n * 10 + u64(c - '0')
	}
	return
}

@(private)
number_fits :: proc(text: string, kinds: Value_Kinds) -> bool {
	if _, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); !ok || kinds & {.Integer, .Float} == {} { return false }
	return .Float in kinds || rules.integral(rules.decimal_of(text))
}
