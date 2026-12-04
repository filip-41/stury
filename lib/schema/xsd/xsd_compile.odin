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
	d, derr := session_init_desc(&sess, est_nodes)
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
	db_init(&c.b, &d, sess.out_alloc, allocator, sess.scratch, opts.budget, sess.budget_at)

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

	if schema.target_namespace != "" {
		d.uri = db_keep(&c.b, schema.target_namespace)
		d.ext = rules.Xml_Schema_Ext{target_namespace = d.uri}
	}
	root_el_name, root_idx := compile_xsd_root(&c)
	if db_failed(&c.b) { return {}, db_final_error(&c.b) }
	d.root = root_idx

	if meta != nil {
		if !populate_schema_meta(schema.target_namespace, root_el_name, c.meta_attrs[:], allocator, meta) {
			return {}, make_error(.No_Memory, "out of memory", allocator)
		}
	}
	session_finish_desc(&sess, &d)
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
	attr_mode:          Attribute_Mode,
	assert_format:      bool,
	collect_meta:       bool,
}

@(private)
xc_fail :: proc(c: ^Xsd_Compiler, kind: Error_Kind, msg: string, node: tape.Node_Index, name := "") {
	if c.b.err.kind == .None {
		c.b.err = make_error_node(kind, msg, c.b.err_alloc, c.doc, node, name)
	}
}

@(private)
qname_is_xsd :: proc "contextless" (qn: Xsd_QName) -> bool { return qn.ns == XSD_NAMESPACE }

@(private = "file")
qname_is_local :: proc "contextless" (c: ^Xsd_Compiler, qn: Xsd_QName) -> bool {
	return qn.ns == "" || qn.ns == c.schema.target_namespace
}

@(private = "file")
make_builtin_simple_result :: proc "contextless" (bt: Builtin_Type, assert_format: bool) -> Simple_Result {
	n := build_builtin_node(bt, assert_format)
	frac: Maybe(u64) = u64(0) if (.Integer in n.kinds && .Number not_in n.kinds) else nil
	return {node = n, frac_digits = frac, origin = bt, empty_capable = builtin_is_empty_capable(bt)}
}

// Shared local QName lookup helper (eliminates repeated namespace/unresolved ladders).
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
			n := xc_elem_global_simple(c, idx, 0)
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

	if !el.nillable && !el.has_fixed && !el.has_default && el.doc_text == "" && el.inline_complex == nil && el.inline_simple == nil {
		if el.type_ref.local == "" { return el.name, db_singleton(&c.b, .Any) }
		kind, bt, idx := xc_resolve_type_qname(c, el.type_ref, el.node)
		switch kind {
		case .None:    return "", rules.NONE
		case .Builtin: return el.name, xc_elem_builtin(c, bt)
		case .Complex:
			target := xc_compile_global_complex(c, idx, depth + 1)
			if db_failed(&c.b) { return "", rules.NONE }
			return el.name, target if c.ct_done[idx] else db_ref_node(&c.b, target)
		case .Simple:
			return el.name, xc_elem_global_simple(c, idx, depth + 1)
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
	case el.inline_simple != nil:
		sr := xc_build_simple_type(c, el.inline_simple, depth + 1)
		if !db_failed(&c.b) { finalize_scalar_element(c, &sr, el, target_slot, false) }
	case el.type_ref.local != "":
		kind, bt, idx := xc_resolve_type_qname(c, el.type_ref, el.node)
		switch kind {
		case .None:
		case .Builtin:
			sr := make_builtin_simple_result(bt, c.assert_format)
			finalize_scalar_element(c, &sr, el, target_slot, false)
		case .Complex:
			if target := xc_compile_global_complex(c, idx, depth + 1); !db_failed(&c.b) { fill_ref_element_slot(c, target_slot, target, el) }
		case .Simple:
			if target := xc_elem_global_simple(c, idx, depth + 1); !db_failed(&c.b) { fill_ref_element_slot(c, target_slot, target, el) }
		}
	case:
		sr := Simple_Result{node = {kinds = rules.EVERY_KIND, array = -1, object = -1}}
		finalize_scalar_element(c, &sr, el, target_slot, true)
	}
}

@(private = "file")
node_needs_nullable_wrapper :: proc "contextless" (n: ^rules.Node) -> bool {
	return n.has_enum || len(n.any_of) > 0 || len(n.all_of) > 0 || n.const_of != nil
}

@(private = "file")
wrap_nullable_arm :: proc(c: ^Xsd_Compiler, target_slot: rules.Node_Index, arm0_node: rules.Node, null_attrs: i32 = 0) {
	arm0_n := arm0_node
	lifted_attrs := arm0_n.attributes
	arm0_n.attributes = 0
	arm0 := db_add_node(&c.b, arm0_n)
	arm1 := db_singleton(&c.b, .Null)
	if lifted_attrs == 0 && null_attrs > 0 {
		arm1 = db_scalar(&c.b, rules.Node{kinds = {.Null}, attributes = null_attrs})
	}
	if db_failed(&c.b) { return }
	arms, aerr := make([]rules.Node_Index, 2, c.b.allocator)
	if aerr != nil { db_note_alloc_fail(&c.b); return }
	arms[0], arms[1] = arm0, arm1
	c.b.d.nodes[target_slot] = {kinds = rules.EVERY_KIND, array = -1, object = -1, attributes = lifted_attrs, any_of = arms}
}

@(private = "file")
finalize_scalar_element :: proc(c: ^Xsd_Compiler, sr: ^Simple_Result, el: ^Xsd_Element, target_slot: rules.Node_Index, is_any_type: bool) {
	n := &sr.node
	if c.attr_mode == .Xml_Facts && !is_any_type && n.attributes == 0 {
		oidx := db_closed_empty_attrs(&c.b)
		if oidx >= 0 { n.attributes = oidx + 1 }
	}
	if el.doc_text != "" && n.description == "" { n.description = db_keep(&c.b, el.doc_text) }
	if el.has_default {
		val, vok := parse_literal_for_node(c, el.default_val, n)
		if !vok {
			if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, "default value does not match element type", el.node, el.default_val) }
			rules.node_destroy_slices(n, c.b.allocator)
			return
		}
		n.default_of = val
	}
	if el.has_fixed {
		val, vok := parse_literal_for_node(c, el.fixed_val, n)
		if !vok {
			if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, "fixed value does not match element type", el.node, el.fixed_val) }
			rules.node_destroy_slices(n, c.b.allocator)
			return
		}
		if el.nillable || (sr.empty_capable && el.fixed_val == "") {
			n.kinds -= {.Null}
			n.const_of = val
			wrap_nullable_arm(c, target_slot, n^)
			return
		}
		if sr.empty_capable { n.kinds -= {.Null} }
		n.const_of = val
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
	inner := rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, ref = ref_target, description = db_keep(&c.b, el.doc_text)}
	if el.has_default {
		val, vok := parse_literal_for_node(c, el.default_val, &c.b.d.nodes[end_idx])
		if !vok {
			if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, "default value does not match element type", el.node, el.default_val) }
			return
		}
		inner.default_of = val
	}
	has_fixed_val := false
	if el.has_fixed {
		val, vok := parse_literal_for_node(c, el.fixed_val, &c.b.d.nodes[end_idx])
		if !vok {
			if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, "fixed value does not match element type", el.node, el.fixed_val) }
			return
		}
		inner.const_of, has_fixed_val = val, true
	}
	if db_failed(&c.b) { return }
	if el.nillable || (has_fixed_val && el.fixed_val == "" && .Null in c.b.d.nodes[end_idx].kinds) {
		wrap_nullable_arm(c, target_slot, inner, c.b.d.nodes[end_idx].attributes)
		return
	}
	c.b.d.nodes[target_slot] = inner
}

@(private = "file")
xc_compile_global_complex :: proc(c: ^Xsd_Compiler, idx, depth: int) -> rules.Node_Index {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return rules.NONE }
	if existing := c.ct_nodes[idx]; existing != rules.NONE { return existing }
	ct := c.schema.complex_types[idx]
	slot := db_scalar(&c.b, rules.Node{kinds = rules.EVERY_KIND})
	if db_failed(&c.b) { return rules.NONE }
	c.ct_nodes[idx] = slot
	db_name_node(&c.b, slot, ct.name)
	xc_compile_complex_body(c, ct, ct.name, false, ct.doc_text, slot, depth + 1)
	c.ct_done[idx] = true
	return slot
}

@(private = "file")
Attr_Bag :: struct {
	list:  [dynamic]Xsd_Attr,
	index: map[string]int, // populated lazily when `len(list) > 8`
}

@(private = "file")
Flattened_Complex :: struct {
	particles:    [dynamic]^Xsd_Particle,
	attrs:        Attr_Bag,
	mixed:        bool,
	open_content: bool,
	any_attr:     bool,
}

@(private = "file")
merge_attr_into :: proc(c: ^Xsd_Compiler, bag: ^Attr_Bag, a: Xsd_Attr) {
	apply_override :: proc(existing: ^Xsd_Attr, a: Xsd_Attr) {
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

	if bag.index.allocator.procedure != nil {
		if idx, found := bag.index[a.name]; found { apply_override(&bag.list[idx], a); return }
		idx := len(bag.list)
		if db_push(&c.b, &bag.list, a) {
			if _, merr := map_insert(&bag.index, a.name, idx); merr != nil { db_note_alloc_fail(&c.b) }
		}
		return
	}
	for &existing in bag.list {
		if existing.name == a.name { apply_override(&existing, a); return }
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
xc_flatten_complex :: proc(c: ^Xsd_Compiler, ct: ^Xsd_Complex_Type, out: ^Flattened_Complex, depth: int) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return }
	if ct.derivation == .Complex_Extension || ct.derivation == .Complex_Restriction {
		if !(qname_is_xsd(ct.base) && ct.base.local == "anyType") {
			base_idx, ok := xc_resolve_local(c, ct.base, &c.schema.complex_map, ct.node, "xs:complexContent base uses an external namespace", "unresolved xs:complexContent base type")
			if !ok { return }
			if c.active_extend[base_idx] { xc_fail(c, .Cycle, "circular xs:complexContent inheritance", ct.node, ct.base.local); return }
			c.active_extend[base_idx] = true
			defer c.active_extend[base_idx] = false
			base_ct := c.schema.complex_types[base_idx]
			if ct.derivation == .Complex_Extension {
				xc_flatten_complex(c, base_ct, out, depth + 1)
			} else {
				base_flat := Flattened_Complex{
					particles = make([dynamic]^Xsd_Particle, c.b.scratch),
					attrs     = {list = make([dynamic]Xsd_Attr, c.b.scratch)},
				}
				xc_flatten_complex(c, base_ct, &base_flat, depth + 1)
				if !db_failed(&c.b) {
					for ba in base_flat.attrs.list { merge_attr_into(c, &out.attrs, ba) }
				}
			}
			if db_failed(&c.b) { return }
		}
	}
	if ct.mixed { out.mixed = true }
	if ct.open_content { out.open_content = true }
	if ct.any_attr { out.any_attr = true }
	if ct.particle != nil { _ = db_push(&c.b, &out.particles, ct.particle) }
	xc_collect_attrs(c, ct.attrs, ct.attr_group_refs, &out.attrs, &out.any_attr, depth + 1)
}

@(private = "file")
xc_collect_attrs :: proc(
	c: ^Xsd_Compiler,
	attrs: []Xsd_Attr,
	ag_refs: []Xsd_QName,
	out: ^Attr_Bag,
	any_attr: ^bool,
	depth: int,
) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return }
	for a in attrs {
		resolved := a
		if a.ref.local != "" {
			gidx, ok := xc_resolve_local(c, a.ref, &c.schema.global_attr_map, a.node, "xs:attribute ref uses an external namespace", "unresolved xs:attribute ref")
			if !ok { return }
			g := c.schema.global_attrs[gidx]
			resolved.name, resolved.ref = g.name, {}
			if resolved.type_ref.local == "" && resolved.inline_type == nil { resolved.type_ref, resolved.inline_type = g.type_ref, g.inline_type }
			if !resolved.has_default && g.has_default { resolved.default_val, resolved.has_default = g.default_val, true }
			if !resolved.has_fixed && g.has_fixed { resolved.fixed_val, resolved.has_fixed = g.fixed_val, true }
		}
		merge_attr_into(c, out, resolved)
		if db_failed(&c.b) { return }
	}
	for ag_ref in ag_refs {
		ag_idx, ok := xc_resolve_local(c, ag_ref, &c.schema.attr_group_map, tape.ROOT, "xs:attributeGroup ref uses an external namespace", "unresolved xs:attributeGroup ref")
		if !ok { return }
		if c.active_attr_group[ag_idx] { xc_fail(c, .Cycle, "circular xs:attributeGroup reference", c.schema.attr_groups[ag_idx].node, ag_ref.local); return }
		c.active_attr_group[ag_idx] = true
		ag := c.schema.attr_groups[ag_idx]
		if ag.any_attr { any_attr^ = true }
		xc_collect_attrs(c, ag.attrs, ag.attr_group_refs, out, any_attr, depth + 1)
		c.active_attr_group[ag_idx] = false
		if db_failed(&c.b) { return }
	}
}

@(private = "file")
xc_compile_complex_body :: proc(
	c: ^Xsd_Compiler,
	ct: ^Xsd_Complex_Type,
	owner_name: string,
	nillable: bool,
	doc_text: string,
	target_slot: rules.Node_Index,
	depth: int,
) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return }
	if ct.derivation == .Simple_Extension || ct.derivation == .Simple_Restriction {
		xc_compile_simple_content(c, ct, owner_name, nillable, doc_text, target_slot, depth + 1)
		return
	}
	flat := Flattened_Complex{
		particles = make([dynamic]^Xsd_Particle, c.b.scratch),
		attrs     = {list = make([dynamic]Xsd_Attr, c.b.scratch)},
	}
	xc_flatten_complex(c, ct, &flat, depth + 1)
	if db_failed(&c.b) { return }
	extra_members := xc_compile_attrs(c, owner_name, flat.attrs.list[:], depth + 1)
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
	has_wc := flat.open_content || (flat.any_attr && c.attr_mode != .Xml_Facts)
	obj_attrs := extra_members if c.attr_mode != .Xml_Facts else nil
	_ = build_content_object(&c.b, &root_cp if has_root_cp else nil, flat.mixed, nillable, obj_attrs, has_wc, title, desc_txt, target_slot, c.attr_mode)
	if c.attr_mode == .Xml_Facts && !db_failed(&c.b) {
		c.b.d.nodes[target_slot].attributes = db_attr_object_ref(&c.b, extra_members, flat.any_attr)
	}
}

@(private = "file")
xc_apply_simple_derivation :: proc(
	c: ^Xsd_Compiler,
	ct: ^Xsd_Complex_Type,
	sr: ^Simple_Result,
	base_attrs: []Xsd_Attr,
	any_attr: ^bool,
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
	if ct.any_attr { any_attr^ = true }
	xc_collect_attrs(c, ct.attrs, ct.attr_group_refs, &attrs, any_attr, depth + 1)
	return attrs.list[:]
}

@(private = "file")
xc_compile_simple_content :: proc(
	c: ^Xsd_Compiler,
	ct: ^Xsd_Complex_Type,
	owner_name: string,
	nillable: bool,
	doc_text: string,
	target_slot: rules.Node_Index,
	depth: int,
) {
	sr, base_attrs, base_any_attr, ok := xc_resolve_simple_content_base(c, ct.base, ct.node, depth + 1)
	if !ok || db_failed(&c.b) { rules.node_destroy_slices(&sr.node, c.b.allocator); return }
	stored_base := false
	defer if !stored_base { rules.node_destroy_slices(&sr.node, c.b.allocator) }

	any_attr := base_any_attr
	merged_attrs := xc_apply_simple_derivation(c, ct, &sr, base_attrs, &any_attr, depth)
	if db_failed(&c.b) { return }
	extra_members := xc_compile_attrs(c, owner_name, merged_attrs, depth + 1)
	if db_failed(&c.b) { return }

	if c.attr_mode == .Xml_Facts || len(extra_members) == 0 {
		if c.attr_mode == .Xml_Facts {
			sr.node.attributes = db_attr_object_ref(&c.b, extra_members, any_attr)
		}
		if doc_text != "" && sr.node.description == "" { sr.node.description = db_keep(&c.b, doc_text) }
		if db_failed(&c.b) { return }
		if nillable && node_needs_nullable_wrapper(&sr.node) {
			wrap_nullable_arm(c, target_slot, sr.node)
			stored_base = true
			return
		}
		if nillable { sr.node.kinds += {.Null} }
		c.b.d.nodes[target_slot] = sr.node
		stored_base = true
		return
	}
	text_idx := db_add_node(&c.b, sr.node)
	stored_base = true
	if db_failed(&c.b) { return }
	title := ct.name if ct.name != "" else owner_name
	desc_txt := doc_text if doc_text != "" else ct.doc_text
	db_wrap_text_with_attrs(&c.b, text_idx, !sr.empty_capable, extra_members, any_attr, nillable, title, desc_txt, target_slot)
}

@(private = "file")
xc_resolve_simple_content_base :: proc(
	c: ^Xsd_Compiler,
	base: Xsd_QName,
	node: tape.Node_Index,
	depth: int,
) -> (
	sr: Simple_Result,
	attrs: []Xsd_Attr,
	any_attr: bool,
	ok: bool,
) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return {}, nil, false, false }
	if qname_is_xsd(base) { sr, ok = xc_resolve_simple_qname(c, base, node, depth); return sr, nil, false, ok }
	if !qname_is_local(c, base) { xc_fail(c, .Unresolved_Ref, "simpleContent base uses an external namespace", node, base.local); return {}, nil, false, false }
	if _, found := c.schema.simple_map[base.local]; found { sr, ok = xc_resolve_simple_qname(c, base, node, depth); return sr, nil, false, ok }
	if ct_idx, found := c.schema.complex_map[base.local]; found {
		if c.active_extend[ct_idx] { xc_fail(c, .Cycle, "circular xs:simpleContent inheritance", node, base.local); return {}, nil, false, false }
		c.active_extend[ct_idx] = true
		defer c.active_extend[ct_idx] = false
		bct := c.schema.complex_types[ct_idx]
		if bct.derivation != .Simple_Extension && bct.derivation != .Simple_Restriction {
			xc_fail(c, .Syntax, "xs:simpleContent base must be a simpleType or simpleContent complexType", node, base.local)
			return {}, nil, false, false
		}
		bsr, battrs, bany, bok := xc_resolve_simple_content_base(c, bct.base, bct.node, depth + 1)
		if !bok { rules.node_destroy_slices(&bsr.node, c.b.allocator); return {}, nil, false, false }
		success := false
		defer if !success { rules.node_destroy_slices(&bsr.node, c.b.allocator) }
		merged := xc_apply_simple_derivation(c, bct, &bsr, battrs, &bany, depth)
		if db_failed(&c.b) { return {}, nil, false, false }
		success = true
		return bsr, merged, bany, true
	}
	xc_fail(c, .Unresolved_Ref, "unresolved xs:simpleContent base type", node, base.local)
	return {}, nil, false, false
}

@(private = "file")
xc_apply_attr_literals :: proc(c: ^Xsd_Compiler, a: ^Xsd_Attr, n: ^rules.Node, store: bool) -> bool {
	if a.has_fixed {
		v, ok := parse_literal_for_node(c, a.fixed_val, n)
		if !ok {
			if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, "fixed value does not match attribute type", a.node, a.fixed_val) }
			return false
		}
		if store { n.const_of = v }
	}
	if a.has_default {
		v, ok := parse_literal_for_node(c, a.default_val, n)
		if !ok {
			if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, "default value does not match attribute type", a.node, a.default_val) }
			return false
		}
		if store { n.default_of = v }
	}
	return !db_failed(&c.b)
}

@(private = "file")
xc_push_attr_meta :: proc(c: ^Xsd_Compiler, owner, type_label: string, a: Xsd_Attr) {
	if c.collect_meta {
		_ = db_push(&c.b, &c.meta_attrs, Attr_Meta{
			element = owner, name = a.name, type_name = type_label, use = a.use,
			default_val = a.default_val, fixed_val = a.fixed_val,
			has_default = a.has_default, has_fixed = a.has_fixed,
		})
	}
}

@(private = "file")
xc_elem_builtin :: proc(c: ^Xsd_Compiler, bt: Builtin_Type) -> rules.Node_Index {
	if c.attr_mode != .Xml_Facts { return db_builtin_node(&c.b, bt, c.assert_format) }
	if cached := c.elem_builtin_nodes[bt]; cached != rules.NONE { return cached }
	n := build_builtin_node(bt, c.assert_format)
	oidx := db_closed_empty_attrs(&c.b)
	if oidx >= 0 { n.attributes = oidx + 1 }
	nid := db_add_node(&c.b, n)
	c.elem_builtin_nodes[bt] = nid
	return nid
}

@(private = "file")
xc_elem_global_simple :: proc(c: ^Xsd_Compiler, idx, depth: int) -> rules.Node_Index {
	if c.attr_mode != .Xml_Facts { return xc_compile_global_simple(c, idx, depth) }
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return rules.NONE }
	if existing := c.elem_st_nodes[idx]; existing != rules.NONE { return existing }
	if c.active_simple[idx] {
		xc_fail(c, .Cycle, "circular xs:simpleType definition", c.schema.simple_types[idx].node, c.schema.simple_types[idx].name)
		return rules.NONE
	}
	c.active_simple[idx] = true
	defer c.active_simple[idx] = false

	st := c.schema.simple_types[idx]
	sr := xc_build_simple_type(c, st, depth + 1)
	if db_failed(&c.b) { return rules.NONE }
	oidx := db_closed_empty_attrs(&c.b)
	if oidx >= 0 { sr.node.attributes = oidx + 1 }
	nid := db_add_node(&c.b, sr.node)
	if db_failed(&c.b) { return rules.NONE }
	c.elem_st_nodes[idx] = nid
	db_name_node(&c.b, nid, st.name)
	return nid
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

@(private = "file")
xc_compile_attrs :: proc(c: ^Xsd_Compiler, owner: string, attrs: []Xsd_Attr, depth: int) -> []rules.Member {
	if len(attrs) == 0 { return nil }
	out := make([dynamic]rules.Member, 0, len(attrs), c.b.scratch)

	for a in attrs {
		type_label := "simpleType" if a.inline_type != nil else (a.type_ref.local if a.type_ref.local != "" else "string")

		// Fast path: cache unmodified attribute built-ins & global simpleTypes across elements.
		if !a.has_fixed && !a.has_default && a.doc_text == "" && a.use != .Prohibited && a.inline_type == nil {
			nid := rules.NONE
			if a.type_ref.local == "" {
				nid = xc_cached_attr_builtin(c, .String)
			} else if qname_is_xsd(a.type_ref) {
				bt := lookup_builtin_type(a.type_ref.local)
				if bt == .None { xc_fail(c, .Unresolved_Ref, "unknown built-in XSD datatype on attribute", a.node, a.type_ref.local); return nil }
				nid = xc_cached_attr_builtin(c, bt)
			} else {
				st_idx, ok := xc_resolve_local(c, a.type_ref, &c.schema.simple_map, a.node, "xs:attribute type uses an external namespace", "unresolved simpleType on xs:attribute")
				if !ok { return nil }
				if cached := c.attr_st_nodes[st_idx]; cached != rules.NONE {
					nid = cached
				} else {
					if c.active_simple[st_idx] { xc_fail(c, .Cycle, "circular simpleType reference on xs:attribute", a.node, a.type_ref.local); return nil }
					c.active_simple[st_idx] = true
					sr := xc_build_simple_type(c, c.schema.simple_types[st_idx], depth + 1)
					c.active_simple[st_idx] = false
					if db_failed(&c.b) { rules.node_destroy_slices(&sr.node, c.b.allocator); return nil }
					sr.node.kinds -= {.Null}
					nid = db_add_node(&c.b, sr.node)
					c.attr_st_nodes[st_idx] = nid
				}
			}
			if db_failed(&c.b) { return nil }
			xc_push_attr_meta(c, owner, type_label, a)
			prop_name := db_attr_prop_name(&c.b, c.attr_mode, a.name)
			if db_failed(&c.b) || !db_push(&c.b, &out, rules.Member{name = prop_name, node = nid, required = a.use == .Required}) { return nil }
			continue
		}

		sr := Simple_Result{node = {kinds = {.String}, array = -1, object = -1}, origin = .String}
		if a.inline_type != nil {
			sr = xc_build_simple_type(c, a.inline_type, depth + 1)
		} else if a.type_ref.local != "" {
			ok: bool
			sr, ok = xc_resolve_simple_qname(c, a.type_ref, a.node, depth)
			if !ok { rules.node_destroy_slices(&sr.node, c.b.allocator); return nil }
		}
		if db_failed(&c.b) { rules.node_destroy_slices(&sr.node, c.b.allocator); return nil }
		sr.node.kinds -= {.Null}
		xc_push_attr_meta(c, owner, type_label, a)

		a_copy := a
		if !xc_apply_attr_literals(c, &a_copy, &sr.node, true) {
			rules.node_destroy_slices(&sr.node, c.b.allocator)
			return nil
		}
		if a.doc_text != "" && sr.node.description == "" { sr.node.description = db_keep(&c.b, a.doc_text) }

		prop_name := db_attr_prop_name(&c.b, c.attr_mode, a.name)
		nid: rules.Node_Index
		if a.use == .Prohibited {
			rules.node_destroy_slices(&sr.node, c.b.allocator)
			nid = db_singleton(&c.b, .False)
		} else {
			nid = db_add_node(&c.b, sr.node)
		}
		if db_failed(&c.b) || !db_push(&c.b, &out, rules.Member{name = prop_name, node = nid, required = a.use == .Required}) {
			return nil
		}
	}
	return out[:]
}

@(private = "file")
xc_lower_particle :: proc(c: ^Xsd_Compiler, p: ^Xsd_Particle, depth: int) -> (out: Compiled_Particle, ok: bool) {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return {}, false }
	switch p.kind {
	case .Any:
		return {kind = .Any, min_occ = p.min_occ, max_occ = p.max_occ}, true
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
