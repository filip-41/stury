package xsd

import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
xp_parse_element :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, is_global: bool, depth: int) -> ^Xsd_Element {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return nil }
	defer xp_pop_ns(p, mark)

	el := xp_new(p, Xsd_Element)
	if el == nil { return nil }
	el.node, el.min_occ, el.max_occ = val_node, 1, 1

	min_s, max_s: string
	has_min, has_max: bool
	for f in facts {
		aname, vt, ok_a := xp_attr_kv(p, f)
		if !ok_a { if xp_failed(p) { return nil }; continue }
		switch aname {
		case "name":      el.name = strings.trim_space(xp_token_text(p, vt))
		case "minOccurs": min_s, has_min = xp_token_text(p, vt), true
		case "maxOccurs": max_s, has_max = xp_token_text(p, vt), true
		case "default":   el.default_val, el.has_default = xp_token_text(p, vt), true
		case "fixed":     el.fixed_val, el.has_fixed = xp_token_text(p, vt), true
		case "ref":
			rf := xp_token_text(p, vt)
			if is_global { xp_fail(p, .Syntax, "global xs:element cannot use ref attribute", val_node, rf); return nil }
			el.ref, _ = xp_resolve_qname(p, rf, val_node)
		case "type":     el.type_ref, _ = xp_resolve_qname(p, xp_token_text(p, vt), val_node)
		case "nillable": el.nillable, _ = xp_parse_bool(p, xp_token_text(p, vt), val_node)
		case "abstract": el.is_abstract, _ = xp_parse_bool(p, xp_token_text(p, vt), val_node)
		case "block":
			el.block, _ = xp_parse_deriv_set(p, xp_token_text(p, vt), {.Extension, .Restriction, .Substitution}, val_node)
			el.has_block = true
		case "substitutionGroup":
			xp_fail(p, .Unsupported, "xs:element substitutionGroup is not supported", val_node, xp_token_text(p, vt))
			return nil
		}
		if xp_failed(p) { return nil }
	}
	if el.ref.local == "" && el.name == "" { xp_fail(p, .Syntax, "xs:element must declare name or ref", val_node); return nil }
	if el.ref.local != "" && (el.name != "" || el.type_ref.local != "") {
		xp_fail(p, .Syntax, "xs:element with ref cannot also specify name or type", val_node); return nil
	}
	if !is_global && (has_min || has_max) {
		min_o, max_o, ok := xp_parse_occurs_raw(p, min_s, max_s, has_min, has_max, val_node)
		if !ok { return nil }
		el.min_occ, el.max_occ = min_o, max_o
	}
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation":  if el.doc_text == "" { el.doc_text = xp_read_annotation(p, ch.val) }
		case "complexType", "simpleType":
			if el.ref.local != "" || el.type_ref.local != "" || el.inline_complex != nil || el.inline_simple != nil {
				xp_fail(p, .Syntax, "conflicting or duplicate inline type in xs:element", ch.val, ch.local)
				return nil
			}
			if ch.local == "complexType" { el.inline_complex = xp_parse_complex_type(p, ch.val, false, depth + 1) } else { el.inline_simple = xp_parse_simple_type(p, ch.val, false, depth + 1) }
		case "unique":      xp_fail(p, .Unsupported, "xs:unique identity constraint is not supported", ch.val, ch.local)
		case "key":         xp_fail(p, .Unsupported, "xs:key identity constraint is not supported", ch.val, ch.local)
		case "keyref":      xp_fail(p, .Unsupported, "xs:keyref identity constraint is not supported", ch.val, ch.local)
		case "alternative": xp_fail(p, .Unsupported, "xs:alternative conditional type assignment is not supported", ch.val, ch.local)
		case: xp_fail(p, .Syntax, "unexpected child element inside xs:element", ch.val, ch.local)
		}
		if xp_failed(p) { return nil }
	}
	return el
}

@(private = "file")
xp_apply_wildcard_attr :: proc(p: ^Xsd_Parser, aname: string, vt: tape.Token, val_node: tape.Node_Index, wc: ^rules.Xml_Wildcard) -> bool {
	switch aname {
	case "namespace":
		ns_raw := strings.trim_space(xp_token_text(p, vt))
		if xp_failed(p) { return true }
		if ns_raw == "##any" {
			wc.ns_rule, wc.ns_list = .Any, nil
		} else if ns_raw == "##other" {
			wc.ns_rule, wc.ns_list = .Other, nil
		} else {
			wc.ns_rule = .List
			list := make([dynamic]string, p.a)
			for rest := ns_raw; true; {
				tok, has := xp_next_token(&rest)
				if !has { break }
				resolved := tok
				if tok == "##any" || tok == "##other" {
					xp_fail(p, .Syntax, "invalid wildcard namespace list token", val_node, tok)
					return true
				} else if tok == "##targetNamespace" {
					resolved = p.schema.target_namespace
				} else if tok == "##local" {
					resolved = ""
				}
				dup := false
				for prev in list {
					if prev == resolved { dup = true; break }
				}
				if !dup && !xp_push(p, &list, resolved) { return true }
			}
			wc.ns_list = list[:]
		}
		return true
	case "processContents":
		pc := strings.trim_space(xp_token_text(p, vt))
		if xp_failed(p) { return true }
		switch pc {
		case "strict": wc.process = .Strict
		case "lax":    wc.process = .Lax
		case "skip":   wc.process = .Skip
		case:
			xp_fail(p, .Syntax, "invalid processContents value (expected strict, lax, or skip)", val_node, pc)
		}
		return true
	}
	return false
}

@(private = "file")
xp_parse_wildcard_attrs :: proc(p: ^Xsd_Parser, facts: []tape.Fact, val_node: tape.Node_Index) -> (wc: rules.Xml_Wildcard, ok: bool) {
	wc = {ns_rule = .Any, process = .Strict}
	for f in facts {
		aname, vt, ok_a := xp_attr_kv(p, f)
		if !ok_a { if xp_failed(p) { return {}, false }; continue }
		_ = xp_apply_wildcard_attr(p, aname, vt, val_node, &wc)
		if xp_failed(p) { return {}, false }
	}
	return wc, true
}

@(private = "file")
xp_parse_attr_child :: proc(
	p: ^Xsd_Parser,
	ch: Xsd_Child,
	attrs: ^[dynamic]Xsd_Attr,
	ag_refs: ^[dynamic]Xsd_QName_Ref,
	any_attr: ^bool,
	any_attr_wc: ^rules.Xml_Wildcard,
	depth: int,
) -> bool {
	switch ch.local {
	case "attribute":
		attr := xp_parse_attribute(p, ch.val, false, depth)
		if !xp_failed(p) { _ = xp_push(p, attrs, attr) }
		return true
	case "attributeGroup":
		cf, cmark, ok_e := xp_enter(p, ch.val, depth)
		if !ok_e { return true }
		defer xp_pop_ns(p, cmark)
		if rf, has := xp_attr_in(p, cf, "ref"); has {
			if qn, ok := xp_resolve_qname(p, rf, ch.val); ok { _ = xp_push(p, ag_refs, Xsd_QName_Ref{qn = qn, node = ch.val}) }
		} else {
			xp_fail(p, .Syntax, "xs:attributeGroup requires ref attribute", ch.val)
		}
		return true
	case "anyAttribute":
		af, amark, ok_aa := xp_enter(p, ch.val, depth)
		if !ok_aa { return true }
		defer xp_pop_ns(p, amark)
		wc, w_ok := xp_parse_wildcard_attrs(p, af, ch.val)
		if !w_ok { return true }
		any_attr^ = true
		any_attr_wc^ = wc
		return true
	}
	return false
}

@(private)
xp_parse_complex_type :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, is_global: bool, depth: int) -> ^Xsd_Complex_Type {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return nil }
	defer xp_pop_ns(p, mark)

	ct := xp_new(p, Xsd_Complex_Type)
	if ct == nil { return nil }
	ct.node = val_node
	for f in facts {
		aname, vt, ok_a := xp_attr_kv(p, f)
		if !ok_a { if xp_failed(p) { return nil }; continue }
		switch aname {
		case "name":     ct.name = strings.trim_space(xp_token_text(p, vt))
		case "mixed":    ct.mixed, _ = xp_parse_bool(p, xp_token_text(p, vt), val_node)
		case "abstract": ct.is_abstract, _ = xp_parse_bool(p, xp_token_text(p, vt), val_node)
		case "block":
			ct.block, _ = xp_parse_deriv_set(p, xp_token_text(p, vt), {.Extension, .Restriction}, val_node)
			ct.has_block = true
		case "final":
			ct.final, _ = xp_parse_deriv_set(p, xp_token_text(p, vt), {.Extension, .Restriction}, val_node)
			ct.has_final = true
		}
		if xp_failed(p) { return nil }
	}
	if is_global && ct.name == "" { xp_fail(p, .Syntax, "global xs:complexType must have a name attribute", val_node); return nil }

	attrs, ag_refs := make([dynamic]Xsd_Attr, p.a), make([dynamic]Xsd_QName_Ref, p.a)
	got_content := false
	for ch in xp_children(p, val_node) {
		if xp_parse_attr_child(p, ch, &attrs, &ag_refs, &ct.any_attr, &ct.any_attr_wc, depth + 1) {
			if xp_failed(p) { return nil }
			continue
		}
		switch ch.local {
		case "annotation": if ct.doc_text == "" { ct.doc_text = xp_read_annotation(p, ch.val) }
		case "sequence", "choice", "all", "group":
			if got_content { xp_fail(p, .Syntax, "duplicate content model inside xs:complexType", ch.val, ch.local); return nil }
			got_content = true
			if part, ok_p := xp_parse_particle(p, ch.local, ch.val, depth + 1); ok_p {
				if boxed := xp_new(p, Xsd_Particle); boxed != nil { boxed^ = part; ct.particle = boxed }
			}
		case "complexContent", "simpleContent":
			if got_content { xp_fail(p, .Syntax, "duplicate content model inside xs:complexType", ch.val, ch.local); return nil }
			got_content = true
			xp_parse_derivation(p, ct, ch.val, ch.local == "simpleContent", &attrs, &ag_refs, depth + 1)
		case "openContent": xp_fail(p, .Unsupported, "xs:openContent is not supported", ch.val, ch.local)
		case "assert":      xp_fail(p, .Unsupported, "xs:assert is not supported", ch.val, ch.local)
		case: xp_fail(p, .Syntax, "unexpected child element inside xs:complexType", ch.val, ch.local)
		}
		if xp_failed(p) { return nil }
	}
	ct.attrs, ct.attr_group_refs = attrs[:], ag_refs[:]
	return ct
}

@(private = "file")
xp_parse_derivation :: proc(
	p: ^Xsd_Parser,
	ct: ^Xsd_Complex_Type,
	val_node: tape.Node_Index,
	is_simple: bool,
	attrs: ^[dynamic]Xsd_Attr,
	ag_refs: ^[dynamic]Xsd_QName_Ref,
	depth: int,
) {
	cf, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return }
	defer xp_pop_ns(p, mark)

	if !is_simple {
		if mix_s, has_mix := xp_attr_in(p, cf, "mixed"); has_mix {
			ct.mixed, _ = xp_parse_bool(p, mix_s, val_node)
			if xp_failed(p) { return }
		}
	}
	facets := make([dynamic]Xsd_Facet, p.a) if is_simple else nil
	got_deriv := false
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation":
		case "extension", "restriction":
			if got_deriv { xp_fail(p, .Syntax, "duplicate derivation inside XSD content", ch.val, ch.local); return }
			got_deriv = true
			df, cmark, ok_d := xp_enter(p, ch.val, depth + 1)
			if !ok_d { return }
			defer xp_pop_ns(p, cmark)
			is_ext := ch.local == "extension"
			ct.derivation = (.Simple_Extension if is_ext else .Simple_Restriction) if is_simple else (.Complex_Extension if is_ext else .Complex_Restriction)
			base_s, has_b := xp_attr_in(p, df, "base")
			if !has_b { xp_fail(p, .Syntax, "XSD derivation requires base attribute", ch.val); return }
			ct.base, _ = xp_resolve_qname(p, base_s, ch.val)
			if xp_failed(p) { return }
			for dch in xp_children(p, ch.val) {
				if xp_parse_attr_child(p, dch, attrs, ag_refs, &ct.any_attr, &ct.any_attr_wc, depth + 2) {
					if xp_failed(p) { return }
					continue
				}
				switch dch.local {
				case "annotation":
				case "assert":           xp_fail(p, .Unsupported, "xs:assert is not supported", dch.val, dch.local)
				case "assertion":        xp_fail(p, .Unsupported, "xs:assertion is not supported", dch.val, dch.local)
				case "explicitTimezone": xp_fail(p, .Unsupported, "xs:explicitTimezone is not supported", dch.val, dch.local)
				case "sequence", "choice", "all", "group":
					if is_simple {
						xp_fail(p, .Syntax, "unexpected model group inside xs:simpleContent", dch.val, dch.local)
					} else if ct.particle != nil {
						xp_fail(p, .Syntax, "duplicate model group inside XSD derivation", dch.val, dch.local)
					} else if part, ok_p := xp_parse_particle(p, dch.local, dch.val, depth + 2); ok_p {
						if boxed := xp_new(p, Xsd_Particle); boxed != nil { boxed^ = part; ct.particle = boxed }
					}
				case "openContent":
					if is_simple { xp_fail(p, .Syntax, "unexpected openContent inside xs:simpleContent", dch.val, dch.local) } else { xp_fail(p, .Unsupported, "xs:openContent is not supported", dch.val, dch.local) }
				case "simpleType":
					if is_simple && !is_ext {
						if ct.inline_simple_base != nil { xp_fail(p, .Syntax, "duplicate simpleType inside xs:simpleContent restriction", dch.val, dch.local); return }
						ct.inline_simple_base = xp_parse_simple_type(p, dch.val, false, depth + 2)
					} else { xp_fail(p, .Syntax, "unexpected simpleType inside XSD derivation", dch.val, dch.local) }
				case:
					if !(is_simple && !is_ext && xp_parse_facet_child(p, dch, &facets)) {
						xp_fail(p, .Syntax, "unexpected child inside XSD derivation", dch.val, dch.local)
					}
				}
				if xp_failed(p) { return }
			}
		case: xp_fail(p, .Syntax, "XSD content expects xs:extension or xs:restriction", ch.val, ch.local)
		}
		if xp_failed(p) { return }
	}
	if is_simple { ct.facets = facets[:] }
}

@(private)
xp_parse_simple_type :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, is_global: bool, depth: int) -> ^Xsd_Simple_Type {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return nil }
	defer xp_pop_ns(p, mark)

	st := xp_new(p, Xsd_Simple_Type)
	if st == nil { return nil }
	st.node = val_node
	if nm, has_nm := xp_attr_in(p, facts, "name"); has_nm { st.name = strings.trim_space(nm) }
	if fin, has_fin := xp_attr_in(p, facts, "final"); has_fin {
		st.final, _ = xp_parse_deriv_set(p, fin, {.Restriction, .List, .Union}, val_node)
		st.has_final = true
		if xp_failed(p) { return nil }
	}
	if is_global && st.name == "" { xp_fail(p, .Syntax, "global xs:simpleType must have a name attribute", val_node); return nil }

	got_body := false
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation":
			if st.doc_text == "" { st.doc_text = xp_read_annotation(p, ch.val) }
		case "restriction", "list":
			if got_body { xp_fail(p, .Syntax, "duplicate derivation inside xs:simpleType", ch.val, ch.local); return nil }
			got_body = true
			is_list := ch.local == "list"
			st.kind = .List if is_list else .Restriction
			bf, bmark, ok_b := xp_enter(p, ch.val, depth + 1)
			if !ok_b { return nil }
			defer xp_pop_ns(p, bmark)
			if bs, has_b := xp_attr_in(p, bf, "itemType" if is_list else "base"); has_b {
				st.base, _ = xp_resolve_qname(p, bs, ch.val)
				if xp_failed(p) { return nil }
			}
			facets := make([dynamic]Xsd_Facet, p.a) if !is_list else nil
			for bch in xp_children(p, ch.val) {
				switch bch.local {
				case "annotation":
				case "assertion":
					if is_list { xp_fail(p, .Syntax, "unexpected child inside xs:list", bch.val, bch.local) } else { xp_fail(p, .Unsupported, "xs:assertion is not supported", bch.val, bch.local) }
				case "explicitTimezone":
					if is_list { xp_fail(p, .Syntax, "unexpected child inside xs:list", bch.val, bch.local) } else { xp_fail(p, .Unsupported, "xs:explicitTimezone is not supported", bch.val, bch.local) }
				case "simpleType":
					if st.inline_base != nil { xp_fail(p, .Syntax, "duplicate inline simpleType inside xs:simpleType", bch.val, bch.local); return nil }
					st.inline_base = xp_parse_simple_type(p, bch.val, false, depth + 2)
				case:
					if !(!is_list && xp_parse_facet_child(p, bch, &facets)) {
						xp_fail(p, .Syntax, "unexpected child inside xs:list" if is_list else "unexpected child inside xs:restriction", bch.val, bch.local)
					}
				}
				if xp_failed(p) { return nil }
			}
			if !is_list { st.facets = facets[:] }
			if st.base.local == "" && st.inline_base == nil {
				xp_fail(p, .Syntax, "xs:list requires itemType attribute or inline xs:simpleType" if is_list else "xs:restriction requires base attribute or inline xs:simpleType", ch.val)
				return nil
			}
		case "union":
			if got_body { xp_fail(p, .Syntax, "duplicate derivation inside xs:simpleType", ch.val, ch.local); return nil }
			got_body = true
			st.kind = .Union
			uf, umark, ok_u := xp_enter(p, ch.val, depth + 1)
			if !ok_u { return nil }
			defer xp_pop_ns(p, umark)
			mtypes := make([dynamic]Xsd_QName, p.a)
			if mt_s, has_mt := xp_attr_in(p, uf, "memberTypes"); has_mt {
				for rest := mt_s; true; {
					tok, has := xp_next_token(&rest)
					if !has { break }
					qn, ok := xp_resolve_qname(p, tok, ch.val)
					if !ok { return nil }
					_ = xp_push(p, &mtypes, qn)
				}
			}
			inlines := make([dynamic]^Xsd_Simple_Type, p.a)
			for uch in xp_children(p, ch.val) {
				switch uch.local {
				case "annotation":
				case "simpleType":
					if sub := xp_parse_simple_type(p, uch.val, false, depth + 2); sub != nil { _ = xp_push(p, &inlines, sub) }
				case: xp_fail(p, .Syntax, "unexpected child inside xs:union", uch.val, uch.local)
				}
				if xp_failed(p) { return nil }
			}
			st.member_types, st.inline_union = mtypes[:], inlines[:]
			if len(st.member_types) == 0 && len(st.inline_union) == 0 {
				xp_fail(p, .Syntax, "xs:union requires memberTypes or inline xs:simpleType children", ch.val)
				return nil
			}
		case: xp_fail(p, .Syntax, "xs:simpleType expects xs:restriction, xs:list, or xs:union", ch.val, ch.local)
		}
		if xp_failed(p) { return nil }
	}
	if !got_body { xp_fail(p, .Syntax, "xs:simpleType missing restriction, list, or union", val_node, st.name); return nil }
	return st
}

@(private = "file")
xp_parse_particle :: proc(p: ^Xsd_Parser, local: string, val_node: tape.Node_Index, depth: int) -> (part: Xsd_Particle, ok: bool) {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return {}, false }
	defer xp_pop_ns(p, mark)

	part.node = val_node
	is_any := local == "any"
	wc := rules.Xml_Wildcard{ns_rule = .Any, process = .Strict}

	min_s, max_s, ref_s: string
	has_min, has_max, has_ref: bool
	for f in facts {
		aname, vt, ok_a := xp_attr_kv(p, f)
		if !ok_a { if xp_failed(p) { return {}, false }; continue }
		switch aname {
		case "minOccurs": min_s, has_min = xp_token_text(p, vt), true
		case "maxOccurs": max_s, has_max = xp_token_text(p, vt), true
		case "ref":       ref_s, has_ref = xp_token_text(p, vt), true
		case "namespace", "processContents":
			if is_any { _ = xp_apply_wildcard_attr(p, aname, vt, val_node, &wc) }
		}
		if xp_failed(p) { return {}, false }
	}
	min_o, max_o, ok_occ := xp_parse_occurs_raw(p, min_s, max_s, has_min, has_max, val_node)
	if !ok_occ { return {}, false }
	part.min_occ, part.max_occ = min_o, max_o

	switch local {
	case "sequence": part.kind = .Sequence
	case "choice":   part.kind = .Choice
	case "all":      part.kind = .All
	case "any":
		part.kind, part.wildcard = .Any, wc
		return part, true
	case "group":
		part.kind = .Group_Ref
		if !has_ref { xp_fail(p, .Syntax, "local xs:group requires ref attribute", val_node); return {}, false }
		part.group_ref, _ = xp_resolve_qname(p, ref_s, val_node)
		return part, !xp_failed(p)
	case: xp_fail(p, .Syntax, "unexpected model group particle", val_node, local); return {}, false
	}

	children := xp_children(p, val_node)
	kids := make([dynamic]Xsd_Particle, 0, len(children), p.a)
	for ch in children {
		switch ch.local {
		case "annotation":
		case "element":
			if el := xp_parse_element(p, ch.val, false, depth + 1); el != nil {
				_ = xp_push(p, &kids, Xsd_Particle{kind = .Element, min_occ = el.min_occ, max_occ = el.max_occ, elem = el, node = ch.val})
			}
		case "sequence", "choice", "all", "group", "any":
			if sub, ok_s := xp_parse_particle(p, ch.local, ch.val, depth + 1); ok_s { _ = xp_push(p, &kids, sub) }
		case: xp_fail(p, .Syntax, "unexpected child inside XSD model group", ch.val, ch.local)
		}
		if xp_failed(p) { return {}, false }
	}
	part.children = kids[:]
	return part, true
}

@(private)
xp_parse_group_def :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, depth: int) -> ^Xsd_Group {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return nil }
	defer xp_pop_ns(p, mark)
	nm, has_nm := xp_attr_in(p, facts, "name")
	if !has_nm || strings.trim_space(nm) == "" { xp_fail(p, .Syntax, "global xs:group must have a name attribute", val_node); return nil }
	g := xp_new(p, Xsd_Group)
	if g == nil { return nil }
	g.name = strings.trim_space(nm)
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation":
		case "sequence", "choice", "all":
			if g.particle != nil { xp_fail(p, .Syntax, "duplicate model group inside xs:group definition", ch.val, ch.local); return nil }
			if part, ok_p := xp_parse_particle(p, ch.local, ch.val, depth + 1); ok_p {
				if boxed := xp_new(p, Xsd_Particle); boxed != nil { boxed^ = part; g.particle = boxed }
			}
		case: xp_fail(p, .Syntax, "unexpected child inside xs:group definition", ch.val, ch.local)
		}
		if xp_failed(p) { return nil }
	}
	return g
}

@(private)
xp_parse_attr_group_def :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, depth: int) -> ^Xsd_Attr_Group {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return nil }
	defer xp_pop_ns(p, mark)
	nm, has_nm := xp_attr_in(p, facts, "name")
	if !has_nm || strings.trim_space(nm) == "" { xp_fail(p, .Syntax, "global xs:attributeGroup must have a name attribute", val_node); return nil }
	ag := xp_new(p, Xsd_Attr_Group)
	if ag == nil { return nil }
	ag.name, ag.node = strings.trim_space(nm), val_node
	attrs, refs := make([dynamic]Xsd_Attr, p.a), make([dynamic]Xsd_QName_Ref, p.a)
	for ch in xp_children(p, val_node) {
		if xp_parse_attr_child(p, ch, &attrs, &refs, &ag.any_attr, &ag.any_attr_wc, depth + 1) {
			if xp_failed(p) { return nil }
			continue
		}
		if ch.local != "annotation" { xp_fail(p, .Syntax, "unexpected child inside xs:attributeGroup", ch.val, ch.local); return nil }
	}
	ag.attrs, ag.attr_group_refs = attrs[:], refs[:]
	return ag
}

@(private)
xp_parse_attribute :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, is_global: bool, depth: int) -> Xsd_Attr {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return {} }
	defer xp_pop_ns(p, mark)

	attr := Xsd_Attr{node = val_node, use = .Optional, from_global = is_global}
	for f in facts {
		aname, vt, ok_a := xp_attr_kv(p, f)
		if !ok_a { if xp_failed(p) { return {} }; continue }
		switch aname {
		case "name":    attr.name = strings.trim_space(xp_token_text(p, vt))
		case "default": attr.default_val, attr.has_default = xp_token_text(p, vt), true
		case "fixed":   attr.fixed_val, attr.has_fixed = xp_token_text(p, vt), true
		case "form":
			fs := strings.trim_space(xp_token_text(p, vt))
			switch fs {
			case "qualified":   attr.has_form, attr.form_qualified = true, true
			case "unqualified": attr.has_form, attr.form_qualified = true, false
			case: xp_fail(p, .Syntax, "invalid xs:attribute form value (expected qualified or unqualified)", val_node, fs); return {}
			}
		case "ref":
			rf := xp_token_text(p, vt)
			if is_global { xp_fail(p, .Syntax, "global xs:attribute cannot use ref attribute", val_node, rf); return {} }
			attr.ref, _ = xp_resolve_qname(p, rf, val_node)
		case "type":    attr.type_ref, _ = xp_resolve_qname(p, xp_token_text(p, vt), val_node)
		case "use":
			use_s := strings.trim_space(xp_token_text(p, vt))
			switch use_s {
			case "optional":   attr.use = .Optional
			case "required":   attr.use = .Required
			case "prohibited": attr.use = .Prohibited
			case: xp_fail(p, .Syntax, "invalid xs:attribute use value (expected optional, required, or prohibited)", val_node, use_s); return {}
			}
		}
		if xp_failed(p) { return {} }
	}
	if attr.ref.local == "" && attr.name == "" { xp_fail(p, .Syntax, "xs:attribute must declare name or ref", val_node); return {} }
	if attr.ref.local != "" && (attr.name != "" || attr.type_ref.local != "") {
		xp_fail(p, .Syntax, "xs:attribute with ref cannot also specify name or type", val_node); return {}
	}
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation": if attr.doc_text == "" { attr.doc_text = xp_read_annotation(p, ch.val) }
		case "simpleType":
			if attr.ref.local != "" || attr.inline_type != nil {
				xp_fail(p, .Syntax, "conflicting or duplicate inline simpleType in xs:attribute", ch.val, ch.local)
				return {}
			}
			attr.inline_type = xp_parse_simple_type(p, ch.val, false, depth + 1)
		case: xp_fail(p, .Syntax, "unexpected child inside xs:attribute", ch.val, ch.local)
		}
		if xp_failed(p) { return {} }
	}
	return attr
}
