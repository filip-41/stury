// Odin code generation: enum and const operand filtering and enum/union declaration emission.
package gen

import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
Operands :: struct {
	texts:     [dynamic]string,
	numbers:   [dynamic]i64,
	truth:     [2]bool,
	null:      bool,
	kinds:     rules.Kinds,
	unspelled: rules.Kinds,
}

@(private, optimization_mode = "favor_size")
operands_of :: proc(s: ^Source, n: ^rules.Node) -> (o: Operands, refused: string) {
	o.texts.allocator, o.numbers.allocator = s.a, s.a
	values := n.enum_of if n.has_enum else []rules.Value{n.const_of}
	kinds := widened(n.kinds)
	judged := rules.Node{kinds = n.kinds, rules = n.rules, array = -1, object = -1}
	judged.rules.assert_format ||= s.format_assert && !n.rules.format_foreign
	leaf: rules.Leaf
	lerr: runtime.Allocator_Error
	if leaf, refused, lerr = rules.leaf_of(&judged, {}, s.a, nil, s.backing); refused != "" { return }
	if lerr != nil { s.memory.refused = true; return }
	rs: regex.Scratch
	has_rs := false
	if leaf.pattern != nil {
		rserr: regex.Error
		if rs, rserr = regex.scratch_make(s.backing); rserr.kind != .None { s.memory.refused = true; return }
		has_rs = true
	}
	defer if has_rs { regex.scratch_destroy(&rs) }
	dedup := len(values) > 1
	listed_texts: map[string]struct{}
	listed_numbers: map[i64]struct{}
	buf: [256]u8 = ---
	for v in values {
		switch rules.value_kind(v) {
		case .Null:
			o.null ||= .Null in kinds
		case .True, .False:
			o.truth[int(rules.value_kind(v) == .True)] ||= .Bool in kinds
		case .String:
			text, owned, sok := rules.value_string(v, buf[:], s.a)
			if !sok { o.kinds += {.String}; o.unspelled += {.String}; continue }
			if !owned && tape.aliases_buf(text, buf[:]) { text = strings.clone(text, s.a) }
			fails, _ := rules.judge_string(&leaf, text, &rs, 0, s.backing)
			if .String in kinds && fails == {} {
				if dedup {
					if listed_texts == nil { listed_texts = make(map[string]struct{}, len(values), s.a) }
					if text in listed_texts { continue }
					listed_texts[text] = {}
				}
				append(&o.texts, text)
			}
		case .Number:
			digits, _, nok := rules.value_number_text(v, buf[:], s.a)
			if !nok { o.kinds += {.Number}; o.unspelled += {.Number}; continue }
			d := spell.decimal_parse(digits)
			whole := spell.decimal_integral(d)
			x, fits := spell.decimal_i64(d)
			fits_i64 := fits
			fits &&= x >= -(1 << 53) && x <= 1 << 53
			if rules.judge_number(&leaf, digits, x if fits else nil) != {} || .Integer not_in kinds || (!whole && .Number not_in kinds) { continue }
			if !whole || !fits {
				o.kinds += {.Integer if whole && fits_i64 else .Number}
				o.unspelled += {.Number}
			} else {
				if dedup {
					if listed_numbers == nil { listed_numbers = make(map[i64]struct{}, len(values), s.a) }
					if x in listed_numbers { continue }
					listed_numbers[x] = {}
				}
				append(&o.numbers, x)
			}
		case .Bytes:  if .Bytes in kinds { o.kinds += {.Bytes}; o.unspelled += {.Bytes} }
		case .Array:  if .Array in kinds { o.kinds += {.Array}; o.unspelled += {.Array} }
		case .Object: if .Object in kinds { o.kinds += {.Object}; o.unspelled += {.Object} }
		}
	}
	o.kinds += ({.String} if len(o.texts) > 0 else {}) + ({.Integer} if len(o.numbers) > 0 else {}) + ({.Null} if o.null else {})
	if o.truth[0] || o.truth[1] {
		o.kinds += {.Bool}
		o.unspelled += {} if o.truth[0] == o.truth[1] else {.Bool}
	}
	return
}

@(private, optimization_mode = "favor_size")
enum_spelled :: proc(s: ^Source, i: rules.Node_Index, hint: string, o: ^Operands) -> (out: Spelled) {
	add_arm :: proc(s: ^Source, b: ^strings.Builder, literals: ^map[string]string, name: string, part: Odin_Part, texts: []string, numbers: []i64, suffix: string, sep: bool) -> bool {
		arm := enum_declared(s, part, "", texts, numbers, strings.concatenate({name, suffix}, s.a))
		if arm < 0 { return false }
		odin_put(b, ", " if sep else "", s.decls[arm].name)
		for op, val in s.decls[arm].literals { literals[op] = strings.concatenate({name, "(", val, ")"}, s.a) }
		return true
	}
	n := &s.d.nodes[i]
	out.decl, out.null = -1, o.null
	classes := int(len(o.texts) > 0) + int(len(o.numbers) > 0) + int(o.truth[0])
	switch {
	case classes == 0 && out.null: return {type = null_type(s), decl = -1}
	case classes == 0: odin_refuse(s, "enum" if n.has_enum else "const"); return
	case classes == 1 && o.truth[0]: out.type = "bool"; return
	case classes == 1:
		out.decl = enum_declared(s, part_of(s, i), n.description, o.texts[:], o.numbers[:], hint)
		if out.decl < 0 { return {decl = -1} }
		out.type = s.decls[out.decl].name
		return
	}
	k := odin_declare(s, part_of(s, i), hint)
	if k < 0 { return {decl = -1} }
	name := s.decls[k].name
	b := strings.builder_make(s.a)
	odin_comment(&b, "", n.description)
	odin_put(&b, name, " :: union {" if out.null else " :: union #no_nil {")
	literals := make(map[string]string, 16, s.a)
	if len(o.texts) > 0 && !add_arm(s, &b, &literals, name, part_of(s, i, .String), o.texts[:], nil, "_String", false) { return {decl = -1} }
	if len(o.numbers) > 0 && !add_arm(s, &b, &literals, name, part_of(s, i, .Integer), nil, o.numbers[:], "_Integer", len(o.texts) > 0) { return {decl = -1} }
	strings.write_string(&b, ", bool}\n" if o.truth[0] else "}\n")
	if o.truth[0] {
		literals["true"] = strings.concatenate({name, "(true)"}, s.a)
		literals["false"] = strings.concatenate({name, "(false)"}, s.a)
	}
	s.decls[k].text, s.decls[k].open, s.decls[k].literals = strings.to_string(b), false, literals
	return {type = name, decl = k}
}

@(private = "file", optimization_mode = "favor_size")
enum_declared :: proc(s: ^Source, part: Odin_Part, description: string, texts: []string, numbers: []i64, hint: string) -> int {
	k := odin_declare(s, part, hint)
	if k < 0 { return -1 }
	name := s.decls[k].name
	b := strings.builder_make(s.a)
	odin_comment(&b, "", description)
	odin_put(&b, name, " :: enum i64 {\n" if len(numbers) > 0 else " :: enum {\n")
	literals := make(map[string]string, len(texts) + len(numbers), s.a)
	if len(numbers) > 0 {
		ibuf: [24]u8 = ---
		for x in numbers {
			xs := strconv.write_int(ibuf[:], x, 10)
			member := strings.concatenate({"V", "M" if x < 0 else "", xs[1:] if x < 0 else xs}, s.a)
			odin_put(&b, "\t", member, " = ", xs, ",\n")
			literals[strings.concatenate({"n", xs}, s.a)] = strings.concatenate({name, ".", member}, s.a)
		}
	}
	renames_text := ""
	if len(texts) > 0 {
		renames := strings.builder_make(s.a)
		members := make(map[string]int, len(texts), s.a)
		for x in texts {
			sp := spelled_as_is(x, true, s.a)
			member := odin_unique(&members, "Empty" if sp == "" else sp, s.a)
			odin_put(&b, "\t", member, ",\n")
			literals[strings.concatenate({"s", x}, s.a)] = strings.concatenate({name, ".", member}, s.a)
			if member != x {
				strings.write_string(&renames, "{" if strings.builder_len(renames) == 0 else ", {")
				strings.write_quoted_string(&renames, member)
				strings.write_string(&renames, ", ")
				strings.write_quoted_string(&renames, x)
				strings.write_string(&renames, "}")
			}
		}
		renames_text = strings.to_string(renames)
	}
	strings.write_string(&b, "}\n")
	s.decls[k].text, s.decls[k].open, s.decls[k].literals = strings.to_string(b), false, literals
	if len(numbers) > 0 || renames_text != "" {
		odin_put(&s.registers, "\tmodel.register_enum(reg, {", name)
		if len(numbers) > 0 {
			strings.write_string(&s.registers, ", true, nil")
		} else {
			odin_put(&s.registers, ", false, []model.Enum_Rename{", renames_text, "}")
		}
		strings.write_string(&s.registers, "}) or_return\n")
	}
	return k
}
