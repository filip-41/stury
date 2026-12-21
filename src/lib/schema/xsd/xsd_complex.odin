package xsd

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
Attr_Bag :: struct {
	list:  [dynamic]Xsd_Attr,
	index: map[string]int, // populated lazily when `len(list) > 8`
}

@(private = "file")
Flattened_Complex :: struct {
	particles:   [dynamic]^Xsd_Particle,
	attrs:       Attr_Bag,
	any_attr_wc: rules.Xml_Wildcard,
	mixed:       bool,
	any_attr:    bool,
}

@(private = "file")
eff_complex_block :: proc "contextless" (c: ^Xsd_Compiler, ct: ^Xsd_Complex_Type) -> Xsd_Deriv_Flags {
	if ct.has_block { return ct.block }
	return c.schema.block_default & {.Extension, .Restriction}
}

@(private = "file")
eff_complex_final :: proc "contextless" (c: ^Xsd_Compiler, ct: ^Xsd_Complex_Type) -> Xsd_Deriv_Flags {
	if ct.has_final { return ct.final }
	return c.schema.final_default & {.Extension, .Restriction}
}

@(private = "file")
xc_check_complex_final :: proc(c: ^Xsd_Compiler, base_ct: ^Xsd_Complex_Type, deriv: Xsd_Derivation, node: tape.Node_Index, base_name: string) -> bool {
	base_final := eff_complex_final(c, base_ct)
	if (deriv == .Complex_Extension || deriv == .Simple_Extension) && .Extension in base_final {
		xc_fail(c, .Syntax, "cannot extend complexType with final=\"extension\"", node, base_name)
		return false
	}
	if (deriv == .Complex_Restriction || deriv == .Simple_Restriction) && .Restriction in base_final {
		xc_fail(c, .Syntax, "cannot restrict complexType with final=\"restriction\"", node, base_name)
		return false
	}
	return true
}

@(private = "file")
str_in_list :: proc "contextless" (s: string, list: []string) -> bool {
	for item in list {
		if item == s { return true }
	}
	return false
}

// Combines two XSD attribute wildcards. `a.process` is preserved (local processContents for intersection;
// derived processContents for extension union, per XSD 1.0 §3.4.2.3.2.2).
// Note: in union mode, `##other ∪ {targetNamespace}` without `{""}` cannot be represented exactly in the
// 3-variant `Xml_Ns_Rule`, so it widens to `.Other`.
@(private = "file")
combine_wildcards :: proc(
	a, b: rules.Xml_Wildcard,
	intersect: bool,
	target_ns: string,
	scratch: runtime.Allocator,
) -> (out: rules.Xml_Wildcard, ok: bool) {
	out = {process = a.process}
	if a.ns_rule == .Any {
		out.ns_rule = b.ns_rule if intersect else .Any
		out.ns_list = b.ns_list if intersect else nil
		return out, true
	}
	if b.ns_rule == .Any {
		out.ns_rule = a.ns_rule if intersect else .Any
		out.ns_list = a.ns_list if intersect else nil
		return out, true
	}
	if a.ns_rule == .Other && b.ns_rule == .Other {
		out.ns_rule = .Other
		return out, true
	}
	if a.ns_rule == .Other || b.ns_rule == .Other {
		lst := b.ns_list if a.ns_rule == .Other else a.ns_list
		if intersect {
			res := make([dynamic]string, scratch)
			for ns in lst {
				if ns != "" && ns != target_ns {
					if _, err := append(&res, ns); err != nil { return {}, false }
				}
			}
			out.ns_rule, out.ns_list = .List, res[:]
			return out, true
		}
		if str_in_list(target_ns, lst) && str_in_list("", lst) {
			out.ns_rule = .Any
		} else {
			out.ns_rule = .Other
		}
		return out, true
	}
	res := make([dynamic]string, scratch)
	if intersect {
		for ns in a.ns_list {
			if str_in_list(ns, b.ns_list) {
				if _, err := append(&res, ns); err != nil { return {}, false }
			}
		}
	} else {
		for ns in a.ns_list {
			if _, err := append(&res, ns); err != nil { return {}, false }
		}
		for ns in b.ns_list {
			if !str_in_list(ns, a.ns_list) {
				if _, err := append(&res, ns); err != nil { return {}, false }
			}
		}
	}
	out.ns_rule, out.ns_list = .List, res[:]
	return out, true
}

@(private)
xc_compile_global_complex :: proc(c: ^Xsd_Compiler, idx, depth: int) -> rules.Node_Index {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return rules.NONE }
	if existing := c.ct_nodes[idx]; existing != rules.NONE { return existing }
	ct := c.schema.complex_types[idx]
	slot := db_scalar(&c.b, rules.Node{kinds = rules.EVERY_KIND})
	if db_failed(&c.b) { return rules.NONE }
	c.ct_nodes[idx] = slot
	db_name_node(&c.b, slot, ct.name)
	xc_compile_complex_body(c, ct, ct.name, false, ct.doc_text, slot, depth + 1)
	if !db_failed(&c.b) {
		tflags := to_rules_block_flags(eff_complex_block(c, ct))
		if ct.is_abstract { tflags += {.Abstract} }
		c.b.d.nodes[slot].xsd_type_flags += tflags
		c.b.d.nodes[slot].xsd_builtin = 0
	}
	c.ct_done[idx] = true
	return slot
}

@(private = "file")
apply_attr_override :: proc(c: ^Xsd_Compiler, existing: ^Xsd_Attr, a: Xsd_Attr, in_restriction: bool) {
	if in_restriction && existing.use == .Required && a.use != .Required {
		xc_fail(c, .Syntax, "restriction cannot weaken required attribute", a.node, a.name)
		return
	}
	existing.use, existing.node = a.use, a.node
	if a.type_ref.local != "" || a.inline_type != nil { existing.type_ref, existing.inline_type = a.type_ref, a.inline_type }
	if a.has_fixed {
		existing.fixed_val, existing.has_fixed = a.fixed_val, true
		existing.has_default, existing.default_val = false, ""
	} else if a.has_default {
		existing.default_val, existing.has_default = a.default_val, true
	}
	if a.doc_text != "" { existing.doc_text = a.doc_text }
}

@(private = "file")
merge_attr_into :: proc(c: ^Xsd_Compiler, bag: ^Attr_Bag, a: Xsd_Attr, in_restriction := false) {
	if bag.index.allocator.procedure != nil {
		_, val_ptr, just_inserted, merr := map_entry(&bag.index, a.name)
		if merr != nil { db_note_alloc_fail(&c.b); return }
		if !just_inserted { apply_attr_override(c, &bag.list[val_ptr^], a, in_restriction); return }
		idx := len(bag.list)
		if db_push(&c.b, &bag.list, a) { val_ptr^ = idx }
		return
	}
	for &existing in bag.list {
		if existing.name == a.name { apply_attr_override(c, &existing, a, in_restriction); return }
	}
	if !db_push(&c.b, &bag.list, a) { return }
	if len(bag.list) > 8 {
		bag.index = make(map[string]int, 16, c.b.scratch)
		for item, i in bag.list {
			if _, merr := map_insert(&bag.index, item.name, i); merr != nil { db_note_alloc_fail(&c.b); return }
		}
	}
}

@(private = "file")
xc_flatten_complex :: proc(c: ^Xsd_Compiler, ct: ^Xsd_Complex_Type, out: ^Flattened_Complex, depth: int, attrs_only := false) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return }
	in_res := false
	if ct.derivation == .Complex_Extension || ct.derivation == .Complex_Restriction {
		if !(qname_is_xsd(ct.base) && ct.base.local == "anyType") {
			base_idx, ok := xc_resolve_local(c, ct.base, &c.schema.complex_map, ct.node, "xs:complexContent base uses an external namespace", "unresolved xs:complexContent base type")
			if !ok { return }
			if c.active_extend[base_idx] { xc_fail(c, .Cycle, "circular xs:complexContent inheritance", ct.node, ct.base.local); return }
			c.active_extend[base_idx] = true
			defer c.active_extend[base_idx] = false
			base_ct := c.schema.complex_types[base_idx]
			if base_ct.derivation == .Simple_Extension || base_ct.derivation == .Simple_Restriction {
				xc_fail(c, .Syntax, "xs:complexContent base must be a complexContent complexType", ct.node, ct.base.local)
				return
			}
			if !xc_check_complex_final(c, base_ct, ct.derivation, ct.node, ct.base.local) { return }
			if ct.derivation == .Complex_Extension {
				xc_flatten_complex(c, base_ct, out, depth + 1, attrs_only)
			} else {
				in_res = true
				base_flat := Flattened_Complex{attrs = {list = make([dynamic]Xsd_Attr, c.b.scratch)}}
				xc_flatten_complex(c, base_ct, &base_flat, depth + 1, attrs_only = true)
				if !db_failed(&c.b) {
					for ba in base_flat.attrs.list { merge_attr_into(c, &out.attrs, ba) }
				}
			}
			if db_failed(&c.b) { return }
		}
	}
	if !attrs_only {
		if ct.mixed { out.mixed = true }
		if ct.particle != nil { _ = db_push(&c.b, &out.particles, ct.particle) }
	}
	own_any, own_wc := ct.any_attr, ct.any_attr_wc
	xc_collect_attrs(c, ct.attrs, ct.attr_group_refs, &out.attrs, &own_any, &own_wc, depth + 1, in_res)
	if !attrs_only && own_any && !db_failed(&c.b) {
		if out.any_attr {
			combined, cok := combine_wildcards(own_wc, out.any_attr_wc, false, c.schema.target_namespace, c.b.scratch)
			if !cok { db_note_alloc_fail(&c.b); return }
			out.any_attr_wc = combined
		} else {
			out.any_attr, out.any_attr_wc = true, own_wc
		}
	}
}

@(private = "file")
xc_collect_attrs :: proc(
	c: ^Xsd_Compiler,
	attrs: []Xsd_Attr,
	ag_refs: []Xsd_QName_Ref,
	out: ^Attr_Bag,
	any_attr: ^bool,
	any_attr_wc: ^rules.Xml_Wildcard,
	depth: int,
	in_restriction := false,
) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return }
	for ag_ref in ag_refs {
		ag_idx, ok := xc_resolve_local(c, ag_ref.qn, &c.schema.attr_group_map, ag_ref.node, "xs:attributeGroup ref uses an external namespace", "unresolved xs:attributeGroup ref")
		if !ok { return }
		if c.active_attr_group[ag_idx] { xc_fail(c, .Cycle, "circular xs:attributeGroup reference", c.schema.attr_groups[ag_idx].node, ag_ref.qn.local); return }
		c.active_attr_group[ag_idx] = true
		ag := c.schema.attr_groups[ag_idx]
		ag_any, ag_wc := ag.any_attr, ag.any_attr_wc
		xc_collect_attrs(c, ag.attrs, ag.attr_group_refs, out, &ag_any, &ag_wc, depth + 1, in_restriction)
		c.active_attr_group[ag_idx] = false
		if db_failed(&c.b) { return }
		if ag_any {
			if any_attr^ {
				combined, cok := combine_wildcards(any_attr_wc^, ag_wc, true, c.schema.target_namespace, c.b.scratch)
				if !cok { db_note_alloc_fail(&c.b); return }
				any_attr_wc^ = combined
			} else {
				any_attr^, any_attr_wc^ = true, ag_wc
			}
		}
	}
	for a in attrs {
		resolved := a
		if a.ref.local != "" {
			gidx, ok := xc_resolve_local(c, a.ref, &c.schema.global_attr_map, a.node, "xs:attribute ref uses an external namespace", "unresolved xs:attribute ref")
			if !ok { return }
			g := c.schema.global_attrs[gidx]
			resolved.name, resolved.ref = g.name, {}
			if resolved.type_ref.local == "" && resolved.inline_type == nil { resolved.type_ref, resolved.inline_type = g.type_ref, g.inline_type }
			if !resolved.has_default && !resolved.has_fixed && g.has_default { resolved.default_val, resolved.has_default = g.default_val, true }
			if !resolved.has_fixed && !resolved.has_default && g.has_fixed { resolved.fixed_val, resolved.has_fixed = g.fixed_val, true }
			if resolved.doc_text == "" { resolved.doc_text = g.doc_text }
		}
		merge_attr_into(c, out, resolved, in_restriction)
		if db_failed(&c.b) { return }
	}
}

@(private)
xc_compile_complex_body :: proc(
	c: ^Xsd_Compiler,
	ct: ^Xsd_Complex_Type,
	owner_name: string,
	nillable: bool,
	doc_text: string,
	target_slot: rules.Node_Index,
	depth: int,
	el: ^Xsd_Element = nil,
) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return }
	if ct.derivation == .Simple_Extension || ct.derivation == .Simple_Restriction {
		xc_compile_simple_content(c, ct, nillable, doc_text, target_slot, depth + 1, el)
		return
	}
	flat := Flattened_Complex{
		particles = make([dynamic]^Xsd_Particle, c.b.scratch),
		attrs     = {list = make([dynamic]Xsd_Attr, c.b.scratch)},
	}
	xc_flatten_complex(c, ct, &flat, depth + 1)
	if db_failed(&c.b) { return }
	extra_members := xc_compile_attrs(c, flat.attrs.list[:], depth + 1)
	if db_failed(&c.b) { return }

	root_cp: Compiled_Particle
	has_root_cp := false
	if len(flat.particles) == 1 {
		cp, ok := xc_lower_particle(c, flat.particles[0], depth + 1)
		if !ok || db_failed(&c.b) { return }
		root_cp, has_root_cp = cp, true
	} else if len(flat.particles) > 1 {
		kids, kerr := make([]Compiled_Particle, len(flat.particles), c.b.scratch)
		if kerr != nil { db_note_alloc_fail(&c.b); return }
		for fp, i in flat.particles {
			cp, ok := xc_lower_particle(c, fp, depth + 1)
			if !ok || db_failed(&c.b) { return }
			kids[i] = cp
		}
		root_cp, has_root_cp = {kind = .Seq, min_occ = 1, max_occ = 1, children = kids}, true
	}
	title := ct.name if ct.name != "" else owner_name
	desc_txt := doc_text if doc_text != "" else ct.doc_text
	_ = build_content_object(&c.b, &root_cp if has_root_cp else nil, flat.mixed, nillable, title, desc_txt, target_slot)
	if !db_failed(&c.b) {
		c.b.d.nodes[target_slot].attributes = db_attr_object_ref(&c.b, extra_members, flat.any_attr, flat.any_attr_wc)
		c.b.d.nodes[target_slot].xsd_nillable = nillable
	}
}

@(private = "file")
xc_apply_simple_derivation :: proc(
	c: ^Xsd_Compiler,
	ct: ^Xsd_Complex_Type,
	sr: ^Simple_Result,
	base_attrs: []Xsd_Attr,
	any_attr: ^bool,
	any_attr_wc: ^rules.Xml_Wildcard,
	depth: int,
) -> []Xsd_Attr {
	if ct.derivation == .Simple_Restriction {
		if ct.inline_simple_base != nil {
			inline_sr := xc_build_simple_type(c, ct.inline_simple_base, depth + 1)
			if db_failed(&c.b) { return nil }
			rules.node_destroy_slices(&sr.node, c.b.allocator)
			sr^ = inline_sr
		}
		if len(ct.facets) > 0 {
			apply_facets(c, sr, ct.facets, ct.node)
			if db_failed(&c.b) { return nil }
		}
	}
	attrs := Attr_Bag{list = make([dynamic]Xsd_Attr, c.b.scratch)}
	for ba in base_attrs { merge_attr_into(c, &attrs, ba) }
	own_any, own_wc := ct.any_attr, ct.any_attr_wc
	xc_collect_attrs(c, ct.attrs, ct.attr_group_refs, &attrs, &own_any, &own_wc, depth + 1)
	if own_any && !db_failed(&c.b) {
		if any_attr^ && ct.derivation == .Simple_Extension {
			combined, cok := combine_wildcards(own_wc, any_attr_wc^, false, c.schema.target_namespace, c.b.scratch)
			if !cok { db_note_alloc_fail(&c.b); return nil }
			any_attr_wc^ = combined
		} else {
			any_attr^, any_attr_wc^ = true, own_wc
		}
	} else if ct.derivation == .Simple_Restriction {
		any_attr^, any_attr_wc^ = false, {}
	}
	return attrs.list[:]
}

@(private = "file")
xc_compile_simple_content :: proc(
	c: ^Xsd_Compiler,
	ct: ^Xsd_Complex_Type,
	nillable: bool,
	doc_text: string,
	target_slot: rules.Node_Index,
	depth: int,
	el: ^Xsd_Element = nil,
) {
	sr, base_attrs, base_any_attr, base_any_wc, ok := xc_resolve_simple_content_base(c, ct.base, ct.derivation, ct.node, depth + 1)
	if !ok || db_failed(&c.b) { rules.node_destroy_slices(&sr.node, c.b.allocator); return }
	stored_base := false
	defer if !stored_base { rules.node_destroy_slices(&sr.node, c.b.allocator) }

	any_attr := base_any_attr
	any_attr_wc := base_any_wc
	merged_attrs := xc_apply_simple_derivation(c, ct, &sr, base_attrs, &any_attr, &any_attr_wc, depth + 1)
	if db_failed(&c.b) { return }
	extra_members := xc_compile_attrs(c, merged_attrs, depth + 1)
	if db_failed(&c.b) { return }

	sr.node.attributes = db_attr_object_ref(&c.b, extra_members, any_attr, any_attr_wc)
	eff_doc := doc_text if doc_text != "" else ct.doc_text
	if eff_doc != "" && sr.node.description == "" { sr.node.description = db_keep(&c.b, eff_doc) }
	if db_failed(&c.b) { return }
	sr.node.xsd_nillable = nillable
	if el != nil && !xc_apply_default_fixed(c, el.has_default, el.default_val, el.has_fixed, el.fixed_val, &sr.node, &sr.node, el.node, "default value does not match element type", "fixed value does not match element type") {
		return
	}
	if el != nil && el.has_fixed {
		if el.nillable || (sr.empty_capable && el.fixed_val == "") {
			sr.node.kinds -= {.Null}
			wrap_nullable_arm(c, target_slot, sr.node)
			stored_base = true
			return
		}
		if sr.empty_capable { sr.node.kinds -= {.Null} }
	} else if nillable {
		if node_needs_nullable_wrapper(&sr.node) {
			wrap_nullable_arm(c, target_slot, sr.node)
			stored_base = true
			return
		}
		sr.node.kinds += {.Null}
	}
	c.b.d.nodes[target_slot] = sr.node
	stored_base = true
}

@(private = "file")
xc_resolve_simple_content_base :: proc(
	c: ^Xsd_Compiler,
	base: Xsd_QName,
	deriv: Xsd_Derivation,
	node: tape.Node_Index,
	depth: int,
) -> (
	sr: Simple_Result,
	attrs: []Xsd_Attr,
	any_attr: bool,
	any_attr_wc: rules.Xml_Wildcard,
	ok: bool,
) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return {}, nil, false, {}, false }
	if qname_is_xsd(base) { sr, ok = xc_resolve_simple_qname(c, base, node, depth); return sr, nil, false, {}, ok }
	if !qname_is_local(c, base) { xc_fail(c, .Unresolved_Ref, "simpleContent base uses an external namespace", node, base.local); return {}, nil, false, {}, false }
	if st_idx, found := c.schema.simple_map[base.local]; found {
		if deriv == .Simple_Restriction && .Restriction in eff_simple_final(c, c.schema.simple_types[st_idx]) {
			xc_fail(c, .Syntax, "cannot restrict simpleType with final=\"restriction\"", node, base.local)
			return {}, nil, false, {}, false
		}
		sr, ok = xc_resolve_simple_qname(c, base, node, depth)
		return sr, nil, false, {}, ok
	}
	if ct_idx, found := c.schema.complex_map[base.local]; found {
		if c.active_extend[ct_idx] { xc_fail(c, .Cycle, "circular xs:simpleContent inheritance", node, base.local); return {}, nil, false, {}, false }
		c.active_extend[ct_idx] = true
		defer c.active_extend[ct_idx] = false
		bct := c.schema.complex_types[ct_idx]
		if !xc_check_complex_final(c, bct, deriv, node, base.local) { return {}, nil, false, {}, false }
		if bct.derivation != .Simple_Extension && bct.derivation != .Simple_Restriction {
			xc_fail(c, .Syntax, "xs:simpleContent base must be a simpleType or simpleContent complexType", node, base.local)
			return {}, nil, false, {}, false
		}
		bsr, battrs, bany, bwc, bok := xc_resolve_simple_content_base(c, bct.base, bct.derivation, bct.node, depth + 1)
		if !bok { rules.node_destroy_slices(&bsr.node, c.b.allocator); return {}, nil, false, {}, false }
		success := false
		defer if !success { rules.node_destroy_slices(&bsr.node, c.b.allocator) }
		merged := xc_apply_simple_derivation(c, bct, &bsr, battrs, &bany, &bwc, depth + 1)
		if db_failed(&c.b) { return {}, nil, false, {}, false }
		success = true
		return bsr, merged, bany, bwc, true
	}
	xc_fail(c, .Unresolved_Ref, "unresolved xs:simpleContent base type", node, base.local)
	return {}, nil, false, {}, false
}

@(private = "file")
xc_cached_attr_builtin :: proc(c: ^Xsd_Compiler, bt: Builtin_Type) -> rules.Node_Index {
	if cached := c.attr_builtin_nodes[bt]; cached != rules.NONE { return cached }
	n := build_builtin_node(bt, c.assert_format)
	n.kinds -= {.Null}
	nid := db_add_node(&c.b, n)
	c.attr_builtin_nodes[bt] = nid
	return nid
}

@(private)
xc_compile_attr_node :: proc(c: ^Xsd_Compiler, a: Xsd_Attr, depth: int) -> rules.Node_Index {
	if !a.has_fixed && !a.has_default && a.doc_text == "" && a.inline_type == nil {
		if a.type_ref.local == "" { return xc_cached_attr_builtin(c, .String) }
		if qname_is_xsd(a.type_ref) {
			bt := lookup_builtin_type(a.type_ref.local)
			if bt == .None { xc_fail(c, .Unresolved_Ref, "unknown built-in XSD datatype on attribute", a.node, a.type_ref.local); return rules.NONE }
			return xc_cached_attr_builtin(c, bt)
		}
		st_idx, ok := xc_resolve_local(c, a.type_ref, &c.schema.simple_map, a.node, "xs:attribute type uses an external namespace", "unresolved simpleType on xs:attribute")
		if !ok { return rules.NONE }
		return xc_compile_global_simple(c, st_idx, depth + 1, .Attr)
	}
	sr := Simple_Result{node = {kinds = {.String}, array = -1, object = -1}, origin = .String}
	if a.inline_type != nil {
		sr = xc_build_simple_type(c, a.inline_type, depth + 1)
	} else if a.type_ref.local != "" {
		ok: bool
		sr, ok = xc_resolve_simple_qname(c, a.type_ref, a.node, depth)
		if !ok { rules.node_destroy_slices(&sr.node, c.b.allocator); return rules.NONE }
	}
	if db_failed(&c.b) { rules.node_destroy_slices(&sr.node, c.b.allocator); return rules.NONE }
	sr.node.kinds -= {.Null}
	if !xc_apply_default_fixed(c, a.has_default, a.default_val, a.has_fixed, a.fixed_val, &sr.node, &sr.node, a.node, "default value does not match attribute type", "fixed value does not match attribute type") {
		rules.node_destroy_slices(&sr.node, c.b.allocator)
		return rules.NONE
	}
	if a.doc_text != "" && sr.node.description == "" { sr.node.description = db_keep(&c.b, a.doc_text) }
	return db_add_node(&c.b, sr.node)
}

@(private = "file")
xc_compile_attrs :: proc(c: ^Xsd_Compiler, attrs: []Xsd_Attr, depth: int) -> []rules.Member {
	if len(attrs) == 0 { return nil }
	out := make([dynamic]rules.Member, 0, len(attrs), c.b.scratch)
	for a in attrs {
		nid := db_singleton(&c.b, .False) if a.use == .Prohibited else xc_compile_attr_node(c, a, depth)
		if db_failed(&c.b) { return nil }
		prop_name := db_keep(&c.b, a.name)
		if db_failed(&c.b) || !db_push(&c.b, &out, rules.Member{name = prop_name, node = nid, required = a.use == .Required}) {
			return nil
		}
	}
	return out[:]
}
