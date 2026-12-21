package parquet

import "base:runtime"
import "core:slice"
import "stury:lib/base/stack"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Dremel nested RowGroup leaf decoding, iterative row assembly, and nested duplicate-key validation.

@(private)
Leaf_Stream :: struct {
	vals:   []tape.Node,
	defs:   []u32,
	reps:   []u32,
	cursor: int,
}

@(private)
destroy_leaf_streams :: proc(streams: []Leaf_Stream, a: runtime.Allocator) {
	for &s in streams {
		delete(s.vals, a)
		delete(s.defs, a)
		delete(s.reps, a)
	}
	delete(streams, a)
}

@(private, require_results)
store_schema_node_names :: proc(
	tree: ^Schema_Tree,
	slab: ^[dynamic]u8,
	budget: tape.Budget,
	allocator: runtime.Allocator,
) -> (out: []Buf_Span, err: tape.Error) {
	spans, aerr := make([]Buf_Span, len(tree.nodes), allocator)
	if aerr != nil { return nil, aerr }
	defer if err != nil { delete(spans, allocator) }
	for &n, i in tree.nodes {
		if i == tree.root || len(n.name) == 0 { continue }
		lo := slab_append_checked(slab, transmute([]u8)n.name, budget, 0) or_return
		spans[i] = {lo = lo, n = u32(len(n.name))}
	}
	return spans, nil
}

// Decodes all leaf column chunks of `rg` (or only leaves in `decode_leaves` if non-nil) into `Leaf_Stream`s.
@(private, require_results)
decode_nested_row_group_leaves :: proc(
	src: []u8,
	tree: ^Schema_Tree,
	rg: ^Row_Group,
	decode_leaves: []bool, // nil means all leaves
	slab: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	steps: ^u64,
	allocator: runtime.Allocator,
	saw_date: ^bool = nil,
	scratch: ^Parquet_Page_Scratch = nil,
) -> (out: []Leaf_Stream, err: tape.Error) {
	n_leaves := len(tree.leaves)
	if len(rg.columns) != n_leaves {
		return nil, fault_at(0, .Bad_Schema)
	}
	out_streams, aerr := make([]Leaf_Stream, n_leaves, allocator)
	if aerr != nil { return nil, aerr }
	defer if err != nil { destroy_leaf_streams(out_streams, allocator) }

	local_scratch: Parquet_Page_Scratch
	sc := scratch
	if sc == nil {
		init_parquet_page_scratch(&local_scratch, allocator)
		sc = &local_scratch
	}
	defer if scratch == nil {
		destroy_parquet_page_scratch(&local_scratch)
	}

	mem_limit := tape.effective_decomp_limit(budget)
	stream_mem := u64(len(slab^))

	for &lf, li in tree.leaves {
		if decode_leaves != nil && !decode_leaves[li] {
			continue
		}
		cc := &rg.columns[li]
		if !cc.has_meta || cc.meta_data.num_values < 0 {
			return nil, fault_at(0, .Bad_Page)
		}
		nv_i64 := cc.meta_data.num_values
		if lf.max_rep == 0 && nv_i64 != rg.num_rows {
			return nil, fault_at(0, .Bad_Data)
		}
		if nv_i64 > i64(max(int)) {
			return nil, tape.Exceeded{at = 0, kind = .Memory}
		}
		nv := int(nv_i64)
		if budget.nodes > 0 && u64(nv) > u64(budget.nodes) {
			return nil, tape.Exceeded{at = 0, kind = .Nodes}
		}
		per_val := u64(size_of(tape.Node)) + (u64(size_of(u32)) if lf.max_def > 0 else 0) + (u64(size_of(u32)) if lf.max_rep > 0 else 0)
		if stream_mem >= mem_limit || u64(nv) > (mem_limit - stream_mem) / per_val {
			return nil, tape.Exceeded{at = 0, kind = .Memory}
		}
		stream_mem += u64(nv) * per_val

		vals, verr := make([]tape.Node, nv, allocator)
		if verr != nil { return nil, verr }
		out_streams[li].vals = vals

		defs: []u32
		if lf.max_def > 0 {
			d, derr := make([]u32, nv, allocator)
			if derr != nil { return nil, derr }
			defs = d
			out_streams[li].defs = defs
		}
		reps: []u32
		if lf.max_rep > 0 {
			r, rerr := make([]u32, nv, allocator)
			if rerr != nil { return nil, rerr }
			reps = r
			out_streams[li].reps = reps
		}

		slab_before := u64(len(slab^))
		decode_chunk_pages(
			src, lf.elem, cc, lf.max_def, lf.max_rep, nv,
			slab, vals, defs, reps, lax_utf8, tolerated, budget, steps, sc, allocator, saw_date,
		) or_return
		leaf_slab := u64(len(slab^)) - slab_before
		if leaf_slab > max(u64) - stream_mem {
			return nil, tape.Exceeded{at = 0, kind = .Memory}
		}
		stream_mem += leaf_slab
	}
	return out_streams, nil
}

@(private, require_results)
verify_streams_consumed :: proc "contextless" (streams: []Leaf_Stream) -> tape.Error {
	for &ls in streams {
		if ls.cursor != len(ls.vals) {
			return fault_at(0, .Bad_Data)
		}
	}
	return nil
}

// Verifies sibling leaves in `[leaf_lo, leaf_hi)` agree on whether a repeated container ends at `inner_rep`.
@(private = "file", require_results)
repeated_group_continues :: proc "contextless" (streams: []Leaf_Stream, leaf_lo, leaf_hi: int, inner_rep: u32) -> (cont: bool, err: tape.Error) {
	first := &streams[leaf_lo]
	cont = first.cursor < len(first.vals) && (first.reps != nil && first.reps[first.cursor] >= inner_rep)
	for li in leaf_lo + 1 ..< leaf_hi {
		ls := &streams[li]
		c := ls.cursor < len(ls.vals) && (ls.reps != nil && ls.reps[ls.cursor] >= inner_rep)
		if c != cont {
			return false, fault_at(0, .Bad_Data)
		}
	}
	return cont, nil
}

@(private = "file", require_results)
advance_subtree_null :: proc "contextless" (streams: []Leaf_Stream, leaf_lo, leaf_hi: int, threshold_def: u32) -> tape.Error {
	for li in leaf_lo ..< leaf_hi {
		ls := &streams[li]
		if ls.cursor >= len(ls.vals) {
			return fault_at(0, .Bad_Data)
		}
		d := ls.defs[ls.cursor] if ls.defs != nil else u32(0)
		if d >= threshold_def {
			return fault_at(0, .Bad_Data)
		}
		ls.cursor += 1
	}
	return nil
}

@(private = "file")
Emit_Kind :: enum u8 {
	Struct,
	List,
	Map_Str,
	Map_Entry_Key,
	Map_Entry_Val,
}

@(private = "file")
Emit_Frame :: struct {
	kind:      Emit_Kind,
	node_idx:  int,
	tape_idx:  int,
	cnt_lo:    int,
	entry_obj: int,
	pos:       int,
	elem_n:    u32,
	depth:     u64,
}

@(private = "file")
Emit_Ctx :: struct {
	tree:            ^Schema_Tree,
	name_spans:      []Buf_Span,
	streams:         []Leaf_Stream,
	nodes:           ^[dynamic]tape.Node,
	counts:          ^[dynamic]tape.Child_Count,
	st:              stack.Small_Stack(Emit_Frame, 64),
	max_nodes:       u64,
	max_depth:       u64,
	steps:           ^u64,
	max_steps:       u64,
	counts_unsorted: bool,
	budget_mem:      u64,
	slab_bytes:      u64,
}

@(private = "file", require_results)
emit_check_node :: #force_inline proc "contextless" (c: ^Emit_Ctx) -> tape.Error {
	n := u64(len(c.nodes^))
	if n >= c.max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
	if c.budget_mem > 0 {
		if c.slab_bytes > c.budget_mem { return tape.Exceeded{at = 0, kind = .Memory} }
		rem := c.budget_mem - c.slab_bytes
		if (n + 1) * size_of(tape.Node) + u64(len(c.counts^)) * size_of(tape.Child_Count) > rem {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
	}
	return nil
}

@(private = "file", require_results)
emit_append_node :: #force_inline proc(c: ^Emit_Ctx, node: tape.Node) -> tape.Error {
	emit_check_node(c) or_return
	if _, aerr := append(c.nodes, node); aerr != nil { return aerr }
	return nil
}

@(private = "file", require_results)
emit_append_count :: #force_inline proc(c: ^Emit_Ctx, cc: tape.Child_Count) -> tape.Error {
	if c.budget_mem > 0 {
		used := c.slab_bytes + u64(len(c.nodes^)) * size_of(tape.Node) + (u64(len(c.counts^)) + 1) * size_of(tape.Child_Count)
		if used > c.budget_mem { return tape.Exceeded{at = 0, kind = .Memory} }
	}
	if _, aerr := append(c.counts, cc); aerr != nil { return aerr }
	return nil
}

@(private = "file", require_results)
emit_start_node :: proc(c: ^Emit_Ctx, node_idx: int, depth: u64) -> tape.Error {
	emit_check_node(c) or_return
	if depth > c.max_depth { return tape.Exceeded{at = 0, kind = .Depth} }
	if c.max_steps > 0 {
		c.steps^ += 1
		if c.steps^ > c.max_steps { return tape.Exceeded{at = 0, kind = .Steps} }
	}
	sn := &c.tree.nodes[node_idx]
	switch sn.kind {
	case .Leaf:
		ls := &c.streams[sn.leaf_lo]
		if ls.cursor >= len(ls.vals) { return fault_at(0, .Bad_Data) }
		val := ls.vals[ls.cursor]
		ls.cursor += 1
		return emit_append_node(c, val)

	case .Struct:
		if sn.leaf_lo >= sn.leaf_hi {
			return emit_append_node(c, {n = 1, kind = .Object, role = .Value})
		}
		first := &c.streams[sn.leaf_lo]
		if first.cursor >= len(first.vals) { return fault_at(0, .Bad_Data) }
		d := first.defs[first.cursor] if first.defs != nil else u32(0)
		if d < sn.def_level {
			advance_subtree_null(c.streams, sn.leaf_lo, sn.leaf_hi, sn.def_level) or_return
			return emit_append_node(c, {kind = .Null, role = .Value})
		}
		obj_idx := len(c.nodes^)
		ncols := len(sn.children)
		emit_append_node(c, {kind = .Object, role = .Value, spelling = u16(min(ncols, int(tape.MAX_CHILDREN)))}) or_return
		if ncols >= int(tape.MAX_CHILDREN) {
			emit_append_count(c, {node = tape.Node_Index(obj_idx), count = u32(ncols)}) or_return
		}
		if aerr := stack.push_dyn(&c.st, Emit_Frame{kind = .Struct, node_idx = node_idx, tape_idx = obj_idx, depth = depth}, c.nodes.allocator, true); aerr != nil { return aerr }
		return nil

	case .List, .Repeated:
		if sn.leaf_lo >= sn.leaf_hi {
			return emit_append_node(c, {n = 1, kind = .Array, role = .Value})
		}
		first := &c.streams[sn.leaf_lo]
		if first.cursor >= len(first.vals) { return fault_at(0, .Bad_Data) }
		d := first.defs[first.cursor] if first.defs != nil else u32(0)
		if sn.kind == .List && d < sn.def_level {
			advance_subtree_null(c.streams, sn.leaf_lo, sn.leaf_hi, sn.def_level) or_return
			return emit_append_node(c, {kind = .Null, role = .Value})
		}
		if d < sn.inner_def {
			advance_subtree_null(c.streams, sn.leaf_lo, sn.leaf_hi, sn.inner_def) or_return
			return emit_append_node(c, {n = 1, kind = .Array, role = .Value})
		}
		arr_idx := len(c.nodes^)
		cnt_lo := len(c.counts^)
		emit_append_node(c, {kind = .Array, role = .Value}) or_return
		if aerr := stack.push_dyn(&c.st, Emit_Frame{kind = .List, node_idx = node_idx, tape_idx = arr_idx, cnt_lo = cnt_lo, depth = depth}, c.nodes.allocator, true); aerr != nil { return aerr }
		return nil

	case .Map:
		kind := tape.Kind.Object if sn.map_str_keys else .Array
		if sn.leaf_lo >= sn.leaf_hi {
			return emit_append_node(c, {n = 1, kind = kind, role = .Value})
		}
		first := &c.streams[sn.leaf_lo]
		if first.cursor >= len(first.vals) { return fault_at(0, .Bad_Data) }
		d := first.defs[first.cursor] if first.defs != nil else u32(0)
		if d < sn.def_level {
			advance_subtree_null(c.streams, sn.leaf_lo, sn.leaf_hi, sn.def_level) or_return
			return emit_append_node(c, {kind = .Null, role = .Value})
		}
		if d < sn.inner_def {
			advance_subtree_null(c.streams, sn.leaf_lo, sn.leaf_hi, sn.inner_def) or_return
			return emit_append_node(c, {n = 1, kind = kind, role = .Value})
		}
		tape_idx := len(c.nodes^)
		cnt_lo := len(c.counts^)
		emit_append_node(c, {kind = kind, role = .Value}) or_return
		fkind := Emit_Kind.Map_Str if sn.map_str_keys else .Map_Entry_Key
		if aerr := stack.push_dyn(&c.st, Emit_Frame{kind = fkind, node_idx = node_idx, tape_idx = tape_idx, cnt_lo = cnt_lo, depth = depth}, c.nodes.allocator, true); aerr != nil { return aerr }
		return nil
	}
	return fault_at(0, .Unsupported_Type)
}

@(private = "file", require_results)
close_repeated_frame :: proc(c: ^Emit_Ctx, top: ^Emit_Frame, sn: ^Schema_Node) -> (closed: bool, err: tape.Error) {
	if top.elem_n == 0 { return false, nil }
	cont := repeated_group_continues(c.streams, sn.leaf_lo, sn.leaf_hi, sn.inner_rep) or_return
	if cont { return false, nil }
	c.nodes[top.tape_idx].n = u32(len(c.nodes^) - top.tape_idx)
	c.nodes[top.tape_idx].spelling = u16(min(top.elem_n, u32(tape.MAX_CHILDREN)))
	if top.elem_n >= u32(tape.MAX_CHILDREN) {
		emit_append_count(c, {node = tape.Node_Index(top.tape_idx), count = top.elem_n}) or_return
		if top.cnt_lo != len(c.counts^) - 1 {
			c.counts_unsorted = true
		}
	}
	stack.pop(&c.st)
	return true, nil
}

// Emits a single top-level row object from `streams` into `nodes` / `counts`, advancing leaf cursors by one row.
// When `pruned` is true, only the top-level columns listed in `kept_indices` are emitted.
@(private, require_results)
emit_nested_row :: proc(
	tree: ^Schema_Tree,
	name_spans: []Buf_Span,
	streams: []Leaf_Stream,
	nodes: ^[dynamic]tape.Node,
	counts: ^[dynamic]tape.Child_Count,
	max_nodes: u64,
	max_depth: u64,
	steps: ^u64,
	max_steps: u64,
	kept_indices: []int = nil,
	pruned := false,
	budget_mem: u64 = 0,
	slab_bytes: u64 = 0,
) -> tape.Error {
	for &ls in streams {
		if ls.vals != nil {
			if ls.cursor >= len(ls.vals) { return fault_at(0, .Bad_Data) }
			if ls.reps != nil && ls.reps[ls.cursor] != 0 { return fault_at(0, .Bad_Data) }
		}
	}
	root := &tree.nodes[tree.root]
	kept := len(kept_indices) if pruned else len(root.children)
	row_idx := len(nodes^)
	row_cnt_lo := len(counts^)
	c := Emit_Ctx{
		tree       = tree,
		name_spans = name_spans,
		streams    = streams,
		nodes      = nodes,
		counts     = counts,
		max_nodes  = max_nodes,
		max_depth  = max_depth,
		steps      = steps,
		max_steps  = max_steps,
		budget_mem = budget_mem,
		slab_bytes = slab_bytes,
	}
	defer delete(c.st.dyn)

	emit_append_node(&c, {kind = .Object, role = .Value, spelling = u16(min(kept, int(tape.MAX_CHILDREN)))}) or_return
	if kept >= int(tape.MAX_CHILDREN) {
		emit_append_count(&c, {node = tape.Node_Index(row_idx), count = u32(kept)}) or_return
	}

	for col_i in 0 ..< kept {
		ci := kept_indices[col_i] if pruned else col_i
		cidx := root.children[ci]
		ns := name_spans[cidx]
		emit_append_node(&c, {lo = ns.lo, n = ns.n, kind = .String, role = .Key, spelling = key_spelling_for(tree.nodes[cidx].name_invalid_utf8)}) or_return
		emit_start_node(&c, cidx, 2) or_return

		for stack.len(&c.st) > 0 {
			top := stack.top(&c.st)
			sn := &tree.nodes[top.node_idx]
			switch top.kind {
			case .Struct:
				if top.pos == len(sn.children) {
					nodes[top.tape_idx].n = u32(len(nodes^) - top.tape_idx)
					stack.pop(&c.st)
					continue
				}
				child_idx := sn.children[top.pos]
				top.pos += 1
				cns := name_spans[child_idx]
				emit_append_node(&c, {lo = cns.lo, n = cns.n, kind = .String, role = .Key, spelling = key_spelling_for(tree.nodes[child_idx].name_invalid_utf8)}) or_return
				emit_start_node(&c, child_idx, top.depth + 1) or_return

			case .List:
				if close_repeated_frame(&c, top, sn) or_return { continue }
				top.elem_n += 1
				emit_start_node(&c, sn.children[0], top.depth + 1) or_return

			case .Map_Str:
				if close_repeated_frame(&c, top, sn) or_return { continue }
				k_stream := &streams[tree.nodes[sn.children[0]].leaf_lo]
				if k_stream.cursor >= len(k_stream.vals) { return fault_at(0, .Bad_Data) }
				kn := k_stream.vals[k_stream.cursor]
				k_stream.cursor += 1
				if kn.kind != .String { return fault_at(0, .Bad_Data) }
				kn.role = .Key
				emit_append_node(&c, kn) or_return
				top.elem_n += 1
				if len(sn.children) == 1 {
					emit_append_node(&c, {kind = .Null, role = .Value}) or_return
					continue
				}
				emit_start_node(&c, sn.children[1], top.depth + 1) or_return

			case .Map_Entry_Key:
				if top.elem_n > 0 {
					nodes[top.entry_obj].n = u32(len(nodes^) - top.entry_obj)
					if close_repeated_frame(&c, top, sn) or_return { continue }
				}
				key_idx := sn.children[0]
				entry_obj := len(nodes^)
				emit_append_node(&c, {kind = .Object, role = .Value, spelling = 2}) or_return
				kname := name_spans[key_idx]
				emit_append_node(&c, {lo = kname.lo, n = kname.n, kind = .String, role = .Key, spelling = key_spelling_for(tree.nodes[key_idx].name_invalid_utf8)}) or_return
				top.entry_obj = entry_obj
				top.kind = .Map_Entry_Val
				emit_start_node(&c, key_idx, top.depth + 2) or_return

			case .Map_Entry_Val:
				if len(sn.children) == 1 {
					emit_append_node(&c, {kind = .Null, role = .Value}) or_return
					top.elem_n += 1
					top.kind = .Map_Entry_Key
					continue
				}
				val_idx := sn.children[1]
				vname := name_spans[val_idx]
				emit_append_node(&c, {lo = vname.lo, n = vname.n, kind = .String, role = .Key, spelling = key_spelling_for(tree.nodes[val_idx].name_invalid_utf8)}) or_return
				top.elem_n += 1
				top.kind = .Map_Entry_Key
				emit_start_node(&c, val_idx, top.depth + 2) or_return
			}
		}
	}
	if c.counts_unsorted {
		slice.sort_by(counts[row_cnt_lo:], proc(a, b: tape.Child_Count) -> bool { return a.node < b.node })
	}
	nodes[row_idx].n = u32(len(nodes^) - row_idx)
	return nil
}

// Verifies every `.Object` in an emitted nested row (including string-keyed `MAP` objects) has unique keys.
@(private, require_results)
validate_row_no_dup_keys :: proc(
	slab: []u8,
	nodes: []tape.Node,
	steps: ^u64,
	budget: tape.Budget,
	spill: ^[dynamic]build.Dup_Slot,
	seed: u64 = 0,
) -> tape.Error {
	room: [64]build.Dup_Slot = ---
	for at := 0; at < len(nodes); at += 1 {
		n := &nodes[at]
		if n.kind != .Object { continue }
		if budget.steps > 0 {
			steps^ += 1
			if steps^ > budget.steps {
				return tape.Exceeded{at = u64(at), kind = .Steps}
			}
		}
		members := int(n.spelling)
		if members <= 1 { continue }
		end := at + int(n.n)
		if members < int(tape.MAX_CHILDREN) && members <= 16 {
			for p := at + 1; p < end; {
				kp := &nodes[p]
				for q := at + 1; q < p; {
					kq := &nodes[q]
					if tape.lax_same_text(slab, kp^, slab, kq^) {
						return fault_at(0, .Duplicate_Column)
					}
					q += 1 + int(nodes[q + 1].n if nodes[q + 1].kind >= .Array else 1)
				}
				p += 1 + int(nodes[p + 1].n if nodes[p + 1].kind >= .Array else 1)
			}
			continue
		}
		table := build.dup_table_init(room[:], spill, members, budget.memory) or_return
		mask := u32(len(table) - 1)
		for p := at + 1; p < end; {
			kp := &nodes[p]
			h := tape.lax_key_hash(slab, kp^, seed)
			slot := int(h & mask)
			for {
				s := &table[slot]
				if s.ref == 0 {
					s.hash = h
					s.ref = tape.Node_Index(p + 1)
					break
				}
				if s.hash == h && tape.lax_same_text(slab, kp^, slab, nodes[int(s.ref) - 1]) {
					return fault_at(0, .Duplicate_Column)
				}
				slot = (slot + 1) & int(mask)
			}
			p += 1 + int(nodes[p + 1].n if nodes[p + 1].kind >= .Array else 1)
		}
	}
	return nil
}
