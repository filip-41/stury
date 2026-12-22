package parquet

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Row-group loading, demand column analysis, and per-row document construction for `Records`.

@(private, require_results)
analyze_row_demand_tree :: proc(demand: ^tape.Demand, tree: ^Schema_Tree, keep_cols: []bool, missing_names: ^[dynamic]string) -> (all_cols: bool, err: tape.Error) {
	col_bad :: #force_inline proc "contextless" (t: ^Schema_Tree, ci: int) -> bool {
		return t.nodes[t.nodes[t.root].children[ci]].name_invalid_utf8
	}
	col_eq :: #force_inline proc "contextless" (t: ^Schema_Tree, ci: int, name: string) -> bool {
		sn := &t.nodes[t.nodes[t.root].children[ci]]
		return name_equals(sn.name, sn.name_invalid_utf8, name)
	}
	return build.analyze_row_demand(demand, tree, keep_cols, missing_names, col_bad, col_eq)
}

@(private)
records_load_rg :: proc(r: ^Records, rgi: int, retire_prev: bool, keep_cols: []bool = nil, all_cols := true) -> (ok: bool) {
	return records_load_rg_impl(r, rgi, retire_prev, keep_cols, all_cols, nil, false)
}

@(private)
records_load_rg_filtered :: proc(
	r: ^Records,
	rgi: int,
	retire_prev: bool,
	keep_cols: []bool,
	all_cols: bool,
	active_preds: []Resolved_Pred,
	filter_rows: bool,
) -> (ok: bool) {
	return records_load_rg_impl(r, rgi, retire_prev, keep_cols, all_cols, active_preds, filter_rows)
}

@(private = "file")
records_load_rg_impl :: proc(
	r: ^Records,
	rgi: int,
	retire_prev: bool,
	keep_cols: []bool,
	all_cols: bool,
	active_preds: []Resolved_Pred,
	filter_rows: bool,
) -> (ok: bool) {
	if r.loaded_rg == rgi && build.keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		return true
	}
	if !free_loaded_rg(r, retire_prev) {
		return false
	}
	rg := &r.meta.row_groups[rgi]
	rg_rows := int(rg.num_rows)
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	tolerated := false

	ncols_top := len(r.tree.nodes[r.tree.root].children)
	saved_keep, saved_kept_indices, kept_n, skerr := build.save_keep_cols(keep_cols, all_cols, ncols_top, r.alloc)
	names: []Buf_Span
	defer if !ok {
		delete(saved_keep, r.alloc)
		delete(saved_kept_indices, r.alloc)
		delete(names, r.alloc)
	}
	if skerr != nil {
		r.err, r.at = skerr, .Done
		return false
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
		mem_cap := tape.effective_decomp_limit(r.opts.budget)
		if kept_n > 0 && (u64(rg_rows) > mem_cap / size_of(tape.Node) || u64(rg_rows) * size_of(tape.Node) > mem_cap / u64(kept_n)) {
			r.err, r.at = tape.Exceeded{at = 0, kind = .Memory}, .Done
			return false
		}
		flat_cols: [][]tape.Node
		if kept_n > 0 {
			fc, ferr := make([][]tape.Node, ncols, r.alloc)
			if ferr != nil {
				r.err, r.at = ferr, .Done
				return false
			}
			flat_cols = fc
		}
		defer if !ok {
			for c in flat_cols { delete(c, r.alloc) }
			delete(flat_cols, r.alloc)
		}
		reset_parquet_page_scratch(&r.page_scratch)
		saw_date := false

		use_mask := filter_rows && len(active_preds) > 0 && rg_rows > 0 && ncols > 0
		row_mask: []bool
		eval_done: [tape.MAX_PUSHED_PREDS]int = ---
		n_eval_cols := 0
		if use_mask {
			if len(r.row_mask_buf) < rg_rows {
				if merr := non_zero_resize(&r.row_mask_buf, rg_rows); merr != nil {
					r.err, r.at = merr, .Done
					return false
				}
			}
			row_mask = r.row_mask_buf[:rg_rows]
			rmask_active := false
			for pi in 0 ..< len(active_preds) {
				ci := active_preds[pi].col_idx
				seen := false
				for k in 0 ..< n_eval_cols {
					if eval_done[k] == ci { seen = true; break }
				}
				if seen { continue }
				eval_done[n_eval_cols] = ci
				n_eval_cols += 1
				clear(&r.pred_scratch_buf)
				for pj in pi ..< len(active_preds) {
					if active_preds[pj].col_idx == ci {
						if _, aerr := append(&r.pred_scratch_buf, active_preds[pj].pred); aerr != nil {
							r.err, r.at = aerr, .Done
							return false
						}
					}
				}
				need_col := kept_n > 0 && (saved_keep == nil || saved_keep[ci])
				cnodes: []tape.Node
				if need_col {
					cnerr: runtime.Allocator_Error
					cnodes, cnerr = make([]tape.Node, rg_rows, r.alloc)
					if cnerr != nil {
						r.err, r.at = cnerr, .Done
						return false
					}
					flat_cols[ci] = cnodes
				}
				lf := &r.tree.leaves[ci]
				cc := &rg.columns[ci]
				if verr := check_flat_chunk_num_values(cc, rg_rows); verr != nil {
					r.err, r.at = verr, .Done
					return false
				}
				flt := Page_Filter{preds = r.pred_scratch_buf[:], row_mask = row_mask, row_mask_active = rmask_active, skip_masked_nodes = true}
				if derr := decode_chunk_pages(
					r.src, lf.elem, cc, lf.max_def, lf.max_rep, rg_rows,
					&slab, cnodes, nil, nil, lax_utf8, &tolerated, r.opts.budget, &r.steps, &r.page_scratch, r.alloc, &saw_date, &flt,
				); derr != nil {
					r.err, r.at = derr, .Done
					return false
				}
				rmask_active = true
				any_row := false
				#no_bounds_check for m in row_mask {
					if m { any_row = true; break }
				}
				if !any_row {
					// Keep empty placeholders for kept non-eval columns; callers skip all rows via `cur_row_mask`.
					r.cur_slab = slab[:]
					slab = {}
					r.cur_names = names
					r.cur_keep_cols = saved_keep
					r.cur_kept_count = kept_n
					r.cur_kept_indices = saved_kept_indices
					r.cur_flat_cols = flat_cols
					r.cur_row_mask = row_mask
					r.cur_tolerated = tolerated
					r.cur_saw_date = saw_date
					r.loaded_rg = rgi
					return true
				}
			}
		}

		for &lf, ci in r.tree.leaves {
			if kept_n == 0 || (saved_keep != nil && !saved_keep[ci]) {
				continue
			}
			already := false
			for k in 0 ..< n_eval_cols {
				if eval_done[k] == ci { already = true; break }
			}
			if already { continue }
			cnodes, cnerr := make([]tape.Node, rg_rows, r.alloc)
			if cnerr != nil {
				r.err, r.at = cnerr, .Done
				return false
			}
			flat_cols[ci] = cnodes
			cc := &rg.columns[ci]
			if verr := check_flat_chunk_num_values(cc, rg_rows); verr != nil {
				r.err, r.at = verr, .Done
				return false
			}
			flt_p: ^Page_Filter
			flt: Page_Filter
			if use_mask {
				flt = Page_Filter{row_mask = row_mask, row_mask_active = true, skip_masked_nodes = true}
				flt_p = &flt
			}
			if derr := decode_chunk_pages(
				r.src, lf.elem, cc, lf.max_def, lf.max_rep, rg_rows,
				&slab, cnodes, nil, nil, lax_utf8, &tolerated, r.opts.budget, &r.steps, &r.page_scratch, r.alloc, &saw_date, flt_p,
			); derr != nil {
				r.err, r.at = derr, .Done
				return false
			}
		}
		r.cur_slab = slab[:]
		slab = {}
		r.cur_names = names
		r.cur_keep_cols = saved_keep
		r.cur_kept_count = kept_n
		r.cur_kept_indices = saved_kept_indices
		r.cur_flat_cols = flat_cols
		r.cur_row_mask = row_mask
		r.cur_tolerated = tolerated
		r.cur_saw_date = saw_date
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

	reset_parquet_page_scratch(&r.page_scratch)
	saw_date := false
	streams, serr := decode_nested_row_group_leaves(r.src, &r.tree, rg, decode_leaves, &slab, lax_utf8, &tolerated, r.opts.budget, &r.steps, r.alloc, &saw_date, &r.page_scratch)
	if serr != nil {
		r.err, r.at = serr, .Done
		return false
	}
	defer if !ok { destroy_leaf_streams(streams, r.alloc) }

	// If reloading the active RowGroup mid-way (e.g. wider demand), advance leaf stream cursors past emitted rows.
	if r.rg_idx == rgi && r.row_in_rg > 0 {
		for _ in 0 ..< r.row_in_rg {
			if skerr := skip_nested_row_streams(streams); skerr != nil {
				r.err, r.at = skerr, .Done
				return false
			}
		}
	}
	r.cur_slab = slab[:]
	slab = {}
	r.cur_names = names
	r.cur_keep_cols = saved_keep
	r.cur_kept_count = kept_n
	r.cur_kept_indices = saved_kept_indices
	r.cur_streams = streams
	r.cur_tolerated = tolerated
	r.cur_saw_date = saw_date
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
			if derr := build.builder_dups(&doc, r.opts.dups, nil, r.opts.seed); derr != nil {
				return {}, derr
			}
		}
		mark_parquet_dates(&doc, tree_has_dates(&r.tree), false, r.cur_saw_date)
		return doc, nil
	}

	nodes_dyn := make([dynamic]tape.Node, r.alloc)
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, r.alloc)
	defer delete(counts_dyn)
	emit_nested_row(&r.tree, r.cur_names, r.cur_streams, &nodes_dyn, &counts_dyn, max_nodes, max_depth, &r.steps, r.opts.budget.steps, r.cur_kept_indices, pruned, r.opts.budget.memory, u64(len(r.cur_slab))) or_return

	doc = build.finish_dyn_doc(r.cur_slab, nil, u64(len(r.cur_slab)), flags, {}, f, nodes_dyn[:], counts_dyn[:], r.opts.dups, r.opts.seed, balloc) or_return
	mark_parquet_dates(&doc, tree_has_dates(&r.tree), false, r.cur_saw_date)
	return doc, nil
}
