// Odin code generation: schema fragment literals, struct tags, default values, and numeric rule spelling.
package gen

import "base:runtime"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/rules"
import jschema "stury:lib/schema/schema"

@(private)
unspelled :: proc "contextless" (n: ^rules.Node) -> string {
	switch {
	case n.integer_spelled: return "type"
	case n.unevaluated_items != nil: return "unevaluatedItems"
	case n.unevaluated_properties != nil: return "unevaluatedProperties"
	case n.rules.markup != .Any: return "xml"
	case (len(n.any_of) > 0 || len(n.one_of) > 0) && (n.kinds != rules.EVERY_KIND || n.rules != {} || n.array >= 0 || n.object >= 0 || n.has_enum || n.const_of != nil):
		return "anyOf" if len(n.any_of) > 0 else "oneOf"
	case len(n.any_of) > 0 && len(n.one_of) > 0: return "oneOf"
	}
	return ""
}

@(private)
odin_judged :: proc(s: ^Source, n: ^rules.Node) -> bool {
	if enums, _ := enum_judged(s, n); n.not != nil || n.cond != {} || enums { return true }
	if n.array >= 0 && .Array in n.kinds && s.d.arrays[n.array].contains != nil { return true }
	if n.object >= 0 && .Object in n.kinds {
		o := s.d.objects[n.object]
		return o.keys != rules.NONE || len(o.patterns) > 0 || len(o.dependents) > 0
	}
	return false
}

// Registers the schema of `f` on `type`, from the tokens of its document. The document is written on the backing
// allocator and freed here, since the arena would keep every fragment's whole-description scratch.
@(private)
fragment_registered :: proc(s: ^Source, type: string, f: rules.Node, first: string) {
	root := node_added(s, f)
	fragment := s.d^
	fragment.root = root
	doc, werr := jschema.write_schema(&fragment, s.backing)
	if werr.kind != .None {
		odin_refuse(s, strings.clone(werr.keyword, s.a) if werr.keyword != "" else first)
		jschema.error_destroy(&werr)
		return
	}
	defer tape.destroy_document(&doc)
	odin_put(&s.registers, "\tmodel.register_fragment(reg, ", type, ", {")
	w := Fragment_Literal{b = &s.registers}
	if terr := write.tokens_of(&doc, tape.ROOT, &w, fragment_token, s.backing); terr != nil {
		odin_refuse(s, first)
		return
	}
	strings.write_string(&s.registers, "}, format_assert = true) or_return\n" if s.format_assert || w.asserts else "}) or_return\n")
}

// The tokens of a fragment's document as an Odin literal of `[]Fragment_Token`, leaving out the root's `$schema`: the
// fragment is read as Draft 2020-12 with no meta-schema to load, and a `$schema` naming the format-assertion dialect
// becomes `format_assert`.
@(private = "file")
Fragment_Literal :: struct {
	b:       ^strings.Builder,
	depth:   int,
	written: int,
	dialect: bool, // the next token is the value of the root's `$schema`
	asserts: bool,
}

@(private = "file")
fragment_token :: proc(w: ^Fragment_Literal, kind: write.Token_Kind, text: string) -> write.Error {
	if w.dialect {
		w.dialect, w.asserts = false, text != "https://json-schema.org/draft/2020-12/schema"
		return nil
	}
	if kind == .Key && w.depth == 1 && text == "$schema" {
		w.dialect = true
		return nil
	}
	#partial switch kind {
	case .Object, .Array: w.depth += 1
	case .Close:          w.depth -= 1
	}
	odin_put(w.b, ", {." if w.written > 0 else "{.", TOKEN_NAMES[kind], ", ")
	strings.write_quoted_string(w.b, text)
	strings.write_byte(w.b, '}')
	w.written += 1
	return nil
}

@(private, rodata)
TOKEN_NAMES := [write.Token_Kind]string {
	.Object = "Object", .Array = "Array", .Key = "Key", .String = "String", .Number = "Number",
	.True = "True", .False = "False", .Null = "Null", .Close = "Close",
}

@(private)
odin_literal :: proc(b: ^strings.Builder, text: string, newline := false) {
	raw := utf8.valid_string(text)
	for c in transmute([]u8)text {
		raw &&= (c >= ' ' && c != '`' && c != 0x7f) || c == '\t' || (newline && c == '\n')
	}
	if !raw { strings.write_quoted_string(b, text); return }
	odin_put(b, "`", text, "`")
}


@(private)
rules_on :: proc "contextless" (r: rules.Rules, kind: rules.Kind) -> (out: rules.Rules) {
	#partial switch kind {
	case .Integer, .Number:
		out.minimum, out.maximum, out.multiple_of = r.minimum, r.maximum, r.multiple_of
		out.exclusive_minimum, out.exclusive_maximum = r.exclusive_minimum, r.exclusive_maximum
	case .String:
		out.min_length, out.max_length, out.pattern, out.format, out.assert_format = r.min_length, r.max_length, r.pattern, r.format, r.assert_format
	case .Bytes:
		out.min_length, out.max_length = r.min_length, r.max_length
	case .Array:
		out.min_items, out.max_items, out.unique = r.min_items, r.max_items, r.unique
	case .Object:
		out.min_members, out.max_members = r.min_members, r.max_members
	}
	return
}

@(private)
first_keyword :: proc "contextless" (r: rules.Rules) -> string {
	switch {
	case r.minimum != "":     return "exclusiveMinimum" if r.exclusive_minimum else "minimum"
	case r.maximum != "":     return "exclusiveMaximum" if r.exclusive_maximum else "maximum"
	case r.multiple_of != "": return "multipleOf"
	case r.pattern != "":     return "pattern"
	case r.format != "":      return "format"
	}
	Low :: struct { low: u64, key: string }
	for c in ([?]Low{{r.min_length, "minLength"}, {r.min_items, "minItems"}, {r.min_members, "minProperties"}}) { if c.low > 0 { return c.key } }
	High :: struct { high: Maybe(u64), key: string }
	for c in ([?]High{{r.max_length, "maxLength"}, {r.max_items, "maxItems"}, {r.max_members, "maxProperties"}}) { if c.high != nil { return c.key } }
	return ""
}

@(private)
integer_spelled :: proc(s: ^Source, r: rules.Rules) -> (string, rules.Rules) {
	out := r
	out.minimum, out.maximum, out.multiple_of, out.exclusive_minimum, out.exclusive_maximum = "", "", "", false, false
	low, has_low := whole_bound(r.minimum, r.exclusive_minimum, true, s.a)
	high, has_high := whole_bound(r.maximum, r.exclusive_maximum, false, s.a)
	wide := has_low && low >= 0 && ((has_high && high > i128(max(i64))) || low > i128(max(i64)))
	least := i128(0) if wide else i128(min(i64))
	most := i128(max(u64)) if wide else i128(max(i64))
	if has_low && (low > most || (has_high && low < least)) {
		odin_refuse(s, "exclusiveMinimum" if r.exclusive_minimum else "minimum")
	} else if has_high && (high < least || (has_low && high > most)) {
		odin_refuse(s, "exclusiveMaximum" if r.exclusive_maximum else "maximum")
	}
	if has_low && low > least && low <= most { out.minimum = whole_text(low, s.a) }
	if has_high && high < most && high >= least { out.maximum = whole_text(high, s.a) }
	if r.multiple_of != "" {
		if p, held := numerator(rules.decimal_of(r.multiple_of), s.a); !held {
			odin_refuse(s, "multipleOf")
		} else if p != 1 {
			out.multiple_of = whole_text(p, s.a)
		}
	}
	return "u64" if wide else "i64", out
}

// A bound past every integer type, standing for one the bound's digits cannot hold.
@(private = "file")
WIDE :: i128(1) << 80

@(private)
whole_bound :: proc(text: string, exclusive, up: bool, a: runtime.Allocator) -> (v: i128, set: bool) {
	if text == "" { return }
	d := rules.decimal_of(text)
	digits := strings.concatenate({d.head, d.tail}, a)
	fraction := false
	switch {
	case digits == "":
	case (d.wide != "" && !d.wide_neg) || d.point > 24: v = WIDE
	case d.wide != "" || d.point <= 0: fraction = true
	case:
		for c, j in transmute([]u8)digits {
			if j < int(d.point) { v = v * 10 + i128(c - '0') } else { fraction = true }
		}
		for _ in len(digits) ..< int(d.point) { v *= 10 }
	}
	v = -v if d.neg else v
	if fraction && up && !d.neg { v += 1 } else if fraction && !up && d.neg { v -= 1 } else if exclusive && !fraction { v += 1 if up else -1 }
	return v, true
}

@(private = "file")
numerator :: proc(d: rules.Decimal, a: runtime.Allocator) -> (p: i128, held: bool) {
	digits := strings.concatenate({d.head, d.tail}, a)
	if d.wide != "" || len(digits) > 19 || d.point - i128(len(digits)) > 19 { return 0, false }
	for c in transmute([]u8)digits { p = p * 10 + i128(c - '0') }
	for _ in len(digits) ..< int(max(d.point, 0)) { p *= 10 }
	for factor in ([2]i128{2, 5}) {
		for _ in d.point ..< i128(len(digits)) {
			if p % factor != 0 { break }
			p /= factor
		}
	}
	return p, p <= i128(max(u64))
}

// The decimal text of `v`, which lies within the 64-bit integers' range, signed or not.
@(private)
whole_text :: proc(v: i128, a: runtime.Allocator) -> string {
	assert(v >= i128(min(i64)) && v <= i128(max(u64)))
	buf: [32]u8 = ---
	if v < 0 { return strings.concatenate({"-", strconv.write_uint(buf[:], u64(-v), 10)}, a) }
	return strings.clone(strconv.write_uint(buf[:], u64(v), 10), a)
}

@(private)
default_spelled :: proc(s: ^Source, owner, field, field_type: string, at: rules.Node_Index, v: Spelled) {
	x, has := s.d.nodes[at].default_of.?
	if !has {
		if found := odin_target(s, at); found != rules.NONE { x, has = s.d.nodes[found].default_of.? }
	}
	if !has || rules.value_kind(x) == .Null { return }
	value, held := "", false
	switch {
	case v.decl >= 0 && s.decls[v.decl].literals != nil:
		value, held = s.decls[v.decl].literals[odin_operand_key(x, s.a)]
	case v.decl >= 0 && len(s.decls[v.decl].arms) > 0:
		for arm_kind in ([?]rules.Kind{.String, .Bool, .Integer, .Number}) {
			if arm, found := s.decls[v.decl].arms[arm_kind]; found {
				if value, held = scalar_literal(s, arm, x); held { break }
			}
		}
		if held { value = strings.concatenate({v.type, "(", value, ")"}, s.a) }
	case:
		value, held = scalar_literal(s, v, x)
	}
	if !held { odin_refuse(s, "default"); return }
	if strings.has_prefix(field_type, "^") {
		s.factories = true
		odin_put(&s.registers, "\tmodel.register_factory(reg, ", owner, ", ")
		strings.write_quoted_string(&s.registers, field)
		odin_put(&s.registers, ", proc(a: runtime.Allocator) -> ", field_type, " {\n\t\tp, _ := new_clone(", value, ", a)\n\t\treturn p\n\t}) or_return\n")
		return
	}
	odin_put(&s.registers, "\tmodel.register_default(reg, ", owner, ", ")
	strings.write_quoted_string(&s.registers, field)
	odin_put(&s.registers, ", ", value, ") or_return\n")
}

@(private)
odin_operand_key :: proc(x: rules.Value, a: runtime.Allocator) -> string {
	#partial switch rules.value_kind(x) {
	case .String: return strings.concatenate({"s", default_text(x, a)}, a)
	case .Number: if digits, whole := default_number(x, "i64", a); whole { return strings.concatenate({"n", digits}, a) }
	case .True:   return "true"
	case .False:  return "false"
	}
	return ""
}

@(private)
default_text :: proc(x: rules.Value, a: runtime.Allocator) -> string {
	buf: [256]u8 = ---
	s, owned, ok := rules.value_string(x, buf[:], a)
	return (s if owned else strings.clone(s, a)) if ok else ""
}

@(private)
scalar_literal :: proc(s: ^Source, v: Spelled, x: rules.Value) -> (string, bool) {
	base := v.type
	if v.decl >= 0 {
		base = strings.trim_space(strings.trim_prefix(s.decls[v.decl].text, strings.concatenate({v.type, " :: distinct "}, s.a)))
	}
	b := strings.builder_make(s.a)
	kind := rules.value_kind(x)
	#partial switch kind {
	case .String:
		if base != "string" && base != "model.Email" { return "", false }
		odin_put(&b, v.type, "(")
		odin_literal(&b, default_text(x, s.a))
		strings.write_byte(&b, ')')
	case .Number:
		text, held := default_number(x, base, s.a)
		if !held { return "", false }
		if v.type == NUMBER_TEXT { strings.write_string(&b, text) } else { odin_put(&b, v.type, "(", text, ")") }
	case .True, .False:
		if base != "bool" { return "", false }
		odin_put(&b, v.type, "(true)" if kind == .True else "(false)")
	case:
		return "", false
	}
	return strings.to_string(b), true
}

@(private)
NUMBER_TEXT :: "model.Number_Text"

@(private)
f64_holds :: proc(r: rules.Rules) -> bool {
	low, low_ok := strconv.parse_f64(r.minimum)
	high, high_ok := strconv.parse_f64(r.maximum)
	return low_ok && high_ok && abs(low) <= max(f64) && abs(high) <= max(f64) && (r.multiple_of == "" || f64_exact_decimal(r.multiple_of))
}

@(private = "file")
f64_exact_decimal :: proc "contextless" (text: string) -> bool {
	if !rules.valid_decimal_text(text) { return false }
	d := rules.decimal_of(text)
	nd := len(d.head) + len(d.tail)
	k := d.point - i128(nd)
	if d.wide != "" || d.neg || d.head == "" || nd > 38 || k < -55 || k > 22 { return false }
	sig := u128(0)
	for c in transmute([]u8)d.head { sig = sig * 10 + u128(c - '0') }
	for c in transmute([]u8)d.tail { sig = sig * 10 + u128(c - '0') }
	if k < 0 {
		for _ in 0 ..< int(-k) { if sig % 5 != 0 { return false }; sig /= 5 }
	} else {
		for _ in 0 ..< int(k) { if sig > max(u128) / 5 { return false }; sig *= 5 }
	}
	e := k
	for sig > 0 && (sig & 1) == 0 { sig >>= 1; e += 1 }
	if sig >= (u128(1) << 53) || e < -1074 { return false }
	bits := i128(0)
	for tmp := sig; tmp > 0; tmp >>= 1 { bits += 1 }
	return e + bits - 1 <= 1023
}

@(private = "file")
default_number :: proc(x: rules.Value, base: string, a: runtime.Allocator) -> (string, bool) {
	buf: [128]u8 = ---
	raw, owned, ok := rules.value_number_text(x, buf[:], a)
	if !ok { return "", false }
	text := strings.clone(raw[1:] if len(raw) > 0 && raw[0] == '+' else raw, a)
	if owned { delete(raw, a) }
	text, _ = strings.replace_all(text, "E", "e", a)
	switch base {
	case NUMBER_TEXT:
		if f, fok := strconv.parse_f64(text); fok && abs(f) <= max(f64) {
			fbuf: [64]u8 = ---
			return strings.concatenate({NUMBER_TEXT, `{text = "`, text, `", value = `, strconv.write_float(fbuf[:], f, 'g', -1, 64, {}), `}`}, a), true
		}
		return strings.concatenate({NUMBER_TEXT, `{text = "`, text, `"}`}, a), true
	case "f64":
		f, fok := strconv.parse_f64(text)
		return text, fok && abs(f) <= max(f64)
	case "i64", "u64":
		whole, set := whole_bound(text, false, true, a)
		floor, _ := whole_bound(text, false, false, a)
		least := i128(0) if base == "u64" else i128(min(i64))
		most := i128(max(u64)) if base == "u64" else i128(max(i64))
		if !set || floor != whole || whole < least || whole > most { return "", false }
		return whole_text(whole, a), true
	}
	return "", false
}

@(private)
member_tag :: proc(s: ^Source, b: ^strings.Builder, owner: string, m: rules.Member, field: string, r: rules.Rules, not_null: bool, omit := false, unset := false) {
	r := r
	if strings.contains_any(r.pattern, "\",") {
		odin_put(&s.registers, "\tmodel.register_field(reg, {", owner, ", ")
		strings.write_quoted_string(&s.registers, field)
		strings.write_string(&s.registers, ", ")
		strings.write_quoted_string(&s.registers, strings.concatenate({"pattern=", r.pattern}, s.a))
		strings.write_string(&s.registers, "}) or_return\n")
		r.pattern = ""
	}
	tag := strings.builder_make(s.a)
	named := field != m.name || omit || unset
	if named {
		strings.write_string(&tag, "stury:\"")
		if field != m.name {
			for c, k in transmute([]u8)m.name {
				if c == '\\' || c == ',' || c == '"' || (k == 0 && (m.name == "-" || m.name == "secret")) { strings.write_byte(&tag, '\\') }
				strings.write_byte(&tag, c)
			}
		}
		odin_put(&tag, ",omitempty" if omit else "", ",omitunset\"" if unset else "\"")
	}
	if items := tag_items(s, r, !m.required, not_null); items != "" {
		odin_put(&tag, " model:\"" if named else "model:\"", items, "\"")
	}
	if text := strings.to_string(tag); text != "" {
		strings.write_byte(b, ' ')
		odin_literal(b, text, true)
	}
}

@(private)
tag_items :: proc(s: ^Source, r: rules.Rules, optional := false, not_null := false) -> string {
	b := strings.builder_make(s.a)
	item :: proc(b: ^strings.Builder, parts: ..string) {
		if strings.builder_len(b^) > 0 { strings.write_byte(b, ',') }
		odin_put(b, ..parts)
	}
	if optional { item(&b, "optional") }
	if not_null { item(&b, "not_null") }
	if r.read_only || r.write_only { item(&b, "read_only" if r.read_only else "write_only") }
	if r.minimum != "" { item(&b, ">" if r.exclusive_minimum else ">=", r.minimum) }
	if r.maximum != "" { item(&b, "<" if r.exclusive_maximum else "<=", r.maximum) }
	if r.multiple_of != "" { item(&b, "multiple_of=", r.multiple_of) }
	ubuf: [24]u8 = ---
	for c in ([?]struct { low: u64, high: Maybe(u64) }{{r.min_length, r.max_length}, {r.min_items, r.max_items}, {r.min_members, r.max_members}}) {
		high, bounded := c.high.?
		if bounded && c.low == high {
			item(&b, "len=", strconv.write_uint(ubuf[:], high, 10))
		} else {
			if c.low > 0 { item(&b, "len>=", strconv.write_uint(ubuf[:], c.low, 10)) }
			if bounded { item(&b, "len<=", strconv.write_uint(ubuf[:], high, 10)) }
		}
	}
	if r.unique { item(&b, "unique") }
	if r.format != "" { item(&b, "format=", r.format) }
	if r.pattern != "" { item(&b, "pattern=", r.pattern) }
	return strings.to_string(b)
}

