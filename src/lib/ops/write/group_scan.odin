package write

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"

// Fast repeated-key detection, key hashing/comparison, and lightweight grouped-document view for `.Group` targets.

@(private)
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

@(private)
destroy_grouped_doc :: proc(g: ^Grouped_Doc, allocator: runtime.Allocator) {
	if !g.active {
		return
	}
	delete(g.doc.nodes, allocator)
	delete(g.doc.facts, allocator)
	delete(g.doc.counts, allocator)
	delete(g.new_to_old, allocator)
	if g.owns_ext && g.doc.ext != nil {
		free(g.doc.ext, allocator)
	}
	g^ = {}
}

// Checks whether the subtree rooted at `root` has any `.Object` with repeated sibling keys; if so, builds a
// lightweight grouped view in `out` sharing `doc.src` (and remapping node-/fact-indexed `doc.ext` when present,
// without mutating `doc`).
@(private, require_results)
group_doc_subtree :: proc(out: ^Grouped_Doc, doc: ^tape.Document, root: tape.Node_Index, allocator: runtime.Allocator) -> (grouped: bool, err: runtime.Allocator_Error) {
	out^ = {}
	root_end := tape.node_after(doc, root)
	has_dup := has_repeated_object_key(doc, root, root_end, allocator) or_return
	if !has_dup {
		return false, nil
	}

	res, gerr := group_members(doc, {root = root, track_new_to_old = true, remap_ext = true}, allocator, allocator)
	if gerr != nil {
		return false, gerr.(runtime.Allocator_Error) or_else .Out_Of_Memory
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
	if tape.is_doc_text_key(doc, k) {
		return tape.text_hash(transmute([]u8)string(tape.TEXT_KEY)), nil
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
	if k.spelling & tape.SPELLING_DECODE == 0 && .Held not_in doc.flags {
		return string(tape.span_bytes(doc, k.lo, k.n)), nil
	}
	need := max(tape.text_room(doc, k), int(k.n))
	if need > 0 {
		non_zero_resize(buf, need) or_return
		if len(buf^) < need || raw_data(buf^) == nil {
			return "", .Out_Of_Memory
		}
	}
	decoded, ok := tape.node_text(doc, k, buf[:])
	return decoded if ok else string(tape.span_bytes(doc, k.lo, k.n)), nil
}

// Fast linear scan over `[root, root_end)` checking whether any `.Object` has 2+ direct children with the same key.
@(private = "file", require_results)
has_repeated_object_key :: proc(doc: ^tape.Document, root, root_end: tape.Node_Index, allocator: runtime.Allocator) -> (has_dup: bool, err: runtime.Allocator_Error) {
	nodes := doc.nodes
	keys_buf: [dynamic]Group_Raw
	slots_buf: [dynamic]u32
	buf_a, buf_b: [dynamic]u8
	keys_buf.allocator, slots_buf.allocator, buf_a.allocator, buf_b.allocator = allocator, allocator, allocator, allocator
	defer {
		delete(keys_buf)
		delete(slots_buf)
		delete(buf_a)
		delete(buf_b)
	}

	for at := root; at < root_end; at += 1 {
		node := nodes[at]
		if node.kind != .Object {
			continue
		}
		cnt := tape.child_count(doc, at, node)
		if cnt <= 1 {
			continue
		}
		obj_end := at + tape.Node_Index(node.n)
		if cnt <= 8 {
			inline_keys: [8]Group_Raw = ---
			n := 0
			for k := at + 1; k < obj_end; {
				v := tape.node_after(doc, k)
				h := group_key_hash(doc, nodes[k], &buf_a) or_return
				for j in 0 ..< n {
					if inline_keys[j].hash == h {
						if group_keys_equal(doc, nodes[inline_keys[j].key], nodes[k], &buf_a, &buf_b) or_return {
							return true, nil
						}
					}
				}
				inline_keys[n] = {key = k, val = v, hash = h}
				n += 1
				k = tape.node_after(doc, v)
			}
			continue
		}

		clear(&keys_buf)
		for k := at + 1; k < obj_end; {
			v := tape.node_after(doc, k)
			h := group_key_hash(doc, nodes[k], &buf_a) or_return
			append(&keys_buf, Group_Raw{key = k, val = v, hash = h}) or_return
			k = tape.node_after(doc, v)
		}
		table_len := group_table_len(len(keys_buf)) or_return
		resize(&slots_buf, table_len) or_return
		slice.zero(slots_buf[:table_len])
		mask := u32(table_len - 1)
		for m, i in keys_buf {
			slot := m.hash & mask
			for entry := slots_buf[slot]; entry != 0; entry = slots_buf[slot] {
				prev := keys_buf[entry - 1]
				if prev.hash == m.hash {
					if group_keys_equal(doc, nodes[prev.key], nodes[m.key], &buf_a, &buf_b) or_return {
						return true, nil
					}
				}
				slot = (slot + 1) & mask
			}
			slots_buf[slot] = u32(i + 1)
		}
	}
	return false, nil
}
