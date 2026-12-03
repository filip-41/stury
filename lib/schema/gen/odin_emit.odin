// Odin code generation: frame-machine type, struct, array, union, distinct, and enum emission.
package gen

import "base:runtime"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
step_type :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	if f.stage == 0 {
		i := settled(s, odin_target(s, f.at))
		if i == rules.NONE {
			s.imports += {.Rules}
			s.res = {type = "rules.Value", decl = -1}
			pop(&s.frames)
			return
		}
		part := part_of(s, i)
		if k, ok := s.of_node[part]; ok {
			s.res = {type = s.decls[k].name, decl = k, null = s.decls[k].null}
			pop(&s.frames)
			return
		}
		if s.spelling[part] || s.refused.kind != .None {
			frame_refused(s, "$ref")
			return
		}
		s.spelling[part] = true
		f.part, f.stage = part, 1
		hint, held := f.hint, f.held
		append(&s.frames, Odin_Frame{kind = .Node, i = i, hint = hint, held = held})
		return
	}
	if k, ok := s.of_node[f.part]; ok {
		s.decls[k].null = s.res.null
	}
	delete_key(&s.spelling, f.part)
	pop(&s.frames)
}

@(private)
step_node :: proc(s: ^Source, fi: int) {
	f := s.frames[fi]
	n := s.d.nodes[f.i]
	if keyword := unspelled(&n); keyword != "" {
		frame_refused(s, keyword)
		return
	}
	if n.array >= 0 && .Array in n.kinds && len(s.d.arrays[n.array].keys) > 0 {
		frame_refused(s, "primaryKey" if s.d.arrays[n.array].keys[0].primary else "uniqueKeys")
		return
	}
	if odin_judged(s, &n) {
		s.frames[fi] = Odin_Frame{kind = .Judged, i = f.i, hint = f.hint, held = f.held}
		return
	}
	kinds := widened(n.kinds)
	one, count := rules.Kind.Null, 0
	for k in kinds_apart(s, kinds) { one, count = k, count + 1 }
	switch {
	case n.has_enum || n.const_of != nil:
		s.res = enum_spelled(s, f.i, f.hint)
		pop(&s.frames)
	case len(n.any_of) > 0 || len(n.one_of) > 0:
		s.frames[fi] = Odin_Frame{kind = .Arms, i = f.i, hint = f.hint}
	case count == 0 && .Null in kinds:
		s.res = {type = null_type(s), decl = -1}
		pop(&s.frames)
	case count == 0:
		frame_refused(s, "false")
	case (kinds >= rules.EVERY_JSON_KIND && (!s.has_bytes || kinds == rules.EVERY_KIND)) && n.rules == {} && n.array < 0 && n.object < 0:
		s.imports += {.Rules}
		s.res = {type = "rules.Value", decl = -1}
		pop(&s.frames)
	case count == 1:
		s.frames[fi] = Odin_Frame{kind = .Kind, i = f.i, one = one, hint = f.hint, held = f.held, set_null = .Null in kinds}
	case:
		s.frames[fi] = Odin_Frame{kind = .Arms, i = f.i, hint = f.hint}
	}
}

@(private)
step_judged :: proc(s: ^Source, fi: int) {
	if s.frames[fi].stage == 0 {
		f := &s.frames[fi]
		n := s.d.nodes[f.i]
		outer := part_of(s, f.i)
		base := n
		base.not, base.cond = nil, {}
		enums, operands := enum_judged(s, &n)
		if enums {
			base.has_enum, base.enum_of, base.const_of = false, nil, nil
			base.kinds = operands.kinds
		}
		kinds_null := .Null in n.kinds && len(n.any_of) == 0 && len(n.one_of) == 0
		if kinds_null { base.kinds -= {.Null} }
		a: rules.Array
		if n.array >= 0 && .Array in n.kinds {
			a = s.d.arrays[n.array]
			x := a
			x.contains, x.min_contains, x.max_contains = nil, nil, nil
			base.array = add_block(&s.d.arrays, x)
		}
		o := rules.Object{additional = rules.NONE, keys = rules.NONE}
		pattern_extra, pattern_other := false, false
		if n.object >= 0 && .Object in n.kinds {
			o = s.d.objects[n.object]
			kinds, plain := kinds_only(s, o.additional)
			pattern_extra = len(o.patterns) == 1 && o.keys == rules.NONE && o.additional != rules.NONE && plain && kinds == {}
			pattern_other = len(o.patterns) > 0 && o.additional != rules.NONE && (!plain || (kinds != rules.EVERY_KIND && (s.has_bytes || kinds != rules.EVERY_JSON_KIND))) && !pattern_extra
			x := o
			x.keys, x.patterns, x.dependents = rules.NONE, nil, nil
			if pattern_extra {
				x.additional = o.patterns[0].node
				o.keys = names_node(s, o)
			} else if pattern_other {
				x.additional = rules.NONE
			}
			base.object = add_block(&s.d.objects, x)
		}
		at := node_added(s, base)
		if name, named := s.d.names[f.i]; named { s.d.names[at] = name }
		s.whole += 1
		inner := part_of(s, at)
		f.saved_bind = s.judged_bind
		f.outer, f.inner, f.a, f.o = outer, inner, a, o
		f.pattern_extra, f.pattern_other, f.enums, f.kinds_null = pattern_extra, pattern_other, enums, kinds_null
		f.stage = 1
		s.judged_bind = {inner = inner, outer = outer, active = true}
		hint, held := f.hint, f.held
		append(&s.frames, Odin_Frame{kind = .Node, i = at, hint = hint, held = held})
		return
	}
	f := pop(&s.frames)
	n := s.d.nodes[f.i]
	s.judged_bind = f.saved_bind
	s.whole -= 1
	out := s.res
	switch {
	case f.kinds_null:
		out.null = takes_null(s, f.i)
	case (n.not != nil || n.cond != {}) && out.null && !takes_null(s, f.i):
		odin_refuse(s, "not" if n.not != nil else "if")
	}
	if s.refused.kind != .None {
		s.res = out
		return
	}
	if k, own := s.of_node[f.inner]; !own || k != out.decl {
		k = odin_declare(s, f.inner, f.hint)
		if k < 0 { s.res = out; return }
		s.decls[k].text = strings.concatenate({s.decls[k].name, " :: distinct ", out.type, "\n"}, s.a)
		s.decls[k].open = false
		out.type, out.decl = s.decls[k].name, k
	}
	s.of_node[f.outer] = out.decl
	fr := rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, not = n.not, cond = n.cond, resource = n.resource}
	if f.enums { fr.has_enum, fr.enum_of, fr.const_of = n.has_enum, n.enum_of, n.const_of }
	if c, has := f.a.contains.?; has {
		fr.array = add_block(&s.d.arrays, rules.Array{items = rules.NONE, contains = c, min_contains = f.a.min_contains, max_contains = f.a.max_contains})
	}
	if f.o.keys != rules.NONE || len(f.o.patterns) > 0 || len(f.o.dependents) > 0 {
		x := rules.Object{additional = rules.NONE, keys = f.o.keys, patterns = nil if f.pattern_extra else f.o.patterns, dependents = f.o.dependents}
		if f.pattern_other {
			names := make([dynamic]rules.Member, s.a)
			any_val := odin_any_node(s)
			for m in f.o.members {
				if !m.only_required { append(&names, rules.Member{name = m.name, node = any_val}) }
			}
			x.members, x.additional = names[:], f.o.additional
		}
		fr.object = add_block(&s.d.objects, x)
	}
	first := "not" if n.not != nil else "if" if n.cond != {} else "enum" if n.has_enum else "const" if f.enums else "contains" if f.a.contains != nil else "propertyNames"
	fragment_registered(s, out.type, fr, first)
	s.res = out
}

@(private)
step_kind :: proc(s: ^Source, fi: int) {
	if s.frames[fi].stage == 1 {
		f := pop(&s.frames)
		if f.set_null { s.res.null = true }
		return
	}
	f := &s.frames[fi]
	n := &s.d.nodes[f.i]
	r := rules_on(n.rules, f.one)
	part := part_of(s, f.i, nil if card(kinds_apart(s, n.kinds)) == 1 else f.one)
	if f.one == .Array || f.one == .Object {
		f.stage = 1
		fk: Odin_Frame_Kind = .Array if f.one == .Array else .Object
		i, hint, held := f.i, f.hint, f.held
		append(&s.frames, Odin_Frame{kind = fk, i = i, part = part, hint = hint, held = held})
		return
	}
	out := Spelled{decl = -1, rules = r}
	carrier := false
	#partial switch f.one {
	case .Bool:    out.type = "bool"
	case .Integer: out.type, out.rules = integer_spelled(s, out.rules)
	case .Number:  out.type = "f64" if f64_holds(out.rules) else NUMBER_TEXT
	case .Bytes:   out.type = "[]u8"
	case .String:
		format := rules.format_of(out.rules.format)
		out.type = "string"
		switch {
		case (!out.rules.assert_format && (!s.format_assert || out.rules.format_foreign)) || format == .None:
			out.note = out.rules.format
			out.rules.format, out.rules.assert_format = "", false
		case CARRIED[format] != "":
			out.type, carrier = CARRIED[format], true
			out.rules.format, out.rules.assert_format = "", false
			s.imports += {.Time} if format == .Date_Time else {.Uuid} if format == .Uuid else {}
		case:
			out.rules.assert_format = true
		}
	}
	if f.held && out.rules != {} {
		if carrier {
			odin_refuse(s, first_keyword(out.rules))
		} else {
			out = distinct_spelled(s, part, out, f.hint)
		}
	}
	if f.set_null { out.null = true }
	s.res = out
	pop(&s.frames)
}

@(private)
step_array :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	r := rules_on(s.d.nodes[f.i].rules, .Array)
	if f.stage == 0 {
		n := s.d.nodes[f.i]
		a := s.d.arrays[n.array] if n.array >= 0 else rules.Array{items = rules.NONE}
		f.a = a
		f.element = strings.concatenate({f.hint, "_Item"}, s.a)
		append(&s.path, tape.All{})
		f.whole_inc = u8(r.unique) + u8(len(a.prefix) > 0)
		s.whole += int(f.whole_inc)
		f.tuple = len(a.prefix) > 0 && (r.min_items != u64(len(a.prefix)) || (r.max_items.? or_else 0) != u64(len(a.prefix)))
		if len(a.prefix) > 0 && !f.tuple {
			f.stage, f.idx = 1, 0
			el := f.element
			append(&s.frames, Odin_Frame{kind = .Type, at = a.prefix[0], hint = el, held = true})
			return
		}
		start_array_items(s, fi)
		return
	}
	if f.stage == 1 {
		t := odin_member_type(s, s.res)
		f.tuple ||= (f.idx > 0 && t != f.element_type) || (strings.has_prefix(t, "^") && !takes_null(s, f.a.prefix[f.idx]))
		f.element_type = t
		f.idx += 1
		if f.idx < len(f.a.prefix) {
			next_at, el := f.a.prefix[f.idx], f.element
			append(&s.frames, Odin_Frame{kind = .Type, at = next_at, hint = el, held = true})
			return
		}
		if f.tuple {
			start_array_items(s, fi)
			return
		}
		ibuf: [24]u8 = ---
		out := Spelled{decl = -1, rules = r, type = strings.concatenate({"[", strconv.write_int(ibuf[:], i64(len(f.a.prefix)), 10), "]", f.element_type}, s.a)}
		out.rules.min_items, out.rules.max_items = 0, nil
		finish_array(s, pop(&s.frames), out)
		return
	}
	item := s.res
	out := Spelled{decl = -1, rules = r, type = strings.concatenate({"[]", odin_held_type(item, s.a)}, s.a)}
	if item.type == s.null_type && !item.null { odin_refuse(s, "type") }
	finish_array(s, pop(&s.frames), out)
}

@(private = "file")
start_array_items :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	items := f.a.items
	if f.tuple {
		arms := slice.clone_to_dynamic(f.a.prefix, s.a)
		append(&arms, f.a.items if f.a.items != rules.NONE else odin_any_node(s))
		items = node_added(s, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, any_of = arms[:]})
	}
	f.stage = 2
	el := f.element
	append(&s.frames, Odin_Frame{kind = .Type, at = items, hint = el, held = true})
}

@(private = "file")
finish_array :: proc(s: ^Source, f: Odin_Frame, out: Spelled) {
	out := out
	s.whole -= int(f.whole_inc)
	pop(&s.path)
	if f.tuple || (f.held && rules_on(out.rules, .Array) != {}) {
		out = distinct_spelled(s, f.part, out, f.hint)
		if f.tuple {
			fr := rules.Node{kinds = rules.EVERY_KIND, array = add_block(&s.d.arrays, rules.Array{prefix = f.a.prefix, items = f.a.items}), object = -1, resource = s.d.nodes[f.i].resource}
			fragment_registered(s, out.type, fr, "prefixItems")
		}
	}
	s.res = out
}

@(private)
step_object :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	r := rules_on(s.d.nodes[f.i].rules, .Object)
	if f.stage == 0 {
		n := s.d.nodes[f.i]
		o := s.d.objects[n.object] if n.object >= 0 else rules.Object{additional = rules.NONE, keys = rules.NONE}
		other, forbids := o.additional, false
		if kinds, plain := kinds_only(s, other); plain {
			other = rules.NONE if (kinds == rules.EVERY_KIND || (!s.has_bytes && kinds == rules.EVERY_JSON_KIND)) else other
			forbids = kinds == {}
		}
		if len(o.members) == 0 && !forbids {
			append(&s.path, tape.All{})
			f.stage = 1
			vhint := strings.concatenate({f.hint, "_Value"}, s.a)
			append(&s.frames, Odin_Frame{kind = .Type, at = other, hint = vhint, held = true})
			return
		}
		if r.min_members > 0 || r.max_members != nil { odin_refuse(s, first_keyword(r)) }
		k := odin_declare(s, f.part, f.hint)
		if k < 0 { pop(&s.frames); return }
		s.decls[k].null = f.part.kind == nil && .Null in n.kinds
		name := s.decls[k].name
		b := strings.builder_make(s.a)
		odin_comment(&b, "", n.description)
		odin_put(&b, name, " :: struct {\n")
		f.o, f.other, f.forbids, f.k, f.name, f.b, f.fields = o, other, forbids, k, name, b, make(map[string]bool, len(o.members) + 2, s.a)
		f.stage, f.idx = 2, 0
		if len(o.members) > 0 {
			push_object_member(s, fi)
		} else {
			finish_object_members(s, fi)
		}
		return
	}
	if f.stage == 1 {
		f_done := pop(&s.frames)
		pop(&s.path)
		out := Spelled{type = strings.concatenate({"map[string]", odin_held_type(s.res, s.a)}, s.a), rules = r, decl = -1}
		s.res = distinct_spelled(s, f_done.part, out, f_done.hint) if (f_done.held && r != {}) else out
		return
	}
	if f.stage == 2 {
		m := f.o.members[f.idx]
		node := f.other if m.only_required else m.node
		value := s.res
		if at := settled(s, odin_target(s, node)); at != rules.NONE {
			value.rules.read_only ||= s.d.nodes[at].rules.read_only
			value.rules.write_only ||= s.d.nodes[at].rules.write_only
		}
		if value.rules.read_only && value.rules.write_only { odin_refuse(s, "writeOnly") }
		pop(&s.path)
		raw_field := spelled_as_is(m.name, false, s.a)
		field := odin_unique(&f.fields, raw_field if raw_field != "" else "member", s.a)
		if at := odin_target(s, node); at != rules.NONE { odin_comment(&f.b, "\t", s.d.nodes[at].description) }
		if value.note != "" { odin_comment(&f.b, "\t", strings.concatenate({"format: ", value.note}, s.a)) }
		odin_put(&f.b, "\t", field, ": ")
		t := odin_member_type(s, value)
		tn := takes_null(s, node)
		absent := !m.required && !tn
		if absent && !strings.has_prefix(t, "^") && !strings.has_prefix(t, "Maybe(") {
			t = strings.concatenate({"Maybe(", t, ")"}, s.a)
		}
		strings.write_string(&f.b, t)
		member_tag(s, &f.b, f.name, m, field, value.rules, (absent || strings.has_prefix(t, "^") || t == NUMBER_TEXT) && !tn, absent, !m.required && tn)
		strings.write_string(&f.b, ",\n")
		if !m.required { default_spelled(s, f.name, field, t, node, value) }
		f.idx += 1
		if f.idx < len(f.o.members) {
			push_object_member(s, fi)
		} else {
			finish_object_members(s, fi)
		}
		return
	}
	pop(&s.path)
	odin_put(&f.b, "\t", odin_unique(&f.fields, "extra", s.a), ": map[string]", odin_held_type(s.res, s.a), " `stury:\",unknown\"`,\n")
	close_object_struct(s, pop(&s.frames))
}

@(private = "file")
push_object_member :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	m := f.o.members[f.idx]
	if m.only_required && f.forbids { odin_refuse(s, "required") }
	node := f.other if m.only_required else m.node
	append(&s.path, tape.Name(m.name))
	if m.name == "" { odin_refuse(s, "properties") }
	ft := spelled_as_is(m.name, true, s.a)
	hint := strings.concatenate({f.name, "_", ft if ft != "" else "Member"}, s.a)
	append(&s.frames, Odin_Frame{kind = .Type, at = node, hint = hint, held = false})
}

@(private = "file")
finish_object_members :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	odin_put(&f.b, "\t", odin_unique(&f.fields, "set", s.a), ": model.Fields_Set,\n")
	if (f.other != rules.NONE || f.part.whole) && !f.forbids {
		append(&s.path, tape.All{})
		f.stage = 3
		other, hint := f.other, strings.concatenate({f.name, "_Value"}, s.a)
		append(&s.frames, Odin_Frame{kind = .Type, at = other, hint = hint, held = true})
		return
	}
	close_object_struct(s, pop(&s.frames))
}

@(private = "file")
close_object_struct :: proc(s: ^Source, f: Odin_Frame) {
	b := f.b
	strings.write_string(&b, "}\n")
	s.decls[f.k].text, s.decls[f.k].open = strings.to_string(b), false
	if f.forbids { odin_put(&s.registers, "\tmodel.register_extra(reg, ", f.name, ", .Forbid) or_return\n") }
	s.res = {type = f.name, decl = f.k}
}

@(private)
step_arms :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	if f.stage == 0 {
		n := s.d.nodes[f.i]
		arms := make([dynamic]Odin_Arm, s.a)
		null := .Null in n.kinds && len(n.any_of) == 0 && len(n.one_of) == 0
		if len(n.any_of) == 0 && len(n.one_of) == 0 {
			for k in kinds_apart(s, n.kinds) {
				append(&arms, Odin_Arm{f.i, k, widened({k})})
			}
		}
		overlap, null_twice := false, false
		for x in (n.any_of if len(n.any_of) > 0 else n.one_of) {
			at := settled(s, odin_target(s, x))
			if at == rules.NONE || s.refused.kind != .None {
				s.res = {decl = -1}
				pop(&s.frames)
				return
			}
			arm := s.d.nodes[at]
			plain := arm.rules == {} && arm.array < 0 && arm.object < 0 && !arm.has_enum && arm.const_of == nil && len(arm.any_of) == 0 && len(arm.one_of) == 0
			null_twice ||= len(n.one_of) > 0 && null && .Null in arm.kinds
			switch {
			case (arm.kinds == rules.EVERY_KIND || (!s.has_bytes && arm.kinds == rules.EVERY_JSON_KIND)) && plain && len(n.one_of) <= 1:
				s.imports += {.Rules}
				s.res = {type = "rules.Value", decl = -1}
				pop(&s.frames)
				return
			case arm.kinds - {.Null} == {} && plain:
				null ||= .Null in arm.kinds
			case:
				null ||= .Null in arm.kinds
				append(&arms, Odin_Arm{x, nil, widened(arm.kinds) - {.Null}})
			}
		}
		taken: rules.Kinds
		for a in arms { overlap ||= a.kinds & taken != {}; taken += a.kinds }
		switch {
		case null_twice:
			frame_refused(s, "oneOf")
			return
		case len(arms) == 0 && null:
			s.res = {type = null_type(s), decl = -1}
			pop(&s.frames)
			return
		case len(arms) == 0:
			frame_refused(s, "false")
			return
		case len(arms) == 1 && arms[0].kind == nil:
			f.null, f.stage = null, 1
			hint := f.hint
			append(&s.frames, Odin_Frame{kind = .Type, at = arms[0].node, hint = hint, held = true})
			return
		}
		k := odin_declare(s, part_of(s, f.i), f.hint)
		if k < 0 { pop(&s.frames); return }
		s.decls[k].arms = make(map[rules.Kind]Spelled, len(arms), s.a)
		f.k, f.name, f.arms, f.overlap, f.null = k, s.decls[k].name, arms, overlap, null
		f.types, f.listed, f.stage, f.idx = make([dynamic]string, s.a), make(map[string]struct{}, len(arms), s.a), 2, 0
		push_arm(s, fi)
		return
	}
	if f.stage == 1 {
		f_done := pop(&s.frames)
		s.res.null ||= f_done.null
		return
	}
	a := f.arms[f.idx]
	value := s.res
	if kind, one := a.kind.?; one {
		s.decls[f.k].arms[kind] = value
	} else if a.kinds <= {.String, .Bool, .Integer, .Number} {
		for sk in kinds_apart(s, a.kinds) {
			if sk not_in s.decls[f.k].arms { s.decls[f.k].arms[sk] = value }
		}
	}
	if len(s.d.nodes[f.i].one_of) > 0 && !value.null && takes_null(s, a.node) { odin_refuse(s, "oneOf") }
	f.null ||= value.null
	value.null = false
	if t := odin_member_type(s, value); t not_in f.listed {
		f.listed[t] = {}
		append(&f.types, t)
	} else if len(s.d.nodes[f.i].one_of) > 0 {
		odin_refuse(s, "oneOf")
	}
	f.idx += 1
	if f.idx < len(f.arms) {
		push_arm(s, fi)
		return
	}
	f_done := pop(&s.frames)
	b := strings.builder_make(s.a)
	odin_comment(&b, "", s.d.nodes[f_done.i].description)
	strings.write_string(&b, f_done.name)
	if len(f_done.types) == 1 && !f_done.null {
		odin_put(&b, " :: ", f_done.types[0], "\n")
		s.decls[f_done.k].text, s.decls[f_done.k].open = strings.to_string(b), false
		s.res = {type = f_done.name, decl = f_done.k}
		return
	}
	strings.write_string(&b, " :: union {" if f_done.null else " :: union #no_nil {")
	for t, j in f_done.types { odin_put(&b, ", " if j > 0 else "", t) }
	strings.write_string(&b, "}\n")
	s.decls[f_done.k].text, s.decls[f_done.k].open = strings.to_string(b), false
	if f_done.overlap {
		odin_put(&s.registers, "\tmodel.register_union(reg, {", f_done.name, ", .One_Match, \"\"}) or_return\n" if len(s.d.nodes[f_done.i].one_of) > 0 else ", .First_Match, \"\"}) or_return\n")
	}
	s.res = {type = f_done.name, decl = f_done.k}
}

@(private = "file")
push_arm :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	a := f.arms[f.idx]
	ibuf: [24]u8 = ---
	suffix := KIND_NAMES[a.kind.?] if a.kind != nil else strconv.write_int(ibuf[:], i64(f.idx + 1), 10)
	arm_hint := strings.concatenate({f.name, "_", suffix}, s.a)
	if kind, one := a.kind.?; one {
		append(&s.frames, Odin_Frame{kind = .Kind, i = a.node, one = kind, hint = arm_hint, held = true})
	} else {
		append(&s.frames, Odin_Frame{kind = .Type, at = a.node, hint = arm_hint, held = true})
	}
}


@(private)
distinct_spelled :: proc(s: ^Source, part: Odin_Part, spelled: Spelled, hint: string) -> Spelled {
	k := odin_declare(s, part, hint)
	if k < 0 { return {decl = -1} }
	name := s.decls[k].name
	s.decls[k].text = strings.concatenate({name, " :: distinct ", spelled.type, "\n"}, s.a)
	s.decls[k].open = false
	if items := tag_items(s, spelled.rules); items != "" {
		odin_put(&s.registers, "\tmodel.register_type(reg, {", name, ", ")
		strings.write_quoted_string(&s.registers, items)
		strings.write_string(&s.registers, "}) or_return\n")
	}
	return {type = name, decl = k}
}


@(private)
Operands :: struct {
	texts:     [dynamic]string,
	numbers:   [dynamic]i64,
	truth:     [2]bool,
	null:      bool,
	kinds:     rules.Kinds,
	unspelled: rules.Kinds,
}

@(private = "file")
operands_of :: proc(s: ^Source, n: ^rules.Node) -> (o: Operands, refused: string) {
	o.texts.allocator, o.numbers.allocator = s.a, s.a
	values := n.enum_of if n.has_enum else []rules.Value{n.const_of.?}
	kinds := widened(n.kinds)
	judged := rules.Node{kinds = n.kinds, rules = n.rules, array = -1, object = -1}
	judged.rules.assert_format ||= s.format_assert && !n.rules.format_foreign
	leaf: rules.Leaf
	lerr: runtime.Allocator_Error
	if leaf, refused, lerr = rules.leaf_of(&judged, {}, s.a, nil, s.backing); refused != "" { return }
	if lerr != nil { refused = "out of memory"; return }
	rs, rserr := regex.scratch_make(s.backing)
	if rserr.kind != .None { refused = "out of memory"; return }
	defer regex.scratch_destroy(&rs)
	listed_texts := make(map[string]struct{}, len(values), s.a)
	listed_numbers := make(map[i64]struct{}, len(values), s.a)
	buf: [256]u8 = ---
	for v in values {
		switch rules.value_kind(v) {
		case .Null:
			o.null ||= .Null in kinds
		case .True, .False:
			o.truth[int(rules.value_kind(v) == .True)] ||= .Bool in kinds
		case .String:
			if text, owned, sok := rules.value_string(v, buf[:], s.a); sok {
				if !owned { text = strings.clone(text, s.a) }
				fails, _ := rules.judge_string(&leaf, text, &rs, 0, s.backing)
				if .String in kinds && fails == {} && text not_in listed_texts {
					listed_texts[text] = {}
					append(&o.texts, text)
				}
			}
		case .Number:
			digits, _, nok := rules.value_number_text(v, buf[:], s.a)
			if !nok { o.kinds += {.Number}; o.unspelled += {.Number}; continue }
			d := rules.decimal_of(digits)
			whole := rules.integral(d)
			x, fits := rules.decimal_i64(d)
			fits &&= x >= -(1 << 53) && x <= 1 << 53
			if rules.judge_number(&leaf, digits, x if fits else nil) != {} || .Integer not_in kinds || (!whole && .Number not_in kinds) {
				continue
			}
			if !whole || !fits {
				o.kinds += {.Integer if whole else .Number}
				o.unspelled += {.Number}
			} else if x not_in listed_numbers {
				listed_numbers[x] = {}
				append(&o.numbers, x)
			}
		case .Bytes:
			if .Bytes in kinds { o.kinds += {.Bytes}; o.unspelled += {.Bytes} }
		case .Array:
			if .Array in kinds { o.kinds += {.Array}; o.unspelled += {.Array} }
		case .Object:
			if .Object in kinds { o.kinds += {.Object}; o.unspelled += {.Object} }
		}
	}
	o.kinds += ({.String} if len(o.texts) > 0 else {}) + ({.Integer} if len(o.numbers) > 0 else {}) + ({.Null} if o.null else {})
	if o.truth[0] || o.truth[1] {
		o.kinds += {.Bool}
		o.unspelled += {} if o.truth[0] == o.truth[1] else {.Bool}
	}
	return
}

@(private)
enum_judged :: proc(s: ^Source, n: ^rules.Node) -> (bool, Operands) {
	if !n.has_enum && n.const_of == nil { return false, {} }
	o, refused := operands_of(s, n)
	return refused == "" && (o.unspelled != {} || (n.has_enum && n.const_of != nil)), o
}

@(private)
enum_spelled :: proc(s: ^Source, i: rules.Node_Index, hint: string) -> (out: Spelled) {
	n := s.d.nodes[i]
	out.decl = -1
	o, refused := operands_of(s, &n)
	if refused != "" { odin_refuse(s, refused); return }
	out.null = o.null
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
	if len(o.texts) > 0 {
		arm := enum_declared(s, part_of(s, i, .String), "", o.texts[:], nil, strings.concatenate({name, "_String"}, s.a))
		if arm < 0 { return {decl = -1} }
		strings.write_string(&b, s.decls[arm].name)
		for op, val in s.decls[arm].literals { literals[op] = strings.concatenate({name, "(", val, ")"}, s.a) }
	}
	if len(o.numbers) > 0 {
		arm := enum_declared(s, part_of(s, i, .Integer), "", nil, o.numbers[:], strings.concatenate({name, "_Integer"}, s.a))
		if arm < 0 { return {decl = -1} }
		odin_put(&b, ", " if len(o.texts) > 0 else "", s.decls[arm].name)
		for op, val in s.decls[arm].literals { literals[op] = strings.concatenate({name, "(", val, ")"}, s.a) }
	}
	strings.write_string(&b, ", bool}\n" if o.truth[0] else "}\n")
	if o.truth[0] {
		literals["true"] = strings.concatenate({name, "(true)"}, s.a)
		literals["false"] = strings.concatenate({name, "(false)"}, s.a)
	}
	s.decls[k].text, s.decls[k].open, s.decls[k].literals = strings.to_string(b), false, literals
	return {type = name, decl = k}
}

@(private = "file")
enum_declared :: proc(s: ^Source, part: Odin_Part, description: string, texts: []string, numbers: []i64, hint: string) -> int {
	k := odin_declare(s, part, hint)
	if k < 0 { return -1 }
	name := s.decls[k].name
	b := strings.builder_make(s.a)
	odin_comment(&b, "", description)
	odin_put(&b, name, " :: enum i64 {\n" if len(numbers) > 0 else " :: enum {\n")
	members := make(map[string]bool, len(texts) + len(numbers), s.a)
	literals := make(map[string]string, len(texts) + len(numbers), s.a)
	renames := strings.builder_make(s.a)
	ibuf, ubuf: [24]u8 = ---, ---
	for x in numbers {
		member := strings.concatenate({"V", "M" if x < 0 else "", strconv.write_uint(ubuf[:], u64(-x) if x < 0 else u64(x), 10)}, s.a)
		xs := strconv.write_int(ibuf[:], x, 10)
		odin_put(&b, "\t", member, " = ", xs, ",\n")
		literals[strings.concatenate({"n", xs}, s.a)] = strings.concatenate({name, ".", member}, s.a)
	}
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
	strings.write_string(&b, "}\n")
	s.decls[k].text, s.decls[k].open, s.decls[k].literals = strings.to_string(b), false, literals
	if len(numbers) > 0 || strings.builder_len(renames) > 0 {
		odin_put(&s.registers, "\tmodel.register_enum(reg, {", name)
		if len(numbers) > 0 {
			strings.write_string(&s.registers, ", true, nil")
		} else {
			odin_put(&s.registers, ", false, []model.Enum_Rename{", strings.to_string(renames), "}")
		}
		strings.write_string(&s.registers, "}) or_return\n")
	}
	return k
}

