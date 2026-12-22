package write

import "base:runtime"
import "stury:lib/core/tape"

// Fast repeated-key detection, key hashing/comparison, and lightweight grouped-document view for `.Group` targets.

Grouped_Doc :: struct {
	doc:        tape.Document,
	new_to_old: []tape.Node_Index,
	active:     bool,
	owns_ext:   bool,
}

@(private)
Group_Raw :: struct {
	key, val: tape.Node_Index,
	hash:     u32,
}

destroy_grouped_doc :: proc(g: ^Grouped_Doc, allocator: runtime.Allocator) {
	if !g.active {
		return
	}
	delete(g.doc.nodes, allocator)
	delete(g.doc.facts, allocator)
	delete(g.doc.counts, allocator)
	delete(g.new_to_old, allocator)
	if g.owns_ext && g.doc.ext != nil {
		tape.destroy_ext(g.doc.ext, allocator)
	}
	g^ = {}
}

// Remaps `Refused.node` from a grouped document back to the original source node index.
group_doc_remap_err :: #force_inline proc "contextless" (g: ^Grouped_Doc, err: Error) -> Error {
	if g.active {
		if r, ok := err.(Refused); ok && u64(r.node) < u64(len(g.new_to_old)) {
			r.node = g.new_to_old[r.node]
			return r
		}
	}
	return err
}

// Enters a grouped document view when `is_groupable_doc(doc, root)` holds.
@(require_results)
group_doc_enter :: proc(g: ^Grouped_Doc, doc: ^tape.Document, root: tape.Node_Index, a: runtime.Allocator) -> (eff_doc: ^tape.Document, eff_root: tape.Node_Index, err: runtime.Allocator_Error) {
	if is_groupable_doc(doc, root) {
		if gok, gerr := group_doc_subtree(g, doc, root, a); gerr != nil {
			return nil, 0, gerr
		} else if gok {
			return &g.doc, tape.ROOT, nil
		}
	}
	return doc, root, nil
}

@(private = "file", rodata)
UNLOADED_SCOPE_PARTIAL: tape.Partial

// Checks whether the subtree rooted at `root` has any `.Object` with repeated sibling keys; if so, builds a
// lightweight grouped view in `out` sharing `doc.src` (and remapping node-/fact-indexed `doc.ext` when present,
// without mutating `doc`).
@(require_results)
group_doc_subtree :: proc(out: ^Grouped_Doc, doc: ^tape.Document, root: tape.Node_Index, allocator: runtime.Allocator) -> (grouped: bool, err: runtime.Allocator_Error) {
	out^ = {}
	if doc.ext != nil {
		if _, is_tab := doc.ext.format.(tape.Tabular_Ext); is_tab {
			return false, nil
		}
	}
	res, gerr := group_members(doc, {root = root, track_new_to_old = true, remap_ext = true}, allocator, allocator)
	if gerr != nil {
		return false, gerr.(runtime.Allocator_Error) or_else .Out_Of_Memory
	}
	if !res.had_dup {
		delete(res.nodes, allocator)
		delete(res.facts, allocator)
		delete(res.counts, allocator)
		delete(res.new_to_old, allocator)
		if res.ext != nil {
			tape.destroy_ext(res.ext, allocator)
		}
		return false, nil
	}
	out.doc = tape.Document{
		src        = doc.src,
		nodes      = res.nodes,
		counts     = res.counts,
		facts      = res.facts,
		format     = doc.format,
		ext        = res.ext if res.ext != nil else doc.ext,
		root_close = doc.root_close,
		present    = res.present,
		flags      = (doc.flags - {.Owns_Src, .Mapped_Nodes}) + {.Borrowed},
		allocator  = allocator,
	}
	if doc.partial == nil && res.ext != nil {
		if mf, ok := res.ext.format.(tape.Markup_Ext); ok && !mf.whole {
			out.doc.partial = &UNLOADED_SCOPE_PARTIAL
		}
	}
	out.new_to_old = res.new_to_old
	out.active = true
	out.owns_ext = res.ext != nil
	return true, nil
}

// Computes the power-of-two open-addressing table length for `k_cnt` keys, guarding against signed `int` overflow on `wasm32`.
@(private, require_results)
group_table_len :: proc "contextless" (k_cnt: int) -> (table_len: int, err: runtime.Allocator_Error) {
	if k_cnt > max(int) / 4 {
		return 0, .Out_Of_Memory
	}
	table_len = 16
	for table_len < k_cnt * 2 {
		table_len *= 2
	}
	return table_len, nil
}

@(private)
group_key_hash :: proc(doc: ^tape.Document, k: tape.Node, buf: ^[dynamic]u8) -> (h: u32, err: runtime.Allocator_Error) {
	if .Held not_in doc.flags && doc.format != nil && doc.format.key_hash != nil {
		return doc.format.key_hash(doc.src, k), nil
	}
	s := group_key_text(doc, k, buf) or_return
	return tape.text_hash(transmute([]u8)s), nil
}

@(private)
group_keys_equal :: proc(doc: ^tape.Document, a, b: tape.Node, buf_a, buf_b: ^[dynamic]u8) -> (eq: bool, err: runtime.Allocator_Error) {
	if .Held not_in doc.flags && doc.format != nil && doc.format.same_text != nil {
		return doc.format.same_text(doc.src, a, doc.src, b), nil
	}
	sa := group_key_text(doc, a, buf_a) or_return
	sb := group_key_text(doc, b, buf_b) or_return
	return sa == sb, nil
}

@(private)
group_key_text :: proc(doc: ^tape.Document, k: tape.Node, buf: ^[dynamic]u8) -> (s: string, err: runtime.Allocator_Error) {
	if tape.is_doc_text_key(doc, k) {
		return tape.TEXT_KEY, nil
	}
	if k.kind > .Plain {
		return "", nil
	}
	decoded, st := tape.decode_text_into(doc, k, buf)
	if st == .Out_Of_Memory {
		return "", .Out_Of_Memory
	}
	return decoded if st == .Ok else string(tape.span_bytes(doc, k.lo, k.n)), nil
}
