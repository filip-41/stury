package parquet

import "stury:lib/core/tape"

// Demand-driven column-pruned `scan` / `scan_with_stats`, RowGroup min/max statistics pushdown
// (`scan_filtered`), and parallel RowGroup scans via `opts.runner` (`tape.fan_each`).

@(private)
Demand_Plan :: struct {
	all_cols: bool,
	all_rows: bool,
	row_lo:   i64,
	row_hi:   i64,
}

@(private)
Decoded_RG :: struct #align(tape.CACHE_LINE) {
	rgi:      int,
	start:    i64,
	num_rows: int,
	cols:     [][]tape.Node,
	row_mask: []bool,
	kept_n:   int,
	saw_date: bool,
}

@(private)
analyze_demand_names :: proc(demand: ^tape.Demand, col_names: []string, total_rows: i64, keep_cols: []bool) -> (plan: Demand_Plan) {
	if demand == nil || len(demand.nodes) == 0 || demand.deep {
		plan.all_cols, plan.all_rows = true, true
		plan.row_lo, plan.row_hi = 0, total_rows
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
		return
	}
	root := &demand.nodes[0]
	if root.n_ends > 0 || root.descend != 0 || root.n_edges == 0 {
		plan.all_cols, plan.all_rows = true, true
		plan.row_lo, plan.row_hi = 0, total_rows
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
		return
	}
	plan.row_lo = total_rows
	plan.row_hi = 0
	for ei in root.edges ..< root.edges + root.n_edges {
		e := demand.edges[ei]
		switch s in e.step {
		case tape.All:
			if s.limit > 0 {
				plan.row_lo = min(plan.row_lo, 0)
				plan.row_hi = max(plan.row_hi, min(i64(s.limit), total_rows))
			} else {
				plan.all_rows = true
			}
		case tape.Index:
			if idx, ok := tape.index_in(i64(s), u64(total_rows)); ok {
				plan.row_lo = min(plan.row_lo, i64(idx))
				plan.row_hi = max(plan.row_hi, i64(idx) + 1)
			}
		case tape.Slice:
			lo := i64(s.lo)
			if lo < 0 { lo = max(total_rows + lo, 0) }
			hi := total_rows
			if h, ok := s.hi.?; ok {
				hi = i64(h)
				if hi < 0 { hi = max(total_rows + hi, 0) }
			}
			hi = min(hi, total_rows)
			if s.limit > 0 && hi > lo { hi = min(hi, lo + i64(s.limit)) }
			if lo < hi {
				plan.row_lo = min(plan.row_lo, lo)
				plan.row_hi = max(plan.row_hi, hi)
			}
		case tape.Name, tape.Descend:
			plan.all_rows, plan.all_cols = true, true
		}

		rn := &demand.nodes[e.to]
		if rn.n_ends > 0 || rn.descend != 0 {
			plan.all_cols = true
		} else {
			for cei in rn.edges ..< rn.edges + rn.n_edges {
				ce := demand.edges[cei]
				if name, ok := ce.step.(tape.Name); ok {
					for cname, ci in col_names {
						if cname == string(name) {
							keep_cols[ci] = true
						}
					}
				} else {
					plan.all_cols = true
				}
			}
		}
	}
	if plan.all_cols {
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
	}
	if plan.all_rows {
		plan.row_lo, plan.row_hi = 0, total_rows
	} else if plan.row_lo > plan.row_hi {
		plan.row_lo, plan.row_hi = 0, 0
	}
	return plan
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
) -> (tape.Document, tape.Error) {
	if demand == nil {
		return {}, tape.Bad_Option{"demand"}
	}
	return scan_filtered(src, demand, nil, spec, read, opts, nil, allocator)
}

// Like `scan`, additionally populating `stats` (if non-nil).
@(require_results)
scan_with_stats :: proc(
	src: []u8,
	demand: ^tape.Demand,
	spec := Spec.Parquet,
	read := tape.Read_Options{},
	opts := Options{},
	stats: ^Scan_Stats = nil,
	allocator := context.allocator,
) -> (tape.Document, tape.Error) {
	if demand == nil {
		return {}, tape.Bad_Option{"demand"}
	}
	return scan_filtered(src, demand, nil, spec, read, opts, stats, allocator)
}

// Demand-driven column-pruned scan with RowGroup min/max/null_count statistics pushdown
// and multi-threaded RowGroup decoding when `opts.runner` is supplied.
@(require_results)
scan_filtered :: proc(
	src: []u8,
	demand: ^tape.Demand,
	filter: ^Stat_Filter,
	spec := Spec.Parquet,
	read := tape.Read_Options{},
	opts := Options{},
	stats: ^Scan_Stats = nil,
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if stats != nil { stats^ = {} }
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return {}, e }
	if demand != nil && !tape.path_dups(f, opts) { return {}, tape.Bad_Option{"dups"} }
	if demand != nil && demand.deep_back { return {}, tape.Bad_Option{"path"} }
	if opts.pieces != nil { return {}, tape.Bad_Option{"pieces"} }

	max_depth := tape.read_depth(opts)
	meta := parse_footer(src, allocator, opts.budget) or_return
	defer destroy_file_meta(&meta)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	schema_tolerated := false
	check_schema_utf8(meta.schema, lax_utf8, &schema_tolerated) or_return

	tree := build_schema_tree(&meta, max_depth, allocator) or_return
	defer destroy_schema_tree(&tree)
	if opts.dups == .Refuse && tree_has_duplicate_column(&tree) {
		return {}, fault_at(0, .Duplicate_Column)
	}

	if !tree.is_flat {
		return scan_nested(src, f, &meta, &tree, demand, filter, opts, max_depth, schema_tolerated, stats, allocator)
	}

	cols := meta.schema[1:]
	ncols := len(cols)
	dups := tape.read_dups(f, opts.dups)
	has_filter := filter != nil && len(filter.preds) > 0
	col_names, cnerr := make([]string, ncols, allocator)
	if cnerr != nil { return {}, cnerr }
	defer delete(col_names, allocator)
	for &se, ci in cols { col_names[ci] = se.name }

	keep_cols, kerr := make([]bool, ncols, allocator)
	if kerr != nil { return {}, kerr }
	defer delete(keep_cols, allocator)

	plan := analyze_demand_names(demand, col_names, meta.num_rows, keep_cols)
	for &se, ci in cols {
		if se.name_invalid_utf8 {
			keep_cols[ci] = true
		}
	}
	use_fast_partial := can_use_partial_fast(demand, ncols, dups, has_filter)
	if has_filter || (demand != nil && !use_fast_partial) {
		// Filtering or Case C `build.query` fallback requires unshifted row indices `0..<meta.num_rows`.
		plan.all_rows = true
		plan.row_lo = 0
		plan.row_hi = meta.num_rows
	}

	pred_cols: []int
	if has_filter {
		pc, pcerr := make([]int, len(filter.preds), allocator)
		if pcerr != nil { return {}, pcerr }
		pred_cols = pc
		for pred, pi in filter.preds {
			found := -1
			for &se, ci in cols {
				if name_equals(se.name, se.name_invalid_utf8, pred.column) {
					found = ci
					if dups == .First { break }
				}
			}
			pred_cols[pi] = found
		}
	}
	defer delete(pred_cols, allocator)

	decode_cols, dcerr := make([]bool, ncols, allocator)
	if dcerr != nil { return {}, dcerr }
	defer delete(decode_cols, allocator)
	copy(decode_cols, keep_cols)
	if filter != nil && filter.filter_rows {
		for pci in pred_cols {
			if pci >= 0 {
				decode_cols[pci] = true
			}
		}
	}

	sel_rg_indices := make([dynamic]int, allocator)
	defer delete(sel_rg_indices)
	rg_starts, rgsterr := make([]i64, len(meta.row_groups), allocator)
	if rgsterr != nil { return {}, rgsterr }
	defer delete(rg_starts, allocator)

	rgs_skipped := 0
	cur_row := i64(0)
	for &rg, rgi in meta.row_groups {
		rg_starts[rgi] = cur_row
		rg_end := cur_row + rg.num_rows
		in_range := rg_end > plan.row_lo && cur_row < plan.row_hi
		if in_range && row_group_may_match(&rg, cols, filter, dups, .Invalid_Utf8 in opts.tolerate) {
			if _, aerr := append(&sel_rg_indices, rgi); aerr != nil { return {}, aerr }
		} else {
			rgs_skipped += 1
		}
		cur_row = rg_end
	}
	rgs_read := len(sel_rg_indices)

	cols_decoded := 0
	for k in decode_cols {
		if k { cols_decoded += 1 }
	}
	if stats != nil {
		stats.row_groups_total = len(meta.row_groups)
		stats.row_groups_read = rgs_read
		stats.row_groups_skipped = rgs_skipped
		stats.columns_total = ncols
		stats.columns_read = cols_decoded
		stats.rows_total = meta.num_rows
	}

	decoded_rgs, drgerr := make([]Decoded_RG, rgs_read, allocator)
	if drgerr != nil { return {}, drgerr }
	defer {
		for &drg in decoded_rgs {
			for c in drg.cols { delete(c, allocator) }
			delete(drg.cols, allocator)
			delete(drg.row_mask, allocator)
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
	mem_limit := effective_decomp_limit(opts.budget)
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
		r_lo := max(plan.row_lo - rg_starts[rgi], 0)
		r_hi := min(plan.row_hi - rg_starts[rgi], rg.num_rows)
		if r_hi > r_lo {
			sel_rows_in_range += u64(r_hi - r_lo)
		}
	}
	total_cnodes_bytes := u64(0)
	if cols_decoded > 0 && total_sel_rows > 0 {
		if total_sel_rows > mem_limit / size_of(tape.Node) ||
		   total_sel_rows * size_of(tape.Node) > mem_limit / u64(cols_decoded) {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		total_cnodes_bytes = total_sel_rows * u64(cols_decoded) * size_of(tape.Node)
	}
	has_row_filter := has_filter && filter.filter_rows
	if opts.budget.nodes > 0 && !has_row_filter && sel_rows_in_range > 0 {
		kept_col_count := u64(0)
		for k in keep_cols {
			if k { kept_col_count += 1 }
		}
		min_row_nodes := u64(1) + kept_col_count
		if sel_rows_in_range > (u64(opts.budget.nodes) - 1) / min_row_nodes {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
	}

	if opts.runner != nil && opts.runner.threads > 0 && rgs_read >= 2 && opts.budget.steps == 0 {
		owned_src, total_surviving_rows = decode_scan_rgs_parallel(
			src, &meta, &tree, cols, keep_cols, decode_cols, sel_rg_indices[:], rg_starts,
			plan, filter, pred_cols, decoded_rgs, key_nodes, opts.budget,
			mem_limit, total_cnodes_bytes, lax_utf8, &tolerated, stats, opts.runner, allocator,
		) or_return
	} else {
		owned_src, total_surviving_rows = decode_scan_rgs_serial(
			src, &meta, &tree, cols, keep_cols, decode_cols, sel_rg_indices[:], rg_starts,
			plan, filter, pred_cols, decoded_rgs, key_nodes, opts.budget,
			mem_limit, total_cnodes_bytes, lax_utf8, &tolerated, stats, allocator,
		) or_return
	}

	if stats != nil {
		stats.rows_returned = i64(total_surviving_rows)
	}

	// Case A: `demand == nil` -> full tabular document containing surviving filtered rows.
	if demand == nil {
		return build_scan_full_doc(owned_src, f, cols, key_nodes, decoded_rgs, total_surviving_rows, plan, opts, tolerated, allocator)
	}

	// Case B: Fast direct partial document for depth-2 table projections (`All`/`Index`/`Slice` -> `Name`s).
	if use_fast_partial {
		if fast_doc, used, ferr := build_partial_fast(owned_src, f, cols, key_nodes, &meta, decoded_rgs[:], total_surviving_rows, demand, plan, has_filter, opts, tolerated, allocator); used {
			return fast_doc, ferr
		}
	}

	// Case C: General fallback over already-pruned decoded columns using `build.query`.
	_ = read
	return build_scan_fallback_doc(&owned_src, f, cols, keep_cols, key_nodes, decoded_rgs, total_surviving_rows, demand, plan, dups, opts, tolerated, allocator)
}
