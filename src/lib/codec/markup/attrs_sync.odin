package markup

import "base:runtime"
import "core:container/handle_map"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Temporarily mirrors attribute differences from `n.val.base_ref` onto `n.facts` for cross-element
// `Base_Ref` replacements so surgical markup commits carry attributes with moved elements (e.g. `.v |= reverse`).
Base_Ref_Attr_Sync :: struct {
	arena:          ^runtime.Arena,
	backing:        runtime.Allocator,
	saved:          [dynamic]edit.Saved_Node_Facts,
	old_structural: bool,
	old_present:    tape.Facts,
	synced:         bool,
}

@(require_results)
sync_base_ref_attrs :: proc(st: ^Base_Ref_Attr_Sync, ov: ^edit.Overlay, case_fold: bool, allocator: runtime.Allocator) -> (err: edit.Error) {
	st^ = {}
	if ov == nil || ov.base == nil || !ov.dirty { return nil }
	doc := ov.base
	if .Attribute not_in doc.present { return nil }
	st.old_structural = ov.has_structural
	st.old_present = ov.present
	st.backing = allocator
	defer if err != nil { restore_base_ref_attrs(ov, st) }

	find_attr :: proc "contextless" (attrs: []Attr_KV, name: string, case_fold: bool) -> (string, bool) {
		for a in attrs {
			if markup_name_eq(a.name, name, case_fold) { return a.val, true }
		}
		return "", false
	}
	has_override :: proc "contextless" (facts: []edit.Fact_Override, name: string, case_fold: bool) -> bool {
		for f in facts {
			if f.kind == .Attribute && markup_name_eq(f.attr, name, case_fold) { return true }
		}
		return false
	}

	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if !n.has_edits { continue }
		rv := n.val.base_ref if (n.state == .Replaced && n.val.kind == .Base_Ref) else (n.base_ref if n.state == .Container_Delta else tape.NO_NODE)
		bv := n.base
		if bv == tape.NO_NODE || bv == tape.ROOT || rv == tape.NO_NODE || rv == tape.ROOT || bv == rv { continue }
		if uint(bv) >= uint(len(doc.nodes)) || uint(rv) >= uint(len(doc.nodes)) { continue }
		if tape.is_text_key(doc.nodes[bv - 1]) || tape.is_text_key(doc.nodes[rv - 1]) { continue }

		if st.arena == nil {
			ar := new(runtime.Arena, allocator) or_return
			if ierr := runtime.arena_init(ar, 2048, allocator); ierr != nil {
				free(ar, allocator)
				return ierr
			}
			st.arena = ar
			st.saved = make([dynamic]edit.Saved_Node_Facts, 0, 4, runtime.arena_allocator(ar)) or_return
		}
		sc := runtime.arena_allocator(st.arena)
		buf := make([dynamic]u8, 0, 64, sc) or_return
		base_attrs := collect_doc_attrs(doc, bv, &buf, sc) or_return
		ref_attrs := collect_doc_attrs(doc, rv, &buf, sc) or_return
		if len(base_attrs) == 0 && len(ref_attrs) == 0 { continue }

		nf := make([dynamic]edit.Fact_Override, len(n.facts), len(n.facts) + len(base_attrs) + len(ref_attrs), sc) or_return
		copy(nf[:], n.facts[:])
		for ba in base_attrs {
			if has_override(n.facts[:], ba.name, case_fold) { continue }
			if _, in_ref := find_attr(ref_attrs[:], ba.name, case_fold); !in_ref {
				append(&nf, edit.Fact_Override{kind = .Attribute, attr = ba.name, deleted = true}) or_return
			}
		}
		for ra in ref_attrs {
			if has_override(n.facts[:], ra.name, case_fold) { continue }
			if bv_val, in_base := find_attr(base_attrs[:], ra.name, case_fold); !in_base || bv_val != ra.val {
				vals := make([]string, 1, sc) or_return
				vals[0] = ra.val
				append(&nf, edit.Fact_Override{kind = .Attribute, attr = ra.name, values = vals}) or_return
			}
		}
		if len(nf) > len(n.facts) {
			append(&st.saved, edit.Saved_Node_Facts{h = n.handle, old_facts = n.facts}) or_return
			n.facts = nf
			ov.has_structural = true
			ov.present += {.Attribute}
			st.synced = true
		}
	}
	return nil
}

restore_base_ref_attrs :: proc(ov: ^edit.Overlay, st: ^Base_Ref_Attr_Sync) {
	if st.synced {
		edit.restore_node_facts(ov, st.saved[:])
		ov.has_structural = st.old_structural
		ov.present = st.old_present
		st.synced = false
	}
	if st.arena != nil {
		runtime.arena_destroy(st.arena)
		free(st.arena, st.backing)
		st.arena = nil
	}
}
