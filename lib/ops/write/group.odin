package write

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"

// Groups repeated sibling keys of `.Group` documents (XML, HTML) into synthetic `.Array` nodes in document order
// when writing to non-grouping targets (JSON, YAML, TOML, CBOR, MessagePack, DSV). Iterative, zero `temp_allocator`.

@(private)
Grouped_Doc :: struct {
	doc:        tape.Document,
	new_to_old: []tape.Node_Index,
	active:     bool,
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
	g^ = {}
}

// Checks whether the subtree rooted at `root` has any `.Object` with repeated sibling keys; if so, builds a
// lightweight grouped view in `out` sharing `doc.src` and `doc.ext` (without mutating `doc`).
@(private, require_results)
group_doc_subtree :: proc(out: ^Grouped_Doc, doc: ^tape.Document, root: tape.Node_Index, allocator: runtime.Allocator) -> (grouped: bool, err: runtime.Allocator_Error) {
	out^ = {}
	root_end := tape.node_after(doc, root)
	has_dup := has_repeated_object_key(doc, root, root_end, allocator) or_return
	if !has_dup {
		return false, nil
	}

	span_len := int(root_end - root)
	old_to_new := make([]tape.Node_Index, span_len, allocator) or_return
	defer delete(old_to_new, allocator)
	slice.fill(old_to_new, tape.NO_NODE)

	st := Group_Build{
		doc        = doc,
		root       = root,
		old_to_new = old_to_new,
	}
	st.new_nodes = make([dynamic]tape.Node, 0, span_len, allocator) or_return
	st.new_to_old = make([dynamic]tape.Node_Index, 0, span_len, allocator) or_return
	committed := false
	defer if !committed {
		delete(st.new_nodes)
		delete(st.new_to_old)
	}
	st.frames.allocator = allocator
	st.groups_pool.allocator = allocator
	st.vals_pool.allocator = allocator
	st.sat_counts.allocator = allocator
	st.gs.raw_members.allocator = allocator
	st.gs.next_occ.allocator = allocator
	st.gs.slots.allocator = allocator
	st.gs.key_a.allocator = allocator
	st.gs.key_b.allocator = allocator
	defer {
		delete(st.frames)
		delete(st.groups_pool)
		delete(st.vals_pool)
		delete(st.sat_counts)
		delete(st.gs.raw_members)
		delete(st.gs.next_occ)
		delete(st.gs.slots)
		delete(st.gs.key_a)
		delete(st.gs.key_b)
	}

	gb_push_container(&st, root) or_return

	for len(st.frames) > 0 {
		f := &st.frames[len(st.frames) - 1]
		if f.cur >= f.hi {
			finished := pop(&st.frames)
			gb_finish_container(&st, finished) or_return
			if finished.kind == .Object {
				resize(&st.groups_pool, finished.groups_mark)
				resize(&st.vals_pool, finished.vals_mark)
			}
			continue
		}

		switch f.kind {
		case .Object:
			g := st.groups_pool[f.cur]
			f.cur += 1
			f.child_count += 1
			_ = gb_emit_node(&st, g.first_key, doc.nodes[g.first_key]) or_return

			first_val_idx := st.vals_pool[g.vals_lo]
			if g.vals_hi - g.vals_lo >= 2 {
				arr_idx := gb_emit_node(&st, tape.NO_NODE, tape.Node{lo = doc.nodes[first_val_idx].lo, kind = .Array, role = .Value}, first_val_idx) or_return
				append(&st.frames, Group_Frame{
					kind    = .Synth_Array,
					new_idx = arr_idx,
					cur     = g.vals_lo,
					hi      = g.vals_hi,
				}) or_return
			} else {
				gb_emit_value(&st, first_val_idx) or_return
			}

		case .Synth_Array, .Existing_Array:
			v_old: tape.Node_Index
			if f.kind == .Synth_Array {
				v_old = st.vals_pool[f.cur]
				f.cur += 1
			} else {
				v_old = tape.Node_Index(f.cur)
				f.cur = int(tape.node_after(doc, v_old))
			}
			f.child_count += 1
			gb_emit_value(&st, v_old) or_return
		}
	}

	// Remap facts inside `[root, root_end)` to their new node indices, preserving per-node source order.
	new_facts: []tape.Fact
	defer if !committed {
		delete(new_facts, allocator)
	}
	present := doc.present
	if root != tape.ROOT {
		present = {}
	}
	if len(doc.facts) > 0 {
		Remapped_Fact :: struct {
			fact:  tape.Fact,
			order: u32,
		}
		first_f := facts_from(doc.facts, root, 0)
		entries := make([dynamic]Remapped_Fact, 0, min(len(doc.facts) - first_f, 16), allocator) or_return
		defer delete(entries)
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
			if len(entries) > 0 && mapped < prev_node {
				needs_sort = true
			}
			prev_node = mapped
			append(&entries, Remapped_Fact{fact = nf, order = u32(k)}) or_return
		}
		if len(entries) > 0 {
			if needs_sort {
				slice.sort_by(entries[:], proc(a, b: Remapped_Fact) -> bool {
					return a.fact.node < b.fact.node || (a.fact.node == b.fact.node && a.order < b.order)
				})
			}
			nf_slice := make([]tape.Fact, len(entries), allocator) or_return
			for e, idx in entries {
				nf_slice[idx] = e.fact
			}
			new_facts = nf_slice
		}
	}
	if root != tape.ROOT && doc.flags & {.Styles, .Dates} != {} {
		for at := root; at < root_end; at += 1 {
			present += tape.spelled_facts(doc, at) & doc.present
		}
	}

	new_counts: []tape.Child_Count
	defer if !committed {
		delete(new_counts, allocator)
	}
	if len(st.sat_counts) > 0 {
		slice.sort_by(st.sat_counts[:], proc(a, b: tape.Child_Count) -> bool { return a.node < b.node })
		nc_slice := make([]tape.Child_Count, len(st.sat_counts), allocator) or_return
		copy(nc_slice, st.sat_counts[:])
		new_counts = nc_slice
	}

	out.doc = tape.Document{
		src        = doc.src,
		nodes      = st.new_nodes[:],
		counts     = new_counts,
		facts      = new_facts,
		format     = doc.format,
		ext        = doc.ext,
		root_close = doc.root_close,
		present    = present,
		flags      = (doc.flags - {.Owns_Src, .Mapped_Nodes}) + {.Borrowed},
		allocator  = allocator,
	}
	out.new_to_old = st.new_to_old[:]
	out.active = true
	committed = true
	return true, nil
}

@(private = "file")
Group_Frame_Kind :: enum u8 {
	Object,
	Synth_Array,
	Existing_Array,
}

@(private = "file")
Group_Frame :: struct {
	kind:        Group_Frame_Kind,
	new_idx:     tape.Node_Index,
	cur, hi:     int,
	groups_mark: int,
	vals_mark:   int,
	child_count: u32,
}

@(private = "file")
Group_Member :: struct {
	first_key:        tape.Node_Index,
	vals_lo, vals_hi: int,
	hash:             u32,
}

@(private = "file")
Group_Raw :: struct {
	key, val: tape.Node_Index,
	hash:     u32,
}

@(private = "file")
Group_Scratch :: struct {
	raw_members:  [dynamic]Group_Raw,
	next_occ:     [dynamic]i32,
	slots:        [dynamic]u32,
	key_a, key_b: [dynamic]u8,
}

@(private = "file")
Group_Build :: struct {
	doc:         ^tape.Document,
	root:        tape.Node_Index,
	old_to_new:  []tape.Node_Index,
	new_nodes:   [dynamic]tape.Node,
	new_to_old:  [dynamic]tape.Node_Index,
	frames:      [dynamic]Group_Frame,
	groups_pool: [dynamic]Group_Member,
	vals_pool:   [dynamic]tape.Node_Index,
	sat_counts:  [dynamic]tape.Child_Count,
	gs:          Group_Scratch,
}

@(private = "file")
group_key_hash :: proc(doc: ^tape.Document, k: tape.Node, buf: ^[dynamic]u8) -> (h: u32, err: runtime.Allocator_Error) {
	if .Held not_in doc.flags && doc.format != nil && doc.format.key_hash != nil {
		return doc.format.key_hash(doc.src, k), nil
	}
	if tape.is_text_key(k) {
		return tape.text_hash(transmute([]u8)string(tape.TEXT_KEY)), nil
	}
	s := group_key_text(doc, k, buf) or_return
	return tape.text_hash(transmute([]u8)s), nil
}

@(private = "file")
group_keys_equal :: proc(doc: ^tape.Document, a, b: tape.Node, buf_a, buf_b: ^[dynamic]u8) -> (eq: bool, err: runtime.Allocator_Error) {
	if .Held not_in doc.flags && doc.format != nil && doc.format.same_text != nil {
		return doc.format.same_text(doc.src, a, doc.src, b), nil
	}
	sa := group_key_text(doc, a, buf_a) or_return
	sb := group_key_text(doc, b, buf_b) or_return
	return sa == sb, nil
}

@(private = "file")
group_key_text :: proc(doc: ^tape.Document, k: tape.Node, buf: ^[dynamic]u8) -> (s: string, err: runtime.Allocator_Error) {
	if tape.is_text_key(k) {
		return tape.TEXT_KEY, nil
	}
	if k.spelling & tape.SPELLING_DECODE == 0 && .Held not_in doc.flags {
		return string(tape.span_bytes(doc, k.lo, k.n)), nil
	}
	need := max(tape.text_room(doc, k), int(k.n))
	resize(buf, need) or_return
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
		table_len := 16
		for table_len < len(keys_buf) * 2 {
			table_len *= 2
		}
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

@(private = "file")
gb_emit_node :: proc(st: ^Group_Build, old_idx: tape.Node_Index, node: tape.Node, ref_old := tape.NO_NODE) -> (idx: tape.Node_Index, err: runtime.Allocator_Error) {
	idx = tape.Node_Index(len(st.new_nodes))
	append(&st.new_nodes, node) or_return
	append(&st.new_to_old, old_idx if old_idx != tape.NO_NODE else ref_old) or_return
	if old_idx != tape.NO_NODE {
		st.old_to_new[old_idx - st.root] = idx
	}
	return idx, nil
}

@(private = "file")
gb_emit_value :: proc(st: ^Group_Build, old_idx: tape.Node_Index) -> runtime.Allocator_Error {
	node := st.doc.nodes[old_idx]
	if node.kind <= .Plain {
		_ = gb_emit_node(st, old_idx, node) or_return
		return nil
	}
	return gb_push_container(st, old_idx)
}

@(private = "file")
gb_push_container :: proc(st: ^Group_Build, old_idx: tape.Node_Index) -> runtime.Allocator_Error {
	old_node := st.doc.nodes[old_idx]
	new_idx := gb_emit_node(st, old_idx, old_node) or_return
	if old_node.kind == .Array {
		append(&st.frames, Group_Frame{
			kind    = .Existing_Array,
			new_idx = new_idx,
			cur     = int(old_idx) + 1,
			hi      = int(old_idx) + int(old_node.n),
		}) or_return
		return nil
	}
	groups_mark, vals_mark := len(st.groups_pool), len(st.vals_pool)
	gb_group_members(st.doc, old_idx, &st.groups_pool, &st.vals_pool, &st.gs) or_return
	append(&st.frames, Group_Frame{
		kind        = .Object,
		new_idx     = new_idx,
		cur         = groups_mark,
		hi          = len(st.groups_pool),
		groups_mark = groups_mark,
		vals_mark   = vals_mark,
	}) or_return
	return nil
}

@(private = "file")
gb_finish_container :: proc(st: ^Group_Build, f: Group_Frame) -> runtime.Allocator_Error {
	node := &st.new_nodes[f.new_idx]
	node.n = u32(len(st.new_nodes) - int(f.new_idx))
	style := node.spelling & (tape.CONTAINER_STYLE | tape.CONTAINER_PARTIAL)
	node.spelling = style | u16(min(f.child_count, u32(tape.MAX_CHILDREN)))
	if f.child_count >= u32(tape.MAX_CHILDREN) {
		append(&st.sat_counts, tape.Child_Count{node = f.new_idx, count = f.child_count}) or_return
	}
	return nil
}

@(private = "file")
gb_group_members :: proc(
	doc: ^tape.Document,
	old_obj: tape.Node_Index,
	groups_pool: ^[dynamic]Group_Member,
	vals_pool: ^[dynamic]tape.Node_Index,
	gs: ^Group_Scratch,
) -> runtime.Allocator_Error {
	old_nodes := doc.nodes
	end := old_obj + tape.Node_Index(old_nodes[old_obj].n)

	clear(&gs.raw_members)
	for k := old_obj + 1; k < end; {
		v := tape.node_after(doc, k)
		append(&gs.raw_members, Group_Raw{key = k, val = v}) or_return
		k = tape.node_after(doc, v)
	}

	k_cnt := len(gs.raw_members)
	if k_cnt == 0 {
		return nil
	}
	if k_cnt == 1 {
		m := gs.raw_members[0]
		v_lo := len(vals_pool)
		append(vals_pool, m.val) or_return
		append(groups_pool, Group_Member{first_key = m.key, vals_lo = v_lo, vals_hi = v_lo + 1}) or_return
		return nil
	}

	for &m in gs.raw_members {
		m.hash = group_key_hash(doc, old_nodes[m.key], &gs.key_a) or_return
	}

	resize(&gs.next_occ, k_cnt) or_return
	slice.fill(gs.next_occ[:k_cnt], -1)

	table_len := 16
	for table_len < k_cnt * 2 {
		table_len *= 2
	}
	resize(&gs.slots, table_len) or_return
	slice.zero(gs.slots[:table_len])
	mask := u32(table_len - 1)

	groups_start := len(groups_pool)
	for i in 0 ..< k_cnt {
		m := gs.raw_members[i]
		slot := m.hash & mask
		found_g := -1
		for entry := gs.slots[slot]; entry != 0; entry = gs.slots[slot] {
			g_idx := groups_start + int(entry - 1)
			g := &groups_pool[g_idx]
			if g.hash == m.hash {
				if group_keys_equal(doc, old_nodes[g.first_key], old_nodes[m.key], &gs.key_a, &gs.key_b) or_return {
					found_g = g_idx
					break
				}
			}
			slot = (slot + 1) & mask
		}
		if found_g >= 0 {
			g := &groups_pool[found_g]
			gs.next_occ[g.vals_hi] = i32(i)
			g.vals_hi = i
		} else {
			new_g := len(groups_pool) - groups_start
			append(groups_pool, Group_Member{first_key = m.key, vals_lo = i, vals_hi = i, hash = m.hash}) or_return
			gs.slots[slot] = u32(new_g + 1)
		}
	}

	for gi in groups_start ..< len(groups_pool) {
		g := &groups_pool[gi]
		v_lo := len(vals_pool)
		for cur := g.vals_lo; cur >= 0; cur = int(gs.next_occ[cur]) {
			append(vals_pool, gs.raw_members[cur].val) or_return
		}
		g.vals_lo, g.vals_hi = v_lo, len(vals_pool)
	}
	return nil
}
