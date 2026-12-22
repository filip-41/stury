package write

import "base:runtime"
import "core:slice"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Groups repeated sibling keys of `.Group` documents (XML, HTML) into synthetic `.Array` nodes in document order
// when writing to non-grouping targets (JSON, YAML, TOML, CBOR, MessagePack, DSV), and backs `xml.normalize_arrays`.

// Predicate deciding whether a single non-`#text` element at `path` (decoded element names from the grouping root,
// e.g. `["root", "item"]`) should be wrapped in a 1-element synthetic `.Array`.
Group_Predicate :: #type proc(ctx: rawptr, path: []string) -> bool

// Options for `group_members`.
Group_Options :: struct {
	root:             tape.Node_Index, // subtree root (`tape.ROOT` for whole document)
	node_limit:       u64,             // 0 = unlimited (`tape.NO_NODE - 1`)
	wrap_singles:     bool,            // wrap every single non-`#text` element at depth >= 1 (XML `.Always`)
	track_new_to_old: bool,            // populate `Group_Result.new_to_old`
	remap_ext:        bool,            // rebuild remapped `Doc_Ext` when `Markup_Ext`/`Html_Ext` indexes nodes or facts
	pred:             Group_Predicate, // optional single-element wrapper predicate (XML `.Schema`)
	pred_ctx:         rawptr,
}

// Rebuilt slices returned by `group_members`, allocated from `doc_alloc`.
@(private)
Group_Result :: struct {
	nodes:      []tape.Node,
	facts:      []tape.Fact,
	counts:     []tape.Child_Count,
	new_to_old: []tape.Node_Index,
	ext:        ^tape.Doc_Ext,
	present:    tape.Facts,
	had_dup:    bool,
}

// Rebuilds the subtree at `opts.root` into `Group_Result` with repeated sibling keys grouped into synthetic `.Array`
// nodes in document order (plus optional single-element wrapping via `opts.wrap_singles` or `opts.pred`).
// Preconditions: `len(doc.nodes) > 0 && opts.root < len(doc.nodes)` (`Bad_Option{"node"}`) and non-`Tabular_Ext`
// document (`Bad_Option{"document"}`).
// Output slices are allocated from `doc_alloc`; temporary state uses `scratch`. On error, no memory is leaked.
@(require_results)
group_members :: proc(
	doc: ^tape.Document,
	opts: Group_Options,
	doc_alloc: runtime.Allocator,
	scratch: runtime.Allocator,
) -> (res: Group_Result, err: tape.Error) {
	if doc == nil || len(doc.nodes) == 0 || u64(opts.root) >= u64(len(doc.nodes)) {
		return {}, tape.Bad_Option{"node"}
	}
	if doc.ext != nil {
		if _, is_tab := doc.ext.format.(tape.Tabular_Ext); is_tab {
			return {}, tape.Bad_Option{"document"}
		}
	}
	root := opts.root
	root_end := tape.node_after(doc, root)
	span_len := int(root_end - root)
	node_limit := opts.node_limit if opts.node_limit > 0 else u64(tape.NO_NODE) - 1
	init_cap := min(span_len, int(min(node_limit, u64(max(int)))))

	need_map := len(doc.facts) > 0 ||
		(root != tape.ROOT && doc.flags & tape.SPELLED_FLAGS != {} && doc.present & tape.SPELLED_FACTS != {}) ||
		(opts.remap_ext && doc.ext != nil)
	old_to_new: []tape.Node_Index
	if need_map {
		old_to_new = make([]tape.Node_Index, span_len, scratch) or_return
		if len(old_to_new) < span_len {
			delete(old_to_new, scratch)
			return {}, .Out_Of_Memory
		}
		slice.fill(old_to_new, tape.NO_NODE)
	}
	defer delete(old_to_new, scratch)

	st := Group_Build{
		doc              = doc,
		root             = root,
		node_limit       = node_limit,
		track_new_to_old = opts.track_new_to_old,
		old_to_new       = old_to_new,
	}
	committed := false
	defer if !committed {
		delete(st.new_nodes)
		delete(st.new_to_old)
	}
	st.new_nodes = make([dynamic]tape.Node, 0, init_cap, doc_alloc) or_return
	if opts.track_new_to_old {
		st.new_to_old = make([dynamic]tape.Node_Index, 0, init_cap, doc_alloc) or_return
	}
	st.frames.allocator = scratch
	st.groups_pool.allocator = scratch
	st.vals_pool.allocator = scratch
	st.sat_counts.allocator = scratch
	st.gs.raw_members.allocator = scratch
	st.gs.next_occ.allocator = scratch
	st.gs.slots.allocator = scratch
	st.gs.key_a.allocator = scratch
	st.gs.key_b.allocator = scratch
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

	need_path := opts.pred != nil
	path_text: [dynamic]u8
	path_spans: [dynamic]Path_Span
	path_strs: [dynamic]string
	path_text.allocator, path_spans.allocator, path_strs.allocator = scratch, scratch, scratch
	defer {
		delete(path_text)
		delete(path_spans)
		delete(path_strs)
	}

	gb_emit_value(&st, root, 0, false, &path_text, &path_spans) or_return

	for len(st.frames) > 0 {
		f := &st.frames[len(st.frames) - 1]
		if f.cur >= f.hi {
			finished := pop(&st.frames)
			docbuf.close_container(st.new_nodes[:], &st.sat_counts, finished.new_idx, finished.child_count) or_return
			if finished.kind == .Object {
				resize(&st.groups_pool, finished.groups_mark)
				resize(&st.vals_pool, finished.vals_mark)
			}
			if finished.pushed_path {
				gb_pop_path(&path_text, &path_spans)
			}
			continue
		}

		switch f.kind {
		case .Object:
			g := st.groups_pool[f.cur]
			f.cur += 1
			f.child_count += 1
			obj_depth := f.depth

			key_node := doc.nodes[g.first_key]
			_ = gb_emit_node(&st, g.first_key, key_node) or_return

			is_text := tape.is_doc_text_key(doc, key_node)
			pushed_seg := false
			if need_path && !is_text {
				gb_push_path_key(doc, key_node, &st.gs.key_a, &path_text, &path_spans) or_return
				pushed_seg = true
			}

			first_val_idx := st.vals_pool[g.vals_lo]
			first_val_node := doc.nodes[first_val_idx]
			dup := g.vals_hi - g.vals_lo >= 2
			st.had_dup ||= dup
			should_wrap := dup
			if !should_wrap && !is_text && first_val_node.kind != .Array {
				if opts.wrap_singles {
					should_wrap = obj_depth >= 1
				} else if need_path {
					gb_materialize_path(path_text[:], path_spans[:], &path_strs) or_return
					should_wrap = opts.pred(opts.pred_ctx, path_strs[:])
				}
			}

			if should_wrap {
				arr_idx := gb_emit_node(&st, tape.NO_NODE, tape.Node{lo = first_val_node.lo, kind = .Array, role = .Value}, first_val_idx) or_return
				append(&st.frames, Group_Frame{
					kind        = .Synth_Array,
					new_idx     = arr_idx,
					depth       = obj_depth + 1,
					cur         = g.vals_lo,
					hi          = g.vals_hi,
					pushed_path = pushed_seg,
				}) or_return
			} else {
				gb_emit_value(&st, first_val_idx, obj_depth + 1, pushed_seg, &path_text, &path_spans) or_return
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
			gb_emit_value(&st, v_old, f.depth, false, &path_text, &path_spans) or_return
		}
	}

	// Remap facts inside `[root, root_end)` to their new node indices, preserving per-node source order.
	fact_entries: [dynamic]Remapped_Fact
	fact_entries.allocator = scratch
	defer delete(fact_entries)
	new_facts, present := remap_facts(doc, root, root_end, old_to_new, &fact_entries, doc_alloc) or_return
	defer if !committed {
		delete(new_facts, doc_alloc)
	}

	new_counts: []tape.Child_Count
	defer if !committed {
		delete(new_counts, doc_alloc)
	}
	new_counts = materialize_counts(st.sat_counts[:], doc_alloc) or_return

	new_ext: ^tape.Doc_Ext
	defer if !committed && new_ext != nil {
		tape.destroy_ext(new_ext, doc_alloc)
	}
	if opts.remap_ext && doc.ext != nil {
		new_ext = remap_ext(doc, root, root_end, old_to_new, st.new_nodes[:], fact_entries[:], doc_alloc, scratch) or_return
	}

	res = Group_Result{
		nodes      = st.new_nodes[:],
		facts      = new_facts,
		counts     = new_counts,
		new_to_old = st.new_to_old[:],
		ext        = new_ext,
		present    = present,
		had_dup    = st.had_dup,
	}
	committed = true
	return res, nil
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
	depth:       int,
	cur, hi:     int,
	groups_mark: int,
	vals_mark:   int,
	child_count: u32,
	pushed_path: bool,
}

@(private = "file")
Path_Span :: struct {
	lo, hi: int,
}

@(private = "file")
Group_Member :: struct {
	first_key:        tape.Node_Index,
	vals_lo, vals_hi: int,
	hash:             u32,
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
	doc:              ^tape.Document,
	root:             tape.Node_Index,
	node_limit:       u64,
	track_new_to_old: bool,
	old_to_new:       []tape.Node_Index,
	new_nodes:        [dynamic]tape.Node,
	new_to_old:       [dynamic]tape.Node_Index,
	frames:           [dynamic]Group_Frame,
	groups_pool:      [dynamic]Group_Member,
	vals_pool:        [dynamic]tape.Node_Index,
	sat_counts:       [dynamic]tape.Child_Count,
	gs:               Group_Scratch,
	had_dup:          bool,
}

@(private = "file")
gb_emit_node :: proc(st: ^Group_Build, old_idx: tape.Node_Index, node: tape.Node, ref_old := tape.NO_NODE) -> (idx: tape.Node_Index, err: tape.Error) {
	if u64(len(st.new_nodes)) >= st.node_limit {
		return tape.NO_NODE, tape.Exceeded{kind = .Nodes, at = tape.NO_BYTE}
	}
	idx = tape.Node_Index(len(st.new_nodes))
	append(&st.new_nodes, node) or_return
	if st.track_new_to_old {
		append(&st.new_to_old, old_idx if old_idx != tape.NO_NODE else ref_old) or_return
	}
	if old_idx != tape.NO_NODE && len(st.old_to_new) > 0 {
		st.old_to_new[old_idx - st.root] = idx
	}
	return idx, nil
}

@(private = "file")
gb_emit_value :: proc(st: ^Group_Build, old_idx: tape.Node_Index, depth: int, pushed_path: bool, path_text: ^[dynamic]u8, path_spans: ^[dynamic]Path_Span) -> tape.Error {
	node := st.doc.nodes[old_idx]
	if node.kind <= .Plain {
		_ = gb_emit_node(st, old_idx, node) or_return
		if pushed_path {
			gb_pop_path(path_text, path_spans)
		}
		return nil
	}
	return gb_push_container(st, old_idx, depth, pushed_path)
}

@(private = "file")
gb_push_container :: proc(st: ^Group_Build, old_idx: tape.Node_Index, depth: int, pushed_path: bool) -> tape.Error {
	old_node := st.doc.nodes[old_idx]
	new_idx := gb_emit_node(st, old_idx, old_node) or_return
	if old_node.kind == .Array {
		append(&st.frames, Group_Frame{
			kind        = .Existing_Array,
			new_idx     = new_idx,
			depth       = depth,
			cur         = int(old_idx) + 1,
			hi          = int(old_idx) + int(old_node.n),
			pushed_path = pushed_path,
		}) or_return
		return nil
	}
	groups_mark, vals_mark := len(st.groups_pool), len(st.vals_pool)
	gb_group_members(st.doc, old_idx, &st.groups_pool, &st.vals_pool, &st.gs) or_return
	append(&st.frames, Group_Frame{
		kind        = .Object,
		new_idx     = new_idx,
		depth       = depth,
		cur         = groups_mark,
		hi          = len(st.groups_pool),
		groups_mark = groups_mark,
		vals_mark   = vals_mark,
		pushed_path = pushed_path,
	}) or_return
	return nil
}

@(private = "file")
gb_push_path_key :: proc(doc: ^tape.Document, k: tape.Node, tmp: ^[dynamic]u8, path_text: ^[dynamic]u8, path_spans: ^[dynamic]Path_Span) -> runtime.Allocator_Error {
	lo := len(path_text)
	s := group_key_text(doc, k, tmp) or_return
	append(path_text, s) or_return
	append(path_spans, Path_Span{lo = lo, hi = len(path_text)}) or_return
	return nil
}

@(private = "file")
gb_pop_path :: proc(path_text: ^[dynamic]u8, path_spans: ^[dynamic]Path_Span) {
	if len(path_spans) > 0 {
		resize(path_text, pop(path_spans).lo)
	}
}

@(private = "file")
gb_materialize_path :: proc(path_text: []u8, path_spans: []Path_Span, out: ^[dynamic]string) -> runtime.Allocator_Error {
	resize(out, len(path_spans)) or_return
	for sp, i in path_spans {
		out[i] = string(path_text[sp.lo:sp.hi])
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

	table_len := group_table_len(k_cnt) or_return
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
