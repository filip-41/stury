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
	has_dup_cols: bool,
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

	plan: build.Columnar_Demand_Plan
	if !demand.deep && !demand.facts && ncols > 0 && ncols < int(tape.MAX_CHILDREN) &&
		!(opts.dups == .Refuse && tree_has_str_map(tree)) {
		keep_cols, kcerr := make([]bool, ncols, allocator)
		if kcerr != nil { return {}, kcerr }
		defer delete(keep_cols, allocator)
		col_match :: proc "contextless" (t: ^Schema_Tree, ci: int, name: string) -> bool {
			sn := &t.nodes[t.nodes[t.root].children[ci]]
			return name_equals(sn.name, sn.name_invalid_utf8, name)
		}
		merr: runtime.Allocator_Error
		plan = build.analyze_columnar_demand(demand, meta.num_rows, keep_cols, tree, col_match, nil, &missing_names, &merr)
		if merr != nil { return {}, merr }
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
		} else {
			clear(&missing_names)
		}
	}

	if meta.num_rows < 0 || meta.num_rows > i64(max(int)) || meta.num_rows > i64(max(u32)) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	sub_meta := meta^
	truncated := false
	if rows_pruned && plan.row_lo == 0 && plan.row_hi < meta.num_rows {
		rg_hi := 0
		trunc_rows := i64(0)
		for rg_hi < len(meta.row_groups) && trunc_rows < plan.row_hi {
			trunc_rows += meta.row_groups[rg_hi].num_rows
			rg_hi += 1
		}
		sub_meta.row_groups = meta.row_groups[:rg_hi]
		sub_meta.num_rows = trunc_rows
		truncated = trunc_rows < meta.num_rows
	}
	full_doc: tape.Document
	steps := u64(0)
	if !rows_pruned {
		full_doc = build_nested(src, f, &sub_meta, tree, opts, max_depth, schema_tolerated, has_dup_cols, allocator) or_return
	} else {
		rgs_read := len(sub_meta.row_groups)
		max_nodes := tape.node_limit(opts)

		if _, rok := tape.runner_ready(opts.runner); rok && rgs_read >= 2 && opts.budget.steps == 0 {
			full_doc = build_nested_parallel(
				src, f, &sub_meta, tree, opts, max_depth, schema_tolerated, allocator,
				decode_leaves = decode_leaves, kept_indices = kept_indices, pruned = true, has_dup_cols = has_dup_cols,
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

			nrows_sub := int(sub_meta.num_rows)
			if _, aerr := append(&nodes_dyn, tape.Node{kind = .Array, role = .Value, spelling = u16(min(nrows_sub, int(tape.MAX_CHILDREN)))}); aerr != nil { return {}, aerr }
			if nrows_sub >= int(tape.MAX_CHILDREN) {
				if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(nrows_sub)}); aerr != nil { return {}, aerr }
			}

			lax_utf8 := .Invalid_Utf8 in opts.tolerate
			tolerated := schema_tolerated
			saw_date := false

			sc: Parquet_Page_Scratch
			init_parquet_page_scratch(&sc, allocator)
			defer destroy_parquet_page_scratch(&sc)
			for &rg in sub_meta.row_groups {
				streams := decode_nested_row_group_leaves(src, tree, &rg, decode_leaves, &slab, lax_utf8, &tolerated, opts.budget, &steps, allocator, &saw_date, &sc) or_return
				defer destroy_leaf_streams(streams, allocator)
				for _ in 0 ..< int(rg.num_rows) {
					emit_nested_row(tree, name_spans, streams, &nodes_dyn, &counts_dyn, max_nodes, max_depth, &steps, opts.budget.steps, kept_indices, true, opts.budget.memory, u64(len(slab))) or_return
				}
				verify_streams_consumed(streams) or_return
			}

			nodes_dyn[0].n = u32(len(nodes_dyn))
			owned_src := slab[:]
			owned_nodes := nodes_dyn[:]
			owned_counts := counts_dyn[:]
			slab = {}
			nodes_dyn = {}
			counts_dyn = {}
			full_doc = finish_owned_nested_doc(owned_src, owned_nodes, owned_counts, f, opts, tolerated, tree_has_dates(tree), saw_date, has_dup_cols || tree_has_str_map(tree), allocator) or_return
		}
	}
	q_opts := opts
	if opts.budget.steps > 0 {
		if steps >= opts.budget.steps {
			tape.destroy(&full_doc)
			return {}, tape.Exceeded{at = 0, kind = .Steps}
		}
		q_opts.budget.steps = opts.budget.steps - steps
	}
	qdoc, qerr := build.query({doc = &full_doc}, demand, q_opts, allocator)
	if qerr != nil {
		tape.destroy(&full_doc)
		return {}, qerr
	}
	if truncated && len(full_doc.nodes) > 0 {
		orig_rows := int(meta.num_rows)
		full_doc.nodes[0].spelling = u16(min(orig_rows, int(tape.MAX_CHILDREN))) | tape.CONTAINER_PARTIAL
		if orig_rows >= int(tape.MAX_CHILDREN) {
			if len(full_doc.counts) > 0 && full_doc.counts[0].node == tape.ROOT {
				full_doc.counts[0].count = u32(orig_rows)
			} else {
				need_n := len(full_doc.counts) + 1
				craw, cerr := tape.alloc_exact(need_n * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
				if cerr != nil {
					tape.destroy(&qdoc)
					tape.destroy(&full_doc)
					return {}, cerr
				}
				new_c := ([^]tape.Child_Count)(raw_data(craw))[:need_n]
				new_c[0] = {node = tape.ROOT, count = u32(orig_rows)}
				copy(new_c[1:], full_doc.counts)
				if raw_data(full_doc.counts) != nil { free(raw_data(full_doc.counts), allocator) }
				full_doc.counts = new_c
			}
		}
	}
	if rows_pruned {
		if perr := attach_pruned_partial(&full_doc, &qdoc, ncols, missing_names[:], tape.read_dups(f, opts.dups), allocator); perr != nil {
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
