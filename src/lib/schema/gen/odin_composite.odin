// Odin code generation: composite frame-machine emitters for arrays, structs/maps, and unions.
package gen

import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private, optimization_mode = "favor_size")
step_array :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	n := &s.d.nodes[f.i]
	r := rules_on(n.rules, .Array)
	a := s.d.arrays[n.array] if n.array >= 0 else rules.Array{items = rules.NONE}
	if f.stage == 0 {
		el := strings.concatenate({f.hint, "_Item"}, s.a)
		append(&s.path, tape.All{})
		whole_inc := u8(r.unique) + u8(len(a.prefix) > 0)
		s.whole += int(whole_inc)
		tuple := len(a.prefix) > 0 && (r.min_items != u64(len(a.prefix)) || (r.max_items.? or_else 0) != u64(len(a.prefix)))
		f.u.arr = {element = el, whole_inc = whole_inc, tuple = tuple}
		if len(a.prefix) > 0 && !tuple {
			f.stage = 1
			append(&s.frames, Odin_Frame{kind = .Type, i = a.prefix[0], hint = el, held = true})
			return
		}
		start_array_items(s, fi, a)
		return
	}
	if f.stage == 1 {
		t := odin_member_type(s, s.res)
		f.u.arr.tuple ||= (f.u.arr.idx > 0 && t != f.u.arr.element_type) || (strings.has_prefix(t, "^") && !takes_null(s, a.prefix[f.u.arr.idx]))
		f.u.arr.element_type = t
		f.u.arr.idx += 1
		if f.u.arr.idx < len(a.prefix) {
			next_at, el := a.prefix[f.u.arr.idx], f.u.arr.element
			append(&s.frames, Odin_Frame{kind = .Type, i = next_at, hint = el, held = true})
			return
		}
		if f.u.arr.tuple { start_array_items(s, fi, a); return }
		ibuf: [24]u8 = ---
		out := Spelled{decl = -1, rules = r, type = strings.concatenate({"[", strconv.write_int(ibuf[:], i64(len(a.prefix)), 10), "]", f.u.arr.element_type}, s.a)}
		out.rules.min_items, out.rules.max_items = 0, nil
		finish_array(s, pop(&s.frames), a, out)
		return
	}
	item := s.res
	out := Spelled{decl = -1, rules = r, type = strings.concatenate({"[]", odin_held_type(item, s.a)}, s.a)}
	if s.null_type != "" && item.type == s.null_type && !item.null { odin_refuse(s, "type") }
	finish_array(s, pop(&s.frames), a, out)
}

@(private = "file", optimization_mode = "favor_size")
start_array_items :: proc(s: ^Source, fi: int, a: rules.Array) {
	f := &s.frames[fi]
	items := a.items
	if f.u.arr.tuple {
		arms := slice.clone_to_dynamic(a.prefix, s.a)
		append(&arms, a.items if a.items != rules.NONE else node_added(s, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1}))
		items = node_added(s, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, any_of = arms[:]})
	}
	f.stage = 2
	el := f.u.arr.element
	append(&s.frames, Odin_Frame{kind = .Type, i = items, hint = el, held = true})
}

@(private = "file", optimization_mode = "favor_size")
finish_array :: proc(s: ^Source, f: Odin_Frame, a: rules.Array, out: Spelled) {
	out := out
	s.whole -= int(f.u.arr.whole_inc)
	pop(&s.path)
	if f.u.arr.tuple || (f.held && rules_on(out.rules, .Array) != {}) {
		out = distinct_spelled(s, f.part, out, f.hint)
		if f.u.arr.tuple {
			fr := rules.Node{kinds = rules.EVERY_KIND, array = add_block(&s.d.arrays, rules.Array{prefix = a.prefix, items = a.items}), object = -1, resource = s.d.nodes[f.i].resource}
			fragment_registered(s, out.type, fr, "prefixItems")
		}
	}
	s.res = out
}

@(private, optimization_mode = "favor_size")
step_object :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	if f.stage == 0 {
		n := &s.d.nodes[f.i]
		r := rules_on(n.rules, .Object)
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
			append(&s.frames, Odin_Frame{kind = .Type, i = other, hint = vhint, held = true})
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
		f.u.obj = {name = name, b = b, fields = make(map[string]bool, len(o.members) + 2, s.a), k = k, other = other, forbids = forbids}
		f.stage = 2
		if len(o.members) > 0 { push_object_member(s, fi, o) } else { finish_object_members(s, fi) }
		return
	}
	if f.stage == 1 {
		f_done := pop(&s.frames)
		pop(&s.path)
		r := rules_on(s.d.nodes[f_done.i].rules, .Object)
		out := Spelled{type = strings.concatenate({"map[string]", odin_held_type(s.res, s.a)}, s.a), rules = r, decl = -1}
		s.res = distinct_spelled(s, f_done.part, out, f_done.hint) if (f_done.held && r != {}) else out
		return
	}
	if f.stage == 2 {
		obj_idx := s.d.nodes[f.i].object
		o := s.d.objects[obj_idx]
		m := o.members[f.u.obj.idx]
		node := f.u.obj.other if m.only_required else m.node
		value := s.res
		if at := settled(s, odin_target(s, node)); at != rules.NONE {
			value.rules.read_only ||= s.d.nodes[at].rules.read_only
			value.rules.write_only ||= s.d.nodes[at].rules.write_only
		}
		if value.rules.read_only && value.rules.write_only { odin_refuse(s, "writeOnly") }
		pop(&s.path)
		raw_field := spelled_as_is(m.name, false, s.a)
		field := odin_unique(&f.u.obj.fields, raw_field if raw_field != "" else "member", s.a)
		if at := odin_target(s, node); at != rules.NONE { odin_comment(&f.u.obj.b, "\t", s.d.nodes[at].description) }
		if value.note != "" { odin_comment(&f.u.obj.b, "\t", value.note, "format: ") }
		odin_put(&f.u.obj.b, "\t", field, ": ")
		t := odin_member_type(s, value)
		tn := takes_null(s, node)
		absent := !m.required && !tn
		if absent && !strings.has_prefix(t, "^") && !strings.has_prefix(t, "Maybe(") {
			t = strings.concatenate({"Maybe(", t, ")"}, s.a)
		}
		strings.write_string(&f.u.obj.b, t)
		member_tag(s, &f.u.obj.b, f.u.obj.name, m, field, value.rules, (absent || strings.has_prefix(t, "^") || t == NUMBER_TEXT) && !tn, absent, !m.required && tn)
		strings.write_string(&f.u.obj.b, ",\n")
		if !m.required { default_spelled(s, f.u.obj.name, field, t, node, value) }
		f.u.obj.idx += 1
		if f.u.obj.idx < len(o.members) { push_object_member(s, fi, o) } else { finish_object_members(s, fi) }
		return
	}
	pop(&s.path)
	odin_put(&f.u.obj.b, "\t", odin_unique(&f.u.obj.fields, "extra", s.a), ": map[string]", odin_held_type(s.res, s.a), " `stury:\",unknown\"`,\n")
	close_object_struct(s, pop(&s.frames))
}

@(private = "file", optimization_mode = "favor_size")
push_object_member :: proc(s: ^Source, fi: int, o: rules.Object) {
	f := &s.frames[fi]
	m := o.members[f.u.obj.idx]
	if m.only_required && f.u.obj.forbids { odin_refuse(s, "required") }
	node := f.u.obj.other if m.only_required else m.node
	append(&s.path, tape.Name(m.name))
	if m.name == "" { odin_refuse(s, "properties") }
	ft := spelled_as_is(m.name, true, s.a)
	hint := strings.concatenate({f.u.obj.name, "_", ft if ft != "" else "Member"}, s.a)
	append(&s.frames, Odin_Frame{kind = .Type, i = node, hint = hint, held = false})
}

@(private = "file", optimization_mode = "favor_size")
finish_object_members :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	odin_put(&f.u.obj.b, "\t", odin_unique(&f.u.obj.fields, "set", s.a), ": model.Fields_Set,\n")
	if (f.u.obj.other != rules.NONE || f.part.whole) && !f.u.obj.forbids {
		append(&s.path, tape.All{})
		f.stage = 3
		other, hint := f.u.obj.other, strings.concatenate({f.u.obj.name, "_Value"}, s.a)
		append(&s.frames, Odin_Frame{kind = .Type, i = other, hint = hint, held = true})
		return
	}
	close_object_struct(s, pop(&s.frames))
}

@(private = "file", optimization_mode = "favor_size")
close_object_struct :: proc(s: ^Source, f: Odin_Frame) {
	b := f.u.obj.b
	strings.write_string(&b, "}\n")
	s.decls[f.u.obj.k].text, s.decls[f.u.obj.k].open = strings.to_string(b), false
	if f.u.obj.forbids { odin_put(&s.registers, "\tmodel.register_extra(reg, ", f.u.obj.name, ", .Forbid) or_return\n") }
	s.res = {type = f.u.obj.name, decl = f.u.obj.k}
}

@(private, optimization_mode = "favor_size")
step_arms :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	if f.stage == 0 {
		n := s.d.nodes[f.i]
		arms := make([dynamic]Odin_Arm, s.a)
		// `null` tracks pure-null arms (and multi-type `.Null`), while `seen_null` tracks any nullable arm for `oneOf`.
		null := .Null in n.kinds && len(n.any_of) == 0 && len(n.one_of) == 0
		seen_null := null
		if len(n.any_of) == 0 && len(n.one_of) == 0 {
			for k in kinds_apart(s, n.kinds) { append(&arms, Odin_Arm{f.i, k, widened({k})}) }
		}
		overlap, null_twice := false, false
		for x in (n.any_of if len(n.any_of) > 0 else n.one_of) {
			at := settled(s, odin_target(s, x))
			if at == rules.NONE || s.refused.kind != .None { s.res = {decl = -1}; pop(&s.frames); return }
			arm := &s.d.nodes[at]
			plain := is_plain_node(arm)
			arm_null := takes_null(s, x)
			null_twice ||= len(n.one_of) > 0 && seen_null && arm_null
			seen_null ||= arm_null
			switch {
			case (arm.kinds == rules.EVERY_KIND || (!s.has_bytes && arm.kinds == rules.EVERY_JSON_KIND)) && plain && len(n.one_of) <= 1:
				s.imports += {.Rules}
				s.res = {type = "rules.Value", decl = -1}
				pop(&s.frames)
				return
			case arm.kinds - {.Null} == {} && plain:
				null ||= arm_null
			case:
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
			f.u.arms.null, f.stage = null, 1
			hint := f.hint
			append(&s.frames, Odin_Frame{kind = .Type, i = arms[0].node, hint = hint, held = true})
			return
		}
		k := odin_declare(s, part_of(s, f.i), f.hint)
		if k < 0 { pop(&s.frames); return }
		s.decls[k].arms = make(map[rules.Kind]Spelled, len(arms), s.a)
		f.u.arms = {
			name = s.decls[k].name, arms = arms, types = make([dynamic]string, s.a),
			listed = make(map[string]struct{}, len(arms), s.a), k = k, overlap = overlap, null = null,
		}
		f.stage = 2
		push_arm(s, fi)
		return
	}
	if f.stage == 1 {
		f_done := pop(&s.frames)
		s.res.null ||= f_done.u.arms.null
		return
	}
	a := f.u.arms.arms[f.u.arms.idx]
	value := s.res
	if kind, one := a.kind.?; one {
		s.decls[f.u.arms.k].arms[kind] = value
	} else if a.kinds <= {.String, .Bool, .Integer, .Number} {
		for sk in kinds_apart(s, a.kinds) {
			if sk not_in s.decls[f.u.arms.k].arms { s.decls[f.u.arms.k].arms[sk] = value }
		}
	}
	if len(s.d.nodes[f.i].one_of) > 0 && !value.null && takes_null(s, a.node) { odin_refuse(s, "oneOf") }
	f.u.arms.null ||= value.null
	value.null = false
	if t := odin_member_type(s, value); t not_in f.u.arms.listed {
		f.u.arms.listed[t] = {}
		append(&f.u.arms.types, t)
	} else if len(s.d.nodes[f.i].one_of) > 0 {
		odin_refuse(s, "oneOf")
	}
	f.u.arms.idx += 1
	if f.u.arms.idx < len(f.u.arms.arms) { push_arm(s, fi); return }
	f_done := pop(&s.frames)
	u := f_done.u.arms
	b := strings.builder_make(s.a)
	odin_comment(&b, "", s.d.nodes[f_done.i].description)
	strings.write_string(&b, u.name)
	if len(u.types) == 1 && !u.null {
		odin_put(&b, " :: ", u.types[0], "\n")
		s.decls[u.k].text, s.decls[u.k].open = strings.to_string(b), false
		s.res = {type = u.name, decl = u.k}
		return
	}
	strings.write_string(&b, " :: union {" if u.null else " :: union #no_nil {")
	for t, j in u.types { odin_put(&b, ", " if j > 0 else "", t) }
	strings.write_string(&b, "}\n")
	s.decls[u.k].text, s.decls[u.k].open = strings.to_string(b), false
	if u.overlap {
		odin_put(&s.registers, "\tmodel.register_union(reg, {", u.name, ", .One_Match, \"\"}) or_return\n" if len(s.d.nodes[f_done.i].one_of) > 0 else ", .First_Match, \"\"}) or_return\n")
	}
	s.res = {type = u.name, decl = u.k}
}

@(private = "file", optimization_mode = "favor_size")
push_arm :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	a := f.u.arms.arms[f.u.arms.idx]
	ibuf: [24]u8 = ---
	suffix := KIND_NAMES[a.kind.?] if a.kind != nil else strconv.write_int(ibuf[:], i64(f.u.arms.idx + 1), 10)
	arm_hint := strings.concatenate({f.u.arms.name, "_", suffix}, s.a)
	if kind, one := a.kind.?; one {
		append(&s.frames, Odin_Frame{kind = .Kind, i = a.node, hint = arm_hint, held = true, u = {one = kind}})
	} else {
		append(&s.frames, Odin_Frame{kind = .Type, i = a.node, hint = arm_hint, held = true})
	}
}
