// Cold `.Group`-mode document helpers for `walk_document_node` (grouped sibling buckets and synthetic array documents).
package check

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

@(private)
Group_Bucket :: struct {
	kt:   tape.Token,
	vals: []tape.Node_Index,
}

@(private)
free_grouped :: proc(h: ^Checker, buckets: []Group_Bucket) {
	for gb in buckets {
		delete(gb.vals, h.scratch)
	}
	delete(buckets, h.scratch)
}

@(private)
free_synthetic_doc :: proc(h: ^Checker, sdoc: ^tape.Document) {
	if sdoc == nil { return }
	delete(sdoc.nodes, h.scratch)
	delete(sdoc.facts, h.scratch)
	delete(sdoc.counts, h.scratch)
	free(sdoc, h.scratch)
}

@(private)
build_synthetic_array_doc :: proc(h: ^Checker, src_doc: ^tape.Document, vals: []tape.Node_Index) -> (res: ^tape.Document, ok: bool) {
	total := 1
	for v in vals {
		vn := src_doc.nodes[v]
		total += int(vn.n) if (vn.kind == .Object || vn.kind == .Array) else 1
	}
	nodes, nerr := make([]tape.Node, total, h.scratch)
	sdoc, derr := new(tape.Document, h.scratch)
	counts := make([dynamic]tape.Child_Count, h.scratch)
	facts := make([dynamic]tape.Fact, h.scratch)
	defer if !ok {
		delete(facts)
		delete(counts)
		delete(nodes, h.scratch)
		free(sdoc, h.scratch)
	}
	if nerr != nil || derr != nil {
		h.fatal = .No_Memory
		return nil, false
	}
	sp := u16(len(vals))
	if len(vals) >= int(tape.MAX_CHILDREN) {
		sp = tape.MAX_CHILDREN
		if _, cerr := append(&counts, tape.Child_Count{node = 0, count = u32(len(vals))}); cerr != nil {
			h.fatal = .No_Memory
			return nil, false
		}
	}
	nodes[0] = {lo = src_doc.nodes[vals[0]].lo if len(vals) > 0 else 0, n = u32(total), kind = .Array, role = .Value, spelling = sp}
	present: tape.Facts
	pos := 1
	for v in vals {
		vn := src_doc.nodes[v]
		sz := int(vn.n) if (vn.kind == .Object || vn.kind == .Array) else 1
		copy(nodes[pos:][:sz], src_doc.nodes[v:][:sz])
		v_end := v + tape.Node_Index(sz)
		if len(src_doc.facts) > 0 {
			lo, hi := 0, len(src_doc.facts)
			for lo < hi {
				mid := (lo + hi) / 2
				if src_doc.facts[mid].node < v { lo = mid + 1 } else { hi = mid }
			}
			for fi := lo; fi < len(src_doc.facts) && src_doc.facts[fi].node < v_end; fi += 1 {
				f := src_doc.facts[fi]
				f.node = tape.Node_Index(pos) + (f.node - v)
				present += {f.kind}
				if _, ferr := append(&facts, f); ferr != nil {
					h.fatal = .No_Memory
					return nil, false
				}
			}
		}
		for cc in src_doc.counts {
			if cc.node >= v && cc.node < v_end {
				if _, cerr := append(&counts, tape.Child_Count{node = tape.Node_Index(pos) + (cc.node - v), count = cc.count}); cerr != nil {
					h.fatal = .No_Memory
					return nil, false
				}
			}
		}
		pos += sz
	}
	sdoc^ = {src = src_doc.src, nodes = nodes, facts = facts[:], counts = counts[:], format = src_doc.format, ext = src_doc.ext, present = present}
	return sdoc, true
}

@(private)
build_group_buckets :: proc($XML: bool, h: ^Checker, r: tape.Reader, cur_doc: ^tape.Document, it: ^tape.Children) -> (out: []Group_Bucket, ok: bool) {
	Slot :: struct {
		kt:   tape.Token,
		vals: [dynamic]tape.Node_Index,
	}
	slots := make([dynamic]Slot, h.scratch)
	owned_names := make([dynamic]string, h.scratch)
	index := make(map[string]int, 8, h.scratch)
	defer {
		if !ok {
			for &sl in slots {
				delete(sl.vals)
			}
		}
		for nm in owned_names {
			delete(nm, h.scratch)
		}
		delete(owned_names)
		delete(index)
		delete(slots)
	}
	for {
		kn, vn, cp := tape.next_child(r, it, .Group)
		if cp != .Found { break }
		kt := tape.cell_key(r, it^) if (kn == tape.NO_NODE && it.keys_n != 0) else cur_doc.nodes[kn]
		ks, kown, kok := doc_token_text(cur_doc, kt, h.scratch)
		if !kok {
			h.fatal = .No_Memory
			return nil, false
		}
		if kown {
			if _, aerr := append(&owned_names, ks); aerr != nil {
				delete(ks, h.scratch)
				h.fatal = .No_Memory
				return nil, false
			}
		}
		group_key := ks
		when XML {
			if h.is_xml && len(h.plan.target_ns) > 0 {
				if colon := strings.index_byte(ks, ':'); colon > 0 {
					if uri, p := tape.namespace(cur_doc, vn); p == .Found && uri == h.plan.target_ns {
						group_key = ks[colon + 1:]
					}
				}
			}
			if xml_cm_has_at(h, h.sp) {
				rep := xml_cm_doc_array_count(cur_doc, vn) if cur_doc.nodes[vn].kind == .Array else 1
				if rep > 0 && xml_cm_step(h, h.sp, group_key, kt.lo, is_doc_raw = true, repeats = rep, doc = cur_doc, doc_node = vn) {
					return nil, false
				}
			}
		}
		if si, exists := index[group_key]; exists {
			if _, aerr := append(&slots[si].vals, vn); aerr != nil {
				h.fatal = .No_Memory
				return nil, false
			}
		} else {
			vl, verr := make([dynamic]tape.Node_Index, 0, 1, h.scratch)
			_, a1 := append(&vl, vn)
			a2: runtime.Allocator_Error
			if verr == nil && a1 == nil { _, a2 = append(&slots, Slot{kt = kt, vals = vl}) }
			if verr != nil || a1 != nil || a2 != nil {
				delete(vl)
				h.fatal = .No_Memory
				return nil, false
			}
			if _, merr := map_insert(&index, group_key, len(slots) - 1); merr != nil {
				h.fatal = .No_Memory
				return nil, false
			}
		}
	}
	when XML {
		xml_cm_mark_doc_checked(h, h.sp)
	}
	oerr: runtime.Allocator_Error
	out, oerr = make([]Group_Bucket, len(slots), h.scratch)
	if oerr != nil {
		h.fatal = .No_Memory
		return nil, false
	}
	for sl, i in slots {
		out[i] = {kt = sl.kt, vals = sl.vals[:]}
	}
	return out, true
}
