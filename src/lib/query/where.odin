package query

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Source positions (`where`) for values backed by a `tape.Document`.

// Extracts the `(Doc_Block, Node_Index)` origin of `v` when `v` came from a document
// (`.Node`, `.Overlay` backed by a base node, or `BLOCK_HAS_DOC` `.String`). Rejects `BLOCK_SYNTHETIC` documents unless `allow_synthetic` is true.
@(private)
value_doc_origin :: #force_inline proc "contextless" (v: Value, allow_synthetic := false) -> (d: ^Doc_Block, at: tape.Node_Index, ok: bool) {
	if v.kind == .Node {
		d = (^Doc_Block)(v.p)
		if d == nil || (!allow_synthetic && d.flags & BLOCK_SYNTHETIC != 0) {
			return nil, tape.NO_NODE, false
		}
		return d, tape.Node_Index(v.n), true
	}
	if v.kind == .Overlay {
		ob := (^Overlay_Block)(v.p)
		if ob != nil && ob.doc_block != nil {
			if !allow_synthetic && ob.synthetic {
				return nil, tape.NO_NODE, false
			}
			if n, nok := edit.get_node_by_idx(ob.ov, v.n); nok && n.base != tape.NO_NODE {
				d = ob.doc_block
				if !allow_synthetic && d.flags & BLOCK_SYNTHETIC != 0 {
					return nil, tape.NO_NODE, false
				}
				return d, n.base, true
			}
		}
		return nil, tape.NO_NODE, false
	}
	if (v.kind == .String || v.kind == .Bytes) && v.held {
		sb := (^Str_Block)(block_of(v))
		if sb != nil && sb.flags & BLOCK_HAS_DOC != 0 {
			d = str_doc_slot(sb)^
			if d == nil || (!allow_synthetic && d.flags & BLOCK_SYNTHETIC != 0) {
				return nil, tape.NO_NODE, false
			}
			return d, tape.Node_Index(sb.node), true
		}
	}
	return nil, tape.NO_NODE, false
}

// Returns the backing `^tape.Document` and `Node_Index` of a document-backed value `v`
// (for provenance callers such as spreadsheet `--where` coordinate formatting).
@(require_results)
value_origin_doc :: #force_inline proc "contextless" (v: Value, allow_synthetic := false) -> (doc: ^tape.Document, at: tape.Node_Index, ok: bool) {
	if d, idx, has := value_doc_origin(v, allow_synthetic); has && d != nil {
		return &d.doc, idx, true
	}
	return nil, tape.NO_NODE, false
}

@(private)
value_fact_origin :: #force_inline proc "contextless" (v: Value) -> (d: ^Doc_Block, fact_idx: u32, ok: bool) {
	if (v.kind == .String || v.kind == .Bytes) && v.held {
		sb := (^Str_Block)(block_of(v))
		if sb != nil && sb.flags & BLOCK_HAS_FACT != 0 {
			d = str_doc_slot(sb)^
			if d == nil || d.flags & BLOCK_SYNTHETIC != 0 {
				return nil, 0, false
			}
			return d, sb.node, true
		}
	}
	return nil, 0, false
}

// Returns the backing `^tape.Document` and fact index of a fact-backed string/bytes value `v`
// (such as an XML/HTML attribute value).
@(require_results)
value_origin_fact :: #force_inline proc "contextless" (v: Value) -> (doc: ^tape.Document, fact_idx: u32, ok: bool) {
	if d, fi, has := value_fact_origin(v); has && d != nil {
		return &d.doc, fi, true
	}
	return nil, 0, false
}

// Whether `v` carries a source document origin (not synthesized or constructed).
has_doc_origin :: #force_inline proc "contextless" (v: Value) -> bool {
	if _, _, ok := value_doc_origin(v); ok {
		return true
	}
	_, _, fok := value_fact_origin(v)
	return fok
}

// Resolves `v`'s source position via its `Doc_Block.index` lazy line table.
// Returns `ok = false` for synthesized, constructed, or `fromjson` values.
@(require_results)
value_place :: proc(h: ^Heap, v: Value) -> (place: tape.Place, ok: bool) {
	if d, at, from_doc := value_doc_origin(v); from_doc {
		if d.doc.format == &PEG_FORMAT && u64(at) < u64(len(d.doc.nodes)) && d.doc.nodes[at].lo > d.doc.root_close {
			return {}, false
		}
		place = tape.node_place(&d.doc, &d.index, at)
		return place, place.ok
	}
	if d, fi, from_fact := value_fact_origin(v); from_fact {
		if u64(fi) >= u64(len(d.doc.facts)) {
			return {}, false
		}
		f := d.doc.facts[fi]
		off := f.lo
		if f.kind == .Attribute {
			_, vt := tape.attribute(&d.doc, f)
			off = vt.lo
		}
		place = tape.place_at(&d.doc, &d.index, off)
		return place, place.ok
	}
	return {}, false
}

// Reconstructs `v`'s structural origin path from its backing `tape.Document` into `out` (cleared first).
// Returns `ok = false` for synthesized, constructed, or `fromjson` values.
@(require_results)
value_origin_path :: proc(h: ^Heap, v: Value, out: ^tape.Node_Path, count_siblings := false) -> (ok: bool, err: runtime.Allocator_Error) {
	if out == nil {
		return false, nil
	}
	alloc := out.allocator if out.allocator.procedure != nil else (heap_allocator(h) if h != nil else context.allocator)
	if d, at, from_doc := value_doc_origin(v); from_doc {
		return tape.node_path(&d.doc, at, out, alloc, count_siblings = count_siblings && d.may_repeat_keys, group_same_keys = d.flags & BLOCK_GROUPS_NAMES != 0)
	}
	if d, fi, from_fact := value_fact_origin(v); from_fact {
		if u64(fi) >= u64(len(d.doc.facts)) {
			return false, nil
		}
		f := d.doc.facts[fi]
		pok := tape.node_path(&d.doc, f.node, out, alloc, count_siblings = count_siblings && d.may_repeat_keys, group_same_keys = d.flags & BLOCK_GROUPS_NAMES != 0) or_return
		if !pok {
			return false, nil
		}
		if f.kind == .Attribute {
			aok := tape.node_path_append_attr(&d.doc, fi, out, alloc) or_return
			if !aok {
				return false, nil
			}
		}
		return true, nil
	}
	clear(&out.segs)
	clear(&out.text)
	return false, nil
}
