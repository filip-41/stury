package xsd

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

@(private)
parse_dtd :: proc(src: []u8, budget: tape.Budget, scratch, err_alloc: runtime.Allocator) -> (schema: Dtd_Schema, err: Error) {
	if len(src) == 0 { return {}, make_error(.No_Schema, "empty DTD input", err_alloc) }
	start := spell.bom_length(src)
	bad, has_high := spell.xml_scan_ctrl_and_high(src[start:])
	if bad >= 0 { return {}, make_error(.Syntax, "illegal XML 1.0 character in DTD", err_alloc, src, u64(start + bad)) }
	if has_high && !utf8.valid_string(string(src[start:])) { return {}, make_error(.Syntax, "invalid UTF-8 in DTD", err_alloc, src, u64(start)) }
	p := Dtd_Parser{
		src = src, a = scratch, err_alloc = err_alloc, budget = budget,
		max_depth       = budget_max_depth(budget),
		expansion_limit = budget.expansion if budget.expansion > 0 else tape.default_expansion(u64(len(src))),
		frames          = make([dynamic]Dtd_Frame, 0, 8, scratch),
		active_pe       = make(map[string]bool, 8, scratch),
		param_entities  = make(map[string][]u8, 8, scratch),
		schema          = {
			elements     = make([dynamic]Dtd_Element, scratch),
			elem_map     = make(map[string]int, 16, scratch),
			all_attrs    = make([dynamic]Dtd_Attr, scratch),
			attlist_span = make(map[string][2]i32, 16, scratch),
		},
	}
	if _, aerr := append(&p.frames, Dtd_Frame{data = src, pos = start}); aerr != nil {
		return {}, make_error(.No_Memory, "out of memory", err_alloc)
	}
	dp_parse_decls(&p)
	if dp_failed(&p) {
		return {}, p.err if p.err.kind != .None else make_error(.No_Memory, "out of memory", err_alloc)
	}
	for nr in p.ndata_refs {
		if nr.notation not_in p.schema.notations {
			return {}, make_error(.Unresolved_Ref, "undeclared notation referenced by NDATA", err_alloc, src, nr.off, nr.notation)
		}
	}
	if p.in_doctype { return {}, make_error(.Syntax, "unterminated <!DOCTYPE> internal subset in DTD", err_alloc, src, dp_offset(&p)) }
	if p.include_depth != 0 { return {}, make_error(.Syntax, "unterminated INCLUDE conditional section in DTD", err_alloc, src, dp_offset(&p)) }
	return p.schema, {}
}

@(private = "file")
dp_parse_decls :: proc(p: ^Dtd_Parser) {
	for !dp_failed(p) && !p.stop {
		dp_skip_ws(p)
		ch, ok := dp_peek(p)
		if !ok { return }
		off := dp_offset(p)
		if !dp_step(p, off) { return }
		if ch == ']' {
			_, _ = dp_next_raw(p)
			if p.include_depth > 0 {
				if !dp_expect_byte(p, ']', "expected ']]>' to close INCLUDE section") { return }
				if !dp_expect_byte(p, '>', "expected ']]>' to close INCLUDE section") { return }
				p.include_depth -= 1
				continue
			}
			if p.in_doctype {
				dp_skip_ws(p)
				if !dp_expect_byte(p, '>', "expected '>' after internal DTD subset ']'") { return }
				p.in_doctype = false
				return
			}
			dp_fail(p, .Syntax, "unexpected ']' in DTD", off)
			return
		}
		if ch != '<' { dp_fail(p, .Syntax, "expected markup declaration starting with '<' in DTD", off); return }
		_, _ = dp_next_raw(p)
		c2, ok2 := dp_next_raw(p)
		if !ok2 { dp_fail(p, .Syntax, "unexpected end of DTD after '<'", off); return }
		if c2 == '?' { dp_skip_delim(p, off, '?', "unterminated processing instruction in DTD", false); continue }
		if c2 != '!' { dp_fail(p, .Syntax, "expected '<!' markup declaration in DTD", off); return }
		c3, ok3 := dp_peek_raw(p)
		if !ok3 { dp_fail(p, .Syntax, "unexpected end of DTD after '<!'", off); return }
		if c3 == '-' {
			_, _ = dp_next_raw(p)
			if !dp_expect_byte(p, '-', "expected '<!--' comment opener in DTD") { return }
			dp_skip_delim(p, off, '-', "unterminated DTD comment", true)
			continue
		}
		if c3 == '[' { _, _ = dp_next_raw(p); dp_parse_conditional_section(p, off); continue }
		kw, kw_ok := dp_req_name(p, off, "expected DTD declaration keyword after '<!'")
		if !kw_ok { return }
		switch kw {
		case "DOCTYPE":  dp_parse_doctype(p, off)
		case "ELEMENT":  dp_parse_element_decl(p, off)
		case "ATTLIST":  dp_parse_attlist_decl(p, off)
		case "ENTITY":   dp_parse_entity_decl(p, off)
		case "NOTATION": dp_parse_notation_decl(p, off)
		case: dp_fail(p, .Syntax, "unknown DTD declaration keyword", off, kw); return
		}
	}
}

@(private = "file")
dp_parse_doctype :: proc(p: ^Dtd_Parser, off: u64) {
	if p.in_doctype || p.include_depth > 0 { dp_fail(p, .Syntax, "nested <!DOCTYPE> declaration is not allowed", off); return }
	if !dp_req_ws(p, off, "expected whitespace after <!DOCTYPE") { return }
	root_name, ok := dp_req_name(p, off, "expected root element name in <!DOCTYPE>")
	if !ok { return }
	p.schema.doctype_root = root_name
	had_ws := dp_skip_ws(p)
	ch, has := dp_peek(p)
	if !has { dp_fail(p, .Syntax, "unterminated <!DOCTYPE> declaration", off); return }
	if ch == 'S' || ch == 'P' {
		if !had_ws { dp_fail(p, .Syntax, "expected whitespace before SYSTEM/PUBLIC in <!DOCTYPE>", off, root_name); return }
		if _, eok := dp_parse_external_id(p, off, false, root_name); !eok { return }
		ch, has = dp_peek(p)
		if !has { dp_fail(p, .Syntax, "unterminated <!DOCTYPE> declaration", off); return }
		if ch == '>' {
			dp_fail(p, .Unsupported, "external DTD SYSTEM/PUBLIC subset is not supported without an internal subset", off, root_name)
			return
		}
	}
	if ch == '[' { _, _ = dp_next_raw(p); p.in_doctype = true; return }
	if ch == '>' { _, _ = dp_next_raw(p); p.stop = true; return }
	dp_fail(p, .Syntax, "expected '[' or '>' in <!DOCTYPE>", off)
}

@(private = "file")
dp_parse_conditional_section :: proc(p: ^Dtd_Parser, off: u64) {
	dp_skip_ws(p)
	kw, ok := dp_req_name(p, off, "expected INCLUDE or IGNORE in DTD conditional section")
	if !ok { return }
	dp_skip_ws(p)
	if !dp_expect_byte(p, '[', "expected '[' after conditional section keyword") { return }
	switch kw {
	case "INCLUDE":
		p.include_depth += 1
		if p.include_depth > p.max_depth { dp_fail(p, .Budget_Exceeded, "DTD conditional section nesting depth exceeded", off) }
	case "IGNORE": dp_skip_ignored_section(p, off)
	case: dp_fail(p, .Syntax, "conditional section keyword must be INCLUDE or IGNORE", off, kw)
	}
}

@(private = "file")
dp_parse_element_decl :: proc(p: ^Dtd_Parser, off: u64) {
	if !dp_req_ws(p, off, "expected whitespace after <!ELEMENT") { return }
	name, nok := dp_req_name(p, off, "expected element name in <!ELEMENT>")
	if !nok || !dp_req_ws(p, off, "expected whitespace after element name in <!ELEMENT>", name) { return }
	el := Dtd_Element{name = name, offset = off}

	ch, has := dp_peek(p)
	if !has { dp_fail(p, .Syntax, "unexpected end of DTD in <!ELEMENT>", off, name); return }
	if ch == '(' {
		_, _ = dp_next_raw(p)
		dp_skip_ws(p)
		c2, has2 := dp_peek(p)
		if !has2 { dp_fail(p, .Syntax, "unterminated content model in <!ELEMENT>", off, name); return }
		if c2 == '#' {
			_, _ = dp_next_raw(p)
			if kw, kw_ok := dp_read_name(p); !kw_ok || kw != "PCDATA" {
				dp_fail(p, .Syntax, "expected #PCDATA in DTD content model", off, name); return
			}
			dp_skip_ws(p)
			mc, mhas := dp_peek(p)
			if !mhas { dp_fail(p, .Syntax, "unterminated mixed content model in <!ELEMENT>", off, name); return }
			mixed: []string
			if mc == ')' {
				_, _ = dp_next_raw(p)
			} else if mc == '|' {
				_, _ = dp_next_raw(p)
				mixed = dp_parse_pipe_list(p, off, true, "expected child element name in mixed content model")
				if dp_failed(p) { return }
			} else {
				dp_fail(p, .Syntax, "expected '|' or ')' in mixed content model", off, name); return
			}
			has_star := false
			if sc, shas := dp_peek(p); shas && sc == '*' { _, _ = dp_next_raw(p); has_star = true }
			if len(mixed) > 0 && !has_star {
				dp_fail(p, .Syntax, "mixed content model with child elements must end with '*'", off, name); return
			}
			el.kind = .Mixed if len(mixed) > 0 else .Pcdata
			el.mixed_names = mixed
		} else {
			el.kind = .Children
			grp, gok := dp_parse_cp_group(p, off, 1)
			if !gok { return }
			mp, merr := new(Compiled_Particle, p.a)
			if merr != nil { p.oom = true; return }
			mp^ = grp
			el.model = mp
		}
	} else {
		spec, sok := dp_req_name(p, off, "expected content specification in <!ELEMENT>", name)
		if !sok { return }
		switch spec {
		case "EMPTY": el.kind = .Empty
		case "ANY":   el.kind = .Any
		case: dp_fail(p, .Syntax, "invalid <!ELEMENT> content specification (expected EMPTY, ANY, or group)", off, spec); return
		}
	}
	dp_skip_ws(p)
	if !dp_expect_byte(p, '>', "expected '>' to close <!ELEMENT>") { return }
	_, val_ptr, just_inserted, merr := map_entry(&p.schema.elem_map, name)
	if merr != nil { p.oom = true; return }
	if !just_inserted { dp_fail(p, .Duplicate_Name, "duplicate <!ELEMENT> declaration", off, name); return }
	idx := len(p.schema.elements)
	if _, err := append(&p.schema.elements, el); err != nil { p.oom = true; return }
	val_ptr^ = idx
}

@(private = "file")
dp_parse_occ :: proc(p: ^Dtd_Parser) -> (min_o, max_o: u64) {
	ch, has := dp_peek(p)
	if !has { return 1, 1 }
	switch ch {
	case '?': _, _ = dp_next_raw(p); return 0, 1
	case '*': _, _ = dp_next_raw(p); return 0, UNBOUNDED
	case '+': _, _ = dp_next_raw(p); return 1, UNBOUNDED
	}
	return 1, 1
}

@(private = "file")
dp_parse_cp_group :: proc(p: ^Dtd_Parser, off: u64, depth: int) -> (grp: Compiled_Particle, ok: bool) {
	if dp_failed(p) { return {}, false }
	if depth > p.max_depth { dp_fail(p, .Budget_Exceeded, "DTD content model nesting depth exceeded", off); return {}, false }
	if !dp_step(p, off) { return {}, false }
	kids := make([dynamic]Compiled_Particle, 0, 2, p.a)
	sep: u8 = 0

	for !dp_failed(p) {
		dp_skip_ws(p)
		ch, has := dp_peek(p)
		if !has { dp_fail(p, .Syntax, "unterminated content model group in <!ELEMENT>", off); return {}, false }
		item_off := dp_offset(p)
		item: Compiled_Particle
		if ch == '(' {
			_, _ = dp_next_raw(p)
			sub, sok := dp_parse_cp_group(p, item_off, depth + 1)
			if !sok { return {}, false }
			item = sub
		} else {
			nm, nok := dp_req_name(p, item_off, "expected element name or '(' in DTD content model")
			if !nok { return {}, false }
			min_o, max_o := dp_parse_occ(p)
			item = {name = nm, min_occ = min_o, max_occ = max_o, offset = item_off, node = -1, kind = .Elem}
		}
		if _, err := append(&kids, item); err != nil { p.oom = true; return {}, false }
		dp_skip_ws(p)
		nc, nhas := dp_peek(p)
		if !nhas { dp_fail(p, .Syntax, "unterminated content model group in <!ELEMENT>", off); return {}, false }
		if nc == ')' { _, _ = dp_next_raw(p); break }
		if nc == ',' || nc == '|' {
			if sep != 0 && sep != nc { dp_fail(p, .Syntax, "cannot mix ',' and '|' in the same DTD content group", dp_offset(p)); return {}, false }
			sep = nc
			_, _ = dp_next_raw(p)
			continue
		}
		dp_fail(p, .Syntax, "expected ',', '|', or ')' in DTD content model", dp_offset(p))
		return {}, false
	}
	min_o, max_o := dp_parse_occ(p)
	return {children = kids[:], min_occ = min_o, max_occ = max_o, offset = off, node = -1, kind = .Choice if sep == '|' else .Seq}, true
}

@(private = "file")
dtd_attr_kind_of :: proc "contextless" (name: string) -> (Dtd_Attr_Kind, bool) {
	switch name {
	case "CDATA":    return .Cdata, true
	case "ID":       return .Id, true
	case "IDREF":    return .Idref, true
	case "IDREFS":   return .Idrefs, true
	case "ENTITY":   return .Entity, true
	case "ENTITIES": return .Entities, true
	case "NMTOKEN":  return .Nmtoken, true
	case "NMTOKENS": return .Nmtokens, true
	case "NOTATION": return .Notation, true
	}
	return .Cdata, false
}

@(private = "file")
dp_parse_attlist_decl :: proc(p: ^Dtd_Parser, off: u64) {
	if !dp_req_ws(p, off, "expected whitespace after <!ATTLIST") { return }
	elem_name, eok := dp_req_name(p, off, "expected element name in <!ATTLIST>")
	if !eok { return }

	span, has_span := p.schema.attlist_span[elem_name]
	span_dirty := false
	set_ptr := &p.big_attr_sets[elem_name]
	defer if span_dirty {
		if _, merr := map_insert(&p.schema.attlist_span, elem_name, span); merr != nil { p.oom = true }
	}

	for !dp_failed(p) {
		had_ws := dp_skip_ws(p)
		ch, has := dp_peek(p)
		if !has { dp_fail(p, .Syntax, "unterminated <!ATTLIST> declaration", off, elem_name); return }
		if ch == '>' { _, _ = dp_next_raw(p); return }
		if !had_ws { dp_fail(p, .Syntax, "expected whitespace before attribute name in <!ATTLIST>", off, elem_name); return }
		a_off := dp_offset(p)
		if !dp_step(p, a_off) { return }
		attr_name, aok := dp_req_name(p, a_off, "expected attribute name in <!ATTLIST>", elem_name)
		if !aok || !dp_req_ws(p, a_off, "expected whitespace before attribute type in <!ATTLIST>", attr_name) { return }
		attr := Dtd_Attr{name = attr_name, next = -1}

		tc, thas := dp_peek(p)
		if !thas { dp_fail(p, .Syntax, "unexpected end of <!ATTLIST>", a_off, attr_name); return }
		if tc == '(' {
			_, _ = dp_next_raw(p)
			attr.kind = .Enumeration
			attr.enum_values = dp_parse_pipe_list(p, a_off, false, "expected enumeration value in <!ATTLIST>")
			if dp_failed(p) { return }
		} else {
			tname, tok := dp_req_name(p, a_off, "expected attribute type in <!ATTLIST>", attr_name)
			if !tok { return }
			kind, matched := dtd_attr_kind_of(tname)
			if !matched { dp_fail(p, .Syntax, "unknown DTD attribute type", a_off, tname); return }
			attr.kind = kind
			if attr.kind == .Notation {
				if !dp_req_ws(p, a_off, "expected whitespace after NOTATION in <!ATTLIST>", attr_name) { return }
				if !dp_expect_byte(p, '(', "expected '(' for DTD NOTATION list") { return }
				attr.enum_values = dp_parse_pipe_list(p, a_off, true, "expected notation name in <!ATTLIST>")
				if dp_failed(p) { return }
			}
		}

		if !dp_req_ws(p, a_off, "expected whitespace before attribute default in <!ATTLIST>", attr_name) { return }
		dc, dhas := dp_peek(p)
		if !dhas { dp_fail(p, .Syntax, "missing attribute default declaration in <!ATTLIST>", a_off, attr_name); return }
		if dc == '#' {
			_, _ = dp_next_raw(p)
			dkw, dok := dp_req_name(p, a_off, "expected REQUIRED, IMPLIED, or FIXED after '#' in <!ATTLIST>", attr_name)
			if !dok { return }
			switch dkw {
			case "REQUIRED": attr.required = true
			case "IMPLIED":  attr.required = false
			case "FIXED":
				if !dp_req_ws(p, a_off, "expected whitespace after #FIXED in <!ATTLIST>", attr_name) { return }
				fval, fok := dp_read_quoted(p, .Att_Value)
				if !fok { return }
				if attr.kind != .Cdata { fval = dp_collapse_spaces(p, fval) }
				attr.fixed_val, attr.has_fixed = fval, true
			case: dp_fail(p, .Syntax, "unknown attribute default keyword in <!ATTLIST>", a_off, dkw); return
			}
		} else if dc == '"' || dc == '\'' {
			dval, dok := dp_read_quoted(p, .Att_Value)
			if !dok { return }
			if attr.kind != .Cdata { dval = dp_collapse_spaces(p, dval) }
			attr.default_val, attr.has_default = dval, true
		} else {
			dp_fail(p, .Syntax, "expected #REQUIRED, #IMPLIED, #FIXED, or quoted default in <!ATTLIST>", a_off, attr_name); return
		}

		// Per XML 1.0 §3.3, first declaration for a given attribute on an element wins.
		// Scan the linked chain up to 8 attrs; promote to a hash set beyond 8 so large ATTLISTs stay O(1).
		dup := false
		if set_ptr != nil {
			dup = attr.name in set_ptr^
		} else if has_span {
			count := 0
			for cur := span[0]; cur >= 0; cur = p.schema.all_attrs[cur].next {
				count += 1
				if p.schema.all_attrs[cur].name == attr.name { dup = true; break }
			}
			if !dup && count >= 8 {
				s := make(map[string]struct{}, 16, p.a)
				for cur := span[0]; cur >= 0; cur = p.schema.all_attrs[cur].next {
					if _, merr := map_insert(&s, p.schema.all_attrs[cur].name, struct{}{}); merr != nil { p.oom = true; return }
				}
				if p.big_attr_sets == nil { p.big_attr_sets = make(map[string]map[string]struct{}, 4, p.a) }
				if _, merr := map_insert(&p.big_attr_sets, elem_name, s); merr != nil { p.oom = true; return }
				set_ptr = &p.big_attr_sets[elem_name]
			}
		}
		if !dup {
			if set_ptr != nil {
				if _, merr := map_insert(set_ptr, attr.name, struct{}{}); merr != nil { p.oom = true; return }
			}
			new_idx := i32(len(p.schema.all_attrs))
			if _, err := append(&p.schema.all_attrs, attr); err != nil { p.oom = true; return }
			if has_span { p.schema.all_attrs[span[1]].next = new_idx; span[1] = new_idx } else { span, has_span = {new_idx, new_idx}, true }
			span_dirty = true
		}
	}
}

@(private = "file")
dp_parse_entity_decl :: proc(p: ^Dtd_Parser, off: u64) {
	if !dp_req_ws(p, off, "expected whitespace after <!ENTITY") { return }
	is_pe := false
	if ch, has := dp_peek_raw(p); has && ch == '%' {
		_, _ = dp_next_raw(p)
		if !dp_req_ws(p, off, "expected whitespace after '%' in parameter entity declaration") { return }
		is_pe = true
	}
	name, nok := dp_req_name(p, off, "expected entity name in <!ENTITY>")
	if !nok || !dp_req_ws(p, off, "expected whitespace after entity name in <!ENTITY>", name) { return }
	ch, has := dp_peek(p)
	if !has { dp_fail(p, .Syntax, "unterminated <!ENTITY> declaration", off, name); return }
	if ch == '"' || ch == '\'' {
		val, vok := dp_read_quoted(p, .Entity_Value)
		if !vok { return }
		dp_skip_ws(p)
		if !dp_expect_byte(p, '>', "expected '>' to close <!ENTITY>") { return }
		if is_pe {
			if name not_in p.param_entities {
				if _, merr := map_insert(&p.param_entities, name, transmute([]u8)val); merr != nil { p.oom = true }
			}
		} else if name not_in p.general_entities {
			if p.general_entities == nil { p.general_entities = make(map[string]Dtd_Entity, 8, p.a) }
			if _, merr := map_insert(&p.general_entities, name, Dtd_Entity{val = transmute([]u8)val}); merr != nil { p.oom = true }
		}
		return
	}
	if is_pe {
		if kw, ok := dp_read_name(p); ok && (kw == "SYSTEM" || kw == "PUBLIC") {
			dp_fail(p, .Unsupported, "external DTD parameter entity is not supported", off, name)
		} else {
			dp_fail(p, .Syntax, "expected entity value or SYSTEM/PUBLIC in <!ENTITY>", off, name)
		}
		return
	}
	had_ws, ok := dp_parse_external_id(p, off, false, name)
	if !ok { return }
	unparsed := false
	if nc, nhas := dp_peek(p); nhas && nc == 'N' {
		if !had_ws { dp_fail(p, .Syntax, "expected whitespace before NDATA in <!ENTITY>", off, name); return }
		if nkw, nkok := dp_read_name(p); !nkok || nkw != "NDATA" {
			dp_fail(p, .Syntax, "expected NDATA or '>' in external <!ENTITY>", off, name); return
		}
		if !dp_req_ws(p, off, "expected whitespace after NDATA in <!ENTITY>", name) { return }
		nd_name, ndok := dp_req_name(p, off, "expected notation name after NDATA in <!ENTITY>", name)
		if !ndok { return }
		if p.ndata_refs == nil { p.ndata_refs = make([dynamic]Dtd_Ndata_Ref, 0, 4, p.a) }
		if _, aerr := append(&p.ndata_refs, Dtd_Ndata_Ref{notation = nd_name, off = off}); aerr != nil { p.oom = true; return }
		if p.schema.unparsed_entities == nil { p.schema.unparsed_entities = make(map[string]struct{}, 4, p.a) }
		if _, merr := map_insert(&p.schema.unparsed_entities, name, struct{}{}); merr != nil { p.oom = true; return }
		unparsed = true
		dp_skip_ws(p)
	}
	if !dp_expect_byte(p, '>', "expected '>' to close <!ENTITY>") { return }
	if name not_in p.general_entities {
		if p.general_entities == nil { p.general_entities = make(map[string]Dtd_Entity, 8, p.a) }
		if _, merr := map_insert(&p.general_entities, name, Dtd_Entity{external = true, unparsed = unparsed}); merr != nil { p.oom = true }
	}
}

@(private = "file")
dp_parse_notation_decl :: proc(p: ^Dtd_Parser, off: u64) {
	if !dp_req_ws(p, off, "expected whitespace after <!NOTATION") { return }
	name, nok := dp_req_name(p, off, "expected notation name in <!NOTATION>")
	if !nok || !dp_req_ws(p, off, "expected whitespace after notation name in <!NOTATION>", name) { return }
	if _, ok := dp_parse_external_id(p, off, true, name); !ok { return }
	if !dp_expect_byte(p, '>', "expected '>' to close <!NOTATION>") { return }
	if name not_in p.schema.notations {
		if p.schema.notations == nil { p.schema.notations = make(map[string]struct{}, 4, p.a) }
		if _, merr := map_insert(&p.schema.notations, name, struct{}{}); merr != nil { p.oom = true }
	}
}
