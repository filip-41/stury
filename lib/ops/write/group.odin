package write

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"

// Groups repeated sibling keys of `.Group` documents (XML, HTML) into synthetic `.Array` nodes in document order
// when writing to non-grouping targets (JSON, YAML, TOML, CBOR, MessagePack, DSV), and backs `xml.normalize_arrays`.
// Strictly iterative, zero `temp_allocator`.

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
Group_Result :: struct {
	nodes:      []tape.Node,
	facts:      []tape.Fact,
	counts:     []tape.Child_Count,
	new_to_old: []tape.Node_Index,
	ext:        ^tape.Doc_Ext,
	present:    tape.Facts,
}

@(private)
Grouped_Doc :: struct {
	doc:        tape.Document,
	new_to_old: []tape.Node_Index,
	active:     bool,
	owns_ext:   bool,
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

// Rebuilds the subtree at `opts.root` into `Group_Result` with repeated sibling keys grouped into synthetic `.Array`
// nodes in document order (plus optional single-element wrapping via `opts.wrap_singles` or `opts.pred`).
// Output slices are allocated from `doc_alloc`; temporary state uses `scratch`. On error, no memory is leaked.
@(require_results)
group_members :: proc(
	doc: ^tape.Document,
	opts: Group_Options,
	doc_alloc: runtime.Allocator,
	scratch: runtime.Allocator,
) -> (res: Group_Result, err: tape.Error) {
	root := opts.root
	root_end := tape.node_after(doc, root)
	span_len := int(root_end - root)
	node_limit := opts.node_limit if opts.node_limit > 0 else u64(tape.NO_NODE) - 1
	init_cap := min(span_len, int(min(node_limit, u64(max(int)))))

	old_to_new := make([]tape.Node_Index, span_len, scratch) or_return
	defer delete(old_to_new, scratch)
	slice.fill(old_to_new, tape.NO_NODE)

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

	gb_push_container(&st, root, 0, false) or_return

	for len(st.frames) > 0 {
		f := &st.frames[len(st.frames) - 1]
		if f.cur >= f.hi {
			finished := pop(&st.frames)
			gb_finish_container(&st, finished) or_return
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

			is_text := tape.is_text_key(key_node)
			pushed_seg := false
			if need_path && !is_text {
				gb_push_path_key(doc, key_node, &st.gs.key_a, &path_text, &path_spans) or_return
				pushed_seg = true
			}

			first_val_idx := st.vals_pool[g.vals_lo]
			first_val_node := doc.nodes[first_val_idx]
			should_wrap := g.vals_hi - g.vals_lo >= 2
			if !should_wrap && !is_text && first_val_node.kind != .Array {
				if opts.wrap_singles {
					should_wrap = obj_depth >= 1
				} else if opts.pred != nil {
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
	new_facts: []tape.Fact
	defer if !committed {
		delete(new_facts, doc_alloc)
	}
	fact_entries: [dynamic]Remapped_Fact
	fact_entries.allocator = scratch
	defer delete(fact_entries)
	present := doc.present
	if root != tape.ROOT {
		present = {}
	}
	if len(doc.facts) > 0 {
		first_f := facts_from(doc.facts, root, 0)
		reserve(&fact_entries, min(len(doc.facts) - first_f, 16)) or_return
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
			if len(fact_entries) > 0 && mapped < prev_node {
				needs_sort = true
			}
			prev_node = mapped
			append(&fact_entries, Remapped_Fact{fact = nf, order = u32(k)}) or_return
		}
		if len(fact_entries) > 0 {
			if needs_sort {
				slice.sort_by(fact_entries[:], proc(a, b: Remapped_Fact) -> bool {
					return a.fact.node < b.fact.node || (a.fact.node == b.fact.node && a.order < b.order)
				})
			}
			nf_slice := make([]tape.Fact, len(fact_entries), doc_alloc) or_return
			if raw_data(nf_slice) == nil {
				return {}, runtime.Allocator_Error.Out_Of_Memory
			}
			for e, idx in fact_entries {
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
		delete(new_counts, doc_alloc)
	}
	if len(st.sat_counts) > 0 {
		slice.sort_by(st.sat_counts[:], proc(a, b: tape.Child_Count) -> bool { return a.node < b.node })
		nc_slice := make([]tape.Child_Count, len(st.sat_counts), doc_alloc) or_return
		if raw_data(nc_slice) == nil {
			return {}, runtime.Allocator_Error.Out_Of_Memory
		}
		copy(nc_slice, st.sat_counts[:])
		new_counts = nc_slice
	}

	new_ext: ^tape.Doc_Ext
	defer if !committed && new_ext != nil {
		free(new_ext, doc_alloc)
	}
	if opts.remap_ext && doc.ext != nil {
		new_ext = remap_grouped_ext(doc, root, root_end, old_to_new, st.new_nodes[:], fact_entries[:], doc_alloc, scratch) or_return
	}

	res = Group_Result{
		nodes      = st.new_nodes[:],
		facts      = new_facts,
		counts     = new_counts,
		new_to_old = st.new_to_old[:],
		ext        = new_ext,
		present    = present,
	}
	committed = true
	return res, nil
}

@(private = "file")
Remapped_Fact :: struct {
	fact:  tape.Fact,
	order: u32,
}

// Rebuilds `doc.ext` when its format side tables index renumbered nodes or facts (`Markup_Ext.scopes`/`uris`,
// `Html_Ext.ends`), returning `(nil, nil)` when `doc.ext` contains no node- or fact-indexed entries.
@(private = "file", require_results)
remap_grouped_ext :: proc(
	doc: ^tape.Document,
	root, root_end: tape.Node_Index,
	old_to_new: []tape.Node_Index,
	new_nodes: []tape.Node,
	fact_entries: []Remapped_Fact,
	doc_alloc, scratch: runtime.Allocator,
) -> (ext: ^tape.Doc_Ext, err: runtime.Allocator_Error) {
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
			slice.sort_by(new_scopes[:], proc(a, b: tape.Markup_Scope) -> bool {
				return a.node < b.node
			})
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
					mid := lo + (hi - lo) / 2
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
			slice.sort_by(new_ends[:], proc(a, b: tape.Html_End) -> bool {
				return a.node < b.node
			})
		}
		out_ext := doc.ext^
		out_ext.format = tape.Html_Ext{
			ends   = new_ends[:],
			texts  = f.texts,
			pieces = f.pieces,
			infer  = f.infer,
		}
		return tape.ext_make(out_ext, doc_alloc)
	case tape.Tabular_Ext, nil:
		return nil, nil
	}
	return nil, nil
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
gb_emit_node :: proc(st: ^Group_Build, old_idx: tape.Node_Index, node: tape.Node, ref_old := tape.NO_NODE) -> (idx: tape.Node_Index, err: tape.Error) {
	if u64(len(st.new_nodes)) >= st.node_limit {
		return tape.NO_NODE, tape.Exceeded{kind = .Nodes, at = tape.NO_BYTE}
	}
	idx = tape.Node_Index(len(st.new_nodes))
	append(&st.new_nodes, node) or_return
	if st.track_new_to_old {
		append(&st.new_to_old, old_idx if old_idx != tape.NO_NODE else ref_old) or_return
	}
	if old_idx != tape.NO_NODE {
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
