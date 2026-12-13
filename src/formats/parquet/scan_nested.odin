package parquet

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Nested-schema demand-driven column-pruned scan with RowGroup statistics pushdown
// and parallel RowGroup dispatch (`scan_nested_parallel`).

@(private, require_results)
scan_nested :: proc(
	src: []u8,
	f: ^tape.Format,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	demand: ^tape.Demand,
	filter: ^Stat_Filter,
	opts: Options,
	max_depth: u64,
	schema_tolerated: bool,
	stats: ^Scan_Stats,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	has_filter := filter != nil && len(filter.preds) > 0
	has_row_filter := has_filter && filter.filter_rows
	root := &tree.nodes[tree.root]
	ncols := len(root.children)

	// Top-level nested column pruning when demand only references a strict subset of top-level columns.
	rows_pruned := false
	kept_indices: []int
	decode_leaves: []bool
	missing_names := make([dynamic]string, allocator)
	defer delete(kept_indices, allocator)
	defer delete(decode_leaves, allocator)
	defer delete(missing_names)

	if demand != nil && !demand.deep && !demand.facts && ncols > 0 && ncols < int(tape.MAX_CHILDREN) &&
		!(opts.dups == .Refuse && tree_has_str_map(tree)) {
		top_names, tnerr := make([]string, ncols, allocator)
		if tnerr != nil { return {}, tnerr }
		defer delete(top_names, allocator)
		for cidx, ci in root.children {
			top_names[ci] = tree.nodes[cidx].name
		}
		keep_cols, kcerr := make([]bool, ncols, allocator)
		if kcerr != nil { return {}, kcerr }
		defer delete(keep_cols, allocator)
		_ = analyze_demand_names(demand, top_names, meta.num_rows, keep_cols)
		for cidx, ci in root.children {
			if tree.nodes[cidx].name_invalid_utf8 {
				keep_cols[ci] = true
			}
		}
		if has_row_filter {
			for pred in filter.preds {
				for cidx, ci in root.children {
					sn := &tree.nodes[cidx]
					if name_equals(sn.name, sn.name_invalid_utf8, pred.column) {
						keep_cols[ci] = true
					}
				}
			}
		}
		kept_n := 0
		for k in keep_cols {
			if k { kept_n += 1 }
		}
		if kept_n < ncols {
			rows_pruned = true
			ki, kierr := make([]int, kept_n, allocator)
			if kierr != nil { return {}, kierr }
			kept_indices = ki
			dl, dlerr := make([]bool, len(tree.leaves), allocator)
			if dlerr != nil { return {}, dlerr }
			decode_leaves = dl
			pos := 0
			for k, ci in keep_cols {
				if !k { continue }
				kept_indices[pos] = ci
				pos += 1
				cn := &tree.nodes[root.children[ci]]
				for li in cn.leaf_lo ..< cn.leaf_hi {
					decode_leaves[li] = true
				}
			}
			// Record distinct demanded top-level column names absent from the schema so
			// `tape.member` on partial row objects reports `.Missing` rather than `.Not_Loaded`.
			if len(demand.nodes) > 0 {
				droot := &demand.nodes[0]
				for ei in droot.edges ..< droot.edges + droot.n_edges {
					rn := &demand.nodes[demand.edges[ei].to]
					if rn.n_ends > 0 || rn.descend != 0 { continue }
					for cei in rn.edges ..< rn.edges + rn.n_edges {
						name, is_name := demand.edges[cei].step.(tape.Name)
						if !is_name { continue }
						s := string(name)
						matched := false
						for cidx in root.children {
							sn := &tree.nodes[cidx]
							if name_equals(sn.name, sn.name_invalid_utf8, s) {
								matched = true
								break
							}
						}
						if matched { continue }
						dup := false
						for existing in missing_names {
							if existing == s {
								dup = true
								break
							}
						}
						if !dup {
							if _, aerr := append(&missing_names, s); aerr != nil { return {}, aerr }
						}
					}
				}
			}
		}
	}

	full_doc: tape.Document
	rows_returned := int(meta.num_rows)
	if !has_filter && !rows_pruned {
		full_doc = build_nested(src, f, meta, tree, opts, max_depth, schema_tolerated, allocator) or_return
		if stats != nil {
			stats.row_groups_total = len(meta.row_groups)
			stats.row_groups_read = len(meta.row_groups)
			stats.columns_total = ncols
			stats.columns_read = ncols
			stats.rows_total = meta.num_rows
			stats.rows_scanned = meta.num_rows
			stats.rows_returned = meta.num_rows
		}
	} else {
		dups := tape.read_dups(f, opts.dups)
		sel_rgs := make([dynamic]int, allocator)
		defer delete(sel_rgs)
		rgs_skipped := 0
		for &rg, rgi in meta.row_groups {
			if has_filter && !nested_rg_may_match(&rg, tree, filter, dups, .Invalid_Utf8 in opts.tolerate) {
				rgs_skipped += 1
				continue
			}
			if _, aerr := append(&sel_rgs, rgi); aerr != nil { return {}, aerr }
		}
		rgs_read := len(sel_rgs)
		max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
		cols_read := len(kept_indices) if rows_pruned else ncols

		if opts.runner != nil && opts.runner.threads > 0 && rgs_read >= 2 && opts.budget.steps == 0 {
			par_stats: Scan_Stats
			full_doc = scan_nested_parallel(
				src,
				f,
				meta,
				tree,
				sel_rgs[:],
				decode_leaves,
				kept_indices,
				rows_pruned,
				filter,
				has_row_filter,
				dups,
				opts,
				max_nodes,
				max_depth,
				schema_tolerated,
				&par_stats,
				allocator,
			) or_return
			rows_returned = int(par_stats.rows_returned)
			if stats != nil {
				stats.row_groups_total = len(meta.row_groups)
				stats.row_groups_read = rgs_read
				stats.row_groups_skipped = rgs_skipped
				stats.columns_total = ncols
				stats.columns_read = cols_read
				stats.rows_total = meta.num_rows
				stats.rows_scanned = par_stats.rows_scanned
				stats.rows_returned = par_stats.rows_returned
				stats.compressed_bytes_read = par_stats.compressed_bytes_read
				stats.uncompressed_bytes_decoded = par_stats.uncompressed_bytes_decoded
			}
		} else {
			slab := make([dynamic]u8, allocator)
			defer delete(slab)
			name_spans := store_schema_node_names(tree, &slab, opts.budget, allocator) or_return
			defer delete(name_spans, allocator)

			nodes_dyn := make([dynamic]tape.Node, allocator)
			defer delete(nodes_dyn)
			counts_dyn := make([dynamic]tape.Child_Count, allocator)
			defer delete(counts_dyn)
			row_nodes := make([dynamic]tape.Node, allocator)
			defer delete(row_nodes)
			row_counts := make([dynamic]tape.Child_Count, allocator)
			defer delete(row_counts)

			if _, aerr := append(&nodes_dyn, tape.Node{kind = .Array, role = .Value}); aerr != nil { return {}, aerr }

			lax_utf8 := .Invalid_Utf8 in opts.tolerate
			tolerated := schema_tolerated
			saw_date := false
			steps := u64(0)
			rows_scanned := i64(0)
			rows_returned = 0

			for rgi in sel_rgs {
				rg := &meta.row_groups[rgi]
				rows_scanned += rg.num_rows
				streams := decode_nested_row_group_leaves(src, tree, rg, decode_leaves, &slab, lax_utf8, &tolerated, opts.budget, &steps, stats, allocator, &saw_date) or_return
				defer destroy_leaf_streams(streams, allocator)
				for _ in 0 ..< int(rg.num_rows) {
					if has_row_filter {
						clear(&row_nodes)
						clear(&row_counts)
						emit_nested_row(tree, name_spans, streams, &row_nodes, &row_counts, max_nodes, max_depth, &steps, opts.budget.steps, kept_indices, rows_pruned) or_return
						if !nested_row_matches_filter(slab[:], row_nodes[:], filter, dups) {
							continue
						}
						base := u32(len(nodes_dyn))
						if u64(base) + u64(len(row_nodes)) > max_nodes {
							return {}, tape.Exceeded{at = 0, kind = .Nodes}
						}
						if _, aerr := append(&nodes_dyn, ..row_nodes[:]); aerr != nil { return {}, aerr }
						for rc in row_counts {
							if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.Node_Index(base + u32(rc.node)), count = rc.count}); aerr != nil {
								return {}, aerr
							}
						}
					} else {
						emit_nested_row(tree, name_spans, streams, &nodes_dyn, &counts_dyn, max_nodes, max_depth, &steps, opts.budget.steps, kept_indices, rows_pruned) or_return
					}
					rows_returned += 1
				}
				verify_streams_consumed(streams) or_return
			}

			nodes_dyn[0].n = u32(len(nodes_dyn))
			nodes_dyn[0].spelling = u16(min(rows_returned, int(tape.MAX_CHILDREN)))
			if rows_returned >= int(tape.MAX_CHILDREN) {
				if _, aerr := inject_at(&counts_dyn, 0, tape.Child_Count{node = tape.ROOT, count = u32(rows_returned)}); aerr != nil {
					return {}, aerr
				}
			}
			filtered := has_row_filter || rows_pruned
			full_doc = finalize_nested_doc(nodes_dyn[:], counts_dyn[:], slab[:], f, opts, tolerated, tree_has_dates(tree), saw_date && !filtered, saw_date && filtered, allocator) or_return
			if stats != nil {
				stats.row_groups_total = len(meta.row_groups)
				stats.row_groups_read = rgs_read
				stats.row_groups_skipped = rgs_skipped
				stats.columns_total = ncols
				stats.columns_read = cols_read
				stats.rows_total = meta.num_rows
				stats.rows_scanned = rows_scanned
				stats.rows_returned = i64(rows_returned)
			}
		}
	}
	if demand == nil {
		return full_doc, nil
	}
	qdoc, qerr := build.query({doc = &full_doc}, demand, opts, allocator)
	if qerr != nil {
		tape.destroy(&full_doc)
		return {}, qerr
	}
	if rows_pruned {
		if perr := attach_pruned_partial(&full_doc, &qdoc, ncols, rows_returned, missing_names[:], tape.read_dups(f, opts.dups), allocator); perr != nil {
			tape.destroy(&qdoc)
			tape.destroy(&full_doc)
			return {}, perr
		}
	} else {
		full_doc.partial = qdoc.partial
		qdoc.partial = nil
	}
	tape.destroy(&qdoc)
	return full_doc, nil
}
