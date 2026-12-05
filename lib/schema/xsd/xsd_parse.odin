package xsd

import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"

@(private = "file")
Ns_Binding :: struct {
	prefix: string,
	uri:    string,
}

@(private = "file")
Xsd_Child :: struct {
	local: string,
	val:   tape.Node_Index,
}

@(private = "file")
Xsd_Parser :: struct {
	doc:        ^tape.Document,
	a:          runtime.Allocator,
	err_alloc:  runtime.Allocator,
	budget:     tape.Budget,
	ns_stack:   [dynamic]Ns_Binding,
	schema:     Xsd_Schema,
	err:        Error,
	steps:      u64,
	max_depth:  int,
	relaxed_ns: bool,
	oom:        bool,
}

@(private = "file")
xp_failed :: proc "contextless" (p: ^Xsd_Parser) -> bool { return p.oom || p.err.kind != .None }

@(private = "file")
xp_fail :: proc(p: ^Xsd_Parser, kind: Error_Kind, msg: string, node: tape.Node_Index, name := "") {
	if p.err.kind == .None { p.err = make_error_node(kind, msg, p.err_alloc, p.doc, node, name) }
}

@(private = "file")
xp_final_error :: proc(p: ^Xsd_Parser) -> Error {
	if p.err.kind != .None { return p.err }
	return make_error(.No_Memory, "out of memory", p.err_alloc)
}

@(private = "file")
xp_step :: proc(p: ^Xsd_Parser, depth: int, node: tape.Node_Index) -> bool {
	if xp_failed(p) { return false }
	if depth > p.max_depth { xp_fail(p, .Budget_Exceeded, "XSD nesting depth limit exceeded", node); return false }
	p.steps += 1
	if p.budget.steps > 0 && p.steps > p.budget.steps { xp_fail(p, .Budget_Exceeded, "XSD step budget exceeded", node); return false }
	return true
}

@(private = "file")
xp_new :: proc(p: ^Xsd_Parser, $T: typeid) -> ^T {
	if xp_failed(p) { return nil }
	ptr, err := new(T, p.a)
	if err != nil { p.oom = true; return nil }
	return ptr
}

@(private = "file")
xp_push :: proc(p: ^Xsd_Parser, arr: ^[dynamic]$T, v: T) -> bool {
	if xp_failed(p) { return false }
	if _, err := append(arr, v); err != nil { p.oom = true; return false }
	return true
}

// Non-generic duplicate check + index insert (avoids 6x polymorphic `xp_register` codegen).
@(private = "file")
xp_check_dup :: proc(
	p: ^Xsd_Parser,
	tbl: ^map[string]int,
	name: string,
	idx: int,
	node: tape.Node_Index,
	dup_msg: string,
	other_tbl: ^map[string]int = nil,
) -> bool {
	if xp_failed(p) { return false }
	if name in tbl^ || (other_tbl != nil && name in other_tbl^) {
		xp_fail(p, .Duplicate_Name, dup_msg, node, name)
		return false
	}
	if _, merr := map_insert(tbl, name, idx); merr != nil { p.oom = true; return false }
	return true
}

@(private = "file")
xp_token_text :: proc(p: ^Xsd_Parser, tok: tape.Token) -> string {
	if xp_failed(p) { return "" }
	room := tape.text_room(p.doc, tok)
	if room == 0 {
		if s, ok := tape.node_text(p.doc, tok, nil); ok { return s }
		return string(tape.span_bytes(p.doc, tok.lo, tok.n))
	}
	buf, err := make([]u8, room, p.a)
	if err != nil { p.oom = true; return "" }
	if s, ok := tape.node_text(p.doc, tok, buf); ok { return s }
	return ""
}

@(private = "file")
xp_attr_kv :: proc(p: ^Xsd_Parser, f: tape.Fact) -> (name: string, vt: tape.Token, ok: bool) {
	if f.kind != .Attribute { return "", {}, false }
	kt: tape.Token
	kt, vt = tape.attribute(p.doc, f)
	name = xp_token_text(p, kt)
	return name, vt, !xp_failed(p)
}

@(private = "file")
split_qname :: proc "contextless" (s: string) -> (prefix, local: string) {
	if colon := strings.index_byte(s, ':'); colon >= 0 { return s[:colon], s[colon + 1:] }
	return "", s
}

@(private = "file")
xp_push_ns_facts :: proc(p: ^Xsd_Parser, facts: []tape.Fact) -> int {
	mark := len(p.ns_stack)
	for f in facts {
		if f.kind != .Attribute || f.spelling < 5 { continue }
		name, vt, ok := xp_attr_kv(p, f)
		if !ok { return mark }
		if name == "xmlns" {
			_ = xp_push(p, &p.ns_stack, Ns_Binding{prefix = "", uri = xp_token_text(p, vt)})
		} else if strings.has_prefix(name, "xmlns:") {
			_ = xp_push(p, &p.ns_stack, Ns_Binding{prefix = name[6:], uri = xp_token_text(p, vt)})
		}
	}
	return mark
}

@(private = "file")
xp_pop_ns :: proc(p: ^Xsd_Parser, mark: int) {
	if mark <= len(p.ns_stack) { resize(&p.ns_stack, mark) }
}

@(private = "file")
xp_enter :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, depth: int) -> (facts: []tape.Fact, mark: int, ok: bool) {
	if !xp_step(p, depth, val_node) { return nil, 0, false }
	facts = tape.facts_of(p.doc, val_node)
	mark = xp_push_ns_facts(p, facts)
	return facts, mark, !xp_failed(p)
}

@(private = "file")
xp_lookup_prefix :: proc(p: ^Xsd_Parser, prefix: string) -> (uri: string, found: bool) {
	for i := len(p.ns_stack) - 1; i >= 0; i -= 1 {
		if p.ns_stack[i].prefix == prefix { return p.ns_stack[i].uri, true }
	}
	return "", false
}

@(private = "file")
xp_resolve_qname :: proc(p: ^Xsd_Parser, raw: string, node: tape.Node_Index) -> (qn: Xsd_QName, ok: bool) {
	trimmed := strings.trim_space(raw)
	if trimmed == "" { xp_fail(p, .Syntax, "empty QName attribute value", node); return {}, false }
	prefix, local := split_qname(trimmed)
	if local == "" { xp_fail(p, .Syntax, "malformed QName attribute value", node, trimmed); return {}, false }
	if uri, found := xp_lookup_prefix(p, prefix); found { return {ns = uri, local = local}, true }
	if prefix == "" {
		if p.relaxed_ns && lookup_builtin_type(local) != .None { return {ns = XSD_NAMESPACE, local = local}, true }
		return {ns = "", local = local}, true
	}
	if p.relaxed_ns && (prefix == "xs" || prefix == "xsd") { return {ns = XSD_NAMESPACE, local = local}, true }
	xp_fail(p, .Syntax, "unbound namespace prefix in QName", node, trimmed)
	return {}, false
}

@(private = "file")
xp_xsd_local :: proc(p: ^Xsd_Parser, key_node, val_node: tape.Node_Index) -> (local: string, is_xsd: bool) {
	kt := p.doc.nodes[key_node]
	if tape.is_text_key(kt) { return "", false }
	raw := xp_token_text(p, kt)
	if xp_failed(p) { return "", false }
	prefix, loc := split_qname(raw)
	if uri, pres := tape.namespace(p.doc, val_node); pres == .Found { return loc, uri == XSD_NAMESPACE }
	if ns_uri, found := xp_lookup_prefix(p, prefix); found { return loc, ns_uri == XSD_NAMESPACE }
	if p.relaxed_ns && (prefix == "" || prefix == "xs" || prefix == "xsd") { return loc, true }
	return loc, false
}

@(private = "file")
xp_attr_in :: proc(p: ^Xsd_Parser, facts: []tape.Fact, want: string) -> (val: string, found: bool) {
	for f in facts {
		name, vt, ok := xp_attr_kv(p, f)
		if !ok { if xp_failed(p) { return "", false }; continue }
		if name == want { return xp_token_text(p, vt), true }
	}
	return "", false
}

@(private = "file")
xp_parse_bool :: proc(p: ^Xsd_Parser, s: string, node: tape.Node_Index) -> (bool, bool) {
	switch strings.trim_space(s) {
	case "true", "1":  return true, true
	case "false", "0": return false, true
	}
	xp_fail(p, .Syntax, "invalid boolean attribute value in XSD", node, strings.trim_space(s))
	return false, false
}

@(private = "file")
xp_parse_occurs_raw :: proc(p: ^Xsd_Parser, min_s, max_s: string, has_min, has_max: bool, node: tape.Node_Index) -> (min_o, max_o: u64, ok: bool) {
	min_o, max_o = 1, 1
	if has_min {
		v, vok := strconv.parse_u64_of_base(strings.trim_space(min_s), 10)
		if !vok { xp_fail(p, .Syntax, "invalid minOccurs value", node, min_s); return 0, 0, false }
		min_o = v
	}
	if has_max {
		t := strings.trim_space(max_s)
		if t == "unbounded" {
			max_o = UNBOUNDED
		} else {
			v, vok := strconv.parse_u64_of_base(t, 10)
			if !vok { xp_fail(p, .Syntax, "invalid maxOccurs value", node, max_s); return 0, 0, false }
			max_o = v
		}
	}
	if max_o < min_o { xp_fail(p, .Syntax, "maxOccurs cannot be less than minOccurs", node); return 0, 0, false }
	return min_o, max_o, true
}

// Walks direct tape spans sequentially (avoiding `tape.children(..., .Group)` & `wide_members` sort).
@(private = "file")
xp_children :: proc(p: ^Xsd_Parser, parent_val: tape.Node_Index) -> []Xsd_Child {
	nodes := p.doc.nodes
	if xp_failed(p) || parent_val == tape.NO_NODE || int(parent_val) >= len(nodes) || nodes[parent_val].kind != .Object {
		return nil
	}
	end := min(parent_val + tape.Node_Index(nodes[parent_val].n), tape.Node_Index(len(nodes)))
	out := make([dynamic]Xsd_Child, p.a)
	for k := parent_val + 1; k + 1 < end; {
		v := k + 1
		next_k := tape.node_after(p.doc, v)
		if tape.is_text_key(nodes[k]) { k = next_k; continue }
		if nodes[v].kind == .Array {
			aend := min(next_k, end)
			for av := v + 1; av < aend; av = tape.node_after(p.doc, av) {
				loc, is_x := xp_xsd_local(p, k, av)
				if xp_failed(p) { return nil }
				if is_x { _ = xp_push(p, &out, Xsd_Child{local = loc, val = av}) }
			}
		} else {
			loc, is_x := xp_xsd_local(p, k, v)
			if xp_failed(p) { return nil }
			if is_x { _ = xp_push(p, &out, Xsd_Child{local = loc, val = v}) }
		}
		k = next_k
	}
	return out[:]
}

@(private = "file")
xp_read_annotation :: proc(p: ^Xsd_Parser, ann_val: tape.Node_Index) -> string {
	mark := xp_push_ns_facts(p, tape.facts_of(p.doc, ann_val))
	defer xp_pop_ns(p, mark)
	for ch in xp_children(p, ann_val) {
		if ch.local != "documentation" { continue }
		cn := p.doc.nodes[ch.val]
		if cn.kind == .String || cn.kind == .Plain { return strings.trim_space(xp_token_text(p, cn)) }
	}
	return ""
}

@(private = "file")
facet_kind_of :: proc "contextless" (local: string) -> (Xsd_Facet_Kind, bool) {
	switch local {
	case "minInclusive":   return .Min_Inclusive, true
	case "maxInclusive":   return .Max_Inclusive, true
	case "minExclusive":   return .Min_Exclusive, true
	case "maxExclusive":   return .Max_Exclusive, true
	case "minLength":      return .Min_Length, true
	case "maxLength":      return .Max_Length, true
	case "length":         return .Length, true
	case "pattern":        return .Pattern, true
	case "enumeration":    return .Enumeration, true
	case "totalDigits":    return .Total_Digits, true
	case "fractionDigits": return .Fraction_Digits, true
	case "whiteSpace":     return .White_Space, true
	}
	return .Min_Inclusive, false
}

@(private = "file")
xp_parse_facet_child :: proc(p: ^Xsd_Parser, ch: Xsd_Child, facets: ^[dynamic]Xsd_Facet) -> bool {
	fk, is_f := facet_kind_of(ch.local)
	if !is_f { return false }
	fv, has_v := xp_attr_in(p, tape.facts_of(p.doc, ch.val), "value")
	if !has_v { xp_fail(p, .Bad_Facet, "XSD facet requires value attribute", ch.val, ch.local); return true }
	_ = xp_push(p, facets, Xsd_Facet{value = fv, node = ch.val, kind = fk})
	return true
}

@(private)
parse_xsd_document :: proc(
	doc: ^tape.Document,
	budget: tape.Budget,
	scratch, err_alloc: runtime.Allocator,
) -> (
	schema: Xsd_Schema,
	err: Error,
) {
	if doc == nil || len(doc.nodes) == 0 { return {}, make_error(.No_Schema, "empty XSD document", err_alloc) }
	if doc.partial != nil { return {}, make_error(.Unsupported, "partial tape document is not supported for XSD compilation", err_alloc) }
	if doc.nodes[tape.ROOT].kind != .Object {
		return {}, make_error_node(.No_Schema, "XSD document root must be an XML element", err_alloc, doc, tape.ROOT)
	}

	p := Xsd_Parser{
		doc = doc, a = scratch, err_alloc = err_alloc, budget = budget,
		max_depth = int(budget.depth) if budget.depth > 0 else DEFAULT_MAX_DEPTH,
		ns_stack  = make([dynamic]Ns_Binding, scratch),
		schema    = {
			elements = make([dynamic]^Xsd_Element, scratch), complex_types = make([dynamic]^Xsd_Complex_Type, scratch),
			simple_types = make([dynamic]^Xsd_Simple_Type, scratch), groups = make([dynamic]^Xsd_Group, scratch),
			attr_groups = make([dynamic]^Xsd_Attr_Group, scratch), global_attrs = make([dynamic]Xsd_Attr, scratch),
			elem_map = make(map[string]int, 8, scratch), complex_map = make(map[string]int, 8, scratch),
			simple_map = make(map[string]int, 8, scratch), group_map = make(map[string]int, 4, scratch),
			attr_group_map = make(map[string]int, 4, scratch), global_attr_map = make(map[string]int, 4, scratch),
		},
	}

	root_end := min(tape.Node_Index(doc.nodes[tape.ROOT].n), tape.Node_Index(len(doc.nodes)))
	root_key, root_val := tape.NO_NODE, tape.NO_NODE
	for k := tape.Node_Index(1); k + 1 < root_end; {
		v := k + 1
		if !tape.is_text_key(doc.nodes[k]) { root_key, root_val = k, v; break }
		k = tape.node_after(doc, v)
	}
	if root_key == tape.NO_NODE {
		return {}, make_error_node(.No_Schema, "no root element in XSD document", err_alloc, doc, tape.ROOT)
	}

	root_facts := tape.facts_of(doc, root_val)
	root_mark := xp_push_ns_facts(&p, root_facts)
	defer xp_pop_ns(&p, root_mark)

	root_uri, root_ns_p := tape.namespace(doc, root_val)
	root_raw := xp_token_text(&p, doc.nodes[root_key])
	if xp_failed(&p) { return {}, xp_final_error(&p) }
	root_prefix, root_local := split_qname(root_raw)
	if root_local != "schema" {
		return {}, make_error_node(.No_Schema, "root element must be xs:schema", err_alloc, doc, root_val, root_raw)
	}
	if root_ns_p == .Found {
		if root_uri != XSD_NAMESPACE { return {}, make_error_node(.No_Schema, "root schema element is not in the XML Schema namespace", err_alloc, doc, root_val, root_uri) }
	} else if ns_u, has_u := xp_lookup_prefix(&p, root_prefix); has_u {
		if ns_u != XSD_NAMESPACE { return {}, make_error_node(.No_Schema, "root schema element is not in the XML Schema namespace", err_alloc, doc, root_val, ns_u) }
	} else if root_prefix == "" || root_prefix == "xs" || root_prefix == "xsd" {
		p.relaxed_ns = true
	} else {
		return {}, make_error_node(.No_Schema, "root schema element has unknown namespace prefix", err_alloc, doc, root_val, root_raw)
	}

	if tns, has_tns := xp_attr_in(&p, root_facts, "targetNamespace"); has_tns { p.schema.target_namespace = tns }
	if xp_failed(&p) { return {}, xp_final_error(&p) }

	for ch in xp_children(&p, root_val) {
		if !xp_step(&p, 1, ch.val) { break }
		switch ch.local {
		case "import", "include", "redefine", "override":
			cf := tape.facts_of(doc, ch.val)
			loc, _ := xp_attr_in(&p, cf, "schemaLocation")
			if loc == "" && ch.local == "import" { loc, _ = xp_attr_in(&p, cf, "namespace") }
			msg := "external xs:import is not supported"
			switch ch.local {
			case "include":  msg = "external xs:include is not supported"
			case "redefine": msg = "external xs:redefine is not supported"
			case "override": msg = "external xs:override is not supported"
			}
			xp_fail(&p, .Unsupported, msg, ch.val, loc)
		case "annotation", "notation":
		case "defaultOpenContent":
			xp_fail(&p, .Unsupported, "xs:defaultOpenContent is not supported", ch.val, ch.local)
		case "element":
			if el := xp_parse_element(&p, ch.val, true, 2); el != nil && xp_check_dup(&p, &p.schema.elem_map, el.name, len(p.schema.elements), ch.val, "duplicate global xs:element name") {
				_ = xp_push(&p, &p.schema.elements, el)
			}
		case "complexType":
			if ct := xp_parse_complex_type(&p, ch.val, true, 2); ct != nil && xp_check_dup(&p, &p.schema.complex_map, ct.name, len(p.schema.complex_types), ch.val, "duplicate global type name", &p.schema.simple_map) {
				_ = xp_push(&p, &p.schema.complex_types, ct)
			}
		case "simpleType":
			if st := xp_parse_simple_type(&p, ch.val, true, 2); st != nil && xp_check_dup(&p, &p.schema.simple_map, st.name, len(p.schema.simple_types), ch.val, "duplicate global type name", &p.schema.complex_map) {
				_ = xp_push(&p, &p.schema.simple_types, st)
			}
		case "group":
			if g := xp_parse_group_def(&p, ch.val, 2); g != nil && xp_check_dup(&p, &p.schema.group_map, g.name, len(p.schema.groups), ch.val, "duplicate global xs:group name") {
				_ = xp_push(&p, &p.schema.groups, g)
			}
		case "attributeGroup":
			if ag := xp_parse_attr_group_def(&p, ch.val, 2); ag != nil && xp_check_dup(&p, &p.schema.attr_group_map, ag.name, len(p.schema.attr_groups), ch.val, "duplicate global xs:attributeGroup name") {
				_ = xp_push(&p, &p.schema.attr_groups, ag)
			}
		case "attribute":
			attr := xp_parse_attribute(&p, ch.val, true, 2)
			if !xp_failed(&p) && attr.name != "" && xp_check_dup(&p, &p.schema.global_attr_map, attr.name, len(p.schema.global_attrs), ch.val, "duplicate global xs:attribute name") {
				_ = xp_push(&p, &p.schema.global_attrs, attr)
			}
		case:
			xp_fail(&p, .Syntax, "unexpected top-level XSD element", ch.val, ch.local)
		}
		if xp_failed(&p) { break }
	}
	if xp_failed(&p) { return {}, xp_final_error(&p) }
	return p.schema, {}
}

@(private = "file")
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
		case "substitutionGroup":
			xp_fail(p, .Unsupported, "xs:element substitutionGroup is not supported", val_node, xp_token_text(p, vt))
			return nil
		}
		if xp_failed(p) { return nil }
	}
	if el.ref.local == "" && el.name == "" { xp_fail(p, .Syntax, "xs:element must declare name or ref", val_node); return nil }
	if !is_global && (has_min || has_max) {
		min_o, max_o, ok := xp_parse_occurs_raw(p, min_s, max_s, has_min, has_max, val_node)
		if !ok { return nil }
		el.min_occ, el.max_occ = min_o, max_o
	}
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation":  if el.doc_text == "" { el.doc_text = xp_read_annotation(p, ch.val) }
		case "complexType": el.inline_complex = xp_parse_complex_type(p, ch.val, false, depth + 1)
		case "simpleType":  el.inline_simple = xp_parse_simple_type(p, ch.val, false, depth + 1)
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
xp_parse_attr_child :: proc(
	p: ^Xsd_Parser,
	ch: Xsd_Child,
	attrs: ^[dynamic]Xsd_Attr,
	ag_refs: ^[dynamic]Xsd_QName,
	any_attr: ^bool,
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
			if qn, ok := xp_resolve_qname(p, rf, ch.val); ok { _ = xp_push(p, ag_refs, qn) }
		} else {
			xp_fail(p, .Syntax, "xs:attributeGroup requires ref attribute", ch.val)
		}
		return true
	case "anyAttribute":
		any_attr^ = true
		return true
	}
	return false
}

@(private = "file")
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
		case "abstract": _, _ = xp_parse_bool(p, xp_token_text(p, vt), val_node)
		}
		if xp_failed(p) { return nil }
	}
	if is_global && ct.name == "" { xp_fail(p, .Syntax, "global xs:complexType must have a name attribute", val_node); return nil }

	attrs, ag_refs := make([dynamic]Xsd_Attr, p.a), make([dynamic]Xsd_QName, p.a)
	for ch in xp_children(p, val_node) {
		if xp_parse_attr_child(p, ch, &attrs, &ag_refs, &ct.any_attr, depth + 1) {
			if xp_failed(p) { return nil }
			continue
		}
		switch ch.local {
		case "annotation": if ct.doc_text == "" { ct.doc_text = xp_read_annotation(p, ch.val) }
		case "sequence", "choice", "all", "group": ct.particle = xp_parse_particle(p, ch.local, ch.val, depth + 1)
		case "complexContent", "simpleContent": xp_parse_derivation(p, ct, ch.val, ch.local == "simpleContent", &attrs, &ag_refs, depth + 1)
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
	ag_refs: ^[dynamic]Xsd_QName,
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
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation":
		case "extension", "restriction":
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
				if xp_parse_attr_child(p, dch, attrs, ag_refs, &ct.any_attr, depth + 2) {
					if xp_failed(p) { return }
					continue
				}
				switch dch.local {
				case "annotation":
				case "assert":           xp_fail(p, .Unsupported, "xs:assert is not supported", dch.val, dch.local)
				case "assertion":        xp_fail(p, .Unsupported, "xs:assertion is not supported", dch.val, dch.local)
				case "explicitTimezone": xp_fail(p, .Unsupported, "xs:explicitTimezone is not supported", dch.val, dch.local)
				case "sequence", "choice", "all", "group":
					if is_simple { xp_fail(p, .Syntax, "unexpected model group inside xs:simpleContent", dch.val, dch.local) } else { ct.particle = xp_parse_particle(p, dch.local, dch.val, depth + 2) }
				case "openContent":
					if is_simple { xp_fail(p, .Syntax, "unexpected openContent inside xs:simpleContent", dch.val, dch.local) } else { xp_fail(p, .Unsupported, "xs:openContent is not supported", dch.val, dch.local) }
				case "simpleType":
					if is_simple && !is_ext { ct.inline_simple_base = xp_parse_simple_type(p, dch.val, false, depth + 2) } else { xp_fail(p, .Syntax, "unexpected simpleType inside XSD derivation", dch.val, dch.local) }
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

@(private = "file")
xp_parse_simple_type :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, is_global: bool, depth: int) -> ^Xsd_Simple_Type {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return nil }
	defer xp_pop_ns(p, mark)

	st := xp_new(p, Xsd_Simple_Type)
	if st == nil { return nil }
	st.node = val_node
	if nm, has_nm := xp_attr_in(p, facts, "name"); has_nm { st.name = strings.trim_space(nm) }
	if is_global && st.name == "" { xp_fail(p, .Syntax, "global xs:simpleType must have a name attribute", val_node); return nil }

	got_body := false
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation":
			if st.doc_text == "" { st.doc_text = xp_read_annotation(p, ch.val) }
		case "restriction", "list":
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
			got_body = true
			st.kind = .Union
			uf, umark, ok_u := xp_enter(p, ch.val, depth + 1)
			if !ok_u { return nil }
			defer xp_pop_ns(p, umark)
			mtypes := make([dynamic]Xsd_QName, p.a)
			if mt_s, has_mt := xp_attr_in(p, uf, "memberTypes"); has_mt {
				for rest := mt_s; rest != ""; {
					rest = strings.trim_left_space(rest)
					if rest == "" { break }
					sp := strings.index_any(rest, " \t\r\n")
					tok := rest[:sp] if sp >= 0 else rest
					rest = rest[sp + 1:] if sp >= 0 else ""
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
xp_parse_particle :: proc(p: ^Xsd_Parser, local: string, val_node: tape.Node_Index, depth: int) -> ^Xsd_Particle {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return nil }
	defer xp_pop_ns(p, mark)

	part := xp_new(p, Xsd_Particle)
	if part == nil { return nil }
	part.node = val_node

	min_s, max_s, ref_s: string
	has_min, has_max, has_ref: bool
	for f in facts {
		aname, vt, ok_a := xp_attr_kv(p, f)
		if !ok_a { if xp_failed(p) { return nil }; continue }
		switch aname {
		case "minOccurs": min_s, has_min = xp_token_text(p, vt), true
		case "maxOccurs": max_s, has_max = xp_token_text(p, vt), true
		case "ref":       ref_s, has_ref = xp_token_text(p, vt), true
		}
		if xp_failed(p) { return nil }
	}
	min_o, max_o, ok := xp_parse_occurs_raw(p, min_s, max_s, has_min, has_max, val_node)
	if !ok { return nil }
	part.min_occ, part.max_occ = min_o, max_o

	switch local {
	case "sequence": part.kind = .Sequence
	case "choice":   part.kind = .Choice
	case "all":      part.kind = .All
	case "any":      part.kind = .Any; return part
	case "group":
		part.kind = .Group_Ref
		if !has_ref { xp_fail(p, .Syntax, "local xs:group requires ref attribute", val_node); return nil }
		part.group_ref, _ = xp_resolve_qname(p, ref_s, val_node)
		return part if !xp_failed(p) else nil
	case: xp_fail(p, .Syntax, "unexpected model group particle", val_node, local); return nil
	}

	kids := make([dynamic]Xsd_Particle, p.a)
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation":
		case "element":
			if el := xp_parse_element(p, ch.val, false, depth + 1); el != nil {
				_ = xp_push(p, &kids, Xsd_Particle{kind = .Element, min_occ = el.min_occ, max_occ = el.max_occ, elem = el, node = ch.val})
			}
		case "sequence", "choice", "all", "group", "any":
			if sub := xp_parse_particle(p, ch.local, ch.val, depth + 1); sub != nil { _ = xp_push(p, &kids, sub^) }
		case: xp_fail(p, .Syntax, "unexpected child inside XSD model group", ch.val, ch.local)
		}
		if xp_failed(p) { return nil }
	}
	part.children = kids[:]
	return part
}

@(private = "file")
xp_parse_group_def :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, depth: int) -> ^Xsd_Group {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return nil }
	defer xp_pop_ns(p, mark)
	nm, has_nm := xp_attr_in(p, facts, "name")
	if !has_nm || strings.trim_space(nm) == "" { xp_fail(p, .Syntax, "global xs:group must have a name attribute", val_node); return nil }
	g := xp_new(p, Xsd_Group)
	if g == nil { return nil }
	g.name, g.node = strings.trim_space(nm), val_node
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation":
		case "sequence", "choice", "all": g.particle = xp_parse_particle(p, ch.local, ch.val, depth + 1)
		case: xp_fail(p, .Syntax, "unexpected child inside xs:group definition", ch.val, ch.local)
		}
		if xp_failed(p) { return nil }
	}
	return g
}

@(private = "file")
xp_parse_attr_group_def :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, depth: int) -> ^Xsd_Attr_Group {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return nil }
	defer xp_pop_ns(p, mark)
	nm, has_nm := xp_attr_in(p, facts, "name")
	if !has_nm || strings.trim_space(nm) == "" { xp_fail(p, .Syntax, "global xs:attributeGroup must have a name attribute", val_node); return nil }
	ag := xp_new(p, Xsd_Attr_Group)
	if ag == nil { return nil }
	ag.name, ag.node = strings.trim_space(nm), val_node
	attrs, refs := make([dynamic]Xsd_Attr, p.a), make([dynamic]Xsd_QName, p.a)
	for ch in xp_children(p, val_node) {
		if xp_parse_attr_child(p, ch, &attrs, &refs, &ag.any_attr, depth + 1) {
			if xp_failed(p) { return nil }
			continue
		}
		if ch.local != "annotation" { xp_fail(p, .Syntax, "unexpected child inside xs:attributeGroup", ch.val, ch.local); return nil }
	}
	ag.attrs, ag.attr_group_refs = attrs[:], refs[:]
	return ag
}

@(private = "file")
xp_parse_attribute :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, is_global: bool, depth: int) -> Xsd_Attr {
	facts, mark, ok_e := xp_enter(p, val_node, depth)
	if !ok_e { return {} }
	defer xp_pop_ns(p, mark)

	attr := Xsd_Attr{node = val_node, use = .Optional}
	for f in facts {
		aname, vt, ok_a := xp_attr_kv(p, f)
		if !ok_a { if xp_failed(p) { return {} }; continue }
		switch aname {
		case "name":    attr.name = strings.trim_space(xp_token_text(p, vt))
		case "default": attr.default_val, attr.has_default = xp_token_text(p, vt), true
		case "fixed":   attr.fixed_val, attr.has_fixed = xp_token_text(p, vt), true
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
	for ch in xp_children(p, val_node) {
		switch ch.local {
		case "annotation": if attr.doc_text == "" { attr.doc_text = xp_read_annotation(p, ch.val) }
		case "simpleType": attr.inline_type = xp_parse_simple_type(p, ch.val, false, depth + 1)
		case: xp_fail(p, .Syntax, "unexpected child inside xs:attribute", ch.val, ch.local)
		}
		if xp_failed(p) { return {} }
	}
	return attr
}
