// Deep cloning, grafting, and shallow table cloning for `rules.Description`.
package rules

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

@(private = "file")
ensure_desc_allocators :: proc(d: ^Description) {
	if d.allocator.procedure == nil { d.allocator = context.allocator }
	a := d.allocator
	if d.nodes.allocator.procedure == nil { d.nodes.allocator = a }
	if d.arrays.allocator.procedure == nil { d.arrays.allocator = a }
	if d.objects.allocator.procedure == nil { d.objects.allocator = a }
	if d.texts.allocator.procedure == nil { d.texts.allocator = a }
	if d.anchors.allocator.procedure == nil { d.anchors.allocator = a }
	if d.names.allocator.procedure == nil { d.names.allocator = a }
	if d.roots.allocator.procedure == nil { d.roots.allocator = a }
	if d.bases.allocator.procedure == nil { d.bases.allocator = a }
	if d.owned_values.allocator.procedure == nil { d.owned_values.allocator = a }
}

@(private = "file", require_results)
desc_make :: #force_inline proc($T: typeid, n: int, a: runtime.Allocator) -> ([]T, runtime.Allocator_Error) {
	if n == 0 { return nil, nil }
	out, err := make([]T, n, a)
	if err != nil || len(out) < n { return nil, .Out_Of_Memory }
	return out, nil
}

@(private = "file", require_results)
desc_push :: #force_inline proc(xs: ^[dynamic]$T, v: T) -> runtime.Allocator_Error {
	prev := len(xs^)
	if _, err := append(xs, v); err != nil || len(xs^) != prev + 1 { return .Out_Of_Memory }
	return nil
}

@(private = "file", require_results)
desc_reserve :: #force_inline proc(xs: ^[dynamic]$T, need: int) -> runtime.Allocator_Error {
	if need <= cap(xs^) { return nil }
	if err := reserve(xs, need); err != nil || cap(xs^) < need { return .Out_Of_Memory }
	return nil
}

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
	out = desc_make(Node_Index, len(xs), a) or_return
	for x, i in xs { out[i] = at_index(x, by) }
	return out, nil
}

@(private = "file", require_results)
keep_text :: proc(d: ^Description, s: string, own: bool) -> (out: string, err: runtime.Allocator_Error) {
	if !own || len(s) == 0 { return s, nil }
	cp, cerr := strings.clone(s, d.allocator)
	if cerr != nil || len(cp) < len(s) { return "", .Out_Of_Memory }
	if desc_push(&d.texts, cp) != nil {
		delete(cp, d.allocator)
		return "", .Out_Of_Memory
	}
	return cp, nil
}

@(private = "file", require_results)
clone_rules_into :: proc(d: ^Description, r: Rules, own: bool) -> (out: Rules, err: runtime.Allocator_Error) {
	out = r
	if !own { return out, nil }
	out.minimum = keep_text(d, r.minimum, true) or_return
	out.maximum = keep_text(d, r.maximum, true) or_return
	out.multiple_of = keep_text(d, r.multiple_of, true) or_return
	out.pattern = keep_text(d, r.pattern, true) or_return
	out.format = keep_text(d, r.format, true) or_return
	return out, nil
}

@(private = "file", require_results)
keep_value :: proc(d: ^Description, v: Value, own: bool, scratch: runtime.Allocator) -> (out: Value, err: runtime.Allocator_Error) {
	if !own { return v, nil }
	cv := clone_value(v, d.allocator, scratch) or_return
	if desc_push(&d.owned_values, cv) != nil {
		value_destroy(&cv, d.allocator)
		return nil, .Out_Of_Memory
	}
	return cv, nil
}

@(private = "file", require_results)
keep_values :: proc(d: ^Description, xs: []Value, own: bool, scratch: runtime.Allocator) -> (out: []Value, err: runtime.Allocator_Error) {
	if len(xs) == 0 { return nil, nil }
	out = desc_make(Value, len(xs), d.allocator) or_return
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
		x.description = keep_text(into, n.description, own) or_return
		x.title = keep_text(into, n.title, own) or_return
		x.content_encoding = keep_text(into, n.content_encoding, own) or_return
		x.content_media_type = keep_text(into, n.content_media_type, own) or_return
		if c, has := n.const_of.?; has {
			x.const_of = keep_value(into, c, own, scratch) or_return
		}
		if def, has := n.default_of.?; has {
			x.default_of = keep_value(into, def, own, scratch) or_return
		}
		desc_push(&into.nodes, x) or_return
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
			x.keys = desc_make(Key_Constraint, len(arr.keys), a) or_return
			for k, i in arr.keys {
				x.keys[i].primary = k.primary
				if len(k.members) > 0 {
					ms := desc_make(string, len(k.members), a) or_return
					x.keys[i].members = ms
					for nm, j in k.members {
						ms[j] = keep_text(into, nm, own) or_return
					}
				}
			}
		}
		desc_push(&into.arrays, x) or_return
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
			x.members = desc_make(Member, len(o.members), a) or_return
			for m, i in o.members {
				x.members[i] = {
					name          = keep_text(into, m.name, own) or_return,
					node          = at_index(m.node, nb),
					required      = m.required,
					only_required = m.only_required,
				}
			}
		}
		if len(o.patterns) > 0 {
			x.patterns = desc_make(Pattern, len(o.patterns), a) or_return
			for p, i in o.patterns {
				x.patterns[i] = {
					expression = keep_text(into, p.expression, own) or_return,
					node       = at_index(p.node, nb),
				}
			}
		}
		if len(o.dependents) > 0 {
			x.dependents = desc_make(Dependent, len(o.dependents), a) or_return
			for dep, i in o.dependents {
				x.dependents[i].node = mat_index(dep.node, nb)
				x.dependents[i].name = keep_text(into, dep.name, own) or_return
				if len(dep.required) > 0 {
					reqs := desc_make(string, len(dep.required), a) or_return
					x.dependents[i].required = reqs
					for req, k in dep.required {
						reqs[k] = keep_text(into, req, own) or_return
					}
				}
			}
		}
		desc_push(&into.objects, x) or_return
		pushed = true
	}
	return nil
}

@(private = "file", require_results)
clone_steps :: proc(into: ^Description, src_steps: []tape.Step, own: bool, a: runtime.Allocator) -> (out: []tape.Step, err: runtime.Allocator_Error) {
	if len(src_steps) == 0 { return nil, nil }
	out = desc_make(tape.Step, len(src_steps), a) or_return
	defer if err != nil { delete(out, a) }
	for s, i in src_steps {
		switch step in s {
		case tape.Name:
			nm := keep_text(into, string(step), own) or_return
			out[i] = tape.Name(nm)
		case tape.Index:   out[i] = step
		case tape.All:     out[i] = step
		case tape.Slice:   out[i] = step
		case tape.Descend: out[i] = step
		}
	}
	return out, nil
}

@(private = "file", require_results)
clone_xml_wildcard :: proc(into: ^Description, src: Xml_Wildcard, own: bool, a: runtime.Allocator) -> (out: Xml_Wildcard, err: runtime.Allocator_Error) {
	out = src
	out.ns_list = nil
	if len(src.ns_list) == 0 { return out, nil }
	list := desc_make(string, len(src.ns_list), a) or_return
	defer if err != nil { delete(list, a) }
	for s, i in src.ns_list {
		list[i] = keep_text(into, s, own) or_return
	}
	out.ns_list = list
	return out, nil
}

@(private = "file", require_results)
clone_xml_cms :: proc(into: ^Description, src_cms, existing: []Xml_Content_Model, ob: i32, own: bool, a: runtime.Allocator) -> (out: []Xml_Content_Model, err: runtime.Allocator_Error) {
	if len(src_cms) == 0 { return existing, nil }
	res := desc_make(Xml_Content_Model, len(existing) + len(src_cms), a) or_return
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
	if len(existing) > 0 { copy(res, existing) }
	for cm, i in src_cms {
		dst := cm
		dst.object = cm.object + ob if cm.object >= 0 else cm.object
		dst.particles = nil
		if len(cm.particles) > 0 {
			ps := desc_make(Xml_Particle, len(cm.particles), a) or_return
			dst.particles = ps
			for pt, j in cm.particles {
				ps[j] = pt
				ps[j].wildcard.ns_list = nil
				if !pt.is_any {
					nm, nerr := keep_text(into, pt.name, own)
					if nerr != nil {
						for prev in 0 ..< j { delete(ps[prev].wildcard.ns_list, a) }
						delete(ps, a)
						return nil, nerr
					}
					ps[j].name = nm
				} else {
					wc, werr := clone_xml_wildcard(into, pt.wildcard, own, a)
					if werr != nil {
						for prev in 0 ..< j { delete(ps[prev].wildcard.ns_list, a) }
						delete(ps, a)
						return nil, werr
					}
					ps[j].wildcard = wc
				}
			}
		}
		res[len(existing) + i] = dst
		cloned_n += 1
	}
	if len(existing) > 0 { delete(existing, a) }
	return res, nil
}

@(private = "file", require_results)
clone_xml_attr_wcs :: proc(into: ^Description, src_wcs, existing: []Xml_Attr_Wildcard, ob: i32, own: bool, a: runtime.Allocator) -> (out: []Xml_Attr_Wildcard, err: runtime.Allocator_Error) {
	if len(src_wcs) == 0 { return existing, nil }
	res := desc_make(Xml_Attr_Wildcard, len(existing) + len(src_wcs), a) or_return
	cloned_n := 0
	defer if err != nil {
		for k in 0 ..< cloned_n {
			delete(res[len(existing) + k].wildcard.ns_list, a)
		}
		delete(res, a)
	}
	if len(existing) > 0 { copy(res, existing) }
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
	res := desc_make(Xml_Global_Decl, len(existing) + len(src_decls), a) or_return
	defer if err != nil { delete(res, a) }
	if len(existing) > 0 { copy(res, existing) }
	for gd, i in src_decls {
		res[len(existing) + i] = {
			name = keep_text(into, gd.name, own) or_return,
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
	res := desc_make(Xml_Type_Decl, len(existing) + len(src_types), a) or_return
	defer if err != nil { delete(res, a) }
	if len(existing) > 0 { copy(res, existing) }
	for td, i in src_types {
		res[len(existing) + i] = {
			name         = keep_text(into, td.name, own) or_return,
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
graft_meta :: proc(into, from: ^Description, nb: Node_Index, ob: i32, own: bool) -> runtime.Allocator_Error {
	a := into.allocator
	for anc in from.anchors {
		desc_push(&into.anchors, Anchor{
			name     = keep_text(into, anc.name, own) or_return,
			resource = at_index(anc.resource, nb),
			node     = at_index(anc.node, nb),
		}) or_return
	}
	if len(from.names) > 0 {
		if into.names == nil {
			m, merr := make(map[Node_Index]string, max(4, len(from.names)), a)
			if merr != nil || cap(m) < max(4, len(from.names)) {
				delete(m)
				return .Out_Of_Memory
			}
			into.names = m
		}
		for k, v in from.names {
			txt := keep_text(into, v, own) or_return
			if ptr, ierr := map_insert(&into.names, at_index(k, nb), txt); ierr != nil || ptr == nil { return .Out_Of_Memory }
		}
	}
	for r in from.roots {
		desc_push(&into.roots, Named_Root{
			name = keep_text(into, r.name, own) or_return,
			node = at_index(r.node, nb),
		}) or_return
	}
	for b in from.bases {
		steps := clone_steps(into, b.steps, own, a) or_return
		target, terr := clone_steps(into, b.target, own, a)
		if terr != nil { delete(steps, a); return terr }
		uri, uerr := keep_text(into, b.uri, own)
		if uerr != nil { delete(steps, a); delete(target, a); return uerr }
		owner, oerr := keep_text(into, b.owner, own)
		if oerr != nil { delete(steps, a); delete(target, a); return oerr }
		if desc_push(&into.bases, Base{steps = steps, uri = uri, owner = owner, target = target}) != nil {
			delete(steps, a)
			delete(target, a)
			return .Out_Of_Memory
		}
	}
	if into.uri == "" && from.uri != "" {
		into.uri = keep_text(into, from.uri, own) or_return
	}
	if into.ext == nil && from.ext != nil {
		#partial switch e in from.ext {
		case Json_Schema_Ext:
			into.ext = Json_Schema_Ext{schema_uri = keep_text(into, e.schema_uri, own) or_return}
		case Sql_Table_Ext:
			checks: []Sql_Check
			if len(e.checks) > 0 {
				cs := desc_make(Sql_Check, len(e.checks), a) or_return
				checks = cs
				for chk, i in e.checks {
					lhs, lerr := keep_text(into, chk.lhs, own)
					if lerr != nil { delete(cs, a); return lerr }
					rhs, rerr := keep_text(into, chk.rhs, own)
					if rerr != nil { delete(cs, a); return rerr }
					cs[i] = {lhs = lhs, rhs = rhs, op = chk.op}
				}
			}
			sname, serr := keep_text(into, e.schema_name, own)
			if serr != nil { delete(checks, a); return serr }
			tname, terr := keep_text(into, e.table_name, own)
			if terr != nil { delete(checks, a); return terr }
			// Key/FK slices clone like `checks`: on failure everything built
			// here is freed and the texts cloned so far stay in `into.texts`.
			clone_cols :: proc(into: ^Description, xs: []string, own: bool, a: runtime.Allocator) -> ([]string, runtime.Allocator_Error) {
				if len(xs) == 0 { return nil, nil }
				out, err := desc_make(string, len(xs), a)
				if err != nil { return nil, err }
				for x, i in xs {
					v, kerr := keep_text(into, x, own)
					if kerr != nil { delete(out, a); return nil, kerr }
					out[i] = v
				}
				return out, nil
			}
			pk, pkerr := clone_cols(into, e.primary_key, own, a)
			if pkerr != nil { delete(checks, a); return pkerr }
			uniq: [][]string
			if len(e.unique_columns) > 0 {
				uerr: runtime.Allocator_Error
				uniq, uerr = desc_make([]string, len(e.unique_columns), a)
				if uerr != nil { delete(pk, a); delete(checks, a); return uerr }
				for grp, gi in e.unique_columns {
					g, gerr := clone_cols(into, grp, own, a)
					if gerr != nil {
						for done in uniq[:gi] { delete(done, a) }
						delete(uniq, a); delete(pk, a); delete(checks, a)
						return gerr
					}
					uniq[gi] = g
				}
			}
			fks: []Sql_Foreign_Key
			if len(e.foreign_keys) > 0 {
				free_uniq := proc(uniq: [][]string, a: runtime.Allocator) {
					for done in uniq { delete(done, a) }
					delete(uniq, a)
				}
				ferr2: runtime.Allocator_Error
				fks, ferr2 = desc_make(Sql_Foreign_Key, len(e.foreign_keys), a)
				if ferr2 != nil {
					free_uniq(uniq, a); delete(pk, a); delete(checks, a)
					return ferr2
				}
				free_fks := proc(fks: []Sql_Foreign_Key, upto: int, a: runtime.Allocator) {
					for fk in fks[:upto] {
						delete(fk.columns, a)
						delete(fk.ref_columns, a)
					}
					delete(fks, a)
				}
				for fk, fi in e.foreign_keys {
					fname, ferr := keep_text(into, fk.name, own)
					if ferr != nil { free_fks(fks, fi, a); free_uniq(uniq, a); delete(pk, a); delete(checks, a); return ferr }
					fcols, fcerr := clone_cols(into, fk.columns, own, a)
					if fcerr != nil { free_fks(fks, fi, a); free_uniq(uniq, a); delete(pk, a); delete(checks, a); return fcerr }
					fref, frerr := clone_cols(into, fk.ref_columns, own, a)
					if frerr != nil { delete(fcols, a); free_fks(fks, fi, a); free_uniq(uniq, a); delete(pk, a); delete(checks, a); return frerr }
					ftbl, fterr := keep_text(into, fk.ref_table, own)
					if fterr != nil { delete(fcols, a); delete(fref, a); free_fks(fks, fi, a); free_uniq(uniq, a); delete(pk, a); delete(checks, a); return fterr }
					fks[fi] = {name = fname, columns = fcols, ref_table = ftbl, ref_columns = fref, match_full = fk.match_full}
				}
			}
			into.ext = Sql_Table_Ext{
				schema_name       = sname,
				table_name        = tname,
				checks            = checks,
				primary_key       = pk,
				unique_columns    = uniq,
				foreign_keys      = fks,
				uncompiled_checks = e.uncompiled_checks,
				table_count       = e.table_count,
			}
		case Xml_Schema_Ext:
			tns := keep_text(into, e.target_namespace, own) or_return
			rel := keep_text(into, e.root_element, own) or_return
			rc := e.root_candidates
			cms := clone_xml_cms(into, e.content_models, nil, ob, own, a) or_return
			into.ext = Xml_Schema_Ext{target_namespace = tns, root_element = rel, root_candidates = rc, content_models = cms}
			awcs := clone_xml_attr_wcs(into, e.attr_wildcards, nil, ob, own, a) or_return
			into.ext = Xml_Schema_Ext{target_namespace = tns, root_element = rel, root_candidates = rc, content_models = cms, attr_wildcards = awcs}
			gels := clone_xml_decls(into, e.global_elements, nil, nb, own, a) or_return
			into.ext = Xml_Schema_Ext{target_namespace = tns, root_element = rel, root_candidates = rc, content_models = cms, attr_wildcards = awcs, global_elements = gels}
			gats := clone_xml_decls(into, e.global_attrs, nil, nb, own, a) or_return
			into.ext = Xml_Schema_Ext{target_namespace = tns, root_element = rel, root_candidates = rc, content_models = cms, attr_wildcards = awcs, global_elements = gels, global_attrs = gats}
			types := clone_xml_types(into, e.types, nil, nb, own, a) or_return
			into.ext = Xml_Schema_Ext{target_namespace = tns, root_element = rel, root_candidates = rc, content_models = cms, attr_wildcards = awcs, global_elements = gels, global_attrs = gats, types = types}
		}
	} else if fe, ok_f := from.ext.(Xml_Schema_Ext); ok_f {
		if ie, ok_i := into.ext.(Xml_Schema_Ext); ok_i {
			cms := clone_xml_cms(into, fe.content_models, ie.content_models, ob, own, a) or_return
			ie.content_models = cms
			into.ext = ie
			awcs := clone_xml_attr_wcs(into, fe.attr_wildcards, ie.attr_wildcards, ob, own, a) or_return
			ie.attr_wildcards = awcs
			into.ext = ie
			gels := clone_xml_decls(into, fe.global_elements, ie.global_elements, nb, own, a) or_return
			ie.global_elements = gels
			into.ext = ie
			gats := clone_xml_decls(into, fe.global_attrs, ie.global_attrs, nb, own, a) or_return
			ie.global_attrs = gats
			into.ext = ie
			types := clone_xml_types(into, fe.types, ie.types, nb, own, a) or_return
			ie.types = types
			into.ext = ie
		}
	}
	return nil
}

// Appends every node, array, object, anchor, name, named root, base, and optional metadata of `from` into `into`,
// rebasing all indices, and returns the rebased index of `from.root`.
// When `own` is true, strings are cloned into `into.texts` and `Value`s are deep-cloned into `into.owned_values`
// so `into` is completely independent of `from` and freed cleanly by `description_destroy`.
@(require_results)
graft :: proc(into, from: ^Description, own := true, scratch := context.allocator) -> (root: Node_Index, err: runtime.Allocator_Error) {
	ensure_desc_allocators(into)
	nb := Node_Index(len(into.nodes))
	ab := i32(len(into.arrays))
	ob := i32(len(into.objects))

	desc_reserve(&into.nodes, len(into.nodes) + len(from.nodes)) or_return
	desc_reserve(&into.arrays, len(into.arrays) + len(from.arrays)) or_return
	desc_reserve(&into.objects, len(into.objects) + len(from.objects)) or_return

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
	ensure_desc_allocators(&res)
	defer if err != nil { description_destroy(&res) }
	res.root = graft(&res, src, true, scratch) or_return
	return res, nil
}

// Shallowly clones only the top-level dynamic tables (`nodes`, `arrays`, `objects`, and when `copy_meta == true`
// also `anchors`, `roots`, `bases`, `names`) of `src` into `allocator`, borrowing all inner slices and strings.
// Callers using `copy_meta == false` must zero `anchors`/`roots`/`bases`/`names` before `description_destroy_shallow`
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
	ensure_desc_allocators(&res)
	defer if err != nil {
		if !copy_meta {
			res.anchors, res.roots, res.bases, res.names = {}, {}, {}, nil
		}
		description_destroy_shallow(&res)
	}

	res.nodes = clone_vec(src.nodes[:], allocator, headroom) or_return
	res.arrays = clone_vec(src.arrays[:], allocator, headroom) or_return
	res.objects = clone_vec(src.objects[:], allocator, headroom) or_return
	if copy_meta {
		res.anchors = clone_vec(src.anchors[:], allocator, false) or_return
		res.roots = clone_vec(src.roots[:], allocator, false) or_return
		res.bases = clone_vec(src.bases[:], allocator, false) or_return
		if len(src.names) > 0 {
			m, merr := make(map[Node_Index]string, len(src.names), allocator)
			if merr != nil || cap(m) < len(src.names) {
				delete(m)
				return {}, .Out_Of_Memory
			}
			res.names = m
			for k, v in src.names {
				if ptr, ierr := map_insert(&res.names, k, v); ierr != nil || ptr == nil { return {}, .Out_Of_Memory }
			}
		}
	} else {
		res.anchors = src.anchors
		res.roots = src.roots
		res.bases = src.bases
		res.names = src.names
	}
	return res, nil
}

// Frees only the top-level dynamic tables allocated by `clone_description_shallow` (leaving borrowed inner slices intact).
description_destroy_shallow :: proc(d: ^Description) {
	if d == nil { return }
	delete(d.nodes)
	delete(d.arrays)
	delete(d.objects)
	delete(d.anchors)
	delete(d.roots)
	delete(d.bases)
	delete(d.names)
	d^ = {}
}
