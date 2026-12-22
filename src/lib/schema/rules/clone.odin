// Deep cloning, grafting, and shallow table cloning for `rules.Description`.
package rules

import "base:runtime"
import "stury:lib/core/tape"

@(private = "file", require_results)
at_index :: proc "contextless" (i, by: Node_Index) -> Node_Index {
	return i if i == NONE else i + by
}

@(private = "file", require_results)
mat_index :: proc "contextless" (i: Maybe(Node_Index), by: Node_Index) -> Maybe(Node_Index) {
	x, has := i.?
	return at_index(x, by) if has else nil
}

@(private = "file", require_results)
rebase_indices :: proc(xs: []Node_Index, by: Node_Index, a: runtime.Allocator) -> (out: []Node_Index, err: runtime.Allocator_Error) {
	out = make_slice_checked(Node_Index, len(xs), a) or_return
	for x, i in xs { out[i] = at_index(x, by) }
	return out, nil
}

@(require_results)
keep_text :: proc(d: ^Description, s: string) -> (out: string, err: runtime.Allocator_Error) {
	if len(s) == 0 { return "", nil }
	cp, cerr := clone_str_checked(s, d.allocator)
	if cerr != nil { return "", cerr }
	if push_one(&d.texts, cp) != nil {
		delete(cp, d.allocator)
		return "", .Out_Of_Memory
	}
	return cp, nil
}

@(private = "file", require_results)
keep_text_if :: #force_inline proc(d: ^Description, s: string, own: bool) -> (string, runtime.Allocator_Error) {
	if !own { return s, nil }
	return keep_text(d, s)
}

@(private = "file", require_results)
clone_rules_into :: proc(d: ^Description, r: Rules, own: bool) -> (out: Rules, err: runtime.Allocator_Error) {
	out = r
	if !own { return out, nil }
	out.minimum = keep_text(d, r.minimum) or_return
	out.maximum = keep_text(d, r.maximum) or_return
	out.multiple_of = keep_text(d, r.multiple_of) or_return
	out.pattern = keep_text(d, r.pattern) or_return
	out.format = keep_text(d, r.format) or_return
	return out, nil
}

@(private = "file", require_results)
keep_value :: proc(d: ^Description, v: Value, own: bool, scratch: runtime.Allocator) -> (out: Value, err: runtime.Allocator_Error) {
	if !own { return v, nil }
	cv := clone_value(v, d.allocator, scratch) or_return
	if push_one(&d.owned_values, cv) != nil {
		value_destroy(&cv, d.allocator)
		return nil, .Out_Of_Memory
	}
	return cv, nil
}

@(private = "file", require_results)
keep_values :: proc(d: ^Description, xs: []Value, own: bool, scratch: runtime.Allocator) -> (out: []Value, err: runtime.Allocator_Error) {
	if len(xs) == 0 { return nil, nil }
	out = make_slice_checked(Value, len(xs), d.allocator) or_return
	defer if err != nil { delete(out, d.allocator) }
	for x, i in xs {
		out[i] = keep_value(d, x, own, scratch) or_return
	}
	return out, nil
}

@(private = "file", require_results)
graft_nodes :: proc(into, from: ^Description, nb: Node_Index, ab, ob: i32, own: bool, scratch: runtime.Allocator) -> runtime.Allocator_Error {
	a := into.allocator
	for n in from.nodes {
		x := n
		x.any_of, x.all_of, x.one_of = nil, nil, nil
		x.enum_of, x.examples = nil, nil
		x.array = n.array + ab if n.array >= 0 else -1
		x.object = n.object + ob if n.object >= 0 else -1
		x.attributes = n.attributes + ob if n.attributes > 0 else 0
		x.not = mat_index(n.not, nb)
		x.ref = mat_index(n.ref, nb)
		x.dynamic_ref = mat_index(n.dynamic_ref, nb)
		x.resource = at_index(n.resource, nb)
		x.cond = {mat_index(n.cond.test, nb), mat_index(n.cond.then, nb), mat_index(n.cond.other, nb)}
		x.unevaluated_items = mat_index(n.unevaluated_items, nb)
		x.unevaluated_properties = mat_index(n.unevaluated_properties, nb)

		pushed := false
		defer if !pushed { node_destroy_slices(&x, a) }
		x.any_of = rebase_indices(n.any_of, nb, a) or_return
		x.all_of = rebase_indices(n.all_of, nb, a) or_return
		x.one_of = rebase_indices(n.one_of, nb, a) or_return
		x.enum_of = keep_values(into, n.enum_of, own, scratch) or_return
		x.examples = keep_values(into, n.examples, own, scratch) or_return
		x.rules = clone_rules_into(into, n.rules, own) or_return
		x.description = keep_text_if(into, n.description, own) or_return
		x.title = keep_text_if(into, n.title, own) or_return
		x.content_encoding = keep_text_if(into, n.content_encoding, own) or_return
		x.content_media_type = keep_text_if(into, n.content_media_type, own) or_return
		if n.const_of != nil {
			x.const_of = keep_value(into, n.const_of, own, scratch) or_return
		}
		if n.default_of != nil {
			x.default_of = keep_value(into, n.default_of, own, scratch) or_return
		}
		push_one(&into.nodes, x) or_return
		pushed = true
	}
	return nil
}

@(private = "file", require_results)
graft_arrays :: proc(into, from: ^Description, nb: Node_Index, own: bool) -> runtime.Allocator_Error {
	a := into.allocator
	for arr in from.arrays {
		x := arr
		x.prefix, x.keys = nil, nil
		x.items = at_index(arr.items, nb)
		x.contains = mat_index(arr.contains, nb)

		pushed := false
		defer if !pushed {
			delete(x.prefix, a)
			for k in x.keys { delete(k.members, a) }
			delete(x.keys, a)
		}
		x.prefix = rebase_indices(arr.prefix, nb, a) or_return
		if len(arr.keys) > 0 {
			x.keys = make_slice_checked(Key_Constraint, len(arr.keys), a) or_return
			for k, i in arr.keys {
				x.keys[i].primary = k.primary
				if len(k.members) > 0 {
					ms := make_slice_checked(string, len(k.members), a) or_return
					x.keys[i].members = ms
					for nm, j in k.members {
						ms[j] = keep_text_if(into, nm, own) or_return
					}
				}
			}
		}
		push_one(&into.arrays, x) or_return
		pushed = true
	}
	return nil
}

@(private = "file", require_results)
graft_objects :: proc(into, from: ^Description, nb: Node_Index, own: bool) -> runtime.Allocator_Error {
	a := into.allocator
	for o in from.objects {
		x := o
		x.additional = at_index(o.additional, nb)
		x.keys = at_index(o.keys, nb)
		x.members, x.patterns, x.dependents = nil, nil, nil

		pushed := false
		defer if !pushed {
			delete(x.members, a)
			delete(x.patterns, a)
			for dep in x.dependents { delete(dep.required, a) }
			delete(x.dependents, a)
		}
		if len(o.members) > 0 {
			x.members = make_slice_checked(Member, len(o.members), a) or_return
			for m, i in o.members {
				x.members[i] = {
					name          = keep_text_if(into, m.name, own) or_return,
					node          = at_index(m.node, nb),
					required      = m.required,
					only_required = m.only_required,
					ns_qualified  = m.ns_qualified,
				}
			}
		}
		if len(o.patterns) > 0 {
			x.patterns = make_slice_checked(Pattern, len(o.patterns), a) or_return
			for p, i in o.patterns {
				x.patterns[i] = {
					expression = keep_text_if(into, p.expression, own) or_return,
					node       = at_index(p.node, nb),
				}
			}
		}
		if len(o.dependents) > 0 {
			x.dependents = make_slice_checked(Dependent, len(o.dependents), a) or_return
			for dep, i in o.dependents {
				x.dependents[i].node = mat_index(dep.node, nb)
				x.dependents[i].name = keep_text_if(into, dep.name, own) or_return
				if len(dep.required) > 0 {
					reqs := make_slice_checked(string, len(dep.required), a) or_return
					x.dependents[i].required = reqs
					for req, k in dep.required {
						reqs[k] = keep_text_if(into, req, own) or_return
					}
				}
			}
		}
		push_one(&into.objects, x) or_return
		pushed = true
	}
	return nil
}

@(private = "file", require_results)
clone_steps :: proc(into: ^Description, src_steps: []tape.Step, own: bool, a: runtime.Allocator) -> (out: []tape.Step, err: runtime.Allocator_Error) {
	if len(src_steps) == 0 { return nil, nil }
	out = make_slice_checked(tape.Step, len(src_steps), a) or_return
	defer if err != nil { delete(out, a) }
	for s, i in src_steps {
		if step, is_name := s.(tape.Name); is_name {
			nm := keep_text_if(into, string(step), own) or_return
			out[i] = tape.Name(nm)
		} else {
			out[i] = s
		}
	}
	return out, nil
}

// Clones an `Xml_Wildcard` into `a`, delegating string interning/cloning to `keep_str`.
@(require_results)
clone_xml_wildcard_with :: proc(
	a: runtime.Allocator,
	src: Xml_Wildcard,
	keep_ctx: rawptr,
	keep_str: proc(rawptr, string) -> (string, bool),
) -> (out: Xml_Wildcard, ok: bool) {
	out = src
	out.ns_list = nil
	if len(src.ns_list) == 0 { return out, true }
	list, merr := make_slice_checked(string, len(src.ns_list), a)
	if merr != nil { return {}, false }
	for s, i in src.ns_list {
		cp, cok := keep_str(keep_ctx, s)
		if !cok {
			delete(list, a)
			return {}, false
		}
		list[i] = cp
	}
	out.ns_list = list
	return out, true
}

// Clones a slice of `Xml_Particle` into `a`, delegating string interning/cloning to `keep_str`.
@(require_results)
clone_xml_particles_with :: proc(
	a: runtime.Allocator,
	src: []Xml_Particle,
	keep_ctx: rawptr,
	keep_str: proc(rawptr, string) -> (string, bool),
) -> (out: []Xml_Particle, ok: bool) {
	if len(src) == 0 { return nil, true }
	ps, merr := make_slice_checked(Xml_Particle, len(src), a)
	if merr != nil { return nil, false }
	built := 0
	defer if !ok {
		for prev in 0 ..< built { delete(ps[prev].wildcard.ns_list, a) }
		delete(ps, a)
	}
	for pt, j in src {
		ps[j] = pt
		ps[j].wildcard.ns_list = nil
		if !pt.is_any {
			nm, nok := keep_str(keep_ctx, pt.name)
			if !nok { return nil, false }
			ps[j].name = nm
		} else {
			wc, wok := clone_xml_wildcard_with(a, pt.wildcard, keep_ctx, keep_str)
			if !wok { return nil, false }
			ps[j].wildcard = wc
		}
		built += 1
	}
	return ps, true
}

@(private = "file", require_results)
keep_desc_str :: proc(ctx: rawptr, s: string) -> (string, bool) {
	c := (^struct{ d: ^Description, own: bool })(ctx)
	out, err := keep_text_if(c.d, s, c.own)
	return out, err == nil
}

@(private = "file", require_results)
clone_xml_wildcard :: proc(into: ^Description, src: Xml_Wildcard, own: bool, a: runtime.Allocator) -> (out: Xml_Wildcard, err: runtime.Allocator_Error) {
	ctx := struct{ d: ^Description, own: bool }{into, own}
	wc, ok := clone_xml_wildcard_with(a, src, &ctx, keep_desc_str)
	if !ok { return {}, .Out_Of_Memory }
	return wc, nil
}

@(private = "file", require_results)
grow_xml_slice :: proc($T: typeid, existing: []T, extra: int, a: runtime.Allocator) -> (res: []T, err: runtime.Allocator_Error) {
	res = make_slice_checked(T, len(existing) + extra, a) or_return
	if len(existing) > 0 { copy(res, existing) }
	return res, nil
}

@(private = "file", require_results)
clone_xml_cms :: proc(into: ^Description, src_cms, existing: []Xml_Content_Model, ob: i32, own: bool, a: runtime.Allocator) -> (out: []Xml_Content_Model, err: runtime.Allocator_Error) {
	if len(src_cms) == 0 { return existing, nil }
	res := grow_xml_slice(Xml_Content_Model, existing, len(src_cms), a) or_return
	cloned_n := 0
	defer if err != nil {
		for k in 0 ..< cloned_n {
			for pt in res[len(existing) + k].particles {
				delete(pt.wildcard.ns_list, a)
			}
			delete(res[len(existing) + k].particles, a)
		}
		delete(res, a)
	}
	ctx := struct{ d: ^Description, own: bool }{into, own}
	for cm, i in src_cms {
		dst := cm
		dst.object = cm.object + ob if cm.object >= 0 else cm.object
		ps, ok := clone_xml_particles_with(a, cm.particles, &ctx, keep_desc_str)
		if !ok { return nil, .Out_Of_Memory }
		dst.particles = ps
		res[len(existing) + i] = dst
		cloned_n += 1
	}
	if len(existing) > 0 { delete(existing, a) }
	return res, nil
}

@(private = "file", require_results)
clone_xml_attr_wcs :: proc(into: ^Description, src_wcs, existing: []Xml_Attr_Wildcard, ob: i32, own: bool, a: runtime.Allocator) -> (out: []Xml_Attr_Wildcard, err: runtime.Allocator_Error) {
	if len(src_wcs) == 0 { return existing, nil }
	res := grow_xml_slice(Xml_Attr_Wildcard, existing, len(src_wcs), a) or_return
	cloned_n := 0
	defer if err != nil {
		for k in 0 ..< cloned_n {
			delete(res[len(existing) + k].wildcard.ns_list, a)
		}
		delete(res, a)
	}
	for aw, i in src_wcs {
		wc := clone_xml_wildcard(into, aw.wildcard, own, a) or_return
		res[len(existing) + i] = {
			object   = aw.object + ob if aw.object >= 0 else aw.object,
			wildcard = wc,
		}
		cloned_n += 1
	}
	if len(existing) > 0 { delete(existing, a) }
	return res, nil
}

@(private = "file", require_results)
clone_xml_decls :: proc(into: ^Description, src_decls, existing: []Xml_Global_Decl, nb: Node_Index, own: bool, a: runtime.Allocator) -> (out: []Xml_Global_Decl, err: runtime.Allocator_Error) {
	if len(src_decls) == 0 { return existing, nil }
	res := grow_xml_slice(Xml_Global_Decl, existing, len(src_decls), a) or_return
	defer if err != nil { delete(res, a) }
	for gd, i in src_decls {
		res[len(existing) + i] = {
			name = keep_text_if(into, gd.name, own) or_return,
			node = at_index(gd.node, nb),
		}
	}
	if len(existing) > 0 { delete(existing, a) }
	return res, nil
}

@(private = "file", require_results)
clone_xml_types :: proc(into: ^Description, src_types, existing: []Xml_Type_Decl, nb: Node_Index, own: bool, a: runtime.Allocator) -> (out: []Xml_Type_Decl, err: runtime.Allocator_Error) {
	if len(src_types) == 0 { return existing, nil }
	base := i32(len(existing))
	res := grow_xml_slice(Xml_Type_Decl, existing, len(src_types), a) or_return
	defer if err != nil { delete(res, a) }
	for td, i in src_types {
		res[len(existing) + i] = {
			name         = keep_text_if(into, td.name, own) or_return,
			node         = at_index(td.node, nb),
			base_idx     = td.base_idx + base if td.base_idx >= 0 else td.base_idx,
			base_builtin = td.base_builtin,
			bt_id        = td.bt_id,
			deriv        = td.deriv,
			flags        = td.flags,
		}
	}
	if len(existing) > 0 { delete(existing, a) }
	return res, nil
}

@(private = "file", require_results)
clone_sql_table_ext :: proc(into: ^Description, e: Sql_Table_Ext, own: bool, a: runtime.Allocator) -> (out: Sql_Table_Ext, err: runtime.Allocator_Error) {
	clone_cols :: proc(into: ^Description, xs: []string, own: bool, a: runtime.Allocator) -> (res: []string, cerr: runtime.Allocator_Error) {
		if len(xs) == 0 { return nil, nil }
		res = make_slice_checked(string, len(xs), a) or_return
		defer if cerr != nil { delete(res, a) }
		for x, i in xs {
			res[i] = keep_text_if(into, x, own) or_return
		}
		return res, nil
	}

	out.uncompiled_checks = e.uncompiled_checks
	out.table_count = e.table_count
	defer if err != nil {
		delete(out.checks, a)
		delete(out.primary_key, a)
		for grp in out.unique_columns { delete(grp, a) }
		delete(out.unique_columns, a)
		for fk in out.foreign_keys {
			delete(fk.columns, a)
			delete(fk.ref_columns, a)
		}
		delete(out.foreign_keys, a)
	}
	if len(e.checks) > 0 {
		out.checks = make_slice_checked(Sql_Check, len(e.checks), a) or_return
		for chk, i in e.checks {
			out.checks[i] = {
				lhs = keep_text_if(into, chk.lhs, own) or_return,
				rhs = keep_text_if(into, chk.rhs, own) or_return,
				op  = chk.op,
			}
		}
	}
	out.schema_name = keep_text_if(into, e.schema_name, own) or_return
	out.table_name = keep_text_if(into, e.table_name, own) or_return
	out.primary_key = clone_cols(into, e.primary_key, own, a) or_return
	if len(e.unique_columns) > 0 {
		out.unique_columns = make_slice_checked([]string, len(e.unique_columns), a) or_return
		for grp, gi in e.unique_columns {
			out.unique_columns[gi] = clone_cols(into, grp, own, a) or_return
		}
	}
	if len(e.foreign_keys) > 0 {
		out.foreign_keys = make_slice_checked(Sql_Foreign_Key, len(e.foreign_keys), a) or_return
		for fk, fi in e.foreign_keys {
			dst := &out.foreign_keys[fi]
			dst.match_full = fk.match_full
			dst.name = keep_text_if(into, fk.name, own) or_return
			dst.columns = clone_cols(into, fk.columns, own, a) or_return
			dst.ref_columns = clone_cols(into, fk.ref_columns, own, a) or_return
			dst.ref_table = keep_text_if(into, fk.ref_table, own) or_return
		}
	}
	return out, nil
}

@(private = "file", require_results)
copy_names_map :: proc(into: ^Description, src: map[Node_Index]string, nb: Node_Index, own: bool, a: runtime.Allocator) -> runtime.Allocator_Error {
	if len(src) == 0 { return nil }
	if into.names == nil {
		want := max(4, len(src))
		m, merr := make(map[Node_Index]string, want, a)
		if merr != nil || cap(m) < want { delete(m); return .Out_Of_Memory }
		into.names = m
	}
	for k, v in src {
		txt := keep_text_if(into, v, own) or_return
		if ptr, ierr := map_insert(&into.names, at_index(k, nb), txt); ierr != nil || ptr == nil { return .Out_Of_Memory }
	}
	return nil
}

@(private = "file", require_results)
graft_meta :: proc(into, from: ^Description, nb: Node_Index, ob: i32, own: bool) -> runtime.Allocator_Error {
	a := into.allocator
	for anc in from.anchors {
		push_one(&into.anchors, Anchor{
			name     = keep_text_if(into, anc.name, own) or_return,
			resource = at_index(anc.resource, nb),
			node     = at_index(anc.node, nb),
		}) or_return
	}
	copy_names_map(into, from.names, nb, own, a) or_return
	for r in from.roots {
		push_one(&into.roots, Named_Root{
			name = keep_text_if(into, r.name, own) or_return,
			node = at_index(r.node, nb),
		}) or_return
	}
	for b in from.bases {
		steps := clone_steps(into, b.steps, own, a) or_return
		target, terr := clone_steps(into, b.target, own, a)
		if terr != nil { delete(steps, a); return terr }
		uri, uerr := keep_text_if(into, b.uri, own)
		if uerr != nil { delete(steps, a); delete(target, a); return uerr }
		owner, oerr := keep_text_if(into, b.owner, own)
		if oerr != nil { delete(steps, a); delete(target, a); return oerr }
		if push_one(&into.bases, Base{steps = steps, uri = uri, owner = owner, target = target}) != nil {
			delete(steps, a)
			delete(target, a)
			return .Out_Of_Memory
		}
	}
	if into.uri == "" && from.uri != "" {
		into.uri = keep_text_if(into, from.uri, own) or_return
	}
	if fe, ok_f := from.ext.(Xml_Schema_Ext); ok_f {
		ie, ok_i := into.ext.(Xml_Schema_Ext)
		if into.ext == nil || ok_i {
			if ie.target_namespace == "" && fe.target_namespace != "" {
				ie.target_namespace = keep_text_if(into, fe.target_namespace, own) or_return
			}
			if ie.root_element == "" && fe.root_element != "" {
				ie.root_element = keep_text_if(into, fe.root_element, own) or_return
			}
			if ie.root_candidates == 0 {
				ie.root_candidates = fe.root_candidates
			}
			defer into.ext = ie
			ie.content_models = clone_xml_cms(into, fe.content_models, ie.content_models, ob, own, a) or_return
			ie.attr_wildcards = clone_xml_attr_wcs(into, fe.attr_wildcards, ie.attr_wildcards, ob, own, a) or_return
			ie.global_elements = clone_xml_decls(into, fe.global_elements, ie.global_elements, nb, own, a) or_return
			ie.global_attrs = clone_xml_decls(into, fe.global_attrs, ie.global_attrs, nb, own, a) or_return
			ie.types = clone_xml_types(into, fe.types, ie.types, nb, own, a) or_return
		}
	} else if into.ext == nil && from.ext != nil {
		#partial switch e in from.ext {
		case Json_Schema_Ext:
			into.ext = Json_Schema_Ext{schema_uri = keep_text_if(into, e.schema_uri, own) or_return}
		case Sql_Table_Ext:
			into.ext = clone_sql_table_ext(into, e, own, a) or_return
		}
	}
	return nil
}

// Appends every node, array, object, anchor, name, named root, base, and optional metadata of `from` into `into`,
// rebasing all indices, and returns the rebased index of `from.root`.
// Precondition: `into != from`.
// When `own` is true, strings are cloned into `into.texts` and `Value`s are deep-cloned into `into.owned_values`
// so `into` is completely independent of `from` and freed cleanly by `description_destroy`.
@(require_results)
graft :: proc(into, from: ^Description, own := true, scratch := context.allocator) -> (root: Node_Index, err: runtime.Allocator_Error) {
	assert(into != from)
	description_set_allocator(into, into.allocator if into.allocator.procedure != nil else context.allocator, only_if_nil = true)
	nb := Node_Index(len(into.nodes))
	ab := i32(len(into.arrays))
	ob := i32(len(into.objects))

	reserve_checked(&into.nodes, len(into.nodes) + len(from.nodes)) or_return
	reserve_checked(&into.arrays, len(into.arrays) + len(from.arrays)) or_return
	reserve_checked(&into.objects, len(into.objects) + len(from.objects)) or_return

	graft_nodes(into, from, nb, ab, ob, own, scratch) or_return
	graft_arrays(into, from, nb, own) or_return
	graft_objects(into, from, nb, own) or_return
	graft_meta(into, from, nb, ob, own) or_return

	return at_index(from.root, nb), nil
}

// Deep-clones `src` into a completely self-contained `Description` allocated with `allocator`.
// The caller frees the returned `Description` with `description_destroy`.
@(require_results)
clone_description :: proc(src: ^Description, allocator := context.allocator, scratch := context.allocator) -> (dst: Description, err: runtime.Allocator_Error) {
	res := description_init(allocator)
	defer if err != nil { description_destroy(&res) }
	res.root = graft(&res, src, true, scratch) or_return
	return res, nil
}

// Shallowly clones only the top-level dynamic tables (`nodes`, `arrays`, `objects`, and when `copy_meta == true`
// also `anchors`, `roots`, `bases`, `names`) of `src` into `allocator`, borrowing all inner slices and strings.
// Callers using `copy_meta == false` must call `description_destroy_shallow(&d, free_meta = false)`
// (or release the backing arena wholesale).
@(require_results)
clone_description_shallow :: proc(
	src: ^Description,
	allocator := context.allocator,
	copy_meta := true,
	headroom := false,
) -> (dst: Description, err: runtime.Allocator_Error) {
	clone_vec :: proc(xs: []$T, alloc: runtime.Allocator, extra: bool) -> (out: [dynamic]T, cerr: runtime.Allocator_Error) {
		if len(xs) == 0 {
			out.allocator = alloc
			return out, nil
		}
		room := len(xs) + (min(len(xs) / 4, len(xs) / 8 + 32) if extra else 0)
		vec, merr := make([dynamic]T, 0, room, alloc)
		if merr != nil || cap(vec) < room {
			delete(vec)
			return {}, .Out_Of_Memory
		}
		_, _ = append(&vec, ..xs)
		return vec, nil
	}

	res := description_init(allocator)
	res.root = src.root
	res.uri = src.uri
	res.ext = src.ext
	defer if err != nil {
		description_destroy_shallow(&res, free_meta = copy_meta)
	}

	res.nodes = clone_vec(src.nodes[:], allocator, headroom) or_return
	res.arrays = clone_vec(src.arrays[:], allocator, headroom) or_return
	res.objects = clone_vec(src.objects[:], allocator, headroom) or_return
	if copy_meta {
		res.anchors = clone_vec(src.anchors[:], allocator, false) or_return
		res.roots = clone_vec(src.roots[:], allocator, false) or_return
		res.bases = clone_vec(src.bases[:], allocator, false) or_return
		copy_names_map(&res, src.names, 0, false, allocator) or_return
	} else {
		res.anchors = src.anchors
		res.roots = src.roots
		res.bases = src.bases
		res.names = src.names
	}
	return res, nil
}

// Frees only the top-level dynamic tables allocated by `clone_description_shallow` (leaving borrowed inner slices intact).
description_destroy_shallow :: proc(d: ^Description, free_meta := true) {
	if d == nil { return }
	delete(d.nodes)
	delete(d.arrays)
	delete(d.objects)
	if free_meta {
		delete(d.anchors)
		delete(d.roots)
		delete(d.bases)
		delete(d.names)
	}
	d^ = {}
}
