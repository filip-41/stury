package parquet

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Dremel nested RowGroup leaf decoding, iterative row assembly (Struct / List / Map / Repeated,
// zero native recursion), and nested object duplicate-key validation.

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
		if len(n.name) == 0 { continue }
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
	stats: ^Scan_Stats,
	allocator: runtime.Allocator,
) -> (out: []Leaf_Stream, err: tape.Error) {
	n_leaves := len(tree.leaves)
	if len(rg.columns) != n_leaves {
		return nil, fault_at(0, .Bad_Schema)
	}
	out_streams, aerr := make([]Leaf_Stream, n_leaves, allocator)
	if aerr != nil { return nil, aerr }
	defer if err != nil { destroy_leaf_streams(out_streams, allocator) }

	decomp_buf := make([dynamic]u8, allocator)
	defer delete(decomp_buf)
	def_buf := make([dynamic]u32, allocator)
	defer delete(def_buf)
	rep_buf := make([dynamic]u32, allocator)
	defer delete(rep_buf)
	idx_buf := make([dynamic]u32, allocator)
	defer delete(idx_buf)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	mem_limit := effective_decomp_limit(budget)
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
		// Guard against absurd num_values claims relative to budget (and safe default cap when budget.memory == 0).
		if budget.nodes > 0 && u64(nv) > u64(budget.nodes) {
			return nil, tape.Exceeded{at = 0, kind = .Nodes}
		}
		per_val := u64(size_of(tape.Node)) + (u64(size_of(u32)) if lf.max_def > 0 else 0) + (u64(size_of(u32)) if lf.max_rep > 0 else 0)
		if u64(nv) > mem_limit / per_val || u64(nv) * per_val > mem_limit - stream_mem {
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

		decode_chunk_pages(
			src,
			lf.elem,
			cc,
			lf.max_def,
			lf.max_rep,
			nv,
			slab,
			vals,
			defs,
			reps,
			lax_utf8,
			tolerated,
			budget,
			steps,
			&decomp_buf,
			&def_buf,
			&rep_buf,
			&idx_buf,
			stats,
			allocator,
			&zdec,
		) or_return
	}
	return out_streams, nil
}

// Verifies every decoded leaf stream was fully consumed at the end of a RowGroup.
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

// Emits a single top-level row object from `streams` into `nodes` / `counts`, advancing leaf cursors by one row.
// When `pruned` is true, only the top-level columns listed in `kept_indices` are emitted.
// Iterative state machine (stack-local up to 64 levels, spills to `nodes.allocator` above; zero native recursion).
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
) -> tape.Error {
	// Every decoded repeated leaf MUST begin a top-level record with repetition level 0.
	for &ls in streams {
		if ls.vals != nil {
			if ls.cursor >= len(ls.vals) {
				return fault_at(0, .Bad_Data)
			}
			if ls.reps != nil && ls.reps[ls.cursor] != 0 {
				return fault_at(0, .Bad_Data)
			}
		}
	}
	root := &tree.nodes[tree.root]
	ncols := len(root.children)
	kept := len(kept_indices) if pruned else ncols
	row_idx := len(nodes^)
	if u64(row_idx) >= max_nodes {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	row_sp := u16(min(kept, int(tape.MAX_CHILDREN)))
	if _, aerr := append(nodes, tape.Node{kind = .Object, role = .Value, spelling = row_sp}); aerr != nil { return aerr }
	if kept >= int(tape.MAX_CHILDREN) {
		if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(kept)}); aerr != nil { return aerr }
	}

	Emit_Kind :: enum u8 {
		Struct,
		List,
		Map_Str,
		Map_Entry_Key,
		Map_Entry_Val,
	}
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

	small_stack: [64]Emit_Frame = ---
	sp := 0
	spill := make([dynamic]Emit_Frame, nodes.allocator)
	defer delete(spill)
	use_spill := false

	push_frame :: proc(f: Emit_Frame, small: ^[64]Emit_Frame, sp: ^int, spill: ^[dynamic]Emit_Frame, use_spill: ^bool) -> runtime.Allocator_Error {
		if !use_spill^ {
			if sp^ < len(small^) {
				small[sp^] = f
				sp^ += 1
				return nil
			}
			append(spill, ..small[:sp^]) or_return
			use_spill^ = true
		}
		append(spill, f) or_return
		return nil
	}

	// Emits a leaf/null/empty container inline, or pushes a container frame onto the explicit stack.
	start_node :: proc(
		tree: ^Schema_Tree,
		name_spans: []Buf_Span,
		node_idx: int,
		depth: u64,
		streams: []Leaf_Stream,
		nodes: ^[dynamic]tape.Node,
		counts: ^[dynamic]tape.Child_Count,
		max_nodes, max_depth: u64,
		steps: ^u64,
		max_steps: u64,
		small: ^[64]Emit_Frame,
		sp: ^int,
		spill: ^[dynamic]Emit_Frame,
		use_spill: ^bool,
	) -> tape.Error {
		if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
		if depth > max_depth { return tape.Exceeded{at = 0, kind = .Depth} }
		if max_steps > 0 {
			steps^ += 1
			if steps^ > max_steps { return tape.Exceeded{at = 0, kind = .Steps} }
		}
		sn := &tree.nodes[node_idx]
		switch sn.kind {
		case .Leaf:
			ls := &streams[sn.leaf_lo]
			if ls.cursor >= len(ls.vals) { return fault_at(0, .Bad_Data) }
			val := ls.vals[ls.cursor]
			ls.cursor += 1
			if _, aerr := append(nodes, val); aerr != nil { return aerr }
			return nil

		case .Struct:
			if sn.leaf_lo >= sn.leaf_hi {
				if _, aerr := append(nodes, tape.Node{n = 1, kind = .Object, role = .Value}); aerr != nil { return aerr }
				return nil
			}
			first := &streams[sn.leaf_lo]
			if first.cursor >= len(first.vals) { return fault_at(0, .Bad_Data) }
			d := first.defs[first.cursor] if first.defs != nil else u32(0)
			if d < sn.def_level {
				if sn.def_level == 0 { return fault_at(0, .Bad_Data) }
				advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.def_level) or_return
				if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
				return nil
			}
			obj_idx := len(nodes^)
			ncols := len(sn.children)
			sp_val := u16(min(ncols, int(tape.MAX_CHILDREN)))
			if _, aerr := append(nodes, tape.Node{kind = .Object, role = .Value, spelling = sp_val}); aerr != nil { return aerr }
			if ncols >= int(tape.MAX_CHILDREN) {
				if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(obj_idx), count = u32(ncols)}); aerr != nil { return aerr }
			}
			push_frame({kind = .Struct, node_idx = node_idx, tape_idx = obj_idx, depth = depth}, small, sp, spill, use_spill) or_return
			return nil

		case .List, .Repeated:
			if sn.leaf_lo >= sn.leaf_hi {
				if _, aerr := append(nodes, tape.Node{n = 1, kind = .Array, role = .Value}); aerr != nil { return aerr }
				return nil
			}
			first := &streams[sn.leaf_lo]
			if first.cursor >= len(first.vals) { return fault_at(0, .Bad_Data) }
			d := first.defs[first.cursor] if first.defs != nil else u32(0)
			if sn.kind == .List && d < sn.def_level {
				advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.def_level) or_return
				if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
				return nil
			}
			if d < sn.inner_def {
				advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_def) or_return
				if _, aerr := append(nodes, tape.Node{n = 1, kind = .Array, role = .Value}); aerr != nil { return aerr }
				return nil
			}
			arr_idx := len(nodes^)
			cnt_lo := len(counts^)
			if _, aerr := append(nodes, tape.Node{kind = .Array, role = .Value}); aerr != nil { return aerr }
			push_frame({kind = .List, node_idx = node_idx, tape_idx = arr_idx, cnt_lo = cnt_lo, depth = depth}, small, sp, spill, use_spill) or_return
			return nil

		case .Map:
			if sn.leaf_lo >= sn.leaf_hi {
				kind := tape.Kind.Object if sn.map_str_keys else .Array
				if _, aerr := append(nodes, tape.Node{n = 1, kind = kind, role = .Value}); aerr != nil { return aerr }
				return nil
			}
			first := &streams[sn.leaf_lo]
			if first.cursor >= len(first.vals) { return fault_at(0, .Bad_Data) }
			d := first.defs[first.cursor] if first.defs != nil else u32(0)
			if d < sn.def_level {
				advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.def_level) or_return
				if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
				return nil
			}
			if d < sn.inner_def {
				advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_def) or_return
				kind := tape.Kind.Object if sn.map_str_keys else .Array
				if _, aerr := append(nodes, tape.Node{n = 1, kind = kind, role = .Value}); aerr != nil { return aerr }
				return nil
			}
			tape_idx := len(nodes^)
			cnt_lo := len(counts^)
			kind := tape.Kind.Object if sn.map_str_keys else .Array
			if _, aerr := append(nodes, tape.Node{kind = kind, role = .Value}); aerr != nil { return aerr }
			fkind := Emit_Kind.Map_Str if sn.map_str_keys else .Map_Entry_Key
			push_frame({kind = fkind, node_idx = node_idx, tape_idx = tape_idx, cnt_lo = cnt_lo, depth = depth}, small, sp, spill, use_spill) or_return
			return nil
		}
		return fault_at(0, .Unsupported_Type)
	}

	for col_i in 0 ..< kept {
		ci := kept_indices[col_i] if pruned else col_i
		cidx := root.children[ci]
		ns := name_spans[cidx]
		ksp := key_spelling_for(tree.nodes[cidx].name_invalid_utf8)
		if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
		if _, aerr := append(nodes, tape.Node{lo = ns.lo, n = ns.n, kind = .String, role = .Key, spelling = ksp}); aerr != nil { return aerr }
		start_node(tree, name_spans, cidx, 2, streams, nodes, counts, max_nodes, max_depth, steps, max_steps, &small_stack, &sp, &spill, &use_spill) or_return

		for (len(spill) if use_spill else sp) > 0 {
			top := &spill[len(spill) - 1] if use_spill else &small_stack[sp - 1]
			sn := &tree.nodes[top.node_idx]
			switch top.kind {
			case .Struct:
				if top.pos == len(sn.children) {
					nodes[top.tape_idx].n = u32(len(nodes^) - top.tape_idx)
					if use_spill { pop(&spill) } else { sp -= 1 }
					continue
				}
				child_idx := sn.children[top.pos]
				top.pos += 1
				child_depth := top.depth + 1
				cns := name_spans[child_idx]
				cksp := key_spelling_for(tree.nodes[child_idx].name_invalid_utf8)
				if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
				if _, aerr := append(nodes, tape.Node{lo = cns.lo, n = cns.n, kind = .String, role = .Key, spelling = cksp}); aerr != nil { return aerr }
				start_node(tree, name_spans, child_idx, child_depth, streams, nodes, counts, max_nodes, max_depth, steps, max_steps, &small_stack, &sp, &spill, &use_spill) or_return

			case .List:
				if top.elem_n > 0 {
					cont := repeated_group_continues(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_rep) or_return
					if !cont {
						nodes[top.tape_idx].n = u32(len(nodes^) - top.tape_idx)
						nodes[top.tape_idx].spelling = u16(min(top.elem_n, u32(tape.MAX_CHILDREN)))
						if top.elem_n >= u32(tape.MAX_CHILDREN) {
							if _, aerr := inject_at(counts, top.cnt_lo, tape.Child_Count{node = tape.Node_Index(top.tape_idx), count = top.elem_n}); aerr != nil { return aerr }
						}
						if use_spill { pop(&spill) } else { sp -= 1 }
						continue
					}
				}
				top.elem_n += 1
				child_depth := top.depth + 1
				start_node(tree, name_spans, sn.children[0], child_depth, streams, nodes, counts, max_nodes, max_depth, steps, max_steps, &small_stack, &sp, &spill, &use_spill) or_return

			case .Map_Str:
				if top.elem_n > 0 {
					cont := repeated_group_continues(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_rep) or_return
					if !cont {
						nodes[top.tape_idx].n = u32(len(nodes^) - top.tape_idx)
						nodes[top.tape_idx].spelling = u16(min(top.elem_n, u32(tape.MAX_CHILDREN)))
						if top.elem_n >= u32(tape.MAX_CHILDREN) {
							if _, aerr := inject_at(counts, top.cnt_lo, tape.Child_Count{node = tape.Node_Index(top.tape_idx), count = top.elem_n}); aerr != nil { return aerr }
						}
						if use_spill { pop(&spill) } else { sp -= 1 }
						continue
					}
				}
				key_idx := sn.children[0]
				val_idx := sn.children[1]
				k_stream := &streams[tree.nodes[key_idx].leaf_lo]
				if k_stream.cursor >= len(k_stream.vals) { return fault_at(0, .Bad_Data) }
				kn := k_stream.vals[k_stream.cursor]
				k_stream.cursor += 1
				if kn.kind != .String { return fault_at(0, .Bad_Data) }
				kn.role = .Key
				if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
				if _, aerr := append(nodes, kn); aerr != nil { return aerr }
				top.elem_n += 1
				child_depth := top.depth + 1
				start_node(tree, name_spans, val_idx, child_depth, streams, nodes, counts, max_nodes, max_depth, steps, max_steps, &small_stack, &sp, &spill, &use_spill) or_return

			case .Map_Entry_Key:
				if top.elem_n > 0 {
					nodes[top.entry_obj].n = u32(len(nodes^) - top.entry_obj)
					cont := repeated_group_continues(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_rep) or_return
					if !cont {
						nodes[top.tape_idx].n = u32(len(nodes^) - top.tape_idx)
						nodes[top.tape_idx].spelling = u16(min(top.elem_n, u32(tape.MAX_CHILDREN)))
						if top.elem_n >= u32(tape.MAX_CHILDREN) {
							if _, aerr := inject_at(counts, top.cnt_lo, tape.Child_Count{node = tape.Node_Index(top.tape_idx), count = top.elem_n}); aerr != nil { return aerr }
						}
						if use_spill { pop(&spill) } else { sp -= 1 }
						continue
					}
				}
				key_idx := sn.children[0]
				entry_obj := len(nodes^)
				if u64(entry_obj) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
				if _, aerr := append(nodes, tape.Node{kind = .Object, role = .Value, spelling = 2}); aerr != nil { return aerr }
				kname := name_spans[key_idx]
				kksp := key_spelling_for(tree.nodes[key_idx].name_invalid_utf8)
				if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
				if _, aerr := append(nodes, tape.Node{lo = kname.lo, n = kname.n, kind = .String, role = .Key, spelling = kksp}); aerr != nil { return aerr }
				top.entry_obj = entry_obj
				top.kind = .Map_Entry_Val
				child_depth := top.depth + 2
				start_node(tree, name_spans, key_idx, child_depth, streams, nodes, counts, max_nodes, max_depth, steps, max_steps, &small_stack, &sp, &spill, &use_spill) or_return

			case .Map_Entry_Val:
				val_idx := sn.children[1]
				vname := name_spans[val_idx]
				vksp := key_spelling_for(tree.nodes[val_idx].name_invalid_utf8)
				if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
				if _, aerr := append(nodes, tape.Node{lo = vname.lo, n = vname.n, kind = .String, role = .Key, spelling = vksp}); aerr != nil { return aerr }
				top.elem_n += 1
				top.kind = .Map_Entry_Key
				child_depth := top.depth + 2
				start_node(tree, name_spans, val_idx, child_depth, streams, nodes, counts, max_nodes, max_depth, steps, max_steps, &small_stack, &sp, &spill, &use_spill) or_return
			}
		}
	}
	nodes[row_idx].n = u32(len(nodes^) - row_idx)
	return nil
}

@(private)
Row_Dup_Slot :: struct {
	hash: u32,
	node: u32, // 1-based index into `nodes`, 0 = empty
}

// Verifies every `.Object` in an emitted nested row (including string-keyed `MAP` objects) has unique keys.
@(private, require_results)
validate_row_no_dup_keys :: proc(
	slab: []u8,
	nodes: []tape.Node,
	steps: ^u64,
	budget: tape.Budget,
	spill: ^[dynamic]Row_Dup_Slot,
) -> tape.Error {
	small_tab: [64]Row_Dup_Slot
	for i := 0; i < len(nodes); i += 1 {
		obj := nodes[i]
		if obj.kind != .Object || obj.n <= 3 {
			continue
		}
		end := min(i + int(obj.n), len(nodes))
		// Count direct members of this object.
		mcount := 0
		for pos := i + 1; pos < end; {
			vn := pos + 1
			if vn >= end { break }
			mcount += 1
			vlen := int(nodes[vn].n) if nodes[vn].kind >= .Array else 1
			pos = vn + max(vlen, 1)
		}
		if mcount <= 1 {
			continue
		}
		if budget.steps > 0 {
			steps^ += u64(mcount)
			if steps^ > budget.steps {
				return tape.Exceeded{at = 0, kind = .Steps}
			}
		}
		if mcount > max(int) / 4 {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		cap_slots := 8
		for cap_slots < mcount * 2 {
			cap_slots <<= 1
		}
		tab: []Row_Dup_Slot
		if cap_slots <= len(small_tab) {
			tab = small_tab[:cap_slots]
		} else {
			if budget.memory > 0 && u64(cap_slots) * size_of(Row_Dup_Slot) > budget.memory {
				return tape.Exceeded{at = 0, kind = .Memory}
			}
			if rerr := resize(spill, cap_slots); rerr != nil { return rerr }
			tab = spill[:cap_slots]
		}
		for &sl in tab { sl = {} }
		mask := u32(cap_slots - 1)
		for pos := i + 1; pos < end; {
			vn := pos + 1
			if vn >= end { break }
			kn := nodes[pos]
			h := key_hash(slab, kn)
			slot := h & mask
			for {
				sl := tab[slot]
				if sl.node == 0 {
					tab[slot] = {hash = h, node = u32(pos + 1)}
					break
				}
				if sl.hash == h && same_text(slab, nodes[sl.node - 1], slab, kn) {
					return fault_at(0, .Duplicate_Column)
				}
				slot = (slot + 1) & mask
			}
			vlen := int(nodes[vn].n) if nodes[vn].kind >= .Array else 1
			pos = vn + max(vlen, 1)
		}
	}
	return nil
}
