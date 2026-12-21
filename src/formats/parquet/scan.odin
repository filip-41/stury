package parquet

import "base:runtime"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Demand-driven column-pruned `scan` and parallel RowGroup scans via `opts.runner` (`fan_rg_workers`).

@(private)
Decoded_RG :: struct #align(tape.CACHE_LINE) {
	start:    i64,
	num_rows: int,
	cols:     [][]tape.Node,
	kept_n:   int,
	saw_date: bool,
}

// Standard stury `scan`: demand-driven column pruning + row-group range skipping.
@(require_results)
scan :: proc(
	src: []u8,
	demand: ^tape.Demand,
	spec := Spec.Parquet,
	read := tape.Read_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if demand == nil {
		return {}, tape.Bad_Option{"demand"}
	}
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return {}, e }
	if !tape.path_dups(f, opts) { return {}, tape.Bad_Option{"dups"} }
	if demand.deep_back { return {}, tape.Bad_Option{"path"} }
	if opts.pieces != nil { return {}, tape.Bad_Option{"pieces"} }

	max_depth := tape.read_depth(opts)
	meta, tree, schema_tolerated, has_dup_cols, _ := open_validated_meta(src, opts, max_depth, allocator) or_return
	defer destroy_file_meta(&meta)
	defer destroy_schema_tree(&tree)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate

	if !tree.is_flat {
		return scan_nested(src, f, &meta, &tree, demand, opts, max_depth, schema_tolerated, has_dup_cols, allocator)
	}

	cols := meta.schema[1:]
	ncols := len(cols)
	dups := tape.read_dups(f, opts.dups)
	keep_cols, kerr := make([]bool, ncols, allocator)
	if kerr != nil { return {}, kerr }
	defer delete(keep_cols, allocator)

	Col_Ctx :: struct {
		cols: []Schema_Element,
		tol:  bool,
	}
	col_match :: proc "contextless" (cc: Col_Ctx, ci: int, name: string) -> bool {
		return name_equals(cc.cols[ci].name, schema_elem_invalid_utf8(cc.cols[ci].name, cc.tol), name)
	}
	missing_names := make([dynamic]string, allocator)
	defer delete(missing_names)
	merr: runtime.Allocator_Error
	plan := ops_build.analyze_columnar_demand(demand, meta.num_rows, keep_cols, Col_Ctx{cols, schema_tolerated}, col_match, nil, &missing_names, &merr)
	if merr != nil { return {}, merr }
	use_fast_partial := ops_build.is_flat_table_demand(demand, dups, ncols, true)
	if !use_fast_partial {
		// Case C `build.query` fallback requires unshifted row indices `0..<meta.num_rows`.
		plan.row_lo = 0
		plan.row_hi = meta.num_rows
	}

	sel_rg_indices := make([dynamic]int, allocator)
	defer delete(sel_rg_indices)
	rg_starts, rgsterr := make([]i64, len(meta.row_groups), allocator)
	if rgsterr != nil { return {}, rgsterr }
	defer delete(rg_starts, allocator)

	cur_row := i64(0)
	for &rg, rgi in meta.row_groups {
		rg_starts[rgi] = cur_row
		rg_end := cur_row + rg.num_rows
		if rg_end > plan.row_lo && cur_row < plan.row_hi {
			if _, aerr := append(&sel_rg_indices, rgi); aerr != nil { return {}, aerr }
		}
		cur_row = rg_end
	}
	rgs_read := len(sel_rg_indices)

	cols_decoded := 0
	for k in keep_cols {
		if k { cols_decoded += 1 }
	}

	decoded_rgs, drgerr := make([]Decoded_RG, rgs_read, allocator)
	if drgerr != nil { return {}, drgerr }
	defer {
		for &drg in decoded_rgs {
			for c in drg.cols { delete(c, allocator) }
			delete(drg.cols, allocator)
		}
		delete(decoded_rgs, allocator)
	}

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return {}, knerr }
	defer delete(key_nodes, allocator)

	owned_src: []u8
	defer if err != nil && raw_data(owned_src) != nil { free(raw_data(owned_src), allocator) }

	tolerated := schema_tolerated
	total_surviving_rows := 0

	// Check cumulative memory and node budgets across all selected RowGroups and columns before allocating decode buffers.
	mem_limit := tape.effective_decomp_limit(opts.budget)
	total_sel_rows := u64(0)
	sel_rows_in_range := u64(0)
	for rgi in sel_rg_indices {
		rg := &meta.row_groups[rgi]
		if rg.num_rows < 0 || rg.num_rows > i64(max(int)) {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		if u64(rg.num_rows) > max(u64) - total_sel_rows {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		total_sel_rows += u64(rg.num_rows)
		r_lo, r_hi := rg_row_range(plan, rg_starts[rgi], int(rg.num_rows))
		if r_hi > r_lo {
			sel_rows_in_range += u64(r_hi - r_lo)
		}
	}
	if sel_rows_in_range > u64(max(int)) || sel_rows_in_range > u64(max(u32)) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_cnodes_bytes := u64(0)
	if cols_decoded > 0 && total_sel_rows > 0 {
		if total_sel_rows > mem_limit / size_of(tape.Node) ||
		   total_sel_rows * size_of(tape.Node) > mem_limit / u64(cols_decoded) {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		total_cnodes_bytes = total_sel_rows * u64(cols_decoded) * size_of(tape.Node)
	}
	if opts.budget.nodes > 0 && sel_rows_in_range > 0 {
		min_row_nodes := u64(1) + u64(cols_decoded)
		if sel_rows_in_range > (u64(opts.budget.nodes) - 1) / min_row_nodes {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
	}

	steps_used := u64(0)
	if _, rok := tape.runner_ready(opts.runner); rok && rgs_read >= 2 && opts.budget.steps == 0 {
		owned_src, total_surviving_rows = decode_scan_rgs_parallel(
			src, &meta, &tree, cols, keep_cols, sel_rg_indices[:], rg_starts,
			plan, decoded_rgs, key_nodes, opts.budget,
			mem_limit, total_cnodes_bytes, lax_utf8, schema_tolerated, &tolerated, opts.runner, allocator,
		) or_return
	} else {
		owned_src, total_surviving_rows, steps_used = decode_scan_rgs_serial(
			src, &meta, &tree, cols, keep_cols, sel_rg_indices[:], rg_starts,
			plan, decoded_rgs, key_nodes, opts.budget,
			mem_limit, total_cnodes_bytes, lax_utf8, schema_tolerated, &tolerated, allocator,
		) or_return
	}

	// Fast direct partial document for depth-2 table projections (`All`/`Index`/`Slice` -> `Name`s).
	if use_fast_partial {
		return build_partial_fast(owned_src, f, cols, key_nodes, &meta, decoded_rgs[:], total_surviving_rows, demand, plan, opts, schema_tolerated || tolerated, steps_used, allocator)
	}

	// General fallback over already-pruned decoded columns using `build.query`.
	_ = read
	return build_scan_fallback_doc(&owned_src, f, cols, keep_cols, key_nodes, decoded_rgs, total_surviving_rows, demand, plan, dups, has_dup_cols, missing_names[:], steps_used, opts, tolerated, allocator)
}
