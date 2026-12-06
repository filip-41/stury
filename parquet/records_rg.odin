package parquet

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Row-group loading, demand column analysis, and per-row document construction for `Records`.

@(private, require_results)
analyze_row_demand_tree :: proc(demand: ^tape.Demand, tree: ^Schema_Tree, keep_cols: []bool, missing_names: ^[dynamic]string) -> (all_cols: bool, err: tape.Error) {
	clear(missing_names)
	ncols := len(keep_cols)
	if demand == nil || len(demand.nodes) == 0 || demand.deep {
		for i in 0 ..< ncols { keep_cols[i] = true }
		return true, nil
	}
	root := &demand.nodes[0]
	if root.n_ends > 0 || root.descend != 0 {
		for i in 0 ..< ncols { keep_cols[i] = true }
		return true, nil
	}
	schema_root := &tree.nodes[tree.root]
	for cidx, ci in schema_root.children {
		if tree.nodes[cidx].name_invalid_utf8 {
			keep_cols[ci] = true
		}
	}
	if root.n_edges == 0 {
		for k in keep_cols {
			if !k {
				return false, nil
			}
		}
		return true, nil
	}
	for ei in root.edges ..< root.edges + root.n_edges {
		e := demand.edges[ei]
		if name, is_name := e.step.(tape.Name); is_name {
			sname := string(name)
			matched := false
			for cidx, ci in schema_root.children {
				sn := &tree.nodes[cidx]
				if name_equals(sn.name, sn.name_invalid_utf8, sname) {
					keep_cols[ci] = true
					matched = true
				}
			}
			if !matched {
				seen := false
				for prev in missing_names^ {
					if prev == sname {
						seen = true
						break
					}
				}
				if !seen {
					if _, aerr := append(missing_names, sname); aerr != nil {
						return false, aerr
					}
				}
			}
		} else {
			for i in 0 ..< ncols { keep_cols[i] = true }
			clear(missing_names)
			return true, nil
		}
	}
	for k in keep_cols {
		if !k {
			return false, nil
		}
	}
	clear(missing_names)
	return true, nil
}

@(private, require_results)
finalize_pruned_row_doc :: proc(
	qdoc: ^tape.Document,
	ncols_total: int,
	missing_names: []string,
	dups: tape.Duplicates,
	balloc: runtime.Allocator,
) -> tape.Error {
	qdoc.nodes[0].spelling = (qdoc.nodes[0].spelling & tape.CONTAINER_STYLE) | tape.CONTAINER_PARTIAL | u16(min(ncols_total, int(tape.MAX_CHILDREN)))
	if ncols_total >= int(tape.MAX_CHILDREN) {
		if len(qdoc.counts) > 0 && qdoc.counts[0].node == tape.ROOT {
			qdoc.counts[0].count = u32(ncols_total)
		} else {
			need_n := len(qdoc.counts) + 1
			craw, cerr := tape.alloc_exact(need_n * size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
			if cerr != nil { return cerr }
			new_counts := ([^]tape.Child_Count)(raw_data(craw))[:need_n]
			new_counts[0] = {node = tape.ROOT, count = u32(ncols_total)}
			copy(new_counts[1:], qdoc.counts)
			qdoc.counts = new_counts
		}
	}
	if len(missing_names) > 0 {
		old := qdoc.partial
		paths := max(len(old.starts) - 1, 0) if old != nil else 0
		old_answers := old.answers if old != nil else nil
		old_kept := old.kept if old != nil else nil
		old_missing := old.missing if old != nil else nil
		old_names := old.names if old != nil else nil
		use_dups := old.dups if old != nil else dups
		facts := old.facts if old != nil else true
		add_bytes := 0
		for m in missing_names {
			add_bytes += len(m)
		}
		p, perr := tape.partial_block(
			paths,
			len(old_answers),
			len(old_kept),
			len(missing_names) + len(old_missing),
			add_bytes + len(old_names),
			use_dups,
			balloc,
		)
		if perr != nil { return perr }
		p.facts = facts
		if old != nil {
			copy(p.starts, old.starts)
			copy(p.answers, old_answers)
			copy(p.kept, old_kept)
		}
		nw := 0
		for m, i in missing_names {
			copy(p.names[nw:], m)
			p.missing[i] = {node = tape.ROOT, lo = u32(nw), n = u32(len(m))}
			nw += len(m)
		}
		if len(old_missing) > 0 {
			copy(p.names[nw:], old_names)
			for om, i in old_missing {
				p.missing[len(missing_names) + i] = {node = om.node, lo = om.lo + u32(nw), n = om.n}
			}
		}
		qdoc.partial = p
	}
	return nil
}

@(private)
keep_cols_covered :: proc "contextless" (loaded: []bool, want: []bool, want_all: bool) -> bool {
	if loaded == nil {
		return true
	}
	if want_all || len(loaded) != len(want) {
		return false
	}
	for w, i in want {
		if w && !loaded[i] {
			return false
		}
	}
	return true
}

@(private)
records_load_rg :: proc(r: ^Records, rgi: int, retire_prev: bool, keep_cols: []bool = nil, all_cols := true) -> (ok: bool) {
	if r.loaded_rg == rgi && keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		return true
	}
	if !free_loaded_rg(r, retire_prev) {
		return false
	}
	rg := &r.meta.row_groups[rgi]
	if rg.num_rows > i64(max(int)) {
		r.err, r.at = tape.Exceeded{at = 0, kind = .Memory}, .Done
		return false
	}
	rg_rows := int(rg.num_rows)
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	tolerated := false

	ncols_top := len(r.tree.nodes[r.tree.root].children)
	saved_keep: []bool
	saved_kept_indices: []int
	names: []Buf_Span
	defer if !ok {
		delete(saved_keep, r.alloc)
		delete(saved_kept_indices, r.alloc)
		delete(names, r.alloc)
	}

	kept_n := ncols_top
	if !all_cols && len(keep_cols) > 0 {
		sk, skerr := make([]bool, len(keep_cols), r.alloc)
		if skerr != nil {
			r.err, r.at = skerr, .Done
			return false
		}
		copy(sk, keep_cols)
		saved_keep = sk
		kept_n = 0
		for k in saved_keep {
			if k { kept_n += 1 }
		}
		if kept_n > 0 {
			ki, kierr := make([]int, kept_n, r.alloc)
			if kierr != nil {
				r.err, r.at = kierr, .Done
				return false
			}
			w := 0
			for k, ci in saved_keep {
				if k {
					ki[w] = ci
					w += 1
				}
			}
			saved_kept_indices = ki
		}
	}

	slab := make([dynamic]u8, r.alloc)
	defer delete(slab)

	nerr: tape.Error
	names, nerr = store_schema_node_names(&r.tree, &slab, r.opts.budget, r.alloc)
	if nerr != nil {
		r.err, r.at = nerr, .Done
		return false
	}

	if r.tree.is_flat {
		ncols := len(r.tree.leaves)
		mem_cap := effective_decomp_limit(r.opts.budget)
		if kept_n > 0 && (u64(rg_rows) > mem_cap / size_of(tape.Node) || u64(rg_rows) * size_of(tape.Node) > mem_cap / u64(kept_n)) {
			r.err, r.at = tape.Exceeded{at = 0, kind = .Memory}, .Done
			return false
		}
		flat_cols, ferr := make([][]tape.Node, ncols, r.alloc)
		if ferr != nil {
			r.err, r.at = ferr, .Done
			return false
		}
		defer if !ok {
			for c in flat_cols { delete(c, r.alloc) }
			delete(flat_cols, r.alloc)
		}
		decomp_buf := make([dynamic]u8, r.alloc)
		defer delete(decomp_buf)
		def_buf := make([dynamic]u32, r.alloc)
		defer delete(def_buf)
		rep_buf := make([dynamic]u32, r.alloc)
		defer delete(rep_buf)
		idx_buf := make([dynamic]u32, r.alloc)
		defer delete(idx_buf)
		zdec: zstd.Decoder
		defer zstd.decoder_destroy(&zdec)

		for &lf, ci in r.tree.leaves {
			if saved_keep != nil && !saved_keep[ci] {
				continue
			}
			cnodes, cnerr := make([]tape.Node, rg_rows, r.alloc)
			if cnerr != nil {
				r.err, r.at = cnerr, .Done
				return false
			}
			flat_cols[ci] = cnodes
			if derr := decode_chunk_pages(
				r.src,
				lf.elem,
				&rg.columns[ci],
				lf.max_def,
				lf.max_rep,
				rg_rows,
				&slab,
				cnodes,
				nil,
				nil,
				lax_utf8,
				&tolerated,
				r.opts.budget,
				&r.steps,
				&decomp_buf,
				&def_buf,
				&rep_buf,
				&idx_buf,
				nil,
				r.alloc,
				&zdec,
			); derr != nil {
				r.err, r.at = derr, .Done
				return false
			}
		}
		exact, eerr := tape.alloc_exact(max(len(slab), 1), 8, r.alloc)
		if eerr != nil {
			r.err, r.at = eerr, .Done
			return false
		}
		if len(slab) > 0 { copy(exact, slab[:]) }
		r.cur_slab = exact[:len(slab)]
		r.cur_names = names
		r.cur_keep_cols = saved_keep
		r.cur_kept_count = kept_n
		r.cur_kept_indices = saved_kept_indices
		r.cur_flat_cols = flat_cols
		r.cur_tolerated = tolerated
		r.loaded_rg = rgi
		return true
	}

	decode_leaves: []bool
	if saved_keep != nil {
		dl, dlerr := make([]bool, len(r.tree.leaves), r.alloc)
		if dlerr != nil {
			r.err, r.at = dlerr, .Done
			return false
		}
		root_node := &r.tree.nodes[r.tree.root]
		for ci in saved_kept_indices {
			cidx := root_node.children[ci]
			cn := &r.tree.nodes[cidx]
			for li in cn.leaf_lo ..< cn.leaf_hi {
				dl[li] = true
			}
		}
		decode_leaves = dl
	}
	defer delete(decode_leaves, r.alloc)

	streams, serr := decode_nested_row_group_leaves(r.src, &r.tree, rg, decode_leaves, &slab, lax_utf8, &tolerated, r.opts.budget, &r.steps, nil, r.alloc)
	if serr != nil {
		r.err, r.at = serr, .Done
		return false
	}
	defer if !ok { destroy_leaf_streams(streams, r.alloc) }

	// If reloading the active RowGroup mid-way (e.g. wider demand), advance leaf stream cursors past emitted rows.
	if r.rg_idx == rgi && r.row_in_rg > 0 {
		skip_nodes := make([dynamic]tape.Node, r.alloc)
		defer delete(skip_nodes)
		skip_counts := make([dynamic]tape.Child_Count, r.alloc)
		defer delete(skip_counts)
		max_nodes := u64(r.opts.budget.nodes) if r.opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
		max_depth := tape.read_depth(r.opts)
		for _ in 0 ..< r.row_in_rg {
			clear(&skip_nodes)
			clear(&skip_counts)
			if aerr := emit_nested_row(&r.tree, names, streams, &skip_nodes, &skip_counts, max_nodes, max_depth, &r.steps, r.opts.budget.steps, saved_kept_indices, saved_keep != nil); aerr != nil {
				r.err, r.at = aerr, .Done
				return false
			}
		}
	}
	exact, eerr := tape.alloc_exact(max(len(slab), 1), 8, r.alloc)
	if eerr != nil {
		r.err, r.at = eerr, .Done
		return false
	}
	if len(slab) > 0 { copy(exact, slab[:]) }
	r.cur_slab = exact[:len(slab)]
	r.cur_names = names
	r.cur_keep_cols = saved_keep
	r.cur_kept_count = kept_n
	r.cur_kept_indices = saved_kept_indices
	r.cur_streams = streams
	r.cur_tolerated = tolerated
	r.loaded_rg = rgi
	return true
}

@(private, require_results)
build_row_doc :: proc(
	r: ^Records,
	f: ^tape.Format,
	row: int,
	max_nodes: u64,
	max_depth: u64,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	flags: tape.Doc_Flags
	if r.cur_tolerated || r.schema_tolerated { flags += {.Tolerated} }
	pruned := r.cur_keep_cols != nil

	if r.tree.is_flat {
		root := &r.tree.nodes[r.tree.root]
		kept := r.cur_kept_count
		total := 1 + 2 * kept
		if u64(total) > max_nodes {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		nodes_raw, nerr := tape.alloc_exact(total * size_of(tape.Node), align_of(tape.Node), balloc)
		if nerr != nil { return {}, nerr }
		nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total]
		row_sp := u16(min(kept, int(tape.MAX_CHILDREN)))
		nodes[0] = {n = u32(total), kind = .Object, role = .Value, spelling = row_sp}
		counts: []tape.Child_Count
		if kept >= int(tape.MAX_CHILDREN) {
			craw, cerr := tape.alloc_exact(size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
			if cerr != nil { return {}, cerr }
			counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
			counts[0] = {node = tape.ROOT, count = u32(kept)}
		}
		w := 1
		if pruned {
			#no_bounds_check for ci in r.cur_kept_indices {
				cidx := root.children[ci]
				ns := r.cur_names[cidx]
				ksp := key_spelling_for(r.tree.nodes[cidx].name_invalid_utf8)
				nodes[w] = {lo = ns.lo, n = ns.n, kind = .String, role = .Key, spelling = ksp}
				w += 1
				nodes[w] = r.cur_flat_cols[ci][row]
				w += 1
			}
		} else {
			#no_bounds_check for cidx, ci in root.children {
				ns := r.cur_names[cidx]
				ksp := key_spelling_for(r.tree.nodes[cidx].name_invalid_utf8)
				nodes[w] = {lo = ns.lo, n = ns.n, kind = .String, role = .Key, spelling = ksp}
				w += 1
				nodes[w] = r.cur_flat_cols[ci][row]
				w += 1
			}
		}
		doc = {
			src        = r.cur_slab,
			nodes      = nodes,
			format     = f,
			flags      = flags,
			counts     = counts,
			root_close = u64(len(r.cur_slab)),
			allocator  = balloc,
		}
		if r.has_dup_cols {
			if derr := build.builder_dups(&doc, r.opts.dups, nil); derr != nil {
				return {}, derr
			}
		}
		return doc, nil
	}

	nodes_dyn := make([dynamic]tape.Node, r.alloc)
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, r.alloc)
	defer delete(counts_dyn)
	emit_nested_row(&r.tree, r.cur_names, r.cur_streams, &nodes_dyn, &counts_dyn, max_nodes, max_depth, &r.steps, r.opts.budget.steps, r.cur_kept_indices, pruned) or_return

	nodes_raw, nerr := tape.alloc_exact(len(nodes_dyn) * size_of(tape.Node), align_of(tape.Node), balloc)
	if nerr != nil { return {}, nerr }
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_dyn)]
	copy(out_nodes, nodes_dyn[:])

	out_counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
		if cerr != nil { return {}, cerr }
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(out_counts, counts_dyn[:])
	}
	doc = {
		src        = r.cur_slab,
		nodes      = out_nodes,
		format     = f,
		flags      = flags,
		counts     = out_counts,
		root_close = u64(len(r.cur_slab)),
		allocator  = balloc,
	}
	if derr := build.builder_dups(&doc, r.opts.dups, nil); derr != nil {
		return {}, derr
	}
	return doc, nil
}
