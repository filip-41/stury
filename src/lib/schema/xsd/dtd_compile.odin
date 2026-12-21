package xsd

import "stury:lib/schema/rules"

// Compiles DTD source bytes `src` (external `.dtd` or internal `<!DOCTYPE ... [...]>` subset) into a `rules.Description`.
@(require_results)
compile_dtd :: proc(
	src: []u8,
	opts := Compile_Options{},
	allocator := context.allocator,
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

	non_pcdata, est_nodes := 0, 16
	for el in parsed.elements {
		if el.kind != .Pcdata { non_pcdata += 1 }
		if el.kind != .Pcdata || el.name in parsed.attlist_span { est_nodes += 1 }
	}
	for a in parsed.all_attrs {
		if a.has_fixed || a.has_default || a.kind == .Notation || a.kind == .Enumeration { est_nodes += 1 }
	}
	est_objs := non_pcdata + len(parsed.attlist_span) + 4
	d, derr := session_init_desc(&sess, est_nodes, est_objs)
	if derr.kind != .None {
		return {}, derr
	}
	ok := false
	defer if !ok {
		rules.description_destroy(&d)
	}

	c := Dtd_Compiler{
		src         = src,
		schema      = &parsed,
		elem_nodes  = make([]rules.Node_Index, len(parsed.elements), sess.scratch),
		elem_done   = make([]bool, len(parsed.elements), sess.scratch),
		pcdata_node = rules.NONE,
	}
	db_init(&c.b, &d, sess.out_alloc, allocator, sess.scratch, opts.budget, sess.budget_at, len(parsed.elements) + 32)
	if len(parsed.elements) > 0 && (c.elem_nodes == nil || c.elem_done == nil) {
		db_note_alloc_fail(&c.b)
		return {}, db_final_error(&c.b)
	}
	for &v in c.elem_nodes { v = rules.NONE }
	for &v in c.attr_kind_nodes { v = rules.NONE }

	root_idx, rc := dc_select_root(&c)
	if root_idx < 0 || db_failed(&c.b) {
		return {}, db_final_error(&c.b)
	}
	root_el := parsed.elements[root_idx]
	root_el_node := dc_compile_element(&c, root_idx, 0)
	if db_failed(&c.b) {
		return {}, db_final_error(&c.b)
	}
	db_add_root(&c.b, root_el.name, root_el_node)
	d.root = db_wrap_root(&c.b, root_el.name, root_el_node)
	db_finish_xml_ext(&c.b, "", root_el.name, rc)
	if db_failed(&c.b) {
		return {}, db_final_error(&c.b)
	}

	rules.description_set_allocator(&d, sess.backing)
	ok = true
	return d, {}
}

@(private = "file")
Dtd_Compiler :: struct {
	b:               Desc_Builder,
	src:             []u8,
	schema:          ^Dtd_Schema,
	elem_nodes:      []rules.Node_Index,
	elem_done:       []bool,
	attr_kind_nodes: [Dtd_Attr_Kind]rules.Node_Index,
	pcdata_node:     rules.Node_Index,
}

@(private = "file")
dc_fail :: proc(c: ^Dtd_Compiler, kind: Error_Kind, msg: string, off: u64, name := "") {
	if c.b.err.kind == .None {
		c.b.err = make_error(kind, msg, c.b.err_alloc, c.src, off, name)
	}
}

@(private = "file")
dc_mark_referenced :: proc(c: ^Dtd_Compiler, p: ^Compiled_Particle, referenced: []bool, self_idx, depth: int) {
	if p == nil { return }
	#partial switch p.kind {
	case .Elem:
		if cidx, ok := c.schema.elem_map[p.name]; ok && cidx != self_idx { referenced[cidx] = true }
	case .Seq, .Choice:
		if !db_check_depth(&c.b, depth) { return }
		for i in 0 ..< len(p.children) {
			kid := &p.children[i]
			if kid.kind == .Elem {
				if cidx, ok := c.schema.elem_map[kid.name]; ok && cidx != self_idx { referenced[cidx] = true }
			} else {
				dc_mark_referenced(c, kid, referenced, self_idx, depth + 1)
			}
		}
	}
}

@(private = "file")
dc_select_root :: proc(c: ^Dtd_Compiler) -> (idx, candidates: int) {
	if len(c.schema.elements) == 0 {
		dc_fail(c, .No_Schema, "no <!ELEMENT> declaration found in DTD", 0)
		return -1, 0
	}
	if want := c.schema.doctype_root; want != "" {
		if i, ok := c.schema.elem_map[want]; ok { return i, 1 }
		dc_fail(c, .No_Schema, "requested root element not declared in DTD", 0, want)
		return -1, 0
	}
	if len(c.schema.elements) == 1 { return 0, 1 }
	referenced := make([]bool, len(c.schema.elements), c.b.scratch)
	if referenced == nil { db_note_alloc_fail(&c.b); return -1, 0 }
	for el, i in c.schema.elements {
		for cname in el.mixed_names {
			if cidx, ok := c.schema.elem_map[cname]; ok && cidx != i { referenced[cidx] = true }
		}
		if el.model != nil { dc_mark_referenced(c, el.model, referenced, i, 0) }
	}
	if db_failed(&c.b) { return -1, 0 }
	unref_idx, unref_count := -1, 0
	for ref, i in referenced {
		if !ref { unref_idx = i; unref_count += 1 }
	}
	if unref_count == 1 { return unref_idx, 1 }
	return 0, unref_count if unref_count > 1 else len(c.schema.elements)
}

@(private = "file")
dc_pcdata_node :: proc(c: ^Dtd_Compiler) -> rules.Node_Index {
	if c.pcdata_node == rules.NONE {
		n := rules.Node{kinds = {.String, .Null}}
		if oidx := db_closed_empty_attrs(&c.b); oidx >= 0 { n.attributes = oidx + 1 }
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

	attr_ref := db_attr_object_ref(&c.b, extra_members, false)
	if db_failed(&c.b) { return rules.NONE }

	switch el.kind {
	case .Empty:
		_ = build_content_object(&c.b, nil, false, false, el.name, "", slot)

	case .Any:
		c.b.d.nodes[slot] = {kinds = rules.EVERY_KIND, array = -1, object = -1, title = c.b.d.names[slot]}

	case .Pcdata:
		c.b.d.nodes[slot] = {kinds = {.String, .Null}, array = -1, object = -1, title = c.b.d.names[slot]}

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
		_ = build_content_object(&c.b, &root_cp, true, false, el.name, "", slot)

	case .Children:
		if el.model != nil && !dc_resolve_particle(c, el.model, depth, 0) {
			return rules.NONE
		}
		_ = build_content_object(&c.b, el.model, false, false, el.name, "", slot)
	}
	if !db_failed(&c.b) {
		c.b.d.nodes[slot].attributes = attr_ref
	}
	c.elem_done[idx] = true
	return slot
}

// Resolves `.Elem` child `Node_Index`es directly in-place on `Compiled_Particle` trees built by `dtd_parse`.
@(private = "file")
dc_resolve_particle :: proc(c: ^Dtd_Compiler, p: ^Compiled_Particle, elem_depth, group_depth: int) -> bool {
	if !db_check_depth(&c.b, group_depth) || !db_charge_step(&c.b) { return false }
	#partial switch p.kind {
	case .Elem:
		cidx, found := c.schema.elem_map[p.name]
		if !found {
			dc_fail(c, .Unresolved_Ref, "undeclared child element in DTD content model", p.offset, p.name)
			return false
		}
		p.node = dc_compile_element(c, cidx, elem_depth + 1)
		return !db_failed(&c.b)
	case .Seq, .Choice:
		for i in 0 ..< len(p.children) {
			if !dc_resolve_particle(c, &p.children[i], elem_depth, group_depth + 1) { return false }
		}
		return true
	}
	return true
}

@(private = "file")
dc_compile_attrs :: proc(c: ^Dtd_Compiler, elem_name: string) -> []rules.Member {
	span, has := c.schema.attlist_span[elem_name]
	if !has { return nil }
	out := make([dynamic]rules.Member, 0, 4, c.b.scratch)
	for cur := span[0]; cur >= 0; cur = c.schema.all_attrs[cur].next {
		a := c.schema.all_attrs[cur]
		if a.kind == .Id && (a.has_default || a.has_fixed) {
			dc_fail(c, .Syntax, "ID attribute cannot have a default or #FIXED value", 0, a.name)
			return nil
		}
		if a.kind == .Notation {
			for ev in a.enum_values {
				if ev not_in c.schema.notations {
					dc_fail(c, .Unresolved_Ref, "undeclared notation in NOTATION attribute", 0, ev)
					return nil
				}
			}
		}
		if (a.has_default && !dp_valid_attr_value(c.schema, a, a.default_val)) ||
			(a.has_fixed && !dp_valid_attr_value(c.schema, a, a.fixed_val)) {
			dc_fail(c, .Syntax, "invalid default or #FIXED value for DTD attribute type", 0, a.name)
			return nil
		}
		info := DTD_ATTR_INFO[a.kind]
		nid: rules.Node_Index
		if !a.has_fixed && !a.has_default && a.kind != .Notation && a.kind != .Enumeration {
			nid = c.attr_kind_nodes[a.kind]
			if nid == rules.NONE {
				nid = db_scalar(&c.b, rules.Node{kinds = {.String}, xml_id_role = info.id_role, rules = {pattern = info.pattern}})
				if db_failed(&c.b) { return nil }
				c.attr_kind_nodes[a.kind] = nid
			}
		} else {
			n := rules.Node{kinds = {.String}, xml_id_role = info.id_role, array = -1, object = -1, rules = {pattern = info.pattern}}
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
		prop_name := db_keep(&c.b, a.name)
		if !db_push(&c.b, &out, rules.Member{name = prop_name, node = nid, required = a.required}) {
			return nil
		}
	}
	return out[:]
}
