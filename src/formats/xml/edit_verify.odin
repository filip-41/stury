package xml

import "base:runtime"
import "core:container/handle_map"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/codec/markup"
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
	has_base_ref, has_xmlns := xml_edit_ns_flags(ov)
	ok := xml_verify_docs(&exp, &built, &sc, has_base_ref, allocator) or_return
	if !ok {
		return true, edit.refuse(.Invalid_Result, "edited XML reads back as a different tree structure")
	}
	if has_base_ref || has_xmlns {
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
xml_same_attrs :: proc(exp: ^tape.Document, ea: tape.Node_Index, built: ^tape.Document, ba: tape.Node_Index, sc: ^Xml_Verify_Scratch, allow_hoisted_xmlns: bool, alloc: runtime.Allocator) -> (same: bool, err: runtime.Allocator_Error) {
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
	less_attr :: proc(a, b: Attr_KV) -> bool {
		return a.k < b.k || (a.k == b.k && a.v < b.v)
	}
	base_sort.by(ea_list[:], less_attr)
	base_sort.by(ba_list[:], less_attr)
	if !allow_hoisted_xmlns {
		if len(ea_list) != len(ba_list) { return false, nil }
		for a, i in ea_list {
			if a.k != ba_list[i].k || a.v != ba_list[i].v { return false, nil }
		}
		return true, nil
	}
	// When `Base_Ref` moves hoist inherited `xmlns` bindings onto `ba`, `ba_list` may carry
	// extra `xmlns` / `xmlns:*` attrs not materialized on `ea` (checked by `xml_verify_namespaces`).
	ei := 0
	for b in ba_list {
		if ei < len(ea_list) && ea_list[ei].k == b.k && ea_list[ei].v == b.v {
			ei += 1
		} else if markup.is_xmlns_attr(b.k) {
			continue
		} else {
			return false, nil
		}
	}
	return ei == len(ea_list), nil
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
xml_verify_docs :: proc(exp, built: ^tape.Document, sc: ^Xml_Verify_Scratch, allow_hoisted_xmlns: bool, alloc: runtime.Allocator) -> (ok: bool, err: runtime.Allocator_Error) {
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
			same_a := xml_same_attrs(exp, it.ea, built, it.ba, sc, allow_hoisted_xmlns, alloc) or_return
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
xml_edit_ns_flags :: proc(ov: ^Overlay) -> (has_base_ref, has_xmlns: bool) {
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in edit.dynamic_iter_next(&it) {
		if !n.has_edits { continue }
		if n.base_ref != tape.NO_NODE || (n.state == .Replaced && n.val.kind == .Base_Ref) {
			has_base_ref = true
		}
		for f in n.facts {
			if f.kind == .Attribute && markup.is_xmlns_attr(f.attr) {
				has_xmlns = true
				break
			}
		}
		if has_base_ref && has_xmlns { break }
	}
	return has_base_ref, has_xmlns
}

@(private = "file")
Ns_Binding :: struct {
	prefix, uri: string,
}

@(private = "file")
Ns_Frame :: struct {
	bn, ba:        tape.Node_Index,
	h:             edit.Handle,
	base_ns_mark:  int,
	built_ns_mark: int,
	skip_self_ns:  bool,
	moved:         bool,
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

// Pushes ancestor `xmlns:*` bindings of `node` onto `stack` from outermost to nearest.
@(private = "file")
push_ancestor_xmlns_bindings :: proc(doc: ^tape.Document, node: tape.Node_Index, buf: ^[dynamic]u8, stack: ^[dynamic]Ns_Binding, alloc: runtime.Allocator) -> runtime.Allocator_Error {
	ancs := make([dynamic]tape.Node_Index, 0, 8, alloc) or_return
	defer delete(ancs)
	if doc.ext != nil {
		if m, ok := &doc.ext.format.(tape.Markup_Ext); ok && len(m.scopes) > 0 {
			lo, hi := 0, len(m.scopes)
			for lo < hi {
				mid := lo + (hi - lo) >> 1
				if m.scopes[mid].node < node { lo = mid + 1 } else { hi = mid }
			}
			for sc := u32(lo) - 1 if lo > 0 else tape.NO_SCOPE; sc != tape.NO_SCOPE; sc = m.scopes[sc].parent {
				s := m.scopes[sc]
				if s.end > node && s.node != tape.ROOT {
					append(&ancs, s.node) or_return
				}
			}
			#reverse for anc in ancs {
				push_xmlns_bindings(doc, anc, buf, stack, alloc) or_return
			}
			return nil
		}
	}
	for cur := int(node) - 1; cur >= 1; cur -= 1 {
		cn := tape.Node_Index(cur)
		nd := doc.nodes[cn]
		if nd.kind > .Plain && u64(cn) + u64(nd.n) > u64(node) {
			if nd.kind == .Array && cur > 0 && doc.nodes[cur - 1].role == .Key { continue }
			append(&ancs, cn) or_return
		}
	}
	#reverse for anc in ancs {
		push_xmlns_bindings(doc, anc, buf, stack, alloc) or_return
	}
	return nil
}

// Collects non-`#text` child elements of `obj`, unwrapping grouped `.Array` wrappers in group order.
@(private = "file")
xml_collect_elements :: proc(doc: ^tape.Document, obj: tape.Node_Index, buf: ^[dynamic]u8, alloc: runtime.Allocator) -> (out: [dynamic]Xml_KV, err: runtime.Allocator_Error) {
	out = make([dynamic]Xml_KV, 0, 8, alloc) or_return
	defer if err != nil { xml_destroy_kvs(&out, alloc) }
	r := tape.Reader{doc = doc}
	it, p, cerr := tape.children(r, obj, alloc, .Group)
	if cerr != nil { return out, cerr }
	defer tape.destroy_children(&it)
	if p != .Found { return out, nil }
	for {
		kn, vn, np := tape.next_child(r, &it, .Group)
		if np != .Found { break }
		ks := ""
		if kn != tape.NO_NODE {
			s, st := tape.decode_text_into(doc, doc.nodes[kn], buf)
			if st == .Out_Of_Memory { return out, .Out_Of_Memory }
			if st == .Ok { ks = s }
		}
		if ks == tape.TEXT_KEY { continue }
		if doc.nodes[vn].kind == .Array {
			ait, ap, acerr := tape.children(r, vn, alloc, .Group)
			if acerr != nil { return out, acerr }
			defer tape.destroy_children(&ait)
			if ap == .Found {
				for {
					_, ev, anp := tape.next_child(r, &ait, .Group)
					if anp != .Found { break }
					cp, aerr := strings.clone(ks, alloc)
					if aerr != nil { return out, aerr }
					if _, perr := append(&out, Xml_KV{cp, ev}); perr != nil {
						delete(cp, alloc)
						return out, perr
					}
				}
			}
		} else {
			cp, aerr := strings.clone(ks, alloc)
			if aerr != nil { return out, aerr }
			if _, perr := append(&out, Xml_KV{cp, vn}); perr != nil {
				delete(cp, alloc)
				return out, perr
			}
		}
	}
	return out, nil
}

@(private = "file")
Ns_Exp_Elem :: struct {
	key:          string,
	bn:           tape.Node_Index,
	h:            edit.Handle,
	skip_self_ns: bool,
	moved:        bool,
}

@(private = "file")
ns_add_handle_child :: proc(
	ov: ^Overlay,
	key: string,
	ch: edit.Handle,
	base_val: tape.Node_Index,
	skip_self: bool,
	expected: ^[dynamic]Ns_Exp_Elem,
) -> runtime.Allocator_Error {
	if key == tape.TEXT_KEY { return nil }
	if ch == edit.NO_HANDLE {
		append(expected, Ns_Exp_Elem{key = key, bn = base_val, skip_self_ns = skip_self}) or_return
		return nil
	}
	cn, cok := edit.get_node(ov, ch)
	if !cok {
		append(expected, Ns_Exp_Elem{key = key, bn = tape.NO_NODE}) or_return
		return nil
	}
	if cn.state == .Replaced && cn.val.kind == .Array {
		for eh in cn.elems {
			en, eok := edit.get_node(ov, eh)
			if !eok {
				append(expected, Ns_Exp_Elem{key = key, bn = tape.NO_NODE}) or_return
				continue
			}
			src_bn := edit.node_base_container(en)
			append(expected, Ns_Exp_Elem{key = key, bn = src_bn, h = eh, moved = src_bn != tape.NO_NODE}) or_return
		}
		return nil
	}
	src_bn := edit.node_base_container(cn)
	moved := src_bn != tape.NO_NODE && (cn.base_ref != tape.NO_NODE || (cn.state == .Replaced && cn.val.kind == .Base_Ref)) && src_bn != cn.base
	append(expected, Ns_Exp_Elem{key = key, bn = src_bn, h = ch, skip_self_ns = skip_self, moved = moved}) or_return
	return nil
}

@(private = "file")
ns_add_base_child :: proc(
	ov: ^Overlay,
	base: ^tape.Document,
	kv: Xml_KV,
	eff_key: string,
	renamed: bool,
	expected: ^[dynamic]Ns_Exp_Elem,
	alloc: runtime.Allocator,
) -> runtime.Allocator_Error {
	if eff_key == tape.TEXT_KEY { return nil }
	if ch, ch_n, has_ch := edit.find_edited_child(ov, kv.node); has_ch && (ch_n.state == .Replaced || ch_n.base_ref != tape.NO_NODE) {
		return ns_add_handle_child(ov, eff_key, ch, kv.node, renamed, expected)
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
				if ev_h, _, has_ev := edit.find_edited_child(ov, ev); has_ev {
					ns_add_handle_child(ov, eff_key, ev_h, ev, renamed, expected) or_return
				} else {
					append(expected, Ns_Exp_Elem{key = eff_key, bn = ev, skip_self_ns = renamed}) or_return
				}
			}
		}
		return nil
	}
	append(expected, Ns_Exp_Elem{key = eff_key, bn = kv.node, skip_self_ns = renamed}) or_return
	return nil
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

		bn, ba, h, skip_self := top.bn, top.ba, top.h, top.skip_self_ns
		if bn != tape.ROOT {
			if top.moved && bn != tape.NO_NODE {
				push_ancestor_xmlns_bindings(base, bn, &sc.buf_a, &base_ns, alloc) or_return
			}
			if bn != tape.NO_NODE {
				push_xmlns_bindings(base, bn, &sc.buf_a, &base_ns, alloc) or_return
			}
			push_xmlns_bindings(built, ba, &sc.buf_b, &built_ns, alloc) or_return
			if bn != tape.NO_NODE {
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
		}

		if (bn != tape.NO_NODE && base.nodes[bn].kind != .Object) || built.nodes[ba].kind != .Object {
			continue
		}
		if bn == tape.NO_NODE && (h == edit.NO_HANDLE || edit.node_kind(ov, h) != .Object) {
			continue
		}

		built_kids := xml_collect_elements(built, ba, &sc.buf_b, alloc) or_return
		defer xml_destroy_kvs(&built_kids, alloc)

		expected := make([dynamic]Ns_Exp_Elem, 0, len(built_kids), alloc) or_return
		defer delete(expected)

		ms: []edit.Effective_Member
		owned_keys: []string
		defer edit.destroy_effective_members(ms, owned_keys, alloc)
		base_kids: [dynamic]Xml_KV
		defer xml_destroy_kvs(&base_kids, alloc)

		if bn == tape.NO_NODE {
			ms, owned_keys = edit.effective_members(ov, h, alloc) or_return
			for m in ms {
				ns_add_handle_child(ov, m.key, m.handle, m.base_val, false, &expected) or_return
			}
		} else {
			base_kids = xml_collect_children(base, bn, &sc.buf_a, alloc) or_return

			d: ^edit.Container_Delta
			if h != edit.NO_HANDLE {
				if hn, hok := edit.get_node(ov, h); hok && hn.state == .Container_Delta {
					d = hn.delta
				}
			} else if _, cn, has_ed := edit.find_edited_child(ov, bn); has_ed && cn.state == .Container_Delta {
				d = cn.delta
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
						ns_add_base_child(ov, base, kv, eff_key, ren, &expected, alloc) or_return
					} else {
						ii := si - n_base
						if ii < len(d.inserted_members) {
							ins := d.inserted_members[ii]
							ns_add_handle_child(ov, ins.key, ins.value, tape.NO_NODE, false, &expected) or_return
						}
					}
				}
			} else {
				for kv, bi in base_kids {
					if d != nil {
						for ins in d.inserted_members {
							if ins.at == bi {
								ns_add_handle_child(ov, ins.key, ins.value, tape.NO_NODE, false, &expected) or_return
							}
						}
						del, ren_to, ren := edit.base_delta_status(d, kv.key, u32(bi), true)
						if del { continue }
						eff_key := ren_to if ren else kv.key
						ns_add_base_child(ov, base, kv, eff_key, ren, &expected, alloc) or_return
					} else {
						ns_add_base_child(ov, base, kv, kv.key, false, &expected, alloc) or_return
					}
				}
				if d != nil {
					for ins in d.inserted_members {
						if ins.at < 0 || ins.at >= len(base_kids) {
							ns_add_handle_child(ov, ins.key, ins.value, tape.NO_NODE, false, &expected) or_return
						}
					}
				}
			}
		}

		// Pair each `expected` element with the next unused `built_kids` element of the same tag name in O(M).
		head_by_key := make(map[string]int, len(built_kids), alloc) or_return
		defer delete(head_by_key)
		next_same := make([]int, len(built_kids), alloc) or_return
		defer delete(next_same, alloc)
		for i := len(built_kids) - 1; i >= 0; i -= 1 {
			k := built_kids[i].key
			prev_head, has := head_by_key[k]
			next_same[i] = prev_head if has else -1
			if _, merr := map_insert(&head_by_key, k, i); merr != nil {
				return false, merr
			}
		}
		pairs := make([dynamic]Ns_Frame, 0, len(expected), alloc) or_return
		defer delete(pairs)
		for ex in expected {
			if idx, has := head_by_key[ex.key]; has && idx >= 0 {
				head_by_key[ex.key] = next_same[idx]
				if ex.bn != tape.NO_NODE || ex.h != edit.NO_HANDLE {
					append(&pairs, Ns_Frame{bn = ex.bn, ba = built_kids[idx].node, h = ex.h, skip_self_ns = ex.skip_self_ns, moved = ex.moved}) or_return
				}
			}
		}
		for i := len(pairs) - 1; i >= 0; i -= 1 {
			append(&work, pairs[i]) or_return
		}
	}
	return true, nil
}
