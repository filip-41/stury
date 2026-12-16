package xsd

import "stury:lib/schema/rules"

// Compiles DTD source bytes `src` (external `.dtd` or internal `<!DOCTYPE ... [...]>` subset) into a `rules.Description`.
// When `meta != nil`, populates `Schema_Meta` (root element name and declared `<!ATTLIST>` attributes),
// which the caller destroys with `schema_meta_destroy`.
@(require_results)
compile_dtd :: proc(
	src: []u8,
	opts := Compile_Options{},
	allocator := context.allocator,
	meta: ^Schema_Meta = nil,
) -> (
	desc: rules.Description,
	err: Error,
) {
	sess: Compile_Session
	if serr := session_begin(&sess, opts.budget, allocator); serr.kind != .None {
		return {}, serr
	}
	defer session_destroy(&sess)

	parsed, perr := parse_dtd(src, opts.budget, sess.scratch, allocator)
	if perr.kind != .None {
		if sess.budget_at != nil && sess.budget_at.refused {
			error_destroy(&perr)
			return {}, make_error(.Budget_Exceeded, "memory budget exceeded", allocator)
		}
		return {}, perr
	}

	non_pcdata := 0
	for el in parsed.elements {
		if el.kind != .Pcdata { non_pcdata += 1 }
	}
	att_elems := len(parsed.attlist_span)
	est_nodes := max(16, min(non_pcdata + len(parsed.all_attrs) + 16, 4096))
	est_objs := non_pcdata + att_elems + 4
	d, derr := session_init_desc(&sess, est_nodes, est_objs)
	if derr.kind != .None {
		return {}, derr
	}
	ok := false
	defer if !ok {
		rules.description_destroy(&d)
	}

	c := Dtd_Compiler{
		src          = src,
		schema       = &parsed,
		opts         = opts,
		attr_mode    = opts.attributes,
		collect_meta = meta != nil,
		elem_nodes   = make([]rules.Node_Index, len(parsed.elements), sess.scratch),
		elem_done    = make([]bool, len(parsed.elements), sess.scratch),
		pcdata_node  = rules.NONE,
	}
	if meta != nil {
		c.meta_attrs = make([dynamic]Attr_Meta, sess.scratch)
	}
	db_init(&c.b, &d, sess.out_alloc, allocator, sess.scratch, opts.budget, sess.budget_at, len(parsed.elements) + 32)
	if len(parsed.elements) > 0 && (c.elem_nodes == nil || c.elem_done == nil) {
		db_note_alloc_fail(&c.b)
		return {}, db_final_error(&c.b)
	}
	for &v in c.elem_nodes { v = rules.NONE }
	for &v in c.attr_kind_nodes { v = rules.NONE }

	root_idx := dc_select_root(&c)
	if root_idx < 0 || db_failed(&c.b) {
		return {}, db_final_error(&c.b)
	}
	root_el := parsed.elements[root_idx]
	root_el_node := dc_compile_element(&c, root_idx, 0)
	if db_failed(&c.b) {
		return {}, db_final_error(&c.b)
	}
	db_add_root(&c.b, root_el.name, root_el_node)
	d.root = root_el_node if opts.unwrap_root else db_wrap_root(&c.b, root_el.name, root_el_node)
	db_finish_xml_ext(&c.b, "")
	if db_failed(&c.b) {
		return {}, db_final_error(&c.b)
	}

	if meta != nil {
		if !populate_schema_meta("", root_el.name, 1, c.meta_attrs[:], allocator, meta) {
			return {}, make_error(.No_Memory, "out of memory", allocator)
		}
	}

	rules.description_set_allocator(&d, sess.backing)
	ok = true
	return d, {}
}

@(private = "file")
Dtd_Compiler :: struct {
	b:            Desc_Builder,
	src:          []u8,
	schema:       ^Dtd_Schema,
	opts:         Compile_Options,
	elem_nodes:   []rules.Node_Index,
	elem_done:    []bool,
	meta_attrs:      [dynamic]Attr_Meta,
	attr_kind_nodes: [Dtd_Attr_Kind]rules.Node_Index,
	pcdata_node:     rules.Node_Index,
	attr_mode:    Attribute_Mode,
	collect_meta: bool,
}

@(private = "file")
dc_fail :: proc(c: ^Dtd_Compiler, kind: Error_Kind, msg: string, off: u64, name := "") {
	if c.b.err.kind == .None {
		c.b.err = make_error(kind, msg, c.b.err_alloc, c.src, off, name)
	}
}

@(private = "file")
dc_select_root :: proc(c: ^Dtd_Compiler) -> int {
	if len(c.schema.elements) == 0 {
		dc_fail(c, .No_Schema, "no <!ELEMENT> declaration found in DTD", 0)
		return -1
	}
	want := c.opts.root_element if c.opts.root_element != "" else c.schema.doctype_root
	if want != "" {
		if idx, ok := c.schema.elem_map[want]; ok { return idx }
		dc_fail(c, .No_Schema, "requested root element not declared in DTD", 0, want)
		return -1
	}
	return 0
}

@(private = "file")
dc_pcdata_node :: proc(c: ^Dtd_Compiler) -> rules.Node_Index {
	if c.pcdata_node == rules.NONE {
		n := rules.Node{kinds = {.String, .Null}}
		if c.attr_mode == .Xml_Facts {
			if oidx := db_closed_empty_attrs(&c.b); oidx >= 0 { n.attributes = oidx + 1 }
		}
		c.pcdata_node = db_scalar(&c.b, n)
	}
	return c.pcdata_node
}

@(private = "file")
dc_compile_element :: proc(c: ^Dtd_Compiler, idx: int, depth: int) -> rules.Node_Index {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return rules.NONE }
	if existing := c.elem_nodes[idx]; existing != rules.NONE {
		return existing if c.elem_done[idx] else db_ref_node(&c.b, existing)
	}
	el := c.schema.elements[idx]
	extra_members := dc_compile_attrs(c, el.name)
	if db_failed(&c.b) { return rules.NONE }

	// Fast path: non-root unattributed `(#PCDATA)` elements share one cached `{.String, .Null}` scalar node.
	if el.kind == .Pcdata && len(extra_members) == 0 && depth > 0 {
		nid := dc_pcdata_node(c)
		c.elem_nodes[idx] = nid
		c.elem_done[idx] = true
		return nid
	}

	slot := db_scalar(&c.b, rules.Node{kinds = rules.EVERY_KIND})
	if db_failed(&c.b) { return rules.NONE }
	c.elem_nodes[idx] = slot
	db_name_node(&c.b, slot, el.name)

	obj_attrs := extra_members if c.attr_mode != .Xml_Facts else nil
	attr_ref := db_attr_object_ref(&c.b, extra_members, false) if c.attr_mode == .Xml_Facts else i32(0)
	if db_failed(&c.b) { return rules.NONE }

	switch el.kind {
	case .Empty:
		// `nillable = false`: bare `EMPTY` (or optional-only attrs) gets `{.Object, .Null}`; `#REQUIRED` attr gets `{.Object}` under projected modes.
		_ = build_content_object(&c.b, nil, false, false, obj_attrs, false, el.name, "", slot, c.attr_mode)

	case .Any:
		if len(obj_attrs) > 0 {
			has_req := false
			for em in obj_attrs {
				if em.required { has_req = true; break }
			}
			_ = build_content_object(&c.b, nil, !has_req, false, obj_attrs, true, el.name, "", slot, c.attr_mode)
		} else {
			c.b.d.nodes[slot] = {kinds = rules.EVERY_KIND, array = -1, object = -1, title = db_keep(&c.b, el.name)}
		}

	case .Pcdata:
		if len(obj_attrs) > 0 {
			text_idx := dc_pcdata_node(c)
			if db_failed(&c.b) { return rules.NONE }
			db_wrap_text_with_attrs(&c.b, text_idx, false, obj_attrs, false, false, el.name, "", slot)
		} else {
			c.b.d.nodes[slot] = {kinds = {.String, .Null}, array = -1, object = -1, title = db_keep(&c.b, el.name)}
		}

	case .Mixed:
		kids, kerr := make([]Compiled_Particle, len(el.mixed_names), c.b.scratch)
		if kerr != nil { db_note_alloc_fail(&c.b); return rules.NONE }
		for cname, i in el.mixed_names {
			cidx, found := c.schema.elem_map[cname]
			if !found {
				dc_fail(c, .Unresolved_Ref, "undeclared child element in DTD mixed content model", el.offset, cname)
				return rules.NONE
			}
			cn := dc_compile_element(c, cidx, depth + 1)
			if db_failed(&c.b) { return rules.NONE }
			kids[i] = {kind = .Elem, name = cname, node = cn, min_occ = 0, max_occ = UNBOUNDED}
		}
		root_cp := Compiled_Particle{kind = .All, min_occ = 1, max_occ = 1, children = kids}
		_ = build_content_object(&c.b, &root_cp, true, false, obj_attrs, false, el.name, "", slot, c.attr_mode)

	case .Children:
		if el.model != nil && !dc_resolve_particle(c, el.model, depth + 1) {
			return rules.NONE
		}
		_ = build_content_object(&c.b, el.model, false, false, obj_attrs, false, el.name, "", slot, c.attr_mode)
	}
	if c.attr_mode == .Xml_Facts && !db_failed(&c.b) {
		c.b.d.nodes[slot].attributes = attr_ref
	}
	c.elem_done[idx] = true
	return slot
}

// Resolves `.Elem` child `Node_Index`es directly in-place on `Compiled_Particle` trees built by `dtd_parse`.
@(private = "file")
dc_resolve_particle :: proc(c: ^Dtd_Compiler, p: ^Compiled_Particle, depth: int) -> bool {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return false }
	#partial switch p.kind {
	case .Elem:
		cidx, found := c.schema.elem_map[p.name]
		if !found {
			dc_fail(c, .Unresolved_Ref, "undeclared child element in DTD content model", p.offset, p.name)
			return false
		}
		p.node = dc_compile_element(c, cidx, depth + 1)
		return !db_failed(&c.b)
	case .Seq, .Choice:
		for i in 0 ..< len(p.children) {
			if !dc_resolve_particle(c, &p.children[i], depth + 1) { return false }
		}
		return true
	}
	return true
}

@(private = "file")
dtd_id_role :: proc "contextless" (kind: Dtd_Attr_Kind) -> rules.Xml_Id_Role {
	#partial switch kind {
	case .Id:     return .Id
	case .Idref:  return .Idref
	case .Idrefs: return .Idrefs
	}
	return .None
}

@(private = "file")
dc_compile_attrs :: proc(c: ^Dtd_Compiler, elem_name: string) -> []rules.Member {
	span, has := c.schema.attlist_span[elem_name]
	if !has { return nil }
	out := make([dynamic]rules.Member, 0, 4, c.b.scratch)
	for cur := span[0]; cur >= 0; cur = c.schema.all_attrs[cur].next {
		a := c.schema.all_attrs[cur]
		info := DTD_ATTR_INFO[a.kind]
		if c.collect_meta {
			_ = db_push(&c.b, &c.meta_attrs, Attr_Meta{
				element = elem_name, name = a.name, type_name = info.label, use = a.use,
				default_val = a.default_val, fixed_val = a.fixed_val,
				has_default = a.has_default, has_fixed = a.has_fixed,
			})
		}

		nid: rules.Node_Index
		id_role := dtd_id_role(a.kind)
		if !a.has_fixed && !a.has_default && a.kind != .Notation && a.kind != .Enumeration {
			nid = c.attr_kind_nodes[a.kind]
			if nid == rules.NONE {
				nid = db_scalar(&c.b, rules.Node{kinds = {.String}, xml_id_role = id_role, rules = {pattern = info.pattern}})
				if db_failed(&c.b) { return nil }
				c.attr_kind_nodes[a.kind] = nid
			}
		} else {
			n := rules.Node{kinds = {.String}, xml_id_role = id_role, array = -1, object = -1, rules = {pattern = info.pattern}}
			if (a.kind == .Notation || a.kind == .Enumeration) && len(a.enum_values) > 0 {
				vals, verr := make([]rules.Value, len(a.enum_values), c.b.allocator)
				if verr != nil { db_note_alloc_fail(&c.b); return nil }
				for ev, k in a.enum_values {
					vals[k] = rules.Value(db_keep(&c.b, ev))
				}
				if db_failed(&c.b) { delete(vals, c.b.allocator); return nil }
				n.enum_of = vals
				n.has_enum = true
			}
			if a.has_fixed { n.const_of = rules.Value(db_keep(&c.b, a.fixed_val)) }
			if a.has_default { n.default_of = rules.Value(db_keep(&c.b, a.default_val)) }
			nid = db_add_node(&c.b, n)
			if db_failed(&c.b) { return nil }
		}
		prop_name := db_attr_prop_name(&c.b, c.attr_mode, a.name)
		if !db_push(&c.b, &out, rules.Member{name = prop_name, node = nid, required = a.use == .Required}) {
			return nil
		}
	}
	return out[:]
}
