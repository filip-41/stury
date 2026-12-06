package arrow

import "stury:lib/core/tape"

// Demand-driven column-pruned and batch-skipping `scan` / `scan_with_stats` for Apache Arrow IPC.

// Diagnostic counters populated by `scan_with_stats` for inspecting column pruning and batch skipping.
Scan_Stats :: struct {
	columns_total: int,
	columns_read:  int,
	batches_total: int,
	batches_read:  int,
	rows_total:    i64,
	rows_read:     i64,
	bytes_touched: u64,
}

@(private)
Demand_Plan :: struct {
	all_cols: bool,
	all_rows: bool,
	row_lo:   i64,
	row_hi:   i64,
}

// Analyzes `demand` against `schema` to determine which columns and row ranges can be skipped completely.
@(private)
analyze_demand :: proc(
	demand: ^tape.Demand,
	schema: ^Schema,
	total_rows: i64,
	keep_cols: []bool,
) -> (plan: Demand_Plan) {
	if demand == nil || len(demand.nodes) == 0 || demand.deep {
		plan.all_cols = true
		plan.all_rows = true
		plan.row_lo, plan.row_hi = 0, total_rows
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
		return
	}
	root := &demand.nodes[0]
	if root.n_ends > 0 || root.descend != 0 || root.n_edges == 0 {
		plan.all_cols = true
		plan.all_rows = true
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
			idx, ok := tape.index_in(i64(s), u64(total_rows))
			if ok {
				plan.row_lo = min(plan.row_lo, i64(idx))
				plan.row_hi = max(plan.row_hi, i64(idx) + 1)
			}
		case tape.Slice:
			lo := i64(s.lo)
			if lo < 0 { lo = max(total_rows + lo, 0) }
			hi := total_rows
			if h, has_hi := s.hi.?; has_hi {
				hi = i64(h)
				if hi < 0 { hi = max(total_rows + hi, 0) }
			}
			hi = min(hi, total_rows)
			if s.limit > 0 && hi > lo {
				hi = min(hi, lo + i64(s.limit))
			}
			if lo < hi {
				plan.row_lo = min(plan.row_lo, lo)
				plan.row_hi = max(plan.row_hi, hi)
			}
		case tape.Name, tape.Descend:
			plan.all_rows = true
			plan.all_cols = true
		}

		row_node := &demand.nodes[e.to]
		if row_node.n_ends > 0 || row_node.descend != 0 {
			plan.all_cols = true
		} else {
			for &fld, ci in schema.fields {
				if fld.name_invalid_utf8 {
					keep_cols[ci] = true
				}
			}
			for cei in row_node.edges ..< row_node.edges + row_node.n_edges {
				ce := demand.edges[cei]
				if name, is_name := ce.step.(tape.Name); is_name {
					for &fld, ci in schema.fields {
						if field_name_equals(&fld, string(name)) {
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
		plan.row_lo = 0
		plan.row_hi = total_rows
	} else if plan.row_lo > plan.row_hi {
		plan.row_lo = 0
		plan.row_hi = 0
	}
	return plan
}

// Demand-driven column-pruned scan returning a `tape.Document` with `Partial` metadata.
@(require_results)
scan :: proc(
	src: []u8,
	demand: ^tape.Demand,
	spec := Spec.File,
	read := tape.Read_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> (tape.Document, tape.Error) {
	return scan_with_stats(src, demand, spec, read, opts, nil, allocator)
}

// Like `scan`, additionally populating `stats` (if non-nil) with exact column/batch pruning & bytes-touched metrics.
@(require_results)
scan_with_stats :: proc(
	src: []u8,
	demand: ^tape.Demand,
	spec := Spec.File,
	read := tape.Read_Options{},
	opts := Options{},
	stats: ^Scan_Stats = nil,
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if stats != nil {
		stats^ = {}
	}
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return {}, e
	}
	if !tape.path_dups(f, opts) {
		return {}, tape.Bad_Option{"dups"}
	}
	if demand == nil {
		return {}, tape.Bad_Option{"demand"}
	}
	if demand.deep_back {
		return {}, tape.Bad_Option{"path"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}

	info := parse_metadata(src, spec, allocator, tape.read_depth(opts), opts.budget) or_return
	defer destroy_file_info(&info)

	schema_tolerated := false
	check_fields_utf8(info.schema.fields, .Invalid_Utf8 in opts.tolerate, &schema_tolerated) or_return
	if opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&info.schema); has_dup {
			return {}, fault_at(dup_at, .Duplicate_Column)
		}
	}

	ncols := len(info.schema.fields)
	keep_cols, kerr := alloc_slice(bool, ncols, allocator)
	if kerr != nil {
		return {}, kerr
	}
	defer delete(keep_cols, allocator)

	plan := analyze_demand(demand, &info.schema, info.num_rows, keep_cols)
	kept_count := 0
	for k in keep_cols {
		if k { kept_count += 1 }
	}

	batch_lo, batch_hi := len(info.batches), 0
	batch_starts, bserr := alloc_slice(i64, len(info.batches), allocator)
	if bserr != nil {
		return {}, bserr
	}
	defer delete(batch_starts, allocator)
	cur_row := i64(0)
	for &rb, bi in info.batches {
		batch_starts[bi] = cur_row
		b_end := cur_row + rb.length
		if b_end > plan.row_lo && cur_row < plan.row_hi {
			if bi < batch_lo { batch_lo = bi }
			if bi + 1 > batch_hi { batch_hi = bi + 1 }
		}
		cur_row = b_end
	}
	if batch_lo >= batch_hi {
		batch_lo, batch_hi = 0, 0
	}

	if stats != nil {
		stats.columns_total = ncols
		stats.columns_read = kept_count
		stats.batches_total = len(info.batches)
		stats.batches_read = batch_hi - batch_lo
		stats.rows_total = info.num_rows
		stats.rows_read = max(plan.row_hi - plan.row_lo, 0)
	}

	dups := tape.read_dups(f, opts.dups)
	use_fast := !info.schema.has_nested && !demand.deep && !demand.limited && !demand.facts && dups != .All && is_fast_flat_demand(demand)
	if use_fast {
		col_offs := compute_col_offsets(&info.schema, allocator) or_return
		defer delete(col_offs, allocator)

		lax_utf8 := .Invalid_Utf8 in opts.tolerate
		backing, owns_src, bdata, name_spans := prepare_batches(src, &info, col_offs, keep_cols, batch_lo, batch_hi, opts.budget, allocator, stats, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = opts.dups) or_return
		defer {
			for bd in bdata {
				delete(bd.bufs, allocator)
			}
			delete(bdata, allocator)
			delete(name_spans, allocator)
			if err != nil && owns_src && raw_data(backing) != nil {
				free(raw_data(backing), allocator)
			}
		}
		return scan_fast_flat(backing, owns_src, f, &info, col_offs, bdata, batch_starts[batch_lo:batch_hi], name_spans, demand, plan, opts, schema_tolerated, allocator)
	}

	if stats != nil {
		col_offs, coerr := compute_col_offsets(&info.schema, allocator)
		if coerr == nil {
			defer delete(col_offs, allocator)
			stats.batches_read = len(info.batches)
			stats.rows_read = info.num_rows
			stats.bytes_touched = 0
			for &rb in info.batches {
				for ci in 0 ..< ncols {
					if !keep_cols[ci] { continue }
					co := col_offs[ci]
					for k in co.buf_lo ..< co.buf_lo + co.buf_n {
						stats.bytes_touched += u64(rb.buffers[k].length)
					}
				}
			}
		}
	}
	switch spec {
	case .File:
		return scan_via_read_scan(src, demand, .File, read, opts, allocator)
	case .Stream:
		return scan_via_read_scan(src, demand, .Stream, read, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}
