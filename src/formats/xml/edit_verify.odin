package xml

import "base:runtime"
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
}

@(private)
xml_reread_verify :: proc(ov: ^Overlay, spec: Spec, out: []u8, opts: Edit_Options, allocator: runtime.Allocator) -> Edit_Error {
	if ov == nil || ov.base == nil || len(ov.base.nodes) == 0 {
		return nil
	}
	bopts := Options{budget = opts.budget}
	if bopts.budget.depth != 0 && bopts.budget.depth < 256 {
		bopts.budget.depth = 256
	}
	built, berr := build(out, spec, bopts, allocator)
	if berr != nil {
		if aerr, is_oom := berr.(runtime.Allocator_Error); is_oom {
			return aerr
		}
		return edit.refuse(.Invalid_Result, "edited output failed XML parse")
	}
	defer tape.destroy_document(&built)

	root_h := edit.ensure_root(ov) or_return
	exp, merr := edit.materialize_subtree(ov, root_h, tape.ROOT, {flags = {.Attributes}}, allocator)
	if merr != nil {
		return merr
	}
	defer tape.destroy_document(&exp)

	sc := Xml_Verify_Scratch{
		buf_a = make([dynamic]u8, 0, 128, allocator) or_return,
		buf_b = make([dynamic]u8, 0, 128, allocator) or_return,
	}
	defer {
		delete(sc.buf_a)
		delete(sc.buf_b)
	}
	ok := xml_verify_docs(&exp, &built, &sc, allocator) or_return
	if !ok {
		return edit.refuse(.Invalid_Result, "edited XML reads back as a different tree structure")
	}
	return nil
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
			return false, nil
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
				append(&work, Xml_Verify_Pair{ea = seq_exp[si].node, ba = bkv.node}) or_return
				si += 1
			}
		}
		if si != len(seq_exp) { return false, nil }
		for g in groups {
			if g.used != len(g.elems) { return false, nil }
		}
	}
	return true, nil
}
