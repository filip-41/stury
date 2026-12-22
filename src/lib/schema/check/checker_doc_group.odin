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
	if sdoc.ext != nil { tape.destroy_ext(sdoc.ext, h.scratch) }
	free(sdoc, h.scratch)
}

@(private)
build_synthetic_array_doc :: proc(h: ^Checker, src_doc: ^tape.Document, vals: []tape.Node_Index) -> (res: ^tape.Document, ok: bool) {
	total := u64(1)
	for v in vals {
		vn := src_doc.nodes[v]
		total += u64(vn.n) if (vn.kind == .Object || vn.kind == .Array) else 1
		if total > u64(max(u32)) || total > u64(max(int)) {
			h.fatal = .Exceeded
			return nil, false
		}
	}
	nodes, nerr := make([]tape.Node, int(total), h.scratch)
	if nerr != nil {
		h.fatal = .No_Memory
		return nil, false
	}
	sdoc, derr := new(tape.Document, h.scratch)
	ext_copy: ^tape.Doc_Ext
	eerr: runtime.Allocator_Error
	if derr == nil && src_doc.ext != nil {
		ext_copy, eerr = new(tape.Doc_Ext, h.scratch)
	}
	counts := make([dynamic]tape.Child_Count, h.scratch)
	facts := make([dynamic]tape.Fact, h.scratch)
	defer if !ok {
		delete(facts)
		delete(counts)
		delete(nodes, h.scratch)
		if ext_copy != nil { tape.destroy_ext(ext_copy, h.scratch) }
		free(sdoc, h.scratch)
	}
	if derr != nil || eerr != nil {
		h.fatal = .No_Memory
		return nil, false
	}
	if ext_copy != nil {
		ext_copy^ = {
			held         = src_doc.ext.held,
			tag_numbers  = src_doc.ext.tag_numbers,
			origin       = src_doc.ext.origin,
			origin_spans = src_doc.ext.origin_spans,
			sheet        = src_doc.ext.sheet,
		}
		if ext_copy.sheet.archive_mode == .Heap {
			ext_copy.sheet.archive_mode = .Borrowed
		}
		switch f in src_doc.ext.format {
		case tape.Tabular_Ext:
			ext_copy.format = nil
		case tape.Html_Ext:
			hf := f
			hf.ends = nil
			ext_copy.format = hf
		case tape.Markup_Ext:
			mf := f
			mf.scopes = nil
			ext_copy.format = mf
		case nil:
			ext_copy.format = nil
		}
	}
	sp := u16(len(vals))
	if len(vals) >= int(tape.MAX_CHILDREN) {
		sp = tape.MAX_CHILDREN
		if _, cerr := append(&counts, tape.Child_Count{node = 0, count = u32(len(vals))}); cerr != nil {
			h.fatal = .No_Memory
			return nil, false
		}
	}
	nodes[0] = {lo = src_doc.nodes[vals[0]].lo, n = u32(total), kind = .Array, role = .Value, spelling = sp}
	present: tape.Facts
	pos := 1
	ci := 0
	for v in vals {
		vn := src_doc.nodes[v]
		sz := int(vn.n) if (vn.kind == .Object || vn.kind == .Array) else 1
		copy(nodes[pos:][:sz], src_doc.nodes[v:][:sz])
		v_end := v + tape.Node_Index(sz)
		if len(src_doc.facts) > 0 {
			lo := tape.facts_from(src_doc.facts, v)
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
		if len(src_doc.counts) > 0 {
			if ci > 0 && src_doc.counts[ci - 1].node >= v { ci = 0 }
			for ci < len(src_doc.counts) && src_doc.counts[ci].node < v { ci += 1 }
			for ci < len(src_doc.counts) && src_doc.counts[ci].node < v_end {
				cc := src_doc.counts[ci]
				if _, cerr := append(&counts, tape.Child_Count{node = tape.Node_Index(pos) + (cc.node - v), count = cc.count}); cerr != nil {
					h.fatal = .No_Memory
					return nil, false
				}
				ci += 1
			}
		}
		pos += sz
	}
	sdoc^ = {
		src       = src_doc.src,
		nodes     = nodes,
		facts     = facts[:],
		counts    = counts[:],
		format    = src_doc.format,
		ext       = ext_copy,
		present   = present,
		flags     = src_doc.flags & {.Held, .Styles, .Dates, .Templates},
		allocator = h.scratch,
	}
	return sdoc, true
}

@(private)
build_group_buckets :: proc($XML: bool, h: ^Checker, r: tape.Reader, cur_doc: ^tape.Document, it: ^tape.Children) -> (out: []Group_Bucket, ok: bool) {
	Slot :: struct {
		kt:   tape.Token,
		vals: [dynamic]tape.Node_Index,
	}
	Group_Key :: struct {
		kind: tape.Kind,
		text: string,
	}
	slots := make([dynamic]Slot, h.scratch)
	owned_names := make([dynamic]string, h.scratch)
	index: map[Group_Key]int
	index.allocator = h.scratch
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
			is_foreign := false
			if h.is_xml {
				if colon := strings.index_byte(ks, ':'); colon > 0 {
					uri, p := tape.namespace(cur_doc, vn)
					if p == .Found && len(h.plan.target_ns) > 0 && uri == h.plan.target_ns {
						group_key = ks[colon + 1:]
					} else if p == .Found && len(uri) > 0 {
						is_foreign = true
					}
				}
			}
			if xml_cm_top(h, h.sp) != nil {
				rep := xml_cm_doc_array_count(cur_doc, vn) if cur_doc.nodes[vn].kind == .Array else 1
				if rep > 0 && xml_cm_step(h, h.sp, group_key, kt.lo, is_doc_raw = true, repeats = rep, is_unknown = is_foreign, doc = cur_doc, doc_node = vn) {
					return nil, false
				}
			}
		}
		gk := Group_Key{kt.kind, group_key}
		if si, exists := index[gk]; exists {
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
			if _, merr := map_insert(&index, gk, len(slots) - 1); merr != nil {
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
