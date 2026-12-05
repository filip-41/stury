package rules

import "base:runtime"
import "core:slice"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

Error_Kind :: enum u8 {
	None, Wrong_Kind, Not_Allowed, Below_Minimum, Above_Maximum, Not_Multiple,
	Too_Short, Too_Long, No_Match, Pattern_Undecided, Bad_Format,
	Too_Few, Too_Many, Not_Unique, Not_A_Member, Missing_Field,
	No_Arm, Many_Arms, Duplicate_Key, Exceeded, Walk, No_Memory, Bad_Option, Unsupported,
}

Failures :: bit_set[Error_Kind; u64]

// `multipleOf`: `whole` is `exact` when that is a whole number from 1 to `max(i64)`, else 0.
Divisor :: struct {
	exact: Decimal,
	set:   bool,
	whole: i64,
}

Bound :: struct {
	set, exclusive, whole: bool,
	int:                   i64,
	exact:                 Decimal,
}

// Compiled scalar/container leaf rules. `minimum.exact`, `maximum.exact`, and `multiple_of` hold interior slices
// into cloned strings in `allocator` alongside `pattern` and `enum_keys`; callers supply a plan arena (there is no
// `leaf_destroy`).
// `fast` invariant: `!multiple_of.set && !has_enum && (!minimum.set || minimum.whole) && (!maximum.set || maximum.whole)`,
// allowing callers to evaluate `i64` bounds without formatting or parsing decimal text.
Leaf :: struct {
	kinds, plain:              Kinds,
	integer_spelled, has_enum: bool,
	formats:                   bit_set[String_Format; u32],
	pattern:                   ^regex.Regex,
	min_length, max_length:    u64,
	enum_keys:                 []string,
	constant, fast:            bool,
	min_items, max_items:      u64,
	min_members, max_members:  u64,
	minimum, maximum:          Bound,
	multiple_of:               Divisor,
}

when size_of(int) == 8 {
	#assert(size_of(Bound) == 96)
	#assert(size_of(Leaf) == 384)
	#assert(offset_of(Leaf, fast) < 64)
	#assert(offset_of(Leaf, enum_keys) + size_of(Leaf{}.enum_keys) <= 64)
}

Programs :: map[string]^regex.Regex

// The program of `expression`, compiled once per `programs`. With no `automaton`, a caller that searches many texts
// builds it with `regex.build_automaton`.
@(require_results)
program_of :: proc(programs: ^Programs, expression: string, allocator: runtime.Allocator, scratch := context.allocator, automaton := true) -> (re: ^regex.Regex, err: regex.Error) {
	if programs != nil {
		if kept, seen := programs[expression]; seen { return kept, {} }
	}
	allocated: runtime.Allocator_Error
	if re, allocated = new(regex.Regex, allocator); allocated != nil {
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
	if r.minimum != "" && !valid_decimal_text(r.minimum) {
		return {}, "exclusiveMinimum" if r.exclusive_minimum else "minimum"
	}
	if edge.minimum != "" && !valid_decimal_text(edge.minimum) {
		return {}, "exclusiveMinimum" if edge.exclusive_minimum else "minimum"
	}
	if r.maximum != "" && !valid_decimal_text(r.maximum) {
		return {}, "exclusiveMaximum" if r.exclusive_maximum else "maximum"
	}
	if edge.maximum != "" && !valid_decimal_text(edge.maximum) {
		return {}, "exclusiveMaximum" if edge.exclusive_maximum else "maximum"
	}
	if r.multiple_of != "" && edge.multiple_of != "" {
		if !valid_decimal_text(r.multiple_of) || !valid_decimal_text(edge.multiple_of) || decimal_compare(decimal_of(r.multiple_of), decimal_of(edge.multiple_of)) != 0 {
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
	tighten(&r.minimum, &r.exclusive_minimum, edge.minimum, edge.exclusive_minimum, true)
	tighten(&r.maximum, &r.exclusive_maximum, edge.maximum, edge.exclusive_maximum, false)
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
	l.integer_spelled = n.integer_spelled
	l.has_enum, l.constant = n.const_of != nil || n.has_enum, n.const_of != nil
	l.fast &&= !l.has_enum
	if !l.has_enum || refused != "" || err != nil { return }
	if c, has := n.const_of.?; has {
		if ck := value_kind(c); ck == .Object || ck == .Array { return l, "const", nil }
	}
	if n.has_enum {
		for v in n.enum_of {
			if vk := value_kind(v); vk == .Object || vk == .Array { return l, "enum", nil }
		}
	}
	if c, has := n.const_of.?; has {
		ck := value_kind(c)
		ckey, cst := operand_key(c, ck, allocator, scratch)
		if cst != .Ok { return l, refusal(cst, "const") }
		if n.has_enum {
			matched, st := operand_in(ckey, ck, n.enum_of, scratch)
			if st != .Ok || !matched {
				delete(ckey, allocator)
				if st != .Ok { return l, refusal(st, "enum") }
				l.constant = false
				l.plain = {}
				return
			}
		}
		keys, kerr := make([]string, 1, allocator)
		if kerr != nil {
			delete(ckey, allocator)
			return l, "", .Out_Of_Memory
		}
		keys[0] = ckey
		l.enum_keys, l.plain = keys, l.kinds & kind_mask(ck)
		return
	}
	keys, kerr := make([]string, len(n.enum_of), allocator)
	if kerr != nil { return l, "", .Out_Of_Memory }
	held: Kinds
	for v, i in n.enum_of {
		k := value_kind(v)
		held += kind_mask(k)
		st: tape.Text_Decode_Status
		if keys[i], st = operand_key(v, k, allocator, scratch); st != .Ok {
			for s in keys[:i] { delete(s, allocator) }
			delete(keys, allocator)
			return l, refusal(st, "enum")
		}
	}
	l.enum_keys, l.plain = keys, l.kinds & held
	enum_sort(l.enum_keys)
	return
}

@(private = "file")
refusal :: proc "contextless" (st: tape.Text_Decode_Status, keyword: string) -> (string, runtime.Allocator_Error) {
	if st == .Out_Of_Memory { return "", .Out_Of_Memory }
	return keyword, nil
}

@(private = "file", require_results)
operand_in :: proc(want: string, k: Value_Kind, operands: []Value, scratch: runtime.Allocator) -> (matched: bool, st: tape.Text_Decode_Status) {
	for v in operands {
		if vk := value_kind(v); vk == k {
			other: string
			if other, st = operand_key(v, vk, scratch, scratch); st != .Ok { return }
			same := other == want
			delete(other, scratch)
			if same { return true, .Ok }
		}
	}
	return false, .Ok
}

@(private = "file", require_results)
kept_leaf :: proc(r: Rules, kinds: Kinds, allocator: runtime.Allocator, programs: ^Programs, scratch: runtime.Allocator, automaton: bool) -> (l: Leaf, refused: string, err: runtime.Allocator_Error) {
	parse_bound :: proc(text: string, excl: bool, kw, ex_kw: string, allocator: runtime.Allocator) -> (b: Bound, refused: string, err: runtime.Allocator_Error) {
		if text == "" { return {}, "", nil }
		if !valid_decimal_text(text) { return {}, ex_kw if excl else kw, nil }
		cloned := strings.clone(text, allocator) or_return
		return bound_of(cloned, excl), "", nil
	}
	l.kinds, l.plain = kinds, kinds
	if l.minimum, refused, err = parse_bound(r.minimum, r.exclusive_minimum, "minimum", "exclusiveMinimum", allocator); refused != "" || err != nil { return }
	if l.maximum, refused, err = parse_bound(r.maximum, r.exclusive_maximum, "maximum", "exclusiveMaximum", allocator); refused != "" || err != nil { return }
	if r.multiple_of != "" {
		if !valid_decimal_text(r.multiple_of) { return l, "multipleOf", nil }
		check_d := decimal_of(r.multiple_of)
		if check_d.head == "" || check_d.neg || !spell.decimal_divisor_judged(check_d) { return l, "multipleOf", nil }
		cloned := strings.clone(r.multiple_of, allocator) or_return
		l.multiple_of = {exact = decimal_of(cloned), set = true}
		if whole, ok := decimal_i64(l.multiple_of.exact); ok && whole > 0 { l.multiple_of.whole = whole }
	}
	l.fast = !l.multiple_of.set && (!l.minimum.set || l.minimum.whole) && (!l.maximum.set || l.maximum.whole)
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
		!l.has_enum &&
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

@(require_results)
judge_string :: proc(l: ^Leaf, text: string, scratch: ^regex.Scratch, steps: u64 = 0, format_scratch := context.allocator) -> (fails: Failures, regex_err: regex.Error) {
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
	for f in l.formats {
		ok, oom := format_valid_ex(f, text, format_scratch)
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
	if l.has_enum { fails += {.Not_A_Member} }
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

// Formats the expected operand for a leaf failure, writing integer bounds directly into `buf` without allocating
// when `buf` has enough room (>= 64 bytes). Sets `owned = true` when the result was allocated in `allocator`.
@(require_results)
operand_text_buf :: proc(l: ^Leaf, kind: Error_Kind, members: bool, buf: []u8, allocator: runtime.Allocator) -> (text: string, owned: bool) {
	put_bound :: proc "contextless" (dst: []u8, pfx: string, v: u64, noun: string, signed: bool) -> (string, bool) {
		if len(dst) < len(pfx) + 21 + len(noun) + 1 { return "", false }
		pos := copy(dst, pfx)
		pos += spell.put_i64(raw_data(dst[pos:]), i64(v)) if signed else spell.put_u64(raw_data(dst[pos:]), v)
		if len(noun) > 0 {
			pos += copy(dst[pos:], noun)
			if v != 1 { dst[pos] = 's'; pos += 1 }
		}
		return string(dst[:pos]), true
	}
	#partial switch kind {
	case .Too_Short:
		if s, ok := put_bound(buf, "at least ", l.min_length, " byte" if l.kinds - {.Null} == {.Bytes} else " character", false); ok { return s, false }
	case .Too_Long:
		if s, ok := put_bound(buf, "at most ", l.max_length, " byte" if l.kinds - {.Null} == {.Bytes} else " character", false); ok { return s, false }
	case .Too_Few:
		if s, ok := put_bound(buf, "at least ", l.min_members if members else l.min_items, " member" if members else " element", false); ok { return s, false }
	case .Too_Many:
		if s, ok := put_bound(buf, "at most ", l.max_members if members else l.max_items, " member" if members else " element", false); ok { return s, false }
	case .Below_Minimum, .Above_Maximum:
		low := kind == .Below_Minimum
		x := l.minimum if low else l.maximum
		if x.whole {
			pfx := ("greater than " if low else "less than ") if x.exclusive else ("at least " if low else "at most ")
			if s, ok := put_bound(buf, pfx, u64(x.int), "", true); ok { return s, false }
		}
	case .Wrong_Kind:
	case:
		return "", false
	}
	s := operand_text(l, kind, members, allocator)
	return s, len(s) > 0
}

@(require_results)
operand_text :: proc(l: ^Leaf, kind: Error_Kind, members: bool, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	bound :: proc(b: ^strings.Builder, least: bool, n: u64, noun: string) {
		strings.write_string(b, "at least " if least else "at most ")
		strings.write_u64(b, n)
		strings.write_byte(b, ' ')
		strings.write_string(b, noun)
		if n != 1 { strings.write_byte(b, 's') }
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
	case .Too_Short: bound(&b, true, l.min_length, "byte" if l.kinds - {.Null} == {.Bytes} else "character")
	case .Too_Long:  bound(&b, false, l.max_length, "byte" if l.kinds - {.Null} == {.Bytes} else "character")
	case .Too_Few:   bound(&b, true, l.min_members if members else l.min_items, "member" if members else "element")
	case .Too_Many:  bound(&b, false, l.max_members if members else l.max_items, "member" if members else "element")
	case .Below_Minimum, .Above_Maximum:
		low := kind == .Below_Minimum
		x := l.minimum if low else l.maximum
		strings.write_string(&b, ("greater than " if low else "less than ") if x.exclusive else ("at least " if low else "at most "))
		if x.whole { strings.write_i64(&b, x.int) } else { write_decimal(&b, x.exact) }
	}
	return strings.to_string(b)
}

@(private = "file")
tighten :: proc(have: ^string, flag: ^bool, text: string, strict, lower: bool) {
	if text != "" && (have^ == "" || tighter(text, have^, strict, flag^, lower) > 0) { have^, flag^ = text, strict }
}

@(require_results)
tighter :: proc "contextless" (x, y: string, strict_x, strict_y, lower: bool) -> int {
	order := decimal_compare(decimal_of(x), decimal_of(y))
	order = order if lower else -order
	if order != 0 { return order }
	if strict_x != strict_y { return 1 if strict_x else -1 }
	return 0
}

@(private = "file", require_results)
bound_of :: proc "contextless" (text: string, exclusive: bool) -> (b: Bound) {
	if text == "" { return }
	b.set, b.exclusive, b.exact = true, exclusive, decimal_of(text)
	b.int, b.whole = decimal_i64(b.exact)
	return
}

@(require_results)
judge_number :: proc "contextless" (l: ^Leaf, text: string, small: Maybe(i64)) -> (fails: Failures) {
	if !l.minimum.set && !l.maximum.set && !l.multiple_of.set { return }
	v, is_small := small.?
	whole_multiple := is_small && l.multiple_of.whole != 0
	d: Decimal
	if l.minimum.set && !(is_small && l.minimum.whole) || l.maximum.set && !(is_small && l.maximum.whole) || l.multiple_of.set && !whole_multiple {
		d = decimal_of(text)
	}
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
	if whole_multiple {
		if v % l.multiple_of.whole != 0 { fails += {.Not_Multiple} }
	} else if l.multiple_of.set {
		if whole, _ := decimal_multiple_of(d, l.multiple_of.exact); !whole { fails += {.Not_Multiple} }
	}
	return
}

@(private = "file", require_results)
bound_order :: #force_inline proc "contextless" (b: ^Bound, small: i64, is_small: bool, d: ^Decimal) -> int {
	if is_small && b.whole { return -1 if small < b.int else (1 if small > b.int else 0) }
	return decimal_compare(d^, b.exact)
}

// Canonical enum key wire format (sorted by `key_order`: length-first, then lexicographic):
// `'s' + text` (string), `'b' + bytes` (bytes), `'n' / "n-" + <digits> + 'e' + <point>` (number), `"t"` / `"f"` (bool), `"z"` (null).
// External factor dispatch inspects `k[0]` directly.
@(private = "file", require_results)
enum_key :: proc(b: ^strings.Builder, kind: tape.Kind, text: string) -> bool {
	#partial switch kind {
	case .String:
		strings.write_byte(b, 's')
		strings.write_string(b, text)
		return len(b.buf) == 1 + len(text)
	case .Bytes:
		strings.write_byte(b, 'b')
		strings.write_string(b, text)
		return len(b.buf) == 1 + len(text)
	case .Number:
		d := decimal_of(text)
		strings.write_string(b, "n-" if d.neg else "n")
		strings.write_string(b, d.head)
		strings.write_string(b, d.tail)
		strings.write_byte(b, 'e')
		if d.head != "" { write_point(b, d) } else { strings.write_byte(b, '0') }
		return len(b.buf) > 2
	case .True:  strings.write_byte(b, 't'); return len(b.buf) == 1
	case .False: strings.write_byte(b, 'f'); return len(b.buf) == 1
	case .Null:  strings.write_byte(b, 'z'); return len(b.buf) == 1
	}
	return false
}

@(require_results)
enum_has :: proc(l: ^Leaf, kind: tape.Kind, text: string, scratch := context.allocator) -> bool {
	_, found := enum_find(l.enum_keys, kind, text, scratch)
	return found
}

@(require_results)
enum_find :: proc(keys: []string, kind: tape.Kind, text: string, scratch := context.allocator) -> (int, bool) {
	#partial switch kind {
	case .True:   return slice.binary_search_by(keys, "t", key_order)
	case .False:  return slice.binary_search_by(keys, "f", key_order)
	case .Null:   return slice.binary_search_by(keys, "z", key_order)
	case .String: return enum_find_prefixed(keys, 's', text)
	case .Bytes:  return enum_find_prefixed(keys, 'b', text)
	case .Number:
		buf: [96]u8 = ---
		b, heap := strings.builder_from_bytes(buf[:]), false
		if len(text) > 64 {
			nb, berr := strings.builder_make(0, len(text) + 32, scratch)
			if berr != nil { return 0, false }
			b, heap = nb, true
		}
		defer if heap { strings.builder_destroy(&b) }
		if !enum_key(&b, kind, text) { return 0, false }
		return slice.binary_search_by(keys, strings.to_string(b), key_order)
	}
	return 0, false
}

@(private = "file", require_results)
enum_find_prefixed :: proc "contextless" (keys: []string, $TAG: u8, text: string) -> (int, bool) {
	want_len := 1 + len(text)
	lo, hi := 0, len(keys)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		k := keys[mid]
		ord: int
		if len(k) != want_len {
			ord = -1 if len(k) < want_len else 1
		} else if k[0] != TAG {
			ord = -1 if k[0] < TAG else 1
		} else {
			ord = strings.compare(k[1:], text)
		}
		if ord == 0 { return mid, true }
		if ord < 0 { lo = mid + 1 } else { hi = mid }
	}
	return lo, false
}

enum_sort :: proc(keys: []string) {
	slice.sort_by(keys, proc(a, b: string) -> bool { return key_order(a, b) == .Less })
}

@(private = "file", require_results)
key_order :: proc(a, b: string) -> slice.Ordering {
	if len(a) != len(b) { return .Less if len(a) < len(b) else .Greater }
	return slice.Ordering(strings.compare(a, b))
}

@(private = "file", require_results)
operand_key :: proc(v: Value, k: Value_Kind, allocator, scratch: runtime.Allocator) -> (string, tape.Text_Decode_Status) {
	buf: [128]u8 = ---
	text: string
	held: []u8
	owned := false
	status := tape.Text_Decode_Status.Ok
	#partial switch k {
	case .String: text, held, status = string_text_ex(v, buf[:], scratch)
	case .Bytes:
		raw: []u8
		raw, held, status = bytes_ex(v, buf[:], scratch)
		text = string(raw)
	case .Number:
		number: Number_Status
		text, owned, number = number_text_ex(v, buf[:], scratch)
		status = .Ok if number == .Ok else (.Out_Of_Memory if number == .Out_Of_Memory else .Undecodable)
	case .True, .False, .Null:
	case: return "", .Undecodable
	}
	defer if owned { delete(text, scratch) }
	defer delete(held, scratch)
	if status != .Ok { return "", status }
	need := 1
	#partial switch k {
	case .String, .Bytes: need = 1 + len(text)
	case .Number:
		d := decimal_of(text)
		need = 4 + len(d.head) + len(d.tail) + (len(d.wide) + 2 if d.wide != "" else 41)
	}
	b, berr := strings.builder_make(0, need, allocator)
	if berr != nil || cap(b.buf) < need {
		strings.builder_destroy(&b)
		return "", .Out_Of_Memory
	}
	if !enum_key(&b, value_to_tape_kind(k), text) {
		strings.builder_destroy(&b)
		return "", .Undecodable
	}
	return strings.to_string(b), .Ok
}
