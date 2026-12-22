package xsd

import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
Ns_Binding :: struct {
	prefix: string,
	uri:    string,
}

@(private)
Xsd_Child :: struct {
	local: string,
	val:   tape.Node_Index,
}

@(private)
Xsd_Parser :: struct {
	doc:           ^tape.Document,
	a:             runtime.Allocator,
	err_alloc:     runtime.Allocator,
	budget:        tape.Budget,
	doc_index:     tape.Doc_Index,
	ns_stack:      [dynamic]Ns_Binding,
	schema:        Xsd_Schema,
	err:           Error,
	steps:         u64,
	max_depth:     int,
	relaxed_ns:    bool,
	has_nested_ns: bool,
	oom:           bool,
}

@(private)
xp_failed :: proc "contextless" (p: ^Xsd_Parser) -> bool { return p.oom || p.err.kind != .None }

@(private)
xp_fail :: proc(p: ^Xsd_Parser, kind: Error_Kind, msg: string, node: tape.Node_Index, name := "") {
	if !xp_failed(p) { p.err = make_error_node(kind, msg, p.err_alloc, p.doc, node, name) }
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

@(private)
xp_new :: proc(p: ^Xsd_Parser, $T: typeid) -> ^T {
	if xp_failed(p) { return nil }
	ptr, err := new(T, p.a)
	if err != nil { p.oom = true; return nil }
	return ptr
}

@(private)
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
	if other_tbl != nil && name in other_tbl^ {
		xp_fail(p, .Duplicate_Name, dup_msg, node, name)
		return false
	}
	_, val_ptr, just_inserted, merr := map_entry(tbl, name)
	if merr != nil { p.oom = true; return false }
	if !just_inserted {
		xp_fail(p, .Duplicate_Name, dup_msg, node, name)
		return false
	}
	val_ptr^ = idx
	return true
}

@(private)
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

@(private)
xp_attr_kv :: proc(p: ^Xsd_Parser, f: tape.Fact) -> (name: string, vt: tape.Token, ok: bool) {
	if f.kind != .Attribute { return "", {}, false }
	kt: tape.Token
	kt, vt = tape.attribute(p.doc, f)
	name = xp_token_text(p, kt)
	return name, vt, !xp_failed(p)
}

@(private = "file")
xp_push_ns_facts :: proc(p: ^Xsd_Parser, facts: []tape.Fact, force := false) -> int {
	mark := len(p.ns_stack)
	if !force && !p.has_nested_ns { return mark }
	src := p.doc.src
	for f in facts {
		if f.kind != .Attribute || f.spelling < 5 { continue }
		if .Name_Decodes not_in f.marks && f.lo < u64(len(src)) && src[f.lo] != 'x' { continue }
		name, vt, ok := xp_attr_kv(p, f)
		if !ok { return mark }
		if pfx, is_ns := tape.xmlns_prefix(name); is_ns {
			_ = xp_push(p, &p.ns_stack, Ns_Binding{prefix = pfx, uri = xp_token_text(p, vt)})
		}
	}
	return mark
}

@(private)
xp_pop_ns :: proc(p: ^Xsd_Parser, mark: int) {
	if mark < len(p.ns_stack) { resize(&p.ns_stack, mark) }
}

@(private)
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

@(private)
xp_resolve_qname :: proc(p: ^Xsd_Parser, raw: string, node: tape.Node_Index) -> (qn: Xsd_QName, ok: bool) {
	trimmed := strings.trim_space(raw)
	if trimmed == "" { xp_fail(p, .Syntax, "empty QName attribute value", node); return {}, false }
	prefix, local := tape.split_qname(trimmed)
	if local == "" { xp_fail(p, .Syntax, "malformed QName attribute value", node, trimmed); return {}, false }
	if uri, found := xp_lookup_prefix(p, prefix); found { return {ns = uri, local = local}, true }
	if prefix == "" {
		if p.relaxed_ns && lookup_builtin_type(local) != .None { return {ns = rules.XSD_NAMESPACE, local = local}, true }
		return {ns = "", local = local}, true
	}
	if p.relaxed_ns && (prefix == "xs" || prefix == "xsd") { return {ns = rules.XSD_NAMESPACE, local = local}, true }
	xp_fail(p, .Syntax, "unbound namespace prefix in QName", node, trimmed)
	return {}, false
}

@(private = "file")
xp_prefix_is_xsd :: proc(p: ^Xsd_Parser, prefix: string) -> bool {
	if ns_uri, found := xp_lookup_prefix(p, prefix); found { return ns_uri == rules.XSD_NAMESPACE }
	return p.relaxed_ns && (prefix == "" || prefix == "xs" || prefix == "xsd")
}

@(private = "file")
xp_node_is_xsd :: proc(p: ^Xsd_Parser, val_node: tape.Node_Index, prefix: string) -> bool {
	uri, pres := tape.namespace(p.doc, val_node, &p.doc_index)
	if pres == .Found { return uri == rules.XSD_NAMESPACE }
	if pres == .Missing && !p.relaxed_ns { return false }
	return xp_prefix_is_xsd(p, prefix)
}

@(private)
xp_attr_in :: proc(p: ^Xsd_Parser, facts: []tape.Fact, want: string) -> (val: string, found: bool) {
	for f in facts {
		name, vt, ok := xp_attr_kv(p, f)
		if !ok { if xp_failed(p) { return "", false }; continue }
		if name == want { return xp_token_text(p, vt), true }
	}
	return "", false
}

@(private)
xp_parse_bool :: proc(p: ^Xsd_Parser, s: string, node: tape.Node_Index) -> (bool, bool) {
	switch strings.trim_space(s) {
	case "true", "1":  return true, true
	case "false", "0": return false, true
	}
	xp_fail(p, .Syntax, "invalid boolean attribute value in XSD", node, strings.trim_space(s))
	return false, false
}

@(private)
parse_nonneg_u64 :: proc(s: string, allow_plus := true) -> (u64, bool) {
	t := strings.trim_space(s)
	if allow_plus && len(t) > 0 && t[0] == '+' { t = t[1:] }
	if len(t) == 0 { return 0, false }
	for i in 0 ..< len(t) {
		if t[i] < '0' || t[i] > '9' { return 0, false }
	}
	return strconv.parse_u64_of_base(t, 10)
}

@(private)
xp_parse_occurs_raw :: proc(p: ^Xsd_Parser, min_s, max_s: string, has_min, has_max: bool, node: tape.Node_Index) -> (min_o, max_o: u64, ok: bool) {
	min_o, max_o = 1, 1
	if has_min {
		v, vok := parse_nonneg_u64(min_s)
		if !vok { xp_fail(p, .Syntax, "invalid minOccurs value", node, min_s); return 0, 0, false }
		min_o = v
	}
	if has_max {
		t := strings.trim_space(max_s)
		if t == "unbounded" {
			max_o = UNBOUNDED
		} else {
			v, vok := parse_nonneg_u64(t)
			if !vok { xp_fail(p, .Syntax, "invalid maxOccurs value", node, max_s); return 0, 0, false }
			max_o = v
		}
	}
	if max_o < min_o { xp_fail(p, .Syntax, "maxOccurs cannot be less than minOccurs", node); return 0, 0, false }
	return min_o, max_o, true
}

// Walks direct tape spans sequentially (avoiding `tape.children(..., .Group)` & `wide_members` sort).
@(private)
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
		kt := nodes[k]
		if tape.is_text_key(kt) { k = next_k; continue }
		raw := xp_token_text(p, kt)
		if xp_failed(p) { return nil }
		prefix, loc := tape.split_qname(raw)

		static_ok := !p.has_nested_ns && xp_prefix_is_xsd(p, prefix)
		if nodes[v].kind == .Array {
			if !p.has_nested_ns && !static_ok { k = next_k; continue }
			aend := min(next_k, end)
			for av := v + 1; av < aend; av = tape.node_after(p.doc, av) {
				if static_ok || xp_node_is_xsd(p, av, prefix) {
					if !xp_push(p, &out, Xsd_Child{local = loc, val = av}) { return nil }
				}
			}
		} else if static_ok || (p.has_nested_ns && xp_node_is_xsd(p, v, prefix)) {
			if !xp_push(p, &out, Xsd_Child{local = loc, val = v}) { return nil }
		}
		k = next_k
	}
	return out[:]
}

@(private)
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

@(private)
xp_next_token :: proc(rest: ^string) -> (tok: string, ok: bool) {
	s := rest^
	i := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n') { i += 1 }
	if i >= len(s) { rest^ = ""; return "", false }
	s = s[i:]
	sp := strings.index_any(s, " \t\r\n")
	if sp >= 0 { rest^ = s[sp + 1:]; return s[:sp], true }
	rest^ = ""
	return s, true
}

@(private)
xp_parse_deriv_set :: proc(p: ^Xsd_Parser, raw: string, allowed: Xsd_Deriv_Flags, node: tape.Node_Index) -> (Xsd_Deriv_Flags, bool) {
	s := strings.trim_space(raw)
	if s == "" { return {}, true }
	if s == "#all" { return allowed, true }
	out: Xsd_Deriv_Flags
	for rest := s; true; {
		tok, has := xp_next_token(&rest)
		if !has { break }
		flag: Xsd_Deriv_Flag
		switch tok {
		case "extension":    flag = .Extension
		case "restriction":  flag = .Restriction
		case "list":         flag = .List
		case "union":        flag = .Union
		case "substitution": flag = .Substitution
		case:
			xp_fail(p, .Syntax, "invalid block/final attribute token", node, raw)
			return {}, false
		}
		if flag not_in allowed {
			xp_fail(p, .Syntax, "disallowed token in block/final attribute", node, tok)
			return {}, false
		}
		out += {flag}
	}
	return out, true
}

@(private)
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
		max_depth = budget_max_depth(budget),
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

	p.has_nested_ns = true
	if doc.ext != nil {
		if m, ok := &doc.ext.format.(tape.Markup_Ext); ok {
			p.has_nested_ns = len(m.scopes) > 1 || (len(m.scopes) == 1 && m.scopes[0].node != root_val)
		}
	}

	root_facts := tape.facts_of(doc, root_val)
	root_mark := xp_push_ns_facts(&p, root_facts, force = true)
	defer xp_pop_ns(&p, root_mark)

	root_uri, root_ns_p := tape.namespace(doc, root_val)
	root_raw := xp_token_text(&p, doc.nodes[root_key])
	if xp_failed(&p) { return {}, xp_final_error(&p) }
	root_prefix, root_local := tape.split_qname(root_raw)
	if root_local != "schema" {
		return {}, make_error_node(.No_Schema, "root element must be xs:schema", err_alloc, doc, root_val, root_raw)
	}
	if root_ns_p == .Found {
		if root_uri != rules.XSD_NAMESPACE { return {}, make_error_node(.No_Schema, "root schema element is not in the XML Schema namespace", err_alloc, doc, root_val, root_uri) }
		if _, has_u := xp_lookup_prefix(&p, root_prefix); !has_u {
			_ = xp_push(&p, &p.ns_stack, Ns_Binding{prefix = root_prefix, uri = root_uri})
		}
	} else if ns_u, has_u := xp_lookup_prefix(&p, root_prefix); has_u {
		if ns_u != rules.XSD_NAMESPACE { return {}, make_error_node(.No_Schema, "root schema element is not in the XML Schema namespace", err_alloc, doc, root_val, ns_u) }
	} else if root_prefix == "" || root_prefix == "xs" || root_prefix == "xsd" {
		p.relaxed_ns = true
	} else {
		return {}, make_error_node(.No_Schema, "root schema element has unknown namespace prefix", err_alloc, doc, root_val, root_raw)
	}

	if tns, has_tns := xp_attr_in(&p, root_facts, "targetNamespace"); has_tns { p.schema.target_namespace = strings.trim_space(tns) }
	if afd, has_afd := xp_attr_in(&p, root_facts, "attributeFormDefault"); has_afd {
		v := strings.trim_space(afd)
		switch v {
		case "qualified":   p.schema.attr_form_qualified = true
		case "unqualified": p.schema.attr_form_qualified = false
		case: xp_fail(&p, .Syntax, "invalid attributeFormDefault value (expected qualified or unqualified)", root_val, v)
		}
	}
	if bd, has_bd := xp_attr_in(&p, root_facts, "blockDefault"); has_bd {
		p.schema.block_default, _ = xp_parse_deriv_set(&p, bd, {.Extension, .Restriction, .Substitution}, root_val)
	}
	if fd, has_fd := xp_attr_in(&p, root_facts, "finalDefault"); has_fd {
		p.schema.final_default, _ = xp_parse_deriv_set(&p, fd, {.Extension, .Restriction, .List, .Union}, root_val)
	}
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
