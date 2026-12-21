// Odin code generation: frame-machine type, node, judged, scalar, and distinct emitters.
package gen

import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/schema/rules"

@(private, optimization_mode = "favor_size")
every_kind :: proc "contextless" (s: ^Source, kinds: rules.Kinds) -> bool {
	return kinds == rules.EVERY_KIND || (!s.has_bytes && kinds == rules.EVERY_JSON_KIND)
}

@(private = "file", optimization_mode = "favor_size")
pattern_hits_member :: proc(s: ^Source, o: rules.Object) -> bool {
	re, cerr := regex.compile(o.patterns[0].expression, .Ecma, {}, s.a, s.backing)
	if cerr.kind == .Memory { s.memory.refused = true; return true }
	if cerr.kind != .None { return true }
	rs, rerr := regex.scratch_make(s.backing)
	if rerr.kind != .None { s.memory.refused = true; return true }
	defer regex.scratch_destroy(&rs)
	for m in o.members {
		if m.only_required { continue }
		found, serr := regex.search(&re, m.name, 0, nil, &rs, 0)
		if found || serr.kind != .None { return true }
	}
	return false
}

@(private, optimization_mode = "favor_size")
step_type :: proc(s: ^Source, fi: int) {
	f := &s.frames[fi]
	if f.stage == 0 {
		i := settled(s, odin_target(s, f.i))
		if i == rules.NONE {
			s.imports += {.Rules}
			s.res = {type = "rules.Value", decl = -1}
			pop(&s.frames)
			return
		}
		part := part_of(s, i)
		if k, ok := s.of_node[part]; ok {
			d := &s.decls[k]
			r: rules.Rules
			if d.has_pending {
				if f.held { register_decl_rules(s, k) } else { r = d.pending }
			}
			s.res = {type = d.name, decl = k, null = d.null, rules = r}
			pop(&s.frames)
			return
		}
		if s.refused.kind != .None { frame_refused(s, "$ref"); return }
		judged_self := s.judged_bind.active && s.judged_bind.outer.node == part.node && s.judged_bind.outer.kind == part.kind
		if s.spelling[part] || judged_self {
			target := s.judged_bind.inner if judged_self && !s.spelling[part] else part
			for j := len(s.frames) - 2; j >= 0; j -= 1 {
				fr := s.frames[j]
				if (fr.kind != .Array && fr.kind != .Object) || fr.part != target { continue }
				if (fr.kind == .Array && (fr.stage == 1 || fr.stage == 2)) || (fr.kind == .Object && fr.stage == 1) {
					k := odin_declare(s, fr.part, fr.hint)
					if k < 0 { pop(&s.frames); return }
					s.res = {type = s.decls[k].name, decl = k, null = s.decls[k].null}
					pop(&s.frames)
					return
				}
				break
			}
			frame_refused(s, "$ref")
			return
		}
		s.spelling[part] = true
		f.part, f.stage = part, 1
		hint, held := f.hint, f.held
		append(&s.frames, Odin_Frame{kind = .Node, i = i, hint = hint, held = held})
		return
	}
	if k, ok := s.of_node[f.part]; ok { s.decls[k].null = s.res.null }
	delete_key(&s.spelling, f.part)
	pop(&s.frames)
}

@(private, optimization_mode = "favor_size")
step_node :: proc(s: ^Source, fi: int) {
	f := s.frames[fi]
	n := &s.d.nodes[f.i]
	if keyword := unspelled(n); keyword != "" { frame_refused(s, keyword); return }
	if n.array >= 0 && .Array in n.kinds && len(s.d.arrays[n.array].keys) > 0 {
		frame_refused(s, "primaryKey" if s.d.arrays[n.array].keys[0].primary else "uniqueKeys")
		return
	}
	if node_judged(s, n) {
		s.frames[fi] = Odin_Frame{kind = .Judged, i = f.i, hint = f.hint, held = f.held}
		return
	}
	if n.has_enum || n.const_of != nil {
		o, refused := operands_of(s, n)
		if s.memory.refused { return }
		if refused != "" { frame_refused(s, refused); return }
		if o.unspelled != {} || (n.has_enum && n.const_of != nil) {
			s.frames[fi] = Odin_Frame{kind = .Judged, i = f.i, hint = f.hint, held = f.held, u = {judged = {enum_kinds = o.kinds, flags = {.Enums}}}}
			return
		}
		s.res = enum_spelled(s, f.i, f.hint, &o)
		pop(&s.frames)
		return
	}
	kinds := widened(n.kinds)
	one, count := rules.Kind.Null, 0
	for k in kinds_apart(s, kinds) { one, count = k, count + 1 }
	switch {
	case len(n.any_of) > 0 || len(n.one_of) > 0:
		s.frames[fi] = Odin_Frame{kind = .Arms, i = f.i, hint = f.hint}
	case count == 0 && .Null in kinds:
		s.res = {type = null_type(s), decl = -1}
		pop(&s.frames)
	case count == 0:
		frame_refused(s, "false")
	case every_kind(s, kinds) && n.rules == {} && n.array < 0 && n.object < 0:
		s.imports += {.Rules}
		s.res = {type = "rules.Value", decl = -1}
		pop(&s.frames)
	case count == 1:
		s.frames[fi] = Odin_Frame{kind = .Kind, i = f.i, hint = f.hint, held = f.held, set_null = .Null in kinds, u = {one = one}}
	case:
		s.frames[fi] = Odin_Frame{kind = .Arms, i = f.i, hint = f.hint}
	}
}

@(private, optimization_mode = "favor_size")
step_judged :: proc(s: ^Source, fi: int) {
	if s.frames[fi].stage == 0 {
		f := &s.frames[fi]
		n := s.d.nodes[f.i]
		outer := part_of(s, f.i)
		base := n
		base.not, base.cond = nil, {}
		flags, enum_kinds := f.u.judged.flags, f.u.judged.enum_kinds
		if .Enums not_in flags && (n.has_enum || n.const_of != nil) {
			if o, refused := operands_of(s, &n); !s.memory.refused && refused == "" && (o.unspelled != {} || (n.has_enum && n.const_of != nil)) {
				flags += {.Enums}
				enum_kinds = o.kinds
			}
			if s.memory.refused { return }
		}
		if .Enums in flags { base.has_enum, base.enum_of, base.const_of, base.kinds = false, nil, nil, enum_kinds }
		if .String in n.kinds && pattern_judged(n.rules.pattern) { flags += {.Pattern_Ws}; base.rules.pattern = "" }
		if .Null in n.kinds && len(n.any_of) == 0 && len(n.one_of) == 0 { flags += {.Kinds_Null}; base.kinds -= {.Null} }
		if n.array >= 0 && .Array in n.kinds {
			x := s.d.arrays[n.array]
			x.contains, x.min_contains, x.max_contains = nil, nil, nil
			base.array = add_block(&s.d.arrays, x)
		}
		keys_node := rules.NONE
		if n.object >= 0 && .Object in n.kinds {
			o := s.d.objects[n.object]
			keys_node = o.keys
			kinds, plain := kinds_only(s, o.additional)
			pattern_extra := len(o.patterns) == 1 && o.keys == rules.NONE && o.additional != rules.NONE && plain && kinds == {} && !pattern_hits_member(s, o)
			if s.memory.refused { pop(&s.frames); return }
			pattern_other := len(o.patterns) > 0 && o.additional != rules.NONE && (!plain || !every_kind(s, kinds)) && !pattern_extra
			x := o
			x.keys, x.patterns, x.dependents = rules.NONE, nil, nil
			if pattern_extra {
				flags += {.Pattern_Extra}
				x.additional = o.patterns[0].node
				keys_node = names_node(s, o)
			} else if pattern_other {
				flags += {.Pattern_Other}
				x.additional = rules.NONE
			}
			base.object = add_block(&s.d.objects, x)
		}
		at := node_added(s, base)
		if at == rules.NONE { pop(&s.frames); return }
		if name, named := s.d.names[f.i]; named { s.d.names[at] = name }
		s.whole += 1
		inner := part_of(s, at)
		f.u.judged = {outer = outer, inner = inner, saved_bind = s.judged_bind, keys_node = keys_node, flags = flags}
		f.stage = 1
		s.judged_bind = {inner = inner, outer = outer, active = true}
		hint, held := f.hint, f.held
		append(&s.frames, Odin_Frame{kind = .Node, i = at, hint = hint, held = held})
		return
	}
	f := pop(&s.frames)
	j := f.u.judged
	n := s.d.nodes[f.i]
	s.judged_bind = j.saved_bind
	s.whole -= 1
	out := s.res
	switch {
	case .Kinds_Null in j.flags:
		out.null = takes_null(s, f.i)
	case (n.not != nil || n.cond != {}) && out.null && !takes_null(s, f.i):
		odin_refuse(s, "not" if n.not != nil else "if")
	}
	if s.refused.kind != .None { s.res = out; return }
	if k, own := s.of_node[j.inner]; !own || k != out.decl {
		out = distinct_spelled(s, j.inner, out, f.hint, flush = false)
		if out.decl < 0 { s.res = out; return }
	}
	if out.rules != {} { s.decls[out.decl].pending, s.decls[out.decl].has_pending = out.rules, true }
	s.of_node[j.outer] = out.decl
	fr := rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, not = n.not, cond = n.cond, resource = n.resource}
	if .Pattern_Ws in j.flags { fr.rules.pattern = n.rules.pattern }
	if .Enums in j.flags { fr.has_enum, fr.enum_of, fr.const_of = n.has_enum, n.enum_of, n.const_of }
	has_contains := false
	if n.array >= 0 && .Array in n.kinds {
		a := s.d.arrays[n.array]
		if c, has := a.contains.?; has {
			has_contains = true
			fr.array = add_block(&s.d.arrays, rules.Array{items = rules.NONE, contains = c, min_contains = a.min_contains, max_contains = a.max_contains})
		}
	}
	obj_kw := "propertyNames"
	if n.object >= 0 && .Object in n.kinds {
		o := s.d.objects[n.object]
		if j.keys_node != rules.NONE || len(o.patterns) > 0 || len(o.dependents) > 0 {
			if j.keys_node == rules.NONE {
				obj_kw = "patternProperties" if len(o.patterns) > 0 else "dependentRequired" if len(o.dependents[0].required) > 0 else "dependentSchemas"
			}
			x := rules.Object{additional = rules.NONE, keys = j.keys_node, patterns = nil if .Pattern_Extra in j.flags else o.patterns, dependents = o.dependents}
			if .Pattern_Other in j.flags {
				names := make([dynamic]rules.Member, s.a)
				any_val := node_added(s, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
				for m in o.members { if !m.only_required { append(&names, rules.Member{name = m.name, node = any_val}) } }
				x.members, x.additional = names[:], o.additional
			}
			fr.object = add_block(&s.d.objects, x)
		}
	}
	first := "not" if n.not != nil else "if" if n.cond != {} else "enum" if n.has_enum else "const" if .Enums in j.flags else "pattern" if .Pattern_Ws in j.flags else "contains" if has_contains else obj_kw
	fragment_registered(s, out.type, fr, first)
	s.res = out
}

@(private, optimization_mode = "favor_size")
step_kind :: proc(s: ^Source, fi: int) {
	if s.frames[fi].stage == 1 {
		f := pop(&s.frames)
		if f.set_null { s.res.null = true }
		return
	}
	f := &s.frames[fi]
	n := &s.d.nodes[f.i]
	one := f.u.one
	r := rules_on(n.rules, one)
	part := part_of(s, f.i, nil if card(kinds_apart(s, n.kinds)) == 1 else one)
	if one == .Array || one == .Object {
		f.stage = 1
		fk: Odin_Frame_Kind = .Array if one == .Array else .Object
		i, hint, held := f.i, f.hint, f.held
		append(&s.frames, Odin_Frame{kind = fk, i = i, part = part, hint = hint, held = held})
		return
	}
	out := Spelled{decl = -1, rules = r}
	carrier := false
	#partial switch one {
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
		if carrier { odin_refuse(s, first_keyword(out.rules)) } else { out = distinct_spelled(s, part, out, f.hint) }
	}
	if f.set_null { out.null = true }
	s.res = out
	pop(&s.frames)
}

@(private, optimization_mode = "favor_size")
register_decl_rules :: proc(s: ^Source, k: int) {
	d := &s.decls[k]
	if items := tag_items(s, d.pending); items != "" {
		odin_put(&s.registers, "\tmodel.register_type(reg, {", d.name, ", ")
		strings.write_quoted_string(&s.registers, items)
		strings.write_string(&s.registers, "}) or_return\n")
	}
	d.pending, d.has_pending = {}, false
}

@(private, optimization_mode = "favor_size")
distinct_spelled :: proc(s: ^Source, part: Odin_Part, spelled: Spelled, hint: string, flush := true) -> Spelled {
	k := odin_declare(s, part, hint)
	if k < 0 { return {decl = -1} }
	name := s.decls[k].name
	s.decls[k].text = strings.concatenate({name, " :: distinct ", spelled.type, "\n"}, s.a)
	s.decls[k].base = s.decls[spelled.decl].base if spelled.decl >= 0 && s.decls[spelled.decl].base != "" else spelled.type
	s.decls[k].open = false
	s.decls[k].pending = spelled.rules
	if flush {
		register_decl_rules(s, k)
		return {type = name, decl = k, null = spelled.null}
	}
	return {type = name, decl = k, null = spelled.null, rules = spelled.rules}
}
