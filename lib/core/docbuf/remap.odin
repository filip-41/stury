package docbuf

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"

// Fact and `Doc_Ext` index remapping (`Markup_Ext`, `Html_Ext`) when a subtree's nodes are renumbered or reordered.

// Remapped fact paired with its original `doc.facts` index for stable tie-breaking and `Markup_Uri.fact` translation.
Remapped_Fact :: struct {
	fact:  tape.Fact,
	order: u32,
}

// Binary-searches sorted `facts` for the first entry with `node >= at`.
facts_from :: proc "contextless" (facts: []tape.Fact, at: tape.Node_Index) -> int #no_bounds_check {
	lo, hi := 0, len(facts)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if facts[mid].node < at {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// Remaps `doc.facts` in `[root, root_end)` via `old_to_new` (`node - root`) into a sorted slice from `doc_alloc`,
// leaving `entries` sorted in scratch order for `remap_ext`.
@(require_results)
remap_facts :: proc(doc: ^tape.Document, root, root_end: tape.Node_Index, old_to_new: []tape.Node_Index, entries: ^[dynamic]Remapped_Fact, doc_alloc: runtime.Allocator) -> (facts: []tape.Fact, present: tape.Facts, err: runtime.Allocator_Error) {
	present = doc.present if root == tape.ROOT else {}
	clear(entries)
	if len(doc.facts) > 0 {
		first_f := facts_from(doc.facts, root)
		reserve(entries, min(len(doc.facts) - first_f, 16)) or_return
		needs_sort := false
		prev_node := tape.Node_Index(0)
		for k := first_f; k < len(doc.facts) && doc.facts[k].node < root_end; k += 1 {
			f := doc.facts[k]
			if root != tape.ROOT {
				present += {f.kind}
			}
			mapped := old_to_new[f.node - root]
			if mapped == tape.NO_NODE {
				continue
			}
			nf := f
			nf.node = mapped
			if len(entries^) > 0 && mapped < prev_node {
				needs_sort = true
			}
			prev_node = mapped
			append(entries, Remapped_Fact{fact = nf, order = u32(k)}) or_return
		}
		if len(entries^) > 0 {
			if needs_sort {
				slice.sort_by(entries[:], proc(a, b: Remapped_Fact) -> bool {
					return a.fact.node < b.fact.node || (a.fact.node == b.fact.node && a.order < b.order)
				})
			}
			raw := tape.alloc_exact(len(entries^) * size_of(tape.Fact), align_of(tape.Fact), doc_alloc) or_return
			out := ([^]tape.Fact)(raw_data(raw))[:len(entries^)]
			for e, idx in entries {
				out[idx] = e.fact
			}
			facts = out
		}
	}
	if root != tape.ROOT && doc.flags & {.Styles, .Dates} != {} {
		for at := root; at < root_end; at += 1 {
			present += tape.spelled_facts(doc, at) & doc.present
		}
	}
	return facts, present, nil
}

// Rebuilds `doc.ext` when `Markup_Ext`/`Html_Ext` indexes renumbered nodes or facts; returns `(nil, nil)` otherwise.
@(require_results)
remap_ext :: proc(doc: ^tape.Document, root, root_end: tape.Node_Index, old_to_new: []tape.Node_Index, new_nodes: []tape.Node, fact_entries: []Remapped_Fact, doc_alloc, scratch: runtime.Allocator) -> (ext: ^tape.Doc_Ext, err: runtime.Allocator_Error) {
	if doc.ext == nil {
		return nil, nil
	}
	switch f in doc.ext.format {
	case tape.Markup_Ext:
		if len(f.scopes) == 0 && len(f.uris) == 0 {
			return nil, nil
		}
		new_scopes := make([dynamic]tape.Markup_Scope, 0, len(f.scopes), scratch) or_return
		defer delete(new_scopes)
		for sc in f.scopes {
			if sc.node < root || sc.node >= root_end {
				continue
			}
			mapped := old_to_new[sc.node - root]
			if mapped == tape.NO_NODE {
				continue
			}
			end := mapped + (tape.Node_Index(new_nodes[mapped].n) if new_nodes[mapped].kind > .Plain else 1)
			append(&new_scopes, tape.Markup_Scope{node = mapped, end = end, parent = tape.NO_SCOPE}) or_return
		}
		if len(new_scopes) > 1 {
			slice.sort_by(new_scopes[:], proc(a, b: tape.Markup_Scope) -> bool { return a.node < b.node })
		}
		for &sc, k in new_scopes {
			parent := u32(k) - 1 if k > 0 else tape.NO_SCOPE
			for parent != tape.NO_SCOPE && new_scopes[parent].end <= sc.node {
				parent = new_scopes[parent].parent
			}
			sc.parent = parent
		}

		new_uris := make([dynamic]tape.Markup_Uri, 0, len(f.uris), scratch) or_return
		defer delete(new_uris)
		if len(f.uris) > 0 && len(fact_entries) > 0 {
			for e, new_fi in fact_entries {
				lo, hi := 0, len(f.uris)
				for lo < hi {
					mid := lo + (hi - lo) >> 1
					if f.uris[mid].fact < e.order {
						lo = mid + 1
					} else {
						hi = mid
					}
				}
				if lo < len(f.uris) && f.uris[lo].fact == e.order {
					u := f.uris[lo]
					u.fact = u32(new_fi)
					append(&new_uris, u) or_return
				}
			}
		}

		out_ext := doc.ext^
		out_ext.format = tape.Markup_Ext{
			scopes   = new_scopes[:],
			uris     = new_uris[:],
			uri_text = f.uri_text if len(new_uris) > 0 else nil,
			dtd      = f.dtd,
			whole    = f.whole && root == tape.ROOT,
		}
		return tape.ext_make(out_ext, doc_alloc)
	case tape.Html_Ext:
		if len(f.ends) == 0 {
			return nil, nil
		}
		new_ends := make([dynamic]tape.Html_End, 0, len(f.ends), scratch) or_return
		defer delete(new_ends)
		for he in f.ends {
			if he.node < root || he.node >= root_end {
				continue
			}
			mapped := old_to_new[he.node - root]
			if mapped == tape.NO_NODE {
				continue
			}
			append(&new_ends, tape.Html_End{node = mapped, end = he.end}) or_return
		}
		if len(new_ends) > 1 {
			slice.sort_by(new_ends[:], proc(a, b: tape.Html_End) -> bool { return a.node < b.node })
		}
		out_ext := doc.ext^
		out_ext.format = tape.Html_Ext{ends = new_ends[:], texts = f.texts, pieces = f.pieces, infer = f.infer}
		return tape.ext_make(out_ext, doc_alloc)
	case tape.Tabular_Ext, nil:
		return nil, nil
	}
	return nil, nil
}
