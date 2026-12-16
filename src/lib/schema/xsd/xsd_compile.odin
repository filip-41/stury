package xsd

import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// Compiles an XML Schema (XSD 1.0/1.1) document `doc` (built via `xml.build` with `dups = .Group`) into a
// `rules.Description`. Passing a document built without `dups = .Group` collapses repeated XSD child elements
// (such as multiple `<xs:element>` declarations in a sequence).
// When `meta != nil`, populates `Schema_Meta` (targetNamespace, root element, and declared XML attributes),
// which the caller destroys with `schema_meta_destroy`.
@(require_results)
compile_xsd :: proc(
	doc: ^tape.Document,
	opts := Compile_Options{},
	allocator := context.allocator,
	meta: ^Schema_Meta = nil,
) -> (
	desc: rules.Description,
	err: Error,
) {
	if doc == nil || len(doc.nodes) == 0 {
		return {}, make_error(.No_Schema, "empty XSD document", allocator)
	}
	sess: Compile_Session
	if serr := session_begin(&sess, opts.budget, allocator); serr.kind != .None { return {}, serr }
	defer session_destroy(&sess)

	schema, perr := parse_xsd_document(doc, opts.budget, sess.scratch, allocator)
	if perr.kind != .None {
		if sess.budget_at != nil && sess.budget_at.refused {
			error_destroy(&perr)
			return {}, make_error(.Budget_Exceeded, "memory budget exceeded", allocator)
		}
		return {}, perr
	}

	est_nodes := max(16, len(schema.elements) + len(schema.complex_types) + len(schema.simple_types) + 8)
	d, derr := session_init_desc(&sess, est_nodes, len(schema.complex_types) + 4)
	if derr.kind != .None { return {}, derr }
	ok := false
	defer if !ok { rules.description_destroy(&d) }

	c := Xsd_Compiler{
		doc               = doc,
		schema            = &schema,
		opts              = opts,
		assert_format     = opts.assert_format.? or_else true,
		attr_mode         = opts.attributes,
		collect_meta      = meta != nil,
		ct_nodes          = make([]rules.Node_Index, len(schema.complex_types), sess.scratch),
		st_nodes          = make([]rules.Node_Index, len(schema.simple_types), sess.scratch),
		el_nodes          = make([]rules.Node_Index, len(schema.elements), sess.scratch),
		attr_st_nodes     = make([]rules.Node_Index, len(schema.simple_types), sess.scratch),
		ct_done           = make([]bool, len(schema.complex_types), sess.scratch),
		el_done           = make([]bool, len(schema.elements), sess.scratch),
		active_simple     = make([]bool, len(schema.simple_types), sess.scratch),
		active_extend     = make([]bool, len(schema.complex_types), sess.scratch),
		active_group      = make([]bool, len(schema.groups), sess.scratch),
		active_attr_group = make([]bool, len(schema.attr_groups), sess.scratch),
	}
	if opts.attributes == .Xml_Facts && len(schema.simple_types) > 0 {
		c.elem_st_nodes = make([]rules.Node_Index, len(schema.simple_types), sess.scratch)
	}
	if meta != nil { c.meta_attrs = make([dynamic]Attr_Meta, sess.scratch) }
	intern_cap := max(len(doc.nodes) / 4, est_nodes)
	db_init(&c.b, &d, sess.out_alloc, allocator, sess.scratch, opts.budget, sess.budget_at, intern_cap)

	need_alloc_fail := (len(schema.complex_types) > 0 && (c.ct_nodes == nil || c.ct_done == nil || c.active_extend == nil)) ||
		(len(schema.simple_types) > 0 && (c.st_nodes == nil || c.attr_st_nodes == nil || c.active_simple == nil || (opts.attributes == .Xml_Facts && c.elem_st_nodes == nil))) ||
		(len(schema.elements) > 0 && (c.el_nodes == nil || c.el_done == nil)) ||
		(len(schema.groups) > 0 && c.active_group == nil) ||
		(len(schema.attr_groups) > 0 && c.active_attr_group == nil)
	if need_alloc_fail {
		db_note_alloc_fail(&c.b)
		return {}, db_final_error(&c.b)
	}
	for &v in c.ct_nodes { v = rules.NONE }
	for &v in c.st_nodes { v = rules.NONE }
	for &v in c.el_nodes { v = rules.NONE }
	for &v in c.attr_st_nodes { v = rules.NONE }
	for &v in c.elem_st_nodes { v = rules.NONE }
	for &v in c.attr_builtin_nodes { v = rules.NONE }
	for &v in c.elem_builtin_nodes { v = rules.NONE }
	c.any_type_elem_node = rules.NONE

	if schema.target_namespace != "" {
		d.uri = db_keep(&c.b, schema.target_namespace)
	}
	root_el_name, root_idx := compile_xsd_root(&c)
	if db_failed(&c.b) { return {}, db_final_error(&c.b) }
	d.root = root_idx
	compile_wildcard_globals(&c)
	if db_failed(&c.b) { return {}, db_final_error(&c.b) }
	compile_xsd_type_registry(&c)
	if db_failed(&c.b) { return {}, db_final_error(&c.b) }
	db_finish_xml_ext(&c.b, d.uri)
	if db_failed(&c.b) { return {}, db_final_error(&c.b) }

	if meta != nil {
		rc := count_root_candidates(&c)
		if db_failed(&c.b) { return {}, db_final_error(&c.b) }
		if !populate_schema_meta(schema.target_namespace, root_el_name, rc, c.meta_attrs[:], allocator, meta) {
			return {}, make_error(.No_Memory, "out of memory", allocator)
		}
	}
	rules.description_set_allocator(&d, sess.backing)
	ok = true
	return d, {}
}

@(private)
Xsd_Compiler :: struct {
	b:                  Desc_Builder,
	doc:                ^tape.Document,
	schema:             ^Xsd_Schema,
	opts:               Compile_Options,
	ct_nodes:           []rules.Node_Index,
	st_nodes:           []rules.Node_Index,
	el_nodes:           []rules.Node_Index,
	attr_st_nodes:      []rules.Node_Index,
	elem_st_nodes:      []rules.Node_Index,
	ct_done:            []bool,
	el_done:            []bool,
	active_simple:      []bool,
	active_extend:      []bool,
	active_group:       []bool,
	active_attr_group:  []bool,
	meta_attrs:         [dynamic]Attr_Meta,
	attr_builtin_nodes: [Builtin_Type]rules.Node_Index,
	elem_builtin_nodes: [Builtin_Type]rules.Node_Index,
	used_elem_bt:       [Builtin_Type]bool,
	any_type_elem_node: rules.Node_Index,
	attr_mode:          Attribute_Mode,
	assert_format:      bool,
	collect_meta:       bool,
}

@(private)
to_rules_block_flags :: proc "contextless" (f: Xsd_Deriv_Flags) -> rules.Xsd_Type_Flags {
	out: rules.Xsd_Type_Flags
	if .Extension in f { out += {.Block_Extension} }
	if .Restriction in f { out += {.Block_Restriction} }
	return out
}

@(private = "file")
eff_elem_block :: proc "contextless" (c: ^Xsd_Compiler, el: ^Xsd_Element) -> rules.Xsd_Type_Flags {
	blk := el.block if el.has_block else (c.schema.block_default & {.Extension, .Restriction, .Substitution})
	return to_rules_block_flags(blk)
}

@(private)
xc_fail :: proc(c: ^Xsd_Compiler, kind: Error_Kind, msg: string, node: tape.Node_Index, name := "") {
	if c.b.err.kind == .None {
		c.b.err = make_error_node(kind, msg, c.b.err_alloc, c.doc, node, name)
	}
}

@(private)
qname_is_xsd :: proc "contextless" (qn: Xsd_QName) -> bool { return qn.ns == XSD_NAMESPACE }

@(private)
qname_is_local :: proc "contextless" (c: ^Xsd_Compiler, qn: Xsd_QName) -> bool {
	return qn.ns == "" || qn.ns == c.schema.target_namespace
}

@(private = "file")
make_builtin_simple_result :: proc "contextless" (bt: Builtin_Type, assert_format: bool) -> Simple_Result {
	n := build_builtin_node(bt, assert_format)
	frac: Maybe(u64) = u64(0) if (.Integer in n.kinds && .Number not_in n.kinds) else nil
	return {node = n, frac_digits = frac, origin = bt, empty_capable = builtin_is_empty_capable(bt)}
}

// Resolves a local QName against a namespace-keyed or unresolved list.
@(private)
xc_resolve_local :: proc(
	c: ^Xsd_Compiler,
	qn: Xsd_QName,
	tbl: ^map[string]int,
	node: tape.Node_Index,
	ext_msg, missing_msg: string,
) -> (
	idx: int,
	ok: bool,
) {
	if !qname_is_local(c, qn) { xc_fail(c, .Unresolved_Ref, ext_msg, node, qn.local); return -1, false }
	if i, found := tbl^[qn.local]; found { return i, true }
	xc_fail(c, .Unresolved_Ref, missing_msg, node, qn.local)
	return -1, false
}

// Shared QName resolver for simple types (built-in XSD datatype or local `xs:simpleType`).
@(private)
xc_resolve_simple_qname :: proc(
	c: ^Xsd_Compiler,
	qn: Xsd_QName,
	node: tape.Node_Index,
	depth: int,
) -> (
	sr: Simple_Result,
	ok: bool,
) {
	if qname_is_xsd(qn) {
		bt := lookup_builtin_type(qn.local)
		if bt == .None { xc_fail(c, .Unresolved_Ref, "unknown built-in XSD datatype", node, qn.local); return {}, false }
		return make_builtin_simple_result(bt, c.assert_format), true
	}
	st_idx, found := xc_resolve_local(c, qn, &c.schema.simple_map, node, "type reference uses an external namespace", "unresolved XSD simpleType reference")
	if !found { return {}, false }
	if c.active_simple[st_idx] { xc_fail(c, .Cycle, "circular xs:simpleType reference", node, qn.local); return {}, false }
	c.active_simple[st_idx] = true
	sr = xc_build_simple_type(c, c.schema.simple_types[st_idx], depth + 1)
	c.active_simple[st_idx] = false
	return sr, !db_failed(&c.b)
}

@(private = "file")
Resolved_Type_Kind :: enum u8 {
	None,
	Builtin,
	Complex,
	Simple,
}

@(private = "file")
xc_resolve_type_qname :: proc(c: ^Xsd_Compiler, qn: Xsd_QName, node: tape.Node_Index) -> (kind: Resolved_Type_Kind, bt: Builtin_Type, idx: int) {
	if qname_is_xsd(qn) {
		bt = lookup_builtin_type(qn.local)
		if bt == .None { xc_fail(c, .Unresolved_Ref, "unknown built-in XSD datatype", node, qn.local); return .None, .None, -1 }
		return .Builtin, bt, -1
	}
	if !qname_is_local(c, qn) { xc_fail(c, .Unresolved_Ref, "type reference uses an external namespace", node, qn.local); return .None, .None, -1 }
	if ct_idx, ok := c.schema.complex_map[qn.local]; ok { return .Complex, .None, ct_idx }
	if st_idx, ok := c.schema.simple_map[qn.local]; ok { return .Simple, .None, st_idx }
	xc_fail(c, .Unresolved_Ref, "unresolved XSD type reference", node, qn.local)
	return .None, .None, -1
}

@(private = "file")
compile_xsd_root :: proc(c: ^Xsd_Compiler) -> (root_name: string, root_node: rules.Node_Index) {
	if c.opts.root_element == "" && c.opts.root_type != "" {
		if idx, ok := c.schema.complex_map[c.opts.root_type]; ok {
			n := xc_compile_global_complex(c, idx, 0)
			if !db_failed(&c.b) { db_add_root(&c.b, c.opts.root_type, n) }
			return c.opts.root_type, n
		}
		if idx, ok := c.schema.simple_map[c.opts.root_type]; ok {
			n := xc_compile_global_simple(c, idx, 0, .Elem)
			if !db_failed(&c.b) { db_add_root(&c.b, c.opts.root_type, n) }
			return c.opts.root_type, n
		}
		xc_fail(c, .No_Schema, "requested root_type not found in XSD schema", tape.ROOT, c.opts.root_type)
		return "", rules.NONE
	}
	el_idx := select_root_element(c)
	if el_idx < 0 || db_failed(&c.b) { return "", rules.NONE }
	el := c.schema.elements[el_idx]
	el_type_node := xc_compile_global_element(c, el_idx, 0)
	if db_failed(&c.b) { return "", rules.NONE }
	db_add_root(&c.b, el.name, el_type_node)
	if c.opts.unwrap_root { return el.name, el_type_node }
	return el.name, db_wrap_root(&c.b, el.name, el_type_node)
}

@(private = "file")
select_root_element :: proc(c: ^Xsd_Compiler) -> int {
	if c.opts.root_element != "" {
		if idx, ok := c.schema.elem_map[c.opts.root_element]; ok { return idx }
		xc_fail(c, .No_Schema, "requested root_element not found in XSD schema", tape.ROOT, c.opts.root_element)
		return -1
	}
	if len(c.schema.elements) == 0 { xc_fail(c, .No_Schema, "no global xs:element found in XSD schema", tape.ROOT); return -1 }
	if len(c.schema.elements) == 1 { return 0 }
	referenced := make([]bool, len(c.schema.elements), c.b.scratch)
	if referenced == nil { db_note_alloc_fail(&c.b); return -1 }
	for el in c.schema.elements {
		if el.inline_complex != nil { mark_referenced_in_particle(c, el.inline_complex.particle, referenced, 0) }
	}
	for ct in c.schema.complex_types { mark_referenced_in_particle(c, ct.particle, referenced, 0) }
	for g in c.schema.groups { mark_referenced_in_particle(c, g.particle, referenced, 0) }

	unref_idx, unref_count, first_non_abs := -1, 0, -1
	for el, i in c.schema.elements {
		if el.is_abstract { continue }
		if first_non_abs < 0 { first_non_abs = i }
		if !referenced[i] { unref_idx = i; unref_count += 1 }
	}
	if unref_count == 1 { return unref_idx }
	return first_non_abs if first_non_abs >= 0 else 0
}

@(private = "file")
count_root_candidates :: proc(c: ^Xsd_Compiler) -> int {
	if len(c.schema.elements) == 0 { return 0 }
	referenced := make([]bool, len(c.schema.elements), c.b.scratch)
	if referenced == nil { db_note_alloc_fail(&c.b); return 0 }
	for el in c.schema.elements {
		if el.inline_complex != nil { mark_referenced_in_particle(c, el.inline_complex.particle, referenced, 0) }
	}
	for ct in c.schema.complex_types { mark_referenced_in_particle(c, ct.particle, referenced, 0) }
	for g in c.schema.groups { mark_referenced_in_particle(c, g.particle, referenced, 0) }

	unref_count, non_abs_count := 0, 0
	for el, i in c.schema.elements {
		if el.is_abstract { continue }
		non_abs_count += 1
		if !referenced[i] { unref_count += 1 }
	}
	return unref_count if unref_count > 0 else non_abs_count
}

@(private = "file")
compile_wildcard_globals :: proc(c: ^Xsd_Compiler) {
	need_elems := false
	for cm in c.b.cm_buf[:c.b.cm_len] {
		for pt in cm.particles {
			if pt.is_any && (pt.wildcard.process == .Strict || pt.wildcard.process == .Lax) {
				need_elems = true
				break
			}
		}
		if need_elems { break }
	}
	if need_elems {
		for el, i in c.schema.elements {
			if el.is_abstract { continue }
			nid := xc_compile_global_element(c, i, 0)
			if db_failed(&c.b) { return }
			nm := db_keep(&c.b, el.name)
			if !db_push_slice(&c.b, &c.b.global_elem_buf, &c.b.global_elem_len, rules.Xml_Global_Decl{name = nm, node = nid}) { return }
		}
	}
	need_attrs := false
	for aw in c.b.attr_wc_buf[:c.b.attr_wc_len] {
		if aw.wildcard.process == .Strict || aw.wildcard.process == .Lax {
			need_attrs = true
			break
		}
	}
	if need_attrs {
		for ga in c.schema.global_attrs {
			nid := xc_compile_global_attr_node(c, ga, 0)
			if db_failed(&c.b) { return }
			nm := db_keep(&c.b, ga.name)
			if !db_push_slice(&c.b, &c.b.global_attr_buf, &c.b.global_attr_len, rules.Xml_Global_Decl{name = nm, node = nid}) { return }
		}
	}
}

@(private = "file")
mark_referenced_in_particle :: proc(c: ^Xsd_Compiler, p: ^Xsd_Particle, referenced: []bool, depth: int) {
	if p == nil || depth > c.b.max_depth { return }
	if p.kind == .Element && p.elem != nil {
		if p.elem.ref.local != "" && qname_is_local(c, p.elem.ref) {
			if idx, ok := c.schema.elem_map[p.elem.ref.local]; ok { referenced[idx] = true }
		} else if p.elem.inline_complex != nil {
			mark_referenced_in_particle(c, p.elem.inline_complex.particle, referenced, depth + 1)
		}
	}
	for i in 0 ..< len(p.children) {
		mark_referenced_in_particle(c, &p.children[i], referenced, depth + 1)
	}
}

@(private = "file")
xc_any_type_elem_node :: proc(c: ^Xsd_Compiler) -> rules.Node_Index {
	if c.any_type_elem_node != rules.NONE { return c.any_type_elem_node }
	nid := db_add_node(&c.b, rules.Node{
		kinds = rules.EVERY_KIND, array = -1, object = -1,
		xsd_type_flags = {.Any_Type}, xsd_builtin = u8(Builtin_Type.Any_Type),
	})
	c.any_type_elem_node = nid
	return nid
}

@(private = "file")
xc_elem_builtin :: proc(c: ^Xsd_Compiler, bt: Builtin_Type) -> rules.Node_Index {
	c.used_elem_bt[bt] = true
	if bt == .Any_Type { return xc_any_type_elem_node(c) }
	if c.attr_mode != .Xml_Facts { return db_builtin_node(&c.b, bt, c.assert_format) }
	if cached := c.elem_builtin_nodes[bt]; cached != rules.NONE { return cached }
	n := build_builtin_node(bt, c.assert_format)
	if oidx := db_closed_empty_attrs(&c.b); oidx >= 0 { n.attributes = oidx + 1 }
	nid := db_add_node(&c.b, n)
	c.elem_builtin_nodes[bt] = nid
	return nid
}

@(private = "file")
xc_compile_global_element :: proc(c: ^Xsd_Compiler, idx, depth: int) -> rules.Node_Index {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return rules.NONE }
	if existing := c.el_nodes[idx]; existing != rules.NONE {
		return existing if c.el_done[idx] else db_ref_node(&c.b, existing)
	}
	el := c.schema.elements[idx]
	slot := db_scalar(&c.b, rules.Node{kinds = rules.EVERY_KIND})
	if db_failed(&c.b) { return rules.NONE }
	c.el_nodes[idx] = slot
	db_name_node(&c.b, slot, el.name)
	xc_compile_element_into(c, el, slot, depth + 1)
	if !db_failed(&c.b) {
		c.b.d.nodes[slot].xsd_nillable = el.nillable
		c.b.d.nodes[slot].xsd_type_flags += eff_elem_block(c, el)
	}
	c.el_done[idx] = true
	return slot
}

@(private = "file")
xc_compile_local_element :: proc(c: ^Xsd_Compiler, el: ^Xsd_Element, depth: int) -> (name: string, node: rules.Node_Index) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return "", rules.NONE }
	if el.ref.local != "" {
		idx, ok := xc_resolve_local(c, el.ref, &c.schema.elem_map, el.node, "element ref refers to an external namespace", "unresolved xs:element ref")
		if !ok { return "", rules.NONE }
		return c.schema.elements[idx].name, xc_compile_global_element(c, idx, depth + 1)
	}

	eff_blk := eff_elem_block(c, el)
	if !el.nillable && !el.has_fixed && !el.has_default && eff_blk == {} && el.doc_text == "" && el.inline_complex == nil && el.inline_simple == nil {
		if el.type_ref.local == "" {
			c.used_elem_bt[.Any_Type] = true
			return el.name, xc_any_type_elem_node(c)
		}
		kind, bt, idx := xc_resolve_type_qname(c, el.type_ref, el.node)
		switch kind {
		case .None:    return "", rules.NONE
		case .Builtin: return el.name, xc_elem_builtin(c, bt)
		case .Complex:
			target := xc_compile_global_complex(c, idx, depth + 1)
			if db_failed(&c.b) { return "", rules.NONE }
			return el.name, target if c.ct_done[idx] else db_ref_node(&c.b, target)
		case .Simple:
			return el.name, xc_compile_global_simple(c, idx, depth + 1, .Elem)
		}
	}

	slot := db_scalar(&c.b, rules.Node{kinds = rules.EVERY_KIND})
	if db_failed(&c.b) { return "", rules.NONE }
	xc_compile_element_into(c, el, slot, depth + 1)
	return el.name, slot
}

@(private = "file")
xc_compile_element_into :: proc(c: ^Xsd_Compiler, el: ^Xsd_Element, target_slot: rules.Node_Index, depth: int) {
	if db_failed(&c.b) { return }
	switch {
	case el.inline_complex != nil:
		xc_compile_complex_body(c, el.inline_complex, el.name, el.nillable, el.doc_text, target_slot, depth + 1)
		if !db_failed(&c.b) { c.b.d.nodes[target_slot].xsd_builtin = 0 }
	case el.inline_simple != nil:
		sr := xc_build_simple_type(c, el.inline_simple, depth + 1)
		sr.node.xsd_builtin = 0
		if !db_failed(&c.b) { finalize_scalar_element(c, &sr, el, target_slot, false) }
	case el.type_ref.local != "":
		kind, bt, idx := xc_resolve_type_qname(c, el.type_ref, el.node)
		switch kind {
		case .None:
		case .Builtin:
			c.used_elem_bt[bt] = true
			sr := make_builtin_simple_result(bt, c.assert_format)
			finalize_scalar_element(c, &sr, el, target_slot, bt == .Any_Type)
		case .Complex:
			if target := xc_compile_global_complex(c, idx, depth + 1); !db_failed(&c.b) { fill_ref_element_slot(c, target_slot, target, el) }
		case .Simple:
			if target := xc_compile_global_simple(c, idx, depth + 1, .Elem); !db_failed(&c.b) { fill_ref_element_slot(c, target_slot, target, el) }
		}
	case:
		c.used_elem_bt[.Any_Type] = true
		sr := Simple_Result{node = {kinds = rules.EVERY_KIND, xsd_type_flags = {.Any_Type}, xsd_builtin = u8(Builtin_Type.Any_Type), array = -1, object = -1}}
		finalize_scalar_element(c, &sr, el, target_slot, true)
	}
	if !db_failed(&c.b) {
		c.b.d.nodes[target_slot].xsd_nillable = el.nillable
		c.b.d.nodes[target_slot].xsd_type_flags += eff_elem_block(c, el)
	}
}

@(private)
node_needs_nullable_wrapper :: proc "contextless" (n: ^rules.Node) -> bool {
	return n.has_enum || len(n.any_of) > 0 || len(n.all_of) > 0 || n.const_of != nil
}

@(private)
wrap_nullable_arm :: proc(c: ^Xsd_Compiler, target_slot: rules.Node_Index, arm0_node: rules.Node, null_attrs: i32 = 0) {
	arm0_n := arm0_node
	lifted_attrs := arm0_n.attributes
	arm0_n.attributes = 0
	arm0 := db_add_node(&c.b, arm0_n)
	arm1 := db_singleton(&c.b, .Null)
	eff_null_attrs := null_attrs if (lifted_attrs == 0 && null_attrs > 0) else i32(0)
	if eff_null_attrs > 0 || arm0_node.xsd_nillable {
		arm1 = db_scalar(&c.b, rules.Node{kinds = {.Null}, attributes = eff_null_attrs, xsd_nillable = arm0_node.xsd_nillable})
	}
	if db_failed(&c.b) { return }
	arms, aerr := make([]rules.Node_Index, 2, c.b.allocator)
	if aerr != nil { db_note_alloc_fail(&c.b); return }
	arms[0], arms[1] = arm0, arm1
	c.b.d.nodes[target_slot] = {
		kinds = rules.EVERY_KIND, array = -1, object = -1,
		attributes = lifted_attrs, any_of = arms,
		xsd_nillable = arm0_node.xsd_nillable,
		xsd_type_flags = arm0_node.xsd_type_flags,
		xsd_builtin = arm0_node.xsd_builtin,
	}
}

@(private)
xc_apply_default_fixed :: proc(
	c: ^Xsd_Compiler,
	has_default: bool, default_val: string,
	has_fixed: bool, fixed_val: string,
	type_node, dst_node: ^rules.Node,
	err_node: tape.Node_Index,
	def_msg, fix_msg: string,
) -> bool {
	if has_default {
		val, ok := parse_literal_for_node(c, default_val, type_node)
		if !ok {
			if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, def_msg, err_node, default_val) }
			return false
		}
		dst_node.default_of = val
	}
	if has_fixed {
		val, ok := parse_literal_for_node(c, fixed_val, type_node)
		if !ok {
			if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, fix_msg, err_node, fixed_val) }
			return false
		}
		dst_node.const_of = val
	}
	return !db_failed(&c.b)
}

@(private = "file")
finalize_scalar_element :: proc(c: ^Xsd_Compiler, sr: ^Simple_Result, el: ^Xsd_Element, target_slot: rules.Node_Index, is_any_type: bool) {
	n := &sr.node
	n.xsd_nillable = el.nillable
	if c.attr_mode == .Xml_Facts && !is_any_type && n.attributes == 0 {
		if oidx := db_closed_empty_attrs(&c.b); oidx >= 0 { n.attributes = oidx + 1 }
	}
	if el.doc_text != "" && n.description == "" { n.description = db_keep(&c.b, el.doc_text) }
	if !xc_apply_default_fixed(c, el.has_default, el.default_val, el.has_fixed, el.fixed_val, n, n, el.node, "default value does not match element type", "fixed value does not match element type") {
		rules.node_destroy_slices(n, c.b.allocator)
		return
	}
	if el.has_fixed {
		if el.nillable || (sr.empty_capable && el.fixed_val == "") {
			n.kinds -= {.Null}
			wrap_nullable_arm(c, target_slot, n^)
			return
		}
		if sr.empty_capable { n.kinds -= {.Null} }
	} else if el.nillable {
		if node_needs_nullable_wrapper(n) {
			wrap_nullable_arm(c, target_slot, n^)
			return
		}
		n.kinds += {.Null}
	}
	if db_failed(&c.b) { rules.node_destroy_slices(n, c.b.allocator); return }
	c.b.d.nodes[target_slot] = n^
}

@(private = "file")
fill_ref_element_slot :: proc(c: ^Xsd_Compiler, target_slot, ref_target: rules.Node_Index, el: ^Xsd_Element) {
	if db_failed(&c.b) { return }
	end_idx := ref_target
	if resolved, _ := rules.ref_end(c.b.d, ref_target); resolved != rules.NONE { end_idx = resolved }
	inner := rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = ref_target, xsd_nillable = el.nillable, description = db_keep(&c.b, el.doc_text)}
	if !xc_apply_default_fixed(c, el.has_default, el.default_val, el.has_fixed, el.fixed_val, &c.b.d.nodes[end_idx], &inner, el.node, "default value does not match element type", "fixed value does not match element type") {
		return
	}
	if el.nillable || (el.has_fixed && el.fixed_val == "" && .Null in c.b.d.nodes[end_idx].kinds) {
		wrap_nullable_arm(c, target_slot, inner, c.b.d.nodes[end_idx].attributes)
		return
	}
	c.b.d.nodes[target_slot] = inner
}

@(private)
xc_lower_particle :: proc(c: ^Xsd_Compiler, p: ^Xsd_Particle, depth: int) -> (out: Compiled_Particle, ok: bool) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return {}, false }
	switch p.kind {
	case .Any:
		return {kind = .Any, wildcard = p.wildcard, min_occ = p.min_occ, max_occ = p.max_occ}, true
	case .Element:
		nm, nid := xc_compile_local_element(c, p.elem, depth + 1)
		if db_failed(&c.b) { return {}, false }
		return {kind = .Elem, name = nm, node = nid, min_occ = p.min_occ, max_occ = p.max_occ}, true
	case .Group_Ref:
		gidx, found := xc_resolve_local(c, p.group_ref, &c.schema.group_map, p.node, "xs:group ref uses an external namespace", "unresolved xs:group ref")
		if !found { return {}, false }
		if c.active_group[gidx] { xc_fail(c, .Cycle, "circular xs:group reference", p.node, p.group_ref.local); return {}, false }
		g := c.schema.groups[gidx]
		if g.particle == nil { return {kind = .Seq, min_occ = p.min_occ, max_occ = p.max_occ}, true }
		c.active_group[gidx] = true
		sub, sok := xc_lower_particle(c, g.particle, depth + 1)
		c.active_group[gidx] = false
		if !sok { return {}, false }
		sub.min_occ = sat_mul(sub.min_occ, p.min_occ)
		sub.max_occ = sat_mul(sub.max_occ, p.max_occ)
		return sub, true
	case .Sequence, .Choice, .All:
		kids, kerr := make([]Compiled_Particle, len(p.children), c.b.scratch)
		if kerr != nil { db_note_alloc_fail(&c.b); return {}, false }
		for i in 0 ..< len(p.children) {
			sub, sok := xc_lower_particle(c, &p.children[i], depth + 1)
			if !sok { return {}, false }
			kids[i] = sub
		}
		pk: Particle_Kind = .Seq if p.kind == .Sequence else (.Choice if p.kind == .Choice else .All)
		return {kind = pk, min_occ = p.min_occ, max_occ = p.max_occ, children = kids}, true
	}
	return {}, false
}

@(private = "file")
compile_xsd_type_registry :: proc(c: ^Xsd_Compiler) {
	if db_failed(&c.b) { return }
	total_user := len(c.schema.complex_types) + len(c.schema.simple_types)
	name_to_idx := make(map[string]i32, max(8, total_user), c.b.scratch)
	bt_to_idx := make(map[u8]i32, 32, c.b.scratch)
	user_base_names := make([dynamic]string, 0, total_user, c.b.scratch)

	for ct, idx in c.schema.complex_types {
		nid := xc_compile_global_complex(c, idx, 0)
		if db_failed(&c.b) { return }
		deriv := rules.Xml_Deriv_Kind.Restriction
		base_bt := u8(0)
		base_name := ""
		if ct.derivation == .None {
			base_bt = u8(Builtin_Type.Any_Type)
		} else {
			if ct.derivation == .Complex_Extension || ct.derivation == .Simple_Extension {
				deriv = .Extension
			}
			if qname_is_xsd(ct.base) {
				base_bt = u8(lookup_builtin_type(ct.base.local))
			} else if ct.base.local != "" {
				base_name = ct.base.local
			}
		}
		ti := i32(c.b.type_len)
		nm := db_keep(&c.b, ct.name)
		if !db_push_slice(&c.b, &c.b.type_buf, &c.b.type_len, rules.Xml_Type_Decl{
			name         = nm,
			node         = nid,
			base_idx     = -1,
			base_builtin = base_bt,
			deriv        = deriv,
			flags        = c.b.d.nodes[nid].xsd_type_flags,
		}) { return }
		if !db_push(&c.b, &user_base_names, base_name) { return }
		if _, merr := map_insert(&name_to_idx, ct.name, ti); merr != nil { db_note_alloc_fail(&c.b); return }
	}

	for st, idx in c.schema.simple_types {
		nid := xc_compile_global_simple(c, idx, 0, .Elem)
		if db_failed(&c.b) { return }
		deriv := rules.Xml_Deriv_Kind.Restriction
		base_bt := u8(0)
		base_name := ""
		switch st.kind {
		case .Restriction:
			if st.base.local != "" {
				if qname_is_xsd(st.base) {
					base_bt = u8(lookup_builtin_type(st.base.local))
				} else {
					base_name = st.base.local
				}
			} else {
				base_bt = u8(Builtin_Type.Any_Simple_Type)
			}
		case .List, .Union:
			base_bt = u8(Builtin_Type.Any_Simple_Type)
			deriv = .None
		}
		ti := i32(c.b.type_len)
		nm := db_keep(&c.b, st.name)
		if !db_push_slice(&c.b, &c.b.type_buf, &c.b.type_len, rules.Xml_Type_Decl{
			name         = nm,
			node         = nid,
			base_idx     = -1,
			base_builtin = base_bt,
			deriv        = deriv,
			flags        = c.b.d.nodes[nid].xsd_type_flags,
		}) { return }
		if !db_push(&c.b, &user_base_names, base_name) { return }
		if _, merr := map_insert(&name_to_idx, st.name, ti); merr != nil { db_note_alloc_fail(&c.b); return }
	}

	// Mark every built-in subtype reachable via `xsi:type` from built-in element types used in this schema.
	changed := true
	for changed {
		changed = false
		for bt in Builtin_Type {
			if bt == .None || c.used_elem_bt[bt] { continue }
			if par, has_par := builtin_parent(bt); has_par && c.used_elem_bt[par] {
				c.used_elem_bt[bt] = true
				changed = true
			}
		}
	}
	for bt in Builtin_Type {
		if bt == .None || !c.used_elem_bt[bt] { continue }
		nid := xc_elem_builtin(c, bt)
		if db_failed(&c.b) { return }
		par, _ := builtin_parent(bt)
		flags := c.b.d.nodes[nid].xsd_type_flags
		deriv := rules.Xml_Deriv_Kind.Restriction if par != .None else .None
		if bname := builtin_xsd_name(bt); bname != "" {
			ti := i32(c.b.type_len)
			if !db_push_slice(&c.b, &c.b.type_buf, &c.b.type_len, rules.Xml_Type_Decl{
				name         = db_keep(&c.b, bname),
				node         = nid,
				base_idx     = -1,
				bt_id        = u8(bt),
				base_builtin = u8(par),
				deriv        = deriv,
				flags        = flags,
			}) { return }
			if _, merr := map_insert(&bt_to_idx, u8(bt), ti); merr != nil { db_note_alloc_fail(&c.b); return }
		}
		if bt == .Any_Simple_Type {
			if !db_push_slice(&c.b, &c.b.type_buf, &c.b.type_len, rules.Xml_Type_Decl{
				name         = db_keep(&c.b, "anyAtomicType"),
				node         = nid,
				base_idx     = -1,
				bt_id        = u8(bt),
				base_builtin = u8(par),
				deriv        = deriv,
				flags        = flags,
			}) { return }
		}
	}

	for i in 0 ..< c.b.type_len {
		td := &c.b.type_buf[i]
		if i < len(user_base_names) && user_base_names[i] != "" {
			if bi, found := name_to_idx[user_base_names[i]]; found { td.base_idx = bi }
		} else if td.base_builtin > 0 {
			if bi, found := bt_to_idx[td.base_builtin]; found { td.base_idx = bi }
		}
	}
}
