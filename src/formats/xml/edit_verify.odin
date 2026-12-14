package xml

import "base:runtime"
import "core:container/handle_map"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Post-commit XML verification: re-parses committed bytes once and verifies structural,
// scalar-text, and attribute equivalence against `edit.materialize_subtree`.

@(private = "file")
Xml_KV :: struct {
	key:  string,
	node: tape.Node_Index,
}

@(private = "file")
Xml_Verify_Pair :: struct {
	ea, ba:     tape.Node_Index,
	skip_attrs: bool,
}

@(private = "file")
Xml_Verify_Scratch :: struct {
	buf_a: [dynamic]u8,
	buf_b: [dynamic]u8,
	buf_c: [dynamic]u8,
}

@(private)
xml_reread_verify :: proc(ov: ^Overlay, spec: Spec, out: []u8, opts: Edit_Options, allocator: runtime.Allocator) -> (tree_mismatch: bool, err: Edit_Error) {
	if ov == nil || ov.base == nil || len(ov.base.nodes) == 0 {
		return false, nil
	}
	bopts := Options{budget = opts.budget}
	if bopts.budget.depth != 0 && bopts.budget.depth < 256 {
		bopts.budget.depth = 256
	}
	built, berr := build(out, spec, bopts, allocator)
	if berr != nil {
		if aerr, is_oom := berr.(runtime.Allocator_Error); is_oom {
			return false, aerr
		}
		return true, edit.refuse(.Invalid_Result, "edited output failed XML parse")
	}
	defer tape.destroy_document(&built)

	root_h := edit.ensure_root(ov) or_return
	exp, merr := edit.materialize_subtree(ov, root_h, tape.ROOT, {flags = {.Attributes}}, allocator)
	if merr != nil {
		return false, merr
	}
	defer tape.destroy_document(&exp)

	sc := Xml_Verify_Scratch{
		buf_a = make([dynamic]u8, 0, 128, allocator) or_return,
		buf_b = make([dynamic]u8, 0, 128, allocator) or_return,
		buf_c = make([dynamic]u8, 0, 128, allocator) or_return,
	}
	defer {
		delete(sc.buf_a)
		delete(sc.buf_b)
		delete(sc.buf_c)
	}
	ok := xml_verify_docs(&exp, &built, &sc, allocator) or_return
	if !ok {
		return true, edit.refuse(.Invalid_Result, "edited XML reads back as a different tree structure")
	}
	if xml_has_xmlns_edit(ov) {
		ns_ok := xml_verify_namespaces(ov, &built, &sc, allocator) or_return
		if !ns_ok {
			return false, edit.refuse(.Invalid_Result, "edited XML changes namespace semantics")
		}
	}
	return false, nil
}

@(private = "file")
xml_node_scalar_text :: proc(doc: ^tape.Document, idx: tape.Node_Index, buf: ^[dynamic]u8) -> (string, runtime.Allocator_Error) {
	if idx == tape.NO_NODE || int(idx) >= len(doc.nodes) {
		return "", nil
	}
	n := doc.nodes[idx]
	#partial switch n.kind {
	case .Null:  return "", nil
	case .False: return "false", nil
	case .True:  return "true", nil
	}
	s, st := tape.decode_text_into(doc, n, buf)
	if st == .Out_Of_Memory {
		return "", .Out_Of_Memory
	}
	return s if st == .Ok else "", nil
}

@(private = "file")
xml_same_attrs :: proc(exp: ^tape.Document, ea: tape.Node_Index, built: ^tape.Document, ba: tape.Node_Index, sc: ^Xml_Verify_Scratch, alloc: runtime.Allocator) -> (same: bool, err: runtime.Allocator_Error) {
	Attr_KV :: struct { k, v: string }
	collect :: proc(doc: ^tape.Document, idx: tape.Node_Index, buf: ^[dynamic]u8, alloc: runtime.Allocator) -> (out: [dynamic]Attr_KV, err: runtime.Allocator_Error) {
		out = make([dynamic]Attr_KV, 0, 4, alloc) or_return
		for f in tape.facts_of(doc, idx) {
			if f.kind != .Attribute { continue }
			nk, nv := tape.attribute(doc, f)
			k, kst := tape.decode_text_into(doc, nk, buf)
			if kst == .Out_Of_Memory { return out, .Out_Of_Memory }
			if kst != .Ok { continue }
			ks, kaerr := runtime.mem_alloc_bytes(len(k), 1, alloc)
			if kaerr != nil { return out, kaerr }
			copy(ks, k)
			v, vst := tape.decode_text_into(doc, nv, buf)
			if vst == .Out_Of_Memory { delete(ks, alloc); return out, .Out_Of_Memory }
			if vst != .Ok { delete(ks, alloc); continue }
			vs, vaerr := runtime.mem_alloc_bytes(len(v), 1, alloc)
			if vaerr != nil { delete(ks, alloc); return out, vaerr }
			copy(vs, v)
			if _, aerr := append(&out, Attr_KV{string(ks), string(vs)}); aerr != nil {
				delete(ks, alloc); delete(vs, alloc)
				return out, aerr
			}
		}
		return out, nil
	}
	destroy_attrs :: proc(list: ^[dynamic]Attr_KV, alloc: runtime.Allocator) {
		for kv in list^ { delete(kv.k, alloc); delete(kv.v, alloc) }
		delete(list^)
	}
	ea_list := collect(exp, ea, &sc.buf_a, alloc) or_return
	defer destroy_attrs(&ea_list, alloc)
	ba_list := collect(built, ba, &sc.buf_b, alloc) or_return
	defer destroy_attrs(&ba_list, alloc)
	if len(ea_list) != len(ba_list) { return false, nil }
	less_attr :: proc(a, b: Attr_KV) -> bool {
		return a.k < b.k || (a.k == b.k && a.v < b.v)
	}
	base_sort.by(ea_list[:], less_attr)
	base_sort.by(ba_list[:], less_attr)
	for a, i in ea_list {
		if a.k != ba_list[i].k || a.v != ba_list[i].v { return false, nil }
	}
	return true, nil
}

@(private = "file")
xml_collect_children :: proc(doc: ^tape.Document, obj: tape.Node_Index, buf: ^[dynamic]u8, alloc: runtime.Allocator) -> (out: [dynamic]Xml_KV, err: runtime.Allocator_Error) {
	out = make([dynamic]Xml_KV, 0, 8, alloc) or_return
	r := tape.Reader{doc = doc}
	it, p, cerr := tape.children(r, obj, alloc, .Group)
	if cerr != nil {
		return out, cerr
	}
	defer tape.destroy_children(&it)
	if p != .Found {
		return out, nil
	}
	for {
		kn, vn, np := tape.next_child(r, &it, .Group)
		if np != .Found { break }
		ks := ""
		if kn != tape.NO_NODE {
			if s, st := tape.decode_text_into(doc, doc.nodes[kn], buf); st == .Ok {
				cp, aerr := runtime.mem_alloc_bytes(len(s), 1, alloc)
				if aerr != nil { return out, aerr }
				copy(cp, s)
				ks = string(cp)
			} else if st == .Out_Of_Memory {
				return out, .Out_Of_Memory
			}
		}
		if _, aerr := append(&out, Xml_KV{ks, vn}); aerr != nil {
			delete(ks, alloc)
			return out, aerr
		}
	}
	return out, nil
}

@(private = "file")
xml_destroy_kvs :: proc(kvs: ^[dynamic]Xml_KV, alloc: runtime.Allocator) {
	for kv in kvs^ { delete(kv.key, alloc) }
	delete(kvs^)
}

@(private = "file")
xml_verify_docs :: proc(exp, built: ^tape.Document, sc: ^Xml_Verify_Scratch, alloc: runtime.Allocator) -> (ok: bool, err: runtime.Allocator_Error) {
	if len(exp.nodes) == 0 || len(built.nodes) == 0 {
		return len(exp.nodes) == len(built.nodes), nil
	}
	work := make([dynamic]Xml_Verify_Pair, 0, 16, alloc) or_return
	defer delete(work)
	append(&work, Xml_Verify_Pair{ea = tape.ROOT, ba = tape.ROOT}) or_return

	for len(work) > 0 {
		it := pop(&work)
		en := exp.nodes[it.ea]
		bn := built.nodes[it.ba]
		// `.Raw` edit values materialize as `.Plain` — treat as opaque verified-parse subtrees.
		if en.kind == .Plain {
			continue
		}
		if !it.skip_attrs {
			same_a := xml_same_attrs(exp, it.ea, built, it.ba, sc, alloc) or_return
			if !same_a { return false, nil }
		}
		if en.kind == .Object && bn.kind < .Array {
			ekvs := xml_collect_children(exp, it.ea, &sc.buf_a, alloc) or_return
			defer xml_destroy_kvs(&ekvs, alloc)
			if len(ekvs) == 0 {
				bt := xml_node_scalar_text(built, it.ba, &sc.buf_b) or_return
				if bt != "" { return false, nil }
				continue
			}
			if len(ekvs) == 1 && ekvs[0].key == tape.TEXT_KEY {
				append(&work, Xml_Verify_Pair{ea = ekvs[0].node, ba = it.ba, skip_attrs = true}) or_return
				continue
			}
			// Adjacent `#text` runs (e.g. after deleting an intervening element) coalesce in XML readback.
			clear(&sc.buf_c)
			has_raw := false
			for kv in ekvs {
				if kv.key != tape.TEXT_KEY { return false, nil }
				kn := exp.nodes[kv.node]
				if kn.kind == .Plain {
					has_raw = true
					continue
				}
				if kn.kind >= .Array { return false, nil }
				t := xml_node_scalar_text(exp, kv.node, &sc.buf_a) or_return
				append(&sc.buf_c, t) or_return
			}
			if !has_raw {
				bt := xml_node_scalar_text(built, it.ba, &sc.buf_b) or_return
				if string(sc.buf_c[:]) != bt { return false, nil }
			}
			continue
		}
		if en.kind < .Array && bn.kind < .Array {
			et := xml_node_scalar_text(exp, it.ea, &sc.buf_a) or_return
			bt := xml_node_scalar_text(built, it.ba, &sc.buf_b) or_return
			if et != bt { return false, nil }
			continue
		}
		if en.kind != .Object || bn.kind != .Object {
			return false, nil
		}

		ekvs := xml_collect_children(exp, it.ea, &sc.buf_a, alloc) or_return
		defer xml_destroy_kvs(&ekvs, alloc)
		bkvs := xml_collect_children(built, it.ba, &sc.buf_b, alloc) or_return
		defer xml_destroy_kvs(&bkvs, alloc)

		Arr_Group :: struct {
			key:   string,
			elems: [dynamic]tape.Node_Index,
			used:  int,
		}
		groups := make([dynamic]Arr_Group, 0, 4, alloc) or_return
		defer {
			for &g in groups { delete(g.elems) }
			delete(groups)
		}
		seq_exp := make([dynamic]Xml_KV, 0, len(ekvs), alloc) or_return
		defer delete(seq_exp)

		for kv in ekvs {
			gidx := -1
			for g, gi in groups {
				if g.key == kv.key { gidx = gi; break }
			}
			if exp.nodes[kv.node].kind == .Array {
				if gidx < 0 {
					append(&groups, Arr_Group{key = kv.key, elems = make([dynamic]tape.Node_Index, 0, 4, alloc) or_return}) or_return
					gidx = len(groups) - 1
				}
				ar := tape.Reader{doc = exp}
				ait, ap, acerr := tape.children(ar, kv.node, alloc, .Group)
				if acerr != nil { return false, acerr }
				defer tape.destroy_children(&ait)
				if ap == .Found {
					for {
						_, ev, anp := tape.next_child(ar, &ait, .Group)
						if anp != .Found { break }
						append(&groups[gidx].elems, ev) or_return
					}
				}
			} else if gidx < 0 {
				// Untouched trailing base siblings of a grouped-array replacement belong to that group and are omitted.
				append(&seq_exp, kv) or_return
			}
		}

		si := 0
		for bkv in bkvs {
			gidx := -1
			for g, gi in groups {
				if g.key == bkv.key { gidx = gi; break }
			}
			if gidx >= 0 {
				g := &groups[gidx]
				if g.used >= len(g.elems) { return false, nil }
				append(&work, Xml_Verify_Pair{ea = g.elems[g.used], ba = bkv.node}) or_return
				g.used += 1
			} else {
				if si >= len(seq_exp) || seq_exp[si].key != bkv.key { return false, nil }
				if bkv.key == tape.TEXT_KEY && si + 1 < len(seq_exp) && seq_exp[si + 1].key == tape.TEXT_KEY {
					if built.nodes[bkv.node].kind >= .Array { return false, nil }
					clear(&sc.buf_c)
					has_raw := false
					for si < len(seq_exp) && seq_exp[si].key == tape.TEXT_KEY {
						en_t := exp.nodes[seq_exp[si].node]
						if en_t.kind == .Plain {
							has_raw = true
						} else if en_t.kind >= .Array {
							return false, nil
						} else {
							t := xml_node_scalar_text(exp, seq_exp[si].node, &sc.buf_a) or_return
							append(&sc.buf_c, t) or_return
						}
						si += 1
					}
					if !has_raw {
						bt := xml_node_scalar_text(built, bkv.node, &sc.buf_b) or_return
						if string(sc.buf_c[:]) != bt { return false, nil }
					}
				} else {
					append(&work, Xml_Verify_Pair{ea = seq_exp[si].node, ba = bkv.node}) or_return
					si += 1
				}
			}
		}
		if si != len(seq_exp) { return false, nil }
		for g in groups {
			if g.used != len(g.elems) { return false, nil }
		}
	}
	return true, nil
}

@(private = "file")
is_xmlns_attr_name :: proc "contextless" (name: string) -> bool {
	return name == "xmlns" || (len(name) > 6 && name[:6] == "xmlns:")
}

@(private = "file")
xml_has_xmlns_edit :: proc(ov: ^Overlay) -> bool {
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in edit.dynamic_iter_next(&it) {
		if !n.has_edits { continue }
		for f in n.facts {
			if f.kind == .Attribute && is_xmlns_attr_name(f.attr) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
Ns_Binding :: struct {
	prefix, uri: string,
}

@(private = "file")
Ns_Frame :: struct {
	bn, ba:        tape.Node_Index,
	base_ns_mark:  int,
	built_ns_mark: int,
	skip_self_ns:  bool,
	entered:       bool,
}

@(private = "file")
push_xmlns_bindings :: proc(doc: ^tape.Document, node: tape.Node_Index, buf: ^[dynamic]u8, stack: ^[dynamic]Ns_Binding, alloc: runtime.Allocator) -> runtime.Allocator_Error {
	for f in tape.facts_of(doc, node) {
		if f.kind != .Attribute { continue }
		nk, nv := tape.attribute(doc, f)
		k, kst := tape.decode_text_into(doc, nk, buf)
		if kst == .Out_Of_Memory { return .Out_Of_Memory }
		if kst != .Ok || len(k) <= 6 || k[:6] != "xmlns:" { continue }
		pfx_raw := k[6:]
		pfx, perr := strings.clone(pfx_raw, alloc)
		if perr != nil { return perr }
		v, vst := tape.decode_text_into(doc, nv, buf)
		if vst == .Out_Of_Memory { delete(pfx, alloc); return .Out_Of_Memory }
		if vst != .Ok { delete(pfx, alloc); continue }
		uri, uerr := strings.clone(v, alloc)
		if uerr != nil { delete(pfx, alloc); return uerr }
		if _, aerr := append(stack, Ns_Binding{prefix = pfx, uri = uri}); aerr != nil {
			delete(pfx, alloc)
			delete(uri, alloc)
			return aerr
		}
	}
	return nil
}

@(private = "file")
pop_xmlns_bindings :: proc(stack: ^[dynamic]Ns_Binding, mark: int, alloc: runtime.Allocator) {
	for len(stack) > mark {
		top := pop(stack)
		delete(top.prefix, alloc)
		delete(top.uri, alloc)
	}
}

@(private = "file")
resolve_xmlns_prefix :: proc "contextless" (stack: []Ns_Binding, prefix: string) -> (uri: string, ok: bool) {
	for i := len(stack) - 1; i >= 0; i -= 1 {
		if stack[i].prefix == prefix {
			return stack[i].uri, len(stack[i].uri) > 0
		}
	}
	return "", false
}

@(private = "file")
xml_same_attr_namespaces :: proc(
	base, built: ^tape.Document,
	bn, ba: tape.Node_Index,
	base_ns, built_ns: []Ns_Binding,
	sc: ^Xml_Verify_Scratch,
) -> (ok: bool, err: runtime.Allocator_Error) {
	for f in tape.facts_of(base, bn) {
		if f.kind != .Attribute { continue }
		nk, _ := tape.attribute(base, f)
		k, kst := tape.decode_text_into(base, nk, &sc.buf_a)
		if kst == .Out_Of_Memory { return false, .Out_Of_Memory }
		if kst != .Ok { continue }
		colon := strings.index_byte(k, ':')
		if colon <= 0 { continue }
		pfx := k[:colon]
		if pfx == "xmlns" || pfx == "xml" { continue }
		// Check whether an attribute with the same prefix still exists on `ba` in `built`.
		survives := false
		for bf in tape.facts_of(built, ba) {
			if bf.kind != .Attribute { continue }
			bnk, _ := tape.attribute(built, bf)
			bk, bkst := tape.decode_text_into(built, bnk, &sc.buf_b)
			if bkst == .Out_Of_Memory { return false, .Out_Of_Memory }
			if bkst != .Ok { continue }
			if bk == k {
				survives = true
				break
			}
		}
		if !survives { continue }
		buri, bok := resolve_xmlns_prefix(base_ns, pfx)
		auri, aok := resolve_xmlns_prefix(built_ns, pfx)
		if bok != aok || buri != auri {
			return false, nil
		}
	}
	return true, nil
}

// Verifies that every surviving base element and surviving prefixed attribute resolves to the exact same
// namespace URI in `built` as in `ov.base`.
@(private = "file")
xml_verify_namespaces :: proc(ov: ^Overlay, built: ^tape.Document, sc: ^Xml_Verify_Scratch, alloc: runtime.Allocator) -> (ok: bool, err: runtime.Allocator_Error) {
	base := ov.base
	if len(base.nodes) == 0 || len(built.nodes) == 0 {
		return true, nil
	}
	base_ns := make([dynamic]Ns_Binding, 0, 8, alloc) or_return
	defer {
		pop_xmlns_bindings(&base_ns, 0, alloc)
		delete(base_ns)
	}
	built_ns := make([dynamic]Ns_Binding, 0, 8, alloc) or_return
	defer {
		pop_xmlns_bindings(&built_ns, 0, alloc)
		delete(built_ns)
	}

	work := make([dynamic]Ns_Frame, 0, 16, alloc) or_return
	defer delete(work)
	append(&work, Ns_Frame{bn = tape.ROOT, ba = tape.ROOT}) or_return

	Exp_Elem :: struct {
		key:          string,
		bn:           tape.Node_Index,
		skip_self_ns: bool,
	}

	for len(work) > 0 {
		top := &work[len(work) - 1]
		if top.entered {
			pop_xmlns_bindings(&base_ns, top.base_ns_mark, alloc)
			pop_xmlns_bindings(&built_ns, top.built_ns_mark, alloc)
			pop(&work)
			continue
		}
		top.entered = true
		top.base_ns_mark = len(base_ns)
		top.built_ns_mark = len(built_ns)

		bn, ba, skip_self := top.bn, top.ba, top.skip_self_ns
		if bn != tape.ROOT {
			push_xmlns_bindings(base, bn, &sc.buf_a, &base_ns, alloc) or_return
			push_xmlns_bindings(built, ba, &sc.buf_b, &built_ns, alloc) or_return
			if !skip_self {
				bu, bp := tape.namespace(base, bn)
				au, ap := tape.namespace(built, ba)
				if bp != ap || bu != au {
					return false, nil
				}
			}
			attrs_ok := xml_same_attr_namespaces(base, built, bn, ba, base_ns[:], built_ns[:], sc) or_return
			if !attrs_ok {
				return false, nil
			}
		}

		if base.nodes[bn].kind != .Object || built.nodes[ba].kind != .Object {
			continue
		}

		base_kids := xml_collect_children(base, bn, &sc.buf_a, alloc) or_return
		defer xml_destroy_kvs(&base_kids, alloc)
		built_kids := xml_collect_children(built, ba, &sc.buf_b, alloc) or_return
		defer xml_destroy_kvs(&built_kids, alloc)

		d: ^edit.Container_Delta
		if _, cn, has_ed := edit.find_edited_child(ov, bn); has_ed && cn.state == .Container_Delta {
			d = cn.delta
		}

		expected := make([dynamic]Exp_Elem, 0, len(base_kids), alloc) or_return
		defer delete(expected)
		replaced_groups := make([dynamic]string, 0, 2, alloc) or_return
		defer delete(replaced_groups)

		add_base_child :: proc(
			ov: ^Overlay,
			base: ^tape.Document,
			kv: Xml_KV,
			eff_key: string,
			renamed: bool,
			expected: ^[dynamic]Exp_Elem,
			replaced_groups: ^[dynamic]string,
			alloc: runtime.Allocator,
		) -> runtime.Allocator_Error {
			if eff_key == tape.TEXT_KEY { return nil }
			if slice.contains(replaced_groups[:], eff_key) { return nil }
			if _, ch_n, has_ch := edit.find_edited_child(ov, kv.node); has_ch && ch_n.state == .Replaced {
				if ch_n.val.kind == .Array {
					append(replaced_groups, eff_key) or_return
					return nil
				}
				append(expected, Exp_Elem{key = eff_key, bn = tape.NO_NODE}) or_return
				return nil
			}
			if base.nodes[kv.node].kind == .Array {
				ar := tape.Reader{doc = base}
				ait, ap, acerr := tape.children(ar, kv.node, alloc, .Group)
				if acerr != nil { return acerr }
				defer tape.destroy_children(&ait)
				if ap == .Found {
					for {
						_, ev, anp := tape.next_child(ar, &ait, .Group)
						if anp != .Found { break }
						ev_bn := ev
						if _, ev_n, has_ev := edit.find_edited_child(ov, ev); has_ev && ev_n.state == .Replaced {
							ev_bn = tape.NO_NODE
						}
						append(expected, Exp_Elem{key = eff_key, bn = ev_bn, skip_self_ns = renamed}) or_return
					}
				}
				return nil
			}
			append(expected, Exp_Elem{key = eff_key, bn = kv.node, skip_self_ns = renamed}) or_return
			return nil
		}

		add_ins_child :: proc(
			ov: ^Overlay,
			ins: edit.Member_Insert,
			expected: ^[dynamic]Exp_Elem,
			replaced_groups: ^[dynamic]string,
		) -> runtime.Allocator_Error {
			if ins.key == tape.TEXT_KEY { return nil }
			if ins_n, ok_in := edit.get_node(ov, ins.value); ok_in && ins_n.state == .Replaced && ins_n.val.kind == .Array {
				if !slice.contains(replaced_groups[:], ins.key) {
					append(replaced_groups, ins.key) or_return
				}
				return nil
			}
			append(expected, Exp_Elem{key = ins.key, bn = tape.NO_NODE}) or_return
			return nil
		}

		if d != nil && len(d.order) > 0 {
			n_base := len(base_kids)
			for slot in d.order {
				si := int(slot)
				if si < n_base {
					kv := base_kids[si]
					del, ren_to, ren := edit.base_delta_status(d, kv.key, slot, true)
					if del { continue }
					eff_key := ren_to if ren else kv.key
					add_base_child(ov, base, kv, eff_key, ren, &expected, &replaced_groups, alloc) or_return
				} else {
					ii := si - n_base
					if ii < len(d.inserted_members) {
						add_ins_child(ov, d.inserted_members[ii], &expected, &replaced_groups) or_return
					}
				}
			}
		} else {
			for kv, bi in base_kids {
				if d != nil {
					for ins in d.inserted_members {
						if ins.at == bi {
							add_ins_child(ov, ins, &expected, &replaced_groups) or_return
						}
					}
					del, ren_to, ren := edit.base_delta_status(d, kv.key, u32(bi), true)
					if del { continue }
					eff_key := ren_to if ren else kv.key
					add_base_child(ov, base, kv, eff_key, ren, &expected, &replaced_groups, alloc) or_return
				} else {
					add_base_child(ov, base, kv, kv.key, false, &expected, &replaced_groups, alloc) or_return
				}
			}
			if d != nil {
				for ins in d.inserted_members {
					if ins.at < 0 || ins.at >= len(base_kids) {
						add_ins_child(ov, ins, &expected, &replaced_groups) or_return
					}
				}
			}
		}

		// Pair `expected` elements with non-`#text`, non-replaced-group elements of `built_kids`.
		pairs := make([dynamic]Ns_Frame, 0, len(expected), alloc) or_return
		defer delete(pairs)
		ei := 0
		for bkv in built_kids {
			if bkv.key == tape.TEXT_KEY || slice.contains(replaced_groups[:], bkv.key) {
				continue
			}
			if ei >= len(expected) || expected[ei].key != bkv.key {
				break
			}
			ex := expected[ei]
			ei += 1
			if ex.bn != tape.NO_NODE {
				append(&pairs, Ns_Frame{bn = ex.bn, ba = bkv.node, skip_self_ns = ex.skip_self_ns}) or_return
			}
		}
		for i := len(pairs) - 1; i >= 0; i -= 1 {
			append(&work, pairs[i]) or_return
		}
	}
	return true, nil
}
