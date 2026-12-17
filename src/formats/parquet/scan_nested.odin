package parquet

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Nested-schema demand-driven column-pruned scan with parallel RowGroup dispatch (`scan_nested_parallel`).

@(private, require_results)
scan_nested :: proc(
	src: []u8,
	f: ^tape.Format,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	demand: ^tape.Demand,
	opts: Options,
	max_depth: u64,
	schema_tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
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

	if !demand.deep && !demand.facts && ncols > 0 && ncols < int(tape.MAX_CHILDREN) &&
		!(opts.dups == .Refuse && tree_has_str_map(tree)) {
		keep_cols, kcerr := make([]bool, ncols, allocator)
		if kcerr != nil { return {}, kcerr }
		defer delete(keep_cols, allocator)
		col_match :: proc "contextless" (t: ^Schema_Tree, ci: int, name: string) -> bool {
			return t.nodes[t.nodes[t.root].children[ci]].name == name
		}
		_ = build.analyze_columnar_demand(demand, meta.num_rows, keep_cols, tree, col_match)
		for cidx, ci in root.children {
			if tree.nodes[cidx].name_invalid_utf8 {
				keep_cols[ci] = true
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
	if !rows_pruned {
		full_doc = build_nested(src, f, meta, tree, opts, max_depth, schema_tolerated, allocator) or_return
	} else {
		rgs_read := len(meta.row_groups)
		max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1

		if opts.runner != nil && opts.runner.threads > 0 && rgs_read >= 2 && opts.budget.steps == 0 {
			full_doc = scan_nested_parallel(
				src,
				f,
				meta,
				tree,
				decode_leaves,
				kept_indices,
				opts,
				max_nodes,
				max_depth,
				schema_tolerated,
				allocator,
			) or_return
		} else {
			slab := make([dynamic]u8, allocator)
			defer delete(slab)
			name_spans := store_schema_node_names(tree, &slab, opts.budget, allocator) or_return
			defer delete(name_spans, allocator)

			nodes_dyn := make([dynamic]tape.Node, allocator)
			defer delete(nodes_dyn)
			counts_dyn := make([dynamic]tape.Child_Count, allocator)
			defer delete(counts_dyn)

			if _, aerr := append(&nodes_dyn, tape.Node{kind = .Array, role = .Value}); aerr != nil { return {}, aerr }

			lax_utf8 := .Invalid_Utf8 in opts.tolerate
			tolerated := schema_tolerated
			saw_date := false
			steps := u64(0)
			rows_returned = 0

			for &rg in meta.row_groups {
				streams := decode_nested_row_group_leaves(src, tree, &rg, decode_leaves, &slab, lax_utf8, &tolerated, opts.budget, &steps, allocator, &saw_date) or_return
				defer destroy_leaf_streams(streams, allocator)
				for _ in 0 ..< int(rg.num_rows) {
					emit_nested_row(tree, name_spans, streams, &nodes_dyn, &counts_dyn, max_nodes, max_depth, &steps, opts.budget.steps, kept_indices, true) or_return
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
			full_doc = finalize_nested_doc(nodes_dyn[:], counts_dyn[:], slab[:], f, opts, tolerated, tree_has_dates(tree), false, saw_date, allocator) or_return
		}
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
