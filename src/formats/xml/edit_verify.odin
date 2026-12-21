package xml

import "base:runtime"
import "core:container/handle_map"
import "core:strings"
import base_sort "stury:lib/base/sort"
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
	bopts := Options{budget = opts.budget, tolerate = opts.tolerate}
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

// Compares two attribute lists modulo ordering, sorting both input slices in place.
// When `allow_extra_xmlns` is true, extra `xmlns` / `xmlns:*` attributes in `got`
// (hoisted during `Base_Ref` moves) are ignored.
@(private = "file")
same_sorted_attrs :: proc(exp, got: []markup.Attr_KV, allow_extra_xmlns := false) -> bool {
	base_sort.by(exp, markup.less_attr)
	base_sort.by(got, markup.less_attr)
	if !allow_extra_xmlns {
		if len(exp) != len(got) { return false }
		for a, i in exp {
			if a != got[i] { return false }
		}
		return true
	}
	ei := 0
	for b in got {
		if ei < len(exp) && exp[ei] == b {
			ei += 1
		} else if _, is_ns := tape.xmlns_prefix(b.name); is_ns {
			continue
		} else {
			return false
		}
	}
	return ei == len(exp)
}

@(private = "file")
xml_same_attrs :: proc(exp: ^tape.Document, ea: tape.Node_Index, built: ^tape.Document, ba: tape.Node_Index, sc: ^Xml_Verify_Scratch, allow_hoisted_xmlns: bool, alloc: runtime.Allocator) -> (same: bool, err: runtime.Allocator_Error) {
	ea_list := markup.collect_doc_attrs(exp, ea, &sc.buf_a, alloc) or_return
	defer markup.destroy_attr_kvs(&ea_list, alloc)
	ba_list := markup.collect_doc_attrs(built, ba, &sc.buf_b, alloc) or_return
	defer markup.destroy_attr_kvs(&ba_list, alloc)
	return same_sorted_attrs(ea_list[:], ba_list[:], allow_hoisted_xmlns), nil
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
	for n, _ in handle_map.dynamic_iterate(&it) {
		if !n.has_edits { continue }
		if n.base_ref != tape.NO_NODE || (n.state == .Replaced && n.val.kind == .Base_Ref) {
			has_base_ref = true
		}
		for f in n.facts {
			if f.kind == .Attribute {
				if _, is_ns := tape.xmlns_prefix(f.attr); is_ns {
					has_xmlns = true
					break
				}
			}
		}
		if has_base_ref && has_xmlns { break }
	}
	return has_base_ref, has_xmlns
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
resolve_xmlns_prefix :: proc "contextless" (entries: []Xml_Ns_Entry, prefix: string) -> (uri: string, ok: bool) {
	u, found := ns_stack_resolve(entries, prefix)
	return u, found && len(u) > 0
}

// Pushes `xmlns:*` attribute facts of `node` onto `s`.
@(private = "file")
ns_stack_push_doc_attrs :: proc(
	s: ^Xml_Ns_Stack,
	doc: ^tape.Document,
	node: tape.Node_Index,
	buf: ^[dynamic]u8,
) -> runtime.Allocator_Error {
	alloc := s.entries.allocator
	for f in tape.facts_of(doc, node) {
		if f.kind != .Attribute { continue }
		nk, nv := tape.attribute(doc, f)
		k, kst := tape.decode_text_into(doc, nk, buf)
		if kst == .Out_Of_Memory { return .Out_Of_Memory }
		if kst != .Ok { continue }
		pfx, pok := tape.xmlns_prefix(k)
		if !pok || len(pfx) == 0 { continue }
		// Copy prefix out of `buf` before decoding value into `buf`.
		pfx_buf: [64]u8 = ---
		pfx_copy := pfx
		pfx_owned := ""
		if len(pfx) <= len(pfx_buf) {
			copy(pfx_buf[:len(pfx)], pfx)
			pfx_copy = string(pfx_buf[:len(pfx)])
		} else {
			pfx_owned = strings.clone(pfx, alloc) or_return
			pfx_copy = pfx_owned
		}
		defer if len(pfx_owned) > 0 { delete(pfx_owned, alloc) }
		v, vst := tape.decode_text_into(doc, nv, buf)
		if vst == .Out_Of_Memory { return .Out_Of_Memory }
		if vst != .Ok { continue }
		ns_stack_push(s, pfx_copy, v, 0) or_return
	}
	return nil
}

@(private = "file")
xml_same_attr_namespaces :: proc(
	base, built: ^tape.Document,
	bn, ba: tape.Node_Index,
	base_ns, built_ns: []Xml_Ns_Entry,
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
push_ancestor_xmlns_bindings :: proc(doc: ^tape.Document, node: tape.Node_Index, buf: ^[dynamic]u8, stack: ^Xml_Ns_Stack, alloc: runtime.Allocator) -> runtime.Allocator_Error {
	ancs := make([dynamic]tape.Node_Index, 0, 8, alloc) or_return
	defer delete(ancs)
	if doc.ext != nil {
		if m, ok := &doc.ext.format.(tape.Markup_Ext); ok && len(m.scopes) > 0 {
			for sc := tape.markup_scope_at(m, node, false); sc != tape.NO_SCOPE; sc = m.scopes[sc].parent {
				s := m.scopes[sc]
				if s.end > node && s.node != tape.ROOT {
					append(&ancs, s.node) or_return
				}
			}
			#reverse for anc in ancs {
				ns_stack_push_doc_attrs(stack, doc, anc, buf) or_return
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
		ns_stack_push_doc_attrs(stack, doc, anc, buf) or_return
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
	base_ns, built_ns: Xml_Ns_Stack
	ns_stack_init(&base_ns, alloc)
	defer ns_stack_destroy(&base_ns)
	ns_stack_init(&built_ns, alloc)
	defer ns_stack_destroy(&built_ns)

	work := make([dynamic]Ns_Frame, 0, 16, alloc) or_return
	defer delete(work)
	append(&work, Ns_Frame{bn = tape.ROOT, ba = tape.ROOT}) or_return

	for len(work) > 0 {
		top := &work[len(work) - 1]
		if top.entered {
			ns_stack_pop_to(&base_ns, top.base_ns_mark)
			ns_stack_pop_to(&built_ns, top.built_ns_mark)
			pop(&work)
			continue
		}
		top.entered = true
		top.base_ns_mark = ns_stack_mark(&base_ns)
		top.built_ns_mark = ns_stack_mark(&built_ns)

		bn, ba, h, skip_self := top.bn, top.ba, top.h, top.skip_self_ns
		if bn != tape.ROOT {
			if top.moved && bn != tape.NO_NODE {
				push_ancestor_xmlns_bindings(base, bn, &sc.buf_a, &base_ns, alloc) or_return
			}
			if bn != tape.NO_NODE {
				ns_stack_push_doc_attrs(&base_ns, base, bn, &sc.buf_a) or_return
			}
			ns_stack_push_doc_attrs(&built_ns, built, ba, &sc.buf_b) or_return
			if bn != tape.NO_NODE {
				if !skip_self {
					bu, bp := tape.namespace(base, bn)
					au, ap := tape.namespace(built, ba)
					if bp != ap || bu != au {
						return false, nil
					}
				}
				attrs_ok := xml_same_attr_namespaces(base, built, bn, ba, base_ns.entries[:], built_ns.entries[:], sc) or_return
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
		owned_keys: string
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
